# Lab 10: Multicast Snooping and IGMP Operations

## Goal

Master the configuration and mechanics of L2 Multicast Snooping and Internet Group Management Protocol (IGMP) operations inside Open vSwitch. Understand how OVS builds and maintains its in-memory Multicast Database (MDB) to optimize multicast forwarding, prune registered multicast streams to target subscriber ports, and flood unregistered or broadcast multicast groups by default. Master the configuration variables, including enabling snooping, tuning membership aging times, and configuring strict drop policies for unregistered multicast. Diagnose group memberships and trace forwarding paths using tracer tools and packet captures.

## Coming from Cisco

If you have configured IGMP snooping on a Cisco Catalyst switch (`ip igmp snooping`) or checked active multicast groups (`show ip igmp snooping groups`), you already have the physical switch analogues for Open vSwitch Multicast Snooping. In traditional switches, L2 multicast frames are treated like broadcast frames (flooded to all ports in a VLAN) by default. Enabling IGMP snooping allows the switch to monitor IGMP Membership Reports (joins) and Leaves sent by hosts, mapping specific multicast MAC addresses and IP groups to individual physical ports. 

Open vSwitch implements this entire L2 multicast optimization pipeline in software. It provides the same basic snooping behavior: enabling `mcast_snooping_enable` allows the switch to build an in-memory Multicast Database (MDB), prune registered multicast streams so they are sent only to joined host ports, and flood unregistered or broadcast multicast groups by default.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

```
! Cisco IOS                                      # Open vSwitch
ip igmp snooping                                 ovs-vsctl set Bridge br-lab mcast_snooping_enable=true
ip igmp snooping aging-time 15                   ovs-vsctl set Bridge br-lab other_config:mcast-snooping-aging-time=15
show ip igmp snooping groups                     ovs-appctl mdb/show br-lab
clear ip igmp snooping groups                    ovs-appctl mdb/flush br-lab
```

The differences lie in the command representation: Cisco IOS configures snooping globally or per-VLAN and displays the group database with a standard global show command. Open vSwitch separates configuration (which goes into the OVSDB `Bridge` row under `mcast_snooping_enable` and `other_config`) from operational queries (which go to the running `ovs-vswitchd` daemon via `ovs-appctl` unixctl commands). The split is real: OVS database columns store desired configuration, while the in-memory multicast database inside `ovs-vswitchd` is queried directly using `ovs-appctl mdb/show`. The full source code tour lands in section 12.

### Mental-model bridge

| OVS construct | Cisco IOS analogue | What it represents |
|---|---|---|
| `ovs-vsctl set Bridge br-lab mcast_snooping_enable=true` | `ip igmp snooping` | Enables IGMP snooping on the bridge, allowing OVS to parse IGMP packets and prune multicast. |
| `ovs-appctl mdb/show br-lab` | `show ip igmp snooping groups` | Displays the learned multicast groups, their VLANs, associated ports, and age. |
| `ovs-vsctl set Bridge br-lab other_config:mcast-snooping-aging-time=15` | `ip igmp snooping aging-time 15` | Sets the time in seconds before an idle multicast group membership expires. |
| `ovs-vsctl set Bridge br-lab other_config:mcast-snooping-disable-flood-unregistered=true` | (No direct analogue; closest is "block unregistered multicast") | Drops unregistered multicast streams (no active joins) instead of flooding them. |
| `ovs-appctl mdb/flush br-lab` | `clear ip igmp snooping groups` | Purges all dynamically learned multicast entries from the database immediately. |

### What does NOT map

There are two major differences to highlight. First, in Open vSwitch, the MDB is scoped by VLAN, which OVS treats as internal packet metadata. Second, in a production network, IGMP snooping switches rely on an IGMP Querier (often a router running PIM or an active switch querier) to periodically query hosts. If no querier is active, hosts may not send reports, and the snooping table will age out. In this lab, we will bypass querier requirements by running a background Python socket process that continuously issues IGMP joins (using the `IP_ADD_MEMBERSHIP` socket option) directly into the datapath to ensure stable observations.

---

```topology
                 Phase 10 Fabric: Two-Bridge Fabric with IGMP Multicast Snooping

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
  |                                |  ============  |                                |
  | Port svi-lab-v10               |   patch pair   | Port br-lab2 (implicit local)  |
  |   Interface svi-lab-v10        |   (software    |                                |
  |   type: internal               |    only)       |                                |
  |   tag: 10                      |                |                                |
  |   IP: 10.0.10.254/24           |                |                                |
  +-----------------+--------------+                +-----------------+--------------+
            |       |       |                                |       |       |
       veth |  veth |  veth                                 veth |  veth |  veth
            |       |       |                                |       |       |
  +---------+-+ +---+----+ +-+--------+      +---------+-+ +---+----+ +-+--------+
  | netns h1  | | netns h3| | netns h5  |      | netns h2  | | netns h4| | netns h6  |
  | h1-eth0   | | h3-eth0 | | (cleanup) |      | h2-eth0   | | h4-eth0 | | (cleanup) |
  | 10.0.10.1 | |10.0.20.1| |           |      | 10.0.10.2 | |10.0.20.2| |           |
  +-----------+ +---------+ +-----------+      +-----------+ +---------+ +-----------+

  - Bridge br-lab: has mcast_snooping_enable=true set.
  - h1 joins group 239.1.1.1 dynamically using a python multicast daemon.
  - svi-lab-v10 (VLAN 10) serves as our non-member snooping-pruning observation point.
```

### How a frame travels

When traffic traverses this fabric, the path and pruning decisions depend on the dynamic group joins:

1. **IGMP Dynamic Join (Control Plane Registration):**
   - Host `h1` transmits an IGMPv2 Membership Report for multicast group `239.1.1.1`.
   - The frame enters `br-lab` on access port `h1` (VLAN 10).
   - OVS intercepts the IGMP report, parses the multicast group address, and adds an entry in the bridge's Multicast Database (MDB). Port `h1` (VLAN 10) is registered as a subscriber for `239.1.1.1`.

2. **Registered Multicast (Pruning):**
   - Host `h2` transmits a UDP multicast packet destined to `239.1.1.1` (multicast MAC `01:00:5e:01:01:01`).
   - The frame enters `br-lab2` on access port `h2` (VLAN 10).
   - The packet is forwarded across the patch pair `patch-lab2-to-lab` (VLAN 10) to `br-lab`.
   - On `br-lab`, OVS looks up the group `239.1.1.1` in the MDB for VLAN 10. OVS identifies that *only* port `h1` has joined this group.
   - OVS forwards the packet exclusively to port `h1` (stripping the VLAN 10 tag on egress). SVI `svi-lab-v10` receives nothing, proving that the packet was successfully pruned.

3. **Unregistered Multicast (Default Flooding):**
   - Host `h2` transmits a UDP multicast packet destined to unregistered group `239.2.2.2` (multicast MAC `01:00:5e:02:02:02`).
   - The packet crosses the patch pair to `br-lab`.
   - OVS checks the MDB on `br-lab` for `239.2.2.2`. Since no host has joined this group, it is unregistered.
   - By default, OVS falls back to flooding the frame to all VLAN 10 ports, so both `h1` and `svi-lab-v10` receive copies.
   - **Alternative behavior:** If `mcast-snooping-disable-flood-unregistered=true` is set, OVS drops the frame instead of flooding it.

---

## Act 1: Build & Verify

Follow sections 1 through 4 to build the multicast fabric, enable snooping, join dynamic groups, and verify registered vs unregistered forwarding behavior.

---

### 1. Set up the lab

We clean up any previous resources and build the Phase 10 fabric. We configure `mcast_snooping_enable=true` on both `br-lab` and `br-lab2`.

```
$ sudo ovs-vsctl --if-exists del-br br-lab
$ sudo ovs-vsctl --if-exists del-br br-lab2
$ sudo ip netns del h1 2>/dev/null || true
$ sudo ip netns del h2 2>/dev/null || true
$ sudo ip netns del h3 2>/dev/null || true
$ sudo ip netns del h4 2>/dev/null || true
$ sudo ip netns del h5 2>/dev/null || true
$ sudo ip netns del h6 2>/dev/null || true
$ sudo ip link del h1 2>/dev/null || true
$ sudo ip link del h2 2>/dev/null || true
$ sudo ip link del h3 2>/dev/null || true
$ sudo ip link del h4 2>/dev/null || true
$ sudo ip link del h5 2>/dev/null || true
$ sudo ip link del h6 2>/dev/null || true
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
$ sudo ip netns exec h1 ip route add 224.0.0.0/4 dev h1-eth0
$ sudo ip netns exec h2 ip route add 224.0.0.0/4 dev h2-eth0
$ sudo ovs-vsctl add-port br-lab patch-lab-to-lab2 -- set Interface patch-lab-to-lab2 type=patch options:peer=patch-lab2-to-lab -- add-port br-lab2 patch-lab2-to-lab -- set Interface patch-lab2-to-lab type=patch options:peer=patch-lab-to-lab2 -- set Port patch-lab-to-lab2 vlan_mode=native-untagged tag=20 trunks=[10,20] -- set Port patch-lab2-to-lab vlan_mode=native-untagged tag=20 trunks=[10,20]
$ sudo ovs-vsctl add-port br-lab svi-lab-v10 -- set Interface svi-lab-v10 type=internal -- set Port svi-lab-v10 tag=10
$ sudo sysctl -qw net.ipv6.conf.svi-lab-v10.disable_ipv6=1
$ sudo ip link set svi-lab-v10 up
$ sudo ip addr add 10.0.10.254/24 dev svi-lab-v10
$ sudo ovs-vsctl set Bridge br-lab mcast_snooping_enable=true -- set Bridge br-lab2 mcast_snooping_enable=true
```

Verify that the multicast databases are currently empty:

```
$ sudo ovs-appctl mdb/show br-lab
 port  VLAN  GROUP              AGE  STATE/FILTER
```

---

### 2. Verify dynamic IGMP joins

Now we launch a background Python process inside `h1`'s namespace to issue an IGMPv2 membership report joining the `239.1.1.1` multicast group on Port 5001.

```
$ H1_IP=$(sudo ip netns exec h1 ip addr show dev h1-eth0 | awk '/inet / {print $2}' | cut -d/ -f1)
$ sudo ip netns exec h1 python3 -c "import socket, time, struct; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('', 5001)); mreq = struct.pack('4s4s', socket.inet_aton('239.1.1.1'), socket.inet_aton('${H1_IP}')); s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq); time.sleep(10)" &
$ PYPID=$!
$ sleep 1
$ sudo ovs-appctl mdb/show br-lab
 port  VLAN  GROUP              AGE  STATE/FILTER
    1    10  239.1.1.1            1  idle
```

Look at this! OVS successfully sniffed the IGMP membership report ingressing on Port 1 (`h1`) and added the dynamic group `239.1.1.1` on VLAN 10 to its database!

```
$ wait $PYPID
```

---

### 3. Verify registered multicast pruning (pruning proof)

Now we will prove that registered multicast is forwarded *only* to member ports, while non-members receive silence.
1. We start the Python IGMP join process in `h1` in the background again.
2. We start a packet capture on non-member SVI `svi-lab-v10` in VLAN 10.
3. We start a packet capture on member `h1` in VLAN 10.
4. We send UDP multicast traffic to `239.1.1.1` from `h2` (also in VLAN 10, crossing the patch port).
5. We verify that `h1` receives the multicast traffic, while `svi-lab-v10` receives absolute silence.

```
$ sudo ip netns exec h1 python3 -c "import socket, time, struct; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('', 5001)); mreq = struct.pack('4s4s', socket.inet_aton('239.1.1.1'), socket.inet_aton('${H1_IP}')); s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq); time.sleep(20)" &
$ PYPID=$!
$ sleep 1.5
$ sudo ip netns exec h1 tcpdump -Z root -e -nn -i h1-eth0 -c 1 -w /tmp/h1-mcast.pcap &
$ TDPID_H1=$!
$ sudo tcpdump -Z root -e -nn -i svi-lab-v10 -c 1 -w /tmp/svi-mcast.pcap &
$ TDPID_SVI=$!
$ sleep 0.5
$ sudo ip netns exec h2 python3 -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.sendto(b'registered-mcast-data', ('239.1.1.1', 5001))"
$ wait $TDPID_H1
$ kill $TDPID_SVI 2>/dev/null && wait $TDPID_SVI 2>/dev/null || true
$ sudo tcpdump -e -nn -r /tmp/h1-mcast.pcap
21:23:10.150143 e2:ec:d6:12:ba:f3 > 01:00:5e:01:01:01, ethertype IPv4 (0x0800), length 49: 10.0.10.2.39281 > 239.1.1.1.5001: UDP, length 21
$ ls -l /tmp/svi-mcast.pcap
-rw-r--r-- 1 root root 24 May 31 15:00 /tmp/svi-mcast.pcap
$ wait $PYPID
$ rm -f /tmp/h1-mcast.pcap /tmp/svi-mcast.pcap
```

This is a beautiful packet proof of multicast pruning:
- `h1-eth0` received the multicast frame destined to `239.1.1.1` (which OVS mapped to the multicast MAC `01:00:5e:01:01:01`).
- `svi-lab-v10` stayed completely silent (the pcap is 24 bytes, representing an empty pcap file header with zero packets). Pruning works!

---

### 4. Verify unregistered multicast flooding

By default, OVS floods unregistered multicast (multicast traffic sent to a group that has no active joins, such as `239.2.2.2`) to all VLAN ports. We verify this:

```
$ sudo ip netns exec h1 tcpdump -Z root -e -nn -i h1-eth0 -c 1 -w /tmp/h1-unreg.pcap &
$ TDPID_H1=$!
$ sudo tcpdump -Z root -e -nn -i svi-lab-v10 -c 1 -w /tmp/svi-unreg.pcap &
$ TDPID_SVI=$!
$ sleep 0.5
$ sudo ip netns exec h2 python3 -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.sendto(b'unregistered-mcast-data', ('239.2.2.2', 5001))"
$ wait $TDPID_H1
$ wait $TDPID_SVI
$ sudo tcpdump -e -nn -r /tmp/h1-unreg.pcap
21:23:15.512014 e2:ec:d6:12:ba:f3 > 01:00:5e:02:02:02, ethertype IPv4 (0x0800), length 51: 10.0.10.2.40112 > 239.2.2.2.5001: UDP, length 23
$ sudo tcpdump -e -nn -r /tmp/svi-unreg.pcap
21:23:15.512089 e2:ec:d6:12:ba:f3 > 01:00:5e:02:02:02, ethertype IPv4 (0x0800), length 51: 10.0.10.2.40112 > 239.2.2.2.5001: UDP, length 23
$ rm -f /tmp/h1-unreg.pcap /tmp/svi-unreg.pcap
```

This confirms that because there is no dynamic join for `239.2.2.2`, OVS floods it to all ports in VLAN 10, including both `h1` and `svi-lab-v10`.

---

## Act 2: Deep Dive into Multicast Snooping Operations

---

### 5. Multicast Databases vs. Unicast FDBs

Unicast FDB tables map a single MAC address to a *single* physical port. If multiple hosts appear on the same MAC, it indicates a port move or MAC duplication.
In contrast, the Multicast Database (MDB) maps a multicast group (e.g. `239.1.1.1`) or a multicast MAC (e.g. `01:00:5e:01:01:01`) to *multiple* ports simultaneously. When a packet matches an MDB entry, OVS duplicates and forwards it specifically to all ports listed in that group's membership list, while excluding non-member ports.

---

### 6. Snooping without Querier Limitation

In a production network, hosts only send IGMP reports when joining or in response to an IGMP Query. An IGMP Querier must periodically multicast queries (`224.0.0.1`) to trigger reports. 
If no querier is active on the network, hosts will stop sending reports after their initial join. As a result, the snooping switch's MDB entries will eventually exceed their aging timers and expire, causing the switch to fall back to flooding all multicast traffic.

---

## Act 3: Break, Diagnose, Fix

---

### 7. Break 1: Disabling Multicast Snooping

#### Inject the Break

Disable multicast snooping on `br-lab`:

```
$ sudo ovs-vsctl set Bridge br-lab mcast_snooping_enable=false
$ sudo ovs-appctl mdb/show br-lab
mdb snooping is disabled on br-lab
```

Now we start the background IGMP join on `h1` and send traffic to `239.1.1.1` from `h2`.

```
$ sudo ip netns exec h1 python3 -c "import socket, time, struct; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('', 5001)); mreq = struct.pack('4s4s', socket.inet_aton('239.1.1.1'), socket.inet_aton('${H1_IP}')); s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq); time.sleep(10)" &
$ PYPID=$!
$ sleep 1
$ sudo tcpdump -Z root -e -nn -i svi-lab-v10 -c 1 -w /tmp/b1-leak.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h2 ip route add 224.0.0.0/4 dev h2-eth0 2>/dev/null || true
$ sudo ip netns exec h2 python3 -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.sendto(b'leak-data', ('239.1.1.1', 5001))"
$ wait $TDPID
$ sudo tcpdump -e -nn -r /tmp/b1-leak.pcap
21:23:30.128741 e2:ec:d6:12:ba:f3 > 01:00:5e:01:01:01, ethertype IPv4 (0x0800), length 37: 10.0.10.2.39951 > 239.1.1.1.5001: UDP, length 10
$ wait $PYPID
$ rm -f /tmp/b1-leak.pcap
```

#### Diagnose

Because multicast snooping is disabled, OVS no longer builds the MDB or processes IGMP joins. It treats the multicast stream as standard broadcast traffic, leaking (flooding) it to non-member SVI `svi-lab-v10`.

#### Fix the Break

Re-enable multicast snooping on `br-lab`:

```
$ sudo ovs-vsctl set Bridge br-lab mcast_snooping_enable=true
```

---

### 8. Break 2: Drop Unregistered Multicast

By default, switches flood unregistered multicast so that features like discovery protocols continue to work out of the box. However, we can choose to block and drop all unregistered multicast traffic.

#### Inject the Break

Configure OVS to drop unregistered multicast traffic:

```
$ sudo ovs-vsctl set Bridge br-lab other_config:mcast-snooping-disable-flood-unregistered=true
```

Now start a packet capture on non-member SVI `svi-lab-v10` and send unregistered traffic to `239.2.2.2`:

```
$ sudo tcpdump -Z root -e -nn -i svi-lab-v10 -c 1 -w /tmp/b2-drop.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h2 ip route add 224.0.0.0/4 dev h2-eth0 2>/dev/null || true
$ sudo ip netns exec h2 python3 -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.sendto(b'unregistered-drop', ('239.2.2.2', 5001))"
$ sleep 1
$ kill -0 $TDPID 2>/dev/null && sudo kill $TDPID || true
$ ls -l /tmp/b2-drop.pcap
-rw-r--r-- 1 root root 24 May 31 15:00 /tmp/b2-drop.pcap
$ rm -f /tmp/b2-drop.pcap
```

#### Diagnose

Because `mcast-snooping-disable-flood-unregistered=true` is set, OVS drops any multicast packets that do not have an active group entry in the MDB. The sniffer receives absolute silence (empty 24-byte pcap).

#### Fix the Break

Remove the custom configuration to restore default flooding behavior:

```
$ sudo ovs-vsctl remove Bridge br-lab other_config mcast-snooping-disable-flood-unregistered
```

---

### 9. Break 3: Rapid Multicast Expiry

If the multicast aging time is set too low (e.g. 5 seconds), memberships will expire before hosts send subsequent reports, leading to premature group teardown and unexpected flooding.

#### Inject the Break

Set the aging time to 5 seconds:

```
$ sudo ovs-vsctl set Bridge br-lab other_config:mcast-snooping-aging-time=5
$ sudo ip netns exec h1 python3 -c "import socket, time, struct; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('', 5001)); mreq = struct.pack('4s4s', socket.inet_aton('239.1.1.1'), socket.inet_aton('${H1_IP}')); s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq); time.sleep(1)"
$ sleep 6
$ sudo ovs-appctl mdb/show br-lab
 port  VLAN  GROUP              AGE  STATE/FILTER
```

#### Diagnose

Because the aging timer is set to 5 seconds, waiting 6 seconds results in the entry expiring and being purged from the MDB. Any subsequent packet sent to `239.1.1.1` will flood to all ports (including the non-member SVI), breaking pruning.

#### Fix the Break

Remove the custom aging-time override to restore default 300-second sweeps:

```
$ sudo ovs-vsctl remove Bridge br-lab other_config mcast-snooping-aging-time
```

---

## Act 4: Tracing & Forwarding Analysis

---

### 10. Tracing Multicast Forwarding Decisions

We can trace how OVS handles multicast routing decisions before and after snooping is primed.

#### Trace for Unregistered Multicast

We trace a frame destined to unregistered group `239.2.2.2` (multicast MAC `01:00:5e:02:02:02`):

```
$ H1_PORT=$(sudo ovs-vsctl get Interface h1 ofport)
$ H1_MAC=$(sudo ip netns exec h1 ip link show h1-eth0 | awk '/ether/ {print $2}')
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_src=${H1_MAC},dl_dst=01:00:5e:02:02:02,dl_type=0x0800
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=01:00:5e:02:02:02,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned ports for multicast group, flooding

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> no learned ports for multicast group, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_dst=01:00:5e:02:02:02,nw_frag=no
Datapath actions: push_vlan(vid=10,pcp=0),1,2,pop_vlan,4,7
```

Observe that because the group is unregistered, OVS reports `-> no learned ports for multicast group, flooding` and floods the frame to all VLAN 10 interfaces.

#### Trace for Registered Multicast

Now we trace a frame sent to the registered group `239.1.1.1` (with our dynamic join active):

```
$ sudo ip netns exec h1 python3 -c "import socket, time, struct; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(('', 5001)); mreq = struct.pack('4s4s', socket.inet_aton('239.1.1.1'), socket.inet_aton('${H1_IP}')); s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq); time.sleep(1)"
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_src=${H1_MAC},dl_dst=01:00:5e:01:01:01,dl_type=0x0800
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=01:00:5e:01:01:01,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> forwarding to learned ports

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_dst=01:00:5e:01:01:01,nw_frag=no
Datapath actions: 4
```

Notice:
- OVS reports: `-> forwarding to learned ports`.
- The final datapath actions are constrained ONLY to port 4 (`h2` / crossing fabric) and completely omit SVI `svi-lab-v10` (Port 7), proving successful hardware-like multicast pruning in software.

---

## Section 12: Source Citation Tour

This section maps the OVS Multicast Snooping implementation to specific files and named functions, structures, and schema columns in Open vSwitch version `v2.17.9` source code.

1. **Snooping Enable Schema**: the `mcast_snooping_enable` column of the `Bridge` table, defined in `vswitchd/vswitch.xml`.  
   Describes how setting this column activates L2 multicast filtering.

2. **Multicast database schema controls**: the `mcast-snooping-aging-time`, `mcast-snooping-table-size`, and `mcast-snooping-disable-flood-unregistered` keys of the `Bridge` table's `other_config` column, defined in `vswitchd/vswitch.xml`.  
   Defines these three individual multicast tuning parameters.

3. **Core IGMP parsing and database storage**: `lib/mcast-snooping.c`  
   Implements the core multicast database datastructures, packet parser functions, dynamic aging, and group insertion utilities.

4. **Forwarding decision logic**: the multicast branch of `xlate_normal()` in `ofproto/ofproto-dpif-xlate.c`.  
   Contains the translation pipeline logic where OVS calls `mcast_snooping_lookup4()` or `mcast_snooping_lookup()` to check for an active MDB entry matching the destination group, then either forwards to the learned member ports or, when `mcast_snooping_flood_unreg()` allows it, floods the frame.

5. **mdb/show Registration**: `ofproto_unixctl_mcast_snooping_show()` in `ofproto/ofproto-dpif.c`.  
   Implements the `mdb/show` unixctl command, registered with the OVS daemon framework by `ofproto_unixctl_init()`.

---

## Completion Check

1. **IGMP Snooping Action**: What happens at Layer 2 when a host joins a multicast group? The host sends an IGMP Membership Report (join). OVS intercepts this IGMP control frame, parses the multicast group address, and adds an entry to its Multicast Database (MDB), mapping the target multicast group to the port where the join was received. Subsequent multicast frames destined to that group are forwarded only to registered member ports.
2. **Dynamic MDB Pruning vs. Flooding**: How does OVS handle unregistered multicast by default? By default, any multicast stream sent to a group with no active dynamic joins is treated like broadcast traffic and flooded to all ports in the ingress VLAN. If `mcast-snooping-disable-flood-unregistered=true` is configured, OVS discards unregistered multicast frames instead of flooding them.
3. **IGMP Querier Dependence**: Why is an active IGMP Querier required in production snooping networks? OVS relies on dynamic IGMP membership reports to keep MDB entries active. Host operating systems typically send reports only when first joining a group, or in response to an IGMP Query. Without an IGMP Querier periodically sending queries (`224.0.0.1`), hosts will not send reports, and the OVS MDB memberships will eventually exceed their aging timers and expire, reverting multicast to flooded broadcast.
4. **VLAN Snooping Scoping**: Is the OVS Multicast Database shared across all VLANs? No. OVS implements Independent VLAN Multicast Snooping. The MDB scopes group memberships by the tuple `(VLAN, GroupAddress)`. A host joining group `239.1.1.1` on VLAN 10 will not receive traffic sent to `239.1.1.1` on VLAN 20, maintaining strict tenant and network isolation.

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
$ sudo ip netns del h5 2>/dev/null || true
$ sudo ip netns del h6 2>/dev/null || true
$ sudo ip link del h1 2>/dev/null || true
$ sudo ip link del h2 2>/dev/null || true
$ sudo ip link del h3 2>/dev/null || true
$ sudo ip link del h4 2>/dev/null || true
$ sudo ip link del h5 2>/dev/null || true
$ sudo ip link del h6 2>/dev/null || true
```
