# Lab 23: Register lifetime across conntrack recirculation and a Geneve boundary

This lab is the second of a three-lab register curriculum. Lab 22 taught the register mechanism inside one pipeline and across one patch boundary. This lab carries that mechanism through two more boundaries, a conntrack recirculation and a Geneve tunnel to a second physical chassis, and Lab 24 then asks whether any of it was necessary in the first place.

A numbered OpenFlow register is local pipeline state. Ordinary immediate actions and `resubmit` can preserve it, and a conntrack continuation can freeze and restore it. A plain Geneve output does not automatically serialize that value. If a remote pipeline needs the sender's classification, policy must explicitly encode selected information in a wire-visible field, such as a mapped Geneve option, or recompute the classification remotely.

This lab proves each part on two physical chassis. It also demonstrates the explicit mapped-option exception, so the conclusion is not the false absolute "a register can never influence transmitted metadata." The original sender register does not persist as the receiver's register. A sender can copy its bits into a Geneve TLV, and the receiver can use those received bytes to construct new receiver-local state.

Run only on the two dedicated lab hosts. The commands create and delete bridges, interfaces, namespaces, datapath flows, Geneve mappings, and conntrack entries. Do not run them on a production OpenStack network node.

Read Lab 22 first. This lab gives a concise recap, then concentrates on conntrack, Geneve, ODP representation, and distributed policy. Every terminal output in this document was captured on the testbed described below. Most of it comes from one end-to-end run with both chassis rebuilt, every experiment executed in order, teardown run, and both hosts verified empty afterward; where a capture came from a separate targeted re-run, the surrounding text says so rather than implying a single sitting. UUIDs, durations, idle ages, RTTs, ICMP identifiers, recirculation IDs, UFIDs, handler threads, timestamps, sequence numbers, and outer UDP source ports are dynamic sample values from that run.

## Readiness check before you start

This lab requires Labs 18 through 22, and it is the second of the three register labs. Lab 24 establishes why a surviving carrier is needed at all and which candidates can serve as one; Lab 22 established the register mechanism and its lifetime rules inside a single instance; this lab carries those rules across a conntrack recirculation and a tunnel, which is where the value stops surviving.

Start with Lab 22, and be able to answer yes to the following. If not, work through Lab 22 first; this document does not repeat its foundational experiments.

- Can you explain why a fresh ordinary data-plane packet begins a pipeline traversal with every numbered register at zero?
- Can you write a whole-register load, a subfield write, and a masked match, and explain why an exact match on a shared register is a latent bug?
- Can you explain why a patch port between two bridges resets a register, and what "OVS clears state before entering the peer bridge, then restores the caller's state afterward" means?
- Can you distinguish an OpenFlow rule counter from a cached datapath flow counter, and explain why running `revalidator/wait` before reading a counter matters?

It also assumes the conntrack and tunnel ladder, which Lab 22 does not cover. Experiment 4 uses `ct(table=N)`, `--ct-next`, `+new`, `+est`, `+inv`, `commit`, and a recirculation, and Experiments 5 through 8 assume a working two-chassis Geneve overlay with per-chassis conntrack zones. If the following are not already familiar, work through those labs first rather than treating this one as self-contained:

- Lab 18, conntrack fundamentals: what `ct()` does, and what `+new`, `+est`, `+trk`, and `+inv` mean in a match.
- Lab 19, conntrack zones and how zone state differs from register state.
- Lab 20, recirculation: what a `recirc_id` identifies and why a packet traverses the pipeline more than once.
- Lab 21, two-chassis Geneve with distributed conntrack: the topology this lab reuses, and the underlay it depends on.
- Lab 24, when registers are necessary: which carriers survive which boundaries, and why a carrier that works inside one pipeline is not automatically a carrier that crosses a tunnel. Experiment 6 here is the live measurement of a limit Lab 24 states as a design rule.

The vocabulary table below defines the terms this document uses most, but a table of definitions is not a substitute for having run those labs. Experiment 4 in particular will read as a sequence of unexplained commands if conntrack states are new to you.

This lab additionally assumes some basic familiarity with the following terms, defined here before first use so you are not left to infer them from context:

| Term | Meaning in this lab |
|---|---|
| Underlay | The physical or provider network that carries encapsulated tunnel traffic between chassis; here, the `10.99.99.0/24` network on `ens36` |
| Overlay | The logical network carried inside the tunnel, invisible to the underlay; here, the `10.0.0.0/24` network the two namespaces use |
| Geneve | A tunnel encapsulation protocol that wraps a frame in an outer Ethernet, IP, and UDP header, followed by a Geneve base header, a Virtual Network Identifier, optional typed options, and the original frame |
| VNI | Virtual Network Identifier, a 24-bit value in the Geneve base header that identifies which overlay network a tunnel packet belongs to |
| Conntrack | Connection tracking, a stateful subsystem that records the state of a traffic flow, such as new, established, or invalid, keyed by its five-tuple |
| Conntrack zone | A namespace for connection-tracking state; the same five-tuple can be tracked completely independently in two different zones, even on the same host |
| Recirculation | A mechanism where a packet is given a new context, associated with saved translation state, and re-enters datapath processing under a numeric identifier, so that OVS can complete work that could not finish in a single pass |
| Frozen and thawed | The verbs this document uses for what happens to translation state, including registers, across a recirculation: it is frozen before the recirculation and thawed, meaning restored, when the resumed pass begins |

## Cisco framing

Think of `reg0[0]` as an internal classification bit. Chassis A can set it to mean "this packet entered from my local workload." Chassis B must make its own local-versus-tunnel decision independently; it has no way to see what Chassis A's classification bit held, because that bit never left Chassis A's pipeline. Passing a frame through a tunnel does not make one switch's internal classification automatically become the other switch's internal classification, in exactly the way a `qos-group` classification you set on one Cisco box is not automatically known to a second box downstream unless you explicitly design a way to signal it.

If the classification itself must cross, use an explicit wire representation. A mapped Geneve option plays a role similar to deliberately adding a field to an encapsulation contract that both ends have agreed to honor. Both endpoints must agree in advance on the option's class, type, length, and meaning; nothing about a register write makes that agreement happen automatically.

This analogy, like the one in Lab 22, is deliberately narrow. Do not assume that whatever Cisco does with per-box internal state after a similar operation on a Cisco ASIC generalizes to what OVS does here. This lab establishes the OVS behavior directly, by source citation and by live two-chassis measurement.

## Pinned model and source evidence

This document is pinned to OVS tag `v2.17.9`, commit `0bea06d9957e3966d94c48873cd9afefba1c2677`, and OpenFlow 1.5. Every source citation in this document was checked against that exact checkout, by opening the named file and confirming the named object before this document was written. If you find one that does not resolve, treat the surrounding claim as unverified until you have read the source yourself.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

OVS 2.17.9 defines sixteen logical 32-bit numbered registers backed by host-order `uint32_t` slots in `struct flow`. The count comes from the `FLOW_N_REGS` macro in `include/openvswitch/flow.h`, and the backing storage is the `regs` member it sizes inside `struct flow` in the same file. The logical big-endian field declarations sit in the `MFF_REG0` through `MFF_REG15` group of `enum mf_field_id` in `include/openvswitch/meta-flow.h`; conversion to and from host order happens in the `CASE_MFF_REGS` branch of `mf_get_value()` and of `mf_set_flow_value()`, both in `lib/meta-flow.c`.

The `reg`, `xreg`, and `xxreg` names are aliases over the same backing storage, not independent storage; their accessors are `flow_get_xreg()`, `flow_set_xreg()`, `flow_get_xxreg()`, and `flow_set_xxreg()` in `lib/flow.h`, each of which indexes back into the same `regs` array at two or four times the `xreg` or `xxreg` index. The numbered fields are Nicira extensions. OpenFlow 1.5 standardized the 64-bit packet registers exposed as `xreg`; OVS's separate, earlier compatibility encoding of that same field under an OpenFlow 1.3 context, beginning with OVS 2.4, is a distinct version fact and must not be merged with the standardization date. Both facts sit together in the `MFF_XREG0` through `MFF_XREG7` group of `enum mf_field_id`, also in `include/openvswitch/meta-flow.h`, where the comment names the OpenFlow 1.5 concept and the `OXM: OXM_OF_PKT_REG<N>(<N>) since OF1.3 and v2.4` line records the earlier encoding. Lab 22, Experiment 7, demonstrates this aliasing live.

A fresh ordinary data-plane ingress starts with zeroed working registers because `miniflow_expand()` in `lib/flow.c` clears the expanded flow with a plain `memset` before overlaying it with the miniflow's own values. Trace seeding, OpenFlow 1.5 packet-out metadata, and frozen continuations are exceptions to that fresh-ingress rule, not counterexamples to it. Packet-out register handling is the `oxm_pull_match_loose()` call against `po->flow_metadata` inside `ofputil_decode_packet_out()` in `lib/ofp-packet.c`.

Keep four categories separate throughout this lab, refining the two-way "wire field versus register" split that is sufficient for Lab 22 but too coarse here:

1. Packet bytes include the inner Ethernet and IPv4 frame and, on the underlay, the outer Ethernet, IPv4, UDP, Geneve base fields, VNI, and any configured Geneve options.
2. OpenFlow-matchable pipeline state includes the numbered registers, the OpenFlow `metadata` field, ingress identity, decoded tunnel fields, `pkt_mark`, `actset_output`, and the conntrack fields once their prerequisites are satisfied. Grouping them together says one thing only: an OpenFlow rule can name them in a match, in the context where that is permitted. It says nothing about who owns them or who may write them, and those differ sharply from one field to the next.
3. Dual-representation state includes ingress port, conntrack fields, and decoded tunnel attributes. Each of these exists at both layers: it has an OpenFlow field you can name in rule text, and a datapath key the kernel carries. Experiment 1 matches `in_port` in a rule, Experiment 6 matches `tun_metadata0`, and Experiment 8 matches `ct_state=+new+trk`, all in ordinary OpenFlow rule text, and the same facts appear as ODP keys in the datapath dumps in Experiment 9.

   The distinction that matters is therefore not visibility. It is that a numbered register has a representation at the OpenFlow layer only. There is no ODP key for it, which Experiment 9 proves against the datapath key enumeration, so a register's value must be resolved into concrete actions during translation and cannot be handed to the datapath to interpret later. Recirculation ID belongs in this category too, but from the other direction: it is generated by the datapath layer and has no field a controller writes.

   Two things must stay outside this category, because neither is a field in either representation. Translation execution state, meaning the action set, the general-purpose stack, the group context, and the frozen continuation, is not something a table can match; Lab 22, Experiment 10, works through each of those four in turn. And the datapath representation as a whole is compiled output, not a second scratch namespace a controller writes into. Reading an ODP key as though it were an OpenFlow field you could have set is the mistake this four-way split exists to prevent.
4. Persistent subsystem state includes conntrack entries, which are not carried as packet bytes at all and can outlive any single packet.

The accurate implementation boundary is OpenFlow translation state versus datapath representation, not userspace versus kernel. ODP means Open vSwitch Datapath. The `system` datapath used in this lab is the Linux kernel implementation; OVS's userspace `dpif-netdev` implementation also consumes ODP-style keys and actions through the same `struct dpif` abstraction that the header comment at the top of `lib/dpif.h` documents, opened for a given datapath through `dpif_open()` in the same file. The "ODP" prefix itself is explained in the comment directly above `struct parse_odp_context` near the top of `lib/odp-util.c`: it stands in for "OVS_", the interface between userspace and kernel, because "OVS_" is not specific enough for the OVS userspace code that also needs a name for its own side of that interface. Describing registers as "userspace-only" invites the wrong mental model, because it locates the register by which process happens to run the code, rather than by which stage of translation the register belongs to.

## Controller and fail-mode recap

Lab 22 covers this in full; here is the compact form needed before this lab's bridges are created. If unset, OVS 2.17.9 defaults a bridge to standalone fail mode, confirmed by the ternary in `bridge_configure_remotes()` in `vswitchd/bridge.c` that selects `OFPROTO_FAIL_STANDALONE` whenever the `fail_mode` column of the `Bridge` table is unset or reads `"standalone"`, and `OFPROTO_FAIL_SECURE` only otherwise. With no controller and standalone mode, OVS installs a visible priority-0 `NORMAL` catch-all rule, confirmed by `connmgr_flushed()` in `ofproto/connmgr.c`, which makes the bridge behave like an ordinary learning switch and would contaminate every experiment in this lab with unauthorized forwarding. With no controller and secure mode, no such fallback exists; only the rules this document installs can forward anything. Both bridges in this lab are therefore created with `fail_mode=secure` in the same OVSDB transaction as `add-br`, exactly as Lab 22 does, and for the same reason: a separate later command would leave a window where the bridge is standalone.

| Primary controller state | Fail mode | Expected behavior in OVS 2.17.9 |
|---|---|---|
| None configured | standalone (the default when unset) | Visible priority-0 `NORMAL` fallback installed; behaves like a learning switch |
| None configured | secure | No automatic fallback; only installed rules act; empty tables mean drop |
| Connected | either | Controller-installed policy governs; fail mode governs only loss-of-controller behavior |

## Topology

```topology
 Chassis A: lab-openvswitch                    Chassis B: lab-openvswitch2
 management ens33 192.168.1.250/24             management ens33 192.168.1.249/24
 underlay  ens36 10.99.99.250/24               underlay  ens36 10.99.99.249/24

 +----------------------------------+          +----------------------------------+
 | OVS br-int, secure, OpenFlow15   |          | OVS br-int, secure, OpenFlow15   |
 |                                  |          |                                  |
 | ofport 1: a-br                   |          | ofport 1: b-br                   |
 | ofport 10: gnv0                  |          | ofport 10: gnv0                  |
 | remote_ip=10.99.99.249, key=42   |          | remote_ip=10.99.99.250, key=42   |
 +-----|-------------------|--------+          +-----|-------------------|--------+
       |                   |                         |                   |
    (veth)         Geneve over ens36            (veth)         Geneve over ens36
       |          UDP destination 6081             |          UDP destination 6081
       |                   |                       |                   |
       |                   +=======================+                   |
       |                   Geneve tunnel over the underlay,            |
       |                   10.99.99.250 to 10.99.99.249                |
       |                                                               |
   +------------------+                        +------------------+
   | ns-a             |                        | ns-b             |
   | a-ns             |                        | b-ns             |
   | 10.0.0.10/24     |                        | 10.0.0.20/24     |
   | 00:00:00:00:00:0a|                        | 00:00:00:00:00:0b|
   +------------------+                        +------------------+

 Chassis A conntrack zone 1001. Chassis B conntrack zone 2001.
 SSH uses ens33. Geneve uses ens36. VNI decimal 42, printed as
 hexadecimal 0x2a in every ofproto/trace and datapath capture below.
```

Decimal `key=42` in the port configuration and hexadecimal `tun_id=0x2a` in every trace and datapath capture are the same value: 42 in decimal is `0x2a` in hexadecimal. This document states that conversion once, here, because every later capture prints the hexadecimal form without repeating the decimal one.

`gnv0` is an OVSDB Interface row and OpenFlow port 10. In the system datapath, received Geneve packets on this host arrive on the shared Linux datapath device `genev_sys_6081`. These are related but not identical namespaces: one is an OVSDB and OpenFlow identity, the other is a kernel network device shared by every Geneve port on the host.

This lab directory also contains `lab.sh`. That script is an instructor-only setup and teardown helper, and it runs locally on whichever chassis you invoke it from; it is never invoked over SSH against the other chassis. Because every command in this document is typed directly into that chassis's own terminal, as shown throughout, `lab.sh` does not need to be present or copied onto the other chassis at all. Each chassis only ever needs its own local copy, if the instructor chooses to use it for setup, and Chassis A's copy has no bearing on Chassis B's commands or vice versa.

## Mandatory baseline on both chassis

Chassis B:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

Chassis A:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

These views show no existing lab topology. They do not prove that either whole host is unused. Check exact bridge, namespace, Linux-interface, OVSDB-interface, and temporary-path collisions before creating anything. The empty outputs below are meaningful. Stop if any named object or file is present; do not delete an unfamiliar object to force the lab to proceed.

Chassis A:

```bash
$ sudo ovs-vsctl br-exists br-int; echo $?
2
$ sudo ip netns list | awk '$1=="ns-a" {print}'
$ ip link show dev a-br
Device "a-br" does not exist.
$ ip link show dev a-ns
Device "a-ns" does not exist.
$ ip link show dev gnv0
Device "gnv0" does not exist.
$ sudo ovs-vsctl --data=bare --no-heading --columns=name find Interface name=gnv0
$ test ! -e /tmp/lab23_vlog_state -a ! -e /tmp/lab23_keys.txt -a ! -e /tmp/lab23_log_A.raw -a ! -e /tmp/lab23_log_B.raw -a ! -e /tmp/lab23_log_mark; echo $?
0
```

Chassis B:

```bash
$ sudo ovs-vsctl br-exists br-int; echo $?
2
$ sudo ip netns list | awk '$1=="ns-b" {print}'
$ ip link show dev b-br
Device "b-br" does not exist.
$ ip link show dev b-ns
Device "b-ns" does not exist.
$ ip link show dev gnv0
Device "gnv0" does not exist.
$ sudo ovs-vsctl --data=bare --no-heading --columns=name find Interface name=gnv0
$ test ! -e /tmp/lab23_vlog_state -a ! -e /tmp/lab23_keys.txt -a ! -e /tmp/lab23_log_A.raw -a ! -e /tmp/lab23_log_B.raw -a ! -e /tmp/lab23_log_mark; echo $?
0
```

## Provenance and two-host preflight

Record each binary separately. Both chassis returned the same paths and userspace versions:

```bash
$ command -v ovs-vswitchd ovsdb-server ovs-vsctl ovs-ofctl ovs-appctl
/usr/sbin/ovs-vswitchd
/usr/sbin/ovsdb-server
/usr/bin/ovs-vsctl
/usr/bin/ovs-ofctl
/usr/bin/ovs-appctl
$ ovs-vswitchd --version | sed -n '1,2p'
ovs-vswitchd (Open vSwitch) 2.17.9
$ ovsdb-server --version | sed -n '1,2p'
ovsdb-server (Open vSwitch) 2.17.9
$ ovs-vsctl --version | sed -n '1,2p'
ovs-vsctl (Open vSwitch) 2.17.9
DB Schema 8.3.0
$ ovs-ofctl --version | sed -n '1,2p'
ovs-ofctl (Open vSwitch) 2.17.9
OpenFlow versions 0x1:0x6
$ sudo ovs-appctl version
ovs-vswitchd (Open vSwitch) 2.17.9
$ git -C /home/engineer/ovs describe --tags --exact-match HEAD
v2.17.9
$ git -C /home/engineer/ovs rev-parse HEAD
0bea06d9957e3966d94c48873cd9afefba1c2677
```

Chassis A kernel identity:

```bash
$ uname -r
5.15.0-181-generic
$ sudo modinfo -n openvswitch
/lib/modules/5.15.0-181-generic/kernel/net/openvswitch/openvswitch.ko
```

Chassis B kernel identity:

```bash
$ uname -r
5.15.0-186-generic
$ sudo modinfo -n openvswitch
/lib/modules/5.15.0-186-generic/kernel/net/openvswitch/openvswitch.ko
```

The two chassis run different kernel point releases. Matching OVS userspace versions do not prove that either loaded kernel module was built from the audited checkout, and they certainly do not require the two chassis to be running identical kernels; this lab's conclusions do not depend on kernel version equality, only on both chassis running OVS 2.17.9 with the Geneve and conntrack kernel modules available. These commands record the identities separately so a discrepancy is visible rather than assumed away.

Verify non-interactive management access before changing either host:

```bash
$ ssh -o BatchMode=yes ovslab 'hostname; true'
lab-openvswitch
```

The SSH alias selects root at management address 192.168.1.250. It does not use the underlay.

Chassis A underlay:

```bash
$ ip -4 -brief addr show dev ens33
ens33            UP             192.168.1.250/24
$ ip -4 -brief addr show dev ens36
ens36            UP             10.99.99.250/24
$ ip route get 10.99.99.249
10.99.99.249 dev ens36 src 10.99.99.250 uid 0
    cache
$ ping -c 1 -W 1 10.99.99.249
PING 10.99.99.249 (10.99.99.249) 56(84) bytes of data.
64 bytes from 10.99.99.249: icmp_seq=1 ttl=64 time=0.354 ms

--- 10.99.99.249 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.354/0.354/0.354/0.000 ms
$ ip -o link show dev ens36
3: ens36: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq_codel state UP mode DEFAULT group default qlen 1000\    link/ether 00:0c:29:9d:fe:1f brd ff:ff:ff:ff:ff:ff\    altname enp2s4
```

Chassis B underlay:

```bash
$ ip -4 -brief addr show dev ens33
ens33            UP             192.168.1.249/24
$ ip -4 -brief addr show dev ens36
ens36            UP             10.99.99.249/24
$ ip route get 10.99.99.250
10.99.99.250 dev ens36 src 10.99.99.249 uid 0
    cache
$ ping -c 1 -W 1 10.99.99.250
PING 10.99.99.250 (10.99.99.250) 56(84) bytes of data.
64 bytes from 10.99.99.250: icmp_seq=1 ttl=64 time=0.479 ms

--- 10.99.99.250 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.479/0.479/0.479/0.000 ms
$ ip -o link show dev ens36
3: ens36: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq_codel state UP mode DEFAULT group default qlen 1000\    link/ether 00:0c:29:a8:40:9b brd ff:ff:ff:ff:ff:ff\    altname enp2s4
```

Both underlay routes select `ens36`, bidirectional ping succeeds, and both underlay MTUs are 1500. The lab's 98-byte inner ICMP frames are safely below the encapsulated path limit. UDP destination 6081 must be permitted by host and external firewalls.

```bash
$ sudo nft list ruleset | grep -E '6081|geneve'
```

Neither host returned an explicit Geneve or port-6081 rule; Experiment 5's successful bidirectional traffic later supplies the end-to-end tunnel confirmation.

Verify file logging and capture original runtime state before enabling DEBUG. On each chassis:

```bash
$ sudo ls -l /proc/$(pidof ovs-vswitchd)/fd | awk '$NF ~ /\/ovs-vswitchd\.log$/ {print $NF; exit}'
/var/log/openvswitch/ovs-vswitchd.log
$ sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
dpif               OFF        ERR       INFO
ofproto_dpif_upcall   OFF        ERR       INFO
ofproto_dpif_xlate   OFF        ERR       INFO
```

Save the exact file levels and the dpif rate-limit state, so teardown restores them precisely rather than assuming a default:

```bash
$ sudo ovs-appctl vlog/list | awk '$1=="ofproto_dpif_upcall" || $1=="ofproto_dpif_xlate" || $1=="dpif" {print $1 "=" $4} $1=="dpif" {rate=($0 ~ /rate limiting disabled/) ? "disabled" : "enabled"} END {print "dpif_rate_limit=" rate}' | sudo tee /tmp/lab23_vlog_state
dpif=INFO
ofproto_dpif_upcall=INFO
ofproto_dpif_xlate=INFO
dpif_rate_limit=enabled
$ sudo chmod 600 /tmp/lab23_vlog_state
```

DEBUG logging is not enabled yet. It is turned on only immediately before Experiment 10, the one experiment that needs it, and restored immediately afterward at teardown; there is no reason to carry the extra log volume and rate-limit change through eight unrelated experiments first.

## Build and verify each half

On Chassis A:

```bash
$ sudo ovs-vsctl add-br br-int -- set Bridge br-int fail_mode=secure protocols=OpenFlow15
$ sudo ip netns add ns-a
$ sudo ip link add a-ns type veth peer name a-br
$ sudo ip link set a-ns netns ns-a
$ sudo sysctl -qw net.ipv6.conf.a-br.disable_ipv6=1
$ sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ip netns exec ns-a ip link set lo up
$ sudo ip netns exec ns-a ip link set a-ns address 00:00:00:00:00:0a
$ sudo ip netns exec ns-a ip addr add 10.0.0.10/24 dev a-ns
$ sudo ip netns exec ns-a ip link set a-ns up
$ sudo ovs-vsctl add-port br-int a-br -- set Interface a-br ofport_request=1
$ sudo ip link set a-br up
$ sudo ovs-vsctl add-port br-int gnv0 -- set Interface gnv0 type=geneve options:remote_ip=10.99.99.249 options:key=42 ofport_request=10
$ sudo ip netns exec ns-a ip neigh replace 10.0.0.20 lladdr 00:00:00:00:00:0b dev a-ns nud permanent
```

On Chassis B:

```bash
$ sudo ovs-vsctl add-br br-int -- set Bridge br-int fail_mode=secure protocols=OpenFlow15
$ sudo ip netns add ns-b
$ sudo ip link add b-ns type veth peer name b-br
$ sudo ip link set b-ns netns ns-b
$ sudo sysctl -qw net.ipv6.conf.b-br.disable_ipv6=1
$ sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ip netns exec ns-b ip link set lo up
$ sudo ip netns exec ns-b ip link set b-ns address 00:00:00:00:00:0b
$ sudo ip netns exec ns-b ip addr add 10.0.0.20/24 dev b-ns
$ sudo ip netns exec ns-b ip link set b-ns up
$ sudo ovs-vsctl add-port br-int b-br -- set Interface b-br ofport_request=1
$ sudo ip link set b-br up
$ sudo ovs-vsctl add-port br-int gnv0 -- set Interface gnv0 type=geneve options:remote_ip=10.99.99.250 options:key=42 ofport_request=10
$ sudo ip netns exec ns-b ip neigh replace 10.0.0.10 lladdr 00:00:00:00:00:0a dev b-ns nud permanent
```

Verify the same invariants on both hosts:

```bash
$ sudo ovs-vsctl get Bridge br-int fail_mode
secure
$ sudo ovs-vsctl get Bridge br-int protocols
[OpenFlow15]
$ sudo ovs-vsctl get Bridge br-int controller
[]
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int
OFPST_FLOW reply (OF1.5) (xid=0x2):
```

Chassis A mapping:

```bash
$ sudo ovs-appctl dpif/show
system@ovs-system: hit:0 missed:0
  br-int:
    a-br 1/2: (system)
    br-int 65534/1: (internal)
    gnv0 10/3: (geneve: key=42, remote_ip=10.99.99.249)
$ sudo ovs-appctl dpctl/show
system@ovs-system:
  lookups: hit:0 missed:0 lost:0
  flows: 0
  masks: hit:0 total:0 hit/pkt:0.00
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
  port 1: br-int (internal)
  port 2: a-br
  port 3: genev_sys_6081 (geneve: packet_type=ptap)
```

Chassis B mapping:

```bash
$ sudo ovs-appctl dpif/show
system@ovs-system: hit:0 missed:0
  br-int:
    b-br 1/2: (system)
    br-int 65534/1: (internal)
    gnv0 10/3: (geneve: key=42, remote_ip=10.99.99.250)
$ sudo ovs-appctl dpctl/show
system@ovs-system:
  lookups: hit:0 missed:0 lost:0
  flows: 0
  masks: hit:0 total:0 hit/pkt:0.00
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
  port 1: br-int (internal)
  port 2: b-br
  port 3: genev_sys_6081 (geneve: packet_type=ptap)
```

Both chassis show the same numeric shape. OpenFlow port 1 maps to datapath port 2; OpenFlow `gnv0` port 10 maps to the shared datapath device `genev_sys_6081`, datapath port 3, in this run. Treat every ODP number in this document as dynamic; only the OpenFlow port numbers, 1 and 10, are pinned invariants.

Before reading any datapath key dump later in this lab, learn the value-and-mask notation OVS uses there, because it is easy to misread on first sight:

| Printed field | Meaning |
|---|---|
| `ipv4(src=0.0.0.0/0.0.0.0)` | a displayed value paired with an all-zero match mask; the cached entry does not actually depend on the source address |
| `ct_state(0x21/0x23)` | only the state bits selected by mask `0x23` are significant to this cached match |
| `ct_zone(0/0)` | the cached match does not distinguish by zone through this key field at all |

A printed value with an all-zero mask is not proof that the cached flow depends on that value. Experiment 9 and Experiment 10 both rely on this notation to avoid a common misreading.

Every multi-rule pipeline below is installed with an OpenFlow bundle and includes explicit miss drops.

## Experiment 1: whole-register load

Question: can Chassis A write a scalar and consume it in a later table?

Prediction: table 10 matches 1 and emits a Geneve tunnel action. This is simulation, not proof of wire traffic.

State walk: fresh local ingress has zeroed registers; table 0 writes 1; immediate `resubmit` carries that value to table 10; table 10 chooses OpenFlow port 10; translation constructs a fixed-key Geneve datapath action on this run's datapath port 3.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23010001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)
cookie=0x23010002,table=0,priority=0 actions=drop
cookie=0x23010003,table=10,priority=100,ip,reg0=0x1 actions=output:10
cookie=0x23010004,table=10,priority=0 actions=drop
EOF
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x23010001, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=set_field:0x1->reg0,resubmit(,10)
 cookie=0x23010002, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
 cookie=0x23010003, duration=0.006s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0x1 actions=output:10
 cookie=0x23010004, duration=0.006s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100, cookie 0x23010001
    set_field:0x1->reg0
    resubmit(,10)
10. ip,reg0=0x1, priority 100, cookie 0x23010003
    output:10
     -> output to kernel tunnel

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_ecn=0,nw_frag=no
Datapath actions: set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

OpenFlow 1.5 canonicalized `load` to `set_field`, exactly as Lab 22 explained. The final translation state has `reg0=1`; the megaflow and final datapath action have no direct numbered-register field at all. The concrete action carries VNI `0x2a`, that is, decimal 42, destination 10.99.99.249, UDP destination 6081, and datapath output 3.

Evidence type: complete `ofproto/trace` simulation. A table-10 miss, a final register value other than 1, or absence of the full tunnel datapath action would disprove the prediction.

## Experiment 2: independent bits and a range

Question: can three subfield writes coexist?

Prediction: bits 0 and 1 plus value 5 in bits 4 through 7 produce `0x53`.

State walk: three immediate writes update nonconflicting slices of the same logical field; table 10 compares the completed scalar; translation then emits the configured tunnel action.

Maskability governs matches. Writable subfields and action semantics govern these partial writes; Lab 22, Experiment 2 and Experiment 3, establishes why these are two separate capabilities rather than one.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23020001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],load:0x1->NXM_NX_REG0[1],load:0x5->NXM_NX_REG0[4..7],resubmit(,10)
cookie=0x23020002,table=0,priority=0 actions=drop
cookie=0x23020003,table=10,priority=100,ip,reg0=0x53 actions=output:10
cookie=0x23020004,table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100, cookie 0x23020001
    set_field:0x1/0x1->reg0
    set_field:0x2/0x2->reg0
    set_field:0x50/0xf0->reg0
    resubmit(,10)
10. ip,reg0=0x53, priority 100, cookie 0x23020003
    output:10
     -> output to kernel tunnel

Final flow: icmp,reg0=0x53,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_ecn=0,nw_frag=no
Datapath actions: set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

`0x53` in binary is `0101 0011`: bit 0 and bit 1 both set, and bits 4 through 7 holding `0101`, which is 5. All three writes coexist because each targets a disjoint slice.

Evidence type: complete `ofproto/trace` simulation. A final value other than `0x53`, a table-10 miss, or a different final datapath action would disprove the prediction.

## Experiment 3: a local-origin decision flag

Question: can table 0 classify local versus tunnel ingress for a later policy table to consume?

Prediction: local ingress sets bit 0 and uses the tunnel egress. Tunnel ingress, tested with the masked clear-bit rule, would use the local egress instead.

State walk: table 0 distinguishes the two OpenFlow ingress ports; only local port 1 writes the origin bit; table 10 tests only that bit, with a mask, and chooses the local or tunnel egress role accordingly.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23030001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
cookie=0x23030002,table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
cookie=0x23030003,table=0,priority=0 actions=drop
cookie=0x23030004,table=10,priority=100,ip,reg0=0x1/0x1 actions=output:10
cookie=0x23030005,table=10,priority=100,ip,reg0=0/0x1 actions=output:1
cookie=0x23030006,table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100, cookie 0x23030001
    set_field:0x1/0x1->reg0
    resubmit(,10)
10. ip,reg0=0x1/0x1, priority 100, cookie 0x23030004
    output:10
     -> output to kernel tunnel

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_ecn=0,nw_frag=no
Datapath actions: set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

The shared flag uses masked matches from its very first use in this lab, unlike Lab 22's Experiment 3, which deliberately starts with an exact match to demonstrate the trap before introducing the masked form. Here the masked form is used immediately, because the trap has already been taught. OVS masks use 1 for compare and 0 for ignore, the opposite of Cisco ACL wildcard polarity, documented in the "OpenFlow 1.2" section of `lib/meta-flow.xml` while explaining the `hasmask` bit of the OXM TLV header: "A 1-bit in the mask indicates that the corresponding bit in the value should be matched and a 0-bit that it should be ignored."

Evidence type: complete local-ingress `ofproto/trace` simulation. Failure to select the set-bit rule, or absence of the tunnel datapath action, would disprove the demonstrated half; Experiment 5 supplies live evidence for the tunnel-ingress clear-bit half using real cross-chassis traffic.

## Experiment 4: a conntrack continuation freezes and restores the register

Question: does the local-origin bit survive the continuation created by `ct(table=20)`?

Prediction: the resumed tracked branch still has `reg0=1` and matches the local-new rule.

State walk: table 0 writes the origin bit; table 10 invokes `ct(table=20,zone=1001)` and freezes continuation metadata; `--ct-next trk,new` supplies the simulated conntrack lookup result to the trace tool; thaw restores the raw register bank; table 20 observes bit 0 and the inline commit action appears in the final datapath actions.

This trace explicitly supplies `trk,new` with `--ct-next`; it does not consult live conntrack state, and you should read the two-section output below as two halves of one continuous story: the first section is the original pass, up to the point where it forks off toward conntrack; the second section is the resumed pass, picking up after a simulated conntrack lookup handed back a result. The source checkpoint reserves size-compatible storage for the raw register bytes in `struct frozen_metadata` in `ofproto/ofproto-dpif-rid.h`, which declares `uint64_t regs[FLOW_N_XREGS]`, and thaw restores it through the call to `frozen_metadata_to_flow()` inside `xlate_actions()` in `ofproto/ofproto-dpif-xlate.c`, at the point the surrounding comment there calls "Restore pipeline metadata." That storage is a raw byte-compatible copy, confirmed by the plain `memcpy` calls inside `frozen_metadata_from_flow()` and `frozen_metadata_to_flow()`, the pair of inline helpers that sit immediately below the `struct frozen_metadata` declaration in the same header; it is not a semantic statement that OVS logically repacks sixteen registers into eight xregs for this purpose, the storage size simply happens to match.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23040001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
cookie=0x23040002,table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
cookie=0x23040003,table=0,priority=0 actions=drop
cookie=0x23040004,table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1001)
cookie=0x23040005,table=10,priority=0 actions=drop
cookie=0x23040006,table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
cookie=0x23040007,table=20,priority=110,ip,ct_state=+new+trk,reg0=0x1/0x1 actions=ct(commit,zone=1001),resubmit(,30)
cookie=0x23040008,table=20,priority=100,ip,ct_state=+inv+trk actions=drop
cookie=0x23040009,table=20,priority=0 actions=drop
cookie=0x2304000a,table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
cookie=0x2304000b,table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
cookie=0x2304000c,table=30,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8" --ct-next trk,new
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100, cookie 0x23040001
    set_field:0x1/0x1->reg0
    resubmit(,10)
10. ct_state=-trk,ip, priority 100, cookie 0x23040004
    ct(table=20,zone=1001)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(zone=1001),recirc(0x26)

===============================================================================
recirc(0x26) - resume conntrack with ct_state=new|trk
===============================================================================

Flow: recirc_id=0x26,ct_state=new|trk,ct_zone=1001,eth,icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
    thaw
        Resuming from table 20
20. ct_state=+new+trk,ip,reg0=0x1/0x1, priority 110, cookie 0x23040007
    ct(commit,zone=1001)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,30)
30. ip,dl_dst=00:00:00:00:00:0b, priority 100, cookie 0x2304000a
    output:10
     -> output to kernel tunnel

Final flow: recirc_id=0x26,eth,icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0x26,ct_state=+new-est+trk,eth,ip,in_port=1,dl_dst=00:00:00:00:00:0b,nw_ecn=0,nw_frag=no
Datapath actions: ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

Read the two sections as one story. The original pass reaches table 10, matches the untracked rule, and forks: `ct(zone=1001)` sends a clone toward conntrack processing while this pass ends in a drop, because the original packet's job was only to trigger that fork. The second section, headed `recirc(0x26)`, is the resumed pass: it begins already carrying `ct_state=new|trk` and, critically, still carrying `reg0=0x1`, exactly as it held before the fork. `thaw` is OVS's own word in this trace for the restoration step: table 20 in the resumed pass reads that thawed `reg0=0x1` alongside the new conntrack state and selects the local-new commit rule.

`recirc_id` is allocated at runtime; treat the exact value as dynamic, and treat only zero versus nonzero as the useful distinction between an original pass and a resumed one. Do not generalize this freeze-and-thaw behavior to every spelling of `ct()`: the inline `ct(commit,zone=1001)` executed inside the resumed pass has no continuation table of its own and creates no further trace section, because it does not fork off a second pass, it commits and continues in the same pass.

Evidence type: complete two-section `ofproto/trace` simulation with an explicit synthetic conntrack result. A resumed `reg0` value of zero, selection of the clear-bit rule instead, or omission of `ct(commit,zone=1001)` from the final actions, would disprove the prediction.

## Experiment 5: remote fresh state and fixed VNI

Question: after a sender sets bit 0 and sends through plain fixed-key Geneve, what does the receiving chassis's own pipeline see?

Prediction: on each chassis, the local-origin rule counts two packets and the tunnel-ingress rule counts two packets with bit 0 clear. VNI 42 remains visible in the tunnel key on the receiving side.

State walk: each host classifies its own veth ingress and writes bit 0; fixed-key Geneve transmits the frame and tunnel fields; decapsulation creates fresh remote ingress on OpenFlow port 10; that pipeline begins with zeroed numbered registers, exactly like any other fresh ordinary ingress, and selects the clear-bit rule; synchronized counters on both chassis attribute both packets in each direction.

Install the same ingress roles on both chassis, with destination-to-egress mapping reversed so each chassis sends toward its remote peer and receives from it. On Chassis A:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23050001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
cookie=0x23050002,table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
cookie=0x23050003,table=0,priority=0 actions=drop
cookie=0x23050004,table=10,priority=100,ip,reg0=0x1/0x1 actions=resubmit(,20)
cookie=0x23050005,table=10,priority=90,ip,reg0=0/0x1 actions=resubmit(,20)
cookie=0x23050006,table=10,priority=0 actions=drop
cookie=0x23050007,table=20,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
cookie=0x23050008,table=20,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
cookie=0x23050009,table=20,priority=0 actions=drop
EOF
```

On Chassis B:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23050001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
cookie=0x23050002,table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
cookie=0x23050003,table=0,priority=0 actions=drop
cookie=0x23050004,table=10,priority=100,ip,reg0=0x1/0x1 actions=resubmit(,20)
cookie=0x23050005,table=10,priority=90,ip,reg0=0/0x1 actions=resubmit(,20)
cookie=0x23050006,table=10,priority=0 actions=drop
cookie=0x23050007,table=20,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:1
cookie=0x23050008,table=20,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:10
cookie=0x23050009,table=20,priority=0 actions=drop
EOF
```

Delete old datapath entries on both dedicated hosts, send exactly two pings from A, then synchronize both revalidators. Both hosts genuinely means both: Experiment 6 measures what happens when only one side is cleared, and the answer is that the experiment can silently produce the wrong result.

Chassis B first:

```bash
$ sudo ovs-appctl dpctl/del-flows
```

Then Chassis A:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ip netns exec ns-a ip neigh show dev a-ns
10.0.0.20 lladdr 00:00:00:00:00:0b PERMANENT
$ sudo ip netns exec ns-a ping -c 2 -W 1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=1.53 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=0.315 ms

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1002ms
rtt min/avg/max/mdev = 0.315/0.923/1.531/0.608 ms
```

Both chassis, synchronized:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x23050004, duration=14.538s, table=10, n_packets=2, n_bytes=196, idle_age=5, priority=100,ip,reg0=0x1/0x1 actions=resubmit(,20)
 cookie=0x23050005, duration=14.538s, table=10, n_packets=2, n_bytes=196, idle_age=5, priority=90,ip,reg0=0/0x1 actions=resubmit(,20)
 cookie=0x23050006, duration=14.538s, table=10, n_packets=0, n_bytes=0, idle_age=14, priority=0 actions=drop
```

That is Chassis A's table 10. Chassis B's table 10, read at the same moment, shows the identical shape:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x23050004, duration=12.036s, table=10, n_packets=2, n_bytes=196, idle_age=5, priority=100,ip,reg0=0x1/0x1 actions=resubmit(,20)
 cookie=0x23050005, duration=12.036s, table=10, n_packets=2, n_bytes=196, idle_age=5, priority=90,ip,reg0=0/0x1 actions=resubmit(,20)
 cookie=0x23050006, duration=12.036s, table=10, n_packets=0, n_bytes=0, idle_age=12, priority=0 actions=drop
```

On Chassis A, the two ICMP echo requests entered locally on port 1 and set bit 0, matching the set-bit rule; the two echo replies arrived through the tunnel on port 10 with a fresh zero register, matching the clear-bit rule. On Chassis B, the roles are exactly reversed: the two echo replies are its own local traffic and set bit 0 there, while the two echo requests arrive through the tunnel with a fresh zero register on Chassis B's independent pipeline. Each chassis computed `reg0` entirely on its own; nothing about Chassis A's `reg0` value informed Chassis B's.

Chassis B's tunnel-ingress datapath entry corroborates this:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | grep 'in_port(genev_sys_6081)'
ufid:69c24faf-e98e-45d4-8677-5e5a44e2cab3, recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:9.536s, dp:ovs, actions:b-br
```

This cached entry reports one packet hit, not two, even though the synchronized OpenFlow rule above reports two. That is not a discrepancy: the first request created the cache entry through a slow-path miss and was credited directly during that translation, exactly as Lab 22, Experiment 4, explained; only the second request hit the already-installed cached entry. The decoded key carries VNI `0x2a`, that is, decimal 42; no numbered register appears anywhere in it.

Evidence type: bidirectional live ping, synchronized OpenFlow counters read on both chassis, and a full Chassis B tunnel-ingress datapath entry. Packet loss, any local or remote selected-rule total other than 2 after both waits, loss of VNI `0x2a` from the decoded key, or a direct numbered-register key field, would disprove the prediction.

## Experiment 6: mapped Geneve TLV negative and positive control

The source explains why Experiment 4 and Experiment 5 differ so sharply in outcome. `struct frozen_metadata` in `ofproto/ofproto-dpif-rid.h` reserves the same total byte count as the register bank and copies raw bytes into and out of that opaque storage. That mechanism only ever operates within one chassis's own translation, across a recirculation; it has no wire representation and never crosses a tunnel. For a tunnel, xlate instead prepares a datapath tunnel action: `tun_key_to_attr()` in `lib/odp-util.c` encodes the datapath attributes, including a call to `nl_msg_put_be64()` that writes `tun_id` as a 64-bit value under `OVS_TUNNEL_KEY_ATTR_ID`, and the selected datapath builds the actual Geneve headers on the wire. The receiver decapsulates and supplies decoded tunnel metadata to its own fresh pipeline; that fresh pipeline's own working register storage follows the same zero-initialization path as any other fresh ordinary ingress.

Question: if the sender sets `reg0=0x12345678`, does it cross automatically, and can an explicit mapped copy cross instead?

Prediction: without the copy, the receiver's zero rule counts the packet. With the copy, the receiver matches the received TLV, moves it into new local `reg0`, and the `0x12345678` rule counts the packet instead.

State walk: both hosts first map one agreed Geneve option to `tun_metadata0`; the negative sender writes only `reg0`, so remote fresh ingress sees zero exactly as Experiment 5 already established; the positive sender explicitly copies `reg0` into the mapped tunnel metadata field before tunnel output; the receiver matches the decoded option bytes and explicitly moves them into a new receiver-local `reg0` before table 10 runs.

Install the identical lab-only mapping on both bridges:

```bash
$ sudo ovs-ofctl -O OpenFlow15 add-tlv-map br-int "{class=0xffff,type=0x80,len=4}->tun_metadata0"
$ sudo ovs-ofctl -O OpenFlow15 dump-tlv-map br-int
NXT_TLV_TABLE_REPLY (OF1.5) (xid=0x2):
 max option space=256 max fields=64
 allocated option space=4

 mapping table:
  class  type  length  match field
 ------  ----  ------  --------------
 0xffff  0x80       4  tun_metadata0
```

On Chassis B, distinguish an explicitly received option from the fallback, and reconstruct local `reg0` only on the positive path:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23060001,table=0,priority=200,ip,in_port=10,tun_metadata0=0x12345678 actions=move:tun_metadata0[0..31]->NXM_NX_REG0[],resubmit(,10)
cookie=0x23060002,table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
cookie=0x23060003,table=0,priority=0 actions=drop
cookie=0x23060004,table=10,priority=200,ip,reg0=0x12345678 actions=drop
cookie=0x23060005,table=10,priority=100,ip,reg0=0 actions=drop
cookie=0x23060006,table=10,priority=0 actions=drop
EOF
```

Negative phase. Clear both datapath caches before sending, not just the sender's. The reason is measured at the end of this experiment, and it is the difference between a result you can trust and one that quietly lies to you.

On Chassis B, the receiver, clear the cache:

```bash
$ sudo ovs-appctl dpctl/del-flows
```

Then on Chassis A, set only the register, with no `tun_metadata0` action at all.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23060011,table=0,priority=100,ip,in_port=1 actions=load:0x12345678->NXM_NX_REG0[],output:10
cookie=0x23060012,table=0,priority=0 actions=drop
EOF
$ sudo ovs-appctl dpctl/del-flows
```

Capture the raw underlay bytes for this phase before sending the packet, so the negative control has direct wire evidence, not only a receiver-side rule count. Run this on Chassis B, listening for Geneve's destination port on the underlay interface, backgrounded so it captures the packet the next command sends from Chassis A:

```bash
$ sudo timeout 8 tcpdump -nn -vv -XX -c 1 -i ens36 'udp dst port 6081' >/tmp/lab23_geneve_wire_negative.raw 2>&1 &
$ sleep 0.5
```

On Chassis A:

```bash
$ sudo ip netns exec ns-a ping -c 1 -W 1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.

--- 10.0.0.20 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
```

The failed ping is expected: both receiver rules on Chassis B deliberately drop after counting, so success or failure of the ping itself is not the evidence here, only which rule counted the packet and what the wire actually carried. Back on Chassis B, wait for the backgrounded capture and read it:

```bash
$ wait
$ cat /tmp/lab23_geneve_wire_negative.raw
tcpdump: listening on ens36, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:09:13.997592 IP (tos 0x0, ttl 64, id 15654, offset 0, flags [DF], proto UDP (17), length 134)
    10.99.99.250.13781 > 10.99.99.249.6081: [no cksum] Geneve, Flags [none], vni 0x2a
	IP (tos 0x0, ttl 64, id 47280, offset 0, flags [DF], proto ICMP (1), length 84)
    10.0.0.10 > 10.0.0.20: ICMP echo request, id 826, seq 1, length 64
	0x0000:  000c 29a8 409b 000c 299d fe1f 0800 4500  ..).@...).....E.
	0x0010:  0086 3d26 4000 4011 2088 0a63 63fa 0a63  ..=&@.@....cc..c
	0x0020:  63f9 35d5 17c1 0072 0000 0000 6558 0000  c.5....r....eX..
	0x0030:  2a00 0000 0000 000b 0000 0000 000a 0800  *...............
	0x0040:  4500 0054 b8b0 4000 4001 6ddb 0a00 000a  E..T..@.@.m.....
	0x0050:  0a00 0014 0800 d924 033a 0001 8a38 776a  .......$.:...8wj
	0x0060:  0000 0000 5b2a 0000 0000 0000 1011 1213  ....[*..........
	0x0070:  1415 1617 1819 1a1b 1c1d 1e1f 2021 2223  .............!"#
	0x0080:  2425 2627 2829 2a2b 2c2d 2e2f 3031 3233  $%&'()*+,-./0123
	0x0090:  3435 3637                                4567
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x23060004, duration=29.068s, table=10, n_packets=0, n_bytes=0, idle_age=29, priority=200,ip,reg0=0x12345678 actions=drop
 cookie=0x23060005, duration=29.068s, table=10, n_packets=1, n_bytes=98, idle_age=13, priority=100,ip,reg0=0 actions=drop
 cookie=0x23060006, duration=29.068s, table=10, n_packets=0, n_bytes=0, idle_age=29, priority=0 actions=drop
```

The raw underlay capture is direct wire evidence for the negative control, not only an inference from a receiver-side counter. `tcpdump` decodes `Geneve, Flags [none], vni 0x2a` with no options list at all, and the bytes at offset `0x0030` confirm it: `2a00 0000` is the VNI field with its flags byte, and the very next byte begins the inner Ethernet frame's payload, with nothing between them. Setting the sender's register alone produced a Geneve header with a VNI and nothing else; there is no option TLV on the wire to decode, because none was requested. The receiving zero rule counted the packet, consistent with that absence: nothing on the wire carried `0x12345678`.

Positive phase. Clear the receiver's cache again first, on Chassis B:

```bash
$ sudo ovs-appctl dpctl/del-flows
```

Then on Chassis A, copy the register explicitly into the mapped field before tunnel output.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23060021,table=0,priority=100,ip,in_port=1 actions=load:0x12345678->NXM_NX_REG0[],move:NXM_NX_REG0[]->tun_metadata0[0..31],output:10
cookie=0x23060022,table=0,priority=0 actions=drop
EOF
$ sudo ovs-appctl dpctl/del-flows
```

Capture the raw underlay bytes for this phase too, the positive symmetric counterpart to the negative phase's capture above. On Chassis B:

```bash
$ sudo timeout 8 tcpdump -nn -vv -XX -c 1 -i ens36 'udp dst port 6081' >/tmp/lab23_geneve_wire_positive.raw 2>&1 &
$ sleep 0.5
```

On Chassis A:

```bash
$ sudo ip netns exec ns-a ping -c 1 -W 1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.

--- 10.0.0.20 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
```

Back on Chassis B:

```bash
$ wait
$ cat /tmp/lab23_geneve_wire_positive.raw
tcpdump: listening on ens36, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:09:43.566964 IP (tos 0x0, ttl 64, id 21878, offset 0, flags [DF], proto UDP (17), length 142)
    10.99.99.250.13781 > 10.99.99.249.6081: [no cksum] Geneve, Flags [C], vni 0x2a, options [class Experimental (0xffff) type 0x80(C) len 8 data 12345678]
	IP (tos 0x0, ttl 64, id 50320, offset 0, flags [DF], proto ICMP (1), length 84)
    10.0.0.10 > 10.0.0.20: ICMP echo request, id 55609, seq 1, length 64
	0x0000:  000c 29a8 409b 000c 299d fe1f 0800 4500  ..).@...).....E.
	0x0010:  008e 5576 4000 4011 0830 0a63 63fa 0a63  ..Uv@.@..0.cc..c
	0x0020:  63f9 35d5 17c1 007a 0000 0240 6558 0000  c.5....z...@eX..
	0x0030:  2a00 ffff 8001 1234 5678 0000 0000 000b  *......4Vx......
	0x0040:  0000 0000 000a 0800 4500 0054 c490 4000  ........E..T..@.
	0x0050:  4001 61fb 0a00 000a 0a00 0014 0800 3873  @.a...........8s
	0x0060:  d939 0001 a738 776a 0000 0000 00dc 0800  .9...8wj........
	0x0070:  0000 0000 1011 1213 1415 1617 1819 1a1b  ................
	0x0080:  1c1d 1e1f 2021 2223 2425 2627 2829 2a2b  .....!"#$%&'()*+
	0x0090:  2c2d 2e2f 3031 3233 3435 3637            ,-./01234567
1 packet captured
1 packet received by filter
0 packets dropped by kernel
```

This is the direct wire counterpart to the decoded key read later in this experiment. `tcpdump` decodes `Geneve, Flags [C], vni 0x2a, options [class Experimental (0xffff) type 0x80(C) len 8 data 12345678]`, and the bytes at offset `0x0030` confirm every field of that decode: `2a00` is the VNI plus flags, `ffff` is the option class, `8001` packs the option type and its four-byte length, and `1234 5678` is the value itself, sitting on the wire exactly where the sender's `move` action placed it. Compare this against the negative phase's capture above: the only structural difference between the two captures is the presence of these eight additional option bytes, which is exactly the one thing the positive phase's pipeline added.

Now the reason both caches had to be cleared, because this is worth seeing rather than being told.

Run the same transition again, but flush only the sender as you might reasonably assume is enough, and read the receiver's counters:

```bash
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x23060001, duration=17.215s, table=0, n_packets=0, n_bytes=0, idle_age=17, priority=200,ip,tun_metadata0=0x12345678,in_port=10 actions=move:NXM_NX_TUN_METADATA0[0..31]->NXM_NX_REG0[],resubmit(,10)
 cookie=0x23060002, duration=17.215s, table=0, n_packets=2, n_bytes=196, idle_age=6, priority=100,ip,in_port=10 actions=resubmit(,10)
 cookie=0x23060003, duration=17.215s, table=0, n_packets=0, n_bytes=0, idle_age=17, priority=0 actions=drop
 cookie=0x23060004, duration=17.215s, table=10, n_packets=0, n_bytes=0, idle_age=17, priority=200,ip,reg0=0x12345678 actions=drop
 cookie=0x23060005, duration=17.215s, table=10, n_packets=2, n_bytes=196, idle_age=6, priority=100,ip,reg0=0 actions=drop
 cookie=0x23060006, duration=17.215s, table=10, n_packets=0, n_bytes=0, idle_age=17, priority=0 actions=drop
```

The mapped rule sits at `idle_age=17`, meaning it has not matched anything for seventeen seconds, while the unmapped fall-through has just absorbed two packets at `idle_age=6`. The option was on the wire. The receiver ignored it.

The cause is in the receiver's datapath cache. Ask what the cached entry installed during the negative phase actually matches on:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | grep -c 'tun_metadata0'
0
```

Zero. The cached entry does not mention the option at all, because during the negative phase no packet carried one and translation had no reason to make the cache sensitive to it. A packet that does carry the option therefore matches the same cached entry and is handled by the same cached actions, which send it down the path that ignores the TLV. The OpenFlow table on the receiver was correct the whole time; it simply was not consulted.

There is a second reason this trap is nastier than it looks. Cached entries age out. Leave enough time between the two phases and the stale entry expires on its own, the next packet misses the cache, translation runs again, and the experiment appears to work. So the same procedure passes or fails depending on how fast you type. That is the worst kind of test: one whose result depends on something the procedure does not control and does not mention.

Deleting datapath flows on both chassis before each phase removes the dependency. Skipping it on one side does not reliably fail, which is exactly why it is dangerous.

Now clear the receiver's cache and send one more ping from Chassis A to prove the fix. Chassis B now shows one packet matched on the mapped path:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int table=0
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x23060001, duration=36.077s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,tun_metadata0=0x12345678,in_port=10 actions=move:NXM_NX_TUN_METADATA0[0..31]->NXM_NX_REG0[],resubmit(,10)
 cookie=0x23060002, duration=36.077s, table=0, n_packets=2, n_bytes=196, idle_age=25, priority=100,ip,in_port=10 actions=resubmit(,10)
 cookie=0x23060003, duration=36.077s, table=0, n_packets=0, n_bytes=0, idle_age=36, priority=0 actions=drop
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x23060004, duration=36.097s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,reg0=0x12345678 actions=drop
 cookie=0x23060005, duration=36.097s, table=10, n_packets=2, n_bytes=196, idle_age=25, priority=100,ip,reg0=0 actions=drop
 cookie=0x23060006, duration=36.097s, table=10, n_packets=0, n_bytes=0, idle_age=36, priority=0 actions=drop
$ sudo ovs-appctl dpctl/dump-flows -m
ufid:6c8cd212-0f3e-41e3-b695-0dda0a62dca3, recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,geneve({class=0xffff,type=0x80,len=4,0x12345678}),flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:drop
```

The `geneve` key with its full option structure, `class=0xffff,type=0x80,len=4,0x12345678`, is direct runtime evidence that this exact class, type, and four-byte value crossed the wire. The receiver then explicitly constructed new local register state from those received bytes; the sender's original register was never itself transported, only the bytes the sender chose to copy into the mapped field.

Evidence type: one live packet in each control phase, synchronized receiver counters, and a full received datapath tunnel key for the positive control. A nonzero receiver register in the negative phase, failure of the mapped match and reconstructed register in the positive phase, or absence of the exact option bytes from the datapath key, would disprove the prediction.

Remove experiment flows and the TLV mapping on both hosts before continuing. Do not delete the mapping while any installed flow still references `tun_metadata0`: remove those flows first, wait for the revalidator to finish acting on their removal, and clear the datapath cache so no cached entry still depends on the mapped field either. Only then delete the mapping itself.

On Chassis A:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-ofctl -O OpenFlow15 del-tlv-map br-int
$ sudo ovs-ofctl -O OpenFlow15 dump-tlv-map br-int
NXT_TLV_TABLE_REPLY (OF1.5) (xid=0x2):
 max option space=256 max fields=64
 allocated option space=0

 mapping table:
  class  type  length  match field
 ------  ----  ------  --------------
```

On Chassis B:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-ofctl -O OpenFlow15 del-tlv-map br-int
$ sudo ovs-ofctl -O OpenFlow15 dump-tlv-map br-int
NXT_TLV_TABLE_REPLY (OF1.5) (xid=0x2):
 max option space=256 max fields=64
 allocated option space=0

 mapping table:
  class  type  length  match field
 ------  ----  ------  --------------
```

Both hosts report a clean deletion, with `allocated option space` back to 0 and an empty mapping table. A prior independent assessment of an earlier version of this material reported `del-tlv-map` returning `NXTTMFC_INVALID_TLV_DEL` in this exact spot; this replay's own explanation is that the earlier attempt deleted the mapping while a flow, or a cached datapath entry produced from one, still referenced `tun_metadata0`. Removing the referencing flow, waiting for the revalidator, and clearing the datapath cache before the deletion, in that order, is what produces the clean result shown here on both chassis.

## Experiment 7: several flags in one register

Question: can local-origin classification and TCP-port-80 classification coexist in the same register?

Prediction: the realistic SYN trace ends with `reg0=3`; the ICMP trace ends with `reg0=1`.

State walk: table 0 owns the local-origin bit; table 5 independently owns the TCP-80 bit; table 10 reads the combined mask; table 20 chooses the tunnel egress by destination MAC. ICMP bypasses the TCP writer entirely and retains only the origin bit.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23070001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,5)
cookie=0x23070002,table=0,priority=100,ip,in_port=10 actions=resubmit(,5)
cookie=0x23070003,table=0,priority=0 actions=drop
cookie=0x23070004,table=5,priority=100,tcp,tp_dst=80 actions=load:0x1->NXM_NX_REG0[1],resubmit(,10)
cookie=0x23070005,table=5,priority=90,ip actions=resubmit(,10)
cookie=0x23070006,table=5,priority=0 actions=drop
cookie=0x23070007,table=10,priority=100,ip,reg0=0x2/0x2 actions=resubmit(,20)
cookie=0x23070008,table=10,priority=90,ip actions=resubmit(,20)
cookie=0x23070009,table=10,priority=0 actions=drop
cookie=0x2307000a,table=20,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
cookie=0x2307000b,table=20,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
cookie=0x2307000c,table=20,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,tcp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,tcp_src=40000,tcp_dst=80,tcp_flags=2"
Flow: tcp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,tp_src=40000,tp_dst=80,tcp_flags=syn

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100, cookie 0x23070001
    set_field:0x1/0x1->reg0
    resubmit(,5)
 5. tcp,tp_dst=80, priority 100, cookie 0x23070004
    set_field:0x2/0x2->reg0
    resubmit(,10)
10. ip,reg0=0x2/0x2, priority 100, cookie 0x23070007
    resubmit(,20)
20. ip,dl_dst=00:00:00:00:00:0b, priority 100, cookie 0x2307000a
    output:10
     -> output to kernel tunnel

Final flow: tcp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,tp_src=40000,tp_dst=80,tcp_flags=syn
Megaflow: recirc_id=0,eth,tcp,in_port=1,dl_dst=00:00:00:00:00:0b,nw_ecn=0,nw_frag=no,tp_dst=80
Datapath actions: set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100, cookie 0x23070001
    set_field:0x1/0x1->reg0
    resubmit(,5)
 5. ip, priority 90, cookie 0x23070005
    resubmit(,10)
10. ip, priority 90, cookie 0x23070008
    resubmit(,20)
20. ip,dl_dst=00:00:00:00:00:0b, priority 100, cookie 0x2307000a
    output:10
     -> output to kernel tunnel

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,icmp,in_port=1,dl_dst=00:00:00:00:00:0b,nw_ecn=0,nw_frag=no
Datapath actions: set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

The mask `0x2` tests only bit 1. Register values in production pipelines can also represent scalar identifiers, copied ports, zone numbers, hashes, or other derived values; a register is not inherently a row of independent flags, that is simply the pattern this and Lab 22's Experiment 5 chose to demonstrate because it is the pattern most likely to trip up a beginner who has not seen it before.

Evidence type: complete realistic TCP SYN and ICMP `ofproto/trace` simulations. A TCP value other than 3, an ICMP value other than 1, or an incomplete tunnel datapath action, would disprove the prediction.

## Experiment 8: register-driven distributed firewall

Question: can each chassis compute its own local-origin state independently, and use that to enforce an asymmetric stateful policy across the tunnel?

Prediction: A-originated ICMP succeeds. B-originated unsolicited ICMP fails at Chassis A. Chassis A stores only A's own connection in zone 1001; Chassis B stores A's permitted connection and B's own attempted connection in zone 2001, the latter as one entry rather than one per packet.

State walk: each host marks its own local ingress, runs its own zone-specific conntrack lookup, and thaws into table 20; established traffic is admitted on both chassis; Chassis A commits only its own locally originated new traffic; Chassis B additionally permits new tunnel-origin ICMP, admitting inbound service traffic that Chassis A would not accept in the other direction. Exact zone flushes and datapath-flow deletion isolate this run from any earlier experiment's state.

Install Chassis A atomically:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23080001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
cookie=0x23080002,table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
cookie=0x23080003,table=0,priority=0 actions=drop
cookie=0x23080004,table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1001)
cookie=0x23080005,table=10,priority=0 actions=drop
cookie=0x23080006,table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
cookie=0x23080007,table=20,priority=110,ip,ct_state=+new+trk,reg0=0x1/0x1 actions=ct(commit,zone=1001),resubmit(,30)
cookie=0x23080008,table=20,priority=100,ip,ct_state=+inv+trk actions=drop
cookie=0x23080009,table=20,priority=10,ip actions=drop
cookie=0x2308000a,table=20,priority=0 actions=drop
cookie=0x2308000b,table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
cookie=0x2308000c,table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
cookie=0x2308000d,table=30,priority=0 actions=drop
EOF
```

Install Chassis B atomically:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-int - <<'EOF'
cookie=0x23080001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
cookie=0x23080002,table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
cookie=0x23080003,table=0,priority=0 actions=drop
cookie=0x23080004,table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=2001)
cookie=0x23080005,table=10,priority=0 actions=drop
cookie=0x23080006,table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
cookie=0x23080007,table=20,priority=115,icmp,ct_state=+new+trk,reg0=0/0x1 actions=ct(commit,zone=2001),resubmit(,30)
cookie=0x23080008,table=20,priority=110,ip,ct_state=+new+trk,reg0=0x1/0x1 actions=ct(commit,zone=2001),resubmit(,30)
cookie=0x23080009,table=20,priority=100,ip,ct_state=+inv+trk actions=drop
cookie=0x2308000a,table=20,priority=10,ip actions=drop
cookie=0x2308000b,table=20,priority=0 actions=drop
cookie=0x2308000c,table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:1
cookie=0x2308000d,table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:10
cookie=0x2308000e,table=30,priority=0 actions=drop
EOF
```

Delete old datapath flows and flush only the named lab zone on each chassis. Never use an unqualified conntrack flush, which would affect every zone on the host, not only this lab's.

Chassis A:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=1001
```

Chassis B:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=2001
```

Run the two directions. First, A originates toward B:

```bash
$ sudo ip netns exec ns-a ping -c 2 -W 1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=1.55 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=1.04 ms

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1002ms
rtt min/avg/max/mdev = 1.038/1.292/1.547/0.254 ms
```

Then, unsolicited, B originates toward A:

```bash
$ sudo ip netns exec ns-b ping -c 2 -W 1 10.0.0.10
PING 10.0.0.10 (10.0.0.10) 56(84) bytes of data.

--- 10.0.0.10 ping statistics ---
2 packets transmitted, 0 received, 100% packet loss, time 1024ms
```

Synchronize before reading final counters. Chassis A:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x23080006, duration=27.579s, table=20, n_packets=3, n_bytes=294, idle_age=16, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x23080007, duration=27.579s, table=20, n_packets=1, n_bytes=98, idle_age=17, priority=110,ct_state=+new+trk,ip,reg0=0x1/0x1 actions=ct(commit,zone=1001),resubmit(,30)
 cookie=0x23080008, duration=27.579s, table=20, n_packets=0, n_bytes=0, idle_age=27, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x23080009, duration=27.579s, table=20, n_packets=2, n_bytes=196, idle_age=6, priority=10,ip actions=drop
 cookie=0x2308000a, duration=27.579s, table=20, n_packets=0, n_bytes=0, idle_age=27, priority=0 actions=drop
$ sudo ovs-appctl dpctl/dump-conntrack zone=1001
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=50329,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=50329,type=0,code=0),zone=1001
```

Chassis B:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-int table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x23080006, duration=24.060s, table=20, n_packets=3, n_bytes=294, idle_age=16, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x23080007, duration=24.060s, table=20, n_packets=1, n_bytes=98, idle_age=17, priority=115,ct_state=+new+trk,icmp,reg0=0/0x1 actions=ct(commit,zone=2001),resubmit(,30)
 cookie=0x23080008, duration=24.060s, table=20, n_packets=2, n_bytes=196, idle_age=6, priority=110,ct_state=+new+trk,ip,reg0=0x1/0x1 actions=ct(commit,zone=2001),resubmit(,30)
 cookie=0x23080009, duration=24.060s, table=20, n_packets=0, n_bytes=0, idle_age=24, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x2308000a, duration=24.060s, table=20, n_packets=0, n_bytes=0, idle_age=24, priority=10,ip actions=drop
 cookie=0x2308000b, duration=24.060s, table=20, n_packets=0, n_bytes=0, idle_age=24, priority=0 actions=drop
$ sudo ovs-appctl dpctl/dump-conntrack zone=2001
icmp,orig=(src=10.0.0.20,dst=10.0.0.10,id=34508,type=8,code=0),reply=(src=10.0.0.10,dst=10.0.0.20,id=34508,type=0,code=0),zone=2001
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=50329,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=50329,type=0,code=0),zone=2001
```

Walk through what each chassis stored. Chassis A committed exactly one connection to zone 1001: its own outbound ICMP request toward B, which its policy explicitly permits as locally originated new traffic. Chassis A's generic priority-10 drop rule absorbed B's two unsolicited requests without ever committing them, which is why the second ping failed completely. Read the counters above carefully here, because the obvious guess is wrong: the `+inv+trk` rule shows `n_packets=0` and never fired at all. B's requests were not invalid. They were well formed, correctly tracked, and simply not permitted by A's policy, so they fell through to the catch-all drop. Conntrack invalidity means something narrower than unauthorized, and this capture is a good place to fix that distinction in your head. Chassis B's zone 2001, in contrast, holds two entries: B's own outbound attempts, admitted through the local-origin rule at priority 110, with identifier `id=34508`, and A's permitted request, admitted through the inbound-service rule at priority 115, with identifier `id=50329`. The ICMP identifiers are dynamic values assigned by the originating host's kernel; do not expect them to match a different run.

The relationship between two numbers in this capture is the lesson worth extracting. B's local-origin rule at priority 110 counted `n_packets=2`, but zone 2001 holds only one B-originated entry, the one with `id=34508`. Those numbers are both correct and they are not in tension. Both of B's echo requests came from a single `ping -c 2` invocation, so the kernel assigned them one ICMP identifier, and an ICMP conntrack tuple is keyed on that identifier. Two packets therefore matched the rule twice and resolved to one connection. A rule counter counts packets; a conntrack dump counts connections. Whenever those two disagree, ask which one you actually meant to measure before assuming something went wrong. The two datapaths implement this ICMP keying at genuinely different layers, which is worth being precise about rather than treating as one shared code path. In the userspace `dpif-netdev` datapath, `extract_l4_icmp()` in `lib/conntrack.c` does the keying directly: for an echo request or reply it assigns `key->src.icmp_id = key->dst.icmp_id = icmp->icmp_fields.echo.id`, so the identifier is literally the field the OVS source keys on. In the kernel `system` datapath used on this testbed, `datapath/conntrack.c` does not reimplement that keying at all; it calls into the Linux kernel's own connection-tracking subsystem through `nf_ct_get_tuplepr()` and `nf_conntrack_in()`, and the ICMP identifier extraction happens inside that kernel subsystem, outside the OVS source tree this document cites elsewhere. The one function this file does define near that boundary, `__ovs_ct_update_key_orig_tp()`, only copies ICMP `type` and `code` into the OpenFlow-visible `ct_orig_tuple` fields; it does not touch the identifier, so it is not the object to cite for this specific claim.

Remote chassis have entirely independent conntrack tables; nothing here means state traveled through the Geneve tunnel. The two zone-specific dumps above are evidence of what each chassis independently decided to store, given its own local policy, not evidence of any state synchronization between them.

Evidence type: live success and failure traffic, synchronized complete table-20 counters on both hosts, and exact zone-specific conntrack dumps. A failed A-origin ping, a successful unsolicited B-origin ping, unexpected selected-rule counts, or different zone contents than described here, would disprove the prediction.

## Experiment 9: no direct numbered-register ODP key or action in OVS 2.17.9

Question: after register-driven stateful policy is translated, does OVS 2.17.9 expose `reg0` as a direct ordinary datapath key field, or as a generic datapath write action?

Prediction: no. The complete source enum has no numbered-register key attribute, and a fresh full-action runtime dump contains zero `reg0` strings while retaining the conntrack, local-output, recirculation, and tunnel actions actually needed for forwarding.

State walk: source inspection first defines the allowed kernel key attributes; both hosts then delete old datapath flows and flush only their own lab zones; one live connection repopulates the cache; the unfiltered Chassis B dump preserves every key and action before an exact string count is made.

The structural evidence comes first. The complete `enum ovs_key_attr` in this release is declared in `datapath/linux/compat/include/linux/openvswitch.h`:

```c
enum ovs_key_attr {
	OVS_KEY_ATTR_UNSPEC,
	OVS_KEY_ATTR_ENCAP,
	OVS_KEY_ATTR_PRIORITY,
	OVS_KEY_ATTR_IN_PORT,
	OVS_KEY_ATTR_ETHERNET,
	OVS_KEY_ATTR_VLAN,
	OVS_KEY_ATTR_ETHERTYPE,
	OVS_KEY_ATTR_IPV4,
	OVS_KEY_ATTR_IPV6,
	OVS_KEY_ATTR_TCP,
	OVS_KEY_ATTR_UDP,
	OVS_KEY_ATTR_ICMP,
	OVS_KEY_ATTR_ICMPV6,
	OVS_KEY_ATTR_ARP,
	OVS_KEY_ATTR_ND,
	OVS_KEY_ATTR_SKB_MARK,
	OVS_KEY_ATTR_TUNNEL,
	OVS_KEY_ATTR_SCTP,
	OVS_KEY_ATTR_TCP_FLAGS,
	OVS_KEY_ATTR_DP_HASH,
	OVS_KEY_ATTR_RECIRC_ID,
	OVS_KEY_ATTR_MPLS,
	OVS_KEY_ATTR_CT_STATE,
	OVS_KEY_ATTR_CT_ZONE,
	OVS_KEY_ATTR_CT_MARK,
	OVS_KEY_ATTR_CT_LABELS,
	OVS_KEY_ATTR_CT_ORIG_TUPLE_IPV4,
	OVS_KEY_ATTR_CT_ORIG_TUPLE_IPV6,
	OVS_KEY_ATTR_NSH,
#ifdef __KERNEL__
	OVS_KEY_ATTR_TUNNEL_INFO,
#endif
#ifndef __KERNEL__
	OVS_KEY_ATTR_PACKET_TYPE,
	OVS_KEY_ATTR_ND_EXTENSIONS,
#endif
	__OVS_KEY_ATTR_MAX
};
```

The comments and blank lines were removed from this displayed copy, but no enumerator was removed. OVS 2.17.9 has no numbered-register key attribute anywhere in this list. Xlate also does not emit a generic datapath action that writes `reg0`; `enum ovs_action_attr`, declared in the same header, has an `OVS_ACTION_ATTR_SET` action, whose own comment documents it as nesting one of the `OVS_KEY_ATTR_*` values above, and none of those values is a register. Translation resolves the policy decision to a concrete forwarding or tunnel action before it ever reaches the datapath; it does not hand the datapath a register to interpret. This is version-scoped evidence about OVS 2.17.9, not a claim that the ABI can never evolve to add such an attribute in some future release.

Clear the old cache and zones on both hosts, generate one connection, and wait on both hosts:

Chassis A:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=1001
```

Chassis B:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=2001
```

```bash
$ sudo ip netns exec ns-a ping -c 1 -W 1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=1.65 ms

--- 10.0.0.20 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 1.674/1.674/1.674/0.000 ms
$ sudo ovs-appctl revalidator/wait
```

If the following dump on Chassis B returns nothing at all, the kernel datapath has stalled rather than the mechanism failing; see the Troubleshooting section below for the recovery procedure before treating an empty dump as a disproof.

Chassis B full datapath output retains actions:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | sudo tee /tmp/lab23_keys.txt
ufid:8b73a694-ca07-4432-adcc-0688c26e7f39, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(zone=2001),recirc(0xbf5a)
ufid:c247a190-05f4-42e9-a15a-48d88d9982ed, recirc_id(0xbf5a),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0x3,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:set(tunnel(tun_id=0x2a,dst=10.99.99.250,ttl=64,tp_dst=6081,flags(df|key))),genev_sys_6081
ufid:8baea730-2f7f-4847-a3ba-5247b7c405b3, recirc_id(0xbf59),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=1,tos=0/0,ttl=0/0,frag=no),icmp(type=0/0,code=0/0), packets:0, bytes:0, used:never, dp:ovs, actions:ct(commit,zone=2001),b-br
ufid:69c24faf-e98e-45d4-8677-5e5a44e2cab3, recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(zone=2001),recirc(0xbf59)
$ sudo grep -c 'reg0' /tmp/lab23_keys.txt || true
0
```

The zero is runtime corroboration, not the structural proof itself; the source enum above is the actual proof, because a negative string search only shows that this one capture happened not to contain the string, not that the ABI structurally excludes it. The full actions above show `ct(commit,zone=2001)`, local output, and outbound tunnel construction, exactly the forwarding behavior this policy is supposed to produce. No generic register write appears in either the keys or the actions.

For the demonstrated conntrack continuation, nonzero `recirc_id` values bind execution to frozen context that contains the raw register bytes, as Experiment 4 showed. OVS uses recirculation for other purposes too, so a nonzero `recirc_id` alone does not by itself prove a conntrack freeze occurred; here it does, only because Experiment 4 already established the specific mechanism producing it.

Evidence type: complete pinned source enum plus a full live datapath dump with actions. A numbered-register enumerator in the source, a generic `reg0` datapath action, a nonzero runtime string count, or missing forwarding actions, would disprove the prediction.

## Experiment 10: full slow-path installs in DEBUG logs

Question: do fresh two-host installs contain complete conntrack and tunnel actions while omitting any direct `reg0` representation?

Prediction: the post-mark records on each host carry every required semantic role, meaning an untracked lookup, a tracked commit in that host's own zone, a local delivery, and a tunnel output, with the correct commit zones and tunnel directions, and neither raw set contains `reg0`.

A word on why the prediction is phrased that way rather than as a count. An earlier version of this experiment asserted exactly four records per host, and that assertion is fragile for a reason worth understanding: DEBUG logging is host-wide, not lab-wide. Anything else on the machine that causes a datapath miss during your capture window adds a `put[create]` record, and the assertion fails on a correct result. What the experiment actually needs to prove is that the required roles are present and that `reg0` is absent, and neither of those claims cares how many unrelated records arrived alongside them.

State walk: enable DEBUG logging on both chassis, immediately before this one experiment; each host records its log inode and line mark; both datapath caches and exact zones are cleared; one ping creates original and resumed slow-path entries in both directions; inode stability excludes rotation; only new `put[create]` records are copied verbatim to raw files and then counted.

Enable DEBUG on both chassis, saving the exact prior state first so it can be restored precisely at teardown. Chassis A:

```bash
$ sudo ovs-appctl vlog/list | awk '$1=="ofproto_dpif_upcall" || $1=="ofproto_dpif_xlate" || $1=="dpif" {print $1 "=" $4} $1=="dpif" {rate=($0 ~ /rate limiting disabled/) ? "disabled" : "enabled"} END {print "dpif_rate_limit=" rate}' | sudo tee /tmp/lab23_vlog_state
dpif=INFO
ofproto_dpif_upcall=INFO
ofproto_dpif_xlate=INFO
dpif_rate_limit=enabled
$ sudo chmod 600 /tmp/lab23_vlog_state
$ sudo ovs-appctl vlog/set ofproto_dpif_upcall:file:dbg
$ sudo ovs-appctl vlog/set ofproto_dpif_xlate:file:dbg
$ sudo ovs-appctl vlog/set dpif:file:dbg
$ sudo ovs-appctl vlog/disable-rate-limit dpif
```

Chassis B, the same commands:

```bash
$ sudo ovs-appctl vlog/list | awk '$1=="ofproto_dpif_upcall" || $1=="ofproto_dpif_xlate" || $1=="dpif" {print $1 "=" $4} $1=="dpif" {rate=($0 ~ /rate limiting disabled/) ? "disabled" : "enabled"} END {print "dpif_rate_limit=" rate}' | sudo tee /tmp/lab23_vlog_state
dpif=INFO
ofproto_dpif_upcall=INFO
ofproto_dpif_xlate=INFO
dpif_rate_limit=enabled
```

Both hosts happened to already have `dpif` rate limiting enabled in this run, so both saved files read the same. That is not guaranteed in general, which is exactly why the teardown restores from this file rather than assuming a shared default: on a host where an earlier session had left rate limiting disabled and never restored it, a teardown that assumed "enabled" would silently change a setting that host was deliberately left with. Save what is there, restore what you saved, on each chassis independently.

Rate limiting matters here for a specific reason. The `dpif` module shares one rate-limit bucket, and the records this experiment needs are the same records the revalidator's routine bookkeeping produces in bulk. With the limiter active the install lines you are trying to capture are the ones most likely to be dropped, so the capture can come back short while the switch behaved perfectly.

Record log device, inode, size, and line mark on each chassis before generating traffic, and save the mark to a file rather than reading it off the screen. This matters more than it looks. The line count below is a property of this host at this moment: on the machine these captures came from, Chassis B's log stood at 956688 lines, and on earlier runs of the same lab on the same host it stood at other, differing counts entirely. Typing a number you read in a document slices tens of thousands of unrelated lines and silently reports the wrong answer. Save it, then use the saved value.

Chassis A:

```bash
$ sudo stat -Lc '%d:%i %s %n' /var/log/openvswitch/ovs-vswitchd.log
64768:5129 548906 /var/log/openvswitch/ovs-vswitchd.log
$ sudo wc -l /var/log/openvswitch/ovs-vswitchd.log
5277 /var/log/openvswitch/ovs-vswitchd.log
$ sudo sh -c "wc -l < /var/log/openvswitch/ovs-vswitchd.log | tr -d ' ' > /tmp/lab23_log_mark"
$ sudo stat -Lc '%d:%i' /var/log/openvswitch/ovs-vswitchd.log | sudo tee /tmp/lab23_log_inode
64768:5129
$ sudo cat /tmp/lab23_log_mark
5277
```

The printed count and the saved count are the same number. Save it anyway, because every later command in this experiment reads the file rather than the number, which is what makes the procedure portable to a host whose log is a different length.

Chassis B:

```bash
$ sudo stat -Lc '%d:%i %s %n' /var/log/openvswitch/ovs-vswitchd.log
64768:1763 93372494 /var/log/openvswitch/ovs-vswitchd.log
$ sudo wc -l /var/log/openvswitch/ovs-vswitchd.log
956688 /var/log/openvswitch/ovs-vswitchd.log
$ sudo sh -c "wc -l < /var/log/openvswitch/ovs-vswitchd.log | tr -d ' ' > /tmp/lab23_log_mark"
$ sudo stat -Lc '%d:%i' /var/log/openvswitch/ovs-vswitchd.log | sudo tee /tmp/lab23_log_inode
64768:1763
$ sudo cat /tmp/lab23_log_mark
956688
```

Your number here will not be 956688, and the gap between the two hosts is the point: 5277 lines against nearly a million. It is whatever your Chassis B log happens to contain, and the reason for saving it is that nothing downstream needs to know.

Delete old datapath flows and exact zones on both chassis, then send one ping from A. Chassis A:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=1001
$ sudo ovs-appctl revalidator/wait
$ sudo ip netns exec ns-a ping -c 1 -W 3 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=1.57 ms

--- 10.0.0.20 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 1.573/1.573/1.573/0.000 ms
```

Verify the same inode before reading beyond the mark, so an unrelated log rotation cannot silently invalidate the line boundary. Do not verify it by eye: save the inode alongside the mark and compare programmatically, so the check either passes or fails rather than being narrated.

```bash
$ sudo stat -Lc '%d:%i %s %n' /var/log/openvswitch/ovs-vswitchd.log
64768:5129 592282 /var/log/openvswitch/ovs-vswitchd.log
$ sudo sh -c 'test "$(stat -Lc %d:%i /var/log/openvswitch/ovs-vswitchd.log)" = "$(cat /tmp/lab23_log_inode)" && echo "inode unchanged: the mark is still valid" || echo "ROTATED: discard the mark and start again"'
inode unchanged: the mark is still valid
```

That command prints one of exactly two sentences, and you act on whichever it prints. The size grew from 548906 to 592282, which is consistent with appends rather than rotation or truncation. Chassis B, the same check:

```bash
$ sudo stat -Lc '%d:%i %s %n' /var/log/openvswitch/ovs-vswitchd.log
64768:1763 93417491 /var/log/openvswitch/ovs-vswitchd.log
$ sudo sh -c 'test "$(stat -Lc %d:%i /var/log/openvswitch/ovs-vswitchd.log)" = "$(cat /tmp/lab23_log_inode)" && echo "inode unchanged: the mark is still valid" || echo "ROTATED: discard the mark and start again"'
inode unchanged: the mark is still valid
```

Chassis A raw, full-action lines:

```bash
$ sudo sh -c "awk -v m=\$(cat /tmp/lab23_log_mark) 'NR>m' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' > /tmp/lab23_log_A.raw"
$ sudo cat /tmp/lab23_log_A.raw
2026-08-08T14:15:57.237Z|00002|dpif(handler195)|DBG|system@ovs-system: put[create] ufid:e1fe4d10-39d1-4b58-9e20-328819ee80f9 recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(zone=1001),recirc(0x2b)
2026-08-08T14:15:57.237Z|00002|dpif(handler197)|DBG|system@ovs-system: put[create] ufid:30710e03-8bfd-47dd-8d7d-09914fecac53 recirc_id(0x2b),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0x3,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
2026-08-08T14:15:57.238Z|00005|dpif(handler195)|DBG|system@ovs-system: put[create] ufid:6728ecc5-4dc1-4db5-93d3-687a0b1d7f73 recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=64/0,tp_src=47008/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:ct(zone=1001),recirc(0x2c)
2026-08-08T14:15:57.238Z|00005|dpif(handler197)|DBG|system@ovs-system: put[create] ufid:6589ab61-144f-4c55-9d64-d39c28d9bbd2 recirc_id(0x2c),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=64/0,tp_src=47008/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:2
$ sudo grep -c reg0 /tmp/lab23_log_A.raw || true
0
```

Now assert the semantic roles rather than a record count. Each `grep -qF` prints nothing and returns zero when the role is present, so a silent run is a passing run:

```bash
$ sudo grep -qF 'actions:ct(zone=1001),recirc' /tmp/lab23_log_A.raw
$ sudo grep -qF 'actions:ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249' /tmp/lab23_log_A.raw
$ sudo grep -qF 'actions:2' /tmp/lab23_log_A.raw
```

Chassis B raw, full-action lines:

```bash
$ sudo sh -c "awk -v m=\$(cat /tmp/lab23_log_mark) 'NR>m' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' > /tmp/lab23_log_B.raw"
$ sudo cat /tmp/lab23_log_B.raw
2026-08-08T14:15:57.222Z|00002|dpif(handler1305)|DBG|system@ovs-system: put[create] ufid:69c24faf-e98e-45d4-8677-5e5a44e2cab3 recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=64/0,tp_src=13781/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(zone=2001),recirc(0xbf5b)
2026-08-08T14:15:57.222Z|00005|dpif(handler1305)|DBG|system@ovs-system: put[create] ufid:e0fae9ca-7ff8-487a-a31d-ebb05fa3e7ea recirc_id(0xbf5b),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=64/0,tp_src=13781/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(commit,zone=2001),2
2026-08-08T14:15:57.222Z|00008|dpif(handler1305)|DBG|system@ovs-system: put[create] ufid:8b73a694-ca07-4432-adcc-0688c26e7f39 recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:ct(zone=2001),recirc(0xbf5c)
2026-08-08T14:15:57.222Z|00011|dpif(handler1305)|DBG|system@ovs-system: put[create] ufid:17286c60-a73a-4675-acb9-0eecdefa88d8 recirc_id(0xbf5c),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0x3,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:set(tunnel(tun_id=0x2a,dst=10.99.99.250,ttl=64,tp_dst=6081,flags(df|key))),3
$ sudo grep -c reg0 /tmp/lab23_log_B.raw || true
0
```

Chassis B's role assertions are not the same three strings, and the difference is worth pausing on:

```bash
$ sudo grep -qF 'actions:ct(zone=2001),recirc' /tmp/lab23_log_B.raw
$ sudo grep -qF 'actions:ct(commit,zone=2001),2' /tmp/lab23_log_B.raw
$ sudo grep -qF 'actions:set(tunnel(tun_id=0x2a,dst=10.99.99.250' /tmp/lab23_log_B.raw
```

On Chassis A the commit and the tunnel output are one record, `actions:ct(commit,zone=1001),set(tunnel(...)),3`, and the local delivery is a bare `actions:2` belonging to the returning reply. On Chassis B the commit and the local delivery are one record, `actions:ct(commit,zone=2001),2`, and the tunnel output belongs to the reply. There is no bare `actions:2` anywhere in the Chassis B file. That asymmetry is not noise: it follows directly from which side originated the connection. A is where the request enters from a local port and leaves through the tunnel; B is where the request arrives from the tunnel and is delivered locally. Asserting the same three strings on both hosts, as an earlier version of this experiment did, silently fails on B while the switch is behaving exactly as intended.

Port mapping makes the story readable. Numeric log `in_port(2)` is the local veth, OpenFlow port 1. Numeric `in_port(3)` is `genev_sys_6081`, behind OVSDB `gnv0` and OpenFlow port 10. The dpif mapping from setup established both numbers.

Each direction creates an original pass and a resumed pass, exactly the two-section shape Experiment 4 walked through in a trace. On Chassis A, the resumed A-origin request carries `ct_zone(0x3e9/0)` and `actions:ct(commit,zone=1001)`; `0x3e9` is `1001` in hexadecimal. On Chassis B, the resumed request carries `ct_zone(0x7d1/0)` and `actions:ct(commit,zone=2001)`; `0x7d1` is `2001` in hexadecimal. The `/0` mask on `ct_zone` in these lines does not itself prove which zone was committed, exactly as this document's earlier notation table warned; the full `actions:ct(commit,zone=...)` string is what actually proves it. The zone-specific conntrack dumps from Experiment 8 are separate, independent evidence for the same conclusion.

Tunnel attributes shown in an ingress key describe decoded received metadata. An outbound `set(tunnel())` action describes construction of the send path instead. Both directions appear in these logs, and neither must be trimmed when the action itself is part of what you are trying to prove; a shortened capture that drops the actions column would leave the commit-zone and tunnel-direction claims unverifiable.

One detail that looks like a coincidence and is not. Two of the UFIDs above, `e1fe4d10-39d1-4b58-9e20-328819ee80f9` and `6728ecc5-4dc1-4db5-93d3-687a0b1d7f73`, are the same values earlier runs of this lab produced on this host. A UFID is a hash of the datapath flow key, so an identical key gives an identical UFID across runs. The two that changed, and the recirculation IDs alongside them, are the ones whose keys include per-run state. Do not treat a matching UFID as evidence that nothing was rebuilt, and do not treat a differing one as evidence of a fault.

Timestamps, sequence numbers, handler thread names, UFIDs, recirculation IDs, outer UDP source ports, and the total number of post-mark records are all dynamic. The structural result that matters is that every required semantic role is present on each host, that the zone actions and tunnel directions are correct, and that there are zero direct `reg0` strings. The source schema from Experiment 9 remains the primary proof that no such field can exist; these logs are runtime corroboration for one specific run, not a substitute for that structural proof.

Evidence type: raw filtered DEBUG records bounded by verified log marks and stable inodes, plus the source schema from Experiment 9. A rotated or truncated log, a direct `reg0` string, a wrong commit zone, or a missing required semantic role, would disprove the prediction. Additional unrelated DEBUG records would not.

## Troubleshooting

If SSH fails, do not mutate either chassis. Verify the management alias, user, key, and `BatchMode` success first.

If `gnv0` has OpenFlow port `-1`, inspect its OVSDB `error` column and the daemon log. Do not install rules that assume port 10 until the request has actually taken effect.

If underlay ping works but Geneve traffic does not, check route selection, both MTUs, UDP 6081 firewall policy, `remote_ip`, the fixed key, `dpif/show`, and a `tcpdump` capture on `ens36`.

If a supposedly empty secure bridge forwards traffic, inspect fail mode, controller state, and the full OpenFlow dump for a `NORMAL` catch-all rule.

If counters are lower than the number of packets sent, run `revalidator/wait` before drawing any conclusion. If stateful policy behaves as established on what should be a fresh test, delete stale datapath flows and flush only the lab's exact conntrack zone.

If `ovs-appctl dpctl/dump-flows -m` returns nothing at all, even immediately after traffic that you know reached the bridge, and `ovs-appctl dpctl/show` reports `flows: 0` alongside a `missed` counter that keeps climbing, the kernel datapath has stopped installing megaflows after repeated bridge and flow churn on this testbed. This is an environmental issue with this lab host, observed and reproduced live on both chassis during the preparation of this document, not a defect in the OpenFlow or conntrack mechanism being taught. The recovery is `sudo /usr/share/openvswitch/scripts/ovs-ctl restart`, which reloads the datapath cleanly. Be clear about what that costs you, because the restart is not free. Bridge, port, and tunnel configuration lives in OVSDB and survives, so the topology comes back. The OpenFlow rules you installed with `ovs-ofctl add-flows` do not live in OVSDB and are not restored: expect an empty flow table afterward and plan to reinstall the experiment's pipeline from your own notes. DEBUG logging is also reset to defaults, so if Experiment 10 was in progress you must re-enable it, and `/tmp/lab23_vlog_state` will still hold the values saved before the restart, which are now stale. Re-run the experiment's flush-and-traffic sequence after the restart before drawing any conclusion from a dump that was empty before it.

One discipline point about when to reach for that restart. It is a recovery step for a wedged host, not a step inside an experiment. If the datapath goes quiet in the middle of a capture, stop first and preserve what you have: the OpenFlow dumps, `dpctl/show`, the conntrack dumps, the DEBUG marks and post-mark log slices, the daemon journal, and the OVSDB state. A restart mutates datapath and logging state, so restarting before you have collected that evidence destroys the only record of the failure you were about to diagnose. Collect, then restart, then rebuild the experiment from its first command.

If DEBUG produces no file lines, recheck the open daemon file descriptor and the file destination in `vlog/list`. Do not assume `/var/log/openvswitch/ovs-vswitchd.log` without verifying it, since a differently configured host could log elsewhere.

If Experiment 6's positive phase appears not to match the mapped TLV rule on the first attempt, verify that the datapath cache was cleared on the receiving chassis as well as the sending chassis after installing the new rules; a stale cached entry from before the mapped rule existed can otherwise appear to disprove the mechanism when the real cause is simply an unflushed cache.

## Teardown on both chassis

Flush the exact lab zone while the datapath still exists, then remove the topology. Deleting the datapath before flushing conntrack would leave that zone's entries until they separately time out, since `dpctl/flush-conntrack` needs an open datapath to operate through, confirmed by `dpctl_flush_conntrack()` in `lib/dpctl.c`, which calls `opt_dpif_open()` before `ct_dpif_flush()`. Remove any TLV mapping even though Experiment 6 already did so, in case an earlier step was interrupted.

Chassis A:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-ofctl -O OpenFlow15 del-tlv-map br-int
$ sudo ovs-appctl dpctl/flush-conntrack zone=1001
$ sudo ovs-appctl dpctl/dump-conntrack zone=1001
$ sudo ovs-vsctl --if-exists del-br br-int
$ sudo ip netns del ns-a
```

Chassis B:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-int
$ sudo ovs-ofctl -O OpenFlow15 del-tlv-map br-int
$ sudo ovs-appctl dpctl/flush-conntrack zone=2001
$ sudo ovs-appctl dpctl/dump-conntrack zone=2001
$ sudo ovs-vsctl --if-exists del-br br-int
$ sudo ip netns del ns-b
```

Restore the captured logging state on each chassis rather than assuming a default of INFO. This loop accepts only the expected module names and previously saved levels, and refuses anything else:

```bash
$ while IFS='=' read -r key value; do case "$key" in ofproto_dpif_upcall|ofproto_dpif_xlate|dpif) case "$value" in OFF|EMER|ERR|WARN|INFO|DBG) sudo ovs-appctl vlog/set "$key:file:${value,,}" ;; *) echo "invalid saved level" >&2; exit 1 ;; esac ;; dpif_rate_limit) case "$value" in enabled) sudo ovs-appctl vlog/enable-rate-limit dpif ;; disabled) sudo ovs-appctl vlog/disable-rate-limit dpif ;; *) echo "invalid saved rate state" >&2; exit 1 ;; esac ;; *) echo "unexpected saved key" >&2; exit 1 ;; esac; done < <(sudo cat /tmp/lab23_vlog_state)
$ sudo rm -f /tmp/lab23_vlog_state /tmp/lab23_keys.txt /tmp/lab23_log_A.raw /tmp/lab23_log_B.raw /tmp/lab23_log_mark /tmp/lab23_log_inode
$ sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
dpif               OFF        ERR       INFO
ofproto_dpif_upcall   OFF        ERR       INFO
ofproto_dpif_xlate   OFF        ERR       INFO
```

The restored `dpif` line has no `rate limiting disabled` annotation, so the captured initial `enabled` state was restored as well.

Verify Chassis A exact state:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
$ sudo ovs-appctl dpif/show
$ ip link show dev a-br
Device "a-br" does not exist.
$ ip link show dev gnv0
Device "gnv0" does not exist.
$ test ! -e /tmp/lab23_vlog_state -a ! -e /tmp/lab23_keys.txt -a ! -e /tmp/lab23_log_A.raw -a ! -e /tmp/lab23_log_B.raw -a ! -e /tmp/lab23_log_mark; echo $?
0
```

Verify Chassis B exact state:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
$ sudo ovs-appctl dpif/show
$ ip link show dev b-br
Device "b-br" does not exist.
$ ip link show dev gnv0
Device "gnv0" does not exist.
$ test ! -e /tmp/lab23_vlog_state -a ! -e /tmp/lab23_keys.txt -a ! -e /tmp/lab23_log_A.raw -a ! -e /tmp/lab23_log_B.raw -a ! -e /tmp/lab23_log_mark; echo $?
0
```

The exact Lab 23 bridges, namespaces, veths, Geneve ports, mapped options, zone entries, DEBUG settings, and temporary files are gone on both chassis. This is not a claim that either whole host is pristine, for the same reason the baseline never claimed that either.

## Review questions

1. Why can `ct(table=20)` restore a register on the same chassis while a remote tunnel ingress starts fresh with every register at zero?
2. What exactly did the negative and positive halves of Experiment 6 each prove, and what would each have proved if it had come out the other way?
3. Why is VNI 42 not a per-packet policy bit in this topology, even though it is visible in every tunnel-related capture?
4. Why does `ct_zone(0x3e9/0)` in a datapath key fail to prove which zone was committed, while `actions:ct(commit,zone=1001)` in the same line succeeds?
5. Why is "userspace-only register" worse terminology than "OpenFlow translation state versus datapath representation"?
6. Which command, run on either chassis, maps OpenFlow port 10, OVSDB interface `gnv0`, and the shared kernel device `genev_sys_6081` all in one place?

### Answer key

1. These are two entirely different mechanisms with two different scopes. `ct(table=20)` operates entirely within one chassis's own translation of one packet: OVS freezes the packet's current working state, including its registers, hands a clone off to conntrack processing, and thaws that exact frozen state back when the resumed pass begins, confirmed by the `struct frozen_metadata` storage in `ofproto/ofproto-dpif-rid.h` and its restoration through `frozen_metadata_to_flow()`, called from `xlate_actions()` in `ofproto/ofproto-dpif-xlate.c`. A remote tunnel ingress is not a continuation of anything; it is a brand-new, independent pipeline traversal on a different machine, triggered by a decapsulated frame arriving on that machine's own OpenFlow port 10. `miniflow_expand()` zero-initializes that fresh traversal's registers exactly as it would for any other fresh ordinary ingress, because nothing marks it as a continuation of the sender's translation. There is no frozen state to thaw, because there was never a fork on the receiving chassis to begin with.

2. The negative half proved that writing only a numbered register on the sender, with no explicit tunnel metadata action, does not create any Geneve option; the receiver's fresh pipeline saw a zero register and matched its zero rule, and the datapath key carried no such option at all. If the negative phase had instead shown the receiver matching `reg0=0x12345678`, that would have meant OVS was silently serializing numbered registers into the tunnel by default, contradicting the entire premise of this lab. The positive half proved the opposite exception: with an explicit `move` into a mapped `tun_metadata0` field before tunnel output, the exact four bytes did cross the wire as a Geneve option, visible directly in the decoded datapath key, and the receiver explicitly reconstructed a new local register from those received bytes. If the positive phase had failed to show the option in the datapath key, or had failed to show the receiver's reconstructed-register rule matching, that would have meant explicit mapped metadata does not actually reach the wire either, which would make the entire TLV-mapping mechanism this experiment exists to demonstrate false.

3. A tunnel port's `key=42` option is a fixed property of that Geneve port's own OVSDB configuration, set once when the port was created and shared by every packet that port ever encapsulates. A per-packet policy bit, by contrast, is a value some flow rule computes fresh for each individual packet based on that packet's own fields, such as its ingress port or a conntrack lookup result, and that value can differ from one packet to the next through the very same port. VNI 42 cannot vary per packet through this configuration, so it cannot carry a decision that needs to vary per packet; that is exactly the gap Experiment 6's mapped Geneve option exists to close, by giving the pipeline an explicit, per-packet-writable field that does have a wire encoding.

4. These two parts of the same log line report genuinely different things. The `ct_zone(0x3e9/0)` key field is printed with an all-zero mask, meaning, by the notation this document established before Experiment 9, that this cached match does not actually depend on the zone value through that key field at all; the displayed `0x3e9` is present but not significant to whether the cached entry matches. `actions:ct(commit,zone=1001)` is not a match key at all, it is the concrete action the datapath will execute, and it explicitly names zone 1001 as the zone the commit targets. The action is unconditional truth about what happens; the zero-masked key field is a displayed value that happens not to matter to matching.

5. "Userspace-only" describes a register by which process happens to execute the code that reads or writes it, which is an implementation detail that can mislead a beginner into thinking a register is somehow tied to the userspace-versus-kernel datapath choice, when in fact both the kernel `system` datapath and the userspace `dpif-netdev` datapath consume the exact same ODP-style keys and actions through the same DPIF abstraction. "OpenFlow translation state versus datapath representation" instead describes a register by what stage of processing it belongs to: it is state that exists only during `ovs-vswitchd`'s translation of the OpenFlow pipeline for one packet, and it is resolved into concrete datapath dependencies and actions before that translation ever produces a cached entry. That framing correctly predicts, for example, that a register has no direct field in either kind of datapath's key, which the "userspace-only" framing does not by itself explain.

6. `sudo ovs-appctl dpif/show`, printed on the chassis in question, shows exactly this mapping in one place: a line such as `gnv0 10/3: (geneve: key=42, remote_ip=...)` names the OVSDB interface `gnv0`, gives its OpenFlow port before the slash and its datapath port number after the slash, and separately, `sudo ovs-appctl dpctl/show` on the same chassis names that same datapath port by its underlying Linux device, `genev_sys_6081`. Reading both together, as this lab's setup section does, connects all three names to the same physical port.

In OVS 2.17.9, immediate register actions carry values between ordinary table lookups on one chassis, and a conntrack continuation can freeze and restore the raw register bank across a recirculation on that same chassis. Fresh ordinary remote ingress starts with zeroed numbered registers unless a supported path, such as an OpenFlow 1.5 packet-out or a frozen continuation, supplies other metadata, and a tunnel-decapsulated packet is never such a continuation. Numbered registers are not direct fields, nor generic write actions, in this release's ordinary datapath representation. Plain fixed-key Geneve sends the inner frame, the outer headers, the VNI, and any configured options, but does not automatically encode a numbered register. An explicit mapped TLV can carry selected bytes instead, after which the receiver deliberately reconstructs new local state from those bytes; the sender's original register is never itself transported.
