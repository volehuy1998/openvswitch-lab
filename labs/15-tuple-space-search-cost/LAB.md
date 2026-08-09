# Lab 15: The Tuple Space Search lookup, followed end to end

This lab is about one algorithm: the lookup that Open vSwitch runs for every packet to decide which OpenFlow rule applies. The algorithm is called Tuple Space Search, abbreviated TSS. By the end you will have followed a single packet all the way through it, and at every step you will see two things side by side: the behavior in the running switch, captured live, and the exact place in the Open vSwitch source that implements that behavior.

This lab is different from most of the others in this curriculum. The earlier labs deliberately avoided the source tree because their audience was operators. This one is the opposite. Its purpose is to explain the algorithm itself, so it points directly at the code. Every source reference names the function, structure, macro, or field it refers to, followed by the file that holds it, for example `find_match_wc()` in `lib/classifier.c`. You do not need to be a C programmer to follow it. Each citation is there so that a claim about how the switch behaves can be checked against the one authoritative source: the code that runs.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. So the naming convention above, function, structure, macro, or schema column, followed by the file that holds it, is what lets you find the same object with `grep -n` regardless of which version you have checked out.

A companion lab, Lab 16, covers the internal organization of a subtable (how flows are stored inside one) and how the subtables are sorted, from the same TSS point of view but without source citations. Where this lab touches those topics, it does so only far enough to keep the walk coherent, and points at Lab 16 for the deeper structural detail.

---

## Goal

When a packet arrives at an Open vSwitch bridge, the switch must answer one question: of all the OpenFlow rules installed in this table, which one applies to this packet? If more than one matches, the highest priority one wins. TSS is the algorithm that answers that question.

By the end of this lab you will be able to:

1. Name the input to the lookup precisely, and avoid the single most common confusion in Open vSwitch: the two different things the word "flow" means.
2. Explain why the switch does not compare a packet against every rule, and what it does instead.
3. Follow the lookup step by step: walk the subtables in priority order, do one hash probe per subtable, confirm the candidate, keep the best, and stop early.
4. Explain what a hash actually is in this context, why it is computed from field values and not field names, and why the same value in two different fields produces two different hashes.
5. Explain why rules are hashed once when you install them and packets are hashed when they arrive, and why those two hashes are built to agree.

Each of these maps to a specific function, which we will read as we go: the classifier's lookup and insertion logic lives in lib/classifier.c, and the hashing and masking helpers it calls live in lib/classifier-private.h.

---

## Coming from Cisco: why software needs a different algorithm

On a Cisco platform, a large part of packet classification happens in a TCAM, a special kind of memory. A TCAM compares the packet against every entry at once, in hardware, in a single step. Each entry carries both a mask (which bits matter) and a value (what those bits must be), and the hardware checks all entries in parallel and reports the highest priority hit. Because the comparison is parallel and in silicon, having ten entries or ten thousand entries costs the same per packet.

Open vSwitch is software running on a general purpose CPU. It has no TCAM. If it copied the TCAM's logic directly, it would have to loop over every rule and test each one against the packet, one at a time. A table with ten thousand rules would cost ten thousand comparisons for every single packet. That is far too slow.

Tuple Space Search is the software answer. Its central idea is to group rules by their mask. Every rule that examines exactly the same set of header fields shares one mask, and all such rules are stored together in one structure called a subtable. A subtable is a hash table. Because every rule in a subtable examines the same fields, the switch can take an arriving packet, look at just those fields, hash them, and jump straight to the matching rule with a single hash lookup, instead of scanning the subtable's rules one by one.

That changes the cost. Instead of paying for the number of rules, the switch pays for the number of distinct masks, which is the number of subtables. A table with ten thousand rules that all share three masks costs three hash probes per packet, not ten thousand comparisons. That is the trade TSS makes, and the rest of this lab is the mechanism that makes it work.

---

## Topology

The entire algorithm lives inside the bridge's classifier, which is part of `ovs-vswitchd` in userspace. The two hosts exist only so that the classifier has real ports to name, so that a trace refers to something concrete, and so the closing connectivity check means something.

```topology
              Lab 15: the Tuple Space Search lookup

        OpenFlow rules you install with ovs-ofctl add-flow
                          |
                          v
        +-------------------------------------------------+
        |  ovs-vswitchd (userspace)                       |
        |                                                 |
        |  OpenFlow classifier for bridge br-tss          |
        |    rules grouped into subtables by mask         |
        |    the TSS lookup walks these subtables:        |
        |      ovs-appctl ofproto/dump-subtables br-tss   |
        |      ovs-appctl ofproto/trace br-tss "..."      |
        +-------------------------------------------------+
                          |
                          v
        +-------------------------------------------------+
        |  Bridge br-tss                                  |
        |  datapath_type: system (kernel openvswitch.ko)  |
        |                                                 |
        |  Port br-tss  (ofport 65534, dpif port 1, LOCAL, internal)
        |  Port h1      (ofport 1,     dpif port 2)
        |  Port h2      (ofport 2,     dpif port 3)
        +------+---------------------------+--------------+
               |                           |
          veth h1                     veth h2
               |                           |
          veth h1-eth0                veth h2-eth0
               |                           |
          netns h1                    netns h2
        10.0.15.1/24                10.0.15.2/24
        MAC 00:00:10:00:15:01       MAC 00:00:10:00:15:02
        IPv6 disabled               IPv6 disabled
        static ARP for .2           static ARP for .1
```

---

## Baseline evidence before any change

Before creating anything, capture the starting state. If teardown later fails, this record makes the leftover obvious.

```bash
$ ip netns list
```

No output. There are no network namespaces.

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
```

Only the Open vSwitch instance itself, identified by its database UUID, with no bridges configured.

```bash
$ ip link show type openvswitch
```

No output. There are no Open vSwitch bridge interfaces on the system.

One more precondition is specific to this lab. The command `ovs-appctl ofproto/dump-subtables`, which prints the live subtable structure the algorithm walks, is not part of a standard Open vSwitch install. The `ovs-vswitchd` running on this machine was built to provide it. Confirm the running daemon is that build:

```bash
$ sudo ovs-appctl list-commands | grep dump-subtables
  ofproto/dump-subtables  bridge
```

If that line is missing, the running daemon is not the build this lab needs, and the subtable dumps below will not work.

---

## Building the topology

Type these commands directly. Do not run a script. The point is to build the operational memory of what each step contributes, which you do not get from watching a script scroll by.

```bash
$ sudo ovs-vsctl add-br br-tss
$ sudo ip netns add h1
$ sudo ip netns add h2
$ sudo ip link add h1 type veth peer name h1-eth0
$ sudo ip link add h2 type veth peer name h2-eth0
$ sudo ip link set h1-eth0 netns h1
$ sudo ip link set h2-eth0 netns h2
$ sudo ovs-vsctl add-port br-tss h1 -- set Interface h1 ofport_request=1
$ sudo ovs-vsctl add-port br-tss h2 -- set Interface h2 ofport_request=2
$ sudo ip link set h1 up
$ sudo ip link set h2 up
$ sudo ip netns exec h1 sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec h1 sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ip netns exec h2 sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec h2 sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ip netns exec h1 ip link set h1-eth0 address 00:00:10:00:15:01
$ sudo ip netns exec h2 ip link set h2-eth0 address 00:00:10:00:15:02
$ sudo ip netns exec h1 ip addr add 10.0.15.1/24 dev h1-eth0
$ sudo ip netns exec h2 ip addr add 10.0.15.2/24 dev h2-eth0
$ sudo ip netns exec h1 ip link set h1-eth0 up
$ sudo ip netns exec h2 ip link set h2-eth0 up
$ sudo ip netns exec h1 ip link set lo up
$ sudo ip netns exec h2 ip link set lo up
$ sudo ip netns exec h1 ip neigh replace 10.0.15.2 lladdr 00:00:10:00:15:02 dev h1-eth0
$ sudo ip netns exec h2 ip neigh replace 10.0.15.1 lladdr 00:00:10:00:15:01 dev h2-eth0
```

Verify the bridge and its ports:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    Bridge br-tss
        Port h1
            Interface h1
        Port h2
            Interface h2
        Port br-tss
            Interface br-tss
                type: internal
    ovs_version: "2.17.9"
```

Confirm the namespaces exist and record the datapath port numbering, which the traces later will refer to:

```bash
$ ip netns list
h2 (id: 1)
h1 (id: 0)
```

```bash
$ ip link show type openvswitch
38: ovs-system: <BROADCAST,MULTICAST> mtu 1500 qdisc noop state DOWN mode DEFAULT group default qlen 1000
    link/ether a6:0b:d0:01:23:b3 brd ff:ff:ff:ff:ff:ff
39: br-tss: <BROADCAST,MULTICAST> mtu 1500 qdisc noop state DOWN mode DEFAULT group default qlen 1000
    link/ether 82:04:11:e5:86:46 brd ff:ff:ff:ff:ff:ff
```

```bash
$ sudo ovs-appctl dpif/show
system@ovs-system: hit:0 missed:0
  br-tss:
    br-tss 65534/1: (internal)
    h1 1/2: (system)
    h2 2/3: (system)
```

Read the last block carefully. Each port has two numbers. The first is the OpenFlow port number the rules will use: h1 is 1, h2 is 2, and the bridge's own LOCAL port is 65534. The second is the datapath port number the kernel and the traces will use: h1 is 2, h2 is 3, the LOCAL port is 1. When a trace later prints `Datapath actions: 3`, that 3 is the datapath number for h2.

Confirm the bridge actually forwards before studying its internals. This needs at least one rule that says how to forward, so install a temporary NORMAL rule, ping, then remove it. NORMAL means "behave like an ordinary learning switch."

```bash
$ sudo ovs-ofctl add-flow br-tss "priority=0,actions=normal"
$ sudo ip netns exec h1 ping -c 2 -W 1 10.0.15.2
PING 10.0.15.2 (10.0.15.2) 56(84) bytes of data.
64 bytes from 10.0.15.2: icmp_seq=1 ttl=64 time=0.481 ms
64 bytes from 10.0.15.2: icmp_seq=2 ttl=64 time=0.041 ms

--- 10.0.15.2 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1021ms
rtt min/avg/max/mdev = 0.041/0.261/0.481/0.220 ms
$ sudo ovs-ofctl del-flows br-tss
```

The bridge forwards. Now build the rule set the rest of the lab studies.

---

## The rule set

Install eight rules, chosen so that the subtables they create illustrate each step of the walk. Type each one and read what shape it has as you go.

```bash
$ sudo ovs-ofctl add-flow br-tss "priority=300,ip,nw_src=10.0.15.1,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=300,ip,nw_src=10.0.15.10,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=200,ip,nw_src=10.0.15.1,actions=drop"
$ sudo ovs-ofctl add-flow br-tss "priority=100,ip,nw_src=10.0.15.1,actions=drop"
$ sudo ovs-ofctl add-flow br-tss "priority=250,ip,nw_dst=10.0.15.2,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=150,tcp,tp_dst=22,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=120,udp,tp_dst=53,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=0,actions=normal"
```

There are four distinct shapes here. Four rules examine only the IP source address (`nw_src`). One examines only the IP destination (`nw_dst`). Two examine an L4 destination port (`tp_dst`), one for TCP and one for UDP. "L4" is shorthand for Layer 4, the transport layer, which is where TCP and UDP live and where port numbers such as 22 and 53 are carried; `tp_dst` is the transport destination port. One rule examines nothing specific, the NORMAL fallback. Confirm the flat list first:

```bash
$ sudo ovs-ofctl --no-names dump-flows br-tss
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.052s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=300,ip,nw_src=10.0.15.1 actions=output:2
 cookie=0x0, duration=0.045s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=300,ip,nw_src=10.0.15.10 actions=output:2
 cookie=0x0, duration=0.038s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,nw_src=10.0.15.1 actions=drop
 cookie=0x0, duration=0.033s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,nw_src=10.0.15.1 actions=drop
 cookie=0x0, duration=0.026s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=250,ip,nw_dst=10.0.15.2 actions=output:2
 cookie=0x0, duration=0.020s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=150,tcp,tp_dst=22 actions=output:2
 cookie=0x0, duration=0.012s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=120,udp,tp_dst=53 actions=output:2
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=NORMAL
```

The flat list is what you asked for: eight rules, in the order you typed them. It says nothing about how the classifier groups them internally. The next command does.

---

## Step A: the input to the lookup is a parsed packet, not a rule

Before the walk, be exact about what goes into it. This is the single most common source of confusion in Open vSwitch, because the word "flow" is used for two completely different things.

The first meaning is a flow entry, which is a rule. That is what `ovs-ofctl add-flow` created above. It has a match part and an action part, such as "match `nw_src=10.0.15.1`, action output:2." When people say "install a flow" or "dump-flows," this is the meaning: a rule you configured.

The second meaning is a flow key, which is a parsed packet. When a packet arrives, Open vSwitch parses its headers into a fixed structure with a slot for every field a packet could carry: `dl_src`, `dl_dst`, `dl_type`, `nw_src`, `nw_dst`, `tp_src`, `tp_dst`, and so on. If the packet is IPv4 TCP, the IP and TCP slots are filled in; if it is plain Ethernet, those slots are zero. This structure is just the packet's own header values, unpacked into a flat layout so software can read any field at a known offset.

The lookup takes the second meaning as its input and returns the first meaning as its output. You can see this in the public entry point of the classifier:

```c
classifier_lookup(const struct classifier *cls, ovs_version_t version,
                  struct flow *flow, struct flow_wildcards *wc)
```
(`classifier_lookup()` in `lib/classifier.c`)

The `struct flow *flow` argument is the parsed packet. The whole job of the lookup is to take that one parsed packet and find which configured rule applies to it. The classifier is the bridge between the two meanings: it receives a "flow" (a packet) and returns a "flow" (a rule). Same word, opposite ends. For the rest of this lab, "the parsed packet" always means this input structure, and it has nothing to do with `add-flow`.

The real work happens one function deeper, in `classifier_lookup__()` in `lib/classifier.c`, which `classifier_lookup()` calls. That is the function the following steps walk through.

---

## Step B: the walk visits subtables in priority order

Now print the structure the algorithm actually walks:

```bash
$ sudo ovs-appctl ofproto/dump-subtables br-tss
==== table 0 ====
classifier: 8 rules in 4 subtables
subtable 0: max_priority=300 hash_entries=2
  mask: dl_type=0x0000,nw_src=0.0.0.0
    hash entry: priority=300,ip,nw_src=10.0.15.1
      chained (same match, lower priority): priority=200,ip,nw_src=10.0.15.1
      chained (same match, lower priority): priority=100,ip,nw_src=10.0.15.1
    hash entry: priority=300,ip,nw_src=10.0.15.10
subtable 1: max_priority=250 hash_entries=1
  mask: dl_type=0x0000,nw_dst=0.0.0.0
    hash entry: priority=250,ip,nw_dst=10.0.15.2
subtable 2: max_priority=150 hash_entries=2
  mask: dl_type=0x0000,nw_proto=0,tp_dst=0
    hash entry: priority=150,tcp,tp_dst=22
    hash entry: priority=120,udp,tp_dst=53
subtable 3: max_priority=0 hash_entries=1
  mask: 
    hash entry: priority=0
==== table 254 ====
classifier: 4 rules in 2 subtables
subtable 0: max_priority=2 hash_entries=1
  mask: recirc_id=0
    hash entry: priority=2,recirc_id=0
subtable 1: max_priority=0 hash_entries=3
  mask: reg0=0
    hash entry: priority=0,reg0=0x1
    hash entry: priority=0,reg0=0x2
    hash entry: priority=0,reg0=0x3
```

Ignore table 254 for now. It is an internal table Open vSwitch maintains for its own use, and it is present on every bridge. The lab studies table 0, the one your rules landed in. The summary line says it plainly: `8 rules in 4 subtables`. Eight rules you installed, grouped into four subtables. The number of subtables is the number of distinct shapes, not the number of rules. The four shapes are the four you identified when installing: `nw_src`, `nw_dst`, `tp_dst`, and the empty match.

Now read the order of the subtables. Subtable 0 has `max_priority=300`, subtable 1 has 250, subtable 2 has 150, subtable 3 has 0. Strictly descending. That `max_priority` is the priority of the highest priority rule the subtable contains, and the classifier keeps the subtables sorted by it. This ordering is not cosmetic. It is what the walk depends on.

The walk itself is a single loop:

```c
PVECTOR_FOR_EACH_PRIORITY (subtable, hard_pri + 1, 2, sizeof *subtable,
                           &cls->subtables) {
    ...
    match = find_match_wc(subtable, version, flow, trie_ctx, cls->n_tries, wc);
```
(the `PVECTOR_FOR_EACH_PRIORITY` loop and, inside it, the call to `find_match_wc()`, both in `classifier_lookup__()` in `lib/classifier.c`)

This loop hands the subtables to a probe function one at a time, in the descending `max_priority` order you just read in the dump. The `hard_pri + 1` in the loop is a threshold, and it is the reason the ordering matters: it lets the walk stop as soon as no remaining subtable could possibly beat the best match already found. We return to that stopping condition in Step G. For now the point is only this: the walk visits subtables from highest `max_priority` downward, exactly as `ofproto/dump-subtables` prints them.

For how the classifier decides that order when many rules share a subtable, and how it re-sorts on insertion, see Lab 16.

---

## Step C: inside one subtable, apply the mask and do one hash probe

Look at what the probe function receives. Its signature takes a subtable as input:

```c
find_match_wc(const struct cls_subtable *subtable, ovs_version_t version,
              const struct flow *flow, struct trie_ctx *trie_ctx,
              unsigned int n_tries, struct flow_wildcards *wc)
```
(`find_match_wc()` in `lib/classifier.c`)

The subtable is an input, not an output. The walk in Step B already picked the subtable; it hands each one in and asks a single question: does this one subtable contain a matching rule for this packet? So the direction is the opposite of a search that returns a subtable. The caller holds the subtable; the probe searches inside it.

To search inside a subtable, the algorithm uses the subtable's mask. Read the `mask:` line for each subtable in the dump above. Subtable 0's mask is `dl_type=0x0000,nw_src=0.0.0.0`. Subtable 2's mask is `dl_type=0x0000,nw_proto=0,tp_dst=0`. The mask names exactly the fields that subtable examines. It is not something a packet can match or fail to match. Every packet has all the fields. The mask is a stencil: it says which fields to read and which to ignore. You always lay the stencil over the packet. The question is never "does the mask match," it is "once I read only the fields the mask marks, is there a rule stored at exactly those values?"

That question is answered by applying the mask and hashing in a single step:

```c
hash = flow_hash_in_minimask_range(flow, &subtable->mask,
                                   subtable->index_maps[i],
                                   &mask_offset, &basis);
rule = find_match(subtable, version, flow, hash);
```
(both calls made inside `find_match_wc()` in `lib/classifier.c`: the hash is computed by `flow_hash_in_minimask_range()`, then the candidate is looked up by `find_match()`)

`flow_hash_in_minimask_range()` takes the parsed packet, applies the subtable's mask to keep only the significant fields, and computes a hash of those surviving values. It does not decide whether anything matches. It produces one number. That number is then used to jump directly to a candidate rule. This is the one hash probe per subtable that replaces scanning the subtable's rules.

You can see the effect of the mask directly in the dump. Subtable 2's mask is `dl_type=0x0000,nw_proto=0,tp_dst=0`, and that one subtable holds both `priority=150,tcp,tp_dst=22` and `priority=120,udp,tp_dst=53`. A TCP rule and a UDP rule share a subtable, because they examine the same set of fields: the L4 destination port and the protocol. The mask, the shape, is what groups rules into a subtable. The protocol values differ, the priorities differ, the actions differ, but the shape is identical, so they live together and are found by the same hash probe over the same fields.

---

## Step D: what the hash actually is

The word "hash" hides the mechanism, so make it concrete. A hash here is a 32-bit number. Not a string, not a readable form of the packet, just a number between zero and about 4.29 billion, such as 2748193042. Its only job is to pick a slot in a table. A subtable's rules are stored in an array of buckets; the hash is reduced to an index into that array, and that index is which bucket to look in. You cannot index an array with a string, you index it with a number. That is why the result is a number.

The hash is computed from field values, not field names. In the example `nw_src=10.0.15.1`, the input to the hash is the value 10.0.15.1, not the label `nw_src`. But the value alone is not enough, and here is the subtlety. Consider two rules that genuinely can live in one subtable, because they share the same mask (both examine `nw_src` and `nw_dst`):

- `nw_src=10.0.15.1, nw_dst=10.0.15.2`
- `nw_src=10.0.15.2, nw_dst=10.0.15.1`

Both rules involve the same two values. They differ only in which value sits in which field. If the hash saw only the raw value bytes with no notion of position, both would hash to the same number, and the switch could not tell one rule from the other. So the hash must fold in position as well as value.

Read exactly how it does that:

```c
FLOWMAP_FOR_EACH_MAP (map, range) {
    size_t idx;

    MAP_FOR_EACH_INDEX (idx, map) {
        hash = hash_add64(hash, flow_u64[idx] & *p++);
    }
    flow_u64 += MAP_T_BITS;
}
```
(the nested `FLOWMAP_FOR_EACH_MAP` and `MAP_FOR_EACH_INDEX` loops inside `flow_hash_in_minimask_range()` in `lib/classifier-private.h`, with the core fold at the `hash = hash_add64(hash, flow_u64[idx] & *p++)` statement inside them)

Three things are visible in that one central line, `hash = hash_add64(hash, flow_u64[idx] & *p++)`.

First, there is no field name anywhere. Nothing named `nw_src` enters the hash. The parsed packet is treated as a flat array of 64-bit words, `flow_u64`, and `flow_u64[idx]` reads the word at index `idx`. A field like `nw_src` lives at a fixed index. Position is that index, not a name.

Second, the mask is applied right here, fused into the hashing, by the bitwise AND `flow_u64[idx] & *p++`. The `*p` is the corresponding mask word. The AND clears every bit the mask marks as insignificant. So the value that enters the hash is the packet's word with the wildcarded bits zeroed. Masking and hashing are not two steps; they are this one operation, repeated per significant word.

Third, position is carried by the order of folding. `hash_add64` combines the running `hash` with the new masked word using arithmetic that mixes multiply, add, and bit rotation, and the loop folds each significant word in a fixed index order. Because each word is folded into the accumulating number, a value folded first is weighted differently from the same value folded second. That is how "value in the `nw_src` slot" ends up different from "value in the `nw_dst` slot" even when the value is identical. The order of folding is the position.

A useful way to picture the arithmetic without the real mixing function: imagine `total = total * 31 + value`, applied to each significant field in fixed order. Feed in 10.0.15.1 then 10.0.15.2, and you get one number. Feed in 10.0.15.2 then 10.0.15.1, and because the first value was multiplied one more time than the second, you get a different number. `hash_add64` is a stronger version of the same idea. The loop finishes with the call to `hash_finish()` that closes `flow_hash_in_minimask_range()` in `lib/classifier-private.h`, which does a final mixing pass and returns the 32-bit result.

Two more details from the same code matter. The loop walks only the significant words, because `MAP_FOR_EACH_INDEX (idx, map)` iterates just the indices the mask marks as present. Wildcarded fields are never touched, so a subtable that examines only `nw_src` hashes only `nw_src`. And the `range`, `offset`, and `basis` arguments let the hash be computed in segments and continued, which is the staged early exit the probe uses to bail out before hashing the whole packet when an early segment already rules the subtable out.

---

## Step E: the hash lands a candidate, then an exact comparison confirms it

A hash compresses a large match down to 32 bits, so two different masked values can, rarely, produce the same number. That is a hash collision. If the algorithm trusted the hash alone, a colliding packet would match the wrong rule. So after the hash brings the search to a candidate, the algorithm does one exact comparison to confirm it. Read the whole probe:

```c
find_match(const struct cls_subtable *subtable, ovs_version_t version,
           const struct flow *flow, uint32_t hash)
{
    const struct cls_match *head, *rule;

    CMAP_FOR_EACH_WITH_HASH (head, cmap_node, hash, &subtable->rules) {
        if (OVS_LIKELY(miniflow_and_mask_matches_flow(&head->flow,
                                                      &subtable->mask,
                                                      flow))) {
            /* Return highest priority rule that is visible. */
            CLS_MATCH_FOR_EACH (rule, head) {
                if (OVS_LIKELY(cls_match_visible_in_version(rule, version))) {
                    return rule;
                }
            }
        }
    }

    return NULL;
}
```
(the whole body of `find_match()` in `lib/classifier.c`)

The `CMAP_FOR_EACH_WITH_HASH` loop that opens `find_match()` uses the hash to reach one bucket, not to scan all rules. Then the `miniflow_and_mask_matches_flow()` call inside that loop compares the packet's masked values against the candidate rule's stored values, field by field, over exactly the fields the mask marks. This is the collision guard. The hash makes the search fast; this comparison makes the answer correct. If the candidate confirms, the rule is returned. If the bucket holds nothing that confirms, the function returns `NULL` and the walk moves to the next subtable.

Note what the function returns: a rule, specifically a `const struct cls_match *`, which is the classifier's internal node for a rule. The subtable is not returned. The subtable was the container being searched. The output is one rule found inside it, or nothing.

The inner `CLS_MATCH_FOR_EACH` loop is the one place inside a subtable where rules are read in priority order, and it exists for a specific case. When several rules match on identical values and differ only in priority, they share a single hash entry and are chained, highest priority first. Look back at the dump in Step B: subtable 0's entry for `nw_src=10.0.15.1` is the head at priority 300, with two `chained (same match, lower priority)` rules at 200 and 100 beneath it. Three rules, one hash entry, because all three have the same value and hash to the same place. The probe takes the head, which is already the highest priority. That chain, and the fact that a distinct value becomes a distinct hash entry, is covered in depth in Lab 16.

---

## Step F: rules are hashed at install time, packets at lookup time, and the two agree

Step D and Step E describe what happens when a packet arrives. But if the packet's hash is computed fresh on every lookup, where does the rule it lands on come from? The answer is that the rule was hashed once, earlier, when you installed it, and filed into the subtable's hash table under that hash. Packet time does not re-hash the rules and does not scan them. It computes one hash for the packet and uses it to reach the bucket the rules were pre-filed into. That is the time saving.

Read the insertion path. When a rule is added, the classifier hashes the rule's masked match values and inserts it into the subtable keyed by that hash:

```c
hash = minimatch_hash_range(&rule->match, subtable->index_maps[i],
                            &mask_offset, &basis);
```
(the call to `minimatch_hash_range()` that opens the insertion path inside `classifier_replace()` in `lib/classifier.c`)

```c
n_rules = cmap_insert(&subtable->rules, &new->cmap_node, hash);
```
(the later `cmap_insert()` call, in the same function, `classifier_replace()` in `lib/classifier.c`, that files the rule into the subtable under the hash just computed)

The hash for insertion is computed by `minimatch_hash_range()`, and the hash for lookup by `flow_hash_in_minimask_range()`; both are defined next to each other in `lib/classifier-private.h`. These are two functions, one for a stored rule and one for an arriving packet. They are deliberately built to produce the same number for the same masked values. The source states this directly in the comment that immediately precedes the definition of `minimatch_hash_range()`:

```c
/* The hash values returned by this function are the same as those returned by
 * flow_hash_in_minimask_range(), only the form of the arguments differ. */
```
(the doc comment on `minimatch_hash_range()` in `lib/classifier-private.h`)

That agreement is the whole mechanism. A rule installed as `nw_src=10.0.15.1`, hashed over the `nw_src` position at insertion, produces some number N and is filed in bucket N. A packet with `nw_src=10.0.15.1`, hashed over the same position at lookup, produces the same number N and lands in bucket N. They meet.

You can watch the insertion side behave without reading any more code. Add a third rule that has the same shape and the same value as an existing entry, differing only in priority:

```bash
$ sudo ovs-ofctl add-flow br-tss "priority=50,ip,nw_src=10.0.15.1,actions=drop"
$ sudo ovs-appctl ofproto/dump-subtables br-tss
==== table 0 ====
classifier: 9 rules in 4 subtables
subtable 0: max_priority=300 hash_entries=2
  mask: dl_type=0x0000,nw_src=0.0.0.0
    hash entry: priority=300,ip,nw_src=10.0.15.1
      chained (same match, lower priority): priority=200,ip,nw_src=10.0.15.1
      chained (same match, lower priority): priority=100,ip,nw_src=10.0.15.1
      chained (same match, lower priority): priority=50,ip,nw_src=10.0.15.1
    hash entry: priority=300,ip,nw_src=10.0.15.10
subtable 1: max_priority=250 hash_entries=1
  mask: dl_type=0x0000,nw_dst=0.0.0.0
    hash entry: priority=250,ip,nw_dst=10.0.15.2
subtable 2: max_priority=150 hash_entries=2
  mask: dl_type=0x0000,nw_proto=0,tp_dst=0
    hash entry: priority=150,tcp,tp_dst=22
    hash entry: priority=120,udp,tp_dst=53
subtable 3: max_priority=0 hash_entries=1
  mask: 
    hash entry: priority=0
==== table 254 ====
classifier: 4 rules in 2 subtables
subtable 0: max_priority=2 hash_entries=1
  mask: recirc_id=0
    hash entry: priority=2,recirc_id=0
subtable 1: max_priority=0 hash_entries=3
  mask: reg0=0
    hash entry: priority=0,reg0=0x1
    hash entry: priority=0,reg0=0x2
    hash entry: priority=0,reg0=0x3
```

The rule count rose to nine, but subtable 0 still has `hash_entries=2`. The new rule hashed to the same place as the existing `nw_src=10.0.15.1` entry, because it has the same value, so it joined that entry's chain rather than creating a new one. The entry is keyed by value.

Now add a rule with the same shape but a new value:

```bash
$ sudo ovs-ofctl add-flow br-tss "priority=90,ip,nw_src=10.0.15.20,actions=output:2"
$ sudo ovs-appctl ofproto/dump-subtables br-tss
==== table 0 ====
classifier: 10 rules in 4 subtables
subtable 0: max_priority=300 hash_entries=3
  mask: dl_type=0x0000,nw_src=0.0.0.0
    hash entry: priority=90,ip,nw_src=10.0.15.20
    hash entry: priority=300,ip,nw_src=10.0.15.1
      chained (same match, lower priority): priority=200,ip,nw_src=10.0.15.1
      chained (same match, lower priority): priority=100,ip,nw_src=10.0.15.1
      chained (same match, lower priority): priority=50,ip,nw_src=10.0.15.1
    hash entry: priority=300,ip,nw_src=10.0.15.10
subtable 1: max_priority=250 hash_entries=1
  mask: dl_type=0x0000,nw_dst=0.0.0.0
    hash entry: priority=250,ip,nw_dst=10.0.15.2
subtable 2: max_priority=150 hash_entries=2
  mask: dl_type=0x0000,nw_proto=0,tp_dst=0
    hash entry: priority=150,tcp,tp_dst=22
    hash entry: priority=120,udp,tp_dst=53
subtable 3: max_priority=0 hash_entries=1
  mask: 
    hash entry: priority=0
==== table 254 ====
classifier: 4 rules in 2 subtables
subtable 0: max_priority=2 hash_entries=1
  mask: recirc_id=0
    hash entry: priority=2,recirc_id=0
subtable 1: max_priority=0 hash_entries=3
  mask: reg0=0
    hash entry: priority=0,reg0=0x1
    hash entry: priority=0,reg0=0x2
    hash entry: priority=0,reg0=0x3
```

Now `hash_entries=3`. The new value hashed to a different place and became its own entry. Notice also that the new entry prints first, above the `10.0.15.1` entry, even though its priority is only 90. The hash entries print in the classifier's own storage order, which is hash bucket order, and carries no priority meaning. Do not read the top-to-bottom order of `hash entry:` lines as priority order. A packet does not read them top to bottom either; it computes its hash and lands on exactly one entry. The only priority ordering inside a subtable is the chain under a single entry.

Return the table to the eight-rule set before the traces, so the trace output matches what Step B established:

```bash
$ sudo ovs-ofctl del-flows br-tss
$ sudo ovs-ofctl add-flow br-tss "priority=300,ip,nw_src=10.0.15.1,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=300,ip,nw_src=10.0.15.10,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=200,ip,nw_src=10.0.15.1,actions=drop"
$ sudo ovs-ofctl add-flow br-tss "priority=100,ip,nw_src=10.0.15.1,actions=drop"
$ sudo ovs-ofctl add-flow br-tss "priority=250,ip,nw_dst=10.0.15.2,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=150,tcp,tp_dst=22,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=120,udp,tp_dst=53,actions=output:2"
$ sudo ovs-ofctl add-flow br-tss "priority=0,actions=normal"
```

---

## Step G: keep the best, and stop early

The walk does not stop at the first subtable that produces a rule. It records that rule as the current best and keeps going, because a subtable's position is set by its `max_priority`, the single highest priority rule it holds, and the rule that actually matched the packet might be lower priority than that maximum. A later subtable, even one ranked lower, could still hold a rule that beats it. Read the record step:

```c
hard = match;
hard_pri = hard->priority;
```
(the `hard = match; hard_pri = hard->priority;` assignment inside the main loop of `classifier_lookup__()` in `lib/classifier.c`)

`hard` is the best certain match so far, and `hard_pri` is its priority. This is where the `hard_pri + 1` threshold in the walk loop from Step B comes from. After recording a match, the walk continues only into subtables whose `max_priority` could still exceed `hard_pri`. As soon as the next subtable's `max_priority` is too low to beat the best in hand, the walk stops, because no rule it could find there would win. That early stop is the one efficiency the priority ordering buys. Without it, every lookup would have to probe every subtable. When the walk finishes, the best rule is returned:

```c
return hard ? hard->cls_rule : NULL;
```
(the `return hard ? hard->cls_rule : NULL;` statement that closes the common case of `classifier_lookup__()` in `lib/classifier.c`)

Notice the unwrapping here. Step E said the probe returns a `cls_match`, the internal node. The outer lookup dereferences its `cls_rule` pointer and returns that, the public handle the rest of the switch holds. The internal node was the search result; the public rule is what the caller wanted.

Now watch the walk resolve two real packets, and read which subtables it had to examine from the resulting megaflow. The trace command feeds a synthetic packet through the real classifier and prints, among other things, a `Megaflow:` line. The megaflow records exactly which fields the walk looked at to reach its answer. The fields it names are the fields it had to examine; the fields it omits, it never looked at.

First, a packet whose `nw_src` is 10.0.15.1, which matches the top subtable:

```bash
$ sudo ovs-appctl ofproto/trace br-tss "in_port=1,eth_src=00:00:10:00:15:01,eth_dst=00:00:10:00:15:02,dl_type=0x0800,nw_src=10.0.15.1,nw_dst=10.0.15.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:15:01,dl_dst=00:00:10:00:15:02,nw_src=10.0.15.1,nw_dst=10.0.15.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-tss")
----------------
 0. ip,nw_src=10.0.15.1, priority 300
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.15.1,nw_frag=no
Datapath actions: 3
```

Read the trace body: the packet matched `ip,nw_src=10.0.15.1, priority 300` in subtable 0 and the action is `output:2`, which is h2, datapath port 3, hence `Datapath actions: 3`. Now read the `Megaflow:` line: it names `nw_src=10.0.15.1` as an exact value. The walk found its answer high up, and the megaflow is narrow. It did not need to look at `nw_dst` or the L4 port, because a priority 300 match in the first subtable cannot be beaten by anything below it.

Second, a packet whose `nw_src` is 10.0.15.99, which is not in any source rule, so subtable 0 cannot produce a match:

```bash
$ sudo ovs-appctl ofproto/trace br-tss "in_port=1,eth_src=00:00:10:00:15:aa,eth_dst=00:00:10:00:15:02,dl_type=0x0800,nw_src=10.0.15.99,nw_dst=10.0.15.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:15:aa,dl_dst=00:00:10:00:15:02,nw_src=10.0.15.99,nw_dst=10.0.15.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-tss")
----------------
 0. ip,nw_dst=10.0.15.2, priority 250
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.15.64/26,nw_dst=10.0.15.2,nw_frag=no
Datapath actions: 3
```

This time the packet matched `ip,nw_dst=10.0.15.2, priority 250` in subtable 1. Read the `Megaflow:` line and compare it with the first trace. It now names both `nw_src=10.0.15.64/26` and `nw_dst=10.0.15.2`. The `nw_dst` term is the field of the rule that won. The `nw_src` term is the evidence that the walk had to examine subtable 0 first: to rule out subtable 0, it had to look at the packet's source address.

The source address in that term is written as a prefix, `10.0.15.64/26`, not as the exact address `10.0.15.99` the packet carried. That prefix comes from a trie. A trie is a tree structure, one branch per bit of the address, that lets the classifier reason about address prefixes without examining every source rule one at a time. Open vSwitch builds one of these tries for the IPv4 source field and one for the IPv4 destination field on every table automatically; you do not configure anything to get them. The default set is the file-scope `default_prefix_fields` array in `ofproto/ofproto.c`, defined as `{ MFF_IPV4_DST, MFF_IPV4_SRC }`, and it is installed on each table by the call to `classifier_set_prefix_fields()` inside `oftable_init()` in the same file. Its effect here is exactly the `/26`: to decide that no source rule in subtable 0 matched `10.0.15.99`, the walk did not need to pin down all 32 bits of the source address, only enough of the leading bits to fall outside the addresses the source rules cover, which the trie determined was the first 26 bits. So the megaflow records `nw_src=10.0.15.64/26`, the range the answer actually depended on, rather than the single exact address. The megaflow is therefore wider than the first trace's, and the extra width is the fingerprint of the extra subtable the walk touched. The walk examined subtable 0, found no source match, moved to subtable 1, found the destination match at priority 250, and stopped there because no lower subtable can beat 250.

Together the two traces show the whole of Step G. When the answer is high priority and early, the walk stops fast and the megaflow is narrow. When the top subtables miss, the walk examines them, moves down, and the megaflow records every subtable it had to touch on the way to the winner.

---

## Step H: prove the `/26` is the trie, by turning the trie off

The claim that the `/26` in the second trace comes from the source trie is worth proving rather than taking on trust. The trie can be turned off for a table, and when it is, the megaflow term for the source address should widen from a prefix to the full exact address. If it does, the trie was what produced the prefix.

The trie on the IPv4 source and destination fields is on by default, as Step G explained. To turn it off for table 0, attach a `Flow_Table` record whose `prefixes` column is the single value `none`. The literal string `none` is the switch that disables prefix tracking for that table. Note that an empty list is not the same thing: an empty `prefixes` list falls back to the default, which leaves the tries on. Only `none` disables them: `bridge_configure_tables()` in `vswitchd/bridge.c` checks each configured prefix name with `strcmp(name, "none") == 0` and, only on that exact match, clears `use_default_prefixes` and breaks out with zero prefix fields.

```bash
$ sudo ovs-vsctl -- --id=@ft create Flow_Table name=table0 prefixes=none -- set Bridge br-tss flow_tables:0=@ft
3cb44263-24da-44a7-aca9-71a7b7c182f5
```

The command prints the UUID of the new `Flow_Table` record. Confirm the column took the value:

```bash
$ sudo ovs-vsctl get Flow_Table table0 prefixes
[none]
```

The daemon logs the reconfiguration, naming the table and the fact that prefix lookup is now off. This INFO line is written only when a table is set to a non-default prefix configuration, so seeing it is itself confirmation that the `none` setting was applied:

```bash
$ sudo grep "br-tss table 0: Prefix lookup" /var/log/openvswitch/ovs-vswitchd.log
2026-07-06T12:04:56.348Z|00045|bridge|INFO|bridge br-tss table 0: Prefix lookup with: none.
```

Now run the exact same trace as the second trace in Step G, the packet whose source is 10.0.15.99:

```bash
$ sudo ovs-appctl ofproto/trace br-tss "in_port=1,eth_src=00:00:10:00:15:aa,eth_dst=00:00:10:00:15:02,dl_type=0x0800,nw_src=10.0.15.99,nw_dst=10.0.15.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:15:aa,dl_dst=00:00:10:00:15:02,nw_src=10.0.15.99,nw_dst=10.0.15.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-tss")
----------------
 0. ip,nw_dst=10.0.15.2, priority 250
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.15.99,nw_dst=10.0.15.2,nw_frag=no
Datapath actions: 3
```

Compare the `Megaflow:` line with Step G's second trace. The rule that won is the same, `ip,nw_dst=10.0.15.2, priority 250`, and the datapath action is the same. Only the source term changed: it was `nw_src=10.0.15.64/26` with the trie on, and it is now `nw_src=10.0.15.99`, the full exact address, with the trie off. Without the trie, ruling out the source subtable cost the walk every bit of the source address; with the trie, it cost only the 26 leading bits. That difference is the trie, isolated and measured.

Turn the trie back on so the rest of the lab runs against the default configuration. Removing the reference to the `Flow_Table` record restores the default, which is the tries on the source and destination fields:

```bash
$ sudo ovs-vsctl remove Bridge br-tss flow_tables 0
```

Restoring the default produces no log line, because the INFO message above is written only for non-default settings. To confirm the trie is back, re-run the same trace and check that the source term has returned to the `/26` prefix:

```bash
$ sudo ovs-appctl ofproto/trace br-tss "in_port=1,eth_src=00:00:10:00:15:aa,eth_dst=00:00:10:00:15:02,dl_type=0x0800,nw_src=10.0.15.99,nw_dst=10.0.15.2,nw_proto=1"
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.15.64/26,nw_dst=10.0.15.2,nw_frag=no
```

The source term is `nw_src=10.0.15.64/26` again, so the trie is back on. The `del-br` in the teardown below removes the bridge's reference to the `table0` record, and Open vSwitch garbage collects the now unreferenced `Flow_Table` record automatically, so no separate cleanup of it is needed.

---

## Confirm forwarding, then tear down

The rule set includes a NORMAL fallback at priority 0, so ordinary pings still forward while the specific rules sit above it. Confirm:

```bash
$ sudo ip netns exec h1 ping -c 2 -W 1 10.0.15.2
PING 10.0.15.2 (10.0.15.2) 56(84) bytes of data.
64 bytes from 10.0.15.2: icmp_seq=1 ttl=64 time=0.481 ms
64 bytes from 10.0.15.2: icmp_seq=2 ttl=64 time=0.041 ms

--- 10.0.15.2 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1021ms
rtt min/avg/max/mdev = 0.041/0.261/0.481/0.220 ms
```

Tear the topology down:

```bash
$ sudo ovs-vsctl del-br br-tss
$ sudo ip netns del h1
$ sudo ip netns del h2
$ sudo ip link del h1
$ sudo ip link del h2
```

Re-run the baseline commands to prove the machine is back to its starting state:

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

No output. The machine is clean.

---

## Summary: the algorithm in one page

A packet arrives and is parsed into a fixed structure, the parsed packet, with a slot for every possible field. That structure, not any rule, is the input to the lookup, the public entry point `classifier_lookup()` in `lib/classifier.c`, which calls the real body `classifier_lookup__()` in the same file.

The rules are grouped into subtables by shape. Every rule that examines the same set of fields shares one mask and lives in one subtable, which is a hash table. The number of subtables is the number of distinct shapes, which the dump reported as `8 rules in 4 subtables`.

The lookup walks the subtables in descending `max_priority` order, driven by the `PVECTOR_FOR_EACH_PRIORITY` loop inside `classifier_lookup__()`. For each subtable it applies that subtable's mask to the packet and hashes the significant fields in one fused step inside `flow_hash_in_minimask_range()` in `lib/classifier-private.h`, with the mask AND folded directly into the `hash_add64()` call at the core of that function's loop. The hash is a 32-bit number that selects a bucket; it is computed from field values folded in fixed positional order, so the same value in a different field yields a different number.

That hash lands the search on a candidate inside `find_match()` in `lib/classifier.c`, and an exact masked-field comparison made by `miniflow_and_mask_matches_flow()`, called from within `find_match()`, confirms it and guards against a hash collision. The rules were hashed once at install time: `classifier_replace()` in `lib/classifier.c` calls `minimatch_hash_range()` to compute the hash and then `cmap_insert()` to file the rule under it. `minimatch_hash_range()` is defined in `lib/classifier-private.h` right next to `flow_hash_in_minimask_range()`, and its doc comment states plainly that the two are built to agree, which is why a packet finds the rule you installed.

The walk keeps the best match so far in the `hard = match; hard_pri = hard->priority;` assignment inside `classifier_lookup__()`, and stops as soon as no remaining subtable's `max_priority` can beat it, then returns the winning rule from the `return hard ? hard->cls_rule : NULL;` statement that closes the same function. The two traces made that visible: a high early match gives a narrow megaflow, and a miss in the top subtables widens the megaflow to record every subtable the walk had to examine.

That is the whole trade TSS makes. Instead of comparing a packet against every rule, it does one hash probe per distinct mask, and it uses priority ordering to stop early. The cost per packet is the number of subtables walked, not the number of rules installed.

For the deeper structure this lab only touched, how the flows are organized inside a single subtable and how the subtables themselves are sorted and re-sorted, see Lab 16.
