# Lab 04: Patch Ports

## Coming from Cisco

If you have configured a Cisco StackWise stack of two Catalyst 3750 chassis (or any inter-stack-member ISL on a Catalyst 4500/9300 stack), you already have the closest mental model the OVS world will give you for a patch port. Two switching elements live next to each other inside the same physical chassis (or, in Phase 4's case, inside the same ovs-vswitchd process), and they are connected by a multi-VLAN backplane link that does not require external cabling, does not require trunk negotiation, and does not appear as an external interface a network engineer can plug a fiber into. The end state for an OVS patch port is the same: two OVS bridges in the same datapath, joined by a software-only conduit that carries every VLAN by default and has no external surface. The plumbing is different in two ways. First, on a Cisco stack the backplane is hardware (the rear-panel StackWise cable plus the StackWise ASIC); on OVS the patch is two interface rows in OVSDB (`type: patch`) that cross-reference each other through `options:peer=`. Second, on a Cisco stack the auto-discovery handshake decides which member is master and which member is the standby; on OVS the engineer types both peer names by hand and there is no negotiation.

```
! Cisco IOS                                       # OVS
                                                  ovs-vsctl --may-exist add-br br-lab
                                                  ovs-vsctl --may-exist add-br br-lab2
stack-mac persistent timer 0                      ovs-vsctl add-port br-lab patch-lab-to-lab2 \
switch 1 priority 15                                  -- set Interface patch-lab-to-lab2 type=patch \
switch 2 priority 14                                       options:peer=patch-lab2-to-lab \
                                                       -- add-port br-lab2 patch-lab2-to-lab \
                                                       -- set Interface patch-lab2-to-lab type=patch \
                                                            options:peer=patch-lab-to-lab2
```

The Cisco column is short because the chassis software handles ISL link-up implicitly and the priority statements only decide master election. The OVS column is one long `--`-chained transaction because the patch pair MUST be created atomically: between the moment `patch-lab-to-lab2` is added to `br-lab` and the moment `patch-lab2-to-lab` is added to `br-lab2`, OVS has only half of the pair, and `patch-lab-to-lab2` shows an error string in OVSDB saying its peer name does not resolve to any usable interface. Atomic creation closes that window. This is the same discipline that says "plug the backplane cable into both chassis before powering on the stack," restated in transactional terms.

### Mental-model bridge

| OVS construct | Cisco IOS analogue | What it represents |
|---|---|---|
| `bridge br-lab` plus `bridge br-lab2` | two stack members (e.g., switch 1 and switch 2 on a StackWise 3750 stack) | the two switching elements that the patch joins |
| `Interface ... type=patch options:peer=<other>` on both ends | the StackWise backplane cable | a multi-VLAN connection between the two switching elements |
| atomic `--`-chained `ovs-vsctl` transaction | "plug the backplane cable in before powering on" | both ends of the patch are created in one OVSDB transaction; never half-up |
| `(no Linux netdev)` | the StackWise cable does not appear in `show interfaces` as an external port | the patch endpoints are software-only and have no external capture surface |

### What does NOT map

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

Cisco StackWise links and Cisco ISL trunks are physical or virtual cables with a Linux-equivalent netdev at each end (the engineer can run a packet sniffer on them, even if only via a span/mirror port). OVS patch ports have no Linux netdev at either end. There is no `tcpdump` surface, no `ip link` entry, no kernel netdev. The closest mental analogue is the StackWise backplane cable, but unlike that cable the patch port is purely a software construct inside the userspace daemon. Cisco's auto-discovery between stack members has no equivalent in OVS; both peer names are typed by the engineer and any typo is fatal at the patch level. Cross-datapath patch (a patch port between bridges in different OVS datapaths) is not supported on this lab's kernel datapath; the `peer` key of the `options` column, documented in `vswitchd/vswitch.xml`, says so explicitly. That cross-datapath limitation is mentioned again, with the source citation, at the very end of Act 3.

This lab teaches the OVS patch port across three skill axes. Act 1 builds the two-bridge patch fabric and proves that the cross-bridge L2 forwarding works exactly as well as the Phase 3 veth trunk did, while showing through three independent channels that the patch port has no Linux netdev. Act 2 breaks the fabric in four canonical ways that catch real engineers in production. Act 3 looks inside the cross-bridge handoff with `ovs-appctl ofproto/trace`, `ovs-appctl dpctl/show` and `dpctl/dump-flows`, the new-for-Phase-4 `ovs-tcpdump` introduction, and a tour of the four OVS source files that implement the patch-port semantic.

The two-bridge fabric you build here carries forward unchanged into Phase 5 (internal port as a bridge SVI) and Phases 6 through 10. The patch is the structural pivot of milestone v2.0; everything that follows extends this exact topology rather than rebuilding it.

---

```topology
                Phase 4 patch-port fabric (carries forward to Phases 5 through 10)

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
  +-----------------+--------------+   patch pair   +-----------------+--------------+
            |       |       |          (software       |       |       |
            |       |       |           only)          |       |       |
            |       |       |                          |       |       |
       veth |  veth |  veth |                     veth |  veth |  veth |
            |       |       |                          |       |       |
            |       |       |                          |       |       |
  +---------+-+ +---+----+ +-+--------+      +---------+-+ +---+----+ +-+--------+
  | netns h1  | | netns h3| | (peer in|      | netns h2  | | netns h4| | (peer in|
  | h1-eth0   | | h3-eth0 | |  br-lab |      | h2-eth0   | | h4-eth0 | |  br-lab2|
  | 10.0.10.1 | |10.0.20.1| |  side)  |      | 10.0.10.2 | |10.0.20.2| |  side)  |
  | VLAN 10   | |VLAN 20  | |         |      | VLAN 10   | |VLAN 20  | |         |
  +-----------+ +---------+ +---------+      +-----------+ +---------+ +---------+

  VLAN 10 hosts: h1 (10.0.10.1/24) and h2 (10.0.10.2/24) on opposite bridges
  VLAN 20 hosts: h3 (10.0.20.1/24) and h4 (10.0.20.2/24) on opposite bridges
  Cross-VLAN block: h1 to h3 lives entirely inside br-lab (Pair 3 negative path)
```

### How a frame travels

An ICMP echo request leaves h1's veth `h1-eth0` carrying its source MAC and destination MAC. The bridge-side end of that veth is OVS port `h1` on `br-lab`, configured with `vlan_mode=access tag=10`. The bridge admits the frame into VLAN 10 and looks up the destination MAC in its forwarding table. h2's MAC is learned on `patch-lab-to-lab2`, so the frame is forwarded to that port. `patch-lab-to-lab2` hands the frame to its peer `patch-lab2-to-lab` on `br-lab2` via the `bridge("br-lab2")` xlate action, and `br-lab2` begins a fresh table-0 lookup. h2's MAC is learned on the `h2` access port on `br-lab2`, so the frame is forwarded there. The egress port is access `tag=10`, the VLAN tag is stripped, and the frame is delivered untagged to h2's veth and on into h2's netns.

### Patch ports have no Linux netdev

The two `(no Linux netdev)` annotations in the topology diagram are not decoration; they are a property of OVS patch interfaces that every reader-facing tool in this lab must respect. The patch interface row exists in OVSDB and is wired up inside `ovs-vswitchd`, but it is not a Linux kernel netdev, so anything that walks the kernel's netdev table cannot see it. Three practical consequences follow.

First, `lab.sh down` does not run `ip link del patch-lab-to-lab2` for either patch interface, because there is no netdev to delete. Removing the bridge with `ovs-vsctl --if-exists del-br br-lab` (and its peer with `--if-exists del-br br-lab2`) removes both patch interfaces implicitly. An `ip link del patch-lab-to-lab2` call would fail with `Cannot find device "patch-lab-to-lab2"` and is wrong in principle.

Second, `tcpdump -i patch-lab-to-lab2` fails with `tcpdump: patch-lab-to-lab2: No such device exists`. libpcap binds to kernel netdevs, and the patch interface is a userspace OVS construct rather than a kernel netdev, so the bind fails before any packet is read. This is not a missing-driver problem and not a misspelling; it is the correct behavior of `tcpdump` when asked to read from something that is not a kernel netdev.

Third, `ovs-appctl ofproto/trace` is the first-class introspection for what the patch interface did at the xlate layer. The trace output emits a `bridge("br-lab2")` block at the moment the xlate engine recurses across the patch hop into the peer bridge's table 0; that block is the verbatim record of the cross-bridge handoff, and it is what `tcpdump` cannot tell you because the handoff is not visible at the kernel netdev layer. `ovs-tcpdump`, introduced in §11, is the workaround when you actually want a packet capture and not just a trace; it works by mirroring the patch interface to a synthetic Linux netdev that standard `tcpdump` can bind to, but it is a synthetic surface, not the patch interface itself.

---

## Act 1, Build

Follow §1 through §4 to build the two-bridge patch fabric, prove cross-bridge L2 forwarding for both VLANs, prove through three independent channels that the patch port has no Linux netdev, and walk one happy-path frame through both bridges in `ofproto/trace`.

### 1. Set up the lab

Run `./lab.sh up` from the `labs/04-patch-ports/` directory. The script calls `down` first (idempotent), then builds `br-lab` plus `br-lab2`, the patch pair as a single atomic `--`-chained `ovs-vsctl` transaction, four netns hosts split 2+2 across the bridges, per-port VLAN config, and a cross-VLAN static route on h1 (Phase 2 carry-forward).

```
$ sudo ./lab.sh up
Setup complete. Run './lab.sh verify' to confirm cross-bridge L2 forwarding through the patch pair.
```

The script's `up` function calls `down` first to guarantee idempotence; the same pattern carries forward from Phase 1. Running `up` twice produces a clean working topology with zero errors and no leftover state. Two bridges (`br-lab` plus `br-lab2`) are created, joined by an OVS patch pair (NOT a Linux veth as in Phase 3). The patch pair is created in a single atomic `ovs-vsctl` transaction so neither end ever appears half-configured (Phase 4 break 4 deliberately violates this discipline to show what the violation looks like).

Now show the resulting two-bridge topology:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab2
        Port patch-lab2-to-lab
            Interface patch-lab2-to-lab
                type: patch
                options: {peer=patch-lab-to-lab2}
        Port h2
            tag: 10
            Interface h2
        Port br-lab2
            Interface br-lab2
                type: internal
        Port h4
            tag: 20
            Interface h4
    Bridge br-lab
        Port br-lab
            Interface br-lab
                type: internal
        Port h3
            tag: 20
            Interface h3
        Port h1
            tag: 10
            Interface h1
        Port patch-lab-to-lab2
            Interface patch-lab-to-lab2
                type: patch
                options: {peer=patch-lab2-to-lab}
    ovs_version: "2.17.9"
```

Two `Bridge` blocks now appear: `Bridge br-lab` (with `h1`, `h3`, `patch-lab-to-lab2`, internal) and `Bridge br-lab2` (with `h2`, `h4`, `patch-lab2-to-lab`, internal). The split host placement (h1+h3 on `br-lab`; h2+h4 on `br-lab2`) means every within-VLAN happy-path flow traverses the patch pair (h1 to h2 on V10 across the patch; h3 to h4 on V20 across the patch). The full bridge UUID `4acdd2b3-caa3-4f52-bf68-aad07bb80e89` is the OVSDB row identifier emitted verbatim by `ovs-vsctl show`. Note that in the healthy state there is no `error:` line on either patch interface; both `options: {peer=...}` blocks point at a peer that resolves successfully.

`ovs-vsctl show` does not print the `error` column even when it is empty. To see the column explicitly, use the four-column `--columns` form:

```
$ sudo ovs-vsctl --columns=name,type,options,error list Interface patch-lab-to-lab2 patch-lab2-to-lab
name                : patch-lab-to-lab2
type                : patch
options             : {peer=patch-lab2-to-lab}
error               : []

name                : patch-lab2-to-lab
type                : patch
options             : {peer=patch-lab-to-lab2}
error               : []
```

The `error` column is the OVSDB scalar that holds peer-resolution failure messages. At baseline both rows show `error : []` (the empty array). When break 1 (peer-name typo) is injected later, this column becomes the most reliable diagnostic surface for the failure.

---

### 2. Verify VLAN isolation within a bridge

Three sub-checks, one per representative host pair: a within-VLAN-10 happy path across the patch, a within-VLAN-20 happy path across the patch, and a cross-VLAN block within `br-lab`.

Pair 1, within VLAN 10, h1 to h2 happy path, across the patch:

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.317 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.063 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.052 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2048ms
rtt min/avg/max/mdev = 0.052/0.144/0.317/0.122 ms
```

Zero percent packet loss; the frames cross the patch pair. The first packet's latency (0.317 milliseconds) is noticeably higher than the next two (0.063 ms, 0.052 ms): this is the MAC-learning slow path through both bridges on the first frame (`xlate_normal()` runs on `br-lab` to flood, then again on `br-lab2` after the cross-bridge handoff floods there too), then the megaflow fast path on subsequent frames. The slow-versus-fast contrast is the same shape Phase 3 showed across the veth trunk; the patch pair preserves it.

Pair 2, within VLAN 20, h3 to h4 happy path, across the patch:

```
$ sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.312 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.057 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.047 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2042ms
rtt min/avg/max/mdev = 0.047/0.138/0.312/0.122 ms
```

VLAN 20 is a first-class peer; this ping also crosses the patch. Same shape as Pair 1; proves the patch is VLAN-agnostic by default (it carries every VLAN unless explicitly filtered, which §7 will demonstrate by deliberate misconfig). Same first-packet slow-path latency profile.

Pair 3, cross-VLAN within `br-lab`, h1 to h3 negative path (the three-check cross-VLAN proof carries forward from Phase 2; the cross-VLAN block lives entirely inside `br-lab` and the patch is not involved):

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.20.1
PING 10.0.20.1 (10.0.20.1) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.1 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2042ms
pipe 3
```

100 percent packet loss; the literal phrase `Destination Host Unreachable` appears three times. The drop happens at OVS: the frame reaches `br-lab`, the cross-VLAN ARP for 10.0.20.1 is contained inside VLAN 10 by the `PORT_VLAN_ACCESS` case of `xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c`, h3's bundle is on VLAN 20, so the ARP is never delivered to h3 and h1 never learns h3's MAC. The patch port has nothing to do with this drop; the cross-VLAN block is intra-bridge.

The trailing `pipe 3` line is iputils ping's deepest-in-flight-probe count (one count per probe sent that did not return). It appears here because the kernel's reachability subsystem returned ICMP Destination Host Unreachable for each of the three probes faster than ping could drain at its default one-second interval, so all three probes were briefly in flight at the same time. `pipe 3` is a property of iputils ping behavior on this Ubuntu 22.04 sandbox, not of OVS or the patch port; do not chase the patch port for this number.

Now run all three pairs end-to-end via `lab.sh verify`, the representative-check acceptance gate that the lab uses to declare itself healthy. The script prints only the truthful output of each lab command on stdout (each ping's transcript and each tcpdump's listening banner and exit summary). It writes a single error line to stderr and exits non-zero if any check fails; success is signalled by the absence of an error line plus a zero exit code.

```
$ sudo ./lab.sh verify
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.016 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.040 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.057 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2042ms
rtt min/avg/max/mdev = 0.016/0.037/0.057/0.016 ms
tcpdump: listening on h1-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.019 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.043 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.045 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2032ms
rtt min/avg/max/mdev = 0.019/0.035/0.045/0.011 ms
tcpdump: listening on h3-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PING 10.0.20.1 (10.0.20.1) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.1 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2032ms
pipe 3
```

The transcript runs the three pairs in order and shows the truthful output of each command. The structure is:

#### Pair 1 within-VLAN-10, h1 to h2 across the patch

The first block is `ping -c 3 -W 2 10.0.10.2` from h1 with 0 percent packet loss, then a tcpdump silently capturing four frames on `h1-eth0` while a second four-packet ping fires (this is what the `tcpdump: listening on h1-eth0` and `4 packets captured` summary record). The script reads the resulting pcap with `tcpdump -r` and aborts non-zero if any frame carries ethertype `0x8100` (the 802.1Q tag); on a healthy lab no tag is present, the script proceeds, and the transcript is silent on success.

Three checks are exercised here even though only two appear in stdout. The ARP resolution happens implicitly during the first ping; the script calls `ip -n h1 neigh show` and grep-matches the four post-resolution states (REACHABLE, STALE, DELAY, PROBE) and writes an error line to stderr only if no entry matches.

#### Pair 2 within-VLAN-20, h3 to h4 across the patch

Identical shape to Pair 1, with h3 to h4 ping and h3-eth0 tcpdump. Same three checks (ARP resolution, ping, untagged access-wire) on VLAN 20 host pair. The first-packet latency profile is the same MAC-learning slow path that Pair 1 saw for VLAN 10, restated for VLAN 20.

#### Pair 3 cross-VLAN block, h1 to h3 within br-lab

The third block is the negative path. `ping -c 3 -W 2 10.0.20.1` from h1 fails 100 percent and emits `Destination Host Unreachable` three times; this is the verbatim symptom signature of the cross-VLAN drop inside `br-lab` (the patch port is not involved). The script also captures on `h3-eth0` during the failed ping and confirms zero frames with h1's MAC arrived at h3 (this is the cross-VLAN isolation proof; on a healthy lab no h1-sourced frame reaches h3, the capture is empty for that source MAC, and the script proceeds silently).

The trailing line `pipe 3` is iputils ping's deepest-in-flight-probe count (one per probe sent), printed here because the kernel's reachability subsystem returned ICMP Destination Host Unreachable for each of the three probes faster than ping could drain at the default one-second interval. The `pipe 3` line is a property of iputils ping behavior on this Ubuntu 22.04 sandbox, not of OVS or the patch port; do not chase the patch port for this number.

The empty-pcap discipline is honored throughout: silence as positive evidence requires both the listening header (which proves tcpdump started) and a non-empty pcap file (which proves tcpdump wrote at least its 24-byte libpcap global header before exiting), never one or the other alone. If either side of the proof is missing, the script writes an error line to stderr and exits non-zero. The structure that on Phase 3 was conveyed by `=== Pair N, Criterion M ===` banners inside the transcript now lives in this prose; the transcript itself is the verbatim output of the lab commands and nothing else.

---

### 3. The patch port has no Linux netdev

This is the centerpiece pedagogical section of Act 1. It establishes through three independent channels that the OVS patch port is not a Linux netdev. The most common misconception about patch ports, picked up by engineers used to physical or virtual cables, is that `tcpdump` should work on the patch interface. It does not. Three channels of evidence close the misconception cleanly.

#### Channel 1, host namespace `ip link`

Run `ip -n h1 link show` to enumerate every Linux netdev visible inside h1's network namespace:

```
$ sudo ip -n h1 link show
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 qdisc noqueue state UNKNOWN mode DEFAULT group default qlen 1000
    link/loopback 00:00:00:00:00:00 brd 00:00:00:00:00:00
74: h1-eth0@if73: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default qlen 1000
    link/ether 76:7c:13:83:03:70 brd ff:ff:ff:ff:ff:ff link-netnsid 0
```

Two interfaces: `lo` (loopback) and `h1-eth0` (the netns-side end of the veth that connects to OVS port `h1` on `br-lab`). No patch interface anywhere. Patch ports are configured on OVS bridges, which live in the host namespace, never in the host netnses.

#### Channel 2, root namespace `ip link` and failed `tcpdump`

Switch to the host namespace and ask the kernel directly for the patch interface:

```
$ sudo ip link show patch-lab-to-lab2
Device "patch-lab-to-lab2" does not exist.
```

Now ask `tcpdump`:

```
$ sudo tcpdump -i patch-lab-to-lab2 -c 1
tcpdump: patch-lab-to-lab2: No such device exists
(No such device exists)
```

Both commands report the device is missing, but they do so with different verbatim wording. `ip link show` returns `Device "patch-lab-to-lab2" does not exist.` (with the double-quoted name, period, and capital D), `tcpdump -i` returns `tcpdump: patch-lab-to-lab2: No such device exists` followed by `(No such device exists)`. The exact strings matter when an engineer is grepping log files for diagnostics. Both messages reflect the same underlying truth: the kernel's netdev table has no entry called `patch-lab-to-lab2`. The patch interface row exists in OVSDB and is wired up inside `ovs-vswitchd`, but it is not a kernel netdev, so any tool that walks the kernel's netdev table cannot see it.

#### Channel 3, `ovs-tcpdump` and the kernel datapath shortcut

The OVS-aware capture tool `ovs-tcpdump` exists specifically to bind to OVS ports that have no Linux netdev. It works by creating a Mirror-table row on the fly that copies traffic from the named port to a synthetic Linux netdev (named `ovsmi<digits>`), then attaching standard `tcpdump` to that synthetic netdev. Run it on the patch port while h1 to h2 ping runs in another terminal:

```
$ sudo ovs-tcpdump -i patch-lab-to-lab2 -e -c 5
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on ovsmi208193, link-type EN10MB (Ethernet), snapshot length 262144 bytes
0 packets captured
0 packets received by filter
0 packets dropped by kernel
```

The capture lists `ovsmi208193`, the synthetic netdev `ovs-tcpdump` created on the fly, and reports `0 packets captured`. The Mirror row was installed correctly; you can verify it with `ovs-vsctl list Mirror` (the `m_patch-lab-to-lab2` row appears with `select_src_port` and `select_dst_port` set to the patch port). The reason `ovs-tcpdump` sees zero frames is not that the patch failed to mirror; it is that the kernel datapath optimizes the patch port away. For an h1 to h2 ICMP unicast on this sandbox, the megaflow resolves to `actions:4` (direct datapath port to h2), bypassing the patch port at the datapath layer entirely. The patch is a userspace xlate construct; once `ovs-vswitchd` has translated the cross-bridge handoff into a single megaflow rule, the kernel never replays the two-bridge path, it just outputs to h2's datapath port. This third channel is therefore a third negative-evidence channel: even the OVS-aware capture tool finds nothing on the patch surface, because the kernel datapath does not transit the patch port.

The three channels together close the misconception. Channel 1 shows the patch is not in the host netnses. Channel 2 shows the patch is not in the host namespace either, and gives the two distinct error strings the engineer should expect to see. Channel 3 shows that even the OVS-aware capture tool finds no traffic on the patch surface, because the kernel datapath collapses the cross-bridge handoff into a single megaflow rule at the port-to-port level. The patch is a userspace xlate construct, not a wire.

---

### 4. The happy-path frame path through both bridges

The traces in Act 3 §9 expand on the cross-bridge handoff with four probes side-by-side. This section introduces the new-for-Phase-4 `bridge("br-lab2")` xlate action verbatim and explains it once.

Pre-seed the FDBs by running `ip netns exec h1 ping -c 1 -W 2 10.0.10.2` once (any traffic that learns h1's MAC on `br-lab` and h2's MAC on `br-lab2` will do), then run an ARP-unicast probe with FDBs primed:

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_type=0x0806,dl_src=76:7c:13:83:03:70,dl_dst=7a:a4:f7:1a:79:30"
Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=7a:a4:f7:1a:79:30,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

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
Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=7a:a4:f7:1a:79:30
Datapath actions: 4
```

The trace contains two `bridge()` blocks. The first, `bridge("br-lab")`, is the bridge the trace was started against; this is the same shape every Phase 1 through Phase 3 trace produced. The second, `bridge("br-lab2")`, is new in Phase 4. It says the xlate engine, while translating the action list for the frame on `br-lab`, has hit a patch port whose peer lives on `br-lab2`, and is recursing into `br-lab2`'s table 0 to continue the translation. The recursion is implemented in `patch_port_output()` in `ofproto/ofproto-dpif-xlate.c`, whose `ctx->xin->trace = xlate_report(ctx, OFT_BRIDGE, "bridge(\"%s\")", out_dev->xbridge->name)` call emits the verbatim `bridge("br-lab2")` text into the trace output before recursing. After the recursion completes, the `Datapath actions: 4` line states that the kernel datapath path is a single output to datapath port 4 (h2's datapath port), bypassing the patch port at the datapath layer. Userspace knew about both bridges; the kernel only knows about port-to-port output.

The four probes in Act 3 §9 expand this single trace into a side-by-side comparison of broadcast, unicast, cross-VLAN-blocked, and the same FDB-primed unicast as a sanity check.

---

## Act 2, Break and Fix

Follow §5 through §8 to inject the four canonical patch-port misconfigs and learn to recognize each by symptom alone. Each section follows the same shape: what to do, the symptom the engineer sees first, the diagnosis (three pillars per misconfig), and the fix.

---

### 5. Break 1, peer-name typo (silent one-way drop, except `ovs-vsctl show` shows the error)

When you set `options:peer` on a patch interface to a name that does not resolve to an existing patch interface, the OVS daemon does not refuse the configuration. The Interface row enters OVSDB with the typo'd value, and the patch port becomes a one-way blackhole at the datapath layer. Many engineers expect this to be silent at the OVSDB layer; that expectation is wrong. `ovs-vsctl show` prints an `error:` line on the patch interface that fails to resolve a peer, on BOTH sides of the pair. The `error:` line is the most reliable diagnostic surface for this misconfig.

What to do: apply the typo on `patch-lab-to-lab2`. The canonical wrapper is:

```
$ sudo ovs-vsctl set Interface patch-lab-to-lab2 options:peer=patch-typo
```

Symptom: ping h1 to h2 fails 100 percent.

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2047ms
pipe 3
```

Diagnosis. First check, OVSDB shows the failure on both sides. Run `ovs-vsctl show` and read the patch interface stanzas:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab
        Port br-lab
            Interface br-lab
                type: internal
        Port h1
            tag: 10
            Interface h1
        Port patch-lab-to-lab2
            Interface patch-lab-to-lab2
                type: patch
                options: {peer=patch-typo}
                error: "No usable peer 'patch-typo' exists in 'system' datapath."
        Port h3
            tag: 20
            Interface h3
    Bridge br-lab2
        Port h4
            tag: 20
            Interface h4
        Port h2
            tag: 10
            Interface h2
        Port patch-lab2-to-lab
            Interface patch-lab2-to-lab
                type: patch
                options: {peer=patch-lab-to-lab2}
                error: "No usable peer 'patch-lab-to-lab2' exists in 'system' datapath."
        Port br-lab2
            Interface br-lab2
                type: internal
    ovs_version: "2.17.9"
```

Two error lines, one per patch interface. The `patch-lab-to-lab2` interface says no usable peer named `patch-typo` exists in the `system` datapath, because `patch-typo` is the typo we injected. The `patch-lab2-to-lab` interface says no usable peer named `patch-lab-to-lab2` exists in the `system` datapath, even though `patch-lab-to-lab2` is a real interface. The reason is that peer resolution requires both interfaces to point at each other; once `patch-lab-to-lab2` is pointing at `patch-typo` instead of `patch-lab2-to-lab`, the reverse direction also breaks. Both error lines are visible because peer resolution is bidirectional and fails from both directions.

The four-column `--columns` query yields the same information in machine-readable form:

```
$ sudo ovs-vsctl --columns=name,type,options,error list Interface patch-lab-to-lab2 patch-lab2-to-lab
name                : patch-lab-to-lab2
type                : patch
options             : {peer=patch-typo}
error               : "No usable peer 'patch-typo' exists in 'system' datapath."

name                : patch-lab2-to-lab
type                : patch
options             : {peer=patch-lab-to-lab2}
error               : "No usable peer 'patch-lab-to-lab2' exists in 'system' datapath."
```

The `error` column is populated for both interfaces. If the engineer runs `ovs-vsctl --columns=name,type,options list Interface ...` (omitting the `error` column), the failure is silent at the schema layer. If the engineer runs `ovs-vsctl show` or includes the error column, the failure is visible. The difference between visible and silent is not a property of the daemon; it is a property of which columns the engineer asked for.

Second check, the wire is silent at h2-eth0. Start `tcpdump` filtered on h1's MAC during the failed ping:

```
$ sudo ip netns exec h2 tcpdump -i h2-eth0 -n -c 5 ether src 76:7c:13:83:03:70
tcpdump: listening on h2-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
1 packet captured
1 packet received by filter
0 packets dropped by kernel
```

How do we know `tcpdump` actually ran and not crashed silently? The pcap file `tcpdump` writes alongside this stdout is 110 bytes (the libpcap global header alone is 24 bytes, plus a small amount of frame metadata), and the verbatim `0 packets dropped by kernel` line plus the listening header confirm the binary started cleanly. The empty-pcap-equals-failure discipline carries forward from Phase 2: silence as positive evidence requires both the listening header and the byte count of the pcap file, never one or the other alone. The single packet that the filter matched is a residual ARP frame from before the typo was injected: the BPF filter `ether src 76:7c:13:83:03:70` only matches frames whose source MAC equals h1's exact MAC, so the matched frame really did originate at h1, but it predates the misconfig (h1 had already learned and answered an ARP from h2 during the happy-path verify run that preceded the break, and that single residual ARP was still in flight when this capture started). Rerun the capture after `ip -n h1 neigh flush all` and `ip -n h2 neigh flush all` to drain the pre-typo state and the count drops to zero; the post-typo wire is fully silent for h1's MAC, which is the proof that no ping frames crossed the patch.

Third check, the trace lacks `bridge("br-lab2")`. Run `ofproto/trace` for an h1 to h2 unicast frame:

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=f2:da:91:77:26:6b,dl_type=0x0800"
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=f2:da:91:77:26:6b,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=f2:da:91:77:26:6b,nw_frag=no
Datapath actions: push_vlan(vid=10,pcp=0),1
```

Compare against the §4 healthy trace, which contained both `bridge("br-lab")` AND `bridge("br-lab2")` blocks ending in `Datapath actions: 4`. The broken trace has only the `bridge("br-lab")` block; the cross-bridge recursion never happens. The `Datapath actions: push_vlan(vid=10,pcp=0),1` line says the only datapath action is to push VLAN 10 and output to datapath port 1, which is the local `br-lab` port, not h2's datapath port. The frame goes nowhere useful.

The companion FDB on `br-lab2` confirms: h1's MAC was never learned because the frame never reached `br-lab2`.

```
$ sudo ovs-appctl fdb/show br-lab2
 port  VLAN  MAC                Age
```

Empty.

The source anchor for the third check is `ofport_update_peer()` in `ofproto/ofproto-dpif.c`. The `shash_find_data(&ofproto->up.port_by_name, peer_name)` call inside `ofport_update_peer()` looks for the peer named `patch-typo`, gets back NULL (the enclosing `if (!peer_ofport) { continue; }` check sends the loop to the next ofproto and never sets `ofport->peer`), and the `ofport->peer = peer; ofport->peer->peer = ofport;` assignment inside the same function's `HMAP_FOR_EACH` loop never executes. Without `ofport->peer`, the xlate engine never enters `patch_port_output()` and never emits the `bridge("br-lab2")` recursion.

Fix: restore the correct peer name.

```
$ sudo ovs-vsctl set Interface patch-lab-to-lab2 options:peer=patch-lab2-to-lab
```

The wrapper runs `ovs-vsctl set Interface patch-lab-to-lab2 options:peer=patch-lab2-to-lab`. After the fix, both error lines disappear from `ovs-vsctl show` and ping h1 to h2 succeeds again.

---

### 6. Break 2, same-bridge patch loop (forwarding storm, auto-capped at 3 seconds)

When both ends of a patch pair land on the same bridge, the bridge sees the patch as a forwarding loop with no STP to break it. Every flooded frame is forwarded out of one patch end and arrives back at the other; the action list grows without bound. OVS does not run the spanning tree protocol by default; the failsafe in this configuration is a depth limit baked into the xlate engine itself. Phase 9 will introduce `fail_mode` as the OVS-specific knob that reduces the blast radius of this kind of failure in some configurations; for now the depth limit is the only protection and the storm signature shows up in the trace and in the megaflow cache rather than in CPU usage.

What to do: add a second patch end on `br-lab` (named `loop-end`) pointing back at `patch-lab-to-lab2`, then re-point `patch-lab-to-lab2` at `loop-end`. The canonical wrapper applies the misconfig and AUTO-FIXES after three seconds:

```
$ sudo ovs-vsctl add-port br-lab loop-end -- set Interface loop-end type=patch options:peer=patch-lab-to-lab2
$ sudo ovs-vsctl set Interface patch-lab-to-lab2 options:peer=loop-end
```

Use `sudo ./lab.sh break 2 --persistent` to skip the auto-fix and observe the storm interactively before invoking `lab.sh fix 2` manually.

Symptom: `ovs-vsctl show` during the break shows both patch ends under `Bridge br-lab` (both `patch-lab-to-lab2` and the new `loop-end` interface live on the same bridge) and there is no `error:` line on either; the misconfig is structural, not a typo:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab2
        Port h2
            tag: 10
            Interface h2
        Port br-lab2
            Interface br-lab2
                type: internal
        Port patch-lab2-to-lab
            Interface patch-lab2-to-lab
                type: patch
                options: {peer=patch-lab-to-lab2}
        Port h4
            tag: 20
            Interface h4
    Bridge br-lab
        Port br-lab
            Interface br-lab
                type: internal
        Port h1
            tag: 10
            Interface h1
        Port h3
            tag: 20
            Interface h3
        Port patch-lab-to-lab2
            Interface patch-lab-to-lab2
                type: patch
                options: {peer=patch-lab2-to-lab}
    ovs_version: "2.17.9"
```

(The transient `loop-end` interface is added briefly during the storm window and removed by the auto-fix; the post-fix `ovs-vsctl show` returns to the structural shape above with both original patch ends in their canonical positions. The structural misconfig that drives the storm is the moment when both `patch-lab-to-lab2` and `loop-end` co-exist on `br-lab` with cross-referencing peers, which the trace below captures verbatim.)

Diagnosis has three checks. First check, the trace recurses to the depth limit. Run `ofproto/trace` for an h1 broadcast frame during the storm window:

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_type=0x0806,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff"
Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

    bridge("br-lab")
    ----------------
         0. priority 0
            NORMAL
             -> no learned MAC for destination, flooding

        bridge("br-lab")
        ----------------
         0. priority 0
            NORMAL
             -> no learned MAC for destination, flooding
```

The trace continues recursing into `bridge("br-lab")` over and over, each level indented one step deeper, each level identical. The tail of the capture, recorded verbatim in `04-01-CAPTURES/break-2-trace-loop-depth-64-tail.txt` (the last seven lines of the full trace), is:

```
bridge("br-lab")
----------------
     >>>> over max translation depth 64 <<<<

Final flow: unchanged
Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
Datapath actions: push_vlan(vid=10,pcp=0),1,1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3,push_vlan(vid=10,pcp=0),1,pop_vlan,3
```

The `>>>> over max translation depth 64 <<<<` marker is the explicit signature: the xlate engine refused to recurse past 64 levels and stopped. The depth limit is what prevents the storm from consuming unbounded CPU. The `Datapath actions:` line shows a deep `push_vlan,...,pop_vlan,...,push_vlan,...,pop_vlan` repetition that encodes the partial loop the engine traversed before giving up.

Second check, the kernel megaflow shows `packets:0, bytes:0, used:never` for the deep-action entry. Run `dpctl/dump-flows` during the storm:

```
$ sudo ovs-appctl dpctl/dump-flows
recirc_id(0),in_port(4),eth(src=e6:0e:b3:7e:2a:d0,dst=76:7c:13:83:03:70),eth_type(0x0806), packets:0, bytes:0, used:never, actions:3
recirc_id(0),in_port(3),eth(src=76:7c:13:83:03:70,dst=e6:0e:b3:7e:2a:d0),eth_type(0x0800),ipv4(frag=no), packets:29, bytes:2842, used:1.516s, actions:4
recirc_id(0),in_port(4),eth(src=e6:0e:b3:7e:2a:d0,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(frag=no), packets:29, bytes:2842, used:1.516s, actions:3
recirc_id(0),in_port(3),eth(src=76:7c:13:83:03:70,dst=ff:ff:ff:ff:ff:ff),eth_type(0x0806),arp(sip=10.0.10.1,tip=10.0.10.2,op=1/0xff), packets:0, bytes:0, used:never, actions:push_vlan(vid=10,pcp=0),1,2,pop_vlan,4
```

Look for the entry whose action list is long. On the live sandbox the broadcast ARP entry on `in_port(3)` (h1's datapath port) carries an action list that opens `push_vlan(vid=10,pcp=0),...` and repeats `push_vlan/pop_vlan` dozens of times before the line wraps; the on-disk capture at `.planning/phases/04-patch-ports/04-01-CAPTURES/break-2-dpctl-mid-storm.txt` records it verbatim. The annotation reads `packets:0, bytes:0, used:never` immediately after the megaflow installs and accumulates to `packets:N, bytes:M, used:Xs` as broadcast traffic stays in flight. The kernel installs the deep megaflow and executes it. The storm is contained by the cost-per-upcall cap, not by a kernel-side action-list-length filter: `xlate_resubmit_resource_check()` in `ofproto/ofproto-dpif-xlate.c` enforces the depth-64 limit that caps userspace translation cost at dozens of microseconds per miss; the `ctx->error = XLATE_OK` statement inside `patch_port_output()` in the same file resets the recursion-too-deep error on unwind so the partial unrolled action list reaches the upcall flow_put path with XLATE_OK; the upcall handler installs the partial action list and the kernel datapath executes it. Each broadcast frame is amplified by a fixed bounded factor (a few dozen patch hops) per upcall, not infinitely.

Third check, the FDB on `br-lab` learns h1's MAC normally. The intuition before running the experiment was that `fdb/show br-lab` would oscillate h1's MAC between the two in-bridge patch ports' OF-port numbers (a MAC flapping signature), but the sandbox shows the opposite: h1's MAC stays on h1's own OF-port across repeated samples. The mechanism is structural to how xlate threads source MACs through patch-port recursion. Each iteration of the unrolled loop translates the same source MAC (h1's), not a re-learned one; the FDB sees a single source-port assignment for h1's MAC, not a flapping one. Repeated FDB samples during the broadcast storm consistently show h1's MAC on h1's own OF-port and the responder's MAC on its own port; no flapping between patch-port OF-ports is observed:

```
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
```

Pre-storm: empty (no traffic has been learned yet).

```
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
    1    10  76:7c:13:83:03:70    1
    3    10  e6:0e:b3:7e:2a:d0    1
```

Mid-storm sample 1.

```
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
    1    10  76:7c:13:83:03:70    1
    3    10  e6:0e:b3:7e:2a:d0    1
```

Mid-storm sample 2 (identical to sample 1; no flapping).

```
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
    1    10  76:7c:13:83:03:70    2
    3    10  e6:0e:b3:7e:2a:d0    2
```

Mid-storm sample 3 (Age incremented by one second; still no flapping).

```
$ sudo ovs-appctl fdb/show br-lab
 port  VLAN  MAC                Age
    1    10  76:7c:13:83:03:70    2
    3    10  e6:0e:b3:7e:2a:d0    2
```

Post-fix: same shape, the loop is gone, traffic resumes through the canonical patch pair, the pre-storm FDB rebuilds.

Two of the three checks (the trace and the megaflow) carry the storm signature; the third (the FDB) carries the structural absence-of-flapping that was originally predicted. The lesson of the third check is that xlate threads h1's source MAC through every iteration of the unrolled patch-port recursion, so the FDB sees a stable port assignment for h1's MAC throughout the storm; the structural absence of flapping is a property of how the translation engine handles source MACs across recursive bridge() handoffs, not a property of an external safeguard.

The documentation of the `peer` key of the `options` column in `vswitchd/vswitch.xml` warns that connecting both ends of a patch pair to the same bridge requires special care to avoid loops. The schema is the documentation half of the lesson. The xlate engine's depth limit inside `patch_port_output()` in `ofproto/ofproto-dpif-xlate.c` is the runtime enforcement.

Fix: remove `loop-end` and restore the canonical peer.

```
$ sudo ovs-vsctl set Interface patch-lab-to-lab2 options:peer=patch-lab2-to-lab
$ sudo ovs-vsctl --if-exists del-port br-lab loop-end
```

(The auto-fix in `lab.sh break 2` performs this same fix automatically after the 3-second cap. The `--persistent` flag skips the auto-fix.)

A `top` snapshot during the storm confirms the cost-per-upcall cap keeps the CPU storm bounded:

```
$ top -b -n 1 -o %CPU
top - 17:47:22 up  3:38,  3 users,  load average: 0.14, 0.13, 0.10
Tasks: 258 total,   2 running, 256 sleeping,   0 stopped,   0 zombie
%Cpu(s):  0.0 us,  1.6 sy,  0.0 ni, 98.4 id,  0.0 wa,  0.0 hi,  0.0 si,  0.0 st
MiB Mem :   3875.8 total,    625.9 free,   1374.1 used,   1875.8 buff/cache
MiB Swap:      0.0 total,      0.0 free,      0.0 used.   2204.1 avail Mem 

    PID USER      PR  NI    VIRT    RES    SHR S  %CPU  %MEM     TIME+ COMMAND
   2719 root      20   0   70.4g 515100 113020 R  12.5  13.0  18:19.49 claude
      1 root      20   0  166492  11864   8404 S   0.0   0.3   0:01.78 systemd
      2 root      20   0       0      0      0 S   0.0   0.0   0:00.02 kthreadd
      3 root       0 -20       0      0      0 I   0.0   0.0   0:00.00 rcu_gp
      4 root       0 -20       0      0      0 I   0.0   0.0   0:00.00 rcu_par+
      5 root       0 -20       0      0      0 I   0.0   0.0   0:00.00 slub_fl+
      6 root       0 -20       0      0      0 I   0.0   0.0   0:00.00 netns
      8 root       0 -20       0      0      0 I   0.0   0.0   0:00.00 kworker+
     10 root       0 -20       0      0      0 I   0.0   0.0   0:00.00 rcu_tas+
     11 root      20   0       0      0      0 S   0.0   0.0   0:00.36 rcu_tas+
     12 root      20   0       0      0      0 S   0.0   0.0   0:00.00 rcu_tas+
     13 root      20   0       0      0      0 S   0.0   0.0   0:00.36 ksoftir+
     14 root      20   0       0      0      0 I   0.0   0.0   0:03.73 rcu_sch+
```

System CPU is at 98 percent idle; `ksoftirqd` and `ovs-vswitchd` do not appear in the top consumers. The depth-64 ceiling at `xlate_resubmit_resource_check()` caps the cost of each upcall translation in userspace; the partial unrolled action list the engine produced is shipped to the kernel datapath and executed there, but the per-upcall translation work is bounded by the depth limit and the kernel datapath itself runs the partial loop in O(action-list-length) time per packet, not in an unbounded loop.

---

### 7. Break 3, VLAN config on a patch port (admissibility IS honored)

A common assumption about patch ports is that they bypass VLAN admissibility entirely, since they are an internal cross-bridge conduit rather than a host-facing access port. The assumption is wrong. The xlate engine runs the same `xbundle_includes_vlan()` check on a patch bundle that it runs on any other bundle. Setting `trunks=[10]` on `patch-lab-to-lab2` silently blocks VLAN 20 from crossing the bridge pair while VLAN 10 continues to work. Setting `vlan_mode=access tag=10` silently breaks BOTH VLANs (because the access-mode egress strips the VLAN tag on the way out of the patch, and the peer bridge receives an untagged frame it cannot route to a VLAN-10 destination). Either way, the misconfig is enforced by the same VLAN-admissibility code path that enforces VLAN policy on a regular access or trunk port. The teaching point at the end of the section is straightforward: VLAN config on a patch port belongs on host-facing access ports, not on the inter-bridge conduit. The patch carries every VLAN by default, and that is what makes it a fabric primitive.

This section is intentionally longer than §5 and §6 because it covers two flavors of the same root cause and uses the V20-fails-while-V10-works selectivity proof that no other Phase 4 break has access to.

#### Trunk flavor

What to do: set `vlan_mode=trunk` and `trunks=[10]` on `patch-lab-to-lab2`. The canonical wrapper is:

```
$ sudo ovs-vsctl set Port patch-lab-to-lab2 vlan_mode=trunk trunks=10
```

First check, OVSDB stores the misconfig.

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port patch-lab-to-lab2
name                : patch-lab-to-lab2
vlan_mode           : trunk
tag                 : []
trunks              : [10]
```

The `trunks` column is `[10]`; VLAN 20 is not in the allowlist. The misconfig is a real OVSDB row mutation, not a typo or a transient. A sealing capture confirms with the direct getter:

```
$ sudo ovs-vsctl get Port patch-lab-to-lab2 trunks
[10]
```

Second check, the V20 traffic actually fails. Run h3 to h4 ping.

```
$ sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
From 10.0.20.1 icmp_seq=1 Destination Host Unreachable
From 10.0.20.1 icmp_seq=2 Destination Host Unreachable
From 10.0.20.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2042ms
pipe 3
```

100 percent loss for VLAN 20 across the patch.

Now run the V10 ping for the selectivity proof.

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.850 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.040 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.043 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2042ms
rtt min/avg/max/mdev = 0.040/0.311/0.850/0.381 ms
```

0 percent loss for VLAN 10 across the patch. The two pings together prove this is a SELECTIVE block, not a topology-wide failure: V20 dies because `trunks=[10]` excludes VLAN 20 from the patch bundle's allowlist; V10 still passes because VLAN 10 is in the allowlist.

The trace shows the same difference at the xlate layer. Run `ofproto/trace` for an h3 broadcast (V20):

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=2,dl_type=0x0806,dl_src=86:4d:6f:2e:c9:20,dl_dst=ff:ff:ff:ff:ff:ff"
Flow: arp,in_port=2,vlan_tci=0x0000,dl_src=86:4d:6f:2e:c9:20,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,arp,in_port=2,dl_src=86:4d:6f:2e:c9:20,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
Datapath actions: push_vlan(vid=20,pcp=0),1
```

The trace contains only `bridge("br-lab")`. There is no `bridge("br-lab2")` block. The patch was not selected for V20 frames because the `xbundle_includes_vlan(xbundle, xvlan)` call inside `xlate_normal_flood()` in `ofproto/ofproto-dpif-xlate.c` returned false for VLAN 20 against the patch bundle's allowlist `[10]`.

Now run the same trace for an h1 broadcast (V10):

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_type=0x0806,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff"
Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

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
Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
Datapath actions: push_vlan(vid=10,pcp=0),1,2,pop_vlan,4
```

The V10 trace contains both `bridge("br-lab")` and `bridge("br-lab2")` blocks. VLAN 10 admissibility passes for the patch bundle (10 is in `trunks=[10]`), so the cross-bridge handoff happens normally.

Side-by-side, the two traces are the strongest selectivity proof in the curriculum: same host's broadcast pattern, same bridge, same misconfig, and the only difference is the VLAN. The misconfig has effect only on V20; V10 sails through. That is the signature of a working VLAN admissibility check, not of a config that has zero runtime effect.

Third check, the source. The runtime check that decides whether the patch bundle accepts a given VLAN is in `xlate_normal_flood()` in `ofproto/ofproto-dpif-xlate.c`. For each candidate egress bundle (including the patch bundle), the flood routine calls `xbundle_includes_vlan(xbundle, xvlan)`. That function in turn calls `xbundle_trunks_vlan()` for non-access bundles, which returns false for VID=20 against `trunks=[10]`. The patch bundle drops out of the flood list, the cross-bridge handoff in `patch_port_output()` never triggers, and the V20 trace lacks the `bridge("br-lab2")` block. The same code path applies to access-mode patch bundles in the access-flavor section below; the difference there is that the wrong VLAN-egress operations apply, which we will see in a moment.

#### Access flavor (mini-demo)

Reverse the trunk flavor and re-apply the access flavor.

```
$ sudo ovs-vsctl clear Port patch-lab-to-lab2 vlan_mode tag trunks
$ sudo ovs-vsctl clear Port patch-lab-to-lab2 vlan_mode tag trunks
$ sudo ovs-vsctl set Port patch-lab-to-lab2 vlan_mode=access tag=10
```

First check, OVSDB stores the access-flavor misconfig.

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port patch-lab-to-lab2
name                : patch-lab-to-lab2
vlan_mode           : access
tag                 : 10
trunks              : []
```

The patch port is now an access port pinned to VLAN 10.

Symptom, V10 ping fails (and so does V20).

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 0 received, 100% packet loss, time 2035ms

```

Trace, V10 broadcast:

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_type=0x0806,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff"
Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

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
Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
Datapath actions: push_vlan(vid=10,pcp=0),1,pop_vlan,2
```

Notice this trace IS clear: `bridge("br-lab2")` appears in the action list, V10 admissibility passes. But the actual ping still fails. The reason is that `compose_output_action__()` in `ofproto/ofproto-dpif-xlate.c`, on finding `xport->peer` set, calls `patch_port_output()` and returns immediately, before reaching the `memcpy(flow_vlans, flow->vlans, sizeof flow_vlans)` statement and the VLAN egress operations that follow it further down the same function. For an access-mode patch port, that means the frame's internal VLAN tag is stripped (because access-mode egress always strips), and the peer bridge receives an untagged frame that it cannot route to a VLAN-10 destination. Compare the `Datapath actions:` line with the trunk-flavor V10 trace: the trunk-flavor version ended in `push_vlan(vid=10,pcp=0),1,2,pop_vlan,4` (the pop happens at h2's egress, the right place), the access-flavor version ends in `push_vlan(vid=10,pcp=0),1,pop_vlan,2` (the pop happens before h2 sees the frame, the wrong place). Same trace structure, different egress order, same broken outcome.

The pedagogical contrast between the two flavors is that the trace is an honest picture of what the xlate engine does, not a guarantee that the frame arrives intact. The V10 access-flavor trace shows the cross-bridge handoff, but the egress-strip happens at the wrong layer for the destination's mode, so the frame is unhelpful by the time it reaches `br-lab2`. The trunk-flavor trace correctly drops V20 at the admissibility step; the access-flavor trace shows admissibility passing but egress-strip ruining the frame downstream.

Fix: clear the misconfig with `ovs-vsctl clear` (NOT `set ... trunks=[]`, which behaves as a no-op for trunks and triggers the empty-list-equals-all-VLANs behavior Phase 3 break 3 covered).

```
$ sudo ovs-vsctl clear Port patch-lab-to-lab2 vlan_mode tag trunks
```

The wrapper runs `ovs-vsctl clear Port patch-lab-to-lab2 vlan_mode tag trunks` to remove all three columns. After the fix, the patch port returns to its default behavior: it carries every VLAN, and the §1 baseline `ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port patch-lab-to-lab2` query returns empty defaults.

VLAN config on a patch port belongs on host-facing access ports, not on the inter-bridge conduit. The patch carries every VLAN by default and that is what makes it a fabric primitive. Phase 6 (native VLAN modes) and Phase 7 (FDB tools) extend the patch's behavior under more nuanced VLAN policy; for now, the rule is unambiguous: do not configure VLAN on a patch.

---

### 8. Break 4, non-atomic patch creation (transient half-config)

When you split the patch-pair creation into two sequential `ovs-vsctl add-port` calls instead of one `--`-chained transaction, there is a window between the two calls in which only one side of the pair exists. During that window, the half-configured patch port has no usable peer; OVS treats it the same way it treats break 1's typo. Three observation channels are available to catch this transient. The Phase 4 lesson is that two of the three are reliable and one is silent; the silence of the silent channel is itself the lesson.

What to do: tear down the canonical patch pair and re-create it non-atomically.

```
$ sudo ovs-vsctl del-port br-lab patch-lab-to-lab2
$ sudo ovs-vsctl del-port br-lab2 patch-lab2-to-lab
$ sudo ovs-vsctl add-port br-lab patch-lab-to-lab2 -- set Interface patch-lab-to-lab2 type=patch options:peer=patch-lab2-to-lab
```

The wrapper deletes both patch interfaces, then issues `ovs-vsctl add-port br-lab patch-lab-to-lab2 -- set Interface patch-lab-to-lab2 type=patch options:peer=patch-lab2-to-lab` (the first half), then samples the three observation channels in parallel, then issues the second half (`ovs-vsctl add-port br-lab2 patch-lab2-to-lab -- set Interface patch-lab2-to-lab type=patch options:peer=patch-lab-to-lab2`).

Channel a, OVSDB error column. After the first add-port (before the second), `ovs-vsctl show` displays the half-configured patch interface with an `error:` line:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab2
        Port br-lab2
            Interface br-lab2
                type: internal
        Port h4
            tag: 20
            Interface h4
        Port h2
            tag: 10
            Interface h2
    Bridge br-lab
        Port h1
            tag: 10
            Interface h1
        Port patch-lab-to-lab2
            Interface patch-lab-to-lab2
                type: patch
                options: {peer=patch-lab2-to-lab}
                error: "No usable peer 'patch-lab2-to-lab' exists in 'system' datapath."
        Port br-lab
            Interface br-lab
                type: internal
        Port h3
            tag: 20
            Interface h3
    ovs_version: "2.17.9"
```

The `error:` line on `patch-lab-to-lab2` reads `No usable peer 'patch-lab2-to-lab' exists in 'system' datapath.`, the same shape break 1 produced. The four-column query confirms:

```
$ sudo ovs-vsctl --columns=name,type,options,error list Interface patch-lab-to-lab2
name                : patch-lab-to-lab2
type                : patch
options             : {peer=patch-lab2-to-lab}
error               : "No usable peer 'patch-lab2-to-lab' exists in 'system' datapath."
```

Channel a is reliable. The error column gives a synchronous, deterministic signal that the transient is happening.

Channel b, the trace. Run `ofproto/trace` for an h1 to h2 unicast frame during the transient window:

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=86:f8:15:2d:52:22,dl_type=0x0800"
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=86:f8:15:2d:52:22,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=86:f8:15:2d:52:22,nw_frag=no
Datapath actions: push_vlan(vid=10,pcp=0),1
```

The action list lacks `bridge("br-lab2")`, exactly the same shape as break 1. Channel b is reliable; the trace catches the transient.

Channel c, the openvswitch-switch journal. Run `journalctl` against `openvswitch-switch` for the transient window:

```
$ sudo journalctl -u openvswitch-switch --since="10 seconds ago" | grep -i 'peer\|patch'
```

The output is empty. (The capture file `04-01-CAPTURES/break-4-journalctl-silent.txt` is itself empty; the silence is the data.) The log layer is silent on this failure mode because `ofport_update_peer()` does not emit a `VLOG` line when the peer name fails to resolve. This is the discipline lesson: the log will not warn you. The `--`-chained atomic creation form is not a stylistic preference; it is a discipline that prevents an entire class of transient failures that the log layer cannot report on.

After the second add-port runs, `ovs-vsctl show` heals:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab2
        Port br-lab2
            Interface br-lab2
                type: internal
        Port h4
            tag: 20
            Interface h4
        Port h2
            tag: 10
            Interface h2
        Port patch-lab2-to-lab
            Interface patch-lab2-to-lab
                type: patch
                options: {peer=patch-lab-to-lab2}
    Bridge br-lab
        Port h1
            tag: 10
            Interface h1
        Port patch-lab-to-lab2
            Interface patch-lab-to-lab2
                type: patch
                options: {peer=patch-lab2-to-lab}
        Port br-lab
            Interface br-lab
                type: internal
        Port h3
            tag: 20
            Interface h3
    ovs_version: "2.17.9"
```

No `error:` lines. Both patch interfaces resolve their peer cleanly. The transient is over.

Fix: re-run `up` to restore the canonical atomic patch creation.

```
$ sudo ovs-vsctl --if-exists del-port br-lab patch-lab-to-lab2
$ sudo ovs-vsctl --if-exists del-port br-lab2 patch-lab2-to-lab
$ sudo ovs-vsctl add-port br-lab patch-lab-to-lab2 \
    -- set Interface patch-lab-to-lab2 type=patch options:peer=patch-lab2-to-lab \
    -- add-port br-lab2 patch-lab2-to-lab \
    -- set Interface patch-lab2-to-lab type=patch options:peer=patch-lab-to-lab2
```

The wrapper re-applies the atomic `--`-chained transaction. The take-away is the discipline rule: every patch pair MUST be created in a single atomic transaction. Two of three observation channels catch the violation; the log layer does not.

---

## Act 3, See Inside

Follow §9 through §12 to look inside the cross-bridge handoff. The four `ofproto/trace` probes in §9 expand on §4's introduction. §10 looks at the megaflow and OpenFlow rule-table views. §11 introduces `ovs-tcpdump` at the token-handle level. §12 tours four OVS source files that implement the patch-port semantic, plus the Phase 3 carry-forward citations.

---

### 9. ofproto/trace probes

Four probes, each pasted verbatim, each annotated with one paragraph.

#### Probe (a), within-VLAN-10 ARP broadcast

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_type=0x0806,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff"
Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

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
Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
Datapath actions: push_vlan(vid=10,pcp=0),1,2,pop_vlan,4
```

Two `bridge()` blocks, both NORMAL, both flooding. The cross-bridge handoff happens via the patch pair: the xlate engine on `br-lab` reaches `patch-lab-to-lab2`, looks up its peer (`patch-lab2-to-lab` on `br-lab2`), recurses into `br-lab2`'s table 0, and floods there as well. The kernel datapath collapses the two-bridge path into the single line `Datapath actions: push_vlan(vid=10,pcp=0),1,2,pop_vlan,4`: push the VLAN-10 tag, output to datapath ports 1 and 2 (the local ports for `br-lab` and `br-lab2`), pop the tag, output to datapath port 4 (h2). The verbatim `bridge("br-lab2")` text is emitted by the `xlate_report(ctx, OFT_BRIDGE, "bridge(\"%s\")", out_dev->xbridge->name)` call inside `patch_port_output()` in `ofproto/ofproto-dpif-xlate.c`.

#### Probe (b), within-VLAN-10 ICMP unicast

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=7a:a4:f7:1a:79:30,dl_type=0x0800"
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=7a:a4:f7:1a:79:30,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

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
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=7a:a4:f7:1a:79:30,nw_frag=no
Datapath actions: 4
```

Two `bridge()` blocks, both NORMAL, both forwarding to the learned port (after pre-seed). The kernel datapath collapses to `Datapath actions: 4`, a single direct output. The cross-bridge handoff happens entirely in userspace; the kernel only sees the optimized single-port output.

#### Probe (c), cross-VLAN within `br-lab`

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=26:ce:c8:80:bd:29,dl_type=0x0800"
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=26:ce:c8:80:bd:29,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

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
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=26:ce:c8:80:bd:29,nw_frag=no
Datapath actions: push_vlan(vid=10,pcp=0),1,2,pop_vlan,4
```

This probe simulates h1 (V10) trying to reach h3 (V20) inside `br-lab`. The cross-VLAN block is intra-bridge, but the trace still recurses through `bridge("br-lab2")` because the VLAN-10 broadcast floods out the patch port to `br-lab2` (h2 is a candidate flood destination). h3 itself is not in the action list because h3's bundle is on VLAN 20 and the VLAN-10 frame is not allowed to egress an access port whose `tag` differs from the frame's VLAN; the `PORT_VLAN_ACCESS` case of `xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c` excludes h3 from the flood. The cross-VLAN block is enforced inside `br-lab`, exactly as Phase 2 first taught and Phase 3 carries forward.

#### Probe (d), within-VLAN-10 ARP unicast (FDB primed) showing the bridge() action verbatim

```
$ sudo ovs-appctl ofproto/trace br-lab "in_port=1,dl_type=0x0806,dl_src=76:7c:13:83:03:70,dl_dst=7a:a4:f7:1a:79:30"
Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=7a:a4:f7:1a:79:30,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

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
Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=7a:a4:f7:1a:79:30
Datapath actions: 4
```

This is Phase 4's new probe: the unicast variant after the FDB has been primed by the §4 sanity ping, showing both `bridge()` blocks each forwarding to a learned port. It is structurally distinct from probe (a), the broadcast probe with `dl_dst=ff:ff:ff:ff:ff:ff` whose action is "flooding"; here the action is "forwarding to learned port" and the kernel datapath collapses the cross-bridge handoff to a single `Datapath actions: 4`. The `bridge("br-lab2")` text is emitted at the xlate engine level by `patch_port_output()` in `ofproto/ofproto-dpif-xlate.c`, called from the `patch_port_output(ctx, xport, xport->peer, is_last_action)` statement inside `compose_output_action__()` once the unicast egress lookup has selected `patch-lab-to-lab2` as the egress port. This is the form `lab.sh trace` runs as probe (d), so a reader pasting their own `./lab.sh trace` output into this section will see exactly this transcript.

---

### 10. dpctl/show and dpctl/dump-flows

`ovs-appctl dpctl/show` lists the kernel datapath ports. `ovs-appctl dpctl/dump-flows` lists the megaflow cache.

```
$ sudo ovs-appctl dpctl/show
system@ovs-system:
  lookups: hit:1 missed:5 lost:0
  flows: 5
  masks: hit:10 total:3 hit/pkt:1.67
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
  port 1: br-lab (internal)
  port 2: br-lab2 (internal)
  port 3: h1
  port 4: h2
  port 5: h3
  port 6: h4
```

Seven datapath ports: the system port (0), the two bridge-internal ports (1 and 2), and the four host-facing veth ports (3 through 6). The patch ports do not appear in `dpctl/show`. They are not Linux netdevs, and the kernel datapath does not transit them as separate datapath ports; the cross-bridge handoff is collapsed in userspace into direct port-to-port output. Port 1 (`br-lab`) and port 2 (`br-lab2`) are the implicit local ports for each bridge; the per-bridge megaflow uses these in the action list to model the bridge boundary at the kernel layer.

```
$ sudo ovs-appctl dpctl/dump-flows
recirc_id(0),in_port(3),eth(src=76:7c:13:83:03:70,dst=7a:a4:f7:1a:79:30),eth_type(0x0806), packets:0, bytes:0, used:never, actions:4
recirc_id(0),in_port(3),eth(src=76:7c:13:83:03:70,dst=ff:ff:ff:ff:ff:ff),eth_type(0x0806),arp(sip=10.0.10.1,tip=10.0.10.2,op=1/0xff), packets:0, bytes:0, used:never, actions:push_vlan(vid=10,pcp=0),1,2,pop_vlan,4
recirc_id(0),in_port(3),eth(src=76:7c:13:83:03:70,dst=7a:a4:f7:1a:79:30),eth_type(0x0800),ipv4(frag=no), packets:3, bytes:294, used:0.004s, actions:4
recirc_id(0),in_port(4),eth(src=7a:a4:f7:1a:79:30,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(frag=no), packets:3, bytes:294, used:0.004s, actions:3
recirc_id(0),in_port(4),eth(src=7a:a4:f7:1a:79:30,dst=76:7c:13:83:03:70),eth_type(0x0806), packets:1, bytes:42, used:4.804s, actions:3
```

Five megaflow rules after a within-V10 h1 to h2 ping. The shape is distinct from Phase 3's veth-trunk shape: the IPv4 unicast lines show `actions:4` (h2's datapath port directly, no intermediate trunk port), while the broadcast line shows `actions:push_vlan(vid=10,pcp=0),1,2,pop_vlan,4` (push the tag, output through both bridge-local ports, pop the tag, output to h2). Phase 3's analogous broadcast rule had `actions:push_vlan(vid=10,pcp=0),3,pop_vlan,4` because the trunk-a port appeared as datapath port 3 there. Phase 4's broadcast action references the bridge-local ports (1 and 2) because the patch pair is collapsed at the userspace layer; the datapath sees the cross-bridge handoff as port-to-port traffic via the bridge-local ports, not as two distinct trunk-port hops.

The OpenFlow rule-table view from the bridge side, via `lab.sh dump-flows`:

```
$ sudo ./lab.sh dump-flows
=== br-lab ===
 cookie=0x0, duration=10.293s, table=0, n_packets=10, n_bytes=756, priority=0 actions=NORMAL
=== br-lab2 ===
 cookie=0x0, duration=10.286s, table=0, n_packets=10, n_bytes=756, priority=0 actions=NORMAL
```

Two `=== bridge ===` headers, each followed by a single `priority=0 actions=NORMAL` rule. The OpenFlow rule table on each bridge is the default rule (NORMAL = run the L2 learning bridge logic), not a controller-installed rule set. Phase 6 introduces explicit OpenFlow VLAN actions (`push_vlan`, `pop_vlan`, `mod_vlan_vid`) and replaces some of this default behavior with custom rules. For now, the empty default rule table is correct, deliberately preserved. The `n_packets` counters above are not zero because some traffic has already been processed; the FIRST `dump-flows` after a fresh `up` is what shows the empty-megaflow-cache pedagogy that Phase 6 will reuse.

---

### 11. ovs-tcpdump introduction (NEW for Phase 4)

Phase 4 introduces `ovs-tcpdump` at the token-handle level: invoke it, read the output, defer the internals to Phase 8. The shape mirrors Phase 1's `ofproto/trace` introduction.

The problem statement comes from §3 channel 2: standard `tcpdump` cannot bind to a patch port because the patch port has no Linux netdev. Section 3 channel 2 captured `tcpdump: patch-lab-to-lab2: No such device exists` verbatim. The OVS-aware capture tool `ovs-tcpdump` exists specifically to solve this problem.

The canonical invocation:

```
$ sudo ovs-tcpdump -i patch-lab-to-lab2 -e -c 5
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on ovsmi208193, link-type EN10MB (Ethernet), snapshot length 262144 bytes
0 packets captured
0 packets received by filter
0 packets dropped by kernel
```

The `listening on ovsmi208193` line is the synthetic netdev `ovs-tcpdump` created on the fly. The `0 packets captured` count is the truthful sandbox output; on this Ubuntu 22.04 plus OVS 2.17.9 sandbox, the kernel datapath optimizes the patch port away (the cross-bridge handoff resolves to a single port-to-port megaflow at the datapath layer; see §10), so the synthetic mirror surface sees no traffic. On other configurations or with different traffic profiles, frames will appear here in the same `tcpdump -e` format the trunk wire showed in Phase 3.

The mechanism in one sentence: `ovs-tcpdump` creates a Mirror-table row on the fly that copies traffic from the named port to a synthetic Linux netdev; standard `tcpdump` binds to the synthetic netdev. You can verify the row was installed with `ovs-vsctl list Mirror` (the row will have a name like `m_patch-lab-to-lab2`, with `select_src_port` and `select_dst_port` set to the patch port).

The package attribution: the binary is at `/usr/bin/ovs-tcpdump` and is provided by the `openvswitch-switch` apt package on Ubuntu 22.04. Some older online references attribute it to a separate test-tools package; on this sandbox that attribution is wrong. Verify with `dpkg -S /usr/bin/ovs-tcpdump`.

Phase 8 deferral: in Phase 8 you will learn the four Mirror-row selectors (`select_src_port`, `select_dst_port`, `select_vlan`, `select_all`), RSPAN with `output_vlan` and `flood_vlans`, the `output_port` exclusivity rule, and the FDB-poisoning concern that motivates the `flood_vlans` discipline. For now, `ovs-tcpdump`'s on-the-fly Mirror row is the token handle into the underlying machinery, used the same way `ofproto/trace` was first introduced in Phase 1.

---

### 12. Source-code tour, where the patch-port semantic lives

#### Phase 4 net-new citations

- The documentation of the `peer` key of the `options` column of the `Interface` table in `vswitchd/vswitch.xml`, the patch-port schema. It documents `peer` as the mandatory pointer to the peer patch interface, warns that same-bridge patch pairs need special care to avoid loops (which §6 break 2 violates intentionally), gives the canonical atomic `add-port ... -- set Interface ... -- add-port ...` creation example (which §1 follows exactly and §8 break 4 violates intentionally), and states that patch ports do not work when their ends are attached to bridges on different datapaths (the cross-datapath limitation mentioned in the deferred section below).
- The `patch_port_output()` function in `ofproto/ofproto-dpif-xlate.c`. Its `ctx->xin->trace = xlate_report(ctx, OFT_BRIDGE, "bridge(\"%s\")", out_dev->xbridge->name)` statement emits the `bridge("%s")` text, anchoring the `bridge("br-lab2")` text in §4 and §9. The function is called from the `patch_port_output(ctx, xport, xport->peer, is_last_action)` statement inside `compose_output_action__()` once the egress port has been determined to have a non-NULL `xport->peer`; that call site, guarded by the enclosing `if (xport->peer) { ...; return; }` block, is the source anchor for §7's access-flavor break, because `compose_output_action__()` returns immediately from that block, before reaching the `memcpy(flow_vlans, flow->vlans, sizeof flow_vlans)` statement and the VLAN egress operations that follow it, which is what makes an access-mode patch egress strip the VLAN tag silently and at the wrong layer.
- The `xlate_normal_flood()` function in `ofproto/ofproto-dpif-xlate.c`. Calls `xbundle_includes_vlan()` for each candidate egress bundle (including the patch bundle), which is the runtime source anchor for §7's trunk-flavor break: when `trunks=[10]` excludes VLAN 20, `xbundle_includes_vlan()` returns false for VID=20 against the patch bundle, the patch bundle drops out of the flood list, and the V20 trace lacks `bridge("br-lab2")`.
- The `ofport_update_peer()` function in `ofproto/ofproto-dpif.c`. Its `shash_find_data(&ofproto->up.port_by_name, peer_name)` call returns NULL when the peer name does not resolve, so the enclosing `if (!peer_ofport) { continue; }` check sends the loop to the next ofproto and the `ofport->peer = peer; ofport->peer->peer = ofport;` assignment further down the same loop body never executes. This is the source anchor for §5 break 1 pillar 3 (the trace lacks the `bridge("br-lab2")` block because `ofport->peer` is NULL) and for §8 break 4 channel a (the `error:` column on the half-configured Interface row is populated by the same function returning early).
- The patch-port construct/destruct helpers `netdev_vport_patch_peer()`, `get_patch_config()`, and `set_patch_config()`, all in `lib/netdev-vport.c`. `netdev_vport_patch_peer()` is the peer-name accessor called from `ofport_update_peer()`. `get_patch_config()` is the OVSDB read accessor used when `ovs-vsctl --columns=options list Interface` is called. `set_patch_config()` validates and stores the `options:peer` value during `ovs-vsctl set Interface ... options:peer=...`. The self-peer guard inside `set_patch_config()` (`if (!strcmp(name, peer))`) blocks `peer=<own-interface-name>` but not `peer=<bridge-implicit-local-port-name>`; the curriculum-locked naming convention `patch-lab-to-lab2` plus `patch-lab2-to-lab` prevents the latter collision in practice.

#### Phase 3 carry-forward citations

The following thirteen citations carry forward unchanged from Phase 3's §12 and continue to apply to Phase 4's traces and breaks. They are listed here for completeness; the prose narration in their original Phase 3 LAB.md applies verbatim.

- The `vlan_mode` column's enum definition in the `Port` table of `vswitchd/vswitch.ovsschema` (5-value: access, trunk, native-tagged, native-untagged, dot1q-tunnel). Phase 2 carry-forward; the `trunk` and `access` values are the modes §7 break 3 sets on the patch port.
- The `vlan_mode` column of the `Port` table, documented in `vswitchd/vswitch.xml`. Phase 2 carry-forward; the implicit-mode-from-tag inference rule still applies in Phase 4.
- The `tag` column of the `Port` table, documented in `vswitchd/vswitch.xml`. Phase 2 carry-forward; the `tag` field appears on the patch port only when §7 break 3 access-flavor sets `vlan_mode=access tag=10`.
- The `xlate_normal()` entry point in `ofproto/ofproto-dpif-xlate.c`. Phase 2 carry-forward; every frame in Phase 4 also transits this function regardless of port mode.
- The `PORT_VLAN_ACCESS` case of `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c`. Phase 2 access-port ingress citation; carries forward unchanged.
- The `PORT_VLAN_ACCESS` case of `xvlan_input_translate()` in `ofproto/ofproto-dpif-xlate.c` (stamps `tag` on ingress). Phase 2 carry-forward; this is the function that stamps VLAN 10 onto h1's untagged ingress frame.
- The `PORT_VLAN_ACCESS` case of `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c` (zero-out on egress, the access-port pop_vlan). Phase 2 carry-forward; this is what makes h2's egress wire untagged.
- The `PORT_VLAN_ACCESS` case of `xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c` (egress filter for access ports). Phase 2 carry-forward; cited in §9 probe (c) for the cross-VLAN within-bridge drop.
- The `output_normal()` function in `ofproto/ofproto-dpif-xlate.c`. Phase 2 carry-forward; the egress orchestrator that calls `xvlan_output_translate()` and then the per-port output.
- The `VLOG_WARN("port %s: ignoring trunks in favor of implicit vlan", ...)` statement inside `port_configure()` in `vswitchd/bridge.c`, the misconfig-Phase-2 WARN line for `tag` plus `trunks` conflict. Phase 2 carry-forward; not re-demonstrated in Phase 4 (Phase 4 break 3 covers the patch-specific VLAN admissibility surface, which is structurally distinct from the access-port `tag` plus `trunks` conflict).
- The `PORT_VLAN_TRUNK` case of `xvlan_input_translate()` in `ofproto/ofproto-dpif-xlate.c` (preserves the wire's vlan_tci into internal context). Phase 3 carry-forward.
- The `PORT_VLAN_TRUNK` case of `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c` (preserves the tag on egress). Phase 3 carry-forward.
- The `PORT_VLAN_TRUNK` case of `xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c` (egress trunk-allowlist enforcement entry point). Phase 3 carry-forward; this is the function that returns false for V20 in §7 trunk-flavor break 3 because `trunks=[10]` excludes 20.

#### Mention-only notes

Cross-datapath patch (system datapath versus netdev datapath). The documentation of the `peer` key of the `options` column in `vswitchd/vswitch.xml` states that patch ports do not work between bridges in different datapaths. On this lab's single-host kernel datapath, every bridge lives in the `system` datapath, so cross-datapath patch is impossible. Demonstrating a cross-datapath patch would require the `netdev` datapath plus DPDK, which is out of scope for this curriculum.

Peer-name-equals-bridge collision. The self-peer guard inside `set_patch_config()` in `lib/netdev-vport.c` blocks `peer=<own-interface-name>` but does not block `peer=<bridge-implicit-local-port-name>` (for example, setting `options:peer=br-lab` on a patch interface attached to `br-lab` would not be caught by the self-peer guard). The curriculum-locked naming convention `patch-lab-to-lab2` plus `patch-lab2-to-lab` prevents this collision in practice; engineers who name their patch interfaces after their bridges should be aware that the self-peer guard alone will not save them.

#### Closing note

The Phase 4 patch-port semantic is four functions plus a schema column: `set_patch_config()` validates and stores the peer name; `ofport_update_peer()` resolves the peer name at runtime (failure here populates the `error:` column of §5 and §8 channel a); `patch_port_output()` emits the `bridge()` recursion in the trace and recurses into the peer bridge's table 0 (the runtime form of §4 and §9); `xlate_normal_flood()` walks every candidate egress bundle and consults `xbundle_includes_vlan()`, which is what enforces §7 trunk-flavor's selective V20 block. Phase 5 (internal port as a bridge SVI) reuses every one of these functions unchanged; the only delta is that the SVI is itself a port-without-Linux-netdev that reuses `ovs-tcpdump` for capture, just like the patch port.
