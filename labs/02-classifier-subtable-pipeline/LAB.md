# Lab 14: The OVS Classifier -- Subtables, Megaflow Masks, and the Matching Pipeline

## Goal

Understand how the Open vSwitch classifier organizes OpenFlow rules into subtables, how a packet walks through those subtables during lookup, and why the resulting megaflow mask has exactly the fields and widths it does. Every concept in this lab has a measurable consequence you can observe directly with `ovs-ofctl dump-flows`, `ovs-appctl ofproto/trace`, and `ovs-appctl dpif/dump-flows`.

---

## Coming from Cisco: The Mental-Model Bridge

On a Cisco Catalyst or Nexus switch, packet lookup uses a Ternary Content-Addressable Memory (TCAM). A TCAM entry stores three things: a value, a mask, and an action. The switch compares an incoming packet against every TCAM entry in parallel using its mask, finds the highest-priority match, and executes the action. TCAM is expensive silicon, so Cisco engineers spend considerable effort reducing rule counts.

Open vSwitch faces the same problem in software. It must match packets against a set of OpenFlow rules, find the highest-priority match, and execute the action. It cannot afford to do a linear scan of every rule for every packet. Instead, OVS groups rules into classifier subtables so that each lookup is a single hash table operation.

| Cisco concept | OVS equivalent |
|---|---|
| TCAM entry | `cls_match` (one rule stored in a classifier subtable) |
| TCAM bank grouped by mask | `cls_subtable` (all rules with the same wildcard mask) |
| Full TCAM lookup across all banks | Tuple Space Search across all classifier subtables |
| Priority-based match selection | `hard_pri` tracking in `classifier_lookup__` |
| Forwarding table entry (FIB/CEF) | Megaflow (one entry in the datapath flow cache) |

OVS groups rules by mask at two different layers, and this lab works with both. The word "subtable" alone is ambiguous in OVS documentation, so this lab always qualifies it. One of the two layers lives in userspace; the other lives wherever the datapath backend lives, and on this lab's `system` datapath that is inside the Linux kernel module, where it is not literally called a "subtable" at all. Getting that distinction right is the single most important idea in this lab.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

The two layers are:

- **The OpenFlow classifier subtable** (`struct cls_subtable` in `lib/classifier-private.h`): lives in userspace `ovs-vswitchd`. Groups OpenFlow rules by their own mask. Used during upcalls to find the matching OpenFlow rule and build a megaflow. This is the layer concepts 1 through 6 describe, and it exists no matter which datapath backend you use.
- **The datapath mask grouping**: groups installed megaflows by their accumulated `wc` mask, on the fast path, so incoming packets match without reaching the OpenFlow classifier. Where this grouping physically lives, and what the OVS source calls it, depends entirely on the datapath backend. Concept 4 covers both backends and is explicit about which one this lab uses.

A note on the term "DPCLS." DPCLS stands for datapath classifier, and `struct dpcls_subtable` in `lib/dpif-netdev-private-dpcls.h` is a real structure in the OVS source. But it is the userspace datapath's implementation of the datapath mask grouping. It is instantiated only when a bridge uses `datapath_type=netdev`. This lab uses the default `datapath_type=system`, the Linux kernel datapath, which does not run `struct dpcls` in userspace at all. On the `system` datapath the same per-mask grouping exists, but it lives inside `openvswitch.ko` as a kernel `mask_array`, described in concept 4. For that reason this lab uses the neutral phrase "datapath mask grouping" or "kernel mask" for the fast-path layer, and reserves "DPCLS subtable" for the userspace `netdev` structure when it is named only as a source reference.

The key difference from a hardware TCAM: OVS discovers these mask groups dynamically. Every time you install an OpenFlow rule, OVS looks for an existing OpenFlow classifier subtable whose mask matches the rule's fields exactly. If one exists, the rule goes into that subtable. If not, OVS creates a new one. OpenFlow classifier subtables appear and disappear at runtime as rules are added and removed. Datapath mask groups appear and disappear as megaflows are installed and expire.

---

## Seven concepts you must understand before touching a single command

The terms wildcard, mask, OpenFlow classifier subtable, datapath mask grouping, Tuple Space Search, wildcard accumulator, and megaflow appear throughout this lab. If you encounter them without a foundation, the experiments look like magic. This section builds the seven concepts in dependency order: each one depends only on the ones before it.

### 1. Wildcard: a field a rule does not check

A wildcard is a packet header field that a rule ignores completely.

Consider these three OpenFlow rules:

```
priority=300, ip, nw_src=10.0.14.1  --> output:2
priority=200, ip, nw_dst=10.0.14.2  --> output:2
priority=100, ip                     --> drop
```

The priority-300 rule cares about two things: the EtherType must be 0x0800 (IPv4), and the source IP must be 10.0.14.1. It says nothing about destination IP, transport ports, MAC addresses, or any other field. Those unchecked fields are wildcarded. A packet from 10.0.14.1 to 1.2.3.4 and a packet from 10.0.14.1 to 5.6.7.8 are treated identically by this rule, because destination IP is wildcarded.

The priority-100 rule wildcards everything except EtherType. Any IPv4 packet, regardless of source, destination, protocol, or port, satisfies it.

Wildcard is not a special mode or feature. It is simply the absence of a field from a rule's match criteria.

### 2. Mask: the formal record of which fields a rule checks

A mask is a bit pattern that encodes, for a specific rule, which header fields are checked (bit = 1) and which are wildcarded (bit = 0). OVS stores masks internally as `struct minimask`, a compressed representation of a full 672-byte `struct flow`.

You never see the raw binary in normal output, but the mask is fully visible through its effect: every field a rule names in its match criteria has its corresponding bit set to 1 in the mask. Every field the rule does not name has its bit set to 0.

For the three rules above:

| Rule | Bits set to 1 in mask | Bits set to 0 (wildcarded) |
|---|---|---|
| priority=300, ip, nw_src=10.0.14.1 | eth_type, nw_src | nw_dst, tp_src, tp_dst, dl_src, dl_dst, ... |
| priority=200, ip, nw_dst=10.0.14.2 | eth_type, nw_dst | nw_src, tp_src, tp_dst, dl_src, dl_dst, ... |
| priority=100, ip | eth_type | everything else |

Each rule has its own mask. The three masks here are all different from each other.

During lookup, the mask is used as a filter: the classifier ANDs the packet's raw field values against the mask before hashing. Fields with bit = 0 are zeroed out and contribute nothing to the hash. Only the fields with bit = 1 matter.

### 3. Classifier subtable: a hash table for all OpenFlow rules sharing the same mask

OpenFlow rules with identical masks are stored together in a classifier subtable (`struct cls_subtable`). The grouping rule is exact: if two rules check the same set of fields with the same bit widths, they share a classifier subtable. If they differ in even one field, they get different masks and therefore different classifier subtables.

From the three rules above, OVS creates three classifier subtables:

```
Classifier subtable A  mask: {eth_type, nw_src}
    priority=300, ip, nw_src=10.0.14.1 --> output:2

Classifier subtable B  mask: {eth_type, nw_dst}
    priority=200, ip, nw_dst=10.0.14.2 --> output:2

Classifier subtable C  mask: {eth_type}
    priority=100, ip --> drop
```

Each classifier subtable is a hash table (`struct cmap` in OVS). The hash key for any rule inside the classifier subtable is the rule's field values with the mask applied. Only the bits the mask selects contribute to the key.

Lookup inside a single classifier subtable uses **staged hashing**, not a single hash. The OpenFlow classifier is initialized with three segment boundaries that divide `struct flow` into four regions: metadata/registers, L2 (starting at `dl_dst`), L3 (starting at `nw_src`), and L4 (starting at `nd_target`). Each classifier subtable records which segments its mask touches. For each such segment, the subtable maintains an intermediate `ccmap` index (`indices[]` in `struct cls_subtable`). The lookup proceeds through those segments in order:

1. For each segment that the subtable's mask covers, AND the packet's fields in that segment against the mask, hash the partial result, and check the segment's `ccmap`. If the segment's hash misses, the rest of the subtable is abandoned immediately. No further segments are examined.
2. Only if every intermediate segment check passes does the lookup proceed to the final `rules` cmap for the definitive hash match.

This staging is why the "Staged Lookup (Wildcard Optimization)" section of the comment documenting `struct classifier` in `lib/classifier.h` states: "Staged lookup does not reduce lookup time, and it may increase it, because it changes a single hash table lookup into multiple hash table lookups. It reduces un-wildcarding significantly in important use cases." The performance trade-off is deliberate: by detecting a miss at the earliest possible segment, OVS avoids folding later field bits into `wc`, which keeps megaflow masks narrow.

When a subtable is checked and every stage matches all the way to the final cmap (finding a rule), the full subtable mask is folded into `wc`. When a subtable is checked and a miss is detected at an intermediate stage, only the fields from the segments processed before the miss are folded into `wc`. The fields in later segments are not examined and do not appear in `wc`. Concept 6 explains `wc` in detail.

The result is O(1) per segment checked, and at most one definitive cmap lookup per subtable. One hundred rules sharing the same mask cost the same lookup work as one rule.

The Cisco analogy is a TCAM bank: a group of entries that share a common mask. Classifier subtables are the software equivalent, but they are created and destroyed dynamically as rules are added and removed.

The datapath mask grouping is the same structural idea applied to megaflows instead of OpenFlow rules. It runs on the fast path rather than during upcalls, but it groups by mask in the same Tuple Space Search sense. Concept 4 defines it precisely, names what each datapath backend calls it, and explains why this lab can only observe it one specific way.

### 4. Datapath mask grouping: one mask group per distinct megaflow mask

When a megaflow is installed on the fast path, the datapath stores it in a group of megaflows that all share the same mask, in exactly the same way that an OpenFlow classifier subtable groups OpenFlow rules by mask. Every megaflow derived from the same set of fields, meaning every entry whose mask is identical bit-for-bit, lives in the same mask group. The fast path walks one group per distinct mask, ANDs the packet against that mask, hashes, and looks up. This is Tuple Space Search again, this time over megaflows rather than OpenFlow rules.

What this grouping is named, and where it physically lives, depends entirely on the datapath backend. OVS has two backends, selected per bridge by the `datapath_type` setting. They share no fast-path code.

The `system` datapath (`datapath_type=system`, the default) uses `openvswitch.ko`, a Linux kernel module. Its userspace control side is in `lib/dpif-netlink.c`, which defines the `dpif_netlink_class` structure with the type string `"system"`. When `ovs-vswitchd` installs a megaflow here, it sends an `OVS_FLOW_CMD_NEW` Netlink message to `openvswitch.ko` via the `nl_transact_multiple()` call inside `dpif_netlink_operate__()`. The megaflow is then stored inside the kernel module, in kernel space. The mask grouping that matches subsequent packets also lives in kernel space. The kernel does not call these groups "DPCLS subtables." It keeps a `struct mask_array` (in `datapath/flow_table.h`) whose `masks[]` entries are `struct sw_flow_mask` (in `datapath/flow.h`), one element per distinct mask. Each installed flow points at the `sw_flow_mask` it belongs to. The userspace `struct dpcls_subtable` code is not involved at all. **This is the datapath this lab uses.** The topology block says "type: system / kernel datapath."

The `netdev` datapath (`datapath_type=netdev`) uses no kernel module for packet forwarding. Its implementation is entirely in `lib/dpif-netdev.c`, which defines the `dpif_netdev_class` structure with the type string `"netdev"`. When a megaflow is installed there, `dp_netdev_flow_add()` allocates a `struct dp_netdev_flow`, and before returning that same function inserts the new flow's embedded `dpcls_rule` into a `struct dpcls_subtable` with a call to `dpcls_insert()`. Everything lives in userspace heap memory inside the `ovs-vswitchd` process. No Netlink, no kernel crossing. `struct dpcls_subtable` in `lib/dpif-netdev-private-dpcls.h` is the per-mask group for this path, and it is where the name DPCLS subtable comes from. This datapath is used primarily for DPDK workloads. **This lab never uses it.** It is named here only so the source reference is unambiguous.

The practical consequence for this lab is direct. The userspace `struct dpcls_subtable` is never created when the bridge uses `datapath_type=system`. Any attempt to inspect live `dpcls_subtable` instances on a `system` bridge finds nothing, because none exist. The grouping is real, but it is a kernel `sw_flow_mask` array, reachable from userspace only through the statistics the kernel chooses to export. Concept 4 is the reason Act 7 reads the mask grouping with `ovs-dpctl show -s` rather than by trying to dump userspace DPCLS structures.

To make the comparison concrete, consider what happens after three separate upcalls produce three megaflows with three different masks:

```
Megaflow 1  mask: {eth_type, nw_src}     action: output:2
Megaflow 2  mask: {eth_type, nw_dst}     action: output:2
Megaflow 3  mask: {eth_type}             action: drop
```

In both datapath backends, the logical grouping is the same:

```
mask group X  mask: {eth_type, nw_src}
    Megaflow 1

mask group Y  mask: {eth_type, nw_dst}
    Megaflow 2

mask group Z  mask: {eth_type}
    Megaflow 3
```

On the `system` datapath these are three `sw_flow_mask` entries inside `openvswitch.ko` in kernel space. On the `netdev` datapath they would be three `struct dpcls_subtable` instances in userspace heap. The logical structure is identical; the name and the address space differ.

The lookup procedure inside a single mask group is the same masked hash as inside an OpenFlow classifier subtable: AND the packet's fields against the mask, hash the result, look up the hash. One O(1) operation per mask group regardless of how many megaflows it contains.

Where the two layers differ:

| Property | OpenFlow classifier subtable (`struct cls_subtable`) | Datapath mask group |
|---|---|---|
| What it holds | OpenFlow rules (`struct cls_match`) | Installed megaflows |
| Which layer owns it | OpenFlow classifier (`struct classifier`) | The datapath fast path |
| Where it lives | Userspace `ovs-vswitchd` (always) | Kernel `sw_flow_mask` array inside `openvswitch.ko` (`system` datapath, this lab) or userspace `struct dpcls_subtable` (`netdev` datapath) |
| When it is consulted | During an upcall, to find the matching OpenFlow rule | On every packet that misses the fast-path caches, before any upcall |
| What a miss triggers | No higher-priority match found; the flow is unmatched | Upcall to `ovs-vswitchd`, which runs TSS over OpenFlow classifier subtables |
| How you observe it on this lab | Inferred from `ofproto/trace` and `ovs-ofctl dump-flows` | Count read from `ovs-dpctl show -s` as `masks: total:N` |
| Source reference | `struct cls_subtable` in `lib/classifier-private.h` | `struct sw_flow_mask` in `datapath/flow.h` and `struct mask_array` in `datapath/flow_table.h` (`system` path); `struct dpcls_subtable` in `lib/dpif-netdev-private-dpcls.h` (`netdev` path) |

Both layers shrink when their contents are removed. OpenFlow classifier subtables vanish when the last OpenFlow rule sharing their mask is deleted. Datapath mask groups vanish when the last megaflow sharing their mask ages out or is explicitly flushed, which is exactly what `masks: total:N` falling back toward zero shows you in Act 7.

### 5. Tuple Space Search: walking subtables to find the highest-priority match

One classifier subtable lookup answers the question: "Does this packet match any rule in this classifier subtable?" But the OpenFlow classifier contains many classifier subtables, and a packet could match rules in several of them simultaneously. Tuple Space Search (TSS) is the algorithm OVS uses to find the single highest-priority matching rule across all classifier subtables.

The name comes from a 1999 academic paper by Srinivasan, Suri, and Varghese. A "tuple" in that paper means a particular combination of fields being matched, which is exactly what OVS calls a mask. Searching across all tuples is therefore Tuple Space Search.

TSS is also used on the fast path to walk the datapath mask groups and find a matching megaflow, but that is a separate implementation living in the datapath rather than in the OpenFlow classifier. The reading-the-source act at the end of this lab covers both. For now, TSS here refers to the OpenFlow classifier implementation in `classifier_lookup__()` in `lib/classifier.c`.

The algorithm:

1. Sort the classifier subtables in descending order of their highest-priority rule (`max_priority`). OVS maintains this sorted order in the `struct pvector subtables` field inside `struct classifier`.
2. Walk the sorted list from highest `max_priority` to lowest.
3. For each classifier subtable, perform the three-step masked hash lookup.
4. If a match is found, compare its priority against the current best match (`hard_pri`). If higher, update `hard_pri` and record the new match.
5. Before checking the next classifier subtable, compare its `max_priority` against `hard_pri`. If `max_priority` is less than or equal to `hard_pri`, stop walking. No remaining classifier subtable can produce a higher-priority match than what has already been found.
6. Return the best match.

Tracing the algorithm for a packet from 10.0.14.1 to 10.0.14.2, against the three classifier subtables above:

```
hard_pri = -1 (no match yet)

Check classifier subtable A (max_priority=300, mask: eth_type + nw_src)
    Masked key: eth_type=0x0800, nw_src=10.0.14.1, everything else zeroed
    Hash lookup: FOUND priority=300 rule
    hard_pri = 300

Next classifier subtable: B (max_priority=200)
    200 <= hard_pri (300)  --> STOP

Result: priority=300 rule wins, output:2
```

Tracing the same algorithm for a packet from 10.0.14.99 (no nw_src rule applies):

```
hard_pri = -1

Check classifier subtable A (max_priority=300, mask: eth_type + nw_src)
    Masked key: eth_type=0x0800, nw_src=10.0.14.99, everything else zeroed
    Hash lookup: NOT FOUND (no rule with nw_src=10.0.14.99)

Check classifier subtable B (max_priority=200, mask: eth_type + nw_dst)
    200 > hard_pri (-1)  --> continue
    Masked key: eth_type=0x0800, nw_dst=10.0.14.2, everything else zeroed
    Hash lookup: FOUND priority=200 rule
    hard_pri = 200

Next classifier subtable: C (max_priority=100)
    100 <= hard_pri (200)  --> STOP

Result: priority=200 rule wins, output:2
```

The early-stop condition is the most important performance property of TSS. When the highest-priority rule matches, the search terminates immediately and all lower-priority classifier subtables are skipped entirely. Well-designed rule sets place the most common traffic into the highest-priority classifier subtable so that most packets stop on the first check.

### 6. The wildcard accumulator: how the lookup remembers what it checked

As TSS walks classifier subtables, it keeps a running record of which header fields it consulted. In OVS this record is a `struct flow_wildcards` parameter named `wc`, passed into `classifier_lookup__`. There are three distinct cases that determine what gets folded into `wc`:

**Case 1: subtable is not visited (early-stop condition).** `PVECTOR_FOR_EACH_PRIORITY` stops iterating once the next subtable's `max_priority` falls below `hard_pri + 1`. Subtables below this threshold are never passed to `find_match_wc` at all. Their fields never touch `wc`.

**Case 2: subtable is visited, hash match found at every stage.** `find_match_wc` calls `flow_wildcards_fold_minimask(wc, &subtable->mask)`, which ORs the full subtable mask into `wc`. Every field the subtable's mask covers is recorded as consulted.

**Case 3: subtable is visited, miss detected at an intermediate stage.** Staged lookup tracks in `stages_map` only the segment maps that were actually processed before the miss. `find_match_wc` calls `flow_wildcards_fold_minimask_in_map(wc, &subtable->mask, stages_map)`, which ORs only the fields in `stages_map` into `wc`. Fields in segments that were never reached are not folded in. This is the mechanism behind narrow megaflow masks: a miss detected early in the staged sequence produces a narrower `wc` than a miss detected only at the final hash.

The prefix trie (`check_tries`) is a further narrowing within a stage: instead of folding in the full IP field bits, it computes the minimum prefix boundary and sets only those bits in `wc`, producing a `/N` prefix mask rather than a full exact-match mask. Both staged lookup and the prefix trie narrow `wc` through completely separate code paths, and both contribute to the final megaflow mask.

After the walk completes, `wc` contains the union of all fields that were actually examined across all visited subtables, subject to the stage-boundary truncation described above. Fields that no visited subtable examined remain wildcarded in the megaflow.

### 7. The megaflow: how the accumulator becomes a fast-path cache entry

After TSS finds the winning rule and fills in `wc`, OVS derives a megaflow from `wc` and installs it in the kernel datapath. The megaflow is a cache entry of the form:

```
IF   packet fields match these specific values (for the fields in wc)
AND  all other fields are ignored (because they are not in wc)
THEN execute this action
```

A megaflow is a single wildcarded entry that covers a whole class of packets at once. The mask of the megaflow is exactly `wc`. The action is the winning rule's action.

The consequence is that the megaflow mask reflects what the classifier was asked to check, not what was in the packet. Packet content is irrelevant to mask shape. Rule content is everything.

Same packet, different rule sets, different megaflows:

- If the winning rule is `priority=300, ip, nw_src=10.0.14.1`, TSS consulted eth_type and nw_src. Megaflow mask: `{eth_type, nw_src}`. All future packets from 10.0.14.1 on this port hit the megaflow without an upcall, regardless of their destination or protocol.
- If the winning rule is `priority=300, ip` (no nw_src condition), TSS consulted only eth_type. Megaflow mask: `{eth_type}`. All future IPv4 packets on this port hit the megaflow, regardless of source, destination, or protocol.

Once a megaflow is installed in the kernel datapath, packets that match it are processed entirely in the kernel. They never reach the OpenFlow classifier, never trigger TSS over OpenFlow classifier subtables, and never walk any OpenFlow classifier subtable. Instead, the kernel runs its own TSS over its own mask groups (the `sw_flow_mask` array described in concept 4) to find the matching megaflow. The seven-concept path described above (rules to masks to OpenFlow classifier subtables to datapath mask groups to TSS to wc accumulator to megaflow) runs exactly once per new flow class. Every subsequent packet in that class is handled in the kernel at line rate.

---

```topology
                    Phase 14: Classifier Subtable Pipeline Lab

                    ========== br-cls ==========
                    bridge br-cls (type: system / kernel datapath)
                    +----------------------------------+
                    |                                  |
                    | Port h1 (ofport=1, dpif port=2)  |
                    | Port h2 (ofport=2, dpif port=3)  |
                    | Port br-cls (ofport=65534, internal) |
                    +----+-----------------------+------+
                         |                       |
                    veth h1                   veth h2
                         |                       |
                    veth h1-eth0            veth h2-eth0
                         |                       |
                       ns-h1                  ns-h2
                    10.0.14.1              10.0.14.2
                  MAC: 00:00:10:00:14:01  MAC: 00:00:10:00:14:02
                  (static ARP pre-seeded) (static ARP pre-seeded)
```

---

## Data structures you will observe (source code guide)

Before running any commands, read the three structures that govern everything in this lab. These are in the OVS source tree described above.

### struct classifier (lib/classifier.h)

```c
struct classifier {
    int n_rules;                    /* Total number of rules. */
    uint8_t n_flow_segments;
    uint8_t flow_segments[CLS_MAX_INDICES]; /* Flow segment boundaries to use
                                             * for staged lookup. */
    struct cmap subtables_map;      /* Contains "struct cls_subtable"s.  */
    struct pvector subtables;
    struct cmap partitions;         /* Contains "struct cls_partition"s. */
    struct cls_trie tries[CLS_MAX_TRIES]; /* Prefix tries. */
    unsigned int n_tries;
    bool publish;                   /* Make changes visible to lookups? */
};
```

One `struct classifier` lives inside every OVS bridge. The `subtables` field is a priority-sorted vector of pointers to classifier subtables. The `tries[]` array can hold up to three prefix tries (`CLS_MAX_TRIES = 3`), but OVS initializes OpenFlow table classifiers with exactly two default prefix fields: `MFF_IPV4_DST` and `MFF_IPV4_SRC` (set in `ofproto/ofproto.c` via `classifier_set_prefix_fields`). Two tries are therefore active in a normal bridge: one for `nw_dst` and one for `nw_src`. Prefix tries are what produce clean `/N` prefix masks in megaflows instead of arbitrary bit patterns.

### struct cls_subtable (lib/classifier-private.h)

```c
struct cls_subtable {
    struct cmap_node cmap_node;    /* Within classifier's 'subtables_map'. */

    /* These fields are only used by writers. */
    int max_priority;              /* Max priority of any rule in subtable. */
    unsigned int max_count;        /* Count of max_priority rules. */

    /* Accessed by iterators. */
    struct rculist rules_list;              /* Unordered. */

    /* These fields are accessed by readers who care about wildcarding. */
    const uint8_t n_indices;                   /* How many indices to use. */
    const struct flowmap index_maps[CLS_MAX_INDICES + 1]; /* Stage maps. */
    unsigned int trie_plen[CLS_MAX_TRIES];  /* Trie prefix length in 'mask'
                                             * (runtime configurable). */
    const int ports_mask_len;
    struct ccmap indices[CLS_MAX_INDICES];  /* Staged lookup indices. */
    rcu_trie_ptr ports_trie;                /* NULL if none. */

    /* These fields are accessed by all readers. */
    struct cmap rules;                      /* Contains 'cls_match'es. */
    const struct minimask mask;             /* Wildcards for fields. */
    /* 'mask' must be the last field. */
};
```

Every classifier subtable has exactly one `mask`. All rules in the classifier subtable match on the same set of fields with the same bit widths. The `rules` cmap is a hash table keyed by a packet's field values ANDed with the mask. The `trie_plen[]` array records how many prefix bits each IP trie covers for this classifier subtable, which controls how tightly the classifier wildcards IP addresses in megaflows.

### struct cls_match (lib/classifier-private.h)

```c
struct cls_match {
    OVSRCU_TYPE(struct cls_match *) next; /* Equal, lower-priority matches. */
    OVSRCU_TYPE(struct cls_conjunction_set *) conj_set;
    const int priority;         /* Larger numbers are higher priorities. */
    struct cmap_node cmap_node; /* Within struct cls_subtable 'rules'. */
    struct versions versions;
    const struct cls_rule *cls_rule;
    const struct miniflow flow; /* Matching rule. Mask is in the subtable. */
    /* 'flow' must be the last field. */
};
```

Each installed OpenFlow rule becomes one `cls_match` inside a classifier subtable. The `flow` field stores only the values for the fields the classifier subtable's mask selects -- all other fields are omitted. The `next` pointer chains together multiple rules with the same field values but different priorities; the `priority` field is used to resolve ties.

### struct miniflow (lib/flow.h)

```c
struct miniflow {
    struct flowmap map;
    /* Followed by:
     *     uint64_t values[n];
     * where 'n' is miniflow_n_values(miniflow). */
};
```

A full `struct flow` occupies 672 bytes and stores every packet header field OVS understands. `FLOW_U64S` is defined as `sizeof(struct flow) / sizeof(uint64_t)`, which equals 84 at v2.17.9. A `struct miniflow` is a compressed version: a bitmap (`map`) marks which 64-bit units are present, and only the values for present units are stored immediately after the struct in memory. A rule matching only `nw_src` stores one 64-bit value rather than 672 bytes. This compression is why OVS can hold tens of thousands of flows without excessive memory pressure.

### struct flowmap (lib/flow.h)

```c
struct flowmap {
    map_t bits[FLOWMAP_UNITS];
};
```

The flowmap is the bitmap inside each miniflow. Each bit corresponds to one 64-bit unit of the full flow. Setting a bit means "this unit's value is present in the miniflow values array." Clearing a bit means "this field is wildcarded and not stored." When OVS computes a megaflow mask, it records which flowmap bits were consulted during classifier lookup and only those bits appear in the installed datapath flow.

---

## The Tuple Space Search algorithm

When a packet arrives and misses the fast-path caches (EMC, SMC), OVS calls `classifier_lookup__()` in `lib/classifier.c`. This function implements Tuple Space Search over classifier subtables:

1. Walk the `subtables` priority vector from highest priority to lowest.
2. For each classifier subtable, AND the packet's fields with the classifier subtable's mask to form a search key.
3. Hash the search key and look it up in the classifier subtable's `rules` cmap.
4. If found, compare the result's priority against the current best match (`hard_pri`).
5. Stop walking when remaining classifier subtables have a `max_priority` lower than `hard_pri`: a lower-priority classifier subtable cannot possibly improve the result.

The function signature is:

```c
classifier_lookup__(const struct classifier *cls, ovs_version_t version,
                    struct flow *flow, struct flow_wildcards *wc,
                    bool allow_conjunctive_matches)
```

The `wc` (wildcard) parameter is a `struct flow_wildcards` that `classifier_lookup__` fills in as it runs. Every field the lookup consults -- whether it found a match or not -- gets its bit set in `wc`. After the lookup returns, the calling code uses `wc` to decide which fields to include in the megaflow mask. Fields that were never consulted (because no classifier subtable cared about them) remain wildcarded in the megaflow.

---

## Act 1: Build the topology

Before creating any bridges or namespaces, confirm the starting state of the machine:

```bash
$ ip netns list

$ ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"

$ ip link show type openvswitch
```

No namespaces exist. The OVS database is empty except for the version entry. No OVS-type kernel interfaces exist.

Now build the topology:

```bash
$ ovs-vsctl add-br br-cls
$ ip netns add h1
$ ip link add h1-eth0 type veth peer name h1
$ ip link set h1-eth0 netns h1
$ ip netns exec h1 ip link set dev h1-eth0 address 00:00:10:00:14:01
$ ip link set h1 up
$ ip netns exec h1 ip link set lo up
$ ip netns exec h1 ip link set h1-eth0 up
$ ip netns exec h1 sysctl -qw net.ipv6.conf.h1-eth0.disable_ipv6=1
$ ip netns exec h1 ip addr add 10.0.14.1/24 dev h1-eth0
$ ovs-vsctl add-port br-cls h1 -- set Interface h1 ofport_request=1
$ ip netns add h2
$ ip link add h2-eth0 type veth peer name h2
$ ip link set h2-eth0 netns h2
$ ip netns exec h2 ip link set dev h2-eth0 address 00:00:10:00:14:02
$ ip link set h2 up
$ ip netns exec h2 ip link set lo up
$ ip netns exec h2 ip link set h2-eth0 up
$ ip netns exec h2 sysctl -qw net.ipv6.conf.h2-eth0.disable_ipv6=1
$ ip netns exec h2 ip addr add 10.0.14.2/24 dev h2-eth0
$ ovs-vsctl add-port br-cls h2 -- set Interface h2 ofport_request=2
```

Install static ARP entries so that no ARP traffic contaminates the experiments:

```bash
$ ip netns exec h1 ip neigh replace 10.0.14.2 lladdr 00:00:10:00:14:02 dev h1-eth0
$ ip netns exec h2 ip neigh replace 10.0.14.1 lladdr 00:00:10:00:14:01 dev h2-eth0
```

Verify the bridge and port assignments:

```bash
$ ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    Bridge br-cls
        Port h2
            Interface h2
        Port h1
            Interface h1
        Port br-cls
            Interface br-cls
                type: internal
    ovs_version: "2.17.9"

$ ovs-appctl dpif/show
system@ovs-system: hit:0 missed:0
  br-cls:
    br-cls 65534/1: (internal)
    h1 1/2: (system)
    h2 2/3: (system)
```

The `dpif/show` output encodes two port numbers separated by a slash: OpenFlow port number (ofport) and kernel datapath port number (dpif port). So `h1 1/2` means h1 is ofport 1 and dpif port 2. The ofport is what OpenFlow rules use (`in_port=1`, `output:2`). The dpif port is what appears in raw kernel datapath flow entries (`in_port(2)`, `actions:3`). These two numbering systems are independent. Every raw kernel flow entry you see later in `dpif/dump-flows` uses dpif port numbers, not OpenFlow port numbers.

Verify h1 can reach h2:

```bash
$ ip netns exec h1 ping -c 2 -W 1 10.0.14.2
PING 10.0.14.2 (10.0.14.2) 56(84) bytes of data.
64 bytes from 10.0.14.2: icmp_seq=1 ttl=64 time=0.531 ms
64 bytes from 10.0.14.2: icmp_seq=2 ttl=64 time=0.051 ms

--- 10.0.14.2 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1006ms
rtt min/avg/max/mdev = 0.051/0.291/0.531/0.240 ms
```

---

## Act 2: Install rules with distinct masks and observe the OpenFlow table

Delete any existing flows (the default NORMAL flow from the verification ping), then install three rules. Each rule matches on a different subset of fields, which means each produces a different mask and therefore lands in a different classifier subtable:

```bash
$ ovs-ofctl del-flows br-cls
$ ovs-dpctl del-flows

$ ovs-ofctl add-flow br-cls "priority=300,ip,nw_src=10.0.14.1,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=200,ip,nw_dst=10.0.14.2,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=100,ip,actions=drop"

$ ovs-ofctl dump-flows br-cls --no-names
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.022s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=300,ip,nw_src=10.0.14.1 actions=output:2
 cookie=0x0, duration=0.015s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,nw_dst=10.0.14.2 actions=output:2
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=drop
```

The `--no-names` flag prevents `ovs-ofctl` from substituting interface names for port numbers. Without it, `output:2` would appear as `output:"h2"` on a terminal, which obscures the numeric port values that OpenFlow rules and datapath entries both use.

Three rules are now installed, but they live in three separate classifier subtables because their masks differ:

- Priority 300 matches `ip` (eth_type=0x0800) and `nw_src` (IPv4 source address). The mask includes the eth_type and nw_src bits.
- Priority 200 matches `ip` and `nw_dst` (IPv4 destination address). The mask includes eth_type and nw_dst bits.
- Priority 100 matches only `ip`. The mask includes only the eth_type bit.

These three masks are all different, so OVS creates three separate classifier subtables, one for each mask. Each classifier subtable is a hash table whose keys are derived by ANDing packet field values with that classifier subtable's mask.

### What Tuple Space Search does with these three classifier subtables

When a packet arrives and misses the fast-path caches, OVS walks the three classifier subtables in priority order (highest first):

1. Apply the priority-300 classifier subtable's mask to the packet and hash the result. Check the classifier subtable's hash table. If this classifier subtable holds a rule that matches (nw_src equals the packet's source IP), that is the tentative best match.
2. Apply the priority-200 classifier subtable's mask and hash. Check for a match.
3. Apply the priority-100 classifier subtable's mask and hash. Check for a match.

The walk stops when the remaining classifier subtables have a `max_priority` lower than the best match found so far. The `PVECTOR_FOR_EACH_PRIORITY` loop that implements this cutoff, inside `classifier_lookup__()` in `lib/classifier.c`, reads:

```c
PVECTOR_FOR_EACH_PRIORITY (subtable, hard_pri + 1, 2, sizeof *subtable,
                           &cls->subtables) {
```

The second argument to `PVECTOR_FOR_EACH_PRIORITY` is `hard_pri + 1`. This is the minimum priority a classifier subtable must have to be worth checking. Once a definite match at priority 300 is found, `hard_pri` becomes 300, and classifier subtables with `max_priority` at or below 300 are skipped. The priority-200 and priority-100 classifier subtables are skipped because they cannot produce a higher-priority result.

---

## Act 3: Trace a packet through the classifier and read the megaflow

Simulate an ICMP packet from h1 (10.0.14.1) to h2 (10.0.14.2) using `ofproto/trace`. This tool asks the classifier to perform a full lookup for an imaginary packet without sending any real traffic:

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip,nw_src=10.0.14.1, priority 300
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.14.1,nw_frag=no
Datapath actions: 3
```

Read this output field by field:

**Flow**: The reconstructed packet used for the lookup. OVS expands the abbreviated trace input into a complete set of header fields. Fields not specified in the input (nw_tos, nw_ecn, nw_ttl, etc.) are set to zero.

**bridge("br-cls") section**: The rule that won the lookup. Rule `0` at `priority 300` matched because `nw_src=10.0.14.1` in the packet equals the rule's `nw_src=10.0.14.1` condition.

**Megaflow**: The wildcarded entry that would be installed in the kernel datapath fast path if this were a real packet. Read each field:

- `recirc_id=0`: The recirculation ID must be zero. This is always checked by OVS for fresh packets.
- `eth`: Ethernet type must be present (the packet must have an Ethernet header).
- `ip`: The eth_type field must equal 0x0800 (IPv4). This comes from the `ip` keyword in the winning rule.
- `in_port=1`: The ingress port must be OpenFlow port 1 (h1). OVS always includes in_port.
- `nw_src=10.0.14.1`: The source IP must be exactly 10.0.14.1. This comes from the `nw_src=10.0.14.1` field in the winning priority-300 rule. The classifier consulted this field during lookup, so it appears in the mask.
- `nw_frag=no`: OVS checks the fragment flag on all IP packets as an internal safety requirement.

Fields that do NOT appear in the megaflow are wildcarded. In particular, `nw_dst` is completely absent. This is because the priority-300 rule -- the one that won -- does not check `nw_dst`. The classifier never looked at the destination IP during the lookup for this packet, so it has no information to include in the mask. Any future packet from 10.0.14.1 on port 1, regardless of destination IP, will hit this megaflow without going through the classifier again.

Now trace a packet from a different source. This one will not match the priority-300 rule, forcing the lookup to continue to priority-200:

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.99,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.99,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip,nw_dst=10.0.14.2, priority 200
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.14.64/26,nw_dst=10.0.14.2,nw_frag=no
Datapath actions: 3
```

This time the megaflow includes both `nw_src` and `nw_dst`. Because the lookup had to check the priority-300 classifier subtable first (and found no match there), it consulted the `nw_src` field. Then it continued to the priority-200 classifier subtable, which matched on `nw_dst`. Both fields were consulted, so both appear in the megaflow.

But notice `nw_src=10.0.14.64/26` rather than `nw_src=10.0.14.99`. The prefix trie for `nw_src` (inside the priority-300 classifier subtable) determined that it needs to check down to bit 26 of the source IP to distinguish 10.0.14.99 from 10.0.14.1. The `/26` block (10.0.14.64 to 10.0.14.127) does not contain 10.0.14.1, so the trie can confirm this entire block will miss the priority-300 rule. The megaflow mask for `nw_src` is therefore `/26`, meaning all future packets from any address in 10.0.14.64/26 will also miss the priority-300 rule and fall through to priority-200 without an upcall.

Now trace a packet that matches neither the source-IP nor destination-IP rules:

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.99,nw_dst=10.0.14.99,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.99,nw_dst=10.0.14.99,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip, priority 100
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.14.64/26,nw_dst=10.0.14.64/26,nw_frag=no
Datapath actions: drop
```

The classifier walked all three classifier subtables. It checked `nw_src` against the priority-300 classifier subtable (no match), checked `nw_dst` against the priority-200 classifier subtable (no match), then matched the priority-100 catchall. The megaflow now has a prefix mask on `nw_dst` as well, because the trie needed to verify that 10.0.14.99 falls outside the exact address 10.0.14.2.

---

## Act 4: Priority ordering -- a lower-priority rule cannot steal a match

Add a fourth rule at priority=50 that looks more specific than the priority-300 rule (it matches both source and destination IP), but has lower priority:

```bash
$ ovs-ofctl add-flow br-cls "priority=50,ip,nw_src=10.0.14.1,nw_dst=10.0.14.2,actions=drop"

$ ovs-ofctl dump-flows br-cls --no-names
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=22.652s, table=0, n_packets=0, n_bytes=0, idle_age=22, priority=300,ip,nw_src=10.0.14.1 actions=output:2
 cookie=0x0, duration=22.645s, table=0, n_packets=0, n_bytes=0, idle_age=22, priority=200,ip,nw_dst=10.0.14.2 actions=output:2
 cookie=0x0, duration=22.637s, table=0, n_packets=0, n_bytes=0, idle_age=22, priority=100,ip actions=drop
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=50,ip,nw_src=10.0.14.1,nw_dst=10.0.14.2 actions=drop
```

Trace the same h1-to-h2 ICMP packet again:

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip,nw_src=10.0.14.1, priority 300
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.14.1,nw_frag=no
Datapath actions: 3
```

The priority-50 rule did not win, even though it matches both `nw_src` and `nw_dst`. In OVS, rule selection is always by priority, not by specificity. The priority-300 rule wins because 300 is greater than 50, full stop. The Tuple Space Search finds the priority-300 match first and records it as `hard_pri = 300`. It then skips all classifier subtables whose `max_priority` is 300 or below. The priority-50 classifier subtable is never consulted.

This behavior matches how standard OpenFlow works and how a Cisco router handles ACL entries: the first matching entry in priority order wins.

---

## Act 5: Wildcard expansion -- removing a field widens the megaflow

The current priority-300 rule checks `nw_src=10.0.14.1`. The megaflow it produces includes `nw_src` in its mask. Watch what happens when you replace that rule with one that no longer checks the source IP:

```bash
$ ovs-ofctl del-flows br-cls
$ ovs-dpctl del-flows

$ ovs-ofctl add-flow br-cls "priority=300,ip,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=200,ip,nw_dst=10.0.14.2,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=100,ip,actions=drop"

$ ovs-ofctl dump-flows br-cls --no-names
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.023s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=300,ip actions=output:2
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=drop
 cookie=0x0, duration=0.015s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,nw_dst=10.0.14.2 actions=output:2
```

Now trace the same packet:

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip, priority 300
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
```

The megaflow no longer contains `nw_src` or `nw_dst`. The only conditions are `eth`, `ip`, `in_port=1`, and `nw_frag=no`.

The reason is mechanical: the priority-300 rule now matches on nothing except `ip` (eth_type=0x0800). The priority-300 classifier subtable's mask contains only the eth_type bit. When the classifier checks this classifier subtable, it ANDs the packet's fields with that mask and finds a match immediately. It never looks at `nw_src` or `nw_dst`. The `wc` wildcard accumulator never gets those bits set. Therefore, those fields do not appear in the megaflow.

This single megaflow now covers all IP traffic on in_port=1, regardless of source IP, destination IP, IP protocol, transport ports, or any other layer-3 or layer-4 field. Every future IP packet from h1 will hit this datapath entry without requiring an upcall.

This demonstrates the most important rule about megaflow masks: the mask reflects what the classifier was asked to check, not what was in the packet. Rules drive mask shape. Packet content is irrelevant.

---

## Act 6: Port-number rules and bitmask partitioning

Reset the flow table and install two rules that differ only in UDP destination port:

```bash
$ ovs-ofctl del-flows br-cls
$ ovs-dpctl del-flows

$ ovs-ofctl add-flow br-cls "priority=200,udp,tp_dst=53,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=100,udp,actions=drop"

$ ovs-ofctl dump-flows br-cls --no-names
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.014s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,udp,tp_dst=53 actions=output:2
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp actions=drop
```

### Case A: Packet matching the specific rule (port 53)

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_proto=17,udp_src=12345,udp_dst=53"
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=12345,tp_dst=53

bridge("br-cls")
----------------
 0. udp,tp_dst=53, priority 200
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_frag=no,tp_dst=53
Datapath actions: 3
```

The packet matched the priority-200 rule on the first classifier subtable check. The mask includes `tp_dst` because that classifier subtable's mask contains the transport destination port bit. The megaflow shows `tp_dst=53` with no mask suffix, meaning the destination port must be exactly 53. Any future UDP packet on port 53 from port 1 will hit this megaflow instantly.

### Case B: Packet not matching the specific rule (port 9999)

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_proto=17,udp_src=12345,udp_dst=9999"
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=12345,tp_dst=9999

bridge("br-cls")
----------------
 0. udp, priority 100
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_frag=no,tp_dst=0x2000/0xe000
Datapath actions: drop
```

The packet missed the priority-200 classifier subtable and matched the priority-100 drop rule. The megaflow shows `tp_dst=0x2000/0xe000`.

Port 9999 in hex is 0x270f. Port 53 in hex is 0x0035. To determine a mask that covers 9999 but not 53, OVS applies bitmask partitioning: find the most-significant bit where 9999 and 53 differ, then set the mask to cover all bits from the MSB down to that position.

9999  = 0010 0111 0000 1111
53    = 0000 0000 0011 0101

The highest bit that differs is bit 13 (counting from 0 on the right). The mask covers bits 15, 14, and 13:

mask  = 1110 0000 0000 0000 = 0xe000

Port 9999 ANDed with 0xe000 is 0x2000. The megaflow entry is `tp_dst=0x2000/0xe000`, meaning "destination port must have bits 15-13 equal to 0x2000." Any UDP port in the range 0x2000 to 0x3fff (8192 to 16383) produces the same masked value and will match this megaflow without an upcall. Port 53 has bits 15-13 equal to 0x0000, so it does not match this megaflow, meaning future port-53 packets will still correctly find the priority-200 rule.

### Case C: Packet on a port very close to 53 (port 54)

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_proto=17,udp_src=12345,udp_dst=54"
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=12345,tp_dst=54

bridge("br-cls")
----------------
 0. udp, priority 100
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_frag=no,tp_dst=0x36/0xfffe
Datapath actions: drop
```

Port 54 is 0x0036. The mask is 0xfffe (all bits except the lowest).

54    = 0000 0000 0011 0110
53    = 0000 0000 0011 0101

The two port numbers differ only in bit 0. To distinguish 54 from 53, the mask must cover bit 0:

mask  = 1111 1111 1111 1110 = 0xfffe

Port 54 ANDed with 0xfffe is 0x0036. Only ports 54 and 55 (which both have bits 15-1 equal to 0x0036) match this megaflow. Port 53 has bits 15-1 equal to 0x0034 and does not match. The megaflow is intentionally narrow to avoid accidentally capturing port-53 traffic in a drop rule.

The contrast between Case B and Case C shows that ports far from the protected port produce wide masks (covering thousands of ports), while ports adjacent to the protected port produce narrow masks (covering only two ports). The width of the mask is determined by how many bits are needed to distinguish the packet's port from the nearest conflicting rule's port.

---

## Act 7: Seeing the kernel datapath group megaflows by mask

Everything so far has used `ofproto/trace`, which computes a megaflow symbolically in userspace without sending a packet. This act sends real traffic so real megaflows are installed in the kernel datapath, then reads two different views of that datapath. The first view lists the individual megaflows. The second view reveals the grouping the whole lab is about: how those megaflows are bucketed by mask.

### Two questions, two commands

There are two distinct questions you can ask about the fast path, and they have two distinct commands.

First question: "Which megaflows are installed right now?" The command is `ovs-appctl dpif/dump-flows br-cls`. It prints one line per installed megaflow. Each line is a single cache entry: a mask plus a value plus an action. It does not tell you how those entries are grouped.

Second question: "How many distinct masks does the datapath hold, and how hard is each packet working?" The command is `ovs-dpctl show -s`, equivalently `ovs-appctl dpctl/show -s`. It prints a `masks:` line. That line is the direct, no-patch way to observe the mask grouping concept 4 describes.

It is worth being precise about why the second command is necessary and why there is no command that dumps the kernel mask groups one by one. Concept 4 established that on the `system` datapath the per-mask grouping lives inside `openvswitch.ko` as a `struct mask_array` (in `datapath/flow_table.h`) of `struct sw_flow_mask` entries (in `datapath/flow.h`). Those structures are kernel memory. Userspace cannot walk them directly. The kernel exports only a summary: a count of how many masks exist, plus how many mask lookups packets have performed. That summary travels to userspace inside the Netlink datapath statistics, where `get_dp_stats()` fills in the statement `mega_stats->n_masks = ovs_flow_tbl_num_masks(&dp->table)` in `datapath/datapath.c`. The userspace side prints it in `show_dpif()` in `lib/dpctl.c`, first guarding the print with `if (stats.n_masks != UINT32_MAX)` and then formatting `stats.n_masks` into the `masks:` line. `struct dpcls_subtable` from `lib/dpif-netdev-private-dpcls.h` is never created on this datapath, so there is nothing in userspace to dump. The mask count is the grouping made visible.

### Install two rules with two mask shapes

Reset the flow table and reinstall the two UDP rules from Act 6, so the experiment starts from a known state:

```bash
$ ovs-ofctl del-flows br-cls
$ ovs-dpctl del-flows

$ ovs-ofctl add-flow br-cls "priority=200,udp,tp_dst=53,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=100,udp,actions=drop"

$ ovs-ofctl dump-flows br-cls --no-names
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.013s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,udp,tp_dst=53 actions=output:2
 cookie=0x0, duration=0.005s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp actions=drop
```

Before sending any traffic, read the datapath statistics. The datapath holds no megaflows yet:

```bash
$ ovs-dpctl show -s
system@ovs-system:
  lookups: hit:0 missed:0 lost:0
  flows: 0
  masks: hit:0 total:0 hit/pkt:0.00
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 1: br-cls (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 2: h1
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:8 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:656
  port 3: h2
    RX packets:1 errors:0 dropped:0 overruns:0 frame:0
    TX packets:8 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:90  TX bytes:656
```

Read the `masks:` line. `total:0` means the kernel `mask_array` currently holds zero masks. `flows: 0` means zero megaflows are installed. `hit:0` is the lifetime count of mask lookups, which is also zero because nothing has been matched yet. The per-port packet counters are unrelated to the mask grouping; they reflect interface link traffic such as the bring-up packets that were dropped before any flow existed.

### Send traffic and read both views

Send one UDP packet that matches the specific port-53 rule and one that falls through to the drop rule:

```bash
$ ip netns exec h1 bash -c "echo | nc -u -w 1 10.0.14.2 53" 2>/dev/null || true
$ ip netns exec h1 bash -c "echo | nc -u -w 1 10.0.14.2 9999" 2>/dev/null || true
```

First view, the individual megaflows:

```bash
$ ovs-appctl dpif/dump-flows br-cls
recirc_id(0),in_port(2),eth(),eth_type(0x0800),ipv4(proto=17,frag=no),udp(dst=8192/0xe000), packets:0, bytes:0, used:never, actions:drop
recirc_id(0),in_port(2),eth(),eth_type(0x0800),ipv4(proto=17,frag=no),udp(dst=53), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(3),eth(),eth_type(0x0800),ipv4(proto=1,frag=no), packets:0, bytes:0, used:never, actions:drop
```

The kernel datapath uses dpif port numbers (2 for h1, 3 for h2) rather than OpenFlow port numbers (1 and 2). Three megaflows are installed:

- `in_port(2) ... udp(dst=8192/0xe000) ... actions:drop`: the megaflow for port-9999 traffic. 8192 decimal is 0x2000. The mask is 0xe000. This matches the `tp_dst=0x2000/0xe000` megaflow from the Act 6 trace.
- `in_port(2) ... udp(dst=53) ... actions:3`: the exact-match megaflow for DNS traffic. No mask suffix means the destination-port mask is all-ones.
- `in_port(3) ... ipv4(proto=1,frag=no) ... actions:drop`: an ICMP megaflow on h2's port from residual neighbor or stack traffic. It has no UDP port field.

Now the second view, the mask grouping:

```bash
$ ovs-dpctl show -s
system@ovs-system:
  lookups: hit:0 missed:3 lost:0
  flows: 3
  masks: hit:3 total:3 hit/pkt:1.00
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 1: br-cls (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 2: h1
    RX packets:2 errors:0 dropped:0 overruns:0 frame:0
    TX packets:8 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:86  TX bytes:656
  port 3: h2
    RX packets:2 errors:0 dropped:0 overruns:0 frame:0
    TX packets:9 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:161  TX bytes:699
```

Read the `masks:` line field by field:

- `total:3`: the kernel `mask_array` now holds three distinct masks. There are three megaflows, and in this particular case all three have different mask shapes: the exact-match `udp(dst=53)` mask, the partial `udp(dst=8192/0xe000)` mask, and the ICMP `ipv4(proto=1)` mask. So `total` equals the number of megaflows here. The next experiment shows that this equality is a coincidence of this rule set, not a rule.
- `hit:3`: across the lifetime of the datapath, three packets have found a matching mask. This is a cumulative counter. It does not reset when flows expire, only when the datapath itself is recreated.
- `hit/pkt:1.00`: on average each packet performed one mask lookup before matching. The closer this number is to 1.0, the cheaper the fast path. A number near `total` would mean packets routinely walk every mask before matching, which is the worst case.

`total` is the count concept 4 calls the datapath mask grouping. On a `netdev` bridge the same number would be the count of `struct dpcls_subtable` instances. On this `system` bridge it is the count of `struct sw_flow_mask` entries in the kernel. Either way, it is the number of mask groups the fast path must walk.

### Make megaflows outnumber masks

The previous result had one megaflow per mask, which hides the grouping. To see grouping clearly, install a rule set where several megaflows share one mask. Reset and install five rules that all match on the same set of fields (`nw_src`, the transport protocol, and the transport destination port), plus a catch-all drop:

```bash
$ ovs-ofctl del-flows br-cls
$ ovs-dpctl del-flows

$ ovs-ofctl add-flow br-cls "priority=300,tcp,nw_src=10.0.14.1,tp_dst=22,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=290,tcp,nw_src=10.0.14.1,tp_dst=80,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=280,tcp,nw_src=10.0.14.1,tp_dst=443,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=270,udp,nw_src=10.0.14.1,tp_dst=53,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=260,udp,nw_src=10.0.14.1,tp_dst=123,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=100,ip,actions=drop"
```

Start a listener on h2 for each port so the connection setup completes, then send one packet of each class from h1:

```bash
$ ip netns exec h2 timeout 4 nc -l -p 22 &>/dev/null &
$ ip netns exec h2 timeout 4 nc -l -p 80 &>/dev/null &
$ ip netns exec h2 timeout 4 nc -l -p 443 &>/dev/null &
$ ip netns exec h2 timeout 4 nc -u -l -p 53 &>/dev/null &
$ ip netns exec h2 timeout 4 nc -u -l -p 123 &>/dev/null &
$ ip netns exec h1 bash -c "echo x | nc -w1 10.0.14.2 22"
$ ip netns exec h1 bash -c "echo x | nc -w1 10.0.14.2 80"
$ ip netns exec h1 bash -c "echo x | nc -w1 10.0.14.2 443"
$ ip netns exec h1 bash -c "echo x | nc -u -w1 10.0.14.2 53"
$ ip netns exec h1 bash -c "echo x | nc -u -w1 10.0.14.2 123"
```

Dump every megaflow the datapath now holds. Read the whole list rather than filtering it, because the lines that are not on h1's port matter to the mask count you are about to take:

```bash
$ ovs-appctl dpif/dump-flows br-cls
recirc_id(0),in_port(2),eth(),eth_type(0x0800),ipv4(src=10.0.14.1,proto=17,frag=no),udp(dst=123), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(2),eth(),eth_type(0x0800),ipv4(src=10.0.14.1,proto=6,frag=no),tcp(dst=443), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(3),eth(),eth_type(0x0800),ipv4(src=10.0.14.2/255.255.255.254,frag=no), packets:7, bytes:518, used:1.012s, flags:S., actions:drop
recirc_id(0),in_port(2),eth(),eth_type(0x0800),ipv4(src=10.0.14.1,proto=6,frag=no),tcp(dst=22), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(2),eth(),eth_type(0x0800),ipv4(src=10.0.14.1,proto=17,frag=no),udp(dst=53), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(2),eth(),eth_type(0x0800),ipv4(src=10.0.14.1,proto=6,frag=no),tcp(dst=80), packets:0, bytes:0, used:never, actions:3
```

The datapath prints the entries in hash order, not install order, so the six lines come out interleaved. Sort them by ingress port to read them. Five lines carry `in_port(2)`, which is h1: three TCP destination ports (22, 443, 80) and two UDP destination ports (123, 53). The sixth line carries `in_port(3)`, which is h2. That sixth entry is a return-path megaflow: the listeners on h2 answered each connection, so a packet came back from 10.0.14.2 and missed the fast path once, installing an `ipv4(src=10.0.14.2/255.255.255.254)` drop flow. It belongs to a different ingress port, so set it aside for now and concentrate on the five h1 megaflows. It returns in the mask count below, where it accounts for the difference between the flow total and the mask total.

The five h1 megaflows are five distinct cache entries. Three are TCP, two are UDP, and each has a different destination port. But look at their mask shape. Every one masks exactly the same fields: `eth_type`, `ipv4(src,proto,frag)`, and the L4 destination port. The values differ (`tcp(dst=22)` versus `udp(dst=53)` and so on), but the mask, the set of fields with bits set, is identical across all five. TCP and UDP collapse together because `tp_dst` occupies the same miniflow bit for both protocols and `nw_proto` is checked in both cases, so the bit pattern recorded in `wc` is the same.

Now count the masks. Read the whole `ovs-dpctl show -s` output. The two lines that carry the answer are `flows:` and `masks:` near the top, but the rest of the output is worth seeing in full so you know exactly what state the datapath is in when those two numbers are taken:

```bash
$ ovs-dpctl show -s
system@ovs-system:
  lookups: hit:28 missed:24 lost:0
  flows: 6
  masks: hit:78 total:2 hit/pkt:1.50
  cache: hit:4 hit-rate:7.69%
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 1: br-cls (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 2: h1
    RX packets:23 errors:0 dropped:0 overruns:0 frame:0
    TX packets:10 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:1478 (1.4 KiB)  TX bytes:796
  port 3: h2
    RX packets:30 errors:0 dropped:0 overruns:0 frame:0
    TX packets:33 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:2188 (2.1 KiB)  TX bytes:2254 (2.2 KiB)
```

`flows: 6` but `masks: total:2`. The six megaflows are the five h1 flows plus the one return-path drop megaflow on h2's port that the dump above showed on `in_port(3)`. The five h1 flows share one mask group; the single h2 return flow is a second mask group. Six cache entries, two mask groups. This is the grouping the entire lab is about, now visible without any source patch and without switching to the `netdev` datapath. Each new megaflow that shares an existing mask costs no new mask group. Only a new mask shape grows `total`.

`hit/pkt:1.50` shows the fast-path cost. With two mask groups, a packet performs at most two mask lookups, and on average across all traffic seen so far it performed about 1.50. This is the runtime reflection of the Tuple Space Search cost that Act 9 analyzes from the rule side. The `lookups`, `masks: hit`, and `cache` fields are cumulative counters for the life of this kernel datapath, so their exact values depend on how much traffic has crossed the datapath before this point and will differ on your own machine. The fields that depend only on the rule set and the traffic you just sent are `flows: 6` and `masks: total:2`, and those are the ones the lab is teaching.

### Watch masks appear and disappear

Mask groups are runtime structures. They appear when a megaflow with a new mask is installed and disappear when the last megaflow sharing a mask is removed. Flush the datapath flows and read the count again:

```bash
$ ovs-dpctl del-flows

$ ovs-appctl dpif/dump-flows br-cls

$ ovs-dpctl show -s
system@ovs-system:
  lookups: hit:28 missed:24 lost:0
  flows: 0
  masks: hit:78 total:0 hit/pkt:1.50
  cache: hit:4 hit-rate:7.69%
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 1: br-cls (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 2: h1
    RX packets:23 errors:0 dropped:0 overruns:0 frame:0
    TX packets:11 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:1478 (1.4 KiB)  TX bytes:866
  port 3: h2
    RX packets:30 errors:0 dropped:0 overruns:0 frame:0
    TX packets:33 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:2188 (2.1 KiB)  TX bytes:2254 (2.2 KiB)
```

The empty `dpif/dump-flows` confirms every megaflow is gone, and `flows: 0` with `masks: total:0` confirms every mask group is gone with them. Compare this output to the previous one field by field. The `masks: hit:78` value did not reset: it is identical to the pre-flush capture. The `lookups` and `cache` counters likewise held their pre-flush values. Only `flows` and `masks: total` fell to zero. This is the proof that `hit` and `total` measure two different things: `hit` and `hit/pkt` are cumulative lifetime counters for the datapath, while `total` is the live count of mask groups at this instant. This distinction matters when you read the output during troubleshooting: a high `hit` with `total:0` simply means the datapath did a lot of work earlier and is idle now.

---

## Act 8: IP prefix matching and the prefix trie

Port numbers use bitmask partitioning. IP addresses use a different mechanism: prefix tries. The prefix trie for an IP field tracks which prefix lengths (/8, /16, /24, /32, etc.) appear in any rule that matches on that field. When a packet misses a rule, the trie finds the minimum prefix length needed to safely wildcard the field.

Reset and install subnet-based rules:

```bash
$ ovs-ofctl del-flows br-cls
$ ovs-dpctl del-flows

$ ovs-ofctl add-flow br-cls "priority=300,ip,nw_src=10.0.14.0/24,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=200,ip,nw_src=10.0.15.0/24,actions=drop"
$ ovs-ofctl add-flow br-cls "priority=100,ip,actions=drop"

$ ovs-ofctl dump-flows br-cls --no-names
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.020s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=300,ip,nw_src=10.0.14.0/24 actions=output:2
 cookie=0x0, duration=0.014s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,nw_src=10.0.15.0/24 actions=drop
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=drop
```

### Case A: Packet from 10.0.14.1 (inside the /24 rule, forwarded)

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip,nw_src=10.0.14.0/24, priority 300
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.14.0/24,nw_frag=no
Datapath actions: 3
```

The megaflow mask for `nw_src` is `/24`. The prefix trie found that the rules only contain /24 prefixes for source IP, so the trie can safely wildcard the packet to `/24`. Any source IP in 10.0.14.0/24 (that is, 10.0.14.0 through 10.0.14.255) will match this megaflow without an upcall.

### Case B: Packet from 10.0.15.1 (inside the /24 drop rule)

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.15.1,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.15.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip,nw_src=10.0.15.0/24, priority 200
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.15.0/24,nw_frag=no
Datapath actions: drop
```

The prefix trie again produces a `/24` mask. The 10.0.15.0/24 subnet is covered cleanly by one megaflow, so none of the 256 possible source addresses within that subnet will cause an upcall.

### Case C: Packet from 10.0.16.1 (no specific rule, falls to priority=100)

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.16.1,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.16.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip, priority 100
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.16.0/20,nw_frag=no
Datapath actions: drop
```

The megaflow mask is `/20`, not `/24`. The source address 10.0.16.1 does not fall in either of the two /24 subnets (10.0.14.0/24 and 10.0.15.0/24). The prefix trie needs to confirm that 10.0.16.1 is outside both of those ranges. The trie works by walking from the most-significant bit of the address. At bit 20, the address 10.0.16.0 diverges from both 10.0.14.0 and 10.0.15.0 -- the /20 block 10.0.16.0/20 contains neither of the two subnets. The trie can therefore wildcard `nw_src` at `/20`, covering 10.0.16.0 through 10.0.31.255, without risk of incorrectly routing traffic from 10.0.14.x or 10.0.15.x.

This demonstrates why prefix tries are used for IP addresses instead of bit-partition masks: IP addresses appear in prefix form in rules (/24, /16, /32), and a trie naturally tracks those prefix boundaries. The result is always a clean /N mask in the megaflow, never an arbitrary bit pattern like 0x2000/0xe000.

The relationship between trie prefix lengths and classifier subtable masks is stored in the `trie_plen[]` field of `struct cls_subtable` in `lib/classifier-private.h`. Each entry in `trie_plen[]` records how many bits of prefix the classifier trie covers for a given IP field in that classifier subtable. When `find_match_wc()` in `lib/classifier.c` consults the trie, it uses `trie_plen` to determine how tightly to set the wildcard in `wc` for that field.

---

## Act 9: Many distinct masks and the performance implication of classifier subtable count

Tuple Space Search cost over classifier subtables scales with the number of classifier subtables, not the number of rules. Ten rules with the same mask cost one hash lookup. Ten rules with ten distinct masks cost ten hash lookups per upcall. This experiment shows that rule design directly affects the upcall search cost.

Reset and install nine rules with eight distinct mask shapes:

```bash
$ ovs-ofctl del-flows br-cls
$ ovs-dpctl del-flows

$ ovs-ofctl add-flow br-cls "priority=900,ip,nw_src=10.0.14.1,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=800,ip,nw_dst=10.0.14.2,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=700,ip,nw_src=10.0.14.1,nw_dst=10.0.14.2,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=600,udp,tp_dst=80,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=500,udp,tp_dst=443,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=400,udp,nw_dst=10.0.14.2,tp_dst=80,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=300,tcp,tp_dst=22,actions=drop"
$ ovs-ofctl add-flow br-cls "priority=200,tcp,nw_src=10.0.14.1,tp_dst=22,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=100,ip,actions=drop"

$ ovs-ofctl dump-flows br-cls --no-names
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.065s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=900,ip,nw_src=10.0.14.1 actions=output:2
 cookie=0x0, duration=0.056s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=800,ip,nw_dst=10.0.14.2 actions=output:2
 cookie=0x0, duration=0.048s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=700,ip,nw_src=10.0.14.1,nw_dst=10.0.14.2 actions=output:2
 cookie=0x0, duration=0.041s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=600,udp,tp_dst=80 actions=output:2
 cookie=0x0, duration=0.036s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=500,udp,tp_dst=443 actions=output:2
 cookie=0x0, duration=0.020s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=300,tcp,tp_dst=22 actions=drop
 cookie=0x0, duration=0.027s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=400,udp,nw_dst=10.0.14.2,tp_dst=80 actions=output:2
 cookie=0x0, duration=0.012s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,tcp,nw_src=10.0.14.1,tp_dst=22 actions=output:2
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=drop
```

Notice that the rules at priorities 600 and 500 both match `udp,tp_dst`. They have the same mask (eth_type=0x0800 + nw_proto=17 + tp_dst bits), so they share one classifier subtable. All other rules have unique mask combinations and each gets its own classifier subtable.

Now trace three different packets and watch how the winning rule and megaflow change:

**Packet from 10.0.14.1 -- stops immediately at priority=900:**

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.1,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip,nw_src=10.0.14.1, priority 900
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.14.1,nw_frag=no
Datapath actions: 3
```

The priority-900 classifier subtable matched on the first check. `hard_pri` becomes 900, and the search terminates because no remaining classifier subtable has `max_priority` above 900. Only `nw_src` appears in the megaflow because only the priority-900 classifier subtable was consulted before the search stopped.

**IP packet from 10.0.14.50 to 10.0.14.2 -- must walk to priority=800:**

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.50,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.50,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip,nw_dst=10.0.14.2, priority 800
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.14.32/27,nw_dst=10.0.14.2,nw_frag=no
Datapath actions: 3
```

The priority-900 classifier subtable missed (10.0.14.50 is not 10.0.14.1), so the search continued to priority-800. Both `nw_src` and `nw_dst` are in the megaflow because both classifier subtables were consulted.

**TCP to port 22 from 10.0.14.50 -- must walk through TCP classifier subtables:**

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.50,nw_dst=10.0.14.99,nw_proto=6,tcp_src=5000,tcp_dst=22"
Flow: tcp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.50,nw_dst=10.0.14.99,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=5000,tp_dst=22,tcp_flags=0

bridge("br-cls")
----------------
 0. tcp,tp_dst=22, priority 300
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,tcp,in_port=1,nw_src=10.0.14.32/27,nw_dst=10.0.14.64/26,nw_frag=no,tp_dst=22
Datapath actions: drop
```

The packet walked classifier subtables at priorities 900, 800, 700, 600, 500, 400, and found the match at priority 300. The megaflow includes `nw_src`, `nw_dst`, and `tp_dst` because all three were consulted across the checked classifier subtables. The nw_src and nw_dst masks are prefix-based (/27 and /26 respectively) because the IP fields use prefix tries.

The cost of this upcall lookup is proportional to the number of classifier subtables walked. A policy with many distinct field combinations requires many classifier subtables and more work per upcall. Designs that group rules into shared masks (or use OpenFlow conjunctive matching, which collapses a cross-product of values into a single subtable) reduce classifier subtable count and therefore reduce upcall cost. The same effect is visible on the fast path: fewer distinct megaflow masks means a smaller `masks: total` and a lower `hit/pkt` in `ovs-dpctl show -s`, exactly as measured in Act 7.

---

## Act 10: Bitmask partitioning on L3 fields

Act 6 demonstrated bitmask partitioning using transport port numbers. Port numbers are a convenient illustration because they are 16-bit integers whose bit differences are easy to compute by hand. Act 8 then showed that IP addresses get clean `/N` prefix masks through the prefix trie when a rule matches them as a prefix. This act fills the gap between the two: it shows that when a rule matches an IP address as an exact value rather than a prefix, the classifier falls back to the same bitmask partitioning Act 6 showed for ports. The mechanism operates on miniflow bits regardless of which header field those bits represent.

The whole act uses `ofproto/trace`, which computes the megaflow symbolically in userspace. No packets are sent and no datapath state is created, so the results do not depend on the datapath backend. They are identical whether the bridge is `system` or `netdev`. The bridge built in Act 1 is still running on the default `system` datapath.

### Experiment setup

Clear all flows and install the same three-subtable structure from Act 2: one rule that matches `nw_src` only, one that matches `nw_dst` only, and a catch-all. Both IP rules use exact `/32` addresses, not prefixes, so the prefix trie cannot produce a clean prefix and the bitmask path takes over:

```bash
$ ovs-ofctl del-flows br-cls
$ ovs-dpctl del-flows

$ ovs-ofctl add-flow br-cls "priority=300,ip,nw_src=10.0.14.1,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=200,ip,nw_dst=10.0.14.2,actions=output:2"
$ ovs-ofctl add-flow br-cls "priority=100,ip,actions=drop"

$ ovs-ofctl dump-flows br-cls --no-names
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.021s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=300,ip,nw_src=10.0.14.1 actions=output:2
 cookie=0x0, duration=0.014s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,nw_dst=10.0.14.2 actions=output:2
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=drop
```

Three OpenFlow rules, three classifier subtables:

- Subtable alpha: mask = `{eth_type, nw_src}`. Contains priority-300.
- Subtable beta: mask = `{eth_type, nw_dst}`. Contains priority-200.
- Subtable gamma: mask = `{eth_type}`. Contains priority-100.

### Case A: packet that misses the nw_src subtable, hits the nw_dst subtable

Source 10.0.14.50 does not match the priority-300 rule (which requires 10.0.14.1). The classifier must check subtable alpha, get a hash miss, and continue to subtable beta:

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.50,nw_dst=10.0.14.2,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.50,nw_dst=10.0.14.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip,nw_dst=10.0.14.2, priority 200
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.14.32/27,nw_dst=10.0.14.2,nw_frag=no
Datapath actions: 3
```

The winning rule is priority-200 (`nw_dst=10.0.14.2`). The megaflow contains two L3 fields:

`nw_src=10.0.14.32/27`: this is bitmask partitioning on the source IP address field. The classifier walked subtable alpha and got a hash miss, which required checking `nw_src`. After the miss, OVS computed the narrowest bitmask that covers 10.0.14.50 while excluding 10.0.14.1. In binary:

```
10.0.14.50 = 0000 1010 . 0000 0000 . 0000 1110 . 0011 0010
10.0.14.1  = 0000 1010 . 0000 0000 . 0000 1110 . 0000 0001
```

The highest bit where the two addresses differ is bit 5 of the last octet. The bitmask covers all bits from bit 31 down to bit 5, which is a /27 prefix. The block 10.0.14.32/27 (10.0.14.32 through 10.0.14.63) contains 10.0.14.50 and does not contain 10.0.14.1. Any future packet from any address in 10.0.14.32/27 will hit this megaflow and be forwarded without a new upcall, because the classifier already knows those addresses cannot match the priority-300 nw_src rule.

`nw_dst=10.0.14.2`: this is an exact match coming from the priority-200 rule, which requires the destination to be exactly 10.0.14.2.

Neither field is a transport port. Both are L3 IP fields. The bitmask partitioning on `nw_src` was generated solely because the packet missed a subtable whose mask includes `nw_src`, just as Act 6 produced a port bitmask when a packet missed a subtable whose mask includes `tp_dst`.

### Case B: packet that misses both nw_src and nw_dst subtables

Source 10.0.14.50, destination 10.0.14.99. This misses subtable alpha (nw_src is not 10.0.14.1) and then misses subtable beta (nw_dst is not 10.0.14.2). It falls to the priority-100 catch-all:

```bash
$ ovs-appctl ofproto/trace br-cls "in_port=1,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,dl_type=0x0800,nw_src=10.0.14.50,nw_dst=10.0.14.99,nw_proto=1"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:14:01,dl_dst=00:00:10:00:14:02,nw_src=10.0.14.50,nw_dst=10.0.14.99,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-cls")
----------------
 0. ip, priority 100
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_src=10.0.14.32/27,nw_dst=10.0.14.64/26,nw_frag=no
Datapath actions: drop
```

Now both L3 fields carry bitmask-derived masks:

`nw_src=10.0.14.32/27`: same computation as Case A. The classifier walked subtable alpha and got a hash miss on 10.0.14.50 versus 10.0.14.1. Bit 5 is the highest differing bit, yielding /27.

`nw_dst=10.0.14.64/26`: the classifier then walked subtable beta and got a hash miss on 10.0.14.99 versus 10.0.14.2. In binary:

```
10.0.14.99  = 0000 1010 . 0000 0000 . 0000 1110 . 0110 0011
10.0.14.2   = 0000 1010 . 0000 0000 . 0000 1110 . 0000 0010
```

The highest bit where the two addresses differ is bit 6 of the last octet. The mask covers bits 31 through 6, which is a /26 prefix. The block 10.0.14.64/26 (10.0.14.64 through 10.0.14.127) contains 10.0.14.99 and does not contain 10.0.14.2. Any future packet destined for any address in 10.0.14.64/26 will hit this drop megaflow without an upcall.

A single megaflow now carries bitmask narrowing on two independent L3 fields, produced by two separate subtable misses in the same TSS walk. The narrowing logic does not care that these are IP addresses rather than ports. The same code that computed `tp_dst=0x2000/0xe000` in Act 6 computed `nw_src=10.0.14.32/27` here. This is the unifying point: prefix tries (Act 8) handle IP fields a rule matches as a prefix, while bitmask partitioning (Acts 6 and 10) handles every other miss, on any field, by finding the highest differing bit and masking down to it.

---

## Act 11: Delete all rules and observe the empty classifier

Remove every OpenFlow rule:

```bash
$ ovs-ofctl del-flows br-cls
$ ovs-dpctl del-flows
```

Verify the OpenFlow table is empty:

```bash
$ ovs-ofctl dump-flows br-cls --no-names
NXST_FLOW reply (xid=0x4):
```

No rules, no output. An empty reply means the `subtables_map` in `struct classifier` contains no entries. All OpenFlow classifier subtables were freed when the rules that populated them were removed.

Verify the kernel datapath has no megaflows:

```bash
$ ovs-appctl dpif/dump-flows br-cls
```

No output. Confirm the mask grouping emptied along with the megaflows:

```bash
$ ovs-dpctl show -s
```
```
  flows: 0
  masks: hit:0 total:0 hit/pkt:0.00
```

`flows: 0` and `masks: total:0` together confirm that both layers are runtime structures. OpenFlow classifier subtables appear when OpenFlow rules are added and disappear when those rules are removed. Datapath mask groups appear when megaflows are installed and disappear when those megaflows expire or are flushed. Neither is a fixed table; both are built and torn down on demand, which is the central difference from a hardware TCAM whose banks are physical and permanent.

---

## Act 12: Teardown

```bash
$ ovs-vsctl del-br br-cls
$ ip netns del h1
$ ip netns del h2
```

Verify the machine is clean:

```bash
$ ip netns list

$ ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"

$ ip link show type openvswitch
```

No namespaces, no bridges, no OVS interfaces.

---

## Act 13: Reading the classifier source

The complete lookup flow from packet arrival to megaflow mask can be followed in three functions.

### classifier_lookup__() (lib/classifier.c)

This is the entry point for every packet that reaches the OpenFlow classifier. The key logic is:

```c
PVECTOR_FOR_EACH_PRIORITY (subtable, hard_pri + 1, 2, sizeof *subtable,
                           &cls->subtables) {
    match = find_match_wc(subtable, version, flow, trie_ctx, cls->n_tries, wc);
    if (!match || match->priority <= hard_pri) {
        continue;
    }
    /* ... update hard or soft match ... */
}
```

`PVECTOR_FOR_EACH_PRIORITY` iterates the classifier subtables sorted by descending `max_priority` and stops iterating when the next classifier subtable's `max_priority` falls below `hard_pri + 1`. This is the cutoff that prevents examining classifier subtables that cannot improve the result.

The `wc` argument accumulates which fields were consulted. After this function returns, the calling code builds the megaflow mask from `wc`.

### find_match_wc() (lib/classifier.c)

This function performs the lookup within a single classifier subtable using the staged hashing described in Concept 3. For each segment in the subtable's `index_maps[]` array:

1. `check_tries` runs the prefix trie for any IP field within this segment. If the trie determines that the packet's address cannot match any rule in this subtable (the address falls outside every prefix the trie knows about), the function jumps to `no_match` immediately. Before jumping, it sets the relevant `wc` bits to the minimum prefix boundary the trie computed -- this is what produces `/N` prefix masks in megaflows rather than exact-match or arbitrary bitmask values.
2. If the trie check passes, the segment map is OR-ed into `stages_map` to record that this segment was processed.
3. The packet's fields for this segment are hashed against the subtable's mask and checked against the segment's `ccmap` index. A miss here means no rule in the subtable can match this packet. The function jumps to `no_match` with `stages_map` covering only the segments processed so far.

After all intermediate segments pass, the final stage performs the definitive lookup in the `rules` cmap.

On a **match** (a rule is found): `flow_wildcards_fold_minimask(wc, &subtable->mask)` folds the complete subtable mask into `wc`.

On a **miss** (any stage found no match): `flow_wildcards_fold_minimask_in_map(wc, &subtable->mask, stages_map)` folds only the fields from the stages that were actually processed into `wc`. Fields in segments that were never reached do not appear in `wc`.

The two narrowing mechanisms -- trie-derived prefix boundaries and staged-lookup early exits -- operate independently and both write to `wc`. Their combined effect determines the final megaflow mask.

### The fast-path mask walk (two implementations)

The first two functions run during the upcall, in userspace, and exist for every bridge. The fast-path mask walk that handles already-installed megaflows is different code in each datapath backend. This lab's `system` bridge uses the kernel version, but the userspace version is easier to read, so both are presented here. They implement the same idea: walk the mask groups, AND each mask against the packet, hash, look up.

The kernel version (the one this lab actually uses) is `flow_lookup()` in `datapath/flow_table.c`. It walks the `struct mask_array` introduced in concept 4 and calls `masked_flow_lookup()`, also in `datapath/flow_table.c`, once per mask. Each call ANDs the packet key with one `sw_flow_mask`, hashes, and probes the flow hash table. The loop increments `n_mask_hit` for every mask it touches, and that running total is what eventually surfaces as the `masks: hit` field in `ovs-dpctl show -s`. The live mask count comes from `ovs_flow_tbl_num_masks()`, also in `datapath/flow_table.c`, the function `get_dp_stats()` calls to fill `n_masks`. Reading these three kernel functions makes the Act 7 output concrete: `total` is the size of the `mask_array`, and `hit` is the accumulated `n_mask_hit`.

The userspace version is `dpcls_lookup()`, defined in `lib/dpif-netdev.c` with its prototype in `lib/dpif-netdev-private-dpcls.h`. It runs only on a `netdev` bridge, which this lab does not build, but its inner loop is the clearest expression of the algorithm. It uses `struct netdev_flow_key`, defined in `lib/dpif-netdev-private-dpcls.h`, instead of miniflow, and its `struct dpcls_subtable` groups hold megaflows rather than OpenFlow rules. The inner loop iterates the subtables and calls each one's `lookup_func`:

```c
PVECTOR_FOR_EACH (subtable, &cls->subtables) {
    found_map = subtable->lookup_func(subtable, keys_map, keys, rules);
    keys_map &= ~found_map;
    if (!keys_map) {
        return true;
    }
}
```

Both versions differ from the OpenFlow classifier's TSS in one way: they do not need priority ordering, because all installed megaflows are non-overlapping (OVS guarantees this at installation time). Each walk stops as soon as every packet in the current batch has been matched. The kernel and userspace paths are independent code, but they group megaflows by mask in exactly the same Tuple Space Search sense, which is why the `masks: total` count behaves identically no matter which backend a bridge runs.

---

## Summary: the complete pipeline

A packet's journey from the kernel to a megaflow and back:

1. **Kernel fast-path hit**: the packet matches an existing megaflow. The kernel finds it by walking its `sw_flow_mask` array (one masked lookup per mask group). The action executes directly in the kernel. No upcall.
2. **Kernel fast-path miss**: no megaflow matches. The packet is sent to `ovs-vswitchd` over a Netlink socket (the upcall).
3. **OpenFlow classifier lookup** (`classifier_lookup__`): the classifier walks OpenFlow classifier subtables in priority order, consulting each field the subtable's mask selects. The `wc` accumulator records every field inspected.
4. **Action execution**: the matching rule's action is executed for the packet.
5. **Megaflow derivation**: the fields recorded in `wc` become the megaflow's mask. Fields not consulted are wildcarded.
6. **Megaflow installation**: the megaflow is pushed down to the kernel datapath over Netlink. It joins (or creates) the mask group whose mask matches its `wc`. Future packets that match it are handled in the kernel without going through the OpenFlow classifier again, and they increment the `masks: hit` counter readable with `ovs-dpctl show -s`.

The megaflow mask is therefore a record of the OpenFlow classifier's memory of what it needed to check. Every field in the megaflow corresponds to at least one OpenFlow classifier subtable that was walked during the upcall lookup. Every missing field means the classifier never needed to check it for this flow class. And the number of distinct megaflow masks the kernel ends up holding, the `masks: total` you read in Act 7, is the fast-path cost of the rule set: the more mask shapes a policy produces, the more mask groups every packet may have to walk.
