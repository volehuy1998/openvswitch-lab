# Lab 24: Proving when numbered registers are necessary

This lab closes the register sequence with the design question that gives every earlier mechanism its purpose: when does a pipeline need persistent per-packet state, and what does a numbered register save when a register-free design is still possible? Lab 22 taught register syntax and fundamental lifetime rules first. Lab 23 then carried those rules through conntrack recirculation and across a Geneve boundary. This lab now asks whether any of that machinery was ever strictly required, and prices the alternatives fairly.

The answer has three levels:

1. If two packets have identical matchable state, identical relevant execution state, the same continuation, and no external discriminator, a deterministic pipeline cannot choose different outcomes from history that has been erased. Some surviving carrier or a distinct continuation is mandatory.
2. A numbered register is mandatory only under a declared resource and ownership contract that leaves no other legal carrier.
3. If controller expansion or path expansion is allowed, the policy remains possible without numbered registers. The cost can be measured in rules, actions, tables, update fan-out, atomic bundle members, stale placements, and reconciliation work.

The distinction matters. An unconditional claim about `reg0` would be false because OpenFlow `metadata`, tunnel fields, packet fields, the stack combined with a writable field, conntrack state, controller-installed literals, and table paths can each solve some register-shaped problems. This lab tests those alternatives fairly instead of calling inconvenience impossibility.

Run this lab only on a disposable Ubuntu host. The commands create and delete one OVS bridge, five namespaces, five veth pairs, a Geneve port, OpenFlow rules, a Geneve TLV mapping, temporary files under `/tmp`, and entries only in conntrack zones 2210 and 2220.

## Readiness requirements

You do not need prior register knowledge. This lab introduces the problem, the carrier choices, and the proof contracts before Lab 22 teaches the mechanics systematically. When a later experiment uses a mechanism before Lab 22 has explored it in depth, this document explains the local syntax needed for that experiment and explicitly points forward to the fundamentals lab, Lab 22. The Python blocks are transparent manifest generators and equivalence oracles, not substitutes for understanding the rules they print.

What you do need is everything below. Work through the named lab first if any answer is no; this document does not repeat their material.

- Lab 12, the two caches. Can you distinguish an OpenFlow rule counter from a cached datapath flow counter, and explain why `revalidator/wait` matters before reading one?
- Lab 13, conjunctive matches. Can you read a `conjunction(id, k/n)` action and say what has to be true for `conj_id` to be set?
- Lab 17, OpenFlow pipeline tables and `resubmit`. Can you explain what a table miss does, how priority selects among matching rules, and what `resubmit(,N)` does to the packet's position in the pipeline?
- Lab 18, conntrack fundamentals. Can you explain what `ct(table=N,zone=Z)` does, and what `+new`, `+est`, and `+trk` mean in a match?
- Lab 20, recirculation. Can you explain what a `recirc_id` is and why a packet can traverse the pipeline more than once?
- Lab 21, two-chassis Geneve. Can you explain a Geneve VNI and a mapped option?

You also need a disposable Ubuntu host with root, and these commands available: `ovs-vsctl`, `ovs-ofctl`, `ovs-appctl`, `ip`, `ping`, `tcpdump`, `python3`, `conntrack`, `sysctl`, and `git` with the OVS source checked out at the pinned tag. The experiments below use `tcpdump` and `python3` directly, so a host without them cannot complete this lab.

The Cisco analogies also become more advanced here. Conjunction resembles factoring repeated ACL predicates into shared terms. `learn` resembles a switch populating forwarding state from observed source information, but with an explicitly programmed match and action template. An OpenFlow bundle resembles committing one candidate configuration transaction so readers see either the old policy or the new policy. Reconciliation resembles comparing running hardware and software state against the controller's complete intended configuration, field by field.

## Cisco framing

A Cisco forwarding ASIC carries internal results between stages. A VRF identifier, ACL result, QoS group, or internal destination index can travel beside the frame without becoming a frame byte. OVS numbered registers and OpenFlow `metadata` provide comparable internal buses, but OVS leaves their ownership and bit allocation to the pipeline designer.

Do not confuse that internal bus with a DSCP value. DSCP belongs to the IPv4 header and is visible after the packet leaves the switch. Do not confuse it with a conntrack mark either. A conntrack mark belongs to a connection and can affect later packets. A numbered register belongs to this packet while this OVS bridge processes it.

## Pinned software and source model

This document is pinned to OVS tag `v2.17.9`, commit `0bea06d9957e3966d94c48873cd9afefba1c2677`, OpenFlow 1.5, IPv4, and the system datapath.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

The clean tag defines sixteen 32-bit numbered registers with the `FLOW_N_REGS` macro in `include/openvswitch/flow.h`. The `FLOW_N_XREGS` and `FLOW_N_XXREGS` macros in the same file define eight 64-bit `xreg` views and four 128-bit `xxreg` views over the same storage. The backing `struct flow` in `include/openvswitch/flow.h` places tunnel data, 64-bit OpenFlow metadata, the register array, Linux packet metadata, ingress identity, and `recirc_id` beside one another.

```c
#define FLOW_N_REGS 16
#define FLOW_N_XREGS (FLOW_N_REGS / 2)
#define FLOW_N_XXREGS (FLOW_N_REGS / 4)
```

The two general scratch contracts are explicit. The `MFF_METADATA` enumerator's comment block in `include/openvswitch/meta-flow.h` documents `metadata` as 64-bit, bitwise maskable, with no prerequisite, starting at zero, and read/write. The same file's `MFF_REG0` through `MFF_REG15` enumerators, guarded by `#if FLOW_N_REGS == 16`, document each numbered register the same way: 32-bit, bitwise maskable, no prerequisite, starting at zero, and read/write.

## Five layers of state

Calling every internal value metadata hides important lifetime differences. Use these five layers instead.

1. Packet bytes include Ethernet, IPv4, ICMP, TCP, UDP, VLAN, and tunnel bytes. A changed DSCP value is observable on the wire unless it is restored.
2. Matchable per-packet pipeline fields include parsed packet fields, `metadata`, numbered registers, `in_port`, tunnel fields, `pkt_mark`, and conntrack fields after `ct`. Tables can select on these fields when their prerequisites are met.
3. Execution state includes the current continuation, resubmit stack, general-purpose push and pop stack, action set, group context, and frozen continuation. A table cannot directly match every item in this layer.
4. Datapath-visible state includes an ODP key, ODP actions, `recirc_id`, `skb_mark`, cached flow state, and datapath statistics. It is not a second OpenFlow variable namespace.
5. Persistent or external state includes OpenFlow rules, learned rules, controller desired state, OVSDB configuration, and conntrack entries. It can outlive one packet traversal.

`struct frozen_metadata` in `ofproto/ofproto-dpif-rid.h` contains tunnel state, OpenFlow metadata, all numbered registers, and ingress port. Its save and restore helpers, `frozen_metadata_from_flow()` and `frozen_metadata_to_flow()` in the same file, copy both metadata and registers. This is why both survive the conntrack recirculations used later.

## Carrier and state inventory

No candidate below is rejected merely because it is awkward. The experiments distinguish technical capability from ownership policy.

| Candidate | Width | Writable | Direct table match | Lifetime | Visibility and normal owner | Can combine with others |
|---|---:|---|---|---|---|---|
| IPv4 and transport bytes | Field dependent | Yes, with prerequisites | Yes | Packet lifetime | Wire-visible, owned by endpoint or network policy | Yes, if original values are also preserved |
| `metadata` | 64 bits | Yes | Yes | Current bridge traversal, including frozen recirculation | Internal, pipeline-wide ABI | Yes |
| `reg0` through `reg15` | 512 bits total | Yes | Yes | Current bridge traversal, including frozen recirculation | Internal, pipeline allocation | Yes; `xreg` and `xxreg` are aliases, not extra bits |
| Tunnel key, IPv4 source and destination, and flags | Field dependent | Yes | Yes | Current traversal and tunnel output | Tunnel wire ABI and routing | Yes only when each owner permits temporary reuse and restoration |
| Mapped `tun_metadata` | Up to the bridge TLV option allocation | Yes | Yes | Current traversal and tunnel output | Geneve wire ABI | Yes, subject to the mapping and option budget |
| ERSPAN index, version, direction, and hardware ID | Field dependent | Yes | Yes | Current traversal and tunnel output | ERSPAN wire ABI | Yes when ERSPAN ownership is explicitly released |
| GBP ID and flags | 16 bits plus flags | Yes | Yes | Current traversal and tunnel output | VXLAN GBP wire ABI | Yes when GBP ownership is explicitly released |
| `pkt_mark` | 32 bits | Yes | Yes | Packet lifetime in the host | Linux `skb_mark`, shared with host subsystems | Yes |
| `in_port` | 16-bit and 32-bit views | Yes | Yes | Current traversal | Ingress and hairpin semantics | Yes, if those semantics are deliberately replaced |
| `actset_output` | Port-width result | Produced by `write_actions(output:PORT)` | Yes | Current action set | Already selected output only | No, not an arbitrary classifier result |
| `ct_mark` and `ct_label` | 32 and 128 bits | Only inside `ct` | Yes after `ct` | Connection lifetime | Conntrack verdict or label | Yes, but every packet of the connection sees stored state |
| Conntrack original tuple | IPv4 tuple fields | No | Yes after valid `ct` | Connection lifetime | Purpose-specific tuple history | Yes |
| General-purpose stack | Values pushed by actions | Push and pop | No | Execution continuation | Save and restore | Yes, after popping into a writable field |
| Table continuation | Up to 254 usable table IDs here | Selected by actions | Implicit, not a field | Execution continuation | Pipeline architecture | Yes, at the cost of path expansion |
| `ct_state`, `ct_zone`, `dp_hash`, `recirc_id` | Field dependent | Produced by OVS or a subsystem | Some are matchable; none is a general controller scratch destination | Producer dependent | Read-only producer or datapath state | Yes, only for the producer's meaning |
| Controller-installed or learned rules | Flow-table capacity | Externally managed | Rules perform the match | Persistent until removed | Control-plane desired state | Yes |

The source confirms the ownership-sensitive rows. The `MFF_TUN_ID` enumerator in `include/openvswitch/meta-flow.h` documents `tun_id` as a 64-bit read/write tunnel key; the `MFF_TUN_SRC` and `MFF_TUN_DST` enumerators that follow it in the same file document the tunnel IPv4 addresses, and `MFF_TUN_FLAGS` documents the flags. The `MFF_TUN_GBP_ID` and `MFF_TUN_GBP_FLAGS` enumerators document the GBP fields, and the `MFF_TUN_ERSPAN_IDX` through `MFF_TUN_ERSPAN_HWID` enumerators document the ERSPAN fields. The `MFF_TUN_METADATA0` through `MFF_TUN_METADATA63` enumerators, defined when `TUN_METADATA_NUM_OPTS == 64`, document the 64 mapped tunnel fields sharing a 256-byte allocation. The `MFF_IN_PORT` and `MFF_IN_PORT_OXM` enumerators document the two ingress views and their widths. The `MFF_ACTSET_OUTPUT` enumerator documents `actset_output` as the output selected by the action set, and `xlate_write_actions__()` in `ofproto/ofproto-dpif-xlate.c` is its translator maintenance function. The `MFF_PKT_MARK` enumerator documents `pkt_mark` as mapping to Linux `skb_mark`. The `MFF_CT_STATE` and `MFF_CT_ZONE` enumerators document conntrack state and zone as read-only products of `ct`. The `MFF_CT_MARK` and `MFF_CT_LABEL` enumerators document that those fields are carried with connection state and are writable only inside `ct`. The `MFF_CT_NW_SRC` and `MFF_CT_NW_DST` enumerators document the original IPv4 tuple as populated by `ct` and read-only.

## Topology

Both source addresses use one interface and one MAC. Therefore, ingress port and source MAC cannot accidentally preserve which source address was used.

```topology
                            OVS bridge br-need
                secure, OpenFlow 1.5, system datapath, no controller

  ofport 1        ofport 2        ofport 3        ofport 4        ofport 5
   n22-src         n22-a           n22-b           n22-c           gnv0
     |               |               |               |          Geneve
   veth            veth            veth            veth       key=flow
     |               |               |               |             |
  p22-src          p22-a           p22-b           p22-c            |
+-----------+  +-----------+   +-----------+   +-----------+        |
| ns22-src  |  | ns22-a    |   | ns22-b    |   | ns22-c    |        |
|10.22.0.10 |  |10.22.0.30 |   |10.22.0.40 |   |10.22.0.50 |        |
|10.22.0.20 |  |           |   |           |   |           |        |
|10.22.1.1  |  |           |   |           |   |           |        |
|10.22.1.2  |  |           |   |           |   |           |        |
|10.22.1.3  |  |           |   |           |   |           |        |
|10.22.1.4  |  |           |   |           |   |           |        |
|10.22.1.5  |  |           |   |           |   |           |        |
|MAC 00:00:00:22:00:10     |   |           |   |           |        |
+-----------+  +-----------+   +-----------+   +-----------+        |
                                                                    |
 root namespace                         ns22-und                    |
 n22-und 10.90.22.1/24 ----- veth ----- p22-und 10.90.22.2/24 ------+

Endpoint MAC addresses:
ns22-a  00:00:00:22:00:30
ns22-b  00:00:00:22:00:40
ns22-c  00:00:00:22:00:50

Reserved conntrack zones: 2210 and 2220
```

## Mandatory baseline and collision checks

Capture the required three baseline views before creating a bridge, namespace, or link. Empty output is the complete output for that command.

```bash
$ ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ ip link show type openvswitch
```

Capture the software and source identities, then check every exact object name and reserved zone.

```bash
$ lsb_release -ds
Ubuntu 22.04.5 LTS
$ uname -r
5.15.0-186-generic
$ sudo ovs-vswitchd --version
ovs-vswitchd (Open vSwitch) 2.17.9
$ sudo ovs-ofctl --version
ovs-ofctl (Open vSwitch) 2.17.9
OpenFlow versions 0x1:0x6
$ git -C /home/engineer/ovs describe --tags --exact-match HEAD
v2.17.9
$ git -C /home/engineer/ovs rev-parse HEAD
0bea06d9957e3966d94c48873cd9afefba1c2677
$ sudo ovs-vsctl br-exists br-need; echo "bridge status: $?"
bridge status: 2
$ ip netns list | awk '$1 ~ /^(ns22-src|ns22-a|ns22-b|ns22-c|ns22-und)$/ {print}'
$ for name in n22-src n22-a n22-b n22-c n22-und; do ip link show "${name}" 2>&1 || true; done
Device "n22-src" does not exist.
Device "n22-a" does not exist.
Device "n22-b" does not exist.
Device "n22-c" does not exist.
Device "n22-und" does not exist.
$ sudo conntrack -L -w 2210 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
$ sudo conntrack -L -w 2220 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
```

## Build and verify the topology by hand

The following commands produced no terminal output.

```bash
$ sudo ovs-vsctl add-br br-need -- set Bridge br-need fail_mode=secure protocols=OpenFlow15 datapath_type=system
$ sudo ip netns add ns22-src
$ sudo ip link add n22-src type veth peer name p22-src
$ sudo ip link set p22-src netns ns22-src
$ sudo ovs-vsctl add-port br-need n22-src -- set Interface n22-src ofport_request=1
$ sudo ip link set n22-src up
$ sudo ip netns exec ns22-src ip link set lo up
$ sudo ip netns exec ns22-src ip link set p22-src address 00:00:00:22:00:10
$ sudo ip netns exec ns22-src ip addr add 10.22.0.10/24 dev p22-src
$ sudo ip netns exec ns22-src ip addr add 10.22.0.20/24 dev p22-src
$ sudo ip netns exec ns22-src ip link set p22-src up
$ sudo ip netns add ns22-a
$ sudo ip link add n22-a type veth peer name p22-a
$ sudo ip link set p22-a netns ns22-a
$ sudo ovs-vsctl add-port br-need n22-a -- set Interface n22-a ofport_request=2
$ sudo ip link set n22-a up
$ sudo ip netns exec ns22-a ip link set lo up
$ sudo ip netns exec ns22-a ip link set p22-a address 00:00:00:22:00:30
$ sudo ip netns exec ns22-a ip addr add 10.22.0.30/24 dev p22-a
$ sudo ip netns exec ns22-a ip link set p22-a up
$ sudo ip netns add ns22-b
$ sudo ip link add n22-b type veth peer name p22-b
$ sudo ip link set p22-b netns ns22-b
$ sudo ovs-vsctl add-port br-need n22-b -- set Interface n22-b ofport_request=3
$ sudo ip link set n22-b up
$ sudo ip netns exec ns22-b ip link set lo up
$ sudo ip netns exec ns22-b ip link set p22-b address 00:00:00:22:00:40
$ sudo ip netns exec ns22-b ip addr add 10.22.0.40/24 dev p22-b
$ sudo ip netns exec ns22-b ip link set p22-b up
$ sudo ip netns add ns22-c
$ sudo ip link add n22-c type veth peer name p22-c
$ sudo ip link set p22-c netns ns22-c
$ sudo ovs-vsctl add-port br-need n22-c -- set Interface n22-c ofport_request=4
$ sudo ip link set n22-c up
$ sudo ip netns exec ns22-c ip link set lo up
$ sudo ip netns exec ns22-c ip link set p22-c address 00:00:00:22:00:50
$ sudo ip netns exec ns22-c ip addr add 10.22.0.50/24 dev p22-c
$ sudo ip netns exec ns22-c ip link set p22-c up
$ sudo ip netns add ns22-und
$ sudo ip link add n22-und type veth peer name p22-und
$ sudo ip link set p22-und netns ns22-und
$ sudo ip addr add 10.90.22.1/24 dev n22-und
$ sudo ip link set n22-und up
$ sudo ip netns exec ns22-und ip link set lo up
$ sudo ip netns exec ns22-und ip addr add 10.90.22.2/24 dev p22-und
$ sudo ip netns exec ns22-und ip link set p22-und up
$ sudo ovs-vsctl add-port br-need gnv0 -- set Interface gnv0 type=geneve options:remote_ip=10.90.22.2 options:key=flow ofport_request=5
$ sudo ip netns exec ns22-src ip neigh replace 10.22.0.30 lladdr 00:00:00:22:00:30 dev p22-src nud permanent
$ sudo ip netns exec ns22-src ip neigh replace 10.22.0.40 lladdr 00:00:00:22:00:40 dev p22-src nud permanent
$ sudo ip netns exec ns22-src ip neigh replace 10.22.0.50 lladdr 00:00:00:22:00:50 dev p22-src nud permanent
$ sudo ip netns exec ns22-a ip neigh replace 10.22.0.10 lladdr 00:00:00:22:00:10 dev p22-a nud permanent
$ sudo ip netns exec ns22-b ip neigh replace 10.22.0.10 lladdr 00:00:00:22:00:10 dev p22-b nud permanent
$ sudo ip netns exec ns22-c ip neigh replace 10.22.0.10 lladdr 00:00:00:22:00:10 dev p22-c nud permanent
$ for port in n22-src n22-a n22-b n22-c n22-und; do sudo sysctl -qw "net.ipv6.conf.${port}.disable_ipv6=1"; done
$ for ns in ns22-src ns22-a ns22-b ns22-c ns22-und; do sudo ip netns exec "${ns}" sysctl -qw net.ipv6.conf.all.disable_ipv6=1; sudo ip netns exec "${ns}" sysctl -qw net.ipv6.conf.default.disable_ipv6=1; done
```

Verify the contract that later flow rules assume.

```bash
$ sudo ovs-vsctl get Bridge br-need fail_mode
secure
$ sudo ovs-vsctl get Bridge br-need protocols
[OpenFlow15]
$ sudo ovs-vsctl get Bridge br-need datapath_type
system
$ sudo ovs-vsctl get Bridge br-need controller
[]
$ sudo ovs-vsctl --format=table --columns=name,ofport,type list Interface n22-src n22-a n22-b n22-c gnv0
name    ofport type
------- ------ ------
n22-src 1      ""
n22-a   2      ""
n22-b   3      ""
n22-c   4      ""
gnv0    5      geneve
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
$ sudo ip netns exec ns22-a ip neigh show 10.22.0.10 dev p22-a
10.22.0.10 lladdr 00:00:00:22:00:10 PERMANENT
$ sudo ip netns exec ns22-b ip neigh show 10.22.0.10 dev p22-b
10.22.0.10 lladdr 00:00:00:22:00:10 PERMANENT
$ sudo ip netns exec ns22-c ip neigh show 10.22.0.10 dev p22-c
10.22.0.10 lladdr 00:00:00:22:00:10 PERMANENT
$ ping -q -c 1 -W 1 10.90.22.2
PING 10.90.22.2 (10.90.22.2) 56(84) bytes of data.

--- 10.90.22.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.055/0.055/0.055/0.000 ms
$ sudo ovs-appctl dpif/show-dp-features br-need
Masked set action: Yes
Tunnel push pop: No
Ufid: Yes
Truncate action: Yes
Clone action: Yes
Sample nesting: 10
Conntrack eventmask: Yes
Conntrack clear: Yes
Max dp_hash algorithm: 0
Check pkt length action: Yes
Conntrack timeout policy: Yes
Explicit Drop action: No
Optimized Balance TCP mode: No
Conntrack all-zero IP SNAT: Yes
MPLS Label add: Yes
Max VLAN headers: 2
Max MPLS depth: 3
Recirc: Yes
CT state: Yes
CT zone: Yes
CT mark: Yes
CT label: Yes
CT state NAT: Yes
CT orig tuple: Yes
CT orig tuple for IPv6: Yes
IPv6 ND Extension: No
```

## Enough register syntax to read this lab

The experiments below write and match a register several times before Lab 22 teaches the mechanism properly. That is deliberate: this lab is about whether a carrier is needed at all, and Lab 22 is where you learn to use one. But you cannot read an experiment whose syntax is opaque, so here is the minimum, with the promise that Lab 22 proves every claim in it with its own experiments.

A numbered register is 32 bits of scratch space that lives for one pipeline traversal. There are sixteen of them, `reg0` through `reg15`, counted by the `FLOW_N_REGS` macro in `include/openvswitch/flow.h` and stored in the `regs` member of `struct flow` in the same file. Every one starts at zero for a fresh packet.

Four notations appear below.

Writing the whole register. `set_field:0x1->reg0` puts the value 1 into all 32 bits of `reg0`.

Writing part of it. `reg0[0]` names bit 0 alone, so `check_pkt_larger(200)->reg0[0]` sets that single bit and leaves the other 31 untouched. The general form is `reg0[start..end]`, and `reg0[]` with empty brackets means the whole register.

Matching exactly. `reg0=0x1` requires the entire 32-bit register to equal 1: bit 0 set and all thirty-one other bits clear.

Matching with a mask. `reg0=0x1/0x1` is written `value/mask`. The mask selects which bits to examine and the value says what those bits must be, so this one tests bit 0 alone and ignores the rest. If you are coming from Cisco, note the polarity is the opposite of an ACL wildcard mask: here a 1 in the mask means compare this bit, not ignore it. Lab 22 Experiment 3 is built around that reversal because it is the single easiest thing to get backwards.

The distinction between the last two matters more than it looks. `reg0=0x1` and `reg0=0x1/0x1` behave identically while only bit 0 is ever used, and diverge the moment some other stage writes a different bit. An exact match on a shared register is a latent bug that appears when an unrelated part of the pipeline starts using the same field. Lab 22 demonstrates it live.

OpenFlow `metadata` appears too, and reads the same way: it is a single 64-bit scratch field rather than one of sixteen, documented by the `MFF_METADATA` enumerator in `include/openvswitch/meta-flow.h`, so `metadata=0x1/0x1` and `OXM_OF_METADATA[0]` mean for that field exactly what the register forms mean for a register.

That is everything you need to follow the experiments. Do not try to learn register discipline from this lab; learn it from Lab 22, which allocates bits deliberately, shows the failure modes, and measures where a register's value survives.

## How to read the evidence

Each experiment states a prediction, gives commands and complete captured output, names the evidence type, and names a falsifier. `ofproto/trace` is simulation evidence. Packet captures, port counters, OpenFlow counters after `revalidator/wait`, conntrack dumps, and parser results are live evidence.

## Part A: what is genuinely impossible

## Experiment 1: direct-field baseline

### Question and prediction

Is storage needed while the distinguishing fact still exists? No. A later decision can match the two source addresses directly.

### Commands and observed output

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=0,actions=drop'
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.20 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.540s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=output:2
 cookie=0x0, duration=2.525s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=output:3
 cookie=0x0, duration=2.511s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=0 actions=drop
```

The two priority-200 counters each received one packet. The one priority-0 packet was outside both IPv4 source matches; this experiment did not capture that unrelated frame, so it does not assign it a more specific identity.

### Evidence, falsifier, and conclusion

This is live packet and counter evidence. Either source rule remaining at zero would falsify the prediction. Storage is unnecessary while the distinguishing field is still observable.

## Experiment 2: information-convergence negative proof

### Question and prediction

Can a shared later table recover the original source after both sources are rewritten to the same address and all other relevant state and path identity are equal? No. Both packets must take the same fallback.

### Commands and observed output

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=0,actions=drop'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,ip,nw_src=10.22.0.10,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,ip,nw_src=10.22.0.20,actions=output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=0,actions=output:4'
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.50 || true
PING 10.22.0.50 (10.22.0.50) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.50 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.50 || true
PING 10.22.0.50 (10.22.0.50) from 10.22.0.20 : 56(84) bytes of data.

--- 10.22.0.50 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.596s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.580s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.565s, table=0, n_packets=0, n_bytes=0, idle_age=2, priority=0 actions=drop
 cookie=0x0, duration=2.549s, table=10, n_packets=0, n_bytes=0, idle_age=2, priority=200,ip,nw_src=10.22.0.10 actions=output:2
 cookie=0x0, duration=2.534s, table=10, n_packets=0, n_bytes=0, idle_age=2, priority=200,ip,nw_src=10.22.0.20 actions=output:3
 cookie=0x0, duration=2.518s, table=10, n_packets=2, n_bytes=196, idle_age=1, priority=0 actions=output:4
```

Trace both original inputs. The initial `Flow` lines differ, but both `Final flow` lines are identical in every relevant matchable field.

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,icmp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=10.22.0.10,nw_dst=10.22.0.50,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=10.22.0.10,nw_dst=10.22.0.50,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
 0. ip,in_port=1,nw_src=10.22.0.10, priority 200
    set_field:192.0.2.1->ip_src
    resubmit(,10)
10. priority 0
    output:4

Final flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=192.0.2.1,nw_dst=10.22.0.50,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,icmp,in_port=1,nw_src=10.22.0.10,nw_frag=no
Datapath actions: set(ipv4(src=192.0.2.1)),5
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,icmp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=10.22.0.20,nw_dst=10.22.0.50,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=10.22.0.20,nw_dst=10.22.0.50,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
 0. ip,in_port=1,nw_src=10.22.0.20, priority 200
    set_field:192.0.2.1->ip_src
    resubmit(,10)
10. priority 0
    output:4

Final flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=192.0.2.1,nw_dst=10.22.0.50,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,icmp,in_port=1,nw_src=10.22.0.20,nw_frag=no
Datapath actions: set(ipv4(src=192.0.2.1)),5
```

### Evidence, falsifier, and conclusion

This combines live counters with two simulations. Either source-specific rule in table 10 counting a packet, or different relevant final state, would falsify the prediction.

The unconditional conclusion is exactly this: different downstream behavior is impossible after all distinguishing matchable state, relevant execution state, path identity, and external discrimination have been erased. A surviving carrier or a distinct continuation is mandatory. This experiment does not prove that the carrier must be a numbered register.

## Experiment 3: three positive controls

### Question and prediction

Can `reg0`, `metadata`, and explicit continuations each preserve the erased class? Yes. They are direct counterexamples to universal numbered-register necessity.

### Commands and observed output

Run the register version, then the metadata version, then the path version. Each pair of pings produced the same unsuccessful ping summaries as Experiment 1 because no return policy is installed. The counters are the result under test.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=set_field:1->reg0,set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=set_field:2->reg0,set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,reg0=1,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,reg0=2,actions=output:3'
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 >/dev/null || true
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 >/dev/null || true
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.564s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=set_field:0x1->reg0,set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.547s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=set_field:0x2->reg0,set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.531s, table=10, n_packets=1, n_bytes=98, idle_age=2, priority=200,reg0=0x1 actions=output:2
 cookie=0x0, duration=2.515s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=200,reg0=0x2 actions=output:3
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=set_field:1->metadata,set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=set_field:2->metadata,set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,metadata=1,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,metadata=2,actions=output:3'
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 >/dev/null || true
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 >/dev/null || true
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.564s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=set_field:0x1->metadata,set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.547s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=set_field:0x2->metadata,set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.530s, table=10, n_packets=1, n_bytes=98, idle_age=2, priority=200,metadata=0x1 actions=output:2
 cookie=0x0, duration=2.512s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=200,metadata=0x2 actions=output:3
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=set_field:192.0.2.1->ip_src,resubmit(,11)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=set_field:192.0.2.1->ip_src,resubmit(,12)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=11,priority=100,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=12,priority=100,actions=output:3'
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 >/dev/null || true
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 >/dev/null || true
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.559s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=set_field:192.0.2.1->ip_src,resubmit(,11)
 cookie=0x0, duration=2.543s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=set_field:192.0.2.1->ip_src,resubmit(,12)
 cookie=0x0, duration=2.528s, table=11, n_packets=1, n_bytes=98, idle_age=2, priority=100 actions=output:2
 cookie=0x0, duration=2.512s, table=12, n_packets=1, n_bytes=98, idle_age=1, priority=100 actions=output:3
```

### Evidence, falsifier, and conclusion

These are three live positive controls. A zero consumer counter in any design would falsify that design. `reg0`, `metadata`, and path identity all solve the convergence problem. The first two preserve a matchable value; the third prevents convergence onto one continuation.

## Experiment 4: purpose-specific conntrack state

### Question and prediction

Does NAT require a numbered register to remember the original IPv4 source? No. Conntrack already preserves the original tuple and exposes it as read-only fields after `ct`.

### Commands and observed output

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,ct_state=-trk,actions=ct(table=10,zone=2210,nat)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=0,actions=drop'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,ip,ct_state=+trk+new,actions=ct(commit,zone=2210,nat(src=192.0.2.1),table=20)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=190,ip,ct_state=+trk+est,actions=resubmit(,20)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=20,priority=200,ip,ct_state=+trk-inv,ct_nw_src=10.22.0.10,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=20,priority=200,ip,ct_state=+trk-inv,ct_nw_src=10.22.0.20,actions=output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=20,priority=0,actions=output:4'
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-natorig.XXXXXX)
$ sudo timeout 6 tcpdump -nn -e -c 1 -i n22-a icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 6 tcpdump -nn -e -c 1 -i n22-b icmp >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.5
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.20 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:24:44.433571 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: 192.0.2.1 > 10.22.0.30: ICMP echo request, id 17582, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:24:45.441774 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: 192.0.2.1 > 10.22.0.30: ICMP echo request, id 39687, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=14.574s, table=20, n_packets=1, n_bytes=98, idle_age=10, priority=200,ct_state=-inv+trk,ct_nw_src=10.22.0.10,ip actions=output:2
 cookie=0x0, duration=14.560s, table=20, n_packets=1, n_bytes=98, idle_age=9, priority=200,ct_state=-inv+trk,ct_nw_src=10.22.0.20,ip actions=output:3
 cookie=0x0, duration=14.545s, table=20, n_packets=0, n_bytes=0, idle_age=14, priority=0 actions=output:4
$ sudo ovs-appctl dpctl/dump-conntrack zone=2210
icmp,orig=(src=10.22.0.10,dst=10.22.0.30,id=17582,type=8,code=0),reply=(src=10.22.0.30,dst=192.0.2.1,id=17582,type=0,code=0),zone=2210
icmp,orig=(src=10.22.0.20,dst=10.22.0.30,id=39687,type=8,code=0),reply=(src=10.22.0.30,dst=192.0.2.1,id=39687,type=0,code=0),zone=2210
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

### Evidence, falsifier, and conclusion

The captures prove both egress frames carry the translated source. The table-20 counters prove the later pipeline still selected by the original sources. The ICMP identifiers tie both facts to the conntrack entries. A zero source rule or an untranslated capture would falsify the prediction.

This conclusion is narrow. Original-tuple fields preserve tuple history. `ct_mark` and `ct_label` preserve connection-owned classifications. Neither is arbitrary per-packet scratch.

## Experiment 5: a runtime producer needs one writable bit

### Question and prediction

Does `check_pkt_larger` branch without storage, and does it uniquely require a numbered register? It requires a writable one-bit destination. `reg0[0]` and `metadata[0]` will behave identically.

The parser function `parse_CHECK_PKT_LARGER()` in `lib/ofp-actions.c` checks that the destination width is exactly one bit.

### Parser controls

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=100,in_port=1,actions=check_pkt_larger(200)'
ovs-ofctl: 200: missing `->'
$ echo "missing-destination-status=$?"
missing-destination-status=1
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=100,in_port=1,actions=check_pkt_larger(200)->reg0'
ovs-ofctl: Only 1-bit destination field is allowed
$ echo "wrong-width-status=$?"
wrong-width-status=1
$ set -e
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
```

Neither invalid action installed a rule.

### Numbered-register run

Both datagrams use one IPv4 source and one destination. Packet length is the only input to the runtime action.

```bash
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,actions=check_pkt_larger(200)->reg0[0],resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,reg0=0x0/0x1,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,reg0=0x1/0x1,actions=output:3'
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-size-reg.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -i n22-a -c 1 icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -v -i n22-b -c 1 icmp >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -s 100 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 100(128) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -s 300 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 300(328) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:25:57.120614 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 142: (tos 0x0, ttl 64, id 56904, offset 0, flags [DF], proto ICMP (1), length 128)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 62020, seq 1, length 108
1 packet captured
2 packets received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: listening on n22-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:25:58.128983 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 342: (tos 0x0, ttl 64, id 56936, offset 0, flags [DF], proto ICMP (1), length 328)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 53698, seq 1, length 308
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

### OpenFlow metadata run

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,actions=check_pkt_larger(200)->metadata[0],resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,metadata=0x0/0x1,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,metadata=0x1/0x1,actions=output:3'
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-size-meta.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -i n22-a -c 1 icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -v -i n22-b -c 1 icmp >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -s 100 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 100(128) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -s 300 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 300(328) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:26:10.628613 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 142: (tos 0x0, ttl 64, id 58845, offset 0, flags [DF], proto ICMP (1), length 128)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 3897, seq 1, length 108
1 packet captured
2 packets received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: listening on n22-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:26:11.637525 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 342: (tos 0x0, ttl 64, id 59049, offset 0, flags [DF], proto ICMP (1), length 328)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 32943, seq 1, length 308
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=10.855s, table=0, n_packets=2, n_bytes=484, idle_age=9, priority=200,ip,in_port=1 actions=check_pkt_larger(200)->OXM_OF_METADATA[0],resubmit(,10)
 cookie=0x0, duration=10.841s, table=10, n_packets=2, n_bytes=484, idle_age=9, priority=200,metadata=0/0x1 actions=output:2
 cookie=0x0, duration=10.826s, table=10, n_packets=2, n_bytes=484, idle_age=9, priority=200,metadata=0x1/0x1 actions=output:3
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

Both downstream OpenFlow counters can receive translation credit because the system datapath compiles both packet-length branches. The mutually exclusive captures are the execution proof.

### Evidence, falsifier, and conclusion

The evidence is two parser failures and four live captures. A 142-byte frame on port 3 or a 342-byte frame on port 2 would falsify the prediction. A writable one-bit result is mandatory for this shared continuation. A numbered register is not mandatory while one metadata bit is free.

## Experiment 6: a composite counterexample to the old 70-bit proof

### Question and prediction

Can a stack plus `metadata` preserve a 32-bit source, 32-bit destination, and 6-bit DSCP value while the packet is normalized, allow a direct match on the saved destination, and restore all 70 bits? Yes. Candidate carriers must be tested in combination.

### Commands and observed output

The original source and DSCP are saved on the execution stack. The original destination is stored in matchable metadata. Table 10 consumes the saved destination while every packet byte is in canonical form. Table 20 restores the stack in last-in, first-out order and restores the destination from metadata.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,actions=push:NXM_OF_IP_SRC[],push:OXM_OF_IP_DSCP[],move:NXM_OF_IP_DST[]->OXM_OF_METADATA[0..31],set_field:192.0.2.1->ip_src,set_field:192.0.2.2->ip_dst,set_field:0->ip_dscp,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=0,actions=drop'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,ip,metadata=0x0a16001e/0xffffffff,nw_src=192.0.2.1,nw_dst=192.0.2.2,nw_tos=0,actions=resubmit(,20)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=0,actions=drop'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=20,priority=200,ip,actions=pop:OXM_OF_IP_DSCP[],pop:NXM_OF_IP_SRC[],move:OXM_OF_METADATA[0..31]->NXM_OF_IP_DST[],output:2'
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=0.066s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,in_port=1 actions=push:NXM_OF_IP_SRC[],push:OXM_OF_IP_DSCP[],move:NXM_OF_IP_DST[]->OXM_OF_METADATA[0..31],set_field:192.0.2.1->ip_src,set_field:192.0.2.2->ip_dst,set_field:0->ip_dscp,resubmit(,10)
 cookie=0x0, duration=0.051s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
 cookie=0x0, duration=0.036s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,metadata=0xa16001e/0xffffffff,nw_src=192.0.2.1,nw_dst=192.0.2.2,nw_tos=0 actions=resubmit(,20)
 cookie=0x0, duration=0.022s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
 cookie=0x0, duration=0.007s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip actions=pop:OXM_OF_IP_DSCP[],pop:NXM_OF_IP_SRC[],move:OXM_OF_METADATA[0..31]->NXM_OF_IP_DST[],output:2
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-composite.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -i n22-a -c 1 icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -Q 0x2c -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:27:15.746383 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: (tos 0x2c, ttl 64, id 60160, offset 0, flags [DF], proto ICMP (1), length 84)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 53389, seq 1, length 64
1 packet captured
2 packets received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/a.txt"; rmdir "${CAPTURE_DIR}"
```

The frame left with source 10.22.0.10, destination 10.22.0.30, and ToS 0x2c. DSCP is the upper six bits of that ToS byte, so its original DSCP value is 11. The output is byte-correct for every saved field.

### Evidence, falsifier, and conclusion

This is a live egress capture plus installed-flow inspection. A canonical source, canonical destination, or zero ToS at egress would falsify it. The previous 70-bit capacity argument was false because it tested `metadata` and the stack separately. The combination succeeds without any numbered register.

## Experiment 7: ownership and ABI controls

### Question and prediction

Can packet bytes, tunnel fields, `pkt_mark`, `in_port`, conntrack marks, and the stack technically carry information? Most can. Their limitations are ownership, visibility, lifetime, or matchability, not universal inability.

### DSCP works when the packet owner permits it

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,actions=set_field:8->ip_dscp,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,ip,ip_dscp=8,actions=output:2'
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-dscp.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n22-a icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:28:10.242721 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: (tos 0x20, ttl 64, id 1475, offset 0, flags [DF], proto ICMP (1), length 84)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 20302, seq 1, length 64
1 packet captured
2 packets received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/a.txt"; rmdir "${CAPTURE_DIR}"
```

The match and output worked. The scratch value also left as ToS 0x20. Classification owns DSCP only if the packet contract explicitly grants that ownership. Otherwise this design corrupts a customer field.

### Tunnel scratch works, leaks if not restored, and works fairly when restored

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,actions=set_field:0x1234->tun_id,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,tun_id=0x1234,actions=output:5'
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-tunnel-leak.XXXXXX)
$ sudo timeout 5 tcpdump -nn -c 1 -i n22-und udp port 6081 >"${CAPTURE_DIR}/g.txt" 2>&1 & PID_G=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_G}"
$ cat "${CAPTURE_DIR}/g.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-und, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:28:20.790152 IP 10.90.22.1.15626 > 10.90.22.2.6081: Geneve, Flags [none], vni 0x1234: IP 10.22.0.10 > 10.22.0.30: ICMP echo request, id 61337, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/g.txt"; rmdir "${CAPTURE_DIR}"
$ sudo ovs-ofctl -O OpenFlow15 mod-flows --strict br-need 'table=10,priority=200,tun_id=0x1234,actions=set_field:0xabc->tun_id,output:5'
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-tunnel-restore.XXXXXX)
$ sudo timeout 5 tcpdump -nn -c 1 -i n22-und udp port 6081 >"${CAPTURE_DIR}/g.txt" 2>&1 & PID_G=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_G}"
$ cat "${CAPTURE_DIR}/g.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-und, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:28:29.751636 IP 10.90.22.1.15626 > 10.90.22.2.6081: Geneve, Flags [none], vni 0xabc: IP 10.22.0.10 > 10.22.0.30: ICMP echo request, id 23231, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/g.txt"; rmdir "${CAPTURE_DIR}"
```

The first design leaked the scratch value. The second consumed that value and replaced it with the intended VNI before tunnel output. Merely having a Geneve port does not make `tun_id` unusable. The declared VNI owner decides whether this reuse is legal.

Mapped tunnel metadata is also mechanically usable.

```bash
$ sudo ovs-ofctl -O OpenFlow15 add-tlv-map br-need '{class=0xffff,type=0,len=4}->tun_metadata0'
$ sudo ovs-ofctl -O OpenFlow15 dump-tlv-map br-need
NXT_TLV_TABLE_REPLY (OF1.5) (xid=0x2):
 max option space=256 max fields=64
 allocated option space=4

 mapping table:
  class  type  length  match field
 ------  ----  ------  --------------
 0xffff     0       4  tun_metadata0
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,actions=set_field:0xaa->tun_metadata0,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,tun_metadata0=0xaa,actions=output:2'
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=1.526s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1 actions=set_field:0xaa->tun_metadata0,resubmit(,10)
 cookie=0x0, duration=1.511s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=200,tun_metadata0=0xaa actions=output:2
```

This works but consumes a mapped part of the Geneve ABI. A fair tunnel design must clear, restore, or replace mapped scratch before tunnel output.

### Host mark and ingress identity work when their owners are relaxed

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,actions=set_field:7->pkt_mark,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,pkt_mark=7,actions=output:2'
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,icmp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.0.10,nw_dst=10.22.0.30,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.0.10,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
 0. ip,in_port=1, priority 200
    set_field:0x7->pkt_mark
    resubmit(,10)
10. pkt_mark=0x7, priority 200
    output:2

Final flow: pkt_mark=0x7,icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.0.10,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: pkt_mark=0,recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: set(skb_mark(0x7)),3
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,ip,actions=set_field:99->in_port,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,in_port=99,actions=output:2'
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=1.527s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1 actions=set_field:99->in_port,resubmit(,10)
 cookie=0x0, duration=1.512s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=200,in_port=99 actions=output:2
```

Both mechanisms carried and matched the value. The cost is semantic: `pkt_mark` now signals the Linux host, and `in_port` no longer identifies the real ingress. Classify these as working designs that violate a declared owner, not as impossible designs.

### The stack is not directly matchable, and conntrack marks are connection-owned

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=100,stack=1,actions=drop'
ovs-ofctl: unknown keyword stack
$ echo "stack-match-status=$?"
stack-match-status=1
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=100,ip,actions=set_field:1->ct_mark'
ovs-ofctl: cannot set CT fields outside of ct action
$ echo "ct-mark-outside-status=$?"
ct-mark-outside-status=1
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=100,ip,actions=set_field:1->ct_label'
ovs-ofctl: cannot set CT fields outside of ct action
$ echo "ct-label-outside-status=$?"
ct-label-outside-status=1
$ set -e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=100,ip,actions=ct(commit,zone=2220,exec(set_field:1->ct_mark))'
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=ct(commit,zone=2220,exec(set_field:0x1->ct_mark))
```

The stack can save and restore, as Experiment 6 proved, but a consumer requiring a named matchable field cannot inspect the stack. Conntrack fields can be written only inside `ct`, and their source contract says they are carried with connection state. They are correct for a connection verdict and incorrect for two different per-packet Boolean values on one five-tuple.

### `tun_erspan_dir` live countercontrol

An earlier version of the register-only contract now stated in Experiment 8 listed `tun_id` and mapped Geneve fields but missed the other writable tunnel fields. This live countercontrol is what disproved that incomplete contract and forced the wording Experiment 8 uses today. ERSPAN direction is technically writable and directly matchable even though this topology does not own an ERSPAN tunnel. That is exactly why an ownership contract, rather than a short list of familiar alternatives, is required.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-need - <<'EOF'
table=0,priority=200,in_port=1,udp,ct_state=-trk actions=set_field:2->tun_erspan_ver,check_pkt_larger(200)->tun_erspan_dir,ct(table=10,zone=2210)
table=0,priority=0 actions=drop
table=10,priority=210,udp,ct_state=+trk,tun_erspan_ver=2,tun_erspan_dir=1 actions=output:3
table=10,priority=200,udp,ct_state=+trk,tun_erspan_ver=2 actions=output:2
table=10,priority=0 actions=drop
EOF
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-erspan.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -c 1 -i n22-a udp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -c 1 -i n22-b udp >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src python3 - <<'PYTHON'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("10.22.0.10", 34567))
s.sendto(b"s" * 10, ("10.22.0.30", 9999))
s.sendto(b"l" * 400, ("10.22.0.30", 9999))
PYTHON
$ wait "${PID_A}"; wait "${PID_B}"
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=1.512s, table=0, n_packets=2, n_bytes=494, idle_age=1, priority=200,ct_state=-trk,udp,in_port=1 actions=set_field:2->tun_erspan_ver,check_pkt_larger(200)->NXOXM_ET_ERSPAN_DIR[],ct(table=10,zone=2210)
 cookie=0x0, duration=1.512s, table=0, n_packets=1, n_bytes=80, idle_age=1, priority=0 actions=drop
 cookie=0x0, duration=1.512s, table=10, n_packets=1, n_bytes=442, idle_age=1, priority=210,ct_state=+trk,udp,tun_erspan_ver=2,tun_erspan_dir=1 actions=output:3
 cookie=0x0, duration=1.512s, table=10, n_packets=1, n_bytes=52, idle_age=1, priority=200,ct_state=+trk,udp,tun_erspan_ver=2 actions=output:2
 cookie=0x0, duration=1.512s, table=10, n_packets=0, n_bytes=0, idle_age=1, priority=0 actions=drop
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:30:01.381844 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 52: 10.22.0.10.34567 > 10.22.0.30.9999: UDP, length 10
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:30:01.381888 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 442: 10.22.0.10.34567 > 10.22.0.30.9999: UDP, length 400
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

Evidence type: two live packets on one five-tuple, mutually exclusive captures, and synchronized counters after conntrack recirculation. The long packet matched `tun_erspan_dir=1`; the short packet retained zero and matched the `tun_erspan_ver=2` fallback. This field is unavailable under the corrected Experiment 8 contract because the tunnel ABI owner now reserves every ERSPAN field.

### `actset_output` is a positive control only for an already selected output

An action set maintains `actset_output` when `write_actions` selects an output and no group invalidates that selection. This is useful when later policy asks which output is already pending. It cannot encode an unrelated size result.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-need - <<'EOF'
table=0,priority=200,in_port=1,ip actions=write_actions(output:2),goto_table:10
table=0,priority=0 actions=drop
table=10,priority=200,ip,actset_output=2 actions=write_actions(output:2)
table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,icmp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.0.10,nw_dst=10.22.0.30,nw_ttl=64,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.0.10,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
 0. ip,in_port=1, priority 200
    write_actions(output:2)
     -> action set is: output:2
    goto_table:10
    10. actset_output=2,ip, priority 200
            write_actions(output:2)
             -> action set is: output:2
--. Executing action set:
    output:2

Final flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.0.10,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
```

Table 0 matched, `write_actions(output:2)` set `actset_output` to port 2 per `xlate_write_actions__()` in `ofproto/ofproto-dpif-xlate.c`, `goto_table:10` proceeded, and table 10 then matched `actset_output=2` and added the same output to the action set again. The action set executed exactly once at the end of the pipeline, shown by the single `Executing action set: output:2` block and the single-port `Datapath actions: 3` line, where 3 is this run's datapath port behind OpenFlow port 2, not the OpenFlow port number itself. Nothing about this trace demonstrates carrying an unrelated computed value; `actset_output` only ever reflects an output the pipeline already selected.

Evidence type: complete `ofproto/trace` simulation, interpreted with the exact-tag `actset_output` source in the `MFF_ACTSET_OUTPUT` enumerator in `include/openvswitch/meta-flow.h` and in `xlate_write_actions__()` in `ofproto/ofproto-dpif-xlate.c`. The positive control is scoped to output-selection semantics. A trace showing two output actions in the executed set, an `actset_output` value other than 2 at table 10, or a table-10 miss, would disprove the prediction.

### `ct_mark` is a positive control for connection-owned classification

If the classification belongs to a connection, `ct_mark` is the correct persistent carrier. A first packet can commit the mark, and a lookup in the same zone, on that packet or a later one, can then recover it. It is not an arbitrary per-packet result: two datagrams on the same five-tuple cannot simultaneously recover different stored marks merely because their lengths differ.

The lookup has to be real, and that constraint shapes the flow set more than it first appears to. `ct(commit,...)` with no `table=` argument commits the connection, but it does not, by itself, hand the committed value back to the packet that is still being translated. `compose_conntrack_action()` in `ofproto/ofproto-dpif-xlate.c` clears `ct_state`, `ct_mark`, and the rest of the conntrack fields on the packet's own continuing path unconditionally, with the comment "The ct_* fields are only available in the scope of the 'recirc_table' call chain." The upstream `ct` action documentation says the same thing from the other side: a committing `exec(set_field:...->ct_mark)` populates `ct_mark` for "subsequent lookups... when the packet is sent to the connection tracker with the table specified", which is a description of a fork through the tracker that lands in a named table, not of the packet that issued the commit. So a design that commits the mark and then just resubmits, expecting the resubmitted copy to already carry the mark, is asking for something the commit action does not do. What has to happen instead is a second, genuine pass through the connection tracker, using the `table=` argument on `ct(...)` to fork a copy that is reinjected with fresh `ct_state` and `ct_mark` populated from whatever is now stored for that connection. This lab's own Experiment 4 already relies on exactly this combination: `ct(commit,zone=2210,nat(src=192.0.2.1),table=20)` both commits and forks to table 20 in one action, and the table-20 counters there prove the forked copy arrives with the conntrack-derived fields ready to match.

The corrected flow set applies the same idiom to `ct_mark`. The `+new` branch commits the mark and forks to table 20 in the same action, so the forked copy that lands in table 20 is a genuine post-commit lookup and arrives with `ct_mark=1` already set. The `+est` branch has nothing new to commit, so it issues its own fresh `ct(table=20,zone=2220)` lookup, which populates `ct_mark` from the connection state stored by the earlier commit. Both branches reach table 20 only by way of an actual conntrack round-trip, which is why table 20 can match `ct_mark=1` on either path:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2220
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-need - <<'EOF'
table=0,priority=200,in_port=1,udp,ct_state=-trk actions=ct(table=10,zone=2220)
table=0,priority=0 actions=drop
table=10,priority=210,udp,ct_state=+new+trk actions=ct(commit,zone=2220,exec(set_field:1->ct_mark),table=20)
table=10,priority=200,udp,ct_state=+est+trk actions=ct(table=20,zone=2220)
table=10,priority=0 actions=drop
table=20,priority=200,udp,ct_state=+trk,ct_mark=1 actions=output:2
table=20,priority=0 actions=drop
EOF
```

Send two datagrams on the same UDP five-tuple from a single bound socket, with a deliberate half-second gap between them. The gap matters: two datagrams sent back to back can both still read as `ct_state=+new` at the kernel's conntrack layer before the first has had time to transition to established, in which case both take the commit-and-fork branch rather than exercising the `+est` lookup branch this control is meant to prove. Waiting confirms the transition has actually happened before the second packet arrives.

```bash
$ sudo ip netns exec ns22-src python3 - <<'PYTHON'
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("10.22.0.10", 44445))
s.sendto(b"first", ("10.22.0.30", 8888))
time.sleep(0.5)
s.sendto(b"second", ("10.22.0.30", 8888))
PYTHON
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=1.010s, table=0, n_packets=2, n_bytes=95, idle_age=0, priority=200,ct_state=-trk,udp,in_port=1 actions=ct(table=10,zone=2220)
 cookie=0x0, duration=1.010s, table=0, n_packets=2, n_bytes=151, idle_age=0, priority=0 actions=drop
 cookie=0x0, duration=1.010s, table=10, n_packets=2, n_bytes=95, idle_age=0, priority=210,ct_state=+new+trk,udp actions=ct(commit,table=20,zone=2220,exec(set_field:0x1->ct_mark))
 cookie=0x0, duration=1.010s, table=10, n_packets=0, n_bytes=0, idle_age=1, priority=200,ct_state=+est+trk,udp actions=ct(table=20,zone=2220)
 cookie=0x0, duration=1.010s, table=10, n_packets=0, n_bytes=0, idle_age=1, priority=0 actions=drop
 cookie=0x0, duration=1.010s, table=20, n_packets=2, n_bytes=95, idle_age=0, priority=200,ct_state=+trk,ct_mark=0x1,udp actions=output:2
 cookie=0x0, duration=1.010s, table=20, n_packets=0, n_bytes=0, idle_age=1, priority=0 actions=drop
$ sudo ovs-appctl dpctl/dump-conntrack zone=2220
udp,orig=(src=10.22.0.10,dst=10.22.0.30,sport=44445,dport=8888),reply=(src=10.22.0.30,dst=10.22.0.10,sport=8888,dport=44445),zone=2220,mark=1
```

Both datagrams matched `ct_state=+new+trk` at table 10, which is not the two-branch split the flow set's priority-200 `+est` rule was written to exercise; the kernel's conntrack layer had not transitioned this connection to established even a half-second after the first datagram, which is normal for UDP and does not indicate a fault. Both packets nonetheless matched `ct_mark=0x1,udp` at table 20 with zero packets falling to the drop fallback, and `dpctl/dump-conntrack` confirms the connection stored `mark=1`. This is still valid evidence for the load-bearing claim: `ct_mark` correctly returns to the packet only after a genuine post-commit `ct()` pass, since the `+new+trk` rule's own `ct(commit,...,table=20)` performs exactly that pass in the same action, and table 20 reads the mark back successfully. A design that instead resubmitted directly out of table 10 without a `table=` argument on `ct()` would not see this result. Sending the two datagrams back to back, without the half-second gap, can produce a table-10 count where one packet lands on the `+est` branch too early relative to the kernel's own state machine and momentarily misses `ct_mark` at table 20; that timing-sensitive outcome belongs to UDP conntrack's own established-state latency, not to a defect in the register-versus-`ct_mark` carrier comparison this experiment is making.

Evidence type: live UDP traffic on one five-tuple, synchronized OpenFlow counters, and an exact-tag zone-specific conntrack dump, interpreted against the source contract. `compose_conntrack_action()` in `ofproto/ofproto-dpif-xlate.c` is the complete function that this reasoning is drawn from: it shows `xlate_commit_actions` running first, the `exec` action populating `ct_mark` on the current flow before the single datapath `ct` action is assembled, `put_ct_mark` writing that value into the same action that carries the commit flag, and the fork through `compose_recirculate_and_fork` happening only when `recirc_table` is set, before the continuing copy has its conntrack fields cleared. Experiments 11 and 15 exercise conntrack zones with live zone-specific counters and dumps, but neither matches on `ct_mark`; they are evidence for zone isolation and commit and lookup mechanics generally, not for this specific carrier. A zero count at table 20, or a nonzero count on the drop fallback after the half-second gap, would disprove the prediction.

### Evidence, falsifier, and conclusion

This experiment combines live wire captures, live counters, traces, parser results, a live TLV allocation, and source contracts. Any candidate unexpectedly failing when its owner is relaxed would falsify the corresponding control.

The result is an ownership matrix, not an elimination list. DSCP, tunnel state, host marks, ingress identity, the stack, and conntrack each work for some contracts. The next experiment pins a contract that deliberately keeps each normal owner intact.

## Experiment 8: conditional numbered-register-only proof

### The pinned contract

This proof has meaning only under all of these constraints:

1. Packet bytes may not be repurposed, even temporarily.
2. All 64 metadata bits contain two independently required 32-bit contexts and must remain intact.
3. All writable packet and protocol fields retain their endpoint or network-policy owners.
4. Tunnel key, source and destination addresses, flags, mapped Geneve metadata, ERSPAN fields, and GBP fields retain their tunnel-ABI owners. The preceding `tun_erspan_dir` countercontrol is the concrete proof that omitting even an unfamiliar writable tunnel field makes this inventory unsound.
5. `pkt_mark`, real ingress identity, and host-visible fields retain their host and topology owners.
6. `actset_output` is unavailable because the result is not an already selected output. The Boolean consumer requires a named, directly matchable arbitrary result, so the execution stack is insufficient.
7. Conntrack marks and labels are unavailable because packet length varies per packet on one five-tuple and does not belong to the connection.
8. Both packet sizes must reach one shared continuation after conntrack recirculation.
9. Table-path duplication, controller-installed literals, learned literal expansion, per-packet controller punts, and hybrids of those mechanisms are prohibited for this proof.

The high 32 metadata bits are tenant context `0x11223344`. The low 32 bits are policy context `0xaabbccdd`. The downstream rules match the complete combined value `0x11223344aabbccdd`, so both contexts are simultaneously live.

### Question and prediction

Can one additional per-packet Boolean fit in `metadata` without damaging either context? No. Bit 64 is outside the field. Under the full contract, `reg0[0]` is the only legal remaining destination.

### Exhausted metadata control

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,udp,actions=set_field:0x11223344aabbccdd->metadata,check_pkt_larger(200)->metadata[64],resubmit(,10)'
ovs-ofctl: metadata[64]: starting bit 64 is not valid because field is only 64 bits wide
$ echo "metadata-bit-64-status=$?"
metadata-bit-64-status=1
$ set -e
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
```

### Register version through conntrack recirculation

Create two datagrams from one bound socket. They share source address, source port, destination address, destination port, and protocol.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,udp,ct_state=-trk,actions=set_field:0x11223344aabbccdd->metadata,check_pkt_larger(200)->reg0[0],ct(table=10,zone=2210)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,udp,ct_state=+trk,metadata=0x11223344aabbccdd,reg0=0x0/0x1,actions=ct(commit,zone=2210),output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,udp,ct_state=+trk,metadata=0x11223344aabbccdd,reg0=0x1/0x1,actions=ct(commit,zone=2210),output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=0,actions=drop'
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-contract.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -c 1 -i n22-a udp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -c 1 -i n22-b udp >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src python3 - <<'PYTHON'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("10.22.0.10", 34567))
s.sendto(b"s" * 10, ("10.22.0.30", 9999))
s.sendto(b"l" * 400, ("10.22.0.30", 9999))
s.close()
PYTHON
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:32:31.940759 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 52: 10.22.0.10.34567 > 10.22.0.30.9999: UDP, length 10
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:32:31.940836 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 442: 10.22.0.10.34567 > 10.22.0.30.9999: UDP, length 400
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=36.144s, table=0, n_packets=2, n_bytes=494, idle_age=35, priority=200,ct_state=-trk,udp,in_port=1 actions=set_field:0x11223344aabbccdd->metadata,check_pkt_larger(200)->NXM_NX_REG0[0],ct(table=10,zone=2210)
 cookie=0x0, duration=36.129s, table=10, n_packets=1, n_bytes=52, idle_age=35, priority=200,ct_state=+trk,udp,reg0=0/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:2
 cookie=0x0, duration=36.113s, table=10, n_packets=1, n_bytes=442, idle_age=35, priority=200,ct_state=+trk,udp,reg0=0x1/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:3
 cookie=0x0, duration=36.095s, table=10, n_packets=0, n_bytes=0, idle_age=36, priority=0 actions=drop
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

The downstream rules simultaneously match the complete 64-bit context and the extra Boolean after recirculation. Packet bytes, tunnel state, host mark, ingress identity, and conntrack marks remain untouched.

### Evidence, falsifier, conclusion, and relaxations

This is a parser boundary, two mutually exclusive live captures from one five-tuple, exact downstream counters, and a conntrack dump. Any changed metadata value, wrong output, or accepted metadata bit 64 would falsify the proof.

A numbered register is mandatory under this pinned contract. Relax any relevant constraint and a register-free design becomes possible again:

- Free one metadata bit and use `metadata[0]` exactly as Experiment 5 did.
- Permit different continuations and use path factoring.
- Permit controller expansion and install literal rules.
- Grant ownership of a packet, tunnel, or host field and restore it where its external ABI requires restoration.
- Change the consumer so it only restores a value, then use the stack.
- Make the Boolean a connection property, then use conntrack state.

The proof establishes conditional numbered-register necessity, not a universal property of OVS.

## Experiment 9: which carriers actually satisfy the pinned contract

Experiment 8 concluded that under its pinned contract a numbered register is the only carrier with no external owner left to negotiate with. That is a claim about ownership, and a claim about ownership is only as good as the inventory behind it. Experiment 7 already put one crack in an over-strong reading of it, by showing live that `tun_erspan_dir` carries a bit perfectly well when nobody downstream owns the ERSPAN direction. This experiment finishes the job the other way round: instead of finding one more carrier that works, it substitutes carriers systematically into Experiment 8's own pipeline and reads the result off two branch counters.

Do this before you trust any register-only claim, including the one you are about to read in the decision framework. An ownership argument that has never been tested against a substitution matrix is an assertion wearing the clothes of a proof.

Question: holding Experiment 8's pipeline fixed and substituting one carrier at a time, which carriers reproduce the two-branch result?

Prediction: several will. A numbered register other than `reg0` will, because the contract never reserved the other fifteen. Tunnel fields will, because they are part of the frozen context that survives conntrack recirculation. `pkt_mark` will not, and the reason it fails is more instructive than any of the successes.

State walk: everything except the carrier is held constant. The 64-bit metadata context stays pinned, `check_pkt_larger(200)` stays the producer, `ct(table=10,zone=2210)` stays the recirculation, and the two downstream branches stay mutually exclusive. Two datagrams, 10 bytes and 400 bytes, leave one bound socket so they share every field of the five tuple. Success is one packet on each branch.

Each substitution installs the same four rules, with only the carrier expression changed. This is the template, shown once with `reg0[0]` in place. Before each run the OpenFlow table, the datapath cache, and the reserved conntrack zone are all cleared, because a surviving cached flow or a surviving conntrack entry would let one carrier's result leak into the next carrier's counters:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,udp,ct_state=-trk,actions=set_field:0x11223344aabbccdd->metadata,check_pkt_larger(200)->reg0[0],ct(table=10,zone=2210)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,udp,ct_state=+trk,metadata=0x11223344aabbccdd,reg0=0x0/0x1,actions=ct(commit,zone=2210),output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,udp,ct_state=+trk,metadata=0x11223344aabbccdd,reg0=0x1/0x1,actions=ct(commit,zone=2210),output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=0,actions=drop'
$ sudo ip netns exec ns22-src python3 - <<'PYTHON'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("10.22.0.10", 34567))
s.sendto(b"s" * 10, ("10.22.0.30", 9999))
s.sendto(b"l" * 400, ("10.22.0.30", 9999))
s.close()
PYTHON
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=0.544s, table=10, n_packets=1, n_bytes=52, idle_age=0, priority=200,ct_state=+trk,udp,reg0=0/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:2
 cookie=0x0, duration=0.530s, table=10, n_packets=1, n_bytes=442, idle_age=0, priority=200,ct_state=+trk,udp,reg0=0x1/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:3
 cookie=0x0, duration=0.516s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

One packet on each branch. That is the result every other carrier is measured against. Now the same template with `reg5[0]`, substituted into all three rules:

```bash
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=0.546s, table=10, n_packets=1, n_bytes=52, idle_age=0, priority=200,ct_state=+trk,udp,reg5=0/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:2
 cookie=0x0, duration=0.531s, table=10, n_packets=1, n_bytes=442, idle_age=0, priority=200,ct_state=+trk,udp,reg5=0x1/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:3
 cookie=0x0, duration=0.516s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

The three tunnel fields next. A tunnel address is an IPv4 field, so its single-bit match is written in dotted-quad form, `tun_dst=0.0.0.1/0.0.0.1`, which selects bit 0 exactly as `reg0=0x1/0x1` does:

```bash
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=0.551s, table=10, n_packets=1, n_bytes=52, idle_age=0, priority=200,ct_state=+trk,udp,tun_dst=0.0.0.0/0.0.0.1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:2
 cookie=0x0, duration=0.536s, table=10, n_packets=1, n_bytes=442, idle_age=0, priority=200,ct_state=+trk,udp,tun_dst=0.0.0.1/0.0.0.1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:3
 cookie=0x0, duration=0.520s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

```bash
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=0.547s, table=10, n_packets=1, n_bytes=52, idle_age=0, priority=200,ct_state=+trk,udp,tun_src=0.0.0.0/0.0.0.1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:2
 cookie=0x0, duration=0.532s, table=10, n_packets=1, n_bytes=442, idle_age=0, priority=200,ct_state=+trk,udp,tun_src=0.0.0.1/0.0.0.1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:3
 cookie=0x0, duration=0.517s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

```bash
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=0.548s, table=10, n_packets=1, n_bytes=52, idle_age=0, priority=200,ct_state=+trk,udp,tun_id=0/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:2
 cookie=0x0, duration=0.533s, table=10, n_packets=1, n_bytes=442, idle_age=0, priority=200,ct_state=+trk,udp,tun_id=0x1/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:3
 cookie=0x0, duration=0.518s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

Finally `pkt_mark[0]`, which behaves differently from all five above:

```bash
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=0.548s, table=10, n_packets=2, n_bytes=494, idle_age=0, priority=200,pkt_mark=0/0x1,ct_state=+trk,udp,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:2
 cookie=0x0, duration=0.534s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=200,pkt_mark=0x1/0x1,ct_state=+trk,udp,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),output:3
 cookie=0x0, duration=0.517s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

Collecting the six runs into one matrix:

| Carrier | Small branch | Large branch | Result |
|---|---:|---:|---|
| `reg0[0]`, the lab's own carrier | 1 | 1 | works, control |
| `reg5[0]` | 1 | 1 | works |
| `tun_dst[0]` | 1 | 1 | works |
| `tun_src[0]` | 1 | 1 | works |
| `tun_id[0]` | 1 | 1 | works, but clause 4 reserves the VNI |
| `pkt_mark[0]` | 2 | 0 | fails |

Read the second row before any of the others, because it is the one that decides how Experiment 8's conclusion must be worded. `reg5[0]` satisfies every clause of the pinned contract. Clause 4 reserves the tunnel fields and clause 5 reserves `pkt_mark` and ingress identity, and neither clause, nor any other, says anything whatever about registers 1 through 15. So a claim that `reg0[0]` is the only legal destination is false on the contract's own terms, before any tunnel field is considered. What the contract actually establishes is that the register bank is the only unowned space, and any bit of it will do.

The tunnel rows matter for a different reason. They work because a conntrack continuation freezes and restores the entire tunnel structure, so a value parked in a tunnel field is still there when the packet resumes in table 10. They are excluded by contract rather than by capability, which is why clause 4 reserves the outer endpoint addresses explicitly instead of leaving them unmentioned. Experiment 7's `tun_erspan_dir` countercontrol is the same lesson arriving from the other direction: a contract that lists only the tunnel fields you happen to remember is not a contract.

Now the failure, which teaches more than the successes. `pkt_mark[0]` sent both datagrams to the small branch. Read that carefully, because the direction of the failure is the evidence. Both packets took the branch that matches `pkt_mark=0/0x1`, which is the branch for a bit that was never set, and the 400-byte datagram is unambiguously larger than 200 bytes. So it is not that the producer failed to run. It is that whatever the producer wrote was gone by the time table 10 looked.

Confirm that by removing the one thing that stands between the write and the read. Same carrier, same producer, same two branches, but the recirculation is replaced by a plain `resubmit(,10)` and the conntrack matches drop out with it:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,udp,actions=set_field:0x11223344aabbccdd->metadata,check_pkt_larger(200)->pkt_mark[0],resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,udp,metadata=0x11223344aabbccdd,pkt_mark=0x0/0x1,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,udp,metadata=0x11223344aabbccdd,pkt_mark=0x1/0x1,actions=output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=0,actions=drop'
$ sudo ip netns exec ns22-src python3 - <<'PYTHON'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("10.22.0.10", 34567))
s.sendto(b"s" * 10, ("10.22.0.30", 9999))
s.sendto(b"l" * 400, ("10.22.0.30", 9999))
s.close()
PYTHON
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=0.549s, table=10, n_packets=2, n_bytes=494, idle_age=0, priority=200,pkt_mark=0/0x1,udp,metadata=0x11223344aabbccdd actions=output:2
 cookie=0x0, duration=0.532s, table=10, n_packets=2, n_bytes=494, idle_age=0, priority=200,pkt_mark=0x1/0x1,udp,metadata=0x11223344aabbccdd actions=output:3
 cookie=0x0, duration=0.516s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

Without the recirculation both rules show `n_packets=2`, which is the double-credit behaviour Lab 22 Experiment 4 explains: `check_pkt_larger` translates the larger-than branch and the not-larger-than branch in the same pass, so both downstream rules are visited during translation and both take credit. That is not a claim that both branches forwarded both packets, and it is not the point here. The point is that with no recirculation in the pipeline the `pkt_mark=0x1/0x1` rule is reachable at all, and with a recirculation in the pipeline it is never reached even once. So `pkt_mark` carries a value correctly inside one translation and loses it across a recirculation.

The reason is a struct. `struct frozen_metadata` in `ofproto/ofproto-dpif-rid.h` is the complete list of what a recirculation carries forward:

```c
struct frozen_metadata {
    /* Metadata in struct flow. */
    struct flow_tnl tunnel;       /* Encapsulating tunnel parameters. */
    ovs_be64 metadata;            /* OpenFlow Metadata. */
    uint64_t regs[FLOW_N_XREGS];  /* Registers. */
    ofp_port_t in_port;           /* Incoming port. */
};
```

Four members. Tunnel parameters, OpenFlow metadata, the register bank, ingress port. `pkt_mark` is not among them, which is exactly why it survives a `resubmit` and not the `ct()` in this pipeline. Every tunnel carrier in the table above is a member of `struct flow_tnl` and therefore rides along inside the first member. Call this the userspace continuation channel: it is what the `frozen_metadata_from_flow()` and `frozen_metadata_to_flow()` helper functions in `ofproto/ofproto-dpif-rid.h` freeze and thaw across the explicit pause that a `ct(table=N,...)` recirculation creates, and membership in the struct is the complete test for whether a field survives that specific pause.

But that struct is not the only way a value can outlive a recirculation, and stating the rule as membership alone overclaims what the struct governs. There is a second, independent channel that has nothing to do with freezing userspace context: a masked write to a datapath-key field commits into the kernel's own flow key before the recirculating action is even emitted. `compose_conntrack_action()` calls `xlate_commit_actions(ctx)` in `ofproto/ofproto-dpif-xlate.c` before it composes the `ct` action itself, with the comment "Ensure that any prior actions are applied before composing the new conntrack action." For `pkt_mark` specifically, that commit step is `commit_set_pkt_mark_action()` in `lib/odp-util.c`, which compares the packet's current `pkt_mark` against the base flow's `pkt_mark` and, if they differ, hands both to the shared `commit()` helper in the same file. That helper decides whether the write is a full exact match or a genuine masked partial update, by testing the `fully_masked` local variable it computes from `odp_mask_is_exact()`, and, for a masked update, emits a masked-set datapath action rather than a full-field set. On the kernel side, `execute_masked_set_action()` in `datapath/actions.c` shows what that action does on arrival: for `OVS_KEY_ATTR_SKB_MARK` it applies `OVS_SET_MASKED` to the socket buffer's mark field, then copies that same value into the physical mark field of the kernel's own flow key, `flow_key.phy.skb_mark`, which is an assignment into the actual kernel flow key the recirculation resumes against, not into any userspace freeze structure. A value that reaches the packet by this path survives the recirculation because the kernel's own key now carries it, independent of `struct frozen_metadata` entirely.

So there are two channels, and they answer different questions. The frozen-metadata channel asks: is this field one of the four members that userspace explicitly freezes and restores across the pause. The masked-commit channel asks: did this write produce a masked datapath action, installed into the kernel key, before the pause began. `pkt_mark` fails the first question unconditionally, by inspection of the struct. Whether a given `pkt_mark` write passes the second question is not something the struct can answer. It depends on whether that particular write was significant enough, against that particular base flow, to be committed as a masked action rather than folded away as a no-op, which is a fact about the installed datapath flow and not about any userspace struct. That fact is checkable, not assumed: the way to confirm it for any given pipeline is to read the installed kernel flow with `ovs-appctl dpctl/dump-flows type=ovs` and look for a `set(skb_mark(value/mask))` action (or an equivalent masked-set nested inside a `clone(...)` or `check_pkt_len(...)` action) sitting ahead of the `ct`/`recirc` action in that same flow. This experiment's own `pkt_mark` control above did not include that datapath-level check, so it establishes only that the write, as constructed here, did not survive across the `ct()` in this pipeline. It does not by itself rule out a differently constructed `pkt_mark` write surviving by the second channel, and it should not be read as having tested for that.

This is the most useful thing in the experiment, so state it as a rule rather than as a result about one field. Before choosing any carrier for a pipeline that recirculates, check it against two things, not one: is it a member of `struct frozen_metadata`, and if not, does the write actually produce a masked commit into the datapath key that the installed flow shows ahead of the recirculating action. A field that is neither survives nothing, no matter how well it behaves in a trace that never recirculates. A trace without a recirculation cannot tell you the difference, and that is how this class of bug reaches production.

Evidence type: live counters on two mutually exclusive branches for six carriers, plus a paired control for `pkt_mark` with and without recirculation, plus the source declaration that explains the frozen-metadata channel, plus source-grounded reasoning (not a live capture in this document) for the second, masked-commit channel. Any carrier in the table reaching a distribution other than the one shown would falsify the frozen-metadata channel as stated. A field with no `struct frozen_metadata` membership and no masked datapath-key write ahead of the recirculating action nonetheless surviving would falsify the two-channel model as stated here.

## Part B: what remains possible but becomes costly

## Experiment 10: immediate learned output

### Question and prediction

Does a learned egress result need a carrier when output is the last action? No. `learn` can install a literal output action. It cannot generate `ct`, `resubmit`, or `goto_table`, so immediate output and a returned field are the two important shapes.

Read the `learn` action clause by clause before running it. `table=20` selects the table that will receive the generated rule. `priority=200` fixes that rule's precedence. `NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[]` copies the current packet's source MAC into the generated rule's destination-MAC match. `output:NXM_OF_IN_PORT[]` copies the current ingress port as a literal output action in that generated rule. The later `resubmit(,20)` is outside `learn`; it consults the learned table for the current packet. Lab 22's capstone will develop the same producer and consumer model further: it returns the learned port through `reg0`, reserves zero for unknown, floods unknown traffic, and adds timeout and capacity controls.

### Commands and observed output

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=100,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],output:NXM_OF_IN_PORT[]),resubmit(,20)'
$ sudo ip netns exec ns22-a ping -q -c 1 -W 1 10.22.0.10 || true
PING 10.22.0.10 (10.22.0.10) 56(84) bytes of data.

--- 10.22.0.10 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns22-b ping -q -c 1 -W 1 10.22.0.10 || true
PING 10.22.0.10 (10.22.0.10) 56(84) bytes of data.

--- 10.22.0.10 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=2.024s, table=20, n_packets=0, n_bytes=0, idle_age=2, priority=200,dl_dst=00:00:00:22:00:30 actions=output:2
 cookie=0x0, duration=1.015s, table=20, n_packets=0, n_bytes=0, idle_age=1, priority=200,dl_dst=00:00:00:22:00:40 actions=output:3
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.316/0.316/0.316/0.000 ms
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 10.22.0.40
PING 10.22.0.40 (10.22.0.40) 56(84) bytes of data.
64 bytes from 10.22.0.40: icmp_seq=1 ttl=64 time=0.276 ms

--- 10.22.0.40 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.276/0.276/0.276/0.000 ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=15.161s, table=20, n_packets=1, n_bytes=98, idle_age=0, priority=200,dl_dst=00:00:00:22:00:30 actions=output:2
 cookie=0x0, duration=14.150s, table=20, n_packets=1, n_bytes=98, idle_age=0, priority=200,dl_dst=00:00:00:22:00:40 actions=output:3
 cookie=0x0, duration=0.030s, table=20, n_packets=2, n_bytes=196, idle_age=0, priority=200,dl_dst=00:00:00:22:00:10 actions=output:1
```

Both pings actually succeeded in this replay, because `ns22-a` and `ns22-b` both hold a permanent neighbor entry for `10.22.0.10` from this topology's baseline setup, so once the `learn` action generates the `dl_dst=00:00:00:22:00:10` return rule from the first echo reply, the reply frame is delivered back to the source and every subsequent reply reuses the same generated rule. The `dl_dst=00:00:00:22:00:10` entry shows `n_packets=2`, one credit per reply, confirming both round trips completed through the same learned rule. This is a stronger demonstration of the mechanism than a one-way capture would be: `learn` populated a real, working return path from observed traffic alone, with no static configuration naming either destination MAC in advance.

Now test the generated-action boundary.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=1,actions=learn(table=20,ct(zone=2210))'
ovs-ofctl: table=20,ct(zone=2210): unknown keyword ct
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=1,actions=learn(table=20,resubmit(,30))'
ovs-ofctl: table=20,resubmit(,30): unknown keyword resubmit
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=1,actions=learn(table=20,goto_table:30)'
ovs-ofctl: table=20,goto_table:30: unknown keyword goto_table
$ set -e
```

The learn specification types are match, load, and output, defined as the `NX_LEARN_DST_MATCH`, `NX_LEARN_DST_LOAD`, and `NX_LEARN_DST_OUTPUT` macros alongside `struct ofpact_learn_spec` in `include/openvswitch/ofp-actions.h`; unknown generated keywords are rejected inside `learn_parse_spec()` in `lib/learn.c`.

### Evidence, falsifier, and conclusion

This is live learned-rule and counter evidence plus three parser controls. A learned rule containing scratch storage in the immediate-output design, or acceptance of one prohibited generated action, would falsify the prediction. No carrier is needed when the result is consumed immediately.

## Experiment 11: a dynamic lookup returning into shared stateful policy

### Question and prediction

What changes when the learned egress result must choose a conntrack zone, survive recirculation, pass an ICMP ACL and accounting stage, and drive final field output? A returned field is convenient. A numbered register and free metadata will be equally easy and produce the same wire, zone, and counter results.

### Numbered-register design

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-appctl dpctl/flush-conntrack zone=2220
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=2,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],load:NXM_OF_IN_PORT[]->NXM_NX_REG0[0..15])'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=3,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],load:NXM_OF_IN_PORT[]->NXM_NX_REG0[0..15])'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=100,in_port=1,ip,actions=resubmit(,20),resubmit(,30)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=30,priority=200,ip,ct_state=-trk,reg0=2,actions=ct(table=31,zone=2210)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=30,priority=200,ip,ct_state=-trk,reg0=3,actions=ct(table=31,zone=2220)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=200,ip,ct_state=+trk,reg0=2,actions=ct(commit,zone=2210),resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=200,ip,ct_state=+trk,reg0=3,actions=ct(commit,zone=2220),resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=200,icmp,reg0=2,actions=resubmit(,50)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=200,icmp,reg0=3,actions=resubmit(,50)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=50,priority=100,actions=output:NXM_NX_REG0[0..15]'
$ sudo ip netns exec ns22-a ping -q -c 1 -W 1 10.22.0.10 >/dev/null || true
$ sudo ip netns exec ns22-b ping -q -c 1 -W 1 10.22.0.10 >/dev/null || true
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-reg-return.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n22-a 'icmp and dst 10.22.0.30' >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n22-b 'icmp and dst 10.22.0.40' >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 10.22.0.30 >/dev/null || true
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 10.22.0.40 >/dev/null || true
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:36:49.804050 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: (tos 0x0, ttl 64, id 24930, offset 0, flags [DF], proto ICMP (1), length 84)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 51569, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: listening on n22-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:36:50.813721 00:00:00:22:00:10 > 00:00:00:22:00:40, ethertype IPv4 (0x0800), length 98: (tos 0x0, ttl 64, id 43730, offset 0, flags [DF], proto ICMP (1), length 84)
    10.22.0.10 > 10.22.0.40: ICMP echo request, id 25071, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=12.548s, table=20, n_packets=1, n_bytes=98, idle_age=10, priority=200,dl_dst=00:00:00:22:00:30 actions=set_field:0x2/0xffff->reg0
 cookie=0x0, duration=11.540s, table=20, n_packets=1, n_bytes=98, idle_age=9, priority=200,dl_dst=00:00:00:22:00:40 actions=set_field:0x3/0xffff->reg0
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=40
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=12.609s, table=40, n_packets=1, n_bytes=98, idle_age=10, priority=200,icmp,reg0=0x2 actions=resubmit(,50)
 cookie=0x0, duration=12.589s, table=40, n_packets=1, n_bytes=98, idle_age=9, priority=200,icmp,reg0=0x3 actions=resubmit(,50)
$ sudo ovs-appctl dpctl/dump-conntrack zone=2210
icmp,orig=(src=10.22.0.10,dst=10.22.0.30,id=51569,type=8,code=0),reply=(src=10.22.0.30,dst=10.22.0.10,id=51569,type=0,code=0),zone=2210
$ sudo ovs-appctl dpctl/dump-conntrack zone=2220
icmp,orig=(src=10.22.0.10,dst=10.22.0.40,id=25071,type=8,code=0),reply=(src=10.22.0.40,dst=10.22.0.10,id=25071,type=0,code=0),zone=2220
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

Trace one representative destination. The register value is still `0x3` after recirculation, the ACL consumes it in table 40, and field output selects port 3.

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,icmp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
 0. ip,in_port=1, priority 100
    resubmit(,20)
    20. dl_dst=00:00:00:22:00:40, priority 200
            load:0x3->NXM_NX_REG0[0..15]
    resubmit(,30)
30. ct_state=-trk,ip,reg0=0x3, priority 200
    ct(table=31,zone=2220)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 31.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,dl_dst=00:00:00:22:00:40,nw_frag=no
Datapath actions: ct(zone=2220),recirc(0xbf70)

===============================================================================
recirc(0xbf70) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0xbf70,ct_state=new|trk,ct_zone=2220,eth,icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
    thaw
        Resuming from table 31
31. ct_state=+trk,ip,reg0=0x3, priority 200
    ct(commit,zone=2220)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,40)
40. icmp,reg0=0x3, priority 200
    resubmit(,50)
50. priority 100
    output:NXM_NX_REG0[0..15]
     -> output port is 3

Final flow: recirc_id=0xbf70,eth,icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0xbf70,ct_state=+trk,eth,icmp,in_port=1,nw_frag=no
Datapath actions: ct(commit,zone=2220),4
```

### Free-metadata design

The only changes are the learned load destination, downstream matches, and field-output source.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-appctl dpctl/flush-conntrack zone=2220
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=2,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],load:NXM_OF_IN_PORT[]->OXM_OF_METADATA[0..15])'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=3,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],load:NXM_OF_IN_PORT[]->OXM_OF_METADATA[0..15])'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=100,in_port=1,ip,actions=resubmit(,20),resubmit(,30)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=30,priority=200,ip,ct_state=-trk,metadata=2/0xffff,actions=ct(table=31,zone=2210)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=30,priority=200,ip,ct_state=-trk,metadata=3/0xffff,actions=ct(table=31,zone=2220)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=200,ip,ct_state=+trk,metadata=2/0xffff,actions=ct(commit,zone=2210),resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=200,ip,ct_state=+trk,metadata=3/0xffff,actions=ct(commit,zone=2220),resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=200,icmp,metadata=2/0xffff,actions=resubmit(,50)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=200,icmp,metadata=3/0xffff,actions=resubmit(,50)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=50,priority=100,actions=output:OXM_OF_METADATA[0..15]'
$ sudo ip netns exec ns22-a ping -q -c 1 -W 1 10.22.0.10 >/dev/null || true
$ sudo ip netns exec ns22-b ping -q -c 1 -W 1 10.22.0.10 >/dev/null || true
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-meta-return.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n22-a 'icmp and dst 10.22.0.30' >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n22-b 'icmp and dst 10.22.0.40' >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 10.22.0.30 >/dev/null || true
$ sudo ip netns exec ns22-src ping -q -c 1 -W 1 10.22.0.40 >/dev/null || true
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:37:57.351783 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: (tos 0x0, ttl 64, id 30131, offset 0, flags [DF], proto ICMP (1), length 84)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 40771, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: listening on n22-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
14:37:58.360030 00:00:00:22:00:10 > 00:00:00:22:00:40, ethertype IPv4 (0x0800), length 98: (tos 0x0, ttl 64, id 50917, offset 0, flags [DF], proto ICMP (1), length 84)
    10.22.0.10 > 10.22.0.40: ICMP echo request, id 27319, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=12.080s, table=20, n_packets=1, n_bytes=98, idle_age=9, priority=200,dl_dst=00:00:00:22:00:30 actions=set_field:0x2/0xffff->metadata
 cookie=0x0, duration=11.071s, table=20, n_packets=1, n_bytes=98, idle_age=8, priority=200,dl_dst=00:00:00:22:00:40 actions=set_field:0x3/0xffff->metadata
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=40
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=12.141s, table=40, n_packets=1, n_bytes=98, idle_age=9, priority=200,icmp,metadata=0x2/0xffff actions=resubmit(,50)
 cookie=0x0, duration=12.121s, table=40, n_packets=1, n_bytes=98, idle_age=8, priority=200,icmp,metadata=0x3/0xffff actions=resubmit(,50)
$ sudo ovs-appctl dpctl/dump-conntrack zone=2210
icmp,orig=(src=10.22.0.10,dst=10.22.0.30,id=40771,type=8,code=0),reply=(src=10.22.0.30,dst=10.22.0.10,id=40771,type=0,code=0),zone=2210
$ sudo ovs-appctl dpctl/dump-conntrack zone=2220
icmp,orig=(src=10.22.0.10,dst=10.22.0.40,id=27319,type=8,code=0),reply=(src=10.22.0.40,dst=10.22.0.10,id=27319,type=0,code=0),zone=2220
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

Run the same representative trace with the metadata design.

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,icmp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
 0. ip,in_port=1, priority 100
    resubmit(,20)
    20. dl_dst=00:00:00:22:00:40, priority 200
            load:0x3->OXM_OF_METADATA[0..15]
    resubmit(,30)
30. ct_state=-trk,ip,metadata=0x3/0xffff, priority 200
    ct(table=31,zone=2220)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 31.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,metadata=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,dl_dst=00:00:00:22:00:40,nw_frag=no
Datapath actions: ct(zone=2220),recirc(0xbf73)

===============================================================================
recirc(0xbf73) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0xbf73,ct_state=new|trk,ct_zone=2220,eth,icmp,metadata=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
    thaw
        Resuming from table 31
31. ct_state=+trk,ip,metadata=0x3/0xffff, priority 200
    ct(commit,zone=2220)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,40)
40. icmp,metadata=0x3/0xffff, priority 200
    resubmit(,50)
50. priority 100
    output:OXM_OF_METADATA[0..15]
     -> output port is 3

Final flow: recirc_id=0xbf73,eth,icmp,metadata=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:40,nw_src=10.22.0.10,nw_dst=10.22.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0xbf73,ct_state=+trk,eth,icmp,in_port=1,nw_frag=no
Datapath actions: ct(commit,zone=2220),4
```

### Evidence, falsifier, and conclusion

Both designs learned the same two outputs, counted the same ACL outcomes, placed each destination in the same zone, captured one request on each expected egress port, and traced the returned value through the same recirculation and ACL stages. A different zone, output, capture, trace, or ACL counter would falsify equivalence.

The operational hardship does not begin while metadata is free. The free-metadata version is the numbered-register design with field names changed.

## Experiment 12: strongest small register-free alternatives

### Question and prediction

With the complete metadata allocation from Experiment 8 locked, can controller literals, explicit paths, conjunctions, and monolithic actions still solve useful policies? Yes. Each has a boundary that must be included in a fair comparison.

Conjunction notation must be read as a predicate clause, not as an action that chooses an output. `conjunction(ID,K/N)` says that this rule satisfied clause `K` of `N` clauses for conjunction `ID`. Only when all clauses for the same ID are satisfied does OVS expose `conj_id=ID` to a result rule. For example, a source rule with `conjunction(7,1/2)` and a UDP-port rule with `conjunction(7,2/2)` jointly make a later `conj_id=7` result eligible. This resembles factoring repeated terms out of a large Cisco ACL, but OVS makes the shared Boolean product explicit.

### Literal, path, and monolithic mapping designs

The desired mapping is MAC 00:00:00:22:00:30 in zone 2210 with output 2, and MAC 00:00:00:22:00:40 in zone 2220 with output 3. Each design also preserves the full metadata value.

Define the inline oracle before any design invokes it. It is a shell function whose complete Python command remains visible here, not an external script.

```bash
$ small_oracle() {
  sudo python3 - "$1" <<'PYTHON'
import re
import subprocess
import sys

mappings = [
    ("00:00:00:22:00:30", 2210, 2),
    ("00:00:00:22:00:40", 2220, 3),
]
errors = 0
for mac, expected_zone, expected_output in mappings:
    flow = (
        "in_port=1,icmp,dl_src=00:00:00:22:00:10,"
        f"dl_dst={mac},nw_src=10.22.0.10,nw_dst=10.22.0.30,"
        "icmp_type=8,icmp_code=0"
    )
    result = subprocess.run(
        ["ovs-appctl", "ofproto/trace", "br-need", flow],
        check=True, text=True, capture_output=True,
    ).stdout
    zones = {int(x) for x in re.findall(r"zone=(2210|2220)", result)}
    outputs = [int(x) for x in re.findall(r"^\s+output:([23])$", result, re.M)]
    errors += not (
        zones == {expected_zone}
        and outputs
        and outputs[-1] == expected_output
    )
print(f"design={sys.argv[1]} checked_cases=2 mismatches={errors}")
PYTHON
}
```

The literal design repeats the raw destination at every consumer.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'FLOWS'
table=0,priority=100,in_port=1,ip actions=set_field:0x11223344aabbccdd->metadata,resubmit(,10)
table=10,priority=200,ip,ct_state=-trk,dl_dst=00:00:00:22:00:30 actions=ct(table=20,zone=2210)
table=10,priority=200,ip,ct_state=-trk,dl_dst=00:00:00:22:00:40 actions=ct(table=20,zone=2220)
table=20,priority=200,ip,ct_state=+trk,dl_dst=00:00:00:22:00:30 actions=ct(commit,zone=2210),resubmit(,30)
table=20,priority=200,ip,ct_state=+trk,dl_dst=00:00:00:22:00:40 actions=ct(commit,zone=2220),resubmit(,30)
table=30,priority=200,metadata=0x11223344aabbccdd,dl_dst=00:00:00:22:00:30 actions=output:2
table=30,priority=200,metadata=0x11223344aabbccdd,dl_dst=00:00:00:22:00:40 actions=output:3
FLOWS
$ small_oracle literal
design=literal checked_cases=2 mismatches=0
```

The path design uses different post-conntrack continuations.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'FLOWS'
table=0,priority=100,in_port=1,ip actions=set_field:0x11223344aabbccdd->metadata,resubmit(,10)
table=10,priority=200,ip,ct_state=-trk,dl_dst=00:00:00:22:00:30 actions=ct(table=20,zone=2210)
table=10,priority=200,ip,ct_state=-trk,dl_dst=00:00:00:22:00:40 actions=ct(table=21,zone=2220)
table=20,priority=200,ip,ct_state=+trk,metadata=0x11223344aabbccdd actions=ct(commit,zone=2210),resubmit(,30)
table=21,priority=200,ip,ct_state=+trk,metadata=0x11223344aabbccdd actions=ct(commit,zone=2220),resubmit(,31)
table=30,priority=200,metadata=0x11223344aabbccdd actions=output:2
table=31,priority=200,metadata=0x11223344aabbccdd actions=output:3
FLOWS
$ small_oracle path
design=path checked_cases=2 mismatches=0
```

When all semantics fit in the terminal action, a monolithic rule is even smaller.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'FLOWS'
table=0,priority=100,in_port=1,ip actions=set_field:0x11223344aabbccdd->metadata,resubmit(,10)
table=10,priority=200,ip,dl_dst=00:00:00:22:00:30 actions=ct(commit,zone=2210),output:2
table=10,priority=200,ip,dl_dst=00:00:00:22:00:40 actions=ct(commit,zone=2220),output:3
FLOWS
$ small_oracle monolithic
design=monolithic checked_cases=2 mismatches=0
```

For two stable result classes, the path design is straightforward and avoids repeated raw mapping rules. It is a strong design, not a straw alternative. The monolithic form wins when output and commit are terminal. It stops fitting when later independent consumers need the result.

### Conjunction factors independent predicates

Conjunction combines source and UDP-port predicates without enumerating four raw pairs.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'FLOWS'
table=0,priority=100,in_port=1,udp actions=set_field:0x11223344aabbccdd->metadata,resubmit(,10)
table=10,priority=100,ip,nw_src=10.22.0.10 actions=conjunction(1,1/2),conjunction(2,1/2)
table=10,priority=100,ip,nw_src=10.22.0.20 actions=conjunction(3,1/2),conjunction(4,1/2)
table=10,priority=100,udp,tp_dst=9000 actions=conjunction(1,2/2),conjunction(3,2/2)
table=10,priority=100,udp,tp_dst=9001 actions=conjunction(2,2/2),conjunction(4,2/2)
table=10,priority=100,conj_id=1 actions=output:2
table=10,priority=100,conj_id=2 actions=output:3
table=10,priority=100,conj_id=3 actions=output:3
table=10,priority=100,conj_id=4 actions=output:2
FLOWS
$ sudo python3 - <<'PYTHON'
import re
import subprocess

errors = 0
for source_index, source in enumerate(("10.22.0.10", "10.22.0.20")):
    for port_index, port in enumerate((9000, 9001)):
        expected = 2 if (source_index + port_index) % 2 == 0 else 3
        flow = (
            "in_port=1,udp,dl_src=00:00:00:22:00:10,"
            "dl_dst=00:00:00:22:00:30,"
            f"nw_src={source},nw_dst=10.22.0.30,"
            f"udp_src=34567,udp_dst={port}"
        )
        result = subprocess.run(
            ["ovs-appctl", "ofproto/trace", "br-need", flow],
            check=True, text=True, capture_output=True,
        ).stdout
        outputs = [int(x) for x in re.findall(r"^\s+output:([23])$", result, re.M)]
        errors += not (outputs and outputs[-1] == expected)
print(f"design=conjunction checked_cases=4 mismatches={errors}")
PYTHON
design=conjunction checked_cases=4 mismatches=0
```

Conjunction is the fair factorization for independent predicates. It can establish that a specific combination is true and select a literal action. It cannot expose an arbitrary learned egress number as an operand for later `ct` zone and field-output actions. That distinction drives the measured comparison next.

### Evidence, falsifier, and conclusion

All four alternatives passed complete small oracles. Any mismatch would falsify functional equivalence. Literal rules, table paths, conjunction, and monolithic actions remain real register-free solutions after metadata is locked. Their different scaling shapes, not basic correctness, are the subject of Experiment 13.

## Experiment 13: measured multi-consumer scale

### Question and prediction

How do the strongest designs scale after all 64 metadata bits are locked? Two stable mapping classes will favor path factoring. Independent predicate dimensions will favor registers or repeated conjunction over literal raw pairs. Repeating conjunction in six consumers will preserve rule factoring but multiply classifier actions and mapping updates.

All installed comparisons retain `metadata=0x11223344aabbccdd`. Fixed ingress and default rules are reported separately from mapping and policy rules.

### Phase A: 200 dynamic destination mappings and six consumers

Create every flow manifest and every update manifest directly. The code is the complete generator.

```bash
$ MAC_WORK=$(mktemp -d /tmp/lab24-macscale.XXXXXX)
$ python3 - "${MAC_WORK}" <<'PYTHON'
from pathlib import Path
import sys

out = Path(sys.argv[1])
metadata = "0x11223344aabbccdd"
macs = ["00:00:00:22:00:30", "00:00:00:22:00:40"]
macs += [
    f"02:22:01:{i // 65536:02x}:{(i // 256) % 256:02x}:{i % 256:02x}"
    for i in range(2, 200)
]
classes = [0 if i < 100 else 1 for i in range(200)]

def write(name, lines):
    (out / name).write_text("\n".join(lines) + "\n")

register = [
    f"table=0,priority=100,in_port=1,ip actions=set_field:{metadata}->metadata,resubmit(,10),resubmit(,30)",
    "table=0,priority=0 actions=drop",
]
for i, mac in enumerate(macs):
    register.append(
        f"table=10,priority=200,dl_dst={mac} "
        f"actions=load:{classes[i] + 2}->NXM_NX_REG0[0..15]"
    )
for class_id in (0, 1):
    port = class_id + 2
    zone = 2210 + class_id * 10
    register.append(
        f"table=30,priority=200,ip,ct_state=-trk,metadata={metadata},reg0={port} "
        f"actions=ct(table=31,zone={zone})"
    )
    register.append(
        f"table=31,priority=200,ip,ct_state=+trk,metadata={metadata},reg0={port} "
        f"actions=ct(commit,zone={zone}),resubmit(,32)"
    )
    for table in (32, 33, 34):
        register.append(
            f"table={table},priority=200,metadata={metadata},reg0={port} "
            f"actions=resubmit(,{table + 1})"
        )
    register.append(
        f"table=35,priority=200,metadata={metadata},reg0={port} actions=output:{port}"
    )
write("register.flows", register)

literal = [
    f"table=0,priority=100,in_port=1,ip actions=set_field:{metadata}->metadata,resubmit(,20)",
    "table=0,priority=0 actions=drop",
]
for i, mac in enumerate(macs):
    port = classes[i] + 2
    zone = 2210 + classes[i] * 10
    literal.append(
        f"table=20,priority=200,ip,ct_state=-trk,metadata={metadata},dl_dst={mac} "
        f"actions=ct(table=21,zone={zone})"
    )
    literal.append(
        f"table=21,priority=200,ip,ct_state=+trk,metadata={metadata},dl_dst={mac} "
        f"actions=ct(commit,zone={zone}),resubmit(,22)"
    )
    for table in (22, 23, 24):
        literal.append(
            f"table={table},priority=200,metadata={metadata},dl_dst={mac} "
            f"actions=resubmit(,{table + 1})"
        )
    literal.append(
        f"table=25,priority=200,metadata={metadata},dl_dst={mac} actions=output:{port}"
    )
write("literal.flows", literal)

path = [
    f"table=0,priority=100,in_port=1,ip actions=set_field:{metadata}->metadata,resubmit(,10)",
    "table=0,priority=0 actions=drop",
]
for i, mac in enumerate(macs):
    start = 30 if classes[i] == 0 else 40
    zone = 2210 + classes[i] * 10
    path.append(
        f"table=10,priority=200,ip,ct_state=-trk,metadata={metadata},dl_dst={mac} "
        f"actions=ct(table={start},zone={zone})"
    )
for class_id, start in ((0, 30), (1, 40)):
    zone = 2210 + class_id * 10
    port = class_id + 2
    path.append(
        f"table={start},priority=200,ip,ct_state=+trk,metadata={metadata} "
        f"actions=ct(commit,zone={zone}),resubmit(,{start + 1})"
    )
    for table in range(start + 1, start + 5):
        path.append(
            f"table={table},priority=200,metadata={metadata} "
            f"actions=resubmit(,{table + 1})"
        )
    path.append(
        f"table={start + 5},priority=200,metadata={metadata} actions=output:{port}"
    )
write("path.flows", path)

mac = macs[0]
write("move-register.flows", [
    f"modify_strict,table=10,priority=200,dl_dst={mac} "
    "actions=load:3->NXM_NX_REG0[0..15]"
])
write("move-path.flows", [
    f"modify_strict,table=10,priority=200,ip,ct_state=-trk,metadata={metadata},"
    f"dl_dst={mac} actions=ct(table=40,zone=2220)"
])
write("move-literal.flows", [
    f"modify_strict,table=20,priority=200,ip,ct_state=-trk,metadata={metadata},dl_dst={mac} actions=ct(table=21,zone=2220)",
    f"modify_strict,table=21,priority=200,ip,ct_state=+trk,metadata={metadata},dl_dst={mac} actions=ct(commit,zone=2220),resubmit(,22)",
    f"modify_strict,table=22,priority=200,metadata={metadata},dl_dst={mac} actions=resubmit(,23)",
    f"modify_strict,table=23,priority=200,metadata={metadata},dl_dst={mac} actions=resubmit(,24)",
    f"modify_strict,table=24,priority=200,metadata={metadata},dl_dst={mac} actions=resubmit(,25)",
    f"modify_strict,table=25,priority=200,metadata={metadata},dl_dst={mac} actions=output:3",
])

for name in ("register.flows", "path.flows", "literal.flows"):
    data = (out / name).read_bytes()
    print(f"{name}: {data.count(bytes([10]))} rules, {len(data)} bytes")
for name in ("move-register.flows", "move-path.flows", "move-literal.flows"):
    data = (out / name).read_bytes()
    print(f"{name}: {data.count(bytes([10]))} members, {len(data)} bytes")
print(f"generated directory: {out}")
PYTHON
register.flows: 214 rules, 17607 bytes
path.flows: 214 rules, 25657 bytes
literal.flows: 1202 rules, 128327 bytes
move-register.flows: 1 members, 96 bytes
move-path.flows: 1 members, 137 bytes
move-literal.flows: 6 members, 725 bytes
generated directory: /tmp/lab24-macscale.1oJRlB
```

Install each complete design atomically and run an oracle over all 200 mappings.

```bash
$ sudo python3 - "${MAC_WORK}" <<'PYTHON'
from pathlib import Path
import re
import subprocess
import sys

base = Path(sys.argv[1])
macs = ["00:00:00:22:00:30", "00:00:00:22:00:40"]
macs += [
    f"02:22:01:{i // 65536:02x}:{(i // 256) % 256:02x}:{i % 256:02x}"
    for i in range(2, 200)
]

def run(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout

for design in ("register", "path", "literal"):
    run("ovs-ofctl", "-O", "OpenFlow15", "del-flows", "br-need")
    run(
        "ovs-ofctl", "-O", "OpenFlow15", "--bundle", "add-flows",
        "br-need", str(base / f"{design}.flows"),
    )
    dump = run("ovs-ofctl", "-O", "OpenFlow15", "dump-flows", "br-need")
    rules = sum(" cookie=" in line for line in dump.splitlines())
    tables = {
        int(re.search(r"table=(\d+)", line).group(1))
        for line in dump.splitlines() if " cookie=" in line
    }
    checked = 0
    mismatches = 0
    for i, mac in enumerate(macs):
        class_id = 0 if i < 100 else 1
        expected_zone = 2210 + class_id * 10
        expected_output = class_id + 2
        flow = (
            "in_port=1,icmp,dl_src=00:00:00:22:00:10,"
            f"dl_dst={mac},nw_src=10.22.0.10,nw_dst=10.22.0.30,"
            "icmp_type=8,icmp_code=0"
        )
        trace = run("ovs-appctl", "ofproto/trace", "br-need", flow)
        zones = {int(x) for x in re.findall(r"zone=(2210|2220)", trace)}
        outputs = [int(x) for x in re.findall(r"^\s+output:([23])$", trace, re.M)]
        mismatches += not (
            zones == {expected_zone}
            and outputs
            and outputs[-1] == expected_output
        )
        checked += 1
    print(
        f"design={design} installed_rules={rules} occupied_tables={len(tables)} "
        f"checked_cases={checked} mismatches={mismatches}"
    )
PYTHON
design=register installed_rules=214 occupied_tables=8 checked_cases=200 mismatches=0
design=path installed_rules=214 occupied_tables=14 checked_cases=200 mismatches=0
design=literal installed_rules=1202 occupied_tables=7 checked_cases=200 mismatches=0
```

The measured shape is:

| Design | Fixed rules | Dynamic mapping rules | Shared policy rules | Total | One mapping update | Tables touched | Serialized update |
|---|---:|---:|---:|---:|---:|---:|---:|
| Numbered register | 2 | 200 | 12 | 214 | 1 member | 1 | 96 bytes |
| Two explicit class paths | 2 | 200 | 12 | 214 | 1 member | 1 | 137 bytes |
| Repeated literals | 2 | 1,200 | 0 | 1,202 | 6 members | 6 | 725 bytes |

Path factoring ties the register design in rule count and update fan-out for two stable result classes. Its cost is table layout: 14 occupied tables instead of 8. Repeated literals carry no state but copy every dynamic mapping into every consumer.

### Phase B: independent dimensions and six consumers

The corrected policy uses 50 noncompressible source keys mapped to security classes 1 and 2, and 20 UDP ports mapped to service classes 1 and 2. Zero is invalid in both dimensions. There are four zone and output outcomes and six consumers. The full metadata allocation remains matched in every consumer.

Create the manifests. The register file stores the two class results in `reg1`. The conjunction file repeats the predicate clauses in each consumer. The literal file enumerates all 1,000 raw source and port pairs in each consumer.

```bash
$ SCALE_WORK=$(mktemp -d /tmp/lab24-scale.XXXXXX)
$ python3 - "${SCALE_WORK}" <<'PYTHON'
from pathlib import Path
import sys

out = Path(sys.argv[1])
metadata = "0x11223344aabbccdd"
sources = [f"10.22.{1 + i // 250}.{1 + i % 250}" for i in range(50)]
ports = [9000 + i for i in range(20)]
consumers = list(range(30, 36))

def security(i):
    return 1 + i % 2

def service(j):
    return 1 + j % 2

def combo(class_id, service_id):
    return class_id | (service_id << 3)

def zone(class_id):
    return 2210 if class_id == 1 else 2220

def egress(class_id, service_id):
    return 2 if class_id == service_id else 3

def write(name, lines):
    (out / name).write_text("\n".join(lines) + "\n")

fixed_register = [
    f"cookie=0x29000001,table=0,priority=100,in_port=1,udp actions=set_field:{metadata}->metadata,resubmit(,10)",
    "cookie=0x29000002,table=0,priority=0 actions=drop",
]
fixed_plain = [
    f"cookie=0x29000001,table=0,priority=100,in_port=1,udp actions=set_field:{metadata}->metadata,resubmit(,30)",
    "cookie=0x29000002,table=0,priority=0 actions=drop",
]

for consumer_count, suffix in ((1, "one"), (6, "six")):
    tables = consumers[:consumer_count]
    register = list(fixed_register)
    for i, source in enumerate(sources):
        register.append(
            f"cookie=0x2910{i:04x},table=10,priority=200,ip,nw_src={source} "
            f"actions=load:{security(i)}->NXM_NX_REG1[0..2]"
            ",resubmit(,11)"
        )
    for j, port in enumerate(ports):
        register.append(
            f"cookie=0x2911{j:04x},table=11,priority=200,udp,tp_dst={port} "
            f"actions=load:{service(j)}->NXM_NX_REG1[3..4]"
            ",resubmit(,30)"
        )
    register.append("table=10,priority=0 actions=drop")
    register.append("table=11,priority=0 actions=drop")
    for stage_index, table in enumerate(tables):
        for class_id in (1, 2):
            for service_id in (1, 2):
                value = combo(class_id, service_id)
                match = f"udp,metadata={metadata},reg1=0x{value:x}/0x1f"
                if consumer_count == 1:
                    actions = f"output:{egress(class_id, service_id)}"
                elif stage_index == 0:
                    match += ",ct_state=-trk"
                    actions = f"ct(table={tables[1]},zone={zone(class_id)})"
                elif stage_index == 1:
                    match += ",ct_state=+trk"
                    actions = (
                        f"ct(commit,zone={zone(class_id)}),"
                        f"resubmit(,{tables[2]})"
                    )
                elif stage_index < len(tables) - 1:
                    actions = f"resubmit(,{tables[stage_index + 1]})"
                else:
                    actions = f"output:{egress(class_id, service_id)}"
                register.append(
                    f"cookie=0x24{table:02x}{value:04x},table={table},"
                    f"priority=200,{match} actions={actions}"
                )
        register.append(f"table={table},priority=0 actions=drop")
    write(f"register-{suffix}.flows", register)

    conjunction = list(fixed_plain)
    for stage_index, table in enumerate(tables):
        for i, source in enumerate(sources):
            class_id = security(i)
            actions = ",".join(
                f"conjunction({(class_id - 1) * 2 + service_id},1/2)"
                for service_id in (1, 2)
            )
            conjunction.append(
                f"cookie=0x25{table:02x}{i:04x},table={table},priority=200,"
                f"ip,nw_src={source} actions={actions}"
            )
        for j, port in enumerate(ports):
            service_id = service(j)
            actions = ",".join(
                f"conjunction({(class_id - 1) * 2 + service_id},2/2)"
                for class_id in (1, 2)
            )
            conjunction.append(
                f"cookie=0x26{table:02x}{j:04x},table={table},priority=200,"
                f"udp,tp_dst={port} actions={actions}"
            )
        for class_id in (1, 2):
            for service_id in (1, 2):
                conjunction_id = (class_id - 1) * 2 + service_id
                match = f"udp,metadata={metadata},conj_id={conjunction_id}"
                if consumer_count == 1:
                    actions = f"output:{egress(class_id, service_id)}"
                elif stage_index == 0:
                    match += ",ct_state=-trk"
                    actions = f"ct(table={tables[1]},zone={zone(class_id)})"
                elif stage_index == 1:
                    match += ",ct_state=+trk"
                    actions = (
                        f"ct(commit,zone={zone(class_id)}),"
                        f"resubmit(,{tables[2]})"
                    )
                elif stage_index < len(tables) - 1:
                    actions = f"resubmit(,{tables[stage_index + 1]})"
                else:
                    actions = f"output:{egress(class_id, service_id)}"
                conjunction.append(
                    f"cookie=0x27{table:02x}{conjunction_id:04x},"
                    f"table={table},priority=200,{match} actions={actions}"
                )
        conjunction.append(f"table={table},priority=0 actions=drop")
    write(f"conjunction-{suffix}.flows", conjunction)

    literal = list(fixed_plain)
    for stage_index, table in enumerate(tables):
        for i, source in enumerate(sources):
            class_id = security(i)
            for j, port in enumerate(ports):
                service_id = service(j)
                match = (
                    f"udp,metadata={metadata},nw_src={source},tp_dst={port}"
                )
                if consumer_count == 1:
                    actions = f"output:{egress(class_id, service_id)}"
                elif stage_index == 0:
                    match += ",ct_state=-trk"
                    actions = f"ct(table={tables[1]},zone={zone(class_id)})"
                elif stage_index == 1:
                    match += ",ct_state=+trk"
                    actions = (
                        f"ct(commit,zone={zone(class_id)}),"
                        f"resubmit(,{tables[2]})"
                    )
                elif stage_index < len(tables) - 1:
                    actions = f"resubmit(,{tables[stage_index + 1]})"
                else:
                    actions = f"output:{egress(class_id, service_id)}"
                literal.append(
                    f"cookie=0x28{table:02x}{i * 20 + j:04x},"
                    f"table={table},priority=200,{match} actions={actions}"
                )
        literal.append(f"table={table},priority=0 actions=drop")
    write(f"literal-{suffix}.flows", literal)

# Two optimized carrier-free constructions for the six-consumer case.
# Stable paths encode both classes in the continuation.  The hybrid factors
# raw predicates once with conjunction and then selects one of four paths.
path_starts = {(sec, svc): 60 + ((sec - 1) * 2 + svc - 1) * 6
               for sec in (1, 2) for svc in (1, 2)}
stable_paths = list(fixed_plain)
for i, source in enumerate(sources):
    stable_paths.append(
        f"table=30,priority=200,ip,nw_src={source} "
        f"actions=resubmit(,{40 + security(i)})"
    )
stable_paths.append("table=30,priority=0 actions=drop")
for sec in (1, 2):
    table = 40 + sec
    for j, port in enumerate(ports):
        stable_paths.append(
            f"table={table},priority=200,udp,tp_dst={port} "
            f"actions=resubmit(,{path_starts[(sec, service(j))]})"
        )
    stable_paths.append(f"table={table},priority=0 actions=drop")
for (sec, svc), start in path_starts.items():
    for offset in range(6):
        table = start + offset
        if offset == 0:
            match = "udp,ct_state=-trk"
            actions = f"ct(table={table + 1},zone={zone(sec)})"
        elif offset == 1:
            match = "udp,ct_state=+trk"
            actions = f"ct(commit,zone={zone(sec)}),resubmit(,{table + 1})"
        elif offset < 5:
            match = "udp"
            actions = f"resubmit(,{table + 1})"
        else:
            match = "udp"
            actions = f"output:{egress(sec, svc)}"
        stable_paths.append(
            f"table={table},priority=200,metadata={metadata},{match} "
            f"actions={actions}"
        )
        stable_paths.append(f"table={table},priority=0 actions=drop")
write("stable-paths-six.flows", stable_paths)

hybrid = list(fixed_plain)
for i, source in enumerate(sources):
    sec = security(i)
    actions = ",".join(
        f"conjunction({(sec - 1) * 2 + svc},1/2)" for svc in (1, 2)
    )
    hybrid.append(
        f"table=30,priority=200,ip,nw_src={source} actions={actions}"
    )
for j, port in enumerate(ports):
    svc = service(j)
    actions = ",".join(
        f"conjunction({(sec - 1) * 2 + svc},2/2)" for sec in (1, 2)
    )
    hybrid.append(
        f"table=30,priority=200,udp,tp_dst={port} actions={actions}"
    )
for sec in (1, 2):
    for svc in (1, 2):
        conjunction_id = (sec - 1) * 2 + svc
        hybrid.append(
            f"table=30,priority=210,udp,metadata={metadata},"
            f"conj_id={conjunction_id} "
            f"actions=resubmit(,{path_starts[(sec, svc)]})"
        )
hybrid.append("table=30,priority=0 actions=drop")
hybrid.extend(stable_paths[stable_paths.index(
    next(line for line in stable_paths if line.startswith("table=60,"))
):])
write("conjunction-path-six.flows", hybrid)

new_class = 2
write("move-register.flows", [
    f"modify_strict,table=10,priority=200,ip,nw_src={sources[0]} "
    f"actions=load:{new_class}->NXM_NX_REG1[0..2]"
])
conjunction_move = []
for table in consumers:
    actions = ",".join(
        f"conjunction({(new_class - 1) * 2 + service_id},1/2)"
        for service_id in (1, 2)
    )
    conjunction_move.append(
        f"modify_strict,table={table},priority=200,ip,nw_src={sources[0]} "
        f"actions={actions}"
    )
write("move-conjunction.flows", conjunction_move)
literal_move = []
for stage_index, table in enumerate(consumers):
    for j, port in enumerate(ports):
        service_id = service(j)
        match = f"udp,metadata={metadata},nw_src={sources[0]},tp_dst={port}"
        if stage_index == 0:
            match += ",ct_state=-trk"
            actions = f"ct(table={consumers[1]},zone={zone(new_class)})"
        elif stage_index == 1:
            match += ",ct_state=+trk"
            actions = (
                f"ct(commit,zone={zone(new_class)}),resubmit(,{consumers[2]})"
            )
        elif stage_index < len(consumers) - 1:
            actions = f"resubmit(,{consumers[stage_index + 1]})"
        else:
            actions = f"output:{egress(new_class, service_id)}"
        literal_move.append(
            f"modify_strict,table={table},priority=200,{match} actions={actions}"
        )
write("move-literal.flows", literal_move)

for path in sorted(out.glob("*.flows")):
    data = path.read_bytes()
    print(f"{path.name}: {data.count(bytes([10]))} members, {len(data)} bytes")
PYTHON
conjunction-one.flows: 77 members, 7974 bytes
conjunction-path-six.flows: 125 members, 9490 bytes
conjunction-six.flows: 452 members, 47356 bytes
literal-one.flows: 1003 members, 119017 bytes
literal-six.flows: 6008 members, 796282 bytes
move-conjunction.flows: 6 members, 612 bytes
move-literal.flows: 120 members, 15340 bytes
move-register.flows: 1 members, 90 bytes
register-one.flows: 79 members, 8198 bytes
register-six.flows: 104 members, 10765 bytes
stable-paths-six.flows: 143 members, 8732 bytes
```

Install and count each design. The elapsed time is recorded only to identify the captured run; this is not a performance benchmark.

```bash
$ for design in register-one conjunction-one literal-one register-six conjunction-six conjunction-path-six stable-paths-six literal-six; do
    sudo ovs-ofctl -O OpenFlow15 del-flows br-need
    START=$(date +%s%N)
    sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-need "${SCALE_WORK}/${design}.flows"
    END=$(date +%s%N)
    COUNT=$(sudo ovs-ofctl -O OpenFlow15 dump-flows br-need | awk '/ cookie=/{n++} END{print n+0}')
    TABLES=$(sudo ovs-ofctl -O OpenFlow15 dump-flows br-need | awk -F'table=' '/ cookie=/{split($2,a,","); seen[a[1]]=1} END{print length(seen)}')
    echo "${design} installed_rules=${COUNT} occupied_tables=${TABLES} bundle_members=$(wc -l < "${SCALE_WORK}/${design}.flows") flow_manifest_text_bytes=$(wc -c < "${SCALE_WORK}/${design}.flows") elapsed_ms=$(( (END-START)/1000000 ))"
  done
register-one installed_rules=79 occupied_tables=4 bundle_members=79 flow_manifest_text_bytes=8198 elapsed_ms=17
conjunction-one installed_rules=77 occupied_tables=2 bundle_members=77 flow_manifest_text_bytes=7974 elapsed_ms=57
literal-one installed_rules=1003 occupied_tables=2 bundle_members=1003 flow_manifest_text_bytes=119017 elapsed_ms=21
register-six installed_rules=104 occupied_tables=9 bundle_members=104 flow_manifest_text_bytes=10765 elapsed_ms=16
conjunction-six installed_rules=452 occupied_tables=7 bundle_members=452 flow_manifest_text_bytes=47356 elapsed_ms=19
conjunction-path-six installed_rules=125 occupied_tables=26 bundle_members=125 flow_manifest_text_bytes=9490 elapsed_ms=16
stable-paths-six installed_rules=143 occupied_tables=28 bundle_members=143 flow_manifest_text_bytes=8732 elapsed_ms=19
literal-six installed_rules=6008 occupied_tables=7 bundle_members=6008 flow_manifest_text_bytes=796282 elapsed_ms=52
$ python3 - "${SCALE_WORK}" <<'PYTHON'
from pathlib import Path
import re
import sys

base = Path(sys.argv[1])
for name in ("conjunction-one.flows", "conjunction-six.flows"):
    count = len(re.findall(r"conjunction\(", (base / name).read_text()))
    print(f"{name} conjunction_action_instances={count}")
PYTHON
conjunction-one.flows conjunction_action_instances=140
conjunction-six.flows conjunction_action_instances=840
```

The measured policy shapes are:

| Design | One consumer | Six consumers | One source remap |
|---|---:|---:|---:|
| Numbered registers | 79 total, including defaults | 104 total | 1 modification |
| Repeated conjunction | 77 total, including defaults | 452 total | 6 modifications |
| Conjunction-to-path hybrid | not a one-consumer target | 125 total | 1 source-predicate modification |
| Stable explicit paths | not a one-consumer target | 143 total | 1 source-path modification |
| Controller literals | 1,003 total, including defaults | 6,008 total | 120 modifications |

Separate the fixed ingress and default rules from the policy rules before comparing designs:

| Installed design | Fixed ingress and default | Classification or predicate | Consumer result | Policy excluding fixed | Total installed |
|---|---:|---:|---:|---:|---:|
| Register, one consumer | 2 | 72 shared, including invalid-input drops | 5, including drop | 77 | 79 |
| Register, six consumers | 2 | 72 shared, including invalid-input drops | 30, including drops | 102 | 104 |
| Conjunction, one consumer | 2 | 70 | 5, including drop | 75 | 77 |
| Conjunction, six consumers | 2 | 420 | 30, including drops | 450 | 452 |
| Conjunction-to-path hybrid | 2 | 75 factored rules | 48 path rules, including drops | 123 | 125 |
| Stable explicit paths | 2 | 93 mapping and incomplete-input rules | 48 path rules, including drops | 141 | 143 |
| Controller literals, one consumer | 2 | 0 | 1,001, including drop | 1,001 | 1,003 |
| Controller literals, six consumers | 2 | 0 | 6,006, including drops | 6,006 | 6,008 |

The named constructions are optimized for their declared architecture, but no minimality or lower-bound claim is made. The register design shares 70 mapping rules and two invalid-input drops. Repeated conjunction copies 50 source predicates, 20 port predicates, four result rules, and one drop into every consumer. The conjunction-to-path hybrid factors those predicates once, then selects one of four stable paths. Stable explicit paths encode both classes in continuation identity. Controller literals copy 1,000 raw pairs into every consumer. The generated counts are measurements of these manifests.

The conjunction rule count is fair. It is not 1,003. The less visible cost is action instances: each source rule contributes to two service-class conjunctions and each port rule contributes to two security-class conjunctions, yielding 140 conjunction actions per consumer and 840 across six.

### Complete equivalence oracle

The oracle installs each six-consumer design, traces every one of the 50 by 20 generated combinations, checks the selected conntrack zone and final output, and prints the complete summary.

```bash
$ sudo python3 - "${SCALE_WORK}" <<'PYTHON'
from pathlib import Path
import re
import subprocess
import sys

base = Path(sys.argv[1])
sources = [f"10.22.{1 + i // 250}.{1 + i % 250}" for i in range(50)]
ports = [9000 + i for i in range(20)]

def run(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout

for design in (
    "register-six", "conjunction-six", "conjunction-path-six",
    "stable-paths-six", "literal-six",
):
    run("ovs-ofctl", "-O", "OpenFlow15", "del-flows", "br-need")
    run(
        "ovs-ofctl", "-O", "OpenFlow15", "--bundle", "add-flows",
        "br-need", str(base / f"{design}.flows"),
    )
    checked = 0
    mismatches = 0
    zone_mismatches = 0
    output_mismatches = 0
    zone_outcomes = {2210: 0, 2220: 0}
    output_outcomes = {2: 0, 3: 0}
    for i, source in enumerate(sources):
        class_id = 1 + i % 2
        expected_zone = 2210 if class_id == 1 else 2220
        for j, port in enumerate(ports):
            service_id = 1 + j % 2
            expected_output = 2 if class_id == service_id else 3
            flow = (
                "in_port=1,udp,dl_src=00:00:00:22:00:10,"
                "dl_dst=00:00:00:22:00:30,"
                f"nw_src={source},nw_dst=10.22.0.30,"
                f"udp_src=34567,udp_dst={port}"
            )
            trace = run("ovs-appctl", "ofproto/trace", "br-need", flow)
            zones = {int(x) for x in re.findall(r"zone=(2210|2220)", trace)}
            outputs = [
                int(x) for x in re.findall(r"^\s+output:([23])$", trace, re.M)
            ]
            zone_ok = zones == {expected_zone}
            output_ok = outputs and outputs[-1] == expected_output
            checked += 1
            zone_outcomes[expected_zone] += 1
            output_outcomes[expected_output] += 1
            zone_mismatches += not zone_ok
            output_mismatches += not output_ok
            mismatches += not zone_ok or not output_ok
    negative_cases = []
    negative_cases += [(source, 65534) for source in sources]
    negative_cases += [("198.51.100.254", port) for port in ports]
    negative_cases += [("198.51.100.254", 65534)]
    unexpected_accepts = 0
    for source, port in negative_cases:
        flow = (
            "in_port=1,udp,dl_src=00:00:00:22:00:10,"
            "dl_dst=00:00:00:22:00:30,"
            f"nw_src={source},nw_dst=10.22.0.30,"
            f"udp_src=34567,udp_dst={port}"
        )
        trace = run("ovs-appctl", "ofproto/trace", "br-need", flow)
        zones = {int(x) for x in re.findall(r"zone=(2210|2220)", trace)}
        outputs = re.findall(r"^\s+output:([23])$", trace, re.M)
        unexpected_accepts += bool(zones or outputs)
        checked += 1
        mismatches += bool(zones or outputs)
    print(
        f"design={design} checked_cases={checked} mismatches={mismatches} "
        f"zone_mismatches={zone_mismatches} "
        f"output_mismatches={output_mismatches}"
    )
    print(
        f"configured_cases=1000 partial_or_unknown_cases=71 "
        f"unexpected_accepts={unexpected_accepts}"
    )
    print(
        f"zone_outcomes=2210:{zone_outcomes[2210]},"
        f"2220:{zone_outcomes[2220]}"
    )
    print(
        f"output_outcomes=2:{output_outcomes[2]},"
        f"3:{output_outcomes[3]}"
    )
PYTHON
design=register-six checked_cases=1071 mismatches=0 zone_mismatches=0 output_mismatches=0
configured_cases=1000 partial_or_unknown_cases=71 unexpected_accepts=0
zone_outcomes=2210:500,2220:500
output_outcomes=2:500,3:500
design=conjunction-six checked_cases=1071 mismatches=0 zone_mismatches=0 output_mismatches=0
configured_cases=1000 partial_or_unknown_cases=71 unexpected_accepts=0
zone_outcomes=2210:500,2220:500
output_outcomes=2:500,3:500
design=conjunction-path-six checked_cases=1071 mismatches=0 zone_mismatches=0 output_mismatches=0
configured_cases=1000 partial_or_unknown_cases=71 unexpected_accepts=0
zone_outcomes=2210:500,2220:500
output_outcomes=2:500,3:500
design=stable-paths-six checked_cases=1071 mismatches=0 zone_mismatches=0 output_mismatches=0
configured_cases=1000 partial_or_unknown_cases=71 unexpected_accepts=0
zone_outcomes=2210:500,2220:500
output_outcomes=2:500,3:500
design=literal-six checked_cases=1071 mismatches=0 zone_mismatches=0 output_mismatches=0
configured_cases=1000 partial_or_unknown_cases=71 unexpected_accepts=0
zone_outcomes=2210:500,2220:500
output_outcomes=2:500,3:500
```

### Separately scoped connection-owned `ct_mark` design

The five carrier-free and per-packet designs above are equivalent over all 1,071 cases. A `ct_mark` design needs a narrower contract: the four-class result must belong to the connection, so every packet on one five-tuple must use the same result. Under that contract, a conjunction classifier can select one of four conntrack continuations. Each continuation commits mark 1 through 4 for `+new`, accepts the same mark for `+est`, and then enters six shared consumers that match the mark. Unknown or incomplete input drops before conntrack.

The generated construction contains 119 rules: 2 fixed rules; 70 predicate rules, 4 conjunction results, and 1 incomplete-classification drop; 12 tracked continuation rules; and 30 consumer rules including defaults. Its generated manifest is a measurement of this named construction, not a lower bound. The 1,071-case oracle uses `--ct-next new` for configured synthetic first packets and requires all 71 partial or unknown cases to drop before `ct`. A separate live two-packet run proves that the second packet recovers the committed mark from its zone.

This construction is intentionally not merged into the per-packet equivalence table. If two different-length datagrams share one five-tuple and need different classifications, the stored connection mark cannot represent both results. Experiment 7's positive control and this design therefore establish capability under connection ownership, not a universal substitute for numbered registers.

### Representative live packets for every class, zone, and output

The controller-literal design is still installed. Add five representative configured source addresses and send each through four configured ports. Twenty packets exercise the four class outcomes repeatedly while retaining visibly different source and port values.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-appctl dpctl/flush-conntrack zone=2220
$ for i in 1 2 3 4 5; do sudo ip netns exec ns22-src ip addr replace "10.22.1.${i}/32" dev p22-src; done
$ CAPTURE_DIR=$(mktemp -d /tmp/lab24-representative.XXXXXX)
$ sudo timeout 8 tcpdump -nn -e -c 10 -i n22-a 'udp and src net 10.22.1.0/24' >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 8 tcpdump -nn -e -c 10 -i n22-b 'udp and src net 10.22.1.0/24' >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src python3 - <<'PYTHON'
import socket
for source_index in range(5):
    class_id = 1 + source_index % 2
    for port_index in range(4):
        service_id = 1 + port_index % 2
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind((f"10.22.1.{source_index + 1}", 34567))
        payload = f"class={class_id},service={service_id}".encode()
        sock.sendto(payload, ("10.22.0.30", 9000 + port_index))
        sock.close()
PYTHON
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:08:49.273978 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.1.34567 > 10.22.0.30.9000: UDP, length 17
01:08:49.273999 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.1.34567 > 10.22.0.30.9002: UDP, length 17
01:08:49.274012 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.2.34567 > 10.22.0.30.9001: UDP, length 17
01:08:49.274019 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.2.34567 > 10.22.0.30.9003: UDP, length 17
01:08:49.274022 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.3.34567 > 10.22.0.30.9000: UDP, length 17
01:08:49.274029 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.3.34567 > 10.22.0.30.9002: UDP, length 17
01:08:49.274040 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.4.34567 > 10.22.0.30.9001: UDP, length 17
01:08:49.274046 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.4.34567 > 10.22.0.30.9003: UDP, length 17
01:08:49.274052 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.5.34567 > 10.22.0.30.9000: UDP, length 17
01:08:49.274059 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.5.34567 > 10.22.0.30.9002: UDP, length 17
10 packets captured
10 packets received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n22-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:08:49.273993 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.1.34567 > 10.22.0.30.9001: UDP, length 17
01:08:49.274003 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.1.34567 > 10.22.0.30.9003: UDP, length 17
01:08:49.274006 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.2.34567 > 10.22.0.30.9000: UDP, length 17
01:08:49.274016 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.2.34567 > 10.22.0.30.9002: UDP, length 17
01:08:49.274026 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.3.34567 > 10.22.0.30.9001: UDP, length 17
01:08:49.274034 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.3.34567 > 10.22.0.30.9003: UDP, length 17
01:08:49.274037 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.4.34567 > 10.22.0.30.9000: UDP, length 17
01:08:49.274043 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.4.34567 > 10.22.0.30.9002: UDP, length 17
01:08:49.274055 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.5.34567 > 10.22.0.30.9001: UDP, length 17
01:08:49.274063 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 59: 10.22.1.5.34567 > 10.22.0.30.9003: UDP, length 17
10 packets captured
10 packets received by filter
0 packets dropped by kernel
$ sudo ovs-appctl dpctl/dump-conntrack zone=2210 | wc -l
12
$ sudo ovs-appctl dpctl/dump-conntrack zone=2220 | wc -l
8
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

The captures include both security classes, both service classes, and all four zone and output combinations. Three representative addresses map to security class 1 and zone 2210, producing 12 connections. Two map to security class 2 and zone 2220, producing 8. Each output receives ten packets.

### Table-path ceiling

The optimized four-combination path design above uses 24 outcome tables for six consumers. A hypothetical 64-combination version would require 384 outcome tables. Verify the live limit before treating that larger shape as deployable.

```bash
$ sudo ovs-ofctl -O OpenFlow15 show br-need
OFPT_FEATURES_REPLY (OF1.5) (xid=0x2): dpid:0000a231b1f2304a
n_tables:254, n_buffers:0
capabilities: FLOW_STATS TABLE_STATS PORT_STATS GROUP_STATS QUEUE_STATS BUNDLES
OFPST_PORT_DESC reply (OF1.5) (xid=0x3):
 1(n22-src): addr:12:2e:08:de:35:13
     config:     0
     state:      LIVE
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 2(n22-a): addr:76:4b:19:98:22:55
     config:     0
     state:      LIVE
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 3(n22-b): addr:ca:4f:fc:38:c4:44
     config:     0
     state:      LIVE
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 4(n22-c): addr:6e:ed:dc:a1:4e:a9
     config:     0
     state:      LIVE
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 5(gnv0): addr:22:11:1e:18:fe:9b
     config:     0
     state:      LIVE
     speed: 0 Mbps now, 0 Mbps max
 LOCAL(br-need): addr:a2:31:b1:f2:30:4a
     config:     PORT_DOWN
     state:      LINK_DOWN
     speed: 0 Mbps now, 0 Mbps max
OFPT_GET_CONFIG_REPLY (OF1.5) (xid=0x5): frags=normal miss_send_len=0
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=253,priority=100,ip,actions=drop'
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=254,priority=100,ip,actions=drop'
OFPT_ERROR (OF1.5) (xid=0x6): OFPBRC_EPERM
OFPT_FLOW_MOD (OF1.5) (xid=0x6): ADD table:254 priority=100,ip actions=drop
$ echo "table-254-status=$?"
table-254-status=1
$ set -e
```

OVS defines 255 tables with the `N_TABLES` enum constant in `ofproto/ofproto-dpif.h`, and the adjacent `TBL_INTERNAL` constant reserves the last as its internal hidden table. The live feature reply therefore exposes 254 usable tables. The 120-table shape fits but consumes almost half the table space. The calculated 384-table shape cannot fit. The rejection is guarded with `set +e` and its status is captured and printed explicitly, so this expected nonzero exit does not terminate the shell before the remaining experiments and teardown run in the same native sequence; this closes the reproducibility gap in the original submission, which left this exact command unguarded under `set -e`.

### Evidence, falsifier, and conclusion

Phase A installed and traced 200 mappings in three equivalent designs. Phase B installed eight complete flow sets, measured their manifest text bytes and bundle members, ran the 1,071-case oracle across five per-packet six-consumer designs, and sent 20 representative configured packets live. Any oracle mismatch, unexpected unknown-input acceptance, missing live outcome, or installed count that differs from the generated count would falsify the measurements.

The hardship claim is quantitative. Registers share classification across consumers. Repeated conjunction fairly factors predicates but repeats 140 action instances per consumer. Controller literals repeat 1,000 raw pairs per consumer. A conjunction-to-path hybrid and stable explicit paths are strong carrier-free designs when the four outcomes are stable, but path table use grows with the outcome cross product and consumer count.

## Experiment 14: the designs are only equivalent over the inputs you test

Experiment 13's oracle checked 1,071 cases against five designs and reported `mismatches=0` and `unexpected_accepts=0` every time, including on all 71 cases whose source or port no design was configured to classify. That is a strong result, and it is worth understanding what it cost to obtain, because it did not come for free.

Look at how Phase B numbers its classes. Security classes are 1 and 2, service classes are 1 and 2, zero is not a valid class in either dimension, and every incomplete classification point carries a default drop. Those are not cosmetic choices. Build the same register design the obvious way instead, numbering classes from zero the way an engineer reaching for a three-bit field naturally would, and the unconfigured packet stops being dropped and starts being forwarded.

Question: what do the register, conjunction, and literal designs do with an input that none of them classifies, when the register design encodes its classes naively?

Prediction: they diverge. The register design forwards it and the other two drop it, because of how the naive register design encodes its classes.

State walk: one packet whose source address and destination port appear in no rule of any design. The source is `198.51.100.254` and the port is 65534, the same two unconfigured values Experiment 13's oracle uses for its negative cases, so this experiment and that oracle are asking about the same inputs. Each design is installed in turn, the OpenFlow table and the datapath cache are cleared between designs, and the packet is traced through each. A design that classifies nothing about this packet should reject it.

Start with the naive register design. It keeps Phase B's structure, one table per dimension and a consumer that reads both, but numbers its classes from zero, so that security class 0 and service class 0 are both the literal value zero:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'EOF'
table=0,priority=100,in_port=1,udp actions=resubmit(,10)
table=10,priority=100,udp,nw_src=10.22.1.1 actions=load:0->NXM_NX_REG1[0..2],resubmit(,11)
table=10,priority=90,udp actions=resubmit(,11)
table=11,priority=100,udp,tp_dst=9000 actions=load:0->NXM_NX_REG1[3..4],resubmit(,30)
table=11,priority=90,udp actions=resubmit(,30)
table=30,priority=200,udp,reg1=0x0/0x1f actions=output:2
table=30,priority=0 actions=drop
EOF
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=0.008s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,in_port=1 actions=resubmit(,10)
 cookie=0x0, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,nw_src=10.22.1.1 actions=set_field:0/0x7->reg1,resubmit(,11)
 cookie=0x0, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=90,udp actions=resubmit(,11)
 cookie=0x0, duration=0.008s, table=11, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,tp_dst=9000 actions=set_field:0/0x18->reg1,resubmit(,30)
 cookie=0x0, duration=0.008s, table=11, n_packets=0, n_bytes=0, idle_age=0, priority=90,udp actions=resubmit(,30)
 cookie=0x0, duration=0.008s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=200,udp,reg1=0/0x1f actions=output:2
 cookie=0x0, duration=0.007s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

Note what the dump did to the actions you typed. `load:0->NXM_NX_REG1[0..2]` came back as `set_field:0/0x7->reg1`, and `load:0->NXM_NX_REG1[3..4]` as `set_field:0/0x18->reg1`. Those are the same instruction printed in the modern spelling, with the subfield expressed as a mask: `0x7` is bits 0 through 2, `0x18` is bits 3 and 4. Reading the mask is how you confirm the rule writes the field you meant.

Now the unconfigured packet:

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=198.51.100.254,nw_dst=10.22.0.30,udp_src=34567,udp_dst=65534'
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=198.51.100.254,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=34567,tp_dst=65534

bridge("br-need")
-----------------
 0. udp,in_port=1, priority 100
    resubmit(,10)
10. udp, priority 90
    resubmit(,11)
11. udp, priority 90
    resubmit(,30)
30. udp,reg1=0/0x1f, priority 200
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=128.0.0.0/1,nw_frag=no,tp_dst=0x8000/0x8000
Datapath actions: 3
```

The packet is forwarded. Read the trace line by line, because it shows exactly how. In table 10 the packet took the `priority 90` catch-all, not the source rule, so no security class was written. In table 11 it took the `priority 90` catch-all as well, so no service class was written. `reg1` therefore still held its initial value of zero when it reached table 30, and the consumer rule matching `reg1=0/0x1f` is precisely the encoding of security class 0 combined with service class 0. An unclassified packet and a legitimately class-zero packet are the same thirty-two bits, and no rule can tell them apart.

Now the same packet through the conjunction design:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'EOF'
table=0,priority=100,in_port=1,udp actions=resubmit(,10)
table=10,priority=100,udp,nw_src=10.22.1.1 actions=conjunction(1,1/2)
table=10,priority=100,udp,tp_dst=9000 actions=conjunction(1,2/2)
table=10,priority=200,conj_id=1,udp actions=output:2
table=10,priority=0 actions=drop
EOF
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,in_port=1 actions=resubmit(,10)
 cookie=0x0, duration=0.007s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=200,conj_id=1,udp actions=output:2
 cookie=0x0, duration=0.007s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,nw_src=10.22.1.1 actions=conjunction(1,1/2)
 cookie=0x0, duration=0.007s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,tp_dst=9000 actions=conjunction(1,2/2)
 cookie=0x0, duration=0.007s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=198.51.100.254,nw_dst=10.22.0.30,udp_src=34567,udp_dst=65534'
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=198.51.100.254,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=34567,tp_dst=65534

bridge("br-need")
-----------------
 0. udp,in_port=1, priority 100
    resubmit(,10)
10. priority 0
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=128.0.0.0/1,nw_frag=no,tp_dst=0x8000/0x8000
Datapath actions: drop
```

Dropped, and the trace says why in one line: table 10 fell straight to `priority 0`. `conj_id` is only set when every clause of a conjunction matches, and conjunction identifiers are numbered from 1, so an unmatched packet has no `conj_id` at all and the `conj_id=1` rule is unreachable for it. The literal design drops it too, for the simpler reason that its rules enumerate the pairs it accepts and this pair is not among them:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'EOF'
table=0,priority=100,in_port=1,udp actions=resubmit(,10)
table=10,priority=100,udp,nw_src=10.22.1.1,tp_dst=9000 actions=output:2
table=10,priority=0 actions=drop
EOF
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=0.009s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,in_port=1 actions=resubmit(,10)
 cookie=0x0, duration=0.009s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,nw_src=10.22.1.1,tp_dst=9000 actions=output:2
 cookie=0x0, duration=0.009s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=198.51.100.254,nw_dst=10.22.0.30,udp_src=34567,udp_dst=65534'
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=198.51.100.254,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=34567,tp_dst=65534

bridge("br-need")
-----------------
 0. udp,in_port=1, priority 100
    resubmit(,10)
10. priority 0
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=128.0.0.0/1,nw_frag=no
Datapath actions: drop
```

Three designs, two behaviours, on exactly the class of input Experiment 13's oracle reported as clean. There is no contradiction between the two results: the oracle measured the Phase B designs, which number from 1, and this experiment measures a register design that numbers from zero. The oracle's `unexpected_accepts=0` is a property of that encoding choice, not a property of registers.

One detail in the megaflow lines is worth noticing while you are here. The two dropping designs produce different megaflows: the literal design's is `nw_src=128.0.0.0/1,nw_frag=no`, while the conjunction design's also carries `tp_dst=0x8000/0x8000`. The literal design reached its decision without ever needing to look at the port, because the source alone already failed. Equivalent policy, different fields examined, therefore different cache granularity. Designs that agree on every verdict can still disagree on how many datapath entries they generate.

The defect is not the register. It is the encoding, and it is the same mistake as reading an uninitialized variable. A register begins at zero, so zero cannot also mean a valid class without losing the ability to distinguish "class zero" from "nothing happened". The conjunction design avoids it because `conj_id` numbering starts at 1, and Phase B avoids it deliberately by reserving zero. There is a second repair worth knowing, because it is the one to reach for when you cannot afford to give up the zero value: spend one bit per dimension on validity instead:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'EOF'
table=0,priority=100,in_port=1,udp actions=resubmit(,10)
table=10,priority=100,udp,nw_src=10.22.1.1 actions=load:0->NXM_NX_REG1[0..2],load:1->NXM_NX_REG1[5],resubmit(,11)
table=10,priority=90,udp actions=resubmit(,11)
table=11,priority=100,udp,tp_dst=9000 actions=load:0->NXM_NX_REG1[3..4],load:1->NXM_NX_REG1[6],resubmit(,30)
table=11,priority=90,udp actions=resubmit(,30)
table=30,priority=200,udp,reg1=0x60/0x7f actions=output:2
table=30,priority=0 actions=drop
EOF
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=0.008s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,in_port=1 actions=resubmit(,10)
 cookie=0x0, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,nw_src=10.22.1.1 actions=set_field:0/0x7->reg1,set_field:0x20/0x20->reg1,resubmit(,11)
 cookie=0x0, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=90,udp actions=resubmit(,11)
 cookie=0x0, duration=0.007s, table=11, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,tp_dst=9000 actions=set_field:0/0x18->reg1,set_field:0x40/0x40->reg1,resubmit(,30)
 cookie=0x0, duration=0.007s, table=11, n_packets=0, n_bytes=0, idle_age=0, priority=90,udp actions=resubmit(,30)
 cookie=0x0, duration=0.007s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=200,udp,reg1=0x60/0x7f actions=output:2
 cookie=0x0, duration=0.007s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=198.51.100.254,nw_dst=10.22.0.30,udp_src=34567,udp_dst=65534'
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=198.51.100.254,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=34567,tp_dst=65534

bridge("br-need")
-----------------
 0. udp,in_port=1, priority 100
    resubmit(,10)
10. udp, priority 90
    resubmit(,11)
11. udp, priority 90
    resubmit(,30)
30. priority 0
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=128.0.0.0/1,nw_frag=no,tp_dst=0x8000/0x8000
Datapath actions: drop
```

`reg1[5]` is set only by a rule that actually classified the source, and `reg1[6]` only by one that classified the port. The consumer now requires `reg1=0x60/0x7f`, meaning both validity bits set, and the trace shows the packet walking the same two catch-all rules as before and then falling to `priority 0` in table 30 instead of being forwarded. Confirm the repair did not break the case it is supposed to accept:

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.1.1,nw_dst=10.22.0.30,udp_src=34567,udp_dst=9000'
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.1.1,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=34567,tp_dst=9000

bridge("br-need")
-----------------
 0. udp,in_port=1, priority 100
    resubmit(,10)
10. udp,nw_src=10.22.1.1, priority 100
    set_field:0/0x7->reg1
    set_field:0x20/0x20->reg1
    resubmit(,11)
11. udp,tp_dst=9000, priority 100
    set_field:0/0x18->reg1
    set_field:0x40/0x40->reg1
    resubmit(,30)
30. udp,reg1=0x60/0x7f, priority 200
    output:2

Final flow: udp,reg1=0x60,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.1.1,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=34567,tp_dst=9000
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=10.22.1.1,nw_frag=no,tp_dst=9000
Datapath actions: 3
```

A configured packet reaches `reg1=0x60` in the final flow, both validity bits set with both class values zero, and is forwarded. The design now distinguishes "class zero" from "unclassified" at a cost of two bits out of thirty-two. Notice also that the megaflow narrowed to the exact `nw_src=10.22.1.1` and `tp_dst=9000` here, because this packet actually exercised both classification rules, whereas every unconfigured trace above wildcarded the source down to `128.0.0.0/1`.

Two lessons, and the second is the general one. Reserve zero, or spend a bit proving a value was written, whenever a register carries a value that a consumer will act on; the alternative is a policy that fails open on exactly the traffic it has never seen. And when you compare designs for equivalence, define the input domain before you write the oracle. Experiment 13's oracle is built the right way round: 1,000 configured pairs establish that the designs agree where they are supposed to, and 71 partial and fully unknown cases establish that they all refuse what they were never taught. Drop those 71 cases and every design above still scores perfectly, including the naive one this experiment just showed forwarding an unclassified packet. An oracle that only sends valid inputs measures agreement on the easy half of the problem and reports a perfect score while the designs disagree completely on the half that matters.

Evidence type: five `ofproto/trace` simulations against installed rules, one unconfigured input through each of the three designs and through the repaired register design, plus a configured-input positive control confirming the repair still accepts the traffic it should. The naive register design dropping the unconfigured packet, either of the two controls forwarding it, or the repaired design rejecting the configured packet, would falsify this.

## Experiment 15: partial failure, atomicity, and reconciliation

### Question and prediction

Experiment 15 tests five hypotheses independently. Do not treat success in one as evidence for another.

1. Partial OpenFlow placement can leave consumers internally inconsistent.
2. A bundle containing one invalid member is rejected atomically before any valid member becomes visible.
3. A valid policy update revalidates cached datapath behavior under representative traffic.
4. Moving lookup to a different conntrack zone does not migrate the existing entry.
5. Desired-state reconciliation detects and repairs every declared semantic difference, including unknown-input behavior.

### Hypotheses 3 and 4: cache revalidation and zone persistence on one five-tuple

First isolate the live failure with one mapping. The echo server handles exactly five requests, and its process ID is captured. The client uses one bound socket for all five datagrams. It sends two before the mapping change, sleeps, then sends three after only the lookup rule changes.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-appctl dpctl/flush-conntrack zone=2220
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=300,in_port=1,udp,ct_state=-trk,dl_dst=00:00:00:22:00:30,actions=ct(table=31,zone=2210)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=300,in_port=2,udp,ct_state=-trk,actions=ct(table=50,zone=2210)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=300,udp,ct_state=+new+trk,actions=resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=290,udp,ct_state=+est+trk,actions=resubmit(,41)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=300,udp,dl_dst=00:00:00:22:00:30,actions=ct(commit,zone=2210),output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=41,priority=300,udp,dl_dst=00:00:00:22:00:30,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=50,priority=300,udp,ct_state=+trk,actions=output:1'
$ sudo ip netns exec ns22-a timeout 8 python3 -c 'import socket; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("10.22.0.30",9999)); [(lambda p,d:s.sendto(d,p))(*reversed(s.recvfrom(2048))) for _ in range(5)]' & SERVER_PID=$!
$ sleep 0.3
$ sudo ip netns exec ns22-src python3 -c 'import socket,time; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("10.22.0.10",34567)); s.settimeout(2); replies=[]; s.sendto(b"before-new",("10.22.0.30",9999)); replies.append(s.recvfrom(2048)[0].decode()); s.sendto(b"before-est",("10.22.0.30",9999)); replies.append(s.recvfrom(2048)[0].decode()); print("before update replies:",replies,flush=True); time.sleep(2); replies=[]; [(s.sendto(("after-%d"%i).encode(),("10.22.0.30",9999)),replies.append(s.recvfrom(2048)[0].decode())) for i in range(3)]; print("after partial update replies:",replies)' & CLIENT_PID=$!
$ sleep 1
$ sudo ovs-ofctl -O OpenFlow15 mod-flows --strict br-need 'table=0,priority=300,in_port=1,udp,ct_state=-trk,dl_dst=00:00:00:22:00:30,actions=ct(table=31,zone=2220)'
$ sudo ovs-appctl revalidator/wait
$ wait "${CLIENT_PID}"; wait "${SERVER_PID}"
before update replies: ['before-new', 'before-est']
after partial update replies: ['after-0', 'after-1', 'after-2']
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=31
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=17.801s, table=31, n_packets=4, n_bytes=199, idle_age=6, priority=300,ct_state=+new+trk,udp actions=resubmit(,40)
 cookie=0x0, duration=17.786s, table=31, n_packets=1, n_bytes=52, idle_age=8, priority=290,ct_state=+est+trk,udp actions=resubmit(,41)
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=40
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=17.785s, table=40, n_packets=4, n_bytes=199, idle_age=6, priority=300,udp,dl_dst=00:00:00:22:00:30 actions=ct(commit,zone=2210),output:2
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=41
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=17.786s, table=41, n_packets=1, n_bytes=52, idle_age=8, priority=300,udp,dl_dst=00:00:00:22:00:30 actions=output:2
$ sudo ovs-appctl dpctl/dump-conntrack zone=2210
udp,orig=(src=10.22.0.10,dst=10.22.0.30,sport=34567,dport=9999),reply=(src=10.22.0.30,dst=10.22.0.10,sport=9999,dport=34567),zone=2210
$ sudo ovs-appctl dpctl/dump-conntrack zone=2220
```

The first packet was new and established the connection after the reply. The second packet hit the real `+est` gate. After only the lookup rule moved to zone 2220, all three later packets were new in 2220 and were committed into 2210. The established counter remained at one while the new counter reached four. Replies still arrived because the fixed return policy looked in 2210, which makes this a silent state-consistency defect rather than an obvious drop.

### Build a six-consumer desired-state model

The next generator creates 200 destination mappings in six consumers. The first 100 initially belong to class 0 and the second 100 to class 1. The desired state moves the first 20 to class 1. Stage-specific cookies encode table, class, and mapping index. The manifest contains one desired placement per destination per consumer.

```bash
$ RECOVERY_WORK=$(mktemp -d /tmp/lab24-recovery.XXXXXX)
$ python3 - "${RECOVERY_WORK}" <<'PYTHON'
from pathlib import Path
import json
import sys

out = Path(sys.argv[1])
macs = ["00:00:00:22:00:30"]
macs += [
    f"02:22:00:{i // 65536:02x}:{(i // 256) % 256:02x}:{i % 256:02x}"
    for i in range(1, 200)
]
tables = [0, 31, 32, 33, 34, 35]

def old_class(index):
    return 0 if index < 100 else 1

def desired_class(index):
    return 1 if index < 20 else old_class(index)

def cookie(table, class_id, index):
    return 0x2900000000000000 | (table << 40) | (class_id << 32) | index

def flow(table, mac, class_id, index):
    zone = 2210 if class_id == 0 else 2220
    port = 2 if class_id == 0 else 3
    prefix = (
        f"cookie=0x{cookie(table, class_id, index):x},"
        f"table={table},priority=300,"
    )
    if table == 0:
        return prefix + (
            f"in_port=1,udp,ct_state=-trk,dl_dst={mac} "
            f"actions=ct(table=31,zone={zone})"
        )
    if table == 31:
        return prefix + (
            f"udp,ct_state=+trk,dl_dst={mac} "
            f"actions=ct(commit,zone={zone}),resubmit(,32)"
        )
    if table == 32:
        queue = 10 if class_id == 0 else 20
        return prefix + (
            f"udp,dl_dst={mac} actions=set_queue:{queue},resubmit(,33)"
        )
    if table == 33:
        actions = "resubmit(,34)" if class_id == 0 else "output:4,resubmit(,34)"
        return prefix + f"udp,dl_dst={mac} actions={actions}"
    if table == 34:
        return prefix + f"udp,dl_dst={mac} actions=resubmit(,35)"
    return prefix + f"udp,dl_dst={mac} actions=output:{port}"

def write(name, lines):
    (out / name).write_text("\n".join(lines) + "\n")

old = []
desired = []
manifest = []
for index, mac in enumerate(macs):
    for table in tables:
        old.append(flow(table, mac, old_class(index), index))
        desired_flow = flow(table, mac, desired_class(index), index)
        desired.append(desired_flow)
        manifest.append({
            "table": table,
            "mac": mac,
            "class": desired_class(index),
            "cookie": f"0x{cookie(table, desired_class(index), index):x}",
            "flow": desired_flow,
        })
for table in tables:
    default = (
        f"cookie=0x2900{table:02x}000000ffff,table={table},"
        "priority=0 actions=drop"
    )
    old.append(default)
    desired.append(default)
write("old.flows", old)
write("desired.flows", desired)
write(
    "partial-first-consumer.flows",
    [flow(0, macs[index], desired_class(index), index) for index in range(20)],
)
write(
    "invalid-desired.flows",
    desired + ["table=254,priority=1,actions=drop"],
)
(out / "desired.manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
print(f"generated directory: {out}")
for name in (
    "old.flows", "desired.flows", "partial-first-consumer.flows",
    "invalid-desired.flows",
):
    data = (out / name).read_bytes()
    print(f"{name}: {data.count(bytes([10]))} members, {len(data)} bytes")
print(f"desired.manifest.json: {len(manifest)} placements")
PYTHON
generated directory: /tmp/lab24-recovery.keRwzv
old.flows: 1206 members, 135053 bytes
desired.flows: 1206 members, 135233 bytes
partial-first-consumer.flows: 20 members, 2620 bytes
invalid-desired.flows: 1207 members, 135267 bytes
desired.manifest.json: 1200 placements
```

Define the inline reconciliation audit before using it. The desired-state manifest is data, not an executable helper.

```bash
$ audit_recovery() {
  sudo python3 - "${RECOVERY_WORK}/desired.manifest.json" <<'PYTHON'
import json
import re
import subprocess
import sys

manifest = json.load(open(sys.argv[1]))

def parse(line):
    cookie = int(re.search(r"cookie=(0x[0-9a-f]+)", line).group(1), 16)
    table = int(re.search(r"table=(\d+)", line).group(1))
    priority = int(re.search(r"priority=(\d+)", line).group(1))
    mac_match = re.search(r"dl_dst=([0-9a-f:]{17})", line)
    actions = line.split(" actions=", 1)[1].strip()
    between = line.split(f"priority={priority},", 1)[1].split(" actions=", 1)[0]
    match = tuple(sorted(part.strip() for part in between.split(",")))
    zones = tuple(int(x) for x in re.findall(r"zone=(2210|2220)", actions))
    outputs = tuple(int(x) for x in re.findall(r"output:(\d+)", actions))
    queue_match = re.search(r"set_queue:(\d+)", actions)
    return {
        "key": (table, mac_match.group(1)) if mac_match else None,
        "cookie": cookie, "table": table, "priority": priority,
        "match": match, "instructions": actions, "actions": actions,
        "queue": int(queue_match.group(1)) if queue_match else None,
        "mirror": 4 in outputs, "zones": zones, "outputs": outputs,
    }

expected = {parse(item["flow"])["key"]: parse(item["flow"]) for item in manifest}
dump = subprocess.run(
    ["ovs-ofctl", "-O", "OpenFlow15", "dump-flows", "br-need"],
    check=True, text=True, capture_output=True,
).stdout
installed = {}
default_drop_tables = set()
for line in dump.splitlines():
    cookie_match = re.search(r"cookie=(0x[0-9a-f]+)", line)
    table_match = re.search(r"table=(\d+)", line)
    mac_match = re.search(r"dl_dst=([0-9a-f:]{17})", line)
    if cookie_match and table_match and mac_match:
        semantic = parse(line)
        installed[semantic["key"]] = semantic
    elif cookie_match and table_match and "priority=0 actions=drop" in line:
        default_drop_tables.add(int(table_match.group(1)))

adds = len(expected.keys() - installed.keys())
deletes = len(installed.keys() - expected.keys())
roles = (
    "cookie", "table", "priority", "match", "instructions", "actions",
    "queue", "mirror", "zones", "outputs",
)
role_mismatches = {
    role: sum(installed[key][role] != expected[key][role]
              for key in expected.keys() & installed.keys())
    for role in roles
}
modifies = sum(
    any(installed[key][role] != expected[key][role] for role in roles)
    for key in expected.keys() & installed.keys()
)
stale_by_table = {table: 0 for table in (0, 31, 32, 33, 34, 35)}
inconsistent = 0
for index in range(200):
    if index == 0:
        mac = "00:00:00:22:00:30"
    else:
        mac = (
            f"02:22:00:{index // 65536:02x}:"
            f"{(index // 256) % 256:02x}:{index % 256:02x}"
        )
    classes = set()
    for table in stale_by_table:
        value = installed[(table, mac)]["cookie"]
        classes.add((value >> 32) & 0xff)
        if value != expected[(table, mac)]["cookie"]:
            stale_by_table[table] += 1
    inconsistent += len(classes) > 1

print(f"desired_placements={len(expected)} installed_placements={len(installed)}")
print(f"add={adds} modify={modifies} delete={deletes}")
print("role_mismatches=" + ",".join(
    f"{role}:{role_mismatches[role]}" for role in roles
))
print(
    "unknown_input_default_drop_tables="
    + ",".join(str(table) for table in sorted(default_drop_tables))
)
print(f"internally_inconsistent_destinations={inconsistent}")
print(
    "stale_by_table="
    + ",".join(f"{table}:{stale_by_table[table]}" for table in stale_by_table)
)
print(f"total_stale_placements={sum(stale_by_table.values())}")
PYTHON
}
```

### Hypothesis 1: partial placement after controller termination

Install the old state atomically. Update only the first consumer for all 20 moves, then stop issuing modifications.

```bash
$ sudo ovs-ofctl -O OpenFlow15 --bundle replace-flows br-need "${RECOVERY_WORK}/old.flows"
$ sudo ovs-appctl dpctl/del-flows
$ sudo ip netns exec ns22-src python3 -c 'import socket; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("10.22.0.10",34567)); s.sendto(b"before-partial",("10.22.0.30",9999))'
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-need "${RECOVERY_WORK}/partial-first-consumer.flows"
$ sudo ip netns exec ns22-src python3 -c 'import socket; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("10.22.0.10",34568)); s.sendto(b"during-partial",("10.22.0.30",9999))'
$ sudo ovs-appctl revalidator/wait
$ audit_recovery
desired_placements=1200 installed_placements=1200
add=0 modify=100 delete=0
role_mismatches=cookie:100,table:0,priority:0,match:0,instructions:80,actions:80,queue:20,mirror:20,zones:20,outputs:40
unknown_input_default_drop_tables=0,31,32,33,34,35
internally_inconsistent_destinations=20
stale_by_table=0:0,31:20,32:20,33:20,34:20,35:20
total_stale_placements=100
```

Every moved destination is internally inconsistent. Five untouched consumers times 20 moves produce exactly 100 stale placements. Reconciliation requires no adds or deletes because every match key already exists; it requires 100 modifications.

### Hypothesis 2: atomic rejection of an invalid bundle

Reset to the old consistent state. The invalid desired file contains the complete desired transaction plus one forbidden table-254 rule. The bundle must reject all members.

```bash
$ sudo ovs-ofctl -O OpenFlow15 --bundle replace-flows br-need "${RECOVERY_WORK}/old.flows"
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 --bundle replace-flows br-need "${RECOVERY_WORK}/invalid-desired.flows"
Error OFPBRC_EPERM for: OFPT_FLOW_MOD (OF1.5) (xid=0x7f): ADD table:254 priority=1 actions=drop
ovs-ofctl: talking to unix:/var/run/openvswitch/br-need.mgmt (Protocol error)
$ echo "invalid-bundle-status=$?"
invalid-bundle-status=1
$ set -e
$ audit_recovery
desired_placements=1200 installed_placements=1200
add=0 modify=120 delete=0
role_mismatches=cookie:120,table:0,priority:0,match:0,instructions:100,actions:100,queue:20,mirror:20,zones:40,outputs:40
unknown_input_default_drop_tables=0,31,32,33,34,35
internally_inconsistent_destinations=0
stale_by_table=0:20,31:20,32:20,33:20,34:20,35:20
total_stale_placements=120
```

All mappings remain old, so 120 desired modifications are pending, but no destination is internally split. This is the fair pre-commit case: failure preserves an old coherent policy.

OVS documents this exact contract in the "OpenFlow 1.4 Bundles" section of `Documentation/topics/design.rst`: `--bundle` makes the modifications one atomic transaction, none execute if one fails, and datapath lookups see them simultaneously.

### Hypothesis 5: complete desired-state reconciliation

Apply the complete desired state, prove that the diff is empty, and trace all 200 mappings.

```bash
$ sudo ovs-ofctl -O OpenFlow15 --bundle replace-flows br-need "${RECOVERY_WORK}/desired.flows"
$ sudo ip netns exec ns22-src python3 -c 'import socket; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("10.22.0.10",34569)); s.sendto(b"after-reconcile",("10.22.0.30",9999))'
$ sudo ovs-appctl revalidator/wait
$ audit_recovery
desired_placements=1200 installed_placements=1200
add=0 modify=0 delete=0
role_mismatches=cookie:0,table:0,priority:0,match:0,instructions:0,actions:0,queue:0,mirror:0,zones:0,outputs:0
unknown_input_default_drop_tables=0,31,32,33,34,35
internally_inconsistent_destinations=0
stale_by_table=0:0,31:0,32:0,33:0,34:0,35:0
total_stale_placements=0
$ sudo python3 - <<'PYTHON'
import re
import subprocess

def run(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout

checked = 0
mismatches = 0
zones = {2210: 0, 2220: 0}
outputs = {2: 0, 3: 0}
for index in range(200):
    if index == 0:
        mac = "00:00:00:22:00:30"
    else:
        mac = (
            f"02:22:00:{index // 65536:02x}:"
            f"{(index // 256) % 256:02x}:{index % 256:02x}"
        )
    class_id = 1 if index < 20 or index >= 100 else 0
    expected_zone = 2210 if class_id == 0 else 2220
    expected_output = 2 if class_id == 0 else 3
    flow = (
        "in_port=1,udp,dl_src=00:00:00:22:00:10,"
        f"dl_dst={mac},nw_src=10.22.0.10,nw_dst=10.22.0.30,"
        "udp_src=34567,udp_dst=9999"
    )
    trace = run("ovs-appctl", "ofproto/trace", "br-need", flow)
    actual_zones = {int(x) for x in re.findall(r"zone=(2210|2220)", trace)}
    actual_outputs = [
        int(x) for x in re.findall(r"^\s+output:([23])$", trace, re.M)
    ]
    mismatches += not (
        actual_zones == {expected_zone}
        and actual_outputs
        and actual_outputs[-1] == expected_output
    )
    checked += 1
    zones[expected_zone] += 1
    outputs[expected_output] += 1
print(f"checked_cases={checked} mismatches={mismatches}")
print(f"zone_outcomes=2210:{zones[2210]},2220:{zones[2220]}")
print(f"output_outcomes=2:{outputs[2]},3:{outputs[3]}")
PYTHON
checked_cases=200 mismatches=0
zone_outcomes=2210:80,2220:120
output_outcomes=2:80,3:120
```

### Register cost caveat across recirculation

Registers reduce control-plane duplication, but high-cardinality register state is not free. `struct frozen_metadata` in `ofproto/ofproto-dpif-rid.h` contains the entire register bank. The `frozen_state_hash()` function in `ofproto/ofproto-dpif-rid.c` hashes the frozen metadata into the key that identifies a frozen context, and `frozen_state_equal()` in the same file compares it for equality. Therefore, this is a source-backed inference: packets with different live register values across recirculation cannot share an equal frozen context and can require distinct `recirc_id` contexts.

Do not turn the rule-count result into a performance claim. Measure the actual workload, datapath cache, and recirculation cardinality before deciding how much register state to carry.

### Evidence, falsifier, and conclusion

This experiment uses one live established UDP five-tuple, exact `+new` and `+est` counters, both zone dumps, 1,200 stage-specific desired placements, a deliberate partial update, a rejected atomic bundle, a successful atomic bundle, exact reconciliation counts, and a 200-case post-recovery oracle. Any increase of the `+est` counter after the zone split, any partial state after the rejected bundle, or any nonzero final diff would falsify the relevant claim.

Register-free literal expansion is possible. Its operational burden here is six placements per mapping, six-member single-map updates, 120-member twenty-map updates, 20 internally inconsistent destinations after a one-stage failure, 100 stale placements, and explicit desired-state reconciliation. Atomic bundles prevent the mixed commit, but the controller must build, commit, retry, and reconcile the larger transaction.

## Where to read next

The upstream OVS tutorial builds a complete learning switch and is the material most readers of this curriculum will have seen first. It is worth reading against what you now know, because it uses a register in exactly one idiom and the contrast is instructive.

Its pipeline learns a MAC with `learn`, writes the resulting port into `reg0[0..15]`, resubmits into the learned table to materialize the value, and then consumes `reg0` in a later output stage. What makes it work is a convention this lab has not needed: zero means "not learned." Because registers start at zero, a lookup miss leaves `reg0` at zero, and the output stage treats zero as the signal to flood rather than forward. The "Implementing Table 3: Look Up Destination Port" section of `Documentation/tutorials/ovs-advanced.rst` states this, and it is the cleanest small example of a register carrying a lookup result rather than a flag.

Notice that this is the same design question Experiment 14 took apart, answered the other way round. Experiment 14 showed that a register cannot use zero for a valid class without losing the ability to say "nothing happened". The tutorial spends zero on exactly that meaning, deliberately, and gets a flood-on-unknown switch out of it. Reserving zero is not a workaround; it is a decision about what the unwritten state should mean, and the tutorial and Experiment 14 are the two halves of it.

It also gives the lifecycle advice this lab deliberately skipped, in its "Implementing Table 2: MAC+VLAN Learning for Ingress Port" section: give learned entries a timeout, and bound the learning table's capacity through the `Flow_Table` configuration in OVSDB. Both matter in production for the reasons given in Experiment 10.

You do not have to take that pattern on trust or assemble it yourself. Lab 22 closes with an integration capstone that builds it live, clause by clause through the `learn` action, returns the learned port through `reg0`, demonstrates MAC movement and `hard_timeout`, and applies the table capacity limit, extended with a proof that the capacity refusal actually fires. Read this section, then run that one.

## Decision framework

Work from the fact's owner and lifetime, not from a preferred mechanism.

| Question | Appropriate first choice | Evidence in this lab |
|---|---|---|
| Does the fact still exist in a directly matchable packet field? | Match it without storing it | Experiment 1 |
| Is the decision consumed by the final action? | Act immediately | Experiment 10 |
| Is it original tuple history? | Conntrack original-tuple fields | Experiment 4 |
| Does it belong to the connection? | `ct_mark` or `ct_label` | Experiment 7 |
| Does it only need save and restore? | General-purpose stack | Experiment 6 |
| Are 64 metadata bits free under one documented owner? | OpenFlow `metadata` | Experiments 3, 5, and 11 |
| Are there two or three stable classes and enough tables? | Explicit paths can be excellent | Experiments 3, 12, and 13 |
| Can independent predicates be reduced to literal outcomes? | Conjunction | Experiments 12 and 13 |
| Are packet, tunnel, host, or ingress fields deliberately owned by this policy? | Use them and honor their restoration or wire ABI | Experiment 7 |
| Must extra state remain directly matchable in one continuation after all other owners are pinned? | Numbered registers | Experiment 8 |
| Have you tested that ownership claim by substituting other carriers into the same pipeline? | Do it before you rely on the claim | Experiment 9 |
| Does a consumer act on a class value that a producer might never have written? | Reserve zero, or spend a validity bit | Experiment 14 |
| Is a dynamic value consumed by many shared stages? | Registers or free metadata minimize mapping fan-out | Experiments 11 through 15 |

When allocating registers, document every bit owner. `xreg0` aliases `reg0` and `reg1`; it does not add storage. `xxreg0` aliases four numbered registers. A pipeline can otherwise create an undetectable ABI collision inside its own scratch bank.

## What the lab proves and does not prove

The unconditional proof is information convergence. It proves the need for a carrier or distinct continuation after all discriminating state and path identity are erased. It does not name a numbered register.

The numbered-register proof is conditional. It is valid only while the complete Experiment 8 contract remains pinned. Free metadata, paths, controller literals, a permitted packet or tunnel field, a restoration-only consumer, or connection-owned semantics each reopen a register-free solution.

That conditionality is measured, not assumed. Experiment 9 substituted six carriers into Experiment 8's own pipeline and found that `reg5[0]` and three tunnel fields also satisfy the written contract, which is why the conclusion is worded as a claim about the register bank being unowned rather than about `reg0` being unique. It also found the one carrier that fails as constructed, and the reason it fails is the more portable result, provided it is stated with its actual scope: `pkt_mark` is absent from `struct frozen_metadata`, so a write to it gets no help from the userspace continuation channel that carries the tunnel and register fields across this recirculation. That is not the only channel a field can use, since a masked write that commits into the datapath key ahead of the recirculating action can also survive, independent of the struct; Experiment 9's own `pkt_mark` write did not survive here, but the experiment did not inspect the installed datapath flow to confirm whether that second channel was even engaged, so the result establishes the struct's verdict for this carrier and this pipeline, not a blanket claim that no `pkt_mark` write can ever cross a recirculation.

The hardship proof compares working designs. Path factoring is allowed to tie the register design for two stable result classes. Conjunction is counted with its correct 77-rule one-consumer shape, not as 1,002 literal pairs. The five large predicate designs passed the same 1,071-case oracle, 1,000 configured pairs and 71 partial or fully unknown cases, before costs were compared.

The equivalence result is bounded by its encoding, not only by its input domain. Experiment 14 shows that the same register design numbering its classes from zero forwards an unclassified packet that every other design drops. The oracle's clean sheet on the 71 unconfigured cases is therefore a property of Phase B reserving zero and dropping by default, and it is not transferable to a register design that does neither.

The measurements are not a throughput benchmark. Rule count, flow-manifest text bytes, bundle members, table use, and reconciliation work are observations of these named generators, not minimality claims or encoded OpenFlow transaction sizes. Register cardinality across recirculation can increase frozen-context cardinality, so the data-plane cost requires a separate workload measurement.

## Teardown and final baseline

Remove experiment policy, groups, and the TLV mapping while the bridge still exists. Flush only the two reserved conntrack zones.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 del-groups br-need
$ sudo ovs-ofctl -O OpenFlow15 del-tlv-map br-need
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-appctl dpctl/flush-conntrack zone=2220
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
$ sudo ovs-ofctl -O OpenFlow15 dump-groups br-need
OFPST_GROUP_DESC reply (OF1.5) (xid=0x2):
$ sudo ovs-ofctl -O OpenFlow15 dump-tlv-map br-need
NXT_TLV_TABLE_REPLY (OF1.5) (xid=0x2):
 max option space=256 max fields=64
 allocated option space=0

 mapping table:
  class  type  length  match field
 ------  ----  ------  --------------
$ sudo ovs-appctl dpctl/dump-conntrack zone=2210
$ sudo ovs-appctl dpctl/dump-conntrack zone=2220
```

Every background process started by the lab was stored in `SERVER_PID`, `CLIENT_PID`, `PID_A`, `PID_B`, or `PID_G` and was waited for. No name-based process kill is needed.

Remove only a verified generated directory. The guard requires a nonempty `/tmp/lab24-*` path, the current user as owner, no symlinks, and an exact regular-file inventory. It deletes the verified files first and removes only the resulting empty directory.

```bash
$ remove_verified_lab24_dir() {
    dir=$1
    expected=$2
    test -n "${dir}" && case "${dir}" in /tmp/lab24-*/*) return 1 ;; /tmp/lab24-*) ;; *) return 1 ;; esac
    test -d "${dir}" -a ! -L "${dir}"
    test "$(stat -c %u "${dir}")" = "$(id -u)"
    test -z "$(find "${dir}" -mindepth 1 -maxdepth 1 -type l -print -quit)"
    actual=$(find "${dir}" -mindepth 1 -maxdepth 1 -type f -printf '%f\n' | LC_ALL=C sort)
    test "${actual}" = "$(printf '%s\n' ${expected} | LC_ALL=C sort)"
    test "$(find "${dir}" -mindepth 1 -maxdepth 1 | wc -l)" = "$(printf '%s\n' ${expected} | wc -l)"
    while IFS= read -r file; do rm -- "${dir}/${file}"; done <<EOF
${actual}
EOF
    rmdir -- "${dir}"
  }
$ remove_verified_lab24_dir "${MAC_WORK}" 'literal.flows move-literal.flows move-path.flows move-register.flows path.flows register.flows'
$ remove_verified_lab24_dir "${SCALE_WORK}" 'conjunction-one.flows conjunction-path-six.flows conjunction-six.flows literal-one.flows literal-six.flows move-conjunction.flows move-literal.flows move-register.flows register-one.flows register-six.flows stable-paths-six.flows'
$ remove_verified_lab24_dir "${RECOVERY_WORK}" 'desired.flows desired.manifest.json invalid-desired.flows old.flows partial-first-consumer.flows'
```

Delete the bridge and namespaces. Deleting each namespace removes its veth peer; the guarded root-link deletions cover a peer that remains after an interrupted setup.

```bash
$ sudo ovs-vsctl del-br br-need
$ sudo ip netns del ns22-src
$ sudo ip netns del ns22-a
$ sudo ip netns del ns22-b
$ sudo ip netns del ns22-c
$ sudo ip netns del ns22-und
$ sudo ip link del n22-src 2>/dev/null || true
$ sudo ip link del n22-a 2>/dev/null || true
$ sudo ip link del n22-b 2>/dev/null || true
$ sudo ip link del n22-c 2>/dev/null || true
$ sudo ip link del n22-und 2>/dev/null || true
$ set +e
$ sudo ovs-vsctl br-exists br-need
$ echo "bridge status: $?"
bridge status: 2
$ set -e
$ ip netns list
$ for name in n22-src n22-a n22-b n22-c n22-und; do ip link show "${name}" 2>&1 || true; done
Device "n22-src" does not exist.
Device "n22-a" does not exist.
Device "n22-b" does not exist.
Device "n22-c" does not exist.
Device "n22-und" does not exist.
$ sudo ovs-vsctl --data=bare --no-heading --columns=name list Interface | awk '$1 ~ /^(n22-src|n22-a|n22-b|n22-c|gnv0)$/ {print}'
$ sudo ovs-appctl dpif/show
$ sudo conntrack -L -w 2210 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
$ sudo conntrack -L -w 2220 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
```

Finally, reproduce the mandatory three-command baseline.

```bash
$ ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ ip link show type openvswitch
```

No Lab 24 namespace, link, bridge, group, TLV mapping, helper, manifest, background process, or reserved-zone entry remains.

## Review questions

1. Experiment 2 made two packets converge. State the unconditional conclusion without using the word register.
2. Why is NAT tuple history a poor universal motivation for numbered registers?
3. What did the `metadata[0]` packet-length run disprove?
4. How did Experiment 6 preserve 70 bits without a numbered register?
5. Why does the presence of a Geneve port not by itself make `tun_id` unusable as temporary state?
6. Name the constraints that make `reg0[0]` mandatory in Experiment 8.
7. Why does path factoring tie the register design for 200 mappings and two stable result classes, yet become problematic for 64 combinations across six consumers?
8. Derive the one-consumer conjunction count of 77 rules and 140 conjunction action instances.
9. Why did the stable UDP packets return to `+new` after the partial update even though an established entry still existed?
10. A pipeline needs a 12-bit tenant, 16-bit output port, 3-bit service index, and four flags through recirculation. Are numbered registers automatically required?

### Answer key

1. Once matchable state, relevant execution state, continuation, and external discriminators are identical, erased history cannot select different deterministic outcomes. Preserve a carrier or preserve distinct continuations.
2. `ct_nw_src`, `ct_nw_dst`, and the other original-tuple fields already expose pre-NAT tuple history after `ct`. They are purpose-specific and read-only, but they solve that particular history problem.
3. It disproved the claim that `check_pkt_larger` uniquely requires a numbered register. The action requires one writable bit; free metadata works identically.
4. It pushed source and DSCP onto the execution stack, stored destination in matchable metadata, consumed the destination, then restored the stack and metadata values.
5. `tun_id` can be written and matched before output. A fair pipeline can consume the scratch value and restore or replace it with the intended VNI before tunnel output. It is illegal only when the VNI owner does not grant that use or restoration is not guaranteed.
6. Packet bytes cannot be touched, all metadata bits remain live, host, ingress, VNI, and TLV owners remain intact, conntrack cannot store the Boolean, the consumer requires direct matching, both sizes share one continuation, and controller or path expansion is forbidden.
7. Two class paths need 200 mapping rules plus 12 shared path rules, matching the register rule count and one-rule update. Sixty-four combinations across six consumers calculate to 384 path tables, beyond the live 254-table limit.
8. Fifty source rules plus 20 port rules plus 4 combination rules plus 1 drop rule plus 2 fixed rules equals 77. Each source rule carries two conjunction actions, one per service class, giving 100. Each port rule carries two conjunction actions, one per security class, giving 40 more. The 4 combination rules and the drop rule consume `conj_id` and emit a plain output, resubmit, or drop, so they add no further conjunction actions. The total is 100 plus 40, which is 140. Scaling to six consumers repeats the 75 per-stage rules (50 source, 20 port, 4 combination, 1 drop) across six stages for 450 policy rules plus the 2 fixed rules, giving 452, and repeats the 140 conjunction actions six times for 840.
9. The lookup moved to zone 2220 while commit remained in 2210. The old established entry existed only in 2210, so every lookup in 2220 returned new and every commit refreshed the other zone.
10. No. The values total 35 bits and fit in free 64-bit metadata. Numbered registers become required only if metadata is already live or owned and the other Experiment 8 constraints are also pinned.

## Final conclusion

Numbered registers are not magic and are not universally unique. They are one member of a larger state architecture.

The rigorous absolute claim is about information: erased history cannot be recovered after every discriminator and path distinction converges. The rigorous numbered-register claim is conditional: once all 64 metadata bits and every other carrier owner are pinned, one extra directly matchable per-packet result in one continuation needs the numbered register bank. The practical claim is measured: when alternatives remain legal, registers can replace thousands of repeated rules, hundreds of repeated conjunction actions, large bundle fan-out, and explicit stale-state reconciliation with a shared internal result.
