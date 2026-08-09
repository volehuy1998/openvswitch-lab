# Lab 02: Access Ports

## Coming from Cisco

If you have configured access ports on a Cisco Catalyst 2960 (or any IOS / IOS-XE switch),
the OVS access-port construct will feel familiar. The end state is the same: a switch port
that carries exactly one VLAN, with no 802.1Q tag on the wire. The difference is plumbing:
on a real switch, the port is a physical RJ-45 socket; on OVS, the port is a veth-pair end
attached to a software bridge, with the "PC" living inside a Linux network namespace.

```
! Cisco IOS                              # OVS / netns
interface GigabitEthernet0/1             ip netns add h1
                                         ip link add h1-eth0 type veth peer name h1
                                         ip link set h1-eth0 netns h1
                                         ip link set h1 up
                                         ovs-vsctl add-port br-lab h1
  switchport mode access                 ovs-vsctl set Port h1 vlan_mode=access
  switchport access vlan 10              ovs-vsctl set Port h1 tag=10
```

The Cisco column is three lines because the physical interface already exists: the chassis
provided the L1 socket. The OVS column is six lines because we are also creating the
"PC" (`ip netns add h1`), the "patch cable" (`ip link add ... type veth peer name ...`),
and plugging the cable into both ends (`ip link set h1-eth0 netns h1` puts the host-side
end into the host's network namespace; `ovs-vsctl add-port br-lab h1` plugs the bridge-side
end into the OVS bridge). Once the cable is in place, the last two lines are the direct
analogue of the Cisco `switchport mode access` / `switchport access vlan N` pair.

### Mental-model bridge

| OVS construct | Cisco IOS analogue | What it represents |
|---------------|---------------------|---------------------|
| `bridge br-lab` | the access-layer switch (e.g., Catalyst 2960) | the physical switch chassis |
| netns `h1`, `h2`, `h3`, `h4` | the four PCs plugged into switch ports | end-host network stacks |
| veth pair (`h1-eth0` ↔ `h1`) | the patch cable from PC NIC to switch port | the wire |
| `vlan_mode=access` | `switchport mode access` | this port carries one VLAN, untagged on the wire |
| `tag=N` | `switchport access vlan N` | the VLAN ID this access port belongs to |

### What does NOT map

OVS does NOT have a `show vlan brief` equivalent. To see per-port VLAN configuration, use
`ovs-vsctl show` for the topology tree (which only shows `tag: N`, not `vlan_mode`) plus
`ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port h1 h2 h3 h4` for the full
per-port VLAN settings (this is the canonical OVS analog of `show vlan brief` for our
purposes, see RESEARCH §5). The OVSDB transactional config model is also unlike Cisco's
running-config / startup-config split: there is no `wr mem` step, every `ovs-vsctl set`
is committed immediately to the persistent OVSDB.

This lab teaches access-port VLAN configuration across three skill axes: configure
(Act 1), troubleshoot (Act 2, four canonical misconfigs), debug (Act 3, three
ofproto/trace probes plus the kernel-megaflow view via `ovs-appctl dpctl/dump-flows`,
introduced for the first time in Phase 2 alongside the Phase 1 Core 4 toolkit). The
lab.sh script reuses the Phase 1 skeleton (down-first idempotent build, six
subcommands, full-form commands throughout) with the 4-host 2-VLAN topology and four
break/fix cases layered on top.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at
`/home/engineer/ovs`. Each one names the function, structure, macro, or schema column
it refers to, followed by the file that holds it, so you can find it with `grep -n`
regardless of which version you have checked out.

---

## Act 1: Build

**Axis: CFG (configure)**: Follow §1 through §4 to build the working 4-host 2-VLAN topology and
prove forwarding within and across both VLANs using the D-18 / D-25 three-pillar standard.

---

### 1. Build the 4-host 2-VLAN topology

Run `./lab.sh up` from the `labs/02-access-ports/` directory. The script calls `down`
first (idempotent), then builds `br-lab` + the four netns hosts + four veth pairs +
per-port VLAN config + a cross-VLAN static route on `h1`.

```
$ sudo ./lab.sh up
Topology up. Run './lab.sh verify' to confirm L2 forwarding on both VLANs.
```

Note: lab.sh runs `down` first to guarantee idempotence (D-09, Phase 1 Pattern 4).
  Running `up` twice produces a clean working topology with zero errors and no leftover
  state.

Note: each port is configured with both `vlan_mode=access` and `tag=N` explicitly. The
  `tag=N` alone would induce access mode by inference (the `else` branch of
  `port_configure()` in `vswitchd/bridge.c`, taken whenever `cfg->vlan_mode` is NULL),
  but explicit `vlan_mode=access` locks intent in OVSDB and bypasses the misconfig-4
  WARN path (RESEARCH §2.1); see Act 2 §8 for why this matters.

Note: a static route `10.0.20.1/32 dev h1-eth0` is added inside h1's netns. This is
  required for the cross-VLAN test in §2. Without it, Linux's IP layer rejects the
  cross-subnet ping with `Network is unreachable` BEFORE the frame reaches OVS, and the
  D-25 three-pillar negative proof is invalid (RESEARCH F2). The literal command, run
  inside h1's netns, is `ip route add 10.0.20.1/32 dev h1-eth0`.

Now show the resulting topology:

```
$ sudo ovs-vsctl show
4acdd2b3-caa3-4f52-bf68-aad07bb80e89
    Bridge br-lab
        Port h2
            tag: 10
            Interface h2
        Port br-lab
            Interface br-lab
                type: internal
        Port h3
            tag: 20
            Interface h3
        Port h1
            tag: 10
            Interface h1
        Port h4
            tag: 20
            Interface h4
    ovs_version: "2.17.9"
```

Note: `Bridge br-lab` contains four ports (`h1`, `h2`, `h3`, `h4`) plus the auto-created
  `Port br-lab` internal-type management port. The full bridge UUID
  `4acdd2b3-caa3-4f52-bf68-aad07bb80e89` (36 characters) is the OVSDB row identifier,
  no shortening, no truncation; this is what `ovs-vsctl show` actually emits (D-19).

Note: each Port shows only `tag: N`. `vlan_mode: access` is NOT printed in `show`
  output (RESEARCH §5). `vlan_mode` is persisted in OVSDB but the default formatter
  omits it. Engineers used to Cisco `show running-config | section interface` may expect
  to see the mode line, and it is not present.

To surface the full per-port VLAN configuration, run:

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port h1 h2 h3 h4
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
```

Note: this is the canonical "second-look" command that surfaces the full per-port VLAN
  config: `vlan_mode : access` for all four ports, `tag` set correctly per VLAN (10 for
  `h1`/`h2`; 20 for `h3`/`h4`), `trunks : []` (empty, no trunk-port config). RESEARCH F6:
  this command MUST be paired with `ovs-vsctl show` in every Act 2 misconfig diagnosis
  section because `show` alone hides the `vlan_mode` column. Make this pairing your
  default reflex when diagnosing access-port misconfigs.

---

### 2. Verify forwarding within and across VLANs

Three sub-blocks corresponding to the three D-29 representative pairs.

**Pair 1: within VLAN 10 (h1 to h2 happy path)**

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.433 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.086 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.041 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2039ms
rtt min/avg/max/mdev = 0.041/0.186/0.433/0.175 ms
```

Note: `0% packet loss`. The first packet's RTT (`0.433 ms`) is higher than the
  subsequent two (`0.086 ms`, `0.041 ms`) because the kernel megaflow cache misses on packet 1
  (slow path through ovs-vswitchd userspace), then installs a megaflow that handles
  packets 2 and 3 directly in the kernel datapath (fast path). You are seeing MAC learning
  plus megaflow installation as a numeric fingerprint in the RTT column.

Note: the canonical ping invocation `ping -c 3 -W 2 <ip>` is locked across the
  curriculum (D-28). Three probes is statistically meaningful; the 2-second per-reply
  timeout makes negative-path tests return in roughly six seconds rather than the
  default thirty.

**Pair 2: within VLAN 20 (h3 to h4 happy path)**

```
$ sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.458 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.086 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.036 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2025ms
rtt min/avg/max/mdev = 0.036/0.193/0.458/0.188 ms
```

Note: VLAN 20 is a first-class peer (not a placeholder), same `0% packet loss` as
  Pair 1, the same first-packet-then-fast-path RTT pattern, proving the `tag=20` ports
  forward identically to the `tag=10` ports. If we only tested VLAN 10, we would not
  know whether VLAN 20 is actually routable in the topology or whether the within-VLAN
  test only happens to work for `tag=10`. Pair 2 closes that gap.

**Pair 3: cross VLAN (h1 to h3 negative path, D-25 three-pillar proof)**

*Pillar 1: ping fails with a meaningful message:*

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.20.1
PING 10.0.20.1 (10.0.20.1) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.1 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2045ms
pipe 3
```

Note: `Destination Host Unreachable`, NOT `Network is unreachable`. This distinction is
  the entire point of the static route added in §1. `Network is unreachable` would mean
  Linux's IP layer rejected the ping before any frame reached OVS: pillars 1 and 2 of
  D-25 would technically pass but for the wrong reason (no frame to capture, no flow to
  trace). `Destination Host Unreachable` means the kernel emitted ARP requests for
  `10.0.20.1` out `h1-eth0` (because of the static route), the ARP frames entered OVS, and
  no ARP reply ever came back. The drop is happening inside OVS, not at the Linux IP
  layer. That is what RESEARCH F2 demands and what the cross-VLAN static route enables.

Note: `100% packet loss`. The corresponding within-VLAN happy paths showed `0% packet
  loss`; the negative path's `100% packet loss` is the symmetric inversion.

*Pillar 2: h3-eth0 is silent during the ping window:*

The Pillar 2 internal check happens inside `lab.sh verify`'s Pair 3 block (see the
verify output below). The check writes a tcpdump pcap on `h3-eth0` while the cross-VLAN
ping runs, then greps the pcap for h1's source MAC. Zero matches = pass.

Note: this rules out "frame arrived at h3 and was dropped by h3's kernel firewall";
  it proves the drop happens at the OVS bridge, not at h3.

*Pillar 3: ofproto/trace shows the drop reason:*

Forward reference: Pillar 3 is covered in Act 3 §9 probe (c). The cross-VLAN ARP
ofproto/trace shows the action list does NOT include `output:<h3-DP-port>` or
`output:<h4-DP-port>`. The absence of cross-VLAN output ports IS the drop reason
in pipeline form.

**Three pairs end-to-end via `lab.sh verify`:**

```
$ sudo ./lab.sh verify
=== Pair 1 (within VLAN 10) - Criterion 1: ARP resolution ===
PASS: h1 has ARP entry for h2 (10.0.10.2)
=== Pair 1 (within VLAN 10) - Criterion 2: Ping h1 -> h2 ===
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.017 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.037 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.107 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2053ms
rtt min/avg/max/mdev = 0.017/0.053/0.107/0.038 ms
PASS: ping h1 -> h2 succeeded (0% packet loss)
=== Pair 1 (within VLAN 10) - Criterion 3: Frames are untagged (no 802.1Q) ===
tcpdump: listening on h1-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PASS: no 802.1Q tag found on h1-eth0 - frames are untagged
=== Pair 2 (within VLAN 20) - Criterion 1: ARP resolution ===
PASS: h3 has ARP entry for h4 (10.0.20.2)
=== Pair 2 (within VLAN 20) - Criterion 2: Ping h3 -> h4 ===
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.029 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.070 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.042 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2028ms
rtt min/avg/max/mdev = 0.029/0.047/0.070/0.017 ms
PASS: ping h3 -> h4 succeeded (0% packet loss)
=== Pair 2 (within VLAN 20) - Criterion 3: Frames are untagged (no 802.1Q) ===
tcpdump: listening on h3-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PASS: no 802.1Q tag found on h3-eth0 - frames are untagged
=== Pair 3 (cross-VLAN block) - Pillar 1: ping h1 -> h3 must fail ===
PING 10.0.20.1 (10.0.20.1) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.1 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2054ms
pipe 3
PASS: cross-VLAN ping failed as expected (100% packet loss / Destination Host Unreachable)
=== Pair 3 (cross-VLAN block) - Pillar 2: tcpdump on h3-eth0 must be silent for h1's MAC ===
PASS: tcpdump on h3-eth0 captured no frames with h1's MAC (76:7c:13:83:03:70) - VLAN isolation holds
=== All three D-29 representative checks passed (D-18 happy-path × 2; D-25 negative-path × 1) ===
```

Note: the final banner, `=== All three D-29 representative checks passed (D-18
  happy-path × 2; D-25 negative-path × 1) ===`, is the D-29 acceptance gate for Phase 2.
  Eight `PASS` lines, zero `FAIL` lines. The script exits 0 on all-pass, non-zero with a
  per-check failure breakdown otherwise.

Note: the full h1 MAC `76:7c:13:83:03:70` (17 characters) appears in the Pillar 2
  PASS line. MAC addresses are randomized per topology rebuild; your run will show a
  different MAC, but the structural fingerprint of the line (a `PASS:` prefix, the text
  `tcpdump on h3-eth0 captured no frames with h1's MAC`, then a parenthesized full
  17-character MAC, then `- VLAN isolation holds`) will be identical.

---

### 3. Capture frames on the wire: proof of untagged ingress

For ACS-01 we need a wire-level proof, not just a forwarding-success proof. Run a tcpdump
on h2's wire while a within-VLAN-10 ping is in flight, and inspect the link-layer
ethertype field byte by byte.

```
$ sudo ip netns exec h2 timeout 5 tcpdump -e -i h2-eth0 -nn -c 6
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on h2-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
21:40:23.510247 76:7c:13:83:03:70 > ff:ff:ff:ff:ff:ff, ethertype ARP (0x0806), length 42: Request who-has 10.0.10.2 tell 10.0.10.1, length 28
21:40:23.510256 6a:cd:a5:f0:28:3c > 76:7c:13:83:03:70, ethertype ARP (0x0806), length 42: Reply 10.0.10.2 is-at 6a:cd:a5:f0:28:3c, length 28
21:40:23.510261 76:7c:13:83:03:70 > 6a:cd:a5:f0:28:3c, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 33506, seq 1, length 64
21:40:23.510268 6a:cd:a5:f0:28:3c > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.1: ICMP echo reply, id 33506, seq 1, length 64
21:40:24.525149 76:7c:13:83:03:70 > 6a:cd:a5:f0:28:3c, ethertype IPv4 (0x0800), length 98: 10.0.10.1 > 10.0.10.2: ICMP echo request, id 33506, seq 2, length 64
21:40:24.525160 6a:cd:a5:f0:28:3c > 76:7c:13:83:03:70, ethertype IPv4 (0x0800), length 98: 10.0.10.2 > 10.0.10.1: ICMP echo reply, id 33506, seq 2, length 64
6 packets captured
6 packets received by filter
0 packets dropped by kernel
```

Note: `ethertype IPv4 (0x0800)` directly after the destination MAC. There is NO
  `ethertype 802.1Q (0x8100)` outer-tag field, and NO `vlan 10,` annotation. **The
  absence of these fields is the verbatim proof that frames on access-port wires are
  untagged (ACS-01).** A trunk-port wire (Phase 3) will show `ethertype 802.1Q (0x8100),
  vlan 10, p 0, ethertype IPv4 (0x0800), …`, that contrast is the central pedagogical
  move from access to trunk.

Note: frame `length 98` = 14B Ethernet header + 84B (IPv4 header + ICMP echo). Adding
  an 802.1Q tag would make this `length 102` (4B tag insertion). The byte-budget
  difference is a numeric proof; Phase 3's trunk-wire capture will show `length 102`.

Note: the first two captured frames are an ARP request/reply pair (`ethertype ARP
  (0x0806), length 42`); the next four are two ICMP echo request/reply pairs (`ethertype
  IPv4 (0x0800), length 98`). The full source MAC `76:7c:13:83:03:70` (h1's veth) and
  destination MAC `6a:cd:a5:f0:28:3c` (h2's veth) appear unshortened in every line,
  17 characters each, no truncation (D-19).

Note: `0 packets dropped by kernel` confirms that tcpdump's snapshot length (`262144
  bytes`) was sufficient and the kernel ring buffer did not overflow during the capture.

---

### 4. What just happened (architectural explanation)

When `h1` sends a frame on `h1-eth0`, the frame arrives at the bridge-side veth peer
(`h1`) with no VLAN tag, untagged on the wire, as proven in §3. Inside `ovs-vswitchd`,
`xlate_normal()` in `ofproto/ofproto-dpif-xlate.c` is the entry point. It calls
`xvlan_input_translate()` in the same file, which stamps the access-port's
configured `tag=10` onto the frame's INTERNAL VLAN context (the frame's bytes-on-the-wire
are NOT modified at this point; what changes is the OVS-internal annotation that drives
forwarding decisions).

Forwarding decisions then run against this internal context:
`xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c` is the egress filter that admits
the frame to peer ports whose `vlan_mode=access tag=N` matches the internal VLAN;
`xlate_normal_flood()` in the same file implements the broadcast-flood loop
that uses this filter for unknown-destination frames.

At egress, before the frame leaves the access-port wire,
`xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c` zeros the egress VLAN context,
meaning "leave this port untagged on the wire", implementing the implicit `pop_vlan`
for access-port egress. That is why the §3 tcpdump on `h2-eth0` shows
`ethertype IPv4 (0x0800)` directly, with no 802.1Q outer tag.

Net result: `tag=N` is the OVS-internal annotation that gates within-VLAN forwarding;
the wire stays untagged. The access-port semantic is three function calls in OVS source.
We will return to each of these by name in Act 3 §11.

---

## Act 2: Break

**Axis: TS (troubleshoot)**: Each section below injects one canonical access-port
misconfig per D-24, captures the symptom output, walks the diagnosis (always pairing
`ovs-vsctl show` with `ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port ...` per
RESEARCH F6), and applies the fix. Run `./lab.sh up` first to ensure a clean topology.

---

### 5. Misconfig 1: wrong tag value (h2 tag=99)

- **What to do:** Inject the misconfig with either `sudo ovs-vsctl set Port h2 tag=99` or
  the lab.sh wrapper `sudo ./lab.sh break 1`. Both routes write the same OVSDB row update
  and produce the same symptom.

- **Symptom:**

  ```
  $ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
  PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
  From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
  From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
  From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

  --- 10.0.10.2 ping statistics ---
  3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2038ms
  pipe 3
  ```

  Note: `Destination Host Unreachable`, NOT just `100% packet loss`. ARP fails BEFORE
    any ICMP is sent (RESEARCH §5.1) because h1's ARP request for `10.0.10.2` is broadcast
    inside VLAN 10 but h2 (now on `tag=99`) is not a member of any VLAN h1 can reach. The
    kernel's ARP-fail path emits the `Destination Host Unreachable` message; the `+3
    errors` field counts those ARP-fail events. This symptom signature (`Destination
    Host Unreachable` × 3 plus `pipe 3`) is what you see on the wrong-tag misconfig.

- **Diagnosis:** First inspect the topology:

  ```
  $ sudo ovs-vsctl show
  4acdd2b3-caa3-4f52-bf68-aad07bb80e89
      Bridge br-lab
          Port h2
              tag: 99
              Interface h2
          Port br-lab
              Interface br-lab
                  type: internal
          Port h3
              tag: 20
              Interface h3
          Port h1
              tag: 10
              Interface h1
          Port h4
              tag: 20
              Interface h4
      ovs_version: "2.17.9"
  ```

  Note: `Port h1` shows `tag: 10`; `Port h2` shows `tag: 99`. The asymmetry is visible
    in a single output. For a wrong-tag misconfig, `ovs-vsctl show` is sufficient on its
    own; the `tag` line is the only field that matters.

  Now pair with the second-look command (RESEARCH F6):

  ```
  $ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port h1 h2
  name                : h1
  vlan_mode           : access
  tag                 : 10
  trunks              : []

  name                : h2
  vlan_mode           : access
  tag                 : 10
  trunks              : []
  ```

  Note: this output reflects the post-fix state (`tag : 10` on both). At the moment of
    the misconfig, `h2` would show `tag : 99`. The point of running this after `show` is
    to confirm `vlan_mode : access` for both ports: the misconfig is purely the `tag`
    value, not a mode mismatch. Without this second look, an engineer might suspect a
    mode bug (since `show` hides `vlan_mode` entirely) and waste time on the wrong path.
    Always pair `show` with `--columns=name,vlan_mode,tag,trunks list Port ...` so the
    full per-port VLAN config is in front of you.

- **Fix:** Restore the correct tag with `sudo ovs-vsctl set Port h2 tag=10` or the
  wrapper `sudo ./lab.sh fix 1`. After the fix, `sudo ./lab.sh verify` should pass all
  three D-29 pairs.

---

### 6. Misconfig 2: port in wrong bridge (h3 in br-typo)

- **What to do:** Run `sudo ./lab.sh break 2`. Internally this performs the four-step
  manual sequence: `sudo ovs-vsctl --may-exist add-br br-typo`; `sudo ovs-vsctl
  --if-exists del-port h3` (bridge name intentionally omitted, see note below); `sudo
  ovs-vsctl --may-exist add-port br-typo h3`; `sudo ovs-vsctl set Port h3
  vlan_mode=access tag=20`. The explicit `set Port h3 vlan_mode=access tag=20` after the
  move is required because `del-port` / `add-port` cycles drop the per-Port VLAN config:
  without re-establishing it, h3 ends up in `br-typo` with NULL `vlan_mode` / `tag`,
  which is a different misconfig than D-24 misconfig 2's "h3 is on the wrong bridge but
  otherwise correctly configured for VLAN 20". The `--may-exist` / `--if-exists` flags
  make the sequence idempotent so it can be re-applied without first running `fix 2`
  (a second `ovs-vsctl add-br br-typo` without `--may-exist` would fatal with `ovs-vsctl:
  cannot create a bridge named br-typo because a bridge named br-typo already exists`).
  The bridge name is omitted from `del-port` because `--if-exists del-port BR PORT` still
  errors with `ovs-vsctl: bridge BR does not have a port PORT` when PORT is attached to a
  DIFFERENT bridge (e.g. after the first `break 2` already moved h3 off `br-lab`); per
  `man ovs-vsctl`, `[--if-exists] del-port [bridge] port` removes the port from whichever
  bridge contains it, or silently no-ops if it is unattached.

- **Symptom:** h3 cannot reach h4 (its same-VLAN peer on the correct bridge). The visible
  signal is in the topology view, not in a ping output: with h3 attached to a separate
  bridge that has no other ports, there is simply nowhere for h3's frames to go. The
  pedagogy here is "before you reach for a ping, read the topology".

- **Diagnosis:**

  ```
  $ sudo ovs-vsctl show
  4acdd2b3-caa3-4f52-bf68-aad07bb80e89
      Bridge br-typo
          Port br-typo
              Interface br-typo
                  type: internal
          Port h3
              tag: 20
              Interface h3
      Bridge br-lab
          Port h2
              tag: 10
              Interface h2
          Port br-lab
              Interface br-lab
                  type: internal
          Port h1
              tag: 10
              Interface h1
          Port h4
              tag: 20
              Interface h4
      ovs_version: "2.17.9"
  ```

  Note: `Bridge br-typo` now exists with `Port h3` inside; `Bridge br-lab` lists only
    `h1`, `h2`, `h4`; `h3` is missing. The bridge boundary is the visual cue; counting
    members under each bridge confirms `h3` is misplaced.

  Pair with `sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port h3` if the
  engineer wants to confirm h3's VLAN config survived the move (it did, because the lab.sh
  break re-set `vlan_mode=access tag=20` after the `add-port br-typo h3`). The diagnostic
  primary for misconfig 2 is the bridge-membership view in `show`; the `--columns` form is
  a secondary confirmation.

- **Fix:** Run `sudo ./lab.sh fix 2`. This reverses both the wrong-bridge attachment AND
  the implicit VLAN-config drop: `sudo ovs-vsctl --if-exists del-port h3` (bridge name
  intentionally omitted, same rationale as `break 2`); `sudo ovs-vsctl --may-exist
  add-port br-lab h3`; `sudo ovs-vsctl set Port h3 vlan_mode=access tag=20`; `sudo
  ovs-vsctl --if-exists del-br br-typo`. The `--if-exists` / `--may-exist` flags make
  `fix 2` symmetrically idempotent with `break 2`: re-running `fix 2` after the
  topology is already healed will exit 0 instead of fataling on `bridge br-lab does not
  have a port h3` or `no bridge named br-typo`.

---

### 7. Misconfig 3: mismatched access-VLANs (h2 retagged to 20)

- **What to do:** Inject with `sudo ovs-vsctl set Port h2 tag=20` or `sudo ./lab.sh
  break 3`. Both `tag` values (10 and 20) are individually valid in this topology; the
  misconfig is the *combination*, not any single field.

- **Symptom:** subtler than misconfig 1 (per RESEARCH §5.3): both `tag` values (10 and
  20) are individually valid in this topology, so no single field is "wrong". The
  misconfig is the *combination*. From h1's perspective, ARP for `10.0.10.2` broadcasts
  inside VLAN 10, but h2 is now in VLAN 20 with h3 and h4. h2 will NOT see the broadcast
  (because the broadcast flood filter at `xbundle_includes_vlan()` admits it only to
  VLAN-10 members, but h2 is no longer a VLAN-10 member). h1 cannot resolve ARP. This is
  the silent unidirectional drop CONTEXT D-24 misconfig 3 names: h1 to h2 fails because
  h2 is no longer a VLAN-10 destination.

- **Diagnosis:**

  ```
  $ sudo ovs-vsctl show
  4acdd2b3-caa3-4f52-bf68-aad07bb80e89
      Bridge br-lab
          Port h2
              tag: 20
              Interface h2
          Port br-lab
              Interface br-lab
                  type: internal
          Port h3
              tag: 20
              Interface h3
          Port h1
              tag: 10
              Interface h1
          Port h4
              tag: 20
              Interface h4
      ovs_version: "2.17.9"
  ```

  Note: `Port h1` shows `tag: 10`; `Port h2` shows `tag: 20`. Both are valid VLAN IDs
    in this topology, but the *intent* (h1 and h2 should be on the same VLAN) is
    violated. The Cisco-trained engineer's mental model intuits this immediately: "VLAN
    trumps subnet". Both IPs are in `10.0.10.0/24`, but VLAN membership decides
    reachability, not IP subnet. The `show` output does not flag the misconfig as wrong;
    it requires the engineer to remember what the topology was supposed to be.

  Pair with `sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port h1 h2 h3 h4`
  to confirm that `vlan_mode : access` is unchanged on every port and only the `tag`
  field on h2 differs from intent.

  For the empirical drop reason, run an ofproto/trace under the misconfig:

  ```
  $ sudo ovs-appctl ofproto/trace br-lab in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806
  Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

  bridge("br-lab")
  ----------------
   0. priority 0
      NORMAL
       -> no learned MAC for destination, flooding

  Final flow: unchanged
  Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
  Datapath actions: push_vlan(vid=10,pcp=0),1
  ```

  Note: `Datapath actions: push_vlan(vid=10,pcp=0),1`. The action list pushes the
    VLAN-10 tag and outputs ONLY to DP port 1 (br-lab internal). There are NO peer-port
    outputs. Compare this against the healthy within-VLAN ARP trace in §9 probe (a),
    which ends with `push_vlan(vid=10,pcp=0),1,pop_vlan,3`. That trailing `,pop_vlan,3`
    (output to h2's DP port) is missing under the misconfig because h2 is no longer a
    VLAN-10 member. h1's broadcast in VLAN 10 has nowhere to flood to. This is the
    pipeline-level proof of the silent unidirectional drop.

- **Fix:** Restore the correct tag with `sudo ovs-vsctl set Port h2 tag=10` or the
  wrapper `sudo ./lab.sh fix 3`.

---

### 8. Misconfig 4: tag + trunks conflict (the WARN-vs-silent path)

- **What to do:** Run `sudo ./lab.sh break 4`. Internally this is a **two-step sequence**:
  `sudo ovs-vsctl clear Port h1 vlan_mode` followed by `sudo ovs-vsctl set Port h1 tag=10
  trunks=[20]`. Critical (RESEARCH F4): the `clear` step is REQUIRED to trigger the WARN.
  If `vlan_mode=access` is already explicitly set (as `up()` does), adding `trunks=[20]`
  is silent: no log line, no diagnostic signal. Only when `vlan_mode` is NULL does the
  `else` branch of `port_configure()` in `vswitchd/bridge.c` fire and emit the WARN with
  its `VLOG_WARN("port %s: ignoring trunks in favor of implicit vlan", port->name)` call.
  **This is the most important sequencing detail in Phase 2; remember it.**

- **Symptom:** no ping symptom, because the bridge keeps forwarding correctly (OVS
  chose `tag=10` and discarded `trunks=[20]`). The symptom is in the daemon log, not on
  the wire. An engineer who only runs pings will never notice this misconfig; it will
  ride along in the running config until the engineer rebuilds the topology and is
  surprised by a behavioral change, or until a future configuration touch reveals the
  inconsistency. **This is the access-port misconfig that "works" until it doesn't.**

- **Diagnosis:** First `ovs-vsctl show`:

  ```
  $ sudo ovs-vsctl show
  4acdd2b3-caa3-4f52-bf68-aad07bb80e89
      Bridge br-lab
          Port h2
              tag: 10
              Interface h2
          Port br-lab
              Interface br-lab
                  type: internal
          Port h3
              tag: 20
              Interface h3
          Port h1
              tag: 10
              trunks: [20]
              Interface h1
          Port h4
              tag: 20
              Interface h4
      ovs_version: "2.17.9"
  ```

  Note: `Port h1` shows BOTH `tag: 10` AND `trunks: [20]` lines under the same Port
    block. The schema accepts this combination silently; the visible cue is the
    side-by-side presence of both lines, which on a healthy access port should never
    occur (the `trunks` column documentation in `vswitchd/vswitch.xml` states that
    `trunks` "must be empty if this is an access port").

  Pair with the second-look command (RESEARCH F6):

  ```
  $ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port h1
  name                : h1
  vlan_mode           : []
  tag                 : 10
  trunks              : [20]
  ```

  Note: `vlan_mode : []`, empty after the clear. `tag : 10` and `trunks : [20]` are
    both set. The engineer can see now WHY `show` looked the way it did: with `vlan_mode`
    NULL, OVS will infer the mode from `tag`/`trunks`, which is exactly the path the
    `VLOG_WARN()` call in `port_configure()` warns about.

  Now read the daemon log:

  ```
  $ sudo tail -n 1 /var/log/openvswitch/ovs-vswitchd.log
  2026-05-01T21:44:49.821Z|00175|bridge|WARN|port h1: ignoring trunks in favor of implicit vlan
  ```

  Note: the verbatim WARN line is `2026-05-01T21:44:49.821Z|00175|bridge|WARN|port h1:
    ignoring trunks in favor of implicit vlan`. Format breakdown:
    `2026-05-01T21:44:49.821Z` is the UTC timestamp; `|00175|` is the daemon log sequence
    number (monotonic across daemon lifetime); `bridge` is the OVS source module name
    (file `vswitchd/bridge.c`); `WARN` is the severity; the message body `port h1:
    ignoring trunks in favor of implicit vlan` is the literal string in the
    `VLOG_WARN()` call inside `port_configure()` in `vswitchd/bridge.c`.
    Every field is full-form: no shortened timestamp, no truncated sequence number, no
    abbreviated module name (D-19).

  **Schema-vs-source-vs-log pedagogy** (RESEARCH §2.2):

  The schema permits it: the `vlan_mode` key of the Port table in
  `vswitchd/vswitch.ovsschema` does not encode mutual exclusion between `tag` and
  `trunks`. The source reconciles it: the `else` branch of `port_configure()` in
  `vswitchd/bridge.c` infers `PORT_VLAN_ACCESS` from `tag` and discards
  `trunks`. The log narrates it: the `VLOG_WARN()` call in that same branch emits
  the WARN. Three layers, three perspectives, one configuration error. The Cisco
  analog (`switchport access vlan` and
  `switchport trunk allowed vlan` on the same interface) would be rejected at config
  time on the CLI; OVS accepts it at the schema layer and silently reconciles. This is
  the schema-vs-source-vs-log triad; remember it for Phase 3 and beyond, where similar
  accept-then-reconcile behaviors recur.

- **Fix:** Run `sudo ./lab.sh fix 4`. Internally this is a **two-step reverse sequence**:
  `sudo ovs-vsctl clear Port h1 trunks` followed by `sudo ovs-vsctl set Port h1
  vlan_mode=access tag=10`. Order matters: clear `trunks` first, then re-establish
  explicit `vlan_mode=access` so the WARN-bypass state is restored (the `else` branch of
  `port_configure()` will no longer be entered on subsequent port-config changes).

---

## Act 3: See Inside

**Axis: DBG (debug)**: Use the OpenFlow-pipeline tracer (the `ofproto/trace` subcommand
of `ovs-appctl`, walked through in §9) on three probe frames (the D-27 probe set), then
use `ovs-appctl dpctl/show` and `ovs-appctl dpctl/dump-flows` to read the kernel
megaflow cache the OpenFlow pipeline populates. Close with a source-pointer tour into
the OVS source tree showing where each behavior we observed is implemented.

---

### 9. ofproto/trace via ovs-appctl: three probes side-by-side

The lab.sh `trace` subcommand emits three ofproto/trace probes per D-27. All three use
full-form invocations per D-20: every field listed (`in_port=`, `dl_src=`, `dl_dst=`,
`dl_type=`), no `,...` ellipsis, no field shortening.

**Probe (a): within-VLAN ARP broadcast (flood-within-VLAN demo):**

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806
Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
Datapath actions: push_vlan(vid=10,pcp=0),1,pop_vlan,3
```

Note: read this top-to-bottom, five sections. `Flow:` is the parsed input: the trace
  parsed our `dl_src`/`dl_dst`/`dl_type`/`in_port` invocation and filled in zero defaults
  for the unspecified ARP fields (`arp_spa=0.0.0.0`, `arp_tpa=0.0.0.0`, `arp_op=0`,
  `arp_sha=00:00:00:00:00:00`, `arp_tha=00:00:00:00:00:00`). Note the explicit
  `vlan_tci=0x0000`: at the trace-level flow description, ofproto/trace IS willing to
  spell out "no VLAN tag" as a zero TCI. The kernel megaflow representation in §10
  handles this differently; keep that comparison in mind.

Note: the `bridge("br-lab")` block shows the OpenFlow rule that matched:
  `0. priority 0 NORMAL` with the action narration `-> no learned MAC for destination,
  flooding`. There is one rule (priority 0 NORMAL) because we have not installed any
  custom OpenFlow flows; OVS's built-in NORMAL-action rule is the catch-all.

Note: `Megaflow:` shows the wildcard-aware match key that the kernel will install,
  narrower than the `Flow:` line because the kernel only needs to discriminate on the
  fields the rule actually examined.

Note: `Datapath actions: push_vlan(vid=10,pcp=0),1,pop_vlan,3`. The broadcast is
  pushed with VLAN-10 internal tag, output to DP port 1 (br-lab internal, the L2
  learning fabric), popped, and output to DP port 3 (h2's DP port). DP port 4 (h3) and
  DP port 5 (h4) are NOT in the action list because they are VLAN-20 ports; the
  `xbundle_includes_vlan()` filter in `ofproto/ofproto-dpif-xlate.c` excluded them.

**Probe (b): within-VLAN ICMP unicast (learned-MAC forwarding demo):**

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=6a:cd:a5:f0:28:3c,dl_type=0x0800
Flow: ip,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=6a:cd:a5:f0:28:3c,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=6a:cd:a5:f0:28:3c,nw_frag=no
Datapath actions: 3
```

Note: `-> forwarding to learned port` (NOT `flooding`). The ARP-cache-populating ping
  from §2 left h2's MAC `6a:cd:a5:f0:28:3c` in the bridge's MAC learning table, so the
  unicast frame is unicast-forwarded directly rather than flooded.

Note: `Datapath actions: 3`, a single bare DP port number. The implicit `pop_vlan`
  for the access-port unicast fast path is NOT explicit in the action list because the
  kernel optimizes same-VLAN access-to-access unicast to direct port-to-port forwarding
  without ever materializing the tag in the action sequence (RESEARCH §4.1 / F7). This
  is the unicast fast-path shape: bare integer actions. Compare with probe (a)'s
  `push_vlan(vid=10,pcp=0),1,pop_vlan,3` broadcast-flood shape: same VLAN, same OpenFlow
  rule (priority 0 NORMAL), but two different action shapes. We will see this contrast
  again at the megaflow layer in §10.

**Probe (c): cross-VLAN ARP broadcast (drop demo, D-25 third pillar):**

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,dl_type=0x0806
Flow: arp,in_port=1,vlan_tci=0x0000,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_spa=0.0.0.0,arp_tpa=0.0.0.0,arp_op=0,arp_sha=00:00:00:00:00:00,arp_tha=00:00:00:00:00:00

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,arp,in_port=1,dl_src=76:7c:13:83:03:70,dl_dst=ff:ff:ff:ff:ff:ff,arp_op=0
Datapath actions: push_vlan(vid=10,pcp=0),1,pop_vlan,3
```

Note (D-25 third pillar, the critical callout): the `Datapath actions:` line outputs
  only to within-VLAN-10 ports: DP port 1 (br-lab internal) and DP port 3 (h2's DP
  port). It does NOT include `output:<h3-DP-port>` (DP 4) or `output:<h4-DP-port>` (DP 5).
  **The absence of cross-VLAN output ports is the proof in pipeline form that the drop
  happens at the OVS bridge.** This is the third pillar of D-25 (alongside §2 Pair 3's
  Pillar 1 ping-fails and Pillar 2 tcpdump-silent). Three pillars: ping fails (h1's
  point of view), wire silent (h3's point of view), action list omits cross-VLAN ports
  (OVS's point of view). Closes the explanatory gap.

Note: probe (c) is byte-for-byte identical to probe (a) in its invocation (same
  `dl_src`, same `dl_dst`, same `dl_type`, same `in_port`): h1 broadcasting an ARP. The
  difference is what the engineer is asking: probe (a) was "show me which ports flooded
  the broadcast within VLAN 10"; probe (c) is "show me which ports DID NOT receive the
  broadcast, the ones in VLAN 20". Same pipeline, two readings. The action list is the
  same because the bridge does not see "h1 wanted to ARP for 10.0.20.1"; it sees a
  broadcast Ethernet frame from h1's port. The proof of the cross-VLAN drop is that the
  flood targets (DP port 3 only, plus br-lab internal) match the within-VLAN-10
  membership exactly: no h3 (DP 4), no h4 (DP 5).

---

### 10. ovs-appctl dpctl/show + dpctl/dump-flows: the kernel-cache view

ofproto/trace tells you what the OpenFlow pipeline WOULD do; dpctl/dump-flows tells you
what the kernel actually CACHED and matched on real packets. The two views are
complementary. Always read `dpctl/show` immediately before `dpctl/dump-flows`. The DP
port namespace is different from the OF port namespace, and you will misread every
match key without the mapping in front of you (RESEARCH F3).

```
$ sudo ovs-appctl dpctl/show
system@ovs-system:
  lookups: hit:81 missed:74631 lost:0
  flows: 0
  masks: hit:252 total:0 hit/pkt:0.00
  cache: hit:50 hit-rate:0.07%
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
  port 1: br-lab (internal)
  port 2: h1
  port 3: h2
  port 4: h3
  port 5: h4
```

Note (RESEARCH F3, the critical callout): DP ports are NOT the same as OF ports.
  `port 1: br-lab (internal)` is the bridge's internal management port (DP-1 corresponds
  to OF port LOCAL=65534). The four host ports start at DP-2: `port 2: h1`, `port 3: h2`,
  `port 4: h3`, `port 5: h4`. When reading the megaflow output below and seeing
  `in_port(2)`, do NOT think "OF port 2 = h2"; that is wrong. `in_port(2)` is h1 in the
  DP namespace. Always read `dpctl/show` next to `dpctl/dump-flows` (which is why
  `lab.sh trace` emits them sequentially).

| Host | OF port (used by `ofproto/trace`, `ovs-ofctl`) | DP port (used by `dpctl/dump-flows`) |
|------|-------------------------------------------------|---------------------------------------|
| `br-lab` (LOCAL) | 65534 | 1 |
| `h1` | 1 | 2 |
| `h2` | 2 | 3 |
| `h3` | 3 | 4 |
| `h4` | 4 | 5 |

Note: `port 0: ovs-system (internal)` is the system-wide OVS datapath, not a per-bridge
  port. You will see it in `dpctl/show` but never as an `in_port(0)` in megaflow match
  keys. `lookups: hit:81 missed:74631 lost:0` shows the cumulative datapath-lookup
  counters; `lost:0` means no packets were dropped because of cache pressure.

Now dump the megaflow cache after a within-VLAN-10 ping:

```
$ sudo ovs-appctl dpctl/dump-flows
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=6a:cd:a5:f0:28:3c),eth_type(0x0800),ipv4(frag=no), packets:2, bytes:196, used:0.008s, actions:3
recirc_id(0),in_port(3),eth(src=6a:cd:a5:f0:28:3c,dst=76:7c:13:83:03:70),eth_type(0x0806), packets:0, bytes:0, used:never, actions:2
recirc_id(0),in_port(3),eth(src=6a:cd:a5:f0:28:3c,dst=76:7c:13:83:03:70),eth_type(0x0800),ipv4(frag=no), packets:2, bytes:196, used:0.008s, actions:2
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=ff:ff:ff:ff:ff:ff),eth_type(0x0806),arp(sip=10.0.10.1,tip=10.0.10.2,op=1/0xff), packets:0, bytes:0, used:never, actions:push_vlan(vid=10,pcp=0),1,pop_vlan,3
```

Field-by-field walkthrough (RESEARCH §4.1):

Note: `recirc_id(0)`, recirculation ID. For Phase 2's single-bridge no-patch-port
  topology, always 0. Recirc semantics deferred to Phase 5.

Note: `in_port(N)`, the DP port number per the §10 callout above. `in_port(2)` is h1;
  `in_port(3)` is h2.

Note: `eth(src=76:7c:13:83:03:70,dst=6a:cd:a5:f0:28:3c)`, Ethernet src/dst MAC match.
  Full 17-character MACs, no shortening (D-19).

Note: `eth_type(0x0800)` is IPv4; `eth_type(0x0806)` is ARP. `arp(sip=10.0.10.1,
  tip=10.0.10.2,op=1/0xff)` shows the ARP fields; the `/0xff` is the wildcard mask on
  `op` (the kernel matched the full `op` byte).

Note (RESEARCH F5, the critical wording-fix callout): NO `vlan_tci` field appears in
  this match key. Its absence is what proves untagged ingress on the wire. The field
  literally does not appear; do NOT look for `vlan_tci=0x0000` in the megaflow output.
  (`ofproto/trace`'s `Flow:` line in §9 DID show `vlan_tci=0x0000`; that field appears
  in the trace-level flow description, not in the cached megaflow. The two views differ
  here on purpose: the megaflow only matches on fields the rule actually examined, and
  for an access port the rule never had to examine the VLAN tag because it was assumed
  zero by the input-bundle's `vlan_mode=access` configuration.)

Note: `actions:3` (entry 1) and `actions:2` (entries 2 and 3) are the **unicast
  fast-path** shape: bare DP port numbers, no `push_vlan`/`pop_vlan` in the action list.
  The kernel optimizes same-VLAN access-to-access unicast to direct port-to-port forwarding;
  the OVS-internal VLAN context never appears on the wire and never appears in the
  cached action list. This is the cheap path.

Note: `actions:push_vlan(vid=10,pcp=0),1,pop_vlan,3` (entry 4) is the
  **broadcast/flood** shape: push the VLAN-10 tag, output to DP port 1 (br-lab
  internal), pop the tag, output to DP port 3 (h2's DP port). The OVS-internal VLAN
  context is made explicit because the broadcast must thread the L2-learning fabric
  (DP 1) and arrive at the within-VLAN peer (DP 3). The fact that you see
  `push_vlan(vid=10,pcp=0)` here while the wire stays untagged (proven in §3) is the
  OVS-internal nature of this tag context: it is operating on an internal annotation,
  not a wire encoding.

Note (RESEARCH F7, the critical contrast callout): the `push_vlan`/`pop_vlan` actions
  appear ONLY on the broadcast/ARP-flood entries, NOT on the unicast ICMP entries. Same
  VLAN, same OpenFlow rule (priority 0 NORMAL), but two different megaflow shapes:
  that is the kernel's broadcast-vs-unicast optimization made visible. Unicast
  fast-path shape is `actions:N` (bare integer DP-port number); broadcast/flood shape
  for VLAN 10 is `actions:push_vlan(vid=10,pcp=0),1,pop_vlan,3` (push the internal tag,
  output to the L2-learning fabric at DP port 1, pop the tag, output to the within-VLAN
  peer's DP port). Knowing this contrast makes `dpctl/dump-flows` output legible at a
  glance.

Now after a cross-VLAN ping attempt (h1 to 10.0.20.1, with `h3 to h4` having previously
populated VLAN-20 entries):

```
$ sudo ovs-appctl dpctl/dump-flows
recirc_id(0),in_port(5),eth(src=7e:9c:cd:26:58:86,dst=42:0d:bc:00:78:51),eth_type(0x0800),ipv4(frag=no), packets:2, bytes:196, used:3.076s, actions:4
recirc_id(0),in_port(5),eth(src=7e:9c:cd:26:58:86,dst=42:0d:bc:00:78:51),eth_type(0x0806), packets:0, bytes:0, used:never, actions:4
recirc_id(0),in_port(2),eth(src=76:7c:13:83:03:70,dst=ff:ff:ff:ff:ff:ff),eth_type(0x0806),arp(sip=10.0.10.1,tip=10.0.20.1,op=1/0xff), packets:2, bytes:84, used:1.028s, actions:push_vlan(vid=10,pcp=0),1,pop_vlan,3
recirc_id(0),in_port(4),eth(src=42:0d:bc:00:78:51,dst=7e:9c:cd:26:58:86),eth_type(0x0800),ipv4(frag=no), packets:2, bytes:196, used:3.076s, actions:5
recirc_id(0),in_port(4),eth(src=42:0d:bc:00:78:51,dst=ff:ff:ff:ff:ff:ff),eth_type(0x0806),arp(sip=10.0.20.1,tip=10.0.20.2,op=1/0xff), packets:0, bytes:0, used:never, actions:push_vlan(vid=20,pcp=0),1,pop_vlan,5
```

Note (RESEARCH §4.2, the critical structural callout): the cross-VLAN ARP from h1 IS
  installed as a megaflow, see entry 3:
  `in_port(2),eth(src=76:7c:13:83:03:70,dst=ff:ff:ff:ff:ff:ff),eth_type(0x0806),
  arp(sip=10.0.10.1,tip=10.0.20.1,op=1/0xff)`. But its action list is
  `push_vlan(vid=10,pcp=0),1,pop_vlan,3`, output ONLY to DP port 3 (h2 = within-VLAN-10
  peer). It does NOT include cross-VLAN DP ports (DP 4 = h3, DP 5 = h4). **The
  cross-VLAN drop is NOT proven by "no megaflow exists"; it is proven by "the
  megaflow's action list omits the cross-VLAN output ports".** This is the structural
  fingerprint to look for when diagnosing VLAN-isolation behavior in the megaflow cache.

Note: entries 1, 2, 4, 5 are the VLAN-20 within-VLAN flows from a prior `h3 to h4` ping,
  `in_port(4)` and `in_port(5)` only (DP 4 = h3, DP 5 = h4). They show the same shape
  pair as VLAN 10's: bare-integer unicast (`actions:5`, `actions:4`) and broadcast-flood
  with `push_vlan(vid=20,pcp=0)` (entry 5). Two VLANs, two independent forwarding
  domains, visible as two independent action-list shapes.

**Side-by-side ofproto/trace vs dpctl/dump-flows pedagogy:**

For the same probe (broadcast ARP from h1), §9 probe (a)'s `Datapath actions:` line is
byte-for-byte identical to §10's matching megaflow's `actions:` field:
`push_vlan(vid=10,pcp=0),1,pop_vlan,3` in both. Same actions, two views: ofproto/trace
tells you why (which OpenFlow rule matched, which pipeline step ran); dpctl/dump-flows
tells you what (the kernel's cached match-key + action-list pair). The kernel installs
verbatim what ofproto/trace predicts, no rule-table optimization, no recirc_id
stitching (that comes in Phase 5). This byte-for-byte identity is what makes the two
tools complementary rather than redundant.

| Field | ofproto/trace says | dpctl/dump-flows says | Why |
|-------|---------------------|------------------------|-----|
| Input port | `in_port=1` (OF port) | `in_port(2)` (DP port) | Different namespaces. Both refer to h1. |
| VLAN context (input) | `vlan_tci=0x0000` (untagged on wire) | (no `vlan_tci` field at all) | Both confirm: no tag on the access-port wire. ofproto/trace spells it out as `0x0000`; dpctl omits the field entirely (RESEARCH F5). |
| Match-key surface | Wide: explicit `arp_spa`, `arp_tpa`, `arp_op`, etc. | Narrow: only fields the megaflow needed to discriminate. | ofproto/trace shows what the OpenFlow rule MATCHED ON; dpctl/dump-flows shows what the kernel megaflow CACHED. Megaflow keys are subsets: the kernel installs the broadest-possible match that still produces the same forwarding decision, for performance. |
| Pipeline view | `bridge("br-lab")` then `0. priority 0 NORMAL` then `-> no learned MAC for destination, flooding` (rule-level reasoning) | (no rule trace; just the cached match+action pair) | ofproto/trace is the OpenFlow-pipeline-walker; dpctl/dump-flows is the kernel-cache view. |
| Action list | `Datapath actions: push_vlan(vid=10,pcp=0),1,pop_vlan,3` | `actions:push_vlan(vid=10,pcp=0),1,pop_vlan,3` | Identical: the kernel installed exactly what ofproto/trace predicted. |

---

### 11. Source pointers: where the tag is stamped, dropped, and stripped in the OVS source tree

Source pointers below cite the OVS source tree at version **v2.17.9** (matches the
running ovs-vswitchd 2.17.9 apt binary). Both the source tree and the running daemon
are 2.17.9, so the named objects cited below match the behavior you observe.

Eleven citations follow, in the order an access-port frame transits them: schema first
(how OVS describes itself), then the translation engine (how a frame moves through the
pipeline), then the misconfig-4 source line (how the daemon narrates the inference error
back to the operator).

**Schema entries: `vswitchd/`:**

- The `vlan_mode` key of the Port table in `vswitchd/vswitch.ovsschema` is the
  five-value enum schema definition: `["trunk", "access", "native-tagged",
  "native-untagged", "dot1q-tunnel"]`, enforced at the OVSDB schema layer. `min: 0,
  max: 1` makes the column optional. When NULL, the mode is inferred by the `else`
  branch of `port_configure()` in `vswitchd/bridge.c` from `tag` and `trunks`. This
  is where `vlan_mode=access` is first validated as one of the five legal values. Any
  other string gets rejected at the OVSDB layer before `port_configure()` ever sees it.

- The `vlan_mode` column documentation block in `vswitchd/vswitch.xml` documents
  the implicit-mode-from-tag inference rule: *"When this column is empty, a default mode
  is selected as follows: If `tag` contains a value, the port is an access port. The
  `trunks` column should be empty. Otherwise, the port is a trunk port. The `trunks`
  column value is honored if it is present."* It documents the inference path but is
  silent on what happens when both `tag` and `trunks` are set with `vlan_mode` empty;
  that is the WARN path documented only in source comments and in the `VLOG_WARN()`
  call inside `port_configure()`.

- The `tag` column documentation in `vswitchd/vswitch.xml` reads: *"For an access port,
  the port's implicitly tagged VLAN. For a native-tagged or native-untagged port, the
  port's native VLAN. Must be empty if this is a trunk port."* The "Must be empty"
  clause is documentation, not enforced by schema (verified empirically by misconfig 4
  in §8: `tag=10 trunks=[20]` is accepted at the schema layer and reconciled at the
  source layer rather than rejected).

- The `trunks` column documentation in `vswitchd/vswitch.xml` mirrors the
  asymmetric "Must be empty if this is an access port" doc-only constraint. Phase 2's
  misconfig 4 exercises exactly this gap between docs and enforcement.

**Translation-engine entries: the frame's transit through `xlate_normal()`:**

- `xlate_normal()` in `ofproto/ofproto-dpif-xlate.c` is the entry point invoked by
  table 0's implicit `NORMAL` action. Walks, in order: input-bundle lookup, then malformed-frame drop,
  then mirror-output drop, then `xvlan_extract()`, then `input_vid_is_valid()`, then
  `xvlan_input_translate()`, then `is_admissible()`, then MAC learning, then output-bundle decision,
  then `xlate_normal_flood()` or direct `output_normal()`. Every Phase-2 access-port frame
  transits this function; it is the master citation. When you see `0. priority 0 NORMAL`
  in an ofproto/trace output, this is the function being entered.

- `xvlan_input_translate()` in `ofproto/ofproto-dpif-xlate.c` establishes the
  OVS-internal VLAN tag context. In its `PORT_VLAN_ACCESS` case, it
  zero-initializes the output xvlan, then assigns `xvlan->v[0].vid = in_xbundle->vlan`,
  i.e., it stamps the access-port's configured tag onto the frame's internal context.
  **This is where `tag=10` becomes the internal "this frame is in VLAN 10" annotation**
  that drives all downstream forwarding decisions. The frame's bytes-on-the-wire are
  unchanged at this point; what changes is the OVS-internal flow context.

- `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c` enforces "tagged frame on
  access port gets dropped". In its `PORT_VLAN_ACCESS` case, any nonzero VID on ingress is
  rejected with `xlate_report_error(ctx, "dropping VLAN %"PRIu16" tagged packet received
  on port %s configured as VLAN %d access port")`. Untagged ingress (vid==0) is allowed.
  **This is the function that enforces the "frames on access-port wires are always
  untagged" semantic** (ACS-01's wire-side rule). If a tagged frame ever did arrive at
  h1's port (which it never does in this lab because Linux netns hosts always emit
  untagged frames), this function would drop it and emit a trace-level error message.

- `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c` is the implicit egress
  pop_vlan. In its `PORT_VLAN_ACCESS` case, the body is
  `memset(out_xvlan, 0, sizeof(*out_xvlan));`, zero the egress VLAN context, meaning
  "leave this port untagged on the wire". **This is the function that strips the tag at
  egress**: the implicit `pop_vlan` for access-port egress that §3's tcpdump capture
  proves byte-for-byte (`ethertype IPv4 (0x0800)`, no `0x8100`, no `vlan 10,`).

- `xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c` is the egress
  VLAN-membership filter. Its `PORT_VLAN_ACCESS` case is:
  `return xvlan->v[0].vid == xbundle->vlan && xvlan->v[1].vid == 0`. **This is the
  function that drops a VLAN-10 frame at egress on a VLAN-20 access port**: the
  cross-VLAN block that §2 Pair 3 exercises and §9 probe (c) proves in pipeline form.
  When the action list of an ofproto/trace omits a peer's port, this filter is the
  reason.

- `xlate_normal_flood()` in `ofproto/ofproto-dpif-xlate.c` is the broadcast-flood
  loop. Iterates every xbundle on the bridge and outputs to those that pass
  `xbundle_includes_vlan(xbundle, xvlan) && xbundle->floodable`. **This is the function
  that limits broadcast flooding to within-VLAN members**: the implementation of "ARP
  within VLAN 10 reaches h2 but not h3/h4". When `ofproto/trace` emits
  `-> no learned MAC for destination, flooding`, this is the function that runs.

**Misconfig-4 source statement: the `VLOG_WARN()` call in `port_configure()`:**

- The `VLOG_WARN("port %s: ignoring trunks in favor of implicit vlan", port->name)` call
  inside `port_configure()` in `vswitchd/bridge.c`
  **is the source statement for misconfig 4's runtime warning.** It sits in the `else`
  branch of `port_configure()`'s VLAN-mode inference: when `cfg->vlan_mode` is
  NULL, infer from `tag`/`trunks`; if `tag` is set, mode becomes `PORT_VLAN_ACCESS`; if
  `trunks` is also set, emit this WARN and discard `trunks`. **Without explicit
  `vlan_mode=access`, this inference path is entered on every port-config change.** That
  is why `up()` sets `vlan_mode=access` explicitly: it bypasses this inference path
  entirely (RESEARCH §2.1). The verbatim WARN line captured in §8,
  `2026-05-01T21:44:49.821Z|00175|bridge|WARN|port h1: ignoring trunks in favor of
  implicit vlan`, is what this `VLOG_WARN()` call emits.

The Phase 2 access-port semantic is six function calls in `xlate_normal()` plus one
schema enum plus three column docs plus one log line. Phase 3 (Trunk Ports) and Phase 4
(Native VLAN Modes) reuse the same translation engine: same entry point at
`xlate_normal()`, same egress filter at `xbundle_includes_vlan()`, but with
`PORT_VLAN_TRUNK` and `PORT_VLAN_NATIVE_*` branches taken instead of the
`PORT_VLAN_ACCESS` branches we walked through in Phase 2.

---

*Lab 02 complete. Confirm with `sudo ./lab.sh verify` (expect three D-29 pairs PASS) and
`sudo ./lab.sh down` to tear down.*
