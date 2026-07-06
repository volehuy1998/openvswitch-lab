# Lab 13: Conjunctive Matches in Open vSwitch

```topology
                    Phase 13: Conjunctive Match Lab

                     ========== br-conj ==========
                     bridge br-conj (type: system)
                     +---------------------------+
                     |                           |
              port 1 |  port 2           port 3  |
                     +--+------+---------+-------+
                        |      |         |
                   veth-h1-br  veth-h2-br  veth-h3-br
                        |      |         |
                   veth-h1    veth-h2   veth-h3
                        |      |         |
                      ns-h1  ns-h2     ns-h3
                   10.1.0.1 10.1.0.2  10.1.0.3
                (trusted 1)(trusted 2)(server)
```

---

## Background: The Problem That Conjunctive Matches Solve

Imagine you are writing a firewall policy with the following rule:

> Allow TCP traffic from any host in a trusted set to any protected server, but only on specific permitted ports.

The simplest way to express this in standard OpenFlow is to write one rule for every possible combination of (source host, destination host, destination port). If your trusted set has 5 hosts, your protected servers are 5 hosts, and you permit 5 destination ports, you need 5 x 5 x 5 = 125 separate OpenFlow rules. Adding one new trusted host requires writing 25 more rules. This is called the cross-product problem.

The cross-product problem has a serious practical consequence. OpenFlow rules are stored in the OVS classifier. The classifier groups rules into subtables based on which fields each rule matches on. A large number of rules with the same wildcard mask fills a single large subtable, making lookups slower. More rules also means more megaflows, which consume kernel memory and slow down the datapath classifier. The kernel datapath carries a limit on how many wildcard flows it can hold before performance degrades.

Conjunctive matching, introduced in Open vSwitch 2.4, solves this by letting you express multi-dimensional membership tests using independent sets of rules for each dimension, with the intersection defined by an identifier rather than by spelling out every combination.

The term "conjunctive" comes from logic. A conjunction is an "AND" of conditions. The feature implements the idea: "this action fires if condition A is met AND condition B is met AND condition C is met", where each condition is checked by its own independent group of rules.

---

## The Three Pieces of a Conjunctive Match

Every conjunctive match requires exactly three things in the OpenFlow table.

**Piece 1: Clause rules.** These are ordinary-looking rules whose action is `conjunction(id, k/n)` instead of an output or drop. Each clause rule represents membership in one dimension. The `id` is an integer you choose to name this conjunctive group. `k` is the clause number within the group. `n` is the total number of clauses required for a complete match.

**Piece 2: A trigger rule.** This rule has `conj_id=id` as its match field and carries the actual action (such as `output:3` or `drop`). It fires only when the OVS classifier has confirmed that all `n` clause rules for conjunction `id` have been satisfied by the same packet.

**Piece 3: A consistent priority.** All clause rules for a given conjunctive group must have the same priority number. The trigger rule must also have the same priority. This is required because the classifier matches all clause rules simultaneously.

The syntax for a clause rule is:

```
priority=P, <match fields>, actions=conjunction(id, k/n)
```

The syntax for the trigger rule is:

```
priority=P, conj_id=id, actions=<real action>
```

---

## Baseline Evidence: Prove the Starting State

Before creating a single bridge, namespace, or link, capture the starting state of the machine. This proves that nothing is left over from an earlier experiment and makes a failed teardown obvious later. Run all three commands and read their output.

```bash
$ ip netns list
$ ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ ip link show type openvswitch
```

The `ip netns list` command printed nothing, which means no network namespaces exist yet. The `ovs-vsctl show` command printed only the Open_vSwitch root row (UUID `9558b75c-0608-4591-8e7e-b154a0188329`) and the OVS version `2.17.9`, with no bridges listed underneath it. The `ip link show type openvswitch` command printed nothing, which means no OVS internal devices are present. The machine is clean.

---

## Act 1: The Topology

We use three Linux namespaces connected to a single bridge `br-conj`. Host 1 and Host 2 are trusted sources. Host 3 is a protected server.

```bash
$ ip netns add ns-h1
$ ip netns add ns-h2
$ ip netns add ns-h3
$ ip link add veth-h1 type veth peer name veth-h1-br
$ ip link add veth-h2 type veth peer name veth-h2-br
$ ip link add veth-h3 type veth peer name veth-h3-br
$ ip link set veth-h1 netns ns-h1
$ ip link set veth-h2 netns ns-h2
$ ip link set veth-h3 netns ns-h3
$ ip netns exec ns-h1 ip link set veth-h1 address 00:00:10:01:00:01
$ ip netns exec ns-h2 ip link set veth-h2 address 00:00:10:01:00:02
$ ip netns exec ns-h3 ip link set veth-h3 address 00:00:10:01:00:03
$ ip netns exec ns-h1 ip addr add 10.1.0.1/24 dev veth-h1
$ ip netns exec ns-h2 ip addr add 10.1.0.2/24 dev veth-h2
$ ip netns exec ns-h3 ip addr add 10.1.0.3/24 dev veth-h3
$ ip netns exec ns-h1 ip link set veth-h1 up
$ ip netns exec ns-h2 ip link set veth-h2 up
$ ip netns exec ns-h3 ip link set veth-h3 up
$ ip link set veth-h1-br up
$ ip link set veth-h2-br up
$ ip link set veth-h3-br up
$ ovs-vsctl add-br br-conj
$ ovs-vsctl add-port br-conj veth-h1-br
$ ovs-vsctl add-port br-conj veth-h2-br
$ ovs-vsctl add-port br-conj veth-h3-br
$ ovs-ofctl --no-names show br-conj
OFPT_FEATURES_REPLY (xid=0x2): dpid:0000caf1b704d642
n_tables:254, n_buffers:0
capabilities: FLOW_STATS TABLE_STATS PORT_STATS QUEUE_STATS ARP_MATCH_IP
actions: output enqueue set_vlan_vid set_vlan_pcp strip_vlan mod_dl_src mod_dl_dst mod_nw_src mod_nw_dst mod_nw_tos mod_tp_src mod_tp_dst
 1(veth-h1-br): addr:ca:c8:36:8e:51:09
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 2(veth-h2-br): addr:7e:f1:9b:14:84:dc
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 3(veth-h3-br): addr:3a:9f:00:d9:d8:48
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 LOCAL(br-conj): addr:ca:f1:b7:04:d6:42
     config:     PORT_DOWN
     state:      LINK_DOWN
     speed: 0 Mbps now, 0 Mbps max
OFPT_GET_CONFIG_REPLY (xid=0x4): frags=normal miss_send_len=0
```

The three veth ports appear as port numbers 1, 2, and 3. The fourth entry, `LOCAL(br-conj)`, is the bridge's own internal local port. It is created automatically with every bridge and represents the bridge as a host-facing interface. It shows `PORT_DOWN` and `LINK_DOWN` here because we never brought it up or assigned it an address; this lab forwards only between the three veth ports and never uses the local port. The final line, `OFPT_GET_CONFIG_REPLY (xid=0x4): frags=normal miss_send_len=0`, is the switch reporting its fragment-handling mode (`normal`, meaning IP fragments are treated like any other packet) and its miss-send length (0, the buffering setting that is unused on this datapath). The MAC addresses on each port and the datapath id (`dpid`) are generated when the ports and bridge are created, so they will differ on your machine from the values shown here.

Port 1 is connected to trusted Host 1 (10.1.0.1). Port 2 is connected to trusted Host 2 (10.1.0.2). Port 3 is connected to the protected server Host 3 (10.1.0.3).

---

## Act 2: The Cross-Product Problem Without Conjunction

Our policy is: allow TCP traffic from any trusted source host to the protected server, but only on port 80 (HTTP) or port 443 (HTTPS).

The trusted sources are 10.1.0.1 and 10.1.0.2. That gives us two source hosts and two destination ports. Without conjunction, we write one rule for each combination.

```bash
$ ovs-ofctl add-flow br-conj "priority=100,tcp,nw_src=10.1.0.1,tp_dst=80,actions=output:3"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,nw_src=10.1.0.1,tp_dst=443,actions=output:3"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,nw_src=10.1.0.2,tp_dst=80,actions=output:3"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,nw_src=10.1.0.2,tp_dst=443,actions=output:3"
$ ovs-ofctl --no-names dump-flows br-conj | grep -v "priority=0"
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.009s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,nw_src=10.1.0.1,tp_dst=80 actions=output:3
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,nw_src=10.1.0.1,tp_dst=443 actions=output:3
 cookie=0x0, duration=0.004s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,nw_src=10.1.0.2,tp_dst=80 actions=output:3
 cookie=0x0, duration=0.001s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,nw_src=10.1.0.2,tp_dst=443 actions=output:3
```

Two fields in this output are worth naming because they appear on every `ovs-ofctl dump-flows` capture in this lab. The first line, `NXST_FLOW reply (xid=0x4):`, is the header of the OpenFlow reply message that carries the flow list; `NXST_FLOW` is the Nicira extended statistics request that `ovs-ofctl` uses to retrieve flows, and the `xid` is the transaction id matching the request to its reply. On each flow line, `idle_age=0` reports how many seconds have passed since a packet last matched that flow. It reads 0 here because the flows were just installed and the counter resets to 0 at creation. Both fields are emitted by the tool on this host; we show them verbatim rather than trimming them, because a student reproducing the command will see them and needs to recognize them.

Four rules for two sources and two ports. If you add a third trusted source, you must write two more rules. If you then add a third permitted port, you must write three more rules (one for each trusted source). The number of rules grows as the product of the size of every dimension. With 10 trusted sources and 10 permitted ports, you would need 100 rules. With 100 trusted sources and 100 permitted ports, you would need 10,000 rules.

---

## Act 3: The Same Policy Using Conjunctive Matching

Now we delete those four rules and replace them with a conjunctive version that expresses the same policy.

```bash
$ ovs-ofctl del-flows br-conj
```

The policy has two independent dimensions: membership in the trusted source set, and membership in the permitted port set. We create one group of clause rules for each dimension, give them all the same conjunction id (we choose `1`), and tell OVS there are two clauses in total (`n=2`).

Clause 1/2 covers trusted source hosts. Every trusted source host gets its own rule with `actions=conjunction(1,1/2)`. The notation `1/2` means "this is clause 1 of 2 for conjunction id 1".

Clause 2/2 covers permitted destination ports. Every permitted port gets its own rule with `actions=conjunction(1,2/2)`. The notation `2/2` means "this is clause 2 of 2 for conjunction id 1".

The trigger rule has `conj_id=1` as its match field and `actions=output:3`. This is the rule whose action actually runs when a packet satisfies both clause 1 and clause 2.

```bash
$ ovs-ofctl add-flow br-conj "priority=100,tcp,nw_src=10.1.0.1,actions=conjunction(1,1/2)"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,nw_src=10.1.0.2,actions=conjunction(1,1/2)"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,tp_dst=80,actions=conjunction(1,2/2)"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,tp_dst=443,actions=conjunction(1,2/2)"
$ ovs-ofctl add-flow br-conj "priority=100,conj_id=1,actions=output:3"
$ ovs-ofctl --no-names dump-flows br-conj | grep -v "priority=0"
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.011s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,nw_src=10.1.0.1 actions=conjunction(1,1/2)
 cookie=0x0, duration=0.008s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,nw_src=10.1.0.2 actions=conjunction(1,1/2)
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,tp_dst=80 actions=conjunction(1,2/2)
 cookie=0x0, duration=0.004s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,tp_dst=443 actions=conjunction(1,2/2)
 cookie=0x0, duration=0.001s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,conj_id=1 actions=output:3
```

Five rules replace the four cross-product rules. At this scale the saving is small. The advantage grows substantially when the sets are larger, which Act 6 demonstrates with numbers.

### What happens inside OVS when a packet arrives

Consider a TCP packet from 10.1.0.1 destined to port 80 on host 10.1.0.3.

The OVS classifier scans the table and finds all rules whose match conditions the packet satisfies. It finds three such rules.

The first is `tcp,nw_src=10.1.0.1`, whose action is `conjunction(1,1/2)`. The classifier records that clause 1 of conjunction id 1 is satisfied.

The second is `tcp,tp_dst=80`, whose action is `conjunction(1,2/2)`. The classifier records that clause 2 of conjunction id 1 is satisfied.

At this point, conjunction id 1 has all required clauses satisfied. The classifier performs a second internal lookup using `conj_id=1` as the match field and finds the trigger rule `conj_id=1,actions=output:3`.

The trigger rule's action runs: the packet is forwarded to port 3.

Now consider a TCP packet from 10.1.0.1 destined to port 22 (SSH). The first rule `tcp,nw_src=10.1.0.1` matches: clause 1 is satisfied. But no clause-2 rule matches `tp_dst=22`, because we only installed rules for ports 80 and 443. Conjunction id 1 is incomplete. The trigger rule does not fire. The packet hits the table-miss rule and is dropped.

---

## Act 4: Verifying the Policy with ofproto/trace

### Case 1: Allowed packet (trusted source, permitted port)

```bash
$ ovs-appctl ofproto/trace br-conj "in_port=1,dl_src=00:00:10:01:00:01,dl_dst=00:00:10:01:00:03,dl_type=0x0800,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_proto=6,tcp_src=5000,tcp_dst=80"
Flow: tcp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:01:00:01,dl_dst=00:00:10:01:00:03,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=5000,tp_dst=80,tcp_flags=0

bridge("br-conj")
-----------------
 0. conj_id=1, priority 100
    output:3

Final flow: unchanged
Megaflow: recirc_id=0,eth,tcp,in_port=1,nw_src=10.1.0.1,nw_frag=no,tp_dst=80
Datapath actions: 4
```

The trace shows the trigger rule `conj_id=1` as the winning entry. OVS does not show the clause rules in the trace, because clause rules do not take a forwarding action. They are evaluated internally as part of the conjunction search. Only the trigger rule actually forwards the packet, so only the trigger rule appears.

The megaflow `nw_src=10.1.0.1,tp_dst=80` captures exactly the two fields that OVS checked to confirm both clauses. Future packets from 10.1.0.1 to port 80 will match this megaflow in the kernel without an upcall.

### Case 2: Blocked packet (untrusted source)

```bash
$ ovs-appctl ofproto/trace br-conj "in_port=1,dl_src=00:00:10:01:00:01,dl_dst=00:00:10:01:00:03,dl_type=0x0800,nw_src=10.1.0.9,nw_dst=10.1.0.3,nw_proto=6,tcp_src=5000,tcp_dst=80"
Flow: tcp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:01:00:01,dl_dst=00:00:10:01:00:03,nw_src=10.1.0.9,nw_dst=10.1.0.3,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=5000,tp_dst=80,tcp_flags=0

bridge("br-conj")
-----------------
 0. No match.
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,tcp,in_port=1,nw_src=10.1.0.8/29,nw_frag=no,tp_dst=80
Datapath actions: drop
```

The source 10.1.0.9 is not in our trusted set. No clause-1 rule matches it. Conjunction id 1 is incomplete because clause 1 was never satisfied. The trigger rule does not fire. The packet is dropped.

Notice the megaflow source field is not `nw_src=10.1.0.9`. It is `nw_src=10.1.0.8/29`, a masked range rather than the single address from the packet. This is a different wildcarding mechanism than the `tp_dst` bitmask from Lab 12, and it deserves a careful explanation because a reader who reproduces this trace will see the `/29` and have no framework for it otherwise.

The two clause-1 rules match on `nw_src=10.1.0.1` and `nw_src=10.1.0.2`. To decide that the incoming packet (`nw_src=10.1.0.9`) matches neither, the classifier consults a data structure that OVS keeps for IP match fields called a prefix trie (a longest-prefix-match tree, the same family of structure a router uses for its forwarding table). The trie lets the classifier answer "is there any rule whose source-IP prefix covers this address" by walking the address bit by bit from the most-significant bit, instead of testing every rule one at a time. The walk stops as soon as it has examined enough leading bits to prove that no installed prefix can cover the packet. For source `10.1.0.9` against the trusted prefixes rooted at `10.1.0.0`, that proof is reached after the first 29 bits, at which point the two candidate addresses `10.1.0.1` and `10.1.0.2` are already excluded. The classifier therefore only needed to inspect 29 of the 32 address bits, so it records exactly those 29 bits in the megaflow as `nw_src=10.1.0.8/29`.

The practical consequence mirrors the `tp_dst` bitmask story. The `/29` block `10.1.0.8` through `10.1.0.15` is the set of addresses that share those 29 leading bits and that the classifier proved are all outside the trusted set. A single megaflow entry now covers all eight of those addresses. Any future packet whose source falls in `10.1.0.8/29` reaches the same verdict (no clause-1 match, conjunction incomplete, drop) directly in the kernel without an upcall, instead of forcing a separate megaflow for every individual untrusted source address. The exact prefix length you see depends on where the untrusted address first diverges from the installed trusted prefixes; a source address further away from `10.1.0.0` would produce a shorter prefix and cover a larger range.

### Case 3: Blocked packet (forbidden port)

```bash
$ ovs-appctl ofproto/trace br-conj "in_port=1,dl_src=00:00:10:01:00:01,dl_dst=00:00:10:01:00:03,dl_type=0x0800,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_proto=6,tcp_src=5000,tcp_dst=22"
Flow: tcp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:01:00:01,dl_dst=00:00:10:01:00:03,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=5000,tp_dst=22,tcp_flags=0

bridge("br-conj")
-----------------
 0. No match.
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,tcp,in_port=1,nw_src=10.1.0.1,nw_frag=no,tp_dst=0x0/0xffc0
Datapath actions: drop
```

The source 10.1.0.1 is trusted, so clause 1 is satisfied. But the destination port 22 is not in our permitted set. No clause-2 rule matches `tp_dst=22`. Conjunction id 1 is incomplete. The packet is dropped.

The megaflow `tp_dst=0x0/0xffc0` uses the bitmask mechanism described in Lab 12. Port 22 (`0x0016`) has all-zero top 10 bits. The mask `0xffc0` checks the top 10 bits and requires them to be zero. Any destination port in the range 0 through 63 will match this megaflow. All those ports are not in the permitted set (which is only 80 and 443), so they will all be dropped. One megaflow entry handles 64 distinct port values.

---

## Act 5: Advanced Example with Three Clauses

We extend the policy to add a third independent dimension. The rule becomes: allow TCP traffic from a trusted source AND to a permitted port AND to a protected destination.

We use `n=3` to tell OVS that all three clauses must be satisfied.

```bash
$ ovs-ofctl del-flows br-conj
$ ovs-ofctl add-flow br-conj "priority=100,tcp,nw_src=10.1.0.1,actions=conjunction(2,1/3)"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,nw_src=10.1.0.2,actions=conjunction(2,1/3)"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,tp_dst=80,actions=conjunction(2,2/3)"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,tp_dst=443,actions=conjunction(2,2/3)"
$ ovs-ofctl add-flow br-conj "priority=100,tcp,nw_dst=10.1.0.3,actions=conjunction(2,3/3)"
$ ovs-ofctl add-flow br-conj "priority=100,conj_id=2,actions=output:3"
$ ovs-ofctl --no-names dump-flows br-conj | grep -v "priority=0"
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.014s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,nw_src=10.1.0.1 actions=conjunction(2,1/3)
 cookie=0x0, duration=0.012s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,nw_src=10.1.0.2 actions=conjunction(2,1/3)
 cookie=0x0, duration=0.009s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,tp_dst=80 actions=conjunction(2,2/3)
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,tp_dst=443 actions=conjunction(2,2/3)
 cookie=0x0, duration=0.004s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,nw_dst=10.1.0.3 actions=conjunction(2,3/3)
 cookie=0x0, duration=0.001s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,conj_id=2 actions=output:3
```

Six rules express a policy with three independent dimensions. The cross-product version of this same policy for 2 sources, 2 ports, and 1 destination would be 2 x 2 x 1 = 4 rules. At this small scale, conjunction uses more rules. The benefit appears at larger scales where each dimension contains many members.

### Trace: all three clauses satisfied

```bash
$ ovs-appctl ofproto/trace br-conj "in_port=1,dl_type=0x0800,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_proto=6,tcp_src=5000,tcp_dst=80"
Flow: tcp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:00,dl_dst=00:00:00:00:00:00,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=5000,tp_dst=80,tcp_flags=0

bridge("br-conj")
-----------------
 0. conj_id=2, priority 100
    output:3

Final flow: unchanged
Megaflow: recirc_id=0,eth,tcp,in_port=1,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_frag=no,tp_dst=80
Datapath actions: 4
```

All three clauses are satisfied: the source is 10.1.0.1 (clause 1), the destination port is 80 (clause 2), and the destination is 10.1.0.3 (clause 3). The trigger rule `conj_id=2` fires and outputs to port 3.

The megaflow now captures all three fields: `nw_src=10.1.0.1`, `nw_dst=10.1.0.3`, and `tp_dst=80`. This is exactly the set of fields that determined whether the conjunction was satisfied. Future packets that match all three values are handled in the kernel without an upcall.

### Trace: clause 2 fails

```bash
$ ovs-appctl ofproto/trace br-conj "in_port=1,dl_type=0x0800,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_proto=6,tcp_src=5000,tcp_dst=22"
Flow: tcp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:00,dl_dst=00:00:00:00:00:00,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=5000,tp_dst=22,tcp_flags=0

bridge("br-conj")
-----------------
 0. No match.
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,tcp,in_port=1,nw_src=10.1.0.1,nw_dst=10.1.0.3,nw_frag=no,tp_dst=0x0/0xffc0
Datapath actions: drop
```

Clauses 1 and 3 are satisfied (trusted source, protected destination), but clause 2 fails because port 22 is not in the permitted set. The conjunction is incomplete. The packet is dropped.

---

## Act 6: The Scale Advantage

The rule count for cross-product and conjunction grows very differently as the sets get larger.

| Sources | Ports | Destinations | Cross-product rules | Conjunction rules | Reduction |
|---------|-------|--------------|---------------------|-------------------|-----------|
| 2 | 2 | 1 | 4 | 6 | conjunction larger |
| 5 | 5 | 5 | 125 | 16 | 87% fewer |
| 10 | 10 | 10 | 1000 | 31 | 97% fewer |
| 100 | 100 | 100 | 1,000,000 | 301 | 99.97% fewer |

The savings become significant as soon as any dimension grows beyond a few members. Real access control lists frequently involve dozens of hosts per group and a handful of permitted ports. Without conjunction, a policy covering 50 trusted sources, 50 protected servers, and 10 permitted ports would require 50 x 50 x 10 = 25,000 OpenFlow rules. With conjunction, the same policy requires 50 + 50 + 10 + 1 = 111 rules.

Fewer rules means smaller subtables in the classifier. Smaller subtables make per-packet lookups faster. Fewer rules also means fewer distinct megaflows in the kernel datapath, which reduces memory usage and keeps the datapath classifier operating efficiently.

---

## Act 7: The Soft Match Connection to the Classifier Source

In Lab 12, `classifier_lookup__()` in [`classifier.c:938`](file:///root/ovs/lib/classifier.c#L938) tracked two kinds of matches using the variables `hard` and `soft`. Conjunctive rules are the exact reason those two categories exist.

When the classifier visits a subtable and finds a rule whose action is `conjunction(id, k/n)`, it does not have a forwarding decision yet. That clause is a soft match: one required condition is met, but all conditions must be met before any action can be taken. The classifier stores this in the `soft` array and continues searching.

After the main loop finishes, if the `soft` array contains entries, the classifier runs a second pass. It checks whether any complete set of clauses was found, meaning all `n` parts for the same conjunction `id` were satisfied. If yes, it performs a second internal lookup using `conj_id=id` as the match field. This second lookup finds the trigger rule and returns it as the result. The caller then executes that rule's actions.

If no complete set of clauses was found, the conjunction did not match. The classifier returns either the best hard match found during the first pass (if any ordinary rule also matched), or NULL if nothing matched.

In the two-clause example with a packet from 10.1.0.1 to port 80:

The classifier enters the subtable containing `tcp,nw_src=10.1.0.1`. That rule's action is `conjunction(1,1/2)`, so it is a soft match. `soft_pri` becomes 100.

The classifier enters the subtable containing `tcp,tp_dst=80`. That rule's action is `conjunction(1,2/2)`, another soft match. Both clauses for id=1 are now recorded.

After the main loop: `soft_pri = 100`, `hard_pri = INT_MIN` (no ordinary rule matched the packet). Since `soft_pri > hard_pri`, the classifier runs the second pass. It finds conjunction id=1 is complete, looks up `conj_id=1`, finds the trigger rule at priority 100, and returns it. The action `output:3` is executed.

---

## Cleanup

```bash
$ ovs-vsctl del-br br-conj
$ ip link del veth-h1-br
$ ip link del veth-h2-br
$ ip link del veth-h3-br
$ ip netns del ns-h1
$ ip netns del ns-h2
$ ip netns del ns-h3
$ ip netns list
$ ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ ip link show type openvswitch
```

The `ip netns list` command produces no output, confirming all three namespaces are gone. The `ovs-vsctl show` command shows only the Open_vSwitch root row (UUID `9558b75c-0608-4591-8e7e-b154a0188329`) and the OVS version line with no bridges, confirming `br-conj` is removed. The `ip link show type openvswitch` command produces no output, confirming no OVS internal devices remain. These are the same three baseline commands from the start of the lab, and they now show the same clean state, which proves the teardown was complete. The topology is fully removed.
