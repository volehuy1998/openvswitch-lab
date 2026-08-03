# Lab 23: OpenFlow registers, `reg0`, and the boundary a packet cannot carry across a tunnel

This lab teaches one small, sharp OpenFlow action and follows it all the way to a surprising consequence. The action is this:

```
actions=load:0x1->NXM_NX_REG0[]
```

Read aloud, that says "write the value 1 into register 0." A register is a scratch pad that travels with a packet as it walks the pipeline.

By the end of this lab you will know how a register survives the conntrack recirculation you met in Labs 18 through 20, and, most importantly, what happens to it at a tunnel: a register is never itself serialized onto the wire, so a packet arriving from the tunnel on the far chassis always starts with every register at zero.

State that precisely, because the imprecise version of this sentence is a trap. It is not that OVS is incapable of moving a decision between chassis. Geneve was designed to carry metadata in option TLVs, and OVS exposes mapped `tun_metadata` fields for exactly that purpose. What is true is narrower and is what you will measure here: a register is not automatically carried, and a plain Geneve port configured with nothing but `options:key=42`, which is what this testbed builds, puts no register content on the wire at all. To move a value across, you must deliberately encode it into something that is transmitted.

That distinction is the reason a system like OVN both recomputes its chassis-local flags on every chassis and, separately, goes to real trouble to serialize the specific values that must survive the hop. You will prove the first half live across two real hosts.

This is an advanced lab, and it has two prerequisites rather than one.

Read Lab 22 first. That lab teaches the register itself from zero on a single bridge: writing whole registers and bit slices, the difference between an exact match and a masked match, the `move` action, the `xreg` overlap, and the switch boundary measured with a patch port. This lab assumes all of it and does not reteach any of it. If you have not written a `load:` action before, start there, because everything below uses registers as a tool rather than explaining them.

Read Labs 18 through 21 as well. This lab reuses the two-chassis Geneve testbed built in Lab 21: two physical hosts, one Geneve tunnel between them, one overlay tenant subnet. If the words underlay, overlay, VNI, `ct()`, `recirc_id`, zone, or `ct_state` are not yet automatic for you, read those labs first, because this one leans on all of them and reintroduces only what is new.

What this lab adds is the boundary question. Lab 22 measured a register dying at a patch port between two bridges on one machine. Here the boundary is a tunnel between two physical machines, and the question becomes what you must do instead when a value genuinely has to reach the far chassis.

Every output below was recorded on this two-chassis testbed at OVS 2.17.9, built from source on both hosts, but the outputs are not all the same kind of evidence, and conflating them is how people end up believing a simulation proved something about real traffic. Each experiment states its evidence type, drawn from this list:

| Label | What it means |
|---|---|
| Simulation | `ofproto/trace` walks a synthetic packet through the pipeline. It explains rule selection authoritatively. It does not prove a real packet moved. |
| Live OpenFlow evidence | `ovs-ofctl` reading the running bridge's rules and counters. |
| Live datapath evidence | `dpctl` reading the running datapath's flow cache or conntrack table. |
| Live data-plane evidence | `ping` or `tcpdump` observing packets that were actually generated. |
| Implementation evidence | The version-pinned source, its bundled documentation, or its tests. |

For the record, Experiments 1, 2, 4 and 7 are simulations; Experiment 6 is entirely source reading; Experiment 3 installs rules and shows an all-zero counter dump; and Experiments 5, 8, 9 and 10 rest on live traffic. Source citations point into the OVS tree at tag v2.17.9, commit `0bea06d9957e3966d94c48873cd9afefba1c2677`. Paths are relative to that tree, for example `include/openvswitch/meta-flow.h:986`.

One disclosure about provenance, so you can calibrate what you are reading. The command sequences, source citations, and explanations in this document are current. The recorded terminal outputs in the live experiments were captured on 20 July 2026, **before** two corrections were made to the setup: the bridges are now created with `fail_mode=secure`, and several flush and synchronization commands that the prose described have been written into the command blocks where they belong. Those corrections should not change the register results, which is the point the lab is making, and the counters already shown are consistent with the corrected procedure. They have not yet been re-captured on a rebuilt testbed, however, because the second chassis is unavailable at the time of writing. Treat the live outputs in Experiments 5, 8, 9 and 10 as a recorded sample from the earlier run rather than as a capture of the exact corrected sequence, and re-record them when you next have both machines. Experiment 9's tunnel-ingress flow in particular shares a `ufid` with Experiment 5's, which means that block was not re-captured after fresh traffic and should be.

---

## Cisco framing before any OVS detail

You have used per-packet scratch state on a Cisco box, even if you never called it that.

When a Cisco router classifies a packet, it often stamps an internal label on it that later stages read. Under the Modular QoS CLI, a policy-map class can set a `qos-group`, and a later QoS policy can match that `qos-group`. (The class-map does the classifying; the action that sets the value lives in the policy-map. The distinction matters when you go looking for the configuration.) The result is a number attached to the packet inside the box, invisible on the wire, used only to carry a decision from the stage that made it to the stage that acts on it. The router decides something early ("this came from the guest interface," "this is web traffic"), writes it into an internal field, and consults it later without having to redo the classification.

Two properties of that Cisco scratch state matter here. They are a useful first approximation to OVS rather than an exact correspondence, and the places where the approximation breaks are worth naming before you rely on it.

First, the scratch state travels with the packet through the box but is not a header field. It lives in the platform's per-packet metadata, not in the Ethernet, IP, or TCP headers. Nothing about it is on the wire. This property does carry over to OVS exactly, and it is the foundation of the whole lab.

Second, and following directly from the first, the scratch state does not survive leaving the box. When the router forwards the packet out an interface, the `qos-group` is gone. The next router sees a fresh packet and, if it wants a similar decision, must classify it again from scratch. The only way to carry a decision to the next hop is to write it into something that is on the wire: a DSCP value, a VLAN tag, an MPLS label, a tunnel header field.

Where the analogy stops being safe:

A `qos-group` is a single-purpose value consumed by the QoS engine, set as one whole integer. An OpenFlow register is general-purpose, means whatever the pipeline author decides, and can be written and matched one bit at a time. Lab 22 built that bit-level behavior up from scratch.

The scope word "box" is wrong for OVS, and imprecise enough to cause real errors. An OVS register is scoped to one traversal of one OpenFlow switch, not to a physical machine. A single host commonly runs several bridges, and a register does not survive the hop from one bridge to the next even though the packet never left the machine. Lab 22 measured exactly that with a patch port. Throughout this lab, read "switch" or "pipeline" and not "host."

The behavior of Cisco internal metadata across an ASIC recirculation is platform-specific, and on many platforms it is cleared. Do not carry an assumption in either direction. Experiment 4 measures what OVS actually does across a `ct()` recirculation, and the answer there is a measurement rather than an inheritance from the analogy.

An OpenFlow register is precisely this per-packet scratch state, exposed as a field you can `load` and `match` by hand. `reg0` is the first of sixteen such registers. This lab is the story of those two Cisco properties, made literal and proven with live captures: a register travels with the packet inside one switch (across tables, and even across the conntrack recirculation), and a register does not cross the tunnel to the other switch, because it is not a header field. To carry a value to the far chassis you must put it in something that is actually serialized, and in this testbed the only OpenFlow tunnel metadata deliberately configured for that job is the Geneve VNI.

---

## The one idea to hold in your head

Everything in this lab turns on the difference between two kinds of thing that a packet can carry.

- A register is switch-local scratch. It exists only inside `ovs-vswitchd` while the pipeline runs. You write it with `load`, you read it with a match, and it rides with the packet from table to table and across a `ct()` recirculation. When the packet leaves the switch, the register is gone. When a packet arrives at a switch, every register starts at zero.
- A header field is on the wire. The destination MAC, the IP addresses, the TCP ports, and, for an encapsulated packet, the Geneve VNI are all real bytes in a real frame. They cross the tunnel because they are physically transmitted.

Hold this contrast: registers are local scratch that never leave the switch; header fields are bytes that do. The register 0 you are about to master is the clearest possible example of the first kind, and the Geneve VNI you carried in Lab 21 is the clearest example of the second. The centerpiece experiment of this lab puts them side by side on the wire between two hosts.

---

## What a register is, in the source

Before writing one, see the definition rather than trusting a description. OpenFlow in OVS provides sixteen general-purpose registers named `reg0` through `reg15`. They are defined in `include/openvswitch/meta-flow.h`, and the block for the numbered registers begins at `include/openvswitch/meta-flow.h:986`:

```c
    /* "reg<N>".
     *
     * Nicira extension scratch pad register with initial value 0.
     *
     * Type: be32.
     * Maskable: bitwise.
     * Formatting: hexadecimal.
     * Prerequisites: none.
     * Access: read/write.
     * NXM: NXM_NX_REG0(0) since v1.1.        <0>
```

Four facts from that comment shape the entire lab. Each register is a 32-bit field, so it holds values from `0x0` to `0xffffffff`. Its initial value is 0, which is why an untouched register reads zero for a fresh packet arriving on a port. It is maskable bitwise, which governs **matching**: you can match on selected bits and ignore the rest. And its NXM name, the token you type in a flow, is `NXM_NX_REG0` for register 0 (`NXM` stands for Nicira Extended Match, the naming scheme OVS uses for fields that predate the OpenFlow standard's own names).

Two precisions on that comment, both of which matter later.

`Type: be32` describes the field's representation at the meta-flow and OpenFlow protocol boundary, not its layout in memory. The storage shown just below is a host-order `uint32_t`, and OVS converts between the two with `htonl` and `ntohl` when the field is read or written (`lib/meta-flow.c:797` and `lib/meta-flow.c:1556`). Saying "a register is a be32 slot in `struct flow`" merges two different representations into one wrong sentence.

`Maskable: bitwise` is about matching only. What makes **partial writes** possible is a separate pair of facts: the field has read/write access, and OVS actions accept a subfield such as `NXM_NX_REG0[4..7]` as a destination. Experiment 2 uses the write side and Experiment 7 uses the match side, and keeping them apart avoids a common muddle.

The storage itself lives in the in-memory structure that represents a packet during translation, `struct flow`, at `include/openvswitch/flow.h:104`:

```c
    uint32_t regs[FLOW_N_REGS]; /* Registers. */
```

with `FLOW_N_REGS` fixed at 16 (`include/openvswitch/flow.h:33`). So the backing storage for a register is one host-order `uint32_t` slot in the flow structure OVS builds while translating a packet. That is the whole of it: sixteen 32-bit scratch slots, each starting at zero for a fresh packet, each readable and writable bit by bit. The rest of this lab is what you can do with them and where their values stop being carried.

---

## Topology

Two physical hosts, one Geneve tunnel, one overlay tenant subnet, exactly as in Lab 21. Chassis A hosts the client VM-A; Chassis B hosts the server VM-B.

Each chassis has two separate networks, and confusing them is the fastest way to lose your session. The Geneve tunnel rides the `ens36` underlay. Your SSH control channel rides the `ens33` management network. These are different interfaces with different addresses, and this lab is careful to say which one it means every time:

| Role | Interface | Chassis A | Chassis B |
|---|---|---|---|
| Management, used for SSH | `ens33` | 192.168.1.250 | 192.168.1.249 |
| Geneve underlay, used for `options:remote_ip` | `ens36` | 10.99.99.250/24 | 10.99.99.249/24 |
| Overlay tenant address, inside the namespace | veth | 10.0.0.10/24 (VM-A) | 10.0.0.20/24 (VM-B) |

You SSH to `192.168.1.250` to reach Chassis A. You never put a `192.168.1.x` address into a tunnel option, and you never SSH to a `10.99.99.x` address. Keeping those separate is what lets you reconfigure the tunnel without cutting off the session you are typing into.

```topology
    Chassis A                                                     Chassis B
    ens33 mgmt 192.168.1.250                       ens33 mgmt 192.168.1.249
    self-compiled OVS 2.17.9                        self-compiled OVS 2.17.9
  +----------------------------------+            +----------------------------------+
  |           bridge br-int          |            |           bridge br-int          |
  |           fail_mode: secure      |            |           fail_mode: secure      |
  |  a-br (ofport 1)  gnv0 (ofport 10)|           | gnv0 (ofport 10)  b-br (ofport 1)|
  |      |            [genev_sys_6081]|           |[genev_sys_6081]        |         |
  +------|-------------------|--------+            +--------|--------------|---------+
         |                   |                              |              |
     +--------+          ens36                            ens36        +--------+
     | ns-a   |       10.99.99.250 ==== Geneve UDP 6081, VNI 0x2a ==== 10.99.99.249  | ns-b   |
     |10.0.0.10|                            (underlay only)                          |10.0.0.20|
     |00:..:0a|                                                                      |00:..:0b|
     +--------+                                                                      +--------+

  Overlay tenant subnet : 10.0.0.0/24   (VM-A 10.0.0.10 on A, VM-B 10.0.0.20 on B)
  Underlay (tunnel)     : 10.99.99.0/24 on ens36   (A .250, B .249)
  Management (SSH)      : 192.168.1.0/24 on ens33  (A .250, B .249)
  Geneve key (VNI)      : 42 = 0x2a, identical on both gnv0 ports

  reg0 is scratch state local to each chassis's pipeline. It is not a header
  field, and no tunnel action in this lab serializes it, so the receiving
  chassis never learns the sender's reg0 value. A packet arriving from the
  tunnel starts with reg0 = 0 no matter what the sender loaded.

  Plenty does cross the wire: the entire inner frame as payload, the outer
  Ethernet, IP and UDP headers, the Geneve base header, and the VNI. The VNI
  is simply the only OpenFlow tunnel metadata value this lab deliberately
  configures, which is why it is the one you can watch arrive.
```

---

## Baseline evidence

Before building anything, prove both machines are empty. Run the same three standard commands on each chassis. Chassis B is the machine you are typing on; Chassis A you reach with `ssh 192.168.1.250`, its management address.

Run this preflight on each chassis first, so you know both networks are where you think they are and the underlay actually works before any tunnel depends on it. On Chassis B:

```bash
$ ip -brief address show dev ens33
$ ip -brief address show dev ens36
$ ip route get 10.99.99.250
$ ping -I ens36 -c 2 10.99.99.250
```

On Chassis A the same four commands, with the remote underlay address reversed to `10.99.99.249`. Confirm that `ip route get` selects `ens36` and not the management interface, and that the ping succeeds. Two further prerequisites are easy to overlook: the underlay must permit UDP destination port 6081, which is what Geneve uses, and it needs enough MTU headroom for the outer Ethernet, IP, UDP and Geneve headers wrapped around a full-size inner frame. If the ping works but tunnelled traffic does not, those two are the first things to check.

Now the baseline. On Chassis B, the local host:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

On Chassis A, over `ssh 192.168.1.250`, run all three of the same commands rather than only one, so the evidence is symmetric:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

On both hosts the netns list is empty and `ovs-vsctl show` prints only the bare Open vSwitch record with no bridges. The two record UUIDs differ because they are two independent OVS instances on two independent machines. Confirm also that the kernel Geneve module and connection tracking are present on the host you will capture from, Chassis B:

```bash
$ lsmod | grep -E '^(geneve|openvswitch|nf_conntrack) '
geneve                 45056  0
openvswitch           176128  4
nf_conntrack          172032  5 nf_nat,nfnetlink_cttimeout,openvswitch,nf_conntrack_netlink,nf_conncount
```

Both OVS daemons in this lab are built from source, not from the distribution package, matching the setup you established for Lab 21. The register mechanics here work identically on a packaged 2.17.9 daemon; the source build matters only for the citations and for consistency with the rest of the arc.

Avoid calling `reg0` a "stock OpenFlow" field, though, because it is not. The numbered registers `reg0` through `reg15` are a Nicira extension, which is exactly what their `NXM_NX_` names record. What OpenFlow 1.5 standardized is the 64-bit packet register, which OVS exposes as `xreg0` through `xreg7` overlapping the numbered ones in pairs. The mechanics are portable across 2.17.9 builds; the fields are an OVS extension rather than a standard.

Note also that a matching userspace version number does not prove a matching kernel datapath. A locally built `ovs-vswitchd` reporting 2.17.9 tells you nothing about which source produced the loaded `openvswitch` kernel module. If that distinction matters for a result, record both separately with `sudo ovs-appctl version`, `uname -r`, and `modinfo -n openvswitch`.

---

## Enable the debug lens on both chassis

As in the last several labs, raise the three pipeline modules to debug level on the file destination, and disable the shared rate limiter on the `dpif` module so the install and upcall lines are never dropped (the reason for that second step is the shared `dpmsg_rl` token bucket you dissected in Lab 18). Do this on both hosts, because in a two-chassis lab the slow-path work is split between the two daemons and you will want to read each half in its own host's log.

On each chassis:

```bash
$ sudo ovs-appctl vlog/set ofproto_dpif_upcall:file:dbg
$ sudo ovs-appctl vlog/set ofproto_dpif_xlate:file:dbg
$ sudo ovs-appctl vlog/set dpif:file:dbg
$ sudo ovs-appctl vlog/disable-rate-limit dpif
$ sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
dpif               OFF        ERR        DBG    (rate limiting disabled)
ofproto_dpif_upcall   OFF        ERR        DBG
ofproto_dpif_xlate   OFF        ERR        DBG
```

Two things to remember about this state. It is runtime only, so an `ovs-vswitchd` restart returns every module to `file:info` and you must re-run these four commands to get the debug lens back. And because it is runtime state that nothing else resets, **you must put it back yourself when you are finished**. Leaving three modules at `dbg` with the `dpif` rate limiter disabled means the daemon keeps writing debug lines for every flow install indefinitely, which fills the disk on a long-running host. The teardown section at the end of this lab restores both, on both chassis; do not skip it.

---

## Build the topology

Build one bridge per chassis, each with a local veth-backed namespace host and one Geneve port pointing at the other chassis. This is the same build as Lab 21, so the reasoning behind each detail (IPv6 disabled to silence multicast noise, a fixed MAC and `ofport_request` for stable numbering, a static ARP entry so no ARP ever enters the bridge) is unchanged. The Geneve `key=42` becomes the VNI `0x2a` on the wire, and it is the one tunnel metadata value this lab configures deliberately.

One detail in the `add-br` line deserves attention, because getting it wrong quietly invalidates the baseline. Each bridge is created with `fail_mode=secure` in the **same** `ovs-vsctl` transaction that creates it, joined by `--`.

If you leave the fail mode unset, OVS treats the bridge as `standalone`: an unset value maps to `OFPROTO_FAIL_STANDALONE` at `vswitchd/bridge.c:3997-4003`. A standalone bridge with no controller configured then installs a rule of its own, visible in `dump-flows`, matching everything at priority 0 with the action `NORMAL`, at `ofproto/connmgr.c:1881-1897`:

```c
    /* If there are no controllers and we're in standalone mode, set up a flow
     * that matches every packet and directs them to OFPP_NORMAL (which goes to
     * us).  Otherwise, the switch is in secure mode and we won't pass any
     * traffic until a controller has been defined and it tells us to do so. */
    if (!connmgr_has_controllers(mgr)
        && mgr->fail_mode == OFPROTO_FAIL_STANDALONE) {
```

`NORMAL` invokes OVS's built-in MAC-learning switching pipeline, which is why a freshly created OVS bridge often appears to behave like an ordinary learning switch. That is convenient in general and ruinous here: this lab's entire premise is that nothing forwards except the rules you write, so an invisible learning-switch fallback would let traffic through paths you never authorized.

Note also that the fail mode must be set at creation rather than afterwards. Changing the fail mode while no primary controller is configured can clear the flow, group, and meter tables, documented at `vswitchd/vswitch.xml:1314-1318`, so setting it after installing your experiment's rules could delete them.

This is a different mechanism from the "fail-open" behavior you may have read about, which applies when a controller **is** configured but has become unreachable. That one installs a hidden rule at `FAIL_OPEN_PRIORITY`, `0xf0f0f0` (`ofproto/fail-open.h:32`), far above the OpenFlow maximum of 65535, and rules above that maximum are hidden from controllers (`ofproto/ofproto-provider.h:2072-2075`). The priority-0 rule discussed here is not hidden; you can see it in `dump-flows`, and Lab 09 covers fail modes in depth.

On Chassis A:

```bash
$ sudo ovs-vsctl add-br br-int -- set Bridge br-int fail_mode=secure
$ sudo ip netns add ns-a
$ sudo ip link add a-ns type veth peer name a-br
$ sudo ip link set a-ns netns ns-a
$ sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ip netns exec ns-a ip link set lo up
$ sudo ip netns exec ns-a ip link set a-ns address 00:00:00:00:00:0a
$ sudo ip netns exec ns-a ip addr add 10.0.0.10/24 dev a-ns
$ sudo ip netns exec ns-a ip link set a-ns up
$ sudo ip link set a-br up
$ sudo ovs-vsctl add-port br-int a-br -- set interface a-br ofport_request=1
$ sudo ovs-vsctl add-port br-int gnv0 -- set interface gnv0 type=geneve options:remote_ip=10.99.99.249 options:key=42 ofport_request=10
$ sudo ip netns exec ns-a ip neigh replace 10.0.0.20 lladdr 00:00:00:00:00:0b dev a-ns
```

On Chassis B:

```bash
$ sudo ovs-vsctl add-br br-int -- set Bridge br-int fail_mode=secure
$ sudo ip netns add ns-b
$ sudo ip link add b-ns type veth peer name b-br
$ sudo ip link set b-ns netns ns-b
$ sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ip netns exec ns-b ip link set lo up
$ sudo ip netns exec ns-b ip link set b-ns address 00:00:00:00:00:0b
$ sudo ip netns exec ns-b ip addr add 10.0.0.20/24 dev b-ns
$ sudo ip netns exec ns-b ip link set b-ns up
$ sudo ip link set b-br up
$ sudo ovs-vsctl add-port br-int b-br -- set interface b-br ofport_request=1
$ sudo ovs-vsctl add-port br-int gnv0 -- set interface gnv0 type=geneve options:remote_ip=10.99.99.250 options:key=42 ofport_request=10
$ sudo ip netns exec ns-b ip neigh replace 10.0.0.10 lladdr 00:00:00:00:00:0a dev b-ns
```

Confirm each chassis. On Chassis A:

```bash
$ sudo ovs-vsctl --columns=name,ofport,type,options list interface a-br gnv0
name                : a-br
ofport              : 1
type                : ""
options             : {}
name                : gnv0
ofport              : 10
type                : geneve
options             : {key="42", remote_ip="10.99.99.249"}
$ sudo ip netns exec ns-a ip -brief addr show
lo               UNKNOWN        127.0.0.1/8 
a-ns@if11        UP             10.0.0.10/24 
$ sudo ip netns exec ns-a ip neigh show
10.0.0.20 dev a-ns lladdr 00:00:00:00:00:0b PERMANENT
```

On Chassis B:

```bash
$ sudo ovs-vsctl --columns=name,ofport,type,options list interface b-br gnv0
name                : b-br
ofport              : 1
type                : ""
options             : {}
name                : gnv0
ofport              : 10
type                : geneve
options             : {key="42", remote_ip="10.99.99.250"}
$ sudo ip netns exec ns-b ip -brief addr show
lo               UNKNOWN        127.0.0.1/8 
b-ns@if49        UP             10.0.0.20/24 
$ sudo ip netns exec ns-b ip neigh show
10.0.0.10 dev b-ns lladdr 00:00:00:00:00:0a PERMANENT
```

On each chassis the local host is `ofport` 1 and the Geneve port `gnv0` is `ofport` 10. The veth peer indices (`if11`, `if49`) are assigned by the kernel and will differ on your machine; nothing depends on them.

Now verify the fail mode took effect and that the OpenFlow table really is empty, rather than assuming it. Run this on each chassis:

```bash
$ sudo ovs-vsctl get Bridge br-int fail_mode
secure
$ sudo ovs-ofctl dump-flows br-int
NXST_FLOW reply (xid=0x4):
```

That is the evidence the baseline claim rests on: `secure`, and a flow dump with a reply header and no rules under it. Had the bridge been left in standalone mode, this dump would have shown a `priority=0 actions=NORMAL` rule instead, and the tunnel would already be forwarding by MAC learning. With an empty table and secure mode, a packet matches nothing and is dropped, so nothing forwards until you write a rule. That is deliberate: the first experiments write flows by hand.

One more mapping to establish now, because three different names refer to the same tunnel path and the logs later show all three. Ask the datapath what it knows:

```bash
$ sudo ovs-appctl dpif/show
```

`gnv0` is the OVS port name you created, carrying OpenFlow port 10. `genev_sys_6081` is the single shared kernel Geneve device, named after UDP port 6081, that every Geneve port on the host multiplexes through; it is not per-tunnel, which is why its name mentions the port number rather than your bridge. And the datapath assigns its own small integer port numbers, independent of OpenFlow's, which is why the traces below show `output:10` becoming a bare `3` in the datapath actions. Three naming spaces, one path: OpenFlow port, OVSDB interface name, and datapath port.

---

## Experiment 1: the whole-register load, `load:0x1->NXM_NX_REG0[]`

Start with the exact action this lab is named for. Install a two-rule pipeline on Chassis A. Table 0 loads the value 1 into the whole of register 0 and resubmits to table 10. Table 10 matches packets whose `reg0` equals 1 and outputs them to the tunnel. Then use `ofproto/trace`, the tool from Lab 18 that walks a hypothetical packet through the pipeline and prints each step, the OVS equivalent of a Cisco `packet-tracer`.

On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flow br-int "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-int "table=10,priority=100,ip,reg0=0x1 actions=output:10"
$ sudo ovs-ofctl dump-flows br-int
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.013s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)
 cookie=0x0, duration=0.006s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0x1 actions=output:10
```

Read the `load` action carefully, because every field of it is deliberate. `load` is the OpenFlow action that writes an immediate value into a field. The value is `0x1`, the literal 1. The destination is `NXM_NX_REG0`, register 0. The `[]` after the destination is a bit range, and an empty range means the entire field, all 32 bits. So `load:0x1->NXM_NX_REG0[]` means "set register 0 to the value 1." In table 10, `reg0=0x1` is a match: it fires only for packets whose register 0 currently holds 1. Now trace an ICMP packet from VM-A toward VM-B:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[]
    resubmit(,10)
10. ip,reg0=0x1, priority 100
    output:10
     -> output to kernel tunnel

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_ecn=0,nw_frag=no
Datapath actions: set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

Follow the packet. In table 0 it matches the ingress rule, runs `load:0x1->NXM_NX_REG0[]`, and resubmits to table 10. In table 10 it now matches `reg0=0x1`, because the load in the previous table set register 0 to 1, and it is output to port 10, the Geneve tunnel (the trace annotates this as `output to kernel tunnel`). The single most important line is the one that begins `Final flow:`. It reports the translation state at the end of the pipeline, and it now includes `reg0=0x1`, where the opening `Flow:` line had no `reg0` at all. The `load` action is what put it there.

Be careful about what `Final flow:` is. It is a formatted view of `ovs-vswitchd`'s internal translation state, not a description of bytes in a frame. No register is ever attached to a packet buffer and no packet capture on the wire will ever show you one. Lab 22 demonstrated the difference sharply: a packet crossing a patch port carried `reg0=0xabcd` in the `Final flow:` line while the receiving bridge matched `reg0=0`, because the receiving pipeline genuinely started from zero. Read `Final flow:` as "what translation ended up computing," not as "what the packet is carrying."

With that caveat stated, this is the whole of `load:0x1->NXM_NX_REG0[]`: it records a value that a later table in this same pipeline can test. It is a note the ingress table writes for the policy table to read.

---

## Experiment 2: writing single bits and ranges, the meaning of `[]`

The `[]` in the last experiment meant "the whole 32-bit register." The register is maskable bitwise, so you can also write one bit or a range of bits. This matters enormously in practice, because a single 32-bit register is almost never used to hold one number; it is used to hold many independent one-bit or few-bit flags at once. See the addressing first.

Load two separate single bits, bit 0 and bit 1, and match the combined result. On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flow br-int "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],load:0x1->NXM_NX_REG0[1],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-int "table=10,priority=100,ip,reg0=0x3 actions=output:10"
$ sudo ovs-ofctl dump-flows br-int
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.012s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],load:0x1->NXM_NX_REG0[1],resubmit(,10)
 cookie=0x0, duration=0.005s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0x3 actions=output:10
```

`NXM_NX_REG0[0]` names bit 0 of the register; `NXM_NX_REG0[1]` names bit 1. Each `load:0x1->...[N]` sets that one bit to 1. Setting bit 0 gives the value `0x1`; also setting bit 1 adds `0x2`; together they make `0x3`. Trace it and read the value:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" | grep -E "load:|reg0|Final flow"
    load:0x1->NXM_NX_REG0[0]
    load:0x1->NXM_NX_REG0[1]
10. ip,reg0=0x3, priority 100
Final flow: icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

Two independent single-bit writes produced `reg0=0x3`, and the table 10 rule matching `reg0=0x3` fired. (The command above is piped through `grep` only to show the three relevant lines; the full trace is the same shape as Experiment 1.)

A range wider than one bit works the same way, with the value shifted into position. Load the value `0x5` into bits 4 through 7:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flow br-int "table=0,priority=100,ip,in_port=1 actions=load:0x5->NXM_NX_REG0[4..7],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-int "table=10,priority=100,ip actions=output:10"
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" | grep -E "load:|Final flow"
    load:0x5->NXM_NX_REG0[4..7]
Final flow: icmp,reg0=0x50,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

The value `0x5` written into bits 4 through 7 lands as `0x50`, because bit 4 has place value 16, so `0x5` shifted left by four bits is `0x50`. The range notation `[a..b]` places the value starting at bit `a`. This is the same idea as writing a small field inside a wider register: you name where it goes with the bit range, and the value is positioned there.

So the syntax has three forms you will meet constantly: `NXM_NX_REG0[]` for the whole register, `NXM_NX_REG0[N]` for a single bit `N`, and `NXM_NX_REG0[a..b]` for the bits from `a` to `b` inclusive. The rest of this lab uses the whole-register and single-bit forms, because those are what carry decisions.

---

## Experiment 3: a register as a decision flag carried across tables

The reason to write a register is to carry a decision from the table that makes it to a later table that acts on it, without recomputing the decision. This is exactly the Cisco `qos-group` pattern from the framing. Build the smallest useful version: table 0 records which side a packet arrived from by setting a single flag bit in `reg0`, and a later table reads that bit.

The convention this lab uses throughout is `reg0` bit 0 meaning "this packet entered from the local virtual machine." A packet from the local VM sets the bit; a packet from the tunnel does not. Install a pipeline that stamps that flag, runs the conntrack lookup you know from Lab 18, and, in the policy table, tests the flag. On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1001)
table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
table=20,priority=110,ip,ct_state=+new+trk,reg0=0x1 actions=ct(commit,zone=1001),resubmit(,30)
table=20,priority=100,ip,ct_state=+inv+trk actions=drop
table=20,priority=10,ip actions=drop
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
EOF
$ sudo ovs-ofctl dump-flows br-int
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=10 actions=resubmit(,10)
 cookie=0x0, duration=0.006s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=1001)
 cookie=0x0, duration=0.006s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=0.006s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg0=0x1 actions=ct(commit,zone=1001),resubmit(,30)
 cookie=0x0, duration=0.006s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=0.006s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
 cookie=0x0, duration=0.006s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
 cookie=0x0, duration=0.006s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
```

Notice the structure. Table 0 has two ingress rules. A packet arriving on `in_port=1`, the local VM, runs `load:0x1->NXM_NX_REG0[0]` and sets the flag. A packet arriving on `in_port=10`, the tunnel, resubmits without setting anything, so its `reg0` stays at its initial zero. The policy in table 20, at priority 110, matches `ct_state=+new+trk,reg0=0x1`: a brand new connection that also carries the local-origin flag. That single `reg0=0x1` match is the decision "only local traffic may open a new connection," carried from table 0 to table 20. This is the same job `reg14` did in Lab 19, done here with `reg0`.

One caution about the form of that match, so you do not copy it into a larger pipeline unchanged. Table 0 writes a single bit, `NXM_NX_REG0[0]`, but table 20 tests the whole register for exact equality with `reg0=0x1`. That works here only because bit 0 is the only bit anything ever sets in this experiment. The moment another stage sets a second bit, as Experiment 7 does deliberately, the exact match stops matching and the rule silently stops firing. The robust form for testing one flag is the masked match `reg0=0x1/0x1`, which is what Experiment 8 uses for exactly this reason. Experiment 7 shows the failure mode and the fix.

The next experiment traces a packet through this pipeline and confirms the flag survives the conntrack recirculation, which supplies fresh conntrack fields while restoring ordinary pipeline metadata.

---

## Experiment 4: the register survives the `ct()` recirculation

In Lab 20 you proved, from the `frozen_metadata` structure in the source, that registers, metadata, and the input port are checkpointed across a conntrack recirculation, while the conntrack fields are supplied fresh by the lookup. This experiment shows that for `reg0`, using the pipeline from Experiment 3.

One clarification on the mechanism before reading the output, because the loose description of `ct()` will mislead you later. It is tempting to picture one packet whose `ct_state` is erased and then refilled. The documented model is a fork: a non-committing `ct()` sends a copy of the packet to the connection tracker and reinjects it into the pipeline at the specified table with conntrack metadata now populated, while ordinary pipeline metadata such as the registers is restored from the frozen checkpoint. It is a reinjection with a restored context, not an in-place edit of one packet's fields.

The evidence below comes from `ofproto/trace`, which is a simulator: it walks a hypothetical packet through the pipeline and prints the translation. It shows the logic faithfully and it is not proof that a real packet moved. Experiments 8 and 10 supply live evidence, from flow counters and from the debug log respectively. Trace a new ICMP request from VM-A:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
    resubmit(,10)
10. ct_state=-trk,ip, priority 100
    ct(table=20,zone=1001)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(zone=1001),recirc(0x14)

===============================================================================
recirc(0x14) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0x14,ct_state=new|trk,ct_zone=1001,eth,icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
    thaw
        Resuming from table 20
20. ct_state=+new+trk,ip,reg0=0x1, priority 110
    ct(commit,zone=1001)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,30)
30. ip,dl_dst=00:00:00:00:00:0b, priority 100
    output:10
     -> output to kernel tunnel

Final flow: recirc_id=0x14,eth,icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0x14,ct_state=+new-est+trk,eth,ip,in_port=1,dl_dst=00:00:00:00:00:0b,nw_ecn=0,nw_frag=no
Datapath actions: ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

Read this in two halves, split by the recirculation banner. In the first half the packet enters table 0, sets `reg0` bit 0, reaches table 10, and hits `ct(table=20,zone=1001)`. That specific form, the one naming a continuation table, is what freezes the packet, runs the connection lookup, and resumes the pipeline at a new `recirc_id`, here `0x14`.

Be careful not to generalize that to every spelling of `ct()`, because this same trace disproves it a few lines further down. The `ct(commit,zone=1001)` in table 20 names no continuation table, and it does not produce a second recirculation banner; it appears inline in the datapath actions alongside the tunnel action, all in one pass. So "`ct()` always recirculates" is false. The accurate statement is that `ct(table=N)` freezes and reinjects at table N, while a `ct()` without a table has different continuation behavior, and a committing action has its own semantics again. Whenever this lab discusses freeze and thaw, read it as being about the `ct(table=...)` form specifically. Crucially, look at the `Flow:` line in the second half, the resumed pass. It still reads `reg0=0x1`. The register you set before the recirculation is intact after it. Then in table 20 the resumed packet matches `ct_state=+new+trk,reg0=0x1`, exactly the local-origin-new-connection rule, and is committed and forwarded.

This is the same lesson Lab 20 drew from the source, now visible in the translation: registers are checkpointed across the freeze and thaw, while the conntrack fields are supplied by the lookup on the reinjected copy. That is precisely why a decision made in table 0, before `ct()` ever runs, is still readable in table 20, after the recirculation. The register carries the ingress decision across the one boundary inside the switch where the conntrack fields are replaced.

Note the scope of what was just shown, so it does not get overextended. The register survived a recirculation inside a single pipeline. That is a different boundary from the switch boundary Lab 22 measured with a patch port, and different again from the tunnel boundary Experiment 5 is about to measure. Surviving one of these implies nothing about the others; each has to be measured on its own.

---

## Experiment 5: the register does not cross the tunnel, but the VNI does

Here is the boundary a register cannot cross. Inside one switch, `reg0` survives every table and even the recirculation. But when a packet leaves the switch over the Geneve tunnel, the register is gone, because it is not a header field. The receiving chassis sees the packet with `reg0` back at its initial zero. Prove it with live traffic and counters across the two hosts.

Install a simple reg0-reading forwarder on each chassis. Table 0 sets bit 0 for local-VM traffic (`in_port=1`) and leaves it clear for tunnel traffic (`in_port=10`). Table 10 has two counting rules: one matches `reg0=0x1` and one matches `reg0=0` (a register that is exactly zero). Whichever rule a packet hits, its counter increments, and reading the counters afterward tells you what `reg0` held. Both rules then resubmit to table 20, which forwards by destination MAC. No conntrack here; this experiment is only about the register.

On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,reg0=0x1 actions=resubmit(,20)
table=10,priority=90,ip,reg0=0 actions=resubmit(,20)
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
EOF
```

On Chassis B (the same pipeline, with the output ports mirrored because here the local VM is on `ofport` 1 and the tunnel is `ofport` 10):

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,reg0=0x1 actions=resubmit(,20)
table=10,priority=90,ip,reg0=0 actions=resubmit(,20)
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:1
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:10
EOF
```

Flush the datapath cache on both hosts so the counts start clean. Run this on Chassis A and again on Chassis B, before any traffic:

```bash
$ sudo ovs-appctl dpctl/del-flows
```

Then send two pings from VM-A to VM-B. On Chassis A:

```bash
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
2 packets transmitted, 2 received, 0% packet loss, time 1002ms
rtt min/avg/max/mdev = 0.352/0.726/1.100/0.374 ms
```

Before reading any counter, synchronize the statistics on **both** hosts. OpenFlow rule counters are updated asynchronously: the cache-miss packet is credited during translation, while cached packets increment datapath counters that revalidator threads later attribute back to the rules that participated in translation. A dump taken immediately after traffic can therefore be stale. Lab 22's Experiment 4 demonstrates this directly, with the same rules reading 1 and then 2. Run this on each chassis:

```bash
$ sudo ovs-appctl revalidator/wait
```

Now read the table 10 counters on each host. On Chassis A:

```bash
$ sudo ovs-ofctl dump-flows br-int | grep "table=10"
 cookie=0x0, duration=1.548s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=100,ip,reg0=0x1 actions=resubmit(,20)
 cookie=0x0, duration=1.548s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=90,ip,reg0=0 actions=resubmit(,20)
```

On Chassis B:

```bash
$ sudo ovs-ofctl dump-flows br-int | grep "table=10"
 cookie=0x0, duration=1.541s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=100,ip,reg0=0x1 actions=resubmit(,20)
 cookie=0x0, duration=1.541s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=90,ip,reg0=0 actions=resubmit(,20)
```

This is the whole proof, and it is worth reading slowly. Two echo requests left VM-A, and two echo replies came back from VM-B, so each host handled two packets in each direction.

On Chassis A, the `reg0=0x1` rule counted 2 and the `reg0=0` rule counted 2. The two that matched `reg0=0x1` are VM-A's two echo requests: they entered on `in_port=1`, the local VM, so table 0 set the flag. The two that matched `reg0=0` are the two echo replies coming back from VM-B: they entered on `in_port=10`, the tunnel, so the flag was never set and the register read zero.

Now Chassis B tells the decisive half. There too the `reg0=0x1` rule counted 2 and the `reg0=0` rule counted 2. The two that matched `reg0=0x1` are VM-B's two replies, which entered on its local `in_port=1`. But the two that matched `reg0=0` are VM-A's two echo requests, arriving from the tunnel. Those are the exact same packets that, one moment earlier on Chassis A, carried `reg0=0x1`. Chassis A set the flag on them, then encapsulated and sent them. They arrived at Chassis B with `reg0=0`. The register did not cross.

Contrast that with what did cross. Look at the datapath megaflow that Chassis B built for the packet arriving from the tunnel:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | grep "in_port(genev_sys_6081)"
ufid:32f5fc26-4097-48f1-a921-f6cd81e00eaf, recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:b-br
```

The key of this flow contains `tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,...)`. The VNI, `tun_id=0x2a`, is present, because it is a real field in the Geneve header that physically crossed the wire, exactly as you saw it in the Lab 21 `tcpdump`. The value 42 that Chassis A put into the tunnel came across. There is no `reg0` anywhere in this key, and that absence is the point of the next two experiments. Header fields cross; registers do not.

The one-sentence summary a student should carry away: to make a decision travel to the far chassis, you must write it into a field that is genuinely serialized, which in this lab's configuration means the VNI, and which in a real design more often means a mapped Geneve TLV option because a fixed VNI cannot vary per packet. A register is switch-local scratch, so each chassis that wants a register value must compute it itself.

---

## Experiment 6: why, in the source

The live behavior has a clean explanation in the code, and seeing it removes any sense that "the register vanished" is mysterious. Two structures decide what survives what.

Inside a single switch, when `ct()` freezes a packet to recirculate, OVS checkpoints a bundle of fields so it can restore them when the pipeline thaws. That bundle is `struct frozen_metadata`, and it explicitly includes the registers, at `ofproto/ofproto-dpif-rid.h:109`:

```c
    uint64_t regs[FLOW_N_XREGS];  /* Registers. */
```

That declaration is easy to misread, and the wrong reading is instructive. It is tempting to say OVS "packs the sixteen registers into eight `xreg` slots," as though a semantic conversion happened. It does not. The array is declared with `FLOW_N_XREGS` 64-bit elements purely because that reserves the same total number of bytes as sixteen 32-bit registers, and the checkpoint is then filled and drained by raw byte copies, at `ofproto/ofproto-dpif-rid.h:127` and `:139`:

```c
    memcpy(md->regs, flow->regs, sizeof md->regs);
```

```c
    memcpy(flow->regs, md->regs, sizeof flow->regs);
```

No `flow_get_xreg` or `flow_set_xreg` accessor is involved, so no `reg`-to-`xreg` conversion takes place. The distinction is not academic: an `xreg` is defined as the high half being the lower-numbered register, so `xreg0` is `(reg0 << 32) | reg1`. A raw copy on a little-endian host puts `(reg1 << 32) | reg0` in `md->regs[0]`, the two halves the other way round. The bytes round-trip perfectly, which is all the checkpoint needs, but you must not read an element of this array as though it were an `xreg`. Treat it as opaque size-compatible storage.

Because the registers are in this checkpoint, their values survive the recirculation, which is what Experiment 4 showed: `reg0=0x1` was still present in the resumed pass.

Crossing the tunnel is governed by a completely different piece of code, and the registers are not in it. When OVS composes the datapath action that sets the tunnel headers, it writes the tunnel key attributes, and the identifier it writes is the tunnel id, at `lib/odp-util.c:3169`:

```c
        nl_msg_put_be64(a, OVS_TUNNEL_KEY_ATTR_ID, tun_key->tun_id);
```

Two cautions about reading that line. It is the userspace-to-datapath representation, a Netlink attribute telling the datapath what tunnel key to use; it is not itself the code that lays bytes into a Geneve header. And `tun_id` is a generic 64-bit field in OVS, while the Geneve VNI is 24 bits, so the tunnel implementation maps the relevant low bits rather than copying all 64.

What the line does establish is the shape of the interface: the tunnel key attributes are how a value reaches the wire, and the surrounding function writes tunnel id, underlay addresses, ToS, TTL, and flags. Read the whole of `tun_key_to_attr()` and you will find no attribute that carries a register, because there is none to carry. This is the difference, stated in code: registers live in the frozen-metadata checkpoint that is restored within one switch, and the tunnel action serializes tunnel key fields onto the wire.

Now the part that is easy to state too strongly. The correct conclusion is that a register is not *automatically* serialized, and that a plain `key=`-only Geneve port such as this testbed's carries no register content whatsoever. It is not that OVS lacks any means to move a value between chassis. The Geneve header can carry type-length-value option fields, and OVS exposes those to the pipeline as mapped `tun_metadata` fields, declared alongside the registers in `include/openvswitch/meta-flow.h:617`:

```c
    MFF_TUN_METADATA0,
```

There are sixty-four of them. A pipeline that maps a TLV option and copies register content into it is putting that content on the wire deliberately, and the far side can read it back out. That is a different thing from a register crossing on its own, which never happens.

This is precisely what a system like OVN does, and it does both halves rather than one. It recomputes chassis-local decisions, such as conntrack zone selection and local-origin flags, freshly on each chassis, for the same reason you are measuring here. And for the metadata that genuinely must survive the hop, it serializes explicitly: the logical datapath in the VNI, and logical ingress and egress port identifiers in a Geneve TLV option. When you build only a plain `key=` Geneve port, as in this lab, no register or tunnel option is serialized beyond that fixed VNI, and the far side always starts from `reg0=0`.

The OVN details here are architectural background rather than something this lab measured. Exact field and option assignments are specific to an OVN version, and no OVN is installed on this testbed, so treat the paragraph above as context to recognize later, not as a verified claim about any particular OVN release.

One more limit of this testbed worth naming. The Geneve port here is configured `options:key=42`, a fixed value, so every packet crosses with the same VNI. The VNI demonstrates that a wire-visible field persists across the tunnel while a register does not, and that is all it demonstrates. A fixed VNI cannot carry a per-packet decision such as "this is web traffic," and in real designs the VNI identifies the overlay datapath rather than transporting flags. Carrying per-packet state is what the TLV options above are for.

---

## Experiment 7: many flags in one register

A 32-bit register is rarely one number. It is usually a row of independent one-bit flags, each set by whichever stage learns that fact and read by whichever stage needs it. Production controllers use registers this way, carrying decisions such as "this connection must be committed" or "this needs network address translation" from the logical stage that decides them to the stage that acts on them. (Which specific register and which specific bit carries which meaning is a property of a particular controller at a particular version, not a fixed part of OVS. Do not memorize a bit assignment from any document, including this one, as though it were an API.) Build a small version with two independent flags: bit 0 for local origin, as before, and bit 1 for "this is web traffic," meaning TCP to port 80.

On Chassis A:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,5)
table=0,priority=100,ip,in_port=10 actions=resubmit(,5)
table=5,priority=100,tcp,tp_dst=80 actions=load:0x1->NXM_NX_REG0[1],resubmit(,10)
table=5,priority=90,ip actions=resubmit(,10)
table=10,priority=100,ip,reg0=0x2/0x2 actions=resubmit(,20)
table=10,priority=90,ip actions=resubmit(,20)
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
table=20,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
EOF
```

Table 0 sets bit 0 for local traffic. Table 5 adds bit 1 only for TCP destined to port 80. Table 10 tests bit 1 alone with the match `reg0=0x2/0x2`, and this match syntax is the important new detail. It is a value and a mask, written `value/mask`: the mask `0x2` says "look only at bit 1," and the value `0x2` says "and it must be set." All other bits, including the local-origin bit 0, are ignored by this match. So `reg0=0x2/0x2` means "is the web-traffic flag set, regardless of anything else." This is the same `value/mask` notation you read in the datapath dumps later in this lab.

Do not carry a Cisco ACL wildcard mask across to this notation, because the polarity is **inverted**:

| Mask system | Bit value 1 means | Bit value 0 means |
|---|---|---|
| OVS or OXM match mask | Compare this bit | Ignore this bit |
| Cisco ACL wildcard mask | Ignore this bit | Compare this bit |

In OVS, mask `0x2` examines bit 1, as documented at `lib/meta-flow.xml:742-756`. A Cisco wildcard mask would need a `0` in that position to examine it. Both notations select which bits are significant, but they express it with opposite conventions, and the closer Cisco analogue to an OVS match mask is a subnet mask rather than a wildcard mask.

Trace a local TCP packet to port 80. Both flags should be set, and the bit-1 test should fire:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,tcp,nw_src=10.0.0.10,nw_dst=10.0.0.20,tcp_dst=80" | grep -E "load:|[0-9]+\. |reg0|Final flow"
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
 5. tcp,tp_dst=80, priority 100
    load:0x1->NXM_NX_REG0[1]
10. ip,reg0=0x2/0x2, priority 100
20. ip,dl_dst=00:00:00:00:00:0b, priority 100
Final flow: tcp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=0,tp_dst=80,tcp_flags=0
```

Both bits were set, so the `Final flow` shows `reg0=0x3`, and the priority-100 rule matching `reg0=0x2/0x2` fired in table 10. Now trace a local ICMP packet, which is not web traffic, so bit 1 stays clear:

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" | grep -E "load:|[0-9]+\. |reg0|Final flow"
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
 5. ip, priority 90
10. ip, priority 90
20. ip,dl_dst=00:00:00:00:00:0b, priority 100
Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

The ICMP packet set only bit 0, so `reg0=0x1`, and in table 5 it fell through to the priority-90 catch-all instead of the TCP-80 rule. In table 10 the `reg0=0x2/0x2` test did not match (bit 1 is clear), so the packet fell to the priority-90 catch-all there too. One register carried two unrelated facts about the packet, each set independently and each testable independently with a masked match. This is the idiom that lets a real pipeline carry a dozen decisions in a single field.

---

## Experiment 8: the register drives the distributed firewall

Now put `reg0` to work as the policy carrier in the distributed stateful firewall you built in Lab 21, but this time expressing the "which side opened the connection" decision as a `reg0` bit instead of a `reg14` match. This ties the register directly to the connection-tracking arc and shows why the register must be recomputed per chassis.

The policy is the same asymmetry as Lab 21. VM-A is a client and may open connections; VM-B is a server that additionally accepts inbound ICMP from the tunnel. Each chassis commits into its own conntrack zone: 1001 on Chassis A, 2001 on Chassis B. The discriminator in the policy table is now `reg0`: bit 0 set means "opened by my local VM," bit 0 clear means "arrived from the tunnel." Because the register does not cross the tunnel, each chassis stamps this bit itself for the traffic it sees locally, which is exactly the correct behavior.

Install the Chassis A pipeline, committing new connections only when they carry the local-origin bit:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1001)
table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
table=20,priority=110,ip,ct_state=+new+trk,reg0=0x1/0x1 actions=ct(commit,zone=1001),resubmit(,30)
table=20,priority=100,ip,ct_state=+inv+trk actions=drop
table=20,priority=10,ip actions=drop
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
EOF
```

Install the Chassis B pipeline. It commits local-origin new connections (`reg0=0x1/0x1`) and, additionally, accepts new inbound ICMP that arrived from the tunnel (`reg0=0/0x1`, meaning bit 0 is clear), which is the server's security-group opening:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=resubmit(,10)
table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=2001)
table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
table=20,priority=115,icmp,ct_state=+new+trk,reg0=0/0x1 actions=ct(commit,zone=2001),resubmit(,30)
table=20,priority=110,ip,ct_state=+new+trk,reg0=0x1/0x1 actions=ct(commit,zone=2001),resubmit(,30)
table=20,priority=100,ip,ct_state=+inv+trk actions=drop
table=20,priority=10,ip actions=drop
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:1
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:10
EOF
```

The two matches `reg0=0x1/0x1` and `reg0=0/0x1` are the bit-0 test in its two forms: mask `0x1` looks only at bit 0, and the value is either `0x1` (set, local origin) or `0` (clear, from the tunnel). Note that this experiment uses the masked form rather than the exact `reg0=0x1` of Experiment 3, for the reason Experiment 7 demonstrated: bit 1 may also be set, and an exact match would stop firing.

Prepare a clean starting state before the decisive test, because two kinds of leftover state would silently change the result. Datapath flows translated from the previous experiment's pipeline can still execute even though you have replaced the OpenFlow rules, and conntrack entries from earlier pings would make a "new" connection look established. Clear both, per chassis.

On Chassis A:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=1001
```

On Chassis B:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=2001
```

Flush only the zone each chassis actually uses. An unqualified `dpctl/flush-conntrack` deletes every OVS conntrack zone on the host, which on a machine running anything else would destroy unrelated connection state.

Now run the decisive test: VM-A pings VM-B, which should pass, and VM-B pings VM-A, which should fail.

On Chassis A:

```bash
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
2 packets transmitted, 2 received, 0% packet loss, time 1002ms
rtt min/avg/max/mdev = 0.918/1.351/1.784/0.433 ms
```

On Chassis B:

```bash
$ sudo ip netns exec ns-b ping -c2 -W1 10.0.0.10
2 packets transmitted, 0 received, 100% packet loss, time 1005ms
```

A to B passes; B to A fails completely. Synchronize the statistics on both chassis before reading any counter, for the reason given in Experiment 5:

```bash
$ sudo ovs-appctl revalidator/wait
```

Read the policy counters to see why. On Chassis A:

```bash
$ sudo ovs-ofctl dump-flows br-int | grep "table=20\|table=10"
 cookie=0x0, duration=3.561s, table=10, n_packets=6, n_bytes=588, idle_age=1, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=1001)
 cookie=0x0, duration=3.561s, table=20, n_packets=3, n_bytes=294, idle_age=2, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=3.561s, table=20, n_packets=1, n_bytes=98, idle_age=3, priority=110,ct_state=+new+trk,ip,reg0=0x1/0x1 actions=ct(commit,zone=1001),resubmit(,30)
 cookie=0x0, duration=3.561s, table=20, n_packets=0, n_bytes=0, idle_age=3, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=3.561s, table=20, n_packets=2, n_bytes=196, idle_age=1, priority=10,ip actions=drop
```

On Chassis B:

```bash
$ sudo ovs-ofctl dump-flows br-int | grep "table=20\|table=10"
 cookie=0x0, duration=3.554s, table=10, n_packets=6, n_bytes=588, idle_age=1, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=2001)
 cookie=0x0, duration=3.554s, table=20, n_packets=3, n_bytes=294, idle_age=2, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=3.553s, table=20, n_packets=1, n_bytes=98, idle_age=3, priority=115,ct_state=+new+trk,icmp,reg0=0/0x1 actions=ct(commit,zone=2001),resubmit(,30)
 cookie=0x0, duration=3.553s, table=20, n_packets=2, n_bytes=196, idle_age=1, priority=110,ct_state=+new+trk,ip,reg0=0x1/0x1 actions=ct(commit,zone=2001),resubmit(,30)
 cookie=0x0, duration=3.553s, table=20, n_packets=0, n_bytes=0, idle_age=3, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=3.553s, table=20, n_packets=0, n_bytes=0, idle_age=3, priority=10,ip actions=drop
```

Each host looked up six packets in table 10. Trace the decisions.

On Chassis A, the local-origin commit rule (`reg0=0x1/0x1`) fired once: VM-A's first echo request, new and local, was committed into zone 1001. The established rule fired three times: VM-A's second request and both of VM-B's replies, all belonging to the now-committed connection. The default drop fired twice, and those two packets are the heart of the firewall. They are VM-B's two unsolicited echo requests, which arrived at Chassis A from the tunnel carrying `reg0=0` (the register did not cross, so Chassis A did not see them as local). Chassis A has no rule that commits a new connection arriving from the tunnel, so they fell to the default drop. That is why VM-B's ping got no reply.

On Chassis B, the inbound-ICMP rule (`reg0=0/0x1`) fired once: VM-A's first request, arriving from the tunnel with `reg0=0`, matched the server's opening and was committed into zone 2001. The local-origin rule (`reg0=0x1/0x1`) fired twice: VM-B's two outbound echo requests, both stamped local by Chassis B and both committed. (Both read as new rather than one new and one established because, receiving no reply from Chassis A, connection tracking never saw the return packet that would promote the flow to established; each request wrote into the same single zone-2001 entry.) The established rule fired three times, for VM-A's second request from the tunnel and VM-B's two replies to VM-A.

Confirm the connection tables directly. On Chassis A, zone 1001:

```bash
$ sudo ovs-appctl dpctl/dump-conntrack | grep zone=1001
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=23061,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=23061,type=0,code=0),zone=1001
```

On Chassis B, zone 2001:

```bash
$ sudo ovs-appctl dpctl/dump-conntrack | grep zone=2001
icmp,orig=(src=10.0.0.20,dst=10.0.0.10,id=32443,type=8,code=0),reply=(src=10.0.0.10,dst=10.0.0.20,id=32443,type=0,code=0),zone=2001
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=23061,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=23061,type=0,code=0),zone=2001
```

Zone 1001 on Chassis A holds exactly one entry, the connection VM-A opened (identifier 23061). VM-B's unsolicited attempt (identifier 32443) is absent from Chassis A, because Chassis A dropped it before commit. That absence is the firewall. Zone 2001 on Chassis B holds two entries: the connection from VM-A (23061, committed by the inbound-ICMP rule) and VM-B's own outbound attempt (32443, committed locally but killed at Chassis A).

The teaching point that makes this lab cohere: the very same packet is "local origin" on the chassis that sourced it and "from the tunnel" on the chassis that received it, because `reg0` is recomputed on each host and does not carry the sending host's opinion across the wire. VM-A's request has `reg0=0x1` on Chassis A and `reg0=0` on Chassis B. The register being switch-local is not an obstacle to the distributed firewall; it is what makes each chassis enforce its own view of who is local, which is precisely the policy you want.

---

## Experiment 9: registers are not direct ODP key fields in OVS 2.17.9

The register lives in `ovs-vswitchd`, the userspace daemon that runs the OpenFlow pipeline. In the Linux kernel datapath used here, registers are not datapath key fields at all. When the daemon finishes translating a packet, the register has already done its job of steering the packet through the tables, and what gets installed into the kernel is the resulting set of concrete field dependencies, not the register.

Establish that from the datapath's own schema first, because the grep below cannot establish it. The set of things a Linux datapath flow key can contain is a fixed enumeration, `enum ovs_key_attr`, declared in the kernel UAPI header carried in the OVS tree at `datapath/linux/compat/include/linux/openvswitch.h:358`:

```c
enum ovs_key_attr {
	OVS_KEY_ATTR_UNSPEC,
	OVS_KEY_ATTR_ENCAP,	/* Nested set of encapsulated attributes. */
	OVS_KEY_ATTR_PRIORITY,  /* u32 skb->priority */
	OVS_KEY_ATTR_IN_PORT,   /* u32 OVS dp port number */
	OVS_KEY_ATTR_ETHERNET,  /* struct ovs_key_ethernet */
	OVS_KEY_ATTR_VLAN,	/* be16 VLAN TCI */
	OVS_KEY_ATTR_ETHERTYPE,	/* be16 Ethernet type */
	OVS_KEY_ATTR_IPV4,      /* struct ovs_key_ipv4 */
	OVS_KEY_ATTR_IPV6,      /* struct ovs_key_ipv6 */
	OVS_KEY_ATTR_TCP,       /* struct ovs_key_tcp */
	OVS_KEY_ATTR_UDP,       /* struct ovs_key_udp */
	OVS_KEY_ATTR_ICMP,      /* struct ovs_key_icmp */
	OVS_KEY_ATTR_ICMPV6,    /* struct ovs_key_icmpv6 */
	OVS_KEY_ATTR_ARP,       /* struct ovs_key_arp */
	OVS_KEY_ATTR_ND,        /* struct ovs_key_nd */
	OVS_KEY_ATTR_SKB_MARK,  /* u32 skb mark */
	OVS_KEY_ATTR_TUNNEL,    /* Nested set of ovs_tunnel attributes */
	OVS_KEY_ATTR_SCTP,      /* struct ovs_key_sctp */
	OVS_KEY_ATTR_TCP_FLAGS,	/* be16 TCP flags. */
	OVS_KEY_ATTR_DP_HASH,   /* u32 hash value. Value 0 indicates the hash
				   is not computed by the datapath. */
	OVS_KEY_ATTR_RECIRC_ID, /* u32 recirc id */
	OVS_KEY_ATTR_MPLS,      /* array of struct ovs_key_mpls.
				 * The implementation may restrict
				 * the accepted length of the array. */
	OVS_KEY_ATTR_CT_STATE,	/* u32 bitmask of OVS_CS_F_* */
	OVS_KEY_ATTR_CT_ZONE,	/* u16 connection tracking zone. */
	OVS_KEY_ATTR_CT_MARK,	/* u32 connection tracking mark */
	OVS_KEY_ATTR_CT_LABELS,	/* 16-octet connection tracking labels */
	OVS_KEY_ATTR_CT_ORIG_TUPLE_IPV4,   /* struct ovs_key_ct_tuple_ipv4 */
	OVS_KEY_ATTR_CT_ORIG_TUPLE_IPV6,   /* struct ovs_key_ct_tuple_ipv6 */
	OVS_KEY_ATTR_NSH,       /* Nested set of ovs_nsh_key_* */

#ifdef __KERNEL__
	/* Only used within kernel data path. */
	OVS_KEY_ATTR_TUNNEL_INFO,  /* struct ovs_tunnel_info */
#endif

#ifndef __KERNEL__
	/* Only used within userspace data path. */
	OVS_KEY_ATTR_PACKET_TYPE,  /* be32 packet type */
	OVS_KEY_ATTR_ND_EXTENSIONS, /* struct ovs_key_nd_extensions */
#endif

	__OVS_KEY_ATTR_MAX
};
```

That is the enumeration in full, closing brace included, because the argument being made here depends on the list being complete. There is an attribute for the input port, for conntrack state, zone, mark and labels, for the tunnel, for the recirculation id, for the skb mark. There is no attribute for a register anywhere in it.

Two of those blocks are worth noticing. The `__KERNEL__` and `!__KERNEL__` sections show that the kernel datapath and the userspace datapath each add a couple of attributes the other does not use, which is a reminder that "datapath" is not a synonym for "kernel." And `OVS_KEY_ATTR_RECIRC_ID` is the attribute that carries a recirculation identifier, which matters in a moment.

State the conclusion with its version attached: OVS 2.17.9 defines no numbered-register attribute in this key schema. That is a fact about this release's datapath interface, not a law of nature. The enumeration is an extensible ABI, ending in `__OVS_KEY_ATTR_MAX` precisely so that new attributes can be appended, so "there is no room for one" would overstate it.

That is the actual proof, and it is a structural one. The command below is corroboration that the running system behaves the way the schema says, and nothing more. Be honest with yourself about what a grep can show here: the datapath dump formatter has no register field to print, so searching its output for `reg0` could not have found one even if registers did cross into the kernel. A negative result from a tool that cannot express the positive result is weak evidence on its own. It is worth running because it confirms the schema and the running daemon agree, not because it independently establishes anything.

With the Experiment 8 pipeline still in place, clear the cache on both chassis so the flows you inspect were installed by this test rather than an earlier one. On Chassis A and again on Chassis B:

```bash
$ sudo ovs-appctl dpctl/del-flows
```

Generate one packet. On Chassis A:

```bash
$ sudo ip netns exec ns-a ping -c 1 -W 1 10.0.0.20
```

Synchronize on both chassis:

```bash
$ sudo ovs-appctl revalidator/wait
```

Then dump the Chassis B datapath flows and search for the string `reg0`:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | grep "eth_type(0x0800)" > /tmp/lab23_keys.txt
$ grep -c "reg0" /tmp/lab23_keys.txt || true
0
```

The `|| true` is there because `grep -c` prints `0` and then exits with status 1 when it finds no match. The zero is the result you want, but in a script running under `set -e` that exit status would abort the run, which is a confusing way to fail on a successful outcome.

Zero. Not one of the installed datapath flows mentions `reg0` in its key. The registers that drove the entire policy decision in the pipeline have vanished from the kernel-level result. What remains are the packet fields that the register-reading rules caused the pipeline to depend on: the input port, the connection-tracking state, the connection zone, the MAC and IP fields, and, for tunnel traffic, the tunnel key. Look at the tunnel-ingress flow again to see what the kernel does keep:

```bash
$ grep "in_port(genev_sys_6081)" /tmp/lab23_keys.txt | head -1
ufid:32f5fc26-4097-48f1-a921-f6cd81e00eaf, recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:b-br
```

The key holds `tunnel(tun_id=0x2a,...)`, the real header field that crossed the wire, and `in_port(genev_sys_6081)`, the Geneve device the decapsulated packet arrived on. Every attribute in it comes from the `OVS_KEY_ATTR_*` enumeration above, and none of them is a register.

State the conclusion carefully, because there is a stronger version of it that is not true.

What is true: in this Linux kernel datapath, a register is not a datapath key field. `ovs-vswitchd` resolves the register's effects during OpenFlow translation, and the flow it installs contains the concrete packet fields that the register-reading rules caused the pipeline to depend on, plus the actions, plus any `recirc_id` needed. That is why the register drove the entire policy decision and still appears nowhere in the key.

What is not true is the tempting generalization that a register is therefore "a userspace-only thing" by definition. Register semantics are defined by OpenFlow, not by any one datapath. OVS also ships a userspace datapath, which makes "userspace versus kernel" a poor synonym for "OpenFlow versus datapath." And the datapath is not entirely uninformed about pipeline state: `OVS_KEY_ATTR_RECIRC_ID` appears in that enumeration, and for the conntrack continuation demonstrated in Experiment 4, a nonzero `recirc_id` selects frozen context which, as Experiment 6 showed, contains the register bank. The datapath does not see the register, but its execution after that recirculation is bound to the frozen context the register lives in. Scope that to the continuation shown here rather than to every `recirc_id`: OVS uses recirculation for other purposes too, so a nonzero value does not by itself imply a conntrack freeze.

So the accurate summary is about this implementation rather than about the nature of registers: for the Linux kernel datapath, registers are absent from the flow key, and their influence arrives instead as the concrete fields, actions, and recirculation identifiers the daemon computed.

---

## Experiment 10: the slow path across two hosts, in the debug log

Finally, watch the megaflow installs happen in real time on both hosts, and confirm one more time that `reg0` never appears in an installed key. The debug lens is already on. Mark each host's log length, flush, send one ping from VM-A, and pull the install lines. First record the marks. On Chassis B:

```bash
$ sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}'
78163
```

On Chassis A:

```bash
$ sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}'
24903
```

Now clear both kinds of leftover state and generate exactly one packet, so every `put[create]` line that appears after your mark belongs to this test.

On Chassis A:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=1001
```

On Chassis B:

```bash
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl dpctl/flush-conntrack zone=2001
```

Then, on Chassis A only:

```bash
$ sudo ip netns exec ns-a ping -c 1 -W 1 10.0.0.20
```

Now read the installs on each host, filtered to the `put[create]` lines that mark the birth of a megaflow. Two warnings about this command before you run it. The `sed` trims the trailing `actions:` field only to keep each line readable, and the match key that this experiment is about is shown in full; but that trimming is also why the zone discussion further down cannot use these lines as commit evidence, so keep an untrimmed copy if you care about the actions. And the `wc -l` marking technique assumes the log file was not rotated or truncated between the mark and the read, which would make the line number meaningless; on a busy host, confirm the file's inode is unchanged, and expect unrelated background traffic to add lines you must filter out by test MAC or IP.

On Chassis A, using the mark 24903:

```bash
$ sudo awk -v n=24903 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' | sed -E 's/(actions:.*)//'
2026-07-20T01:05:58.338Z|00009|dpif(handler15)|DBG|system@ovs-system: put[create] ufid:469d32a9-05d1-48f8-8f6d-5467b1c3a94c recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), 
2026-07-20T01:05:58.338Z|00024|dpif(handler17)|DBG|system@ovs-system: put[create] ufid:143b06f4-df14-4f48-9059-e982993bbc0b recirc_id(0x17),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0x3,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), 
2026-07-20T01:05:58.339Z|00007|dpif(handler16)|DBG|system@ovs-system: put[create] ufid:06bb7fc2-fa63-46f4-9b1c-b89b78843ab8 recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=64/0,tp_src=5294/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), 
2026-07-20T01:05:58.339Z|00027|dpif(handler17)|DBG|system@ovs-system: put[create] ufid:6df40634-b843-415e-a59f-bd2930022353 recirc_id(0x18),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=64/0,tp_src=5294/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), 
```

On Chassis B, using the mark 78163:

```bash
$ sudo awk -v n=78163 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' | sed -E 's/(actions:.*)//'
2026-07-20T01:05:58.344Z|00028|dpif(handler41)|DBG|system@ovs-system: put[create] ufid:32f5fc26-4097-48f1-a921-f6cd81e00eaf recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=64/0,tp_src=13584/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), 
2026-07-20T01:05:58.345Z|00015|dpif(handler38)|DBG|system@ovs-system: put[create] ufid:6d4b7dfe-7388-4fab-9aaa-180e27898f1a recirc_id(0x20),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=64/0,tp_src=13584/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), 
2026-07-20T01:05:58.345Z|00031|dpif(handler41)|DBG|system@ovs-system: put[create] ufid:53503a67-4c2b-4032-811c-690c6b51f0ce recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), 
2026-07-20T01:05:58.345Z|00018|dpif(handler38)|DBG|system@ovs-system: put[create] ufid:46e8c5a4-a0d0-4ef5-b647-759f21b431b3 recirc_id(0x21),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0x3,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), 
```

Each host installs the flows for the traffic it handles, and the two logs together narrate the full journey.

Start by decoding the ports, because the whole story is which direction each line describes and the log gives you only datapath numbers. On both chassis, `in_port(2)` is the local veth, which is OpenFlow port 1, `a-br` on Chassis A and `b-br` on Chassis B; `in_port(3)` is the tunnel, which is OpenFlow port 10, `gnv0`, appearing in the datapath as the shared `genev_sys_6081` device. So a line with `in_port(2)` is traffic from the local namespace, and a line with `in_port(3)` is traffic that arrived from the other chassis. Confirm this mapping on your own hosts with `sudo ovs-appctl dpif/show` rather than assuming 2 and 3, since the datapath assigns those numbers itself.

Next, the pairs. Each direction produces two installs: one with `recirc_id(0)`, the first pass, and one with a nonzero `recirc_id`, the resumed pass after `ct(table=20)` froze and reinjected the packet. The nonzero values here are `0x17`, `0x18`, `0x20` and `0x21`, and they are allocated at runtime; do not read them as stable identifiers. The invariant to learn is only the contrast between zero for a first pass and nonzero for a resumed one. Note also that a nonzero `recirc_id` in general means "this execution is bound to saved context," and conntrack continuation is one use of recirculation among several, not the only one.

Chassis A's resumed pass carries `ct_zone(0x3e9/0)` and Chassis B's carries `ct_zone(0x7d1/0)`; `0x3e9` is 1001 and `0x7d1` is 2001. Both hosts carry `tunnel(tun_id=0x2a,...)` on the flows that touch the wire, the VNI that crossed.

Everything else in these lines that looks like an identifier is per-run: the timestamps, the sequence numbers, the `handler` thread names, every `ufid`, and the tunnel's `tp_src` (the outer UDP source port, here 5294 and 13584, which OVS derives per flow for load balancing). Expect all of them to differ on your machine.

One thing these lines do **not** show, because of the trimming, is the outbound tunnel action. Tunnel attributes appearing inside a *key*, as in `tunnel(tun_id=0x2a,src=...,dst=...)`, describe metadata attached to a packet that arrived from a tunnel and was decapsulated. That is ingress information. The action that *builds* an outgoing tunnel packet appears as `set(tunnel(...))` in the actions field, which the `sed` removed. Do not read an ingress tunnel key as evidence of the send path; they are opposite directions.

Before drawing a conclusion from those zone numbers, learn to read the notation, because it is about to contradict the obvious reading. Every field in a datapath key is printed as `value/mask`, and the mask is what decides whether the value matters:

| Printed form | How to read it |
|---|---|
| `ipv4(src=10.0.0.10/0.0.0.0)` | the packet's source was 10.0.0.10, but the all-zero mask means this cached entry does not match on source at all |
| `ct_state(0x21/0x23)` | only the state bits selected by mask `0x23` are significant to the match |
| `ct_zone(0x3e9/0)` | the packet's zone value was 1001, but mask `0` means this entry does not match on zone |

So `ct_zone(0x3e9/0)` does **not** prove that the packet was committed into zone 1001. It shows the value the resumed packet happened to carry, while telling you explicitly that the cached flow ignores it. Worse, a commit is an **action**, and the log command above deliberately strips every `actions:` field for readability, so the one piece of evidence that could establish the commit zone was removed from the output.

Two ways to get real evidence for the commit zone. Re-run the log capture without the `sed` that strips actions, and read the `ct(commit,zone=...)` in the action list. Or use the independent evidence this lab already collected in Experiment 8: `dpctl/dump-conntrack | grep zone=1001` on Chassis A and `zone=2001` on Chassis B showed the stored entries directly. The conntrack dump is the cleaner proof, because it reports what the subsystem actually stored rather than what a cache key happened to carry.

Read the zone numbers in these keys, then, as corroboration that the two chassis are operating in different zones, not as proof of where either committed.

Now confirm the register's absence one last time, on each host:

```bash
$ sudo awk -v n=24903 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' | grep -c reg0
0
```

```bash
$ sudo awk -v n=78163 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep 'put\[create\]' | grep -c reg0
0
```

Zero on both. The `reg0=0x1/0x1` and `reg0=0/0x1` matches that decided the entire firewall policy are nowhere in the installed keys. They did their work during translation, selecting which rules matched, and then resolved into the concrete fields and actions you see in these keys. The register is real, powerful, and local to one pipeline traversal of one switch: by the time the datapath caches the result, the decision has been compiled into packet-field dependencies and concrete actions, and the register itself is not part of the cached key.

Say that as "OpenFlow translation state versus datapath representation," not as "userspace versus kernel," for the reason given above: the userspace `dpif-netdev` datapath consumes the same ODP-style keys and actions, so the boundary is not where the code runs.

---

## Teardown

Honor the single-topology rule and dismantle the experiment on both chassis before starting anything else. Teardown here is the inverse of setup, and it has one part that is easy to forget: the debug lens you raised at the start is runtime state that nothing else puts back, so restoring it is part of the job rather than an optional courtesy.

On Chassis A:

```bash
$ sudo ovs-vsctl --if-exists del-br br-int
$ sudo ip netns del ns-a
$ sudo ovs-appctl dpctl/flush-conntrack zone=1001
$ sudo ovs-appctl vlog/set ofproto_dpif_upcall:file:info
$ sudo ovs-appctl vlog/set ofproto_dpif_xlate:file:info
$ sudo ovs-appctl vlog/set dpif:file:info
$ sudo ovs-appctl vlog/enable-rate-limit dpif
$ sudo rm -f /tmp/lab23_keys.txt
```

On Chassis B:

```bash
$ sudo ovs-vsctl --if-exists del-br br-int
$ sudo ip netns del ns-b
$ sudo ovs-appctl dpctl/flush-conntrack zone=2001
$ sudo ovs-appctl vlog/set ofproto_dpif_upcall:file:info
$ sudo ovs-appctl vlog/set ofproto_dpif_xlate:file:info
$ sudo ovs-appctl vlog/set dpif:file:info
$ sudo ovs-appctl vlog/enable-rate-limit dpif
$ sudo rm -f /tmp/lab23_keys.txt
```

Four notes on those commands.

The conntrack flush names a zone on each host, `zone=1001` on A and `zone=2001` on B. An unqualified `dpctl/flush-conntrack` would delete every OVS conntrack zone on the machine, including any belonging to something you did not build. Use the specific zone even on a dedicated testbed, so the habit survives contact with a shared one.

The `vlog/set ... file:info` and `vlog/enable-rate-limit dpif` commands undo the debug lens from the start of the lab. `info` is the level these modules had before you changed them on this testbed; if your host started somewhere else, restore whatever `vlog/list` showed you at the beginning rather than assuming `info`.

There is no `ip link del a-br` here. Deleting the namespace removes the veth end inside it, which removes its peer from the bridge automatically, so the explicit link delete was redundant. It also returned a failure status once the link was already gone, which is why earlier versions hid its output with `2>/dev/null`; a command whose errors must be suppressed to look successful is better removed.

The `rm -f` names one exact path, the temporary key file from Experiment 9.

Confirm each host is clean again, matching the baseline. On Chassis A:

```bash
$ sudo ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    ovs_version: "2.17.9"
```

On Chassis B:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
```

Run the other two baseline commands too, on both hosts, so the teardown evidence is as complete as the baseline evidence was:

```bash
$ sudo ip netns list
$ sudo ip link show type openvswitch
```

Empty namespace lists and bare Open vSwitch records on both, and the tunnel devices are removed with the bridges. Also confirm the lab's conntrack zones and logging state are back where they belong:

```bash
$ sudo ovs-appctl dpctl/dump-conntrack | grep -c 'zone=1001' || true
$ sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
```

Use `zone=2001` on Chassis B. State the result precisely: the objects this lab created are gone and the lab's zone and logging state are restored. That is a narrower claim than "the machine is clean," which neither the baseline nor this check ever established.

---

## What you built and why it matters

You started with one action, `load:0x1->NXM_NX_REG0[]`, and used it to learn what an OpenFlow register is and, just as importantly, what it is not.

A register is scratch state local to one pipeline traversal of one switch. In OVS 2.17.9 there are sixteen of them, each a logical 32-bit field whose backing storage is a host-order `uint32_t` slot in the flow structure, and whose representation at the OpenFlow protocol boundary is big-endian. A fresh packet arriving on a port starts with them at zero; a resumed continuation does not, which is the whole point of Experiment 4. You write the whole field with `NXM_NX_REG0[]`, a single bit with `NXM_NX_REG0[0]`, or a range with `NXM_NX_REG0[4..7]`, and you test one bit while ignoring the rest with a masked match like `reg0=0x2/0x2`. A register carries a decision from the table that makes it to the table that acts on it, and its value survives the `ct(table=...)` recirculation because the freeze checkpoints the register bank in `frozen_metadata` and the thaw copies it back. That is the positive story: a register is the pipeline's working memory.

The negative story is the one that ties the lab to the rest of the arc. A register is not a header field, and no tunnel action in this lab serializes it, so it does not reach the far chassis. You showed this three ways, each a different kind of evidence: live counters, where VM-A's requests carried `reg0=0x1` on Chassis A and arrived as `reg0=0` on Chassis B; the source, where `frozen_metadata` restores registers within a switch while the tunnel action serializes tunnel key fields onto the wire; and the datapath cache and debug log, where `reg0` appears in no installed key, because OVS 2.17.9 defines no numbered-register attribute in the datapath key schema and translation resolves register decisions into concrete fields and actions instead.

Be careful with two phrasings that are tempting here and wrong. The boundary is OpenFlow translation state versus datapath representation, not userspace versus kernel, because the userspace `dpif-netdev` datapath consumes the same keys and actions. And plenty crossed the tunnel: the entire inner frame as payload, the outer Ethernet, IP and UDP headers, the Geneve base header, and the VNI. The VNI, `tun_id=0x2a`, is simply the only OpenFlow tunnel metadata value this lab deliberately configured, which is why it is the one you could watch arrive. Because that VNI is fixed for the port, it also cannot carry a per-packet decision; a design that must transport per-packet policy metadata would map a Geneve TLV to a `tun_metadata` field, write it before tunnel output, and read it on the far side.

That boundary is not a defect to work around; it is the design. Because each chassis computes `reg0` for itself, the same packet is correctly seen as local on the host that sourced it and as remote on the host that received it, and the distributed firewall in Experiment 8 enforces exactly the right policy on each side from its own local view. When you next read the flows a system like OVN installs and see registers set and tested on every chassis, and Geneve TLV options carrying the few values that genuinely must travel, you will know precisely why: registers stay home, and only what is written into a header rides the wire.
