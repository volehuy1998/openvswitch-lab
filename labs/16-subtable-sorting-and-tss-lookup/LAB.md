# Lab 16: How flows are organized in a subtable, and how subtables are sorted, from the TSS algorithm's point of view

This lab is about two questions and nothing else:

1. How are flows organized inside a subtable?
2. How are the subtables themselves sorted?

Both are answered from the point of view of Tuple Space Search, the algorithm that walks the subtables to find the rule that matches a packet. Everything below is a live capture from the running switch, so you can watch the organization form as you add flows and watch the walk pick a winner.

The command that prints the live structure is `ovs-appctl ofproto/dump-subtables BRIDGE`. The running `ovs-vswitchd` on this machine has been built to provide it. It prints the subtables in the order TSS walks them, which is a real ordering the classifier maintains and the walk depends on. It does not reorder the hash entries inside a subtable: those are printed in the classifier's own storage order, which is hash-bucket order and carries no priority meaning. That distinction is deliberate and it is the heart of this lab, because the walk does not read a subtable's entries as an ordered list at all. Read the format carefully the first time it appears, and in particular do not read the top-to-bottom order of the `hash entry:` lines as a priority order. It is not one.

---

## The TSS walk in one paragraph, so the captures mean something

When a packet arrives, Tuple Space Search does not pick one subtable. It walks the subtables one at a time, from the top of the sorted list downward. In each subtable it does a single hash lookup on the fields that subtable examines. A hash lookup either lands on one entry or finds nothing; it never scans the subtable's entries one by one. The walk keeps the highest priority match it has seen so far, and it can stop early as soon as the next subtable's representative priority is too low to beat that match. So the two questions of this lab are exactly the two structural facts that make this walk correct: the subtables must be sorted so the walk can stop early, and the flows inside a subtable must be organized so that one hash lookup finds the right one.

---

## Topology

The match logic lives entirely in the bridge's classifier. The two hosts exist only so that traces have real ports to name and the closing connectivity check is meaningful.

```topology
                          br-tss  (OVS bridge, datapath_type=system)
                        +-------------------------------------------+
                        |                                           |
                        |   OpenFlow table 0  (the classifier       |
                        |   this lab inspects)                      |
                        |                                           |
   namespace h1         | ofport 1            ofport 2 |        namespace h2
  +-------------+       | +--------+          +--------+ |       +-------------+
  | h1-eth0     |=======|=| h1-port|          | h2-port|=|=======| h2-eth0     |
  | 10.0.0.1/24 | veth  | +--------+          +--------+ | veth  | 10.0.0.2/24 |
  | 00:00:00:   |       |                                |       | 00:00:00:   |
  |   00:00:01  |       |        LOCAL: br-tss           |       |   00:00:02  |
  +-------------+       +-------------------------------------------+       +-------------+

  h1-eth0  <-> h1-port   veth pair, h1-port attached to br-tss as ofport 1
  h2-eth0  <-> h2-port   veth pair, h2-port attached to br-tss as ofport 2
```

---

## Baseline evidence before building anything

Capture the starting state so any teardown failure is obvious later.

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

```bash
$ sudo ovs-vsctl add-br br-tss
$ sudo ip netns add h1
$ sudo ip netns add h2
$ sudo ip link add h1-eth0 type veth peer name h1-port
$ sudo ip link add h2-eth0 type veth peer name h2-port
$ sudo ip link set h1-eth0 netns h1
$ sudo ip link set h2-eth0 netns h2
$ sudo ovs-vsctl add-port br-tss h1-port
$ sudo ovs-vsctl add-port br-tss h2-port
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

No output on success. Confirm the OpenFlow port numbers, because the traces name ports by number.

```bash
$ sudo ovs-ofctl show br-tss
```

The relevant lines of that output are:

```
 1(h1-port): addr:ea:ec:56:a2:54:33
 2(h2-port): addr:22:7f:49:e5:fa:aa
 LOCAL(br-tss): addr:12:63:bd:ac:f5:48
```

So `h1-port` is OpenFlow port 1 and `h2-port` is OpenFlow port 2.

---

## How to read the subtable dump, and the two tables it shows

The dump prints two OpenFlow tables, `table 0` and `table 254`. You install your rules into `table 0`, and that is the table this lab is about. `table 254` is an internal table `ovs-vswitchd` keeps for its own recirculation and register bookkeeping; you did not create it. Every capture below shows the full dump exactly as the switch printed it, including `table 254`, because this lab does not abbreviate output. Read only the `==== table 0 ====` section when reasoning about your rules.

Three things about the format, each explained again as it first appears in a capture:

- Subtables are listed top to bottom in the order TSS walks them, highest representative priority first. This is a true ordering: the classifier keeps the subtables sorted this way, and the walk relies on it. The dump prints them in the order it finds them, unchanged.
- Inside a subtable, the lines labeled `hash entry:` are the entries of that subtable's hash table. They are listed in the classifier's native hash-table order, which is hash-bucket order. That order is not priority order, and it is not anything the dump rearranges. It is shown raw on purpose, because it is what the structure actually holds. Do not read meaning into which `hash entry:` line comes first within one subtable: a packet does not walk these entries top to bottom. It computes a hash from its own field values and lands directly on the single entry for those values, never looking at the others. The print order is therefore irrelevant to the lookup, and the lab labels it as such so you are not misled into thinking the first line is somehow preferred.
- The per-subtable count is labeled `hash_entries=`. It counts hash-table entries, not rules. When several rules are identical in every matched field and differ only in priority, they share one hash entry, and the lower-priority ones are printed indented under their head as `chained (same match, lower priority):` lines. This chain, unlike the order of the hash entries themselves, is a real priority order: the classifier maintains it highest first, and it is the one place in the whole structure where rules are kept in priority sequence.

---

## Part 1: How flows are organized inside a subtable

### Step 1: an empty table

Start clean so the organization forms in front of you.

```bash
$ sudo ovs-ofctl del-flows br-tss
$ sudo ovs-ofctl dump-flows br-tss
NXST_FLOW reply (xid=0x4):
```

The reply is empty; `table 0` has no rules. Look at the structure.

```bash
$ sudo ovs-appctl ofproto/dump-subtables br-tss
==== table 254 ====
classifier: 4 rules in 2 subtables
subtable 0: max_priority=2 hash_entries=1
  mask: recirc_id=0
    hash entry: priority=2,recirc_id=0
subtable 1: max_priority=0 hash_entries=3
  mask: reg0=0
    hash entry: priority=0,reg0=0x2
    hash entry: priority=0,reg0=0x3
    hash entry: priority=0,reg0=0x1
```

There is no `table 0` section at all, because a table with no rules has no subtables. Only the internal `table 254` shows. This is the proof that a subtable is created on demand, not in advance: no rule, no subtable.

### Step 2: three rules, one mask, one value, three priorities

Add three rules that examine the same field, `nw_src`, with the same value, `10.0.0.1`, differing only in priority.

```bash
$ sudo ovs-ofctl add-flow br-tss "priority=100,ip,nw_src=10.0.0.1,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=200,ip,nw_src=10.0.0.1,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=50,ip,nw_src=10.0.0.1,actions=output:2"
```

No output on success. As far as OpenFlow is concerned there are three rules:

```bash
$ sudo ovs-ofctl dump-flows br-tss
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.019s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,nw_src=10.0.0.1 actions=output:2
 cookie=0x0, duration=0.013s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,nw_src=10.0.0.1 actions=output:2
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=50,ip,nw_src=10.0.0.1 actions=output:2
```

Now the structure.

```bash
$ sudo ovs-appctl ofproto/dump-subtables br-tss
==== table 0 ====
classifier: 3 rules in 1 subtables
subtable 0: max_priority=200 hash_entries=1
  mask: dl_type=0x0000,nw_src=0.0.0.0
    hash entry: priority=200,ip,nw_src=10.0.0.1
      chained (same match, lower priority): priority=100,ip,nw_src=10.0.0.1
      chained (same match, lower priority): priority=50,ip,nw_src=10.0.0.1
==== table 254 ====
classifier: 4 rules in 2 subtables
subtable 0: max_priority=2 hash_entries=1
  mask: recirc_id=0
    hash entry: priority=2,recirc_id=0
subtable 1: max_priority=0 hash_entries=3
  mask: reg0=0
    hash entry: priority=0,reg0=0x2
    hash entry: priority=0,reg0=0x3
    hash entry: priority=0,reg0=0x1
```

This is the first organizing rule: flows are grouped into a subtable by their mask. The summary line says `3 rules in 1 subtables`. Three rules, but one subtable, because all three examine the same field. Priority did not split them into separate subtables; mask is the only thing that decides which subtable a flow lands in.

Now look inside the subtable, because the three same-value rules are organized in a specific way. The line `hash_entries=1` says the subtable's hash table holds a single entry, even though there are three rules. That is because all three rules match on the same value, so they hash to the same place. The classifier stores the highest priority one, `priority=200`, as the hash entry, and chains the other two behind it as a linked list in descending priority. The dump shows that directly: the `hash entry:` line is the head, and the two `chained (same match, lower priority):` lines beneath it are the priority-100 and priority-50 rules. From the walk's point of view this matters: when a packet hashes to this entry, TSS reads the chain from the top and takes the first one it can use, which is the highest priority. The chain is pre-sorted so that step is just "take the head."

### Step 3: a second value in the same subtable is a second hash entry

Add a fourth rule with the same mask but a different value, `nw_src=10.0.0.9`.

```bash
$ sudo ovs-ofctl add-flow br-tss "priority=150,ip,nw_src=10.0.0.9,actions=output:1"
```

No output on success.

```bash
$ sudo ovs-appctl ofproto/dump-subtables br-tss
==== table 0 ====
classifier: 4 rules in 1 subtables
subtable 0: max_priority=200 hash_entries=2
  mask: dl_type=0x0000,nw_src=0.0.0.0
    hash entry: priority=200,ip,nw_src=10.0.0.1
      chained (same match, lower priority): priority=100,ip,nw_src=10.0.0.1
      chained (same match, lower priority): priority=50,ip,nw_src=10.0.0.1
    hash entry: priority=150,ip,nw_src=10.0.0.9
==== table 254 ====
classifier: 4 rules in 2 subtables
subtable 0: max_priority=2 hash_entries=1
  mask: recirc_id=0
    hash entry: priority=2,recirc_id=0
subtable 1: max_priority=0 hash_entries=3
  mask: reg0=0
    hash entry: priority=0,reg0=0x2
    hash entry: priority=0,reg0=0x3
    hash entry: priority=0,reg0=0x1
```

Still one subtable, because the new rule shares the mask. But now `hash_entries=2`: the `10.0.0.9` rule is a separate hash entry, because it is a different value and hashes to a different place. So the organization inside a subtable has two levels. The first level is the hash table, keyed by value, with one entry per distinct value. The second level, present only when needed, is a per-entry chain of rules that share a value and differ only in priority. The `10.0.0.1` entry has a chain of three; the `10.0.0.9` entry has just itself.

A word about the order of those two `hash entry:` lines. The `10.0.0.1` entry is printed above the `10.0.0.9` entry here, but do not read that as a ranking. The two entries live in a hash table, and the dump lists them in the hash table's own storage order, which is determined by where each value's hash lands, not by priority and not by anything the lookup cares about. On a different run the two lines could come out in the other order with no change in behavior. The dump prints them raw precisely so this is visible: there is no meaningful first or second entry, only two entries that happen to be stored in some hash-table order.

This is exactly what makes the within-subtable lookup a hash lookup and not a scan. A packet with `nw_src=10.0.0.1` hashes straight to the `10.0.0.1` entry. A packet with `nw_src=10.0.0.9` hashes straight to the `10.0.0.9` entry. Each packet computes a hash from its own value and lands directly on the matching entry, wherever that entry happens to sit in the print order. Neither packet ever looks at the other entry, and neither packet walks the list from the top. The number of distinct values in the subtable does not slow the lookup down; it is still one hash probe.

---

## Part 2: How the subtables are sorted

### Step 4: add more masks and read the order

Add two rules with two new masks, at priorities deliberately chosen to be one above and one below the existing subtable. One matches `dl_dst` at priority 400, higher than anything so far. One matches `in_port` at priority 75, lower than the `nw_src` subtable's top rule.

```bash
$ sudo ovs-ofctl add-flow br-tss "priority=400,dl_dst=00:00:00:00:00:02,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=75,in_port=1,actions=output:2"
```

No output on success. The full rule list, so you can see everything that is present:

```bash
$ sudo ovs-ofctl dump-flows br-tss
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.012s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=400,dl_dst=00:00:00:00:00:02 actions=output:2
 cookie=0x0, duration=17.481s, table=0, n_packets=0, n_bytes=0, idle_age=17, priority=100,ip,nw_src=10.0.0.1 actions=output:2
 cookie=0x0, duration=17.475s, table=0, n_packets=0, n_bytes=0, idle_age=17, priority=200,ip,nw_src=10.0.0.1 actions=output:2
 cookie=0x0, duration=17.468s, table=0, n_packets=0, n_bytes=0, idle_age=17, priority=50,ip,nw_src=10.0.0.1 actions=output:2
 cookie=0x0, duration=10.504s, table=0, n_packets=0, n_bytes=0, idle_age=10, priority=150,ip,nw_src=10.0.0.9 actions=output:1
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=75,in_port=1 actions=output:2
```

Now the structure that TSS will walk.

```bash
$ sudo ovs-appctl ofproto/dump-subtables br-tss
==== table 0 ====
classifier: 6 rules in 3 subtables
subtable 0: max_priority=400 hash_entries=1
  mask: dl_dst=00:00:00:00:00:00
    hash entry: priority=400,dl_dst=00:00:00:00:00:02
subtable 1: max_priority=200 hash_entries=2
  mask: dl_type=0x0000,nw_src=0.0.0.0
    hash entry: priority=200,ip,nw_src=10.0.0.1
      chained (same match, lower priority): priority=100,ip,nw_src=10.0.0.1
      chained (same match, lower priority): priority=50,ip,nw_src=10.0.0.1
    hash entry: priority=150,ip,nw_src=10.0.0.9
subtable 2: max_priority=75 hash_entries=1
  mask: in_port=0
    hash entry: priority=75,in_port=1
==== table 254 ====
classifier: 4 rules in 2 subtables
subtable 0: max_priority=2 hash_entries=1
  mask: recirc_id=0
    hash entry: priority=2,recirc_id=0
subtable 1: max_priority=0 hash_entries=3
  mask: reg0=0
    hash entry: priority=0,reg0=0x2
    hash entry: priority=0,reg0=0x3
    hash entry: priority=0,reg0=0x1
```

There are now three subtables, one per mask: `dl_dst`, `nw_src`, and `in_port`. Read their order: `subtable 0` is the `dl_dst` mask, `subtable 1` is `nw_src`, `subtable 2` is `in_port`. That order is by the value on each `max_priority=` line: 400, then 200, then 75. Strictly descending.

This answers the second question, and it answers the natural follow-up too: a subtable holds many rules of many priorities, so which priority does it sort by? The line shows it. The `nw_src` subtable holds rules at 200, 150, 100, and 50, and its `max_priority` is 200, the highest of them. The sort key for a subtable is the maximum priority of any rule it contains. That is why the `dl_dst` subtable, with its single priority-400 rule, sits above the `nw_src` subtable whose top rule is only 200, even though the `nw_src` subtable contains more rules.

From the walk's point of view, descending order by maximum is the whole point. TSS starts at `subtable 0` and goes down. If it finds a match in the `dl_dst` subtable at priority 400, it can stop immediately, because every subtable below has a maximum lower than 400 and therefore cannot contain anything that would beat a priority-400 match. The sort is what licenses that early stop.

---

## Part 3: watching the walk resolve a packet

### Step 5: a packet that matches several subtables

Send one packet that fits three subtables at once: it comes in on port 1 (matches the `in_port` subtable, max 75), its destination MAC is `00:00:00:00:00:02` (matches the `dl_dst` subtable, max 400), and its IP source is `10.0.0.1` (matches the `nw_src` subtable, max 200). If the lookup picked a single subtable by mask the result would be undefined, because the packet fits three masks. Watch what the walk does.

```bash
$ sudo ovs-appctl ofproto/trace br-tss "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-tss")
----------------
 0. dl_dst=00:00:00:00:00:02, priority 400
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_dst=00:00:00:00:00:02,nw_frag=no
Datapath actions: 3
```

The winning rule is `dl_dst=00:00:00:00:00:02, priority 400`. The walk visited the subtables in the sorted order from Step 4, probed each by hash, and kept the highest priority hit, which is the priority-400 rule in `subtable 0`. It did not return the `in_port` match at 75 or the `nw_src` match at 200. Priority was resolved across the subtables during the walk, not by choosing one subtable up front.

### Step 6: the chain decides within one subtable

Reset to just the chain, and make its members distinguishable by action so you can see which one the walk picks. Priority 200 drops, 100 outputs to port 2, 50 outputs to port 1.

```bash
$ sudo ovs-ofctl del-flows br-tss
$ sudo ovs-ofctl add-flow br-tss "priority=100,ip,nw_src=10.0.0.1,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=200,ip,nw_src=10.0.0.1,actions=drop"
$ sudo ovs-ofctl add-flow br-tss "priority=50,ip,nw_src=10.0.0.1,actions=output:1"
```

No output on success.

```bash
$ sudo ovs-appctl ofproto/dump-subtables br-tss
==== table 0 ====
classifier: 3 rules in 1 subtables
subtable 0: max_priority=200 hash_entries=1
  mask: dl_type=0x0000,nw_src=0.0.0.0
    hash entry: priority=200,ip,nw_src=10.0.0.1
      chained (same match, lower priority): priority=100,ip,nw_src=10.0.0.1
      chained (same match, lower priority): priority=50,ip,nw_src=10.0.0.1
==== table 254 ====
classifier: 4 rules in 2 subtables
subtable 0: max_priority=2 hash_entries=1
  mask: recirc_id=0
    hash entry: priority=2,recirc_id=0
subtable 1: max_priority=0 hash_entries=3
  mask: reg0=0
    hash entry: priority=0,reg0=0x2
    hash entry: priority=0,reg0=0x3
    hash entry: priority=0,reg0=0x1
```

One subtable, one hash entry, with the priority-200 drop at the head of the chain. Send a packet that hashes to it.

```bash
$ sudo ovs-appctl ofproto/trace br-tss "in_port=1,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,dl_type=0x0800,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:01,dl_dst=00:00:00:00:00:02,nw_src=10.0.0.1,nw_dst=10.0.0.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-tss")
----------------
 0. ip,nw_src=10.0.0.1, priority 200
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.0.1,nw_frag=no
Datapath actions: drop
```

The result is `priority 200 / drop`. The walk hashed the packet's `nw_src`, landed on the single hash entry, and took the head of the chain, which is the highest priority member. The priority-100 and priority-50 members are in the chain but were never the answer while the priority-200 head was usable. That is the only place in the whole walk where rules are read in priority order, and it is a chain of rules that are identical except for priority, pre-sorted so the answer is the first element.

---

## Part 4: confirm the bridge still forwards, then tear down

Restore an ordinary forwarding rule and confirm the topology is healthy.

```bash
$ sudo ovs-ofctl del-flows br-tss
$ sudo ovs-ofctl add-flow br-tss "priority=0,actions=NORMAL"
$ sudo ip netns exec h1 ping -c 2 -W 1 10.0.0.2
PING 10.0.0.2 (10.0.0.2) 56(84) bytes of data.
64 bytes from 10.0.0.2: icmp_seq=1 ttl=64 time=0.456 ms
64 bytes from 10.0.0.2: icmp_seq=2 ttl=64 time=0.035 ms

--- 10.0.0.2 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1023ms
rtt min/avg/max/mdev = 0.035/0.245/0.456/0.210 ms
```

Two sent, two received. Tear everything down.

```bash
$ sudo ovs-vsctl del-br br-tss
$ sudo ip netns del h1
$ sudo ip netns del h2
```

No output on success. Confirm the clean state matches the baseline.

```bash
$ ip netns list
```

No output.

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
```

```bash
$ ip link show type openvswitch
```

No output. The machine is back to its starting state.

---

## Summary

How flows are organized inside a subtable:

- A subtable holds all and only the flows that share one mask. Mask is the sole criterion for membership.
- Inside the subtable, flows are stored in a hash table keyed by their matched value, one hash entry per distinct value. A lookup is one hash probe, so the number of distinct values does not slow it down.
- Flows that share a value and differ only in priority do not get separate hash entries. They share one entry and hang off it as a linked list, pre-sorted in descending priority, so picking the winner is just taking the head.

How the subtables are sorted:

- The subtables are kept in descending order by each subtable's representative priority.
- A subtable's representative priority is the maximum priority of any flow it currently holds. That is the answer to "a subtable has many flows of many priorities, so which one sorts it." The maximum.

Why both, from the walk's point of view:

- TSS walks the subtables top to bottom, does one hash probe per subtable, and keeps the highest priority hit. Sorting the subtables by their maximum lets the walk stop as soon as no lower subtable could beat the hit in hand. Organizing each subtable as a hash table of values with pre-sorted chains lets each probe land on the right flow in one step.
