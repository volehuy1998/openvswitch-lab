# Lab 06: Native-VLAN Trunk Modes

## Coming from Cisco

If you have configured a trunk port with a native VLAN on a Cisco Catalyst (`switchport trunk native vlan N`) or on a Juniper QFX or EX (`set interfaces ge-0/0/X unit 0 family ethernet-switching native-vlan-id N`), you already have the closest mental model the OVS world will give you for a native-VLAN trunk port. A Cisco trunk's native VLAN is the one VLAN that crosses the trunk untagged on egress and is implicitly classified into that VLAN on ingress when no 802.1Q header is present. A Juniper native-vlan-id behaves the same way. OVS does the same thing through three OVSDB Port columns set together: `vlan_mode=native-untagged`, `tag=N` (the native VLAN), and `trunks=[A,B,...]` (the explicit allowed-VLAN list). Like Phase 5's SVI (which IS the clean physical-switch analogue at the bridge-SVI level), native-VLAN trunk mode IS the clean physical-switch analogue at the trunk level. The native-untagged-with-tag-N port maps directly to a Cisco trunk's native VLAN N. This is the chapter where the OVS trunk mental model lines up exactly with the traditional-switch trunk mental model.

```
! Cisco IOS                                      # Juniper Junos                                                              # OVS
interface GigabitEthernet0/1                     set interfaces ge-0/0/1 unit 0 family ethernet-switching interface-mode trunk  ovs-vsctl set Port patch-lab-to-lab2 vlan_mode=native-untagged tag=20 trunks=[10,20] \
 switchport trunk encapsulation dot1q            set interfaces ge-0/0/1 unit 0 family ethernet-switching vlan members [v10 v20]                       -- set Port patch-lab2-to-lab vlan_mode=native-untagged tag=20 trunks=[10,20]
 switchport trunk native vlan 20                 set interfaces ge-0/0/1 unit 0 family ethernet-switching native-vlan-id 20
 switchport trunk allowed vlan 10,20
 switchport mode trunk
```

The Cisco column is five lines because Cisco IOS folds encapsulation, native-VLAN selection, the allowed-VLAN list, and the mode declaration into the same `interface` block. The Juniper column is three `set` statements because Junos separates each property into its own configuration leaf. The OVS column is one long `--`-chained `ovs-vsctl` transaction that sets the three columns symmetrically on both patch ends in a single OVSDB transaction. The split is real: OVS attaches all three columns (`vlan_mode`, `tag`, `trunks`) to the Port row, and the atomic chained form ensures both patch ends transition together with no transient half-configured state.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

The schema documentation for the two native modes lives in the `<dt>native-tagged</dt>` and `<dt>native-untagged</dt>` entries of the `vlan_mode` column in `vswitchd/vswitch.xml`, which describes a native-tagged port as resembling "a trunk port, with the exception that a packet without an 802.1Q header that ingresses on a native-tagged port is in the native VLAN," and a native-untagged port as resembling a native-tagged port "with the exception that a packet that egresses on a native-untagged port in the native VLAN will not have an 802.1Q header." The full source-citation tour lands in section 12.

The rarer Cisco command `vlan dot1q tag native` is the global toggle that flips a Cisco trunk to tag its native VLAN on egress. The OVS analogue is `vlan_mode=native-tagged` (with the same `tag=N` and `trunks=[...]` columns kept symmetric on both ends). Phase 6's `lab.sh switch-mode native-tagged` subcommand performs this flip atomically on both patch ports in a single `ovs-vsctl` transaction.

### Mental-model bridge

| OVS construct | Cisco IOS analogue | Juniper Junos analogue | What it represents |
|---|---|---|---|
| `Port patch-lab-to-lab2 vlan_mode=native-untagged tag=20` | `switchport trunk native vlan 20` | `set ... native-vlan-id 20` | a trunk port whose native VLAN is 20; untagged frames ingressing are classified into VLAN 20; egressing VLAN 20 frames leave untagged |
| `Port patch-lab-to-lab2 vlan_mode=native-tagged tag=20` | `vlan dot1q tag native` plus `switchport trunk native vlan 20` | (no equivalent in Junos default form; `dot1q-tunneling` is a different feature) | a trunk port whose native VLAN is 20; untagged frames ingressing are classified into VLAN 20; egressing VLAN 20 frames keep their 802.1Q header |
| `Port patch-lab-to-lab2 trunks=[10,20]` | `switchport trunk allowed vlan 10,20` | `set ... vlan members [v10 v20]` | the explicit list of VLANs the trunk admits and forwards |
| atomic `--`-chained `ovs-vsctl` transaction across both patch ends | one `interface` block applied as a unit | one commit applied at commit time | both patch ends transition together; never half-configured |

### What does NOT map

Two caveats are worth naming up front. First, the `trunks=[]` empty list is NOT the OVS equivalent of Cisco's `switchport trunk allowed vlan none`. The `trunks` column documentation in `vswitchd/vswitch.xml` reads: "if it is empty, then the port trunks all VLANs." An empty `trunks` is implicit allow-all, not implicit allow-none. Phase 3 already taught this trap for plain trunk ports; here it reappears in native-VLAN context. Section 6 walks through the symptom and the diagnostic surface. Second, OVS does not auto-detect the peer's native VLAN. Cisco's CDP and LLDP would surface a native-VLAN mismatch as a warning to the operator on a real trunk. OVS gives the engineer no automated check. Native-VLAN modes are a trust contract between the two patch ends; the engineer is responsible for symmetry on both ends.

The two-bridge fabric you built in Phase 4 and the same-bridge SVI you added in Phase 5 carry forward unchanged. h1 plus h3 are still on `br-lab`; h2 plus h4 are still on `br-lab2`; the patch pair `patch-lab-to-lab2` and `patch-lab2-to-lab` still joins them with peer cross-references through `options:peer=`; `svi-lab-v10` still sits on `br-lab` at 10.0.10.254/24 in the root namespace. Phase 6 reconfigures one thing: the patch ports' VLAN configuration. The patch pair gains three Port columns (`vlan_mode=native-untagged`, `tag=20`, `trunks=[10,20]`) on each end, set symmetrically in a single atomic `ovs-vsctl` transaction during `up()`. Nothing else changes.

---

```topology
                Phase 6 fabric: Phase 5 topology with native-VLAN columns added to the patch pair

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
  Phase 6 reconfigures the patch ports with vlan_mode=native-untagged tag=20 trunks=[10,20] symmetrically
  on both ends; the asymmetric configuration IS misconfig 3 (break 3); the switch-mode native-tagged
  subcommand flips both ends to vlan_mode=native-tagged without teardown.
```

### How a frame travels: V10 across the patch (mode-independent)

An ICMP echo request leaves h1's veth `h1-eth0` carrying its source MAC and the destination's MAC. The bridge-side end of that veth is OVS port `h1` on `br-lab`, configured with `vlan_mode=access tag=10`. The bridge admits the frame into VLAN 10 and looks up the destination MAC. h2's MAC is learned on `patch-lab-to-lab2` (the cross-bridge resolution from a prior ARP exchange), so the frame is forwarded there. The patch egress invokes the function `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c`. V10 is the trunk's tagged passenger (V10 is in `trunks=[10,20]` but V10 is not the native VLAN; the native VLAN is 20). Both `case PORT_VLAN_NATIVE_TAGGED` and `case PORT_VLAN_NATIVE_UNTAGGED` call `xvlan_copy(out_xvlan, xvlan)` first; the native-untagged branch then conditionally calls `xvlan_pop(out_xvlan)` only when the egress VID matches the port's native VLAN. V10 does not match the port's native VLAN of 20, so the conditional pop does not fire, and the frame stays tagged on the patch wire under both modes. The `br-lab2` patch ingress invokes the function `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c` with `vid=10`; V10 is in `trunks=[10,20]` so the function returns true and the frame ingresses successfully as V10. `br-lab2` looks up h2's MAC, finds it on port `h2` (a V10 access port), and access-mode egress strips the V10 tag. The frame arrives at h2 untagged on `h2-eth0`. The reverse path is symmetric. The on-trunk-wire view of this frame would show the 802.1Q vlan 10 header, but on this kernel-datapath sandbox the patch wire is invisible to `ovs-tcpdump`, so the on-wire claim is grounded in the `case PORT_VLAN_TRUNK` and `case PORT_VLAN_NATIVE_TAGGED` branch of `xvlan_output_translate()` (the shared `xvlan_copy()` call that both cases fall through to) rather than in a pcap.

### How a frame travels: V20 across the patch under native-untagged

An ICMP echo request leaves h3's veth `h3-eth0` on `br-lab`'s V20 access port. `br-lab` admits the frame into VLAN 20, learned-MAC unicasts to `patch-lab-to-lab2`. The patch egress invokes `xvlan_output_translate()`. V20 IS the native VLAN on `patch-lab-to-lab2` (`tag=20`), so under native-untagged the case branch is `PORT_VLAN_NATIVE_UNTAGGED`, which calls `xvlan_copy(out_xvlan, xvlan)` followed by `xvlan_pop(out_xvlan)` because the egress VID matches the port's native VLAN (the `if (xvlan->v[0].vid == out_xbundle->vlan)` conditional inside that case fires). The frame is untagged on the patch wire. The `br-lab2` patch ingress invokes `input_vid_is_valid()` with `vid=0`; under `PORT_VLAN_NATIVE_UNTAGGED` the shared native-VLAN case returns true (`/* Port must always carry its native VLAN. */`), and the frame is classified into V20. `br-lab2` looks up h4's MAC, finds it on port `h4` (a V20 access port), and access-mode egress is a no-op for the tag (the tag is already absent). The frame arrives at h4 untagged on `h4-eth0`. The reverse path is symmetric.

### How a frame travels: V20 across the patch under native-tagged

Under native-tagged the only thing that changes is the egress branch in `xvlan_output_translate()`. The case is now `PORT_VLAN_NATIVE_TAGGED`, which shares its branch with `PORT_VLAN_TRUNK` and calls `xvlan_copy(out_xvlan, xvlan)` without the pop. There is no conditional. The frame stays tagged on the patch wire (vlan 20). The `br-lab2` patch ingress invokes `input_vid_is_valid()` with `vid=20`; the frame is in `trunks=[10,20]` so it ingresses as V20. The rest of the path is identical to the native-untagged traversal above. The on-wire difference between native-untagged and native-tagged is invisible at the kernel-datapath patch wire on this sandbox; the `ofproto/trace` `Datapath actions` line is the substitute evidence: `Datapath actions: 6` under native-untagged (no push, no pop; the pop was applied during patch egress and the access strip is a no-op) versus `Datapath actions: push_vlan(vid=20,pcp=0),1,pop_vlan,6` under native-tagged (the kernel datapath pushes V20 onto the wire for the bridge handoff, then pops it on the access port for delivery to h4). Section 4 walks through this evidence pair in detail.

---

## Act 1, Build

Follow sections 1 through 4 to build the Phase 5 fabric reconfigured for native-VLAN trunking, prove the seven reachability checks (five from Phase 5 plus two new on-trunk-wire pcaps), examine the default-up native-untagged column truth and the access-wire view, and walk through the `switch-mode native-tagged` flip with the cross-mode `Datapath actions` evidence.

---

### 1. Set up the lab

Run `./lab.sh up` from the `labs/06-native-vlan-trunk-modes/` directory. The script calls `down` first (idempotent), then builds `br-lab` plus `br-lab2`, the patch pair as a single atomic six-clause `ovs-vsctl` transaction (the new shape; Phase 5 used four clauses), four netns hosts split 2+2 across the bridges, per-port VLAN config, the cross-VLAN static route on h1 (Phase 2 carry-forward), and finally the carry-forward `svi-lab-v10` SVI as a second atomic transaction followed by `ip link set svi-lab-v10 up` and `ip addr add 10.0.10.254/24 dev svi-lab-v10`.

```
$ sudo ./lab.sh up
Setup complete: br-lab + br-lab2 + patch pair + 4 hosts (h1..h4) + svi-lab-v10 (10.0.10.254/24) + patch native-untagged tag=20 trunks=[10,20]. Run './lab.sh verify' to confirm the seven reachability checks.
```

The Phase 5 four-clause patch transaction (`add-port br-lab patch-lab-to-lab2 -- set Interface patch-lab-to-lab2 type=patch options:peer=patch-lab2-to-lab -- add-port br-lab2 patch-lab2-to-lab -- set Interface patch-lab2-to-lab type=patch options:peer=patch-lab-to-lab2`) gains two new clauses in Phase 6 to set the native-VLAN columns on both Port rows symmetrically:

```
ovs-vsctl add-port br-lab patch-lab-to-lab2 \
    -- set Interface patch-lab-to-lab2 type=patch options:peer=patch-lab2-to-lab \
    -- add-port br-lab2 patch-lab2-to-lab \
    -- set Interface patch-lab2-to-lab type=patch options:peer=patch-lab-to-lab2 \
    -- set Port patch-lab-to-lab2 vlan_mode=native-untagged tag=20 trunks=[10,20] \
    -- set Port patch-lab2-to-lab vlan_mode=native-untagged tag=20 trunks=[10,20]
```

Six clauses, one OVSDB transaction. The two new `set Port` clauses attach the native-VLAN configuration in the same transaction that creates the patch interfaces; there is no observable transient where the patch exists with an empty `vlan_mode` or with mismatched `tag` columns between the two ends. The atomic chained form is the configuration discipline established in Phases 4 and 5 and extended here for the native-VLAN columns. Now show the resulting topology:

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

Two `Bridge` blocks, the same shape Phase 5 produced. The new visible content is on the patch port rows: `tag: 20` and `trunks: [10, 20]` now appear under each `Port patch-lab-to-lab2` and `Port patch-lab2-to-lab` block, in addition to the carry-forward `Interface ... type: patch options: {peer=...}` lines. The `vlan_mode` column does not appear in `ovs-vsctl show` output (this command renders only a subset of columns in tree form); the column reading uses `ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port`:

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port patch-lab-to-lab2 patch-lab2-to-lab
name                : patch-lab-to-lab2
vlan_mode           : native-untagged
tag                 : 20
trunks              : [10, 20]

name                : patch-lab2-to-lab
vlan_mode           : native-untagged
tag                 : 20
trunks              : [10, 20]
```

Both Port rows carry the same three values: `vlan_mode : native-untagged`, `tag : 20`, `trunks : [10, 20]`. The symmetric application is the configuration discipline enforced by the atomic six-clause transaction in `up()`. Section 3 walks back to this column reading after the verify pass; section 7's break 3 mutates only one side and shows what asymmetric application looks like.

---

### 2. Verify the seven reachability checks under default-up native-untagged

Seven sub-checks, narrated in two groups. Checks 1 through 5 carry forward verbatim from Phase 5 (within-V10 across the patch, within-V20 across the patch, cross-VLAN within `br-lab` block, h1 to svi-lab-v10 same-bridge, h2 to svi-lab-v10 cross-fabric). Checks 6 and 7 are new in Phase 6 and capture the patch wire itself with `ovs-tcpdump -i patch-lab-to-lab2 -e -nn -c 4` during the V10 and V20 ping windows. The full `lab.sh verify` output:

```
$ sudo ./lab.sh verify
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.020 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.102 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.045 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2038ms
rtt min/avg/max/mdev = 0.020/0.055/0.102/0.034 ms
tcpdump: listening on h1-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.021 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.068 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.049 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2044ms
rtt min/avg/max/mdev = 0.021/0.046/0.068/0.019 ms
tcpdump: listening on h3-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PING 10.0.20.1 (10.0.20.1) 56(84) bytes of data.
From 10.0.10.1 icmp_seq=1 Destination Host Unreachable
From 10.0.10.1 icmp_seq=2 Destination Host Unreachable
From 10.0.10.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.1 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2042ms
pipe 3
PING 10.0.10.254 (10.0.10.254) 56(84) bytes of data.
64 bytes from 10.0.10.254: icmp_seq=1 ttl=64 time=0.014 ms
64 bytes from 10.0.10.254: icmp_seq=2 ttl=64 time=0.043 ms
64 bytes from 10.0.10.254: icmp_seq=3 ttl=64 time=0.065 ms

--- 10.0.10.254 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2050ms
rtt min/avg/max/mdev = 0.014/0.040/0.065/0.020 ms
tcpdump: listening on svi-lab-v10, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
PING 10.0.10.254 (10.0.10.254) 56(84) bytes of data.
64 bytes from 10.0.10.254: icmp_seq=1 ttl=64 time=0.012 ms
64 bytes from 10.0.10.254: icmp_seq=2 ttl=64 time=0.049 ms
64 bytes from 10.0.10.254: icmp_seq=3 ttl=64 time=0.034 ms

--- 10.0.10.254 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2039ms
rtt min/avg/max/mdev = 0.012/0.031/0.049/0.015 ms
tcpdump: listening on h2-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
4 packets captured
4 packets received by filter
0 packets dropped by kernel
verify check 6: on-trunk-wire V10 capture wrote pcap (zero frames expected per kernel-datapath collapse)
verify check 7: on-trunk-wire V20 capture wrote pcap (zero frames expected per kernel-datapath collapse)
```

Five connectivity blocks plus two trailing one-line summaries. The first three blocks are Phase 4 carry-forwards: h1 to h2 across the patch within VLAN 10 (0% loss), h3 to h4 across the patch within VLAN 20 (0% loss), h1 to h3 cross-VLAN within `br-lab` (100% loss; the cross-VLAN block fires from the access-port allowlist). The native-VLAN configuration has not disturbed these proofs; the patch carries V10 traffic as a tagged passenger and V20 traffic as the native, and both VLANs are in `trunks=[10,20]` so both pass. The fourth block is the Phase 5 same-bridge SVI ping (h1 to 10.0.10.254 with 0% loss); the fifth block is the Phase 5 cross-fabric SVI ping (h2 to 10.0.10.254 through the patch with 0% loss). Both SVI proofs survive the patch reconfiguration unchanged because V10 is in the trunk's allowed list.

The two new checks live at the bottom as `verify check 6` and `verify check 7` summary lines. The on-trunk-wire pcap content itself is captured separately in two files; the V10 capture under native-untagged reads:

```
$ sudo timeout 6 ovs-tcpdump -i patch-lab-to-lab2 -e -nn -c 4
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on ovsmi841228, link-type EN10MB (Ethernet), snapshot length 262144 bytes
0 packets captured
0 packets received by filter
0 packets dropped by kernel
```

And the V20 capture under native-untagged reads:

```
$ sudo timeout 6 ovs-tcpdump -i patch-lab-to-lab2 -e -nn -c 4
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on ovsmi370456, link-type EN10MB (Ethernet), snapshot length 262144 bytes
0 packets captured
0 packets received by filter
0 packets dropped by kernel
```

Both captures show `0 packets captured`. This is correct, not a bug. The kernel datapath collapses the patch port at the megaflow level: a frame ingressing one patch end and egressing the other is realized as an internal datapath transition, NOT as bytes hitting the patch interface's transmit or receive queues. The `ovs-tcpdump` shadow-netdev mechanism mirrors what the queue sees, so it sees nothing. The `listening on ovsmiNNNNNN` line shows the auto-named shadow netdev that `ovs-tcpdump` instantiated; the `c 4` flag asked for four packets but the shadow received zero. Section 11 returns to this finding as a teaching moment; for now, accept the empty captures as the structural truth this single-host kernel-datapath sandbox produces. The on-wire evidence for the native-VLAN modes lives in section 4 as the cross-mode `Datapath actions` lines from `ofproto/trace`, which are visible at the kernel-datapath layer where `ovs-tcpdump` is not.

All seven checks pass on a fresh `up`, with the right answers for both connectivity (five times) and on-trunk-wire visibility (two zero-packet captures).

---

### 3. Default-up native-untagged: the column truth and the access-wire view

The configuration that ships with `lab.sh up` is `vlan_mode=native-untagged tag=20 trunks=[10,20]` symmetrically on both patch ends. The column reading on a fresh `up` is the centerpiece evidence:

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port patch-lab-to-lab2 patch-lab2-to-lab
name                : patch-lab-to-lab2
vlan_mode           : native-untagged
tag                 : 20
trunks              : [10, 20]

name                : patch-lab2-to-lab
vlan_mode           : native-untagged
tag                 : 20
trunks              : [10, 20]
```

Both rows show the same three values. `vlan_mode : native-untagged` declares the trunk mode. `tag : 20` declares VLAN 20 is the native (the one that crosses untagged on egress and is implicitly classified into V20 on ingress when no 802.1Q header is present). `trunks : [10, 20]` declares the explicit list of allowed VLANs on the trunk; the native VLAN is implicitly always allowed regardless of whether `trunks` lists it (per the `trunks` column documentation in `vswitchd/vswitch.xml`), but listing the native VLAN in `trunks` is a clarity discipline that costs nothing.

The access-wire view, captured on h4-eth0 during the h3-h4 V20 ping under native-untagged:

```
$ sudo ip netns exec h4 tcpdump -i h4-eth0 -e -nn -c 4
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on h4-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
20:14:59.293419 06:77:02:76:f8:25 > 0e:4e:9d:9f:5d:fe, ethertype IPv4 (0x0800), length 98: 10.0.20.1 > 10.0.20.2: ICMP echo request, id 5768, seq 1, length 64
20:14:59.293437 0e:4e:9d:9f:5d:fe > 06:77:02:76:f8:25, ethertype IPv4 (0x0800), length 98: 10.0.20.2 > 10.0.20.1: ICMP echo reply, id 5768, seq 1, length 64
20:15:00.328275 06:77:02:76:f8:25 > 0e:4e:9d:9f:5d:fe, ethertype IPv4 (0x0800), length 98: 10.0.20.1 > 10.0.20.2: ICMP echo request, id 5768, seq 2, length 64
20:15:00.328293 0e:4e:9d:9f:5d:fe > 06:77:02:76:f8:25, ethertype IPv4 (0x0800), length 98: 10.0.20.2 > 10.0.20.1: ICMP echo reply, id 5768, seq 2, length 64
4 packets captured
4 packets received by filter
0 packets dropped by kernel
```

Four lines of frames. Every line carries `ethertype IPv4 (0x0800)`. No line contains the substring `0x8100` (the 802.1Q VLAN ethertype) or `vlan 20,` (the tcpdump rendering of an 802.1Q-tagged frame). The wire on `h4-eth0` shows untagged V20 frames in both directions. The access-mode egress strip removes any 802.1Q header before the frame reaches the host's veth; this is the same Phase 1/2/3 access-port behavior, unchanged here.

Read this access-wire view carefully: the access-mode strip is mode-INDEPENDENT. The patch's `vlan_mode` column does not affect what the access port at the destination egresses. h4 is a `vlan_mode=access tag=20` port, so any frame egressing on h4 has its tag stripped, regardless of whether the patch upstream was native-untagged or native-tagged. The access-wire view does NOT prove the native-untagged-vs-native-tagged asymmetry. Section 4's `switch-mode` flip and the cross-mode `Datapath actions` comparison provide that proof at a different evidence surface.

---

### 4. The switch-mode native-tagged flip and the cross-mode Datapath actions evidence

The Phase 6 lab adds one new subcommand: `switch-mode <native-untagged|native-tagged>`. The subcommand flips `vlan_mode` symmetrically on both patch ends in a single atomic `ovs-vsctl` transaction without teardown, IP reassignment, or FDB flush. Idempotent on identical input; rejects any other argument with a usage line on stderr and exit code 2.

```
$ sudo ./lab.sh switch-mode native-tagged
Switched native-VLAN mode: native-tagged
name                : patch-lab-to-lab2
vlan_mode           : native-tagged
tag                 : 20
trunks              : [10, 20]

name                : patch-lab2-to-lab
vlan_mode           : native-tagged
tag                 : 20
trunks              : [10, 20]
```

The first line is the subcommand's confirmation message. The five-line column reading underneath confirms both Port rows transitioned to `vlan_mode : native-tagged`. The `tag` and `trunks` columns are unchanged (the subcommand only mutates `vlan_mode`). The flip is symmetric and atomic; no transient half-flipped state was observable.

Now re-run the on-trunk-wire `ovs-tcpdump` under native-tagged. The capture during the V20 ping reads:

```
$ sudo timeout 6 ovs-tcpdump -i patch-lab-to-lab2 -e -nn -c 4
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on ovsmi441250, link-type EN10MB (Ethernet), snapshot length 262144 bytes
0 packets captured
0 packets received by filter
0 packets dropped by kernel
```

Still zero packets. The mode flip is invisible at the patch wire on this sandbox. The kernel-datapath collapse is structural, not mode-specific; it does not change between native-untagged and native-tagged. To prove the mode actually flipped the on-wire behavior, we have to look at the kernel-datapath layer where the xlate decisions are visible, which is the `Datapath actions:` line on `ofproto/trace`.

Run probe (h) of `lab.sh trace` under native-untagged first (re-flip back if you have already flipped to native-tagged). The trace input is a V20-classified frame from h3 destined for h4, with the FDB primed so the flooding path collapses to a unicast:

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=2,vlan_tci=0,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,dl_type=0x0800
Flow: ip,in_port=2,vlan_tci=0x0000,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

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
Megaflow: recirc_id=0,eth,ip,in_port=2,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,nw_frag=no
Datapath actions: 6
```

Two `bridge()` blocks (the patch handoff between `bridge("br-lab")` and `bridge("br-lab2")`), both `NORMAL`, both forwarding to the learned port. The trace ends with `Datapath actions: 6`. The `dpctl/show` capture in section 10 confirms that datapath port `6` is `h4`. There is no `push_vlan` and no `pop_vlan` on the action list. The kernel datapath delivers directly from h3's ingress to h4's egress without any explicit VLAN header manipulation; the patch crossing was entirely internal to the bridge xlate engine.

Now flip to native-tagged with `lab.sh switch-mode native-tagged`, run a single warm-up V20 ping from h3 to h4 to re-prime the FDB under the new mode (the `switch-mode` subcommand does not flush the FDB, but the megaflow does need to recompile under the new mode for the cross-mode difference to surface), then re-run the same probe (h):

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=2,vlan_tci=0,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,dl_type=0x0800
Flow: ip,in_port=2,vlan_tci=0x0000,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=2,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,nw_frag=no
Datapath actions: push_vlan(vid=20,pcp=0),1,pop_vlan,6
```

Same trace shape (two `bridge()` blocks, both `NORMAL`), but the `Datapath actions:` line is now `push_vlan(vid=20,pcp=0),1,pop_vlan,6`. The kernel datapath now performs an explicit `push_vlan(vid=20,pcp=0)`, then crosses the patch to datapath port 1 (the `br-lab2` implicit local datapath port), then performs an explicit `pop_vlan` on egress, then delivers to datapath port 6 (h4). The two-step push-then-pop is the visible kernel-datapath signature of native-tagged mode: the egress on `patch-lab-to-lab2` calls `xvlan_copy()` without the conditional pop, so the V20 header is preserved into the kernel datapath; the kernel datapath has to render that header on the wire, then pop it before delivery to the V20 access port h4. Under native-untagged the same egress called `xvlan_pop()` first, so the kernel datapath sees a frame already without a VLAN header and there is nothing to push or pop.

The cross-mode `Datapath actions` comparison is the direct evidence of the egress asymmetry. Under native-untagged, the patch egress invokes `xvlan_pop` (because V20 is the native and the `if (xvlan->v[0].vid == out_xbundle->vlan)` conditional inside `case PORT_VLAN_NATIVE_UNTAGGED` fires); the kernel datapath then delivers untagged to h4's port and the access strip is a no-op; the final `Datapath actions: 6` records the deliver-to-h4 step only. Under native-tagged, the patch egress invokes `xvlan_copy` without the pop (the shared `case PORT_VLAN_TRUNK` and `case PORT_VLAN_NATIVE_TAGGED` branch omits the conditional); the kernel datapath then has to push V20 onto the wire for the inter-bridge handoff and pop it on the access port; the final `Datapath actions: push_vlan(vid=20,pcp=0),1,pop_vlan,6` records the push, the bridge handoff via datapath port 1, the pop, and the deliver-to-h4 step. The two action lists are the on-wire-asymmetry proof at the kernel-datapath layer where `ovs-tcpdump` cannot bind. The full source-citation tour for this evidence lands in section 12 with the entry for the function `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c`.

The mode flip back to native-untagged is the inverse subcommand:

```
$ sudo ./lab.sh switch-mode native-untagged
Switched native-VLAN mode: native-untagged
```

(Plus the same five-line post-switch column reading; omitted here for brevity since the values match section 1's baseline.)

The subcommand also rejects any argument that is not in the two-literal allowlist:

```
$ sudo ./lab.sh switch-mode bogus
Usage: ./lab.sh switch-mode <native-untagged|native-tagged>
$ echo $?
2
```

The exit code is `2`, the conventional shell exit for malformed argument; this is distinct from `1`, which the script would use for runtime errors. The two-literal allowlist is enforced at the dispatcher level inside the subcommand's case statement.

---

## Act 2, Break and Fix

Follow sections 5 through 7 to break the native-VLAN trunk in three canonical ways and recover from each. Section 5 is the tag-not-set misconfig, where the schema documents the column as required but OVS 2.17.9 does not enforce it as a runtime drop; the diagnostic motion is column-dump-first, not ping-fails-first. Section 6 is the empty-trunks-trap, where setting `trunks=[]` restricts nothing because the schema treats an empty list as allow-all; this is the same trap Phase 3 first taught for plain trunk ports, reappearing here in native-VLAN context. Section 7 is the native-mismatch climax, where the engineer applies different `tag` values on the two patch ends and learns the hard way that native-VLAN modes are a trust contract OVS does not validate.

---

### 5. Break 1, tag-not-set: the column-dump-first diagnostic

The most natural assumption when configuring a native-VLAN trunk for the first time is that all three columns (`vlan_mode`, `tag`, `trunks`) are equally required at runtime. The `tag` column documentation in `vswitchd/vswitch.xml` reads: "For an access port, the port's implicitly tagged VLAN. For a native-tagged or native-untagged port, the port's native VLAN. Must be empty if this is a trunk port." Reading this paragraph, the engineer expects a missing `tag` on a `vlan_mode=native-untagged` Port row to break connectivity. The first break injects that missing-tag misconfig and surfaces what actually happens.

Inject the misconfig:

```
$ sudo ovs-vsctl set Port patch-lab-to-lab2 tag=[] -- set Port patch-lab2-to-lab tag=[]
```

The wrapper runs `ovs-vsctl set Port patch-lab-to-lab2 tag=[] -- set Port patch-lab2-to-lab tag=[]` to clear the column symmetrically. Now read the columns:

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port patch-lab-to-lab2 patch-lab2-to-lab
name                : patch-lab-to-lab2
vlan_mode           : native-untagged
tag                 : []
trunks              : [10, 20]

name                : patch-lab2-to-lab
vlan_mode           : native-untagged
tag                 : []
trunks              : [10, 20]
```

Both rows show `tag : []` symmetrically. The bracket-pair `[]` is the OVSDB rendering of an empty optional column. The engineer who reads this row expects pings to start failing; the schema says a native-VLAN port "must" have a `tag`, and the column is empty. Run the V20 ping:

```
$ sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.379 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.052 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.099 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2055ms
rtt min/avg/max/mdev = 0.052/0.176/0.379/0.144 ms
```

The pings still pass. Three packets sent, three received, 0% packet loss. Now run the V10 ping for comparison:

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.282 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.046 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.070 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2054ms
rtt min/avg/max/mdev = 0.046/0.132/0.282/0.106 ms
```

V10 also still passes. Both connectivity surfaces report 0% loss even though the schema-required column is empty. This is the critical observation: the `tag` column documentation in `vswitchd/vswitch.xml` is the contract OVS asks the operator to honor, but OVS 2.17.9 does not enforce that contract as a runtime drop. The misconfig is a configuration-incompleteness issue at the column level, not a connectivity issue at the dataplane level. V10 traffic continues to flow because V10 is in `trunks=[10,20]` so the trunk admits it via the trunk-VLAN allowlist branch; V20 traffic also resolves through the trunk because the receive-side classification with `tag=[]` falls back to behavior that happens to forward correctly on this lab's two-VLAN topology. The engineer never hits a code path where the missing `tag` matters for the pings the lab runs.

Confirm with a synthesized untagged-ingress trace:

```
$ sudo ovs-appctl ofproto/trace br-lab2 in_port=3,vlan_tci=0x0000,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,dl_type=0x0800
Flow: ip,in_port=3,vlan_tci=0x0000,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=3,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_frag=no
Datapath actions: 2
```

The trace runs cleanly: a `bridge("br-lab2")` block, NORMAL, flooding because the destination MAC is not learned, ending in `Datapath actions: 2`. The `dpctl/show` capture in section 10 confirms that datapath port 2 is the `br-lab2` implicit local. The trace also does not surface the misconfig; the trace surface, like the ping surface, is silent. The diagnostic motion is column-dump-first, not ping-fails-first. The engineer learns to detect this misconfig by reading the Port row, not by running pings.

The pedagogy here is general: schema rules and runtime behavior are not the same surface. OVS 2.17.9 documents `tag` as required on a native-VLAN port but does not enforce the requirement at runtime, so the misconfig is silent on the connectivity surface and visible only on the column surface. The engineer who internalizes "column dump first" catches this misconfig the moment they look at the Port row; the engineer who relies on ping-fails-first to surface misconfigs misses it entirely. Future OVS releases may tighten this enforcement; the curriculum's source-of-truth is whatever the running daemon does, and the running daemon is 2.17.9.

The fix:

```
$ sudo ovs-vsctl set Port patch-lab-to-lab2 tag=20 -- set Port patch-lab2-to-lab tag=20
```

The wrapper runs `ovs-vsctl set Port patch-lab-to-lab2 tag=20 -- set Port patch-lab2-to-lab tag=20` to restore the symmetric `tag : 20` state. The post-fix column dump returns to baseline:

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port patch-lab-to-lab2 patch-lab2-to-lab
name                : patch-lab-to-lab2
vlan_mode           : native-untagged
tag                 : 20
trunks              : [10, 20]

name                : patch-lab2-to-lab
vlan_mode           : native-untagged
tag                 : 20
trunks              : [10, 20]
```

Re-run `./lab.sh verify` to confirm all seven checks return to their baseline expected results.

---

### 6. Break 2, the empty-trunks-trap: a Phase 3 schema-echo

The second native-VLAN misconfig is a schema-echo from Phase 3. The intuition that trips the engineer is: "the `trunks` column lists the allowed VLANs; what happens if I set `trunks=[]`? Restrict everything?" That is the natural reading. The OVS schema reads the empty list the other way: an empty `trunks` is implicit allow-all. Phase 3 first taught this for plain trunk ports; here it reappears in native-VLAN context, with the additional twist that the receiver-side allow-all also lets unintended VLANs cross the patch.

Inject the misconfig:

```
$ sudo ovs-vsctl set Port patch-lab-to-lab2 trunks=[] -- set Port patch-lab2-to-lab trunks=[]
```

The wrapper runs `ovs-vsctl set Port patch-lab-to-lab2 trunks=[] -- set Port patch-lab2-to-lab trunks=[]`. Now read the columns:

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port patch-lab-to-lab2 patch-lab2-to-lab
name                : patch-lab-to-lab2
vlan_mode           : native-untagged
tag                 : 20
trunks              : []

name                : patch-lab2-to-lab
vlan_mode           : native-untagged
tag                 : 20
trunks              : []
```

Both rows show `trunks : []`. Run the V10 and V20 pings:

```
$ sudo ip netns exec h1 ping -c 3 -W 2 10.0.10.2
PING 10.0.10.2 (10.0.10.2) 56(84) bytes of data.
64 bytes from 10.0.10.2: icmp_seq=1 ttl=64 time=0.250 ms
64 bytes from 10.0.10.2: icmp_seq=2 ttl=64 time=0.050 ms
64 bytes from 10.0.10.2: icmp_seq=3 ttl=64 time=0.041 ms

--- 10.0.10.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2042ms
rtt min/avg/max/mdev = 0.041/0.113/0.250/0.096 ms
$ sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
64 bytes from 10.0.20.2: icmp_seq=1 ttl=64 time=0.285 ms
64 bytes from 10.0.20.2: icmp_seq=2 ttl=64 time=0.129 ms
64 bytes from 10.0.20.2: icmp_seq=3 ttl=64 time=0.070 ms

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2039ms
rtt min/avg/max/mdev = 0.070/0.161/0.285/0.090 ms
```

Both pings pass. The `trunks` column documentation in `vswitchd/vswitch.xml` reads: "For a trunk, native-tagged, or native-untagged port, the 802.1Q VLAN or VLANs that this port trunks; if it is empty, then the port trunks all VLANs." The empty-list-as-allow-all is the schema rule. The misconfig is a security failure (allow-all when the engineer intended allow-restricted), not a connectivity failure. The pings continue to work; the engineer who only checks ping symptoms catches nothing.

The diagnostic surface is a synthesized probe with an unintended VLAN. We use `vlan_tci=0x101e` on the receiving patch end to ask whether VLAN 30 traffic would cross the patch despite never being in any explicit `trunks=` list. The encoding `0x101e` reads as the 16-bit `vlan_tci` field with the CFI bit (bit 12, value `0x1000`) set to mark the field as present, OR'ed with the 12-bit VID `0x1e = 30`. The construction is `0x1000 | 30 = 0x101e`. Probe:

```
$ sudo ovs-appctl ofproto/trace br-lab2 in_port=3,vlan_tci=0x101e,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,dl_type=0x0800
Flow: ip,in_port=3,dl_vlan=30,dl_vlan_pcp=0,vlan_tci1=0x0000,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=3,dl_vlan=30,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_frag=no
Datapath actions: 2
```

The trace shows `Datapath actions: 2`, meaning the V30 frame is forwarded across the patch into `br-lab2`'s implicit local datapath port and on to the V30 flood path (which on this two-VLAN lab is empty, but the trace already proves the misconfig: V30 should never have crossed the trunk in the first place because V30 is not in any explicit `trunks=` list). This is the allow-all behavior in action: the trunk trunked V30 because `trunks=[]` is implicit allow-all.

Now restore `trunks=[10,20]` on `br-lab2` only (leaving `br-lab`'s patch end at `trunks=[]` for one moment to bring the contrast into sharp relief). Re-run the same probe:

```
$ sudo ovs-appctl ofproto/trace br-lab2 in_port=3,vlan_tci=0x101e,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,dl_type=0x0800
Flow: ip,in_port=3,dl_vlan=30,dl_vlan_pcp=0,vlan_tci1=0x0000,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     >>>> dropping VLAN 30 packet received on port patch-lab2-to-lab not configured for trunking VLAN 30 <<<<
     >> disallowed VLAN VID for this input port, dropping

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=3,dl_vlan=30,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_frag=no
Datapath actions: drop
```

Two new lines appear in the trace under the `NORMAL` action. The first line, set off with `>>>>` and `<<<<` as the literal markers `xlate_report_error()` emits, reads `dropping VLAN 30 packet received on port patch-lab2-to-lab not configured for trunking VLAN 30`. The second line, set off with the lower-precedence `>>` marker, summarizes the rejection reason as `disallowed VLAN VID for this input port, dropping`. The trailing line is `Datapath actions: drop`. The verbatim drop literal originates in the `xlate_report_error(ctx, "dropping VLAN %"PRIu16" packet ...")` call inside the function `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c`, reached when the ingress VID is not in the trunks list.

The two probes are the diagnostic contrast: under `trunks=[]` the V30 frame forwards (allow-all behavior); under `trunks=[10,20]` the V30 frame drops with the verbatim error and `Datapath actions: drop` (explicit allowlist behavior). The pedagogy is direct: `trunks=[]` is not "no VLANs allowed", it is "all VLANs allowed"; the engineer must list the allowed VLANs explicitly. The schema rule is the contract; the runtime check at `input_vid_is_valid()` is the enforcement.

This is the same trap Phase 3 taught for plain trunk ports. The engineer has met this misconfig before; here it is again, in a new mode. Schema patterns repeat across the curriculum; the `trunks` column behaves the same way regardless of `vlan_mode`. Recognizing the schema-echo on first encounter is the goal.

The fix:

```
$ sudo ovs-vsctl set Port patch-lab-to-lab2 trunks=[10,20] -- set Port patch-lab2-to-lab trunks=[10,20]
```

The wrapper runs `ovs-vsctl set Port patch-lab-to-lab2 trunks=[10,20] -- set Port patch-lab2-to-lab trunks=[10,20]` to restore the symmetric `trunks : [10, 20]` state. The post-fix column dump returns to baseline. Re-run `./lab.sh verify` to confirm.

---

### 7. Break 3, native-mismatch: both directions fail and the V20-misroute smoking gun

The third native-VLAN misconfig is the climax. The natural intuition the engineer brings is: "Native-VLAN modes work because both ends of the trunk agree on the native VLAN. What happens if they disagree? I'd expect an asymmetric drop where one direction fails and the other succeeds." That intuition is partly right (the on-wire path IS asymmetric), but the connectivity symptom on this sandbox is symmetric (both directions fail). The diagnostic surfaces are three positive pillars converging on the same root cause.

Inject the misconfig:

```
$ sudo ovs-vsctl set Port patch-lab2-to-lab tag=10
```

The wrapper runs `ovs-vsctl set Port patch-lab2-to-lab tag=10`, mutating only the `br-lab2` end. The `br-lab` end keeps its `tag=20`. Now read the columns:

```
$ sudo ovs-vsctl --columns=name,vlan_mode,tag,trunks list Port patch-lab-to-lab2 patch-lab2-to-lab
name                : patch-lab-to-lab2
vlan_mode           : native-untagged
tag                 : 20
trunks              : [10, 20]

name                : patch-lab2-to-lab
vlan_mode           : native-untagged
tag                 : 10
trunks              : [10, 20]
```

The asymmetric `tag` columns: `tag : 20` on `patch-lab-to-lab2` (br-lab end), `tag : 10` on `patch-lab2-to-lab` (br-lab2 end). The two ends now disagree on the native VLAN. This is pillar 1: the column dump itself shows the misconfig.

Run the pings in both directions:

```
$ sudo ip netns exec h3 ping -c 3 -W 2 10.0.20.2
PING 10.0.20.2 (10.0.20.2) 56(84) bytes of data.
From 10.0.20.1 icmp_seq=1 Destination Host Unreachable
From 10.0.20.1 icmp_seq=2 Destination Host Unreachable
From 10.0.20.1 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.2 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2041ms
pipe 3
$ sudo ip netns exec h4 ping -c 3 -W 2 10.0.20.1
PING 10.0.20.1 (10.0.20.1) 56(84) bytes of data.
From 10.0.20.2 icmp_seq=1 Destination Host Unreachable
From 10.0.20.2 icmp_seq=2 Destination Host Unreachable
From 10.0.20.2 icmp_seq=3 Destination Host Unreachable

--- 10.0.20.1 ping statistics ---
3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 2040ms
pipe 3
```

Both directions fail. h3-to-h4 returns 100% packet loss with `Destination Host Unreachable` lines; h4-to-h3 also returns 100% packet loss with the same error shape. The connectivity symptom is symmetric. The intuition that "asymmetric configuration produces asymmetric symptom" is wrong on the connectivity surface. The on-wire path IS asymmetric, but the symptom from each host's perspective is the same: ARP never resolves, ICMP never gets through.

To see the on-wire asymmetry, capture on a host that should never have seen the V20 frames at all. Run a packet capture on h2-eth0 (a V10 host) during a fresh h3-to-h4 V20 ping attempt:

```
$ sudo ip netns exec h2 tcpdump -i h2-eth0 -e -nn -c 4
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on h2-eth0, link-type EN10MB (Ethernet), snapshot length 262144 bytes
20:13:24.638683 1a:75:ef:86:f1:1a > a6:3a:b8:84:62:3e, ethertype IPv4 (0x0800), length 98: 10.0.20.1 > 10.0.20.2: ICMP echo request, id 65378, seq 1, length 64
20:13:25.669701 1a:75:ef:86:f1:1a > a6:3a:b8:84:62:3e, ethertype IPv4 (0x0800), length 98: 10.0.20.1 > 10.0.20.2: ICMP echo request, id 65378, seq 2, length 64
20:13:26.691925 1a:75:ef:86:f1:1a > a6:3a:b8:84:62:3e, ethertype IPv4 (0x0800), length 98: 10.0.20.1 > 10.0.20.2: ICMP echo request, id 65378, seq 3, length 64
20:13:27.716961 1a:75:ef:86:f1:1a > a6:3a:b8:84:62:3e, ethertype IPv4 (0x0800), length 98: 10.0.20.1 > 10.0.20.2: ICMP echo request, id 65378, seq 4, length 64
4 packets captured
4 packets received by filter
0 packets dropped by kernel
```

Four lines, all V20 echo-requests with source IP `10.0.20.1` (h3) and destination IP `10.0.20.2` (h4), arriving on h2-eth0. h2 is a V10 host on `br-lab2`. h2 should never see V20 traffic. This is pillar 2: the smoking gun. The V20 frames from h3 are being delivered to h2's veth.

The mechanism: the `br-lab` patch egress invokes `xvlan_pop` on V20 (because V20 is the native at `tag=20` on that end), so the frame leaves `patch-lab-to-lab2` untagged. The `br-lab2` patch ingress sees an untagged frame and consults its own `tag` column, which is now `tag=10`. The shared native-VLAN case inside `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c` reads "if (!vid) return true; /* Port must always carry its native VLAN. */" and classifies the frame into V10 (the asymmetric-end's native, which is wrong). `br-lab2` then forwards the frame as a V10 frame: it has no learned MAC for the destination, so it floods to all V10 ports, which on `br-lab2` includes h2. h2's IP stack drops the V20 frame at the IP layer because `10.0.20.2` is not on h2's V10 subnet, but h2's veth captures the frame on the way in. The frame's outer destination MAC `a6:3a:b8:84:62:3e` matches h4's MAC; the frame's V20 source IP and V20 destination IP confirm the L3 contents are V20 traffic. The br-lab2 fabric has misclassified the L2 envelope as V10 and steered the frame to a V10 host.

Confirm with the receiving-side trace. We synthesize an untagged-ingress frame on the `br-lab2` patch end with h3's source MAC and h4's destination MAC:

```
$ sudo ovs-appctl ofproto/trace br-lab2 in_port=3,vlan_tci=0x0000,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,dl_type=0x0800
Flow: ip,in_port=3,vlan_tci=0x0000,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=3,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_frag=no
Datapath actions: push_vlan(vid=10,pcp=0),2,pop_vlan,4
```

This is pillar 3. The trace shows a single `bridge("br-lab2")` block, NORMAL, flooding because there is no learned MAC. The `Datapath actions:` line reads `push_vlan(vid=10,pcp=0),2,pop_vlan,4`. The push is V10 (not V20). The bridge handoff is via datapath port 2 (the `br-lab2` implicit local). The pop happens before delivery. The deliver step is to datapath port 4. The `dpctl/show` capture in section 10 confirms that datapath port 4 is `h2`. The br-lab2 xlate machinery has classified an untagged-V20-on-the-wire frame as a V10 frame because that is what its `tag=10` column says is the native VLAN, then pushed V10 onto the wire for the flood, then popped V10 on the V10 access port h2 for delivery.

The fourth surface: the FDB. Read the MAC learning table on `br-lab2` after the failed ping attempts:

```
$ sudo ovs-appctl fdb/show br-lab2
 port  VLAN  MAC                Age
    2    20  a6:3a:b8:84:62:3e   20
    3    10  1a:75:ef:86:f1:1a    2
```

Two entries. h4's MAC `a6:3a:b8:84:62:3e` is on port 2 in V20, which is correct (h4 is a V20 host learned from its own access-port traffic). h3's MAC `1a:75:ef:86:f1:1a` is on port 3 in V10, which is structurally wrong (h3 is a V20 host) but procedurally correct given the asymmetric configuration: the untagged V20 frame ingressed on a port configured with `tag=10` (native V10 by the asymmetric end's column), so it was classified as V10 and the FDB learned it as V10. The asymmetric `tag` is the root cause; the FDB pollution is the consequence.

The mental-model rule the engineer should memorize from this section:

Native-VLAN modes are a trust contract between two ports. OVS does not validate the peer's native VLAN; the engineer is responsible for symmetry on both ends. Cisco's CDP and LLDP would surface this misconfig as a warning to the operator on a real trunk. OVS gives the engineer no automated check; only the column dump and the on-wire capture and the receiving-side trace and the FDB row can reveal it. The rule for this curriculum: when configuring a native-VLAN trunk, set `vlan_mode` and `tag` and `trunks` symmetrically on both patch ends in a single atomic `ovs-vsctl` transaction; never mutate one end without the other.

The fix:

```
$ sudo ovs-vsctl set Port patch-lab2-to-lab tag=20
```

The wrapper runs `ovs-vsctl set Port patch-lab2-to-lab tag=20` to restore the symmetric `tag : 20` state. The post-fix column dump returns to baseline. Re-run `./lab.sh verify` to confirm; the FDB will re-learn h3's MAC in V20 on its next V20 frame.

---

## Act 3, See Inside

Follow sections 9 through 12 to look inside the dataplane. Section 9 runs eight `ofproto/trace` probes covering the Phase 5 carry-forward six probes plus the two new probes the native-VLAN modes introduce. Section 10 reads `dpctl/show` and `dpctl/dump-flows`. Section 11 explains why the on-trunk-wire `ovs-tcpdump` captures returned zero packets in section 2 and what that tells us about the kernel-datapath layer. Section 12 tours twenty-four source-code citations that anchor the Phase 6 behaviors back to the OVS source tree.

---

### 9. ofproto/trace probes

Eight probes from `lab.sh trace`. Probes (a) through (f) carry forward verbatim from Phase 5 with the same six action shapes (within-VLAN-10 ARP broadcast, within-VLAN-10 ICMP unicast h1 to h2, cross-VLAN h1 to h3 within `br-lab` block, within-VLAN-10 ARP unicast showing the `bridge("br-lab2")` action, same-bridge h1 to svi-lab-v10, cross-fabric h2 to svi-lab-v10 through the patch). The native-VLAN configuration on the patch ports does not change the shape of these six probes because the `actions=NORMAL` rule table is unchanged and the FDB learning is unchanged. Probes (g) and (h) are new in Phase 6.

#### Probe (a), within-VLAN-10 ARP broadcast (Phase 5 carry-forward)

```
$ sudo ./lab.sh trace
=== ofproto/trace: probe (a) within-VLAN-10 ARP broadcast (h1 to ff:ff:ff:ff:ff:ff) ===
```

The output (truncated for the section structure; the full transcript appears under `lab.sh trace` and matches the Phase 5 pattern: a `bridge("br-lab")` block followed by a `bridge("br-lab2")` block, both `NORMAL`, both flooding, ending in `Datapath actions: push_vlan(vid=10,pcp=0),...,pop_vlan,...` for the V10 flood across the patch). The structural shape is unchanged from Phase 5; the only delta is that V10 frames now cross a patch with `vlan_mode=native-untagged trunks=[10,20]` rather than the implicit-trunk-mode patch from Phase 5, but V10 is in the trunks list and the patch handoff produces the same kernel-datapath actions.

#### Probe (b), within-VLAN-10 ICMP unicast h1 to h2 (Phase 5 carry-forward)

```
=== ofproto/trace: probe (b) within-VLAN-10 ICMP unicast (h1 to h2) ===
```

The unicast variant: `bridge("br-lab")` then `bridge("br-lab2")`, both forwarding to the learned port, ending in `Datapath actions: <h2-dp-port>`. Phase 5 carry-forward.

#### Probe (c), cross-VLAN h1 to h3 within br-lab (Phase 5 carry-forward)

```
=== ofproto/trace: probe (c) cross-VLAN ICMP unicast within br-lab (h1 to h3, V20 destination) ===
```

The cross-VLAN block: the trace recurses through `bridge("br-lab2")` because V10 is flooded out the patch, but h3 is not in the V10 flood list (h3's bundle is V20, and the `case PORT_VLAN_ACCESS` branch of `xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c` excludes h3 from a V10 flood). The cross-VLAN block fires the same way Phase 2 first taught.

#### Probe (d), within-VLAN-10 ARP unicast showing bridge("br-lab2") action (Phase 5 carry-forward)

```
=== ofproto/trace: probe (d) within-VLAN-10 ARP unicast showing bridge("br-lab2") action ===
```

The unicast variant of probe (a) after the FDB has been primed: `bridge("br-lab")` then `bridge("br-lab2")`, both forwarding to the learned port, ending in `Datapath actions: <h2-dp-port>`. Phase 5 carry-forward.

#### Probe (e), same-bridge h1 to svi-lab-v10 (Phase 5 carry-forward)

```
=== ofproto/trace: probe (e) same-bridge h1 to svi-lab-v10 (V10 ICMP unicast) ===
```

A single `bridge("br-lab")` block, NORMAL, forwarding to the learned port. The trace ends in `Datapath actions: <svi-dp-port>`. The `dpctl/show` capture in section 10 confirms that datapath port number is `svi-lab-v10`. Phase 5 carry-forward.

#### Probe (f), cross-fabric h2 to svi-lab-v10 (Phase 5 carry-forward)

```
=== ofproto/trace: probe (f) cross-fabric h2 to svi-lab-v10 (V10 ICMP unicast through patch) ===
```

Two `bridge()` blocks: `bridge("br-lab2")` first (h2's ingress bridge), forwarding to the learned port (the patch port), then `bridge("br-lab")` (the SVI's bridge), forwarding to the learned port (the SVI's ofport). The trace ends in `Datapath actions: <svi-dp-port>`. Phase 5 carry-forward.

#### Probe (g), untagged-ingress classification on the receiving native-untagged patch end (NEW Phase 6)

```
=== ofproto/trace: probe (g) untagged-ingress classification on native-untagged patch end (V20 native classification) ===
Flow: ip,in_port=3,vlan_tci=0x0000,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=3,dl_src=1a:75:ef:86:f1:1a,dl_dst=a6:3a:b8:84:62:3e,nw_frag=no
Datapath actions: 6
```

This is the new probe. The synthesized frame ingresses on `br-lab2`'s patch port (`patch-lab2-to-lab` at `in_port=3`) with `vlan_tci=0x0000` (untagged) and h3's source MAC and h4's destination MAC. Under the symmetric default-up configuration (both ends `tag=20`), the patch port classifies the untagged ingress as V20 (the native), looks up h4's MAC in V20, finds the learned port, and forwards. The trace ends in `Datapath actions: 6`. The `dpctl/show` capture below confirms that datapath port 6 is `h4`. The forwarding succeeded.

What the trace does NOT show is the load-bearing observation. There is no annotation on the trace output that explicitly marks the moment of native-VLAN classification. The rule-table activity is `priority 0, NORMAL, forwarding to learned port`. There is no `push_vlan` token, no token that names the implicit V20 stamping, nothing in the trace output that explicitly says "the bridge classified this untagged frame into VLAN 20." This is the silent-classification finding. Under `actions=NORMAL`, all VLAN xlate happens inside `xvlan_input_translate()` and `xvlan_output_translate()`, invisibly to the rule table.

The classification path is the shared native-VLAN case inside the function `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c`:

```c
case PORT_VLAN_NATIVE_UNTAGGED:
case PORT_VLAN_NATIVE_TAGGED:
    if (!vid) {
        /* Port must always carry its native VLAN. */
        return true;
    }
```

Both native-VLAN cases share this fall-through: when `vid` is zero (the ingress frame had no 802.1Q header), the function returns true silently. No print, no annotation, no token. The classification is true by virtue of the return value; the in_xbundle's `vlan` field (which carries the native VLAN ID from the `tag` column) is the value the frame is implicitly classified into. The trace's only mode-sensitive surface is the FINAL `Datapath actions:` line, which records the kernel-datapath consequence of the classification, not the classification itself.

The pedagogical takeaway: the trace is silent about the native-VLAN classification under `actions=NORMAL`. The engineer who is debugging a native-VLAN issue and looking for an annotation in the trace output that explicitly names the classification will not find one. The evidence the trace surface produces is the final `Datapath actions:` line; the source code is the explanation for why the classification happens at all.

#### Probe (h), cross-mode Datapath actions comparison (NEW Phase 6)

```
=== ofproto/trace: probe (h) cross-mode Datapath actions comparison (V20 untagged ingress on h3 access port; access-mode tag=20 classifies into V20 internally) ===
```

The two captures (one per mode, run after a single warm-up V20 ping in each mode to prime the FDB so the action list collapses to a unicast). Under native-untagged:

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=2,vlan_tci=0,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,dl_type=0x0800
Flow: ip,in_port=2,vlan_tci=0x0000,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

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
Megaflow: recirc_id=0,eth,ip,in_port=2,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,nw_frag=no
Datapath actions: 6
```

Under native-tagged (after `lab.sh switch-mode native-tagged` and one warm-up V20 ping):

```
$ sudo ovs-appctl ofproto/trace br-lab in_port=2,vlan_tci=0,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,dl_type=0x0800
Flow: ip,in_port=2,vlan_tci=0x0000,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,nw_src=0.0.0.0,nw_dst=0.0.0.0,nw_proto=0,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no

bridge("br-lab")
----------------
 0. priority 0
    NORMAL
     -> no learned MAC for destination, flooding

bridge("br-lab2")
-----------------
 0. priority 0
    NORMAL
     -> forwarding to learned port

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=2,dl_src=06:77:02:76:f8:25,dl_dst=0e:4e:9d:9f:5d:fe,nw_frag=no
Datapath actions: push_vlan(vid=20,pcp=0),1,pop_vlan,6
```

The trace input is identical between the two runs: `vlan_tci=0` (h3's access port has `tag=20`, so the access-mode ingress classifies the untagged frame into V20 internally), source MAC h3, destination MAC h4. The mode is the only variable.

Under native-untagged, the trace ends in `Datapath actions: 6` (no push, no pop). Under native-tagged, the same probe ends in `Datapath actions: push_vlan(vid=20,pcp=0),1,pop_vlan,6` (push, bridge handoff via datapath port 1, pop, deliver to datapath port 6). The `dpctl/show` capture below confirms that datapath port 6 is h4 and datapath port 1 is `br-lab` implicit local. Apply the Phase 5 phrasing: the trace shows the kernel-datapath consequence of the egress branch in `xvlan_output_translate()`. The difference between the two action lists reduces to the difference between the shared `case PORT_VLAN_TRUNK` and `case PORT_VLAN_NATIVE_TAGGED` branch of `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c` (which calls `xvlan_copy()` only, no pop) and `case PORT_VLAN_NATIVE_UNTAGGED` in the same function (which calls `xvlan_copy()` plus the conditional `xvlan_pop()` when the egress VID matches the port's native VLAN). This is the same evidence section 4 surfaced; the trace surface here is the canonical view, the section 4 prose was the configuration-and-verification view.

---

### 10. dpctl/show and dpctl/dump-flows

`ovs-appctl dpctl/show` lists the kernel-datapath ports. `ovs-appctl dpctl/dump-flows` lists the megaflow cache. The two views together explain how the datapath port digits in the `Datapath actions:` lines from section 9 resolve to host names.

```
$ sudo ovs-appctl dpctl/show
system@ovs-system:
  lookups: hit:30 missed:10 lost:0
  flows: 0
  masks: hit:53 total:0 hit/pkt:1.32
  cache: hit:21 hit-rate:52.50%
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

Eight datapath ports. Port 0 is the system-wide datapath port `ovs-system`. Ports 1 and 2 are the two bridges' implicit local kernel netdevs. Ports 3 through 6 are the four host-facing veth ends (h1, h2, h3, h4). Port 7 is `svi-lab-v10`. The patch ports do not appear in `dpctl/show` because patch ports are not Linux netdevs; the kernel datapath does not transit them as separate datapath ports (Phase 4 first taught this; it carries forward unchanged here).

The cross-references for sections 4, 7, and 9: `Datapath actions: 6` resolves to h4; `Datapath actions: push_vlan(vid=20,pcp=0),1,pop_vlan,6` resolves to "push V20 onto the wire, hand off via br-lab bridge implicit local at port 1, pop V20, deliver to h4 at port 6"; `Datapath actions: push_vlan(vid=10,pcp=0),2,pop_vlan,4` (the break-3 receiving-side trace) resolves to "push V10 onto the wire, hand off via br-lab2 bridge implicit local at port 2, pop V10, deliver to h2 at port 4". The engineer who reads a trace that ends in `Datapath actions: <digits>` and wants to know which port each digit refers to should always cross-reference against `dpctl/show`. The OpenFlow port numbers (which would appear with `ovs-vsctl --columns=name,ofport list Interface`) and the datapath port numbers are independent; `ovs-vswitchd` maintains both mappings and resolves them at xlate time.

The OpenFlow rule-table view from the bridge side, via `lab.sh dump-flows`:

```
$ sudo ./lab.sh dump-flows
=== br-lab ===
 cookie=0x0, duration=106.837s, table=0, n_packets=40, n_bytes=3472, priority=0 actions=NORMAL
=== br-lab2 ===
 cookie=0x0, duration=106.829s, table=0, n_packets=40, n_bytes=3472, priority=0 actions=NORMAL
```

Two `=== bridge ===` headers, each followed by a single `priority=0 actions=NORMAL` rule. The OpenFlow rule table on each bridge is the default L2-learning rule set; nothing has been installed by a controller. The native-VLAN modes do not change the OpenFlow rule table; all VLAN xlate happens inside `xvlan_input_translate()` and `xvlan_output_translate()`, invisibly to the rule table. The `n_packets` counters are non-zero because traffic has flowed, but the rule-table shape is unchanged from a fresh `up`. Phase 7 may introduce explicit OpenFlow VLAN actions and replace some of this default behavior with custom rules; Phase 6 leaves it alone.

The megaflow cache pedagogy from earlier phases carries forward: on a freshly built lab, `dpctl/dump-flows` is empty until traffic flows. Subsequent phases use the empty-on-first-run state to teach how OpenFlow rules become datapath megaflows under traffic.

---

### 11. The patch-wire-zero-packets sandbox limitation

Phase 5 used this section's slot to introduce read-only inspection of the implicit local port that every OVS bridge has. Phase 6 uses this section's slot for a different mental-model surface: why the on-trunk-wire `ovs-tcpdump` captures in section 2's checks 6 and 7 returned zero packets, and what that tells us about the kernel-datapath layer.

A representative on-trunk-wire zero-packet capture (the V20 case under native-untagged from section 2):

```
$ sudo timeout 6 ovs-tcpdump -i patch-lab-to-lab2 -e -nn -c 4
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on ovsmi370456, link-type EN10MB (Ethernet), snapshot length 262144 bytes
0 packets captured
0 packets received by filter
0 packets dropped by kernel
```

Three lines of `0 packets`. The `ovs-tcpdump` command instantiates a Mirror table entry that copies all traffic on the named port to a synthetic shadow netdev (`ovsmi370456` on this run; the suffix is auto-generated per invocation), then a regular `tcpdump` invocation reads from that shadow. The mechanism works for ports that have a Linux netdev backing them: host veths, the SVI, a Linux-bridge port. It does not work for the patch port, which has no Linux netdev (Phase 4 documented this with the iproute2 read-form `Device "patch-lab-to-lab2" does not exist.` error).

The mirror copies the queue's contents. The kernel datapath collapses the patch port at the megaflow level: a frame entering one patch end and leaving the other is realized as an internal datapath transition, NOT as bytes hitting the patch interface's transmit or receive queues. The queue is empty by construction, so the mirror copies nothing, so `ovs-tcpdump` sees nothing. The shadow netdev was created and bound to (`listening on ovsmi370456`); the binding succeeded; the queue underneath it had nothing for the binding to read.

The kernel-datapath layer is where the frame actually moves. The `dpctl/show` view above is the visible map of that layer; every port has a datapath port number, including the bridges' implicit local ports, but the patch ports do not appear there because they are not separate datapath ports (the patch is a userspace-xlate construct; the frame transition is handled by the bridge xlate engine before the kernel datapath ever sees a separate datapath ingress). The `ovs-appctl ofproto/trace` output's final `Datapath actions:` line is the visible footprint of the kernel-datapath layer's decision, captured as a synthesized probe. This is why section 4's evidence is satisfied by `Datapath actions: 6` versus `Datapath actions: push_vlan(vid=20,pcp=0),1,pop_vlan,6` rather than by `tcpdump -e` captures on the patch wire. The on-wire claim is true; the visible surface to prove it on this single-host kernel-datapath sandbox is the trace, not the `ovs-tcpdump`.

The lesson generalizes: tcpdump-class evidence is not always available; the engineer must understand what evidence each layer produces.

The userspace netdev layer (host veth, SVI, Linux-bridge port) is tcpdump-visible. Capture frames here when the destination of the frame is host-side or when the trunk is backed by a real Linux interface.

The OVSDB layer (Port and Interface columns) is `ovs-vsctl`-visible. Read column values here to understand configuration intent.

The OpenFlow rule-table layer (priority, match, actions) is `ovs-ofctl`-visible. Read flows here to understand controller-installed forwarding rules.

The xlate / kernel-datapath layer (the inside of the bridge, where VLAN xlate happens) is `ofproto/trace`-visible via the `Datapath actions:` line. Read traces here to understand internal classification and the kernel-datapath actions the bridge produces.

On this sandbox, the patch wire is observable only at the xlate layer. A future curriculum extension running on a userspace datapath would expose the patch wire to tcpdump directly; that is out of scope for this curriculum's v2.0. The `ovs-tcpdump` tool itself remains useful for any port that has a kernel netdev (host veths, SVIs, Linux-bridge ports); the kernel-datapath collapse only applies to patch ports specifically.

---

### 12. Source-code tour, where the native-VLAN trunk semantics live

#### Phase 6 net-new citations

- The `<dt>native-tagged</dt>` and `<dt>native-untagged</dt>` schema entries inside the `vlan_mode` column of the Port table, in `vswitchd/vswitch.xml`. The native-tagged definition reads: "A native-tagged port resembles a trunk port, with the exception that a packet without an 802.1Q header that ingresses on a native-tagged port is in the ``native VLAN'' (specified in the tag column)." The native-untagged definition reads: "A native-untagged port resembles a native-tagged port, with the exception that a packet that egresses on a native-untagged port in the native VLAN will not have an 802.1Q header." This is the schema anchor for the two modes the lab teaches: native-tagged keeps the tag on egress, native-untagged strips it on egress when the egress VID matches the native VLAN. Both modes classify untagged ingress into the native VLAN. The schema declares the contract; section 4's column dump and the cross-mode `Datapath actions` evidence prove the runtime honors it.

- The `input_vid_is_valid()` static function in `ofproto/ofproto-dpif-xlate.c`. The function's purpose is to decide whether an ingressing frame's VID is admitted on the port, given the port's `vlan_mode` and the VID encoding. The signature is `static bool input_vid_is_valid(const struct xlate_ctx *ctx, uint16_t vid, struct xbundle *in_xbundle)`. The switch on `in_xbundle->vlan_mode` dispatches to one case per port mode. The native-VLAN block, shared by `case PORT_VLAN_NATIVE_UNTAGGED` and `case PORT_VLAN_NATIVE_TAGGED`, reads:
  ```c
  case PORT_VLAN_NATIVE_UNTAGGED:
  case PORT_VLAN_NATIVE_TAGGED:
      if (!vid) {
          /* Port must always carry its native VLAN. */
          return true;
      }
  ```
  Both native-VLAN cases share the fall-through: when `vid` is zero (the ingress frame had no 802.1Q header), the function returns true silently (no print, no annotation). The frame is implicitly classified into the in_xbundle's native VLAN (the value from the Port row's `tag` column). This is the source anchor for probe (g)'s silent-classification finding: under `actions=NORMAL`, the trace is silent about the classification because `input_vid_is_valid()` never prints anything in the success path. The companion `xlate_report_error(ctx, "dropping VLAN %"PRIu16" packet ...")` call, reached from the shared `case PORT_VLAN_TRUNK` fall-through, is the source of the verbatim drop literal in section 6 break 2 (`dropping VLAN 30 packet received on port patch-lab2-to-lab not configured for trunking VLAN 30`); when the ingress VID falls through to that branch and is not in the in_xbundle's trunks list, the function emits the drop report and returns false. The verbatim literal that appears between the `>>>>` markers in section 6's V30 trace is the format-string output of `xlate_report_error()` applied with the live VID, port name, and VID arguments; the format string is `"dropping VLAN %"PRIu16" packet received on port %s not configured for trunking VLAN %"PRIu16`.

- The `xvlan_output_translate()` static function in `ofproto/ofproto-dpif-xlate.c`. The function's purpose is to compute the egress VLAN header that the output port will see, given the internal classification (`xvlan`) and the egress port's mode (`out_xbundle->vlan_mode`). The signature is `static void xvlan_output_translate(const struct xbundle *out_xbundle, const struct xvlan *xvlan, struct xvlan *out_xvlan)`. The four cases inside the switch statement correspond to the four port modes documented in the `vlan_mode` column of `vswitchd/vswitch.xml` (PORT_VLAN_ACCESS, PORT_VLAN_TRUNK, PORT_VLAN_NATIVE_TAGGED, PORT_VLAN_NATIVE_UNTAGGED, plus PORT_VLAN_DOT1Q_TUNNEL which is out of scope for this curriculum). The two new cases Phase 6 cites are the shared `case PORT_VLAN_TRUNK` and `case PORT_VLAN_NATIVE_TAGGED` branch:
  ```c
  case PORT_VLAN_TRUNK:
  case PORT_VLAN_NATIVE_TAGGED:
      xvlan_copy(out_xvlan, xvlan);
      break;
  ```
  (native-tagged is identical to plain trunk on egress; the frame keeps its tag), and the `case PORT_VLAN_NATIVE_UNTAGGED` branch:
  ```c
  case PORT_VLAN_NATIVE_UNTAGGED:
      xvlan_copy(out_xvlan, xvlan);
      if (xvlan->v[0].vid == out_xbundle->vlan) {
          xvlan_pop(out_xvlan);
      }
      break;
  ```
  (native-untagged copies the tag, then conditionally pops only when the egress VID matches the port's native VLAN). The cross-mode `Datapath actions` asymmetry from section 4 reduces directly to the difference between these two case branches. Under native-tagged, the egress copies the tag and the kernel datapath inherits a tagged frame for the inter-bridge handoff, which it must push and pop explicitly; the action list shows `push_vlan(vid=20,pcp=0),1,pop_vlan,6`. Under native-untagged, the egress pops the tag (because V20 matches the native, and the conditional fires); the kernel datapath inherits an already-untagged frame, no push or pop needed; the action list shows `Datapath actions: 6`. Phase 5's section 12 cited the same `xvlan_output_translate()` function for its `case PORT_VLAN_ACCESS` branch (which calls `memset(out_xvlan, 0, sizeof(*out_xvlan))`); Phase 6 cites the same function and adds the two new case-branch citations.

#### One pitfall named but not exercised in this lab

One pre-cataloged native-VLAN pitfall is not exercised as a break case in this lab: native-tagged sends tagged frames even for the native VLAN, which can break devices that expect untagged frames on the native VLAN. The `priority-tags` key of the `other_config` column, documented in `vswitchd/vswitch.xml`, notes the consequence for native-tagged ports: "All frames output to native-tagged ports have a nonzero VLAN ID, so this setting is not meaningful on native-tagged ports." The symptom on a real cross-vendor link looks like ARP never resolves and ping fails, but `tcpdump -e` on the trunk wire shows tagged frames with the correct VLAN ID; the engineer's instinct that a tag-mismatch is the cause is correct, but the tag is on the OVS side, not the peer's. This lab is OVS-to-OVS, so both ends process the tag in either mode and the failure shape does not emerge. Recognize the pattern off-platform; if a Linux-bridge or third-party device peers with an OVS native-tagged port and the peer expects untagged frames on the native VLAN, the result is a silent black hole at the peer.

#### Phase 5 carry-forward citations

Phase 5 introduced four net-new citations on top of Phase 4's seventeen carry-forwards. All twenty-one Phase 5 citations apply unchanged to Phase 6; the prose paraphrase from Phase 5's section 12 still reads correctly. They are listed here in summary form; the full prose lives in `labs/05-internal-port-bridge-svi/LAB.md` section 12.

- The `type=internal` schema entry (Phase 5 net-new), in the `<column name="type">` block of the Interface table in `vswitchd/vswitch.xml`. Documents that an internal interface is "a simulated network device that sends and receives traffic" and that an internal interface whose `name` matches its bridge's `name` is called the local interface. The companion `vlan_mode` column documentation, also in `vswitchd/vswitch.xml`, documents the column's implicit-from-tag rule: when `vlan_mode` is empty and `tag` is non-empty, the port is implicitly an access port. Both apply unchanged to Phase 6's SVI carry-forward.
- The `bridge_collect_wanted_ports()` function in `vswitchd/bridge.c` (Phase 5 net-new), the block that creates the implicit local port at controller-attached time. Anchors section 11's read-only inspection of the implicit local port (Phase 5 prose carries forward; Phase 6 does not exercise the implicit local port directly, but the citation is part of the carry-forward set).
- The `OFPP_LOCAL` macro in `include/openflow/openflow-1.0.h` (Phase 5 net-new), the OpenFlow 1.0 wire-protocol constant `#define OFPP_LOCAL OFP_PORT_C(0xfffe)`. The hexadecimal value `0xfffe` is `65534` in decimal; this is the reserved port number for the local port in every OpenFlow 1.0+ switch.
- The `xvlan_output_translate()` function in `ofproto/ofproto-dpif-xlate.c` (Phase 5 net-new for its `case PORT_VLAN_ACCESS` branch). Phase 6 cites the same function for the two new case branches, `PORT_VLAN_NATIVE_TAGGED` and `PORT_VLAN_NATIVE_UNTAGGED`, as detailed in the Phase 6 net-new section above.

#### Phase 4 carry-forward citations

Phase 4 introduced four net-new citations on top of Phase 3's thirteen carry-forwards. All seventeen apply unchanged. The full prose lives in `labs/04-patch-ports/LAB.md` section 12.

- The patch-port schema, in the `<group name="Patch Options">` block of the Interface table in `vswitchd/vswitch.xml`. Documents `Interface.options.peer` as the mandatory pointer to the peer patch interface, plus the same-bridge-loop warning, the canonical atomic creation example, and the cross-datapath limitation.
- The `patch_port_output()` function in `ofproto/ofproto-dpif-xlate.c`. Its `xlate_report(ctx, OFT_BRIDGE, "bridge(\"%s\")", ...)` call emits the `bridge("%s")` xlate report, which is the source anchor for the `bridge("br-lab")` and `bridge("br-lab2")` strings in this lab's section 4 and section 9 traces.
- The `xlate_normal_flood()` function in `ofproto/ofproto-dpif-xlate.c`. Calls `xbundle_includes_vlan()` for each candidate egress bundle.
- The `ofport_update_peer()` function in `ofproto/ofproto-dpif.c`. Source anchor for the patch-port peer-name typo in Phase 4 break 1.
- The patch-port construct and destruct helpers (`netdev_vport_patch_peer()`, `get_patch_config()`, `set_patch_config()`) under the "Code specific to patch ports" section of `lib/netdev-vport.c`.

#### Phase 3 carry-forward citations

The thirteen citations carried forward from Phase 3 also apply to Phase 6. The full prose lives in `labs/03-trunk-ports/LAB.md` section 12. Two of the thirteen are explicitly re-anchored in Phase 6 because they apply to the break-1 and break-2 schema rules:

- The `tag` column documentation in `vswitchd/vswitch.xml`. The break-1 anchor: the schema reads "Must be empty if this is a trunk port" plus "For a native-tagged or native-untagged port, the port's native VLAN." OVS 2.17.9 documents the column as required on a native-VLAN port but does not enforce it as a runtime drop; the break-1 column-dump-first diagnostic is a direct consequence of this enforcement gap.
- The `trunks` column documentation in `vswitchd/vswitch.xml`. The break-2 anchor: the schema reads "if it is empty, then the port trunks all VLANs." The empty-list-as-allow-all rule is the schema-echo from Phase 3 reappearing here, and the V30 trace contrast in section 6 is the diagnostic surface.

Plus the eleven other Phase 3 cites carrying forward unchanged:

- The `vlan_mode` enum in the Port table schema, in `vswitchd/vswitch.ovsschema` (5-value: access, trunk, native-tagged, native-untagged, dot1q-tunnel).
- The `vlan_mode` column documentation in `vswitchd/vswitch.xml`, the implicit-from-tag default rule.
- The `xlate_normal()` entry point in `ofproto/ofproto-dpif-xlate.c`.
- The `case PORT_VLAN_ACCESS` branch of `input_vid_is_valid()` in `ofproto/ofproto-dpif-xlate.c`.
- The `case PORT_VLAN_ACCESS` branch of `xvlan_input_translate()` in `ofproto/ofproto-dpif-xlate.c`.
- The `case PORT_VLAN_ACCESS` branch of `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c` (zero-out on access-port egress).
- The `case PORT_VLAN_ACCESS` branch of `xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c`.
- The `output_normal()` function in `ofproto/ofproto-dpif-xlate.c`.
- The `port_configure()` function's `VLOG_WARN("port %s: ignoring trunks in favor of implicit vlan", ...)` call in `vswitchd/bridge.c`, the misconfig-Phase-2 WARN line for the `tag` plus `trunks` conflict.
- The `case PORT_VLAN_TRUNK` branch of `xvlan_input_translate()` in `ofproto/ofproto-dpif-xlate.c`.
- The shared `case PORT_VLAN_TRUNK` and `case PORT_VLAN_NATIVE_TAGGED` branch of `xvlan_output_translate()` in `ofproto/ofproto-dpif-xlate.c` (Phase 3 cited this branch for the trunk case; Phase 6's net-new citation above reinterprets the same branch with the PORT_VLAN_NATIVE_TAGGED case sharing it).
- The `case PORT_VLAN_TRUNK` branch of `xbundle_includes_vlan()` in `ofproto/ofproto-dpif-xlate.c`.

#### Citation count

Phase 2 had eleven citations. Phase 3 added two PORT_VLAN_TRUNK citations to reach thirteen. Phase 4 added four net-new patch-port citations to reach seventeen. Phase 5 added four net-new SVI citations to reach twenty-one. Phase 6 adds three net-new native-VLAN citations: the `vlan_mode` column's native-tagged and native-untagged schema entries in `vswitchd/vswitch.xml`, the `input_vid_is_valid()` function in `ofproto/ofproto-dpif-xlate.c` (with its shared native-VLAN case and its `xlate_report_error()` drop-format-string call), and the `xvlan_output_translate()` function in `ofproto/ofproto-dpif-xlate.c` (with its `PORT_VLAN_NATIVE_TAGGED` and `PORT_VLAN_NATIVE_UNTAGGED` cases). The total reaches twenty-four. The P3-pitfall reference to the `priority-tags` key of `other_config` is named in the source-tour pitfall paragraph but is not counted as a separate citation because it is part of the same `vlan_mode`-adjacent schema documentation.

#### Closing note

The three Phase 6 source pointers anchor the three behaviors this lab teaches: the schema-level definition of native-tagged and native-untagged trunk modes (the `vswitchd/vswitch.xml` anchor), the silent native-VLAN ingress classification under `actions=NORMAL` (the `input_vid_is_valid()` anchor with the verbatim drop format string for break-2), and the cross-mode egress asymmetry that produces the section-4 `Datapath actions` evidence (the `xvlan_output_translate()` anchor with the two case branches). An engineer who has read this lab and run the breaks should be able to point at any of these behaviors and name the function or schema object that implements it.

---

## End of lab

The lab teardown:

```
$ sudo ./lab.sh down
```

The script removes both bridges (with `ovs-vsctl --if-exists del-br`), tears down the four netnses, and exits silently on success. The patch ports and the SVI are removed implicitly when the bridge is removed; the native-VLAN columns on the patch Port rows are removed implicitly when the Port rows themselves are deleted by the bridge teardown.

The two-bridge fabric, the patch pair with native-VLAN columns, and the SVI you built here carry forward into Phase 7 (FDB inspection and aging). The Cisco IOS analogue for Phase 7 is the `show mac-address-table` command on a Catalyst; the OVS-side equivalent is `ovs-appctl fdb/show <bridge>`. The topology stays the same; the new instrument is the FDB, which Phase 6 already touched in section 7's break 3 but Phase 7 will treat as the centerpiece.
