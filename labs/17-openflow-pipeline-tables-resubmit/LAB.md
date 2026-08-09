# Lab 17: The OpenFlow pipeline, reading a dump-flows line, and how a packet moves between tables

This lab exists to make one screen legible: the output of `ovs-ofctl dump-flows`. Up to now you have added flows and seen lines that begin with `table=0`, and you have learned the word `subtable` from labs 15 and 16. This lab answers the questions that sit underneath every one of those lines. What is a table? Why does everything start at table 0? What is the difference between the classifier subtables you already met and the `table=` you see printed? And once there is more than one table, what actually carries a packet from one to the next?

The lab is foundational. Conceptually it belongs before the classifier internals arc (labs 12 through 16), because you cannot reason about a subtable until you know that a subtable lives inside one table's classifier. It arrived later only because the curriculum grew from the inside out. You can read it before or after the classifier labs. The closing experiment ties the two together explicitly.

Everything below is a live capture from the switch on this machine at OVS 2.17.9. Source citations point into the OVS source tree checked out at tag v2.17.9. Paths are given relative to the tree, and each citation names the function, structure, macro, or column it refers to, for example the `table_id` field of `struct rule` in `ofproto/ofproto-provider.h`.

---

## The one contrast to hold in your head

The whole lab hangs on a single distinction between three words. Read this once now; every experiment is a demonstration of one row of it.

- `table=` is the OpenFlow pipeline. An OpenFlow switch is not one forwarding table. It is a numbered sequence of flow tables, table 0, table 1, table 2, and so on. `table=N` names which stage of that sequence a flow entry lives in. It is defined by the OpenFlow protocol, and a controller sets it and reads it.
- `resubmit` is the action that sends a packet from the current table to another table and then comes back. It is a Nicira extension, not standard OpenFlow. Think of it as a function call: control returns to the caller, so any actions written after the resubmit still run.
- `goto_table` is the standard OpenFlow way to move a packet to a later table, and it does not come back. It is an OpenFlow 1.1 and later instruction. Think of it as a jump: nothing after it runs, and the protocol forbids you from writing anything after it.

The `subtable` from labs 15 and 16 is none of these. It is invisible to the protocol. It lives one layer below `table=`, inside the classifier that each OpenFlow table owns. The last experiment returns to this.

---

## Cisco framing before any OVS detail

On a Cisco box you are used to a single conceptual forwarding decision per function. A frame arrives, the switch consults its MAC address table and forwards, or the router consults CEF and forwards. There is essentially one table you think about for each job.

OpenFlow replaces that with a pipeline. The closest thing you already know is a policy chain: an inbound ACL, then a route-map with several sequenced clauses, then a forwarding lookup, where an early stage can hand the packet to a later stage. OpenFlow makes that chaining the fundamental structure of the switch rather than an add-on. Each stage is a numbered flow table.

Three analogies map the new words onto things you already trust:

- A pipeline of numbered tables is a multi-stage policy chain. Stage 0 runs first, and a stage can send the packet to a later stage.
- Table 0 as the mandatory entry point is the fact that every frame enters the ingress path at the first stage. You cannot inject a frame directly into stage 3 of a policy chain; it has to enter at the top.
- `resubmit` that returns versus `goto_table` that does not is exactly a subroutine call that comes back versus a `goto` that does not. This is the single most important idea in the lab.

Priority within one table is the last analogy. In a Cisco ACL the first matching line wins, and order in the list is the tie-breaker. In an OpenFlow table the highest priority matching flow wins, and priority is an explicit number rather than a position in a list. You saw the classifier honor that priority ordering internally in labs 15 and 16; here you see it at the level a controller and `dump-flows` expose.

---

## What `table=` is, in the source

Each OpenFlow bridge in OVS is one `struct ofproto`. Inside it is the array of flow tables:

```c
struct oftable *tables;
int n_tables;
```

That is the `tables` and `n_tables` fields of `struct ofproto` in `ofproto/ofproto-provider.h`. A standard OVS software bridge exposes 254 of these tables, numbered 0 through 253, which is why you can write `table=1` through `table=253` without configuring anything first.

A flow's table number is literally its index into that array. The field is declared in `struct rule` in `ofproto/ofproto-provider.h`:

```c
const uint8_t table_id;        /* Index in ofproto's 'tables' array. */
```

And here is the line that connects this lab to labs 15 and 16. Each `struct oftable` contains exactly one classifier, its `cls` field in `ofproto/ofproto-provider.h`:

```c
struct classifier cls;      /* Contains "struct rule"s. */
```

So `table=N` in your dump output means: this flow lives in `ofproto->tables[N]`, inside that one table's single classifier. The subtables you studied earlier are partitions inside that one classifier. They never span tables. That is the whole relationship, and the final experiment makes you read it off a live capture.

---

## Topology

The teaching subject is the flow tables inside the bridge. The two hosts exist only so that traces name real ports and the closing connectivity check moves real packets.

```topology
                          br-of  (OVS bridge, datapath_type=system)
                        +-------------------------------------------+
                        |                                           |
                        |   OpenFlow table 0 ... table 253          |
                        |   (each table is one classifier)          |
                        |                                           |
   namespace h1         | ofport 1            ofport 2 |        namespace h2
  +-------------+       | +--------+          +--------+ |       +-------------+
  | h1-eth0     |=======|=| h1-port|          | h2-port|=|=======| h2-eth0     |
  | 10.0.0.1/24 | veth  | +--------+          +--------+ | veth  | 10.0.0.2/24 |
  | 00:00:00:   |       |                                |       | 00:00:00:   |
  |   00:00:01  |       |         LOCAL: br-of           |       |   00:00:02  |
  +-------------+       +-------------------------------------------+       +-------------+

  h1-eth0  <=> h1-port   veth pair, h1-port attached to br-of as ofport 1
  h2-eth0  <=> h2-port   veth pair, h2-port attached to br-of as ofport 2
```

---

## Baseline evidence before building anything

Capture the starting state so any teardown failure later is obvious.

```bash
$ ip netns list
```

No output. There are no namespaces.

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
```

Only the Open vSwitch instance itself, with no bridges.

```bash
$ ip link show type openvswitch
```

No output. There are no OVS bridge interfaces.

---

## Building the topology

Build the bridge and the two hosts once. Every experiment reuses this topology and only changes the flows. The bridge and hosts are torn down at the very end.

```bash
$ sudo ovs-vsctl add-br br-of
$ sudo ip netns add h1
$ sudo ip netns add h2
$ sudo ip link add h1-eth0 type veth peer name h1-port
$ sudo ip link add h2-eth0 type veth peer name h2-port
$ sudo ip link set h1-eth0 netns h1
$ sudo ip link set h2-eth0 netns h2
$ sudo ovs-vsctl add-port br-of h1-port
$ sudo ovs-vsctl add-port br-of h2-port
$ sudo ip link set h1-port up
$ sudo ip link set h2-port up
$ sudo ip netns exec h1 ip link set h1-eth0 address 00:00:00:00:00:01
$ sudo ip netns exec h2 ip link set h2-eth0 address 00:00:00:00:00:02
$ sudo ip netns exec h1 ip addr add 10.0.0.1/24 dev h1-eth0
$ sudo ip netns exec h2 ip addr add 10.0.0.2/24 dev h2-eth0
$ sudo ip netns exec h1 ip link set h1-eth0 up
$ sudo ip netns exec h2 ip link set h2-eth0 up
$ sudo ip netns exec h1 ip link set lo up
$ sudo ip netns exec h2 ip link set lo up
```

Confirm the port numbers, because every flow and trace below names them. The `ovs-ofctl show` output lists each port with its OpenFlow port number in front of the name.

```bash
$ sudo ovs-ofctl show br-of
```

The three lines that matter:

```
 1(h1-port): addr:ea:ec:56:a2:54:33
 2(h2-port): addr:22:7f:49:e5:fa:aa
 LOCAL(br-of): addr:3a:2a:9b:ba:6e:42
```

So h1-port is OpenFlow port 1, h2-port is OpenFlow port 2, and the bridge's own internal port is named LOCAL. Hold on to a second fact you will see in the traces: the OpenFlow port number is not the same as the kernel datapath port number. The traces below end with a line like `Datapath actions: 3`, where 3 is the datapath port that backs OpenFlow port 2. OpenFlow numbering and datapath numbering are two separate namespaces for the same physical attachment. The flows you write always use the OpenFlow numbers.

---

## Experiment 1: the anatomy of a dump-flows line

Concept first. A `dump-flows` line is a printed `struct rule`. Every field on it is OpenFlow protocol data. The goal of this experiment is to name every field once, so the rest of the lab can refer to them.

Reset the flow tables, install one flow that says "switch normally," send a few packets so the counters move, and dump.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "priority=0,actions=NORMAL"
$ sudo ip netns exec h1 ping -c3 -W2 10.0.0.2 >/dev/null
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=2.049s, table=0, n_packets=4, n_bytes=392, idle_age=1, priority=0 actions=NORMAL
```

Read the line field by field.

- `NXST_FLOW reply (xid=0x4)` is the reply header. `ovs-ofctl` asked the switch for its flows using a Nicira statistics request, and this is the reply. It is not a flow; it is the envelope.
- `cookie=0x0` is an opaque 64-bit value a controller can attach to a flow to tag it. You did not set one, so it is zero.
- `duration=2.049s` is how long this flow has existed, in seconds.
- `table=0` is the pipeline stage this flow lives in. This is the subject of the whole lab. You did not write a `table=` clause, so it defaulted to 0.
- `n_packets=4` and `n_bytes=392` are the counters: how many packets and bytes have matched this flow. Three ICMP echo requests, one reply that had been learned already, and the surrounding traffic add up here.
- `idle_age=1` is the number of seconds since this flow last matched a packet.
- `priority=0` is the match priority. When several flows in the same table could match a packet, the highest priority wins. You will use this in experiment 8.
- `actions=NORMAL` is what to do with a matching packet. `NORMAL` means run the packet through the switch's ordinary L2 and L3 logic, the same MAC learning and forwarding a plain switch would do.

Everything before `actions=` except the counters and timers is the match. Here the match is empty except for the priority, so this flow matches every packet.

---

## Experiment 2: the default table is table 0

Concept. When you omit `table=` from an `add-flow`, OVS puts the flow in table 0. Prove it by adding one flow with no table clause and one with an explicit `table=0`, then showing both land in the same place. Give them different cookies so you can tell them apart.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "cookie=0x1,priority=10,ip,nw_dst=10.0.0.2,actions=output:2"
$ sudo ovs-ofctl add-flow br-of "cookie=0x2,table=0,priority=10,ip,nw_dst=10.0.0.1,actions=output:1"
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x1, duration=0.015s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip,nw_dst=10.0.0.2 actions=output:2
 cookie=0x2, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip,nw_dst=10.0.0.1 actions=output:1
```

Both lines say `table=0`. The flow with cookie 0x1, which had no table clause, and the flow with cookie 0x2, which said `table=0` explicitly, are in the same table. Every flow you have added in earlier labs, whenever you did not name a table, went into table 0. That is why you always saw `table=0`. It was not a decoration on the line; it was telling you which stage you were writing into, and the default stage is the entry stage.

The two actions also introduce `output:N`, which sends the packet out the port whose OpenFlow number is N. Cookie 0x1 forwards IP destined to 10.0.0.2 out ofport 2 (toward h2), and cookie 0x2 forwards IP destined to 10.0.0.1 out ofport 1 (toward h1).

---

## Experiment 3: a flow in table 1 is never consulted on its own

Concept. The OpenFlow specification says packet processing always begins in table 0. A packet cannot enter at table 5. Nothing consults table 1 unless a flow in an earlier table explicitly sends the packet there. To make the point unmissable, put a very high priority flow in table 1 and a modest one in table 0, then watch the packet ignore the high-priority flow entirely because it never reaches table 1.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,nw_dst=10.0.0.2,actions=output:2"
$ sudo ovs-ofctl add-flow br-of "table=1,priority=100,ip,actions=output:1"
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.012s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip,nw_dst=10.0.0.2 actions=output:2
 cookie=0x0, duration=0.005s, table=1, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=output:1
```

Now trace a packet. `ofproto/trace` is the instrument for the rest of the lab. You hand it a description of a packet, and it prints, table by table, which flow matched and what actions ran. It does not send a real packet; it walks the pipeline in the switch and shows you the walk.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip,nw_dst=10.0.0.2, priority 10
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_dst=10.0.0.2,nw_frag=no
Datapath actions: 3
```

Read the trace. The first `Flow:` line is the packet as the switch parsed it. The block under `bridge("br-of")` is the pipeline walk. It shows exactly one step: `0. ip,nw_dst=10.0.0.2, priority 10`, meaning in table 0 the flow with that match and priority 10 matched, and its action `output:2` ran. There is no table 1 step. The priority-100 flow in table 1 was never looked at, because nothing sent the packet to table 1. A priority of 100 in table 1 loses to a priority of 10 in table 0, not on priority, but because table 1 is a stage the packet never entered.

`Datapath actions: 3` confirms the packet would leave on datapath port 3, the kernel port behind ofport 2.

---

## Experiment 4: resubmit reaches table 1

Concept. To make a packet visit table 1, an action in table 0 has to send it there. The Nicira `resubmit` action does that. Its documentation is the doc comment above `struct nx_action_resubmit` in `lib/ofp-actions.c`:

```c
/* Action structures for NXAST_RESUBMIT, NXAST_RESUBMIT_TABLE, and
 * NXAST_RESUBMIT_TABLE_CT.
 *
 * These actions search one of the switch's flow tables:
```

The form `resubmit(,1)` means "resubmit into table 1, keeping the current in_port." Build a two-stage program: table 0 resubmits, table 1 forwards.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,actions=resubmit(,1)"
$ sudo ovs-ofctl add-flow br-of "table=1,priority=10,ip,nw_dst=10.0.0.2,actions=output:2"
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.011s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=resubmit(,1)
 cookie=0x0, duration=0.005s, table=1, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip,nw_dst=10.0.0.2 actions=output:2
```

Trace it.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip, priority 10
    resubmit(,1)
 1. ip,nw_dst=10.0.0.2, priority 10
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_dst=10.0.0.2,nw_frag=no
Datapath actions: 3
```

Now there are two steps. Step 0 matched `ip` and ran `resubmit(,1)`. Step 1 shows the packet arriving in table 1, matching `ip,nw_dst=10.0.0.2`, and running `output:2`. This is your first multi-table program. The packet was classified in one stage and forwarded in another, and the thing that moved it between stages was the resubmit action.

---

## Experiment 5: resubmit returns

Concept. This is the defining property of resubmit and the reason to call it a function call rather than a jump. The doc comment above `struct nx_action_resubmit` in `lib/ofp-actions.c` states it:

```c
 * actions following the resubmit in the original set of actions, if any, are
```

and just before it, in the same comment:

```c
 * Following the lookup, the original in_port is restored.
```

So after a resubmit finishes, control returns to the caller and any actions written after the resubmit still run. Prove it by putting a second action after the resubmit and watching it execute.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,actions=resubmit(,1),output:1"
$ sudo ovs-ofctl add-flow br-of "table=1,priority=10,ip,nw_dst=10.0.0.2,actions=output:2"
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.012s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=resubmit(,1),output:1
 cookie=0x0, duration=0.006s, table=1, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip,nw_dst=10.0.0.2 actions=output:2
```

Trace it and watch the indentation carefully.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip, priority 10
    resubmit(,1)
     1. ip,nw_dst=10.0.0.2, priority 10
            output:2
    output:1
     >> skipping output to input port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_dst=10.0.0.2,nw_frag=no
Datapath actions: 3
```

The indentation is the whole lesson. Step 0 runs `resubmit(,1)`. The table 1 step is printed further to the right, nested underneath the resubmit, because it happens inside the resubmit call. When that nested block finishes, the trace returns to the table 0 indentation level and prints `output:1`. That `output:1` is the second action in table 0, and it ran after the resubmit returned. If resubmit were a one-way jump, `output:1` would never appear. It appears because resubmit came back.

There is a bonus lesson on the last nested line: `>> skipping output to input port`. The action was `output:1`, but the packet entered on ofport 1, and a switch does not send a frame back out the port it arrived on. So OVS notes the action and skips it. This is also why `Datapath actions: 3` lists only the output to h2 and not to h1.

---

## Experiment 6: goto_table is one-way

Concept. `goto_table` also moves a packet to a later table, but it is standard OpenFlow, not a Nicira extension, and it does not return. It is an OpenFlow 1.1 and later instruction, and the protocol requires it to be the last thing in a flow's instruction set. There is nothing after a `goto_table`, by design. The OVS source spells out the instruction-versus-action distinction in a comment inside `freeze_unroll_actions()` in `ofproto/ofproto-dpif-xlate.c`:

```c
        /* From an OpenFlow point of view, goto_table and write_metadata are
         * instructions, not actions.
```

First, watch OVS refuse to accept an action written after a `goto_table`. `goto_table` needs an OpenFlow 1.1 or later protocol, so the command specifies `-O OpenFlow13`.

```bash
$ sudo ovs-ofctl -O OpenFlow13 add-flow br-of "table=0,priority=10,ip,actions=goto_table:1,output:1"
ovs-ofctl: invalid instruction ordering: apply_actions must appear before goto_table, for OpenFlow 1.1+ compatibility
```

The switch rejected it before it was ever installed. The error names the rule precisely: apply-actions must come before `goto_table`. You cannot place an action after it, so there is no way for control to return to something following it. Contrast this directly with experiment 5, where `resubmit(,1),output:1` was accepted without complaint and the `output:1` ran.

Now install a correct `goto_table` program, with the `goto_table` as the last thing in table 0.

```bash
$ sudo ovs-ofctl -O OpenFlow13 add-flow br-of "table=0,priority=10,ip,actions=goto_table:1"
$ sudo ovs-ofctl -O OpenFlow13 add-flow br-of "table=1,priority=10,ip,nw_dst=10.0.0.2,actions=output:2"
$ sudo ovs-ofctl -O OpenFlow13 dump-flows br-of
OFPST_FLOW reply (OF1.3) (xid=0x2):
 cookie=0x0, duration=0.020s, table=0, n_packets=0, n_bytes=0, priority=10,ip actions=goto_table:1
 cookie=0x0, duration=0.007s, table=1, n_packets=0, n_bytes=0, priority=10,ip,nw_dst=10.0.0.2 actions=output:2
```

Notice a small thing in this dump: it says `OFPST_FLOW reply (OF1.3)` instead of `NXST_FLOW reply`, because you asked with the OpenFlow 1.3 protocol, and there is no `idle_age` field on these lines. The idle age is a Nicira extension field, so it appears only in the `NXST_FLOW` output. The fields you see depend on the protocol version you ask with.

Trace it.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip, priority 10
    goto_table:1
 1. ip,nw_dst=10.0.0.2, priority 10
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_dst=10.0.0.2,nw_frag=no
Datapath actions: 3
```

Compare this trace with the resubmit trace in experiment 5. Here the table 1 step is printed at the same indentation as the table 0 step, not nested underneath it. There is nothing to nest under, because `goto_table` does not open a call that later returns; it simply hands the packet forward and the table 0 flow is finished. That flat layout versus the nested layout in experiment 5 is the visible difference between a jump and a call.

In the OVS translation code the two live side by side, in the `OFPACT_RESUBMIT` and `OFPACT_GOTO_TABLE` case branches of `do_xlate_actions()` in `ofproto/ofproto-dpif-xlate.c`:

```c
        case OFPACT_RESUBMIT:
            xlate_ofpact_resubmit(ctx, ofpact_get_RESUBMIT(a), last);
            continue;
        case OFPACT_GOTO_TABLE:
            xlate_table_action(ctx, ctx->xin->flow.in_port.ofp_port,
                               ofpact_get_GOTO_TABLE(a)->table_id,
                               true, true, false, last, do_xlate_actions);
            continue;
```

Both call the same underlying table-walking machinery. The reason a program can put actions after a resubmit but not after a goto_table is enforced one layer up, in the protocol validation that produced the error you saw at the top of this experiment, not in this translation step.

---

## Experiment 7: resubmit with an explicit in_port

Concept. The general form is `resubmit(port,table)`. The first argument makes the table lookup run as if the packet had arrived on that port, and afterward the original in_port is restored. This is useful when a later table's flows match on `in_port` and you want to steer the packet through them as though it came from somewhere else. The in_port substitution happens in `xlate_ofpact_resubmit()` in `ofproto/ofproto-dpif-xlate.c`:

```c
    in_port = resubmit->in_port;
    if (in_port == OFPP_IN_PORT) {
        in_port = ctx->xin->flow.in_port.ofp_port;
    }
```

Build a program where table 0 resubmits with in_port set to 2, into a table 1 flow that only matches `in_port=2`, and then tries an `output:1` afterward.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,actions=resubmit(2,1),output:1"
$ sudo ovs-ofctl add-flow br-of "table=1,priority=10,in_port=2,ip,actions=output:2"
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.012s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=resubmit(2,1),output:1
 cookie=0x0, duration=0.005s, table=1, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip,in_port=2 actions=output:2
```

The real packet enters on ofport 1. Trace it.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip, priority 10
    resubmit(2,1)
     1. ip,in_port=2, priority 10
            output:2
    output:1
     >> skipping output to input port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
```

Two things prove the substitution and the restoration. Inside the resubmit, the table 1 flow that matched is `ip,in_port=2`, even though the real packet arrived on ofport 1. The lookup ran as if the packet came from ofport 2. Then, after the resubmit returned, `output:1` was skipped with `>> skipping output to input port`. That skip only makes sense if the in_port at that moment was 1 again. The substitution to port 2 was in effect only during the nested lookup, and the original in_port 1 was restored on return, exactly as the doc comment above `struct nx_action_resubmit` in `lib/ofp-actions.c` says.

---

## Experiment 8: priority within one table

Concept. Priority decides which flow wins when more than one flow in the same table could match a packet. This is the OpenFlow-visible version of the priority ordering the classifier maintains internally, which you studied in labs 15 and 16. Here you see it as a controller would. Put two overlapping flows in table 0, a specific high-priority forward and a catch-all low-priority drop.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "table=0,priority=100,ip,nw_dst=10.0.0.2,actions=output:2"
$ sudo ovs-ofctl add-flow br-of "table=0,priority=1,ip,actions=drop"
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.013s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,nw_dst=10.0.0.2 actions=output:2
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=1,ip actions=drop
```

Trace a packet that both flows could match, one destined for 10.0.0.2.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip,nw_dst=10.0.0.2, priority 100
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_dst=10.0.0.2,nw_frag=no
Datapath actions: 3
```

The priority-100 flow won. The priority-1 drop matched too, in the sense that its match fields are satisfied, but only the highest-priority match in a table is applied. Now trace a packet that the specific flow does not match, one destined for 10.0.0.99, so it falls through to the catch-all.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.99,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.99,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip, priority 1
    drop
```

The last few lines of that trace:

```
Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_dst=10.0.0.64/26,nw_frag=no
Datapath actions: drop
```

This packet fell to the priority-1 catch-all and was dropped. Priority in one table behaves like a fallback ladder: the most specific, highest-priority flow that matches wins, and lower-priority flows catch what the higher ones miss. As a small callback to lab 15, look at the Megaflow line: the destination generalized to `nw_dst=10.0.0.64/26` rather than the exact `10.0.0.99`. That is the IPv4 prefix trie from lab 15 choosing how much of the address the kernel megaflow needs to examine.

---

## Experiment 9: a real two-stage pipeline

Concept. This is the payoff, a program that cannot be written as a single table. Table 0 classifies the packet by looking at its source and writing a mark into a register. Table 1 forwards based only on that mark. A register is a scratch field that travels with the packet through the pipeline; register 0 is `NXM_NX_REG0`. Stage 0 sets it, stage 1 reads it.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,nw_src=10.0.0.1,actions=load:0x1->NXM_NX_REG0[],resubmit(,1)"
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,nw_src=10.0.0.2,actions=load:0x2->NXM_NX_REG0[],resubmit(,1)"
$ sudo ovs-ofctl add-flow br-of "table=1,priority=10,reg0=0x1,actions=output:2"
$ sudo ovs-ofctl add-flow br-of "table=1,priority=10,reg0=0x2,actions=output:1"
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.032s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip,nw_src=10.0.0.1 actions=load:0x1->NXM_NX_REG0[],resubmit(,1)
 cookie=0x0, duration=0.024s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip,nw_src=10.0.0.2 actions=load:0x2->NXM_NX_REG0[],resubmit(,1)
 cookie=0x0, duration=0.016s, table=1, n_packets=0, n_bytes=0, idle_age=0, priority=10,reg0=0x1 actions=output:2
 cookie=0x0, duration=0.008s, table=1, n_packets=0, n_bytes=0, idle_age=0, priority=10,reg0=0x2 actions=output:1
```

The `load:0x1->NXM_NX_REG0[]` action writes the value 1 into register 0. Trace a packet from h1, whose source is 10.0.0.1, so stage 0 should set register 0 to 1 and stage 1 should forward on that.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip,nw_src=10.0.0.1, priority 10
    load:0x1->NXM_NX_REG0[]
    resubmit(,1)
 1. reg0=0x1, priority 10
    output:2

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.0.1,nw_frag=no
Datapath actions: 3
```

Read the walk. Stage 0 matched on source 10.0.0.1, loaded 1 into register 0, and resubmitted. Stage 1 matched `reg0=0x1` and forwarded out ofport 2. This is the point of a pipeline: table 0 knew about the source but not the forwarding decision, table 1 knew about the forwarding decision but not the source, and the register carried the one fact from the first stage to the second. Notice the `Final flow:` line now includes `reg0=0x1`, because the mark set in stage 0 is still present at the end.

This program matches only `ip`, not ARP, so it does not resolve addresses by itself. The next experiment shows what happens when a packet reaches a stage with no matching flow, and the capstone completes the program so it forwards real traffic.

---

## Experiment 10: table-miss, and what an empty table does

Concept. Each table has its own behavior for a packet that matches no flow in it. This is called the table-miss. On this bridge, with flows installed but no controller connected, a miss results in the packet being dropped. Show it two ways: a resubmit into an empty table, and a real ARP frame that no flow matches.

First, resubmit into table 2, which has no flows at all.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,actions=resubmit(,2)"
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=resubmit(,2)
```

Only the table 0 flow exists. Table 2 is empty. Trace an IP packet.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip, priority 10
    resubmit(,2)
 2. No match.
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: drop
```

Step 2 says `No match.` and the action is `drop`. Table 2 had nothing to match, so its table-miss dropped the packet. This is also why a flow you put in a high-numbered table does nothing unless an earlier table sends packets into it, and why a stage with no catch-all silently discards anything that does not match a specific flow.

The same behavior explains something you can watch on real traffic. Reload the two-stage IP-only program from experiment 9, then clear the ARP caches on both hosts and try to ping. The ping will fail, because ARP is not IP and no flow matches it.

```bash
$ sudo ip netns exec h1 ip neigh flush all
$ sudo ip netns exec h2 ip neigh flush all
$ sudo ip netns exec h1 ping -c2 -W2 10.0.0.2
--- 10.0.0.2 ping statistics ---
2 packets transmitted, 0 received, 100% packet loss, time 1017ms
```

Trace the ARP request to see why.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806"
Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

bridge("br-of")
---------------
 0. No match.
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,arp,in_port=1
Datapath actions: drop
```

The ARP request hit the table-miss in table 0 and was dropped. h1 could never learn h2's MAC address, so it never sent the ICMP at all. A pipeline that forwards IP must also handle ARP, which the capstone does.

---

## Experiment 11: resubmit loop protection

Concept. Because resubmit returns and can be nested, a careless set of flows could resubmit forever. OVS caps this. The nesting depth is limited by the `MAX_DEPTH` macro, and the total number of resubmits in one translation is limited by the `MAX_RESUBMITS` macro, both defined in `ofproto/ofproto-dpif-xlate.c`:

```c
#define MAX_DEPTH 64
...
#define MAX_RESUBMITS (MAX_DEPTH * MAX_DEPTH)
```

So the nesting cap is 64 and the total cap is 64 times 64, which is 4096, the figure the historical note in the doc comment above `struct nx_action_resubmit` in `lib/ofp-actions.c` also records. The check that enforces the depth cap is in `xlate_resubmit_resource_check()` in `ofproto/ofproto-dpif-xlate.c`:

```c
    if (ctx->depth >= MAX_DEPTH) {
        xlate_report_error(ctx, "over max translation depth %d", MAX_DEPTH);
```

Build a flow that resubmits into its own table, which re-matches itself and would loop forever.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,actions=resubmit(,0)"
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=resubmit(,0)
```

Trace it. The full output is shown, all 64 recursion levels, because the count is the point: this is what hitting the depth cap looks like.

```bash
$ sudo ovs-appctl ofproto/trace br-of "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-of")
---------------
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
 0. ip, priority 10
    resubmit(,0)
     >>>> over max translation depth 64 <<<<

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: drop
Translation failed (Recursion too deep), packet is dropped.
```

Count the `0.` steps and you get 64, then the line `>>>> over max translation depth 64 <<<<`. The translation stopped at exactly `MAX_DEPTH`. The final lines make the outcome explicit: `Translation failed (Recursion too deep), packet is dropped.` The switch did not hang and did not loop forever. It refused the whole translation and dropped the packet. This is the safety net under the resubmit-as-function-call model: a call that never returns is bounded and then abandoned. The string `Recursion too deep` is returned for the `XLATE_RECURSION_TOO_DEEP` case in `xlate_strerror()` in `ofproto/ofproto-dpif-xlate.c`.

---

## Experiment 12: the capstone, reading a multi-table dump-flows field by field

Concept. Build a complete, working two-stage program, one that also handles ARP so it forwards real traffic, prove it forwards with a live ping, and then read the whole `dump-flows` output field by field, separating what is OpenFlow protocol from what is classifier internal. This closes the loop on the question that started this whole thread: what does `table=` mean, and how does it relate to a subtable.

The program: table 0 handles ARP with `NORMAL`, and classifies IP by source into register 0. Table 1 forwards by register 0.

```bash
$ sudo ovs-ofctl del-flows br-of
$ sudo ovs-ofctl add-flow br-of "table=0,priority=20,arp,actions=NORMAL"
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,nw_src=10.0.0.1,actions=load:0x1->NXM_NX_REG0[],resubmit(,1)"
$ sudo ovs-ofctl add-flow br-of "table=0,priority=10,ip,nw_src=10.0.0.2,actions=load:0x2->NXM_NX_REG0[],resubmit(,1)"
$ sudo ovs-ofctl add-flow br-of "table=1,priority=10,reg0=0x1,actions=output:2"
$ sudo ovs-ofctl add-flow br-of "table=1,priority=10,reg0=0x2,actions=output:1"
```

Clear the ARP caches so nothing is resolved in advance, then ping.

```bash
$ sudo ip netns exec h1 ip neigh flush all
$ sudo ip netns exec h2 ip neigh flush all
$ sudo ip netns exec h1 ping -c3 -W2 10.0.0.2
3 packets transmitted, 3 received, 0% packet loss, time 2036ms
rtt min/avg/max/mdev = 0.043/0.188/0.462/0.193 ms
```

Real traffic passed through the two-stage pipeline. Now wait a few seconds so the kernel datapath flushes its packet counters up to the OpenFlow layer, then dump all tables.

```bash
$ sudo ovs-ofctl dump-flows br-of
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=5.091s, table=0, n_packets=2, n_bytes=84, idle_age=5, priority=20,arp actions=NORMAL
 cookie=0x0, duration=5.083s, table=0, n_packets=3, n_bytes=294, idle_age=3, priority=10,ip,nw_src=10.0.0.1 actions=load:0x1->NXM_NX_REG0[],resubmit(,1)
 cookie=0x0, duration=5.076s, table=0, n_packets=3, n_bytes=294, idle_age=3, priority=10,ip,nw_src=10.0.0.2 actions=load:0x2->NXM_NX_REG0[],resubmit(,1)
 cookie=0x0, duration=5.070s, table=1, n_packets=3, n_bytes=294, idle_age=3, priority=10,reg0=0x1 actions=output:2
 cookie=0x0, duration=5.063s, table=1, n_packets=3, n_bytes=294, idle_age=3, priority=10,reg0=0x2 actions=output:1
```

Read the whole thing as a program, not five separate lines.

- The `arp` flow in table 0 caught 2 packets: h1's ARP request and h2's ARP reply, each 42 bytes, 84 bytes total. `NORMAL` flooded and learned so the two hosts could resolve each other.
- The `nw_src=10.0.0.1` flow in table 0 caught 3 packets: the three ICMP echo requests h1 sent. Each set register 0 to 1 and resubmitted to table 1.
- The `nw_src=10.0.0.2` flow in table 0 caught 3 packets: the three ICMP echo replies h2 sent. Each set register 0 to 2 and resubmitted.
- The `reg0=0x1` flow in table 1 caught 3 packets and forwarded them out ofport 2 to h2. These are the requests after classification.
- The `reg0=0x2` flow in table 1 caught 3 packets and forwarded them out ofport 1 to h1. These are the replies after classification.

Three requests plus three replies, every one accounted for, split across two tables that together do a job neither could do alone.

Now the field-by-field reading, which is the answer to the original question. Take one line:

```
 cookie=0x0, duration=5.083s, table=0, n_packets=3, n_bytes=294, idle_age=3, priority=10,ip,nw_src=10.0.0.1 actions=load:0x1->NXM_NX_REG0[],resubmit(,1)
```

Every field on that line is OpenFlow protocol data:

- `cookie`, `duration`, `n_packets`, `n_bytes`, `idle_age` are metadata and counters the switch keeps per flow.
- `table=0` names the OpenFlow pipeline stage. It is `ofproto->tables[0]`, defined by the OpenFlow specification, set and read by any controller. This is the word this lab was about.
- `priority=10` is the match priority within that table.
- `ip,nw_src=10.0.0.1` is the match.
- `actions=load:...,resubmit(,1)` is what runs on a match.

Nothing on that line, or on any `dump-flows` line, mentions a subtable. Here is the reason, stated as the containment you can now verify against the source. Each OpenFlow table holds exactly one classifier, the `cls` field of `struct oftable` in `ofproto/ofproto-provider.h`, and the classifier partitions its rules into subtables by mask, which is the machinery you studied in labs 15 and 16.

```
ofproto (one per bridge)
   |
   +-- tables[]                 the OpenFlow flow tables; "table=N" names one of these
         |
         +-- table 0 = struct oftable
               |
               +-- struct classifier cls    exactly one classifier per OpenFlow table
                     |
                     +-- cls_subtable(s)     one per distinct mask; the OVS TSS invention
                           |
                           +-- cls_rule(s)   the individual flows you dump
```

So `table=` and `subtable` are two different floors of the same building. `table=` is the protocol floor, the numbered pipeline a controller programs, and it is what `dump-flows` prints. A subtable is the engine floor, a hash bucket of same-mask rules that lives inside one table's classifier, invisible to any controller, created and destroyed automatically as masks come and go. A subtable never spans tables. When you added five flows across table 0 and table 1 in this experiment, you created two independent classifiers, each with its own separate set of subtables. If you want to see those subtables, that is the subject of labs 15 and 16 and the `ovs-appctl ofproto/dump-subtables` command, one layer below everything printed here.

That is the clean rule to carry away: everything `dump-flows` prints is OpenFlow, and `table=` is its pipeline-stage field; subtables are what the classifier builds underneath a single table, and you never see them in `dump-flows`.

---

## Teardown and final baseline

Remove everything and confirm the machine is back to its starting state.

```bash
$ sudo ovs-vsctl --if-exists del-br br-of
$ sudo ip netns del h1
$ sudo ip netns del h2
$ sudo ip link del h1-port 2>/dev/null || true
$ sudo ip link del h2-port 2>/dev/null || true
```

Confirm nothing is left behind.

```bash
$ ip netns list
```

No output.

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
```

Only the Open vSwitch instance, no bridges.

```bash
$ ip link show type openvswitch
```

No output. The topology is fully torn down.

---

## What to carry forward

- An OpenFlow switch is a numbered pipeline of flow tables, not a single table. `table=N` in `dump-flows` names the stage a flow lives in. This is OpenFlow protocol, backed by the `tables` and `n_tables` fields of `struct ofproto` and the `table_id` field of `struct rule`, all in `ofproto/ofproto-provider.h`.
- Every packet enters at table 0. A flow in a higher table does nothing unless an earlier table sends packets to it.
- `resubmit` sends a packet to another table and returns, so actions after it still run. It is a Nicira extension. It is a function call.
- `goto_table` sends a packet to a later table and does not return, and the protocol forbids anything after it. It is standard OpenFlow. It is a jump.
- A table that a packet reaches with no matching flow drops the packet by default on this configuration. Each table has its own table-miss.
- Resubmit is bounded: the nesting cap is the `MAX_DEPTH` macro at 64 and the total cap is the `MAX_RESUBMITS` macro at 4096, both in `ofproto/ofproto-dpif-xlate.c`. A loop is refused and the packet is dropped.
- Each OpenFlow table owns exactly one classifier, the `cls` field of `struct oftable` in `ofproto/ofproto-provider.h`, and the subtables of labs 15 and 16 live inside that one classifier. `table=` is protocol; a subtable is engine. They are different layers that happen to share the word table.
