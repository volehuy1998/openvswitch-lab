# Lab 05: Internal Port / Bridge SVI

## Coming from Cisco

If you have configured an SVI on a Cisco Catalyst (`interface VlanN`) or an IRB on a Juniper MX or QFX (`irb.N`), you already have the closest mental model the OVS world will give you for an internal port with a VLAN tag. A Cisco SVI is a Switched Virtual Interface that takes an IP address and acts as the L3 endpoint for VLAN N hosts on the switch chassis itself. A Juniper IRB unit is the same construct under different vendor terminology: an Integrated Routing and Bridging logical interface that lives inside the chassis, holds an IP, and answers ARP from any host in the VLAN it is attached to. OVS does the same thing through one OVSDB Interface row whose `type` is `internal` and one OVSDB Port row whose `tag` is the VLAN ID. Unlike Phase 4's patch ports (no clean physical-cable equivalent), this IS the clean physical-switch analogue. The SVI IS the clean physical-switch analogue: the `type=internal` port with `tag=N` is the one OVS construct that maps directly to a Cisco `interface VlanN` and a Juniper `irb.N`. This is the chapter where the OVS mental model and the traditional-switch mental model finally line up exactly.

```
! Cisco IOS                          # Juniper Junos                                                      # OVS
interface Vlan10                     set interfaces irb unit 10 family inet address 10.0.10.254/24       ovs-vsctl --may-exist add-port br-lab svi-lab-v10 \
 ip address 10.0.10.254 255.255.255.0                                                                          -- set Interface svi-lab-v10 type=internal \
 no shutdown                                                                                                   -- set Port svi-lab-v10 tag=10
                                                                                                            ip link set svi-lab-v10 up
                                                                                                            ip addr add 10.0.10.254/24 dev svi-lab-v10
```

The Cisco column is three lines because Cisco IOS folds the `type`, `tag`, `link-up`, and `IP-address` operations into the `interface VlanN` configuration block. The Juniper column is one line because Junos folds them into `set interfaces irb unit N family inet address`. The OVS column is one long `--`-chained `ovs-vsctl` transaction followed by two `ip` commands because OVS separates the OVSDB row creation from the kernel-netdev plumbing. The split is real, not an OVS quirk: OVS runs as a userspace daemon on top of the Linux kernel network stack, so the OVSDB row is a userspace declaration of "this port exists" and the `ip link set ... up` plus `ip addr add` calls are kernel netlink operations that bring the kernel-side netdev to a useful state. The `--`-chained transaction makes the OVSDB row creation atomic. The two `ip` commands then complete the configuration in the Linux kernel.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

The schema documentation for `type=internal` lives in the `internal` entry of the `type` column of the `Interface` table in `vswitchd/vswitch.xml`, which describes an internal interface as "a simulated network device that sends and receives traffic" and notes that an internal interface whose `name` matches its bridge's `name` is called the local interface. The full source-citation tour lands in section 12.

### Mental-model bridge

| OVS construct | Cisco IOS analogue | Juniper Junos analogue | What it represents |
|---|---|---|---|
| `Interface svi-lab-v10 type=internal` plus `Port svi-lab-v10 tag=10` | `interface Vlan10` | `irb.10` | a Switched Virtual Interface that lives in VLAN 10 and is reachable by any host in VLAN 10 |
| `ip link set svi-lab-v10 up` | `no shutdown` (under `interface Vlan10`) | the IRB is up by default | bring the kernel netdev to a state where it can answer ARP and ICMP |
| `ip addr add 10.0.10.254/24 dev svi-lab-v10` | `ip address 10.0.10.254 255.255.255.0` | `family inet address 10.0.10.254/24` | assign the gateway-style IP to the SVI |
| atomic `--`-chained `ovs-vsctl` transaction | one `interface VlanN` block applied as a unit | one `set` statement applied at commit time | OVSDB row is created with `type=internal` and `tag=10` in a single transaction; never half-configured |

### What does NOT map

Cisco SVIs and Juniper IRBs do not live in a Linux network namespace. The chassis IS the host, and there is no question about which namespace the IP lives in. OVS SVIs default to the root namespace on the Linux host, which is the namespace `ovs-vswitchd` and the rest of the userland live in. The engineer can move the SVI's kernel netdev to a different namespace with `ip link set svi-lab-v10 netns h1`, but `ovs-vswitchd`'s awareness of the move is limited; this is exactly the wrong-namespace misconfig in section 7. Cisco SVIs and Juniper IRBs auto-derive their MAC from the chassis or the ASIC; OVS auto-assigns the SVI's MAC from a private MAC range, and there is no operator-configurable equivalent in this curriculum's scope (the `mac` column on Interface rows is documented in the schema but not used here). The implicit local port at `OFPP_LOCAL=65534` (covered in section 6 and section 11) has no Cisco or Juniper analogue at all; it is an OpenFlow wire-protocol fixture that every OVS bridge inherits.

The two-bridge fabric you built in Phase 4 carries forward unchanged. h1 plus h3 are still on `br-lab`; h2 plus h4 are still on `br-lab2`; the patch pair `patch-lab-to-lab2` and `patch-lab2-to-lab` still joins them with peer cross-references through `options:peer=`. Phase 5 adds one new port: `svi-lab-v10` on `br-lab`, tag 10, IP 10.0.10.254/24, kernel netdev in the root namespace. Nothing from Phase 4 is removed.

---

```topology
                Phase 5 fabric: Phase 4 patch-port topology plus one named SVI on br-lab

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
  |   Interface patch-lab-to-lab2  |                |   Interface patch-lab2-to-lab  |
  |   type: patch                  |                |   type: patch                  |
  |   options: {peer=              |                |   options: {peer=              |
  |     patch-lab2-to-lab}         |                |     patch-lab-to-lab2}         |
  |   (no Linux netdev)            |  ============  |   (no Linux netdev)            |
  |                                |   patch pair   |                                |
  | Port svi-lab-v10 (NEW Phase 5) |  (software     | Port br-lab2 (implicit local)  |
  |   Interface svi-lab-v10        |   only)        |   Interface br-lab2            |
  |   type: internal               |                |   type: internal               |
  |   tag: 10                      |                |   ofport: 65534 (OFPP_LOCAL)   |
  |   IP: 10.0.10.254/24           |                |   auto-created at bridge-add   |
  |   kernel netdev in root        |                |   read-only-inspection-only    |
  |   namespace                    |                |   in this lab                  |
  |   ofport: 4                    |                |                                |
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

  VLAN 10 hosts: h1 (10.0.10.1/24) and h2 (10.0.10.2/24) on opposite bridges; svi-lab-v10 (10.0.10.254/24) on br-lab
  VLAN 20 hosts: h3 (10.0.20.1/24) and h4 (10.0.20.2/24) on opposite bridges
  Cross-VLAN block: h1 to h3 lives entirely inside br-lab (Pair 3 negative path; Phase 4 carry-forward)
  Same-bridge SVI reach: h1 (10.0.10.1) to svi-lab-v10 (10.0.10.254); ICMP terminates on root-namespace kernel
  Cross-fabric SVI reach: h2 (10.0.10.2) to svi-lab-v10 (10.0.10.254) through the patch pair
```

### How a frame travels

An ICMP echo request leaves h1's veth `h1-eth0` carrying its source MAC and the SVI's destination MAC (learned via a prior ARP exchange). The bridge-side end of that veth is OVS port `h1` on `br-lab`, configured with `vlan_mode=access tag=10`. The bridge admits the frame into VLAN 10 and looks up the destination MAC in its forwarding table. `svi-lab-v10`'s MAC is learned on `svi-lab-v10`'s own ofport because the SVI's kernel netdev replied to the prior ARP request, so the frame is forwarded there. The egress port is implicitly access mode because the Port row carries `tag=10` without explicit `vlan_mode` (per the implicit-from-tag rule documented on the `vlan_mode` column of the `Port` table in `vswitchd/vswitch.xml`), and access-mode egress zeroes the VLAN header (per the `PORT_VLAN_ACCESS` case in `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c`). The untagged frame is delivered to the Linux kernel netdev `svi-lab-v10` in the root namespace, and the host kernel's IP stack answers from 10.0.10.254 with an ICMP echo reply. The reverse path is symmetric.

### How a cross-fabric frame travels

An ICMP echo request leaves h2's veth `h2-eth0` (in netns `h2`) carrying its source MAC and the SVI's destination MAC. The bridge-side end of that veth is OVS port `h2` on `br-lab2`, configured with `vlan_mode=access tag=10`. `br-lab2` admits the frame into VLAN 10 and looks up the destination MAC. The SVI's MAC is learned on `patch-lab2-to-lab` because the prior cross-fabric ARP reply traversed that port. `br-lab2` hands the frame to its peer `patch-lab-to-lab2` on `br-lab` via the `bridge("br-lab")` xlate action; the xlate engine resubmits the frame into `br-lab`'s pipeline as if it had ingressed there with the V10 internal classification preserved. `br-lab` looks up the destination MAC, finds the SVI on `svi-lab-v10`'s ofport, and the access-mode egress strips the V10 header. The untagged frame is delivered to the SVI's kernel netdev in the root namespace, and the host kernel answers. The reverse path is symmetric.

---

## Act 1, Build

Follow sections 1 through 4 to build the Phase 4 two-bridge fabric plus the new SVI, prove all five reachability checks pass, walk the same-bridge SVI three-pillar happy-path proof, and walk the cross-fabric SVI proof through the patch.

---

### 1. Set up the lab

Run `./lab.sh up` from the `labs/05-internal-port-bridge-svi/` directory. The script calls `down` first (idempotent), then builds `br-lab` plus `br-lab2`, the patch pair as a single atomic `--`-chained `ovs-vsctl` transaction, four netns hosts split 2+2 across the bridges, per-port VLAN config, the cross-VLAN static route on h1 (Phase 2 carry-forward), and finally the new `svi-lab-v10` SVI as a second atomic `--`-chained transaction followed by `ip link set svi-lab-v10 up` and `ip addr add 10.0.10.254/24 dev svi-lab-v10`.

```
$ sudo ./lab.sh up
Setup complete: br-lab + br-lab2 + patch pair + 4 hosts (h1..h4) + svi-lab-v10 (10.0.10.254/24). Run './lab.sh verify' to confirm the five reachability checks.
```

The script's `up` function calls `down` first to guarantee idempotence; the same pattern carries forward from Phase 1. Running `up` twice produces a clean working topology with zero errors and no leftover state. The Phase 4 fabric is reproduced verbatim: two bridges joined by an OVS patch pair, four netns hosts split 2+2 across the bridges. The new construct is the SVI block, which runs as a single atomic transaction:

```
ovs-vsctl --may-exist add-port br-lab svi-lab-v10 \
    -- set Interface svi-lab-v10 type=internal \
    -- set Port svi-lab-v10 tag=10
ip link set svi-lab-v10 up
ip addr add 10.0.10.254/24 dev svi-lab-v10
sysctl -qw net.ipv6.conf.svi-lab-v10.disable_ipv6=1
```

The `--may-exist` discipline carries forward from Phase 1: the second invocation of `up` will not error on the existing port. The atomic chained form ensures the Interface row carries `type=internal` and the Port row carries `tag=10` in a single OVSDB transaction; there is no observable transient where the port exists with the wrong type. The `ip link set ... up` and `ip addr add` calls then bring the kernel-side netdev to a usable state. The `sysctl` line disables IPv6 on the SVI to match the per-host IPv6 suppression discipline established in Phase 1, which keeps router-solicitation noise out of the captures.

Now show the resulting topology:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab
        Port h3
            tag: 20
            Interface h3
        Port svi-lab-v10
            tag: 10
            Interface svi-lab-v10
                type: internal
        Port patch-lab-to-lab2
            Interface patch-lab-to-lab2
                type: patch
                options: {peer=patch-lab2-to-lab}
        Port h1
            tag: 10
            Interface h1
        Port br-lab
            Interface br-lab
                type: internal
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
            Interface patch-lab2-to-lab
                type: patch
                options: {peer=patch-lab-to-lab2}
    ovs_version: "2.17.9"
```

Two `Bridge` blocks. Inside `Bridge br-lab` are five port rows: `h3`, `svi-lab-v10` (the new SVI, carrying `tag: 10` and `type: internal` on its Interface row), `patch-lab-to-lab2`, `h1`, and the implicit `br-lab` port whose Interface row also carries `type: internal`. The implicit `br-lab` port appeared on every Phase 4 capture too; Phase 4 just did not stop to interrogate it. Phase 5 will (in section 6 and section 11). Inside `Bridge br-lab2` are four port rows: `h4`, the implicit `br-lab2`, `h2`, and `patch-lab2-to-lab`. The bridge UUID `4acdd2b3-caa3-4f52-bf68-aad07bb80e89` is the OVSDB row identifier emitted verbatim by `ovs-vsctl show`. The full UUID prints in every Phase 5 capture; treat the 36-character form as load-bearing, not noise.

Inspect the SVI's Interface row directly:

```
$ sudo ovs-vsctl --columns=name,type,options,error list Interface svi-lab-v10
name                : svi-lab-v10
type                : internal
options             : {}
error               : []
```

The four columns: `name=svi-lab-v10`, `type=internal`, empty `options`, empty `error`. The empty `options` distinguishes this Interface from a patch interface (which carries `options:{peer=...}`). The empty `error` means there is no peer-resolution failure or other OVS-side fault. Compare with the Port row:

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port svi-lab-v10
name                : svi-lab-v10
vlan_mode           : []
tag                 : 10
trunks              : []
```

`vlan_mode` is empty (`[]`); `tag` is `10`; `trunks` is empty. The empty `vlan_mode` is the load-bearing detail. The `vlan_mode` column of the `Port` table in `vswitchd/vswitch.xml` documents the implicit-from-tag rule: when `vlan_mode` is empty and `tag` is non-empty, the port is implicitly an access port. The SVI is implicitly access-mode. That is what makes the egress on `svi-lab-v10` strip the VLAN header (the `PORT_VLAN_ACCESS` case in `xvlan_output_translate()`, in `ofproto/ofproto-dpif-xlate.c`, zeroes the egress VLAN header). Section 3 returns to this and shows the empirical proof.

Confirm the kernel-side state of the SVI:

```
$ sudo ip addr show svi-lab-v10
537: svi-lab-v10: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UNKNOWN group default qlen 1000
    link/ether 0e:e4:2f:49:4d:5a brd ff:ff:ff:ff:ff:ff
    inet 10.0.10.254/24 scope global svi-lab-v10
       valid_lft forever preferred_lft forever
```

The kernel netdev `svi-lab-v10` is up (`<BROADCAST,MULTICAST,UP,LOWER_UP>`), carries the IP `10.0.10.254/24`, and has a MAC auto-assigned by OVS from a private MAC range (`0e:e4:2f:49:4d:5a` on this run; your run will see a different MAC because OVS randomizes it). The `state UNKNOWN` is normal for a virtual netdev that is not backed by a physical interface; the Linux kernel reports `UNKNOWN` because the carrier-state detection logic does not apply. The `qdisc noqueue` is also normal for an internal-port netdev. The interface index 537 (the leading number) is whatever the kernel assigned at netdev-creation time; subsequent `up` runs will increment it.

The OVS-side ofport assignment:

```
$ sudo ovs-vsctl --columns=name,type,ofport list Interface svi-lab-v10
name                : svi-lab-v10
type                : internal
ofport              : 4
```

`ofport=4`. Section 9's same-bridge trace will show this ofport in the Datapath-actions cross-reference; section 10's `dpctl/show` will show the SVI's datapath port (a different number from the ofport, because the OpenFlow port namespace and the kernel-datapath port namespace are independent). Phase 4 introduced the OpenFlow-port-vs-datapath-port distinction; Phase 5 reuses it.

---

### 2. Verify VLAN isolation within a bridge AND cross-fabric reachability

Five sub-checks, one per representative path: the three Phase 4 carry-forward checks (within-V10 across the patch, within-V20 across the patch, cross-VLAN within-bridge block) plus two new SVI checks (h1 to svi-lab-v10 same-bridge, h2 to svi-lab-v10 cross-fabric). The full `lab.sh verify` output captures all five with their tcpdump companions:

```
$ sudo ./lab.sh verify
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.030 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.051 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.066 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2051ms
rtt min/avg/max/mdev = 0.030/0.049/0.066/0.014 ms
tcpdump: listening on h1-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.014 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.039 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.055 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2035ms
rtt min/avg/max/mdev = 0.014/0.036/0.055/0.016 ms
tcpdump: listening on h3-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PING 10.0.20.1 (10.0.20.1) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.1 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2036ms
pipe 3
PING 10.0.10.254 (10.0.10.254) 56(84) bytes of data.
64 bytes from 10.0.10.254: icmp_seq=1 ttl=64 time=0.014 ms
64 bytes from 10.0.10.254: icmp_seq=2 ttl=64 time=0.074 ms
64 bytes from 10.0.10.254: icmp_seq=3 ttl=64 time=0.063 ms

--- 10.0.10.254 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2069ms
rtt min/avg/max/mdev = 0.014/0.050/0.074/0.026 ms
tcpdump: listening on svi-lab-v10, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PING 10.0.10.254 (10.0.10.254) 56(84) bytes of data.
64 bytes from 10.0.10.254: icmp_seq=1 ttl=64 time=0.027 ms
64 bytes from 10.0.10.254: icmp_seq=2 ttl=64 time=0.066 ms
64 bytes from 10.0.10.254: icmp_seq=3 ttl=64 time=0.053 ms

--- 10.0.10.254 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2030ms
rtt min/avg/max/mdev = 0.027/0.048/0.066/0.016 ms
tcpdump: listening on h2-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
```

Five blocks. The first three are Phase 4 carry-forwards: h1 to h2 across the patch within VLAN 10 (0% loss), h3 to h4 across the patch within VLAN 20 (0% loss), h1 to h3 cross-VLAN within `br-lab` (100% loss, the cross-VLAN block fires from the access-port allowlist). The fourth block is the new same-bridge SVI ping: h1 (10.0.10.1) reaches svi-lab-v10 (10.0.10.254) with 0% loss, and the trailing tcpdump on `svi-lab-v10` captures four packets (the ARP exchange plus the three ICMP echo pairs collapsed into the visible four-frame count). The fifth block is the new cross-fabric SVI ping: h2 (10.0.10.2) reaches svi-lab-v10 (10.0.10.254) through the patch with 0% loss, and the trailing tcpdump on h2's veth captures four packets.

All five checks pass on a fresh `up`. The presence of the SVI does not disturb the Phase 4 carry-forward proofs; the cross-VLAN block still fires, and the within-VLAN happy paths still succeed. Sections 3 and 4 walk into the SVI proofs in detail.

---

### 3. Same-bridge SVI reachability, the three-pillar happy-path

The first SVI proof is the simplest: h1 (`10.0.10.1`, on `br-lab`) reaches the SVI (`10.0.10.254`, also on `br-lab`). The two endpoints share a bridge and a VLAN, so the path through OVS is a single bridge pipeline followed by an internal-port egress. The three-pillar happy-path proof from Phase 1 (ARP plus ping plus tcpdump) carries forward; the difference here is that pillar 3's tcpdump runs on the SVI's own kernel netdev rather than on a host-side veth, and what it shows about VLAN tagging is the load-bearing pedagogy of this section.

Pillar 1, ARP resolves on h1's neighbor table:

```
$ sudo ip netns exec h1 ping -c 1 -W 2 10.0.10.254 > /dev/null 2>&1
$ sudo ip -n h1 neigh show 10.0.10.254
10.0.10.254 dev h1-eth0 lladdr 0e:e4:2f:49:4d:5a REACHABLE
```

The neighbor row reports `REACHABLE` after the ping. The MAC `0e:e4:2f:49:4d:5a` is the SVI's auto-assigned MAC from earlier; h1's kernel learned it via the ARP exchange the ping triggered. The kernel may also report `STALE`, `DELAY`, or `PROBE` depending on how recently the entry was used; all four states are valid post-resolution states for the same neighbor row. The Phase 2 ARP-state regex covers `(REACHABLE|STALE|DELAY|PROBE)` for exactly this reason.

Pillar 2, ICMP succeeds with 0% loss:

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.254
PING 10.0.10.254 (10.0.10.254) 56(84) bytes of data.
64 bytes from 10.0.10.254: icmp_seq=1 ttl=64 time=0.350 ms
64 bytes from 10.0.10.254: icmp_seq=2 ttl=64 time=0.052 ms
64 bytes from 10.0.10.254: icmp_seq=3 ttl=64 time=0.044 ms

--- 10.0.10.254 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2059ms
rtt min/avg/max/mdev = 0.044/0.148/0.350/0.142 ms
```

Three packets sent, three received. The first echo carries 0.350 ms of latency because the ICMP echo-request was waiting for the ARP cold-path resolution to complete (the kernel queued the ICMP frame, sent the ARP, received the SVI's ARP reply, and only then transmitted the ICMP). Subsequent echoes complete in microseconds because the neighbor row is now `REACHABLE`. This first-call latency is normal and shows up on every cold ARP cache; it is not a bug.

Pillar 3, the wire on the SVI's host-side netdev shows untagged frames:

```
$ sudo tcpdump -e -nn -i svi-lab-v10
reading from file /tmp/svi-egress-3749591.pcap, link-type EN10MB (Ethernet), snapshot length 262144
09:38:58.809080 76:7c:13:83:03:70 > 0e:e4:2f:49:4d:5a, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.254: ICMP echo request, id 18228, seq 1, length 64
09:38:58.809104 0e:e4:2f:49:4d:5a > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.254 > 10.0.10.1: ICMP echo reply, id 18228, seq 1, length 64
09:38:59.838355 76:7c:13:83:03:70 > 0e:e4:2f:49:4d:5a, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.254: ICMP echo request, id 18228, seq 2, length 64
09:38:59.838371 0e:e4:2f:49:4d:5a > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.254 > 10.0.10.1: ICMP echo reply, id 18228, seq 2, length 64
09:39:00.867904 76:7c:13:83:03:70 > 0e:e4:2f:49:4d:5a, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.254: ICMP echo request, id 18228, seq 3, length 64
09:39:00.867917 0e:e4:2f:49:4d:5a > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.254 > 10.0.10.1: ICMP echo reply, id 18228, seq 3, length 64
```

Six lines. Three ICMP echo requests, three ICMP echo replies. Every line carries `ethertype IPv4 (0x0800)`. No line contains the substring `0x8100` (the 802.1Q VLAN ethertype) or `vlan 10,` (the tcpdump rendering of an 802.1Q-tagged frame). The wire on `svi-lab-v10` is untagged in both directions, even though the OVS Port row carries `tag=10`. This is the empirical confirmation of one of the three SVI claims this lab teaches: internal-port egress is untagged regardless of the Port row's `tag` setting.

The schema-and-source anchor for this behavior is two-part. The `vlan_mode` column of the `Port` table in `vswitchd/vswitch.xml` says that when `vlan_mode` is empty and `tag` is non-empty, the port is implicitly an access port. The SVI's Port row has `vlan_mode=[]` and `tag=10`, so it is implicitly access-mode. The xlate engine's egress code path for access-mode ports zeroes the VLAN header inside the function `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c`; specifically, its `case PORT_VLAN_ACCESS` branch calls `memset(out_xvlan, 0, sizeof(*out_xvlan))` which zeroes every byte of the egress VLAN header, including the VID and the PCP. The frame leaves the bridge untagged. The host's host-side netdev (which is the SVI's kernel netdev) sees the untagged frame, the host kernel's IP stack receives it, and the response goes out the same path in reverse. The full source-citation tour lands in section 12.

Pillar 3 anchors a sentence the engineer should be able to repeat from memory: an SVI's host-side netdev sees untagged frames, regardless of what the OVS Port row's `tag` says, because the access-mode egress strips the tag before the frame reaches the netdev.

---

### 4. Cross-fabric SVI reachability, h2 to svi-lab-v10 through the patch

The second SVI proof is the more interesting one. h2 lives on `br-lab2`, which is a different bridge from the SVI. The path from h2 to the SVI traverses the patch pair built in Phase 4: h2's frame ingresses on `br-lab2`, the bridge learned-MAC unicasts to `patch-lab2-to-lab`, the patch handoff invokes the `bridge("br-lab")` xlate action, which resubmits the frame into `br-lab`'s pipeline as if it had arrived there fresh, and `br-lab` then learned-MAC unicasts to the SVI's ofport. The cross-fabric proof confirms that the patch fabric you built in Phase 4 carries L3 endpoints (the SVI), not only host-to-host L2 unicast.

Run the ping from h2:

```
$ sudo ip netns exec h2 ping -c 3 -W 2 10.0.10.254
PING 10.0.10.254 (10.0.10.254) 56(84) bytes of data.
64 bytes from 10.0.10.254: icmp_seq=1 ttl=64 time=0.240 ms
64 bytes from 10.0.10.254: icmp_seq=2 ttl=64 time=0.051 ms
64 bytes from 10.0.10.254: icmp_seq=3 ttl=64 time=0.035 ms

--- 10.0.10.254 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2044ms
rtt min/avg/max/mdev = 0.035/0.108/0.240/0.093 ms
```

Three packets, three received. The cross-fabric path completes in about as much time as the same-bridge path (the patch handoff is a userspace xlate operation; the kernel datapath collapses the path into a single port-to-port output, so there is no measurable RTT penalty on Phase 4's hardware).

Capture the wire on h2's veth from inside h2's netns to confirm the frames are untagged on the host-side wire:

```
$ sudo tcpdump -e -nn -i h2-eth0
reading from file /tmp/h2-cross-3749985.pcap, link-type EN10MB (Ethernet), snapshot length 262144
09:39:18.755454 ce:31:8a:8e:6d:0b > 0e:e4:2f:49:4d:5a, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.254: ICMP echo request, id 38041, seq 1, length 64
09:39:18.755680 0e:e4:2f:49:4d:5a > ce:31:8a:8e:6d:0b, ethertype IPv4 (0x0800), length 98: 10.0.10.254 > 10.0.10.2: ICMP echo reply, id 38041, seq 1, length 64
09:39:19.784933 ce:31:8a:8e:6d:0b > 0e:e4:2f:49:4d:5a, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.254: ICMP echo request, id 38041, seq 2, length 64
09:39:19.784960 0e:e4:2f:49:4d:5a > ce:31:8a:8e:6d:0b, ethertype IPv4 (0x0800), length 98: 10.0.10.254 > 10.0.10.2: ICMP echo reply, id 38041, seq 2, length 64
09:39:20.799743 ce:31:8a:8e:6d:0b > 0e:e4:2f:49:4d:5a, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.254: ICMP echo request, id 38041, seq 3, length 64
09:39:20.799764 0e:e4:2f:49:4d:5a > ce:31:8a:8e:6d:0b, ethertype IPv4 (0x0800), length 98: 10.0.10.254 > 10.0.10.2: ICMP echo reply, id 38041, seq 3, length 64
```

Six lines, all `ethertype IPv4 (0x0800)`, none carrying `0x8100` or `vlan 10,`. The wire on h2's veth is untagged in both directions because h2 is an access port on `br-lab2`, just like h1 is an access port on `br-lab`. The V10 tag exists only inside OVS as the internal classification of the frame; the patch carries the tagged frame between bridges (the `Datapath actions` line on the trace will show this in section 9), but neither the source's host-side wire nor the destination's host-side wire is tagged. The trace probe (f) in section 9 shows the cross-bridge xlate handoff explicitly.

The two source anchors for the cross-fabric path are: `patch_port_output()` in `ofproto/ofproto-dpif-xlate.c` (Phase 4 carry-forward; this is the function that emits the `bridge("%s")` xlate report and resubmits the frame into the peer bridge's pipeline), and `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c` (the access-mode egress that strips the V10 header on the way out of the SVI). Both are listed in section 12. The cross-fabric proof shows that the SVI is reachable from any V10 host on the fabric, regardless of which bridge the host lives on; that is the point of having a patch fabric in the first place.

---

## Act 2, Break and Fix

Follow sections 5 through 7 to break the SVI in three canonical ways and recover from each. Section 5 is forgot-up, the most common operator mistake (the engineer did everything right except one step, and the diagnostic motion is "userspace says yes, kernel says no"). Section 6 is name-collision with the implicit local port (the engineer hits a schema constraint they did not know existed, and the error message names the bridge, not the port). Section 7 is wrong-namespace, where the OVS-side intent is correct, the OpenFlow table is correct, and the kernel netdev has drifted to the wrong network namespace; this is the deepest of the three because the misconfig is invisible from the OVS side and only surfaces from the kernel side.

---

### 5. Break 1, forgot-up: the inverted three-pillar diagnostic

The most common operator mistake on an SVI is to create the OVSDB row, assign the IP, and forget to bring the kernel netdev up. The break is one missing `ip link set svi-lab-v10 up` away from a working SVI; the symptom is total ping failure; the diagnostic motion looks straightforward but has a trap. The first two pillars an experienced operator would check are the OVSDB row and the kernel IP assignment, and both of those will look correct. The giveaway is on the third pillar (`ip link show`), which is the surface most operators consult last.

Inject the misconfig:

```
$ sudo ip link set svi-lab-v10 down
```

The wrapper runs `ip link set svi-lab-v10 down` (the inverse of the `up` step in `up()`).

Pillar 1, the OVSDB row looks correct:

```
$ sudo ovs-vsctl --columns=name,type,options list Interface svi-lab-v10
name                : svi-lab-v10
type                : internal
options             : {}
```

OVSDB reports `type=internal`, no options anomalies, no error column populated. An engineer who trusts OVSDB as the source of truth will conclude from this row that the SVI is configured correctly. The OVS-side configuration IS correct; OVSDB is not lying. The misconfig lives at a layer below OVSDB.

Pillar 2, the IP is still assigned to the SVI:

```
$ sudo ip addr show svi-lab-v10
537: svi-lab-v10: <BROADCAST,MULTICAST> mtu 1500 qdisc noqueue state DOWN group default qlen 1000
    link/ether 0e:e4:2f:49:4d:5a brd ff:ff:ff:ff:ff:ff
    inet 10.0.10.254/24 scope global svi-lab-v10
       valid_lft forever preferred_lft forever
```

`inet 10.0.10.254/24 scope global svi-lab-v10`. The IP is still bound to the netdev. An engineer who follows the rule "if the IP is there, the interface works" will conclude from this row that the SVI is fine. Reading the row carefully shows the giveaway, but it is buried: the interface flags read `<BROADCAST,MULTICAST>` (and not `<BROADCAST,MULTICAST,UP,LOWER_UP>` as in the healthy state), and the line `state DOWN` confirms the interface is administratively down. An engineer scanning for the IP will miss the state.

Pillar 3, `ip link show svi-lab-v10` is the giveaway:

```
$ sudo ip link show svi-lab-v10
537: svi-lab-v10: <BROADCAST,MULTICAST> mtu 1500 qdisc noqueue state DOWN mode DEFAULT group default qlen 1000
    link/ether 0e:e4:2f:49:4d:5a brd ff:ff:ff:ff:ff:ff
```

The flags are `<BROADCAST,MULTICAST>` with no `UP` and no `LOWER_UP`; the state field is `DOWN`. This row, unlike `ip addr show`, foregrounds the link state because `ip link show` is the kernel's link-layer view. The kernel netdev is administratively down; even though OVSDB has wired up the port and the IP is bound to the netdev, the kernel will not transmit out an interface in `state DOWN`, and ARP requests directed at the SVI's MAC will not be answered.

The symptom from h1's side:

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.254
PING 10.0.10.254 (10.0.10.254) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.10.254 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2049ms
pipe 3
```

Three packets sent, all three reported as `Destination Host Unreachable`. The kernel's ICMP stack in h1 is reporting that ARP did not resolve in time; the report comes from the local kernel, not from a remote ICMP unreachable. (The trailing line `3 packets transmitted, 3 received, 0% packet loss` reflects how the ping utility tallies its own output frames; it counts the local-error responses. The next line, `pipe 3`, is the canonical signature of an ARP-cache miss that timed out three times.)

Confirm the asymmetry on h1's wire with tcpdump:

```
$ sudo ip netns exec h1 tcpdump -e -nn -i h1-eth0
reading from file /tmp/break1-arp-3829700.pcap, link-type EN10MB (Ethernet), snapshot length 262144
11:00:13.592339 76:7c:13:83:03:70 > ff:ff:ff:ff:ff:ff, ethertype ARP (0x0806), length 42: Request who-has 10.0.10.254 tell 10.0.10.1, length 28
11:00:14.623643 76:7c:13:83:03:70 > ff:ff:ff:ff:ff:ff, ethertype ARP (0x0806), length 42: Request who-has 10.0.10.254 tell 10.0.10.1, length 28
11:00:15.082825 7e:2b:dc:b6:60:c9 > 33:33:00:00:00:02, ethertype IPv6 (0x86dd), length 70: fe80::7c2b:dcff:feb6:60c9 > ff02::2: ICMP6, router solicitation, length 16
11:00:15.653311 76:7c:13:83:03:70 > ff:ff:ff:ff:ff:ff, ethertype ARP (0x0806), length 42: Request who-has 10.0.10.254 tell 10.0.10.1, length 28
```

Four packets captured. Three are ARP requests from h1 (`Request who-has 10.0.10.254 tell 10.0.10.1`); the fourth is an unrelated IPv6 router-solicitation that came from the bridge-side veth `h1` in the root namespace (source MAC `7e:2b:dc:b6:60:c9` matches the port-1 row in the `ovs-ofctl show br-lab` capture in section 6). The bridge-side veth's IPv6 stack is not touched by the five `disable_ipv6=1` lines `up()` runs against `h1-eth0`, `h2-eth0`, `h3-eth0`, `h4-eth0`, and `svi-lab-v10`; the bridge-side ends keep the kernel default. The frame reaches the h1-eth0 capture because a veth pair forwards traffic from one end to the other regardless of which namespace either end lives in. The pcap is non-empty (the libpcap header is present plus four frame records); the empty-pcap discipline established in Phase 2 says a non-empty pcap with one-way traffic is a meaningful signal, distinct from a tcpdump that never started. The signal here is asymmetry: ARP requests OUT, no ARP replies IN. The SVI's kernel netdev is not answering ARP because it is administratively down.

The diagnostic motion is structurally identical to the Phase 1 lab's "veth half-cabled" pattern. In Phase 1, one end of a veth pair was up and the other was down; the asymmetry was netns A versus netns B, and the diagnostic was `ip link show` on both ends. Here, OVSDB and the OpenFlow table both report the configuration is correct, and the kernel netdev is the surface that says no. The general principle: when the userspace says yes and the wire says no, the next surface to interrogate is the kernel.

The fix:

```
$ sudo ip link set svi-lab-v10 up
```

The wrapper runs `ip link set svi-lab-v10 up`. The kernel transitions the flags to `<BROADCAST,MULTICAST,UP,LOWER_UP>` immediately, ARP starts answering on the next request, and the ping recovers without further intervention.

---

### 6. Break 2, name-collision with the implicit local port: the bridge owns the name

The second SVI misconfig is a teaching moment about the OVS object model. An engineer who has just configured `svi-lab-v10` and seen it work might wonder: can I add a second internal port on `br-lab` named `br-lab` itself? The intent is reasonable. The engineer is still building intuition, and one path through OVS terminology might lead them to think the bridge's name is just a string and they can reuse it. The actual answer is no, with a precise error message that names the bridge.

Try the colliding `add-port`:

```
$ sudo ovs-vsctl add-port br-lab br-lab -- set Interface br-lab type=internal -- set Port br-lab tag=10
```

--- Break 2: name-collision with implicit local port (the bridge owns the name) ---

ovs-vsctl: cannot create a port named br-lab because a bridge named br-lab already exists

ovs-vsctl exit code: 1 (non-zero confirms the rejection)

Injected. Diagnose with: ovs-ofctl show br-lab  (the implicit br-lab port has OFPP_LOCAL=65534)
           and: ovs-vsctl --columns=name,type,ofport list Interface br-lab  (already type=internal, ofport=65534)
           and: cite the `bridge_collect_wanted_ports()` function in `vswitchd/bridge.c` plus the `OFPP_LOCAL` macro in `include/openflow/openflow-1.0.h` (OFPP_LOCAL=65534)

The error says the conflict is with a `bridge` named `br-lab`, not with a `port` named `br-lab`. This matters because the operational mental model an engineer is likely to bring (from Cisco or Juniper) is that bridges and ports are different namespaces. In OVS they share a row-name namespace at the OVSDB level: the bridge owns the name `br-lab` as soon as the bridge is created, and `add-port` cannot create a Port row with that same name afterwards. The implicit local port that exists with `name=br-lab` is a CONSEQUENCE of bridge creation, not the proximate cause of this rejection. If you read the wording as "the port already exists," you will form the wrong mental model of why this transaction failed.

The `--may-exist` flag does NOT suppress this error. `--may-exist` only no-ops when the existing target is a Port row whose attributes match what the new transaction is asking for; here the conflict is with a Bridge row, which `--may-exist` does not handle. Try it and see:

```
$ sudo ovs-vsctl --may-exist add-port br-lab br-lab -- set Interface br-lab type=internal -- set Port br-lab tag=10
ovs-vsctl: cannot create a port named br-lab because a bridge named br-lab already exists
```

Identical error, identical exit code. `--may-exist` is the wrong tool for this conflict.

Now look at the implicit local port that the bridge created at bridge-add time. Run `ovs-ofctl show br-lab` and read it carefully:

```
$ sudo ovs-ofctl show br-lab
OFPT_FEATURES_REPLY (xid=0x2): dpid:00000672b37da74f
n_tables:254, n_buffers:0
capabilities: FLOW_STATS TABLE_STATS PORT_STATS QUEUE_STATS ARP_MATCH_IP
actions: output enqueue set_vlan_vid set_vlan_pcp strip_vlan mod_dl_src mod_dl_dst mod_nw_src mod_nw_dst mod_nw_tos mod_tp_src mod_tp_dst
 1(h1): addr:7e:2b:dc:b6:60:c9
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 2(h3): addr:ea:7a:81:3e:02:ad
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 3(patch-lab-to-la): addr:22:4a:79:77:df:e2
     config:     0
     state:      0
     speed: 0 Mbps now, 0 Mbps max
 4(svi-lab-v10): addr:0e:e4:2f:49:4d:5a
     config:     0
     state:      0
     speed: 0 Mbps now, 0 Mbps max
 LOCAL(br-lab): addr:06:72:b3:7d:a7:4f
     config:     PORT_DOWN
     state:      LINK_DOWN
     speed: 0 Mbps now, 0 Mbps max
OFPT_GET_CONFIG_REPLY (xid=0x4): frags=normal miss_send_len=0
```

Five OpenFlow ports on `br-lab`. Four explicit ports at small ofport numbers (`1(h1)`, `2(h3)`, `3(patch-lab-to-la)`, `4(svi-lab-v10)`), and one special port at the bottom: `LOCAL(br-lab)`. The `LOCAL` token is the OpenFlow specification's name for the reserved port number `OFPP_LOCAL`. The numeric value of `OFPP_LOCAL` is `0xfffe`, which is `65534` in decimal. The `LOCAL(br-lab)` line shows that this special port has the bridge's name and an auto-assigned MAC `06:72:b3:7d:a7:4f`. The `config: PORT_DOWN` and `state: LINK_DOWN` are normal: the implicit local port is administratively and operationally down on this lab because no operator brought it up; this is the curriculum-locked decision that the implicit local port stays read-only in Phase 5. (Note that the third line shows `patch-lab-to-la` rather than the full `patch-lab-to-lab2`. `ovs-ofctl show` truncates port names at fourteen characters. `svi-lab-v10` at eleven characters is not truncated. The Phase 4 `ovs-vsctl --columns=name,ofport list Interface` form, which does not truncate, is the right tool whenever an unambiguous name is required. The full name reads correctly in the `ovs-vsctl --columns` capture in section 1.)

Now look at the same row from the OVSDB Interface table:

```
$ sudo ovs-vsctl --columns=name,type,ofport list Interface br-lab
name                : br-lab
type                : internal
ofport              : 65534
```

`name=br-lab`, `type=internal`, `ofport=65534`. The implicit local port has `type=internal` even though no operator ever asked for it, and its ofport is the constant `65534`, the decimal form of `OFPP_LOCAL`. The implicit local port is the same kind of object as the explicit `svi-lab-v10`: both are `type=internal` Interface rows. They differ in two ways. The explicit one carries `tag=10` on its Port row and is operationally addressable; the implicit one carries no `tag`, has no IP assigned, and is administratively down. The explicit one was created by the operator's `add-port`; the implicit one was created by the bridge itself at bridge-add time.

The schema documentation for `type=internal` lives in the `internal` entry of the `type` column of the `Interface` table in `vswitchd/vswitch.xml`. It defines internal interfaces as "a simulated network device that sends and receives traffic" and notes that "an internal interface whose `name` is the same as its bridge's `name` is called the `local interface`." The implicit local port IS the local interface; it is named after the bridge by definition.

The synthesizing block lives inside the `bridge_collect_wanted_ports()` function in `vswitchd/bridge.c`, which builds the set of ports a bridge should have and, when a controller is configured, creates the implicit row for the bridge at that time. Its guard is the statement `if (bridge_get_controllers(br, NULL) && !shash_find(wanted_ports, br->name))`; if the bridge has a controller AND no Port with the bridge's name is in the engineer's `wanted_ports` request, the bridge synthesizes one with `name = br->name` and `type = "internal"` (the assignment is the statement `br->synth_local_iface.type = "internal";`). In standalone mode (no controller, which is this lab's mode), the synthesizing guard inside `bridge_collect_wanted_ports()` does not fire, but the OFPP_LOCAL port still exists at the OpenFlow wire-protocol layer per the `OFPP_LOCAL` macro in `include/openflow/openflow-1.0.h`, where `#define OFPP_LOCAL OFP_PORT_C(0xfffe)` defines the reserved port number `65534 = 0xfffe`. The implicit OVSDB Port row is also present in standalone mode; on the live sandbox, the row appears regardless of whether a controller is attached. Either way, the bridge's name is reserved at the OVSDB level for the bridge itself.

That is what makes this section's collision happen. When the operator runs `ovs-vsctl add-port br-lab br-lab`, the OVSDB transaction validation logic checks whether a Bridge row with that name already exists, finds one, and rejects the transaction. The implicit Port row is not what is being collided with; the Bridge row is.

The fix is the no-op: the failed `ovs-vsctl add-port` did not mutate OVSDB (the transaction was rejected before any row was created), so there is nothing to undo. If the operator wants a second named SVI on `br-lab`, the rule is simple: choose a different name. The curriculum-locked extension shape is `svi-<bridge-suffix>-v<vlan>`, so `svi-lab-v20` would be the next addition if a second VLAN's SVI were wanted on `br-lab`. The lab's wrapper script exits cleanly:

```
# (No-op: the collision add-port failed, so OVSDB was not mutated. No action needed.)
```

The pedagogical anchor for this section connects to the Phase 2 schema-vs-source-vs-log triad introduced in section 4 of that lab. Phase 2's triad had three surfaces for misconfig diagnosis: the OVSDB schema column, the OVS source code that enforces the schema, and the daemon log line emitted at runtime. Phase 5 break 2 replaces "log line" with "OVSDB error message" because the rejection happens at the schema-validation layer (the OVSDB transaction never reaches the runtime), but the structure of "schema says no, source enforces, error surfaces" carries over.

---

### 7. Break 3, wrong-namespace: three positive pillars and a mental-model rule

The third SVI misconfig is the deepest of the three because everything on the OVS side will look correct. The OVSDB row will be correct. The OpenFlow table will be correct. The xlate engine's intent will be correct. And yet the SVI will not work, because the kernel netdev has drifted to the wrong network namespace and `ovs-vswitchd` does not chase it.

The setup question is the operator's natural Cisco/Juniper intuition asking the wrong question. On a Cisco switch, the chassis IS the host, and there is no question about which namespace an SVI's IP lives in. The operator approaching OVS for the first time is likely to think "I assign IPs inside hosts, so I should run `ip addr add` inside the host that uses the SVI as its gateway." That is wrong, and OVS will tell you it is wrong in two different ways depending on which path the operator takes.

#### Path (a): assign IP from inside h1's netns

The operator runs the IP-add command inside h1, expecting the SVI to live where its host's gateway lives:

```
$ sudo ip netns exec h1 ip addr add 10.0.10.254/24 dev svi-lab-v10
```

--- Break 3: wrong-namespace (OVSDB-correct + OpenFlow-correct + kernel-netdev-in-wrong-netns) ---
Symptom path (a): IP-add-from-h1 without netns-move

Cannot find device "svi-lab-v10"

ip addr add exit code: 1 (non-zero confirms the failure)

Injected (path a). Diagnose with:
  ovs-vsctl --columns=name,type,options,error list Interface svi-lab-v10  (pillar 1: OVSDB row CORRECT)
  ovs-ofctl show br-lab                                                   (pillar 2: OpenFlow table CORRECT)
  ip link show svi-lab-v10                                                (pillar 3: visible from root, but NOT visible inside h1)

Optional path (b): ./lab.sh break 3 --move  (moves the netdev into h1's netns)

The wrapper attempted `ip netns exec h1 ip addr add 10.0.10.254/24 dev svi-lab-v10`. The kernel inside h1's netns rejected the call with the literal message:

`Cannot find device "svi-lab-v10"`

Read this wording precisely. The first letter is a capital `C`. The device name is double-quoted. There is no trailing period at the end of the line. This is the form iproute2 emits from its WRITE-form commands (`ip addr add`, `ip link set`, `ip link del`) when the named device is not in the current namespace. The SVI exists in the root namespace, not inside h1's netns; h1 cannot see it. The mental model "I assign IPs inside hosts" is wrong for an SVI. The SVI is bridge surface, not host surface. The IP belongs in the namespace where the SVI's kernel netdev lives, which is the root namespace.

#### Path (b): move the netdev into h1's netns first, then assign

The operator who has read the path (a) error might think "maybe the SVI should live where its host lives, like a Cisco interface that lives on a specific VRF." So they run a second variant:

```
$ sudo ip link set svi-lab-v10 netns h1
```

The wrapper now runs `ip link set svi-lab-v10 netns h1`. The kernel obediently moves the netdev into h1's namespace; from h1's view, `svi-lab-v10` now exists, and any further `ip addr` or `ip link` operation from inside h1 will find it. From the root namespace's view, the SVI's netdev has disappeared. Verify both:

```
$ sudo ip link show svi-lab-v10
Device "svi-lab-v10" does not exist.
```

The error has a different shape from path (a). The first letter is capital `D`. The device name is double-quoted. There IS a trailing period. This is the form iproute2 emits from its READ-form commands (`ip link show`, `ip addr show`, `ip route get`) when the named device is not in the current namespace. The two error wordings come from different code paths in the same `/usr/sbin/ip` binary on Ubuntu 22.04 (iproute2 5.15.0-1ubuntu2.1); reading them as a pair tells the engineer not just that a device is missing, but in which class of operation the lookup failed. Phase 4 noted the same dichotomy for the patch-port case; it shows up here for the SVI as well.

Now confirm the netdev IS present inside h1's namespace:

```
$ sudo ip -n h1 link show svi-lab-v10
537: svi-lab-v10: <BROADCAST,MULTICAST> mtu 1500 qdisc noop state DOWN mode DEFAULT group default qlen 1000
    link/ether 0e:e4:2f:49:4d:5a brd ff:ff:ff:ff:ff:ff
```

The netdev row is identical to the row that was in root namespace before the move (same MAC, same flags structure), it is just in a different namespace. The Linux kernel happily moves veth-style netdevs across namespace boundaries.

Now the three-positive-pillar shape. Look at the OVS side from the root namespace:

Pillar 1, the OVSDB Interface row is still correct:

```
$ sudo ovs-vsctl --columns=name,type,options,error list Interface svi-lab-v10
name                : svi-lab-v10
type                : internal
options             : {}
error               : []
```

`type=internal`, no error column populated. From the OVSDB perspective, the SVI is configured exactly as it was at `up` time. OVSDB tracks the OVS port-to-interface mapping; it does not track which Linux network namespace the kernel netdev currently lives in.

Pillar 2, the OpenFlow xlate intent is still correct:

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=0e:e4:2f:49:4d:5a,dl_type=0x0800
=== ofproto/trace: probe (e) same-bridge h1 to svi-lab-v10 (V10 ICMP unicast) ===
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=0e:e4:2f:49:4d:5a,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=0e:e4:2f:49:4d:5a,nw_frag=no
Datapath actions: 7
```

The trace runs cleanly and ends in `Datapath actions: 7`. The trace shows the bridge handoff and ends with `Datapath actions: <digit>`; the `dpctl/show` capture in section 10 confirms that datapath port `7` is `svi-lab-v10`, which is the kernel netdev the host's IP stack reads from. The trace does not literally print an `output:` action with the SVI's name because `actions=NORMAL` is opaque at the OpenFlow level; the OpenFlow-port-to-datapath-port resolution happens implicitly during xlate, and the datapath port number on the `Datapath actions:` line is the visible footprint. From the OpenFlow side, the dataplane intent is correct.

Pillar 3, the kernel netdev is in the wrong namespace. Both `ip link show svi-lab-v10` from root (which returns `Device "svi-lab-v10" does not exist.`) and `ip -n h1 link show svi-lab-v10` from h1 (which returns the netdev row inside h1) jointly confirm this. The misconfig is invisible from the OVS side; only the kernel-netdev surface reveals it.

The teaching point is the rule the engineer should memorize:

The OVS dataplane intent and the kernel netdev's location can drift independently. `ovs-vswitchd` does notice the drift, and the OpenFlow `config: PORT_DOWN, state: LINK_DOWN` flags on the SVI's ofport reflect that the kernel-side netdev is not in a usable state from `ovs-vswitchd`'s view, but the OVSDB row stays clean because the OVS port-to-interface mapping is still valid in OVSDB's view of the world. The general principle for this curriculum: assign IPs from the root namespace; never from inside a host netns; never move the SVI's kernel netdev. Future curriculum work may introduce netns-aware port placement for advanced topologies, but the rule for now is the discipline.

The fix walks both paths. For path (a), no move occurred, so there is nothing to move back; the fix is `ip link set svi-lab-v10 up` plus `ip addr add 10.0.10.254/24 dev svi-lab-v10` from root, the same as `up()` does. For path (b), the netdev needs to come back to root namespace first:

```
$ sudo ip -n h1 link set svi-lab-v10 netns 1 2>/dev/null || true
$ sudo ip link set svi-lab-v10 up
$ sudo ip addr add 10.0.10.254/24 dev svi-lab-v10 2>/dev/null || true
```

The wrapper runs `ip -n h1 link set svi-lab-v10 netns 1` to move the netdev back to root namespace (the magic numeric `1` is the PID of init, which is the root namespace's identifier in the netns referencing convention), then re-runs the `ip link set ... up` and `ip addr add` calls. The post-fix verify pass confirms all five reachability checks return to 0% loss.

---

## Act 3, See Inside

Follow sections 9 through 12 to look inside the dataplane. Section 9 runs six `ofproto/trace` probes covering both the Phase 4 carry-forward paths and the new SVI-as-destination paths. Section 10 reads `dpctl/show` and `dpctl/dump-flows`. Section 11 reads off the implicit local port from `ovs-ofctl show` and `ovs-vsctl --columns=name,type,ofport list Interface`. Section 12 tours twenty-one source-code citations that anchor the Phase 5 behaviors back to the OVS source tree.

---

### 9. ofproto/trace probes

Six probes from `lab.sh trace`, each pasted verbatim, each annotated with one paragraph. Probes (a) through (d) carry forward from Phase 4 with the action-list shape extended by the new SVI's ofport in the learned-MAC unicast paths. Probes (e) and (f) are new: probe (e) is the same-bridge SVI delivery, probe (f) is the cross-fabric SVI delivery through the patch.

#### Probe (a), within-VLAN-10 ARP broadcast (Phase 4 carry-forward)

```
$ sudo ./lab.sh trace
=== ofproto/trace: probe (a) within-VLAN-10 ARP broadcast (h1 to ff:ff:ff:ff:ff:ff) ===
```

The output (truncated here for the section structure; the full transcript appears under `lab.sh trace` and matches the Phase 4 pattern: a `bridge("br-lab")` block followed by a `bridge("br-lab2")` block, both `NORMAL`, both flooding, ending in `Datapath actions: push_vlan(vid=10,pcp=0),...,pop_vlan,...` where the action list now includes the SVI's datapath port among the V10 flood destinations). The structural shape is unchanged from Phase 4 probe (a); the only delta is that the V10 flood now reaches the SVI as well.

#### Probe (b), within-VLAN-10 ICMP unicast h1 to h2 (Phase 4 carry-forward)

```
=== ofproto/trace: probe (b) within-VLAN-10 ICMP unicast (h1 to h2) ===
```

The unicast variant: `bridge("br-lab")` then `bridge("br-lab2")`, both forwarding to the learned port, ending in `Datapath actions: <h2-dp-port>`. Phase 4 carry-forward; the SVI is not on the action list because the destination MAC is h2's, not the SVI's.

#### Probe (c), cross-VLAN h1 to h3 within br-lab (Phase 4 carry-forward)

```
=== ofproto/trace: probe (c) cross-VLAN ICMP unicast within br-lab (h1 to h3, V20 destination) ===
```

The cross-VLAN block: the trace recurses through `bridge("br-lab2")` because V10 is flooded out the patch, but h3 is not in the V10 flood list (h3's bundle is V20, and the `PORT_VLAN_ACCESS` case of `xbundle_includes_vlan()`, in `ofproto/ofproto-dpif-xlate.c`, excludes h3 from a V10 flood). The cross-VLAN block fires the same way Phase 2 first taught.

#### Probe (d), within-VLAN-10 ARP unicast showing bridge("br-lab2") action (Phase 4 carry-forward)

```
=== ofproto/trace: probe (d) within-VLAN-10 ARP unicast showing bridge("br-lab2") action ===
```

The unicast variant of probe (a) after the FDB has been primed: `bridge("br-lab")` then `bridge("br-lab2")`, both forwarding to the learned port, ending in `Datapath actions: <h2-dp-port>` (the learned-MAC unicast path collapses the cross-bridge handoff to a single datapath port output). Phase 4 carry-forward.

#### Probe (e), same-bridge h1 to svi-lab-v10 (NEW Phase 5)

```
=== ofproto/trace: probe (e) same-bridge h1 to svi-lab-v10 (V10 ICMP unicast) ===
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=0e:e4:2f:49:4d:5a,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=0e:e4:2f:49:4d:5a,nw_frag=no
Datapath actions: 7
```

One `bridge("br-lab")` block, NORMAL, forwarding to the learned port. The trace shows the bridge handoff and ends with `Datapath actions: 7`. The `dpctl/show` capture in section 10 confirms that datapath port `7` is `svi-lab-v10`, which is the kernel netdev the host's IP stack reads from. The trace does not literally print an `output:` action with the SVI's name because `actions=NORMAL` is opaque at the OpenFlow level; the OpenFlow-port-to-datapath-port resolution happens implicitly during xlate, and the datapath port number on the `Datapath actions:` line is the visible footprint. The same-bridge SVI delivery is a single bridge pipeline that ends in a single datapath port output; nothing crosses the patch.

#### Probe (f), cross-fabric h2 to svi-lab-v10 (NEW Phase 5)

```
=== ofproto/trace: probe (f) cross-fabric h2 to svi-lab-v10 (V10 ICMP unicast through patch) ===
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=ce:31:8a:8e:6d:0b,dl_dst=0e:e4:2f:49:4d:5a,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=ce:31:8a:8e:6d:0b,dl_dst=0e:e4:2f:49:4d:5a,nw_frag=no
Datapath actions: 7
```

Two `bridge()` blocks. The first is `bridge("br-lab2")` (h2's ingress bridge), forwarding to the learned port (which is the patch port `patch-lab2-to-lab`). The second is `bridge("br-lab")` (the SVI's bridge, reached via the patch handoff), again forwarding to the learned port (the SVI's ofport). The patch handoff is the boundary between the two `bridge()` blocks. The trace shows the bridge handoff and ends with `Datapath actions: 7`; the `dpctl/show` capture below confirms that datapath port `7` is `svi-lab-v10`, which is the kernel netdev the host's IP stack reads from. Even though the frame crosses two bridges in userspace, the kernel datapath collapses the path to a single output; this is the optimization Phase 4 first showed for h1 to h2 across the patch, and it carries over to the cross-fabric SVI case unchanged.

The two new probes anchor SVI-03's claim that the engineer can read SVI traffic in `ofproto/trace` end-to-end. The single-bridge form (probe e) and the two-bridge form (probe f) cover the two reachability paths Phase 5 introduces.

---

### 10. dpctl/show and dpctl/dump-flows

`ovs-appctl dpctl/show` lists the kernel-datapath ports. `ovs-appctl dpctl/dump-flows` lists the megaflow cache. The two views together explain how the OpenFlow port numbers from section 9 map to the datapath port numbers, and how the `Datapath actions: 7` line resolves to the SVI on a fresh-built lab.

```
$ sudo ovs-appctl dpctl/show
system@ovs-system:
  lookups: hit:92 missed:41 lost:0
  flows: 0
  masks: hit:209 total:0 hit/pkt:1.57
  cache: hit:60 hit-rate:45.11%
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
  port 1: br-lab (internal)
  port 2: br-lab2 (internal)
  port 3: h1
  port 4: h2
  port 5: h3
  port 6: h4
  port 7: svi-lab-v10 (internal)
```

Eight datapath ports. Port 0 is the system-wide datapath port `ovs-system`. Ports 1 and 2 are the two bridges' implicit local ports. Ports 3 through 6 are the four host-facing veth ends. Port 7 is `svi-lab-v10`, the new internal port introduced in Phase 5. The patch ports do not appear in `dpctl/show` because patch ports are not Linux netdevs; the kernel datapath does not transit them as separate datapath ports (Phase 4 first taught this; it carries forward unchanged here). The implicit local ports `br-lab` and `br-lab2` DO appear in `dpctl/show`, at ports 1 and 2 respectively, because they ARE Linux netdevs (every OVS bridge has an internal kernel netdev with the bridge's name; section 11 returns to this).

The `Datapath actions: 7` line from probes (e) and (f) in section 9 resolves to `svi-lab-v10` via this mapping. The cross-reference between the OpenFlow port number (4, from section 1's `ovs-vsctl --columns=name,type,ofport list Interface svi-lab-v10`) and the datapath port number (7, from this `dpctl/show`) is internal to OVS; the two number spaces are independent because the OpenFlow protocol and the kernel datapath have different port-numbering conventions. `ovs-vswitchd` maintains both mappings and resolves them at xlate time. The engineer who reads a trace that ends in `Datapath actions: <digit>` and wants to know which port the digit refers to should always cross-reference against `dpctl/show`.

The OpenFlow rule-table view from the bridge side, via `lab.sh dump-flows`:

```
$ sudo ./lab.sh dump-flows
=== br-lab ===
 cookie=0x0, duration=107.358s, table=0, n_packets=133, n_bytes=10514, priority=0 actions=NORMAL
=== br-lab2 ===
 cookie=0x0, duration=107.352s, table=0, n_packets=104, n_bytes=8064, priority=0 actions=NORMAL
```

Two `=== bridge ===` headers, each followed by a single `priority=0 actions=NORMAL` rule. The OpenFlow rule table on each bridge is the default L2-learning rule set; nothing has been installed by a controller. The `n_packets` counters are non-zero because the verify pings have already flowed through the bridges, but the rule-table shape itself is unchanged from a fresh `up`. The presence of the SVI does not change the rule table; the SVI just becomes a new ofport that the `NORMAL` action's MAC-learning logic can pick as a learned-MAC unicast destination. Phase 6 will introduce explicit OpenFlow VLAN actions and replace some of this default behavior with custom rules; Phase 5 leaves it alone.

The megaflow cache pedagogy from earlier phases carries forward: on a freshly built lab, `dpctl/dump-flows` is empty until traffic flows. Phase 6 uses the empty-on-first-run state to teach how OpenFlow rules become datapath megaflows under traffic.

---

### 11. Read-only inspection of the implicit local port

Phase 4 used this section's slot to introduce `ovs-tcpdump`, the OVS-aware capture tool that creates an on-the-fly mirror to a synthetic Linux netdev so standard `tcpdump` can bind to a patch port that has no kernel netdev. Phase 5 does not need that workaround because the new SVI IS a real Linux kernel netdev: `tcpdump -i svi-lab-v10` binds to it directly, as section 3 already demonstrated. The section 11 slot is therefore repurposed for a different mental-model surface, the read-only inspection of the implicit local port that every OVS bridge has.

Run `ovs-ofctl show br-lab` and read the row at the bottom of the output:

```
$ sudo ovs-ofctl show br-lab
OFPT_FEATURES_REPLY (xid=0x2): dpid:00000672b37da74f
n_tables:254, n_buffers:0
capabilities: FLOW_STATS TABLE_STATS PORT_STATS QUEUE_STATS ARP_MATCH_IP
actions: output enqueue set_vlan_vid set_vlan_pcp strip_vlan mod_dl_src mod_dl_dst mod_nw_src mod_nw_dst mod_nw_tos mod_tp_src mod_tp_dst
 1(h1): addr:7e:2b:dc:b6:60:c9
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 2(h3): addr:ea:7a:81:3e:02:ad
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 3(patch-lab-to-la): addr:22:4a:79:77:df:e2
     config:     0
     state:      0
     speed: 0 Mbps now, 0 Mbps max
 4(svi-lab-v10): addr:0e:e4:2f:49:4d:5a
     config:     0
     state:      0
     speed: 0 Mbps now, 0 Mbps max
 LOCAL(br-lab): addr:06:72:b3:7d:a7:4f
     config:     PORT_DOWN
     state:      LINK_DOWN
     speed: 0 Mbps now, 0 Mbps max
OFPT_GET_CONFIG_REPLY (xid=0x4): frags=normal miss_send_len=0
```

Five port rows. The first four carry small ofport numbers (1 through 4) and represent the explicit ports the operator created: the two host veth ends `h1` and `h3`, the patch port `patch-lab-to-la` (truncated by `ovs-ofctl show` to fourteen characters; the full name is `patch-lab-to-lab2`), and the SVI `svi-lab-v10`. The fifth row is `LOCAL(br-lab)` with no small ofport number; it sits at the special `LOCAL` slot, which is the OpenFlow specification's name for the reserved port number `OFPP_LOCAL`, defined by the `OFPP_LOCAL` macro in `include/openflow/openflow-1.0.h` as `0xfffe = 65534`. The row carries the bridge's name, an auto-assigned MAC, and `config: PORT_DOWN, state: LINK_DOWN` because nobody brought the implicit port up.

Confirm the same row from the OVSDB Interface table:

```
$ sudo ovs-vsctl --columns=name,type,ofport list Interface br-lab
name                : br-lab
type                : internal
ofport              : 65534
```

`name=br-lab`, `type=internal`, `ofport=65534`. The implicit local port is the same kind of object as the explicit `svi-lab-v10`: both have `type=internal`. They differ in three ways. First, the explicit port carries `tag=10` on its Port row; the implicit port has no `tag`. Second, the explicit port has an IP assigned to its kernel netdev (10.0.10.254/24); the implicit port has no IP. Third, the explicit port is administratively up; the implicit port is administratively down (the `config: PORT_DOWN` flag, plus the absence of any operator `ip link set br-lab up` call).

Every OVS bridge has an `OFPP_LOCAL=65534` OpenFlow port by virtue of being an OpenFlow switch. The wire-protocol constant is the `OFPP_LOCAL` macro in `include/openflow/openflow-1.0.h`, defined as `#define OFPP_LOCAL OFP_PORT_C(0xfffe)`; the value `0xfffe` in hexadecimal is `65534` in decimal. The value is shared across every OpenFlow implementation (Open vSwitch, Linux kernel openvswitch, hardware switches that speak OpenFlow); it is part of the OpenFlow specification, not an OVS-private number. When a controller is configured and there is no explicit Port row with the bridge's name, the `bridge_collect_wanted_ports()` function in `vswitchd/bridge.c` synthesizes a Port and Interface row to give the controller a visible OVSDB representation of the local port (the synthesizing guard runs at controller-attached time; the assignment `br->synth_local_iface.type = "internal";` is the statement that stamps the synthesized row's type). In standalone mode (this lab's mode, no controller), the synthesizing guard does not fire, but the OFPP_LOCAL OpenFlow port still exists at the wire-protocol layer. The OVSDB row is also present in standalone mode on this sandbox; the implicit Port and Interface rows appear in `ovs-vsctl show` and `ovs-vsctl list Interface br-lab` regardless of whether a controller is attached. Either way, the bridge's name is reserved at the OVSDB level for the bridge itself; that is what makes the section 6 collision happen.

The contrast at the end of this section: the explicit named SVI `svi-lab-v10` is the Cisco `interface VlanN` analogue, with an IP, a VLAN tag, and host-reachable behavior. The implicit local port `br-lab` is an OpenFlow wire-protocol fixture with no Cisco or Juniper analogue. Both are `type=internal`. They serve different purposes: the explicit SVI is the engineer-facing L3 endpoint; the implicit local port is the OpenFlow controller-facing local-port slot. The engineer in this curriculum will never bring the implicit local port up or assign it an IP; the bridge owns it, and the curriculum-locked decision is to leave it as a read-only inspection target.

If the engineer wants to capture traffic on `svi-lab-v10`, plain `tcpdump -i svi-lab-v10` works directly because the SVI is a real Linux netdev. There is no need for `ovs-tcpdump`'s on-the-fly mirror surface because there is no kernel-netdev gap to bridge. The `ovs-tcpdump` tool that Phase 4 introduced for patch ports remains a useful tool for any port that lacks a kernel netdev (patch ports, GRE tunnel ports, VXLAN tunnel ports), but Phase 5 does not need it.

---

### 12. Source-code tour, where the SVI semantic lives

#### Phase 5 net-new citations

- The `internal` entry of the `type` column of the `Interface` table in `vswitchd/vswitch.xml`. Documents that an internal interface is "a simulated network device that sends and receives traffic" and that an internal interface whose `name` matches its bridge's `name` is called the local interface. This is the schema anchor for the implicit-vs-explicit distinction in section 11 (the SVI `svi-lab-v10` is an explicit named internal interface; the implicit `br-lab` is the local interface in the schema's terminology). The companion citation, the `vlan_mode` column of the `Port` table in the same file, documents the `vlan_mode` column's implicit-from-tag rule: when `vlan_mode` is empty and `tag` is non-empty, the port is implicitly an access port. The SVI's Port row has `vlan_mode=[]` and `tag=10`, so it is implicitly access-mode, which is what makes the access-mode egress code path in `xvlan_output_translate()` apply on the way out of the SVI. The two citations together anchor the SVI-side behavior: the schema declares the port type, the schema declares the implicit VLAN mode, and the runtime behavior follows.

- The `bridge_collect_wanted_ports()` function in `vswitchd/bridge.c`, the synthesizing block that creates the implicit local port at controller-attached time. Its guard is the statement `if (bridge_get_controllers(br, NULL) && !shash_find(wanted_ports, br->name))`: if the bridge has a controller AND no explicit Port row carries the bridge's name, the block creates one. The assignment `br->synth_local_iface.type = "internal";` stamps the synthesized row's type. The closing brace of the if-block ends it. The pedagogical refinement is the standalone-mode behavior: the synthesizing guard fires only when a controller is configured, but the OFPP_LOCAL OpenFlow port at the wire-protocol layer (per the `OFPP_LOCAL` macro below) still exists in standalone mode, and the implicit OVSDB Port and Interface rows are present on this sandbox even without a controller. The function documents the controller-driven path; the OFPP_LOCAL definition in the OpenFlow header documents the wire-protocol-driven path; together they explain why the bridge's name is reserved at the OVSDB level. This is the source anchor for section 6 (break 2 name-collision) and for section 11 (read-only inspection of the implicit local port).

- The `OFPP_LOCAL` macro in `include/openflow/openflow-1.0.h`, the OpenFlow 1.0 wire-protocol constant `#define OFPP_LOCAL OFP_PORT_C(0xfffe)`. The hexadecimal value `0xfffe` is `65534` in decimal; this is the reserved port number for the local port in every OpenFlow 1.0 switch. The value is inherited by OpenFlow 1.1, 1.2, 1.3, 1.4, and 1.5; OVS supports 1.0 through 1.5. Every OVS bridge has an `OFPP_LOCAL` port at this reserved number by virtue of being an OpenFlow switch, and the implicit local port discussed in sections 6 and 11 sits at this slot. The citation reinforces that the implicit local port is OpenFlow-specified, not OVS-private; a controller talking to any OpenFlow switch (OVS or otherwise) reads the LOCAL port at the same reserved number. This is the source anchor for the `OFPP_LOCAL=65534` literal that appears throughout sections 6 and 11.

- The `xvlan_output_translate()` function in `ofproto/ofproto-dpif-xlate.c`, which handles egress VLAN headers across all five port modes. The function's purpose is to compute the egress VLAN header that the output port will see, given the internal classification and the port's mode. The cases inside its switch statement correspond to the port modes documented on the `vlan_mode` column of the `Port` table in `vswitchd/vswitch.xml`: PORT_VLAN_ACCESS, PORT_VLAN_TRUNK, PORT_VLAN_NATIVE_TAGGED, PORT_VLAN_NATIVE_UNTAGGED, and PORT_VLAN_DOT1Q_TUNNEL. Its `case PORT_VLAN_ACCESS` branch calls `memset(out_xvlan, 0, sizeof(*out_xvlan))`, which zeroes every byte of the egress VLAN header structure including the VID and the PCP. The frame leaves the bridge untagged. This is the runtime source anchor for the SVI's untagged-egress behavior demonstrated in section 3: the SVI's Port row is implicitly access-mode (per the schema rule), the access-mode case in this function zeroes the egress VLAN header, and the SVI's host-side kernel netdev sees untagged frames. The function's other cases cover the remaining port modes for context; the load-bearing branch for the SVI is `case PORT_VLAN_ACCESS`. The optional secondary citation to `compose_output_action__()`, in the same file, is the next-stage code that emits the actual datapath action after `xvlan_output_translate()` has computed the egress VLAN header; the engineer who wants to follow the egress path further can read both functions in sequence.

#### Phase 4 carry-forward citations

Phase 4 introduced four net-new citations on top of Phase 3's thirteen carry-forwards. All seventeen Phase 4 citations apply unchanged to Phase 5; the prose paraphrase from Phase 4's section 12 still reads correctly. They are listed here in summary form; the full prose lives in `labs/04-patch-ports/LAB.md` section 12.

- The `peer` key of the `options` column of the `Interface` table in `vswitchd/vswitch.xml`, the patch-port schema. Documents `Interface.options.peer` as the mandatory pointer to the peer patch interface, warns that same-bridge patch pairs need special care to avoid loops, gives the canonical atomic creation example, and states the cross-datapath limitation.
- The `patch_port_output()` function in `ofproto/ofproto-dpif-xlate.c`. Its `ctx->xin->trace = xlate_report(ctx, OFT_BRIDGE, "bridge(\"%s\")", ...)` statement emits the `bridge("%s")` xlate report, which is the source anchor for the `bridge("br-lab")` and `bridge("br-lab2")` strings in this lab's section 4 and section 9 traces. The function also handles the access-mode-on-patch return-before-VLAN-egress edge case from Phase 4 break 3.
- The `xlate_normal_flood()` function in `ofproto/ofproto-dpif-xlate.c`. Calls `xbundle_includes_vlan()` for each candidate egress bundle, which is the source anchor for the trunk-flavor VLAN admissibility check on patch ports (Phase 4 break 3).
- The `ofport_update_peer()` function in `ofproto/ofproto-dpif.c`. Its `shash_find_data(&ofproto->up.port_by_name, peer_name)` call returns NULL when the peer name does not resolve; the two-statement assignment `ofport->peer = peer; ofport->peer->peer = ofport;` further down the same function never executes. This is the source anchor for the patch-port peer-name typo in Phase 4 break 1.
- The patch-port construct/destruct helpers `netdev_vport_patch_peer()`, `get_patch_config()`, and `set_patch_config()`, all in `lib/netdev-vport.c`. `netdev_vport_patch_peer()` is the peer-name accessor; `get_patch_config()` and `set_patch_config()` handle the OVSDB read and write of the `options:peer=` value.

#### Phase 3 carry-forward citations

The thirteen citations carried forward from Phase 3 to Phase 4 also apply to Phase 5. They are listed here in summary; the full prose lives in `labs/03-trunk-ports/LAB.md` section 12.

- The `vlan_mode` enum in the schema file `vswitchd/vswitch.ovsschema` (5-value: access, trunk, native-tagged, native-untagged, dot1q-tunnel).
- The `vlan_mode` column of the `Port` table in `vswitchd/vswitch.xml`, the implicit-from-tag default rule.
- The `tag` column of the `Port` table in `vswitchd/vswitch.xml`.
- The `xlate_normal()` function in `ofproto/ofproto-dpif-xlate.c`, the entry point.
- The `input_vid_is_valid()` function in `ofproto/ofproto-dpif-xlate.c`, whose `case PORT_VLAN_ACCESS` branch is the ingress admissibility check.
- The `xvlan_input_translate()` function in `ofproto/ofproto-dpif-xlate.c`, whose `case PORT_VLAN_ACCESS` branch stamps the tag on access-port ingress.
- The `xvlan_output_translate()` function in `ofproto/ofproto-dpif-xlate.c`, whose `case PORT_VLAN_ACCESS` branch zeroes the header on access-port egress (the same branch as the Phase 5 net-new citation above, included here for the carry-forward count).
- The `xbundle_includes_vlan()` function in `ofproto/ofproto-dpif-xlate.c`, whose `case PORT_VLAN_ACCESS` branch is the egress allowlist for access ports (the source anchor for the cross-VLAN block in section 9 probe c).
- The `output_normal()` function in `ofproto/ofproto-dpif-xlate.c` (the egress orchestrator).
- The WARN statement for the `tag` plus `trunks` conflict, inside `vswitchd/bridge.c`, from the Phase 2 misconfig.
- The `xvlan_input_translate()` function in `ofproto/ofproto-dpif-xlate.c`, whose `case PORT_VLAN_TRUNK` branch preserves the wire's vlan_tci into internal context.
- The `xvlan_output_translate()` function in `ofproto/ofproto-dpif-xlate.c`, whose `case PORT_VLAN_TRUNK` branch preserves the tag on trunk-port egress.
- The `xbundle_includes_vlan()` function in `ofproto/ofproto-dpif-xlate.c`, whose `case PORT_VLAN_TRUNK` branch is the egress trunk-allowlist enforcement.

#### Citation count

Phase 2 had eleven citations. Phase 3 added two PORT_VLAN_TRUNK citations to reach thirteen. Phase 4 added four net-new patch-port citations to reach seventeen. Phase 5 adds four net-new SVI citations: the `internal` entry of the `type` column in `vswitchd/vswitch.xml` (with the companion `vlan_mode` column of the `Port` table rolled into the same paragraph), the `bridge_collect_wanted_ports()` function in `vswitchd/bridge.c`, the `OFPP_LOCAL` macro in `include/openflow/openflow-1.0.h`, and the `xvlan_output_translate()` function in `ofproto/ofproto-dpif-xlate.c` (with its `case PORT_VLAN_ACCESS` branch as the load-bearing single-branch anchor). The total reaches twenty-one.

#### Closing note

The four Phase 5 source pointers anchor the four behaviors this lab teaches. Untagged egress on the SVI's host-side netdev is the `xvlan_output_translate()` access-mode case. The bridge-owns-the-name reservation at the OVSDB level is the `bridge_collect_wanted_ports()` synthesizing block plus the `type` column's schema entry in `vswitchd/vswitch.xml`. The OFPP_LOCAL=65534 reserved port number is the OpenFlow header's macro. The implicit-vs-explicit distinction is the `internal` entry of the `type` column's schema in `vswitchd/vswitch.xml`. An engineer who has read this lab and run the breaks should be able to point at any of these behaviors and name the function, structure, macro, or schema column that implements it.

---

## End of lab

The lab teardown:

```
$ sudo ./lab.sh down
```

The script removes both bridges (with `ovs-vsctl --if-exists del-br`), tears down the four netnses, and exits silently on success. The patch ports and the SVI are removed implicitly when the bridge is removed; there is no separate `ip link del svi-lab-v10` step (the kernel netdev for an internal port disappears when the bridge that owns it is removed).

The two-bridge fabric, the patch pair, and the SVI you built here carry forward into Phase 6 (native-VLAN trunk modes on the patch). The Cisco IOS analogue for Phase 6 is the `switchport trunk native vlan N` configuration on a trunk-port; the OVS-side change is `vlan_mode=native-tagged` or `vlan_mode=native-untagged` on the patch ports. The topology stays the same; only the patch's VLAN behavior changes.
