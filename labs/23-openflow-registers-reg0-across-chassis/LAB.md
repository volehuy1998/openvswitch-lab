# Lab 23: OpenFlow registers, `reg0`, and the boundary a packet cannot carry across a tunnel

This lab teaches one small, sharp OpenFlow action and follows it all the way to a surprising consequence. The action is this:

```
actions=load:0x1->NXM_NX_REG0[]
```

Read aloud, that says "write the value 1 into register 0." A register is a scratch pad that travels with a packet as it walks the pipeline.

By the end of this lab you will know how a register survives the conntrack recirculation you met in Labs 18 through 20, and, most importantly, what happens to it at a tunnel: a register is never itself serialized onto the wire, so a packet arriving from the tunnel on the far chassis always starts with every register at zero.

State that precisely, because the imprecise version of this sentence is a trap. It is not that OVS is incapable of moving a decision between chassis. Geneve was designed to carry metadata in option TLVs, and OVS exposes mapped `tun_metadata` fields for exactly that purpose. What is true is narrower and is what you will measure here: a register is not automatically carried, and a plain Geneve port configured with nothing but `options:key=42`, which is what this testbed builds, puts no register content on the wire at all. To move a value across, you must deliberately encode it into something that is transmitted.

That distinction is the reason a system like OVN both recomputes its chassis-local flags on every chassis and, separately, goes to real trouble to serialize the specific values that must survive the hop. You will prove the first half live across two real hosts.

This is an advanced lab, and it has two prerequisites rather than one.

Read Lab 22 first. That lab teaches the register itself from zero on a single bridge: writing whole registers and bit slices, the difference between an exact match and a masked match, the `move` action, the `xreg` overlap, and the switch boundary measured with a patch port. This lab assumes all of it and does not reteach any of it. If you have not written a `load:` action before, start there, because everything below uses registers as a tool rather than explaining them.

Read Labs 18 through 21 as well. This lab reuses the two-chassis Geneve testbed built in Lab 21: two physical hosts, one Geneve tunnel between them, one overlay tenant subnet. If the words underlay, overlay, VNI, `ct()`, `recirc_id`, zone, or `ct_state` are not yet automatic for you, read those labs first, because this one leans on all of them and reintroduces only what is new.

What this lab adds is the boundary question. Lab 22 measured a register dying at a patch port between two bridges on one machine. Here the boundary is a tunnel between two physical machines, and the question becomes what you must do instead when a value genuinely has to reach the far chassis.

Everything below is a live capture from the two switches on this testbed at OVS 2.17.9, built from source on both hosts. Source citations point into the OVS tree checked out at tag v2.17.9. Paths are given relative to the tree, for example `include/openvswitch/meta-flow.h:986`.

---

## Cisco framing before any OVS detail

You have used per-packet scratch state on a Cisco box, even if you never called it that.

When a Cisco router classifies a packet, it often stamps an internal label on it that later stages read. Under the Modular QoS CLI, a policy-map class can set a `qos-group`, and a later QoS policy can match that `qos-group`. (The class-map does the classifying; the action that sets the value lives in the policy-map. The distinction matters when you go looking for the configuration.) The result is a number attached to the packet inside the box, invisible on the wire, used only to carry a decision from the stage that made it to the stage that acts on it. The router decides something early ("this came from the guest interface," "this is web traffic"), writes it into an internal field, and consults it later without having to redo the classification.

Two properties of that Cisco scratch state matter here. They are a useful first approximation to OVS rather than an exact correspondence, and the places where the approximation breaks are worth naming before you rely on it.

First, the scratch state travels with the packet through the box but is not a header field. It lives in the platform's per-packet metadata, not in the Ethernet, IP, or TCP headers. Nothing about it is on the wire. This property does carry over to OVS exactly, and it is the foundation of the whole lab.

Second, and following directly from the first, the scratch state does not survive leaving the box. When the router forwards the packet out an interface, the `qos-group` is gone. The next router sees a fresh packet and, if it wants a similar decision, must classify it again from scratch. The only way to carry a decision to the next hop is to write it into something that is on the wire: a DSCP value, a VLAN tag, an MPLS label, a tunnel header field.

Where the analogy stops being safe:

A `qos-group` is a single-purpose value consumed by the QoS engine, set as one whole integer. An OpenFlow register is general-purpose, means whatever the pipeline author decides, and can be written and matched one bit at a time. Lab 22 built that bit-level behavior up from scratch.

The scope word "box" is wrong for OVS, and imprecise enough to cause real errors. An OVS register is scoped to one traversal of one OpenFlow switch, not to a physical machine. A single host commonly runs several bridges, and a register does not survive the hop from one bridge to the next even though the packet never left the machine. Lab 22 measured exactly that with a patch port. Throughout this lab, read "switch" or "pipeline" and not "host."

The behavior of Cisco internal metadata across an ASIC recirculation is platform-specific, and on many platforms it is cleared. Do not carry an assumption in either direction. Experiment 4 measures what OVS actually does across a `ct()` recirculation, and the answer there is a measurement rather than an inheritance from the analogy.

An OpenFlow register is precisely this per-packet scratch state, exposed as a field you can `load` and `match` by hand. `reg0` is the first of sixteen such registers. This lab is the story of those two Cisco properties, made literal and proven with live captures: a register travels with the packet inside one switch (across tables, and even across the conntrack recirculation), and a register does not cross the tunnel to the other switch, because it is not a header field. To carry a value to the far chassis you must put it in something that is on the wire, and in this testbed the only such thing is the Geneve VNI.

---

## The one idea to hold in your head

Everything in this lab turns on the difference between two kinds of thing that a packet can carry.

- A register is switch-local scratch. It exists only inside `ovs-vswitchd` while the pipeline runs. You write it with `load`, you read it with a match, and it rides with the packet from table to table and across a `ct()` recirculation. When the packet leaves the switch, the register is gone. When a packet arrives at a switch, every register starts at zero.
- A header field is on the wire. The destination MAC, the IP addresses, the TCP ports, and, for an encapsulated packet, the Geneve VNI are all real bytes in a real frame. They cross the tunnel because they are physically transmitted.

Hold this contrast: registers are local scratch that never leave the switch; header fields are bytes that do. The register 0 you are about to master is the clearest possible example of the first kind, and the Geneve VNI you carried in Lab 21 is the clearest example of the second. The centerpiece experiment of this lab puts them side by side on the wire between two hosts.

---

## What a register is, in the source

Before writing one, see the definition rather than trusting a description. OpenFlow in OVS provides sixteen general-purpose registers named `reg0` through `reg15`. They are defined in `include/openvswitch/meta-flow.h`, and the block for the numbered registers begins at `include/openvswitch/meta-flow.h:986`:

```c
    /* "reg<N>".
     *
     * Nicira extension scratch pad register with initial value 0.
     *
     * Type: be32.
     * Maskable: bitwise.
     * Formatting: hexadecimal.
     * Prerequisites: none.
     * Access: read/write.
     * NXM: NXM_NX_REG0(0) since v1.1.        <0>
```

Four facts from that comment shape the entire lab. Each register is a `be32`, a 32-bit field, so it holds values from `0x0` to `0xffffffff`. Its initial value is 0, which is why an untouched register always reads zero. It is maskable bitwise, which means you can write and match individual bits, not just the whole field. And its NXM name, the token you type in a flow, is `NXM_NX_REG0` for register 0 (`NXM` stands for Nicira Extended Match, the naming scheme OVS uses for fields that predate the OpenFlow standard's own names).

The storage itself lives in the in-memory structure that represents a packet during translation, `struct flow`, at `include/openvswitch/flow.h:104`:

```c
    uint32_t regs[FLOW_N_REGS]; /* Registers. */
```

with `FLOW_N_REGS` fixed at 16 (`include/openvswitch/flow.h:33`). So a register is one `uint32_t` slot in the per-packet flow structure the switch carries through the pipeline. That is the whole of it: sixteen 32-bit scratch slots, each starting at zero, each readable and writable bit by bit. The rest of this lab is what you can do with them and where they stop.

---

## Topology

Two physical hosts, one Geneve tunnel, one overlay tenant subnet, exactly as in Lab 21. Chassis A hosts the client VM-A; Chassis B hosts the server VM-B. The tunnel rides the `ens36` underlay; the SSH control channel rides the separate `ens33` management network so tunnel traffic can never disturb it.

```topology
        Chassis A  (host 10.99.99.250)                  Chassis B  (host 10.99.99.249)
        self-compiled OVS 2.17.9                         self-compiled OVS 2.17.9
  +----------------------------------+            +----------------------------------+
  |           bridge br-int          |            |           bridge br-int          |
  |                                  |            |                                  |
  |  a-br (ofport 1)  gnv0 (ofport 10)|           | gnv0 (ofport 10)  b-br (ofport 1)|
  |      |            [genev_sys_6081]|           |[genev_sys_6081]        |         |
  +------|-------------------|--------+            +--------|--------------|---------+
         |                   |                              |              |
     +--------+          ens36                            ens36        +--------+
     | ns-a   |       10.99.99.250 ==== Geneve UDP 6081, VNI 0x2a ==== 10.99.99.249  | ns-b   |
     |10.0.0.10|                     (underlay; control plane rides ens33 mgmt)      |10.0.0.20|
     |00:..:0a|                                                                      |00:..:0b|
     +--------+                                                                      +--------+

  Overlay tenant subnet : 10.0.0.0/24   (VM-A 10.0.0.10 on A, VM-B 10.0.0.20 on B)
  Underlay (tunnel)     : 10.99.99.0/24 on ens36   (A .250, B .249)
  Geneve key (VNI)      : 42 = 0x2a, identical on both gnv0 ports

  reg0 is host-local scratch on each chassis. It is NOT a header field, so it does
  NOT cross the tunnel. Only the VNI (tun_id 0x2a) is written into the Geneve header
  and therefore travels on the wire. A packet arriving from the tunnel always has
  reg0 = 0, no matter what the sending chassis loaded into it.
```

---

## Baseline evidence

Before building anything, prove both machines are empty. Run the three standard commands on each chassis. Chassis B is the machine you are typing on; Chassis A you reach over the management network with SSH.

On Chassis B (10.99.99.249), the local host:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

On Chassis A (10.99.99.250), reached over the management network:

```bash
$ sudo ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    ovs_version: "2.17.9"
```

On both hosts the netns list is empty and `ovs-vsctl show` prints only the bare Open vSwitch record with no bridges. The two record UUIDs differ because they are two independent OVS instances on two independent machines. Confirm also that the kernel Geneve module and connection tracking are present on the host you will capture from, Chassis B:

```bash
$ lsmod | grep -E '^(geneve|openvswitch|nf_conntrack) '
geneve                 45056  0
openvswitch           176128  4
nf_conntrack          172032  5 nf_nat,nfnetlink_cttimeout,openvswitch,nf_conntrack_netlink,nf_conncount
```

Both OVS daemons in this lab are built from source, not from the distribution package, matching the setup you established for Lab 21. The register mechanics in this lab are stock OpenFlow and work identically on a packaged 2.17.9 daemon; the source build matters only for the citations and for consistency with the rest of the arc.

---

## Enable the debug lens on both chassis

As in the last several labs, raise the three pipeline modules to debug level on the file destination, and disable the shared rate limiter on the `dpif` module so the install and upcall lines are never dropped (the reason for that second step is the shared `dpmsg_rl` token bucket you dissected in Lab 18). Do this on both hosts, because in a two-chassis lab the slow-path work is split between the two daemons and you will want to read each half in its own host's log.

On each chassis:

```bash
$ sudo ovs-appctl vlog/set ofproto_dpif_upcall:file:dbg
$ sudo ovs-appctl vlog/set ofproto_dpif_xlate:file:dbg
$ sudo ovs-appctl vlog/set dpif:file:dbg
$ sudo ovs-appctl vlog/disable-rate-limit dpif
$ sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
dpif               OFF        ERR        DBG    (rate limiting disabled)
ofproto_dpif_upcall   OFF        ERR        DBG
ofproto_dpif_xlate   OFF        ERR        DBG
```

Remember that these levels are runtime state only; an `ovs-vswitchd` restart returns every module to `file:info`, so re-run these four commands after any restart.

---

## Build the topology

Build one bridge per chassis, each with a local veth-backed namespace host and one Geneve port pointing at the other chassis. This is the same build as Lab 21, so the reasoning behind each detail (IPv6 disabled to silence multicast noise, a fixed MAC and `ofport_request` for stable numbering, a static ARP entry so no ARP ever enters the bridge) is unchanged. The only value you set that carries meaning later is the Geneve `key=42`, which becomes the VNI `0x2a` on the wire.

On Chassis A (10.99.99.250):

```bash
$ sudo ovs-vsctl add-br br-int
$ sudo ip netns add ns-a
$ sudo ip link add a-ns type veth peer name a-br
$ sudo ip link set a-ns netns ns-a
$ sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ip netns exec ns-a ip link set lo up
$ sudo ip netns exec ns-a ip link set a-ns address 00:00:00:00:00:0a
$ sudo ip netns exec ns-a ip addr add 10.0.0.10/24 dev a-ns
$ sudo ip netns exec ns-a ip link set a-ns up
$ sudo ip link set a-br up
$ sudo ovs-vsctl add-port br-int a-br -- set interface a-br ofport_request=1
$ sudo ovs-vsctl add-port br-int gnv0 -- set interface gnv0 type=geneve options:remote_ip=10.99.99.249 options:key=42 ofport_request=10
$ sudo ip netns exec ns-a ip neigh replace 10.0.0.20 lladdr 00:00:00:00:00:0b dev a-ns
```

On Chassis B (10.99.99.249):

```bash
$ sudo ovs-vsctl add-br br-int
$ sudo ip netns add ns-b
$ sudo ip link add b-ns type veth peer name b-br
$ sudo ip link set b-ns netns ns-b
$ sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ip netns exec ns-b ip link set lo up
$ sudo ip netns exec ns-b ip link set b-ns address 00:00:00:00:00:0b
$ sudo ip netns exec ns-b ip addr add 10.0.0.20/24 dev b-ns
$ sudo ip netns exec ns-b ip link set b-ns up
$ sudo ip link set b-br up
$ sudo ovs-vsctl add-port br-int b-br -- set interface b-br ofport_request=1
$ sudo ovs-vsctl add-port br-int gnv0 -- set interface gnv0 type=geneve options:remote_ip=10.99.99.250 options:key=42 ofport_request=10
$ sudo ip netns exec ns-b ip neigh replace 10.0.0.10 lladdr 00:00:00:00:00:0a dev b-ns
```

Confirm each chassis. On Chassis A:

```bash
$ sudo ovs-vsctl --columns=name,ofport,type,options list interface a-br gnv0
name                : a-br
ofport              : 1
type                : ""
options             : {}
name                : gnv0
ofport              : 10
type                : geneve
options             : {key="42", remote_ip="10.99.99.249"}
$ sudo ip netns exec ns-a ip -brief addr show
lo               UNKNOWN        127.0.0.1/8 
a-ns@if11        UP             10.0.0.10/24 
$ sudo ip netns exec ns-a ip neigh show
10.0.0.20 dev a-ns lladdr 00:00:00:00:00:0b PERMANENT
```

On Chassis B:

```bash
$ sudo ovs-vsctl --columns=name,ofport,type,options list interface b-br gnv0
name                : b-br
ofport              : 1
type                : ""
options             : {}
name                : gnv0
ofport              : 10
type                : geneve
options             : {key="42", remote_ip="10.99.99.250"}
$ sudo ip netns exec ns-b ip -brief addr show
lo               UNKNOWN        127.0.0.1/8 
b-ns@if49        UP             10.0.0.20/24 
$ sudo ip netns exec ns-b ip neigh show
10.0.0.10 dev b-ns lladdr 00:00:00:00:00:0a PERMANENT
```

On each chassis the local host is `ofport` 1 and the Geneve port `gnv0` is `ofport` 10. The veth peer indices (`if11`, `if49`) are assigned by the kernel and will differ on your machine; nothing depends on them. The tunnel is now up but no flows are installed, so nothing forwards yet. That is deliberate: the first experiments write flows by hand.

---

## Experiment 1: the whole-register load, `load:0x1->NXM_NX_REG0[]`

Start with the exact action this lab is named for. Install a two-rule pipeline on Chassis A. Table 0 loads the value 1 into the whole of register 0 and resubmits to table 10. Table 10 matches packets whose `reg0` equals 1 and outputs them to the tunnel. Then use `ofproto/trace`, the tool from Lab 18 that walks a hypothetical packet through the pipeline and prints each step, the OVS equivalent of a Cisco `packet-tracer`.

On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flow br-int "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-int "table=10,priority=100,ip,reg0=0x1 actions=output:10"
$ sudo ovs-ofctl dump-flows br-int
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.013s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)
 cookie=0x0, duration=0.006s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0x1 actions=output:10
```

Read the `load` action carefully, because every field of it is deliberate. `load` is the OpenFlow action that writes an immediate value into a field. The value is `0x1`, the literal 1. The destination is `NXM_NX_REG0`, register 0. The `[]` after the destination is a bit range, and an empty range means the entire field, all 32 bits. So `load:0x1->NXM_NX_REG0[]` means "set register 0 to the value 1." In table 10, `reg0=0x1` is a match: it fires only for packets whose register 0 currently holds 1. Now trace an ICMP packet from VM-A toward VM-B:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[]
    resubmit(,10)
10. ip,reg0=0x1, priority 100
    output:10
     -> output to kernel tunnel

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_ecn=0,nw_frag=no
Datapath actions: set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

Follow the packet. In table 0 it matches the ingress rule, runs `load:0x1->NXM_NX_REG0[]`, and resubmits to table 10. In table 10 it now matches `reg0=0x1`, because the load in the previous table set register 0 to 1, and it is output to port 10, the Geneve tunnel (the trace annotates this as `output to kernel tunnel`). The single most important line is the one that begins `Final flow:`. It reports the translation state at the end of the pipeline, and it now includes `reg0=0x1`, where the opening `Flow:` line had no `reg0` at all. The `load` action is what put it there.

Be careful about what `Final flow:` is. It is a formatted view of `ovs-vswitchd`'s internal translation state, not a description of bytes in a frame. No register is ever attached to a packet buffer and no packet capture on the wire will ever show you one. Lab 22 demonstrated the difference sharply: a packet crossing a patch port carried `reg0=0xabcd` in the `Final flow:` line while the receiving bridge matched `reg0=0`, because the receiving pipeline genuinely started from zero. Read `Final flow:` as "what translation ended up computing," not as "what the packet is carrying."

With that caveat stated, this is the whole of `load:0x1->NXM_NX_REG0[]`: it records a value that a later table in this same pipeline can test. It is a note the ingress table writes for the policy table to read.

---

## Experiment 2: writing single bits and ranges, the meaning of `[]`

The `[]` in the last experiment meant "the whole 32-bit register." The register is maskable bitwise, so you can also write one bit or a range of bits. This matters enormously in practice, because a single 32-bit register is almost never used to hold one number; it is used to hold many independent one-bit or few-bit flags at once. See the addressing first.

Load two separate single bits, bit 0 and bit 1, and match the combined result. On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flow br-int "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],load:0x1->NXM_NX_REG0[1],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-int "table=10,priority=100,ip,reg0=0x3 actions=output:10"
$ sudo ovs-ofctl dump-flows br-int
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.012s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],load:0x1->NXM_NX_REG0[1],resubmit(,10)
 cookie=0x0, duration=0.005s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0x3 actions=output:10
```

`NXM_NX_REG0[0]` names bit 0 of the register; `NXM_NX_REG0[1]` names bit 1. Each `load:0x1->...[N]` sets that one bit to 1. Setting bit 0 gives the value `0x1`; also setting bit 1 adds `0x2`; together they make `0x3`. Trace it and read the value:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" | grep -E "load:|reg0|Final flow"
    load:0x1->NXM_NX_REG0[0]
    load:0x1->NXM_NX_REG0[1]
10. ip,reg0=0x3, priority 100
Final flow: icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

Two independent single-bit writes produced `reg0=0x3`, and the table 10 rule matching `reg0=0x3` fired. (The command above is piped through `grep` only to show the three relevant lines; the full trace is the same shape as Experiment 1.)

A range wider than one bit works the same way, with the value shifted into position. Load the value `0x5` into bits 4 through 7:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flow br-int "table=0,priority=100,ip,in_port=1 actions=load:0x5->NXM_NX_REG0[4..7],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-int "table=10,priority=100,ip actions=output:10"
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" | grep -E "load:|Final flow"
    load:0x5->NXM_NX_REG0[4..7]
Final flow: icmp,reg0=0x50,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

The value `0x5` written into bits 4 through 7 lands as `0x50`, because bit 4 has place value 16, so `0x5` shifted left by four bits is `0x50`. The range notation `[a..b]` places the value starting at bit `a`. This is the same idea as writing a small field inside a wider register: you name where it goes with the bit range, and the value is positioned there.

So the syntax has three forms you will meet constantly: `NXM_NX_REG0[]` for the whole register, `NXM_NX_REG0[N]` for a single bit `N`, and `NXM_NX_REG0[a..b]` for the bits from `a` to `b` inclusive. The rest of this lab uses the whole-register and single-bit forms, because those are what carry decisions.

---

## Experiment 3: a register as a decision flag carried across tables

The reason to write a register is to carry a decision from the table that makes it to a later table that acts on it, without recomputing the decision. This is exactly the Cisco `qos-group` pattern from the framing. Build the smallest useful version: table 0 records which side a packet arrived from by setting a single flag bit in `reg0`, and a later table reads that bit.

The convention this lab uses throughout is `reg0` bit 0 meaning "this packet entered from the local virtual machine." A packet from the local VM sets the bit; a packet from the tunnel does not. Install a pipeline that stamps that flag, runs the conntrack lookup you know from Lab 18, and, in the policy table, tests the flag. On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1001)
table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
table=20,priority=110,ip,ct_state=+new+trk,reg0=0x1 actions=ct(commit,zone=1001),resubmit(,30)
table=20,priority=100,ip,ct_state=+inv+trk actions=drop
table=20,priority=10,ip actions=drop
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
EOF
$ sudo ovs-ofctl dump-flows br-int
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=10 actions=resubmit(,10)
 cookie=0x0, duration=0.006s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=1001)
 cookie=0x0, duration=0.006s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=0.006s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg0=0x1 actions=ct(commit,zone=1001),resubmit(,30)
 cookie=0x0, duration=0.006s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=0.006s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
 cookie=0x0, duration=0.006s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
 cookie=0x0, duration=0.006s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
```

Notice the structure. Table 0 has two ingress rules. A packet arriving on `in_port=1`, the local VM, runs `load:0x1->NXM_NX_REG0[0]` and sets the flag. A packet arriving on `in_port=10`, the tunnel, resubmits without setting anything, so its `reg0` stays at its initial zero. The policy in table 20, at priority 110, matches `ct_state=+new+trk,reg0=0x1`: a brand new connection that also carries the local-origin flag. That single `reg0=0x1` match is the decision "only local traffic may open a new connection," carried from table 0 to table 20. This is the same job `reg14` did in Lab 19, done here with `reg0`. The next experiment traces a packet through this pipeline and confirms the flag survives the part of the pipeline that clears everything else.

---

## Experiment 4: the register survives the `ct()` recirculation

In Lab 20 you proved, from the `frozen_metadata` structure in the source, that registers, metadata, and the input port are checkpointed across a conntrack recirculation, while the conntrack fields are supplied fresh by the lookup. This experiment shows that for `reg0`, using the pipeline from Experiment 3.

One clarification on the mechanism before reading the output, because the loose description of `ct()` will mislead you later. It is tempting to picture one packet whose `ct_state` is erased and then refilled. The documented model is a fork: a non-committing `ct()` sends a copy of the packet to the connection tracker and reinjects it into the pipeline at the specified table with conntrack metadata now populated, while ordinary pipeline metadata such as the registers is restored from the frozen checkpoint. It is a reinjection with a restored context, not an in-place edit of one packet's fields.

The evidence below comes from `ofproto/trace`, which is a simulator: it walks a hypothetical packet through the pipeline and prints the translation. It shows the logic faithfully and it is not proof that a real packet moved. Experiments 8 and 10 supply live evidence, from flow counters and from the debug log respectively. Trace a new ICMP request from VM-A:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
    resubmit(,10)
10. ct_state=-trk,ip, priority 100
    ct(table=20,zone=1001)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(zone=1001),recirc(0x14)

===============================================================================
recirc(0x14) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0x14,ct_state=new|trk,ct_zone=1001,eth,icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
    thaw
        Resuming from table 20
20. ct_state=+new+trk,ip,reg0=0x1, priority 110
    ct(commit,zone=1001)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,30)
30. ip,dl_dst=00:00:00:00:00:0b, priority 100
    output:10
     -> output to kernel tunnel

Final flow: recirc_id=0x14,eth,icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0x14,ct_state=+new-est+trk,eth,ip,in_port=1,dl_dst=00:00:00:00:00:0b,nw_ecn=0,nw_frag=no
Datapath actions: ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

Read this in two halves, split by the recirculation banner. In the first half the packet enters table 0, sets `reg0` bit 0, reaches table 10, and hits `ct()`. As in every conntrack lab, `ct()` cannot finish in place: it freezes the packet, runs the connection lookup, and resumes the pipeline at a new `recirc_id`, here `0x14`. Crucially, look at the `Flow:` line in the second half, the resumed pass. It still reads `reg0=0x1`. The register you set before the recirculation is intact after it. Then in table 20 the resumed packet matches `ct_state=+new+trk,reg0=0x1`, exactly the local-origin-new-connection rule, and is committed and forwarded.

This is the same lesson Lab 20 drew from the source, now visible in the translation: registers are checkpointed across the freeze and thaw, while the conntrack fields are supplied by the lookup on the reinjected copy. That is precisely why a decision made in table 0, before `ct()` ever runs, is still readable in table 20, after the recirculation. The register carries the ingress decision across the one boundary inside the switch where the conntrack fields are replaced.

Note the scope of what was just shown, so it does not get overextended. The register survived a recirculation inside a single pipeline. That is a different boundary from the switch boundary Lab 22 measured with a patch port, and different again from the tunnel boundary Experiment 5 is about to measure. Surviving one of these implies nothing about the others; each has to be measured on its own.

---

## Experiment 5: the register does not cross the tunnel, but the VNI does

Here is the boundary a register cannot cross. Inside one switch, `reg0` survives every table and even the recirculation. But when a packet leaves the switch over the Geneve tunnel, the register is gone, because it is not a header field. The receiving chassis sees the packet with `reg0` back at its initial zero. Prove it with live traffic and counters across the two hosts.

Install a simple reg0-reading forwarder on each chassis. Table 0 sets bit 0 for local-VM traffic (`in_port=1`) and leaves it clear for tunnel traffic (`in_port=10`). Table 10 has two counting rules: one matches `reg0=0x1` and one matches `reg0=0` (a register that is exactly zero). Whichever rule a packet hits, its counter increments, and reading the counters afterward tells you what `reg0` held. Both rules then resubmit to table 20, which forwards by destination MAC. No conntrack here; this experiment is only about the register.

On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,reg0=0x1 actions=resubmit(,20)
table=10,priority=90,ip,reg0=0 actions=resubmit(,20)
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
EOF
```

On Chassis B (the same pipeline, with the output ports mirrored because here the local VM is on `ofport` 1 and the tunnel is `ofport` 10):

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,reg0=0x1 actions=resubmit(,20)
table=10,priority=90,ip,reg0=0 actions=resubmit(,20)
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:1
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:10
EOF
```

Flush the datapath cache on both hosts so the counts start clean, then send two pings from VM-A to VM-B. On Chassis A:

```bash
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
2 packets transmitted, 2 received, 0% packet loss, time 1002ms
rtt min/avg/max/mdev = 0.352/0.726/1.100/0.374 ms
```

Now read the table 10 counters on each host. On Chassis A:

```bash
$ sudo ovs-ofctl dump-flows br-int | grep "table=10"
 cookie=0x0, duration=1.548s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=100,ip,reg0=0x1 actions=resubmit(,20)
 cookie=0x0, duration=1.548s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=90,ip,reg0=0 actions=resubmit(,20)
```

On Chassis B:

```bash
$ sudo ovs-ofctl dump-flows br-int | grep "table=10"
 cookie=0x0, duration=1.541s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=100,ip,reg0=0x1 actions=resubmit(,20)
 cookie=0x0, duration=1.541s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=90,ip,reg0=0 actions=resubmit(,20)
```

This is the whole proof, and it is worth reading slowly. Two echo requests left VM-A, and two echo replies came back from VM-B, so each host handled two packets in each direction.

On Chassis A, the `reg0=0x1` rule counted 2 and the `reg0=0` rule counted 2. The two that matched `reg0=0x1` are VM-A's two echo requests: they entered on `in_port=1`, the local VM, so table 0 set the flag. The two that matched `reg0=0` are the two echo replies coming back from VM-B: they entered on `in_port=10`, the tunnel, so the flag was never set and the register read zero.

Now Chassis B tells the decisive half. There too the `reg0=0x1` rule counted 2 and the `reg0=0` rule counted 2. The two that matched `reg0=0x1` are VM-B's two replies, which entered on its local `in_port=1`. But the two that matched `reg0=0` are VM-A's two echo requests, arriving from the tunnel. Those are the exact same packets that, one moment earlier on Chassis A, carried `reg0=0x1`. Chassis A set the flag on them, then encapsulated and sent them. They arrived at Chassis B with `reg0=0`. The register did not cross.

Contrast that with what did cross. Look at the datapath megaflow that Chassis B built for the packet arriving from the tunnel:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | grep "in_port(genev_sys_6081)"
ufid:32f5fc26-4097-48f1-a921-f6cd81e00eaf, recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:b-br
```

The key of this flow contains `tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,...)`. The VNI, `tun_id=0x2a`, is present, because it is a real field in the Geneve header that physically crossed the wire, exactly as you saw it in the Lab 21 `tcpdump`. The value 42 that Chassis A put into the tunnel came across. There is no `reg0` anywhere in this key, and that absence is the point of the next two experiments. Header fields cross; registers do not.

The one-sentence summary a student should carry away: to make a decision travel to the far chassis, you must write it into a header field that is on the wire, which for this tunnel means the VNI. A register is switch-local scratch, so each chassis that wants a register value must compute it itself.

---

## Experiment 6: why, in the source

The live behavior has a clean explanation in the code, and seeing it removes any sense that "the register vanished" is mysterious. Two structures decide what survives what.

Inside a single switch, when `ct()` freezes a packet to recirculate, OVS checkpoints a bundle of fields so it can restore them when the pipeline thaws. That bundle is `struct frozen_metadata`, and it explicitly includes the registers, at `ofproto/ofproto-dpif-rid.h:109`:

```c
    uint64_t regs[FLOW_N_XREGS];  /* Registers. */
```

(The registers are stored here as `FLOW_N_XREGS` 64-bit values rather than sixteen 32-bit ones; OVS packs the sixteen `reg` fields into eight wider `xreg` slots for storage, but the meaning is the same sixteen registers.) Because the registers are in this checkpoint, they survive the recirculation, which is exactly what Experiment 4 showed live: `reg0=0x1` was still present in the resumed pass.

Crossing the tunnel is governed by a completely different piece of code, and the registers are not in it. When OVS composes the datapath action that sets the tunnel headers, it writes the tunnel key attributes, and the identifier it writes is the tunnel id, at `lib/odp-util.c:3169`:

```c
        nl_msg_put_be64(a, OVS_TUNNEL_KEY_ATTR_ID, tun_key->tun_id);
```

Two cautions about reading that line. It is the userspace-to-datapath representation, a Netlink attribute telling the datapath what tunnel key to use; it is not itself the code that lays bytes into a Geneve header. And `tun_id` is a generic 64-bit field in OVS, while the Geneve VNI is 24 bits, so the tunnel implementation maps the relevant low bits rather than copying all 64.

What the line does establish is the shape of the interface: the tunnel key attributes are how a value reaches the wire, and the surrounding function writes tunnel id, underlay addresses, ToS, TTL, and flags. Read the whole of `tun_key_to_attr()` and you will find no attribute that carries a register, because there is none to carry. This is the difference, stated in code: registers live in the frozen-metadata checkpoint that is restored within one switch, and the tunnel action serializes tunnel key fields onto the wire.

Now the part that is easy to state too strongly. The correct conclusion is that a register is not *automatically* serialized, and that a plain `key=`-only Geneve port such as this testbed's carries no register content whatsoever. It is not that OVS lacks any means to move a value between chassis. The Geneve header can carry type-length-value option fields, and OVS exposes those to the pipeline as mapped `tun_metadata` fields, declared alongside the registers in `include/openvswitch/meta-flow.h:617`:

```c
    MFF_TUN_METADATA0,
```

There are sixty-four of them. A pipeline that maps a TLV option and copies register content into it is putting that content on the wire deliberately, and the far side can read it back out. That is a different thing from a register crossing on its own, which never happens.

This is precisely what a system like OVN does, and it does both halves rather than one. It recomputes chassis-local decisions, such as conntrack zone selection and local-origin flags, freshly on each chassis, for the same reason you are measuring here. And for the metadata that genuinely must survive the hop, it serializes explicitly: the logical datapath in the VNI, and logical ingress and egress port identifiers in a Geneve TLV option. When you build only a plain `key=` Geneve port, as in this lab, nothing is serialized beyond the VNI and the far side always starts from `reg0=0`.

One more limit of this testbed worth naming. The Geneve port here is configured `options:key=42`, a fixed value, so every packet crosses with the same VNI. The VNI demonstrates that a wire-visible field persists across the tunnel while a register does not, and that is all it demonstrates. A fixed VNI cannot carry a per-packet decision such as "this is web traffic," and in real designs the VNI identifies the overlay datapath rather than transporting flags. Carrying per-packet state is what the TLV options above are for.

---

## Experiment 7: many flags in one register

A 32-bit register is rarely one number. It is usually a row of independent one-bit flags, each set by whichever stage learns that fact and read by whichever stage needs it. Production controllers use registers this way, carrying decisions such as "this connection must be committed" or "this needs network address translation" from the logical stage that decides them to the stage that acts on them. (Which specific register and which specific bit carries which meaning is a property of a particular controller at a particular version, not a fixed part of OVS. Do not memorize a bit assignment from any document, including this one, as though it were an API.) Build a small version with two independent flags: bit 0 for local origin, as before, and bit 1 for "this is web traffic," meaning TCP to port 80.

On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,5)
table=0,priority=100,ip,in_port=10 actions=resubmit(,5)
table=5,priority=100,tcp,tp_dst=80 actions=load:0x1->NXM_NX_REG0[1],resubmit(,10)
table=5,priority=90,ip actions=resubmit(,10)
table=10,priority=100,ip,reg0=0x2/0x2 actions=resubmit(,20)
table=10,priority=90,ip actions=resubmit(,20)
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
EOF
```

Table 0 sets bit 0 for local traffic. Table 5 adds bit 1 only for TCP destined to port 80. Table 10 tests bit 1 alone with the match `reg0=0x2/0x2`, and this match syntax is the important new detail. It is a value and a mask, written `value/mask`, the same idea as the wildcard masks you read in datapath dumps and on Cisco ACLs: the mask `0x2` says "look only at bit 1," and the value `0x2` says "and it must be set." All other bits, including the local-origin bit 0, are ignored by this match. So `reg0=0x2/0x2` means "is the web-traffic flag set, regardless of anything else."

Trace a local TCP packet to port 80. Both flags should be set, and the bit-1 test should fire:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,tcp,nw_src=10.0.0.10,nw_dst=10.0.0.20,tcp_dst=80" | grep -E "load:|[0-9]+\. |reg0|Final flow"
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
 5. tcp,tp_dst=80, priority 100
    load:0x1->NXM_NX_REG0[1]
10. ip,reg0=0x2/0x2, priority 100
20. ip,dl_dst=00:00:00:00:00:0b, priority 100
Final flow: tcp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=0,tp_dst=80,tcp_flags=0
```

Both bits were set, so the `Final flow` shows `reg0=0x3`, and the priority-100 rule matching `reg0=0x2/0x2` fired in table 10. Now trace a local ICMP packet, which is not web traffic, so bit 1 stays clear:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" | grep -E "load:|[0-9]+\. |reg0|Final flow"
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
 5. ip, priority 90
10. ip, priority 90
20. ip,dl_dst=00:00:00:00:00:0b, priority 100
Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

The ICMP packet set only bit 0, so `reg0=0x1`, and in table 5 it fell through to the priority-90 catch-all instead of the TCP-80 rule. In table 10 the `reg0=0x2/0x2` test did not match (bit 1 is clear), so the packet fell to the priority-90 catch-all there too. One register carried two unrelated facts about the packet, each set independently and each testable independently with a masked match. This is the idiom that lets a real pipeline carry a dozen decisions in a single field.

---

## Experiment 8: the register drives the distributed firewall

Now put `reg0` to work as the policy carrier in the distributed stateful firewall you built in Lab 21, but this time expressing the "which side opened the connection" decision as a `reg0` bit instead of a `reg14` match. This ties the register directly to the connection-tracking arc and shows why the register must be recomputed per chassis.

The policy is the same asymmetry as Lab 21. VM-A is a client and may open connections; VM-B is a server that additionally accepts inbound ICMP from the tunnel. Each chassis commits into its own conntrack zone: 1001 on Chassis A, 2001 on Chassis B. The discriminator in the policy table is now `reg0`: bit 0 set means "opened by my local VM," bit 0 clear means "arrived from the tunnel." Because the register does not cross the tunnel, each chassis stamps this bit itself for the traffic it sees locally, which is exactly the correct behavior.

Install the Chassis A pipeline, committing new connections only when they carry the local-origin bit:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1001)
table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
table=20,priority=110,ip,ct_state=+new+trk,reg0=0x1/0x1 actions=ct(commit,zone=1001),resubmit(,30)
table=20,priority=100,ip,ct_state=+inv+trk actions=drop
table=20,priority=10,ip actions=drop
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
EOF
```

Install the Chassis B pipeline. It commits local-origin new connections (`reg0=0x1/0x1`) and, additionally, accepts new inbound ICMP that arrived from the tunnel (`reg0=0/0x1`, meaning bit 0 is clear), which is the server's security-group opening:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=2001)
table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
table=20,priority=115,icmp,ct_state=+new+trk,reg0=0/0x1 actions=ct(commit,zone=2001),resubmit(,30)
table=20,priority=110,ip,ct_state=+new+trk,reg0=0x1/0x1 actions=ct(commit,zone=2001),resubmit(,30)
table=20,priority=100,ip,ct_state=+inv+trk actions=drop
table=20,priority=10,ip actions=drop
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:1
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:10
EOF
```

The two matches `reg0=0x1/0x1` and `reg0=0/0x1` are the bit-0 test in its two forms: mask `0x1` looks only at bit 0, and the value is either `0x1` (set, local origin) or `0` (clear, from the tunnel). Flush the connection tables on both hosts, then run the decisive test: VM-A pings VM-B, which should pass, and VM-B pings VM-A, which should fail.

On Chassis A:

```bash
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
2 packets transmitted, 2 received, 0% packet loss, time 1002ms
rtt min/avg/max/mdev = 0.918/1.351/1.784/0.433 ms
```

On Chassis B:

```bash
$ sudo ip netns exec ns-b ping -c2 -W1 10.0.0.10
2 packets transmitted, 0 received, 100% packet loss, time 1005ms
```

A to B passes; B to A fails completely. Read the policy counters to see why. On Chassis A:

```bash
$ sudo ovs-ofctl dump-flows br-int | grep "table=20\|table=10"
 cookie=0x0, duration=3.561s, table=10, n_packets=6, n_bytes=588, idle_age=1, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=1001)
 cookie=0x0, duration=3.561s, table=20, n_packets=3, n_bytes=294, idle_age=2, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=3.561s, table=20, n_packets=1, n_bytes=98, idle_age=3, priority=110,ct_state=+new+trk,ip,reg0=0x1/0x1 actions=ct(commit,zone=1001),resubmit(,30)
 cookie=0x0, duration=3.561s, table=20, n_packets=0, n_bytes=0, idle_age=3, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=3.561s, table=20, n_packets=2, n_bytes=196, idle_age=1, priority=10,ip actions=drop
```

On Chassis B:

```bash
$ sudo ovs-ofctl dump-flows br-int | grep "table=20\|table=10"
 cookie=0x0, duration=3.554s, table=10, n_packets=6, n_bytes=588, idle_age=1, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=2001)
 cookie=0x0, duration=3.554s, table=20, n_packets=3, n_bytes=294, idle_age=2, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=3.553s, table=20, n_packets=1, n_bytes=98, idle_age=3, priority=115,ct_state=+new+trk,icmp,reg0=0/0x1 actions=ct(commit,zone=2001),resubmit(,30)
 cookie=0x0, duration=3.553s, table=20, n_packets=2, n_bytes=196, idle_age=1, priority=110,ct_state=+new+trk,ip,reg0=0x1/0x1 actions=ct(commit,zone=2001),resubmit(,30)
 cookie=0x0, duration=3.553s, table=20, n_packets=0, n_bytes=0, idle_age=3, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=3.553s, table=20, n_packets=0, n_bytes=0, idle_age=3, priority=10,ip actions=drop
```

Each host looked up six packets in table 10. Trace the decisions.

On Chassis A, the local-origin commit rule (`reg0=0x1/0x1`) fired once: VM-A's first echo request, new and local, was committed into zone 1001. The established rule fired three times: VM-A's second request and both of VM-B's replies, all belonging to the now-committed connection. The default drop fired twice, and those two packets are the heart of the firewall. They are VM-B's two unsolicited echo requests, which arrived at Chassis A from the tunnel carrying `reg0=0` (the register did not cross, so Chassis A did not see them as local). Chassis A has no rule that commits a new connection arriving from the tunnel, so they fell to the default drop. That is why VM-B's ping got no reply.

On Chassis B, the inbound-ICMP rule (`reg0=0/0x1`) fired once: VM-A's first request, arriving from the tunnel with `reg0=0`, matched the server's opening and was committed into zone 2001. The local-origin rule (`reg0=0x1/0x1`) fired twice: VM-B's two outbound echo requests, both stamped local by Chassis B and both committed. (Both read as new rather than one new and one established because, receiving no reply from Chassis A, connection tracking never saw the return packet that would promote the flow to established; each request wrote into the same single zone-2001 entry.) The established rule fired three times, for VM-A's second request from the tunnel and VM-B's two replies to VM-A.

Confirm the connection tables directly. On Chassis A, zone 1001:

```bash
$ sudo ovs-appctl dpctl/dump-conntrack | grep zone=1001
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=23061,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=23061,type=0,code=0),zone=1001
```

On Chassis B, zone 2001:

```bash
$ sudo ovs-appctl dpctl/dump-conntrack | grep zone=2001
icmp,orig=(src=10.0.0.20,dst=10.0.0.10,id=32443,type=8,code=0),reply=(src=10.0.0.10,dst=10.0.0.20,id=32443,type=0,code=0),zone=2001
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=23061,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=23061,type=0,code=0),zone=2001
```

Zone 1001 on Chassis A holds exactly one entry, the connection VM-A opened (identifier 23061). VM-B's unsolicited attempt (identifier 32443) is absent from Chassis A, because Chassis A dropped it before commit. That absence is the firewall. Zone 2001 on Chassis B holds two entries: the connection from VM-A (23061, committed by the inbound-ICMP rule) and VM-B's own outbound attempt (32443, committed locally but killed at Chassis A).

The teaching point that makes this lab cohere: the very same packet is "local origin" on the chassis that sourced it and "from the tunnel" on the chassis that received it, because `reg0` is recomputed on each host and does not carry the sending host's opinion across the wire. VM-A's request has `reg0=0x1` on Chassis A and `reg0=0` on Chassis B. The register being switch-local is not an obstacle to the distributed firewall; it is what makes each chassis enforce its own view of who is local, which is precisely the policy you want.

---

## Experiment 9: the register is userspace-only, absent from the kernel key

The register lives in `ovs-vswitchd`, the userspace daemon that runs the OpenFlow pipeline. In the Linux kernel datapath used here, registers are not datapath key fields at all. When the daemon finishes translating a packet, the register has already done its job of steering the packet through the tables, and what gets installed into the kernel is the resulting set of concrete field dependencies, not the register.

Establish that from the datapath's own schema first, because the grep below cannot establish it. The set of things a Linux datapath flow key can contain is a fixed enumeration, `enum ovs_key_attr`, declared in the kernel UAPI header carried in the OVS tree at `datapath/linux/compat/include/linux/openvswitch.h:358`:

```c
enum ovs_key_attr {
	OVS_KEY_ATTR_UNSPEC,
	OVS_KEY_ATTR_ENCAP,	/* Nested set of encapsulated attributes. */
	OVS_KEY_ATTR_PRIORITY,  /* u32 skb->priority */
	OVS_KEY_ATTR_IN_PORT,   /* u32 OVS dp port number */
	OVS_KEY_ATTR_ETHERNET,  /* struct ovs_key_ethernet */
	OVS_KEY_ATTR_VLAN,	/* be16 VLAN TCI */
	OVS_KEY_ATTR_ETHERTYPE,	/* be16 Ethernet type */
	OVS_KEY_ATTR_IPV4,      /* struct ovs_key_ipv4 */
	OVS_KEY_ATTR_IPV6,      /* struct ovs_key_ipv6 */
	OVS_KEY_ATTR_TCP,       /* struct ovs_key_tcp */
	OVS_KEY_ATTR_UDP,       /* struct ovs_key_udp */
	OVS_KEY_ATTR_ICMP,      /* struct ovs_key_icmp */
	OVS_KEY_ATTR_ICMPV6,    /* struct ovs_key_icmpv6 */
	OVS_KEY_ATTR_ARP,       /* struct ovs_key_arp */
	OVS_KEY_ATTR_ND,        /* struct ovs_key_nd */
	OVS_KEY_ATTR_SKB_MARK,  /* u32 skb mark */
	OVS_KEY_ATTR_TUNNEL,    /* Nested set of ovs_tunnel attributes */
	OVS_KEY_ATTR_SCTP,      /* struct ovs_key_sctp */
	OVS_KEY_ATTR_TCP_FLAGS,	/* be16 TCP flags. */
	OVS_KEY_ATTR_DP_HASH,   /* u32 hash value. Value 0 indicates the hash
	OVS_KEY_ATTR_RECIRC_ID, /* u32 recirc id */
	OVS_KEY_ATTR_MPLS,      /* array of struct ovs_key_mpls.
	OVS_KEY_ATTR_CT_STATE,	/* u32 bitmask of OVS_CS_F_* */
	OVS_KEY_ATTR_CT_ZONE,	/* u16 connection tracking zone. */
	OVS_KEY_ATTR_CT_MARK,	/* u32 connection tracking mark */
	OVS_KEY_ATTR_CT_LABELS,	/* 16-octet connection tracking labels */
	OVS_KEY_ATTR_CT_ORIG_TUPLE_IPV4,   /* struct ovs_key_ct_tuple_ipv4 */
	OVS_KEY_ATTR_CT_ORIG_TUPLE_IPV6,   /* struct ovs_key_ct_tuple_ipv6 */
	OVS_KEY_ATTR_NSH,       /* Nested set of ovs_nsh_key_* */
```

Read the whole list. There is an attribute for the input port, for conntrack state, zone, mark and labels, for the tunnel, for the recirculation id, for the skb mark. There is no attribute for a register, and there is no room for one: the datapath can only match on what this enumeration defines.

That is the actual proof, and it is a structural one. The command below is corroboration that the running system behaves the way the schema says, and nothing more. Be honest with yourself about what a grep can show here: the datapath dump formatter has no register field to print, so searching its output for `reg0` could not have found one even if registers did cross into the kernel. A negative result from a tool that cannot express the positive result is weak evidence on its own. It is worth running because it confirms the schema and the running daemon agree, not because it independently establishes anything.

With the Experiment 8 pipeline still in place, flush and send one ping, then dump the Chassis B datapath flows and search for the string `reg0`:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | grep "eth_type(0x0800)" > /tmp/lab22_keys.txt
$ grep -c "reg0" /tmp/lab22_keys.txt
0
```

Zero. Not one of the installed datapath flows mentions `reg0` in its key. The registers that drove the entire policy decision in the pipeline have vanished from the kernel-level result. What remains are the packet fields that the register-reading rules caused the pipeline to depend on: the input port, the connection-tracking state, the connection zone, the MAC and IP fields, and, for tunnel traffic, the tunnel key. Look at the tunnel-ingress flow again to see what the kernel does keep:

```bash
$ grep "in_port(genev_sys_6081)" /tmp/lab22_keys.txt | head -1
ufid:32f5fc26-4097-48f1-a921-f6cd81e00eaf, recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:b-br
```

The key holds `tunnel(tun_id=0x2a,...)`, the real header field that crossed the wire, and `in_port(genev_sys_6081)`, the Geneve device the decapsulated packet arrived on. Every attribute in it comes from the `OVS_KEY_ATTR_*` enumeration above, and none of them is a register.

State the conclusion carefully, because there is a stronger version of it that is not true.

What is true: in this Linux kernel datapath, a register is not a datapath key field. `ovs-vswitchd` resolves the register's effects during OpenFlow translation, and the flow it installs contains the concrete packet fields that the register-reading rules caused the pipeline to depend on, plus the actions, plus any `recirc_id` needed. That is why the register drove the entire policy decision and still appears nowhere in the key.

What is not true is the tempting generalization that a register is therefore "a userspace-only thing" by definition. Register semantics are defined by OpenFlow, not by any one datapath. OVS also ships a userspace datapath, which makes "userspace versus kernel" a poor synonym for "OpenFlow versus datapath." And the kernel is not entirely uninformed about pipeline state: `OVS_KEY_ATTR_RECIRC_ID` appears in that enumeration, and a `recirc_id` is precisely an index into userspace frozen state that, as Experiment 6 showed, contains the registers. The kernel does not see the register, but its execution after a recirculation is bound to the frozen context the register lives in.

So the accurate summary is about this implementation rather than about the nature of registers: for the Linux kernel datapath, registers are absent from the flow key, and their influence arrives instead as the concrete fields, actions, and recirculation identifiers the daemon computed.

---

## Experiment 10: the slow path across two hosts, in the debug log

Finally, watch the megaflow installs happen in real time on both hosts, and confirm one more time that `reg0` never appears in an installed key. The debug lens is already on. Mark each host's log length, flush, send one ping from VM-A, and pull the install lines. First record the marks. On Chassis B:

```bash
$ sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}'
78163
```

On Chassis A:

```bash
$ sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}'
24903
```

Flush the connection table and datapath cache on both hosts, then ping once from VM-A to VM-B. Now read the installs on each host, filtered to the `put[create]` lines that mark the birth of a megaflow (and with the trailing `actions:` field trimmed here only to keep each line readable; the match key, which is what this experiment is about, is shown in full). On Chassis A, using the mark 24903:

```bash
$ sudo awk -v n=24903 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' | sed -E 's/(actions:.*)//'
2026-07-20T01:05:58.338Z|00009|dpif(handler15)|DBG|system@ovs-system: put[create] ufid:469d32a9-05d1-48f8-8f6d-5467b1c3a94c recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), 
2026-07-20T01:05:58.338Z|00024|dpif(handler17)|DBG|system@ovs-system: put[create] ufid:143b06f4-df14-4f48-9059-e982993bbc0b recirc_id(0x17),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0x3,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), 
2026-07-20T01:05:58.339Z|00007|dpif(handler16)|DBG|system@ovs-system: put[create] ufid:06bb7fc2-fa63-46f4-9b1c-b89b78843ab8 recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=64/0,tp_src=5294/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), 
2026-07-20T01:05:58.339Z|00027|dpif(handler17)|DBG|system@ovs-system: put[create] ufid:6df40634-b843-415e-a59f-bd2930022353 recirc_id(0x18),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=64/0,tp_src=5294/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), 
```

On Chassis B, using the mark 78163:

```bash
$ sudo awk -v n=78163 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' | sed -E 's/(actions:.*)//'
2026-07-20T01:05:58.344Z|00028|dpif(handler41)|DBG|system@ovs-system: put[create] ufid:32f5fc26-4097-48f1-a921-f6cd81e00eaf recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=64/0,tp_src=13584/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), 
2026-07-20T01:05:58.345Z|00015|dpif(handler38)|DBG|system@ovs-system: put[create] ufid:6d4b7dfe-7388-4fab-9aaa-180e27898f1a recirc_id(0x20),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=64/0,tp_src=13584/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), 
2026-07-20T01:05:58.345Z|00031|dpif(handler41)|DBG|system@ovs-system: put[create] ufid:53503a67-4c2b-4032-811c-690c6b51f0ce recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), 
2026-07-20T01:05:58.345Z|00018|dpif(handler38)|DBG|system@ovs-system: put[create] ufid:46e8c5a4-a0d0-4ef5-b647-759f21b431b3 recirc_id(0x21),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0x3,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), 
```

Each host installs the flows for the traffic it handles, and the two logs together narrate the full journey. On Chassis A the request commits into `ct_zone(0x3e9/0)`, which is 1001 in hexadecimal, then is set to the tunnel; on Chassis B the request arrives from the tunnel and commits into `ct_zone(0x7d1/0)`, which is 2001. Both hosts carry `tunnel(tun_id=0x2a,...)` on the flows that touch the wire, the VNI that crossed.

Now confirm the register's absence one last time, on each host:

```bash
$ sudo awk -v n=24903 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' | grep -c reg0
0
```

```bash
$ sudo awk -v n=78163 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' | grep -c reg0
0
```

Zero on both. The `reg0=0x1/0x1` and `reg0=0/0x1` matches that decided the entire firewall policy are nowhere in the kernel installs. They did their work during translation in userspace, selecting which rules matched, and then dissolved into the concrete fields you see in these keys. The register is real, powerful, and completely local: local to the switch, local to userspace, and gone by the time the kernel caches the result.

---

## Teardown

Honor the single-topology rule and dismantle the experiment on both chassis before starting anything else. On Chassis A:

```bash
$ sudo ovs-vsctl --if-exists del-br br-int
$ sudo ip netns del ns-a
$ sudo ip link del a-br 2>/dev/null
$ sudo ovs-appctl dpctl/flush-conntrack
```

On Chassis B:

```bash
$ sudo ovs-vsctl --if-exists del-br br-int
$ sudo ip netns del ns-b
$ sudo ip link del b-br 2>/dev/null
$ sudo ovs-appctl dpctl/flush-conntrack
```

Confirm each host is clean again, matching the baseline. On Chassis A:

```bash
$ sudo ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    ovs_version: "2.17.9"
```

On Chassis B:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
```

Empty namespace lists and bare Open vSwitch records on both. The tunnel devices are removed with the bridges. The board is clear.

---

## What you built and why it matters

You started with one action, `load:0x1->NXM_NX_REG0[]`, and used it to learn what an OpenFlow register is and, just as importantly, what it is not.

A register is switch-local scratch. It is one of sixteen `be32` slots in the per-packet flow structure, initially zero, written with `load` and read with a match. You can write the whole field with `NXM_NX_REG0[]`, a single bit with `NXM_NX_REG0[0]`, or a range with `NXM_NX_REG0[4..7]`, and you can test one bit while ignoring the rest with a masked match like `reg0=0x2/0x2`. A register carries a decision from the table that makes it to the table that acts on it, and it survives the conntrack recirculation, because the freeze checkpoints it in `frozen_metadata`. That is the whole positive story of a register: it is the pipeline's working memory.

The negative story is the one that ties the lab to the rest of the arc. A register is not a header field, so it does not cross a tunnel. You proved this three ways: with live counters, where VM-A's requests carried `reg0=0x1` on Chassis A and arrived as `reg0=0` on Chassis B; in the source, where `frozen_metadata` restores registers within a switch but the tunnel action serializes only the VNI onto the wire; and in the datapath cache and debug log, where `reg0` never appears in a kernel key at all, because it is a userspace-only translation construct. The only thing that crossed the tunnel was the VNI, `tun_id=0x2a`, because it is a real field in the Geneve header.

That boundary is not a defect to work around; it is the design. Because each chassis computes `reg0` for itself, the same packet is correctly seen as local on the host that sourced it and as remote on the host that received it, and the distributed firewall in Experiment 8 enforces exactly the right policy on each side from its own local view. When you next read the flows a system like OVN installs and see registers set and tested on every chassis, and Geneve TLV options carrying the few values that genuinely must travel, you will know precisely why: registers stay home, and only what is written into a header rides the wire.
