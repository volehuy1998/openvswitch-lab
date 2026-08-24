# Five Open vSwitch Mechanisms the Lab Curriculum Has Not Taught

## 0. How to read this report

### 0.1 The question this answers

This report came from one request: scan the Open vSwitch source tree and find
interesting mechanisms that the 24 labs in `labs/` never teach. It is therefore
two documents in one. Section 0.2 is the gap audit that answers the request.
Sections 1 through 5 are the teaching material for the five mechanisms the
audit selected. Read 0.2 first if you want to know *why* these five; skip to
section 1 if you already accept the selection and want the mechanisms.

### 0.2 Coverage audit against `labs/`

The audit searched all 25 `LAB.md` files for each mechanism's vocabulary and
then read every match, because raw match counts are badly misleading here. The
word `meter` matches 14 times in `labs/`, and every single one of those matches
is the word "parameter".

| Mechanism | What `labs/` already contains | The genuine gap |
|---|---|---|
| Datapath upcall versus `packet-in` | Lab 11 teaches miss upcalls, the `hit`/`missed` counters, and megaflow installation thoroughly. Lab 09 shows one `actions=controller(reason=)` rule in table 254 under `fail_mode=secure`. | No lab ever connects an OpenFlow controller, runs `ovs-ofctl monitor`, or separates the kernel-to-userspace event from the switch-to-controller message. |
| OpenFlow groups | Lab 22 issues exactly one group, `type=all` with a bucket that loads `reg0`, and it exists to test whether a register write survives a bucket, not to teach groups. Lab 24 runs `dump-groups` once. `dp_hash` appears about 88 times but only ever as the wildcarded field `dp_hash(0/0)` in megaflow dumps, which Lab 21 explicitly tells the reader to ignore. | `select`, `selection_method=dp_hash`, bucket weights, `fast_failover`, watch ports, bucket liveness, and group statistics are entirely untaught. |
| Conntrack NAT | Lab 24 performs real SNAT with `ct(table=10,zone=2210,nat)` followed by `ct(commit,zone=2210,nat(src=192.0.2.1),table=20)`, and teaches that `ct_nw_src` and `ct_nw_dst` already preserve the pre-NAT tuple. Lab 18 quotes the `snat` and `dnat` `ct_state` bit definitions. | DNAT, reverse translation on the reply, and the before-and-after view from two capture points. This is the weakest of the five gap claims and section 3 is scoped accordingly. |
| Meters, queues, shaping, policing | Nothing at all. `set_queue` appears twice, both inside one generated-flow script in Lab 24, with no QoS row and no Queue row configured anywhere in the curriculum. `qdisc` appears only inside pasted `ip link` output. | The entire rate-control layer: OpenFlow meters and band statistics, `ingress_policing_rate`, `linux-htb` shaping, and the OVSDB `QoS` and `Queue` tables. |
| Bonding and LACP | Two passing prose mentions. Lab 11 lists LACP among the daemon's control-plane duties; Lab 21 notes that `dp_hash` exists for bond balancing. | Everything: bond modes, ingress admissibility, LACP negotiation, hash rebalancing, and member failover. |

The audit's conclusion is that four of the five are true holes, and the fifth,
conntrack NAT, is a half-hole: the SNAT half is taught in Lab 24 but only as a
supporting argument in a lab about registers, and the DNAT and reverse-path half
is absent. Section 3 therefore leads with DNAT and with the two-observation-point
method rather than repeating Lab 24's SNAT material as though it were new.

### 0.3 The five confusions, one line each

If you remember nothing else from this report, remember these five sentences.

| Section | The confusion | The correction |
|---|---|---|
| 1 | "An upcall means the controller got the packet." | A datapath miss and an OpenFlow `packet-in` are different events crossing different boundaries. Either can happen without the other. |
| 2 | "A select group is a bond." | A group selects OpenFlow buckets that a controller configured. A bond selects physical members using carrier, LACP, and load accounting. |
| 3 | "A later table can still see the pre-NAT address in the header." | After NAT mutates the header the old value is gone from the header. It survives only in conntrack's original-direction tuple, readable as `ct_nw_src` and `ct_nw_dst`. |
| 4 | "Rate limiting is one feature." | Policing drops, shaping delays, a meter drops or remarks at a pipeline point, and `set_queue` only picks a queue that something else must have created. |
| 5 | "LACP chooses the link for each packet." | LACP negotiates which members are *eligible*. The bond mode then chooses among eligible members. |

### 0.4 Conventions used below

Every mechanism section follows the same eight-part shape, so you can navigate
by position: the point in one sentence, why the mechanism exists, the topology,
the packet walk, the fresh evidence, the v2.17.9 implementation, the history and
the counterfactual, then what the evidence proves and does not prove. Command
transcripts labelled "selected" had unrelated lines removed, never rewritten.

### 0.5 Version and evidence envelope

The implementation baseline is upstream Open vSwitch tag `v2.17.9`, commit
`0bea06d9957e3966d94c48873cd9afefba1c2677`. Source was read with
`git show v2.17.9:<path>` because the local worktree contained unrelated
changes. The experiments ran on 2026-08-23 on Ubuntu Server 22.04.5, kernel
`5.15.0-187-generic`, OVS 2.17.9, using the Linux kernel datapath.

The run used a private OVSDB and a private `ovs-vswitchd` control socket under
`/tmp`. Every bridge, namespace, veth, port, queue, conntrack entry, and daemon
belonged to this run. Interface names began with `r01` and stayed inside Linux's
15-character limit. No system OVS daemon was running beforehand.

One boundary matters for section 3 and is stated here because it applies to the
whole report. The kernel code that executed was the distribution kernel's
in-tree module, `/lib/modules/5.15.0-187-generic/kernel/net/openvswitch/openvswitch.ko`.
It was *not* the out-of-tree datapath bundled in the OVS source tree under
`datapath/`. Those are different code copies, and the bundled one could not have
run here: `OVS_CHECK_LINUX` in `acinclude.m4` accepts Linux 3.10 through 5.8.x
and rejects anything newer, and no module was built from the OVS tree on this
host. Userspace claims in this report cite OVS v2.17.9. Kernel claims name the
in-tree module and say how they were checked.

### 0.6 Nine objects that are not each other

Most confusion in this material comes from calling nine different things "a
flow" or "a miss". Fix the vocabulary before reading further.

| Object | Who owns it, and for how long | What it is not |
|---|---|---|
| OpenFlow rule | `ovs-vswitchd`, until removed, expired, or replaced | Not a kernel datapath flow |
| Datapath flow | The kernel fast-path cache, subject to revalidation and eviction | Not a conntrack entry |
| Datapath upcall | A kernel-to-`ovs-vswitchd` event for a cache miss or a userspace action | Not necessarily an OpenFlow `packet-in` |
| OpenFlow `packet-in` | An asynchronous protocol message to a connected controller | Not necessarily caused by a cache miss |
| `recirc_id` | An identifier for saved translation context within a datapath pass | Not a connection identifier |
| Conntrack entry | Netfilter state, scoped by zone and protocol tuple | Not an OpenFlow or datapath flow |
| Meter | An OpenFlow rate measurement plus a band action | Not an egress scheduler |
| Queue and qdisc | OVSDB configuration realized as Linux `tc` state | Not created by `set_queue` alone |
| Bond and LACP state | `ovs-vswitchd`, member carrier, and peer negotiation | Not an OpenFlow select group |

Two failures share the word "miss" and must stay separate. An **OpenFlow table
miss** means pipeline lookup found no matching rule in that table and applied
the table-miss behavior. A **datapath miss** means the kernel cache held no
matching datapath flow. Either can occur without the other. A conntrack lookup
can additionally recirculate a packet so that later tables can see new
`ct_state`, which is a third thing again.

### 0.7 Where each mechanism acts

```text
application or host network stack
              |
              v
Linux ingress interface, optional ingress policer      <-- section 4
              |
              v
OVS kernel datapath cache
   cache hit:  execute cached datapath actions
   cache miss: upcall to ovs-vswitchd                  <-- section 1
              |
              v
ovs-vswitchd translates the OpenFlow pipeline
   group | ct/nat | meter | set_queue | bond | controller
   sections 2      3       4    4        5     1
              |
              v
kernel datapath actions, conntrack, optional recirculation
              |
              v
Linux egress qdisc and queue                           <-- section 4
              |
              v
selected link, or selected bond member                 <-- section 5
```

## 1. Datapath upcalls are not OpenFlow `packet-in` messages

### 1.1 In one sentence

A datapath upcall is the kernel asking userspace "what do I do with this?"; an
OpenFlow `packet-in` is the switch telling a controller "here is a packet you
asked for". They cross different boundaries, and this section shows one of each
occurring without the other.

### 1.2 Why both mechanisms exist

The kernel datapath is deliberately not a second complete OpenFlow switch. It
is a cache of packet keys and executable actions. When it holds no matching
entry it must ask userspace to evaluate the much richer OpenFlow pipeline. That
request is a datapath upcall, and its purpose is to fill the cache.

A controller has an unrelated need. It may want to see selected packets: an
unknown destination, an explicit `controller` action, or a table miss. The
switch delivers those as OpenFlow `packet-in` messages. The purpose is to
deliver a protocol service, not to fill a cache. The two events are often
adjacent in time, which is exactly why they get conflated.

### 1.3 Minimal topology

```text
namespace r01u1                         namespace r01u2
10.1.0.1, 02:01:00:00:01:01            10.1.0.2, 02:01:00:00:01:02
       r01u1e                                   r01u2e
          |                                       |
       r01u1p (OpenFlow 1) -- bridge r01up -- r01u2p (OpenFlow 2)
                                  |
                         passive OpenFlow endpoint
                         tcp:127.0.0.1:16631
```

The bridge used `fail_mode=secure` and two explicit rules: traffic from port 1
to port 2, and reverse traffic to port 1. The positive test then added
`controller(max_len=128)` before `output:2` on the port-1 rule.

### 1.4 Packet walk

1. The first ICMP request enters datapath port 2, which maps to OpenFlow port 1.
   No cached datapath flow matches, so the kernel increments its miss counter
   and sends a miss upcall.
2. `ovs-vswitchd` extracts the flow key, looks up the OpenFlow rule, translates
   its actions, executes them for this packet, and may install a datapath flow.
3. With the output-only rule, translation yields an output action. Nothing ever
   contacts a controller.
4. With the controller rule, translation additionally emits a datapath
   `userspace` action carrying a controller cookie. Executing that action causes
   a controller upcall, from which `ovs-vswitchd` builds the `packet-in`.
5. The second request now matches the cached datapath flow. The kernel executes
   both the cached `userspace(...)` action and the cached output action. So it
   produces another `packet-in` with no new datapath miss.

Step 5 is the decisive counterexample: `packet-in` does not imply a fresh miss.
Step 3 is the mirror counterexample: a miss upcall produced no `packet-in`.

### 1.5 Fresh evidence

With `ovs-ofctl monitor` connected and only the output action installed, the
monitor printed keepalives and no `PACKET_IN` for the ping, while the kernel
miss counter had already risen by four for the request, reply, and ARP traffic.

After adding the controller action and clearing only datapath flows, the first
and second requests produced these selected results:

```text
[first ping]
NXT_PACKET_IN2 (OF1.3): total_len=98 in_port=1 (via action)
icmp,dl_src=02:01:00:00:01:01,dl_dst=02:01:00:00:01:02,
nw_src=10.1.0.1,nw_dst=10.1.0.2,icmp_type=8
system@ovs-system: hit:14 missed:18

recirc_id(0),in_port(2),eth(),eth_type(0x0800),ipv4(frag=no),
 packets:0, bytes:0, used:never,
 actions:userspace(pid=4294967295,
 controller(reason=1,dont_send=0,continuation=0,recirc_id=1,
 rule_cookie=0,controller_id=0,max_len=128)),3

[second ping]
NXT_PACKET_IN2 (OF1.3): total_len=98 in_port=1 (via action)
icmp,dl_src=02:01:00:00:01:01,dl_dst=02:01:00:00:01:02,
nw_src=10.1.0.1,nw_dst=10.1.0.2,icmp_type=8
system@ovs-system: hit:16 missed:18
```

Read three things out of that. First, `packets:0, bytes:0, used:never` on the
freshly installed flow is expected, because the packet that caused the upcall
was executed by userspace and was never counted against the cache entry.
Second, `missed` stayed at 18 while `hit` moved from 14 to 16, which is exactly
two packets, the request and the reply, both served from cache. Third, the
second `NXT_PACKET_IN2` arrived anyway, because the cached `userspace` action
still reaches the controller path on every hit.

### 1.6 Implementation in OVS 2.17.9

`process_upcall()` in `ofproto/ofproto-dpif-upcall.c` switches on the upcall
type. It has seven cases, of which three matter here: `MISS_UPCALL`,
`SLOW_PATH_UPCALL`, and `CONTROLLER_UPCALL`. The other four, `SFLOW_UPCALL`,
`IPFIX_UPCALL`, `FLOW_SAMPLE_UPCALL`, and `BAD_UPCALL`, are worth knowing about
so that a stray upcall type in a log does not surprise you.
Misses enter the translation path; controller upcalls instead reconstruct
asynchronous packet-in state from the userspace-action cookie.

`xlate_controller_action()` in `ofproto/ofproto-dpif-xlate.c` freezes the
metadata needed to describe the packet later and emits the datapath userspace
action. `connmgr_send_async_msg()` in `ofproto/connmgr.c` delivers the resulting
asynchronous message to the controller connections eligible to receive it.

### 1.7 History and the counterfactual

This split is architectural rather than a matter of vocabulary. The datapath
cache exists to avoid repeated userspace pipeline evaluation. `packet-in` exists
as a switch-to-controller protocol service. Before a datapath entry exists,
explicit controller traffic gets generated while translating the missed packet;
after installation, the datapath requests the same service directly through the
cached userspace action.

The `controller` action, the table-miss behavior, and the reason codes are
documented in the `controller` action section of
[`Documentation/ref/ovs-actions.7.rst`](https://github.com/openvswitch/ovs/blob/v2.17.9/Documentation/ref/ovs-actions.7.rst).
The wire-level definition of asynchronous `OFPT_PACKET_IN` messages comes from
the [OpenFlow Switch Specification 1.3.5](https://opennetworking.org/wp-content/uploads/2014/10/openflow-switch-v1.3.5.pdf).

### 1.8 Troubleshooting and targeted DEBUG

Establish which boundary failed before changing anything:

```bash
ovs-ofctl -O OpenFlow13 dump-flows BRIDGE
ovs-ofctl -O OpenFlow13 monitor BRIDGE 128
ovs-appctl dpif/show
ovs-appctl dpif/dump-flows BRIDGE
ovs-appctl ofproto/trace BRIDGE 'in_port=1,icmp,...'
```

If rules and counters are not enough, enable only the upcall module, reproduce
once, then restore it:

```bash
ovs-appctl vlog/list | grep ofproto_dpif_upcall
ovs-appctl vlog/set ofproto_dpif_upcall:dbg
# reproduce, then read ovs-vswitchd.log
ovs-appctl vlog/set ofproto_dpif_upcall:info
```

In this run, `vlog/list` showed `ofproto_dpif_upcall` at `DBG` for all three
destinations before it was restored to `INFO`.

### 1.9 What this proves, and what it does not

Proved on this host: a miss upcall occurred with no `packet-in`, and a cached
userspace action produced a `packet-in` with no new miss.

Not proved: that any given flow stays cached. Revalidation, eviction, a rule
change, or a different packet key can all cause later misses. Also, a silent
`monitor` is not by itself evidence that no upcall happened; correlate it with
the miss delta and with the installed action.

## 2. OpenFlow groups, `dp_hash` selection, and fast failover

### 2.1 In one sentence

A group turns "which output or outputs should this rule use?" into a named,
countable object with its own buckets and statistics, and the `select` type
buys generic datapath flows by paying for one extra recirculation.

### 2.2 Why the mechanism exists

A flat action list is awkward when the decision is itself a managed object:
replicate to several ports, distribute connections by weight, or fall back to
the first live backup. A group gives that decision an ID and one or more
buckets. Flows reference the group; the group owns bucket selection and counters.

| Type | Packet behavior | Requirement it serves |
|---|---|---|
| `all` | Execute every bucket on a logical clone | Replication or multicast |
| `select` | Execute one selected live bucket | Flow distribution |
| `indirect` | Execute one bucket | Shared action indirection |
| `fast_failover` or `ff` | Execute the first live watched bucket | Local protection |

A select group is not a bond, which is the confusion in section 0.3. A select
group picks among OpenFlow buckets that a controller configured. A bond is an
OVS port backed by links, with admissibility rules, MAC learning interactions,
carrier tracking, optional LACP, and load rebalancing. Section 5 covers that.

### 2.3 Minimal topology

```text
r01gs namespace
10.2.0.1, UDP source
       |
  port 1, bridge r01grp
       |--- port 2 --- r01g2e counter
       |--- port 3 --- r01g3e counter
       `--- port 4 --- r01g4e counter
```

Every packet carried the same IP destination and destination MAC. The select
test varied the UDP destination port across 10000 through 10059, which creates
60 distinct transport flows rather than 60 packets belonging to one flow. That
distinction is the whole point of a distribution test.

### 2.4 Packet walks for `all`, `select`, and `ff`

For `type=all`, translation enters each bucket carrying the pre-group packet
state, so a mutation in one bucket does not leak into the next. One input packet
can become three output packets while the group's aggregate packet counter still
advances by one.

For `type=select,selection_method=dp_hash`, the first packet has no valid
`dp_hash` yet. OVS emits a datapath hash action and recirculates. On the second
datapath pass `dp_hash` exists, so OVS masks the minimum useful number of hash
bits and maps that value to a weighted bucket. The extra pass is the price paid
for generality: many transport tuples share the single first-stage hash flow,
and only a small set of post-recirculation flows is needed after it.

For `type=ff`, buckets are ordered and OVS takes the first whose `watch_port` or
`watch_group` is live. This is local liveness only. It is not LACP negotiation,
and it is not evidence that any end-to-end remote path works.

### 2.5 Fresh evidence

One `all`-group datagram incremented every bucket exactly once:

```text
group_id=10,packet_count=1,byte_count=43,
bucket0:packet_count=1,byte_count=43,
bucket1:packet_count=1,byte_count=43,
bucket2:packet_count=1,byte_count=43
```

The 60 select-group transport flows spread across all three buckets:

```text
group_id=20,packet_count=60,byte_count=2580,
bucket0:packet_count=22,byte_count=946,
bucket1:packet_count=21,byte_count=903,
bucket2:packet_count=17,byte_count=731
```

The datapath cache exposed both stages of the select path:

```text
recirc_id(0),in_port(5),eth(),eth_type(0x0800),
 ipv4(proto=17,frag=no),packets:23,bytes:989,
 actions:hash(l4(0)),recirc(0x2)

recirc_id(0x2),dp_hash(0xb/0xf),in_port(5),eth(),
 eth_type(0x0800),ipv4(frag=no),packets:4,bytes:172,actions:8
```

The first entry is the pre-hash stage: it matches on almost nothing, hashes on
layer-4 information, and recirculates into context `0x2`. The second entry is a
post-recirculation stage matching only the low four hash bits, `dp_hash(0xb/0xf)`,
and outputting to one port. That mask is the concrete form of "generic datapath
flows" from section 2.4.

The controlled fast-failover rerun started with ports 2 and 3 live. After one
packet, bucket 0 had one packet and bucket 1 had none. Port 2 was then downed:

```text
2(r01g2p): state: LINK_DOWN
3(r01g3p): state: LIVE

group_id=30,packet_count=2,byte_count=86,
bucket0:packet_count=1,byte_count=43,
bucket1:packet_count=1,byte_count=43
```

### 2.6 Implementation in OVS 2.17.9

`xlate_group_action__()` in `ofproto/ofproto-dpif-xlate.c` executes every bucket
for an `all` group but only the chosen bucket for `select` and `ff`.
`pick_dp_hash_select_group()` in `ofproto/ofproto-dpif-xlate.c` triggers hashed
recirculation when no hash is present, then masks `dp_hash` and searches the
mapping for a live bucket. `pick_ff_group()` in `ofproto/ofproto-dpif-xlate.c`
returns the first live bucket. `group_setup_dp_hash_table()` in
`ofproto/ofproto-dpif.c` builds the weighted hash mapping those two consult.

### 2.7 History and the counterfactual

Jarno Rajahalme's 2016 commit
[`53cc166ae5fe`](https://github.com/openvswitch/ovs/commit/53cc166ae5fe7b4d616b5cdd0936911906a6a4f4),
"xlate: Use dp_hash for select groups", introduced this selection method to
reduce upcalls and make datapath flows more generic, explicitly accepting
recirculation as the cost.

Could the requirement be met without it? Yes, and OVS still can: it can hash
OpenFlow-visible fields during translation and pick a bucket then. The cost
appears in caching. Because that choice depends on the hashed header fields, the
resulting datapath flow must match those fields, so many transport tuples each
need their own entry and their own first-packet upcall. The `dp_hash` method
moves the dependency onto a datapath-computed value so the pre-hash flow can
wildcard the tuple. That is the precise technical boundary the commit crossed.

Selection methods and their scope are documented in the `group` and `bundle`
action sections of
[`Documentation/ref/ovs-actions.7.rst`](https://github.com/openvswitch/ovs/blob/v2.17.9/Documentation/ref/ovs-actions.7.rst).

### 2.8 Troubleshooting

```bash
ovs-ofctl -O OpenFlow15 dump-groups BRIDGE
ovs-ofctl -O OpenFlow15 dump-group-stats BRIDGE
ovs-ofctl -O OpenFlow15 dump-ports-desc BRIDGE
ovs-appctl ofproto/trace BRIDGE 'in_port=1,udp,...'
ovs-appctl dpif/dump-flows BRIDGE | grep -E 'hash|dp_hash|recirc_id'
```

Check bucket liveness before blaming the hash, because a "wrong" bucket is
correct behavior when another bucket is not live. If the choice is still
unclear, enable `ofproto_dpif_xlate:dbg` for one packet, then restore `INFO`.
Use many distinct tuples: repeating one five-tuple tests stickiness, not
balancing.

### 2.9 What this proves, and what it does not

Proved: `all` replicated to every bucket once; `dp_hash` select produced the
two-stage hash-then-recirculate datapath structure and distributed 60 tuples
across three buckets; downing a watched port moved the next packet to the next
`ff` bucket.

Not proved: that the split will be even, or that any particular tuple lands on
any particular bucket on another run. The 22, 21, 17 split is one sample. The
failover result also says nothing about convergence time on real hardware, and
`ff` detects only the watched local liveness signal.

## 3. Conntrack NAT: mutation in one direction, reversal in the other

### 3.1 In one sentence

NAT needs conntrack because a translation must be chosen once, remembered for
the connection's life, and undone on replies; and once the header is mutated,
the original value survives only inside conntrack, not in the packet.

### 3.2 Scope note relative to Lab 24

Lab 24 already runs SNAT with `ct(commit,zone=2210,nat(src=192.0.2.1),table=20)`
and already makes the key state-carrier point: no register is needed to
remember a pre-NAT source, because `ct_nw_src` and `ct_nw_dst` expose the
original-direction tuple as read-only fields after tracking. This section does
not relitigate that. It adds what Lab 24 leaves out: DNAT, reverse translation
on the reply path, and the discipline of watching the mutation from both sides
at once.

### 3.3 Why the mechanism exists

A stateless rewrite can change an address on one packet. It cannot recognize
later packets of the same connection, cannot choose a translation once and keep
it, and cannot reverse itself on the reply. NAT therefore needs two distinct
things: conntrack, to classify a packet against persistent connection state; and
a stored translation associated with that connection.

Keep conntrack and recirculation separate even though they interact here.
Conntrack supplies new facts, such as `+trk`, `+new`, `+est`, and direction.
Recirculation is the mechanism that returns the packet, now carrying those
facts, to a later OpenFlow table. A `recirc_id` identifies saved OVS translation
context; the conntrack entry is separately keyed by zone and tuples.

### 3.4 Minimal topology and flow policy

```text
r01nc client                                        r01ns server
10.3.0.1, 02:03:00:00:00:01                        10.3.0.2, 02:03:00:00:00:02
       | OpenFlow 1                              OpenFlow 2 |
       `---------------- bridge r01nat --------------------'

SNAT address:          10.3.0.254
DNAT virtual address:  10.3.0.100
conntrack zone:        3101
```

Static neighbor entries removed ARP from the experiment. Table 0 sent untracked
IPv4 packets through `ct(table=1,zone=3101,nat)`. Table 1 committed a new
forward connection with either source or destination NAT, sent forward traffic
to port 2, and sent established reverse traffic to port 1.

The dedicated zone matters. Two tenants can carry identical IP tuples without
sharing state if they use different zones, because the zone is part of the
conntrack lookup context. The zone is never carried on the wire.

### 3.5 SNAT packet state

| Observation point | Request, source to destination | Reply, source to destination |
|---|---|---|
| Client interface | `10.3.0.1` to `10.3.0.2` | `10.3.0.2` to `10.3.0.1` |
| Server interface | `10.3.0.254` to `10.3.0.2` | `10.3.0.2` to `10.3.0.254` |
| Zone 3101 entry | Original tuple starts `10.3.0.1` to `10.3.0.2` | Reply tuple starts `10.3.0.2` to `10.3.0.254` |

The first packet is `-trk`. The conntrack lookup makes it `+trk+new` in table 1.
The commit chooses and stores source `10.3.0.254`, mutates the packet, and sends
it on. The reply is looked up with a bare `nat`; conntrack recognizes the reply
tuple and reverses the mutation before output to the client.

```text
# client r01nce
IP 10.3.0.1 > 10.3.0.2: ICMP echo request
IP 10.3.0.2 > 10.3.0.1: ICMP echo reply

# server r01nse
IP 10.3.0.254 > 10.3.0.2: ICMP echo request
IP 10.3.0.2 > 10.3.0.254: ICMP echo reply
```

```text
icmp src=10.3.0.1 dst=10.3.0.2 type=8 code=0 id=40027
     src=10.3.0.2 dst=10.3.0.254 type=0 code=0 id=40027
     mark=0 zone=3101 use=1
```

### 3.6 DNAT packet state

| Observation point | Request, source to destination | Reply, source to destination |
|---|---|---|
| Client interface | `10.3.0.1` to VIP `10.3.0.100` | VIP `10.3.0.100` to `10.3.0.1` |
| Server interface | `10.3.0.1` to real `10.3.0.2` | Real `10.3.0.2` to `10.3.0.1` |

The client never sees the real server address, and the server never sees the VIP
as a request destination. This is the table to internalize: a later OpenFlow
table reading `nw_dst` reads whatever value exists at that stage, not an
automatically preserved pre-NAT header. Where the original-direction tuple is
required, match the `ct_*` fields after tracking, exactly as Lab 24 argues, or
save the value explicitly before the mutation.

```text
# client
IP 10.3.0.1 > 10.3.0.100: ICMP echo request
IP 10.3.0.100 > 10.3.0.1: ICMP echo reply

# server
IP 10.3.0.1 > 10.3.0.2: ICMP echo request
IP 10.3.0.2 > 10.3.0.1: ICMP echo reply

# conntrack -L -w 3101 -o extended
icmp src=10.3.0.1 dst=10.3.0.100 type=8 code=0 id=42903
     src=10.3.0.2 dst=10.3.0.1 type=0 code=0 id=42903
     mark=0 zone=3101 use=1
```

Table 0 counted two packets, the new-connection DNAT rule counted the request,
and the established reverse rule counted the reply.

### 3.7 Implementation, in the two layers it spans

Userspace, verified in OVS v2.17.9: `compose_conntrack_action()` in
`ofproto/ofproto-dpif-xlate.c` validates and encodes the datapath conntrack
action, handles the table recirculation, and records which fields the
translation depended on.

Kernel, as it actually ran here: the executing module was the in-tree
`openvswitch` module shipped with Linux 5.15.0-187, built from the kernel's own
`net/openvswitch` directory rather than from the OVS tree. `ovs_ct_execute()`
prepares the packet and chooses lookup versus commit, `ovs_ct_commit()` confirms
the connection, and `ovs_ct_nat_execute()` applies Netfilter NAT. All three
symbols were confirmed present in the loaded module by reading `/proc/kallsyms`.
That is the honest limit of proof available on this host, because only kernel
headers are installed and the kernel's conntrack source was never opened here;
so the symbol names are verified, while their exact kernel file is asserted from
upstream convention rather than read.

Be careful with a citation trap here. OVS v2.17.9 also ships its own copy of the
module under `datapath/`, and `ovs_ct_execute()`, `ovs_ct_commit()`,
`ovs_ct_nat_execute()`, and `ovs_ct_nat()` all exist in `datapath/conntrack.c`
in that tree. Citing that file for this experiment would be the wrong evidence
layer: `OVS_CHECK_LINUX` in `acinclude.m4` refuses to build the bundled datapath
against anything newer than Linux 5.8.x, this host runs 5.15, and no module was
built from the OVS tree. The bundled copy is useful for reading upstream-derived
logic; it is not what executed.

### 3.8 History and the counterfactual

Joe Stringer's 2015 commit
[`07659514c3c1`](https://github.com/openvswitch/ovs/commit/07659514c3c1e8998a4935a998b627d716c559f9),
"Add support for connection tracking", introduced OVS conntrack including
zones, commit, and reinjection carrying `ct_state`. A first user-visible NAT
interface followed in 2015 and was then deliberately reverted before the 2.5
release because it was still changing. Jarno Rajahalme's 2016 commit
[`f8f97cdce9ad`](https://github.com/openvswitch/ovs/commit/f8f97cdce9ad3a8af32c05280a9e852372c7fba8),
"datapath: Interface with NAT", established the NAT execution path that the
2.17.9-era code reflects.

That order matters for the mental model: conntrack was already useful for
stateful policy before stabilized NAT existed. Without stateful NAT an operator
could still rewrite headers statelessly, but would have to author and maintain
the reverse rules by hand, and could not get per-connection mapping or
collision handling out of those rewrites at all.

The `ct(commit,...)` action section of
[`Documentation/ref/ovs-actions.7.rst`](https://github.com/openvswitch/ovs/blob/v2.17.9/Documentation/ref/ovs-actions.7.rst)
defines commit, zones, NAT ranges, and the recirculation model. For tested
behavior, `tests/system-traffic.at` contains 27 NAT-related conntrack tests,
including `conntrack - simple SNAT`, `conntrack - simple DNAT`,
`conntrack - more complex DNAT`, `conntrack - SNAT with port range`,
`conntrack - all-zero IP SNAT`, and `conntrack - ICMP related with NAT`.

### 3.9 Troubleshooting and DEBUG

```bash
ovs-ofctl -O OpenFlow13 dump-flows BRIDGE
ovs-appctl ofproto/trace BRIDGE 'in_port=1,ct_state=-trk,icmp,...'
ovs-appctl dpif/dump-flows BRIDGE | grep -E 'ct\(|ct_state|recirc_id'
conntrack -L -w 3101 -o extended
tcpdump -eni CLIENT_IF icmp
tcpdump -eni SERVER_IF icmp
```

Check both capture points before concluding that NAT failed, because seeing the
original address on the client side is the expected result, not a symptom. Use
`conntrack -E -w 3101` when the unknown is entry creation or destruction. Do
not reach for `-z` to select a zone: in conntrack-tools 1.4.6 `-z` zeroes
counters and `-w` selects the zone. If userspace evidence is inconclusive,
enable `ofproto_dpif_xlate:dbg` for one reproduction and restore `INFO`;
kernel-side failures need `dmesg` as well.

### 3.10 What this proves, and what it does not

Proved: IPv4 ICMP address translation in both directions, in zone 3101, on this
kernel, with the mutation visible at the server boundary and reversed at the
client boundary.

Not proved: TCP or UDP port translation, address pools, pool exhaustion,
fragment handling, conntrack helpers, or concurrent connections. Nothing here
measures behavior under collision either.

## 4. Meters, queues, shaping, and policing are four different controls

### 4.1 In one sentence

These four are not four spellings of "rate limit": they act at different points,
and only two of them enforce a rate at all.

### 4.2 Start from where congestion is controlled

| Mechanism | Configured in | Acts where | Excess traffic |
|---|---|---|---|
| Ingress policing | OVSDB `Interface` columns | As traffic enters OVS from that interface | Dropped |
| OpenFlow meter | The OpenFlow pipeline | At the meter instruction | Band action, commonly drop |
| `set_queue` | An OpenFlow action | Writes a queue selection into packet processing state | Not rate-limited by itself |
| Egress shaping | OVSDB `QoS` and `Queue`, realized by Linux `tc` | The egress scheduler on a port | Delayed inside queue limits, then possibly dropped |

A policer never smooths a burst by waiting, because it has nowhere to put the
packet. A shaper does exactly that. A meter can protect any pipeline-selected
class and exports OpenFlow statistics. `set_queue` only names a queue: it does
not create the queue and it supplies no rate.

### 4.3 Topology and measurement method

The traffic test reused the direct two-port path between `10.3.0.1` and
`10.3.0.2`. A TCP listener ran in the server namespace; the client sent bytes
from `dd` through `nc -N`; GNU `time` measured completion. Each control was
removed before the next was applied.

This is a functional measurement, not a benchmark. A veth path has no physical
line rate, the transfers were small, and TCP recovery amplifies the elapsed-time
effect of drops. Treat elapsed seconds as a coarse signal and the counters as
the actual evidence.

### 4.4 Baseline, and the negative control that matters most

The unregulated 4 MiB transfer finished below the timer's resolution:

```text
--- unregulated 4 MiB TCP baseline ---
elapsed=0.00 s
```

The negative control installed `set_queue:7,output:2` while the egress port had
no QoS reference, no QoS row, no Queue row, and only `qdisc noqueue`:

```text
name                : r01nsp
qos                 : []
qdisc noqueue 0: root refcnt 2
elapsed=0.00 s
```

This is the single most useful result in the section, and it directly explains
an oddity in the existing curriculum: Lab 24 emits
`actions=set_queue:{queue},resubmit(,33)` with no QoS or Queue row anywhere in
the repository. That action selects nothing enforceable. It is harmless there,
because Lab 24 is studying action encoding rather than rate control, but nobody
should read it as rate limiting.

### 4.5 Ingress policing

The client-facing OVS interface was set to 1000 kbit/s with a 100 kbit burst.
OVS installed a Linux ingress qdisc with a `matchall` police action:

```text
qdisc ingress ffff: parent ffff:fff1
filter ingress protocol all pref 1 matchall chain 0
 action order 1: police rate 1Mbit burst 12800b mtu 64Kb action drop/continue
```

A 2 MiB TCP transfer took 34.88 seconds, after which `tc` reported:

```text
Sent 2915568 bytes 1949 pkt (dropped 484, overlimits 484 requeues 0)
```

The wire carried more than 2 MiB because TCP retransmitted the dropped
segments. The `dropped 484` counter is the proof of discard at ingress; the
elapsed time alone would never have told you *where* the loss happened.

### 4.6 OpenFlow meter

Meter 1 used the `kbps`, `burst`, and `stats` flags with a drop band at
1000 kbit/s and a 100 kbit burst, applied to traffic from port 1. The same 2 MiB
transfer took 38.74 seconds:

```text
meter:1 flow_count:0 packet_in_count:1983 byte_in_count:3027338
0: packet_count:540 byte_count:834936
```

The band counters, not the slow transfer, are what prove the meter dropped 540
packets. Two readings of this output need care. `flow_count:0` is not a
contradiction: it counts flows referencing the meter at the moment of the query,
and the measured flow had already been replaced by then, while the meter keeps
its own accumulated packet and byte counts.

The second reading is an open question worth a follow-up lab. Dividing gives
about 1527 bytes per metered packet and about 1546 bytes per dropped packet,
and `1983 * 1514` is 3002262, which is less than the reported 3027338. So the
metered buffers were, on average, larger than a maximum 1500-MTU Ethernet
frame. The arithmetic is certain; the cause is not established here. The
plausible explanation is that segmentation offload handed the datapath buffers
larger than one wire frame, which would mean meter byte counts describe
datapath buffers rather than wire frames. That is an inference, not a verified
claim, and it should be tested by re-running with offload disabled.

Meters earn their place when rate policy should follow OpenFlow classification
rather than a whole interface. With a drop band they are still policers, not
queues, and TCP reacts to their drops with retransmission and a reduced window.

### 4.7 Queue selection plus `linux-htb` shaping

The positive test attached this structure to egress port `r01nsp`:

```text
Port r01nsp
  qos -> QoS type=linux-htb, other_config:max-rate=100000000
           queues:7 -> Queue other_config:max-rate=2000000
```

Linux realized queue ID 7 as class `1:8`, offset by one in this implementation,
which is a detail that costs people time when they go looking for class `1:7`.
With `set_queue:7,output:2`, a 2 MiB transfer took 8.75 seconds:

```text
class htb 1:8 parent 1:fffe rate 12Kbit ceil 2Mbit
 Sent 2192926 bytes 1451 pkt (dropped 0, overlimits 688 requeues 0)
 backlog 66b 1p requeues 0
```

Read this against section 4.5 and the contrast is the lesson. `dropped 0` with
a non-empty `backlog` is shaping: packets waited. In HTB, `overlimits` records
occasions when the class could not send immediately; it is not a drop counter.
Compare with the policer, which showed `dropped 484` and no backlog at all.

### 4.8 Implementation in OVS 2.17.9

`xlate_meter_action()` in `ofproto/ofproto-dpif-xlate.c` translates an OpenFlow
meter into a datapath meter action where the datapath supports one, and the
datapath's meter execution maintains the statistics returned through OpenFlow.

`xlate_set_queue_action()` in `ofproto/ofproto-dpif-xlate.c` maps an OpenFlow
queue ID to a datapath packet priority through `dpif_queue_to_priority()`. If
that mapping fails, the function takes the empty branch and leaves
`flow.skb_priority` untouched, and its comment records that the warning was
already logged by the callee rather than by this function. So the failure mode
is silent at this layer and creates no configuration, which is precisely the
behavior section 4.4 measured from the outside.

`netdev_linux_set_policing()` in `lib/netdev-linux.c` constructs the Linux
ingress policing state, and `netdev_linux_set_qos()` in `lib/netdev-linux.c`
selects and installs the requested Linux QoS discipline.

### 4.9 History and the counterfactual

Ben Pfaff's 2010 commit
[`c1c9c9c4b636`](https://github.com/openvswitch/ovs/commit/c1c9c9c4b636ab2acf2f75024c282a9a497ca9a9),
"Implement QoS framework", introduced the QoS framework together with
`linux-htb`. Jarno Rajahalme's 2017 commit
[`076caa2fb077`](https://github.com/openvswitch/ovs/commit/076caa2fb077d7ef526fdad1bea62c7057555180),
"ofproto: Meter translation", added datapath translation of OpenFlow meter
instructions.

Before meter translation existed the requirement was still reachable: an
operator could police with Linux `tc` or arrange slow-path handling. What was
not reachable was cached datapath execution of an OpenFlow meter instruction.
The cost of the workaround landed as less flexible per-interface policy, more
userspace work per packet, or externally managed traffic control that OpenFlow
could not see.

The `QoS` and `Queue` tables in `vswitchd/vswitch.xml` define the persistent
configuration. The operational split between policing and shaping is described
in the [OVS QoS FAQ](https://docs.openvswitch.org/en/stable/faq/qos/), and the
`meter` and `set_queue` action syntax is in
[`Documentation/ref/ovs-actions.7.rst`](https://github.com/openvswitch/ovs/blob/v2.17.9/Documentation/ref/ovs-actions.7.rst).

### 4.10 Troubleshooting and DEBUG

Correlate every layer, because no single one of these can substitute for
another:

```bash
ovs-vsctl list Interface PORT
ovs-vsctl list Port PORT
ovs-vsctl list QoS
ovs-vsctl list Queue
ovs-ofctl -O OpenFlow13 dump-flows BRIDGE
ovs-ofctl -O OpenFlow13 dump-meters BRIDGE
ovs-ofctl -O OpenFlow13 meter-stats BRIDGE
tc -s qdisc show dev PORT
tc -s class show dev PORT
tc -s filter show dev PORT parent ffff:
ip -s link show PORT
```

A meter counter proves meter processing; a `tc` class counter proves Linux
scheduling. Use `netdev_linux:dbg` temporarily when OVSDB looks right but `tc`
state does not, then restore `INFO`. Always measure a baseline and keep the
direction, size, and transport identical between comparisons.

### 4.11 What this proves, and what it does not

Proved: `set_queue` alone enforced nothing; ingress policing dropped packets at
interface ingress; the meter's drop band dropped 540 packets; `linux-htb` queued
packets with zero drops and a real backlog.

Not proved: any statement about capacity, precision, or fairness. The timings
are behavioral, not quantitative. The meter byte-accounting question in section
4.6 is explicitly unresolved.

## 5. Bonding and LACP: one logical OVS port over several links

### 5.1 In one sentence

A bond makes several links one OVS port and decides ingress admissibility,
output member choice, and failure handling; LACP is a separate negotiation that
decides only which members are *eligible* for the bond to choose among.

### 5.2 Why the mechanism exists

Parallel links create two requirements: a single failure must not disconnect the
logical port, and traffic may need more than one member. Simply adding parallel
switching links creates a loop instead. A bond resolves both by presenting one
OVS port and defining admissibility, output selection, failure handling, and
load accounting. LACP adds an on-wire negotiation so that both endpoints agree
which members belong to the same aggregation and may collect and distribute.

### 5.3 Two-bridge topology

```text
r01ha 10.5.0.1                                      r01hb 10.5.0.2
       |                                                     |
   bridge r01ba                                         bridge r01bb
       |                                                     |
   port r01bonda                                       port r01bondb
       | r01a1 ================================ r01b1 |
       | r01a2 ================================ r01b2 |

Each run of equals signs is an independent veth link.
```

Both ends began as `active-backup` with member 1 as primary, then were
reconfigured to `balance-tcp` with `lacp=active` and fast LACP timing.

### 5.4 Mode comparison

| Mode | Output key | Peer coordination | Main limitation |
|---|---|---|---|
| `active-backup` | One active member | Not required | No aggregate transmit bandwidth |
| `balance-slb` | Source MAC plus VLAN hash | Not required | One source MAC and VLAN stays on one member; needs special learning and reflection rules |
| `balance-tcp` | Layer 2, 3, and 4 flow information | Successful LACP normally required | One transport flow stays on one member, so the benefit needs many flows |

This table is where the section 0.3 confusion gets settled. LACP does not choose
a link per packet. It negotiates member eligibility and aggregation state. The
bond mode then chooses output members from among the eligible links.

### 5.5 Active-backup: packet walk and evidence

Both ports initially reported member 1 active with both members enabled, and two
pings succeeded. Setting `r01a1` down removed carrier from both ends of that
virtual link, and both bonds moved to member 2:

```text
---- r01bonda ----
bond_mode: active-backup
active-backup primary: r01a1
active member mac: ae:82:80:30:69:dc(r01a2)

member r01a1: disabled
  may_enable: false
member r01a2: enabled
  active member
  may_enable: true
```

Both post-failure pings succeeded. On ingress, `active-backup` normally rejects
data arriving on a backup member; on output, every flow uses the current active
member. Gratuitous learning packets help a physical peer relearn after a member
change, though that behavior was not separately captured in this run.

### 5.6 `balance-tcp` with LACP: packet walk and evidence

After five seconds both members on both bonds were `current attached`, with
actor and partner state including `aggregation synchronized collecting
distributing`:

```text
---- r01bonda ----
status: active negotiated
lacp_time: fast

member: r01a1: current attached
actor state: activity timeout aggregation synchronized collecting distributing
partner state: activity timeout aggregation synchronized collecting distributing

member: r01a2: current attached
actor state: activity timeout aggregation synchronized collecting distributing
partner state: activity timeout aggregation synchronized collecting distributing
```

Twenty UDP five-tuples were then sent. The first burst favored one member
heavily, which is valid rather than a bug: `balance-tcp` maintains 256 hash
buckets and moves loaded buckets periodically, so it promises eventual
rebalancing, not immediate round-robin placement. After a rebalance interval,
`bond/show` listed nine loaded hashes on `r01a1` and ten on `r01a2`. Repeating
the same 20 flows then moved both counters:

```text
# before
r01a1 tx_packets=2069 tx_bytes=291236
r01a2 tx_packets=57   tx_bytes=6384

# after
r01a1 tx_packets=3071 tx_bytes=433484
r01a2 tx_packets=1059 tx_bytes=148632
```

Each member gained exactly 1002 packets: 1000 data packets plus control or
background traffic. That symmetry is the evidence of genuine multi-member use
after load accounting and rebalance.

Finally `r01a1` was disabled. Its LACP state became `defaulted detached` with
`may_enable: false`, while `r01a2` stayed `current attached`, synchronized,
collecting, and distributing. Both post-failure pings succeeded.

### 5.7 Implementation in OVS 2.17.9

`bond_check_admissibility()` in `ofproto/bond.c` applies different ingress rules
for negotiated LACP, active-backup, balance-SLB, and balance-TCP.
`bond_choose_output_member()` in `ofproto/bond.c` returns the member selected
for a packet and logical VLAN. `bond_rebalance()` in `ofproto/bond.c` accounts
byte load, sorts the 256 bond hashes, and migrates hashes once the imbalance
crosses its thresholds, which is the code behind the delayed rebalancing seen in
section 5.6. `lacp_run()` in `lib/lacp.c` advances receive timers, moves members
between current, expired, and defaulted state, updates attachment, and sends
LACP PDUs.

### 5.8 History and the counterfactual

Ethan Jackson's 2011 commit
[`9f5073d8a8c6`](https://github.com/openvswitch/ovs/commit/9f5073d8a8c6c21c4e72660b8478a0e9d78764be),
"vswitchd: Implement balance-tcp bonding", brought layer-4 information into the
hash. Andy Zhou's 2014 commit
[`adcf00ba35a0`](https://github.com/openvswitch/ovs/commit/adcf00ba35a0ce9cf2f1a84bce44559eab1f83a1),
"ofproto/bond: Implement bond megaflow using recirculation", added bond
recirculation and hidden post-recirculation rules.

The counterfactual for the 2014 commit is the same shape as the group story in
section 2.7, which is why the two are worth learning together. Bonding worked
without it; member selection was never the problem. The problem was caching,
because a datapath flow whose output depended on a changing bond choice could
not be kept generic. Recirculation split the decision so the pre-recirculation
flow stays broad, which is the same trade `dp_hash` select groups make.

The [OVS bonding documentation](https://docs.openvswitch.org/en/stable/topics/bonding/)
covers admissibility, learning, hash assignment, rebalancing, and gratuitous
learning packets. The `lacp` and `bond_mode` columns of the `Port` table in
`vswitchd/vswitch.xml` define the configuration values.

### 5.9 Troubleshooting and DEBUG

```bash
ovs-vsctl list Port BOND
ovs-vsctl list Interface MEMBER
ovs-appctl bond/show BOND
ovs-appctl lacp/show BOND
ovs-appctl dpif/dump-flows BRIDGE | grep recirc_id
ip -s link show MEMBER
tcpdump -eni MEMBER ether proto 0x8809
```

Enable `lacp:dbg` and `bond:dbg` only long enough to capture one negotiation or
failure, then restore both to `INFO`. Correlate the same timestamp across
carrier state and an LACPDU capture. `current attached` is much stronger
evidence than merely seeing LACPDUs transmitted, and a live carrier does not
prove that the partner placed the member in the same aggregator.

### 5.10 What this proves, and what it does not

Proved: carrier-driven failover between these virtual links in `active-backup`;
successful LACP negotiation to `current attached` on both members; multi-member
transmission after a rebalance interval in `balance-tcp`; and continued
connectivity after disabling one negotiated member.

Not proved: any loss measurement during transition, because traffic resumed
after a deliberate two-second convergence wait. Nothing here measures
convergence on real optics, tests a hardware LACP partner, or promises equal
byte distribution for arbitrary flow sizes. A single TCP connection still cannot
be split packet by packet without causing reordering.

## 6. Cross-mechanism comparison

| Question the packet raises | Mechanism that answers it | State that must exist afterward |
|---|---|---|
| "The kernel cache cannot decide this packet yet" | Datapath miss upcall | A new or updated datapath flow may be installed |
| "A controller should receive this packet" | OpenFlow `packet-in` | A controller connection and async message policy |
| "Which outputs, or which live backup, should this rule use?" | OpenFlow group | Buckets, weights, and liveness |
| "Which packets belong to this connection, and which mapping was chosen?" | Conntrack plus NAT | Zone-scoped original and reply tuples |
| "Should this classified traffic be allowed to exceed a rate?" | OpenFlow meter | Meter tokens and statistics |
| "Which egress service class should carry it?" | `set_queue` plus a configured QoS and Queue | Packet priority and an egress qdisc class |
| "Which physical member represents this logical port?" | Bond, optionally with LACP | Member eligibility, hash mapping, partner state |

The common thread is that a rich policy gets compiled into observable execution
state. The differences that matter are who owns that state, how long it lives,
and which boundary can observe it.

Two of the five sections also converge on one design pattern worth naming,
because seeing it twice is what makes it stick. Both `dp_hash` select groups
(section 2.7) and bond recirculation (section 5.8) exist not to make a decision
possible, but to move a decision off the fields a megaflow would otherwise have
to match, so the cached flow can stay generic. That is the recurring OVS trade:
spend one recirculation to buy a much broader cache entry.

## 7. Diagnostic command index

| Evidence layer | Primary commands | Fields worth reading |
|---|---|---|
| OVSDB | `ovs-vsctl show`, `list Interface`, `list Port`, `list QoS`, `list Queue` | Requested configuration and row references |
| OpenFlow | `ovs-ofctl dump-flows`, `dump-groups`, `dump-group-stats`, `meter-stats`, `monitor` | Rule, group, meter, and packet-in counters |
| Translation | `ovs-appctl ofproto/trace` | Tables, matched rules, resulting datapath actions |
| Datapath | `ovs-appctl dpif/show`, `dpif/dump-flows` | Hits, misses, masks, actions, `recirc_id`, `dp_hash`, `ct_state` |
| Conntrack | `conntrack -L -w ZONE -o extended`, `conntrack -E -w ZONE` | Original and reply tuples, zone, protocol state |
| Linux traffic control | `tc -s qdisc`, `tc -s class`, `tc -s filter` | Drops, overlimits, backlog, class bytes |
| Link and bond | `ip -s link`, `bond/show`, `lacp/show` | Carrier, member counters, eligibility, negotiation |
| Wire | `tcpdump -eni IFACE` | Headers before and after mutation, LACPDUs, loss clues |
| Daemon | `vlog/list`, targeted `vlog/set MODULE:dbg` | Events that counters alone cannot distinguish |

When counters matter, record a baseline, generate only controlled traffic, run
`ovs-appctl revalidator/wait`, then compare the delta. That wait synchronizes
datapath statistics with userspace revalidation; it does not create traffic and
does not stop a flow from aging out later.

## 8. Evidence boundaries

### 8.1 What the run established

- A miss upcall occurred with no `packet-in`, and a cached userspace action
  produced a `packet-in` with no new miss.
- `all`, `dp_hash` select, and watched-port fast failover produced the expected
  group counters and the expected two-stage datapath structure.
- Zone-3101 SNAT and DNAT mutated headers at the server boundary and reversed
  those mutations at the client boundary.
- Policing and the meter dropped packets, `linux-htb` queued them with no drops,
  and `set_queue` alone enforced nothing.
- Active-backup and negotiated balance-TCP both survived one member failure, and
  many transport flows used both members after a rebalance interval.

### 8.2 What stayed outside the evidence

The run did not touch DPDK, hardware offload, IPv6, tunnels, physical NIC queue
drivers, a hardware LACP partner, controller failover, NAT pools, TCP port
translation, or production-scale fairness. Veth carrier transitions are cleaner
and more deterministic than real optics and remote failure domains. The timings
demonstrate behavior, not capacity or precision. Section 4.6 additionally leaves
one arithmetic observation deliberately unexplained.

### 8.3 Source hierarchy used throughout

Userspace implementation claims were verified against immutable OVS v2.17.9
source. Kernel claims name the in-tree Linux 5.15 module and state how they were
checked. Documentation defines intended user-visible behavior. Tests show what
the project checks. Git history explains motivation and prior limits. The
OpenFlow specification defines protocol objects. The transcripts show what this
host executed. An analogy or an inference never overrides any of these, and
section 4.6 is labelled as inference for exactly that reason.

Primary upstream references:

- [OVS actions manual](https://docs.openvswitch.org/en/stable/ref/ovs-actions.7/)
- [OVS QoS FAQ](https://docs.openvswitch.org/en/stable/faq/qos/)
- [OVS bonding internals](https://docs.openvswitch.org/en/stable/topics/bonding/)
- [OVS v2.17.9 source tree](https://github.com/openvswitch/ovs/tree/v2.17.9)
- [OpenFlow Switch Specification 1.3.5](https://opennetworking.org/wp-content/uploads/2014/10/openflow-switch-v1.3.5.pdf)

### 8.4 Cleanup audit

The final audit reported no `r01` namespaces, no `r01` interfaces, no
report-owned datapath, an empty conntrack zone 3101, and no OVS daemon process.
The private upcall log level was restored from `DBG` to `INFO` before the daemon
was stopped, and QoS and Queue rows were detached and destroyed before bridge
deletion.

## 9. Errata: corrections applied in this revision

The first version of this report was re-audited against the v2.17.9 tree and the
running host. All 20 cited code objects exist in the files named, and all 7
cited commit hashes resolve with the stated authors and years. Four items were
corrected, and they are listed here so that anyone holding the earlier version
knows what changed.

| Item | The earlier claim | The correction |
|---|---|---|
| Kernel conntrack citations | Cited `ovs_ct_execute()`, `ovs_ct_commit()`, `ovs_ct_nat_execute()`, and `ovs_ct_nat()` in `datapath/conntrack.c` as "the kernel module" | Those names do exist in OVS's bundled copy, but `OVS_CHECK_LINUX` in `acinclude.m4` refuses kernels newer than 5.8.x and this host runs 5.15, so the bundled module cannot have executed. Section 3.7 now attributes the executing code to the in-tree Linux 5.15 `openvswitch` module and states that three of the symbols were confirmed in the loaded module through `/proc/kallsyms`. |
| Test citation | "System tests named `conntrack - NAT` in `tests/system-traffic.at`" | No test carries that name. Section 3.8 now names real tests, including `conntrack - simple SNAT`, `conntrack - simple DNAT`, and `conntrack - all-zero IP SNAT`, out of 27 NAT-related conntrack tests. |
| `xlate_set_queue_action()` | "leaves packet priority unchanged and logs a warning" | The function logs nothing. On failure it takes an empty branch whose comment records that `dpif_queue_to_priority()` already logged. Section 4.8 now attributes the warning correctly. |
| `process_upcall()` | Described as having `MISS_UPCALL`, `SLOW_PATH_UPCALL`, and `CONTROLLER_UPCALL` cases | Accurate but incomplete; it switches over seven cases. Section 1.6 now names the other four so an unexpected upcall type in a log is recognizable. |

Two structural gaps were also closed. The earlier version never referenced
`labs/` at all, so it presented five mechanisms as missing without showing the
audit; section 0.2 now shows it. And that audit revealed that conntrack NAT was
not fully missing, since Lab 24 already runs SNAT and already teaches
`ct_nw_src` preservation, so section 3 was rescoped onto DNAT and the reverse
path instead of re-presenting Lab 24's material as new.

## 10. Suggested next labs

Ordered by how much each one closes a gap that section 0.2 identified.

1. **Meters and queues**, the largest hole, since `labs/` has nothing. Compare a
   meter band against two HTB queues under simultaneous competing TCP flows,
   reading backlog and latency, and resolve the section 4.6 byte-accounting
   question by repeating the meter test with segmentation offload disabled.
2. **Bonding and LACP**, the second largest hole. Capture LACPDUs and gratuitous
   learning packets across a link failure, then compare `active-backup`,
   `balance-slb`, and `balance-tcp` on the same traffic.
3. **Groups**, building on Lab 22's single `type=all` group. Modify weighted
   select-group buckets while traffic runs and measure cache revalidation and
   flow remapping.
4. **Upcalls versus `packet-in`**, extending Lab 11 with a real controller.
   Compare table-miss reason codes against explicit `controller` actions and
   controller async-message filters.
5. **NAT beyond Lab 24.** Add TCP source-port translation, two zones carrying
   identical tuples, and a deliberate NAT collision.

Preserve the discipline used here in all five: define packet location first,
keep evidence layers separate, baseline the counters, reproduce once, reach for
targeted DEBUG only when counters cannot distinguish the hypotheses, and state
both what a result proves and what it does not.
