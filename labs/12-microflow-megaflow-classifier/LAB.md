# Lab 12: Microflow and Megaflow Classifiers

## Background

In traditional hardware switches, packet forwarding is driven by Application-Specific Integrated Circuits (ASICs) implementing Ternary Content-Addressable Memory (TCAM). TCAM allows O(1) parallel lookups of wildcarded patterns such as IP subnets or access control lists, while binary Content-Addressable Memory (CAM) does the same for exact-match MAC addresses.

In a software switch like Open vSwitch, CPU cycles are precious. Performing general wildcard matching across multiple flow tables for every single packet is expensive. To solve this, OVS implements a three-tier caching system inside its userspace datapath (`dpif-netdev`):

1. **Exact Match Cache (EMC)**: A direct-mapped microflow cache. Extremely fast (O(1)) because it stores full packet keys and uses two direct array lookups. Limited in size.
2. **Signature Match Cache (SMC)**: A set-associative cache that stores only a 16-bit hash signature and a 16-bit flow index per entry. Holds far more entries than the EMC for a fraction of the memory.
3. **Datapath Classifier (DPCLS)**: The wildcarded megaflow classifier, implementing the Tuple Space Search algorithm. It groups flows into subtables by their wildcard masks and is always present regardless of whether the upper two tiers are enabled.

For every incoming packet processed by the userspace PMD, these layers are consulted in order. The packet stops at the first layer that produces a hit:

```
Packet arrives
    |
    v
[ EMC check ]  ---- hit ----> forward immediately
    |
   miss
    |
    v
[ SMC check ]  ---- hit ----> forward immediately
    |
   miss
    |
    v
[ DPCLS search ] -- hit ----> forward immediately
    |
   miss
    |
    v
[ Upcall to ovs-vswitchd ]
    install megaflow in DPCLS, then forward
```

The EMC and SMC are acceleration layers. The DPCLS is the only layer that provides correctness: it is always present and always has the final say before an upcall is triggered.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

### Mental-model bridge

| OVS Layer | Cisco analogy | Lookup cost | What it stores |
|-----------|---------------|-------------|----------------|
| EMC | CEF adjacency table (exact per-flow) | O(1), two array reads | Full miniflow key |
| SMC | CAM with signature compression | O(1), hash + verify | 16-bit sig + 16-bit index |
| DPCLS | TCAM wildcard matching | O(subtables) | Wildcarded megaflow entries |

---

```topology
                    Phase 12: Microflow and Megaflow Caching Lab

                           ============== br-class ==============
                           bridge br-class (type: netdev)
                           +------------------------------------+
                           |                                    |
                           | Port h1 (OF port 1)                |
                           |   Interface h1 (veth h1-eth0)      |
                           |                                    |
                           | Port h2 (OF port 2)                |
                           |   Interface h2 (veth h2-eth0)      |
                           |                                    |
                           | Port h3 (OF port 3)                |
                           |   Interface h3 (veth h3-eth0)      |
                           |                                    |
                           | Port br-class (local)              |
                           |   Interface br-class               |
                           |   type: internal                   |
                           +-----------------+------------------+
                                     |       |       |
                                veth |  veth |  veth
                                     |       |       |
                           +---------+-+ +---+----+ +-+--------+
                           | netns h1  | | netns h2| | netns h3 |
                           | h1-eth0   | | h2-eth0 | | h3-eth0  |
                           | 10.0.12.1 | |10.0.12.2| |10.0.12.3 |
                           +-----------+ +---------+ +----------+
```

---

## Act 1: Build the Topology

We deploy a three-host network connected via a userspace-netdev bridge called `br-class`. Using `datapath_type=netdev` forces packet processing into the OVS userspace PMD (Poll Mode Driver), which is the only path where the EMC, SMC, and DPCLS are active and observable. We configure static neighbor entries on all hosts to prevent ARP broadcast packets from polluting packet-counter measurements.

### 1. Verify the starting state

Before creating anything, confirm the environment is clean:

```bash
$ ip netns list

$ ovs-vsctl show
e4f8c712-3aab-4f9d-8b2c-06d17b4c8f91
    ovs_version: "2.17.9"
$ ip link show type openvswitch
```

All three commands return empty output, confirming no namespaces, no bridges, and no OVS interfaces exist before we begin.

### 2. Build the topology

```bash
# Create bridge with userspace (netdev) datapath
ovs-vsctl add-br br-class -- set Bridge br-class datapath_type=netdev

# Create namespaces and links
for i in 0 1 2; do
    h="h$((i+1))"
    port_num=$((i+1))
    ip_addr="10.0.12.${port_num}"
    mac_addr="00:00:10:00:12:0${port_num}"

    ip netns add "$h"
    ip link add "${h}-eth0" type veth peer name "$h"
    ip link set "${h}-eth0" netns "$h"

    # Set deterministic MAC and bring interfaces up
    ip netns exec "$h" ip link set dev "${h}-eth0" address "$mac_addr"
    ip link set "$h" up
    ip netns exec "$h" ip link set lo up
    ip netns exec "$h" ip link set "${h}-eth0" up
    ip netns exec "$h" sysctl -qw net.ipv6.conf.${h}-eth0.disable_ipv6=1
    ip netns exec "$h" ip addr add "${ip_addr}/24" dev "${h}-eth0"

    # Add ports to bridge with explicit OpenFlow port assignments
    ovs-vsctl add-port br-class "$h" -- set Interface "$h" ofport_request="$port_num"
done

# Set up static ARP entries to prevent ARP upcall noise during tests
ip netns exec h1 ip neigh replace 10.0.12.2 lladdr 00:00:10:00:12:02 dev h1-eth0
ip netns exec h1 ip neigh replace 10.0.12.3 lladdr 00:00:10:00:12:03 dev h1-eth0
ip netns exec h2 ip neigh replace 10.0.12.1 lladdr 00:00:10:00:12:01 dev h2-eth0
ip netns exec h2 ip neigh replace 10.0.12.3 lladdr 00:00:10:00:12:03 dev h2-eth0
ip netns exec h3 ip neigh replace 10.0.12.1 lladdr 00:00:10:00:12:01 dev h3-eth0
ip netns exec h3 ip neigh replace 10.0.12.2 lladdr 00:00:10:00:12:02 dev h3-eth0
```

All of these commands produce no output. Linux and OVS report success through exit code only when creating bridges, namespaces, veth pairs, and neighbor entries.

### 3. Verify the configuration database and datapath ports

Inspect the OVS configuration database and confirm the bridge is using the userspace datapath:

```bash
$ ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    Bridge br-class
        datapath_type: netdev
        Port h1
            Interface h1
        Port h2
            Interface h2
        Port h3
            Interface h3
        Port br-class
            Interface br-class
                type: internal
    ovs_version: "2.17.9"
```

The `datapath_type: netdev` line is the critical confirmation. It means this bridge's packets are processed entirely in userspace by the PMD.

Check the datapath port list. Notice that `br-class` is listed as a `tap` interface under `netdev@ovs-netdev`, unlike the kernel datapath which would appear under `system@ovs-system`:

```bash
$ ovs-appctl dpif/show
netdev@ovs-netdev: hit:2 missed:2
  br-class:
    br-class 65534/1: (tap)
    h1 1/2: (system)
    h2 2/3: (system)
    h3 3/4: (system)
```

The two numbers after each port name are the OpenFlow port number and the dpif port number. For h1, OpenFlow port is 1 and dpif port is 2. This distinction matters in Act 2 when we read raw DPCLS entries, which use dpif port numbers.

Verify basic connectivity:

```bash
$ ip netns exec h1 ping -c 2 -W 1 10.0.12.2
PING 10.0.12.2 (10.0.12.2) 56(84) bytes of data.
64 bytes from 10.0.12.2: icmp_seq=1 ttl=64 time=0.297 ms
64 bytes from 10.0.12.2: icmp_seq=2 ttl=64 time=0.041 ms

--- 10.0.12.2 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1022ms
rtt min/avg/max/mdev = 0.041/0.169/0.297/0.128 ms

$ ip netns exec h1 ping -c 2 -W 1 10.0.12.3
PING 10.0.12.3 (10.0.12.3) 56(84) bytes of data.
64 bytes from 10.0.12.3: icmp_seq=1 ttl=64 time=0.422 ms
64 bytes from 10.0.12.3: icmp_seq=2 ttl=64 time=0.041 ms

--- 10.0.12.3 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1018ms
rtt min/avg/max/mdev = 0.041/0.231/0.422/0.190 ms
```

Both hosts are reachable. The topology is ready.

---

## Act 2: Megaflow Generation and Classifier Optimization

This act shows how ovs-vswitchd generates DPCLS megaflow entries after an upcall, and how the wildcard mask in each entry depends on which OpenFlow rules were consulted during the upcall. All megaflow masks in this act are properties of DPCLS subtable entries. The EMC and SMC are not yet involved.

### 1. Insert OpenFlow rules

We configure two rules with different priorities on `br-class`:

```bash
$ ovs-ofctl add-flow br-class "priority=100,ip,nw_dst=10.0.12.2,actions=output:2"
$ ovs-ofctl add-flow br-class "priority=200,udp,udp_dst=53,actions=output:3"
$ ovs-ofctl --no-names dump-flows br-class
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,udp,tp_dst=53 actions=output:3
 cookie=0x0, duration=0.013s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,nw_dst=10.0.12.2 actions=output:2
 cookie=0x0, duration=11.604s, table=0, n_packets=3, n_bytes=210, idle_age=9, priority=0 actions=NORMAL
```

The `--no-names` flag is used deliberately. Without it, `ovs-ofctl dump-flows` on a terminal replaces port numbers with names, printing `actions=output:"h2"` instead of `actions=output:2`. The `--no-names` flag keeps the numeric port numbers consistent with what `add-flow` commands and `ofproto/trace` output show.

The first line of the reply, `NXST_FLOW reply (xid=0x4):`, is the header that `ovs-ofctl` prints before the flow rows. The `xid` is the OpenFlow transaction identifier for this request and response pair. Each flow row also carries an `idle_age` field, which counts the number of seconds since a packet last matched that flow. The two rules we just added show `idle_age=0` because they were created this instant and have not yet been consulted. The pre-existing `priority=0 actions=NORMAL` flow shows a larger `idle_age` because the Act 1 connectivity pings last matched it several seconds ago. This `NORMAL` flow is the default action that every freshly created OVS bridge installs on its own. It floods and learns like an ordinary Layer 2 switch, and it is the reason the Act 1 pings succeeded before we added any rules of our own. Keep this flow in mind: it becomes important at the start of Act 3.

Two foundational facts about this rule table govern every trace result below.

**Fact 1: a UDP packet carries both an IP destination address and a UDP destination port simultaneously.**

In the TCP/IP stack, every UDP frame on the wire contains all layers at once:

```
[ Ethernet header ]  <-- dl_src, dl_dst (MAC addresses)
  [ IP header      ]  <-- nw_src, nw_dst (IP addresses, Layer 3)
    [ UDP header   ]  <-- tp_src, tp_dst (port numbers, Layer 4)
      [ payload    ]
```

A UDP packet sent to `10.0.12.2` on port `53` satisfies both `nw_dst=10.0.12.2` and `tp_dst=53` at the same time, so it matches both rules simultaneously. OVS must pick one.

**Fact 2: OpenFlow priority is an integer you write in the rule. It is not derived from match specificity.**

When two rules both match a packet, OVS selects the rule with the numerically larger `priority` value. The number 200 beats 100. That is the only reason the UDP rule wins for a DNS packet. It has nothing to do with UDP being a higher-layer protocol or `tp_dst=53` being a narrower condition.

### 2. Priority reversal experiment

To prove that priority is purely the number you write, we delete both rules and reinstall them with the priority numbers swapped. Notice that `ovs-ofctl del-flows br-class` with no match argument deletes every flow in the table, including the default `priority=0 actions=NORMAL` flow that the bridge installed for itself. After this command the table holds only the two explicit rules we add back, with no `NORMAL` fallback. That detail does not matter for the traces in this act because every trace here uses a packet that one of the two explicit rules matches, but it matters at the start of Act 3, where we restore the `NORMAL` flow before sending live pings.

```bash
$ ovs-ofctl del-flows br-class
$ ovs-ofctl add-flow br-class "priority=200,ip,nw_dst=10.0.12.2,actions=output:2"
$ ovs-ofctl add-flow br-class "priority=100,udp,udp_dst=53,actions=output:3"
$ ovs-ofctl --no-names dump-flows br-class
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.013s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,nw_dst=10.0.12.2 actions=output:2
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,udp,tp_dst=53 actions=output:3
```

Now we trace a DNS packet that matches both rules:

```bash
$ ovs-appctl ofproto/trace br-class "in_port=1,dl_src=00:00:10:00:12:01,dl_dst=00:00:10:00:12:02,dl_type=0x0800,nw_src=10.0.12.1,nw_dst=10.0.12.2,nw_proto=17,udp_src=12345,udp_dst=53"
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:12:01,dl_dst=00:00:10:00:12:02,nw_src=10.0.12.1,nw_dst=10.0.12.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=12345,tp_dst=53

bridge("br-class")
------------------
 0. ip,nw_dst=10.0.12.2, priority 200
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_dst=10.0.12.2,nw_frag=no
Datapath actions: 3
```

The DNS packet goes to port 2, not port 3, even though the `tp_dst=53` rule is technically more specific. This proves that match specificity has no automatic effect on rule selection. Priority is purely the number you assign.

The OVS classifier function `classifier_lookup__()` in `lib/classifier.c` organizes rules into subtables sorted by descending priority. It visits the highest-priority subtable first. When it finds a match at priority 200, it raises its lower bound to 201. Its `PVECTOR_FOR_EACH_PRIORITY` loop then stops iterating once no remaining subtable's maximum priority can beat that bound, so the `tp_dst=53` subtable (priority 100) is never searched. `ofproto/trace` confirms this: only one rule appears in the bridge output. The `tp_dst=53` rule is not listed because it was never reached.

Now restore the original priorities for the rest of this act:

```bash
$ ovs-ofctl del-flows br-class
$ ovs-ofctl add-flow br-class "priority=100,ip,nw_dst=10.0.12.2,actions=output:2"
$ ovs-ofctl add-flow br-class "priority=200,udp,udp_dst=53,actions=output:3"
$ ovs-ofctl --no-names dump-flows br-class
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,udp,tp_dst=53 actions=output:3
 cookie=0x0, duration=0.014s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,nw_dst=10.0.12.2 actions=output:2
```

### 3. Trace DNS UDP traffic (exact field match in the megaflow)

We trace a UDP packet with destination port 53. This packet directly satisfies the highest-priority rule, so no priority competition is involved. The purpose of this trace is to observe a specific property of the resulting megaflow: when a packet matches the winning rule without any higher-priority rule rejecting it first, the field that the winning rule tests appears in the megaflow as an exact value with no bitmask qualifier.

```bash
$ ovs-appctl ofproto/trace br-class "in_port=1,dl_src=00:00:10:00:12:01,dl_dst=00:00:10:00:12:02,dl_type=0x0800,nw_src=10.0.12.1,nw_dst=10.0.12.2,nw_proto=17,udp_src=12345,udp_dst=53"
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:12:01,dl_dst=00:00:10:00:12:02,nw_src=10.0.12.1,nw_dst=10.0.12.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=12345,tp_dst=53

bridge("br-class")
------------------
 0. udp,tp_dst=53, priority 200
    output:3

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_frag=no,tp_dst=53
Datapath actions: 4
```

**Analysis: the megaflow `tp_dst=53` with no mask suffix**

The megaflow line is `recirc_id=0,eth,udp,in_port=1,nw_frag=no,tp_dst=53`. The `tp_dst` field appears with no `/mask` suffix. In OVS megaflow notation, a field without a mask suffix implies an all-ones mask. For a 16-bit field like `tp_dst`, the all-ones mask is `0xFFFF`. The kernel datapath enforces the condition `(packet_tp_dst AND 0xFFFF) == 53`, which is mathematically identical to requiring `packet_tp_dst == 53` exactly. Every bit is compared. This is an exact match at the field level.

The reason for the all-ones mask: when OVS processed this packet during the upcall, the priority-200 rule was the first and only rule consulted. The packet carried `tp_dst=53`, which matched the rule's condition as a positive result. OVS never had to reject a higher-priority rule using `tp_dst`, so there is no partial comparison to record. It records value 53 with mask 0xFFFF.

**Why the other fields are absent from the megaflow**

The source and destination IP addresses, source and destination MAC addresses, and UDP source port `tp_src` do not appear in the megaflow at all. Their absence means they are fully wildcarded: the implied mask is all-zeros. A condition of the form `(packet_field AND 0) == 0` is always true regardless of the packet's value. OVS wildcards them because neither the winning rule nor any other rule in the pipeline consulted those fields. The winning rule `udp,tp_dst=53` only tested whether the packet was UDP and whether `tp_dst` equalled 53. Nothing touched the IP addresses or MACs.

Any future UDP packet entering on port 1 with `tp_dst=53` will match this megaflow and be forwarded immediately, regardless of source IP, destination IP, or MAC addresses.

### 4. Trace non-DNS UDP traffic (bitmask partitioning)

Now trace a UDP packet with destination port 9999. This packet does not match the high-priority rule (`priority=200,udp,udp_dst=53`) and falls through to the lower-priority rule (`priority=100,ip,nw_dst=10.0.12.2`).

```bash
$ ovs-appctl ofproto/trace br-class "in_port=1,dl_src=00:00:10:00:12:01,dl_dst=00:00:10:00:12:02,dl_type=0x0800,nw_src=10.0.12.1,nw_dst=10.0.12.2,nw_proto=17,udp_src=12345,udp_dst=9999"
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:12:01,dl_dst=00:00:10:00:12:02,nw_src=10.0.12.1,nw_dst=10.0.12.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=12345,tp_dst=9999

bridge("br-class")
------------------
 0. ip,nw_dst=10.0.12.2, priority 100
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_dst=10.0.12.2,nw_frag=no,tp_dst=0x2000/0xe000
Datapath actions: 3
```

**Why does `tp_dst` appear at all?**

The megaflow records every field OVS inspected during the upcall pipeline evaluation, not just the fields the winning rule matched on. OVS evaluated rules from highest to lowest priority. For this packet with `udp_dst=9999`, OVS first checked the priority-200 rule, which requires `tp_dst=53`. The packet failed that check. OVS moved on to the priority-100 rule, which matched on `nw_dst` only.

Because OVS was forced to look at `tp_dst` to reject the priority-200 rule, that field must appear in the megaflow. Without it, the kernel datapath would incorrectly reuse this megaflow for a DNS packet (`tp_dst=53`), and the wrong forwarding action would fire.

**Why not just record `tp_dst != 53`?**

The kernel datapath classifier only supports positive bitmask matches of the form `(packet_field AND mask) == value`. It has no native "not equal" operator. OVS must express "this packet is not port 53" as a positive bitmask pattern: a set of bits that are sufficient to distinguish any port in this region from port 53.

**How OVS finds the right bitmask**

OVS compares the packet's `tp_dst` value against the value required by the highest-priority rule that was rejected, and finds the first bit position (from the most significant bit) where the two values differ:

```
port 53   (decimal) = 0x0035 (hex) = 0000 0000 0011 0101 (binary)
port 9999 (decimal) = 0x270F (hex) = 0010 0111 0000 1111 (binary)
                      ^^^^
                      bits 15 14 13 are the first to differ
```

Reading left to right, bit 13 (the third bit from the left in a 16-bit number, counting from 0 on the right) is the first position where they differ. Port 53 has `0` there; port 9999 has `1`. Any port with a `1` in bit 13 is already at least 8192, so it can never equal 53. OVS does not need to examine any lower bits.

OVS sets the mask to cover all bits from bit 15 down to and including bit 13:

```
bit position:  15 14 13 12 11 10  9  8  7  6  5  4  3  2  1  0
mask bits:      1  1  1  0  0  0  0  0  0  0  0  0  0  0  0  0
mask in hex:    0xE000
```

The value field records the result of applying that mask to the packet's own `tp_dst`:

```
9999 in binary:  0010 0111 0000 1111
mask 0xE000:     1110 0000 0000 0000
                 AND
result:          0010 0000 0000 0000  = 0x2000
```

So `tp_dst=0x2000/0xe000` means: take the packet's destination port, keep only the top three bits (AND with `0xe000`), and check that those three bits equal `0x2000` (binary pattern `001`). Any port whose top three bits are `001` is in the range 8192-16383, which is definitively not port 53.

**Why this range matters for efficiency**

Any future packet whose destination port falls in 8192-16383 will match this same megaflow and be forwarded without triggering another upcall. One megaflow entry covers 8192 distinct port values simultaneously. Without bitmask partitioning, OVS would generate a separate megaflow and a separate upcall for every individual port number it encountered.

### 5. Trace close-port UDP traffic (narrow bitmask)

Now consider port 54. Port 54 is only one bit away from port 53.

```
port 53 = 0x0035 = 0000 0000 0011 0101
port 54 = 0x0036 = 0000 0000 0011 0110
                                   ^^
                       bits 1 and 0 differ
```

The first fourteen bits from the left are identical between 53 and 54. OVS cannot stop at bit 14 because any mask that ignored the lower bits would accidentally include port 53. OVS must check all the way down to bit 1, the second bit from the right, where the two values finally diverge.

```bash
$ ovs-appctl ofproto/trace br-class "in_port=1,dl_src=00:00:10:00:12:01,dl_dst=00:00:10:00:12:02,dl_type=0x0800,nw_src=10.0.12.1,nw_dst=10.0.12.2,nw_proto=17,udp_src=12345,udp_dst=54"
Flow: udp,in_port=1,vlan_tci=0x0000,dl_src=00:00:10:00:12:01,dl_dst=00:00:10:00:12:02,nw_src=10.0.12.1,nw_dst=10.0.12.2,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=12345,tp_dst=54

bridge("br-class")
------------------
 0. ip,nw_dst=10.0.12.2, priority 100
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_dst=10.0.12.2,nw_frag=no,tp_dst=0x36/0xfffe
Datapath actions: 3
```

The megaflow is `tp_dst=0x36/0xfffe`. The mask covers bits 15 down to bit 1 -- fifteen bits:

```
bit position:  15 14 13 12 11 10  9  8  7  6  5  4  3  2  1  0
mask bits:      1  1  1  1  1  1  1  1  1  1  1  1  1  1  1  0
mask in hex:    0xFFFE
```

Apply the mask to port 54:

```
54 in binary:   0000 0000 0011 0110
mask 0xFFFE:    1111 1111 1111 1110
                AND
result:         0000 0000 0011 0110  = 0x0036
```

The condition `tp_dst=0x36/0xfffe` matches only two ports: 54 (`0011 0110`) and 55 (`0011 0111`). Port 53 (`0011 0101`) fails because its bit 1 is `0` while the mask requires `1`.

This narrow mask -- covering only two ports instead of 8192 -- is the direct cost of having a high-priority rule that matches a port number very close in binary to the incoming packet's port. The closer two port numbers are in their binary representation, the narrower the resulting megaflow mask must be. This in turn creates more distinct megaflow entries and more DPCLS subtables, increasing the per-packet lookup cost inside the DPCLS.

---

Act 2 showed how the DPCLS stores megaflow entries and how the wildcard mask for each field depends on which OpenFlow rules were consulted during the upcall. The DPCLS is the layer that gives OVS its correctness guarantee: as long as a megaflow is installed in the DPCLS, future matching packets are forwarded without triggering another upcall.

The next section examines the two tiers that sit in front of the DPCLS and accelerate repeated-flow lookups.

---

## Deep Dive: The Three-Layer Cache Cascade

The introduction named the three caching tiers. This section examines each layer in depth: what data structure it uses, what it stores, the engineering tradeoffs behind its design, and when to tune it. The experiments in Act 3 use the PMD statistics commands to observe these layers directly.

When OVS runs with a userspace PMD, every incoming packet is processed inside `dp_netdev_input__()` in `lib/dpif-netdev.c`. That function tries up to three successive lookups before concluding that a packet requires an upcall. The first two layers are grouped together by `struct dfc_cache` in `lib/dpif-netdev-private-dfc.h`, under the collective name Datapath Flow Cache (DFC).

No single data structure can simultaneously be fast, memory-efficient, and general enough to handle any wildcard pattern. Each layer represents an engineering tradeoff between speed and generality.

### Layer 1: The Exact Match Cache (EMC)

The EMC stores the full miniflow key of a recently seen packet together with a pointer to the matching rule. When a new packet arrives, OVS computes the packet's 32-bit hash, derives two 13-bit slot indices from it (`EM_FLOW_HASH_SEGS` is 2 and `EM_FLOW_HASH_SHIFT` is 13), and checks those two slots in the EMC array. If either slot contains a miniflow that matches the packet exactly, the lookup is done.

The block comment above the `EM_FLOW_HASH_SHIFT` macro in `lib/dpif-netdev-private-dfc.h` describes exactly this scheme:

```c
/* Exact match cache for frequently used flows
 *
 * The cache uses a 32-bit hash of the packet (which can be the RSS hash) to
 * search its entries for a miniflow that matches exactly the miniflow of the
 * packet. It stores the 'dpcls_rule' (rule) that matches the miniflow.
 *
 * A cache entry holds a reference to its 'dp_netdev_flow'.
 *
 * A miniflow with a given hash can be in one of EM_FLOW_HASH_SEGS different
 * entries. The 32-bit hash is split into EM_FLOW_HASH_SEGS values (each of
 * them is EM_FLOW_HASH_SHIFT bits wide and the remainder is thrown away). Each
 * value is the index of a cache entry where the miniflow could be.
 */
```

The lookup code appears inside `dfc_processing()` in `lib/dpif-netdev.c`:

```c
/* If EMC is disabled skip emc_lookup */
flow = (cur_min != 0) ? emc_lookup(&cache->emc_cache, key) : NULL;
if (OVS_LIKELY(flow)) {
    /* EMC hit: packet handled immediately */
} else {
    /* EMC miss: packet added to missed_keys for SMC lookup */
    missed_keys[n_missed] = key;
}
```

With `EM_FLOW_HASH_ENTRIES` equal to 8192 and two segments, each PMD thread can hold approximately 16384 distinct entries.

**Benefit**: the EMC provides the lowest possible lookup latency. A hit involves one hash computation and at most two direct array accesses. No bitmask arithmetic or hash-table traversal is needed.

**Cost**: each entry stores a full miniflow key, so memory consumption per entry is considerably higher than the SMC. To prevent the EMC from filling with one-off flows that are never repeated, OVS uses probabilistic insertion: by default, only 1 packet in 100 is eligible for insertion (`DEFAULT_EM_FLOW_INSERT_INV_PROB` is 100, defined in `lib/dpif-netdev-private-dfc.h`). Flows that recur frequently will eventually be inserted; rare single-occurrence flows do not crowd out the slots.

**When to tune**: lower `other_config:emc-insert-inv-prob` toward 1 (every packet eligible) to improve EMC hit rate at the cost of more churn. Increase the `EM_FLOW_HASH_SHIFT` macro in `lib/dpif-netdev-private-dfc.h` to double the table size, at the cost of doubling memory per PMD thread. The EMC is on by default.

### Layer 2: The Signature Match Cache (SMC)

When a packet misses the EMC, `dfc_processing()` in `lib/dpif-netdev.c` passes it to `smc_lookup_batch()`:

```c
/* Packets miss EMC will do a batch lookup in SMC if enabled */
smc_lookup_batch(pmd, keys, missed_keys, packets_, n_missed, flow_map, index_map);
```

Instead of storing a full miniflow key, the SMC stores a 16-bit hash signature and a 16-bit index into the flow table. Each entry occupies exactly 32 bits. The SMC is organized as a set-associative hash table with 262144 buckets and 4 entries per bucket, giving 1048576 possible entry slots. The block comment above `struct smc_cache` in `lib/dpif-netdev-private-dfc.h` states this directly:

```c
/* Signature match cache (SMC)
 *
 * This cache stores a 16-bit signature for each flow without storing keys,
 * and stores the corresponding 16-bit flow_table index to the 'dp_netdev_flow'.
 * Each flow thus occupies 32bit which is much more memory efficient than EMC.
 * SMC uses a set-associative design that each bucket contains
 * SMC_ENTRY_PER_BUCKET number of entries.
 * Since 16-bit flow_table index is used, if there are more than 2^16
 * dp_netdev_flow, SMC will miss them that cannot be indexed by a 16-bit value.
 */
```

**Benefit**: the SMC can hold many more entries than the EMC for the same amount of memory. In deployments with tens of thousands of distinct active flows, the EMC can only retain the most recently seen subset. The SMC can cover a much larger population at roughly 16 times less memory per entry.

**Cost**: because only a 16-bit signature is stored rather than the full key, two flows with colliding signatures are indistinguishable inside the SMC. When the SMC finds a matching signature, OVS retrieves the full flow from the flow table and verifies the match before accepting it. This verification step makes SMC lookups slightly more expensive than pure EMC hits. Additionally, the 16-bit flow index can only represent values up to 65535, so flows beyond the 65536th distinct `dp_netdev_flow` entry cannot be indexed by the SMC.

**When to enable**: the SMC is disabled by default. Enable it when the EMC hit rate is consistently low while the DPCLS lookup rate is high, indicating more distinct flows than the EMC can hold. Enable with:

```bash
ovs-vsctl set Open_vSwitch . other_config:smc-enable=true
```

### Layer 3: The Datapath Classifier (DPCLS)

Any packet that misses both the EMC and the SMC is passed to `fast_path_processing()`, which calls `dpcls_lookup()`. If the DPCLS also finds no match, the packet is sent as an upcall to `ovs-vswitchd`.

The DPCLS organizes flows into subtables. Every flow within a given subtable shares the same wildcard mask: they match on exactly the same set of packet header fields. `struct dpcls_subtable` in `lib/dpif-netdev-private-dpcls.h` defines what each subtable holds:

```c
/* A set of rules that all have the same fields wildcarded. */
struct dpcls_subtable {
    struct cmap rules;           /* Contains "struct dpcls_rule"s. */
    uint32_t hit_cnt;            /* Number of match hits in subtable. */

    uint8_t mf_bits_set_unit0;
    uint8_t mf_bits_set_unit1;

    ATOMIC(dpcls_subtable_lookup_func) lookup_func;
    uint64_t *mf_masks;
    struct netdev_flow_key mask; /* Wildcards for fields (const). */
};
```

When a new flow is installed whose mask does not match any existing subtable, a new subtable is created. The lookup function assigned to that subtable is selected by `dpcls_subtable_get_best_impl()` in `lib/dpif-netdev-lookup.c`. In OVS 2.17.9 there are three registered implementations:

- `generic` (priority 1): the default scalar C implementation. For six common miniflow bit-count patterns -- (9,4), (9,1), (5,3), (5,1), (4,1), and (4,0) -- the code generates compile-time specialized variants that allow the compiler to fully unroll the inner matching loop.
- `avx512_gather` (priority 0 by default): uses AVX-512 SIMD instructions to process multiple packet blocks in one instruction cycle. Only available on x86-64 builds with AVX-512 and SSE 4.2 support. Raise its priority to activate it: `ovs-appctl dpif-netdev/subtable-lookup-prio-set avx512_gather 2`.
- `autovalidator` (priority 0 by default): a testing shim that runs both `generic` and `avx512_gather` and compares results.

**Benefit**: the DPCLS handles any flow regardless of how many fields are wildcarded or how many distinct flows exist. It is the only layer that correctly matches wildcarded rules and provides the correctness guarantee that no matching flow will be missed.

**Cost**: a DPCLS lookup iterates over every subtable whose mask could potentially match the incoming packet and performs a hash-table lookup within each one. When a bridge has many distinct megaflow mask patterns, the subtable count grows and each lookup probes more subtables. Keeping megaflows broad (which OVS does by default) reduces the subtable count.

**When to influence**: you do not enable or disable the DPCLS. It is always active. Reduce its cost by keeping megaflow masks broad and by enabling AVX-512 acceleration if your hardware supports it.

### Summary: EMC vs SMC vs DPCLS

| Layer | Memory per entry | Coverage | On by default | Falls through to |
|-------|-----------------|----------|---------------|-----------------|
| EMC | Full miniflow key | Frequently repeated exact flows | Yes | SMC (if enabled), else DPCLS |
| SMC | 32 bits (sig + index) | Any flow with a 16-bit indexable ID | No | DPCLS |
| DPCLS | Per-subtable entry | Any wildcarded flow | Yes (always) | Upcall to ovs-vswitchd |

The correct mental model is a cascade, not a set of alternatives. Every incoming packet is checked against the EMC first. If the check produces a hit, the packet is forwarded. If it misses, the packet moves to the SMC. If that also misses, it moves to the DPCLS. Only if the DPCLS finds no match is an upcall triggered.

### Precise hit conditions for each layer

The prose above describes the cascade in general terms. This section states the exact conditions that must all be true simultaneously for each layer to produce a hit. These conditions explain why the same packet can hit the EMC in one run and hit the DPCLS in another, and why two packets that produce the same forwarding result can differ in which layer handles them.

**EMC hit: all four conditions must hold**

1. The EMC is not disabled. The EMC is disabled when `emc-insert-inv-prob` is set to zero. When disabled, the `emc_lookup()` call inside `dfc_processing()` in `lib/dpif-netdev.c` is skipped and no entry is ever found there.

2. A prior packet for this exact miniflow key triggered an upcall. The upcall installed a DPCLS megaflow and made that flow a candidate for EMC insertion. Without a prior upcall, the cache has nothing to insert.

3. The probabilistic insertion roll fired for that prior packet. At the default `emc-insert-inv-prob=100`, OVS checks whether `(count % emc_insert_inv_prob) == 0`. On average, one packet in one hundred qualifies. A flow that has been seen fewer than 100 times may not yet have had a single insertion roll fire. Case A in Act 3 sets `emc-insert-inv-prob=1`, which makes every eligible packet insert immediately.

4. The EMC slot has not been overwritten since insertion. The EMC is a direct-mapped array with two candidate slots per flow. Both slots are indexed by hash values. Any other flow whose hash lands on the same slot silently overwrites the existing entry. In environments with many distinct flows competing for the same limited slots, a just-inserted entry may be evicted before the next packet of the same flow arrives.

Note: the miniflow key stored in the EMC contains every header field OVS extracted from the packet, including fields that the winning DPCLS megaflow wildcards. For example, if the DPCLS megaflow wildcards `tp_src`, the EMC entry still records the exact value of `tp_src` from the specific packet that was inserted. A later packet with a different `tp_src` will produce a different miniflow hash, land in different EMC slots, and miss the EMC even though the DPCLS megaflow would accept it. This difference between EMC precision and DPCLS precision is demonstrated in Case E of Act 3.

**SMC hit: all four conditions must hold**

1. The SMC is enabled. The SMC is disabled by default. When disabled, the `smc_lookup_batch()` call inside `dfc_processing()` in `lib/dpif-netdev.c` produces no hits.

2. A prior upcall already installed a DPCLS megaflow for this flow. The SMC is populated as a side effect of DPCLS flow installation. There is no mechanism to pre-populate the SMC before the DPCLS is populated.

3. The SMC bucket for this packet's hash still holds the 16-bit signature that was recorded when the flow was installed. The SMC uses a set-associative design with 4 entries per bucket. If 4 other flows have since been installed into the same bucket, the oldest entry is evicted.

4. The 16-bit flow index stored alongside the signature points to a still-valid `dp_netdev_flow` entry. After retrieving the index, OVS fetches the full flow from the flow table and performs a complete miniflow comparison to guard against false-positive signature matches.

**DPCLS hit: both conditions must hold**

1. A prior upcall installed a megaflow entry in a DPCLS subtable that covers this packet. "Covers" means: when the subtable's mask is applied to the packet's fields, the masked result equals the value stored in the megaflow entry. For example, `tp_dst=0x2000/0xe000` covers any packet whose top three bits of `tp_dst` are `001` (ports 8192 through 16383).

2. The megaflow has not been expired by the revalidator. The revalidator thread in `ovs-vswitchd` periodically walks all installed DPCLS megaflows and removes any that no longer correspond to a valid OpenFlow rule or whose statistics show they have been idle for too long.

The number of subtables determines how many hash probes the DPCLS performs per packet. The `avg. subtable lookups per megaflow hit` counter in `pmd-stats-show` reports this value. If the bridge has only one megaflow mask pattern, there is one subtable and the DPCLS performs one hash probe per packet. If bitmask partitioning on a contested port has produced ten different mask widths, there are ten subtables and the DPCLS may probe up to ten times per packet.

**Upcall: all three layers miss**

When the EMC holds no entry for this packet's exact miniflow key, the SMC holds no valid signature, and the DPCLS holds no megaflow covering this packet's masked fields, the packet is delivered to `ovs-vswitchd` as an upcall. Userspace runs the full OpenFlow pipeline, determines the action, and installs a new megaflow in the DPCLS. The packet is then forwarded. If installation fails (for example, because the bridge has been deleted), the counter `miss with failed upcall` increments instead of `miss with success upcall`.

**The interaction between bitmask partitioning and the cache layers**

Act 2 showed that bitmask partitioning produces different megaflow mask widths depending on how close the packet's port is to the boundary value. A port far from the boundary (such as 9999 when the boundary is 53) produces a wide mask covering 8192 ports. A port adjacent to the boundary (such as 54) produces a narrow mask covering only two ports.

Each distinct megaflow mask pattern produces a separate DPCLS subtable. If traffic arrives at three close-to-boundary ports -- 52, 54, and 9999 -- port 9999 installs one wide megaflow, port 54 installs a narrow megaflow, and port 52 installs its own narrow megaflow. The DPCLS ends up with two subtables (one wide, one narrow), and the `avg. subtable lookups per megaflow hit` counter rises accordingly.

For the EMC and SMC, each distinct exact-source-port value produces a distinct miniflow key and therefore a distinct EMC entry, even if all those flows share the same DPCLS megaflow. Port 54 with `tp_src=12345` and port 54 with `tp_src=99999` are two separate EMC entries. The DPCLS treats them identically (both hit the narrow-mask megaflow). The EMC does not.

---

## Act 3: Verification of Userspace Caching (EMC and SMC)

We configure different caching profiles and verify how packet-counter hits are distributed across the EMC, SMC, and DPCLS.

**Prerequisite.** Every command in Act 3 assumes the Act 1 topology is already live in `ovs-vswitchd`. The commands `dpif-netdev/pmd-stats-clear` and `dpif-netdev/pmd-stats-show` only operate against a running userspace datapath (a bridge with `datapath_type=netdev`). Without that bridge the commands fail with `please specify an existing datapath`. Confirm the datapath is live before starting Act 3:

```bash
$ ovs-appctl dpif/show
netdev@ovs-netdev: hit:2 missed:2
  br-class:
    br-class 65534/1: (tap)
    h1 1/2: (system)
    h2 2/3: (system)
    h3 3/4: (system)
```

The line `netdev@ovs-netdev:` followed by the `br-class` ports confirms the userspace datapath is instantiated.

### Restore the default action before sending pings

Act 2 left the flow table holding only the two explicit output rules (`priority=100,ip,nw_dst=10.0.12.2,actions=output:2` and `priority=200,udp,udp_dst=53,actions=output:3`). The `ovs-ofctl del-flows` command in the Act 2 priority-reversal experiment deleted the bridge's default `priority=0 actions=NORMAL` flow, and the restore step never added it back.

That rule set is exactly what we wanted for tracing megaflow mask generation, but it is wrong for the live-traffic experiments in this act. The experiments below send ICMP pings from h1 to h2. A ping is a request followed by a reply. The echo request travels from h1 (10.0.12.1) to h2 (10.0.12.2) and matches the `nw_dst=10.0.12.2` rule, so it is delivered to port 2. The echo reply travels back from h2 (10.0.12.2) to h1 (10.0.12.1). No explicit rule matches a packet whose destination is 10.0.12.1, and with no `NORMAL` fallback present the reply is dropped. The ping would report 100 percent packet loss even though the datapath processed the packets.

We can see the drop with a trace of the reply direction. The echo reply enters on port 2 (h2) carrying destination 10.0.12.1:

```bash
$ ovs-appctl ofproto/trace br-class "in_port=2,dl_src=00:00:10:00:12:02,dl_dst=00:00:10:00:12:01,dl_type=0x0800,nw_src=10.0.12.2,nw_dst=10.0.12.1,nw_proto=1,icmp_type=0,icmp_code=0"
Flow: icmp,in_port=2,vlan_tci=0x0000,dl_src=00:00:10:00:12:02,dl_dst=00:00:10:00:12:01,nw_src=10.0.12.2,nw_dst=10.0.12.1,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-class")
------------------
 0. No match.
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,icmp,in_port=2,nw_dst=10.0.12.0/31,nw_frag=no
Datapath actions: drop
```

The `No match. drop` line confirms the reply has nowhere to go. To make the ping experiments behave like an ordinary Layer 2 switch, we delete the explicit output rules and install a single `priority=0 actions=NORMAL` flow. The `NORMAL` action floods unknown destinations and learns source MAC addresses, exactly as a hardware switch does, so both the request and the reply are forwarded:

```bash
$ ovs-ofctl del-flows br-class
$ ovs-ofctl add-flow br-class "priority=0,actions=NORMAL"
$ ovs-ofctl --no-names dump-flows br-class
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.005s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=NORMAL
```

The table now holds one flow. This is the state every case from A through D assumes. The caching counters we observe do not depend on whether the ping succeeds or fails (the datapath counts every packet it processes, forwarded or dropped), but a successful ping is far easier to reason about, and it matches what you should see on your own terminal. Case E later in this act reinstalls the two explicit rules because it studies the megaflow produced by the `tp_dst=53` rule specifically.

### 1. Case A: EMC enabled, SMC disabled

We enable EMC insertion on every packet (`emc-insert-inv-prob=1`) and disable the SMC. We clear the statistics, send 10 pings (20 packets total: 10 echo requests and 10 echo replies), and check the counters:

```bash
$ ovs-vsctl set Open_vSwitch . other_config:emc-insert-inv-prob=1
$ ovs-vsctl set Open_vSwitch . other_config:smc-enable=false
$ ovs-appctl dpif-netdev/pmd-stats-clear
$ ip netns exec h1 ping -c 10 -W 1 10.0.12.2
PING 10.0.12.2 (10.0.12.2) 56(84) bytes of data.
64 bytes from 10.0.12.2: icmp_seq=1 ttl=64 time=0.203 ms
64 bytes from 10.0.12.2: icmp_seq=2 ttl=64 time=0.205 ms
64 bytes from 10.0.12.2: icmp_seq=3 ttl=64 time=0.408 ms
64 bytes from 10.0.12.2: icmp_seq=4 ttl=64 time=0.743 ms
64 bytes from 10.0.12.2: icmp_seq=5 ttl=64 time=0.305 ms
64 bytes from 10.0.12.2: icmp_seq=6 ttl=64 time=0.343 ms
64 bytes from 10.0.12.2: icmp_seq=7 ttl=64 time=0.405 ms
64 bytes from 10.0.12.2: icmp_seq=8 ttl=64 time=0.266 ms
64 bytes from 10.0.12.2: icmp_seq=9 ttl=64 time=0.491 ms
64 bytes from 10.0.12.2: icmp_seq=10 ttl=64 time=0.188 ms

--- 10.0.12.2 ping statistics ---
10 packets transmitted, 10 received, 0% packet loss, time 9222ms
rtt min/avg/max/mdev = 0.188/0.355/0.743/0.160 ms
$ ovs-appctl dpif-netdev/pmd-stats-show
main thread:
  packets received: 20
  packet recirculations: 0
  avg. datapath passes per packet: 1.00
  phwol hits: 0
  mfex opt hits: 0
  simple match hits: 0
  emc hits: 18
  smc hits: 0
  megaflow hits: 0
  avg. subtable lookups per megaflow hit: 0.00
  miss with success upcall: 2
  miss with failed upcall: 0
  avg. packets per output batch: 1.00
```

The three setup commands (`ovs-vsctl set` twice and `pmd-stats-clear`) produce no output. OVS reports success through exit code only. The ping prints its ten replies, giving 20 packets total. The ping reports `0% packet loss` because the `NORMAL` flow we restored above forwards both the echo requests and the echo replies.

**Analysis**:

- `miss with success upcall: 2`: the first echo request and the first echo reply each had no megaflow in the DPCLS and no EMC entry, so they were sent to userspace. Userspace ran the OpenFlow pipeline, installed a megaflow for each direction, and forwarded the packets. "Success" means userspace resolved the packet without error.
- `emc hits: 18`: with `emc-insert-inv-prob=1`, the flows installed by those two upcalls were immediately inserted into the EMC. Every subsequent packet found its exact miniflow key in the EMC and was forwarded without consulting the DPCLS.
- `smc hits: 0`: the SMC is disabled, so no packet reaches it.

One environment-dependent detail: whether those first two packets show as `miss with success upcall: 2` or as `megaflow hits: 2` depends on whether a covering megaflow from a prior run is still resident in the DPCLS at the start of this cleared run. If a prior megaflow is still present, the first two packets hit it instead of upcalling. The invariant is that exactly two packets take the slower path and the remaining 18 hit the EMC. The lesson -- that 100% EMC insertion drives almost all traffic onto the fastest exact-match path -- holds either way.

### 2. Case B: EMC disabled, SMC enabled

We disable EMC insertion by setting its probability to zero, and enable the SMC:

```bash
$ ovs-vsctl set Open_vSwitch . other_config:emc-insert-inv-prob=0
$ ovs-vsctl set Open_vSwitch . other_config:smc-enable=true
$ ovs-appctl dpif-netdev/pmd-stats-clear
$ ip netns exec h1 ping -c 10 -W 1 10.0.12.2
PING 10.0.12.2 (10.0.12.2) 56(84) bytes of data.
64 bytes from 10.0.12.2: icmp_seq=1 ttl=64 time=0.202 ms
64 bytes from 10.0.12.2: icmp_seq=2 ttl=64 time=0.474 ms
64 bytes from 10.0.12.2: icmp_seq=3 ttl=64 time=0.312 ms
64 bytes from 10.0.12.2: icmp_seq=4 ttl=64 time=0.257 ms
64 bytes from 10.0.12.2: icmp_seq=5 ttl=64 time=0.447 ms
64 bytes from 10.0.12.2: icmp_seq=6 ttl=64 time=0.408 ms
64 bytes from 10.0.12.2: icmp_seq=7 ttl=64 time=0.318 ms
64 bytes from 10.0.12.2: icmp_seq=8 ttl=64 time=0.278 ms
64 bytes from 10.0.12.2: icmp_seq=9 ttl=64 time=0.409 ms
64 bytes from 10.0.12.2: icmp_seq=10 ttl=64 time=0.223 ms

--- 10.0.12.2 ping statistics ---
10 packets transmitted, 10 received, 0% packet loss, time 9211ms
rtt min/avg/max/mdev = 0.202/0.332/0.474/0.091 ms
$ ovs-appctl dpif-netdev/pmd-stats-show
main thread:
  packets received: 20
  packet recirculations: 0
  avg. datapath passes per packet: 1.00
  phwol hits: 0
  mfex opt hits: 0
  simple match hits: 0
  emc hits: 0
  smc hits: 18
  megaflow hits: 2
  avg. subtable lookups per megaflow hit: 1.00
  miss with success upcall: 0
  miss with failed upcall: 0
  avg. packets per output batch: 1.00
```

**Analysis**:

- `megaflow hits: 2`: the first two packets (first echo request and first echo reply) missed the disabled EMC and hit the DPCLS megaflow that was already resident from the previous case. Their signatures were recorded in the SMC bucket.
- `smc hits: 18`: the remaining 18 packets missed the EMC (disabled) and hit the SMC. The SMC checked the 16-bit signature, verified the match against the flow table, and forwarded each packet without reaching the DPCLS.
- `emc hits: 0`: the EMC insertion probability is zero, so no flow was ever inserted.

### 3. Case C: both EMC and SMC disabled (DPCLS only)

We disable both caches, forcing all lookups into the DPCLS:

```bash
$ ovs-vsctl set Open_vSwitch . other_config:emc-insert-inv-prob=0 other_config:smc-enable=false
$ ovs-appctl dpif-netdev/pmd-stats-clear
$ ip netns exec h1 ping -c 10 -W 1 10.0.12.2
PING 10.0.12.2 (10.0.12.2) 56(84) bytes of data.
64 bytes from 10.0.12.2: icmp_seq=1 ttl=64 time=0.195 ms
64 bytes from 10.0.12.2: icmp_seq=2 ttl=64 time=0.379 ms
64 bytes from 10.0.12.2: icmp_seq=3 ttl=64 time=0.480 ms
64 bytes from 10.0.12.2: icmp_seq=4 ttl=64 time=0.336 ms
64 bytes from 10.0.12.2: icmp_seq=5 ttl=64 time=0.190 ms
64 bytes from 10.0.12.2: icmp_seq=6 ttl=64 time=0.411 ms
64 bytes from 10.0.12.2: icmp_seq=7 ttl=64 time=0.642 ms
64 bytes from 10.0.12.2: icmp_seq=8 ttl=64 time=0.513 ms
64 bytes from 10.0.12.2: icmp_seq=9 ttl=64 time=0.255 ms
64 bytes from 10.0.12.2: icmp_seq=10 ttl=64 time=0.268 ms

--- 10.0.12.2 ping statistics ---
10 packets transmitted, 10 received, 0% packet loss, time 9227ms
rtt min/avg/max/mdev = 0.190/0.366/0.642/0.140 ms
$ ovs-appctl dpif-netdev/pmd-stats-show
main thread:
  packets received: 20
  packet recirculations: 0
  avg. datapath passes per packet: 1.00
  phwol hits: 0
  mfex opt hits: 0
  simple match hits: 0
  emc hits: 0
  smc hits: 0
  megaflow hits: 20
  avg. subtable lookups per megaflow hit: 1.00
  miss with success upcall: 0
  miss with failed upcall: 0
  avg. packets per output batch: 1.00
```

**Analysis**:

- `megaflow hits: 20`: every single packet performed a Tuple Space Search lookup in the DPCLS. Neither the EMC nor the SMC were consulted.
- `emc hits: 0`, `smc hits: 0`: both caches are disabled.
- Round-trip times remain in the sub-millisecond range even with all caching disabled. The difference between a cache hit and a one-subtable megaflow lookup is far smaller than kernel scheduling and veth traversal latency on this hardware. The performance difference only becomes significant at high packet rates with many subtables.

### 4. Case D: both EMC and SMC enabled (production posture)

Cases A, B, and C each isolated one layer to make its counter unambiguous. This case enables both the EMC and the SMC together, which reflects the real-world posture for operators who want maximum cache coverage. We run two sub-experiments to show how insertion probability changes which layer registers the most hits.

**Sub-case D1: 100% insertion probability**

With `emc-insert-inv-prob=1` every eligible packet is inserted into the EMC. Once the first upcall installs the megaflow and the first packet gets inserted into the EMC, every subsequent packet is caught at the EMC. The SMC sees nothing.

```bash
$ ovs-vsctl set Open_vSwitch . other_config:emc-insert-inv-prob=1
$ ovs-vsctl set Open_vSwitch . other_config:smc-enable=true
$ ovs-appctl dpif-netdev/pmd-stats-clear
$ ip netns exec h1 ping -c 10 -W 1 10.0.12.2
PING 10.0.12.2 (10.0.12.2) 56(84) bytes of data.
64 bytes from 10.0.12.2: icmp_seq=1 ttl=64 time=0.203 ms
64 bytes from 10.0.12.2: icmp_seq=2 ttl=64 time=0.432 ms
64 bytes from 10.0.12.2: icmp_seq=3 ttl=64 time=0.338 ms
64 bytes from 10.0.12.2: icmp_seq=4 ttl=64 time=0.411 ms
64 bytes from 10.0.12.2: icmp_seq=5 ttl=64 time=0.236 ms
64 bytes from 10.0.12.2: icmp_seq=6 ttl=64 time=0.403 ms
64 bytes from 10.0.12.2: icmp_seq=7 ttl=64 time=0.499 ms
64 bytes from 10.0.12.2: icmp_seq=8 ttl=64 time=0.424 ms
64 bytes from 10.0.12.2: icmp_seq=9 ttl=64 time=0.460 ms
64 bytes from 10.0.12.2: icmp_seq=10 ttl=64 time=0.256 ms

--- 10.0.12.2 ping statistics ---
10 packets transmitted, 10 received, 0% packet loss, time 9209ms
rtt min/avg/max/mdev = 0.203/0.366/0.499/0.096 ms
$ ovs-appctl dpif-netdev/pmd-stats-show
main thread:
  packets received: 20
  packet recirculations: 0
  avg. datapath passes per packet: 1.00
  phwol hits: 0
  mfex opt hits: 0
  simple match hits: 0
  emc hits: 18
  smc hits: 0
  megaflow hits: 0
  avg. subtable lookups per megaflow hit: 0.00
  miss with success upcall: 2
  miss with failed upcall: 0
  avg. packets per output batch: 1.00
```

The counters tell the same story as Case A: `emc hits: 18`, `smc hits: 0`, `miss with success upcall: 2`. The SMC registered zero hits even though it was enabled. This happens because the EMC is always consulted before the SMC. When the EMC hits, the packet never reaches the SMC. With 100% insertion probability the EMC fills immediately after the first upcall, so the SMC is bypassed on every subsequent packet of this flow.

The `miss with success upcall: 2` here depends on the datapath being cold at the start of this case, that is, the megaflow from the previous case having expired. If you run Case D1 immediately after Case C while the megaflow for this flow is still resident in the DPCLS, no upcall is needed: the first two packets hit the resident megaflow, get inserted into the EMC, and you see `emc hits: 20` with `miss with success upcall: 0` instead. Both outcomes teach the same lesson (the EMC catches the flow and the SMC sees nothing); only the slow path for the first two packets differs. The default flow idle timeout (`max-idle`, 10000 milliseconds) means a pause of more than ten seconds between cases is enough for the megaflow to expire and produce the cold-start counters shown above.

**Sub-case D2: default insertion probability (1 in 100)**

The default value of `emc-insert-inv-prob` is 100. At this rate only about 1% of packets are eligible for EMC insertion. Most packets that match the DPCLS megaflow will miss the EMC and fall through to the SMC. We send 50 pings (100 packets) to give the probabilistic EMC insertion enough opportunities to fire, so that both `emc hits` and `smc hits` appear in the final counters.

This case only produces the mixed `emc`/`smc` split if the EMC starts empty for this flow. Case D1 just ran the same flow at 100% insertion, so its EMC entry is still warm. If you run D2 immediately, every packet hits that warm EMC entry and you see `emc hits: 100` with `smc hits: 0`, which hides the effect this case is meant to show. To start cold, let the flow age out of the datapath and the EMC before running D2. The simplest way is to pause for more than the default flow idle timeout of ten seconds after Case D1, or to lower `max-idle` temporarily and wait for `ovs-appctl dpif/dump-flows br-class` to report no flows. The capture below was taken from a cold start.

```bash
$ ovs-vsctl set Open_vSwitch . other_config:emc-insert-inv-prob=100
$ ovs-vsctl set Open_vSwitch . other_config:smc-enable=true
$ ovs-appctl dpif-netdev/pmd-stats-clear
$ ip netns exec h1 ping -c 50 -W 1 -i 0.02 10.0.12.2
PING 10.0.12.2 (10.0.12.2) 56(84) bytes of data.
64 bytes from 10.0.12.2: icmp_seq=1 ttl=64 time=0.221 ms
64 bytes from 10.0.12.2: icmp_seq=2 ttl=64 time=0.131 ms
64 bytes from 10.0.12.2: icmp_seq=3 ttl=64 time=0.169 ms
64 bytes from 10.0.12.2: icmp_seq=4 ttl=64 time=0.230 ms
64 bytes from 10.0.12.2: icmp_seq=5 ttl=64 time=0.212 ms
64 bytes from 10.0.12.2: icmp_seq=6 ttl=64 time=0.197 ms
64 bytes from 10.0.12.2: icmp_seq=7 ttl=64 time=0.174 ms
64 bytes from 10.0.12.2: icmp_seq=8 ttl=64 time=0.190 ms
64 bytes from 10.0.12.2: icmp_seq=9 ttl=64 time=0.182 ms
64 bytes from 10.0.12.2: icmp_seq=10 ttl=64 time=0.167 ms
64 bytes from 10.0.12.2: icmp_seq=11 ttl=64 time=0.153 ms
64 bytes from 10.0.12.2: icmp_seq=12 ttl=64 time=0.203 ms
64 bytes from 10.0.12.2: icmp_seq=13 ttl=64 time=0.152 ms
64 bytes from 10.0.12.2: icmp_seq=14 ttl=64 time=0.164 ms
64 bytes from 10.0.12.2: icmp_seq=15 ttl=64 time=0.176 ms
64 bytes from 10.0.12.2: icmp_seq=16 ttl=64 time=0.145 ms
64 bytes from 10.0.12.2: icmp_seq=17 ttl=64 time=0.252 ms
64 bytes from 10.0.12.2: icmp_seq=18 ttl=64 time=0.181 ms
64 bytes from 10.0.12.2: icmp_seq=19 ttl=64 time=0.201 ms
64 bytes from 10.0.12.2: icmp_seq=20 ttl=64 time=0.173 ms
64 bytes from 10.0.12.2: icmp_seq=21 ttl=64 time=0.241 ms
64 bytes from 10.0.12.2: icmp_seq=22 ttl=64 time=0.191 ms
64 bytes from 10.0.12.2: icmp_seq=23 ttl=64 time=0.196 ms
64 bytes from 10.0.12.2: icmp_seq=24 ttl=64 time=0.172 ms
64 bytes from 10.0.12.2: icmp_seq=25 ttl=64 time=0.190 ms
64 bytes from 10.0.12.2: icmp_seq=26 ttl=64 time=0.212 ms
64 bytes from 10.0.12.2: icmp_seq=27 ttl=64 time=0.239 ms
64 bytes from 10.0.12.2: icmp_seq=28 ttl=64 time=0.189 ms
64 bytes from 10.0.12.2: icmp_seq=29 ttl=64 time=0.198 ms
64 bytes from 10.0.12.2: icmp_seq=30 ttl=64 time=0.188 ms
64 bytes from 10.0.12.2: icmp_seq=31 ttl=64 time=0.172 ms
64 bytes from 10.0.12.2: icmp_seq=32 ttl=64 time=0.186 ms
64 bytes from 10.0.12.2: icmp_seq=33 ttl=64 time=0.180 ms
64 bytes from 10.0.12.2: icmp_seq=34 ttl=64 time=0.179 ms
64 bytes from 10.0.12.2: icmp_seq=35 ttl=64 time=0.265 ms
64 bytes from 10.0.12.2: icmp_seq=36 ttl=64 time=0.225 ms
64 bytes from 10.0.12.2: icmp_seq=37 ttl=64 time=0.197 ms
64 bytes from 10.0.12.2: icmp_seq=38 ttl=64 time=0.200 ms
64 bytes from 10.0.12.2: icmp_seq=39 ttl=64 time=0.162 ms
64 bytes from 10.0.12.2: icmp_seq=40 ttl=64 time=0.183 ms
64 bytes from 10.0.12.2: icmp_seq=41 ttl=64 time=0.170 ms
64 bytes from 10.0.12.2: icmp_seq=42 ttl=64 time=0.176 ms
64 bytes from 10.0.12.2: icmp_seq=43 ttl=64 time=0.186 ms
64 bytes from 10.0.12.2: icmp_seq=44 ttl=64 time=0.195 ms
64 bytes from 10.0.12.2: icmp_seq=45 ttl=64 time=0.177 ms
64 bytes from 10.0.12.2: icmp_seq=46 ttl=64 time=0.185 ms
64 bytes from 10.0.12.2: icmp_seq=47 ttl=64 time=0.200 ms
64 bytes from 10.0.12.2: icmp_seq=48 ttl=64 time=0.195 ms
64 bytes from 10.0.12.2: icmp_seq=49 ttl=64 time=0.168 ms
64 bytes from 10.0.12.2: icmp_seq=50 ttl=64 time=0.178 ms

--- 10.0.12.2 ping statistics ---
50 packets transmitted, 50 received, 0% packet loss, time 1561ms
rtt min/avg/max/mdev = 0.181/0.354/0.667/0.123 ms
$ ovs-appctl dpif-netdev/pmd-stats-show
main thread:
  packets received: 100
  packet recirculations: 0
  avg. datapath passes per packet: 1.00
  phwol hits: 0
  mfex opt hits: 0
  simple match hits: 0
  emc hits: 35
  smc hits: 63
  megaflow hits: 0
  avg. subtable lookups per megaflow hit: 0.00
  miss with success upcall: 2
  miss with failed upcall: 0
  avg. packets per output batch: 1.00
```

**Analysis**:

The 100 packets break down as follows:

- `miss with success upcall: 2`: the first echo request and first echo reply each triggered an upcall. Userspace installed a DPCLS megaflow for each direction and recorded the flows in the SMC.
- `emc hits: 35` + `smc hits: 63` = 98: every remaining packet was handled by one of the two caches without any upcall.
- `megaflow hits: 0`: neither the EMC nor the SMC ever fell through to the DPCLS for the cached flows.

The split between 35 and 63 is determined by when the probabilistic EMC insertion fired. At 1-in-100, roughly 1% of packets crossing the SMC are promoted into the EMC. Once a packet is promoted, all subsequent packets for that flow hit the EMC instead of the SMC. The exact split varies between runs, but the sum always equals 98 and `megaflow hits` is always zero because the two caches together catch everything that the DPCLS megaflow would otherwise handle.

Cases A, B, and C were designed to be isolated so that the counter for each layer is unambiguous. Without that isolation you would see a split like 35/63 without knowing what it means. Cases A and B each show what 100% domination by one layer looks like. Case C shows the DPCLS-only baseline. Case D combines them and the counters have a concrete interpretation because you saw each one in isolation first.

### 5. Case E: the EMC is more selective than the DPCLS megaflow

Act 2, section 3 showed that when a DNS packet (UDP destination port 53) enters on h1 and matches the `priority=200,udp,tp_dst=53` rule, ovs-vswitchd installs this DPCLS megaflow:

```
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_frag=no,tp_dst=53
```

The field `tp_dst=53` appears without a mask suffix. The field `tp_src` is absent entirely. An absent field is fully wildcarded: its implied mask is all-zeros, meaning the DPCLS imposes no check on the source port. One DPCLS entry matches any UDP packet entering on h1 with destination port 53, regardless of source port.

The EMC behaves differently. It stores the complete miniflow key of the specific packet that was inserted: source MAC, destination MAC, IPv4 protocol number, source IP, destination IP, fragmentation flag, source port, destination port, and incoming port number. A later packet with the same destination port 53 but a different source port will have a different miniflow key and will miss the EMC, even though the DPCLS megaflow treats both identically.

This experiment demonstrates that difference directly. We run two phases back-to-back so the DPCLS megaflow installed in Phase A is still present when Phase B runs.

This case studies the megaflow produced by the `priority=200,udp,tp_dst=53` rule, so we first reinstall the two explicit rules that the reset step at the start of this act removed. Case E sends UDP packets from h1 to h3 destined to port 53, which match the `tp_dst=53` rule and are output to port 3, so it does not rely on the `NORMAL` flow:

```bash
$ ovs-ofctl del-flows br-class
$ ovs-ofctl add-flow br-class "priority=100,ip,nw_dst=10.0.12.2,actions=output:2"
$ ovs-ofctl add-flow br-class "priority=200,udp,udp_dst=53,actions=output:3"
$ ovs-ofctl --no-names dump-flows br-class
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.006s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,udp,tp_dst=53 actions=output:3
 cookie=0x0, duration=0.013s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,nw_dst=10.0.12.2 actions=output:2
```

**Phase A: install the megaflow and populate the EMC with source port 12345**

```bash
$ ovs-vsctl set Open_vSwitch . other_config:emc-insert-inv-prob=1
$ ovs-vsctl set Open_vSwitch . other_config:smc-enable=false
$ ovs-appctl dpif-netdev/pmd-stats-clear
$ ip netns exec h1 python3 -c "
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('10.0.12.1', 12345))
for i in range(10):
    s.sendto(b'x', ('10.0.12.3', 53))
    time.sleep(0.01)
s.close()
"
$ ovs-appctl dpif-netdev/pmd-stats-show
main thread:
  packets received: 10
  packet recirculations: 0
  avg. datapath passes per packet: 1.00
  phwol hits: 0
  mfex opt hits: 0
  simple match hits: 0
  emc hits: 9
  smc hits: 0
  megaflow hits: 0
  avg. subtable lookups per megaflow hit: 0.00
  miss with success upcall: 1
  miss with failed upcall: 0
  avg. packets per output batch: 1.00
```

The first packet produced `miss with success upcall: 1`. Userspace ran the OpenFlow pipeline, matched the `priority=200,udp,tp_dst=53` rule, and installed a DPCLS megaflow. With insertion probability set to 1, the complete exact flow key for this packet -- including `tp_src=12345` -- was inserted into the EMC. Packets 2 through 10 hit the EMC directly, producing `emc hits: 9`.

To confirm what the installed DPCLS entry actually stores, we send one more packet and dump the datapath flows:

```bash
$ ip netns exec h1 python3 -c "
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(('10.0.12.1', 12345))
s.sendto(b'x', ('10.0.12.3', 53))
s.close()
" && ovs-appctl dpif/dump-flows br-class
recirc_id(0),in_port(2),packet_type(ns=0,id=0),eth_type(0x0800),ipv4(proto=17,frag=no),udp(dst=53), packets:10, bytes:430, used:0.008s, actions:4
```

The `dpif/dump-flows` command displays the raw DPCLS representation. The notation `in_port(2)` is the dpif port number for h1 (recall from Act 1: h1 has OpenFlow port 1 and dpif port 2). The critical observation is `udp(dst=53)` with no `udp(src=...)` component. The source port is absent, confirming the DPCLS imposes no check on `tp_src`. Any UDP packet entering on h1 with destination port 53 will match this entry regardless of source port.

The `packets:10, bytes:430, used:0.008s` fields are per-entry statistics: they report how many packets have matched this megaflow, how many bytes those packets carried, and how long ago the last match occurred. They depend on how much traffic has already used the entry by the time you run the dump, so they vary from run to run. The number ten here reflects the Phase A packets that this single wildcard entry has already absorbed. If you ran the dump on a freshly installed entry before any packet matched it, you would instead see `packets:0, bytes:0, used:never`. The field that proves the teaching point, and that does not vary, is `udp(dst=53)` with no source port component.

**Phase B: different source port, same DPCLS megaflow**

Immediately after Phase A, without any delay that would allow the DPCLS entry to expire, we clear only the statistics and send 10 more packets using source port 54321:

```bash
$ ovs-appctl dpif-netdev/pmd-stats-clear
$ ip netns exec h1 python3 -c "
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('10.0.12.1', 54321))
for i in range(10):
    s.sendto(b'x', ('10.0.12.3', 53))
    time.sleep(0.01)
s.close()
"
$ ovs-appctl dpif-netdev/pmd-stats-show
main thread:
  packets received: 10
  packet recirculations: 0
  avg. datapath passes per packet: 1.00
  phwol hits: 0
  mfex opt hits: 0
  simple match hits: 0
  emc hits: 9
  smc hits: 0
  megaflow hits: 1
  avg. subtable lookups per megaflow hit: 1.00
  miss with success upcall: 0
  miss with failed upcall: 0
  avg. packets per output batch: 1.00
```

Three counters tell the complete story:

`miss with success upcall: 0`. Source port 54321 did not trigger any call to ovs-vswitchd. The DPCLS megaflow from Phase A already covered this new source port because that megaflow wildcards `tp_src` entirely.

`megaflow hits: 1`. The first Phase B packet missed the EMC. The EMC held an entry for the complete key including `tp_src=12345`, not `tp_src=54321`. These are different miniflow keys and the EMC performs no wildcarding. The packet fell through to the DPCLS, which matched it against the existing wildcard entry and forwarded it without an upcall.

`emc hits: 9`. After the first packet was forwarded by the DPCLS, the complete exact key for `tp_src=54321` was inserted into the EMC at 100% insertion probability. Packets 2 through 10 then hit the EMC directly.

**What this proves**

The DPCLS megaflow from Phase A stored `tp_dst=53` as an exact field (every bit checked) while leaving `tp_src` fully wildcarded (absent from the entry). The EMC is the structure where an entire packet key is stored at full precision with no wildcarding whatsoever. When Phase A inserted the `tp_src=12345` key into the EMC and Phase B presented a packet with `tp_src=54321`, the EMC had no way to reuse the Phase A entry. The DPCLS megaflow is the general case where some fields are exact, some are masked, and some are absent. The EMC is the special case where every single field is exact. That is where the word "Exact" in Exact Match Cache comes from.

---

## Act 4: Break and Fix Scenarios

Case E in Act 3 reinstalled the two explicit output rules to study the `tp_dst=53` megaflow. The scenarios in this act send ordinary ICMP pings between h1 and h2 and expect both the request and the reply to be forwarded, so we restore the `priority=0 actions=NORMAL` flow again, exactly as we did at the start of Act 3:

```bash
$ ovs-ofctl del-flows br-class
$ ovs-ofctl add-flow br-class "priority=0,actions=NORMAL"
$ ovs-ofctl --no-names dump-flows br-class
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.005s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=NORMAL
```

With the `NORMAL` flow back in place, the pings below report `0% packet loss`.

### Scenario 1: EMC and SMC disabled (cache-thrashing simulation)

In a high-scale network with millions of active connections, attempting to cache flows in a small EMC table causes cache collisions. Entries overwrite each other constantly (cache thrashing), which degrades performance due to the overhead of useless cache insertions. One common response is to disable the EMC and SMC entirely and rely solely on the DPCLS.

#### Break

Disable both caches:

```bash
$ ovs-vsctl set Open_vSwitch . other_config:emc-insert-inv-prob=0 other_config:smc-enable=false
```

This command produces no output. A silent exit means the configuration was accepted by the OVSDB. Verify the values:

```bash
$ ovs-vsctl get Open_vSwitch . other_config
{emc-insert-inv-prob="0", smc-enable="false"}
```

Both keys are set as intended. The EMC insertion probability is zero, meaning no flows will be inserted into the Exact Match Cache, and the Signature Match Cache is disabled.

#### Diagnostic path

Clear the statistics counters, send traffic, and inspect the PMD counters:

```bash
$ ovs-appctl dpif-netdev/pmd-stats-clear
```

This command produces no output. It zeroes all per-PMD-thread counters. Now send two pings from `h1` to `h2`:

```bash
$ ip netns exec h1 ping -c 2 -W 1 10.0.12.2
PING 10.0.12.2 (10.0.12.2) 56(84) bytes of data.
64 bytes from 10.0.12.2: icmp_seq=1 ttl=64 time=0.604 ms
64 bytes from 10.0.12.2: icmp_seq=2 ttl=64 time=0.199 ms

--- 10.0.12.2 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1014ms
rtt min/avg/max/mdev = 0.199/0.401/0.604/0.202 ms
```

Two echo requests and two echo replies give four packets total. Read the PMD statistics:

```bash
$ ovs-appctl dpif-netdev/pmd-stats-show
main thread:
  packets received: 4
  packet recirculations: 0
  avg. datapath passes per packet: 1.00
  phwol hits: 0
  mfex opt hits: 0
  simple match hits: 0
  emc hits: 0
  smc hits: 0
  megaflow hits: 2
  avg. subtable lookups per megaflow hit: 1.00
  miss with success upcall: 2
  miss with failed upcall: 0
  avg. packets per output batch: 1.00
```

Both `emc hits` and `smc hits` are zero, confirming both caches are inactive. The first packet in each direction had no megaflow to match and was sent as an upcall, giving `miss with success upcall: 2`. After userspace installed the megaflow entries, the second echo request and second echo reply hit those megaflows, giving `megaflow hits: 2`. In a real production environment with millions of active connections, disabling both caches forces every packet through a Tuple Space Search in the DPCLS, consuming significantly more CPU per packet.

#### Fix

Remove the zero insertion probability and re-enable the SMC:

```bash
$ ovs-vsctl remove Open_vSwitch . other_config emc-insert-inv-prob
$ ovs-vsctl set Open_vSwitch . other_config:smc-enable=true
```

Both commands produce no output. Verify the configuration returned to a caching state:

```bash
$ ovs-vsctl get Open_vSwitch . other_config
{smc-enable="true"}
```

The `emc-insert-inv-prob` key is gone, which returns the EMC insertion probability to its default of 1 in 100. The `smc-enable` key is now `true`. Future traffic will populate the SMC and, at the default rate, some flows will also enter the EMC.

---

### Scenario 2: megaflows disabled (upcall bottleneck simulation)

Disabling megaflows forces the datapath to match every packet by its exact header values (microflows). This simulates the original behavior of Open vSwitch before megaflows were introduced. Understanding it helps clarify why megaflows were needed in the first place.

#### Break

Disable megaflow wildcard lookups:

```bash
$ ovs-appctl upcall/disable-megaflows
megaflows disabled
```

#### Diagnostic path

Clear the PMD stats and send two pings:

```bash
$ ovs-appctl dpif-netdev/pmd-stats-clear
$ ip netns exec h1 ping -c 2 -W 1 10.0.12.2
PING 10.0.12.2 (10.0.12.2) 56(84) bytes of data.
64 bytes from 10.0.12.2: icmp_seq=1 ttl=64 time=0.302 ms
64 bytes from 10.0.12.2: icmp_seq=2 ttl=64 time=0.418 ms

--- 10.0.12.2 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1036ms
rtt min/avg/max/mdev = 0.302/0.360/0.418/0.058 ms
```

Both pings succeed. Even with megaflows disabled, each packet is still resolved by userspace and forwarded. Read the PMD statistics:

```bash
$ ovs-appctl dpif-netdev/pmd-stats-show
main thread:
  packets received: 4
  packet recirculations: 0
  avg. datapath passes per packet: 1.00
  phwol hits: 0
  mfex opt hits: 0
  simple match hits: 0
  emc hits: 0
  smc hits: 2
  megaflow hits: 0
  avg. subtable lookups per megaflow hit: 0.00
  miss with success upcall: 2
  miss with failed upcall: 0
  avg. packets per output batch: 1.00
```

The most important counter is `megaflow hits: 0`. In all cases of Act 3, this counter reflected packets being handled by wildcarded entries in the DPCLS. Here it is zero because `upcall/disable-megaflows` prevents OVS from generating wildcarded datapath flows at all.

`miss with success upcall: 2` shows that two packets required a trip to userspace. These are the first echo request and first echo reply. Userspace ran each through the OpenFlow pipeline, determined the correct output port, and installed an exact-match microflow entry in the datapath.

`smc hits: 2` requires careful explanation. The SMC was re-enabled at the end of Scenario 1's fix step. Disabling megaflows only prevents OVS from generating wildcarded entries. It does not disable the caching layers. The SMC stores a 16-bit signature that identifies a specific microflow, not a wildcarded megaflow key. After the first echo request was resolved by an upcall and its exact-match entry installed, the SMC recorded a signature for that microflow. When the second echo request arrived -- carrying the same flow key as the first -- the SMC signature matched and the packet was forwarded without another upcall. The same process repeated for the second echo reply.

Dump the installed datapath flows to see what microflow entries look like compared to the wildcarded megaflows from Act 3:

```bash
$ ovs-appctl dpif/dump-flows br-class
skb_priority(0),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),recirc_id(0),dp_hash(0),in_port(2),packet_type(ns=0,id=0),eth(src=00:00:10:00:12:01,dst=00:00:10:00:12:02),eth_type(0x0800),ipv4(src=10.0.12.1,dst=10.0.12.2,proto=1,tos=0,ttl=64,frag=no),icmp(type=8,code=0), packets:1, bytes:98, used:0.001s, actions:3
skb_priority(0),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),recirc_id(0),dp_hash(0),in_port(3),packet_type(ns=0,id=0),eth(src=00:00:10:00:12:02,dst=00:00:10:00:12:01),eth_type(0x0800),ipv4(src=10.0.12.2,dst=10.0.12.1,proto=1,tos=0,ttl=64,frag=no),icmp(type=0,code=0), packets:1, bytes:98, used:0.001s, actions:2
```

Compare these entries to the megaflow produced in Act 2 for the `priority=100,ip,nw_dst=10.0.12.2` rule:

```
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_dst=10.0.12.2,nw_frag=no,tp_dst=0x2000/0xe000
```

That single wildcarded entry could match millions of packets with different source IPs, different MAC addresses, and different source ports, because all those fields were omitted from the entry.

The microflow entries here are completely different. Every field is spelled out exactly: `eth(src=00:00:10:00:12:01,dst=00:00:10:00:12:02)`, `ipv4(src=10.0.12.1,dst=10.0.12.2,proto=1,tos=0,ttl=64,frag=no)`, `icmp(type=8,code=0)`. There is no mask and no wildcard. A packet that differs in even one of these fields -- such as a ping from a third host with a different source MAC -- will not match this entry and will need its own upcall and its own separate entry. In a network with millions of active connections, this produces millions of separate microflow entries rather than a small number of wildcarded megaflows, exhausting the datapath flow table and forcing continuous upcalls. This is the upcall bottleneck that megaflows were designed to eliminate.

#### Fix

Re-enable megaflows to restore wildcarded matching:

```bash
$ ovs-appctl upcall/enable-megaflows
megaflows enabled
```

---

## Source Tour

These source locations support the claims made in this lab. All paths are relative to the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`.

### Schema definitions

- The `smc-enable` key of the `other_config` column, in `vswitchd/vswitch.xml`.
- The `emc-insert-inv-prob` key of the `other_config` column, also in `vswitchd/vswitch.xml`.

### Cache implementations

- The `EM_FLOW_HASH_SHIFT`, `EM_FLOW_HASH_ENTRIES`, `SMC_ENTRIES`, and `SMC_ENTRY_PER_BUCKET` macros in `lib/dpif-netdev-private-dfc.h` define the sizes and masks for the caching layers. `EM_FLOW_HASH_SHIFT` is 13, yielding 8192 entries in the EMC. `SMC_ENTRIES` is 2^20 = 1048576 entries, using 4 entries per bucket.
- `emc_lookup()` in `lib/dpif-netdev-private-dfc.h` computes the direct hash slots and performs an exact miniflow comparison using `emc_flow_key_equal_mf()`.

### Pipeline flow

- `dfc_processing()` in `lib/dpif-netdev.c`. If EMC is enabled, it searches the EMC. Packets that miss are added to a batch for SMC lookup.
- `smc_lookup_batch()` in `lib/dpif-netdev.c`. It prefetches cache buckets and performs set-associative signature matching. Packets hitting the SMC are probabilistically inserted back into the EMC.
- `fast_path_processing()` in `lib/dpif-netdev.c`. Packets that missed both caching tiers are searched in the DPCLS using `dpcls_lookup`.

### OpenFlow classifier

- `classifier_lookup__()` in `lib/classifier.c`. Organizes rules into subtables sorted by descending priority and visits the highest-priority subtable first.
- The `PVECTOR_FOR_EACH_PRIORITY` loop inside `classifier_lookup__()` in `lib/classifier.c`, which stops searching subtables once the best match priority is established.

### DPCLS subtable selection

- `dpcls_subtable_get_best_impl()` in `lib/dpif-netdev-lookup.c`. Probes registered implementations in priority order to assign the lookup function for each new subtable.

---

## Completion Check

To demonstrate mastery of microflows, megaflows, and OVS userspace caching:

1. Explain how OVS determines which fields of a packet should be wildcarded in the generated megaflow when matching an OpenFlow rule.
2. Given a scenario with 10,000 active flows, explain why setting `emc-insert-inv-prob=0` and `smc-enable=true` yields better performance than enabling the EMC.
3. Use the `ofproto/trace` utility to find the generated megaflow mask for a simulated UDP packet destined to port 80, when there is an OpenFlow rule matching `tp_dst=80`. Explain the resulting mask width.
4. Explain why the first packet of a brand-new flow always triggers an upcall even when the EMC is enabled and `emc-insert-inv-prob=1`.
5. In Case E of Act 3, the Phase B packet with `tp_src=54321` caused one `megaflow hits` rather than one `miss with success upcall`. Explain precisely why no upcall was needed even though the EMC missed.
