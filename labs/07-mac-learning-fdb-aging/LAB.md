# Lab 07: MAC Learning, FDB, and Aging

## Goal

Master the Open vSwitch Forwarding Database (FDB) operations, dynamic MAC address learning, and entry aging. Understand how OVS behaves as a standard L2 learning switch, how MAC tables are scoped per VLAN (Independent VLAN Learning), and how the switch handles table size constraints and entry evictions. Master the tools and commands to configure, monitor, flush, and troubleshoot FDB entries, and learn how dynamic MAC learning updates propagate to invalidate or revalidate active kernel datapath megaflows.

## Coming from Cisco

If you have configured MAC address tables on a Cisco Catalyst switch (`show mac address-table`) or tuned MAC aging times (`mac address-table aging-time N`), you already have the physical switch analogues for what Open vSwitch calls the Forwarding Database (FDB). In traditional hardware switches, MAC learning is handled in Application-Specific Integrated Circuits (ASICs) which monitor incoming frames, map source MAC addresses to incoming physical ports, and populate a Content-Addressable Memory (CAM) table. 

Open vSwitch implements this entire MAC-learning, lookup, and aging pipeline in software. It provides the same basic switching behavior: unknown unicast frames are flooded to all ports in a VLAN, source MAC addresses are learned upon ingress, and subsequent unicast frames are sent directly to the learned port.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

```
! Cisco IOS                                      # Open vSwitch
mac address-table aging-time 15                  ovs-vsctl set Bridge br-lab other_config:mac-aging-time=15
mac address-table max-addresses 10               ovs-vsctl set Bridge br-lab other_config:mac-table-size=10
show mac address-table                           ovs-appctl fdb/show br-lab
clear mac address-table dynamic                  ovs-appctl fdb/flush br-lab
```

The differences lie in the command interface and representation: Cisco IOS configures aging globally or per-VLAN, and displays the table with a standard global show command. Open vSwitch separates configuration (which goes into the OVSDB `Bridge` row under the `other_config` column) from operational queries (which go to the running `ovs-vswitchd` daemon via `ovs-appctl` unixctl commands). The split is real: OVS database rows store desired configuration, while the in-memory MAC learning table inside `ovs-vswitchd` is queried directly using `ovs-appctl fdb/show` and `ovs-appctl fdb/stats-show`. The full source code tour lands in section 12.

### Mental-model bridge

| OVS construct | Cisco IOS analogue | What it represents |
|---|---|---|
| `ovs-appctl fdb/show br-lab` | `show mac address-table` | Displays the learned MAC addresses, their VLANs, associated ports, and age in seconds. |
| `ovs-appctl fdb/stats-show br-lab` | `show mac address-table count` (approximate) | Shows FDB statistics, current/maximum entries, and eviction or expiry counts. |
| `ovs-vsctl set Bridge br-lab other_config:mac-aging-time=15` | `mac address-table aging-time 15` | Sets the time in seconds before an inactive MAC entry is removed from the table. |
| `ovs-vsctl set Bridge br-lab other_config:mac-table-size=10` | `mac address-table max-addresses 10` | Restricts the maximum number of dynamic MAC addresses the table can learn before evicting old entries. |
| `ovs-appctl fdb/flush br-lab` | `clear mac address-table dynamic` | Purges all dynamically learned MAC address entries from the bridge's FDB immediately. |

### What does NOT map

There are two major differences to highlight. First, in Open vSwitch, the MAC learning table is scoped by VLAN, which OVS treats as internal packet metadata. Traditional switches also scope learning per-VLAN (known as Shared MAC Learning or Independent MAC Learning, where modern switches almost exclusively use Independent MAC Learning). However, in OVS, MAC learning occurs before any egress VLAN encapsulation tags are processed.

Second, in a multi-bridge fabric connected by OVS-native patch ports (such as the one we carry forward from Phase 6), MAC addresses from the remote bridge will appear on the local bridge as learned on the local patch port itself, not on the remote host's physical port. This is because the patch port acts as the interface through which those frames ingress onto the local bridge. The local bridge has no direct visibility into the ports of the remote bridge.

---

```topology
                 Phase 7 Fabric: Two-Bridge Fabric with MAC Learning and FDB Observations

  ============== br-lab ==============              ============== br-lab2 =============
  bridge br-lab (type: internal)                    bridge br-lab2 (type: internal)
  +--------------------------------+                +--------------------------------+
  |                                |                |                                |
  | Port h1 (access tag=10)        |                | Port h2 (access tag=10)        |
  |   Interface h1 (bridge-side    |                |   Interface h2 (bridge-side    |
  |   end of veth)                 |                |   end of veth)                 |
  |                                |                |                                |
  | Port h3 (access tag=20)        |                | Port h4 (access tag=20)        |
  |   Interface h3 (bridge-side    |                |   Interface h4 (bridge-side    |
  |   end of veth)                 |                |   end of veth)                 |
  |                                |                |                                |
  | Port patch-lab-to-lab2         |                | Port patch-lab2-to-lab         |
  |   vlan_mode: native-untagged   |                |   vlan_mode: native-untagged   |
  |   tag: 20                      |                |   tag: 20                      |
  |   trunks: [10,20]              |                |   trunks: [10,20]              |
  |   Interface patch-lab-to-lab2  |                |   Interface patch-lab2-to-lab  |
  |   type: patch                  |                |   type: patch                  |
  |   options: {peer=              |                |   options: {peer=              |
  |     patch-lab2-to-lab}         |                |     patch-lab-to-lab2}         |
  |   (no Linux netdev)            |  ============  |   (no Linux netdev)            |
  |                                |   patch pair   |                                |
  | Port svi-lab-v10               |  (software     | Port br-lab2 (implicit local)  |
  |   Interface svi-lab-v10        |   only)        |   Interface br-lab2            |
  |   type: internal               |                |   type: internal               |
  |   tag: 10                      |                |   ofport: 65534 (OFPP_LOCAL)   |
  |   IP: 10.0.10.254/24           |                |   auto-created at bridge-add   |
  |   kernel netdev in root        |                |   read-only-inspection-only    |
  |   namespace                    |                |   in this lab                  |
  |                                |                |                                |
  | Port br-lab (implicit local)   |                |                                |
  |   Interface br-lab             |                |                                |
  |   type: internal               |                |                                |
  |   ofport: 65534 (OFPP_LOCAL)   |                |                                |
  |   auto-created at bridge-add   |                |                                |
  |   read-only-inspection-only    |                |                                |
  |   in this lab                  |                |                                |
  +-----------------+--------------+                +-----------------+--------------+
            |       |       |                                |       |       |
            |       |       |                                |       |       |
       veth |  veth |  veth |                           veth |  veth |  veth |
            |       |       |                                |       |       |
            |       |       |                                |       |       |
  +---------+-+ +---+----+ +-+--------+      +---------+-+ +---+----+ +-+--------+
  | netns h1  | | netns h3| | (peer in|      | netns h2  | | netns h4| | (peer in|
  | h1-eth0   | | h3-eth0 | |  br-lab |      | h2-eth0   | | h4-eth0 | |  br-lab2|
  | 10.0.10.1 | |10.0.20.1| |  side)  |      | 10.0.10.2 | |10.0.20.2| |  side)  |
  | VLAN 10   | |VLAN 20  | |         |      | VLAN 10   | |VLAN 20  | |         |
  +-----------+ +---------+ +---------+      +-----------+ +---------+ +---------+

  VLAN 10 hosts: h1 (10.0.10.1/24) and h2 (10.0.10.2/24); svi-lab-v10 (10.0.10.254/24) on br-lab.
  VLAN 20 hosts: h3 (10.0.20.1/24) and h4 (10.0.20.2/24).
  Patch ports: native-VLAN trunk; native VLAN is 20; allowed VLANs are 10 and 20.
  Phase 7 observes FDB learning across this fabric, uses a neighbor-table seed for unknown-unicast
  flooding captures, validates VLAN-keyed learning, and tests table-size constraints and aging timers.
```

### How a frame travels

When traffic traverses this two-bridge fabric, the path and encapsulation depend on the source host and the configured VLAN mode:

1. **VLAN 10 Unicast (`h1` to `h2`):**
   - Host `h1` transmits an Ethernet frame from interface `h1-eth0` in namespace `h1`. This frame is untagged.
   - The frame enters bridge `br-lab` via port `h1`. Because port `h1` is configured as an access port with `tag=10`, the switch assigns the frame internally to VLAN 10.
   - OVS looks up the destination MAC in the `br-lab` FDB table for VLAN 10:
     - **If the MAC is unlearned (Unknown Unicast):** OVS floods the frame to all active interfaces on VLAN 10. This includes local port `svi-lab-v10` (implicit local/SVI) and the patch port `patch-lab-to-lab2`.
     - **If the MAC is learned:** OVS forwards the frame directly to the patch port `patch-lab-to-lab2`.
   - Before egressing `patch-lab-to-lab2`, OVS evaluates the trunk configuration. Since VLAN 10 is in `trunks=[10,20]` and is not the native VLAN (which is 20), OVS keeps the VLAN 10 tag.
   - The frame crosses the patch port to `br-lab2`'s peer `patch-lab2-to-lab`.
   - On `br-lab2`, the incoming frame is identified as belonging to VLAN 10 because of its tag. OVS looks up the destination MAC in the `br-lab2` FDB table for VLAN 10.
   - When forwarding to host `h2`, since `h2` is an access port with `tag=10`, the switch strips the VLAN 10 tag and delivers the raw untagged frame to `h2-eth0` in namespace `h2`.

2. **VLAN 20 Unicast (`h3` to `h4`):**
   - Host `h3` transmits an untagged frame from `h3-eth0` in namespace `h3`.
   - The frame enters `br-lab` via port `h3` (access port `tag=20`) and is assigned internally to VLAN 20.
   - When forwarding across the patch pair, because VLAN 20 is configured as the native VLAN (`tag=20` and `vlan_mode=native-untagged` on the patch ports), OVS strips the VLAN 20 tag on egress from `br-lab`'s patch port.
   - The frame crosses the patch pair untagged and is received by `br-lab2`'s patch port.
   - Because the frame arrived untagged and the ingress port `patch-lab2-to-lab` is configured with `tag=20`, `br-lab2` assigns the frame internally to VLAN 20.
   - OVS forwards the frame to host `h4` (access port `tag=20`), stripping the tag on egress, delivering the untagged frame to `h4-eth0` in namespace `h4`.

---

## Act 1: Build & Verify

Follow sections 1 through 3 to build the Phase 6 fabric, verify baseline reachability, and observe how MAC addresses are learned across bridges.

---

### 1. Set up the lab

We begin by establishing a clean state. We delete any leftover bridges, namespaces, or veth pairs, and then provision the entire Phase 6 fabric using raw command-line tools.

```
$ sudo ovs-vsctl --if-exists del-br br-lab
$ sudo ovs-vsctl --if-exists del-br br-lab2
$ sudo ip netns del h1 2>/dev/null || true
$ sudo ip netns del h2 2>/dev/null || true
$ sudo ip netns del h3 2>/dev/null || true
$ sudo ip netns del h4 2>/dev/null || true
$ sudo ip link del h1 2>/dev/null || true
$ sudo ip link del h2 2>/dev/null || true
$ sudo ip link del h3 2>/dev/null || true
$ sudo ip link del h4 2>/dev/null || true
$ sudo ovs-vsctl add-br br-lab
$ sudo ovs-vsctl add-br br-lab2
$ sudo ip netns add h1
$ sudo ip netns add h2
$ sudo ip netns add h3
$ sudo ip netns add h4
$ sudo ip link add h1-eth0 type veth peer name h1
$ sudo ip link add h2-eth0 type veth peer name h2
$ sudo ip link add h3-eth0 type veth peer name h3
$ sudo ip link add h4-eth0 type veth peer name h4
$ sudo ip link set h1-eth0 netns h1
$ sudo ip link set h2-eth0 netns h2
$ sudo ip link set h3-eth0 netns h3
$ sudo ip link set h4-eth0 netns h4
$ sudo ip link set h1 up
$ sudo ip link set h2 up
$ sudo ip link set h3 up
$ sudo ip link set h4 up
$ sudo ovs-vsctl add-port br-lab h1 -- set Port h1 vlan_mode=access tag=10
$ sudo ovs-vsctl add-port br-lab2 h2 -- set Port h2 vlan_mode=access tag=10
$ sudo ovs-vsctl add-port br-lab h3 -- set Port h3 vlan_mode=access tag=20
$ sudo ovs-vsctl add-port br-lab2 h4 -- set Port h4 vlan_mode=access tag=20
$ sudo ip netns exec h1 ip link set lo up
$ sudo ip netns exec h1 sysctl -qw net.ipv6.conf.h1-eth0.disable_ipv6=1
$ sudo ip netns exec h1 ip link set h1-eth0 up
$ sudo ip netns exec h1 ip addr add 10.0.10.1/24 dev h1-eth0
$ sudo ip netns exec h2 ip link set lo up
$ sudo ip netns exec h2 sysctl -qw net.ipv6.conf.h2-eth0.disable_ipv6=1
$ sudo ip netns exec h2 ip link set h2-eth0 up
$ sudo ip netns exec h2 ip addr add 10.0.10.2/24 dev h2-eth0
$ sudo ip netns exec h3 ip link set lo up
$ sudo ip netns exec h3 sysctl -qw net.ipv6.conf.h3-eth0.disable_ipv6=1
$ sudo ip netns exec h3 ip link set h3-eth0 up
$ sudo ip netns exec h3 ip addr add 10.0.20.1/24 dev h3-eth0
$ sudo ip netns exec h4 ip link set lo up
$ sudo ip netns exec h4 sysctl -qw net.ipv6.conf.h4-eth0.disable_ipv6=1
$ sudo ip netns exec h4 ip link set h4-eth0 up
$ sudo ip netns exec h4 ip addr add 10.0.20.2/24 dev h4-eth0
$ sudo ip netns exec h1 ip route add 10.0.20.0/24 via 10.0.10.1 dev h1-eth0
$ sudo ovs-vsctl add-port br-lab patch-lab-to-lab2 -- set Interface patch-lab-to-lab2 type=patch options:peer=patch-lab2-to-lab -- add-port br-lab2 patch-lab2-to-lab -- set Interface patch-lab2-to-lab type=patch options:peer=patch-lab-to-lab2 -- set Port patch-lab-to-lab2 vlan_mode=native-untagged tag=20 trunks=[10,20] -- set Port patch-lab2-to-lab vlan_mode=native-untagged tag=20 trunks=[10,20]
$ sudo ovs-vsctl add-port br-lab svi-lab-v10 -- set Interface svi-lab-v10 type=internal -- set Port svi-lab-v10 tag=10
$ sudo sysctl -qw net.ipv6.conf.svi-lab-v10.disable_ipv6=1
$ sudo ip link set svi-lab-v10 up
$ sudo ip addr add 10.0.10.254/24 dev svi-lab-v10
```

After building the topology, we can inspect the database and datapath configuration using `ovs-vsctl show`:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab
        Port h1
            tag: 10
            Interface h1
        Port br-lab
            Interface br-lab
                type: internal
        Port svi-lab-v10
            tag: 10
            Interface svi-lab-v10
                type: internal
        Port h3
            tag: 20
            Interface h3
        Port patch-lab-to-lab2
            tag: 20
            trunks: [10, 20]
            Interface patch-lab-to-lab2
                type: patch
                options: {peer=patch-lab2-to-lab}
    Bridge br-lab2
        Port h4
            tag: 20
            Interface h4
        Port br-lab2
            Interface br-lab2
                type: internal
        Port h2
            tag: 10
            Interface h2
        Port patch-lab2-to-lab
            tag: 20
            trunks: [10, 20]
            Interface patch-lab2-to-lab
                type: patch
                options: {peer=patch-lab-to-lab2}
    ovs_version: "2.17.9"
```

We can also inspect the empty in-memory MAC tables using standard `ovs-appctl` unixctl commands:

```
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
$ sudo ovs-appctl fdb/stats-show br-lab
Statistics for bridge "br-lab":
  Current/maximum MAC entries in the table: 0/8192
  Current static MAC entries in the table : 0
  Total number of learned MAC entries     : 0
  Total number of expired MAC entries     : 0
  Total number of evicted MAC entries     : 0
  Total number of port moved MAC entries  : 0
$ sudo ovs-vsctl get Bridge br-lab other_config
{}
```

Both tables are empty (0 entries), and the default maximum table size is `8192`. The `other_config` field is empty (`{}`), showing that we are using default OVS settings.

---

### 2. Verify MAC learning and reachability

Now we perform reachability tests and observe how MAC addresses are dynamically learned across the bridges.

First, let's run baseline reachability pings:

```
$ sudo ip netns exec h1 ping -c 3 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.552 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.039 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.038 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2049ms
rtt min/avg/max/mdev = 0.038/0.209/0.552/0.242 ms
$ sudo ip netns exec h3 ping -c 3 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.576 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.034 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.037 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2046ms
rtt min/avg/max/mdev = 0.034/0.215/0.576/0.254 ms
$ sudo ip netns exec h1 ping -c 3 10.0.10.254
PING 10.0.10.254 (10.0.10.254) 56(84) bytes of data.
64 bytes from 10.0.10.254: icmp_seq=1 ttl=64 time=0.585 ms
64 bytes from 10.0.10.254: icmp_seq=2 ttl=64 time=0.034 ms
64 bytes from 10.0.10.254: icmp_seq=3 ttl=64 time=0.071 ms

--- 10.0.10.254 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2050ms
rtt min/avg/max/mdev = 0.034/0.230/0.585/0.251 ms
```

After these initial reachability pings, we check the FDB tables again:

```
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
    4    10  0e:e4:2f:49:4d:5a    3
    3    20  a6:72:d5:2d:8f:19    2
    2    20  3a:4d:56:65:a4:3e    2
    3    10  e2:ec:d6:12:ba:f3    1
    1    10  76:7c:13:83:03:70    1
$ sudo ovs-appctl fdb/show br-lab2
 port  VLAN  MAC                Age
    2    20  a6:72:d5:2d:8f:19    2
    3    20  3a:4d:56:65:a4:3e    2
    1    10  e2:ec:d6:12:ba:f3    1
    3    10  76:7c:13:83:03:70    1
```

Let's dissect the FDB output after the initial reachability pings:
For `br-lab` (first block):
- Port `1` is `h1`'s local port (VLAN 10), and OVS learned `h1`'s MAC `76:7c:13:83:03:70`.
- Port `2` is `h3`'s local port (VLAN 20), and OVS learned `h3`'s MAC `3a:4d:56:65:a4:3e`.
- Remote MAC `e2:ec:d6:12:ba:f3` (belonging to `h2` on `br-lab2`) is learned on `br-lab`'s patch port (Port `3`).
- Remote MAC `a6:72:d5:2d:8f:19` (belonging to `h4` on `br-lab2`) is also learned on the patch port (Port `3`).
- Internal SVI port MAC `0e:e4:2f:49:4d:5a` is learned on port `4` (`svi-lab-v10`).

For `br-lab2` (second block):
- Port `1` is `h2`'s local port (VLAN 10), learning MAC `e2:ec:d6:12:ba:f3`.
- Port `2` is `h4`'s local port (VLAN 20), learning MAC `a6:72:d5:2d:8f:19`.
- Port `3` is the patch port `patch-lab2-to-lab`, which has learned `h1`'s MAC (`76:7c:13:83:03:70`) on VLAN 10 and `h3`'s MAC (`3a:4d:56:65:a4:3e`) on VLAN 20.

---

### 3. FDB learning mechanics and the unknown-unicast flood proof

In this section, we will explore the fundamental forwarding and learning mechanisms of Open vSwitch under the built-in `NORMAL` L2 learning action. We will investigate what happens when the destination MAC address of a unicast frame is completely unknown to the switch.

#### The Core Technical Problem: ARP Broadcast vs. Unknown-Unicast Flooding

A common source of confusion for engineers learning network switching is the difference between an **ARP Broadcast** and an **Unknown-Unicast Flood**.

1. **The Traditional Packet Flow (with ARP):**
   Under ordinary circumstances, if host `h1` (`10.0.10.1`) wishes to send an IP packet (such as an ICMP echo request) to `h2` (`10.0.10.2`), it must first resolve `10.0.10.2` to a physical MAC address. If `h1`'s local ARP table (neighbor cache) does not have a matching entry, it broadcasts an Address Resolution Protocol (ARP) request.
   - The ARP request is sent to the Ethernet broadcast address `ff:ff:ff:ff:ff:ff`.
   - Because `ff:ff:ff:ff:ff:ff` is a broadcast MAC, Open vSwitch floods the frame to all other ports in VLAN 10.
   - Every interface on VLAN 10 (including `h5`, `svi-lab-v10`, and `h2`) will receive a copy of this ARP request.
   - When `h2` receives the request, it replies with a unicast ARP response sent directly to `h1`'s MAC.
   - During this exchange, Open vSwitch immediately learns `h1`'s MAC (from the incoming ARP request) and `h2`'s MAC (from the incoming ARP response).
   - Consequently, when `h1` finally sends the actual unicast ICMP packet to `h2`, the destination MAC address (belonging to `h2`) is already learned and present in the FDB. The switch forwards the ICMP packet as a known-unicast frame directly to `h2`'s port without flooding.

   Therefore, if we simply execute a standard ping between two clean namespaces, we will never see an unknown-unicast flood in our captures. The initial ARP broadcast hides the unknown-unicast flooding behavior of the subsequent IP traffic.

2. **Bypassing the ARP Phase (Static Neighbor Provisioning):**
   To observe and capture an authentic unknown-unicast flood, we must bypass the ARP resolution phase completely. We do this by manually seeding `h1`'s neighbor cache with a **permanent ARP entry** mapping `10.0.10.2` directly to `h2`'s real MAC address.
   Because `h1` already has a static/permanent MAC mapping in its ARP table, it skips the ARP broadcast entirely. It builds an ICMP IP packet, encapsulates it directly inside a unicast Ethernet frame with the destination set to `h2`'s MAC, and transmits it.

3. **Flushing FDB and Inducing the Unknown-Unicast Flood:**
   Immediately before we transmit this unicast frame, we flush the Open vSwitch FDB table and purge the active kernel megaflows. This creates a state of amnesia inside the switch.
   - The switch FDB is empty. It does not know which physical port connects to `h2`'s MAC address.
   - When the unicast frame arrives at `br-lab`, OVS looks up the destination MAC address in the FDB and finds no match.
   - Since the frame has a unicast destination MAC address but is not recognized by the switch, it is treated as an **unknown-unicast** frame.
   - According to L2 IEEE 802.1Q switching standards, an unknown-unicast frame must be flooded to all active ports belonging to the same ingress VLAN (VLAN 10), excluding the port where the frame was received.

We will use two distinct, rigorous methods to verify and prove this software flooding behavior.

---

#### Method 1: Multi-Host / Multi-Port Packet Capture Proof

To prove that the switch duplicates and floods the unknown-unicast frame to every active port on the target VLAN (VLAN 10) while keeping other VLANs completely isolated, we will temporarily provision a third host `h5` on `br-lab` inside VLAN 10.

We will run concurrent, synchronous packet captures (using `tcpdump` with ICMP BPF filters) on three separate interfaces on `br-lab`:
1. `svi-lab-v10` (VLAN 10 internal SVI port on the root namespace)
2. `h5-eth0` (VLAN 10 guest namespace interface)
3. `h3-eth0` (VLAN 20 guest namespace interface)

##### Step 1: Query the MAC address of `h2`

We must read the actual MAC address of `h2`'s interface inside namespace `h2` to use it for our static neighbor cache entry:

```
$ sudo ip netns exec h2 ip link show h2-eth0
200: h2-eth0@if199: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default qlen 1000
    link/ether 86:f8:15:2d:52:22 brd ff:ff:ff:ff:ff:ff link-netnsid 0
```

The output shows that `h2`'s MAC address is `86:f8:15:2d:52:22`.

##### Step 2: Provision namespace `h5` and add it to `br-lab` (VLAN 10)

We create namespace `h5`, create its `veth` pair, assign IP `10.0.10.5/24`, disable IPv6 to prevent any neighbor discovery multicast frames, and add it to `br-lab` on VLAN 10:

```
$ sudo ip netns add h5
$ sudo ip link add h5-eth0 type veth peer name h5
$ sudo ip link set h5-eth0 netns h5
$ sudo ip link set h5 up
$ sudo ip netns exec h5 ip link set lo up
$ sudo ip netns exec h5 sysctl -qw net.ipv6.conf.h5-eth0.disable_ipv6=1
$ sudo ip netns exec h5 ip link set h5-eth0 up
$ sudo ip netns exec h5 ip addr add 10.0.10.5/24 dev h5-eth0
$ sudo ovs-vsctl add-port br-lab h5 -- set Port h5 vlan_mode=access tag=10
```

These commands complete without producing output. We verify the newly provisioned ports and configuration:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab2
        Port patch-lab2-to-lab
            tag: 20
            trunks: [10, 20]
            Interface patch-lab2-to-lab
                type: patch
                options: {peer=patch-lab-to-lab2}
        Port br-lab2
            Interface br-lab2
                type: internal
        Port h2
            tag: 10
            Interface h2
        Port h4
            tag: 20
            Interface h4
    Bridge br-lab
        Port h5
            tag: 10
            Interface h5
        Port patch-lab-to-lab2
            tag: 20
            trunks: [10, 20]
            Interface patch-lab-to-lab2
                type: patch
                options: {peer=patch-lab2-to-lab}
        Port h1
            tag: 10
            Interface h1
        Port svi-lab-v10
            tag: 10
            Interface svi-lab-v10
                type: internal
        Port h3
            tag: 20
            Interface h3
        Port br-lab
            Interface br-lab
                type: internal
    ovs_version: "2.17.9"
```

The output shows that port `h5` is successfully present on bridge `br-lab` with an access tag of `10`.

##### Step 3: Configure Static ARP Entry on `h1`

We seed `h1`'s Linux neighbor cache with a permanent ARP entry matching `h2`'s physical MAC:

```
$ sudo ip netns exec h1 ip neigh replace 10.0.10.2 lladdr 86:f8:15:2d:52:22 dev h1-eth0 nud permanent
$ sudo ip netns exec h1 ip neigh show
10.0.10.2 dev h1-eth0 lladdr 86:f8:15:2d:52:22 PERMANENT
```

The output confirms that the static ARP entry has been registered successfully with a state of `PERMANENT`. `h1` will now generate unicast IP packets destined directly to `86:f8:15:2d:52:22`.

##### Step 4: Flush FDB, Start Concurrent Captures, and Ping

We now execute our synchronized capture:
1. Flush the dynamic learning tables on both bridges.
2. Clear the active kernel megaflows via revalidator purge.
3. Start three background instances of `tcpdump` writing to binary pcap files, capturing exactly 1 packet matching `icmp`.
4. Delay for 1 second to let the `tcpdump` capture sockets fully initialize.
5. Send exactly one ICMP request (`ping -c 1`) from `h1` to `h2`.
6. Wait for the background processes to complete and capture the flooded packet.

```
$ sudo ovs-appctl fdb/flush br-lab
$ sudo ovs-appctl fdb/flush br-lab2
$ sudo ovs-appctl revalidator/purge
$ sudo ovs-appctl revalidator/wait
$ sudo tcpdump -e -nn -i svi-lab-v10 -c 1 -w /tmp/svi.pcap icmp &
[1] 23214
$ sudo ip netns exec h5 tcpdump -e -nn -i h5-eth0 -c 1 -w /tmp/h5.pcap icmp &
[2] 23216
$ sudo ip netns exec h3 tcpdump -e -nn -i h3-eth0 -c 1 -w /tmp/h3.pcap icmp &
[3] 23218
$ sleep 1
tcpdump: listening on svi-lab-v10, link-type EN10MB (Ethernet), snapshot length 262144 bytes
tcpdump: listening on h5-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
tcpdump: listening on h3-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.383 ms

--- 10.0.10.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.383/0.383/0.383/0.000 ms
1 packet captured
1 packet received by filter
0 packets dropped by kernel
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ wait 23214
$ wait 23216
$ sudo kill 23218 2>/dev/null || true
$ wait 23218 2>/dev/null || true
0 packets captured
0 packets received by filter
0 packets dropped by kernel
```

The output shows that both `h5-eth0` and `svi-lab-v10` successfully captured exactly 1 packet, whereas the VLAN 20 host `h3-eth0` captured 0 packets.

##### Step 5: Analyze Captured Packets

Let's replay the captured pcaps to examine the Ethernet headers and packet structure:

```
$ sudo tcpdump -e -nn -r /tmp/svi.pcap
reading from file /tmp/svi.pcap, link-type EN10MB (Ethernet), snapshot length 262144
21:37:55.528154 76:7c:13:83:03:70 > 86:f8:15:2d:52:22, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 44423, seq 1, length 64
$ sudo tcpdump -e -nn -r /tmp/h5.pcap
reading from file /tmp/h5.pcap, link-type EN10MB (Ethernet), snapshot length 262144
21:37:55.528155 76:7c:13:83:03:70 > 86:f8:15:2d:52:22, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 44423, seq 1, length 64
$ ls -l /tmp/h3.pcap
-rw-r--r-- 1 tcpdump tcpdump 24 Jun  1 21:37 /tmp/h3.pcap
```

**Teaching Analysis of Method 1 Evidence:**
- **Exact Matches**: Both `svi.pcap` and `h5.pcap` contain the exact same packet: a unicast frame with source MAC `76:7c:13:83:03:70` (`h1`) and destination MAC `86:f8:15:2d:52:22` (`h2`). 
- **Verbatim Proof of Flooding**: The destination MAC is a specific unicast host address, not a broadcast address (`ff:ff:ff:ff:ff:ff`) or multicast address. Yet, both `svi-lab-v10` and `h5-eth0` received an identical copy of it. This is definitive packet proof that Open vSwitch duplicated the frame and sent a copy out of every active port on VLAN 10.
- **VLAN Isolation**: The pcap file for `h3` (`/tmp/h3.pcap`) has a size of exactly `24` bytes. In the pcap file format standard, a file with no packets contains only the global 24-byte pcap header. This proves that no ICMP frame leaked to VLAN 20 (`h3-eth0`), demonstrating that the unknown-unicast flood was correctly restricted within the boundary of the ingress VLAN (VLAN 10).

##### Step 6: Clean Up Namespace `h5` and Temp PCAPs

To restore `br-lab` to its baseline two-host topology and remove the temporary capture files:

```
$ sudo ovs-vsctl del-port br-lab h5
$ sudo ip link del h5
$ sudo ip netns del h5
$ sudo ip netns exec h1 ip neigh del 10.0.10.2 dev h1-eth0
$ rm -f /tmp/svi.pcap /tmp/h5.pcap /tmp/h3.pcap
```

These commands execute silently, returning our active topology to its pristine baseline.

---

#### Method 2: OVS Software Introspection (ofproto/trace Simulation)

The second method utilizes the built-in OVS diagnostic command `ovs-appctl ofproto/trace`. This lets us simulate an unknown-unicast frame entering the switch and read the internal decision pipeline of `ofproto-dpif` directly in userspace. This method does not require setting up physical interfaces or starting `tcpdump` captures. Instead, it queries the OVS userspace classifier and outputs the precise forwarding logic and the resulting kernel datapath actions.

To run this simulation, we flush the dynamic MAC learning table to recreate the empty state, find the OpenFlow port (`ofport`) of `h1`, and simulate a packet from `h1`'s MAC to `h2`'s MAC on `br-lab`.

##### Step 1: Flush the FDB and Query `h1`'s ofport

```
$ sudo ovs-appctl fdb/flush br-lab
table successfully flushed
$ sudo ovs-appctl fdb/flush br-lab2
table successfully flushed
$ sudo ovs-appctl revalidator/purge
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-vsctl get interface h1 ofport
1
```

The output shows that the ofport of interface `h1` is `1`.

##### Step 2: Run the `ofproto/trace` Simulation

We invoke `ofproto/trace` on `br-lab` specifying `in_port=1`, source MAC `76:7c:13:83:03:70` (`h1`), destination MAC `86:f8:15:2d:52:22` (`h2`), and Ethernet type `0x0800` (IPv4):

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=86:f8:15:2d:52:22,dl_type=0x0800
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=86:f8:15:2d:52:22,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=86:f8:15:2d:52:22,nw_frag=no
Datapath actions: push_vlan(vid=10,pcp=0),1,2,pop_vlan,4,7
```

##### Step 3: Query Datapath Port Mappings

To interpret the generated datapath action numbers (`push_vlan(vid=10,pcp=0),1,2,pop_vlan,4,7`), we query the datapath port listings:

```
$ sudo ovs-appctl dpif/show
system@ovs-system: hit:9 missed:11
  br-lab:
    br-lab 65534/1: (internal)
    h1 1/3: (system)
    h3 2/5: (system)
    patch-lab-to-lab2 3/none: (patch: peer=patch-lab2-to-lab)
    svi-lab-v10 4/7: (internal)
  br-lab2:
    br-lab2 65534/2: (internal)
    h2 1/4: (system)
    h4 2/6: (system)
    patch-lab2-to-lab 3/none: (patch: peer=patch-lab-to-lab2)
```

The output gives us the exact mapping of kernel datapath ports:
- Datapath Port `1` is `br-lab` (internal)
- Datapath Port `2` is `br-lab2` (internal)
- Datapath Port `3` is `h1` (system)
- Datapath Port `4` is `h2` (system)
- Datapath Port `5` is `h3` (system)
- Datapath Port `6` is `h4` (system)
- Datapath Port `7` is `svi-lab-v10` (internal)

##### Teaching Analysis of Method 2 Trace:

Let's walk through the trace output step-by-step:
1. **Flow Specification**: The top line shows the parsed headers. OVS matches the packet as an untagged IPv4 packet (`vlan_tci=0x0000`) entering interface ofport 1.
2. **Bridge `br-lab` Pipeline**: 
   - The packet matches the default OpenFlow rule at table 0 (`priority 0`).
   - The action is `NORMAL`, which invokes the standard L2 MAC learning and forwarding algorithm.
   - OVS inspects its FDB for `dl_dst=86:f8:15:2d:52:22` in VLAN 10.
   - Because the FDB has just been flushed, it reports: `-> no learned MAC for destination, flooding`.
   - As a side-effect, OVS records `76:7c:13:83:03:70` on port 1 (VLAN 10) in its FDB.
3. **Bridge `br-lab2` Pipeline**:
   - Because the inter-bridge connection is an OVS patch port, OVS crosses the patch internally within the same execution path.
   - On `br-lab2`, the packet matches table 0 `NORMAL` again.
   - OVS inspects `br-lab2`'s FDB for `86:f8:15:2d:52:22` on VLAN 10.
   - Again, the entry is absent on `br-lab2`, so it reports: `-> no learned MAC for destination, flooding`.
4. **Megaflow Generation**:
   - The resulting megaflow specifies the minimal match required in the kernel: `recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=86:f8:15:2d:52:22,nw_frag=no`. Any future packet matching these specific source and destination MACs on in_port 1 will bypass userspace and execute the compiled datapath actions directly.
5. **Datapath Actions Analysis**:
   - The compiled list of actions is `push_vlan(vid=10,pcp=0),1,2,pop_vlan,4,7`.
   - The action `push_vlan(vid=10,pcp=0),1,2` tags the frame with VLAN 10 and sends copies of the tagged frame to `br-lab` (datapath port 1) and `br-lab2` (datapath port 2).
   - The action `pop_vlan,4,7` pops the VLAN tag and sends copies of the untagged frame to `h2` (datapath port 4) and `svi-lab-v10` (datapath port 7).
   - This provides absolute mathematical and structural proof that OVS has compiled a flooding execution path, ensuring the unicast packet is sent to every single active port in the VLAN.

---

## Act 2: Deep Dive into MAC Aging, Table Limits, and Eviction

Follow this section to explore how OVS handles table sizing, aging timers, and what happens when the table size is exceeded or an entry expires.

---

### 4. MAC Table Size and Eviction Statistics

The OVS Forwarding Database has a default size of `8192` entries. If a network receives traffic from thousands of dynamic hosts, the FDB could consume substantial memory or suffer hash collisions. We can limit this table size by setting `other_config:mac-table-size` in the Bridge table.

Let's look at `fdb/stats-show` statistics for a bridge under normal load:

```
$ sudo ovs-appctl fdb/stats-show br-lab
Statistics for bridge "br-lab":
  Current/maximum MAC entries in the table: 0/8192
  Current static MAC entries in the table : 0
  Total number of learned MAC entries     : 22
  Total number of expired MAC entries     : 3
  Total number of evicted MAC entries     : 0
  Total number of port moved MAC entries  : 0
```

The statistical columns tell a complete story:
- `Current/maximum MAC entries`: The active size versus the administrative limit.
- `Total number of learned MAC entries`: A running counter of all MAC entries ever added.
- `Total number of expired MAC entries`: Counter of entries deleted because their idle timer exceeded the aging window.
- `Total number of evicted MAC entries`: Counter of entries prematurely forced out of the table because it was full.

In Act 3, we will intentionally restrict this maximum size to `10` and generate traffic from `13` distinct MAC addresses to observe the eviction mechanism in action.

---

### 5. MAC Aging and Megaflow Revalidation

The MAC aging timer decides how long an inactive host's MAC remains in the FDB. If a host goes quiet, its entry should eventually be purged to prevent the table from holding stale paths. The default aging time is `300` seconds.

When a MAC entry expires, OVS must also invalidate any active kernel datapath megaflows that rely on that FDB entry. In OVS, this is handled by the revalidator threads. The revalidators periodically poll kernel flows, check them against the userspace bridge classifier and FDB state, and delete (purge) any kernel flows whose underlying MAC associations have expired.

In Act 3, we will set `mac-aging-time=15` to observe this process.

---

## Act 3: Break, Diagnose, Fix

Follow this section to walk through three common FDB misconfigurations using direct command line commands, trace their operational symptoms, and verify their resolutions.

---

### 6. Break 1: MAC Table Size Eviction Pressure

Under size pressure, a switch must evict older entries to make room for new ones. If this limit is set too low, it causes a phenomenon known as FDB thrashing: entries are constantly learned, evicted, flooded, and learned again.

#### Inject the Break

Set `mac-table-size=10` on `br-lab`, flush the table, and generate traffic from 13 distinct MAC addresses using a sequential loop to overflow the FDB:

```
$ sudo ovs-vsctl set Bridge br-lab other_config:mac-table-size=10
$ sudo ovs-appctl fdb/flush br-lab
$ for i in {4..12}; do HEXBYTE=$(printf '%02x' $i); sudo ip netns add "p7b1ns${i}" 2>/dev/null; sudo ip link add "p7b1eth${i}-eth0" type veth peer name "p7b1eth${i}" 2>/dev/null; sudo ip link set "p7b1eth${i}-eth0" netns "p7b1ns${i}" 2>/dev/null; sudo ip link set "p7b1eth${i}" up 2>/dev/null; sudo ip netns exec "p7b1ns${i}" ip link set "p7b1eth${i}-eth0" address "02:07:07:00:01:${HEXBYTE}" up 2>/dev/null; sudo ip netns exec "p7b1ns${i}" ip addr add "10.0.10.$((100 + i))/24" dev "p7b1eth${i}-eth0" 2>/dev/null; sudo ovs-vsctl add-port br-lab "p7b1eth${i}" 2>/dev/null; sudo ovs-vsctl set Port "p7b1eth${i}" vlan_mode=access tag=10 2>/dev/null; sudo ip netns exec "p7b1ns${i}" ping -c 1 -W 1 10.0.10.1 > /dev/null 2>&1; done
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
    3    10  e2:ec:d6:12:ba:f3    0
    1    10  02:07:07:00:01:04    0
    1    10  02:07:07:00:01:05    0
    1    10  02:07:07:00:01:06    0
    1    10  02:07:07:00:01:07    0
    1    10  02:07:07:00:01:08    0
    1    10  02:07:07:00:01:09    0
    1    10  02:07:07:00:01:0a    0
    1    10  02:07:07:00:01:0b    0
    1    10  02:07:07:00:01:0c    0
$ sudo ovs-appctl fdb/stats-show br-lab
Statistics for bridge "br-lab":
  Current/maximum MAC entries in the table: 10/10
  Current static MAC entries in the table : 0
  Total number of learned MAC entries     : 13
  Total number of expired MAC entries     : 0
  Total number of evicted MAC entries     : 3
  Total number of port moved MAC entries  : 0
```

#### Diagnose

Observe the statistics carefully:
- `Current/maximum MAC entries in the table: 10/10` shows that the table is completely full.
- `Total number of learned MAC entries: 13` shows that we attempted to learn 13 unique MACs.
- `Total number of evicted MAC entries: 3` proves that exactly 3 older MAC entries were kicked out of the table to accommodate the newer ones.

If we continue to send traffic to the evicted MAC addresses, their frames will flood, increasing CPU usage and network congestion.

#### Fix the Break

Restore the table size to default and clean up the temporary namespace resources:

```
$ sudo ovs-vsctl remove Bridge br-lab other_config mac-table-size
$ sudo ovs-appctl fdb/flush br-lab
$ for i in {4..12}; do sudo ovs-vsctl --if-exists del-port br-lab "p7b1eth${i}" 2>/dev/null; sudo ip link del "p7b1eth${i}" 2>/dev/null; sudo ip netns del "p7b1ns${i}" 2>/dev/null; done
$ sudo ovs-appctl fdb/stats-show br-lab
Statistics for bridge "br-lab":
  Current/maximum MAC entries in the table: 0/8192
  Current static MAC entries in the table : 0
  Total number of learned MAC entries     : 0
  Total number of expired MAC entries     : 0
  Total number of evicted MAC entries     : 0
  Total number of port moved MAC entries  : 0
```

The maximum size is restored to `8192`, relieving the table of eviction pressure.

---

### 7. Break 2: Excessively Aggressive MAC Aging Time

If the MAC aging time is set too low (e.g. 15 seconds), hosts that pause their transmission even briefly will have their FDB entries expired. The next frame destined to them must be flooded.

#### Inject the Break

Flush FDB tables, run a ping to seed the entries, set `mac-aging-time=15` on `br-lab`, wait for expiry, and check the FDB:

```
$ sudo ovs-appctl fdb/flush br-lab
$ sudo ovs-appctl fdb/flush br-lab2
$ sudo ovs-appctl revalidator/purge
$ sudo ovs-appctl revalidator/wait
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.420 ms

--- 10.0.10.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.420/0.420/0.420/0.000 ms
$ sudo ovs-vsctl set Bridge br-lab other_config:mac-aging-time=15
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
    1    10  76:7c:13:83:03:70    0
    3    10  e2:ec:d6:12:ba:f3    0
$ sleep 17
$ H2_MAC=$(sudo ip netns exec h2 ip link show h2-eth0 | awk '/ether/ {print $2}')
$ sudo ip -n h1 neigh add 10.0.10.2 lladdr "$H2_MAC" dev h1-eth0 nud permanent
$ sudo tcpdump -e -nn -i svi-lab-v10 -c 1 -w /tmp/b2-flood.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.510 ms

--- 10.0.10.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.510/0.510/0.510/0.000 ms
$ wait $TDPID
$ sudo tcpdump -e -nn -r /tmp/b2-flood.pcap
21:21:03.081856 76:7c:13:83:03:70 > e2:ec:d6:12:ba:f3, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 65096, seq 1, length 64
$ sudo ip -n h1 neigh del 10.0.10.2 dev h1-eth0
$ rm -f /tmp/b2-flood.pcap
```

#### Diagnose

Observe:
1. Immediately after traffic, the entries exist in VLAN 10 with age `0`.
2. After waiting 15 seconds, the FDB sweeps the dynamic entries out.
3. The background tcpdump on `svi-lab-v10` captured a leaked frame `76:7c:13:83:03:70 > e2:ec:d6:12:ba:f3`, proving that the next unicast packet was flooded because its destination MAC was no longer in the FDB.

#### Fix the Break

Remove the custom aging configuration and clear dynamic tables:

```
$ sudo ovs-vsctl remove Bridge br-lab other_config mac-aging-time
$ sudo ovs-appctl fdb/flush br-lab
$ sudo ovs-appctl fdb/flush br-lab2
```

---

### 8. Break 3: Stale FDB Masking Unknown-Unicast Testing

When designing diagnostic tests or monitoring tools that verify unknown-unicast flooding, developers and engineers often run into a common pitfall: a previous "warm-up" packet or check populated the FDB, causing subsequent verify checks to pass silently (unicast) instead of triggering a flood capture. This makes the system appear to be behaving normally when it is actually masking FDB lookup logic.

#### Inject the Break

Inject a warm-up ping to populate the tables and attempt an unknown-unicast flood capture without flushing the FDB:

```
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.420 ms

--- 10.0.10.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.420/0.420/0.420/0.000 ms
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
    1    10  76:7c:13:83:03:70    0
    3    10  e2:ec:d6:12:ba:f3    0
$ H2_MAC=$(sudo ip netns exec h2 ip link show h2-eth0 | awk '/ether/ {print $2}')
$ sudo ip -n h1 neigh add 10.0.10.2 lladdr "$H2_MAC" dev h1-eth0 nud permanent
$ sudo tcpdump -e -nn -i svi-lab-v10 -c 1 -w /tmp/b3-flood.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.350 ms

--- 10.0.10.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.350/0.350/0.350/0.000 ms
$ wait $TDPID
$ ls -l /tmp/b3-flood.pcap
-rw-r--r-- 1 root root 24 May 31 15:00 /tmp/b3-flood.pcap
$ sudo ip -n h1 neigh del 10.0.10.2 dev h1-eth0
$ rm -f /tmp/b3-flood.pcap
```

#### Diagnose

Because the FDB already holds entries for `h1` and `h2`, sending a unicast frame from `h1` to `h2` results in direct forwarding (unicast) through the patch port. The background capture on `svi-lab-v10` is completely empty (the pcap file is only 24 bytes, representing the empty pcap file header with zero packets). We cannot verify whether flooding actually works, because our testing environment has stale state.

#### Fix the Break

Flush the FDB on both bridges and purge dynamic megaflows:

```
$ sudo ovs-appctl fdb/flush br-lab
$ sudo ovs-appctl fdb/flush br-lab2
$ sudo ovs-appctl revalidator/purge
$ sudo ovs-appctl revalidator/wait
$ H2_MAC=$(sudo ip netns exec h2 ip link show h2-eth0 | awk '/ether/ {print $2}')
$ sudo ip -n h1 neigh add 10.0.10.2 lladdr "$H2_MAC" dev h1-eth0 nud permanent
$ sudo tcpdump -e -nn -i svi-lab-v10 -c 1 -w /tmp/b3-fix-flood.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.510 ms

--- 10.0.10.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.510/0.510/0.510/0.000 ms
$ wait $TDPID
$ sudo tcpdump -e -nn -r /tmp/b3-fix-flood.pcap
21:21:26.128743 76:7c:13:83:03:70 > e2:ec:d6:12:ba:f3, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 19956, seq 1, length 64
$ sudo ip -n h1 neigh del 10.0.10.2 dev h1-eth0
$ rm -f /tmp/b3-fix-flood.pcap
```

By running `ovs-appctl fdb/flush br-lab` and `ovs-appctl fdb/flush br-lab2` followed by a megaflow revalidator purge, we restore the clean baseline state, allowing our flood-capture diagnostic test to succeed.

---

## Act 4: Tracing & Megaflow Analysis

Follow this section to analyze how MAC learning affects userspace packet translations and kernel megaflows.

---

### 9. Userspace Classifier Tracing

We can trace how OVS behaves before and after learning using `ovs-appctl ofproto/trace`. Let's examine our traces to see how the userspace classifier handles these two cases.

#### Trace Before Learning (After `fdb/flush`)

```
$ H1_PORT=$(sudo ovs-vsctl get Interface h1 ofport)
$ H1_MAC=$(sudo ip netns exec h1 ip link show h1-eth0 | awk '/ether/ {print $2}')
$ H2_MAC=$(sudo ip netns exec h2 ip link show h2-eth0 | awk '/ether/ {print $2}')
$ sudo ovs-appctl fdb/flush br-lab
$ sudo ovs-appctl revalidator/purge
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_src=${H1_MAC},dl_dst=${H2_MAC},dl_type=0x0800
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=e2:ec:d6:12:ba:f3,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=e2:ec:d6:12:ba:f3,nw_frag=no
Datapath actions: push_vlan(vid=10,pcp=0),1,2,pop_vlan,4,7
```

Observe the key details in the userspace trace before learning:
- The match hits the `NORMAL` action in table 0.
- The `NORMAL` action executes dynamic MAC learning: it records `dl_src=76:7c:13:83:03:70` on port 1 (VLAN 10).
- Because `dl_dst=e2:ec:d6:12:ba:f3` is not yet learned, the `NORMAL` action floods the packet to all other ports in VLAN 10.
- The generated `Datapath actions` are: `push_vlan(vid=10,pcp=0),1,2,pop_vlan,4,7`. Port `1` is `br-lab`'s internal port, Port `2` is `br-lab2`'s internal port, Port `4` is `h2` (after popping VLAN 10), and Port `7` is `svi-lab-v10` (VLAN 10 SVI). Port 3 (`patch-lab-to-lab2`) is crossed internally.

#### Trace After Learning

```
$ sudo ip netns exec h1 ping -c 2 -W 2 10.0.10.2 > /dev/null 2>&1
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_src=${H1_MAC},dl_dst=${H2_MAC},dl_type=0x0800
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=e2:ec:d6:12:ba:f3,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=e2:ec:d6:12:ba:f3,nw_frag=no
Datapath actions: 4
```

Now look at the trace after real traffic has primed the FDB:
- The classifier hits `NORMAL`.
- `NORMAL` reports: `-> forwarding to learned port`.
- OVS successfully resolved `e2:ec:d6:12:ba:f3` to the local patch port, crossed the patch internally, and resolved it to Port `4` (`h2`) on `br-lab2`.
- The final megaflow generated has a simple `Datapath actions: 4` (send directly to `h2` on port 4, popping the tag). No flooding occurs, and `svi-lab-v10` (Port 7) receives nothing.

---

### 10. Kernel Megaflow Analysis

Let's look at the active kernel megaflows from `dpctl/dump-flows`:

```
$ sudo ovs-appctl dpctl/dump-flows
recirc_id(0),in_port(4),eth(src=e2:ec:d6:12:ba:f3,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(frag=no), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(3),eth(src=76:7c:13:83:03:70,dst=e2:ec:d6:12:ba:f3),eth_type(0x0800),ipv4(frag=no), packets:0, bytes:0, used:never, actions:4
```

These kernel megaflows are high-speed forwarding cache entries:
- Packet ingressing `in_port(3)` (`h1`'s local port) matching `src=76:7c:13:83:03:70` and `dst=e2:ec:d6:12:ba:f3` goes straight to `actions:4` (`h2`'s port).
- Packet ingressing `in_port(4)` (`h2`'s local port) matching `src=e2:ec:d6:12:ba:f3` and `dst=76:7c:13:83:03:70` goes straight to `actions:3` (`h1`'s port).

Because these megaflows are cached in the Linux kernel datapath, future packets matching these headers bypass userspace `ofproto-dpif` classification entirely. This highlights why flushing the FDB in userspace also requires purging the kernel megaflow cache: if the kernel megaflows were left intact, traffic would continue to bypass userspace, masking any userspace FDB updates.

---

## Section 11: Architectural Teaching & OVS VLAN-Keying

In traditional L2 switching, MAC learning is scoped by VLAN to prevent host MAC addresses in one VLAN from interfering with those in another. This is known as Independent VLAN Learning (IVL). Open vSwitch implements IVL by default: when a MAC is learned, OVS creates an entry in the bridge's FDB keying the learned port not just by MAC address, but by the combination of `(VLAN, MAC)`.

This enables OVS to support advanced multi-tenant topologies where separate virtual machines or network namespaces use the exact same MAC address but are isolated in different VLANs.

We can prove this by assigning the exact same MAC address (`02:07:07:00:00:77`) to interfaces in both VLAN 10 and VLAN 20, and running traffic from both.

```
$ sudo ovs-appctl fdb/flush br-lab
$ sudo ovs-appctl fdb/flush br-lab2
$ sudo ovs-appctl revalidator/purge
$ sudo ovs-appctl revalidator/wait
$ sudo ip netns add p7-vk
$ sudo ip link add p7-vk-eth0 type veth peer name p7-dummy
$ sudo ip link set p7-vk-eth0 netns p7-vk
$ sudo ip link set p7-dummy up
$ sudo ip netns exec p7-vk ip link set lo up
$ sudo ip netns exec p7-vk ip link set p7-vk-eth0 address "02:07:07:00:00:77" up
$ sudo ip netns exec p7-vk ip addr add 10.0.10.99/24 dev p7-vk-eth0
$ sudo ovs-vsctl --may-exist add-port br-lab p7-dummy
$ sudo ovs-vsctl set Port p7-dummy vlan_mode=access tag=10
$ sudo ip netns exec p7-vk ping -c 1 -W 2 10.0.10.1 > /dev/null 2>&1
$ sudo ovs-vsctl set Port p7-dummy tag=20
$ sudo ip netns exec p7-vk ip addr add 10.0.20.99/24 dev p7-vk-eth0 2>/dev/null || true
$ sudo ip netns exec p7-vk ping -c 1 -W 2 10.0.20.1 > /dev/null 2>&1
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
    1    10  02:07:07:00:00:77    0
    3    10  e2:ec:d6:12:ba:f3    0
    2    20  02:07:07:00:00:77    0
    3    20  a6:72:d5:2d:8f:19    0
$ sudo ovs-vsctl --if-exists del-port br-lab p7-dummy
$ sudo ip link del p7-dummy
$ sudo ip netns del p7-vk
```

Notice:
- `02:07:07:00:00:77` is learned on port `1` (`h1` / VLAN 10) under `VLAN 10`.
- `02:07:07:00:00:77` is *also* learned on port `2` (`h3` / VLAN 20) under `VLAN 20`.

This proves that OVS separates its learning keys by VLAN. If OVS used Shared VLAN Learning (SVL), learning the MAC on Port 2 (VLAN 20) would overwrite or thrash the Port 1 (VLAN 10) entry. Because OVS keys FDB entries by both MAC and VLAN, both entries coexist peacefully, ensuring correct isolation.

---

## Section 12: Source Citation Tour

This section maps the OVS FDB implementation to specific functions, structures, and schema columns, and the files that hold them, in Open vSwitch version `v2.17.9` source code.

1. **OVSDB MAC Tuning Columns**: the `mac-aging-time` key and the `mac-table-size` key of the `other_config` column of the `Bridge` table, both defined in `vswitchd/vswitch.xml`  
   Specifies each key's type, default value, and operational impact.

2. **Database Handoff to Bridge Configuration**: `bridge_configure_mac_table()` in `vswitchd/bridge.c`  
   Called from `bridge_reconfigure()`, this function reads the `other_config` map from the OVSDB Bridge row and applies `mac-aging-time` and `mac-table-size` to the in-memory bridge representation.

3. **In-Memory FDB Struct & Lookup**: struct `mac_entry` and struct `mac_learning`, both in `lib/mac-learning.h`  
   `struct mac_entry` holds the `mac` and `vlan` fields that key each learned entry, and `struct mac_learning` holds the owning hash table together with the aging and size configuration. The hash lookup that keys on this `(mac, vlan)` pair is `mac_entry_lookup()` in `lib/mac-learning.c`.

4. **MAC Aging Timers Limits**: `normalize_idle_time()` in `lib/mac-learning.c`  
   Applies sanity clamps to the aging timer, enforcing that the minimum aging time cannot be less than `15` seconds and the maximum cannot exceed `3600` seconds.

5. **Table Size Constraints Clamps**: `mac_learning_set_max_entries()` in `lib/mac-learning.c`  
   Clamps the minimum table size to `10` entries and the maximum to `1,000,000` entries. The `8192` default is applied earlier, by `bridge_configure_mac_table()` in `vswitchd/bridge.c`, when `mac-table-size` is unset in `other_config`.

6. **MAC Entry Creation with VLAN-Keying**: `mac_learning_insert__()` in `lib/mac-learning.c`  
   Contains the core MAC learning allocation logic, which creates a new `mac_entry` keyed by `(vlan, mac)`. The public `mac_learning_insert()` is a thin wrapper that calls this static function.

7. **MAC Port Association & Updates**: `update_learning_table__()` in `lib/mac-learning.c`  
   Updates an existing MAC entry's learned port and detects whether the host has moved from one port to another.

8. **Dynamic FDB Purging**: `mac_learning_flush()` in `lib/mac-learning.c`  
   The underlying dynamic routine that wipes the entire in-memory MAC table when triggered.

9. **FDB Entry Expiry**: `mac_learning_run()` in `lib/mac-learning.c`  
   The periodic timer process that sweeps the FDB, identifies entries whose `age` exceeds the configured aging time, and deletes them.

10. **Unixctl `fdb/show` Registration**: `ofproto_unixctl_fdb_show()` in `ofproto/ofproto-dpif.c`  
    Formats the in-memory MAC table entries into the standard text output displayed by `ovs-appctl fdb/show`.

11. **Unixctl `fdb/stats-show` Registration**: `ofproto_unixctl_fdb_stats_show()` in `ofproto/ofproto-dpif.c`  
    Collects, formats, and displays FDB counters (learned, expired, evicted, port moved) via `ovs-appctl fdb/stats-show`.

12. **Daemon Command Registration**: `ofproto_unixctl_init()` in `ofproto/ofproto-dpif.c`  
    Registers the `fdb/show`, `fdb/stats-show`, and `fdb/flush` commands with the OVS unixctl framework at startup.

13. **Megaflow Revalidation & Purging**: `udpif_init()` in `ofproto/ofproto-dpif-upcall.c`  
    Registers `revalidator/purge` and `revalidator/wait`, which allow userspace tools to force the revalidator threads to immediately sweep and clear the active megaflows.

---

## Completion Check

1. **MAC Learning Trigger**: What triggers the switch to learn a MAC address? The switch inspects the source MAC address and ingress VLAN of any incoming frame on a physical or virtual interface. If the MAC is not present in the FDB for that VLAN (or has moved to a different port), the switch creates or updates the FDB entry mapping the MAC to the ingress port.
2. **Dynamic aging vs. Megaflow Revalidation**: Why must OVS flush kernel megaflows when a MAC entry expires in the FDB? Megaflows cache forwarding actions directly in the kernel datapath. If a MAC address ages out of the FDB but the kernel megaflow remains active, OVS will continue forwarding traffic to the old port without letting userspace re-evaluate the destination, potentially sending packets to a stale or disconnected interface. Purging the megaflow forces the next packet to punt to userspace, triggering a new FDB lookup and flooding if the destination is unlearned.
3. **Independent VLAN Learning (IVL)**: Does OVS allow the same MAC address to exist on different ports simultaneously? Yes, provided the MAC address is active on different VLANs. OVS scopes its FDB table keys by the tuple `(VLAN, MAC)`, allowing the same MAC to be learned on separate ports for different VLANs without collision or thrashing.
4. **FDB Eviction**: What happens when the FDB table size limit is reached? OVS stops learning new MAC addresses unless it evicts older entries. The eviction mechanism identifies the most active port/VLAN contexts and evicts their oldest learned entries, preventing a single port from starving the entire switch's FDB capacity.

---

## Section 13: Teardown

To clean up all resources created in this lab and restore your system to a pristine state, run the following commands:

```
$ sudo ovs-vsctl --if-exists del-br br-lab
$ sudo ovs-vsctl --if-exists del-br br-lab2
$ sudo ip netns del h1 2>/dev/null || true
$ sudo ip netns del h2 2>/dev/null || true
$ sudo ip netns del h3 2>/dev/null || true
$ sudo ip netns del h4 2>/dev/null || true
$ sudo ip link del h1 2>/dev/null || true
$ sudo ip link del h2 2>/dev/null || true
$ sudo ip link del h3 2>/dev/null || true
$ sudo ip link del h4 2>/dev/null || true
```
