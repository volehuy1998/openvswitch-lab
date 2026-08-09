# Lab 09: Bridge fail_mode and Controller Disconnect

## Goal

Understand the behavior of Open vSwitch when it loses connection to an SDN controller. Master the differences between the two OVS failure modes: `standalone` (which falls back to local L2 MAC learning using a hidden, low-priority flow with priority `15790320`) and `secure` (which acts as a strict packet blackhole). Master the connection manager (`connmgr`) disconnect thresholds, observe how controller and failure mode changes trigger dynamic flow table flushes while leaving OVSDB properties like port mirroring intact, and verify network loops and broadcast storms in standalone fail-open mode.

---

## Coming from Cisco

If you are a traditional network engineer coming from Cisco Catalyst or Nexus switches, or Juniper QFX, you will find that there is **no direct physical switch equivalent** to the Open vSwitch `fail_mode`. This is because traditional hardware switches do not operate in a decoupled Software-Defined Networking (SDN) split-plane mode. A Cisco switch has a local control plane tightly integrated with its data plane (ASICs); it never loses its "controller" because the controller is inside the same chassis.

In the SDN era, Open vSwitch separates the control plane (which can live on a remote SDN controller such as OpenDaylight or ONOS) from the data plane (which runs locally on the host). 

When OVS loses its connection to the remote SDN controller, it must decide what to do with incoming packets. OVS supports two behaviors configured via the OVSDB `Bridge.fail_mode` column:
1. **`fail_mode=standalone` (Default)**: OVS falls back to acting like a traditional L2 MAC-learning switch. It installs a hidden, low-priority flow (`priority=15790320, actions=NORMAL`) that enables local forwarding to continue.
2. **`fail_mode=secure`**: OVS acts as a strict blackhole. It drops all traffic that does not explicitly match flows in its tables, refusing to forward packets on its own.

Furthermore, we will leave the SPAN Mirror row from Phase 8 active. You will observe a fascinating architectural fact: when OVS flushes its OpenFlow tables during a `fail_mode` transition, the Mirror rows survive intact. This is because port mirroring is an OVSDB configuration, not an OpenFlow table rule. Even in secure mode when the OpenFlow pipeline drops the packet, OVS still generates the mirror copy!

The full source code tour lands in section 14.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

### Mental-model bridge

| OVS construct | Cisco IOS analogue | What it represents |
|---|---|---|
| `ovs-vsctl set Bridge br-lab fail_mode=secure` | (No direct analogue; closest is "shut down all ports on stack-ring failure") | Tells the bridge to blackhole all traffic if the SDN controller goes offline. |
| `ovs-vsctl set Bridge br-lab fail_mode=standalone` | (No direct analogue; closest is "revert to local stack operations") | Tells the bridge to act as a normal L2 MAC-learning switch if the controller is lost. |
| `ovs-appctl bridge/dump-flows br-lab` | (No equivalent) | Introspects the actual active flow table of the running bridge daemon, including hidden controller and fail-open flows. |
| `ovs-ofctl dump-flows br-lab` | `show ip flow cache` (highly approximate) | Displays the user-visible OpenFlow table entries configured on the bridge. |

---

```topology
                 Phase 9 Fabric: Multi-Bridge Fabric with SPAN Mirror & Controller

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

  - Bridge br-lab: has SPAN Mirror row (phase9-span-h1-to-h5) active.
  - Bridge br-lab: has unreachable SDN Controller configured (tcp:127.0.0.1:6653).
```

### How a frame travels

When traffic traverses this two-bridge fabric, the path and replication behavior depend on the bridge state:

1. **Case 1: Standalone Fail-Open State (No controller or lost connection):**
   - Host `h1` transmits an untagged frame from `h1-eth0` in namespace `h1`.
   - The frame enters `br-lab` via access port `h1` (VLAN 10).
   - OVS matches the frame against the hidden fail-open flow (`priority=15790320, actions=NORMAL`), falling back to standard L2 learning.
   - OVS looks up the destination MAC in `br-lab`'s FDB:
     - **If unlearned:** flooded on VLAN 10 (egressing on `svi-lab-v10` and `patch-lab-to-lab2`).
     - **If learned:** forwarded directly to `patch-lab-to-lab2` (VLAN 10 tagged).
   - The frame crosses the patch port to `br-lab2`'s `patch-lab2-to-lab`.
   - On `br-lab2`, the frame also matches the fail-open `NORMAL` switching path. OVS forwards the frame to access port `h2`, popping the VLAN 10 tag.
   - Simultaneously, because a SPAN mirror is active on `br-lab` for source `h1`, the switch duplicates the frame and forwards the copy to output port `h5` (popping the VLAN 10 tag).

2. **Case 2: Secure Mode with Unreachable Controller (Blackhole State):**
   - Host `h1` transmits an untagged frame entering `br-lab` on access port `h1`.
   - Since `fail_mode=secure` is set and the controller is unreachable, OVS has no active OpenFlow rules and does not install any fail-open fallback rules.
   - The original frame hits the table-miss drop rule and is silently discarded (blackholed).
   - **Mirror Exemption:** Even though the forwarding pipeline drops the original frame, the SPAN mirror engine intercepts the frame before the drop action occurs. The switch duplicates the frame and egresses the copy to `h5` (VLAN 10 tag popped). The sniffer on `h5` captures the packet, demonstrating mirror persistence during a complete data plane outage.

---

## Act 1: Build & Verify

Follow sections 1 through 5 to build the topology, configure fail modes and the controller connection, and observe flow wiping and fail-open behaviors.

---

### 1. Set up the lab

We clean up any previous resources and build the Phase 8 topology. We keep the `phase9-span-h1-to-h5` Mirror row active, and we configure the unreachable remote SDN controller on `br-lab`.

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
$ sudo ovs-vsctl --id=@h1 get Port h1 -- --id=@h5 get Port h5 -- --id=@m create Mirror name=phase9-span-h1-to-h5 select_src_port=[@h1] output_port=@h5 -- set Bridge br-lab mirrors=@m
d2ddca32-d7f9-47fb-8a1d-6938c5bdb9d7
```

---

### 2. Verify baseline standalone reachability

With the mirror active and the bridge in default `standalone` mode, baseline reachability pings succeed perfectly:

```
$ sudo ip netns exec h1 ping -c 3 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.500 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.046 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.042 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2051ms
rtt min/avg/max/mdev = 0.042/0.196/0.500/0.214 ms
$ sudo ip netns exec h3 ping -c 3 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.511 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.034 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.042 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2045ms
rtt min/avg/max/mdev = 0.034/0.195/0.511/0.223 ms
$ sudo ovs-vsctl list Mirror phase9-span-h1-to-h5
_uuid               : d2ddca32-d7f9-47fb-8a1d-6938c5bdb9d7
name                : phase9-span-h1-to-h5
output_port         : 0644c7e1-96a4-4113-90ec-9355a153e137
output_vlan         : []
select_all          : false
select_dst_port     : []
select_src_port     : [3f6fae4c-05b7-4072-8bc9-18dacc6f0591]
select_vlan         : []
statistics          : {tx_bytes=140, tx_packets=2}
```

---

### 3. Verify `fail_mode=secure` blackhole

Now we configure the unreachable primary controller and set `fail_mode=secure` on `br-lab`. OVS immediately disconnects and enters a total data plane blackhole:

```
$ sudo ovs-vsctl set Bridge br-lab fail_mode=secure
$ sudo ovs-vsctl set-controller br-lab tcp:127.0.0.1:6653
$ sudo ovs-vsctl set Controller br-lab inactivity_probe=1000 max_backoff=1000 connection_mode=out-of-band
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab
        Controller "tcp:127.0.0.1:6653"
            inactivity_probe: 1000
            max_backoff: 1000
            connection_mode: out-of-band
        fail_mode: secure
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
            trunks: [10, 20, 30]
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
            trunks: [10, 20, 30]
            Interface patch-lab2-to-lab
                type: patch
                options: {peer=patch-lab-to-lab2}
    ovs_version: "2.17.9"
$ sudo ovs-vsctl list Controller
_uuid               : 660e93d6-0b35-4cbc-a790-53de698f675f
connection_mode     : out-of-band
external_ids        : {}
inactivity_probe    : 1000
is_connected        : false
local_gateway       : []
local_ip            : []
local_netmask       : []
max_backoff         : 1000
other_config        : {}
role                : other
status              : {last_error="Connection refused", state=BACKOFF}
target              : "tcp:127.0.0.1:6653"
$ sudo ovs-ofctl dump-flows br-lab
$ sudo ovs-appctl bridge/dump-flows br-lab
table_id=254, duration=10s, n_packets=0, n_bytes=0, priority=2,recirc_id=0,actions=drop
table_id=254, duration=10s, n_packets=0, n_bytes=0, priority=0,reg0=0x1,actions=controller(reason=)
table_id=254, duration=10s, n_packets=4, n_bytes=280, priority=0,reg0=0x2,actions=drop
table_id=254, duration=10s, n_packets=0, n_bytes=0, priority=0,reg0=0x3,actions=drop
```

Note:
- `ovs-ofctl dump-flows br-lab` returned absolutely nothing. The flow table is completely empty.
- `ovs-appctl bridge/dump-flows br-lab` reveals internal control flows in table 254 used to manage controller queues, but no data plane forwarding rules exist.

Now we attempt to ping from `h1` to `h2`. It fails completely:

```
$ sudo ip netns exec h1 ping -c 3 -W 1 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 0 received, 100% packet loss, time 2038ms
```

---

### 4. Verify standalone fail-open recovery

Now we switch `fail_mode` to `standalone`. We wait for the three-probe disconnect window (3 * inactivity_probe = 3 seconds). Within 5 seconds, OVS triggers a fail-open transition, installing a hidden `priority=15790320, actions=NORMAL` flow in userspace:

```
$ sudo ovs-vsctl set Bridge br-lab fail_mode=standalone
$ sleep 5
$ sudo ovs-appctl bridge/dump-flows br-lab
duration=0s, n_packets=0, n_bytes=0, priority=15790320,actions=NORMAL
table_id=254, duration=11s, n_packets=0, n_bytes=0, priority=2,recirc_id=0,actions=drop
table_id=254, duration=11s, n_packets=7, n_bytes=462, priority=0,reg0=0x1,actions=controller(reason=)
table_id=254, duration=11s, n_packets=0, n_bytes=0, priority=0,reg0=0x2,actions=drop
table_id=254, duration=11s, n_packets=0, n_bytes=0, priority=0,reg0=0x3,actions=drop
```

Observe that `duration=0s, n_packets=0, n_bytes=0, priority=15790320,actions=NORMAL` is now present in the running bridge daemon!
However, if we check via OpenFlow tools, the flow table still appears empty:

```
$ sudo ovs-ofctl dump-flows br-lab
```

OVS hides this fail-open flow from OpenFlow controllers and diagnostic commands (`ovs-ofctl`) to protect SDN pipeline assumptions, but it is active in the datapath.
Let's verify forwarding recovered:

```
$ sudo ip netns exec h1 ping -c 3 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.246 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.295 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.038 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2026ms
rtt min/avg/max/mdev = 0.038/0.193/0.295/0.111 ms
```

Forwarding is fully restored by the fail-open fallback.

---

### 5. Verify flow flush on `fail_mode` changes

OVS schema defines that when the controller list is modified, or when `fail_mode` transitions with no controllers connected, OVS flushes all OpenFlow flow tables. We verify this behavior.

First, we remove the controller and verify that default L2 NORMAL flows are installed:

```
$ sudo ovs-vsctl del-controller br-lab
$ sudo ovs-vsctl remove Bridge br-lab fail_mode standalone
```

Now we manually add a custom OpenFlow entry with a distinct cookie and priority, and verify it exists:

```
$ sudo ovs-ofctl add-flow br-lab cookie=0x9009,priority=123,arp,actions=NORMAL
$ sudo ovs-ofctl add-flow br-lab priority=0,actions=NORMAL
$ sudo ovs-ofctl dump-flows br-lab
 cookie=0x9009, duration=0.004s, table=0, n_packets=0, n_bytes=0, priority=123,arp actions=NORMAL
 cookie=0x0, duration=1.524s, table=0, n_packets=2, n_bytes=196, priority=0 actions=NORMAL
$ sudo ovs-vsctl list Mirror phase9-span-h1-to-h5
name                : phase9-span-h1-to-h5
select_src_port     : [3f6fae4c-05b7-4072-8bc9-18dacc6f0591]
select_dst_port     : []
select_vlan         : []
output_port         : 0644c7e1-96a4-4113-90ec-9355a153e137
output_vlan         : []
statistics          : {}
```

Now we switch the bridge to `fail_mode=secure`. We inspect the flows and mirrors:

```
$ sudo ovs-vsctl set Bridge br-lab fail_mode=secure
$ sudo ovs-ofctl dump-flows br-lab
$ sudo ovs-vsctl list Mirror phase9-span-h1-to-h5
name                : phase9-span-h1-to-h5
select_src_port     : [3f6fae4c-05b7-4072-8bc9-18dacc6f0591]
select_dst_port     : []
select_vlan         : []
output_port         : 0644c7e1-96a4-4113-90ec-9355a153e137
output_vlan         : []
statistics          : {}
```

Look at the results:
- `ovs-ofctl dump-flows br-lab` is completely empty. The custom flow (cookie `0x9009`) was flushed.
- The Mirror row `phase9-span-h1-to-h5` is intact. 

This proves that `fail_mode` transitions flush dynamic OpenFlow tables, but OVSDB configurations like port mirroring survive.
We restore the default standalone state to bring the lab down cleanly:

```
$ sudo ovs-vsctl remove Bridge br-lab fail_mode secure
$ sudo ip netns exec h1 ping -c 3 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.243 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.033 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.053 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2034ms
rtt min/avg/max/mdev = 0.033/0.109/0.243/0.094 ms
```

---

## Act 2: Deep Dive into `fail_mode` and Controller Presence

---

### 6. SDN Controller Disconnect Policy

In an enterprise network, if OVS loses connection to the SDN controller (e.g. WAN failure, controller crash), the `fail_mode` determines the business policy:
- **`secure`** is used when traffic security is paramount. For example, in a multi-tenant cloud environment, if the controller goes offline, we must not allow VMs to communicate without explicit authorization. We drop all traffic.
- **`standalone`** is used when service availability is paramount. For example, in a local compute hypervisor, we prefer traffic to continue flowing using standard MAC learning rather than causing a total outage.

---

### 7. Hidden Fail-Open priority 15790320 and `bridge/dump-flows`

OVS uses a very high priority value of `15790320` (`0xf0f0f0`) for its hidden fail-open flow. Because this flow is not created by an OpenFlow controller, OVS masks it during normal `ovs-ofctl` dumps to maintain controller consistency. The only way for an engineer to verify that a bridge has actually entered a fail-open state is by using the OVS daemon's operational unixctl command: `ovs-appctl bridge/dump-flows <bridge>`.

---

## Act 3: Break, Diagnose, Fix

---

### 8. Break 1: Unreachable Controller under `fail_mode=secure`

#### Inject the Break

Set the fail mode to secure and add an unreachable controller:

```
$ sudo ovs-vsctl set Bridge br-lab fail_mode=secure
$ sudo ovs-vsctl set-controller br-lab tcp:127.0.0.1:6653
```

Now all pings between `h1` and `h2` fail.

#### Diagnose

We check the controller connection status and active flows:

```
$ sudo ovs-vsctl list Controller
$ sudo ovs-appctl bridge/dump-flows br-lab
```

We see that the controller state is `BACKOFF` ("Connection refused") and `bridge/dump-flows` contains no data plane forwarding rules. OVS has blackholed the bridge.

#### Fix the Break

Remove the controller or restore standalone mode:

```
$ sudo ovs-vsctl del-controller br-lab
$ sudo ovs-vsctl remove Bridge br-lab fail_mode secure
```

---

### 9. Break 2: Broadcast Storm Loop Risk in Standalone

When OVS is in `standalone` mode, it behaves like a standard MAC learning switch. If a physical loop exists in the network and Spanning Tree Protocol (STP) is not enabled, broadcast traffic will circulate endlessly, causing a broadcast storm that can saturate host CPUs.

#### Inject the Break

We simulate a storm by adding a controller, letting the bridge enter standalone fail-open mode, and manually installing a loop-generating flow that duplicates and floods all ARP packets:

```
$ sudo ovs-vsctl set-controller br-lab tcp:127.0.0.1:6653
$ sudo ovs-vsctl set Bridge br-lab fail_mode=standalone
$ sleep 5
$ sudo ovs-ofctl add-flow br-lab priority=123,arp,actions=flood,flood
```

This manual rule forces every ARP packet to be duplicated and flooded continuously.

#### Diagnose

If we run a trace on an ARP packet, we see the infinite duplicate flood:

```
$ H1_PORT=$(sudo ovs-vsctl get Interface h1 ofport)
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_type=0x0806
```

The trace will show the packet hitting priority 123 and generating duplicate flood actions, illustrating how standalone mode combined with bad flows or physical loops exposes the switch to loop storms.

#### Fix the Break

Delete the storm-inducing rule and clear the controller:

```
$ sudo ovs-ofctl del-flows br-lab priority=123
$ sudo ovs-vsctl del-controller br-lab
```

---

### 10. Break 3: Fail-Mode Change Flow Wiping

Operators are often surprised to find that simply changing `fail_mode` on a bridge flushes all active OpenFlow flows, interrupting production traffic on unrelated VLANs.

#### Inject the Break

Add a custom flow:

```
$ sudo ovs-ofctl add-flow br-lab cookie=0x777,priority=50,dl_vlan=10,actions=NORMAL
$ sudo ovs-ofctl dump-flows br-lab
```

Now toggle `fail_mode`:

```
$ sudo ovs-vsctl set Bridge br-lab fail_mode=secure
$ sudo ovs-ofctl dump-flows br-lab
```

The flow is gone.

#### Diagnose

Changing the fail mode forces the connection manager (`connmgr`) to reset its state, flushing all active OpenFlow entries to prevent stale policies from coexisting with new controller parameters.

#### Fix the Break

To protect production flows during control-plane operations, you must always dump and back up the active flow table before toggling fail modes or controller connections, and restore them afterward:

```
$ sudo ovs-vsctl remove Bridge br-lab fail_mode secure
$ sudo ovs-ofctl add-flow br-lab cookie=0x777,priority=50,dl_vlan=10,actions=NORMAL
```

---

## Act 4: Tracing & Flow Inspection Contrast

---

### 11. Trace in Secure Mode

We trace traffic in secure mode (with the SPAN mirror active):

```
$ sudo ovs-vsctl set Bridge br-lab fail_mode=secure
$ sudo ovs-vsctl set-controller br-lab tcp:127.0.0.1:6653
$ H1_PORT=$(sudo ovs-vsctl get Interface h1 ofport)
$ H1_MAC=$(sudo ip netns exec h1 ip link show h1-eth0 | awk '/ether/ {print $2}')
$ H2_MAC=$(sudo ip netns exec h2 ip link show h2-eth0 | awk '/ether/ {print $2}')
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_src=${H1_MAC},dl_dst=${H2_MAC},dl_type=0x0800
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=e6:b2:9c:41:15:5a,nw_src=10.0.10.1,nw_dst=10.0.10.2,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. No match.
    drop

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 7
```

This is a beautiful architectural finding:
- The OpenFlow pipeline has `No match.` and resolves to `drop`.
- However, `Datapath actions: 7` is generated. This outputs the mirror copy to `h5` (Port 7). The mirror is processed because mirroring is an OVSDB property separate from OpenFlow.

---

### 12. Trace in Standalone Mode

We switch back to standalone and trace the same packet after fail-open has triggered:

```
$ sudo ovs-vsctl set Bridge br-lab fail_mode=standalone
$ sleep 5
$ sudo ovs-appctl ofproto/trace br-lab in_port=${H1_PORT},dl_src=${H1_MAC},dl_dst=${H2_MAC},dl_type=0x0800
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=e6:b2:9c:41:15:5a,nw_src=10.0.10.1,nw_dst=10.0.10.2,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 15790320
    NORMAL
     -> forwarding to learned port

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=e6:b2:9c:41:15:5a,nw_frag=no
Datapath actions: 7,4
```

The trace successfully matches the hidden `priority 15790320` rule, forwarding traffic normally (`actions: 7,4`).

```
$ sudo ovs-vsctl del-controller br-lab
$ sudo ovs-vsctl remove Bridge br-lab fail_mode standalone
```

---

### 13. `bridge/dump-flows` vs `ovs-ofctl dump-flows` contrast

To conclude, compare the OpenFlow client view and the in-daemon operational view of the flow table.
If we dump using OpenFlow, the table is empty:
```
$ sudo ovs-ofctl dump-flows br-lab
```
If we dump using `bridge/dump-flows`, the hidden entries are revealed:
```
$ sudo ovs-appctl bridge/dump-flows br-lab
```

---

## Section 14: Source Citation Tour

This section maps the OVS `fail_mode` implementation to the functions, structures, and schema columns that implement it, and the files that hold them, in Open vSwitch version `v2.17.9` source code.

1. **Controller Table Schema**: the `type` column of the `Controller` table, documented in `vswitchd/vswitch.xml`.
   Documents the distinction between primary and service OpenFlow controllers, and states that `Bridge.fail_mode` applies only to primary controllers. The separate `max_backoff` and `inactivity_probe` columns of the same table document the backoff and probe-interval settings.

2. **fail_mode Schema**: the `fail_mode` column of the `Bridge` table, documented in `vswitchd/vswitch.xml`.
   Documents the `standalone` and `secure` options, and states that changing `fail_mode` while no primary controllers are configured clears the OpenFlow flow, group, and meter tables.

3. **fail_mode OVSDB to ofproto Mapping**: `bridge_configure_remotes()` in `vswitchd/bridge.c`.
   Maps the `Bridge.fail_mode` database column to the `OFPROTO_FAIL_STANDALONE` or `OFPROTO_FAIL_SECURE` enum value and calls `ofproto_set_fail_mode()` to push it down to the in-memory ofproto bridge representation.

4. **Controller Connection Flow Wiping**: `connmgr_set_controllers()` in `ofproto/connmgr.c`.
   Calls `ofproto_flush_flows()` when the presence of controllers changes, that is, when the bridge transitions between having no controllers and having at least one.

5. **fail_mode Transition Flow Wiping**: `connmgr_set_fail_mode()` in `ofproto/connmgr.c`.
   Calls `ofproto_flush_flows()` when the fail mode changes while no controllers are connected to the bridge.

6. **Fail-Open Probe Timer Computation**: `trigger_duration()` in `ofproto/fail-open.c`.
   Computes the controller disconnect threshold as three times the longest primary-controller probe interval before triggering fail-open.

7. **Hidden Fail-Open Flow Installation**: `fail_open_add_normal_flow()` in `ofproto/fail-open.c`.
   Installs the userspace fail-open fallback flow (`actions=NORMAL`) at `FAIL_OPEN_PRIORITY` when the disconnect timer fires.

8. **Fail-Open Flow Priority**: the `FAIL_OPEN_PRIORITY` macro in `ofproto/fail-open.h`.
   Defines the hidden fail-open flow priority `0xf0f0f0` (`15790320`).

9. **bridge/dump-flows Unixctl**: `bridge_unixctl_dump_flows()` in `vswitchd/bridge.c`.
   Implements the unixctl command `bridge/dump-flows`, exposing the hidden fail-open flows.

---

## Completion Check

1. **SDN Controller Disconnect Behavior**: How does OVS decide to enter fail-open mode? OVS tracks controller connections using inactivity probe timers. If no message is received from the controller within the probe duration (defaulting to 3 inactivity probe intervals, e.g., 3 seconds if probe is 1s), OVS considers the connection dead. If the bridge is in `standalone` mode, it transitions to fail-open, installing the hidden L2 learning fallback.
2. **Hidden Fail-Open Flow Identification**: Why can't we see the fail-open flow with `ovs-ofctl dump-flows`? The default L2 NORMAL fallback rule (`priority=15790320, actions=NORMAL`) is a system-level hidden flow managed internally by OVS connmgr. To avoid cluttering controller operations and exposing internal states to external OpenFlow queries, OVS masks this flow in `ovs-ofctl`. We must use `ovs-appctl bridge/dump-flows` to see it.
3. **fail_mode Flow Table Wiping**: Why are OpenFlow tables completely flushed when switching between fail modes? Changing the `fail_mode` configuration indicates a structural policy change (e.g. switching from local MAC-learning fallback to a strict controller-only blackhole policy). To prevent stale, contradictory flows from persisting and causing security leaks or routing errors, OVS clears the OpenFlow tables during the transition.
4. **Mirroring Persistence in Secure Outages**: Why do packets still mirror in secure mode even when they are dropped? Mirroring is an OVSDB configuration property handled directly by the packet translation parser in userspace (`ofproto-dpif-xlate`), which builds the datapath actions list. When a packet matches no flows in secure mode, OVS translates this to a drop action but evaluates any matching mirror rules first, appending the mirror's output action (e.g. port 7) to the datapath actions, resulting in a compiled datapath action like `actions:7` instead of a pure drop.

---

## Section 15: Teardown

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
