# Lab 20: Recirculation, recirc_id, and how conntrack partitions the datapath cache

This is the third lab in the connection tracking arc, and it turns the lens around. Labs 18 and 19 looked at conntrack from the top, as an OpenFlow feature you assemble out of `ct()` actions and policy tables. This lab looks at it from the bottom, from inside the kernel datapath cache you first met in Labs 11 through 16. The question it answers is the one those earlier labs could not: what does the fast path actually do with a `ct()` action, and why does one connection turn into several separate cached flows.

The single mechanism behind every answer is recirculation. When a packet hits `ct()`, the datapath cannot finish the job in one pass. It freezes the packet, hands it to the connection tracker, and then re-injects it into the pipeline to continue with the answer attached. Each re-injection is named by a number the switch invents, the `recirc_id`, and it is that number, together with the `ct_state` bits, that slices one logical connection into the multiple megaflows you saw hints of in Lab 18. This lab makes that slicing explicit and reads it out of the live cache, the debug log, and the OVS source.

Everything below is a live capture from the switch on this machine at OVS 2.17.9. Source citations point into the OVS source tree checked out at tag v2.17.9. Paths are given relative to the tree, and a citation names the function, structure, or macro it refers to, for example `struct frozen_state` in `ofproto/ofproto-dpif-rid.h`.

This lab depends on three earlier ones. From Lab 11 you need the idea of the slow path: a cache miss punts the first packet of a flow up to `ovs-vswitchd`, which runs the pipeline and installs a megaflow. From Labs 12 and 15 you need the megaflow itself: a key, a mask, and an action list cached in the kernel. From Lab 18 you need the `ct_state` bits and the stateful firewall pipeline, which this lab reuses without re-deriving. If any of those is not fresh, read them first.

---

## Cisco framing before any OVS detail

Recirculation is not a software oddity. It is a technique physical forwarding hardware has used for decades, under the same name.

A forwarding ASIC on a Cisco Nexus or Catalyst platform is a fixed pipeline. A frame enters, passes once through a fixed sequence of lookup stages (Layer 2, Layer 3, ACL, QoS), and leaves. That single pass is fast precisely because it is fixed and finite. But some features need more work than one pass can hold. VXLAN routing needs a decapsulation and then a fresh Layer 3 lookup on the inner header. Policy Based Routing feeding into NAT needs one lookup's result to become another lookup's input. When a feature exceeds what one pass can express, the ASIC recirculates the frame: it loops the frame back to the front of the pipeline for a second pass. Network engineers learn to account for this because recirculation consumes pipeline bandwidth. A port doing heavy VXLAN routing can appear to lose forwarding capacity, and the reason is that every such frame traverses the pipeline twice.

Open vSwitch does exactly this, in software, and for exactly the same reason. The kernel datapath is a single-lookup engine: it takes a packet, matches it against one cached flow, and runs that flow's actions. That is what makes it fast, the same way the fixed ASIC pass is fast. A `ct()` action cannot fit in that model, because the pipeline's later decisions depend on an answer, the `ct_state`, that does not exist until the connection tracker has run. So OVS does what the ASIC does: it runs the packet through the datapath, and when it reaches `ct()` it loops the packet back to the front for another pass, this time carrying the connection tracker's answer. The `recirc_id` is the label on that loop, the software equivalent of the ASIC deciding which recirculation path a frame is on.

Hold that analogy through the whole lab. Recirculation is a second trip through the forwarding engine, the datapath charges you for each trip, and the `recirc_id` names the trip.

---

## The one idea to hold in your head

The kernel datapath can perform exactly one flow lookup per pass over a packet. A `ct()` action needs two classifications: one to decide "send this to the connection tracker," and a second, after the answer comes back, to decide "given that the tracker called this new, commit it and forward" or "given that it called this established, just forward." Two classifications cannot happen in one lookup, so the pipeline must be traversed twice, and the datapath needs a separate cached flow for each traversal.

That is the whole lab in one sentence. A `ct()` action forces the pipeline to split into a pre-conntrack pass and a post-conntrack pass, the `recirc_id` names the boundary between them, and because the post-conntrack pass classifies on `ct_state`, a single connection can need several post-conntrack flows, one per distinct connection state. Everything below is a measurement of that split.

---

## The ct_state bits, recalled from Lab 18

You will read `ct_state` masks in hexadecimal throughout this lab, so keep the bit values in view. They are defined by the `CS_STATES` macro in `lib/packets.h`:

```text
+new   NEW          bit 0    value 0x01   part of a new connection, not yet established
+est   ESTABLISHED  bit 1    value 0x02   part of a connection conntrack already knows
+rel   RELATED      bit 2    value 0x04   related to an existing connection
+rpl   REPLY_DIR    bit 3    value 0x08   travelling in the reply direction of its connection
+inv   INVALID      bit 4    value 0x10   conntrack could not make sense of this packet
+trk   TRACKED      bit 5    value 0x20   this packet has been through ct(), the state bits are valid
```

When the datapath prints `ct_state(0x21/0x23)`, the `0x21` is the value and the `0x23` is the mask. The value `0x21` is `0x20 | 0x01`, that is `+trk+new`. The mask `0x23` is `0x20 | 0x02 | 0x01`, meaning the flow tests the trk, est, and new bits and ignores the rest. Reading these pairs fluently is the skill this lab builds.

---

## Topology

One bridge, two namespace hosts on the same IPv4 subnet. This is the identical topology from Lab 18, reused deliberately: the pipeline is already familiar, so all of your attention can go to the datapath cache underneath it. The datapath port numbers in brackets are the kernel's internal numbering, which is offset from the OpenFlow `ofport` numbers by the presence of the internal bridge port; you will need both, because the datapath dump names ports one way and the flow rules name them another.

```topology
                         bridge: br-ct
             +---------------------------------------+
             |                                       |
  ns-a       |   a-br (ofport 1)     b-br (ofport 2) |       ns-b
 +--------+  |   [dp port 2]         [dp port 3]     |   +--------+
 | a-ns   |==|                                       |==| b-ns   |
 |10.0.0.10  |         br-ct (internal, LOCAL)       |  |10.0.0.20|
 |00:..:0a|  |         [dp port 1]                   |  |00:..:0b|
 +--------+  |                                       |  +--------+
             +---------------------------------------+

 ns-a  a-ns  10.0.0.10/24  MAC 00:00:00:00:00:0a  veth pair to a-br  ofport 1  dp port 2
 ns-b  b-ns  10.0.0.20/24  MAC 00:00:00:00:00:0b  veth pair to b-br  ofport 2  dp port 3
 br-ct internal LOCAL port is dp port 1 (the separate ovs-system device is dp port 0)

 Pipeline: the Lab 18 single-zone stateful firewall (zone 1).
 A may open connections to B; B's replies are allowed; B may not initiate.
```

---

## Baseline evidence

Before building anything, prove the machine is empty. Datapath flows and conntrack entries left over from an earlier experiment would corrupt every capture in this lab, so a leftover bridge or namespace here must be torn down before you continue.

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

The netns list is empty, `ovs-vsctl show` prints only the bare Open vSwitch record with no bridges, and there are no openvswitch link devices. This is a clean machine.

One caution specific to this lab. The kernel datapath can wedge after a long session of heavy bridge and flow churn: it keeps forwarding through the OpenFlow pipeline, but it stops installing new megaflows, so `dpctl/dump-flows` comes back empty even though `ping` succeeds and the OpenFlow counters climb. If you ever see that combination, an empty datapath dump alongside working traffic, the datapath is wedged and no capture will be trustworthy. The cure is a full daemon restart:

```bash
$ sudo /usr/share/openvswitch/scripts/ovs-ctl restart --system-id=random
```

The restart preserves the bridge and namespaces, because those live in the OVSDB and the kernel, and it reloads the saved OpenFlow flows, but it clears the datapath and resets every runtime debug level to its default. After a restart you must re-enable the debug lens described below. Take each experiment's live capture in one clean pass rather than repeating flush and delete cycles, because that churn is exactly what wedges the datapath.

---

## Build the topology and the pipeline

Create the bridge, two namespaces each joined by a veth pair, IPv6 disabled and static ARP pinned so that the only frames on the bridge are the IPv4 packets this lab is about. These are the same build steps as Lab 18; they are repeated here in full so this lab stands on its own.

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
        Port br-ct
            Interface br-ct
                type: internal
        Port b-br
            Interface b-br
    ovs_version: "2.17.9"

$ sudo ip netns list
ns-b (id: 1)
ns-a (id: 0)

$ sudo ip netns exec ns-a ip -brief addr show
lo               UNKNOWN        127.0.0.1/8
a-ns@if32        UP             10.0.0.10/24

$ sudo ip netns exec ns-b ip -brief addr show
lo               UNKNOWN        127.0.0.1/8
b-ns@if34        UP             10.0.0.20/24

$ sudo ip netns exec ns-a ip neigh show
10.0.0.20 dev a-ns lladdr 00:00:00:00:00:0b PERMANENT

$ sudo ip netns exec ns-b ip neigh show
10.0.0.10 dev b-ns lladdr 00:00:00:00:00:0a PERMANENT
```

The veth peer indices, `if32` and `if34` here, are assigned by the kernel and will differ on your machine; nothing in this lab depends on them.

Now install the pipeline. This is the Lab 18 four-table single-zone stateful firewall, unchanged. Table 0 records the ingress side in register 14, table 10 sends every untracked packet through `ct()`, table 20 is the policy, and table 30 forwards by destination MAC.

Two pieces of the syntax below were introduced in Labs 17 and 18 and are worth a one-line refresher, since this lab reads the results of these rules closely. `load:0x1->NXM_NX_REG14[]` writes the value `1` into register 14, one of sixteen general-purpose scratch-pad fields that travel with a packet through the pipeline; the friendly name for that field is `reg14`, and the long form `NXM_NX_REG14` is simply its formal OpenFlow field name, the name you must use inside a `load` action. The rule loads `1` for packets from A and `2` for packets from B, so a later table can still tell which side the packet came from. And `resubmit(,10)` sends the packet to table 10 to continue matching there, then returns, the pipeline's equivalent of a function call, exactly as Lab 17 established. If either of those is not yet automatic, revisit Labs 17 and 18 before continuing, because this lab spends its attention on what the datapath does with these rules rather than on the rules themselves.

```bash
$ sudo ovs-ofctl del-flows br-ct
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=1),resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=100,ip,ct_state=+inv+trk actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=10,ip actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1"
```

Read it back to confirm:

```bash
$ sudo ovs-ofctl dump-flows br-ct
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.091s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)
 cookie=0x0, duration=0.079s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)
 cookie=0x0, duration=0.071s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=1)
 cookie=0x0, duration=0.060s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=0.052s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=1),resubmit(,30)
 cookie=0x0, duration=0.036s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=0.021s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
 cookie=0x0, duration=0.013s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2
 cookie=0x0, duration=0.005s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
```

Finally, enable the debug lens. As in Lab 18, raise the three modules that narrate the upcall path to `dbg` on the file destination, and disable the shared `dpif` rate limiter so no install line is dropped. These are runtime settings that a daemon restart clears.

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

---

## Experiment 1: the freeze, the fork, and the thaw

This whole lab turns on one mechanism, recirculation, which comes in three phases the trace calls freeze, fork, and thaw. Before the tool output, here is the plain picture, because the names are computer-science jargon a network engineer has not met.

Think of the pipeline as a worker following a checklist. Partway down the list is a step, `ct()`, that the worker cannot finish at the desk; it needs the connection tracker, which lives elsewhere. So the worker freezes: writes a bookmark recording exactly which checklist, which line to resume at, and the few notes that must survive the trip. Then the pipeline forks: it makes a copy of the packet and sends that copy off to the connection tracker, while the current pass ends. When the copy comes back from the tracker with an answer attached, the pipeline thaws: it reads the bookmark, jumps to the recorded line, and finishes the remaining steps. The Cisco parallel is the ASIC recirculation from the framing section above: a frame looped back through the forwarding pipeline for a second pass, charged one trip per loop. Freeze is bookmarking the job, fork is the loopback copy, thaw is picking the job back up.

With that image in hand, start at the OpenFlow level, because the datapath behavior you will measure later is a compiled form of what happens here. Use `ofproto/trace` to walk one packet from A to B through the pipeline. The `-generate` flag makes the trace resume after `ct()` with a concrete default state (new and tracked, as the trace itself reports) rather than stopping at the conntrack side trip. That default is correct for this new connection; just remember, as in Lab 18, that `-generate` does not consult connections actually committed in the table, so treat the trace as a picture of pipeline structure, not as proof of live connection state.

```bash
$ sudo ovs-appctl ofproto/trace br-ct "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" -generate
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-ct")
---------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG14[]
    resubmit(,10)
10. ct_state=-trk,ip, priority 100
    ct(table=20,zone=1)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(zone=1),recirc(0x3)

===============================================================================
recirc(0x3) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0x3,ct_state=new|trk,ct_zone=1,eth,icmp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-ct")
---------------
    thaw
        Resuming from table 20
20. ct_state=+new+trk,ip,reg14=0x1, priority 110
    ct(commit,zone=1)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,30)
30. ip,dl_dst=00:00:00:00:00:0b, priority 100
    output:2

Final flow: recirc_id=0x3,eth,icmp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0x3,ct_state=+new-est+trk,eth,ip,in_port=1,dl_dst=00:00:00:00:00:0b,nw_frag=no
Datapath actions: ct(commit,zone=1),3
```

Three words in this trace name the three phases of recirculation, and they are worth pinning down because the rest of the lab uses them constantly.

The freeze happens at table 10 when the packet reaches `ct(table=20,zone=1)`. The trace prints "A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20." That is not narration added for the trace; it is a message the translator emits from the real code path. The function `compose_recirculate_and_fork()` in `ofproto/ofproto-dpif-xlate.c` sets `ctx->freezing = true` and calls `finish_freezing__`, which builds a checkpoint of the packet's pipeline state and allocates a `recirc_id` to name it. Freezing is the general act of halting translation so it can be resumed; recirculation is freezing used to re-enter the datapath.

The fork is the "clone" language. The current pass ends here, its work reduced to the `Datapath actions` line at the bottom of the first block: `ct(zone=1),recirc(0x3)`. Read that as an instruction to the datapath: send this packet to the connection tracker in zone 1, then re-inject it under `recirc_id` 0x3. Nothing after the `ct()` in the original action list runs in this pass; it has been deferred to the resumed pass.

The word `drop` printed just after each `ct(...)` line (at table 10 in the first block, and again after `ct(commit,...)` in the second) is the one thing in this trace that misleads a first-time reader, because the same packet is plainly forwarded a few lines later. It is not a real discard. It is how `ofproto/trace` marks the end of the current branch of translation: once the packet has been frozen and handed off, this branch has nothing left to do, so the trace writes `drop` to mean "this pass stops here." The packet's actual fate is the `Datapath actions` line beneath it (which recirculates it) plus the resumed block that follows. Whenever you see `drop` immediately under a `ct(...)` in a trace, read it as "end of this frozen pass," not as "packet discarded."

The thaw is the second block, introduced by the word `thaw` and "Resuming from table 20." The packet re-enters the pipeline, no longer at table 0 but at the table the freeze recorded, table 20, carrying the connection tracker's answer as `ct_state=new|trk`. From there it runs the deferred work: it matches the priority 110 new-and-permitted rule, commits, and forwards.

Now read the two lines that reveal what the freeze carried across. Look at the first block's second message: "Sets the packet to an untracked state, and clears all the conntrack fields," emitted from `compose_conntrack_action()` in `ofproto/ofproto-dpif-xlate.c`. The connection state is wiped at the freeze. Yet look at the resumed `Flow:` line after the thaw: it still reads `reg14=0x1`. The register you loaded in table 0, before the freeze, survived into the resumed pass. The `ct_state`, by contrast, was cleared and then freshly re-attached by the lookup as `new|trk`. One field survived the freeze and one did not, and the next experiment shows in the source exactly why.

Each block also ends in a `Megaflow:` line, and it is worth one sentence now because Experiment 3 turns it into the main event. The `Megaflow:` line is the trace predicting the cached kernel rule this pass would create: it lists only the fields that rule would match on, with everything else wildcarded. The first block predicts a pre-conntrack entry keyed on `ct_state=-trk`, and the second a post-conntrack entry keyed on `ct_state=+new-est+trk`. When you dump the real datapath cache in Experiment 3, you will find these same two shapes as actual entries.

One last detail, which the next experiments will make into a theme. This trace allocated `recirc_id` 0x3. It is a hypothetical walk; no packet actually crossed the wire. Keep that 0x3 in mind.

---

## Experiment 2: what the freeze checkpoints, in the source

The freeze must save enough of the packet's pipeline state to resume it faithfully, and no more. Exactly what it saves is a C struct, and reading it explains Experiment 1's observation that `reg14` survived while `ct_state` did not.

The checkpoint is `struct frozen_state` in `ofproto/ofproto-dpif-rid.h`:

```c
struct frozen_state {
    /* Initial table for processing when thawing. */
    uint8_t table_id;

    /* Pipeline context for processing when thawing. */
    struct uuid ofproto_uuid;     /* Bridge to resume from. */
    struct frozen_metadata metadata; /* Flow metadata. */
    uint8_t *stack;               /* Stack if any. */
    size_t stack_size;
    mirror_mask_t mirrors;        /* Mirrors already output. */
    bool conntracked;             /* Conntrack occurred prior to freeze. */
    bool was_mpls;                /* MPLS packet */
    struct uuid xport_uuid;       /* UUID of 1st port packet received on. */

    /* Actions to be translated when thawing. */
    struct ofpact *ofpacts;
    size_t ofpacts_len;           /* Size of 'ofpacts', in bytes. */
    struct ofpact *action_set;
    size_t action_set_len;        /* Size of 'action_set', in bytes. */

    /* User data for controller userspace cookie. */
    uint8_t *userdata;
    size_t userdata_len;
};
```

If you do not read C, a `struct` is simply a named bundle of fields, like one row of a form with a labelled box for each value; the lines inside the braces are the boxes. The word before each box name is its data type and can be skimmed: `uint8_t` is a small integer, `bool` is a true/false flag, `size_t` is a length, and a name with a `*` (like `uint8_t *stack`) is a pointer, a reference to data stored elsewhere. The `/* ... */` pieces are comments. You do not need to decode every box; only a few carry the lesson, and the rest are bookkeeping the switch needs but you can skip.

The three boxes that matter here are these. The `table_id` is why the thaw resumed at table 20 rather than table 0: the freeze recorded which table to continue from. The `ofpacts` are the deferred actions, the work that had not yet run when the packet froze. And the flow's own field values are in the nested `struct frozen_metadata`. The remaining boxes are the switch's internal accounting for the resumed pass: `ofproto_uuid` and `xport_uuid` identify the bridge and the ingress port to resume on, `stack` and `action_set` hold OpenFlow scratch state, `mirrors` remembers which port mirrors already fired, `was_mpls` and `conntracked` are flags about what happened before the freeze, and `userdata` carries an optional controller cookie. None of them change the story of what survives the freeze; that story lives entirely in the nested metadata bundle, `struct frozen_metadata` in `ofproto/ofproto-dpif-rid.h`:

```c
struct frozen_metadata {
    /* Metadata in struct flow. */
    struct flow_tnl tunnel;       /* Encapsulating tunnel parameters. */
    ovs_be64 metadata;            /* OpenFlow Metadata. */
    uint64_t regs[FLOW_N_XREGS];  /* Registers. */
    ofp_port_t in_port;           /* Incoming port. */
};
```

This four-field list is the answer to Experiment 1. The registers are checkpointed, in `regs`, so `reg14=0x1` reappeared after the thaw. The OpenFlow `metadata` field is checkpointed, which is why the metadata trick you used for logical-datapath identity in Lab 19 survives recirculation. The tunnel parameters and the input port are checkpointed too. But `ct_state` is not in this struct anywhere, and that is deliberate: the whole point of the recirculation is to go and compute a fresh `ct_state` from the connection tracker, so carrying the old one across would be meaningless. The `frozen_state` even records a separate boolean, `conntracked`, to remember only that conntrack has run, not what it returned.

So the rule you saw in Lab 19 and again in Experiment 1, registers and metadata survive a recirculation while `ct_state` is cleared, is not a quirk of behavior. It is the literal field list of `frozen_metadata`. What is in the struct survives; what is not, does not.

---

## Experiment 3: the datapath cache after one ping

Now leave the hypothetical trace behind and send a real packet, then read what the kernel cached. Read these lines the way Lab 18 taught: every field is printed `value/mask`, a mask of `(0/0)` means "wildcard, ignore," and the only fields worth reading here are `recirc_id`, `in_port`, `ct_state`, and the `actions:` at the end. Each line begins with `ufid:` and a long hex string; that is the entry's unique flow identifier, the kernel's own serial number for this one cached flow. You will use those `ufid` values in Experiment 10 to prove that a log line and a cache entry are the very same object, so it is worth knowing they are stable handles, but you never match traffic on them. Flush the connection table so the ping starts from a known empty state, send a single ping, and dump the datapath flows with masks shown.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c1 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo ovs-appctl dpctl/dump-flows -m | grep "eth_type(0x0800)"
ufid:552d15e4-7e1b-4b2c-897e-cdc282e4a45d, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(zone=1),recirc(0x1)
ufid:22b7bd6f-76a2-4adc-933f-af38e04304f1, recirc_id(0x1),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(commit,zone=1),b-br
ufid:a371918e-5e2a-489f-a917-8541bcd9b04c, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(zone=1),recirc(0x2)
ufid:1a475e1f-0c08-4d98-b85a-ee1ee808e215, recirc_id(0x2),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:a-br
```

One ping, four cached flows. They fall cleanly into two groups by their `recirc_id`, and that grouping is the whole point.

The two flows with `recirc_id(0)` are the pre-conntrack megaflows, one for each direction of the ping. A packet that has just arrived on a port has `recirc_id` 0 by definition; it has not been recirculated yet. Look at the first line, A's pre-conntrack flow. Its match is `ct_state(0/0x20)`, which reads "the trk bit is zero," that is, untracked. Its action is `ct(zone=1),recirc(0x1)`. This single cached flow is the datapath form of the entire journey from table 0 through table 10: classify the packet as untracked, send it to the connection tracker in zone 1, and re-inject it under `recirc_id` 0x1. It does not forward the packet anywhere. Its only job is to hand the packet to conntrack and label the continuation.

The two flows with a nonzero `recirc_id` are the post-conntrack megaflows. A's, in the second line, has `recirc_id(0x1)`, matching the continuation that A's pre-conntrack flow named. Its match adds `ct_state(0x21/0x23)`, that is `+trk+new`, and its action is `ct(commit,zone=1),b-br`. This is the datapath form of tables 20 and 30 collapsed: given that the tracker called this packet new, commit it and output to B. B's reply follows the same shape under `recirc_id(0x2)`, matching `ct_state(0x22/0x22)`, that is `+trk+est`, with the bare action `a-br`.

This is the split the whole lab is about, and here it is in its simplest form. The pipeline you wrote as tables 0, 10, 20, and 30 did not become one cached flow. It became two per direction: one before the connection tracker ran, one after, joined by a `recirc_id`. The datapath cannot express "look up, then decide" in a single cached entry, so it caches the two halves separately and the `recirc_id` is the seam.

Notice what is wildcarded. The pre-conntrack flow's Ethernet and IPv4 fields are almost entirely masked to zero, `src=0.0.0.0/0.0.0.0` and so on, because the only thing that pass needs to test is the input port and the trk bit; everything else is irrelevant to the decision "send this to conntrack." This is the megaflow wildcarding you studied in Labs 12 and 15, working exactly as before. Conntrack does not change how megaflows are built; it only adds the `ct_state` and `recirc_id` dimensions to what they can match on.

---

## Experiment 4: recirc_id 0 versus a continuation, and who chooses it

The `recirc_id` is the single most important number in this lab, so it is worth being precise about what it is, what the value 0 means, and crucially, who assigns it. The authority for all of this is the long comment titled "Freezing and recirculation" that precedes `struct frozen_metadata` at the head of `ofproto/ofproto-dpif-rid.h`. Two of its sentences settle the matter.

The first, from the comment's "Data path and user space interface" subsection, is:

```text
 * datapath it is assigned with recirc_id 0, which indicates no recirculation.
```

A word on "continuation," since it carries the rest of the lab and it is programmer vocabulary, not network vocabulary. A continuation is simply the saved bundle of pipeline state that lets translation resume later: which table to jump back to, which actions still have to run, and the metadata that must survive. It is exactly the bookmark from the freeze analogy in Experiment 1, and it is exactly the `frozen_state` struct you read in Experiment 2. Those three names, the bookmark, the `frozen_state`, and the continuation, all refer to the same one thing; the lab uses "continuation" from here on because that is the word for the saved-work-to-be-resumed idea. A `recirc_id` is just the number that names one such continuation.

So `recirc_id` 0 is not a real continuation; it is the reserved value meaning "this packet has not been recirculated." That is why both pre-conntrack flows in Experiment 3 matched `recirc_id(0)`: they match freshly arrived packets. Every nonzero `recirc_id` names one specific frozen continuation.

The second, from the same subsection, is:

```text
 * Recirc_ids are managed by the user space, opaque to the datapath.
```

This is the sentence that catches most people out. The `recirc_id` is chosen by `ovs-vswitchd` in userspace, not by the kernel and not by you. You never write a `recirc_id` in a flow rule; the translator invents one every time it needs to name a continuation, and the kernel treats it as an opaque token to look up. The allocation happens in `recirc_alloc_id_ctx()` in `ofproto/ofproto-dpif-rid.c`, which the freeze calls to turn a `frozen_state` into a number.

You already have the proof in hand. In Experiment 1, the hypothetical trace of A's packet allocated `recirc_id(0x3)`. In Experiment 3, the real packet along the identical path was handled with `recirc_id(0x1)`. Same packet, same pipeline, two different `recirc_id` values, because the number is not derived from the packet at all. It is a name handed out for a continuation context at the moment that context is created. Contrast this with the `ct_zone`, which is 1 in every capture because you chose it and wrote it into the `ct()` action. The zone is yours; the `recirc_id` is the switch's.

This is why every capture in this arc warned you that the `recirc_id` values would differ from run to run. They are allocated on demand, and the next experiments show the small pool they are allocated from and why the numbers stay low.

---

## Experiment 5: the new versus established split under one recirc_id

Experiment 3 used a single ping, so A's direction produced only one post-conntrack flow, the new one. The deeper structure appears when a connection carries more than one packet in the same direction, because the first packet is new and every packet after it is established, and those two states need different actions. Send a two-packet ping and dump again.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo ovs-appctl dpctl/dump-flows -m | grep "eth_type(0x0800)"
ufid:552d15e4-7e1b-4b2c-897e-cdc282e4a45d, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.004s, dp:ovs, actions:ct(zone=1),recirc(0x4)
ufid:8ca44e08-1d82-4884-aa23-c270a773cd3a, recirc_id(0x4),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(commit,zone=1),b-br
ufid:e4b1a8b1-3b9f-4143-be1e-84155f6a1d93, recirc_id(0x4),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:b-br
ufid:9243ba5c-563d-45cf-be83-8056f81903af, recirc_id(0x5),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.004s, dp:ovs, actions:a-br
ufid:a371918e-5e2a-489f-a917-8541bcd9b04c, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.004s, dp:ovs, actions:ct(zone=1),recirc(0x5)
```

Five flows now, and the important pair is the two that share `recirc_id(0x4)`, A's continuation. Line by line for A's direction:

- `recirc_id(0)`, `ct_state(0/0x20)`, action `ct(zone=1),recirc(0x4)`: A's pre-conntrack flow, unchanged in role from Experiment 3.
- `recirc_id(0x4)`, `ct_state(0x21/0x23)`, action `ct(commit,zone=1),b-br`: A's post-conntrack flow for a new packet. Commit the connection, then forward.
- `recirc_id(0x4)`, `ct_state(0x22/0x22)`, action `b-br`: A's post-conntrack flow for an established packet. Just forward, no commit.

Two megaflows, the same `recirc_id`, the same ingress port, the same everything except the `ct_state` mask, and two different actions. This is the split named in the lab's opening. It exists because the two packets of the ping, though identical on the wire, are in different connection states: the first is new and must be committed, the second is established and must not be committed a second time. The OpenFlow pipeline expresses that difference with two priority levels in table 20, but the datapath cannot re-run table 20; it can only match a cached flow. So it caches both outcomes, keyed by the `ct_state` the connection tracker will report, and lets the tracker's answer select between them at the recirculation point.

If you have tuned a Cisco ASA, you have seen this exact two-tier shape before, under different names. The ASA splits its work into a session management path and an accelerated fast path. The very first packet of a connection takes the slow session path: the firewall runs its full policy, builds a connection table entry, and does the expensive one-time setup. Every packet after that, belonging to the now-established connection, takes the fast path, a lean lookup that skips the setup because it has already been done. The two datapath megaflows here are OVS building precisely that structure on its own: the `ct_state(0x21/0x23)` flow is the session-setup path for the connection's first packet, the one that runs `ct(commit)` to record the connection, and the `ct_state(0x22/0x22)` flow is the fast path for every established packet after it, which forwards without re-committing. The difference from the ASA is only that here you can see both entries laid out in a plain text dump, whereas on the ASA they are hidden inside the platform.

This is the concrete reason a single steady connection is not one datapath flow. It is at least one pre-conntrack flow plus two post-conntrack flows in the initiating direction, because the connection's own first packet differs from its rest. When Lab 18 told you that conntrack "splits one logical rule into separate megaflows for new and established traffic," this pair of `recirc_id(0x4)` flows is that split, isolated and named.

The `used:` and `packets:` fields tell you which flows actually carried traffic. The pre-conntrack flows show `packets:1, used:0.004s`: each direction's first packet went through them and built the continuation. The post-conntrack flows here show `packets:0, used:never` because the packets that triggered their installation were handled in the slow path during the miss, a point Experiment 10 returns to; subsequent cached traffic would increment them.

---

## Experiment 6: reading the ct_state masks bit by bit

The split in Experiment 5 turned entirely on the `ct_state` mask pairs, so decode them explicitly. A datapath match is written value/mask. A bit of the packet's `ct_state` participates in the match only where the mask bit is 1, and where it participates it must equal the corresponding value bit. Take the three masks from the captures above and read them against the bit table from the top of the lab.

`ct_state(0/0x20)`, the pre-conntrack flows. The mask is `0x20`, the trk bit alone. The value is `0`. So this flow matches "trk bit is zero, all other ct_state bits ignored," that is, any untracked packet. It is deliberately blind to new, est, and the rest, because before the tracker runs, none of those are known. This is the minimal possible conntrack match: is this packet tracked yet or not.

`ct_state(0x21/0x23)`, A's new post-conntrack flow. The mask is `0x23`, which is `0x20 | 0x02 | 0x01`, the trk, est, and new bits. The value is `0x21`, which is `0x20 | 0x01`, trk and new set, est clear. So this flow matches "tracked, new, and not established," and ignores every bit outside those three. The est bit is in the mask, at value 0, so the flow specifically excludes established packets. That exclusion is what stops this new-and-commit flow from also catching the connection's later established packets.

`ct_state(0x22/0x22)`, the established post-conntrack flows in both directions. The mask is `0x22`, the trk and est bits. The value is `0x22`, both set. So this flow matches "tracked and established," and, because the new bit is not in its mask at all, it does not care whether new is set. The two masks divide the tracked packets cleanly: `0x21/0x23` claims the new-not-established ones, `0x22/0x22` claims the established ones, and no packet satisfies both.

That the two masks are different, `0x23` versus `0x22`, is not cosmetic. Each megaflow's mask is built from exactly the `ct_state` bits the winning OpenFlow rule had to test to be selected over its rivals, the same mask-construction logic you saw for ordinary fields in Lab 15. The new rule at priority 110 had to prove the packet was new and not already established, so its mask includes the est bit; the established rule at priority 120 only had to prove est, so its mask omits new. The datapath masks are a photograph of what the classifier actually examined.

One more mask worth seeing is the reply direction's, which you can read in the debug capture of Experiment 10: `ct_state(0x2a/0x22)`. The value `0x2a` is `0x20 | 0x08 | 0x02`, that is `+trk+rpl+est`. The mask is still `0x22`, trk and est, so the flow matched on established-and-tracked and the rpl bit rode along in the value without being tested. The reply is allowed because it is established; that it is also in the reply direction is recorded but, for this policy, not decisive.

---

## Experiment 7: chained recirculation, two ct() calls, two links

A single `ct()` produced one recirculation. What does a second `ct()` produce? To find out, temporarily replace table 30 so that instead of forwarding, it runs a second `ct()` into a different zone and only then forwards. This mirrors, in miniature, the dual-zone pipeline of Lab 19, but here the interest is purely in what happens to the `recirc_id`.

```bash
$ sudo ovs-ofctl del-flows br-ct "table=30"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip actions=ct(table=40,zone=2)"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
$ sudo ovs-ofctl add-flow br-ct "table=40,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1"
$ sudo ovs-appctl ofproto/trace br-ct "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" -generate
    ct(table=20,zone=1)
Datapath actions: ct(zone=1),recirc(0x6)
recirc(0x6) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
Flow: recirc_id=0x6,ct_state=new|trk,ct_zone=1,eth,icmp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
        Resuming from table 20
    ct(commit,zone=1)
    ct(table=40,zone=2)
Datapath actions: ct(commit,zone=1),ct(zone=2),recirc(0x7)
recirc(0x7) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
Flow: recirc_id=0x7,ct_state=new|trk,ct_zone=2,eth,icmp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
        Resuming from table 40
Datapath actions: 3
```

(The trace output above is filtered to the recirculation-relevant lines for readability.)

The packet now recirculates twice, and the two recirculations chain. The first `ct()` in table 10 froze the packet and named the continuation `recirc(0x6)`; the datapath action for the first pass is `ct(zone=1),recirc(0x6)`. The packet thaws at `recirc_id=0x6` with `ct_zone=1`, runs table 20's commit, and reaches table 30, where the second `ct()` freezes it again and names a new continuation, `recirc(0x7)`. The datapath action for that middle pass is `ct(commit,zone=1),ct(zone=2),recirc(0x7)`: it finishes the first zone's commit, sends the packet into the second zone, and re-injects it under 0x7. The packet thaws a second time at `recirc_id=0x7`, now with `ct_zone=2`, and finally forwards.

Two `ct()` calls, two freezes, two `recirc_id` values, one chained after the other. This is the same recirculation mechanism from Experiment 1, simply applied twice, and it is why Lab 19's dual-zone connection produced a chain of datapath flows rather than a pair: each `ct()` adds one link, one pre-to-post boundary, to the chain. There is a hard ceiling on how deep this can go; the "Data path and user space interface" subsection of the same header comment that precedes `struct frozen_metadata` in `ofproto/ofproto-dpif-rid.h` notes that a RECIRC action can be nested but "datapath implementation limits the number of nested recirculations to prevent unreasonable nesting depth or infinite loop." The header comment states the rule but not the number. The number lives in the translator: a single packet may be resubmitted and recirculated at most as many times as the `MAX_DEPTH` macro in `ofproto/ofproto-dpif-xlate.c` defines, which is 64, and when a packet exceeds it the translation aborts with the error "over max translation depth 64", a check made by `xlate_resubmit_resource_check()` in the same file. Sixty-four is far more than any sane pipeline needs (this lab's deepest chain is two), so you will never hit it by design; it exists purely as a backstop against a flow table that accidentally recirculates a packet forever. Restore table 30 before continuing:

```bash
$ sudo ovs-ofctl del-flows br-ct "table=30"
$ sudo ovs-ofctl del-flows br-ct "table=40"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1"
```

---

## Experiment 8: the recirc_id pool and why the numbers stay small

Across every capture so far the `recirc_id` values have been small: 0x1 through 0x7. That is not a coincidence, and understanding why closes the loop on where these numbers come from. The allocator draws from a pool defined in `ofproto/ofproto-dpif-rid.c`, and the pool reserves a block of low numbers for fast static allocation, sized by the `RECIRC_POOL_STATIC_IDS` macro in that file. "Static" here means these low ids are a fixed, pre-reserved range the allocator hands out directly, without going through the slower general-purpose id path used once that range is exhausted; it is why the first thousand-odd recirculations on a fresh daemon get simple ascending numbers:

```c
#define RECIRC_POOL_STATIC_IDS 1024
```

Fresh continuations are handed the next free id from the low end of this range, so on a quiet switch that has just started, the first few recirculations get 0x1, 0x2, 0x3, and so on, climbing by one as each new continuation context is created. You watched that climb happen: Experiment 1's trace took 0x3, Experiment 3's real ping took 0x1 and 0x2, Experiment 5's took 0x4 and 0x5, and Experiment 7's chain took 0x6 and 0x7. Each new frozen context consumed the next number.

The proof that the pool is per-daemon and not tied to the packet is what happens across a restart. During the authoring of this lab, a daemon that had been running for a while and had already allocated many ids handled the very same first ping from A to B with high-numbered continuations in the 0x3a range, rather than the low numbers you see here. That earlier value is a recollection from the authoring session and is not a captured line in this document, so do not treat the specific 0x3a as reproducible; treat only what the captures show. And the captures do show the decisive half of the argument: this lab's runs, taken on a freshly restarted daemon, consistently begin allocation at the low end, `recirc(0x1)` and `recirc(0x2)` for the first ping, exactly as `RECIRC_POOL_STATIC_IDS` predicts for a clean pool. Put together, the source-defined low pool plus the observed low starting numbers make the point: the number attached to a packet's recirculation is a property of the running daemon's allocation history, not of the packet. This is the same lesson as Experiment 4, now seen from the allocator's side: you cannot predict a `recirc_id`, only observe it.

The header comment adds the lifecycle detail that Experiment 9 will demonstrate live. Its "User space recirculation context" subsection says that when OpenFlow tables change in a way that affects the recirculation flows, "new recirculation ID with new metadata and actions is allocated and the old one is timed out." A `recirc_id` is not permanent. It is created with a continuation and reclaimed when that continuation is no longer needed.

---

## Experiment 9: the recirc context ages out with its megaflow

A megaflow is not kept forever; you saw in Lab 11 that the datapath evicts flows that have gone idle. The continuation context behind a `recirc_id` follows the same lifecycle, because the two are bound together. Watch a full cycle: warm the flows with traffic, confirm they are present, let them sit idle past the datapath's idle timeout, and confirm they are gone.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo ovs-appctl dpctl/dump-flows | grep -c "eth_type(0x0800)"
5
$ sudo ovs-appctl dpctl/dump-flows | grep "eth_type(0x0800)" | grep -oE "used:[0-9.]+s|used:never" | sort | uniq -c
      3 used:0.012s
      2 used:never
$ sudo ovs-appctl dpctl/show -s | grep -E "lookups|flows:|masks:"
  lookups: hit:9 missed:43 lost:0
  flows: 5
  masks: hit:58 total:3 hit/pkt:1.12
```

Immediately after the ping there are five datapath flows, the same five from Experiment 5, and `dpctl/show -s` confirms `flows: 5`. Three of them carry a recent `used:` timestamp because packets traversed them; the two post-conntrack commit and forward flows read `used:never` for the reason noted earlier. The `masks: total:3` line reports how many distinct megaflow masks, that is subtables, the datapath is maintaining, the Lab 15 measurement now including the conntrack dimensions.

The `lookups:` line has three counters, and all three are worth naming because you will read them again. `hit` is the number of packets that found a matching megaflow already in the kernel cache and were forwarded entirely in the fast path. `missed` is the number of packets that found no cached flow and had to be sent up to `ovs-vswitchd` for a full pipeline evaluation, the slow path of Lab 11; every `missed` is one upcall. `lost` is the number of packets that missed but could not even be delivered to userspace, usually because the upcall queue was full, and were dropped; on a quiet lab box this stays at zero, and a nonzero `lost` is a sign of overload. These three are cumulative totals for the whole datapath since it started, counting every packet the host has sent through OVS, not just your pings, which is why `missed:43` is far larger than the handful of packets you generated.

The two "hit" numbers on this output count different things, and it is worth pausing on them so the larger one does not look like an error. The `lookups: hit:9` counts packets served from the cache: nine packets found a matching megaflow. The `masks: hit:58` counts something finer, the per-mask probes underneath those lookups. As Lab 15 explained, the kernel finds a wildcarded flow by trying the packet against each mask (each subtable) in turn until one matches, so a single packet lookup can cost several mask probes. Nine lookups spread across three masks naturally produce many more mask probes than lookups, which is why 58 is larger than 9. One number counts packets; the other counts the search steps those packets took.

Now let the flows go idle. A cached megaflow that stops seeing traffic is evicted after the datapath's maximum idle time, the same aging you measured in Lab 11, which on this system is about ten seconds. Wait comfortably longer than that without sending any bridge traffic, then look again. A convenient way to spend the time without touching the bridge is a loopback ping in the root namespace, which never reaches `br-ct`:

```bash
$ ping -c 12 -i 1 -W1 127.0.0.1 >/dev/null 2>&1
$ sudo ovs-appctl dpctl/dump-flows | grep -c "eth_type(0x0800)"
0
$ sudo ovs-appctl dpctl/show -s | grep -E "lookups|flows:|masks:"
  lookups: hit:6 missed:38 lost:0
  flows: 0
  masks: hit:43 total:0 hit/pkt:0.98
```

The flows are gone, `flows: 0`, and `masks: total:0` confirms the subtables were torn down with them.

Before reading further, notice something about the two `show -s` snapshots that would otherwise be baffling: the cumulative `lookups` counters went down, not up, from `hit:9 missed:43` to `hit:6 missed:38`. Cumulative totals cannot decrease while a datapath keeps running, so the only explanation is that the datapath was restarted between the two captures. That is exactly what happened here: this box wedges under repeated flow churn, as the baseline section warned, so these experiments were captured across a clean `ovs-ctl restart`, and a restart resets the whole datapath, including these counters, back toward zero. The lesson is practical: the absolute `hit`/`missed`/`lost` totals are only comparable within a single datapath lifetime, and across a restart you cannot subtract one snapshot from another. The number that carries the meaning of this experiment is `flows:`, which went from `5` to `0`, and that comparison is valid because both snapshots were read from the live datapath in the moment. Read `flows: 5` then `flows: 0` as the result; treat the cumulative `lookups` totals as background, not as a running tally you can difference.

This is genuine idle eviction, not the datapath wedge warned about in the baseline section, and the two are distinguishable: here the flows were demonstrably present a moment earlier and the counters are consistent, whereas a wedge never installs the flows in the first place. When the datapath evicted these five megaflows, the continuation contexts behind `recirc_id` 0x4 and 0x5 lost their last reference and were reclaimed into the pool, exactly as the header comment described. The next connection will freeze fresh contexts and be handed fresh, and probably different, `recirc_id` numbers.

---

## Experiment 10: watching the recirc_ids be born in the debug log

The datapath dump shows the flows after they exist. The debug log shows the instant each is created, and it is the most direct view of recirculation you can get: the daemon writing, one line at a time, the very megaflows you have been reading. The debug lens is already enabled and the `dpif` rate limiter already disabled from the build section. Lab 18's Experiment 11 explains the full logging model, the three modules to raise, and the shared rate limiter you must disable; this experiment assumes that setup is in place and simply reads the log. The log lines you are about to read are tagged `put[create]`: in the datapath interface, `put` is the operation that installs a flow into the kernel, and the `[create]` qualifier marks it as a brand new flow rather than a modification of one that already existed. Each `put[create]` line is therefore the birth of one megaflow, the slow-path install you first met in Lab 11.

The commands below use a small shell idiom to isolate just the lines your ping produced, and it is worth understanding rather than pasting blind. The log file is append-only and already thousands of lines long, so before sending the ping you record how many lines it holds: `before=$(sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}')` counts the lines with `wc -l` and stores that number in a shell variable named `before`. After the ping, `sudo awk -v n="$before" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log` passes that saved number into `awk` as `n` and prints only the lines whose line number `NR` is greater than `n`, that is, only the lines added since you took the mark. Piping that through `grep "put\[create\]"` keeps just the flow installs. The net effect is "show me only the install lines written after this point," a clean way to read one event out of a busy log. Flush both the connection table and the datapath cache so the next ping is guaranteed to miss and generate upcalls, record the log length, send one ping, and pull the install lines.

```bash
$ before=$(sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}')
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c1 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo awk -v n="$before" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep "put\[create\]"
2026-07-19T18:31:38.890Z|00003|dpif(handler3)|DBG|system@ovs-system: put[create] ufid:552d15e4-7e1b-4b2c-897e-cdc282e4a45d recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(zone=1),recirc(0x1)
2026-07-19T18:31:38.890Z|00002|dpif(handler2)|DBG|system@ovs-system: put[create] ufid:22b7bd6f-76a2-4adc-933f-af38e04304f1 recirc_id(0x1),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(commit,zone=1),3
2026-07-19T18:31:38.891Z|00002|dpif(handler5)|DBG|system@ovs-system: put[create] ufid:a371918e-5e2a-489f-a917-8541bcd9b04c recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:ct(zone=1),recirc(0x2)
2026-07-19T18:31:38.891Z|00005|dpif(handler2)|DBG|system@ovs-system: put[create] ufid:1a475e1f-0c08-4d98-b85a-ee1ee808e215 recirc_id(0x2),dp_hash(0/0),skb_priority(0/0),in_port(3),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:2
```

Four `put[create]` lines, and their `ufid` values are the same four you read from `dpctl/dump-flows` in Experiment 3: `552d15e4`, `22b7bd6f`, `a371918e`, and `1a475e1f`. This is the same ping producing the same four megaflows, seen once after the fact in the cache and once at the moment of creation in the log. The `recirc_id` values match too, 0x1 and 0x2, because this capture and Experiment 3's were the same run.

Read the four lines as a causal sequence. The first installs A's pre-conntrack flow, `recirc_id(0)`, `ct_state(0/0x20)`, in `in_port(2)` which is A's datapath port, with action `ct(zone=1),recirc(0x1)`. The second installs A's post-conntrack flow at `recirc_id(0x1)`, `ct_state(0x21/0x23)`, committing and outputting to datapath port 3, which is B. The third and fourth do the same for B's reply, `recirc(0x2)` then the post-conntrack flow at `recirc_id(0x2)` with `ct_state(0x2a/0x22)`, that is `+trk+rpl+est`, the reply-direction established flow decoded in Experiment 6. The `recirc_id` in each pre-conntrack line's action is exactly the `recirc_id` in the matching post-conntrack line's key: the log lets you watch the seam being stitched.

The two post-conntrack lines carry one field the pre-conntrack lines do not, `ct_tuple4(src=...,dst=...,proto=...,tp_src=...,tp_dst=...)`. That is the connection's own identity, the four-plus values conntrack looked up (the two addresses, the protocol, and the two ports); once a packet has been through `ct()` and is tracked, the megaflow matches on that tuple so it only serves packets belonging to this exact connection. It appears only after the lookup, which is why the pre-conntrack lines lack it.

Notice the lines carry different handler thread names, `handler2`, `handler3`, `handler5`. Upcalls are processed by a pool of handler threads in parallel, so the sequence numbers across threads are not a reliable order; the causal order is the one the `recirc_id` chain encodes, not the one the timestamps suggest. This is the same slow-path machinery from Lab 11, now shown installing the recirculating flows that this entire lab has dissected.

---

## Teardown

Honor the single-topology rule: dismantle this experiment before starting the next lab. Delete the bridge and the namespaces, and flush the connection table so no state leaks into the next lab.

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

Empty namespace list, a bare Open vSwitch record, no openvswitch links. The debug levels you set are runtime state and will reset on the next daemon restart; you can leave them enabled for the next lab, which reuses the same lens.

---

## What you built and why it matters

You did not build a new pipeline in this lab. You took the stateful firewall from Lab 18 and read what the kernel datapath does with it underneath, and in doing so you closed the gap between the OpenFlow view of conntrack and the megaflow view from Labs 11 through 16.

The one mechanism behind everything was recirculation. Because the datapath performs a single flow lookup per pass, a `ct()` action cannot be cached as one flow: the pipeline must be traversed once before the connection tracker runs and once after, and the two passes are cached as separate megaflows joined by a `recirc_id`. You saw the freeze, fork, and thaw named in an `ofproto/trace`, then found the two halves as real cached flows, `recirc_id(0)` for the pre-conntrack pass and a nonzero id for the post-conntrack pass.

You saw the split that gives the lab its title. Within one `recirc_id`, a single connection needs more than one post-conntrack megaflow, because its first packet is new and must be committed while its later packets are established and must not be. Two cached flows with the same `recirc_id` and different `ct_state` masks, `0x21/0x23` and `0x22/0x22`, encode that difference, and the connection tracker's answer selects between them at the recirculation point.

You learned what the `recirc_id` is and is not. It is a continuation identifier, allocated by userspace from a small pool, opaque to the datapath, reset on daemon restart, and reclaimed when its megaflow ages out. It is not chosen by you, not derived from the packet, and not stable across runs, which is why every capture in this arc warned you its exact value would differ. Contrast that with the `ct_zone`, which you do choose and which stays fixed.

Along the way the source confirmed each observation. The `frozen_state` and `frozen_metadata` structs listed exactly which fields survive a recirculation, explaining why registers and metadata cross the freeze while `ct_state` is deliberately dropped and recomputed. The recirc-id pool and its expiry explained why the numbers stay low and why they are reclaimed. And the debug log let you watch the megaflows, and the seams between them, being created one line at a time.

Two loose ends point to the last lab in the arc. Every connection so far has lived on a single bridge and a single host, and the connection table has been indexed only by a zone you set by hand. In a real cloud the two endpoints sit on different hosts joined by a tunnel, and the identity that selects the zone and the logical network travels inside that tunnel's encapsulation. Lab 21 builds that: two bridges on this one machine joined by a real Geneve tunnel, with conntrack zones on each side, so that the recirculation and zone machinery you now understand runs end to end across an encapsulated path, the way OVN runs it across a data center.
