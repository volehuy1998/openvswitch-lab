# Lab 08: Port Mirroring SPAN and RSPAN

## Goal

Master the configuration and operational mechanisms of local Switched Port Analyzer (SPAN) and Remote SPAN (RSPAN) inside Open vSwitch. Understand the OVSDB Mirror table schema, including source/destination port selection, VLAN filtering, and mirror output destinations. Master the two critical OVS-specific mirroring behaviors: output port exclusivity (dropping ingress/egress normal traffic on mirror destinations) and RSPAN dynamic learning suppression using flood VLANs. Use packet captures, tracer utilities, and low-level source references to diagnose and troubleshoot mirroring configurations.

---

## Coming from Cisco

If you have configured port mirroring on a Cisco Catalyst switch (`monitor session 1 source interface Gi0/1` and `monitor session 1 destination interface Gi0/5`) or configured Switched Port Analyzer (SPAN) or Remote SPAN (RSPAN), you already have the physical switch analogues for OVS Mirror tables. In traditional hardware switches, SPAN duplicates traffic from a source port or VLAN and sends it to a local destination port where a sniffer or analyzer is connected. RSPAN does the same but encapsulates the copy in a dedicated RSPAN VLAN, allowing it to cross an entire L2 trunk fabric to a remote switch port.

Open vSwitch implements both SPAN and RSPAN in software using the OVSDB `Mirror` table. OVS provides the same selection filters (selectors) and destinations:

```
! Cisco IOS SPAN                                  # Open vSwitch SPAN
monitor session 1 source interface Gi0/1          ovs-vsctl --id=@h1 get Port h1 -- --id=@h5 get Port h5 -- --id=@m create Mirror name=span select_src_port=[@h1] output_port=@h5 -- set Bridge br-lab mirrors=@m
monitor session 1 destination interface Gi0/5

! Cisco IOS RSPAN                                 # Open vSwitch RSPAN
vlan 30                                           ovs-vsctl --id=@h1 get Port h1 -- --id=@m create Mirror name=rspan select_src_port=[@h1] output_vlan=30 -- set Bridge br-lab mirrors=@m
 name rspan-vlan                                  ovs-vsctl set Bridge br-lab flood_vlans=[30] -- set Bridge br-lab2 flood_vlans=[30]
 remote-span
```

The differences lie in OVS's strict database representation and two critical constraints that surprise operators:
1. **Output port exclusivity**: When an interface is designated as a mirror `output_port`, it is reserved *exclusively* for mirroring. Any normal traffic received on that port (ingress) or routed to that port (egress) is silently dropped by the switch pipeline.
2. **RSPAN learning suppression**: RSPAN copies are flooded onto the RSPAN VLAN. To prevent switches from learning host MAC addresses in the wrong ports (FDB poisoning) as they observe the flooded copies, you must explicitly tell OVS to disable MAC learning on the RSPAN VLAN by adding it to `Bridge.flood_vlans`.

The full source code tour lands in section 12.

### Mental-model bridge

| OVS construct | Cisco IOS analogue | What it represents |
|---|---|---|
| `ovs-vsctl --id=@h1 get Port h1 -- --id=@h5 get Port h5 -- --id=@m create Mirror name=span select_src_port=[@h1] output_port=@h5 -- set Bridge br-lab mirrors=@m` | `monitor session 1 source interface Gi0/1`, `monitor session 1 destination interface Gi0/5` | Creates a local SPAN mirror session, duplicating traffic originating from port `h1` and outputting it to port `h5`. |
| `ovs-vsctl --id=@h1 get Port h1 -- --id=@m create Mirror name=rspan select_src_port=[@h1] output_vlan=30 -- set Bridge br-lab mirrors=@m` | `monitor session 1 source interface Gi0/1`, `monitor session 1 destination remote vlan 30` | Creates an RSPAN mirror session, duplicating traffic originating from port `h1` and tagging it with VLAN 30 on egress. |
| `ovs-vsctl set Bridge br-lab flood_vlans=[30]` | `vlan 30`, `remote-span` | Disables MAC learning on VLAN 30, treating it as a dedicated flooding-only RSPAN transit channel. |
| `ovs-vsctl clear Bridge br-lab mirrors` | `no monitor session 1` | Purges all mirror configurations from the bridge. |

---

```topology
                 Phase 8 Fabric: Multi-Bridge SPAN & RSPAN Fabric

  ============== br-lab ==============              ============== br-lab2 =============
  bridge br-lab (type: internal)                    bridge br-lab2 (type: internal)
  +--------------------------------+                +--------------------------------+
  |                                |                |                                |
  | Port h1 (access tag=10)        |                | Port h2 (access tag=10)        |
  |   Interface h1 (veth)          |                |   Interface h2 (veth)          |
  |                                |                |                                |
  | Port h3 (access tag=20)        |                | Port h4 (access tag=20)        |
  |   Interface h3 (veth)          |                |   Interface h4 (veth)          |
  |                                |                |                                |
  | Port patch-lab-to-lab2         |                | Port patch-lab2-to-lab         |
  |   vlan_mode: native-untagged   |                |   vlan_mode: native-untagged   |
  |   tag: 20                      |                |   tag: 20                      |
  |   trunks: [10,20,30]           |                |   trunks: [10,20,30]           |
  |   Interface patch-lab-to-lab2  |                |   Interface patch-lab2-to-lab  |
  |   type: patch                  |                |   type: patch                  |
  |   options: {peer=              |                |   options: {peer=              |
  |     patch-lab2-to-lab}         |                |     patch-lab-to-lab2}         |
  |                                |  ============  |                                |
  | Port h5 (access tag=10)        |   patch pair   | Port h6 (access tag=30)        |
  |   Interface h5 (veth)          |   (software    |   Interface h6 (veth)          |
  |   (SPAN local sniffer)         |    only)       |   (RSPAN remote sniffer)       |
  |                                |                |                                |
  | Port svi-lab-v10               |                | Port br-lab2 (implicit local)  |
  |   Interface svi-lab-v10        |                |                                |
  |   type: internal               |                |                                |
  |   tag: 10                      |                |                                |
  |   IP: 10.0.10.254/24           |                |                                |
  +-----------------+--------------+                +-----------------+--------------+
            |       |       |                                |       |       |
       veth |  veth |  veth                                 veth |  veth |  veth
            |       |       |                                |       |       |
  +---------+-+ +---+----+ +-+--------+      +---------+-+ +---+----+ +-+--------+
  | netns h1  | | netns h3| | netns h5  |      | netns h2  | | netns h4| | netns h6  |
  | h1-eth0   | | h3-eth0 | | h5-eth0   |      | h2-eth0   | | h4-eth0 | | h6-eth0   |
  | 10.0.10.1 | |10.0.20.1| | 10.0.10.5 |      | 10.0.10.2 | |10.0.20.2| | (no IP)   |
  +-----------+ +---------+ +-----------+      +-----------+ +---------+ +-----------+

  VLAN 10 hosts: h1, h2, h5. VLAN 20 hosts: h3, h4. VLAN 30 hosts: h6 (RSPAN receiver).
  Patch ports: allow trunks=[10,20,30] symmetrically.
  flood_vlans=[30] configured on both bridges.
```

### How a frame travels

When traffic traverses this fabric, the path and replication behavior differ depending on whether mirroring is active:

1. **VLAN 10 Normal Traversal (No Mirroring):**
   - Host `h1` transmits an untagged frame from `h1-eth0`.
   - The frame enters `br-lab` on access port `h1` (VLAN 10).
   - OVS forwards the frame across the patch pair tagged with VLAN 10 (since 10 is trunked).
   - The frame arrives at `br-lab2`'s patch port on VLAN 10, is matched against `h2`'s MAC, and is sent to `h2` (stripping the VLAN 10 tag on egress).

2. **Local SPAN Traversal (Source `h1` mirrored to `h5`):**
   - Host `h1` transmits an untagged frame from `h1-eth0` which enters `br-lab` on access port `h1` (VLAN 10).
   - OVS translates the packet forwarding: the normal path continues, forwarding the frame to `br-lab2`'s patch port (VLAN 10) to reach `h2`.
   - Simultaneously, the SPAN engine intercepts the packet because the ingress port matches `select_src_port=[@h1]`. OVS duplicates the packet.
   - The duplicated copy is mapped to the output port `h5`. Since `h5` is configured with `tag=10`, the switch strips the internal VLAN 10 tag on egress and delivers the raw frame to the sniffer in namespace `h5`.

3. **Remote SPAN Traversal (Source `h1` mirrored to RSPAN VLAN 30):**
   - Host `h1` transmits a frame entering `br-lab` on access port `h1` (VLAN 10).
   - The original frame is forwarded normally to `h2` on VLAN 10.
   - The RSPAN engine duplicates the frame and applies the RSPAN tag VLAN 30 to the copy.
   - OVS floods this VLAN 30 copy to all interfaces carrying VLAN 30. This includes the patch port `patch-lab-to-lab2`. Because `flood_vlans=[30]` is configured, dynamic MAC learning is bypassed on VLAN 30.
   - The frame traverses the patch pair and arrives at `br-lab2`'s patch port on VLAN 30.
   - On `br-lab2`, since dynamic learning is also disabled on VLAN 30, the frame is flooded on VLAN 30, egressing through port `h6` (stripping tag 30 on egress) to be captured by the analyzer.

---

## Act 1: Build & Verify

Follow sections 1 through 4 to build the mirroring fabric, verify baseline reachability, and walk through SPAN and RSPAN operations.

---

### 1. Set up the lab

We clean up any previous resources and build the Phase 8 topology. The patch ports are updated to allowed VLANs `10`, `20`, and `30` to let RSPAN traffic cross. We also enable `flood_vlans=[30]` on both bridges to suppress learning on VLAN 30.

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
$ sudo ip netns add h5
$ sudo ip netns add h6
$ sudo ip link add h1-eth0 type veth peer name h1
$ sudo ip link add h2-eth0 type veth peer name h2
$ sudo ip link add h3-eth0 type veth peer name h3
$ sudo ip link add h4-eth0 type veth peer name h4
$ sudo ip link add h5-eth0 type veth peer name h5
$ sudo ip link add h6-eth0 type veth peer name h6
$ sudo ip link set h1-eth0 netns h1
$ sudo ip link set h2-eth0 netns h2
$ sudo ip link set h3-eth0 netns h3
$ sudo ip link set h4-eth0 netns h4
$ sudo ip link set h5-eth0 netns h5
$ sudo ip link set h6-eth0 netns h6
$ sudo ip link set h1 up
$ sudo ip link set h2 up
$ sudo ip link set h3 up
$ sudo ip link set h4 up
$ sudo ip link set h5 up
$ sudo ip link set h6 up
$ sudo ovs-vsctl add-port br-lab h1 -- set Port h1 vlan_mode=access tag=10
$ sudo ovs-vsctl add-port br-lab2 h2 -- set Port h2 vlan_mode=access tag=10
$ sudo ovs-vsctl add-port br-lab h3 -- set Port h3 vlan_mode=access tag=20
$ sudo ovs-vsctl add-port br-lab2 h4 -- set Port h4 vlan_mode=access tag=20
$ sudo ovs-vsctl add-port br-lab h5 -- set Port h5 vlan_mode=access tag=10
$ sudo ovs-vsctl add-port br-lab2 h6 -- set Port h6 vlan_mode=access tag=30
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
$ sudo ip netns exec h5 ip link set lo up
$ sudo ip netns exec h5 sysctl -qw net.ipv6.conf.h5-eth0.disable_ipv6=1
$ sudo ip netns exec h5 ip link set h5-eth0 up
$ sudo ip netns exec h5 ip addr add 10.0.10.5/24 dev h5-eth0
$ sudo ip netns exec h6 ip link set lo up
$ sudo ip netns exec h6 sysctl -qw net.ipv6.conf.h6-eth0.disable_ipv6=1
$ sudo ip netns exec h6 ip link set h6-eth0 up
$ sudo ip netns exec h1 ip route add 10.0.20.0/24 via 10.0.10.1 dev h1-eth0
$ sudo ovs-vsctl add-port br-lab patch-lab-to-lab2 -- set Interface patch-lab-to-lab2 type=patch options:peer=patch-lab2-to-lab -- add-port br-lab2 patch-lab2-to-lab -- set Interface patch-lab2-to-lab type=patch options:peer=patch-lab-to-lab2 -- set Port patch-lab-to-lab2 vlan_mode=native-untagged tag=20 trunks=[10,20,30] -- set Port patch-lab2-to-lab vlan_mode=native-untagged tag=20 trunks=[10,20,30]
$ sudo ovs-vsctl add-port br-lab svi-lab-v10 -- set Interface svi-lab-v10 type=internal -- set Port svi-lab-v10 tag=10
$ sudo sysctl -qw net.ipv6.conf.svi-lab-v10.disable_ipv6=1
$ sudo ip link set svi-lab-v10 up
$ sudo ip addr add 10.0.10.254/24 dev svi-lab-v10
$ sudo ovs-vsctl set Bridge br-lab flood_vlans=[30] -- set Bridge br-lab2 flood_vlans=[30]
```

Verify baseline reachability before any mirrors are active:

```
$ sudo ip netns exec h1 ping -c 3 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.493 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.035 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.032 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2027ms
rtt min/avg/max/mdev = 0.032/0.186/0.493/0.216 ms
$ sudo ip netns exec h3 ping -c 3 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.494 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.037 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.034 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2046ms
rtt min/avg/max/mdev = 0.034/0.188/0.494/0.216 ms
$ sudo ip netns exec h1 ping -c 3 10.0.10.5
PING 10.0.10.5 (10.0.10.5) 56(84) bytes of data.
64 bytes from 10.0.10.5: icmp_seq=1 ttl=64 time=0.486 ms
64 bytes from 10.0.10.5: icmp_seq=2 ttl=64 time=0.030 ms
64 bytes from 10.0.10.5: icmp_seq=3 ttl=64 time=0.031 ms

--- 10.0.10.5 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2046ms
rtt min/avg/max/mdev = 0.030/0.182/0.486/0.214 ms
```

---

### 2. Verify SPAN (Local Port Mirroring)

We will configure and verify SPAN mirrors with different selectors.

#### Check 1: Mirror by Source Port (`select_src_port`)

We create a mirror that duplicates traffic *originating* from `h1` and forwards it to `h5`. We start a packet capture on `h5` and send traffic from `h1` to `h2`. We verify `h5` receives the mirror copy.

```
$ sudo ovs-vsctl --id=@h1 get Port h1 -- --id=@h5 get Port h5 -- --id=@m create Mirror name=span-src-h1 select_src_port=[@h1] output_port=@h5 -- set Bridge br-lab mirrors=@m
782b3e8b-cf27-4a4e-94c6-8364375a14b5
$ sudo ovs-vsctl list Mirror span-src-h1
_uuid               : 782b3e8b-cf27-4a4e-94c6-8364375a14b5
name                : span-src-h1
output_port         : 63feb504-157c-4cc9-bb31-81c365b91b2d
output_vlan         : []
select_all          : false
select_dst_port     : []
select_src_port     : [64b3a141-01ee-45b5-b738-6465fae6c461]
select_vlan         : []
statistics          : {}
$ sudo ip netns exec h5 tcpdump -e -nn -i h5-eth0 -c 1 -w /tmp/span-src.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2 > /dev/null
$ wait $TDPID
$ sudo tcpdump -e -nn -r /tmp/span-src.pcap
21:21:50.611774 76:7c:13:83:03:70 > 4a:8f:7c:6b:7e:3c, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 38132, seq 1, length 64
$ sudo ovs-vsctl clear Bridge br-lab mirrors
$ rm -f /tmp/span-src.pcap
```

#### Check 2: Mirror by Destination Port (`select_dst_port`)

Now we mirror traffic *destined* to `h1`. We start a packet capture on `h5` and ping `h1` from `h2`. We verify `h5` receives the mirror copy of the packet destined to `h1`.

```
$ sudo ovs-vsctl --id=@h1 get Port h1 -- --id=@h5 get Port h5 -- --id=@m create Mirror name=span-dst-h1 select_dst_port=[@h1] output_port=@h5 -- set Bridge br-lab mirrors=@m
068bfb87-f458-44d7-98b1-616e881fb1c1
$ sudo ip netns exec h5 tcpdump -e -nn -i h5-eth0 -c 1 -w /tmp/span-dst.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h2 ping -c 1 -W 2 10.0.10.1 > /dev/null
$ wait $TDPID
$ sudo tcpdump -e -nn -r /tmp/span-dst.pcap
21:21:53.862375 4a:8f:7c:6b:7e:3c > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.1: ICMP echo request, id 3550, seq 1, length 64
$ sudo ovs-vsctl clear Bridge br-lab mirrors
$ rm -f /tmp/span-dst.pcap
```

#### Check 3: Mirror by VLAN (`select_vlan`)

We mirror all traffic on VLAN 10. We start a packet capture on `h5` and ping `h2` from `h1`. We verify `h5` receives copy of both the request and the reply because both are on VLAN 10.

```
$ sudo ovs-vsctl --id=@h5 get Port h5 -- --id=@m create Mirror name=span-vlan10 select_vlan=[10] output_port=@h5 -- set Bridge br-lab mirrors=@m
4dfc3c62-8006-49e5-9380-015a021975c0
$ sudo ip netns exec h5 tcpdump -e -nn -i h5-eth0 -c 2 -w /tmp/span-vlan.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2 > /dev/null
$ wait $TDPID
$ sudo tcpdump -e -nn -r /tmp/span-vlan.pcap
21:22:00.927035 76:7c:13:83:03:70 > 4a:8f:7c:6b:7e:3c, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 50463, seq 1, length 64
21:22:00.927153 4a:8f:7c:6b:7e:3c > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.1: ICMP echo reply, id 50463, seq 1, length 64
$ sudo ovs-vsctl clear Bridge br-lab mirrors
$ rm -f /tmp/span-vlan.pcap
```

#### Check 4: Mirror All Traffic (`select_all`)

We mirror all traffic crossing the switch. We start a packet capture on `h5` and ping `h2` from `h1`. We verify `h5` receives both request and reply.

```
$ sudo ovs-vsctl --id=@h5 get Port h5 -- --id=@m create Mirror name=span-all select_all=true output_port=@h5 -- set Bridge br-lab mirrors=@m
75f9d9a2-2a68-4c91-8a9c-52a7cb69417d
$ sudo ip netns exec h5 tcpdump -e -nn -i h5-eth0 -c 2 -w /tmp/span-all.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2 > /dev/null
$ wait $TDPID
$ sudo tcpdump -e -nn -r /tmp/span-all.pcap
21:22:08.006719 76:7c:13:83:03:70 > 4a:8f:7c:6b:7e:3c, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 40997, seq 1, length 64
21:22:08.006811 4a:8f:7c:6b:7e:3c > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.1: ICMP echo reply, id 40997, seq 1, length 64
$ sudo ovs-vsctl clear Bridge br-lab mirrors
$ rm -f /tmp/span-all.pcap
```

---

### 3. Verify output-port exclusivity

While a mirror output port is active, OVS prohibits it from receiving or transmitting normal network traffic. Any such traffic is dropped. We demonstrate this by keeping a mirror active on `h5` and attempting to ping `h5` from `h1`.

```
$ sudo ovs-vsctl --id=@h1 get Port h1 -- --id=@h5 get Port h5 -- --id=@m create Mirror name=span-src-h1 select_src_port=[@h1] output_port=@h5 -- set Bridge br-lab mirrors=@m
369a495b-f709-453a-a070-7f586d0e1930
$ sudo ip netns exec h1 ping -c 3 -W 1 10.0.10.5
PING 10.0.10.5 (10.0.10.5) 56(84) bytes of data.

--- 10.0.10.5 ping statistics ---
3 packets transmitted, 0 received, 100% packet loss, time 2056ms
$ sudo ovs-vsctl clear Bridge br-lab mirrors
```

As expected, normal traffic to `h5` is completely dropped because `h5` is locked as a mirror-only interface.

---

### 4. Verify RSPAN (Remote Port Mirroring)

Now we configure RSPAN using a dedicated mirroring VLAN 30. We mirror traffic originating from `h1` and output it to VLAN 30.
Because `flood_vlans=[30]` is enabled and VLAN 30 is trunked across the patch port, OVS floods the mirror copy across the patch port to `br-lab2`, where it is delivered to our RSPAN receiver namespace `h6` on VLAN 30.

```
$ sudo ovs-vsctl --id=@h1 get Port h1 -- --id=@m create Mirror name=rspan-src-h1-vlan30 select_src_port=[@h1] output_vlan=30 -- set Bridge br-lab mirrors=@m
e30004ca-804d-4f84-be21-2eda8613c197
$ sudo ovs-vsctl list Mirror rspan-src-h1-vlan30
_uuid               : e30004ca-804d-4f84-be21-2eda8613c197
name                : rspan-src-h1-vlan30
output_port         : []
output_vlan         : 30
select_all          : false
select_dst_port     : []
select_src_port     : [64b3a141-01ee-45b5-b738-6465fae6c461]
select_vlan         : []
statistics          : {tx_bytes=0, tx_packets=0}
$ sudo ip netns exec h6 tcpdump -e -nn -i h6-eth0 -c 1 -w /tmp/rspan.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2 > /dev/null
$ wait $TDPID
$ sudo tcpdump -e -nn -r /tmp/rspan.pcap
21:22:17.112107 76:7c:13:83:03:70 > 4a:8f:7c:6b:7e:3c, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 63663, seq 1, length 64
$ sudo ovs-vsctl clear Bridge br-lab mirrors
$ rm -f /tmp/rspan.pcap
```

This successfully demonstrates remote mirroring: traffic originating from `h1` on `br-lab` is replicated, sent over the patch port tagged with VLAN 30, and received on `br-lab2` by the remote sniffer `h6`.

---

## Act 2: Deep Dive into SPAN and RSPAN Mechanics

---

### 5. SPAN Reserved Output Port Ingress Drop

To prevent packet leakage and loop feedback, an active SPAN mirror destination port must not process normal traffic. Any packet received *on* a port that is currently acting as a mirror `output_port` must be immediately dropped.
In Act 4, we will perform an `ofproto/trace` on a packet ingressing the mirror destination port `h5`. You will see that OVS flags this port as reserved and drops the packet instantly.

---

### 6. RSPAN FDB Poisoning without `flood_vlans`

When OVS mirrors traffic to a VLAN (RSPAN), the mirror copy crosses the fabric like any other packet in that VLAN. In OVS, the dynamic MAC learning table (FDB) learns the port associated with a MAC address by looking at the source MAC of ingressing packets.
If OVS does not disable MAC learning on the RSPAN VLAN, it will observe the mirrored packets crossing inter-bridge trunk ports and *learn* the host's source MAC address on the inter-bridge patch port under the RSPAN VLAN. 
This poisons the FDB because the switch now believes the host is located on the trunk peer side rather than its local access port under that VLAN context. This causes catastrophic packet misrouting or loops.
Setting `flood_vlans=[30]` suppresses MAC learning entirely on VLAN 30, resolving this issue.

---

## Act 3: Break, Diagnose, Fix

---

### 7. Break 1: SPAN Output Port Exclusivity

#### Inject the Break

Lock `h5` as the mirror output port on `br-lab`:

```
$ sudo ovs-vsctl --id=@h1 get Port h1 -- --id=@h5 get Port h5 -- --id=@m create Mirror name=span-src-h1 select_src_port=[@h1] output_port=@h5 -- set Bridge br-lab mirrors=@m
```

Now try to send normal traffic from `h1` to `h5`. It fails:

```
$ sudo ip netns exec h1 ping -c 3 -W 1 10.0.10.5
PING 10.0.10.5 (10.0.10.5) 56(84) bytes of data.

--- 10.0.10.5 ping statistics ---
3 packets transmitted, 0 received, 100% packet loss, time 2056ms
```

#### Diagnose

We trace a packet destined to `h5` and see that it is dropped:

```
$ H1_PORT=$(sudo ovs-vsctl get Interface h1 ofport)
$ H1_MAC=$(sudo ip netns exec h1 ip link show h1-eth0 | awk '/ether/ {print $2}')
$ H5_MAC=$(sudo ip netns exec h5 ip link show h5-eth0 | awk '/ether/ {print $2}')
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_src=${H1_MAC},dl_dst=${H5_MAC},dl_type=0x0800
```

The trace will explicitly reveal that the packet is dropped because the destination port is reserved exclusively for mirroring.

#### Fix the Break

Delete the active mirror session to release the port:

```
$ sudo ovs-vsctl clear Bridge br-lab mirrors
$ sudo ip netns exec h1 ping -c 3 -W 1 10.0.10.5
PING 10.0.10.5 (10.0.10.5) 56(84) bytes of data.
64 bytes from 10.0.10.5: icmp_seq=1 ttl=64 time=0.035 ms
64 bytes from 10.0.10.5: icmp_seq=2 ttl=64 time=0.038 ms
64 bytes from 10.0.10.5: icmp_seq=3 ttl=64 time=0.034 ms

--- 10.0.10.5 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2046ms
rtt min/avg/max/mdev = 0.034/0.035/0.038/0.001 ms
```

---

### 8. Break 2: RSPAN without `flood_vlans`

#### Inject the Break

We configure RSPAN to VLAN 30 but *disable* RSPAN learning suppression by removing VLAN 30 from the `flood_vlans` list on both bridges:

```
$ sudo ovs-vsctl --id=@h1 get Port h1 -- --id=@m create Mirror name=rspan-src-h1-vlan30 select_src_port=[@h1] output_vlan=30 -- set Bridge br-lab mirrors=@m
$ sudo ovs-vsctl set Bridge br-lab flood_vlans=[] -- set Bridge br-lab2 flood_vlans=[]
$ sudo ovs-appctl fdb/flush br-lab
$ sudo ovs-appctl fdb/flush br-lab2
```

We send ICMP traffic from `h1` to `h2` to generate mirrored packets, and then inspect the FDB of `br-lab2`:

```
$ sudo ip netns exec h1 ping -c 5 10.0.10.2 > /dev/null
$ sudo ovs-appctl fdb/show br-lab2
 port  VLAN  MAC                Age
    2    20  a6:72:d5:2d:8f:19    3
    3    20  3a:4d:56:65:a4:3e    3
    1    10  e2:ec:d6:12:ba:f3    2
    3    10  76:7c:13:83:03:70    2
    3    30  76:7c:13:83:03:70    0
```

#### Diagnose

Look closely at `br-lab2`'s FDB:
`3    30  76:7c:13:83:03:70    0`
`h1`'s MAC `76:7c:13:83:03:70` has been dynamically learned in `VLAN 30` on port `3` (the patch port `patch-lab2-to-lab`). OVS learned this from the incoming RSPAN mirror packets. 
This poisons the FDB: `br-lab2` now incorrectly believes `h1` is located behind the patch port in VLAN 30. If any normal traffic is generated in VLAN 30 toward `h1`, it will be misrouted.

#### Fix the Break

Restore VLAN 30 to the `flood_vlans` list on both bridges and flush the FDB tables:

```
$ sudo ovs-vsctl set Bridge br-lab flood_vlans=[30] -- set Bridge br-lab2 flood_vlans=[30]
$ sudo ovs-appctl fdb/flush br-lab
$ sudo ovs-appctl fdb/flush br-lab2
$ sudo ip netns exec h1 ping -c 5 10.0.10.2 > /dev/null
$ sudo ovs-appctl fdb/show br-lab2
 port  VLAN  MAC                Age
    2    20  a6:72:d5:2d:8f:19    1
    3    20  3a:4d:56:65:a4:3e    1
    1    10  e2:ec:d6:12:ba:f3    0
    3    10  76:7c:13:83:03:70    0
```

Dynamic MAC learning on VLAN 30 is successfully suppressed, and `h1`'s MAC is no longer dynamically learned on VLAN 30.

---

### 9. Break 3: Mirror without Destination

#### Inject the Break

We create a misconfigured mirror that selects `h1` as a source but fails to configure either `output_port` or `output_vlan`:

```
$ sudo ovs-vsctl --id=@m create Mirror name=bad-mirror select_all=true -- set Bridge br-lab mirrors=@m
$ sudo ip netns exec h5 tcpdump -e -nn -i h5-eth0 -c 1 -w /tmp/bad.pcap &
$ TDPID=$!
$ sleep 0.5
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.2 > /dev/null
$ sleep 1
$ kill -0 $TDPID 2>/dev/null && sudo kill $TDPID || true
$ ls -l /tmp/bad.pcap
-rw-r--r-- 1 root root 24 May 31 15:00 /tmp/bad.pcap
```

#### Diagnose

Because the Mirror row does not specify any destination (`output_port` or `output_vlan`), OVS matches the mirror but has nowhere to send the duplicated frame. The mirror fails silently, and no copy is received by the sniffer.

#### Fix the Break

Delete the bad mirror row:

```
$ sudo ovs-vsctl clear Bridge br-lab mirrors
$ rm -f /tmp/bad.pcap
```

---

## Act 4: Tracing & Megaflow Analysis

---

### 10. Userspace Classifier Tracing

We use `ofproto/trace` to see how mirror decisions appear in OVS's translation pipeline.

#### Local SPAN Trace

We create a SPAN mirror from `h1` to `h5` and trace traffic from `h1` to `h2`:

```
$ sudo ovs-vsctl --id=@h1 get Port h1 -- --id=@h5 get Port h5 -- --id=@m create Mirror name=span select_src_port=[@h1] output_port=@h5 -- set Bridge br-lab mirrors=@m
$ H1_PORT=$(sudo ovs-vsctl get Interface h1 ofport)
$ H1_MAC=$(sudo ip netns exec h1 ip link show h1-eth0 | awk '/ether/ {print $2}')
$ H2_MAC=$(sudo ip netns exec h2 ip link show h2-eth0 | awk '/ether/ {print $2}')
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_src=${H1_MAC},dl_dst=${H2_MAC},dl_type=0x0800
```

The output will contain:
```
Datapath actions: 7,4
```
Here, Port `7` is `h5` (the mirror output port) and Port `4` is `h2`'s local port on `br-lab2` (reached after crossing the patch internally). The SPAN copy is reflected as an extra datapath output action (`7`).

#### Reserved Port Ingress Trace

We trace a packet sent *to* the switch from the locked mirror output port `h5` (Port `7`):

```
$ H5_PORT=$(sudo ovs-vsctl get Interface h5 ofport)
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H5_PORT},dl_src=${H5_MAC},dl_dst=${H1_MAC},dl_type=0x0800
```

The output will explicitly contain:
```
dropping packet received on port h5, which is reserved exclusively for mirroring
Datapath actions: drop
```

#### RSPAN Trace

We configure RSPAN to VLAN 30 and trace traffic from `h1` to `h2`:

```
$ sudo ovs-vsctl clear Bridge br-lab mirrors
$ sudo ovs-vsctl --id=@h1 get Port h1 -- --id=@m create Mirror name=rspan select_src_port=[@h1] output_vlan=30 -- set Bridge br-lab mirrors=@m
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_src=${H1_MAC},dl_dst=${H2_MAC},dl_type=0x0800
```

The output will contain:
```
Datapath actions: push_vlan(vid=30,pcp=0),1,2,pop_vlan,8,4
```
Here:
- `push_vlan(vid=30,pcp=0)` tags the mirrored copy with RSPAN VLAN 30.
- Port `1` and Port `2` represent the internal bridge local ports that receive the flooded copy.
- Port `8` is `h6`'s port on `br-lab2` (VLAN 30 sniffer).
- Port `4` is `h2` (normal VLAN 10 recipient).

```
$ sudo ovs-vsctl clear Bridge br-lab mirrors
```

---

### 11. Kernel Megaflow Analysis

When mirroring is enabled, the kernel megaflows must reflect the dual-output pipeline:

```
$ sudo ovs-appctl dpctl/dump-flows
recirc_id(0),in_port(3),eth(src=76:7c:13:83:03:70,dst=4a:8f:7c:6b:7e:3c),eth_type(0x0800),ipv4(frag=no), packets:0, bytes:0, used:never, actions:7,4
```

This confirms the kernel is instructed to forward the packet directly to Port 7 (`h5`) and Port 4 (`h2`) in one atomic datapath operation, maximizing performance.

---

## Section 12: Source Citation Tour

This section names the functions, structures, and schema columns that implement OVS mirroring in Open vSwitch version `v2.17.9` source code.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

1. **Mirror Table Schema**: the `Mirror` table in `vswitchd/vswitch.xml`  
   Defines the OVSDB `Mirror` table columns, including selectors (`select_src_port`, `select_dst_port`, `select_vlan`, `select_all`) and destinations (`output_port`, `output_vlan`).

2. **Learning Suppression Configuration**: the `flood_vlans` column of the `Bridge` table in `vswitchd/vswitch.xml`  
   Defines `Bridge.flood_vlans` schema behavior, noting it is used to disable MAC learning on designated VLANs (like RSPAN).

3. **Core Mirroring Implementation**: `mirror_packet()` in `ofproto/ofproto-dpif-xlate.c`  
   Implements the core userspace packet mirroring routine. It iterates through active mirrors, evaluates matches, and appends SPAN/RSPAN actions.

4. **Output Port Flooding Exclusion**: `xlate_normal_flood()` in `ofproto/ofproto-dpif-xlate.c`  
   Prevents mirror output ports from receiving normal flooded broadcast/unknown-unicast traffic by filtering them out of the output port list during flooding.

5. **Reserved Port Ingress Drop**: the "Drop frames on bundles reserved for mirroring" check in `xlate_normal()` in `ofproto/ofproto-dpif-xlate.c`  
   Checks if an ingressing packet is received on a port configured as a mirror `output_port`. If so, OVS logs the drop warning and halts the pipeline.

6. **Reserved Port Learned Destination Drop**: the `xbundle_mirror_out()` check on the learned destination inside the `if (mac_port)` branch of `xlate_normal()` in `ofproto/ofproto-dpif-xlate.c`  
   Drops normal known unicast frames when their FDB lookup points to a port locked as a mirror output destination.

7. **MAC Learning Suppressor**: `is_learning_vlan()` in `lib/mac-learning.c`  
   Implements the low-level FDB learning check. If the packet's VLAN is present in the `flood_vlans` bitmap, dynamic MAC learning is bypassed.

---

## Completion Check

1. **Local SPAN Configuration**: What are the core parameters required to configure a local SPAN mirror in OVSDB? A local SPAN mirror requires a unique `name`, one or more selection filters (such as `select_src_port` or `select_dst_port` pointing to OVS Port UUIDs), and a designated `output_port` pointing to the destination OVS Port UUID. The mirror row must then be associated with a bridge in its `mirrors` column.
2. **Output Port Exclusivity**: Why does OVS drop normal traffic received on a mirror output port? The mirror output port is dedicated solely to egressing mirrored packets to a sniffer or analyzer. To prevent packet leakage, network loops, or analyzer traffic from polluting the bridge's normal forwarding path, OVS filters this port out from normal flooding and drops any incoming traffic received on it.
3. **RSPAN Dynamic Learning Poisoning**: What happens if `flood_vlans` is not configured for the RSPAN VLAN? In RSPAN, copies of mirrored packets are tagged with the RSPAN VLAN and flooded across trunk/patch ports. If MAC learning is not suppressed on this VLAN, switches will observe these copies and learn the host MAC addresses on the inter-switch trunk/patch ports instead of their actual physical ports. This poisons the FDB, causing subsequent unicast frames to be misrouted or looped.
4. **Active Mirror Persistence**: Why do mirror sessions persist after OpenFlow tables are flushed during a controller disconnect? Mirroring is configured in OVSDB (the configuration database) and managed directly by the OVS translation pipeline (`ofproto-dpif-xlate`), completely independent of OpenFlow tables. When OpenFlow tables are cleared or connection states reset, OVSDB configuration remains intact, so mirroring continues to function.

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
