# Lab 11: Datapath, Megaflows, and Upcalls (Comprehensive Deep Dive)

## Goal

Master the inner workings of the Open vSwitch data plane and control plane interaction. Understand the lifecycle of a packet crossing OVS, from the initial kernel cache miss (upcall) to exact-match and wildcarded cache installations (megaflows). Learn how OVS monitors, validates, and evicts datapath flows using handler and revalidator threads, and master low-level debugging and telemetry tools.

---

## Coming from Cisco: The Mental-Model Bridge

If you have worked with Cisco routers and switches, you are likely familiar with **Cisco Express Forwarding (CEF)**. CEF uses a Forwarding Information Base (FIB) and Adjacency tables compiled from routing tables to perform ultra-fast packet switching directly in the hardware data plane (ASICs). However, if CEF cannot resolve an adjacency (e.g., an ARP entry is missing), if a packet requires options processing, or if it exceeds MTU and needs fragmentation, CEF **punts** the packet to the CPU (Routing Processor) for software handling.

Open vSwitch implements a very similar split-architecture model in software:
- The **kernel datapath** (implemented in `openvswitch.ko`) is a fast-path cache that matches packets and executes simple actions (like egressing ports or modifying headers). It is the OVS analogue to CEF.
- The **userspace daemon** (`ovs-vswitchd`) handles the slow-path control plane (OpenFlow pipelines, MAC learning, LACP, STP, etc.). It is the OVS analogue to the Cisco Routing Processor (CPU).

When a packet arrives in the kernel datapath and does not match any cached flows, the datapath cannot process it. It **punts** the packet up to `ovs-vswitchd` over a Netlink socket. This punt is called an **upcall**. Userspace processes the packet through the OpenFlow pipeline, determines the actions, executes them, and then installs a wildcarded match flow (a **megaflow**) down into the kernel datapath so that subsequent packets match in the kernel directly.

### Mental-model bridge

| OVS construct | Cisco CEF analogue | What it represents |
|---|---|---|
| **Kernel Datapath (`openvswitch.ko`)** | CEF Forwarding Plane | The fast path that matches cached flow keys and executes actions directly in kernel space. |
| **Userspace Daemon (`ovs-vswitchd`)** | Routing Processor (CPU) | The slow path control plane that resolves routing, OpenFlow rules, and computes forwarding decisions. |
| **Upcall (DPIF Miss)** | CEF Punt to CPU | The action of forwarding a packet from the data plane (kernel) to the control plane (userspace) due to a cache miss. |
| **Megaflow** | CEF FIB Entry | A wildcarded flow entry installed in the kernel datapath to match a broad class of traffic (e.g., matching L2/L3 protocol but wildcarding IP addresses or TCP ports). |
| **`ovs-appctl dpif/show`** | `show ip cef summary` | Displays the datapath-level packet match statistics (hits, misses, and upcalls). |
| **`ovs-appctl dpif/dump-flows`** | `show ip cef` | Displays the active cache entries (flows) currently installed in the datapath. |

---

```topology
                 Phase 11 Fabric: Datapath, Megaflows, and Upcalls Verification

      ========================== br-upcall ==========================
      bridge br-upcall (type: internal)
      +-------------------------------------------------------------+
      |                                                             |
      | Port h1 (access VLAN 0)                                     |
      |   Interface h1 (vport 2, ofport 1, type: system)            |
      |                                                             |
      | Port h2 (access VLAN 0)                                     |
      |   Interface h2 (vport 3, ofport 2, type: system)            |
      |                                                             |
      | Port br-upcall (implicit local)                             |
      |   Interface br-upcall (vport 1, ofport 65534, type: internal)|
      |                                                             |
      +------------------------------+------------------------------+
                                     |
                                     |
                                veth | veth
                                     |
                                     |
                       +-------------+-------------+
                       |                           |
                 +-----+-----+               +-----+-----+
                 | netns h1  |               | netns h2  |
                 | h1-eth0   |               | h2-eth0   |
                 | 10.0.10.1 |               | 10.0.10.2 |
                 +-----------+               +-----------+
```

### How a frame travels

When host h1 transmits an IPv4 frame to host h2, the frame enters bridge br-upcall through the physical-facing port h1 (port 2 in the datapath). Because the bridge does not apply any access tag or trunk filters for this default VLAN 0 traffic, it forwards the frame untagged. The packet then traverses the bridge and egresses via port h2 (port 3 in the datapath) to be delivered directly to the network interface inside namespace h2.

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

## Act 1: Cold Cache and the First Upcall (The First Ping)

To examine upcall mechanics, we first build our clean two-host topology directly. The namespaces must be created fresh here, because a freshly created namespace starts with an empty ARP table. That empty ARP table is what forces the very first ping to perform ARP resolution, which is one of the upcalls we are about to count. If you rebuild the bridge while leaving old namespaces in place, their ARP caches survive and the miss count changes.

```bash
# Create bridge
ovs-vsctl add-br br-upcall

# Create namespaces and links
for h in h1 h2; do
    ip netns add "$h"
    ip link add "${h}-eth0" type veth peer name "$h"
    ip link set "${h}-eth0" netns "$h"
    ip link set "$h" up
    ip netns exec "$h" ip link set lo up
    ip netns exec "$h" ip link set ${h}-eth0 up
    ip netns exec "$h" sysctl -qw net.ipv6.conf.${h}-eth0.disable_ipv6=1
done
ip netns exec h1 ip addr add 10.0.10.1/24 dev h1-eth0
ip netns exec h2 ip addr add 10.0.10.2/24 dev h2-eth0

# Attach ports to bridge
ovs-vsctl add-port br-upcall h1 -- set Interface h1 ofport_request=1
ovs-vsctl add-port br-upcall h2 -- set Interface h2 ofport_request=2
```

In this build, host h1 received MAC address `76:7c:13:83:03:70` and host h2 received MAC address `16:60:4a:48:9e:d4`. The veth MAC addresses are assigned randomly each time the topology is built, so the exact values will differ on your own run. Every later capture in this lab uses these two addresses, so keep them in mind when reading the flow dumps.

We check the initial datapath statistics. Since no traffic has traversed the bridge yet, the hit/miss counters are clean:

```bash
$ ovs-appctl dpif/show
system@ovs-system: hit:0 missed:0
  br-upcall:
    br-upcall 65534/1: (internal)
    h1 1/2: (system)
    h2 2/3: (system)
```

Now we send a single ping from `h1` to `h2` to generate traffic:

```bash
$ ip netns exec h1 ping -c 1 -W 1 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.628 ms

--- 10.0.10.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.628/0.628/0.628/0.000 ms
```

Let's check the datapath statistics again:

```bash
$ ovs-appctl dpif/show
system@ovs-system: hit:0 missed:4
  br-upcall:
    br-upcall 65534/1: (internal)
    h1 1/2: (system)
    h2 2/3: (system)
```

#### Detailed Miss Breakdown:
The output shows `hit:0 missed:4`. Four packets missed the kernel datapath cache and required upcalls. Why four?
1. **ARP Request**: `h1` needs to resolve `10.0.10.2`'s MAC. It sends a broadcast ARP. The kernel datapath does not have a flow for this broadcast, so it punts it to userspace (Miss 1). Userspace learns the port for `h1`'s MAC, translates the action to flood, and installs an ARP-matching flow in the kernel.
2. **ARP Reply**: `h2` responds with a unicast ARP. The kernel has no flow matching this unicast ARP from `h2`, punting it to userspace (Miss 2). Userspace installs the flow.
3. **ICMP Echo Request**: `h1` transmits the ICMP packet. Since this is the first IPv4 packet between these MACs, it misses the kernel and is punted to userspace (Miss 3). Userspace installs the wildcarded megaflow.
4. **ICMP Echo Reply**: `h2` replies. This first reverse IPv4 packet misses the kernel and is punted (Miss 4). Userspace installs the reverse megaflow.

---

## Act 2: Wildcard Matching and Megaflow Optimization

To verify that OVS compiled wildcarded **megaflows** rather than exact-match entries, we dump the active datapath cache immediately after the ping:

```bash
$ ovs-appctl dpif/dump-flows br-upcall
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=ff:ff:ff:ff:ff:ff),eth_type(0x0806),arp(sip=10.0.10.1,tip=10.0.10.2,op=1/0xff), packets:0, bytes:0, used:never, actions:1,3
recirc_id(0),in_port(3),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0806), packets:0, bytes:0, used:never, actions:2
recirc_id(0),in_port(3),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(frag=no), packets:0, bytes:0, used:never, actions:2
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0800),ipv4(frag=no), packets:0, bytes:0, used:never, actions:3
```

In this dump, `h1` has datapath port number 2 and MAC `76:7c:13:83:03:70`, while `h2` has datapath port number 3 and MAC `16:60:4a:48:9e:d4`. The veth MAC addresses are assigned randomly each time the topology is built, so the exact values will differ on your own run; what matters is the structure of the match fields, not the specific addresses. The order in which the four flows are printed is also not fixed, because the dump walks an internal hash table; do not rely on a flow being on a particular line. Identify each flow by its match fields, not by its position in the list.

Reading the four flows by their match fields:
1. `in_port(2) ... dst=ff:ff:ff:ff:ff:ff ... eth_type(0x0806),arp(sip=10.0.10.1,tip=10.0.10.2,op=1/0xff) actions:1,3` is h1's broadcast ARP request. It is flooded, so its action list contains both other ports, `1` (the bridge local port) and `3` (h2).
2. `in_port(3) ... eth_type(0x0806) actions:2` is h2's unicast ARP reply traveling back to h1 (datapath port 2). It carries no `arp(...)` detail because the reply did not need any ARP field matched to be forwarded.
3. `in_port(3) ... eth_type(0x0800),ipv4(frag=no) actions:2` is the reverse IPv4 megaflow, carrying h2's traffic back to h1.
4. `in_port(2) ... eth_type(0x0800),ipv4(frag=no) actions:3` is the forward IPv4 megaflow, carrying h1's traffic to h2.

#### Analysis:
The forward IPv4 flow from port 2 (`h1`) matches on `in_port(2)`, source and destination MACs, and `eth_type(0x0800)`. It does **not** match on IP addresses, TCP/UDP ports, or IP protocol. This is a wildcarded megaflow: any IPv4 packet between these MACs will match, avoiding upcalls for other IPv4 sessions. Note that all four flows currently show `packets:0` and `used:never`. The packet that triggered each upcall was forwarded by userspace itself during the slow-path handling; the kernel flow it installed only begins counting when the next matching packet arrives and is handled entirely in the kernel.

---

#### The UDP Flow Hit Test (Verifying Wildcard Matching)

To prove that the wildcarded megaflow works for other traffic types, we transmit a stream of 100 identical UDP packets from `h1` to `h2` with source port 12345. Send this stream promptly after the ping. The four megaflows installed by the ping are idle (`used:never`), and the revalidator threads delete idle datapath flows after a timeout (you will study this eviction directly in Act 4). If you wait too long, some of those idle megaflows are reaped before the UDP stream arrives, and the first UDP packet will then trigger a fresh upcall to reinstall the forward megaflow. The numbers below were captured with the stream sent a few seconds after the ping, which is the realistic case.

```bash
$ ip netns exec h1 python3 -c "
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(('10.0.10.1', 12345))
for _ in range(100):
    s.sendto(b'test', ('10.0.10.2', 9999))
    time.sleep(0.001)
"
```

Let's check the datapath statistics and flows:

```bash
$ ovs-appctl dpif/show
system@ovs-system: hit:106 missed:7
  br-upcall:
    br-upcall 65534/1: (internal)
    h1 1/2: (system)
    h2 2/3: (system)

$ ovs-appctl dpif/dump-flows br-upcall
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0806), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(3),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0806), packets:1, bytes:42, used:6.616s, actions:2
recirc_id(0),in_port(3),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(frag=no), packets:6, bytes:444, used:0.072s, actions:2
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0800),ipv4(frag=no), packets:99, bytes:4554, used:0.024s, actions:3
```

#### Analysis:
This is the central result of the lab, so read the counters carefully and resist the temptation to expect round numbers.

The forward IPv4 megaflow (`in_port(2) ... eth_type(0x0800),ipv4(frag=no) actions:3`) now registers `packets:99`. The ping installed this megaflow matching only on `in_port(2)`, the two MAC addresses, and `eth_type(0x0800)`. It wildcards the IP addresses, the IP protocol, and the L4 ports. The UDP packets from `h1` to `h2` therefore matched it directly in the kernel, even though the ping that created it was ICMP, not UDP. This is exactly the megaflow wildcarding effect: 99 of the 100 UDP packets matched in the kernel with no upcall.

Why `99` and not `100`, and why did `missed` climb from `4` to `7` rather than staying at `4`? Because the forward megaflow had been idle since the ping (its previous state was `packets:0, used:never`). In the seconds between the ping and the UDP stream, the revalidator's idle-eviction logic had already aged it out, so the very first UDP packet found no kernel flow and triggered a fresh upcall (one new miss). Userspace reinstalled the megaflow, and the remaining 99 packets hit it. The other two new misses come from the reverse direction: h2 had to refresh its ARP entry for h1 (the `in_port(3) ... eth_type(0x0806)` flow now shows `packets:1`), and the first returning ICMP packet also missed. The lesson is that idle datapath flows do not live forever; a real cache miss count includes the cost of reinstalling flows that aged out between bursts of traffic.

Because no application was listening on UDP port 9999 inside namespace `h2`, the kernel in `h2` sent ICMP port-unreachable packets back to `h1`. That reverse traffic matched the reverse IPv4 megaflow (`in_port(3) ... ipv4(frag=no) actions:2`), registering `packets:6` (the Linux kernel rate-limits how many ICMP error packets it will emit). The hit count of `106` is the sum of the three kernel-handled figures: 99 forward UDP packets, 6 reverse ICMP-unreachable packets, and 1 reverse ARP packet (99 + 6 + 1 = 106).

The cleanest proof of megaflow wildcarding is the **second** stream. We now transmit another 100 UDP packets with a different source port, 12346. If wildcarding works, this brand-new L4 conversation must add **zero** new upcalls, because it matches the same forward megaflow that is now warm in the kernel:

```bash
$ ip netns exec h1 python3 -c "
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(('10.0.10.1', 12346))
for _ in range(100):
    s.sendto(b'test', ('10.0.10.2', 9999))
    time.sleep(0.001)
"
```

We check the cache again:

```bash
$ ovs-appctl dpif/show
system@ovs-system: hit:207 missed:7
  br-upcall:
    br-upcall 65534/1: (internal)
    h1 1/2: (system)
    h2 2/3: (system)

$ ovs-appctl dpif/dump-flows br-upcall
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0806), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(3),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0806), packets:1, bytes:42, used:7.704s, actions:2
recirc_id(0),in_port(3),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(frag=no), packets:7, bytes:518, used:0.164s, actions:2
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0800),ipv4(frag=no), packets:199, bytes:9154, used:0.028s, actions:3
```

This is the empirical heart of the lab. The `missed` count remained exactly at `7`: the second stream added **zero** new upcalls. The second conversation uses a different source port (`12346`) but it still matched the same wildcarded forward megaflow directly in the kernel, because that megaflow does not match on the L4 port at all. The forward megaflow counter advanced from `99` to `199` packets (the 100 new UDP packets), and the reverse megaflow advanced from `6` to `7`. The hit count rose from `106` to `207`, an increase of `101`, which is the 100 new forward packets plus the single new reverse ICMP packet. A single wildcarded megaflow handled both distinct L4 conversations directly in the kernel datapath, which is precisely the optimization megaflows were designed to provide. Act 3 will show what happens when that wildcarding is switched off.

---

## Act 3: Megaflow Disabling and Exact-Match Fallback

We disable megaflows using the unixctl command:

```bash
$ ovs-appctl upcall/disable-megaflows
megaflows disabled
```

We flush the datapath cache by deleting and recreating the bridge, which resets the hit and miss counters to zero. We then send a single warm-up ping. The warm-up ping settles ARP resolution and the reverse path before we measure, so that the only variable that changes between the two UDP streams is the source port. Without this warm-up, ARP re-resolution on the still-warm namespace caches would add extra upcalls and obscure the point.

```bash
$ ovs-vsctl del-br br-upcall
$ ovs-vsctl add-br br-upcall
$ ovs-vsctl add-port br-upcall h1 -- set Interface h1 ofport_request=1
$ ovs-vsctl add-port br-upcall h2 -- set Interface h2 ofport_request=2
$ ip netns exec h1 ping -c 1 -W 1 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.270 ms

--- 10.0.10.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.270/0.270/0.270/0.000 ms
```

After the warm-up ping the counters read:

```bash
$ ovs-appctl dpif/show
system@ovs-system: hit:0 missed:2
  br-upcall:
    br-upcall 65534/1: (internal)
    h1 1/2: (system)
    h2 2/3: (system)
```

The warm-up ping produced only `2` misses rather than the `4` we saw in Act 1. The reason is that the namespaces were created back in Act 1 and have never been deleted; their ARP tables still hold each other's MAC addresses from the earlier traffic. No broadcast ARP request or ARP reply was needed this time, so only the forward and reverse ICMP packets caused upcalls. This is the same ARP-cache effect mentioned in Act 1, observed from the other direction.

Now, we send the first stream of 100 UDP packets with source port 12345:

```bash
$ ip netns exec h1 python3 -c "
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(('10.0.10.1', 12345))
for _ in range(100):
    s.sendto(b'test', ('10.0.10.2', 9999))
    time.sleep(0.001)
"
```

We check the cache stats and flows:

```bash
$ ovs-appctl dpif/show
system@ovs-system: hit:105 missed:4
  br-upcall:
    br-upcall 65534/1: (internal)
    h1 1/2: (system)
    h2 2/3: (system)

$ ovs-appctl dpif/dump-flows br-upcall
recirc_id(0),dp_hash(0),skb_priority(0),in_port(3),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(src=10.0.10.2,dst=10.0.10.1,proto=1,tos=0,ttl=64,frag=no),icmp(type=0,code=0), packets:0, bytes:0, used:never, actions:2
recirc_id(0),dp_hash(0),skb_priority(0),in_port(3),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(src=10.0.10.2,dst=10.0.10.1,proto=1,tos=0xc0,ttl=64,frag=no),icmp(type=3,code=3), packets:6, bytes:444, used:0.148s, actions:2
recirc_id(0),dp_hash(0),skb_priority(0),in_port(2),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0800),ipv4(src=10.0.10.1,dst=10.0.10.2,proto=1,tos=0,ttl=64,frag=no),icmp(type=8,code=0), packets:0, bytes:0, used:never, actions:3
recirc_id(0),dp_hash(0),skb_priority(0),in_port(2),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0800),ipv4(src=10.0.10.1,dst=10.0.10.2,proto=17,tos=0,ttl=64,frag=no),udp(src=12345,dst=9999), packets:99, bytes:4554, used:0.016s, actions:3
```

Look closely at how much more specific these entries are than the megaflows in Act 2. Each entry now carries the full L3 and L4 header, with no wildcards: the exact source and destination IP, the IP protocol number, the type of service, the TTL, and the exact L4 ports or ICMP type and code. The first two entries are the warm-up ping's ICMP echo reply (`icmp(type=0,code=0)`) and the reverse ICMP port-unreachable (`icmp(type=3,code=3)`); the third is the warm-up ping's echo request (`icmp(type=8,code=0)`); the fourth is the new UDP stream (`udp(src=12345,dst=9999)`) showing `packets:99`.

Now, we send a second stream of 100 UDP packets with a different source port 12346:

```bash
$ ip netns exec h1 python3 -c "
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(('10.0.10.1', 12346))
for _ in range(100):
    s.sendto(b'test', ('10.0.10.2', 9999))
    time.sleep(0.001)
"
```

We check the cache again:

```bash
$ ovs-appctl dpif/show
system@ovs-system: hit:211 missed:7
  br-upcall:
    br-upcall 65534/1: (internal)
    h1 1/2: (system)
    h2 2/3: (system)

$ ovs-appctl dpif/dump-flows br-upcall
recirc_id(0),dp_hash(0),skb_priority(0),in_port(2),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0800),ipv4(src=10.0.10.1,dst=10.0.10.2,proto=17,tos=0,ttl=64,frag=no),udp(src=12346,dst=9999), packets:99, bytes:4554, used:0.028s, actions:3
recirc_id(0),dp_hash(0),skb_priority(0),in_port(3),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0806),arp(sip=10.0.10.2,tip=10.0.10.1,op=2/0xff,sha=16:60:4a:48:9e:d4,tha=76:7c:13:83:03:70), packets:0, bytes:0, used:never, actions:2
recirc_id(0),dp_hash(0),skb_priority(0),in_port(2),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0806),arp(sip=10.0.10.1,tip=10.0.10.2,op=1/0xff,sha=76:7c:13:83:03:70,tha=00:00:00:00:00:00), packets:0, bytes:0, used:never, actions:3
recirc_id(0),dp_hash(0),skb_priority(0),in_port(3),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(src=10.0.10.2,dst=10.0.10.1,proto=1,tos=0xc0,ttl=64,frag=no),icmp(type=3,code=3), packets:13, bytes:962, used:0.072s, actions:2
recirc_id(0),dp_hash(0),skb_priority(0),in_port(2),skb_mark(0),ct_state(-new-est-rel-rpl-inv-trk-snat-dnat),ct_zone(0),ct_mark(0),ct_label(0),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0800),ipv4(src=10.0.10.1,dst=10.0.10.2,proto=17,tos=0,ttl=64,frag=no),udp(src=12345,dst=9999), packets:99, bytes:4554, used:9.432s, actions:3
```

#### Performance Analysis:
With megaflows disabled, the flow entries in the kernel are highly specific. Each entry matches the exact L3 and L4 headers, for example:
- `ipv4(src=10.0.10.1,dst=10.0.10.2,proto=17,tos=0,ttl=64,frag=no)`
- `udp(src=12345,dst=9999)`

Because of this specificity, the second stream with source port 12346 did **not** match the existing `udp(src=12345,dst=9999)` entry. The dump now contains two separate UDP entries, `udp(src=12345,dst=9999)` and `udp(src=12346,dst=9999)`, each registering its own `packets:99`. The first packet of the second stream therefore triggered a new upcall and forced userspace to install a separate exact-match entry. This is the decisive contrast with Act 2: there, the second source port added zero upcalls because one wildcarded megaflow covered both conversations; here, every distinct source port demands its own kernel entry and its own upcall.

The `missed` counter advanced from `4` to `7`. The new UDP source port accounts for one of those misses. The other two come from the namespaces re-resolving ARP during the second stream, visible as the two new `eth_type(0x0806),arp(...)` entries that appeared in the dump (one ARP request from h1 and one ARP reply from h2). Exact-match flows are short-lived and the kernel re-learns ARP as entries age, so a real exact-match capture is noisier than the idealized two-line view; this is the honest output on a live host.

In a production network with thousands of distinct UDP and TCP streams, this exact-match fallback causes an upcall storm that overloads the userspace CPU. OVS uses megaflows by default to wildcard these fields and keep the cache-hit rate high.

We re-enable megaflows:

```bash
$ ovs-appctl upcall/enable-megaflows
megaflows enabled
```

---

## Act 4: Flow Limits, Revalidation, and Eviction

OVS manages datapath performance using **handlers** and **revalidators**:
- **Handlers**: Threads that read Netlink upcalls from the kernel, parse packets, lookup OpenFlow rules, and write flow caches back to the kernel.
- **Revalidators**: Threads that dump kernel flows periodically, verify if their OpenFlow rules or MAC learning states are still valid, and delete idle or stale flows.

We attempt to restrict the maximum number of flows OVS may cache in the datapath to `2`:

```bash
$ ovs-appctl upcall/set-flow-limit 2
set flow_limit to 2
```

If we read the statistics immediately, before any traffic, the limit shows the value we just set:

```bash
$ ovs-appctl upcall/show
system@ovs-system:
  flows         : (current 2) (avg 2) (max 7) (limit 2)
  dump duration : 1ms
  ufid enabled : true

  138: (keys 1)
  139: (keys 1)
```

Now we send a few pings and read the statistics again:

```bash
$ ip netns exec h1 ping -c 3 -W 1 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.379 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.044 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.074 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2040ms
rtt min/avg/max/mdev = 0.044/0.165/0.379/0.151 ms

$ ovs-appctl upcall/show
system@ovs-system:
  flows         : (current 2) (avg 1) (max 7) (limit 2002)
  dump duration : 1ms
  ufid enabled : true

  138: (keys 2)
  139: (keys 0)
```

#### Reading the output:
The two numbered lines at the bottom (`138: (keys 2)` and `139: (keys 0)`) are the two revalidator threads on this host, identified by their thread IDs. The `(keys N)` figure is how many datapath flow keys each thread is currently tracking. The thread IDs are assigned by the kernel and will differ on your run; this host happened to use 138 and 139.

#### The flow limit does not stay at 2:
This is the subtle and important result of Act 4. We set the limit to `2`, and the first reading confirmed `(limit 2)`. But after only three pings the limit reads `(limit 2002)`, not `2`. We did not change it. The revalidator changed it on its own.

OVS does not treat `set-flow-limit` as a hard ceiling that it holds forever. The value is a starting point for a dynamic controller that runs once per revalidator dump cycle. After each dump it measures how long the dump took and adjusts the limit:

```
duration = MAX(time_msec() - start_time, 1);
if (duration > 2000) {
    flow_limit /= duration / 1000;
} else if (duration > 1300) {
    flow_limit = flow_limit * 3 / 4;
} else if (duration < 1000 &&
           flow_limit < n_flows * 1000 / duration) {
    flow_limit += 1000;
}
flow_limit = MIN(ofproto_flow_limit, MAX(flow_limit, 1000));
```

This logic lives in `ofproto/ofproto-dpif-upcall.c:1029-1039`, with the clamp on the final line at `ofproto/ofproto-dpif-upcall.c:1039`. Two effects act on our value of `2`. First, the clamp `MIN(ofproto_flow_limit, MAX(flow_limit, 1000))` forces the result to be at least 1000, so the datapath flow limit can never actually be held below 1000 by this controller. Second, because each dump completed in under one millisecond (`dump duration : 1ms`, well under the 1000ms threshold) and the system could clearly hold more flows, the `flow_limit += 1000` branch fired on successive dump cycles. The value climbs `2`, then `1002` after the first cycle (2 plus 1000), then `2002` after the second cycle (1002 plus 1000), at which point the `flow_limit < n_flows * 1000 / duration` condition no longer holds and it settles. The displayed `(limit 2002)` is the controller's own adjusted value, not the `2` we asked for.

#### What eviction actually does:
When the number of datapath flows climbs above the current `flow_limit`, OVS does not evict per port and it does not protect any port from starvation. The mechanism is global and based on idle time. The relevant code is in the revalidator dump loop at `ofproto/ofproto-dpif-upcall.c:2746-2767`:

```
n_dp_flows = udpif_get_n_flows(udpif);
...
kill_all_limit = flow_limit * 2;
if (OVS_UNLIKELY(n_dp_flows > kill_all_limit)) {
    ...
    kill_them_all = true;
    ...
}
max_idle = n_dp_flows > flow_limit ? 100 : ofproto_max_idle;
```

When `n_dp_flows` exceeds `flow_limit`, the idle timeout `max_idle` is shortened from `ofproto_max_idle` (10 seconds by default) down to 100 milliseconds, so idle flows are reaped far more aggressively and more packets fall back to upcalls. If the flow count climbs above twice the limit (`flow_limit * 2`), the `kill_them_all` flag is set and the revalidator deletes every datapath flow as an emergency measure, regardless of which port produced it. The decision to delete a flow is then made purely on idle time at `ofproto/ofproto-dpif-upcall.c:2836` (`used < now - max_idle`), never on the flow's source port. There is no per-port flow accounting anywhere in the `udpif` structure, and consequently no per-port fairness: a single busy host that installs many flows can push the global count up and shorten everyone's idle timeout. The protection OVS offers is keeping total CPU bounded, not fairness between ports.

We restore the default flow limit:

```bash
$ ovs-appctl upcall/set-flow-limit 10000
set flow_limit to 10000
```

---

## Act 5: Unique Flow Identifiers (UFID)

When userspace dumps flows from the kernel or modifies them, transferring the full flow key (which contains all packet header fields) over Netlink is very expensive. To solve this, OVS 2.5 introduced **Unique Flow Identifiers (UFIDs)**. A UFID is a 128-bit UUID assigned to each datapath flow. Userspace and kernel refer to flows using this 16-byte ID, reducing Netlink serialization overhead substantially.

We send one more ping so the datapath holds a fresh pair of forward and reverse megaflows, then view their UFIDs by passing the detailed option `-m`:

```bash
$ ovs-appctl dpif/dump-flows -m br-upcall
ufid:3b9bc66d-4419-4da4-936d-a0ddf8ca6237 recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(h1),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, actions:h2
ufid:27a32966-f848-4654-90c6-ab794868d464 recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(h2),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, actions:h1
```

Two things in this detailed view differ from the plain `dpif/dump-flows` output of the earlier acts. First, each line begins with a `ufid:` field holding the 128-bit identifier OVS uses to refer to that flow across the Netlink boundary. Second, the detailed format prints the port names (`in_port(h1)`, `actions:h2`) instead of the raw datapath port numbers, and it shows every field together with its mask (for example `dp_hash(0/0)` and `ipv4(src=0.0.0.0/0.0.0.0,...)`), where a mask of all zeros means the field is fully wildcarded. The two flows shown are the forward megaflow (`in_port(h1) ... actions:h2`) and the reverse megaflow (`in_port(h2) ... actions:h1`).

If we disable UFID:

```bash
$ ovs-appctl upcall/disable-ufid
Datapath dumping tersely using UFID disabled
```

OVS is forced to pass the full flow keys back and forth over Netlink, increasing userspace CPU consumption during flow dumps and validations.

We restore the default:

```bash
$ ovs-appctl upcall/enable-ufid
Datapath dumping tersely using UFID enabled for supported datapaths
```

---

## Act 6: Low-Level Kernel Datapath Queries

The command `ovs-appctl dpif/dump-flows` queries userspace's view of the datapath. We can query the kernel module directly using `ovs-dpctl`. We send one ping first so the kernel has fresh flows to report, then query the kernel:

```bash
$ ovs-dpctl show
system@ovs-system:
  lookups: hit:218 missed:16 lost:0
  flows: 4
  masks: hit:257 total:2 hit/pkt:1.10
  cache: hit:199 hit-rate:85.04%
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
  port 1: br-upcall (internal)
  port 2: h1
  port 3: h2
```

These counters are cumulative since the kernel datapath was created and reflect all of the traffic generated across this entire lab, so your own numbers will differ. The `lookups` line reports `hit:218 missed:16 lost:0`: 218 packets matched a kernel flow, 16 packets missed and were sent up as upcalls, and none were lost. The `flows: 4` line is the number of flows currently installed (the forward and reverse IPv4 megaflows plus two ARP flows). The `masks` line reports `total:2`, meaning two distinct wildcard masks are installed; `hit/pkt:1.10` is the average number of masks the kernel had to consult per packet, which is close to the ideal of 1.

We dump the raw kernel flows. Megaflows were re-enabled at the end of Act 3, so these kernel entries are wildcarded megaflows (`ipv4(frag=no)` with no L3 or L4 detail), not the exact-match entries we saw while megaflows were disabled:

```bash
$ ovs-dpctl dump-flows
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0806), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=16:60:4a:48:9e:d4),eth_type(0x0800),ipv4(frag=no), packets:1, bytes:98, used:0.016s, actions:3
recirc_id(0),in_port(3),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(frag=no), packets:1, bytes:98, used:0.016s, actions:2
recirc_id(0),in_port(3),eth(src=16:60:4a:48:9e:d4,dst=76:7c:13:83:03:70),eth_type(0x0806), packets:0, bytes:0, used:never, actions:2
```

`ovs-dpctl` provides direct, low-level inspection of the kernel datapath, bypassing userspace entirely. The flow text it prints is the kernel's own view, which is why the entries here are shorter than the `ovs-appctl dpif/dump-flows` output: the `ovs-appctl` form is rendered by userspace and includes extra context fields, while this `ovs-dpctl` form is closer to the raw kernel representation.

The output of `ovs-dpctl show` contains a `caches` section that reads:

```
  cache: hit:199 hit-rate:85.04%
  caches:
    masks-cache: size:256
```

This `masks-cache` is the kernel datapath's per-CPU mask hint cache. It is a small per-CPU array of 256 entries, sized by the `MC_HASH_ENTRIES` macro defined at `datapath/flow_table.c:54-55` (it is `1u << MC_HASH_SHIFT`, with `MC_HASH_SHIFT` set to 8, giving 256). The cache stores the index of the mask that last matched a packet with a given skb hash. When the next packet with the same hash arrives, the kernel tries that mask index first, avoiding a full linear scan of every installed mask. The lookup that consults this cache is `ovs_flow_tbl_lookup_stats()` at `datapath/flow_table.c:667-698`. If the hint is wrong, the kernel falls back to a full scan and updates the hint. This structure exists entirely inside `openvswitch.ko` and has nothing to do with the EMC, SMC, or dpcls layers, which are userspace datapath constructs.

---

## Source Tour

| Source File | Lines | What it teaches |
|:---|:---|:---|
| [`/home/engineer/ovs_lab/ovs/Documentation/topics/datapath.rst`](file:///home/engineer/ovs_lab/ovs/Documentation/topics/datapath.rst#L1) | - | Details the datapath model, flow key matches, and userspace Netlink communication protocols. |
| [`/home/engineer/ovs_lab/ovs/datapath/datapath.c`](file:///home/engineer/ovs_lab/ovs/datapath/datapath.c#L283) | 283 | Kernel datapath entry point. `ovs_dp_upcall()` sends a packet from the kernel up to userspace when no kernel flow matches. |
| [`/home/engineer/ovs_lab/ovs/datapath/flow.c`](file:///home/engineer/ovs_lab/ovs/datapath/flow.c#L1) | - | Kernel flow key extractor (`ovs_flow_key_extract`) parsing packet headers into the datapath flow match fields you see in `ovs-dpctl dump-flows`. |
| [`/home/engineer/ovs_lab/ovs/datapath/flow_table.c`](file:///home/engineer/ovs_lab/ovs/datapath/flow_table.c#L54-L55) | 54-55, 667-698 | Defines `MC_HASH_ENTRIES` (256) for the per-CPU `mask_cache` hint structure that `ovs-dpctl show` reports as `masks-cache`, and the lookup `ovs_flow_tbl_lookup_stats()` that consults it. |
| [`/home/engineer/ovs_lab/ovs/ofproto/ofproto-dpif-upcall.c`](file:///home/engineer/ovs_lab/ovs/ofproto/ofproto-dpif-upcall.c#L1) | 1029-1039, 2746-2767 | Handler and revalidator thread loops. The dynamic flow-limit controller (1029-1039) and the global idle-time eviction logic (2746-2767) studied in Act 4. |
| [`/home/engineer/ovs_lab/ovs/ofproto/ofproto-dpif-upcall.c`](file:///home/engineer/ovs_lab/ovs/ofproto/ofproto-dpif-upcall.c#L429-L439) | 429-439 | Registers the `upcall/*` unixctl commands used in this lab: `upcall/show`, `upcall/disable-megaflows`, `upcall/enable-megaflows`, `upcall/disable-ufid`, `upcall/enable-ufid`, and `upcall/set-flow-limit`. |
| [`/home/engineer/ovs_lab/ovs/ofproto/ofproto-dpif.c`](file:///home/engineer/ovs_lab/ovs/ofproto/ofproto-dpif.c#L6593) | 6593, 6597 | Registers the `dpif/*` unixctl commands used in this lab: `dpif/show` (6593) and `dpif/dump-flows` (6597). |

---

## Teardown: Return the Machine to a Clean State

We delete the bridge, the namespaces, and the veth links, and confirm the machine is back to the baseline we proved at the start of the lab.

```bash
$ ovs-vsctl --if-exists del-br br-upcall
$ ip netns del h1
$ ip netns del h2
$ ip link del h1
$ ip link del h2
```

We re-run the same three baseline commands to prove the cleanup succeeded:

```bash
$ ip netns list
$ ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ ip link show type openvswitch
```

`ip netns list` prints nothing, `ovs-vsctl show` prints only the Open_vSwitch root row with no bridges, and `ip link show type openvswitch` prints nothing. The machine matches the clean baseline from the start of the lab, so the next experiment starts from a known state. (The `h1` and `h2` veth links are deleted automatically when their namespaces are removed, so the two `ip link del` commands at the end are belt-and-suspenders cleanup that may report that the device does not exist.)

---

## Completion Check

1. **Upcall Miss Identification**: Can the learner identify what triggers a miss? Yes, a packet entering a datapath port that has no matching entry in the fast-path flow table triggers an upcall Netlink message to userspace, handled by `ovs_dp_upcall()` in the kernel.
2. **Megaflow Wildcarding**: How does a UDP flow hit a ping megaflow? Megaflows wildcard the L3 and L4 fields, so any IPv4 traffic between the same two MAC addresses matches, and a second UDP source port adds zero new upcalls (Act 2). With megaflows disabled, each distinct source port instead needs its own exact-match entry and its own upcall (Act 3).
3. **UFID Serialization**: What is the role of UFID? It is a 128-bit UUID referencing datapath flows, eliminating the need to pass large, resource-intensive flow keys over Netlink during updates.
4. **Revalidators and Eviction**: What is their primary duty, and how does eviction work? Revalidators dump kernel datapath flows periodically, reconcile them against userspace OpenFlow tables and MAC changes, and evict idle or stale flows. Eviction is global and idle-time based: when the flow count exceeds `flow_limit`, the idle timeout shrinks from 10 seconds to 100 milliseconds, and above twice the limit all flows are deleted. There is no per-port fairness.
5. **Flow-Limit Controller**: Why does `upcall/show` not report the value you passed to `set-flow-limit`? The value is a starting point for a dynamic controller that runs each revalidator cycle. It clamps the limit to a floor of 1000 and raises it by 1000 per cycle when dumps are fast, so a value of 2 is observed only momentarily before the controller pushes it back up (Act 4).
