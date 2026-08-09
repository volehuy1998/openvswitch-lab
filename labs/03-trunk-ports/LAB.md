# Lab 03: Trunk Ports

## Coming from Cisco

If you have configured trunk ports on a Cisco Catalyst 2960 (or any IOS / IOS-XE switch)  - 
the port that carries the cable between two access switches and multiplexes multiple VLANs
across that one fiber  -  the OVS trunk-port construct will feel familiar in intent and
mostly familiar in syntax. The end state is the same: a switch port that carries multiple
802.1Q-tagged VLANs on the wire, with a per-port allowlist of which VLAN IDs are permitted.
The plumbing is different in two ways: (1) on a real switch the trunk is a physical RJ-45
or fiber socket, on OVS the trunk is one end of a Linux veth pair attached to an OVS
bridge; (2) the wire between the two bridges is the OTHER end of that veth pair, attached
to the second bridge. Two switches, one cable, two VLANs riding it  -  same mental model,
different physical substrate.

```
! Cisco IOS                                       # OVS / netns
interface GigabitEthernet0/24                     ip link add trunk-a type veth peer name trunk-b
  description Trunk to neighboring access switch  ip link set trunk-a up
                                                  ip link set trunk-b up
                                                  ovs-vsctl add-port br-lab trunk-a
                                                  ovs-vsctl add-port br-lab2 trunk-b
  switchport mode trunk                           ovs-vsctl set Port trunk-a vlan_mode=trunk
  switchport trunk allowed vlan 10,20             ovs-vsctl set Port trunk-a trunks=10,20
                                                  ovs-vsctl set Port trunk-b vlan_mode=trunk
                                                  ovs-vsctl set Port trunk-b trunks=10,20
```

The Cisco column is three lines because the physical interface and the cable already exist
 -  the chassis provides the L1 socket and the operator plugs in a fiber. The OVS column is
nine lines because we are also creating the cable itself (`ip link add trunk-a type veth
peer name trunk-b` creates a single veth pair: two Linux interfaces with a kernel-provided
back-to-back link between them) and plugging both ends into their respective bridges
(`ovs-vsctl add-port br-lab trunk-a` plugs one end into bridge 1; `ovs-vsctl add-port
br-lab2 trunk-b` plugs the OTHER end into bridge 2). Once both ends are in place, the
last four lines are the direct analogue of the Cisco `switchport mode trunk` / `switchport
trunk allowed vlan 10,20` pair, applied to BOTH ends because OVS does not auto-negotiate
trunk parameters.

### Mental-model bridge

| OVS construct | Cisco IOS analogue | What it represents |
|---------------|---------------------|---------------------|
| `bridge br-lab` + `bridge br-lab2` | two access-layer switches (e.g., two Catalyst 2960s) | the two physical switch chassis on either end of the trunk |
| veth pair (`trunk-a` ↔ `trunk-b`) | the trunk fiber between the two switches | the wire that carries multiple VLANs |
| `vlan_mode=trunk` | `switchport mode trunk` | this port carries multiple VLANs, each tagged with its VID on the wire |
| `trunks=10,20` | `switchport trunk allowed vlan 10,20` | the explicit allow-list of VLANs that this trunk accepts/forwards |
| `trunks=[]` (empty) | (Cisco default before any `switchport trunk allowed vlan`) | **all VLANs allowed by default  -  STRONGEST direct map of empty-list-means-all; centerpiece of break 2 / B3** |
| `vlan_mode=access tag=N` | `switchport mode access` + `switchport access vlan N` | host-port  -  Phase 2 carry-forward (h1/h2 access tag=10; h3/h4 access tag=20) |

### What does NOT map

Cisco's Dynamic Trunking Protocol (DTP) auto-negotiation between switches has NO equivalent
in OVS. Both ends MUST be explicitly configured `vlan_mode=trunk` (or `vlan_mode=access`);
there is no auto-negotiate. A Cisco engineer used to "put both ports in dynamic auto and
they figure it out" must un-learn that for OVS. Cisco's `switchport trunk native vlan` (and
the `[tag]` modifier for `native-tagged` semantics) is a Phase 4 topic  -  Phase 3 covers
pure trunk ports only; we'll meet native-VLAN modes in Phase 4. Cisco's `switchport trunk
allowed vlan add 30` (additive form) has no native OVS equivalent  -  `ovs-vsctl set Port
trunk-a trunks=10,20,30` is REPLACEMENT-set semantics: each `set` overwrites the full list,
so the entire set is replaced rather than appended. Cisco engineers who rely on `add`
regularly need to compose the new full list manually before issuing the `set` command.

This lab teaches trunk-port VLAN configuration across three skill axes: configure (Act 1  - 
build the two-bridge + veth-trunk topology and prove 802.1Q tags appear on the trunk wire),
troubleshoot (Act 2  -  four canonical trunk misconfigs including the empty-trunks-allow-all
trap and the asymmetric access/trunk failure that a Cisco engineer will recognize from
real-world misconfigured switches), debug (Act 3  -  three ofproto/trace probes plus the
kernel megaflow view via `ovs-appctl dpctl/dump-flows` plus the NEW `ovs-ofctl dump-flows
--names` OpenFlow-rule-table view, introduced in this phase). The two-bridge + veth-pair
topology is the OVS analogue of "two access switches connected by a fiber trunk between
them"  -  the closest analogy a Cisco-trained engineer can recognize. The trunk wire is the
FIRST place in the curriculum where 802.1Q tags are visible to `tcpdump`.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at
`/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it
refers to, followed by the file that holds it, so you can find it with `grep -n` regardless
of which version you have checked out.

---

## Act 1  -  Build

**Axis: CFG (configure)**  -  Follow §1-§4 to build the working two-bridge + veth-trunk +
4-host topology, prove forwarding within and across both VLANs (now traversing the trunk),
and capture the FIRST 802.1Q-tagged frames in the curriculum on the trunk wire.

---

### 1. Build the two-bridge + veth-trunk + 4-host topology

Run `./lab.sh up` from the `labs/03-trunk-ports/` directory. The script calls `down` first
(idempotent), then builds `br-lab` + `br-lab2` + the `trunk-a`↔`trunk-b` veth pair + four
netns hosts split 2+2 across the bridges + per-port VLAN config + a cross-VLAN static
route on `h1`.

```
$ sudo ./lab.sh up
Topology up. Run './lab.sh verify' to confirm trunk-traversing L2 forwarding on both VLANs.
```

-> note: lab.sh runs `down` first to guarantee idempotence (D-09 Pattern 4 carry-forward).
  Running `up` twice produces a clean working topology with zero errors and no leftover
  state.

-> note: TWO bridges (`br-lab` + `br-lab2`) are created; they are linked by a regular Linux
  veth pair (`trunk-a` ↔ `trunk-b`), NOT an OVS patch port. Why veth not patch? OVS patch
  ports have NO Linux interface to `tcpdump -e` against  -  the wire is purely OVS-internal
   -  they fail TRK-01 SC #1 ("tcpdump shows 802.1Q tags on the trunk wire") on its face.
  The veth pair gives a real Linux interface that `sudo tcpdump -e -i trunk-a` can see, and
  is the closest analogue to "two physical access switches connected by a fiber trunk
  between them" that a Cisco-trained engineer would recognize (D-Phase3-01).

-> note: each trunk end is configured with both `vlan_mode=trunk` and `trunks=10,20`
  explicitly. The `trunks=10,20` alone would induce trunk mode by inference, but explicit
  `vlan_mode=trunk` locks intent in OVSDB and matches the Cisco sidebar's `switchport mode
  trunk` line (defensive D-23 logic; Phase 2 carry-forward applied to trunk ports  -  the
  OVSDB row is unambiguous regardless of any future inference-path changes).

-> note: the cross-VLAN static route `10.0.20.1/32 dev h1-eth0` inside h1's netns is kept
  verbatim from Phase 2  -  Phase 3 verify Pair 3 still uses h1->h3 within `br-lab` as the
  negative-path check (h3 stays on `br-lab` in Phase 3; the within-bridge cross-VLAN
  narrative carries forward unchanged).

Now show the resulting two-bridge topology:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab
        Port h3
            tag: 20
            Interface h3
        Port trunk-a
            trunks: [10, 20]
            Interface trunk-a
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
        Port trunk-b
            trunks: [10, 20]
            Interface trunk-b
        Port h2
            tag: 10
            Interface h2
        Port br-lab2
            Interface br-lab2
                type: internal
    ovs_version: "2.17.9"
```

-> note: TWO `Bridge` blocks now appear  -  `Bridge br-lab` (with `h1`, `h3`, `trunk-a`,
  internal) and `Bridge br-lab2` (with `h2`, `h4`, `trunk-b`, internal). The split host
  placement (h1+h3 on `br-lab`; h2+h4 on `br-lab2`) means EVERY within-VLAN happy-path
  flow traverses the trunk wire (h1↔h2 V10 across the trunk; h3↔h4 V20 across the trunk)
   -  the trunk is exercised by every verify check, not by some special demo subcommand
  (D-Phase3-02). The full bridge UUID `4acdd2b3-caa3-4f52-bf68-aad07bb80e89` (36
  characters) is the OVSDB row identifier emitted verbatim by `ovs-vsctl show` (D-19).

-> note: `ovs-vsctl show` displays only `tag: N` for access ports and `trunks: [10, 20]`
  for trunk ports  -  `vlan_mode` is NOT printed in `show` output. Use the `--columns` form
  below to see `vlan_mode` explicitly.

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port h1 h2 h3 h4 trunk-a trunk-b
name                : h1
vlan_mode           : access
tag                 : 10
trunks              : []

name                : h2
vlan_mode           : access
tag                 : 10
trunks              : []

name                : h3
vlan_mode           : access
tag                 : 20
trunks              : []

name                : h4
vlan_mode           : access
tag                 : 20
trunks              : []

name                : trunk-a
vlan_mode           : trunk
tag                 : []
trunks              : [10, 20]

name                : trunk-b
vlan_mode           : trunk
tag                 : []
trunks              : [10, 20]
```

-> note: SIX per-port blocks. Hosts h1/h2 show `vlan_mode : access, tag : 10`; h3/h4 show
  `vlan_mode : access, tag : 20`; trunk-a/trunk-b show `vlan_mode : trunk, trunks : [10,
  20]`. RESEARCH F6 carry-forward: this command MUST be paired with `ovs-vsctl show` in
  every Act 2 misconfig diagnosis section because `show` alone hides `vlan_mode`  -  and
  on a misconfigured access/trunk asymmetry (break 4 / B1a), `vlan_mode` is the single
  most diagnostic field.

---

### 2. Verify forwarding within and across VLANs (trunk-traversing happy paths + within-bridge cross-VLAN block)

Three sub-blocks corresponding to the three D-29 representative pairs.

**Pair 1  -  within VLAN 10 (h1 -> h2 happy path; ACROSS the trunk):**

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.938 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.081 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.150 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2006ms
rtt min/avg/max/mdev = 0.081/0.389/0.938/0.388 ms
```

-> note: 0% packet loss; the frames cross the trunk wire (visible in §3 D1 capture). The
  first packet's latency (0.938 ms) is noticeably higher than the subsequent two
  (0.081 ms, 0.150 ms): this is the MAC-learning slow path THROUGH THE TRUNK on the
  first frame, then the megaflow fast path on subsequent frames. The slow-vs-fast-path
  contrast is amplified compared to Phase 2 because the frame now traverses
  `xlate_normal()` on TWO bridges (br-lab on ingress, br-lab2 on the trunk-b ingress),
  not one.

**Pair 2  -  within VLAN 20 (h3 -> h4 happy path; ACROSS the trunk):**

```
$ sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=1.04 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.043 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.047 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2009ms
rtt min/avg/max/mdev = 0.043/0.377/1.043/0.470 ms
```

-> note: VLAN 20 is a first-class peer; this ping also crosses the trunk wire (visible in
  §3 D2 capture). Same shape as Pair 1; proves trunks distinguish VLANs by tag, not by
  content. Same slow-then-fast first-packet latency profile.

**Pair 3  -  cross-VLAN within `br-lab` (h1 -> h3 negative path; D-25 three-pillar proof; Phase 2 CARRY-FORWARD):**

- **Pillar 1**  -  ping must fail with `Destination Host Unreachable` (NOT `Network is
  unreachable`; the static route on h1 lets the frame reach OVS, and OVS is what drops it).

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.20.1
PING 10.0.20.1 (10.0.20.1) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.1 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2041ms
pipe 3
```

-> note: 100% packet loss; the literal phrase `Destination Host Unreachable` appears 3
  times (one per echo attempt). The drop happens at OVS  -  the frame reaches the bridge,
  the cross-VLAN ARP for `10.0.20.1` is contained inside VLAN 10 by the `PORT_VLAN_ACCESS`
  case of `xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c` (which requires the
  candidate bundle's VLAN to equal the frame's VID), h3's bundle is on VLAN 20, so the ARP
  is never delivered to h3 and h1 never learns h3's MAC.

- **Pillar 2**  -  `tcpdump -e` on h3-eth0 must be silent for h1's MAC during the same
  ping window. Documented inline in the `lab.sh verify` block below.

- **Pillar 3**  -  `ofproto/trace` from h1 with `dl_dst=ff:ff:ff:ff:ff:ff,nw_dst=10.0.20.1`
  must show an action list that does NOT include h3's DP port. **Forward reference:** see
  Act 3 §9 probe (c).

Now run all three pairs end-to-end via `lab.sh verify` (the D-29 acceptance gate):

```
$ sudo ./lab.sh verify
=== Pair 1 (within VLAN 10)  -  Criterion 1: ARP resolution ===
PASS: h1 has ARP entry for h2 (10.0.10.2)
=== Pair 1 (within VLAN 10)  -  Criterion 2: Ping h1 -> h2 ===
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.081 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.045 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.052 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2032ms
rtt min/avg/max/mdev = 0.045/0.059/0.081/0.015 ms
PASS: ping h1 -> h2 succeeded (0% packet loss)
=== Pair 1 (within VLAN 10)  -  Criterion 3: Frames are untagged on access wire (no 802.1Q) ===
tcpdump: listening on h1-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PASS: no 802.1Q tag found on h1-eth0  -  frames are untagged on the access wire
=== Pair 2 (within VLAN 20)  -  Criterion 1: ARP resolution ===
PASS: h3 has ARP entry for h4 (10.0.20.2)
=== Pair 2 (within VLAN 20)  -  Criterion 2: Ping h3 -> h4 ===
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.027 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.040 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.048 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2030ms
rtt min/avg/max/mdev = 0.027/0.038/0.048/0.008 ms
PASS: ping h3 -> h4 succeeded (0% packet loss)
=== Pair 2 (within VLAN 20)  -  Criterion 3: Frames are untagged on access wire (no 802.1Q) ===
tcpdump: listening on h3-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PASS: no 802.1Q tag found on h3-eth0  -  frames are untagged on the access wire
=== Pair 3 (cross-VLAN block)  -  Pillar 1: ping h1 -> h3 must fail ===
PING 10.0.20.1 (10.0.20.1) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.1 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2033ms
pipe 3
PASS: cross-VLAN ping failed as expected (100% packet loss / Destination Host Unreachable)
=== Pair 3 (cross-VLAN block)  -  Pillar 2: tcpdump on h3-eth0 must be silent for h1's MAC ===
PASS: tcpdump on h3-eth0 captured no frames with h1's MAC (76:7c:13:83:03:70)  -  VLAN isolation holds
=== All three D-29 representative checks passed (D-18 happy-path × 2; D-25 negative-path × 1) ===
```

-> note: `lab.sh verify` is the D-29 representative-check acceptance gate for Phase 3  - 
  not exhaustive (it does not enumerate every host pair × every direction), just
  representative (one happy-path-per-mode + one negative-path). The pass criteria match
  Phase 2 verbatim: ARP resolved, 0% loss, no 802.1Q tag on access wire, plus the cross-
  VLAN ping fails AND the destination's wire is silent for the source MAC. The empty-
  pcap-discipline triad (RESEARCH §7.4 / WR-01) is honored inside the verify Pillar 2
  check  -  silence is proven by an explicit tcpdump filter and an explicit `0 packets
  captured` count, not assumed by absence of stdout.

---

### 3. Capture frames on the wire  -  proof of trunk multiplexing and tag preservation

This is the centerpiece pedagogical section of Act 1. Four-capture sequence per
D-Phase3-14  -  D5 -> D1 -> D2 -> D3  -  each pasted verbatim from the 03-01-CAPTURES corpus.

#### D5  -  `wire-h1-access-untagged.txt` (RESEARCH baseline; matches Phase 2's tcpdump-h2.txt baseline)

While `sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2` is running, capture frames on
h1's access wire from inside h1's netns:

```
$ sudo ip netns exec h1 tcpdump -e -i h1-eth0 -nn -c 6
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on h1-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
05:38:00.681812 76:7c:13:83:03:70 > ff:ff:ff:ff:ff:ff, ethertype ARP (0x0806), length 42: Request who-has 10.0.10.2 tell 10.0.10.1, length 28
05:38:00.681831 26:b1:f6:b4:ad:ea > 76:7c:13:83:03:70, ethertype ARP (0x0806), length 42: Reply 10.0.10.2 is-at 26:b1:f6:b4:ad:ea, length 28
05:38:00.681832 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 3876, seq 1, length 64
05:38:00.681844 26:b1:f6:b4:ad:ea > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.1: ICMP echo reply, id 3876, seq 1, length 64
05:38:01.706423 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 3876, seq 2, length 64
05:38:01.706451 26:b1:f6:b4:ad:ea > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.1: ICMP echo reply, id 3876, seq 2, length 64
6 packets captured
6 packets received by filter
0 packets dropped by kernel
```

-> note: every frame line ends with `ethertype IPv4 (0x0800)` (or `ethertype ARP (0x0806)`)
  directly after the destination MAC. NO `ethertype 802.1Q (0x8100)`. NO `vlan 10,`
  annotation. **The absence of these fields is the verbatim proof that frames on
  access-port wires are untagged** (Phase 2 ACS-01 carry-forward).

-> note: ICMP frames are `length 98` = 14B Ethernet header + 84B (IPv4 header + ICMP echo).
  Adding an 802.1Q tag would make this `length 102` (4B tag insertion). Watch for this
  length difference in the next capture  -  the byte budget is the numeric proof.

#### D1  -  `wire-trunk-vlan10-happy.txt` (RESEARCH §3.1 verbatim  -  the FIRST 802.1Q-on-a-wire capture in the curriculum)

While the SAME h1↔h2 V10 ping is running, capture frames on the trunk wire from the
host (NOT inside any netns  -  `trunk-a` lives in the host's namespace):

```
$ sudo tcpdump -e -i trunk-a -nn -c 6
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on trunk-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
05:38:10.933332 76:7c:13:83:03:70 > ff:ff:ff:ff:ff:ff, ethertype 802.1Q (0x8100), length 46: vlan 10, p 0, ethertype ARP (0x0806), Request who-has 10.0.10.2 tell 10.0.10.1, length 28
05:38:10.933468 26:b1:f6:b4:ad:ea > 76:7c:13:83:03:70, ethertype 802.1Q (0x8100), length 46: vlan 10, p 0, ethertype ARP (0x0806), Reply 10.0.10.2 is-at 26:b1:f6:b4:ad:ea, length 28
05:38:10.933473 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4 (0x0800), 10.0.10.1 > 10.0.10.2: ICMP echo request, id 5687, seq 1, length 64
05:38:10.933484 26:b1:f6:b4:ad:ea > 76:7c:13:83:03:70, ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4 (0x0800), 10.0.10.2 > 10.0.10.1: ICMP echo reply, id 5687, seq 1, length 64
05:38:11.946442 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4 (0x0800), 10.0.10.1 > 10.0.10.2: ICMP echo request, id 5687, seq 2, length 64
05:38:11.946462 26:b1:f6:b4:ad:ea > 76:7c:13:83:03:70, ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4 (0x0800), 10.0.10.2 > 10.0.10.1: ICMP echo reply, id 5687, seq 2, length 64
6 packets captured
6 packets received by filter
0 packets dropped by kernel
```

-> note: `ethertype 802.1Q (0x8100)`  -  **the FIRST occurrence of 0x8100 on a wire in the
  entire curriculum.** The 802.1Q outer ethertype is the visible signal of a tagged frame.

-> note: ICMP frame `length 102` (vs D5's `length 98`). The 4-byte difference IS the
  802.1Q tag itself: 2 bytes TPID (the `0x8100` value, encoded as the outer ethertype
  field) + 2 bytes TCI (3 bits PCP + 1 bit CFI/DEI + 12 bits VID). The byte budget is
  the numeric proof that the wire literally carries 4 extra bytes per frame.

-> note: `vlan 10, p 0,` annotation  -  tcpdump's parse of the TCI: VID=10, priority(PCP)=0.
  The same ICMP, same MACs, same source/dest IPs as D5  -  but four extra bytes carry the
  VLAN-10 identity across the wire.

-> note: after the 802.1Q tag, the next 2 bytes are the original payload ethertype  - 
  `ethertype IPv4 (0x0800)` (still IPv4 inside). A trunk wire shows TWICE: outer `0x8100`
  then inner `0x0800` (or `0x0806` for ARP). The outer ethertype is the "this frame is
  tagged" signal; the inner ethertype is the original payload type the tag wraps.

**The pedagogical "aha": same ping, two wires, four extra bytes ARE the 802.1Q tag.**
Side-by-side comparison:

| Field | D5 (h1-eth0 access wire) | D1 (trunk-a trunk wire) | Pedagogical point |
|---|---|---|---|
| Outer ethertype | `ethertype IPv4 (0x0800)` | `ethertype 802.1Q (0x8100)` | The 802.1Q outer ethertype IS the visible tag signal |
| ICMP frame length | `length 98` | `length 102` | The 4-byte tag is the numeric proof |
| `vlan N, p 0,` annotation | (absent) | `vlan 10, p 0,` | tcpdump parse of the VLAN TCI (VID=10, PCP=0) |
| Inner ethertype | (same as outer) | `ethertype IPv4 (0x0800)` | The original payload ethertype |
| Source/dest MAC | h1->h2 MACs | same h1->h2 MACs | MACs unchanged across trunk hop (no L3 rewrite) |
| Layer-3 src/dst | `10.0.10.1 > 10.0.10.2` | same | IPs unchanged |

#### D2  -  `wire-trunk-vlan20-happy.txt` (RESEARCH §3.2 verbatim)

While `sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2` is running, capture frames on the
trunk wire:

```
$ sudo tcpdump -e -i trunk-a -nn -c 6
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on trunk-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
05:38:15.306573 72:26:ee:64:a7:a4 > ff:ff:ff:ff:ff:ff, ethertype 802.1Q (0x8100), length 46: vlan 20, p 0, ethertype ARP (0x0806), Request who-has 10.0.20.2 tell 10.0.20.1, length 28
05:38:15.306588 a2:f8:b1:03:a6:f0 > 72:26:ee:64:a7:a4, ethertype 802.1Q (0x8100), length 46: vlan 20, p 0, ethertype ARP (0x0806), Reply 10.0.20.2 is-at a2:f8:b1:03:a6:f0, length 28
05:38:15.306592 72:26:ee:64:a7:a4 > a2:f8:b1:03:a6:f0, ethertype 802.1Q (0x8100), length 102: vlan 20, p 0, ethertype IPv4 (0x0800), 10.0.20.1 > 10.0.20.2: ICMP echo request, id 2327, seq 1, length 64
05:38:15.306599 a2:f8:b1:03:a6:f0 > 72:26:ee:64:a7:a4, ethertype 802.1Q (0x8100), length 102: vlan 20, p 0, ethertype IPv4 (0x0800), 10.0.20.2 > 10.0.20.1: ICMP echo reply, id 2327, seq 1, length 64
05:38:16.138742 26:b1:f6:b4:ad:ea > 76:7c:13:83:03:70, ethertype 802.1Q (0x8100), length 46: vlan 10, p 0, ethertype ARP (0x0806), Request who-has 10.0.10.1 tell 10.0.10.2, length 28
05:38:16.138765 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype 802.1Q (0x8100), length 46: vlan 10, p 0, ethertype ARP (0x0806), Reply 10.0.10.1 is-at 76:7c:13:83:03:70, length 28
6 packets captured
8 packets received by filter
0 packets dropped by kernel
```

-> note: same shape as D1  -  outer `ethertype 802.1Q (0x8100)`, length 102 for ICMP,
  length 46 for ARP  -  but with `vlan 20, p 0,` annotation and VLAN-20 IPs (10.0.20.1
  -> 10.0.20.2). Confirms the trunk distinguishes VLANs by tag, not by content. The
  trailing two ARP frames with `vlan 10,` are background ARP refresh from h2  -  VLAN 20
  traffic does not contaminate VLAN 10's namespace, even though both ride the same wire.

#### D3  -  `wire-trunk-multiplexed.txt` (the conceptual climax)

Now run h1↔h2 V10 ping AND h3↔h4 V20 ping in parallel (two terminals, or backgrounded),
and capture trunk-a:

```
$ sudo tcpdump -e -i trunk-a -nn -c 8
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on trunk-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
05:38:25.519495 72:26:ee:64:a7:a4 > ff:ff:ff:ff:ff:ff, ethertype 802.1Q (0x8100), length 46: vlan 20, p 0, ethertype ARP (0x0806), Request who-has 10.0.20.2 tell 10.0.20.1, length 28
05:38:25.519567 76:7c:13:83:03:70 > ff:ff:ff:ff:ff:ff, ethertype 802.1Q (0x8100), length 46: vlan 10, p 0, ethertype ARP (0x0806), Request who-has 10.0.10.2 tell 10.0.10.1, length 28
05:38:25.519625 a2:f8:b1:03:a6:f0 > 72:26:ee:64:a7:a4, ethertype 802.1Q (0x8100), length 46: vlan 20, p 0, ethertype ARP (0x0806), Reply 10.0.20.2 is-at a2:f8:b1:03:a6:f0, length 28
05:38:25.519630 72:26:ee:64:a7:a4 > a2:f8:b1:03:a6:f0, ethertype 802.1Q (0x8100), length 102: vlan 20, p 0, ethertype IPv4 (0x0800), 10.0.20.1 > 10.0.20.2: ICMP echo request, id 49290, seq 1, length 64
05:38:25.519641 a2:f8:b1:03:a6:f0 > 72:26:ee:64:a7:a4, ethertype 802.1Q (0x8100), length 102: vlan 20, p 0, ethertype IPv4 (0x0800), 10.0.20.2 > 10.0.20.1: ICMP echo reply, id 49290, seq 1, length 64
05:38:25.519688 26:b1:f6:b4:ad:ea > 76:7c:13:83:03:70, ethertype 802.1Q (0x8100), length 46: vlan 10, p 0, ethertype ARP (0x0806), Reply 10.0.10.2 is-at 26:b1:f6:b4:ad:ea, length 28
05:38:25.519804 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4 (0x0800), 10.0.10.1 > 10.0.10.2: ICMP echo request, id 5223, seq 1, length 64
05:38:25.520000 26:b1:f6:b4:ad:ea > 76:7c:13:83:03:70, ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4 (0x0800), 10.0.10.2 > 10.0.10.1: ICMP echo reply, id 5223, seq 1, length 64
```

-> note: **interleaved** `vlan 10,` and `vlan 20,` frames on the same physical wire  -  the
  trunk multiplexing made visible. Reading top-to-bottom: a V20 ARP request, a V10 ARP
  request, a V20 ARP reply, then V20 ICMP request/reply followed by V10 ARP reply, then
  V10 ICMP request/reply. Two independent VLANs share one cable; the receiving bridge
  sorts them out by tag (the `PORT_VLAN_TRUNK` case of `xvlan_input_translate()` in
  `ofproto/ofproto-dpif-xlate.c` copies the wire's tag straight into internal context)
  and routes each tag's frames to the matching access bundle. **THIS is what a trunk
  actually does  -  multiplex multiple VLANs over one wire, demultiplex on the far side.**

---

### 4. What just happened (architectural explanation  -  the trunk-port semantic in three function calls)

The wire-level captures in §3 are the visible end of an internal translation pipeline.
Tying the captured behavior to the OVS source (anchored to RESEARCH §1  -  full citations
in §12):

- When h1 sends a frame on `h1-eth0`, the frame arrives at the bridge-side veth peer `h1`
  with no VLAN tag (untagged on the access wire  -  proven by D5 above).
- Inside `ovs-vswitchd`, `xlate_normal()` in `ofproto/ofproto-dpif-xlate.c` (Phase 2
  carry-forward, re-pinned to v2.17.9) is the entry point. It calls
  `xvlan_input_translate()`, whose `PORT_VLAN_ACCESS` case stamps `tag=10` onto the
  frame's INTERNAL VLAN context for h1's access mode.
- For egress to `trunk-a`, the `PORT_VLAN_TRUNK` case of `xvlan_output_translate()`
  executes `xvlan_copy(out_xvlan, xvlan)`  -  preserves the internal context onto the wire.
  **This is the function whose behavior makes 802.1Q tags visible to `tcpdump -e` on
  `trunk-a`** (proved by D1).
- When the V10 frame arrives at `trunk-b` on `br-lab2`, the `PORT_VLAN_TRUNK` case of
  `xvlan_input_translate()` executes `xvlan_copy(xvlan, in_xvlan)`  -  preserves the wire's
  tag into internal context (opposite of access-port's stamping; the trunk port TRUSTS
  the wire).
- For egress to `h2` (PORT_VLAN_ACCESS tag=10), the `PORT_VLAN_ACCESS` case of
  `xvlan_output_translate()` (Phase 2 carry-forward) executes `memset(out_xvlan, 0,
  sizeof(*out_xvlan))`  -  zero the egress context = pop_vlan = leave the wire untagged.
- Each intra-bridge broadcast/flood iteration calls `xbundle_includes_vlan()` in
  `ofproto/ofproto-dpif-xlate.c` (its `PORT_VLAN_ACCESS` case for access bundles, its
  `PORT_VLAN_TRUNK` case for trunk bundles) to decide whether this destination bundle
  accepts the frame's VLAN. For a trunk bundle, that delegates to
  `xbundle_trunks_vlan()`, also in `ofproto/ofproto-dpif-xlate.c`, which is where the
  `trunks=[10,20]` allowlist is consulted.

**Net result: the wire-level construct is `0x8100 + TCI{PCP/CFI/VID}` on the trunk hop,
untagged on each access-port wire. The trunk's `vlan_mode=trunk` is "preserve the tag in
both directions, drop on egress if the frame's VID is not in the allowlist"; the access
port's `vlan_mode=access tag=N` is "stamp on ingress, strip on egress"  -  Phase 2's
three-function-call story.** Phase 3's full §12 source pointer tour walks all five
PORT_VLAN_TRUNK branches. The schema-vs-source-vs-runtime triad for the empty-trunks
trap (B3) spans the `trunks` column doc in `vswitchd/vswitch.xml` (doc), the VLAN-trunks
block of `port_configure()` in `vswitchd/bridge.c` (translation), and the
`!bundle->trunks` clause of `xbundle_trunks_vlan()` in `ofproto/ofproto-dpif-xlate.c`
(the runtime check).

---

## Act 2  -  Break

**Axis: TS (troubleshoot)**  -  Follow §5-§8 to inject the four canonical trunk-port
misconfigs from CONTEXT D-Phase3-05..08 (B2 / B3 / B5 / B1a) and learn to recognize each
by symptom alone. Each section follows the four-subsection structure: **What to do** ->
**Symptom** -> **Diagnosis** -> **Fix**. Two of the four (B2, B5) consume the D-30 three-
pillar trunk-filter proof inline; B1a (§8) follows the RESEARCH §6 corrected
two-error-paths narrative.

---

### 5. Misconfig 1 (B2): VLAN 20 missing from trunks list (trunks=[10] only)

- **What to do:** drop V20 from the trunks allowlist on both ends:

  ```
  $ sudo ovs-vsctl set Port trunk-a trunks=10
  $ sudo ovs-vsctl set Port trunk-b trunks=10
  ```



- **Symptom:** within-VLAN-10 (h1↔h2) STILL WORKS perfectly  -  `trunks=[10]` still includes
  V10. Within-VLAN-20 (h3↔h4) silently dies:

  ```
  $ sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2
  PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.

  --- 10.0.20.2 ping statistics ---
  3 packets transmitted, 0 received, 100% packet loss, time 2050ms

  ```

  -> note: `100% packet loss` (no `Destination Host Unreachable` line  -  h3's ARP fans out
  internally on `br-lab` but never reaches the trunk because trunks=[10] blocks V20 at
  trunk-a's egress; h3's kernel sees plain ICMP timeout, not ARP failure). RESEARCH §7.1
  verbatim. This is the meaningful nuance vs the "Destination Host Unreachable" pattern
  we will see in §7's B5 case  -  there, h5 has no peer at all, so the kernel reports the
  ARP-resolution failure directly; here, h3's kernel still has its own VLAN-20 subnet
  configured, the ARP just never receives a reply.

- **Diagnosis (D-30 three-pillar trunk-filter proof inline):**

  - **Pillar 1 (ping fails):** `100% packet loss` shown above.

  - **Pillar 2 (trunk wire silent for VLAN 20 during the h3 ping window):** `sudo tcpdump
    -e -i trunk-a -nn vlan 20` would capture zero packets  -  no V20 frames cross the trunk
    wire because the `trunks=[10]` list filters V20 at `trunk-a`'s egress. The empty-pcap
    discipline triad (24-byte pcap + verbatim `0 packets captured` stderr triplet) is
    demonstrated in §7's D4 capture for the structurally identical V30 case; B2's V20
    silence has the same shape.

  - **Pillar 3 (ofproto/trace shows the action list lacks output to `trunk-a`):**

    ```
    $ sudo ovs-appctl ofproto/trace br-lab in_port=h3,dl_src=72:26:ee:64:a7:a4,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806
    Flow: arp,in_port=3,vlan_tci=0x0000,dl_src=72:26:ee:64:a7:a4,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

    bridge("br-lab")
    ----------------
     0. priority 0
        NORMAL
         -> no learned MAC for destination, flooding

    Final flow: unchanged
    Megaflow: recirc_id=0,eth,arp,in_port=3,dl_src=72:26:ee:64:a7:a4,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
    Datapath actions: push_vlan(vid=20,pcp=0),1
    ```

    -> note: `Datapath actions: push_vlan(vid=20,pcp=0),1`  -  output to DP port 1 (`br-lab`
    internal) ONLY. **NO output to `trunk-a`'s DP port** (which would be DP port 3 per
    `dpctl/show.txt` baseline; here it is absent). The drop happens at egress because
    `xbundle_trunks_vlan(trunk-a, 20)` returns false (20 not in the `[10]` bitmap, per the
    bitmap-membership check in `xbundle_trunks_vlan()` in `ofproto/ofproto-dpif-xlate.c`).
    RESEARCH §4.1 verbatim.

  Pair `ovs-vsctl show` with `--columns ... list Port` (RESEARCH F6  -  the show command
  hides `vlan_mode`, the columns command surfaces it):

  ```
  $ sudo ovs-vsctl show
  4acdd2b3-caa3-4f52-bf68-aad07bb80e89
      Bridge br-lab
          Port h3
              tag: 20
              Interface h3
          Port trunk-a
              trunks: [10]
              Interface trunk-a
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
          Port trunk-b
              trunks: [10]
              Interface trunk-b
          Port h2
              tag: 10
              Interface h2
          Port br-lab2
              Interface br-lab2
                  type: internal
      ovs_version: "2.17.9"
  ```

  -> note: both `trunk-a` (under `Bridge br-lab`) and `trunk-b` (under `Bridge br-lab2`)
  show `trunks: [10]` instead of the baseline `trunks: [10, 20]`. The asymmetry vs healthy
  state is in the `trunks` field  -  V20 missing from the allowlist on BOTH ends.

  ```
  $ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port trunk-a trunk-b
  name                : trunk-a
  vlan_mode           : trunk
  tag                 : []
  trunks              : [10]

  name                : trunk-b
  vlan_mode           : trunk
  tag                 : []
  trunks              : [10]
  ```

  -> note: surfaces `vlan_mode : trunk` (which `show` hides)  -  confirms the misconfig is
  purely the trunks allowlist, not a mode change. RESEARCH F6 pairing: this is the
  diagnostic row that `show` does not give you, and it matters because if `vlan_mode` had
  changed (e.g., to `access`) the diagnosis would have been completely different (see §8
  for that case).

- **Fix:** restore the full allowlist on both ends:

  ```
  $ sudo ovs-vsctl set Port trunk-a trunks=10,20
  $ sudo ovs-vsctl set Port trunk-b trunks=10,20
  ```

  Re-run `sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2` to
  confirm V20 is restored.

---

### 6. Misconfig 2 (B3): empty trunks=[]  -  the all-allowed trap (schema-vs-source-vs-runtime triad)

- **What to do:** set the trunks list to the empty list on both ends:

  ```
  $ sudo ovs-vsctl set Port trunk-a trunks=[]
  $ sudo ovs-vsctl set Port trunk-b trunks=[]
  ```

  **Pedagogical centerpiece:** the engineer expects the empty
  list to mean "deny all" (Cisco mental model: `switchport trunk allowed vlan none`
  removes all VLANs from the trunk allow list). OVS interprets the empty list as "allow
  ALL VLANs"  -  the OPPOSITE meaning.

- **Symptom:** no within-VLAN ping symptom  -  h1↔h2 V10 still works, h3↔h4 V20 still
  works. The trap is INVISIBLE to the within-VLAN happy paths because both V10 and V20
  are still passed (along with every other VLAN  -  V30, V99, anything). The trap fires
  when a previously-disallowed VLAN attempts to cross  -  see §7 (B5) for the
  V30-attempts-to-cross demonstration.

- **Diagnosis:**

  ```
  $ sudo ovs-vsctl show
  4acdd2b3-caa3-4f52-bf68-aad07bb80e89
      Bridge br-lab
          Port h3
              tag: 20
              Interface h3
          Port trunk-a
              Interface trunk-a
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
          Port trunk-b
              Interface trunk-b
          Port h2
              tag: 10
              Interface h2
          Port br-lab2
              Interface br-lab2
                  type: internal
      ovs_version: "2.17.9"
  ```

  -> note: trunk-a and trunk-b now have NO `trunks: …` line at all  -  `ovs-vsctl show`
  omits the field when the list is empty, which is itself a subtle visual signal.

  ```
  $ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port trunk-a trunk-b
  name                : trunk-a
  vlan_mode           : trunk
  tag                 : []
  trunks              : []

  name                : trunk-b
  vlan_mode           : trunk
  tag                 : []
  trunks              : []
  ```

  -> note: `trunks : []` confirmed verbatim  -  literally the empty list. Compare with §5's
  `trunks : [10]` and the baseline's `trunks : [10, 20]`  -  the empty form is a distinct
  third possibility, NOT a synonym for "no entries means none allowed".

  **Schema-vs-source-vs-runtime triad pedagogy** (this is the SECOND instance of the
  Phase 2 F4 triad  -  the first instance was the `tag` + `trunks` conflict WARN inside
  `port_configure()` in `vswitchd/bridge.c`, in Phase 2 break 4):

  *The schema documents it.* The `trunks` column doc in `vswitchd/vswitch.xml` says
  verbatim:

  > "For a trunk, native-tagged, or native-untagged port, the 802.1Q VLAN or VLANs that
  > this port trunks; **if it is empty, then the port trunks all VLANs**. Must be empty if
  > this is an access port."

  (That doc's opening paragraph carries the trap-text "if it is empty, then the port
  trunks all VLANs"  -  read it once, then read it again, because it inverts the Cisco
  mental model.)

  *The source translates it.* The VLAN-trunks block of `port_configure()` in
  `vswitchd/bridge.c` reads:

  ```c
  /* Get VLAN trunks. */
  s.trunks = NULL;
  if (cfg->n_trunks) {
      s.trunks = vlan_bitmap_from_array(cfg->trunks, cfg->n_trunks);
  }
  ```

  When `cfg->n_trunks == 0` (the OVSDB array is empty), `s.trunks` stays at its initial
  `NULL` value. The translation is: *empty array on disk* -> *NULL pointer in runtime*.

  *The runtime check honors it.* `xbundle_trunks_vlan()` in
  `ofproto/ofproto-dpif-xlate.c` reads:

  ```c
  static bool
  xbundle_trunks_vlan(const struct xbundle *bundle, uint16_t vlan)
  {
      return (bundle->vlan_mode != PORT_VLAN_ACCESS
              && (!bundle->trunks || bitmap_is_set(bundle->trunks, vlan)));
  }
  ```

  The `!bundle->trunks` clause SHORT-CIRCUITS the bitmap membership test  -  when `trunks`
  is `NULL`, all VIDs are allowed. THREE layers, THREE perspectives, ONE trap. Phase 3
  break 2 is the second instance of the schema-vs-source-vs-runtime triad we saw in
  Phase 2 break 4  -  same shape, new misconfig.

- **Fix:**

  ```
  $ sudo ovs-vsctl set Port trunk-a trunks=10,20
  $ sudo ovs-vsctl set Port trunk-b trunks=10,20
  ```

  The trap state is entirely silent on healthy traffic; the
  only way the operator notices is by routinely running `ovs-vsctl --columns=name,
  vlan_mode,tag,trunks list Port` on every trunk and reading the `trunks` field  -  which
  is exactly why every Act 2 diagnosis in this LAB pairs `ovs-vsctl show` with the
  `--columns ... list Port` form (RESEARCH F6).

---

### 7. Misconfig 3 (B5): disallowed-VLAN host h5 on V30  -  D-30 three-pillar proof (with empty-pcap discipline)

- **What to do:** create a fifth host on a VLAN that is NOT in the trunk allowlist by running the direct CLI commands:

  ```
  $ sudo ip netns add h5
  $ sudo ip link add h5-eth0 type veth peer name h5
  $ sudo ip link set h5-eth0 netns h5
  $ sudo ip link set h5 up
  $ sudo ovs-vsctl --may-exist add-port br-lab h5
  $ sudo ovs-vsctl set Port h5 vlan_mode=access tag=30
  $ sudo ip netns exec h5 ip link set lo up
  $ sudo ip netns exec h5 ip link set h5-eth0 up
  $ sudo ip netns exec h5 ip addr add 10.0.30.1/24 dev h5-eth0
  $ sudo ip netns exec h5 sysctl -qw net.ipv6.conf.h5-eth0.disable_ipv6=1
  ```

  The `trunks=[10, 20]` on the trunk wire is UNCHANGED  -  V30 is simply not in the allowlist.

- **Symptom:** h5 cannot reach any peer (`10.0.30.2` does not exist anywhere; even if it
  did, the trunk would drop the frames):

  ```
  $ sudo ip netns exec h5 ping -c 3 -W 2 10.0.30.2
  PING 10.0.30.2 (10.0.30.2) 56(84) bytes of data.
  From 10.0.30.1 icmp_seq=1 Destination Host Unreachable
  From 10.0.30.1 icmp_seq=2 Destination Host Unreachable
  From 10.0.30.1 icmp_seq=3 Destination Host Unreachable

  --- 10.0.30.2 ping statistics ---
  3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2042ms
  pipe 3
  ```

  -> note: `Destination Host Unreachable` 3× (Pillar 1; the message DIFFERS from B2's
  `100% packet loss` because h5 has no peer at all in V30  -  the meaningful nuance per
  RESEARCH §7.1. The kernel ARP layer reports the immediate ARP-resolution failure
  rather than waiting for ICMP timeouts).

- **Diagnosis (D-30 three-pillar trunk-filter proof inline; D4 capture consumed in
  Pillar 2):**

  - **Pillar 1 (ping fails):** the `Destination Host Unreachable` 3× shown above.

  - **Pillar 2 (trunk wire silent for VLAN 30 during the h5 ping window):** capture to a
    pcap with an explicit VLAN-30 filter and inspect the byte count:

    ```
    $ sudo tcpdump -e -i trunk-a -nn -U -w /tmp/lab03-break3-d4.pcap "vlan 30"
    tcpdump: listening on trunk-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
    0 packets captured
    0 packets received by filter
    0 packets dropped by kernel
    --- pcap file size (bytes; 24 = empty libpcap header, no packet records) ---
    /tmp/lab03-break3-d4.pcap: 24 bytes
    ```

    **Empty-pcap discipline narration** (RESEARCH §7.4 / Phase 2 WR-01 lesson):

    *How do we know tcpdump actually ran? Three signals must hold simultaneously:*

    *(1) The pcap file is exactly 24 bytes  -  that is the libpcap savefile header (4
    bytes magic + 2+2 bytes major/minor version + 4 bytes thiszone + 4 bytes sigfigs +
    4 bytes snaplen + 4 bytes linktype = 24 bytes total) with NO packet records appended.*

    *(2) The stderr line `0 packets captured` is present verbatim.*

    *(3) The companion `0 packets received by filter` and `0 packets dropped by kernel`
    lines are also present.*

    *A 0-byte file or a missing "packets captured" line means tcpdump never started  - 
    that is test infrastructure failure, NOT genuine silence. Genuine silence with all
    three signals = trunk-allowlist filter is working = Pillar 2 holds.*

    RESEARCH §7.2 + §7.4 verbatim. This discipline is the lesson learned from Phase 2's
    WR-01 code-review finding: a silent-PASS in a negative-proof pillar (where "absence"
    is the success condition) MUST distinguish "the test ran cleanly and saw nothing"
    from "the test never started"  -  the latter is a false PASS that hides a bug.

  - **Pillar 3 (`ofproto/trace` shows the action list lacks output to `trunk-a`):**

    ```
    $ sudo ovs-appctl ofproto/trace br-lab in_port=h5,dl_src=6e:9a:0b:30:4e:bc,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806
    Flow: arp,in_port=4,vlan_tci=0x0000,dl_src=6e:9a:0b:30:4e:bc,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

    bridge("br-lab")
    ----------------
     0. priority 0
        NORMAL
         -> no learned MAC for destination, flooding

    Final flow: unchanged
    Megaflow: recirc_id=0,eth,arp,in_port=4,dl_src=6e:9a:0b:30:4e:bc,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
    Datapath actions: push_vlan(vid=30,pcp=0),1
    ```

    -> note: `Datapath actions: push_vlan(vid=30,pcp=0),1`  -  DP port 1 (`br-lab` internal)
    ONLY. NO `trunk-a` DP port. The trunk is excluded by the `PORT_VLAN_TRUNK` case of
    `xbundle_includes_vlan()`, which delegates to `xbundle_trunks_vlan()` (both in
    `ofproto/ofproto-dpif-xlate.c`), because 30 is not in the `[10, 20]` bitmap. The frame
    is stamped with VID=30 (because
    flooding pushes the source-VLAN tag onto each member-bundle's egress copy), but the
    only member bundle that accepts it is the bridge-internal port  -  there is no other
    V30 access port on `br-lab`, and the trunk denies V30 outright. RESEARCH §7.3
    verbatim.

  Now pair `ovs-vsctl show` with `--columns ... list Port`:

  ```
  $ sudo ovs-vsctl show
  4acdd2b3-caa3-4f52-bf68-aad07bb80e89
      Bridge br-lab
          Port h3
              tag: 20
              Interface h3
          Port trunk-a
              trunks: [10, 20]
              Interface trunk-a
          Port h5
              tag: 30
              Interface h5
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
          Port trunk-b
              trunks: [10, 20]
              Interface trunk-b
          Port h2
              tag: 10
              Interface h2
          Port br-lab2
              Interface br-lab2
                  type: internal
      ovs_version: "2.17.9"
  ```

  -> note: h5 appears under `Bridge br-lab` with `tag: 30`; `trunk-a` and `trunk-b` are
  unchanged (`trunks: [10, 20]`). The misconfig is the COMBINATION of "h5 is on V30" and
  "the trunk does not allow V30"  -  neither alone is wrong; together they make h5 a
  black-hole host.

  ```
  $ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port h5 trunk-a
  name                : h5
  vlan_mode           : access
  tag                 : 30
  trunks              : []

  name                : trunk-a
  vlan_mode           : trunk
  tag                 : []
  trunks              : [10, 20]
  ```

  -> note: h5 is `vlan_mode : access, tag : 30`; trunk-a is `vlan_mode : trunk, trunks :
  [10, 20]`. V30 is not in `[10, 20]`  -  h5's frames are dropped at trunk egress.

- **Fix:** destroy h5 by running the direct CLI commands:

  ```
  $ sudo ovs-vsctl --if-exists del-port h5
  $ sudo ip link del h5-eth0 2>/dev/null || true
  $ sudo ip link del h5 2>/dev/null || true
  $ sudo ip netns del h5 2>/dev/null || true
  ```

  This returns the environment to the baseline 4-host topology.
  Symmetric with Phase 2's break-2 / fix-2 `br-typo` lifecycle: the broken thing is
  CREATED by `break N` and DESTROYED by `fix N`, never present in the healthy `up` state.

---

### 8. Misconfig 4 (B1a): asymmetric access-on-trunk-b  -  TWO distinct error paths (CORRECTED per RESEARCH §6)

**Critical narrative correction:** the CONTEXT.md hypothesis predicted "lucky alignment,
V10 works, V20 dies". Sandbox testing FALSIFIES this prediction. **BOTH V10 AND V20 die**,
with two distinct error paths depending on direction. The corrected story is RICHER than
CONTEXT predicted  -  and is exactly the failure mode a Cisco engineer would meet in the
field. This §8 follows the corrected narrative per RESEARCH §6, and the falsified
"lucky alignment" framing has been deleted from the lab pedagogy.

- **What to do:** run the clear-then-set sequencing directly:

  ```
  $ sudo ovs-vsctl clear Port trunk-b trunks
  $ sudo ovs-vsctl set Port trunk-b vlan_mode=access tag=10
  ```

  The `clear` MUST run BEFORE the `set` per RESEARCH §6.1  -  without the clear, OVS rejects
  the conflicting `vlan_mode=trunk` + `tag=10` configuration with a Phase 2 break-4-style
  WARN. The script's `break_lab()` function enforces the order.

- **Symptom:** BOTH V10 and V20 pings fail. Test V10 first because that is the case
  CONTEXT predicted would survive:

  ```
  $ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
  PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.

  --- 10.0.10.2 ping statistics ---
  3 packets transmitted, 0 received, 100% packet loss, time 2037ms

  ```

  -> note: `100% packet loss`. **CONTEXT predicted V10 works because trunk-a tags V10
  frames and trunk-b's access tag=10 should "align"; sandbox FALSIFIES  -  V10 dies.**
  The engineer's first instinct ("V10 should work because trunk-a tags V10 and trunk-b is
  access tag=10  -  alignment!") is WRONG. The corrected reason is in Diagnosis below.

  Even more confusing: tcpdump on `trunk-a` shows V10 frames ARE on the wire:

  ```
  $ sudo tcpdump -e -i trunk-a -nn -c 4
  tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
  listening on trunk-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
  05:41:01.263101 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4 (0x0800), 10.0.10.1 > 10.0.10.2: ICMP echo request, id 17646, seq 1, length 64
  05:41:02.027144 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype 802.1Q (0x8100), length 46: vlan 10, p 0, ethertype ARP (0x0806), Request who-has 10.0.10.2 tell 10.0.10.1, length 28
  05:41:02.282761 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype 802.1Q (0x8100), length 102: vlan 10, p 0, ethertype IPv4 (0x0800), 10.0.10.1 > 10.0.10.2: ICMP echo request, id 17646, seq 2, length 64
  05:41:03.050937 76:7c:13:83:03:70 > 26:b1:f6:b4:ad:ea, ethertype 802.1Q (0x8100), length 46: vlan 10, p 0, ethertype ARP (0x0806), Request who-has 10.0.10.2 tell 10.0.10.1, length 28
  4 packets captured
  5 packets received by filter
  0 packets dropped by kernel
  ```

  -> note: `vlan 10, p 0,` lines visible four times  -  **the false-positive "wire is fine"
  symptom**. The frame IS on the wire (trunk-a's egress is unchanged  -  it is still in
  trunk mode with V10 in its allowlist), but the frame is dropped at the receiving bridge
  for a non-obvious reason. ARP requests are repeating because no replies are coming back
   -  h2 never sees the frames because trunk-b drops them on ingress (see Diagnosis below).

- **Diagnosis (the TWO distinct error paths  -  RESEARCH §6.5 table embedded verbatim):**

  ```
  $ sudo ovs-vsctl show
  4acdd2b3-caa3-4f52-bf68-aad07bb80e89
      Bridge br-lab
          Port h3
              tag: 20
              Interface h3
          Port trunk-a
              trunks: [10, 20]
              Interface trunk-a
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
          Port trunk-b
              tag: 10
              Interface trunk-b
          Port h2
              tag: 10
              Interface h2
          Port br-lab2
              Interface br-lab2
                  type: internal
      ovs_version: "2.17.9"
  ```

  -> note: `trunk-b` under `Bridge br-lab2` shows `tag: 10` (access mode); `trunk-a` under
  `Bridge br-lab` shows `trunks: [10, 20]` (still trunk mode). The asymmetry is visible
  across the two bridges (RESEARCH §6.1 verbatim). `show` is showing only the new `tag:
  10` line on trunk-b, NOT the `vlan_mode : access` change  -  that is hidden in the
  `--columns` output below.

  ```
  $ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port trunk-a trunk-b
  name                : trunk-a
  vlan_mode           : trunk
  tag                 : []
  trunks              : [10, 20]

  name                : trunk-b
  vlan_mode           : access
  tag                 : 10
  trunks              : []
  ```

  -> note: trunk-a is `vlan_mode : trunk, trunks : [10, 20]`; trunk-b is `vlan_mode :
  access, tag : 10, trunks : []`. **The single most diagnostic line is `vlan_mode :
  access` on trunk-b**  -  the `show` output above hid this. RESEARCH F6 carry-forward: this
  pairing is mandatory.

  **Forward direction (br-lab -> br-lab2; h1 toward h2):**

  ```
  $ sudo ovs-appctl ofproto/trace br-lab2 in_port=trunk-b,vlan_tci=0x100a,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806
  Flow: arp,in_port=1,dl_vlan=10,dl_vlan_pcp=0,vlan_tci1=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

  bridge("br-lab2")
  -----------------
   0. priority 0
      NORMAL
       >>>> dropping VLAN 10 tagged packet received on port trunk-b configured as VLAN 10 access port <<<<
       >> disallowed VLAN VID for this input port, dropping

  Final flow: unchanged
  Megaflow: recirc_id=0,eth,arp,in_port=1,dl_vlan=10,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff
  Datapath actions: drop
  ```

  Walk through:

  - `Flow: arp,in_port=1,dl_vlan=10,dl_vlan_pcp=0,...`  -  the trace decodes
    `vlan_tci=0x100a` as VID=10, PCP=0 (see vlan_tci encoding sidebar below).
  - `>>>> dropping VLAN 10 tagged packet received on port trunk-b configured as VLAN 10
    access port <<<<`  -  **the verbatim drop diagnostic.** The frame VID=10 matches
    trunk-b's access tag=10, BUT THIS IS IRRELEVANT  -  the `PORT_VLAN_ACCESS` case of
    `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c` rejects ANY tagged ingress on
    an access port, regardless of VID alignment. The rule is "tagged frames cannot
    ingress on access ports", NOT "VID must match tag". This is the corrected
    source-citation insight that disproves the "lucky alignment" framing.
  - `Datapath actions: drop`.

  **Reverse direction (br-lab2 -> br-lab; h2 toward h1):**

  ```
  $ sudo ovs-appctl ofproto/trace br-lab in_port=trunk-a,vlan_tci=0x0000,dl_src=26:b1:f6:b4:ad:ea,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806
  Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=26:b1:f6:b4:ad:ea,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

  bridge("br-lab")
  ----------------
   0. priority 0
      NORMAL
       >>>> dropping VLAN 0 packet received on port trunk-a not configured for trunking VLAN 0 <<<<
       >> disallowed VLAN VID for this input port, dropping

  Final flow: unchanged
  Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=26:b1:f6:b4:ad:ea,dl_dst=ff:ff:ff:ff:ff:ff
  Datapath actions: drop
  ```

  Walk through:

  - `Flow: arp,in_port=1,vlan_tci=0x0000,...`  -  the frame is UNTAGGED on `trunk-a`'s wire
    because trunk-b's access-mode egress STRIPPED the tag (the `PORT_VLAN_ACCESS` case of
    `xvlan_output_translate()` executes `memset(out_xvlan, 0, ...)`). `vlan_tci=0x0000`
    means VID=0, no tag.
  - `>>>> dropping VLAN 0 packet received on port trunk-a not configured for trunking
    VLAN 0 <<<<`  -  **the OTHER verbatim drop diagnostic.** The untagged frame has VID=0;
    `xbundle_trunks_vlan(trunks=[10,20], vid=0)` returns false (0 is not in {10, 20}); the
    `PORT_VLAN_TRUNK` case of `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c`
    drops with this message.
  - `Datapath actions: drop`.

  **The two-error-paths table (RESEARCH §6.5 verbatim):**

  | Direction | Frame state at far-bridge ingress | Dropped at | Drop reason (verbatim from ofproto/trace) | Source |
  |---|---|---|---|---|
  | br-lab -> br-lab2 (h1 toward h2) | TAGGED VID=10 (trunk-a egress preserved tag) | trunk-b ingress | `dropping VLAN 10 tagged packet received on port trunk-b configured as VLAN 10 access port` | `PORT_VLAN_ACCESS` case of `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c` |
  | br-lab2 -> br-lab (h2 toward h1) | UNTAGGED VID=0 (trunk-b egress popped tag) | trunk-a ingress | `dropping VLAN 0 packet received on port trunk-a not configured for trunking VLAN 0` | `PORT_VLAN_TRUNK` case of `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c` |

  **The richer pedagogy** (RESEARCH §6.5):

  - Frames ARE on the wire (engineer's first instinct: "frames flowing, trunk OK"). But
    DIFFERENT TRAFFIC is on the wire in each direction  -  tagged-V10 in one direction,
    untagged in the other  -  and BOTH directions are dropped at the destination bridge.
  - The two error messages are SPECIFICALLY DISTINCT  -  engineers learn to read the
    `>>>>` ... `<<<<` line in `ofproto/trace` as a structured drop-reason indicator.
  - The `xvlan_output_translate()` egress + `input_vid_is_valid()` ingress pair,
    configured asymmetrically, is the FUNDAMENTAL SHAPE of access/trunk-mismatch failure
     -  Phase 4's native-VLAN traps will surface a sibling pattern using
    `PORT_VLAN_NATIVE_TAGGED` and `PORT_VLAN_NATIVE_UNTAGGED` branches.
  - These are two distinct error paths driven by one configuration mistake  -  break the
    symmetry on one end of the trunk, get two distinct-shape failures back, one per
    direction.

  **Cisco sidebar tie-back** (RESEARCH §6.6): *"This is exactly what a Cisco engineer who
  has misconfigured a trunk-vs-access asymmetry sees in the field: 'I see frames on the
  trunk wire but no replies come back.' The diagnosis path is 'check the OTHER end's
  switchport mode.' On Cisco the equivalent commands are `show interfaces switchport`
  and `show interfaces trunk` on both ends; on OVS the equivalent is `ovs-vsctl
  --columns=name,vlan_mode,tag,trunks list Port trunk-a trunk-b` reading both ends'
  vlan_mode in one block."*

  **vlan_tci encoding sidebar** (RESEARCH §8  -  for engineers who want to construct
  ofproto/trace probes for other VIDs):

  *`vlan_tci=0x100a` decodes as VID=10, PCP=0, with the 0x1000 bit set  -  that bit is the
  CFI/DEI bit, semantically conveying "tag present" in the OVS/Linux flow representation
  (so the trace can distinguish "untagged frame" from "tagged frame with VID=0"). The
  canonical form is `vlan_tci=0x1<NNN>` where `NNN` is the VID in hex. Examples: VID 10
  = 0x100a, VID 20 = 0x1014, VID 30 = 0x101e. Untagged frames have `vlan_tci=0x0000`
  (no CFI bit, VID=0).*

- **Fix:** run the inverse clear-then-set sequence directly:

  ```
  $ sudo ovs-vsctl clear Port trunk-b tag
  $ sudo ovs-vsctl set Port trunk-b vlan_mode=trunk trunks=10,20
  ```

  Order matters per RESEARCH §6 (clear-then-set restoration is the inverse of break 4's
  clear-then-set; the `tag` field must be cleared BEFORE the `vlan_mode=trunk` set is
  applied, otherwise the schema rejects `vlan_mode=trunk` with a non-empty tag).

---

## Act 3  -  See Inside

**Axis: DBG (debug)**  -  Follow §9-§12 to learn the three-tier introspection stack
(ofproto/trace simulation -> dpctl/dump-flows kernel cache -> NEW ovs-ofctl dump-flows
--names OpenFlow rule table) and trace each behavior we built/broke in Acts 1+2 down to a
specific function in the OVS source tree at tag v2.17.9.

---

### 9. ovs-appctl ofproto/trace  -  three probes side-by-side

Three trace runs with full unshortened invocations per D-20.

**Probe (a)  -  within-VLAN ARP broadcast (D-27 #1):**

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=h1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806
Flow: arp,in_port=2,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,arp,in_port=2,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
Datapath actions: push_vlan(vid=10,pcp=0),1,3
```

Walk through 5 trace sections:

- `Flow:`  -  the parsed input flow (in_port=2 is h1's OF port; vlan_tci=0x0000 = untagged
  on the access wire; dl_type=0x0806 is ARP).
- `bridge("br-lab")`  -  the trace tells you which bridge it is processing through.
- `0. priority 0 NORMAL`  -  table 0, the default `actions=NORMAL` rule (Phase 6 will fill
  this with explicit rules; see §11).
- `-> no learned MAC for destination, flooding`  -  broadcast destination forces the
  flood-loop iteration.
- `Megaflow:`  -  the kernel-cache key the dataplane will use for fast-path lookups.
- `Datapath actions: push_vlan(vid=10,pcp=0),1,3`  -  the ACTUAL actions executed in the
  datapath.

**Critical Phase 3 callout:** the `Datapath actions:` line **ENDS WITH trunk-a's DP
port**  -  `1,3` means output to DP port 1 (br-lab internal  -  for delivery to br-lab2 via
the cross-bridge bridge-internal route … no, actually port 1 is br-lab's own internal
port per dpctl-show; the trunk-a DP port is 3). V10 ARP floods through `trunk-a` to
reach h2 on `br-lab2`. Compare with Phase 2's same probe (same form, single-bridge,
action list ended with h2's DP port directly because there was no trunk hop). The
Phase 3 action list adds `push_vlan(vid=10,pcp=0)`  -  the trunk's egress preservation in
visible form. RESEARCH §3.1.

**Probe (b)  -  within-VLAN ICMP unicast (D-27 #2):**

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=h1,dl_src=76:7c:13:83:03:70,dl_dst=26:b1:f6:b4:ad:ea,dl_type=0x0800
Flow: ip,in_port=2,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=26:b1:f6:b4:ad:ea,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=2,dl_src=76:7c:13:83:03:70,dl_dst=26:b1:f6:b4:ad:ea,nw_frag=no
Datapath actions: push_vlan(vid=10,pcp=0),3
```

Walk through:

- `-> forwarding to learned port`  -  h2's MAC was learned on `trunk-a`'s bundle from prior
  broadcasts. The unicast goes ONLY to `trunk-a` (DP port 3), not flooded.
- `Datapath actions: push_vlan(vid=10,pcp=0),3`  -  single-target output, with the V10
  tag pushed on egress. The contrast with probe (a)'s multi-target `1,3` makes the
  unicast-vs-broadcast distinction visible (RESEARCH F7 carry-forward).

**Probe (c)  -  cross-VLAN ARP broadcast (D-27 #3, D-25 third pillar; Phase 2 carry-forward unchanged):**

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=h1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806
Flow: arp,in_port=2,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,arp,in_port=2,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
Datapath actions: push_vlan(vid=10,pcp=0),1,3
```

Walk through:

- The probe input is identical to probe (a) at the L2 level (h1's MAC, broadcast dest,
  ARP ethertype). The "cross-VLAN" nature is only visible at L3 (target IP 10.0.20.1 in
  the ARP request payload, which the trace's ARP fields do not surface in detail here).
- **Carry-forward callout (D-25 Pillar 3):** the **action list outputs only to
  within-VLAN-10 destinations**  -  DP port 1 (br-lab internal) and DP port 3 (`trunk-a`,
  the path to h2 on br-lab2). NOT to h3's DP port 7 (h3 is V20 on `br-lab`  - 
  the `PORT_VLAN_ACCESS` case of `xbundle_includes_vlan()` in
  `ofproto/ofproto-dpif-xlate.c` evaluates h3's bundle as V20 ≠ 10, and h3 is excluded
  from the flood). NOT to h4's DP port either
  (h4 is V20 on br-lab2; even though the trunk hop is included because V10 IS in
  `[10, 20]`, h4 is on V20, so once the frame crosses to br-lab2 the access-port-egress
  filter excludes h4).

  **The within-bridge cross-VLAN explanation gains a "trunk hop" stage in the middle
  compared to Phase 2.** In Phase 2, the action list had only access-port targets (because
  there was only one bridge); in Phase 3 the same probe shows `push_vlan(vid=10,pcp=0)` +
  trunk-a output, but the cross-VLAN drop semantics are unchanged.

  This is Pillar 3 of the D-25 three-pillar cross-VLAN block proof (Pillars 1+2 were
  satisfied by the §2 Pair 3 ping + verify silence check). The carry-forward from Phase 2
  is structurally unchanged.

---

### 10. ovs-appctl dpctl/show + dpctl/dump-flows  -  the kernel-cache view

```
$ sudo ovs-appctl dpctl/show
system@ovs-system:
  lookups: hit:184 missed:58 lost:0
  flows: 0
  masks: hit:944 total:0 hit/pkt:3.90
  cache: hit:2 hit-rate:0.83%
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
  port 1: br-lab (internal)
  port 2: br-lab2 (internal)
  port 3: trunk-a
  port 4: trunk-b
  port 5: h1
  port 6: h2
  port 7: h3
  port 8: h4
```

-> note (RESEARCH F3 carry-forward): "DP ports are NOT the same as OF ports. The mapping
table is your only reliable conversion. Phase 3 adds two new entries  -  `trunk-a` (br-lab
side, DP port 3) and `trunk-b` (br-lab2 side, DP port 4). When reading the megaflow
output below and seeing a DP port number, look it up in `dpctl/show` before
interpreting." The two bridge-internal ports `br-lab` (DP 1) and `br-lab2` (DP 2) are
visible too  -  Phase 3 has TWO bridge internals where Phase 2 had one.

```
$ sudo ovs-appctl dpctl/dump-flows
recirc_id(0),in_port(4),eth(src=76:7c:13:83:03:70,dst=26:b1:f6:b4:ad:ea),eth_type(0x8100),vlan(vid=10,pcp=0),encap(eth_type(0x0800),ipv4(frag=no)), packets:2, bytes:204, used:0.008s, actions:pop_vlan,6
recirc_id(0),in_port(6),eth(src=26:b1:f6:b4:ad:ea,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(frag=no), packets:2, bytes:196, used:0.008s, actions:push_vlan(vid=10,pcp=0),4
recirc_id(0),in_port(5),eth(src=76:7c:13:83:03:70,dst=26:b1:f6:b4:ad:ea),eth_type(0x0800),ipv4(frag=no), packets:2, bytes:196, used:0.008s, actions:push_vlan(vid=10,pcp=0),3
recirc_id(0),in_port(3),eth(src=26:b1:f6:b4:ad:ea,dst=76:7c:13:83:03:70),eth_type(0x8100),vlan(vid=10,pcp=0),encap(eth_type(0x0800),ipv4(frag=no)), packets:2, bytes:204, used:0.008s, actions:pop_vlan,5
```

Field-by-field walkthrough adapted to the two-bridge topology:

- `recirc_id(0)`  -  Phase 3 single-pipeline-per-bridge (recirc semantics deferred to Phase 5).
- `in_port(N)`  -  DP port number; cross-reference with `dpctl/show` above (e.g.,
  `in_port(5)` is h1; `in_port(6)` is h2; `in_port(3)` is trunk-a; `in_port(4)` is
  trunk-b).

-> **Callout (RESEARCH F5 carry-forward  -  vlan_tci absence in megaflow match key):** for
  the host-port-ingress entries (e.g., `in_port(5)` h1 and `in_port(6)` h2), there is NO
  `vlan_tci` field  -  the match key has `eth_type(0x0800)` directly. This confirms
  untagged ingress on h1's and h2's access wires. For the trunk-port-ingress entries
  (e.g., `in_port(3)` trunk-a and `in_port(4)` trunk-b), there IS an explicit
  `eth_type(0x8100),vlan(vid=10,pcp=0)` block  -  confirming TAGGED ingress on trunk-a's
  and trunk-b's wires. **Phase 3 difference from Phase 2:** the megaflow cache now has
  trunk-port-ingress entries that explicitly carry `eth_type(0x8100),vlan(...)` as part
  of the match key  -  same field absent on access-port entries.

- `actions:push_vlan(vid=10,pcp=0),3`  -  for h1->h2 V10 unicast, push the tag and output
  to DP port 3 (`trunk-a`, which carries to br-lab2). RESEARCH F7 carry-forward
  (`push_vlan` visible on egress to a trunk).
- `actions:pop_vlan,6`  -  for the trunk-b ingress, pop the tag and output to DP port 6
  (h2, which is access tag=10 on br-lab2  -  the access-port egress strips the tag).
- The four entries are the four flow halves of one bidirectional V10 conversation:
  h1->trunk (push), trunk-b ingress->h2 (pop), h2->trunk reverse (push), trunk-a
  ingress->h1 (pop).

```
$ sudo ovs-appctl dpctl/dump-flows
recirc_id(0),in_port(7),eth(src=72:26:ee:64:a7:a4,dst=a2:f8:b1:03:a6:f0),eth_type(0x0800),ipv4(frag=no), packets:2, bytes:196, used:3.072s, actions:push_vlan(vid=20,pcp=0),3
recirc_id(0),in_port(8),eth(src=a2:f8:b1:03:a6:f0,dst=72:26:ee:64:a7:a4),eth_type(0x0800),ipv4(frag=no), packets:2, bytes:196, used:3.072s, actions:push_vlan(vid=20,pcp=0),4
recirc_id(0),in_port(4),eth(src=76:7c:13:83:03:70,dst=ff:ff:ff:ff:ff:ff),eth_type(0x8100),vlan(vid=10,pcp=0),encap(eth_type(0x0806),arp(sip=10.0.10.1,tip=10.0.20.1,op=1/0xff)), packets:2, bytes:92, used:1.028s, actions:2,pop_vlan,6
recirc_id(0),in_port(3),eth(src=a2:f8:b1:03:a6:f0,dst=72:26:ee:64:a7:a4),eth_type(0x8100),vlan(vid=20,pcp=0),encap(eth_type(0x0800),ipv4(frag=no)), packets:2, bytes:204, used:3.072s, actions:pop_vlan,7
recirc_id(0),in_port(5),eth(src=76:7c:13:83:03:70,dst=ff:ff:ff:ff:ff:ff),eth_type(0x0806),arp(sip=10.0.10.1,tip=10.0.20.1,op=1/0xff), packets:2, bytes:84, used:1.028s, actions:push_vlan(vid=10,pcp=0),1,3
recirc_id(0),in_port(4),eth(src=72:26:ee:64:a7:a4,dst=a2:f8:b1:03:a6:f0),eth_type(0x8100),vlan(vid=20,pcp=0),encap(eth_type(0x0800),ipv4(frag=no)), packets:2, bytes:204, used:3.072s, actions:pop_vlan,8
```

-> note: this dump was taken after ALSO running a cross-VLAN ARP from h1 (target
  10.0.20.1). The cross-VLAN ARP from h1 IS installed (the third entry, `in_port(5)`
  h1, ARP with `tip=10.0.20.1`); action list outputs to `1,3` (br-lab internal + trunk-a)
  ONLY. Cross-VLAN containment proven in pipeline form: even though the L3 target is on
  a different VLAN, the ARP broadcast is constrained to V10's flood domain  -  the trunk
  carries it (because V10 is allowed on the trunk) but no VLAN-20 access port receives
  it.

**Side-by-side `ofproto/trace` vs `dpctl/dump-flows` pedagogy** (Phase 2 carry-forward):
for the same probe (broadcast ARP from h1), §9 probe (a)'s `Datapath actions:` line
(`push_vlan(vid=10,pcp=0),1,3`) is byte-for-byte identical to the matching megaflow's
`actions:` field (`push_vlan(vid=10,pcp=0),1,3` in the cross-dump above for the
`in_port(5)` ARP entry). **Same actions, two views: `ofproto/trace` tells you why
(traversal of bridge -> table 0 -> NORMAL -> flood loop); `dpctl/dump-flows` tells you what
(the cached match-key + actions tuple installed for fast-path use).**

---

### 11. ovs-ofctl dump-flows --names  -  the OpenFlow rule-table view (NEW for Phase 3)

#### §11.1  -  Baseline output (RESEARCH §5.1)

```
$ sudo ./lab.sh dump-flows
=== br-lab ===
 cookie=0x0, duration=124.941s, table=0, n_packets=144, n_bytes=11484, priority=0 actions=NORMAL
=== br-lab2 ===
 cookie=0x0, duration=124.935s, table=0, n_packets=144, n_bytes=11532, priority=0 actions=NORMAL

=== Comparison: --names vs default (RESEARCH §5.3 formatter side-effect) ===
$ sudo ovs-ofctl dump-flows --names br-lab
 cookie=0x0, duration=124.952s, table=0, n_packets=144, n_bytes=11484, priority=0 actions=NORMAL

$ sudo ovs-ofctl dump-flows br-lab
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=124.960s, table=0, n_packets=144, n_bytes=11484, idle_age=6, priority=0 actions=NORMAL
```

Walk through:

- `=== br-lab ===` header. Output line: `cookie=0x0, duration=Ns, table=0, n_packets=N,
  n_bytes=N, priority=0 actions=NORMAL`. **Single line per bridge.** No table 1+, no
  `priority>0` rules, no per-VLAN flow rules.
- `=== br-lab2 ===` header. Same shape.

**Pedagogical lesson:** the OpenFlow rule table is the BARE DEFAULT `priority=0
actions=NORMAL` per bridge. All VLAN tagging/stripping/filtering happens INSIDE the
implicit `NORMAL` action handler (`xlate_normal()`, cited in §12)  -  NOT in any explicit
OpenFlow rule. The PORT-attribute layer (`vlan_mode`, `tag`, `trunks`) drives the
behavior; the OpenFlow-rule layer is empty.

#### §11.2  -  Output after break 2 (B3 / empty trunks=[]) (RESEARCH §5.2)

```
$ sudo ./lab.sh dump-flows
=== br-lab ===
 cookie=0x0, duration=147.232s, table=0, n_packets=147, n_bytes=11778, priority=0 actions=NORMAL
=== br-lab2 ===
 cookie=0x0, duration=147.225s, table=0, n_packets=145, n_bytes=11602, priority=0 actions=NORMAL
```

Walk through: structurally IDENTICAL to baseline. Both bridges still show `priority=0
actions=NORMAL`. The `duration=Ns`, `n_packets=N`, `n_bytes=N` counters have moved on
(more time elapsed; more frames forwarded), but the rule itself is unchanged.

**The lesson:** `dump-flows --names` shows OpenFlow rules, NOT per-port VLAN config. The
misconfig is INVISIBLE at the OpenFlow layer because `vlan_mode` and `trunks` are PORT
attributes (OVSDB rows), not flow rules. **This is exactly why we needed `ovs-vsctl
--columns=name,vlan_mode,tag,trunks list Port` in Act 2's diagnosis steps**  - 
`dump-flows` is the wrong tool for diagnosing port-attribute misconfigs. The OpenFlow
rule table is the right tool for OpenFlow-rule misconfigs (Phase 6).

#### §11.3  -  The `--names` formatter side-effect (RESEARCH §5.3 sandbox-verified)

The `man ovs-ofctl` doc claims `--names` only "shows port and table names instead of
numbers". Sandbox testing reveals two additional formatter side-effects (visible in the
comparison block of §11.1's baseline output):

- `--names` SUPPRESSES the `NXST_FLOW reply (xid=0x4):` header line (visible in the
  no-flag form, absent under `--names`).
- `--names` SUPPRESSES the `idle_age=N` field within the flow line (visible in the
  no-flag form's `idle_age=6,`, absent under `--names`).

Both side-effects are independent of `--stats` / `--no-stats`. The `--names` flag's
documented purpose ("port and table names") has no visible effect on `priority=0
actions=NORMAL` because there are no port references in `actions=NORMAL`. **Phase 6
(OpenFlow VLAN actions) WILL produce flow rules with explicit port references like
`actions=push_vlan:0x8100,mod_vlan_vid:100,output:trunk-a`  -  there `--names` vs
`--no-names` becomes useful.** *(Disclaimer: the formatter side-effect is observed as of
OVS 2.17.9; future versions may differ. No man page citation is available  -  this is
empirical observation.)*

#### §11.4  -  D-31 forward-pointer to Phase 6 (CONTEXT D-Phase3-12 verbatim)

*"In Phase 6 you'll fill this table with explicit `push_vlan` / `pop_vlan` /
`mod_vlan_vid` rules. For now, the empty default + table-0 NORMAL action does all the
work  -  every VLAN tagging/stripping you've seen in Phases 2 and 3 is implicit, hidden
inside `xvlan_input_translate()` / `xvlan_output_translate()` per the source citations
in §12."*

This pairs with the **megaflow-cache-empty-on-first-run pedagogy** (Phase 2 UAT
preserved): the empty OpenFlow rule table + the empty megaflow cache (on first run,
before any traffic) + the table-0 NORMAL action together = the entire pre-Phase-6 OVS
dataplane. Phase 6 will fill the rule table with explicit rules; the megaflow cache will
then carry the consequences. Phase 3 IS the deliberate empty-table setup.

---

### 12. Source pointers  -  where trunk frames are admitted, filtered, and preserved at v2.17.9

**Header note** (replaces Phase 2's per-citation v3.7.90-vs-v2.17.9 disclaimer):

*Source pointers below cite the OVS source tree checked out at tag **v2.17.9** (commit
0bea06d99  -  "Set release date for 2.17.9."). The running binary is OVS 2.17.9 from Ubuntu
apt, so its behavior matches this tree with no version skew. Each citation names the
function, structure, macro, or column it refers to, followed by a short paraphrase of
what that object does.*

#### Phase 2 carry-forward citations (11 entries  -  re-pinned to v2.17.9)

- The `vlan_mode` column of the `Port` table in `vswitchd/vswitch.ovsschema`  -  the
  5-value enum (access/trunk/native-tagged/native-untagged/dot1q-tunnel). Phase 2
  carry-forward; same role in Phase 3 (the `trunk` value of this enum is what makes our
  trunk-a/trunk-b ports trunk ports).
- The `vlan_mode` column doc in `vswitchd/vswitch.xml`. Phase 2 carry-forward; the
  implicit-mode-from-tag inference rule still applies in Phase 3 (the *"Otherwise, the
  port is a trunk port. The trunks column value is honored if it is present."* sentence
  is what makes our explicit `vlan_mode=trunk` defensive against accidental future
  inference-path changes).
- The `tag` column doc in `vswitchd/vswitch.xml`. Phase 2 carry-forward; in Phase 3
  the `tag` field appears on `trunk-b` only when break 4 (B1a) sets `vlan_mode=access
  tag=10`.
- `xlate_normal()` in `ofproto/ofproto-dpif-xlate.c`. Phase 2 entry-point citation;
  same role for Phase 3 trunk frames (every frame transits this function regardless of
  port mode).
- The `PORT_VLAN_ACCESS` case of `input_vid_is_valid()` in
  `ofproto/ofproto-dpif-xlate.c`. Phase 2 access-port ingress citation; **Phase 3 §8
  cross-references this for B1a forward direction** (the verbatim drop message
  *"dropping VLAN 10 tagged packet received on port trunk-b configured as VLAN 10 access
  port"* originates from this same case).
- The `PORT_VLAN_ACCESS` case of `xvlan_input_translate()` in
  `ofproto/ofproto-dpif-xlate.c` (stamps `tag` on ingress). Phase 2 carry-forward; cited
  in Phase 3 §4 for contrast with the PORT_VLAN_TRUNK case (next section).
- The `PORT_VLAN_ACCESS` case of `xvlan_output_translate()` in
  `ofproto/ofproto-dpif-xlate.c` (`memset` zero = pop_vlan on egress). Phase 2
  carry-forward; **Phase 3 §8 cross-references this** (this is what makes the B1a
  reverse-direction frame UNTAGGED on `trunk-a`'s wire, which then triggers the
  trunk-port ingress drop).
- The `PORT_VLAN_ACCESS` case of `xbundle_includes_vlan()` in
  `ofproto/ofproto-dpif-xlate.c` (egress filter for access ports). Phase 2 carry-forward;
  cited in Phase 3 §9 probe (c) for cross-VLAN within-bridge drop.
- `xlate_normal_flood()` in `ofproto/ofproto-dpif-xlate.c`. Phase 2 carry-forward;
  cited in Phase 3 §4 (the broadcast-loop iteration that uses `xbundle_includes_vlan()`
  on each candidate destination bundle).
- `output_normal()` in `ofproto/ofproto-dpif-xlate.c`. Phase 2 carry-forward.
- The `tag` + `trunks` conflict `VLOG_WARN` inside `port_configure()` in
  `vswitchd/bridge.c`  -  the misconfig-4-Phase-2 WARN. Phase 2 carry-forward; **Phase 3
  deliberately skips re-demonstrating** because it was exhausted by Phase 2 break 4  - 
  same call, same WARN, same source. Reference here for completeness, not re-cited in
  Phase 3 break narratives.

#### NEW Phase 3 citations (7 entries  -  PORT_VLAN_TRUNK branches and the trunks-column triad)

- The `PORT_VLAN_TRUNK` case of `xvlan_input_translate()` in
  `ofproto/ofproto-dpif-xlate.c`:

  ```c
  case PORT_VLAN_TRUNK:
      xvlan_copy(xvlan, in_xvlan);
      break;
  ```

  **Preserves the wire's vlan_tci verbatim into internal context.** Opposite of the
  access-port case just above (which zero-initializes and then assigns
  `xvlan->v[0].vid = in_xbundle->vlan`). The trunk port TRUSTS the wire; the access port
  STAMPS what was missing. This single case is the source-level reason that "access
  ports turn untagged-on-wire frames into tagged-internally frames" while "trunk ports
  keep the wire's existing tag".

- The `PORT_VLAN_TRUNK` case of `xvlan_output_translate()` in
  `ofproto/ofproto-dpif-xlate.c`:

  ```c
  case PORT_VLAN_TRUNK:
  case PORT_VLAN_NATIVE_TAGGED:
      xvlan_copy(out_xvlan, xvlan);
      break;
  ```

  **Preserves the tag on the wire on egress.** Opposite of the access-port case's
  pop_vlan (`memset(out_xvlan, 0, sizeof(*out_xvlan))`). **This is the function whose
  behavior makes 802.1Q tags visible to `tcpdump -e` on the `trunk-a` wire** (proven
  verbatim by §3 D1 capture). PORT_VLAN_TRUNK and PORT_VLAN_NATIVE_TAGGED share this
  case  -  Phase 4 will name the same case when teaching native-tagged egress.

- The `PORT_VLAN_TRUNK` case of `xbundle_includes_vlan()` in
  `ofproto/ofproto-dpif-xlate.c`:

  ```c
  case PORT_VLAN_TRUNK:
  case PORT_VLAN_NATIVE_UNTAGGED:
  case PORT_VLAN_NATIVE_TAGGED:
      return xbundle_trunks_vlan(xbundle, xvlan->v[0].vid);
  ```

  **The egress trunk-allowlist enforcement entry point**  -  delegates the actual allowlist
  check to `xbundle_trunks_vlan()` (next entry). All three "non-pure-access" port modes
  share this case. This is the function whose return value, in B2's case, returns
  false for VID=20 (because 20 is not in `trunks=[10]`) and excludes `trunk-a` from the
  flood action list.

- `xbundle_trunks_vlan()` in `ofproto/ofproto-dpif-xlate.c`  -  **the Phase 3
  centerpiece source citation**:

  ```c
  static bool
  xbundle_trunks_vlan(const struct xbundle *bundle, uint16_t vlan)
  {
      return (bundle->vlan_mode != PORT_VLAN_ACCESS
              && (!bundle->trunks || bitmap_is_set(bundle->trunks, vlan)));
  }
  ```

  Three observations:

  - The `bundle->vlan_mode != PORT_VLAN_ACCESS` clause  -  access ports do not participate
    in trunk-allowlist checks; they have their own VID==tag check in the `PORT_VLAN_ACCESS`
    case of `xbundle_includes_vlan()`.
  - The `!bundle->trunks` sub-clause  -  when `bundle->trunks` is `NULL`, ALL
    VIDs are allowed. **This is the runtime side of the `trunks` column doc's "if it is
    empty, then the port trunks all VLANs"** (B3 / D-Phase3-06 centerpiece). The
    OVSDB-empty-array -> runtime-NULL-bitmap connection is via `port_configure()` in
    `vswitchd/bridge.c` (next entry).
  - The `bitmap_is_set(bundle->trunks, vlan)` sub-clause  -  when
    `bundle->trunks` is non-NULL, the standard bitmap membership check applies. **This
    is the function that returns false for break 1 (B2  -  V20 not in `trunks=[10]`) and
    break 3 (B5  -  V30 not in `trunks=[10,20]`).**

- The `PORT_VLAN_TRUNK` case of `input_vid_is_valid()` in
  `ofproto/ofproto-dpif-xlate.c`:

  ```c
  case PORT_VLAN_TRUNK:
      if (!xbundle_trunks_vlan(in_xbundle, vid)) {
          xlate_report_error(ctx, "dropping VLAN %"PRIu16" packet "
                             "received on port %s not configured for "
                             "trunking VLAN %"PRIu16,
                             vid, in_xbundle->name, vid);
          return false;
      }
      return true;
  ```

  **Emits the `>>>>` diagnostic for B1a reverse direction.** When the untagged frame
  arrives at `trunk-a` (vid=0), `xbundle_trunks_vlan(trunks=[10,20], vid=0)` returns
  false (0 not in {10, 20}), and this case emits the verbatim *"dropping VLAN 0 packet
  received on port trunk-a not configured for trunking VLAN 0"* we saw in §8.

- The `trunks` column doc in `vswitchd/vswitch.xml`:

  ```xml
  <column name="trunks">
    <p>
      For a trunk, native-tagged, or native-untagged port, the 802.1Q VLAN
      or VLANs that this port trunks; if it is empty, then the port trunks
      all VLANs.  Must be empty if this is an access port.
    </p>
    <p>
      A native-tagged or native-untagged port always trunks its native
      VLAN, regardless of whether <ref column="trunks"/> includes that
      VLAN.
    </p>
  </column>
  ```

  **The phrase "if it is empty, then the port trunks all VLANs" in that first
  paragraph is the documentation half of the empty-list-means-all trap** (B3 /
  D-Phase3-06 centerpiece  -  paired with the runtime side in `xbundle_trunks_vlan()`).

- The VLAN-trunks block of `port_configure()` in `vswitchd/bridge.c`  -  the
  schema-to-runtime translation for trunks:

  ```c
  /* Get VLAN trunks. */
  s.trunks = NULL;
  if (cfg->n_trunks) {
      s.trunks = vlan_bitmap_from_array(cfg->trunks, cfg->n_trunks);
  }
  ```

  **The schema-to-runtime bridge for the empty-list-means-all behavior.** When the OVSDB
  `trunks` column is empty (`[]`), `cfg->n_trunks == 0`, so `s.trunks` stays at its
  initial `NULL` value. That `NULL` is what `xbundle_trunks_vlan()` checks via its
  `!bundle->trunks` sub-clause to bypass the bitmap membership test. **This
  completes the schema-vs-source-vs-runtime triad** introduced in §6 B3 pedagogy:

  - Schema: the `trunks` column doc in `vswitchd/vswitch.xml` (the doc).
  - Schema-to-runtime: `port_configure()` in `vswitchd/bridge.c` (the translation).
  - Runtime check: `xbundle_trunks_vlan()` in `ofproto/ofproto-dpif-xlate.c` (the
    bypass).

  Three layers, three perspectives, ONE configuration trap. (Phase 2 break 4 was the
  FIRST instance of the schema-vs-source-vs-runtime triad pedagogy; Phase 3 break 2 is
  the SECOND.)

#### Closing paragraph

The Phase 3 trunk-port semantic is **two function calls** (the `PORT_VLAN_TRUNK` case of
`xvlan_input_translate()` plus the `PORT_VLAN_TRUNK` case of `xvlan_output_translate()`)
**plus one allowlist function** (`xbundle_trunks_vlan()`, all three in
`ofproto/ofproto-dpif-xlate.c`) **plus one schema document** (the `trunks` column doc in
`vswitchd/vswitch.xml`) **plus one schema-to-runtime translation** (`port_configure()` in
`vswitchd/bridge.c`). Phase 4 (Native VLAN Modes) will reuse the same translation engine
 -  same entry points, same egress filter  -  but with the `PORT_VLAN_NATIVE_TAGGED` and
`PORT_VLAN_NATIVE_UNTAGGED` cases taken instead of the `PORT_VLAN_TRUNK` cases we walked
through in Phase 3.
