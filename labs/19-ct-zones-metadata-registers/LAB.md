# Lab 19: Connection tracking zones, metadata, and registers

This is the second lab in the connection tracking arc. Lab 18 built a stateful firewall out of one `ct()` action and four flow tables, and it ended on a single unanswered question: the `ct(commit,zone=1)` action always carried a `zone=1` argument, and every conntrack entry you dumped ended in `zone=1`, but the lab never explained what that number was for. This lab is about that number.

By the end you will understand why a single physical host can enforce connection state for many independent tenants that all use the identical IP addresses and ports, without their connections ever colliding in the shared connection table. You will drive one ordinary ping through two conntrack zones in a single pipeline pass and watch it produce two independent connection entries with byte for byte identical five tuples, one per zone. You will also meet the two OpenFlow fields, `metadata` and the numbered registers, that a real cloud controller uses to decide which zone a packet belongs to, and you will see that both of them survive the recirculation that `ct()` forces, which is precisely why they can carry an identity established before `ct()` into the tables that run after it.

Everything below is a live capture from the switch on this machine at OVS 2.17.9. Source citations point into the OVS source tree checked out at tag v2.17.9. Paths are given relative to the tree, for example `include/openvswitch/meta-flow.h`.

This lab builds directly on Lab 18. The full firewall pipeline, the `ct_state` bit table, the lookup before commit ordering, and the debug log instrument are all reused here without being re-derived. If any of those is not yet automatic, read Lab 18 first. Lab 17, on tables and `resubmit`, remains the foundation under both.

---

## Cisco framing before any OVS detail

You already know the problem a zone solves, from a completely different feature: the VRF.

On a Cisco router a VRF, a Virtual Routing and Forwarding instance, gives you several independent routing and forwarding tables inside one physical box. The reason VRFs exist is address overlap. Two customers on the same provider edge router may both use `10.0.0.0/24` internally. Without VRFs their routes would collide in one global routing table and the router could not tell one customer's `10.0.0.10` from the other's. With VRFs, customer A's `10.0.0.10` lives in `vrf CUST-A` and customer B's identical `10.0.0.10` lives in `vrf CUST-B`, and the two never mix, even though the address is the same. The VRF is a namespace for routes.

A connection tracking zone is exactly this idea, applied to the connection table instead of the routing table. The Linux kernel keeps one global connection tracking table for the whole datapath. In a cloud, one hypervisor host may run virtual machines belonging to many tenants, and two tenants may both run a web server at `10.0.0.20` talking to a client at `10.0.0.10` on port 80. Those are two different connections that happen to have the identical five tuple. The five tuple is the set of five header fields that identify a transport connection: source IP address, destination IP address, IP protocol (TCP, UDP, or ICMP), source port, and destination port. When all five match, two packets look like the same connection, which is exactly the collision a zone prevents. One honest footnote for later, because this lab demonstrates the idea with ICMP pings rather than TCP: ICMP has no ports, so for an ICMP flow conntrack fills the two port slots of the tuple with the ICMP identifier and type instead. When the experiments below speak of two connections sharing an identical five tuple, for the ICMP pings that means identical addresses, protocol, and ICMP identifier. The principle is the same; only the last two fields change meaning. If they shared one connection tracking instance, a reply belonging to tenant A's connection could be mistaken for part of tenant B's, and the stateful firewall would leak traffic between tenants. The zone is the namespace that keeps them apart. Tenant A's connection is committed in one zone, tenant B's identical connection in another, and a lookup in one zone can never see an entry committed in the other.

The parallel is close enough to memorize as a single sentence. A zone is to the connection table what a VRF is to the routing table: a way to run many independent instances of the same lookup inside one box so that overlapping addresses from different tenants do not collide.

Two OpenFlow fields complete the picture, and they too have Cisco analogues. The `metadata` field is a per packet scratch pad that travels the length of the pipeline; think of it as the way the switch tags a packet with which logical network, or which VRF, it belongs to, so that later stages can act on that tag. The numbered registers, `reg0` through `reg15`, are additional scratch pads for smaller values such as which port a packet came in on or which zone it should use. On a Cisco box you would carry that kind of per packet decision in internal metadata that you never see; in OVS it is exposed as named fields you load and match on by hand.

---

## The one contrast to hold in your head

Lab 18's contrast was lookup versus commit. This lab's contrast is one zone versus two.

- When two `ct()` actions in a pipeline name the **same** zone, they share one connection tracking instance. The first commits an entry; the second, looking up the same packet, finds that entry and reports the connection as established. One connection produces one table row.
- When two `ct()` actions name **different** zones, they are two independent instances. A commit in the first zone is invisible in the second. The same packet, looked up in the second zone, comes back as a brand new connection, and if committed there produces a second, separate table row with the identical five tuple.

The entire lab is a demonstration of that difference, and Experiment 6 shows it as a single side by side capture: the same ping, run once through two same-zone lookups and once through two different-zone lookups, produces one conntrack entry in the first case and two in the second. Hold the sentence in your head while you work through the mechanism that leads up to it: same zone shares state, different zones isolate it.

---

## What a zone, a register, and metadata are, in the source

Three OpenFlow fields carry this lab. It is worth seeing their exact definitions before you use them, rather than trusting a description.

A few conventions appear in all three source blocks below, so read them once here. The `Type:` line says `be16`, `be32`, or `be64`. The number is the width in bits (16, 32, or 64), and the `be` prefix means big-endian, the standard network byte order; for this lab only the bit width matters, since a wider field simply holds a larger number. The `NXM:` and `OXM:` lines give each field its formal match name: NXM stands for Nicira Extended Match (Nicira is the company that originally built OVS, and these are its vendor extensions), and OXM stands for OpenFlow Extensible Match (the names standardized by OpenFlow itself). These long tokens matter because they are exactly what you type when you write a value into a field. The friendly name `reg13` is written with the formal target `NXM_NX_REG13`, and the friendly name `metadata` with the formal target `OXM_OF_METADATA`, as you will see in the pipeline commands. Finally, a note on OVN: it appears repeatedly below as the motivation for these fields. OVN, the Open Virtual Network project, is a controller that runs on top of OVS and writes these pipelines automatically for cloud platforms like OpenStack. You are not running OVN in this lab; you are hand building, by yourself, the same pipeline OVN would generate, which is the whole point of the exercise.

The zone is the field `ct_zone`, defined by the `MFF_CT_ZONE` enumerator and its preceding comment block in `include/openvswitch/meta-flow.h`:

```c
    /* "ct_zone".
     *
     * Connection tracking zone.  The field is populated by the
     * NXAST_CT action.
     *
     * Type: be16.
     * Maskable: no.
     * Formatting: hexadecimal.
     * Prerequisites: none.
     * Access: read-only.
     * NXM: NXM_NX_CT_ZONE(106) since v2.5.
     * OXM: none.
     */
    MFF_CT_ZONE,
```

Three facts from this block matter for the whole lab. The zone is a `be16`, a sixteen bit value, so it ranges from 0 to 65535: a single datapath can hold 65536 independent connection tracking instances, which is why a cloud host can afford to allocate a distinct zone per tenant port. It is read only and is populated by the `ct` action, meaning you do not set `ct_zone` directly with a load; you pass the zone into the `ct()` action and OVS records it. And it is formatted in hexadecimal, which is why the datapath dumps in the later experiments print `ct_zone(0x3e9)` rather than `ct_zone(1001)`.

The `metadata` field is defined by the `MFF_METADATA` enumerator and its preceding comment block in `include/openvswitch/meta-flow.h`:

```c
    /* "metadata".
     *
     * A scratch pad value standardized in OpenFlow 1.1+.  Initially zero, at
     * the beginning of the pipeline.
     *
     * Type: be64.
     * Maskable: bitwise.
     * Formatting: hexadecimal.
     * Prerequisites: none.
     * Access: read/write.
     * NXM: none.
     * OXM: OXM_OF_METADATA(2) since OF1.2 and v1.8.
     * OF1.1: bitwise mask.
     */
    MFF_METADATA,
```

`metadata` is a `be64`, a full sixty four bit scratch pad, read and write, initialized to zero at the start of the pipeline. It is the standard OpenFlow field a controller uses to carry a large logical identifier through the pipeline. By OVN's convention (a controller behavior, not something enforced by the OVS source shown here), it loads `metadata` with the logical datapath key, the identity of the logical switch a packet belongs to.

The numbered registers are documented once, for all sixteen, by the comment block preceding the `MFF_REG0` through `MFF_REG15` enumerators in `include/openvswitch/meta-flow.h`:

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
     * NXM: NXM_NX_REG1(1) since v1.1.        <1>
     * NXM: NXM_NX_REG2(2) since v1.1.        <2>
     * NXM: NXM_NX_REG3(3) since v1.1.        <3>
     * NXM: NXM_NX_REG4(4) since v1.3.        <4>
     * NXM: NXM_NX_REG5(5) since v1.7.        <5>
     * NXM: NXM_NX_REG6(6) since v1.7.        <6>
     * NXM: NXM_NX_REG7(7) since v1.7.        <7>
     * NXM: NXM_NX_REG8(8) since v2.6.        <8>
     * NXM: NXM_NX_REG9(9) since v2.6.        <9>
     * NXM: NXM_NX_REG10(10) since v2.6.      <10>
     * NXM: NXM_NX_REG11(11) since v2.6.      <11>
     * NXM: NXM_NX_REG12(12) since v2.6.      <12>
     * NXM: NXM_NX_REG13(13) since v2.6.      <13>
     * NXM: NXM_NX_REG14(14) since v2.6.      <14>
     * NXM: NXM_NX_REG15(15) since v2.6.      <15>
     * OXM: none.
     */
    MFF_REG0,
    MFF_REG1,
    MFF_REG2,
    MFF_REG3,
    MFF_REG4,
    MFF_REG5,
    MFF_REG6,
    MFF_REG7,
    MFF_REG8,
    MFF_REG9,
    MFF_REG10,
    MFF_REG11,
    MFF_REG12,
    MFF_REG13,
    MFF_REG14,
    MFF_REG15,
```

The `<0>` through `<15>` at the end of each `NXM:` line are the source file's own footnote markers, a documentation convention inside `include/openvswitch/meta-flow.h`; you can read past them. Each register is a `be32`, a thirty two bit read and write scratch pad. There are sixteen of them, from the `MFF_REG0` enumerator through the `MFF_REG15` enumerator, and the whole block of sixteen is compiled only under the `#if FLOW_N_REGS == 16` preprocessor guard, both in `include/openvswitch/meta-flow.h`. This lab uses `reg13` to hold a zone number and `reg14` to hold the ingress side. Those two, together with `reg15`, are the three registers that OVN reserves by convention for the connection tracking zone, the logical ingress port, and the logical egress port respectively. That reservation is an OVN controller convention, not a rule baked into the OVS source; on bare OVS any register would work, and this lab follows OVN's choice only so the pipeline you build matches what a real deployment would generate.

The last piece is behavior you already saw in Lab 18 but will now lean on deliberately. The `ct()` action cannot finish inside the current pass of the pipeline; it freezes the packet, runs the lookup, and resumes the pipeline at a kernel assigned `recirc_id`. That fork is composed in `compose_conntrack_action()` in `ofproto/ofproto-dpif-xlate.c`, which calls `compose_recirculate_and_fork()` and then, back in `compose_conntrack_action()` itself, calls `flow_clear_conntrack()` and reports the message you will see in the traces, "Sets the packet to an untracked state, and clears all the conntrack fields." The `ct_state` bit values are the same ones from Lab 18, defined by the `CS_STATES` macro in `lib/packets.h`: `0x01` new, `0x02` established, `0x08` reply direction, `0x10` invalid, `0x20` tracked.

---

## Topology

The physical topology is identical to Lab 18: one bridge, two namespace hosts, both on the same IPv4 subnet, static ARP pinned so the only traffic on the bridge is the IP packets you care about. What changes is the pipeline running on top of it. In this lab a single connection from A to B is driven through two connection tracking zones, so the interesting structure is logical, not physical. The diagram shows both: the wires below, and the two zones the connection crosses above.

```topology
                              bridge: br-ct
              +-------------------------------------------+
              |                                           |
   ns-a       |   a-br (ofport 1)       b-br (ofport 2)    |      ns-b
  +--------+  |   [dp port 2]           [dp port 3]        |  +--------+
  | a-ns   |==|                                            |==| b-ns   |
  |10.0.0.10  |            br-ct (internal, LOCAL)         |  |10.0.0.20|
  |00:..:0a|  |                                            |  |00:..:0b|
  +--------+  |                                            |  +--------+
              +-------------------------------------------+

  ns-a  a-ns  10.0.0.10/24  MAC 00:00:00:00:00:0a  veth pair to a-br  ofport 1
  ns-b  b-ns  10.0.0.20/24  MAC 00:00:00:00:00:0b  veth pair to b-br  ofport 2

  Logical overlay carried by the pipeline on this one bridge:

     packet from A -> [ zone 1001 policy ] -> [ zone 2001 policy ] -> to B
                        (A-side boundary)      (B-side boundary)

  Zone 1001 models VM-A's local connection-tracking instance.
  Zone 2001 models VM-B's local connection-tracking instance.
  One A-to-B connection is committed once in each zone.
```

The two zone numbers, 1001 and 2001, are the illustrative values from the source document this arc is built on: on a real deployment chassis A would allocate zone 1001 for VM-A and chassis B would allocate zone 2001 for VM-B, and the same end to end session would hold an entry in each. Here both zones live on one host so you can see both entries with one `dpctl/dump-conntrack`.

---

## Baseline evidence

Before building anything, prove the machine is empty.

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

The netns list is empty, `ovs-vsctl show` prints only the bare Open vSwitch record with no bridges, and there are no openvswitch link devices. This is a clean machine. If instead you saw a leftover bridge or namespace from an earlier experiment, you would tear it down first, because conntrack state and datapath flows from a previous run corrupt every capture in this lab. The connection table in particular is global and outlives the bridge that created its entries, so if the baseline is not clean, run `sudo ovs-appctl dpctl/flush-conntrack` as well.

---

## Build the topology

Create the bridge, then two namespaces, each connected by a veth pair, with IPv6 disabled and fixed MAC and `ofport_request` values, exactly as in Lab 18. The reasoning for each detail was given there and is not repeated.

```bash
$ sudo ovs-vsctl add-br br-ct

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
$ sudo ovs-vsctl add-port br-ct a-br -- set interface a-br ofport_request=1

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
$ sudo ovs-vsctl add-port br-ct b-br -- set interface b-br ofport_request=2

$ sudo ip netns exec ns-a ip neigh replace 10.0.0.20 lladdr 00:00:00:00:00:0b dev a-ns
$ sudo ip netns exec ns-b ip neigh replace 10.0.0.10 lladdr 00:00:00:00:00:0a dev b-ns
```

Confirm the result:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    Bridge br-ct
        Port a-br
            Interface a-br
        Port b-br
            Interface b-br
        Port br-ct
            Interface br-ct
                type: internal
    ovs_version: "2.17.9"

$ sudo ip netns list
ns-b (id: 1)
ns-a (id: 0)

$ sudo ovs-vsctl --columns=name,ofport list interface a-br b-br
name                : a-br
ofport              : 1

name                : b-br
ofport              : 2

$ sudo ip netns exec ns-a ip -brief addr show
lo               UNKNOWN        127.0.0.1/8
a-ns@if20        UP             10.0.0.10/24

$ sudo ip netns exec ns-b ip -brief addr show
lo               UNKNOWN        127.0.0.1/8
b-ns@if22        UP             10.0.0.20/24

$ sudo ip netns exec ns-a ip neigh show
10.0.0.20 dev a-ns lladdr 00:00:00:00:00:0b PERMANENT

$ sudo ip netns exec ns-b ip neigh show
10.0.0.10 dev b-ns lladdr 00:00:00:00:00:0a PERMANENT
```

A is `ofport` 1, B is `ofport` 2, each host holds its single IPv4 address with IPv6 gone, and the static ARP entries are pinned. The `@if20` and `@if22` peer indices are kernel assigned and will differ on your machine; only the names and addresses matter.

---

## Experiment 1: where the zone lives, and why the table is global

Start by locating the zone in a pipeline you already know. Install a small stateful pipeline in the style of Lab 18, but pay attention only to the `zone=1` argument on the two `ct` actions. Table 0 records the ingress side in `reg14` and sends the packet through `ct()`. Table 20 allows established traffic, commits and allows a new connection from A, and drops everything else. Table 30 forwards by destination MAC.

One piece of action syntax appears immediately, so recall it from Lab 18 before you read the rules. The action `load:0x1->NXM_NX_REG14[]` writes a value into a register: `load:0x1` is the value (the constant 1 in hexadecimal), the `->` is OVS action syntax meaning "into this field", and `NXM_NX_REG14[]` names the destination, register 14, with the empty brackets `[]` meaning the whole field. So this action stamps the number 1 into register 14 to record that the packet came in on A's port. Register 14 is the ingress-side marker you built in Lab 18; in this lab a second register, `reg13`, will soon join it to carry the zone number.

```bash
$ sudo ovs-ofctl del-flows br-ct
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],ct(table=20,zone=1)"
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],ct(table=20,zone=1)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=1),resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=10,ip actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1"
```

Flush the connection table and ping once from A to B so a connection is committed in zone 1:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=0.558 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=0.158 ms

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1003ms
rtt min/avg/max/mdev = 0.158/0.358/0.558/0.200 ms
```

Now dump the entire connection table, with no filter at all:

```bash
$ sudo ovs-appctl dpctl/dump-conntrack
udp,orig=(src=127.0.0.1,dst=127.0.0.53,sport=59473,dport=53),reply=(src=127.0.0.53,dst=127.0.0.1,sport=53,dport=59473)
tcp,orig=(src=192.168.1.249,dst=160.79.104.10,sport=39828,dport=443),reply=(src=160.79.104.10,dst=192.168.1.249,sport=443,dport=39828),protoinfo=(state=ESTABLISHED)
tcp,orig=(src=192.168.1.249,dst=160.79.104.10,sport=39876,dport=443),reply=(src=160.79.104.10,dst=192.168.1.249,sport=443,dport=39876),protoinfo=(state=ESTABLISHED)
tcp,orig=(src=192.168.1.249,dst=160.79.104.10,sport=39798,dport=443),reply=(src=160.79.104.10,dst=192.168.1.249,sport=443,dport=39798),protoinfo=(state=ESTABLISHED)
tcp,orig=(src=192.168.1.251,dst=192.168.1.249,sport=64039,dport=22),reply=(src=192.168.1.249,dst=192.168.1.251,sport=22,dport=64039),protoinfo=(state=ESTABLISHED)
tcp,orig=(src=192.168.1.249,dst=160.79.104.10,sport=39838,dport=443),reply=(src=160.79.104.10,dst=192.168.1.249,sport=443,dport=39838),protoinfo=(state=ESTABLISHED)
udp,orig=(src=127.0.0.1,dst=127.0.0.53,sport=54127,dport=53),reply=(src=127.0.0.53,dst=127.0.0.1,sport=53,dport=54127)
tcp,orig=(src=192.168.1.249,dst=34.149.66.165,sport=34228,dport=443),reply=(src=34.149.66.165,dst=192.168.1.249,sport=443,dport=34228),protoinfo=(state=ESTABLISHED)
tcp,orig=(src=192.168.1.249,dst=160.79.104.10,sport=39812,dport=443),reply=(src=160.79.104.10,dst=192.168.1.249,sport=443,dport=39812),protoinfo=(state=ESTABLISHED)
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=24281,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=24281,type=0,code=0),zone=1
tcp,orig=(src=192.168.1.249,dst=160.79.104.10,sport=39826,dport=443),reply=(src=160.79.104.10,dst=192.168.1.249,sport=443,dport=39826),protoinfo=(state=ESTABLISHED)
tcp,orig=(src=192.168.1.249,dst=160.79.104.10,sport=39832,dport=443),reply=(src=160.79.104.10,dst=192.168.1.249,sport=443,dport=39832),protoinfo=(state=ESTABLISHED)
tcp,orig=(src=192.168.1.249,dst=35.190.46.17,sport=32842,dport=443),reply=(src=35.190.46.17,dst=192.168.1.249,sport=443,dport=32842),protoinfo=(state=ESTABLISHED)
```

This capture makes the central fact of the lab concrete before you have done anything clever. The connection table is not owned by your bridge. It is global to the whole datapath, and it is full of your machine's own background traffic: DNS lookups to `127.0.0.53`, HTTPS sessions from `192.168.1.249` to various servers on port 443, an SSH session on port 22. Not one of those entries carries a `zone=` suffix, which means they live in the default zone, zone 0. Your ICMP entry is the one line that ends in `zone=1`, because your pipeline passed `zone=1` to `ct()`.

That is what a zone is at its most basic: a label on a connection table entry that says which tracking instance it belongs to. Every entry lives in exactly one zone. The host's own traffic sits in zone 0 because nothing told the kernel otherwise. Your ping sits in zone 1 because your flow rule said so. And critically, a lookup you perform in zone 1 will search only the zone 1 entries; it will never see the zone 0 clutter, and the zone 0 traffic will never see your entry. The zone is the partition key. The rest of this lab is about choosing that key deliberately.

From here on, filter dumps by zone so the host noise disappears. The entries this lab creates end in `zone=1`, `zone=1001`, or `zone=2001`, so a grep on the exact suffix isolates them.

---

## Experiment 2: the register-driven zone

In Experiment 1 the zone was the literal constant `1`, baked into the flow rule. A real controller cannot do that. It does not know at rule writing time which tenant a given packet will belong to; it decides that per packet, from the ingress port. So instead of a constant, the controller loads the correct zone number into a register early in the pipeline, and then passes the register, not a constant, to `ct()`. This is the single most important OpenFlow technique in the OVN data plane, and it works unchanged on bare OVS. You are about to write it by hand.

Notice also a change in pipeline shape from Experiment 1. There, table 0 did the `ct()` lookup itself. Here, table 0 only loads registers and then hands off with `resubmit(,10)`, and a separate table 10 does the `ct()`. Splitting "decide the zone" (table 0) from "do the lookup" (table 10) into two stages is deliberate: it mirrors how OVN stages its real pipeline, and it lets the lookup rule carry a guard, `ct_state=-trk`, so that only untracked packets take the initial lookup. A packet that has already been through `ct()` on this pass comes back tracked (`+trk`), no longer matches `-trk`, and so does not get looked up a second time by mistake. You met `resubmit` in Lab 17 and the `-trk` guard in Lab 18; this experiment just puts them together.

Load the zone number into `reg13` in table 0, then in table 10 call `ct()` with the zone taken from the low sixteen bits of `reg13`, written `zone=NXM_NX_REG13[0..15]`. The `[0..15]` is a bit range: unlike the empty `[]` you used to write a whole register, the numbers inside the brackets select just bits 0 through 15 of the thirty two bit register, which is exactly the sixteen bit width the `ct_zone` field expects. In other words, you are handing `ct()` the lowest sixteen bits of `reg13` as the zone number.

```bash
$ sudo ovs-ofctl del-flows br-ct
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],load:0x1->NXM_NX_REG13[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],load:0x1->NXM_NX_REG13[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=NXM_NX_REG13[0..15])"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=NXM_NX_REG13[0..15]),resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=10,ip actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1"
$ sudo ovs-ofctl dump-flows br-ct
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.051s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],load:0x1->NXM_NX_REG13[],resubmit(,10)
 cookie=0x0, duration=0.044s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],load:0x1->NXM_NX_REG13[],resubmit(,10)
 cookie=0x0, duration=0.037s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=NXM_NX_REG13[0..15])
 cookie=0x0, duration=0.031s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=0.024s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=NXM_NX_REG13[0..15]),resubmit(,30)
 cookie=0x0, duration=0.018s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
 cookie=0x0, duration=0.012s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2
 cookie=0x0, duration=0.006s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
```

The flow rules now read `ct(table=20,zone=NXM_NX_REG13[0..15])` and `ct(commit,zone=NXM_NX_REG13[0..15])`. The zone is no longer a constant in the rule; it is whatever `reg13` holds when the packet arrives. Both ingress rules in table 0 currently load `0x1` into `reg13`, so both sides use zone 1 for now, but the rule itself would use any value you loaded.

Ping and confirm the connection lands in zone 1, exactly as the constant version did:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
2 packets transmitted, 2 received, 0% packet loss, time 1013ms
rtt min/avg/max/mdev = 0.151/0.346/0.541/0.195 ms

$ sudo ovs-appctl dpctl/dump-conntrack | grep 'zone=1$'
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=53431,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=53431,type=0,code=0),zone=1
```

The entry is in zone 1, just as when the zone was a constant. The register drove it there. To see how OVS resolves the register into a concrete zone, trace the packet and look at the datapath actions. As in Lab 18, the `-generate` flag makes `ofproto/trace` resume after `ct()` with a concrete default state (new and tracked) rather than looking the packet up against connections actually committed in the table, so read the trace as a structural picture of the pipeline, not as proof of live connection state. The zone resolution it shows is exactly what happens on real traffic, which is all we need here.

```bash
$ sudo ovs-appctl ofproto/trace br-ct "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" -generate
    ct(table=20,zone=NXM_NX_REG13[0..15])
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(zone=1),recirc(0x15)
recirc(0x15) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
Flow: recirc_id=0x15,ct_state=new|trk,ct_zone=1,eth,icmp,reg13=0x1,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
    ct(commit,zone=NXM_NX_REG13[0..15])
Megaflow: recirc_id=0x15,ct_state=+new-est+trk,eth,ip,in_port=1,dl_dst=00:00:00:00:00:0b,nw_frag=no
Datapath actions: ct(commit,zone=1),3
```

This is the whole trick, visible in two forms. The OpenFlow rule keeps the symbolic `zone=NXM_NX_REG13[0..15]`, because at the OpenFlow level the zone genuinely is a register reference. But the datapath action the kernel receives is `ct(zone=1)`, a concrete number, because by the time OVS builds the datapath action it has read `reg13` and found `0x1`. The register is resolved to a literal at translation time. The resumed flow line even shows `ct_zone=1` and `reg13=0x1` side by side. Change the value loaded into `reg13` and the same rule will commit into a different zone. That is precisely how one pipeline serves many tenants: table 0 decides the tenant's zone from the ingress port and stamps it into `reg13`, and every `ct()` downstream inherits it.

---

## Experiment 3: registers and metadata survive recirculation

The register trick in Experiment 2 only works because of a property that is easy to overlook. Table 0 loaded `reg13` and `reg14`, and then `ct()` recirculated the packet, restarting the pipeline at table 20. If recirculation wiped the registers, table 20 would find them empty and the whole scheme would collapse. It does not. Registers and `metadata` survive recirculation; only `ct_state` and the conntrack fields are cleared and refilled by the lookup. This experiment proves that survival directly, and in doing so introduces `metadata`, the field a controller uses to carry the logical network identity.

Load `metadata` with `0x2a`, which is 42 in decimal, the illustrative logical datapath key for the switch in the source document, alongside the registers in table 0. One word on that phrase, because "datapath" is about to mean two different things in this lab and confusing them is easy. Throughout Labs 11 to 18 the word "datapath" meant the kernel datapath, the fast in-kernel packet cache. Here "logical datapath" means something entirely different: it is a cloud controller's name for one virtual switch, a single tenant broadcast domain that may span many physical hosts. The number `0x2a` is that logical switch's identity, a label the controller stamps on every packet belonging to it, and it has nothing to do with the kernel datapath. Think of it as a VLAN identity carried in a register rather than in the frame. Then, after the packet has gone through `ct()` and recirculated, gate the final output in table 50 on that same `metadata` value. If `metadata` survived, the gated rule matches and the packet is forwarded; if it did not, the packet falls to the drop.

```bash
$ sudo ovs-ofctl del-flows br-ct
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=1 actions=load:0x2a->OXM_OF_METADATA[],load:0x1->NXM_NX_REG14[],load:0x3e9->NXM_NX_REG13[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=NXM_NX_REG13[0..15])"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=NXM_NX_REG13[0..15]),resubmit(,50)"
$ sudo ovs-ofctl add-flow br-ct "table=50,priority=100,metadata=0x2a,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
$ sudo ovs-ofctl add-flow br-ct "table=50,priority=10,ip actions=drop"
$ sudo ovs-ofctl dump-flows br-ct
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.033s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x2a->OXM_OF_METADATA[],load:0x1->NXM_NX_REG14[],load:0x3e9->NXM_NX_REG13[],resubmit(,10)
 cookie=0x0, duration=0.026s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=NXM_NX_REG13[0..15])
 cookie=0x0, duration=0.020s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=NXM_NX_REG13[0..15]),resubmit(,50)
 cookie=0x0, duration=0.013s, table=50, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,metadata=0x2a,dl_dst=00:00:00:00:00:0b actions=output:2
 cookie=0x0, duration=0.006s, table=50, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
```

Note that this pipeline loaded `reg13` with `0x3e9`, which is 1001 in hexadecimal, the first of the two zone numbers this lab uses from here on. Trace the packet and watch `metadata` cross the recirculation:

```bash
$ sudo ovs-appctl ofproto/trace br-ct "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" -generate
Final flow: icmp,reg13=0x3e9,reg14=0x1,metadata=0x2a,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Datapath actions: ct(zone=1001),recirc(0x2e)
Flow: recirc_id=0x2e,ct_state=new|trk,ct_zone=1001,eth,icmp,reg13=0x3e9,reg14=0x1,metadata=0x2a,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
        Resuming from table 20
50. ip,metadata=0x2a,dl_dst=00:00:00:00:00:0b, priority 100
    output:2
Final flow: recirc_id=0x2e,eth,icmp,reg13=0x3e9,reg14=0x1,metadata=0x2a,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Datapath actions: ct(commit,zone=1001),3
```

Read the field list in the resumed flow, the line that begins `Flow: recirc_id=0x2e`. This is the packet after `ct()` has run and the pipeline has restarted. It still carries `reg13=0x3e9`, `reg14=0x1`, and `metadata=0x2a`, every scratch pad value that table 0 loaded before the recirculation. Those values crossed the fork untouched. What did change is `ct_state`, now `new|trk`, and `ct_zone`, now 1001: those the lookup wrote. So the division is clean. The conntrack fields belong to the lookup and are reset on every `ct()`; the registers and `metadata` belong to you and persist for the whole pipeline. That persistence is what lets a decision made in table 0, before any conntrack work, still be readable in table 50, after two recirculations. In table 50 the `metadata=0x2a` rule matched and forwarded the packet to port 2, which proves `metadata` was still there to be matched.

This is exactly how OVN uses `metadata`. It loads the logical datapath key, the identity of the logical switch, into `metadata` when a packet enters, and every later stage restricts its rules to that datapath by matching `metadata`. When a packet leaves one chassis and arrives at another over a Geneve tunnel, that same key rides in the Geneve VNI, the Virtual Network Identifier, which is the 24 bit tenant tag a Geneve tunnel carries in its header, and it is reloaded into `metadata` on the far side, so the logical pipeline continues seamlessly. You will build that tunnel by hand in Lab 21; for now the point is only that `metadata` is a durable, pipeline wide label, and it survives the recirculation that `ct()` forces.

---

## Experiment 4: the dual-zone pipeline, and the trap in chaining ct()

Now assemble the pipeline this lab is named for: one that drives a single connection through two zones, committing it in each. The design mirrors the two chassis of a real deployment collapsed onto one host. Table 0 classifies the ingress side into `reg14` and loads zone 1001 into `reg13`. Table 10 runs the first `ct()` in zone 1001, the A-side boundary. Table 20 is the zone 1001 policy. Table 30 runs the second `ct()` in zone 2001, the B-side boundary. Table 40 is the zone 2001 policy. Table 50 forwards by MAC.

Before writing table 30, you must understand a trap, because the obvious way to write it is wrong. Recall from Lab 18 that a bare `ct(commit)` with no resume table clears the packet to an untracked state after it commits. That means after table 20 commits a new connection, the packet arrives at table 30 with `ct_state` reset to `-trk`. If you naively guard table 30 with `ct_state=+trk`, thinking the packet is still tracked from the first lookup, it will not match. See it fail first. Begin by installing the whole pipeline except table 30, the correct rules for tables 0, 10, 20, 40, and 50:

```bash
$ sudo ovs-ofctl del-flows br-ct
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],load:0x3e9->NXM_NX_REG13[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],load:0x3e9->NXM_NX_REG13[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=NXM_NX_REG13[0..15])"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=NXM_NX_REG13[0..15]),resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=10,ip actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=120,ip,ct_state=+est+trk actions=resubmit(,50)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=2001),resubmit(,50)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=10,ip actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=50,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
$ sudo ovs-ofctl add-flow br-ct "table=50,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1"
```

Now add the wrong table 30, the naive version that requires the packet to still be tracked, and read the whole pipeline back to confirm the rule is in place:

```bash
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,ct_state=+trk actions=ct(table=40,zone=2001)"
```

Trace an A to B packet through it:

```bash
$ sudo ovs-appctl ofproto/trace br-ct "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" -generate
```

The tail of the trace shows the packet dying:

```bash
20. ct_state=+new+trk,ip,reg14=0x1, priority 110
    ct(commit,zone=NXM_NX_REG13[0..15])
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,30)
30. No match.
    drop

Megaflow: recirc_id=0x17,ct_state=+new-est+trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(commit,zone=1001)
```

The commit action prints the same clearing message you saw in Lab 18, "Sets the packet to an untracked state, and clears all the conntrack fields," and then table 30 reports "No match" and drops the packet. The datapath action stops at `ct(commit,zone=1001)`: the packet was committed in zone 1001 and then thrown away, never reaching zone 2001. The fix is to make the second lookup unconditional. The second `ct()` is itself a fresh lookup that re-tracks the packet, so table 30 has no reason to test the current tracking state; it should run on every IP packet.

```bash
$ sudo ovs-ofctl del-flows br-ct "table=30"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip actions=ct(table=40,zone=2001)"
```

Here is the complete, correct pipeline, reinstalled from scratch:

```bash
$ sudo ovs-ofctl del-flows br-ct
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],load:0x3e9->NXM_NX_REG13[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],load:0x3e9->NXM_NX_REG13[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=NXM_NX_REG13[0..15])"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=NXM_NX_REG13[0..15]),resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=10,ip actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip actions=ct(table=40,zone=2001)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=120,ip,ct_state=+est+trk actions=resubmit(,50)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=2001),resubmit(,50)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=10,ip actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=50,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
$ sudo ovs-ofctl add-flow br-ct "table=50,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1"
$ sudo ovs-ofctl dump-flows br-ct
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.083s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],load:0x3e9->NXM_NX_REG13[],resubmit(,10)
 cookie=0x0, duration=0.076s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],load:0x3e9->NXM_NX_REG13[],resubmit(,10)
 cookie=0x0, duration=0.069s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=NXM_NX_REG13[0..15])
 cookie=0x0, duration=0.061s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=0.054s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=NXM_NX_REG13[0..15]),resubmit(,30)
 cookie=0x0, duration=0.048s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
 cookie=0x0, duration=0.041s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=ct(table=40,zone=2001)
 cookie=0x0, duration=0.035s, table=40, n_packets=0, n_bytes=0, idle_age=0, priority=120,ct_state=+est+trk,ip actions=resubmit(,50)
 cookie=0x0, duration=0.028s, table=40, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=2001),resubmit(,50)
 cookie=0x0, duration=0.021s, table=40, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
 cookie=0x0, duration=0.015s, table=50, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2
 cookie=0x0, duration=0.008s, table=50, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
```

This pipeline is the workbench for the rest of the lab. Note the two `ct()` boundaries: table 10 uses the register (zone 1001), table 30 uses the literal 2001. In a real two chassis deployment both would be register driven and would live on different hosts; collapsing them onto one host with one register driven and one literal keeps the demonstration to a single machine while preserving the essential structure of two independent zones.

---

## Experiment 5: trace one connection through both zones

With the pipeline in place, trace a single A to B ICMP request and read the full cascade of recirculations. This is the clearest single view of what "two zones in one pass" means.

```bash
$ sudo ovs-appctl ofproto/trace br-ct "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" -generate
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-ct")
---------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG14[]
    load:0x3e9->NXM_NX_REG13[]
    resubmit(,10)
10. ct_state=-trk,ip, priority 100
    ct(table=20,zone=NXM_NX_REG13[0..15])
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg13=0x3e9,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(zone=1001),recirc(0x18)

===============================================================================
recirc(0x18) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0x18,ct_state=new|trk,ct_zone=1001,eth,icmp,reg13=0x3e9,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-ct")
---------------
    thaw
        Resuming from table 20
20. ct_state=+new+trk,ip,reg14=0x1, priority 110
    ct(commit,zone=NXM_NX_REG13[0..15])
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,30)
30. ip, priority 100
    ct(table=40,zone=2001)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 40.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: recirc_id=0x18,eth,icmp,reg13=0x3e9,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0x18,ct_state=+new-est+trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(commit,zone=1001),ct(zone=2001),recirc(0x19)

===============================================================================
recirc(0x19) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0x19,ct_state=new|trk,ct_zone=2001,eth,icmp,reg13=0x3e9,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-ct")
---------------
    thaw
        Resuming from table 40
40. ct_state=+new+trk,ip,reg14=0x1, priority 110
    ct(commit,zone=2001)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,50)
50. ip,dl_dst=00:00:00:00:00:0b, priority 100
    output:2

Final flow: recirc_id=0x19,eth,icmp,reg13=0x3e9,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0x19,ct_state=+new-est+trk,eth,ip,in_port=1,dl_dst=00:00:00:00:00:0b,nw_frag=no
Datapath actions: ct(commit,zone=2001),3
```

There are three passes through the pipeline, separated by two recirculations, and the concatenated datapath actions tell the whole story:

- **First pass**, `recirc_id=0`. Table 0 stamps `reg13=0x3e9` (1001) and `reg14=0x1`. Table 10 runs the first `ct()` in the register's zone. The datapath action is `ct(zone=1001),recirc(0x18)`: look up in zone 1001 and resume at continuation `0x18`.
- **Second pass**, `recirc_id=0x18`. The packet arrives with `ct_zone=1001` and `ct_state=new|trk`: brand new in zone 1001. Table 20 commits it and resubmits to table 30, which runs the second `ct()` in zone 2001. The datapath action is `ct(commit,zone=1001),ct(zone=2001),recirc(0x19)`: commit in zone 1001, then look up in zone 2001, then resume at `0x19`.
- **Third pass**, `recirc_id=0x19`. Now the packet carries `ct_zone=2001` and `ct_state=new|trk`: brand new again, but this time in zone 2001, because the zone 1001 commit is invisible here. Table 40 commits it in zone 2001 and resubmits to table 50, which outputs to B. The datapath action is `ct(commit,zone=2001),3`.

Read the two `Flow:` lines after the recirculations against each other. The second pass shows `ct_zone=1001`; the third shows `ct_zone=2001`. Same packet, same five tuple, two different zones, two independent lookups that both returned "new." That is the mechanism. The next experiment turns it into a countable result.

---

## Experiment 6: same zone shares state, different zones isolate it

This is the experiment the lab was built for, and it is a controlled comparison. You will run the identical single ping through two nearly identical pipelines that differ in exactly one respect: whether the second `ct()` uses the same zone as the first, or a different one. The connection table result is the proof.

First, the same-zone case. Build the pipeline so that both `ct()` stages use the register zone 1001, and both commit in it. The only change from Experiment 4's pipeline is that table 30 and table 40 use `NXM_NX_REG13[0..15]` (which holds 1001) instead of the literal 2001:

```bash
$ sudo ovs-ofctl del-flows br-ct "table=30"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip actions=ct(table=40,zone=NXM_NX_REG13[0..15])"
$ sudo ovs-ofctl del-flows br-ct "table=40"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=120,ip,ct_state=+est+trk actions=resubmit(,50)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=NXM_NX_REG13[0..15]),resubmit(,50)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=10,ip actions=drop"
```

Flush the table, send one ping, and dump the entries for this connection:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c1 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo ovs-appctl dpctl/dump-conntrack | grep "10.0.0.10" | grep "10.0.0.20"
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=35221,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=35221,type=0,code=0),zone=1001
```

One entry. The first `ct()` committed the connection in zone 1001. The second `ct()`, looking the same packet up in the same zone 1001, found that entry and reported the connection as already established, so the table 40 commit rule for new connections never fired. Two lookups, one zone, one row.

Now the different-zone case. Restore table 30 to use the literal zone 2001 and table 40 to commit there, which is exactly Experiment 4's pipeline:

```bash
$ sudo ovs-ofctl del-flows br-ct "table=30"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip actions=ct(table=40,zone=2001)"
$ sudo ovs-ofctl del-flows br-ct "table=40"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=120,ip,ct_state=+est+trk actions=resubmit(,50)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=2001),resubmit(,50)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=10,ip actions=drop"
```

Flush, send one ping, and dump again:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c1 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo ovs-appctl dpctl/dump-conntrack | grep "10.0.0.10" | grep "10.0.0.20"
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=15606,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=15606,type=0,code=0),zone=1001
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=15606,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=15606,type=0,code=0),zone=2001
```

Two entries, and read them carefully: they are byte for byte identical except for the zone. Same protocol, same original tuple `10.0.0.10` to `10.0.0.20`, same reply tuple, same ICMP identifier `15606`. The only difference is `zone=1001` on one and `zone=2001` on the other. This is the VRF analogy made literal. One connection, driven through two `ct()` stages naming different zones, produced two independent connection table entries with the identical five tuple, because the zone 2001 lookup could not see the zone 1001 commit and therefore treated the packet as new.

Put the two cases together and the isolation property is undeniable. Same zone: the second lookup saw the first commit, so one entry. Different zones: the second lookup was blind to the first commit, so two entries. The zone is the boundary, and it is total. This is why a cloud host can allocate one zone per tenant port and let a thousand tenants run the identical addresses without a single cross tenant leak: each tenant's connections live in a table the other tenants' lookups cannot reach.

---

## Experiment 7: the decisive dual-zone firewall test, read from the counters

The comparison in Experiment 6 used single pings and read the connection table. Now confirm that the dual-zone pipeline is still a correct stateful firewall, and watch both zones make their decisions in the flow counters. Restore the Experiment 4 pipeline if you changed it, reinstalling from the full block above, then run the decisive test: two pings from A to B, which must pass, and two from B to A, which must fail.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
2 packets transmitted, 2 received, 0% packet loss, time 1001ms
rtt min/avg/max/mdev = 0.357/0.671/0.985/0.314 ms

$ sudo ip netns exec ns-b ping -c2 -W1 10.0.0.10
2 packets transmitted, 0 received, 100% packet loss, time 1021ms
```

A to B passes with zero loss, B to A fails completely, exactly as the single-zone firewall in Lab 18 did. The dual-zone structure did not weaken the policy. Now read the counters across all four policy and lookup tables:

```bash
$ sudo ovs-ofctl dump-flows br-ct | grep -E "table=10|table=20|table=30|table=40"
 cookie=0x0, duration=3.119s, table=10, n_packets=6, n_bytes=588, idle_age=1, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=NXM_NX_REG13[0..15])
 cookie=0x0, duration=3.111s, table=20, n_packets=3, n_bytes=294, idle_age=2, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=3.104s, table=20, n_packets=1, n_bytes=98, idle_age=3, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=NXM_NX_REG13[0..15]),resubmit(,30)
 cookie=0x0, duration=3.098s, table=20, n_packets=2, n_bytes=196, idle_age=1, priority=10,ip actions=drop
 cookie=0x0, duration=3.091s, table=30, n_packets=4, n_bytes=392, idle_age=2, priority=100,ip actions=ct(table=40,zone=2001)
 cookie=0x0, duration=3.085s, table=40, n_packets=3, n_bytes=294, idle_age=2, priority=120,ct_state=+est+trk,ip actions=resubmit(,50)
 cookie=0x0, duration=3.078s, table=40, n_packets=1, n_bytes=98, idle_age=3, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=2001),resubmit(,50)
 cookie=0x0, duration=3.071s, table=40, n_packets=0, n_bytes=0, idle_age=3, priority=10,ip actions=drop
```

Follow the packet counts through the two zones like water through two gates in series.

Table 10, the first lookup, saw 6 packets: A's two echo requests, B's two echo replies, and B's two unsolicited echo requests. Every IP packet in every direction is looked up in zone 1001 first.

The zone 1001 policy, table 20, split those 6 exactly as the Lab 18 firewall did. The new and permitted rule fired once, for A's first request. The established rule fired 3 times, for A's second request and B's two replies. The default drop fired twice, for B's two unsolicited requests, which came in with `reg14=0x2` and matched no allow rule. One plus three plus two is six.

The 4 packets that survived zone 1001, the 1 committed plus the 3 established, all reached table 30 and were looked up a second time in zone 2001. B's two dropped requests never got here; they died at the zone 1001 gate. So table 30 shows 4, not 6.

The zone 2001 policy, table 40, split those 4 the same way zone 1001 split its traffic. The new and permitted rule fired once, committing A's first request into zone 2001, a completely separate commit from the one in zone 1001. The established rule fired 3 times. The default drop fired zero times, because everything that reached the second gate had already been vetted by the first.

The shape of the two gates is identical, and that is the point. Each zone ran the full stateful decision independently on the traffic that reached it. A's connection was committed once in zone 1001 and once in zone 2001, giving the two entries you saw in Experiment 6. B's unsolicited traffic never made it past the first gate to trouble the second. Two independent firewalls, in series, on one connection.

---

## Experiment 8: the reply direction through both boundaries

In the successful A to B ping, B's replies flowed back and were allowed. Trace that reply path explicitly to see it cross both zones as established traffic. As established in Lab 18, `ofproto/trace -generate` does not consult committed conntrack state; it assumes a fresh lookup. To walk the reply path you must tell the trace what each `ct()` lookup should return, using `--ct-next`. This pipeline has two `ct()` stages, so pass `--ct-next` twice; the first applies to the table 10 lookup, the second to the table 30 lookup. Inject `trk,est,rpl` at both: established, reply direction, tracked.

```bash
$ sudo ovs-appctl ofproto/trace br-ct "in_port=2,eth_src=00:00:00:00:00:0b,eth_dst=00:00:00:00:00:0a,icmp,nw_src=10.0.0.20,nw_dst=10.0.0.10,icmp_type=0" --ct-next "trk,est,rpl" --ct-next "trk,est,rpl"
Flow: icmp,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0a,nw_src=10.0.0.20,nw_dst=10.0.0.10,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-ct")
---------------
 0. ip,in_port=2, priority 100
    load:0x2->NXM_NX_REG14[]
    load:0x3e9->NXM_NX_REG13[]
    resubmit(,10)
10. ct_state=-trk,ip, priority 100
    ct(table=20,zone=NXM_NX_REG13[0..15])
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg13=0x3e9,reg14=0x2,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0a,nw_src=10.0.0.20,nw_dst=10.0.0.10,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=2,nw_frag=no
Datapath actions: ct(zone=1001),recirc(0x2f)

===============================================================================
recirc(0x2f) - resume conntrack with ct_state=est|rpl|trk
===============================================================================

Flow: recirc_id=0x2f,ct_state=est|rpl|trk,ct_zone=1001,eth,icmp,reg13=0x3e9,reg14=0x2,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0a,nw_src=10.0.0.20,nw_dst=10.0.0.10,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-ct")
---------------
    thaw
        Resuming from table 20
20. ct_state=+est+trk,ip, priority 120
    resubmit(,30)
30. ip, priority 100
    ct(table=40,zone=2001)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 40.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: recirc_id=0x2f,eth,icmp,reg13=0x3e9,reg14=0x2,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0a,nw_src=10.0.0.20,nw_dst=10.0.0.10,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0
Megaflow: recirc_id=0x2f,ct_state=+est+trk,eth,ip,in_port=2,nw_frag=no
Datapath actions: ct(zone=2001),recirc(0x30)

===============================================================================
recirc(0x30) - resume conntrack with ct_state=est|rpl|trk
===============================================================================

Flow: recirc_id=0x30,ct_state=est|rpl|trk,ct_zone=2001,eth,icmp,reg13=0x3e9,reg14=0x2,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0a,nw_src=10.0.0.20,nw_dst=10.0.0.10,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-ct")
---------------
    thaw
        Resuming from table 40
40. ct_state=+est+trk,ip, priority 120
    resubmit(,50)
50. ip,dl_dst=00:00:00:00:00:0a, priority 100
    output:1

Final flow: unchanged
Megaflow: recirc_id=0x30,ct_state=+est+trk,eth,ip,in_port=2,dl_dst=00:00:00:00:00:0a,nw_frag=no
Datapath actions: 2
```

B's reply comes in on port 2, so table 0 loads `reg14=0x2`, the wrong side to open a connection. It does not matter. In zone 1001 the lookup returns `est|rpl|trk`, and table 20's priority 120 established rule matches on `+est` alone, with no direction test, and resubmits. In zone 2001 the second lookup again returns `est|rpl|trk`, and table 40's established rule again matches and resubmits. The packet reaches table 50 and is output to A. The reply crossed both policy boundaries as established traffic, committed in neither because it was never new, and was never once checked for which side it came from. Both zones recognized it as part of a connection they each remember, because A's original request committed it in both. Neither commit was needed for the reply; the established state alone carried it through. This is the reflexive ACL behavior of Lab 18, now enforced twice in series, once per zone, on the way back.

---

## Experiment 9: what the kernel caches for a dual-zone connection

Every capture so far has been the OpenFlow view or the connection table. Now look at the datapath megaflow cache, the collapsed kernel form of this pipeline, which ties the lab back to Labs 11 through 16. Read these lines the same way Lab 18 taught: each field is `value/mask`, a mask of `(0/0)` means "wildcard, ignore this field," the `ufid:` prefix is just the entry's unique serial number, and the only fields that carry meaning here are `recirc_id`, `in_port`, `ct_zone`, `ct_state`, and the `actions:` at the end.

Two encodings in these lines are worth refreshing from Lab 18 before you read them, because both are easy to misread. The first is the `ct_state` value and mask pair. Recall the bit values: `0x20` is `+trk` (tracked), `0x01` is `+new`, `0x02` is `+est` (established), and `0x08` is `+rpl` (reply direction). A field printed as `ct_state(0x21/0x23)` reads in two halves. The mask `0x23` is `0x20 | 0x02 | 0x01`, which names the three bits the flow inspects: tracked, established, and new. The value `0x21` is `0x20 | 0x01`, which says of those three bits, tracked and new are set and established is not. So `0x21/0x23` means "tracked, new, and not established," the exact signature of the first packet of a fresh connection. By the same reading, `0x22/0x22` is "tracked and established" and `0x2a/0x22` (which is `0x20 | 0x08 | 0x02`) is "tracked, established, reply direction." You will decode these three patterns repeatedly, so it is worth having them at hand.

The second is a field you will see in the committed flows that is new to this lab: `ct_tuple4(...)`. This is the connection tuple conntrack matched the packet against once the flow is tracked. Its subfields are `src`, `dst`, `proto`, `tp_src`, and `tp_dst`. For a TCP or UDP flow those last two really are the transport source and destination ports. But the ping in this experiment is ICMP, which has no ports, so OVS reuses the two port slots to carry the ICMP type and code instead: in the lines below, `tp_src=8` is not source port 8, it is ICMP type 8, the echo request, and `tp_dst=0` is ICMP code 0. Read `ct_tuple4` for ICMP as addresses plus type and code, not addresses plus ports.

Flush both the connection table and the datapath cache, send one clean ping, and dump the megaflows with masks shown.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ovs-appctl dpctl/del-flows
$ sudo ip netns exec ns-a ping -c1 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo ovs-appctl dpctl/dump-flows -m | grep "eth_type(0x0800)" | grep -E "recirc_id|ct_zone"
ufid:15cdaea6-0892-4a6d-9d65-8482a649845d, recirc_id(0x21),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:a-br
ufid:8eb21fb5-b6d0-4a0d-8c31-82d57f1bd5c8, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(zone=1001),recirc(0x1e)
ufid:87a55d42-4507-4216-85a6-461cd5ddd276, recirc_id(0x1f),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(commit,zone=2001),b-br
ufid:fcf0aaed-cb31-4681-8e2d-4434ac66bfb6, recirc_id(0x20),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(zone=2001),recirc(0x21)
ufid:6ac9e76a-81ce-4d21-a144-9454b2e1e584, recirc_id(0x1e),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(commit,zone=1001),ct(zone=2001),recirc(0x1f)
ufid:7d62f8ec-41fd-4fc8-93a3-4c4c08d6ea3d, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(zone=1001),recirc(0x20)
```

The dump prints in no particular order, so sort it in your head by direction and `recirc_id`. There are six megaflows, three per direction, matching the three passes you traced in Experiment 5.

A's request, entering on `a-br`, forms this chain:

- `recirc_id(0)`, `ct_state(0/0x20)` (untracked), action `ct(zone=1001),recirc(0x1e)`. This is table 0 plus table 10 collapsed: send an untracked packet from A through zone 1001 and resume at `0x1e`.
- `recirc_id(0x1e)`, `ct_state(0x21/0x23)` (`+new+trk`), action `ct(commit,zone=1001),ct(zone=2001),recirc(0x1f)`. New in zone 1001, so commit there, then immediately look up in zone 2001 and resume at `0x1f`.
- `recirc_id(0x1f)`, `ct_state(0x21/0x23)` (`+new+trk`), action `ct(commit,zone=2001),b-br`. New in zone 2001, so commit there and output to B.

B's reply, entering on `b-br`, forms the mirror chain, but every post-lookup state is `ct_state(0x22/0x22)`, which is `+est+trk`, established:

- `recirc_id(0)`, untracked, action `ct(zone=1001),recirc(0x20)`.
- `recirc_id(0x20)`, `+est+trk`, action `ct(zone=2001),recirc(0x21)`: established in zone 1001, no commit, look up in zone 2001.
- `recirc_id(0x21)`, `+est+trk`, action `a-br`: established in zone 2001, no commit, output to A.

The two chains are the datapath's compiled record of the two-gates-in-series firewall. The request commits in both zones and is forwarded; the reply is recognized as established in both zones and forwarded. And notice a subtlety in the masks that connects to Lab 20: the `ct_zone` match in every one of these flows is `ct_zone(0/0)`, fully wildcarded, even though the actions name specific zones. The zone the packet was looked up in is encoded in the `recirc_id`, not matched on `ct_zone`, because each recirculation continuation is already specific to one zone's lookup. The `ct_zone` field only needs matching when a single continuation must distinguish packets by their zone, which does not happen in this straight-line pipeline. Lab 20 is where these masks and the new-versus-established split become the whole subject.

---

## Experiment 10: watching both zones commit in the debug log

For the last experiment, use the debug log instrument from Lab 18 to watch the dual-zone connection being installed into the kernel, live, one megaflow at a time. This is where enabling debug pays off for the arc: the two commits, in two zones, appear as distinct kernel installs you can point at.

Enable debug on the three pipeline modules and, as Lab 18 established is mandatory for a reliable capture, disable the shared rate limiter on the `dpif` module so the install lines are never dropped by background revalidator chatter:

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

The `dpif` line reads `DBG` with `(rate limiting disabled)` appended, which is the confirmation that the limiter is off. Flush both caches, record the log length, and send one ping:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ovs-appctl dpctl/del-flows
$ before=$(sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}')
$ sudo ip netns exec ns-a ping -c1 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk -v n="$before" '{print $1 - n, "new lines"}'
43 new lines
```

The exact line count varies from run to run because the revalidator bookkeeping dominates it, and with the rate limiter off none of that chatter is trimmed. The lines that matter are the flow installs. Pull them with a filter on `put[create]`:

```bash
$ sudo awk -v n="$before" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep "put\[create\]"
2026-07-19T18:07:58.938Z|00054|dpif(handler31)|DBG|system@ovs-system: put[create] ufid:8eb21fb5-b6d0-4a0d-8c31-82d57f1bd5c8 recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(zone=1001),recirc(0x2a)
2026-07-19T18:07:58.938Z|00029|dpif(handler29)|DBG|system@ovs-system: put[create] ufid:5f8b328e-b930-41c0-a932-c64209e720bb recirc_id(0x2a),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(commit,zone=1001),ct(zone=2001),recirc(0x2b)
2026-07-19T18:07:58.939Z|00057|dpif(handler31)|DBG|system@ovs-system: put[create] ufid:554795c8-898f-4791-b566-559e945f5a75 recirc_id(0x2b),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(commit,zone=2001),3
2026-07-19T18:07:58.939Z|00032|dpif(handler29)|DBG|system@ovs-system: put[create] ufid:7d62f8ec-41fd-4fc8-93a3-4c4c08d6ea3d recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:ct(zone=1001),recirc(0x2c)
2026-07-19T18:07:58.939Z|00060|dpif(handler31)|DBG|system@ovs-system: put[create] ufid:c8303ce6-b755-49f7-b8b3-2db225bb1eb1 recirc_id(0x2c),dp_hash(0/0),skb_priority(0/0),in_port(3),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:ct(zone=2001),recirc(0x2d)
2026-07-19T18:07:58.939Z|00057|dpif(handler26)|DBG|system@ovs-system: put[create] ufid:97e500a2-edf9-4638-8006-af8be835341c recirc_id(0x2d),dp_hash(0/0),skb_priority(0/0),in_port(3),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:2
```

Six installs, three per direction, the same six megaflows from Experiment 9 being born one at a time. The zone numbers are now visible in the megaflow keys as hexadecimal `ct_zone` values, and this is the detail worth dwelling on. In the second line, A's post-lookup flow in the first zone, the key carries `ct_zone(0x3e9/0)`, and `0x3e9` is 1001. In the third line, A's post-lookup flow in the second zone, the key carries `ct_zone(0x7d1/0)`, and `0x7d1` is 2001. The two zone numbers this lab has used throughout appear here as the raw sixteen bit values the kernel stamps into the connection tracking key, exactly the hexadecimal formatting the `ct_zone` field definition promised. The reply flows, lines five and six, show `ct_state(0x2a/0x22)`, which is `+trk+rpl+est`, in both zones, the datapath form of the established reply you traced in Experiment 8.

To see the packet that triggered all this, filter for the miss upcall:

```bash
$ sudo awk -v n="$before" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep -A2 "miss upcall" | head -3
2026-07-19T18:07:58.938Z|00046|dpif(handler31)|DBG|system@ovs-system: miss upcall:
recirc_id(0),dp_hash(0),skb_priority(0),in_port(2),skb_mark(0),ct_state(0),ct_zone(0),ct_mark(0),ct_label(0),eth(src=00:00:00:00:00:0a,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10,dst=10.0.0.20,proto=1,tos=0,ttl=64,frag=no),icmp(type=8,code=0)
icmp,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0 icmp_csum:834a
```

This is A's echo request arriving with `recirc_id(0)`, `ct_state(0)`, `ct_zone(0)`, entirely untracked and unclassified. One packet like this, missing the cache, drove all six installs above: two lookups, two commits, in two zones, from a single upcall. The debug log makes the dual-zone machinery as concrete as it can be made.

---

## Teardown

Honor the single topology rule: fully dismantle this experiment before starting Lab 20. Delete the bridge and the namespaces, and flush the connection table, because its entries are global and outlive the bridge.

```bash
$ sudo ovs-vsctl --if-exists del-br br-ct
$ sudo ip netns del ns-a
$ sudo ip netns del ns-b
$ sudo ip link del a-br 2>/dev/null
$ sudo ip link del b-br 2>/dev/null
$ sudo ovs-appctl dpctl/flush-conntrack
```

Confirm the machine is clean again, matching the baseline:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

Empty namespace list, a bare Open vSwitch record, and no openvswitch links. The debug levels you set are runtime state and will reset to `file:info` on the next `ovs-vswitchd` restart, as Lab 18 explained; leaving them at `dbg` for the rest of the arc is harmless and useful. The board is clear for the next lab.

---

## What you built and why it matters

You built a pipeline that drives a single connection through two independent connection tracking zones and commits it in each, and you proved, from the connection table, from the flow counters, from the datapath cache, and from the debug log, that the two zones are genuinely separate namespaces for connection state.

The mechanism rests on the contrast stated at the top. Two `ct()` actions naming the same zone share one tracking instance, so one connection produces one table entry; two `ct()` actions naming different zones are isolated, so the identical connection produces two entries, one per zone, with byte for byte identical five tuples. That isolation is total, and it is the reason a single cloud host can enforce stateful policy for many tenants that all use overlapping addresses: each tenant's connections live in a zone the others cannot reach, exactly as a VRF isolates overlapping routes.

Along the way you learned the three fields a real controller uses to drive this. The zone is a read only sixteen bit `ct_zone`, populated by the `ct` action, giving 65536 tracking instances per datapath. The zone number is not hardcoded in the rule; it is loaded into a register, `reg13`, early in the pipeline and passed to `ct()` as `zone=NXM_NX_REG13[0..15]`, so one pipeline can serve any tenant by stamping the right zone at ingress. And `metadata`, a sixty four bit scratch pad, carries the logical datapath identity the same way, surviving recirculation alongside the registers while the conntrack fields are cleared and refilled on every `ct()`. That survival is the quiet foundation of the whole scheme: a decision made before conntrack remains readable after it.

Two things carry directly into the rest of the arc. Lab 20 takes the datapath megaflows you dumped in Experiment 9 and makes the new-versus-established split and the `ct_zone` masks its entire subject, so the `0x21/0x23` and `0x22/0x22` notation becomes second nature. Lab 21 takes the two zones you ran on one host here and puts them on two real bridges connected by a Geneve tunnel, carrying the `metadata` logical key in the tunnel VNI exactly as OVN does, to reproduce the full multi chassis Security Group path by hand. The zone, the register, and the metadata you practiced here are the vocabulary that lab is written in.
