# Lab 23: Registers, the basics. Inside one pipeline and across a patch boundary

This lab builds the OpenFlow register model from first principles. You will write whole registers and subfields, compare exact and masked matches, copy a variable field, expose `reg`, `xreg`, and `xxreg` aliasing, measure synchronized counters on live traffic, and test four less obvious lifetime mechanisms: action-set delay, group isolation, clone isolation, and explicit stack save and restore. Experiments 1 through 7, 9, and 10 use one bridge, `br-reg`. Experiment 8 adds a second bridge, `br-reg2`, because a switch boundary cannot be demonstrated from inside one switch.

There is no tunnel, no connection tracking, and no second host anywhere in this document. Those belong to Lab 23, and you do not need them to understand a register.

Run only on a disposable VM or a dedicated lab host. The commands create and delete bridges, interfaces, namespaces, datapath flows, and OpenFlow policy. Do not run them on a production OpenStack network node or any machine whose forwarding someone else depends on.

All terminal output below was captured on the stated testbed in one clean pass: build, run every experiment in order, tear down, verify empty. UUIDs, DPIDs, transaction IDs, durations, idle ages, generated bridge-side MAC addresses, UFIDs, datapath port numbers, and ping times are sample values from that run. The invariant values, the ones you should expect to reproduce, are called out in the explanation next to each capture.

## Readiness check before you start

This lab assumes you can already do the following. If any answer is no, read Lab 17 first; it introduces OpenFlow tables, priorities, action order, and `resubmit`, and this lab uses all three starting in Experiment 1.

- Can you read a line from `ovs-ofctl dump-flows` and say what table, priority, match, and action it holds?
- Can you explain what `resubmit(,10)` does to a packet currently being evaluated in table 0?
- Do you know that a Linux network namespace is an isolated view of the network stack, and that a veth pair is a virtual patch cable with one end in a namespace and one end on a bridge?
- Can you distinguish an OpenFlow port number, printed by `ovs-ofctl show`, from a Linux interface name and from a datapath port number printed by `ovs-appctl dpif/show`?

You do not need Labs 18 through 21 for this lab. This lab is a prerequisite for the register work in Lab 23, not a sequel to it.

## Cisco framing

You have used per-packet scratch state on a Cisco box, even if you never called it that. Under the Modular QoS CLI, a policy-map class can set a `qos-group` on a packet, and a later QoS policy can match that `qos-group`. The number is attached to the packet inside the box. It is not part of any header, and nothing about it appears on the wire. The router decides something early, writes it into internal state, and consults it later without redoing the classification.

An OpenFlow register is the same shape of idea: per-packet scratch state that carries a decision from the stage that made it to the stage that acts on it. Think of it as an internal classification tag inside one programmable switch.

The analogy is deliberately narrow, and it is worth being precise about where it stops, because the differences are exactly what the rest of this lab teaches.

- A `qos-group` is a single-purpose QoS classification value consumed by the queueing and policing engine. An OpenFlow register is general-purpose scratch space whose meaning is defined entirely by whoever writes the flow rules. Nothing in OVS knows what your `reg0` means. The flow author defines what every bit means.
- A `qos-group` is set as one whole integer. An OpenFlow register can be written and matched one bit at a time, which turns a single register into a row of independent flags. Experiments 2 and 3 do exactly this.
- What happens to Cisco internal metadata across an ASIC recirculation is platform-specific and release-specific, and this lab does not assert a general rule about it in either direction. This lab establishes the OVS boundary by trace and by live counters in Experiment 8, and Lab 23 covers the conntrack recirculation case separately.

Take from the analogy only this: a register carries a decision between stages inside one switch, and it is not a header field. Everything else in this lab, you will measure directly against the source and against live traffic, not assume by comparison to Cisco hardware.

## The one idea to hold in your head

A packet moving through an OpenFlow pipeline carries two different kinds of thing.

Header fields are real bytes in a real frame: the destination MAC, the IP addresses, the TCP ports. They describe the packet's bytes at the current point in processing, and they are observable on the wire when the packet leaves. Actions can rewrite, encapsulate, or strip them along the way, so "the header" means the current value, not a value fixed at ingress.

Registers are scratch state that exists only while `ovs-vswitchd` translates this packet through this one pipeline. You write a register with an action, you read it with a match, and it is available to later tables in the same traversal. It is not serialized into the forwarded packet, so nothing downstream of this OpenFlow switch reads it out of the frame.

Hold that contrast. Every experiment below is a measurement of one side of it, and Experiment 8 measures exactly where the scratch-state side ends.

## What Lab 22 already settled

This lab does not re-argue why a carrier is needed. Lab 22 established it by measurement, and the short version is worth carrying in your head while you work through the mechanism below.

Most of the time no carrier is needed at all, because the packet still holds the fact a later table wants. When a rewrite erases the distinguishing field and two packets converge on one continuation, some carrier becomes genuinely necessary, and that is a fact about information rather than about OVS. But a numbered register is rarely the only carrier that works: OpenFlow `metadata`, separate table paths, tunnel fields, permitted packet fields, the stack, and conntrack state each solve the same problem under their own ownership conditions.

So learn the register mechanism here as one tool among several, not as the answer. Lab 25 pins the contract under which it becomes the specific right answer and measures what the alternatives cost.

## The exact data model for this lab

This document is pinned to OVS tag `v2.17.9`, commit `0bea06d9957e3966d94c48873cd9afefba1c2677`, and OpenFlow 1.5. Every source citation in this document was checked against that exact checkout, by opening the named file at the named lines, before this document was written. If you find one that does not resolve, treat the surrounding claim as unverified until you have read the source yourself.

In OVS 2.17.9, `FLOW_N_REGS` is 16, and the backing array in `struct flow` contains sixteen host-order `uint32_t` slots, at `include/openvswitch/flow.h:33` and `include/openvswitch/flow.h:104`:

```c
#define FLOW_N_REGS 16
```

```c
    uint32_t regs[FLOW_N_REGS]; /* Registers. */
```

The meta-flow fields are logical 32-bit, big-endian OpenFlow fields with bitwise match masks and read and write access, documented at `include/openvswitch/meta-flow.h:985-1030`:

```c
#if FLOW_N_REGS == 16
    /* "reg<N>".
     *
     * Nicira extension scratch pad register with initial value 0.
     *
     * Type: be32.
     * Maskable: bitwise.
     * Formatting: hexadecimal.
     * Prerequisites: none.
     * Access: read/write.
     * NXM: NXM_NX_REG0(0) since v1.1.
```

Read `be32` as a statement about the field's representation at the meta-flow and OpenFlow protocol boundary, not about how the bytes sit in memory. The backing storage is a host-order `uint32_t`, and OVS converts between the two with `htonl()` and `ntohl()` at the field-access boundary, confirmed at `lib/meta-flow.c:796-798` and `lib/meta-flow.c:1555-1557`. Keeping those two ideas apart now will save you confusion the first time you read register-handling code.

Four more facts from that same comment shape this entire lab.

Its initial value is 0. This is why a fresh ordinary data-plane packet always reads an untouched register as zero. `miniflow_expand()` clears the destination before expanding extracted fields, confirmed at `lib/flow.c:3447-3452`. Keep the qualifier fresh ordinary ingress rather than every packet, always: an OpenFlow 1.5 packet-out can supply register metadata at ingress, confirmed at `lib/ofp-packet.c:1084-1091`; `ofproto/trace` can be handed a nonzero register in its synthetic input; and a frozen continuation, which Lab 23 covers, can restore earlier values. None of those three exceptions appears in this lab. All ten experiments here begin from fresh ordinary ingress.

It is maskable bitwise. Strictly, maskability describes matching: you can match on selected bits and ignore the rest, documented at `lib/meta-flow.xml:743-756`. Partial writes come from a different property entirely, that the field has read and write access and that OVS actions accept a subfield as a destination, validated at `lib/ofp-actions.c:3286-3327` and `lib/meta-flow.c:1754-1782`. Both together are what make bit-level flag work possible, and Experiments 2 and 3 use each property separately so you see the difference rather than take it on faith.

Its NXM name, the token you type in a flow, is `NXM_NX_REG0` for register 0. NXM means Nicira Extensible Match, the naming scheme OVS uses for fields that predate the OpenFlow standard's own names.

The sixteen numbered registers are also addressable as eight 64-bit registers named `xreg0` through `xreg7`, and four 128-bit registers named `xxreg0` through `xxreg3`. These are not additional storage; they are wider windows onto the same bits, confirmed by the alias accessors at `lib/flow.h:140-173`. OpenFlow 1.5 standardized the 64-bit packet register concept; OVS separately accepted the `OXM_OF_PKT_REG<N>` encoding in an OpenFlow 1.3 context beginning with OVS 2.4. Both facts appear together at `include/openvswitch/meta-flow.h:1033-1056`:

```c
#if FLOW_N_XREGS == 8
    /* "xreg<N>".
     *
     * OpenFlow 1.5 ``extended register".
     *
     * Type: be64.
     * Maskable: bitwise.
     * Formatting: hexadecimal.
     * Prerequisites: none.
     * Access: read/write.
     * NXM: none.
     * OXM: OXM_OF_PKT_REG<N>(<N>) since OF1.3 and v2.4.
     */
```

That is a standardization date and a separate OVS compatibility date. Collapsing them into "extended registers arrived with OpenFlow 1.3" would be wrong. Experiment 7 proves the aliasing live.

## Five layers, and three uses of the word flow

A beginner can easily collapse several different objects into "the flow." Keep these layers separate throughout this lab and the rest of the curriculum.

1. The forwarded frame contains Ethernet, IPv4, and transport bytes.
2. OpenFlow rules match fields and execute actions in the logical switch pipeline. This is policy, expressed in tables, priorities, and actions.
3. During a slow-path translation, `ovs-vswitchd` builds a `struct flow` working representation that includes the registers. This is temporary state that exists only while one packet is being translated.
4. DPIF, the datapath interface, passes ODP keys and concrete actions between `ovs-vswitchd` and the selected datapath. ODP means Open vSwitch datapath, and it is the vocabulary used at this boundary, defined at `lib/odp-util.c:51-54` and `lib/dpif.h:18-41`.
5. The datapath caches those keys and actions so that later packets of the same class can be forwarded without repeating steps 2 and 3.

The `system` datapath used in this lab is the Linux kernel datapath. OVS's userspace implementation, `netdev`, is a second option not used here. Both are reached through DPIF and consume the same datapath-oriented representation, so neither choice makes a numbered OpenFlow register into a packet header.

The in-tree design FAQ distinguishes OpenFlow rules from datapath flows at `Documentation/faq/design.rst:28-56`. A fast-path packet executes cached datapath actions without replaying every OpenFlow table. The datapath still counts it, and revalidator threads later attribute counter deltas back to the OpenFlow rules that participated in the original translation, confirmed at `ofproto/ofproto-dpif-upcall.c:1224-1265` and `ofproto/ofproto-dpif-upcall.c:2338-2389`. Experiment 4 measures this directly.

The command syntax also crosses these layers. `load` parsing and width validation happen in layer 2, at `lib/ofp-actions.c:3286-3327`. A field update preserves bits outside its written slice, at `lib/meta-flow.c:1754-1782`. Translation in layer 3 then resolves the register-driven decision into concrete layer-4 dependencies and actions. OVS 2.17.9 removes register and OpenFlow metadata masks from the ordinary datapath key during that translation, confirmed at `ofproto/ofproto-dpif-xlate.c:7800-7807` and `lib/flow.c:2088-2098`. Experiment 1 shows you the megaflow line where this matters.

## Topology

```topology
                  +----------------------------------------------+
                  |             OVS bridge br-reg                |
                  | secure, OpenFlow15, system datapath          |
                  |                                              |
                  |  ofport 1   ofport 2   ofport 3   ofport 4    |
                  |    v-a        v-b        v-c        v-d       |
                  +----|----------|----------|----------|---------+
                       |          |          |          |
                    (veth)     (veth)     (veth)     (veth)
                       |          |          |          |
                  +---------+ +---------+ +---------+ +---------+
                  | ns-a    | | ns-b    | | ns-c    | | ns-d    |
                  | p-a     | | p-b     | | p-c     | | p-d     |
                  |10.0.0.10| |10.0.0.20| |10.0.0.30| |10.0.0.40|
          |00:00:00:00:00:0a| |00:00:00:00:00:0b| |00:00:00:00:00:0c| |00:00:00:00:00:0d|
                  +---------+ +---------+ +---------+ +---------+

 Experiment 8 adds secure bridge br-reg2. patch0 and patch1 are
 OpenFlow port 10 on their respective bridges, and br-reg2 exists
 only for the duration of that one experiment.

 Roles used starting in Experiment 9: ports 1 and 2 are the trusted
 sources, port 3 is the untrusted source, port 4 is the dedicated
 egress. Port 4 exists because OVS suppresses an ordinary output
 back to a packet's own ingress port, so the egress must not double
 as a source.
```

A network namespace is an isolated view of network resources in the same Linux kernel: its own interfaces, its own routing table, its own neighbor cache. A veth pair is a linked pair of virtual interfaces, a virtual patch cable; whatever enters one end comes out the other, with one end placed inside a namespace and the other attached to the OVS bridge.

OpenFlow port numbers, Linux interface names, OVSDB Interface rows, and datapath port numbers are four separate namespaces. This lab pins OpenFlow ports 1 through 4 with `ofport_request`. The datapath assigns its own numbers independently, and you will see them differ from the OpenFlow numbers in almost every trace below; that mismatch is normal and is called out the first time it appears.

Secure fail mode is essential, and it deserves the full explanation now rather than a one-line aside, because a beginner who only half understands it will misread every counter in this lab.

An OVS bridge has a fail mode. If unset, OVS 2.17.9 defaults to standalone, confirmed at `vswitchd/bridge.c:3998-4001`:

```c
    fail_mode = !br->cfg->fail_mode
                || !strcmp(br->cfg->fail_mode, "standalone")
                    ? OFPROTO_FAIL_STANDALONE
                    : OFPROTO_FAIL_SECURE;
```

With no controller connected and standalone fail mode, OVS installs a visible priority-0 catch-all rule whose action is `NORMAL`, confirmed at `ofproto/connmgr.c:1880-1897`. `NORMAL` invokes OVS's built-in learning-switch behavior: it learns source MAC addresses and floods or forwards based on that table. This is why a freshly created OVS bridge often appears to behave like an ordinary Ethernet switch even though you installed no rules. It is not that every bridge is inherently a learning switch; it is that the default standalone mode supplies that fallback in the absence of a controller.

With no controller connected and secure fail mode, OVS installs no such fallback. If your flow tables are empty, a packet has no matching action and is dropped. Only the rules you install can forward anything. That is exactly the isolation this lab's experiments depend on: without secure mode, background `NORMAL` learning-switch traffic could obscure which rule actually handled a given packet.

A configured but disconnected controller is a third, different case called fail-open, implemented with separate hidden rules and a trigger interval, confirmed at `ofproto/fail-open.c:85-107` and `ofproto/fail-open.c:177-199`. This lab never configures a controller, so fail-open never applies here; it is mentioned only so you do not confuse it with the standalone default the first time you read about it elsewhere.

| Primary controller state | Fail mode | Expected behavior in OVS 2.17.9 |
|---|---|---|
| None configured | standalone (the default when unset) | Visible priority-0 `NORMAL` fallback installed; behaves like a learning switch |
| None configured | secure | No automatic fallback; only installed rules act; empty tables mean drop |
| Connected | either | Controller-installed policy governs; fail mode governs only loss-of-controller behavior |
| Configured but unreachable | standalone | After an inactivity-probe interval, hidden fail-open `NORMAL` behavior can activate |
| Configured but unreachable | secure | No fail-open fallback; already-installed rules remain subject to their own timeouts |

This lab always creates its bridge with `fail_mode=secure` in the same OVSDB transaction as `add-br`, never as a separate later command. A separate later command would leave a brief window where the bridge exists in standalone mode, during which it would install the `NORMAL` catch-all rule described above; changing fail mode afterward can also clear the flow, group, and meter tables, which would silently erase anything you had already installed in that window. That flush is conditional, and the condition is worth knowing: `connmgr_set_fail_mode` at `ofproto/connmgr.c:1721-1730` calls `ofproto_flush_flows` only `if (!connmgr_has_controllers(mgr))`, so it fires on a bridge with no controller configured, which is exactly the case in this lab. The flush itself reaches `ofproto_flush__` at `ofproto/ofproto.c:1615`, which deletes rules and then groups at `:1647` and meters at `:1648`. One transaction avoids both problems.

## Baseline, provenance, and collision checks

Prove the machine is empty before touching it. This is the mandatory baseline: run it, and stop if it shows anything you do not recognize.

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

Two of those three printed nothing at all, which is the point: no namespaces exist and no OVS datapath interfaces exist. `ovs-vsctl show` printed only the database UUID and the version, with no bridges under it.

Be precise about what this baseline proves and does not prove. It proves that these three specific views are empty right now. It does not prove the whole machine is unused, and an empty result here is not a licence to assume nothing else on the host matters. If your machine prints anything at all in these three commands, stop rather than deleting things. Unfamiliar bridges or namespaces may belong to something you did not build, and "clean it up" is the wrong instinct on a shared host.

Record the software and source identity separately, before building anything:

```bash
$ lsb_release -ds
Ubuntu 22.04.5 LTS
$ uname -r
5.15.0-186-generic
$ command -v ovs-vswitchd ovsdb-server ovs-vsctl ovs-ofctl ovs-appctl
/usr/sbin/ovs-vswitchd
/usr/sbin/ovsdb-server
/usr/bin/ovs-vsctl
/usr/bin/ovs-ofctl
/usr/bin/ovs-appctl
$ ovs-vswitchd --version | sed -n '1,2p'
ovs-vswitchd (Open vSwitch) 2.17.9
$ ovsdb-server --version | sed -n '1,2p'
ovsdb-server (Open vSwitch) 2.17.9
$ ovs-vsctl --version | sed -n '1,2p'
ovs-vsctl (Open vSwitch) 2.17.9
DB Schema 8.3.0
$ ovs-ofctl --version | sed -n '1,2p'
ovs-ofctl (Open vSwitch) 2.17.9
OpenFlow versions 0x1:0x6
$ sudo ovs-appctl version
ovs-vswitchd (Open vSwitch) 2.17.9
$ sudo modinfo -n openvswitch
/lib/modules/5.15.0-186-generic/kernel/net/openvswitch/openvswitch.ko
$ git -C /home/engineer/ovs describe --tags --exact-match HEAD
v2.17.9
$ git -C /home/engineer/ovs rev-parse HEAD
0bea06d9957e3966d94c48873cd9afefba1c2677
```

Matching userspace version strings do not prove which source produced the loaded kernel module. This command block records both identities honestly, without claiming they share one build. The source checkout used for every citation in this document lives at `/home/engineer/ovs`; if your local checkout is at a different path, adjust the `git -C` commands accordingly.

Check exact names before mutation. `br-exists` prints nothing and returns exit status 0 if the bridge is present, 2 if absent, so read the status rather than looking for output:

```bash
$ sudo ovs-vsctl br-exists br-reg; echo $?
2
$ sudo ovs-vsctl br-exists br-reg2; echo $?
2
$ ip netns list
$ ip link show v-a
Device "v-a" does not exist.
$ ip link show v-b
Device "v-b" does not exist.
$ ip link show v-c
Device "v-c" does not exist.
$ ip link show v-d
Device "v-d" does not exist.
$ sudo ovs-vsctl --data=bare --no-heading --columns=name list Interface | awk '$1 ~ /^(v-a|v-b|v-c|v-d|p-a|p-b|p-c|p-d|patch0|patch1)$/ {print}'
$ sudo ovs-appctl dpif/show
```

If none of these lab names exist, proceed even if the host has other unrelated state. If one of them does exist, decide deliberately whether it is yours to remove before you touch it.

## Build and verify the base topology

Create secure mode and the allowed protocol in the same OVSDB transaction as the bridge, for the reason explained above. Add each port and its requested OpenFlow number in one transaction per port. IPv6 is disabled on both veth ends before link-up so background IPv6 control traffic cannot add noise to this IPv4-only lab.

```bash
$ sudo ovs-vsctl add-br br-reg -- set Bridge br-reg fail_mode=secure protocols=OpenFlow15
$ sudo ip netns add ns-a
$ sudo ip link add v-a type veth peer name p-a
$ sudo ip link set p-a netns ns-a
$ sudo sysctl -qw net.ipv6.conf.v-a.disable_ipv6=1
$ sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ovs-vsctl add-port br-reg v-a -- set Interface v-a ofport_request=1
$ sudo ip link set v-a up
$ sudo ip netns exec ns-a ip link set lo up
$ sudo ip netns exec ns-a ip link set p-a address 00:00:00:00:00:0a
$ sudo ip netns exec ns-a ip addr add 10.0.0.10/24 dev p-a
$ sudo ip netns exec ns-a ip link set p-a up
$ sudo ip netns add ns-b
$ sudo ip link add v-b type veth peer name p-b
$ sudo ip link set p-b netns ns-b
$ sudo sysctl -qw net.ipv6.conf.v-b.disable_ipv6=1
$ sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ovs-vsctl add-port br-reg v-b -- set Interface v-b ofport_request=2
$ sudo ip link set v-b up
$ sudo ip netns exec ns-b ip link set lo up
$ sudo ip netns exec ns-b ip link set p-b address 00:00:00:00:00:0b
$ sudo ip netns exec ns-b ip addr add 10.0.0.20/24 dev p-b
$ sudo ip netns exec ns-b ip link set p-b up
$ sudo ip netns add ns-c
$ sudo ip link add v-c type veth peer name p-c
$ sudo ip link set p-c netns ns-c
$ sudo sysctl -qw net.ipv6.conf.v-c.disable_ipv6=1
$ sudo ip netns exec ns-c sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-c sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ovs-vsctl add-port br-reg v-c -- set Interface v-c ofport_request=3
$ sudo ip link set v-c up
$ sudo ip netns exec ns-c ip link set lo up
$ sudo ip netns exec ns-c ip link set p-c address 00:00:00:00:00:0c
$ sudo ip netns exec ns-c ip addr add 10.0.0.30/24 dev p-c
$ sudo ip netns exec ns-c ip link set p-c up
$ sudo ip netns add ns-d
$ sudo ip link add v-d type veth peer name p-d
$ sudo ip link set p-d netns ns-d
$ sudo sysctl -qw net.ipv6.conf.v-d.disable_ipv6=1
$ sudo ip netns exec ns-d sysctl -qw net.ipv6.conf.all.disable_ipv6=1
$ sudo ip netns exec ns-d sysctl -qw net.ipv6.conf.default.disable_ipv6=1
$ sudo ovs-vsctl add-port br-reg v-d -- set Interface v-d ofport_request=4
$ sudo ip link set v-d up
$ sudo ip netns exec ns-d ip link set lo up
$ sudo ip netns exec ns-d ip link set p-d address 00:00:00:00:00:0d
$ sudo ip netns exec ns-d ip addr add 10.0.0.40/24 dev p-d
$ sudo ip netns exec ns-d ip link set p-d up
```

Verify secure mode, protocol, controller state, empty policy, OpenFlow ports, and the datapath mapping before using any port number in a rule:

```bash
$ sudo ovs-vsctl get Bridge br-reg fail_mode
secure
$ sudo ovs-vsctl get Bridge br-reg protocols
[OpenFlow15]
$ sudo ovs-vsctl get Bridge br-reg controller
[]
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-reg
OFPST_FLOW reply (OF1.5) (xid=0x2):
$ sudo ovs-appctl dpif/show
system@ovs-system: hit:0 missed:0
  br-reg:
    br-reg 65534/1: (internal)
    v-a 1/2: (system)
    v-b 2/3: (system)
    v-c 3/4: (system)
    v-d 4/5: (system)
```

The slash pairs in `dpif/show` expose the two number spaces at once. For example, `v-b 2/3` means OpenFlow port 2 and datapath port 3 in this run. An `ofport` of `-1`, or any number other than the value you requested, means the request did not take effect; stop and correct it before proceeding, because every experiment below references these numbers by the OpenFlow side.

Every multi-rule pipeline installed below uses an OpenFlow bundle, `--bundle add-flows`. A bundle commits the complete set of flow modifications atomically, so traffic cannot observe a half-installed policy. Every table used in every experiment also carries an explicit priority-0 miss rule, so "no rule matched" is always a visible, intentional `drop` in the dump rather than an unstated implicit behavior.

## Experiment 1: whole-register write and later-table read

Question: can an immediate write in table 0 select a rule in table 10?

Prediction: table 10 matches 1, and the final datapath action outputs through the datapath port behind OpenFlow port 2.

State walk: fresh ingress has zeroed registers; table 0 writes 1 to `reg0`; the immediate `resubmit` enters table 10 carrying that working value; table 10 selects OpenFlow port 2; translation resolves that choice to this run's datapath port 3.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22010001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)
cookie=0x22010002,table=0,priority=0 actions=drop
cookie=0x22010003,table=10,priority=100,ip,reg0=0x1 actions=output:2
cookie=0x22010004,table=10,priority=0 actions=drop
EOF
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-reg
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x22010001, duration=0.008s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=set_field:0x1->reg0,resubmit(,10)
 cookie=0x22010002, duration=0.008s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
 cookie=0x22010003, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0x1 actions=output:2
 cookie=0x22010004, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22010001
    set_field:0x1->reg0
    resubmit(,10)
10. ip,reg0=0x1, priority 100, cookie 0x22010003
    output:2

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
```

Evidence type: `ofproto/trace` simulation. Be clear about what this tool is: it builds a hypothetical packet from the description you type and walks it through the pipeline, printing each step. It is the closest OVS equivalent of the Cisco `packet-tracer`. It is excellent for seeing translation logic, and it is not evidence that any real packet ever moved; Experiment 4 supplies that separately.

At OpenFlow 1.5, which this lab uses throughout, a typed `load` action prints back as `set_field` in dump and trace output. That printed change is protocol representation, not a different register result: both spellings write the same value into the same field.

State the rule narrowly, because it is not a property of OpenFlow 1.5 alone. Two different pieces of code decide the spelling. `encode_SET_FIELD` at `lib/ofp-actions.c:3166-3169` drops the `reg_load` raw form only when `ofp_version >= OFP15_VERSION`, so at earlier versions the raw form survives the wire encoding. `format_SET_FIELD` at `:3331-3334` then branches purely on whether `a->ofpact.raw == NXAST_RAW_REG_LOAD`, with no version test of its own. The spelling you see therefore depends on whether the raw form survived encoding at the version in use, not on the formatter knowing which version you asked for. Work at OpenFlow 1.3 and you will see the `NXM_NX_REG0[...]` spelling persist where this lab shows `set_field`. The final flow contains `reg0=0x1`; table 10 consumed it; the datapath action is port 3 because that is this run's datapath port behind OpenFlow port 2. Notice that the megaflow line does not contain `reg0` at all. Translation resolved the register-driven decision and kept only the true packet-field dependency that produced it, `in_port=1`; a later packet on port 1 can reuse this cached entry without OVS re-deciding the register value.

A table-10 miss, or a final drop, would disprove the prediction.

## Experiment 2: subfield writes and width validation

Question: do writes to separate slices preserve one another, and does OVS reject a value too wide for its destination?

Prediction: bit 0 plus value 5 in bits 4 through 7 produces `0x51`; clearing bit 2 from the low byte of an all-ones register produces `0xfb`; a two-bit value into a one-bit destination is rejected by `ovs-ofctl` before any flow modification is sent.

State walk: each valid load updates only its named writable slice while preserving every other bit; the later trace prints the combined logical value; the invalid command stops during action parsing and therefore never changes the installed pipeline.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22020001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],load:0x5->NXM_NX_REG0[4..7],resubmit(,10)
cookie=0x22020002,table=0,priority=0 actions=drop
cookie=0x22020003,table=10,priority=100,ip actions=output:2
cookie=0x22020004,table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22020001
    set_field:0x1/0x1->reg0
    set_field:0x50/0xf0->reg0
    resubmit(,10)
10. ip, priority 100, cookie 0x22020003
    output:2

Final flow: icmp,reg0=0x51,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
```

Verify that arithmetic by hand, because it is the foundation of every flag pipeline you will read later. `0x51` in binary is `0101 0001`. Bit 0 is set, from the first load. Bits 4 through 7 hold `0101`, which is 5, from the second load. The two writes did not disturb each other; a write to a slice leaves every bit outside that slice untouched.

Clearing a bit is the same action with the value 0:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22020005,table=0,priority=100,ip,in_port=1 actions=load:0xff->NXM_NX_REG0[0..7],load:0->NXM_NX_REG0[2],resubmit(,10)
cookie=0x22020006,table=0,priority=0 actions=drop
cookie=0x22020007,table=10,priority=100,ip actions=output:2
cookie=0x22020008,table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22020005
    set_field:0xff/0xff->reg0
    set_field:0/0x4->reg0
    resubmit(,10)
10. ip, priority 100, cookie 0x22020007
    output:2

Final flow: icmp,reg0=0xfb,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-reg "table=0,ip,in_port=1 actions=load:0x3->NXM_NX_REG0[0],resubmit(,10)"
ovs-ofctl: 0x3->NXM_NX_REG0[0]: value 0x3 does not fit into 1 bits
```

`0xff` is `1111 1111`. Clearing bit 2 gives `1111 1011`, which is `0xfb`. Exactly one bit changed, and the destination `[0..7]` on the first write is explicit: this is a low-byte write that preserves bits 8 through 31. A whole-field `load:0xff->reg0[]` would instead overwrite all 32 bits and clear the upper 24, which is a different action with a different effect; naming the exact bit range you intend is not optional style, it changes what the action does.

`0x3` needs two bits, and the destination `[0]` is one bit wide. `ovs-ofctl` rejects the rule during action parsing, before any flow modification reaches the switch. This is a good error to have seen once deliberately, so you recognize it instantly when it happens by accident.

Evidence type: two complete `ofproto/trace` simulations plus a live `ovs-ofctl` parser rejection. A final value other than `0x51` or `0xfb`, or acceptance of the over-width value, would disprove the prediction.

## Experiment 3: exact equality versus a significance mask

Question: if bit 0 and bit 1 are both set, does a high-priority exact `reg0=1` rule still test bit 0 successfully?

Prediction: no. The whole value is 3, so the lower-priority masked rule wins.

State walk: table 0 sets bits 0 and 1, producing the value 3; the exact rule comparing all 32 bits to 1 does not match a register holding 3; the masked rule, which compares only bit 0, does match; its output becomes the final action.

This is the most important experiment in the lab, and the one most often learned too late. Once a register holds several independent flags, testing one of them requires saying which bits you care about, and there are two ways to write a register match that are not interchangeable.

`reg0=0x1` is an exact match. It requires the entire 32-bit register to equal exactly 1: bit 0 set and all thirty-one other bits clear.

`reg0=0x1/0x1` is a masked match, written `value/mask`. The mask says which bits to examine; the value says what those bits must be. OVS masks use 1 for "compare this bit" and 0 for "ignore this bit," documented at `lib/meta-flow.xml:743-756`.

Stop here if you are coming from Cisco, because this is the single easiest thing in this lab to get backwards. A Cisco ACL wildcard mask uses the opposite bit polarity:

| Mask system | Bit value 1 means | Bit value 0 means |
|---|---|---|
| OVS or OXM match mask | compare this bit | ignore this bit |
| Cisco ACL wildcard mask | ignore this bit | compare this bit |

OVS mask `0x1` examines bit 0. A Cisco wildcard mask would need a 0 in that position to examine it. Both systems solve the same problem, selecting which bits are significant, but a wildcard mask copied straight across from an ACL means the exact inverse of what you intended. The closer Cisco analogue to an OVS match mask is a subnet mask, where a 1 bit is the part that must match.

Set two flags, then let both kinds of match compete for the same packet. To make the result unmistakable, the exact match is given the higher priority:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22030001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],load:0x1->NXM_NX_REG0[1],resubmit(,10)
cookie=0x22030002,table=0,priority=0 actions=drop
cookie=0x22030003,table=10,priority=200,ip,reg0=0x1 actions=output:2
cookie=0x22030004,table=10,priority=100,ip,reg0=0x1/0x1 actions=output:3
cookie=0x22030005,table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22030001
    set_field:0x1/0x1->reg0
    set_field:0x2/0x2->reg0
    resubmit(,10)
10. ip,reg0=0x1/0x1, priority 100, cookie 0x22030004
    output:3

Final flow: icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 4
```

Study which rule won. Both flags were set, so `reg0` is `0x3`, binary `11`. The priority-200 rule `reg0=0x1` did not match, because `0x3` is not equal to `0x1`. Priority could not save it: a rule that does not match is not considered at all, no matter how high its priority. The priority-100 masked rule `reg0=0x1/0x1` did match, because under mask `0x1` only bit 0 is examined, bit 0 is set, and bit 1 is ignored. The packet went to port 3.

This is the trap. An exact match on a flag bit works perfectly right up until some other stage sets a different bit in the same register, and then it silently stops matching. The rule is still there, still high priority, and now effectively dead for every packet that also carries that other bit. Nothing warns you. Exact whole-register matching is not wrong in itself; it is the right tool when a register genuinely holds one whole scalar value and you mean to test all 32 bits of it. The bug is using an exact match to test one bit of storage that some other stage also writes.

The habit to build: when a register holds independent flags, always test them with a mask. Write `reg0=0x1/0x1`, not `reg0=0x1`.

Evidence type: complete `ofproto/trace` simulation. Selection of cookie `0x22030003`, or any final action other than datapath port 4, would disprove the prediction.

## Experiment 4: live traffic and synchronized counters

Question: does a register select real forwarding in both directions, and what happens to cached-packet accounting?

Prediction: two requests use the flagged path, two replies use the zero path, and synchronized OpenFlow counters show 2 on every selected IP rule, even though an immediate dump can show 1.

State walk: static neighbor entries suppress ARP; each request enters port 1, receives `reg0=1`, and exits port 2; each reply enters port 2 with a fresh zero register and exits port 1; the first packet of each direction creates a cached datapath entry, the second uses it, and `revalidator/wait` completes the rule-counter attribution.

Everything captured so far came from `ofproto/trace`, a simulator. Now prove the same mechanism with real packets, using flow counters as the evidence.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22040001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)
cookie=0x22040002,table=0,priority=100,ip,in_port=2 actions=resubmit(,10)
cookie=0x22040003,table=0,priority=0 actions=drop
cookie=0x22040004,table=10,priority=100,ip,reg0=0x1 actions=output:2
cookie=0x22040005,table=10,priority=100,ip,reg0=0 actions=output:1
cookie=0x22040006,table=10,priority=0 actions=drop
EOF
```

Before sending anything, make the starting state deterministic. Wait for the revalidator to finish acting on the policy you just installed, clear any datapath entries left from an earlier experiment, and install permanent neighbor entries so the ARP resolution that would otherwise precede the first ping cannot add unpredictable packets to the counters below:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-appctl dpctl/del-flows
$ sudo ip netns exec ns-a ip neigh replace 10.0.0.20 lladdr 00:00:00:00:00:0b dev p-a nud permanent
$ sudo ip netns exec ns-b ip neigh replace 10.0.0.10 lladdr 00:00:00:00:00:0a dev p-b nud permanent
$ sudo ip netns exec ns-a ip neigh show dev p-a
10.0.0.20 lladdr 00:00:00:00:00:0b PERMANENT
$ sudo ip netns exec ns-b ip neigh show dev p-b
10.0.0.10 lladdr 00:00:00:00:00:0a PERMANENT
```

Send real traffic:

```bash
$ sudo ip netns exec ns-a ping -c 2 -W 1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=0.285 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=0.052 ms

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1019ms
rtt min/avg/max/mdev = 0.052/0.168/0.285/0.116 ms
```

Both pings succeeded. Look at the cached datapath entries immediately, before any synchronization:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | grep 'eth_type(0x0800)'
ufid:5b32fb25-465a-4536-8891-68ab395dfb8d, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(v-a),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:v-b
ufid:652fe373-05b2-49eb-aafc-c742ad0ba575, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(v-b),skb_mark(0/0),ct_state(0/0),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:v-a
```

Two pings, so four IP packets crossed the bridge: two echo requests and two echo replies. Each cached megaflow shows `packets:1`. Before you read on, predict what a synchronized OpenFlow dump will show, and write your prediction down. The obvious answer, that the cached packets simply never reach the OpenFlow rule counters, is wrong, and this is the most valuable mistake in the lab to make on purpose.

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-reg
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x22040001, duration=2.013s, table=0, n_packets=2, n_bytes=196, idle_age=0, priority=100,ip,in_port=1 actions=set_field:0x1->reg0,resubmit(,10)
 cookie=0x22040002, duration=2.013s, table=0, n_packets=2, n_bytes=196, idle_age=0, priority=100,ip,in_port=2 actions=resubmit(,10)
 cookie=0x22040003, duration=2.012s, table=0, n_packets=0, n_bytes=0, idle_age=2, priority=0 actions=drop
 cookie=0x22040004, duration=2.012s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=100,ip,reg0=0x1 actions=output:2
 cookie=0x22040005, duration=2.012s, table=10, n_packets=2, n_bytes=196, idle_age=0, priority=100,ip,reg0=0 actions=output:1
 cookie=0x22040006, duration=2.012s, table=10, n_packets=0, n_bytes=0, idle_age=2, priority=0 actions=drop
```

Every IP rule reads `n_packets=2`. This is real evidence, and it is worth reading carefully.

The `reg0=0x1` rule in table 10 counted the two echo requests. Those entered on port 1, received the flag, and matched the flagged rule. The `reg0=0` rule counted the two echo replies. Those entered on port 2, whose table 0 rule sets nothing, so their register held the initial value zero and they matched the unflagged rule. Two directions, two different paths through table 10, and the only thing that selected between them was a register value written a table earlier.

Here is why the cached-datapath dump and the OpenFlow dump can show different numbers for the very same traffic, and why the difference is not a bug. The first packet in each direction missed the datapath cache. It went up to `ovs-vswitchd`, which translated the OpenFlow pipeline, credited the rules it selected directly, and installed a cached datapath flow. That is the slow path. The second packet in each direction hit that installed cached flow and was forwarded by executing its cached actions, without `ovs-vswitchd` re-running OpenFlow rule selection. That is the fast path, and it is why the datapath entry above shows exactly `packets:1`: only the second packet in each direction hit that cached entry, while the first packet of each direction was credited directly during translation and never touched the cache at all.

The datapath maintains its own packet and byte counters on each cached flow. Revalidator threads inside `ovs-vswitchd` periodically read those counters, compute the delta since they last looked, and credit that delta to the OpenFlow rules that participated in the original translation. The direct miss credit happens in `upcall_xlate`, confirmed at `ofproto/ofproto-dpif-upcall.c:1224-1265`; the periodic delta computation happens in `revalidate_ukey`, confirmed at `ofproto/ofproto-dpif-upcall.c:2338-2389`; the attribution back to a specific OpenFlow rule runs through the translation cache, confirmed at `ofproto/ofproto-dpif-xlate-cache.c:106-108`, where an `XC_RULE` entry calls `rule_dpif_credit_stats`.

`sudo ovs-appctl revalidator/wait` blocks until the revalidators have finished a pass. That is what makes the OpenFlow counters trustworthy at the moment you read them. OVS's own test suite depends on exactly this behavior: `tests/ofproto-dpif.at:8191-8208` sends ten identical packets, of which only the first can be a cache miss, and then asserts that the OpenFlow rule eventually reports `n_packets=10`.

The practical rule to carry into every later lab: before asserting an exact OpenFlow counter value, run `sudo ovs-appctl revalidator/wait`. The wait changes nothing about register semantics or forwarding; it only makes the statistics observation deterministic. Byte counts additionally depend on packet size and headers, so do not assert an exact `n_bytes` unless you control those too.

Evidence type: live traffic, cached-datapath counters, and synchronized OpenFlow counters together. Packet loss, a selected IP-rule count other than 2 after the wait, or a nonselected miss count, would disprove the prediction.

### A counter reading that looks impossible

One more counter behavior is worth meeting here rather than the first time it confuses you in production, because on first sight it looks like the switch is lying.

`packet-out` translation is documented in this checkout to skip ordinary rule-counter credit. `packet_xlate` sets `xin.resubmit_stats = NULL` at `ofproto/ofproto-dpif.c:4867`, immediately under this comment at `:4865`:

```c
    /* No learning or stats, but collect side effects to xcache. */
```

Read the whole comment, because the second half is what makes the next result make sense. Statistics are skipped, but side effects are still collected into the translation cache, and rule-counter credit arrives through that cache rather than through `resubmit_stats`.

Install a pipeline whose two downstream rules are mutually exclusive by construction, then send exactly one packet through it:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22040101,table=0,priority=100,ip,in_port=1 actions=check_pkt_larger(200)->NXM_NX_REG0[0],resubmit(,1)
cookie=0x22040102,table=1,priority=100,ip,reg0=0x1/0x1 actions=output:3
cookie=0x22040103,table=1,priority=100,ip,reg0=0x0/0x1 actions=output:4
cookie=0x22040104,table=1,priority=0 actions=drop
EOF
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-reg
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x22040101, duration=0.509s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=check_pkt_larger(200)->NXM_NX_REG0[0],resubmit(,1)
 cookie=0x22040102, duration=0.509s, table=1, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0x1/0x1 actions=output:3
 cookie=0x22040103, duration=0.509s, table=1, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0/0x1 actions=output:4
 cookie=0x22040104, duration=0.509s, table=1, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

`check_pkt_larger(200)` sets `reg0[0]` when the packet is larger than 200 bytes. Send one 60-byte frame, which is unambiguously smaller, so only the `reg0=0/0x1` rule can be correct for it:

```bash
$ sudo ovs-ofctl -O OpenFlow15 packet-out br-reg "in_port=1 packet=${small} actions=resubmit(,0)"
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-reg
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x22040101, duration=1.011s, table=0, n_packets=1, n_bytes=60, idle_age=0, priority=100,ip,in_port=1 actions=check_pkt_larger(200)->NXM_NX_REG0[0],resubmit(,1)
 cookie=0x22040102, duration=1.011s, table=1, n_packets=1, n_bytes=60, idle_age=0, priority=100,ip,reg0=0x1/0x1 actions=output:3
 cookie=0x22040103, duration=1.011s, table=1, n_packets=1, n_bytes=60, idle_age=0, priority=100,ip,reg0=0/0x1 actions=output:4
 cookie=0x22040104, duration=1.011s, table=1, n_packets=0, n_bytes=0, idle_age=1, priority=0 actions=drop
```

One packet, and both mutually exclusive rules report `n_packets=1`. The two rules cannot both have forwarded the same 60-byte frame, and the counters are not corrupt. Two separate things are happening.

First, the counters increment at all, despite the comment saying no stats. That is the xcache half of the comment doing its work, which is why quoting only "No learning or stats" turns this into a paradox and quoting the whole line resolves it.

Second, and this is the part specific to this action, both branches are credited because translation walks both. `xlate_check_pkt_larger` at `ofproto/ofproto-dpif-xlate.c:6501-6585` translates the larger-than branch and the not-larger-than branch in the same pass, so that the resulting datapath flow can handle either size without returning to userspace. Both downstream rules are therefore genuinely visited during translation, and both take credit, even though only one of them will execute for any actual packet.

The lesson generalizes past this one action. A rule counter tells you the rule was traversed during translation, which is not the same claim as the rule having forwarded a packet. When you need the stronger claim, capture on the egress interface and count frames there, as the earlier part of this experiment did. Where a later lab in this curriculum asserts that a specific branch executed, look for the capture rather than the counter.

## Experiment 5: two independently owned flags

Question: can one register hold two unrelated facts, written by two different tables that know nothing about each other, and can a later table test each one on its own?

Prediction: yes. Bit 0 will record whether the packet arrived on a trusted port, bit 1 will record whether it is destined for TCP port 80, and table 10 will read both, reaching a different outcome for each combination.

State walk: table 0 owns bit 0 and sets it for either trusted port, 1 or 2, leaving it clear for untrusted port 3. Table 5 independently owns bit 1 and sets it only for TCP destination port 80. Table 10 reads both bits with masked matches and picks one of three outcomes: trusted web traffic to the web egress, trusted non-web traffic to the general egress, and anything untrusted dropped regardless of its service.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22050001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,5)
cookie=0x22050002,table=0,priority=100,ip,in_port=2 actions=load:0x1->NXM_NX_REG0[0],resubmit(,5)
cookie=0x22050003,table=0,priority=100,ip,in_port=3 actions=resubmit(,5)
cookie=0x2205000a,table=0,priority=0 actions=drop
cookie=0x22050004,table=5,priority=100,tcp,tp_dst=80 actions=load:0x1->NXM_NX_REG0[1],resubmit(,10)
cookie=0x22050005,table=5,priority=90,ip actions=resubmit(,10)
cookie=0x22050006,table=5,priority=0 actions=drop
cookie=0x22050007,table=10,priority=100,ip,reg0=0x3/0x3 actions=output:4
cookie=0x22050008,table=10,priority=90,ip,reg0=0x1/0x3 actions=output:3
cookie=0x22050009,table=10,priority=80,ip,reg0=0x0/0x1 actions=drop
cookie=0x2205000b,table=10,priority=0 actions=drop
EOF
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-reg
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x22050001, duration=0.009s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=set_field:0x1/0x1->reg0,resubmit(,5)
 cookie=0x22050002, duration=0.009s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=2 actions=set_field:0x1/0x1->reg0,resubmit(,5)
 cookie=0x22050003, duration=0.009s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=3 actions=resubmit(,5)
 cookie=0x2205000a, duration=0.009s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
 cookie=0x22050004, duration=0.009s, table=5, n_packets=0, n_bytes=0, idle_age=0, priority=100,tcp,tp_dst=80 actions=set_field:0x2/0x2->reg0,resubmit(,10)
 cookie=0x22050005, duration=0.009s, table=5, n_packets=0, n_bytes=0, idle_age=0, priority=90,ip actions=resubmit(,10)
 cookie=0x22050006, duration=0.009s, table=5, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
 cookie=0x22050007, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0x3/0x3 actions=output:4
 cookie=0x22050008, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=90,ip,reg0=0x1/0x3 actions=output:3
 cookie=0x22050009, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=80,ip,reg0=0/0x1 actions=drop
 cookie=0x2205000b, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

Note in that dump how OVS echoes your `load:0x1->NXM_NX_REG0[1]` back as `set_field:0x2/0x2->reg0`. Writing bit 1 is the same thing as writing the value 2 under the mask 2, and the canonical form makes the mask explicit. This is the notation Experiment 3 introduced, now appearing in output rather than in something you typed.

Four traces, one per combination that matters. First, trusted port and web destination, so both bits should be set:

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0d,tcp,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_ttl=64,tcp_src=40000,tcp_dst=80,tcp_flags=2"
Flow: tcp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,tp_src=40000,tp_dst=80,tcp_flags=syn

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22050001
    set_field:0x1/0x1->reg0
    resubmit(,5)
 5. tcp,tp_dst=80, priority 100, cookie 0x22050004
    set_field:0x2/0x2->reg0
    resubmit(,10)
10. ip,reg0=0x3/0x3, priority 100, cookie 0x22050007
    output:4

Final flow: tcp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,tp_src=40000,tp_dst=80,tcp_flags=syn
Megaflow: recirc_id=0,eth,tcp,in_port=1,nw_frag=no,tp_dst=80
Datapath actions: 5
```

Second, the same trusted port but ICMP, so bit 0 should be set and bit 1 clear:

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22050001
    set_field:0x1/0x1->reg0
    resubmit(,5)
 5. ip, priority 90, cookie 0x22050005
    resubmit(,10)
10. ip,reg0=0x1/0x3, priority 90, cookie 0x22050008
    output:3

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,icmp,in_port=1,nw_frag=no
Datapath actions: 4
```

Third, the other trusted port with a web destination. This one exists to prove that bit 0 is genuinely a property of the trust class and not of one specific port:

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=2,eth_src=00:00:00:00:00:0b,eth_dst=00:00:00:00:00:0d,tcp,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_ttl=64,tcp_src=40000,tcp_dst=80,tcp_flags=2"
Flow: tcp,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,tp_src=40000,tp_dst=80,tcp_flags=syn

bridge("br-reg")
----------------
 0. ip,in_port=2, priority 100, cookie 0x22050002
    set_field:0x1/0x1->reg0
    resubmit(,5)
 5. tcp,tp_dst=80, priority 100, cookie 0x22050004
    set_field:0x2/0x2->reg0
    resubmit(,10)
10. ip,reg0=0x3/0x3, priority 100, cookie 0x22050007
    output:4

Final flow: tcp,reg0=0x3,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,tp_src=40000,tp_dst=80,tcp_flags=syn
Megaflow: recirc_id=0,eth,tcp,in_port=2,nw_frag=no,tp_dst=80
Datapath actions: 5
```

Fourth, the untrusted port with a web destination. Bit 1 gets set exactly as before, but bit 0 stays clear, and this is the trace that proves table 10 really reads bit 0 rather than ignoring it:

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=3,eth_src=00:00:00:00:00:0c,eth_dst=00:00:00:00:00:0d,tcp,nw_src=10.0.0.30,nw_dst=10.0.0.40,nw_ttl=64,tcp_src=40000,tcp_dst=80,tcp_flags=2"
Flow: tcp,in_port=3,vlan_tci=0x0000,dl_src=00:00:00:00:00:0c,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.30,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,tp_src=40000,tp_dst=80,tcp_flags=syn

bridge("br-reg")
----------------
 0. ip,in_port=3, priority 100, cookie 0x22050003
    resubmit(,5)
 5. tcp,tp_dst=80, priority 100, cookie 0x22050004
    set_field:0x2/0x2->reg0
    resubmit(,10)
10. ip,reg0=0/0x1, priority 80, cookie 0x22050009
    drop

Final flow: tcp,reg0=0x2,in_port=3,vlan_tci=0x0000,dl_src=00:00:00:00:00:0c,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.30,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,tp_src=40000,tp_dst=80,tcp_flags=syn
Megaflow: recirc_id=0,eth,tcp,in_port=3,nw_frag=no,tp_dst=80
Datapath actions: drop
```

Read the four `Final flow:` register values together, because they are the whole result: `0x3`, `0x1`, `0x3`, `0x2`. Two tables that never refer to each other produced every combination of two bits, and table 10 distinguished all of them.

Trace three and trace four are the ones that make this a demonstration rather than an assertion. Trace three arrives on port 2 and still reaches `reg0=0x3`, which shows bit 0 means "trusted class" rather than "port 1". Trace four sets bit 1 exactly as trace one did, reaching `reg0=0x2`, and is dropped anyway. Without trace four you could not tell whether table 10 was reading bit 0 at all, because every other trace has bit 0 set and would behave identically under a rule that ignored it. A test that only ever exercises the passing case cannot tell you which field the pass depended on.

Notice also that the megaflows differ in a way that follows the logic. The three TCP traces carry `tp_dst=80` because the destination port is exactly what decided whether bit 1 got written. The ICMP trace carries no TCP dependency at all, because ICMP never reached the rule that tests it. Translation records the packet fields the decision actually consulted, not the register that carried the conclusion.

One register carried two unrelated facts, each written by a different table without knowledge of the other, and each testable independently. This is the idiom that lets a production pipeline carry a dozen decisions in one field.

That idiom has a discipline attached, and it matters at scale. Bits in a shared register are a namespace: if two stages both decide to use bit 3 for different purposes, they will silently corrupt each other. Real pipelines keep an allocation table, and you should write one for any pipeline you build:

| Bits | Meaning | Written by | Read by |
|---|---|---|---|
| `reg0[0]` | arrived from a trusted local port | table 0, ports 1 and 2 | table 10, all three rules |
| `reg0[1]` | destination is TCP port 80 | table 5 | table 10, the two trusted rules |
| `reg0[2..31]` | unallocated | | |

Evidence type: four complete `ofproto/trace` simulations covering every combination of the two bits. A final register value other than `0x3`, `0x1`, `0x3`, and `0x2` respectively, the port 2 trace failing to set bit 0, or the port 3 trace reaching any action other than `drop`, would disprove the prediction.

## Experiment 6: `move` copies variable input

Question: can one rule copy two different ingress values and let a later table distinguish them?

Prediction: port 1 becomes `reg1=1` and selects port 3; port 2 becomes `reg1=2` and selects port 4.

State walk: one `move` copies the current 16-bit OpenFlow ingress-port value into the low half of `reg1`; table 10 compares that copied value; translation resolves the two selected OpenFlow outputs to different datapath ports.

`load` writes a constant. `move` copies the current contents of one field into another, which is how a register captures something about the packet rather than something you decided in advance. `move` requires equal-width slices and uses overlap-safe copy semantics, confirmed at `lib/meta-flow.c:2655-2678`.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22060001,table=0,priority=100,ip actions=move:NXM_OF_IN_PORT[]->NXM_NX_REG1[0..15],resubmit(,10)
cookie=0x22060002,table=0,priority=0 actions=drop
cookie=0x22060003,table=10,priority=100,ip,reg1=0x1 actions=output:3
cookie=0x22060004,table=10,priority=100,ip,reg1=0x2 actions=output:4
cookie=0x22060005,table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0c,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.30,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0c,nw_src=10.0.0.10,nw_dst=10.0.0.30,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip, priority 100, cookie 0x22060001
    move:NXM_OF_IN_PORT[]->NXM_NX_REG1[0..15]
     -> NXM_NX_REG1[0..15] is now 0x1
    resubmit(,10)
10. ip,reg1=0x1, priority 100, cookie 0x22060003
    output:3

Final flow: icmp,reg1=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0c,nw_src=10.0.0.10,nw_dst=10.0.0.30,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 4
$ sudo ovs-appctl ofproto/trace br-reg "in_port=2,eth_src=00:00:00:00:00:0b,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip, priority 100, cookie 0x22060001
    move:NXM_OF_IN_PORT[]->NXM_NX_REG1[0..15]
     -> NXM_NX_REG1[0..15] is now 0x2
    resubmit(,10)
10. ip,reg1=0x2, priority 100, cookie 0x22060004
    output:4

Final flow: icmp,reg1=0x2,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=2,nw_frag=no
Datapath actions: 5
```

This demonstrates variable copying rather than a hard-coded constant, and that `reg0` has no privileged meaning anywhere in OVS. `reg1` works exactly the same way; any special role a register plays in a given pipeline was assigned by whoever wrote that pipeline's rules, not by OVS.

Evidence type: two complete `ofproto/trace` simulations. Either trace showing the other ingress value in `reg1`, or failing to produce its predicted action, would disprove the prediction.

## Experiment 7: `xreg` and `xxreg` are aliases

Question: does writing one wider field change multiple numbered registers?

Prediction: writing `xreg0` changes `reg0` and `reg1`; writing `xxreg0` changes `reg0` through `reg3`.

State walk: the first wide write updates the two numbered-register views that alias its 64 bits; the second updates the four views that alias its 128 bits; a deliberately invalid field name is rejected before installation.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22070001,table=0,priority=100,ip,in_port=1 actions=load:0xaaaaaaaabbbbbbbb->OXM_OF_PKT_REG0[],resubmit(,10)
cookie=0x22070002,table=0,priority=0 actions=drop
cookie=0x22070003,table=10,priority=100,ip actions=output:2
cookie=0x22070004,table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22070001
    set_field:0xaaaaaaaabbbbbbbb->xreg0
    resubmit(,10)
10. ip, priority 100, cookie 0x22070003
    output:2

Final flow: icmp,reg0=0xaaaaaaaa,reg1=0xbbbbbbbb,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22070005,table=0,priority=100,ip,in_port=1 actions=load:0x11111111222222223333333344444444->NXM_NX_XXREG0[],resubmit(,10)
cookie=0x22070006,table=0,priority=0 actions=drop
cookie=0x22070007,table=10,priority=100,ip actions=output:2
cookie=0x22070008,table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22070005
    set_field:0x11111111222222223333333344444444->xxreg0
    resubmit(,10)
10. ip, priority 100, cookie 0x22070007
    output:2

Final flow: icmp,reg0=0x11111111,reg1=0x22222222,reg2=0x33333333,reg3=0x44444444,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-reg "table=0,ip,in_port=1 actions=load:0xaaaaaaaabbbbbbbb->NXM_NX_XREG0[],resubmit(,10)"
ovs-ofctl: NXM_NX_XREG0[]: unknown field `NXM_NX_XREG0'
```

One action wrote one 64-bit field, and two numbered registers changed: the high half of the value landed in `reg0`, the low half in `reg1`. The 128-bit write similarly split across `reg0` through `reg3`. Notice the token used above for the 64-bit write is `OXM_OF_PKT_REG0`, not `NXM_NX_XREG0`; the 64-bit extended registers use OXM naming rather than Nicira naming, which is exactly the historical split explained earlier, and the parser rejects the Nicira-style name outright. The 128-bit extension does use an NXM-style name, `NXM_NX_XXREG0`.

The practical warning: if your pipeline uses `reg1` for something, and some other stage writes `xreg0`, that stage has just destroyed your `reg1` without ever naming it. A writer that owns `xreg0` also owns numbered registers 0 and 1; a writer that owns `xxreg0` also owns registers 0 through 3. Add the extended-register names to your allocation table, not just the numbered ones.

Evidence type: two complete trace simulations for the valid aliases plus a live parser rejection for the invalid name. Different numbered-register values, or acceptance of `NXM_NX_XREG0`, would disprove the prediction.

## Experiment 8: patch-boundary reset, simulation and live proof

Question: does a value written on `br-reg` remain visible when a patch port carries the packet into `br-reg2`?

Prediction: the peer pipeline sees zero. The caller's final trace state is restored to `0xabcd` after the nested peer translation returns, even though the peer genuinely saw zero.

State walk: `br-reg` writes `0xabcd` and outputs to its patch; patch processing constructs fresh peer metadata for `br-reg2`; the peer's zero rule is selected; nested translation then returns to the caller and restores its saved working state. The live half sends real packets and reads synchronized counters on the peer bridge.

Everything so far showed a register surviving from table to table on one bridge. Now find the boundary where it does not survive, because knowing that boundary is what separates using registers from guessing with them. The boundary is the OpenFlow switch itself: a register is scoped to one pipeline traversal of one bridge. Send the packet to a different bridge, and its registers start again at zero.

```topology
 ns-a 10.0.0.10     br-reg                           br-reg2
 p-a---v-a(1)       patch0(10)================patch1(10)
                    secure, OF15                secure, OF15

 br-reg writes reg0=0xabcd. br-reg2 tests 0xabcd and zero.
 br-reg2 and both patch ports exist only for this experiment.
```

A patch port is a virtual cable between two OVS bridges, the software equivalent of a physical cable between two switches.

```bash
$ sudo ovs-vsctl add-br br-reg2 -- set Bridge br-reg2 fail_mode=secure protocols=OpenFlow15
$ sudo ovs-vsctl add-port br-reg patch0 -- set Interface patch0 type=patch options:peer=patch1 ofport_request=10
$ sudo ovs-vsctl add-port br-reg2 patch1 -- set Interface patch1 type=patch options:peer=patch0 ofport_request=10
$ sudo ovs-vsctl get Interface patch0 ofport
10
$ sudo ovs-vsctl get Interface patch1 ofport
10
```

Both patch ports requested OpenFlow port 10, and both got it. The same number on two bridges is not a conflict: OpenFlow port numbers are scoped to one bridge, so each bridge has its own independent port 10.

On the first bridge, load a distinctive value into `reg0` and send the packet across the patch port. On the second bridge, install two rules that report which value arrived: a high-priority rule for the value that was loaded, and a lower-priority rule for zero. Give each a distinct cookie so you can identify exactly which rule matched, both in the trace and in the counters.

The patch transition clears registers, OpenFlow metadata, tunnel metadata, and current conntrack metadata before entering the peer bridge; that clearing is in `patch_port_output`, confirmed at `ofproto/ofproto-dpif-xlate.c:3973-3997`, which memsets the caller's registers and calls `clear_conntrack(ctx)` in the same function. The caller's saved state is restored after the nested peer translation returns, confirmed at `ofproto/ofproto-dpif-xlate.c:4042-4068`.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg2
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22080001,table=0,priority=100,ip,in_port=1 actions=load:0xabcd->NXM_NX_REG0[],output:10
cookie=0x22080002,table=0,priority=0 actions=drop
EOF
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg2 - <<'EOF'
cookie=0x22080003,table=0,priority=200,ip,reg0=0xabcd actions=drop
cookie=0x22080004,table=0,priority=100,ip,reg0=0 actions=drop
cookie=0x22080005,table=0,priority=0 actions=drop
EOF
```

Both rules on `br-reg2` drop, so the outcome is not about forwarding. The question is purely which rule the second bridge selects. This experiment runs in two stages because they are two different kinds of evidence. Stage A traces the packet to explain the mechanism. Stage B sends real packets and reads synchronized counters to prove the mechanism governs live traffic. Neither stage alone is sufficient: a trace cannot prove a packet moved, and a counter cannot explain why.

### Stage A: the trace, which explains the mechanism

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22080001
    set_field:0xabcd->reg0
    output:10

bridge("br-reg2")
-----------------
 0. ip,reg0=0, priority 100, cookie 0x22080004
    drop

Final flow: icmp,reg0=0xabcd,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: drop
```

Be precise about what kind of result this is. The block above is `ofproto/trace` output, which is simulation, exactly as stated in Experiment 1. It explains the mechanism authoritatively; it does not prove a real packet moved. Stage B below supplies the live evidence.

The trace shows two bridge sections. In `bridge("br-reg")`, the load ran and the packet went out the patch port. In `bridge("br-reg2")`, the packet matched `reg0=0`, at priority 100, and was dropped. The priority-200 rule for `reg0=0xabcd` was not selected, even though it had the higher priority, because on the second bridge `reg0` was genuinely zero. The register's value did not cross.

Now notice the apparent contradiction, because it teaches something important. The `Final flow:` line still says `reg0=0xabcd`. How can the register be both `0xabcd`, on the peer bridge's own lookup, and zero?

The answer is a save, clear, and restore sequence inside the translator. When translation crosses the patch port, OVS snapshots the calling bridge's state, clears the registers and other bridge-local metadata for entry into the peer bridge, runs the peer's lookup against that cleared state, and then restores the caller's snapshot when the nested translation returns. `Final flow:` reports the end state of the caller's restored translation state, not what the peer bridge matched on. The second bridge's own lookup, shown in its own bridge section above, is the authoritative answer for what the peer saw, and it saw zero. This is why the final display alone can never prove the peer preserved a register: it would print `0xabcd` either way, because it is reporting the caller's restored state, not the peer's.

One honest qualification, so you are not surprised later: registers do have OpenFlow control-plane encodings, so a capture of an OpenFlow control connection between a controller and OVS can legitimately contain register matches and values. The claim in this experiment is about the forwarded data plane, not about every wire in the system.

### Stage B: live packets, which prove it governs real traffic

Send real packets, using a neighbor entry installed fresh for this experiment rather than assumed from an earlier one, since earlier experiments' ARP state is not something this experiment should depend on:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-appctl dpctl/del-flows
$ sudo ip netns exec ns-a ip neigh replace 10.0.0.20 lladdr 00:00:00:00:00:0b dev p-a nud permanent
$ sudo ip netns exec ns-a ip neigh show dev p-a
10.0.0.20 lladdr 00:00:00:00:00:0b PERMANENT
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-reg2
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x22080003, duration=6.056s, table=0, n_packets=0, n_bytes=0, idle_age=6, priority=200,ip,reg0=0xabcd actions=drop
 cookie=0x22080004, duration=6.056s, table=0, n_packets=0, n_bytes=0, idle_age=6, priority=100,ip,reg0=0 actions=drop
 cookie=0x22080005, duration=6.056s, table=0, n_packets=0, n_bytes=0, idle_age=6, priority=0 actions=drop
```

Both counters start at zero. Send the packets. Expect the ping to fail completely, because both rules on the second bridge drop; that is the experiment's design, not a fault:

```bash
$ sudo ip netns exec ns-a ping -c 2 -W 1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 0 received, 100% packet loss, time 1022ms
```

Now synchronize the statistics and read which rule the real packets hit:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-reg2
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x22080003, duration=8.603s, table=0, n_packets=0, n_bytes=0, idle_age=8, priority=200,ip,reg0=0xabcd actions=drop
 cookie=0x22080004, duration=8.603s, table=0, n_packets=2, n_bytes=196, idle_age=1, priority=100,ip,reg0=0 actions=drop
 cookie=0x22080005, duration=8.603s, table=0, n_packets=0, n_bytes=0, idle_age=8, priority=0 actions=drop
```

That is the measurement. Two real packets crossed the patch port into `br-reg2`, and both matched cookie `0x22080004`, the `reg0=0` rule. The `reg0=0xabcd` rule, cookie `0x22080003`, is still at `n_packets=0` despite having the higher priority. Priority only decides between rules that both match, and on the second bridge the `0xabcd` rule never matched at all, because `reg0` really was zero there.

What would have disproved the prediction: any nonzero count on cookie `0x22080003`. That would have meant the value crossed the boundary. It did not.

This result concerns the forwarded data plane specifically. A data-plane capture on a veth, a physical underlay interface, or a tunnel cannot recover a numbered register unless policy explicitly encodes selected information into a field that actually gets transmitted. Registers are not automatically among those fields.

Now remove the second bridge and its patch port, so the base topology returns to exactly what it was before this experiment:

```bash
$ sudo ovs-vsctl del-br br-reg2
$ sudo ovs-vsctl --if-exists del-port br-reg patch0
$ sudo ovs-vsctl list-ports br-reg
v-a
v-b
v-c
v-d
```

Removing `br-reg2` deletes `patch1` along with it, but `patch0` lives on `br-reg` and is not automatically removed just because its peer bridge is gone; it must be deleted explicitly, or it would linger into Experiment 9 as leftover topology that experiment does not need. `list-ports br-reg` confirms only the four original ports remain.

Evidence type for the live half: synchronized live counters, which is the strongest evidence type used against this specific claim in the entire lab. Two honest limits on how far to generalize the result. First, a patch port is not the only kind of internal boundary: `write_actions` defers a write to the action set rather than executing it immediately, and group buckets and `clone` save and restore metadata around their own contents, so "same bridge" does not mean every inner write escapes to the surrounding pipeline; Experiment 10 measures all three. Second, the conntrack continuation created by `ct(table=N)` deliberately freezes and restores the register bank rather than resetting it; Lab 23 measures that case across two physical machines using a Geneve tunnel instead of a patch port, where the consequences of forgetting this boundary are considerably larger.

## Experiment 9: normalize ingress classes to one policy

Question: can two source ports share one downstream policy while a third, untrusted source is denied, without the policy table needing to know how many trusted ports exist?

Prediction: ports 1 and 2 both reach dedicated egress port 4; port 3 is dropped. Port 4 is deliberately not a source, avoiding the ordinary output-to-ingress suppression that a later part of this experiment demonstrates on purpose.

State walk: table 0 assigns the same trusted class to ports 1 and 2, and a different class to port 3; table 10 admits only the trusted class; table 20 sends admitted packets to the dedicated egress port. A separate negative trace deliberately outputs to an ingress port to expose hairpin suppression.

A fair objection to Experiment 4: the bit set there came purely from `in_port=1`, and `in_port` was still available for table 10 to read directly. That earlier experiment demonstrated the mechanism, but it did not justify using a register at all. Here is a case where the register does real work.

For a case where a register is not just convenient but the only correct choice, see the two proofs at the top of this lab.

Ports 1 and 2 are trusted, port 3 is untrusted, and port 4 is the destination the trusted traffic is allowed to reach. The policy table should not care which specific port a packet came from, only which class it belongs to. Table 0 normalizes many ports into one class identifier; the policy table matches only the class.

A naming caution before the rules: this lab calls the value in `reg0[0..3]` an ingress class, not a "trust zone." OVS has an unrelated and very specific concept called a conntrack zone, written `ct(zone=N)`, which Lab 23 uses heavily. The low nibble here is an arbitrary number whose meaning you invented; it has nothing to do with conntrack zones, and the two must never be confused.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22090001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
cookie=0x22090002,table=0,priority=100,ip,in_port=2 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
cookie=0x22090003,table=0,priority=100,ip,in_port=3 actions=load:0x2->NXM_NX_REG0[0..3],resubmit(,10)
cookie=0x22090004,table=0,priority=0 actions=drop
cookie=0x22090005,table=10,priority=100,ip,reg0=0x1/0xf actions=resubmit(,20)
cookie=0x22090006,table=10,priority=100,ip,reg0=0x2/0xf actions=drop
cookie=0x22090007,table=10,priority=0 actions=drop
cookie=0x22090008,table=20,priority=100,ip actions=output:4
cookie=0x22090009,table=20,priority=0 actions=drop
EOF
```

Class 1 is trusted, class 2 is not. Trace a packet from each of the three source ports, each using that namespace's own MAC and IP address and a realistic `nw_ttl=64`; if you omit the TTL, `ofproto/trace` synthesizes a packet with `nw_ttl=0`, which no real host would send. Every trace is shown with its final `Datapath actions:` line, because that line is the only one that tells you whether the packet actually had an egress:

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22090001
    set_field:0x1/0xf->reg0
    resubmit(,10)
10. ip,reg0=0x1/0xf, priority 100, cookie 0x22090005
    resubmit(,20)
20. ip, priority 100, cookie 0x22090008
    output:4

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 5
$ sudo ovs-appctl ofproto/trace br-reg "in_port=2,eth_src=00:00:00:00:00:0b,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=2, priority 100, cookie 0x22090002
    set_field:0x1/0xf->reg0
    resubmit(,10)
10. ip,reg0=0x1/0xf, priority 100, cookie 0x22090005
    resubmit(,20)
20. ip, priority 100, cookie 0x22090008
    output:4

Final flow: icmp,reg0=0x1,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=2,nw_frag=no
Datapath actions: 5
$ sudo ovs-appctl ofproto/trace br-reg "in_port=3,eth_src=00:00:00:00:00:0c,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.30,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=3,vlan_tci=0x0000,dl_src=00:00:00:00:00:0c,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.30,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=3, priority 100, cookie 0x22090003
    set_field:0x2/0xf->reg0
    resubmit(,10)
10. ip,reg0=0x2/0xf, priority 100, cookie 0x22090006
    drop

Final flow: icmp,reg0=0x2,in_port=3,vlan_tci=0x0000,dl_src=00:00:00:00:00:0c,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.30,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=3,nw_frag=no
Datapath actions: drop
```

Read the last line of each. Ports 1 and 2 both produced `Datapath actions: 5`, the datapath port behind OpenFlow port 4 in this run, so both were really forwarded to the same destination despite arriving on different ports: same table 10 rule, same table 20 rule, same final egress, because both normalized to class 1. Port 3 landed in class 2 and produced `Datapath actions: drop` before ever reaching table 20. The `5` versus `output:4` mismatch is the same OpenFlow-versus-datapath numbering difference introduced in Experiment 1, not an error.

Now use live counters. The pings will not receive replies, because this experiment installs no return path from port 4; the request counters are the evidence being tested, not the ping's own success.

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-appctl dpctl/del-flows
$ sudo ip netns exec ns-a ip neigh replace 10.0.0.40 lladdr 00:00:00:00:00:0d dev p-a nud permanent
$ sudo ip netns exec ns-b ip neigh replace 10.0.0.40 lladdr 00:00:00:00:00:0d dev p-b nud permanent
$ sudo ip netns exec ns-c ip neigh replace 10.0.0.40 lladdr 00:00:00:00:00:0d dev p-c nud permanent
$ sudo ip netns exec ns-a ping -c 1 -W 1 10.0.0.40
PING 10.0.0.40 (10.0.0.40) 56(84) bytes of data.

--- 10.0.0.40 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns-b ping -c 1 -W 1 10.0.0.40
PING 10.0.0.40 (10.0.0.40) 56(84) bytes of data.

--- 10.0.0.40 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns-c ping -c 1 -W 1 10.0.0.40
PING 10.0.0.40 (10.0.0.40) 56(84) bytes of data.

--- 10.0.0.40 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-reg
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x22090001, duration=10.053s, table=0, n_packets=1, n_bytes=98, idle_age=3, priority=100,ip,in_port=1 actions=set_field:0x1/0xf->reg0,resubmit(,10)
 cookie=0x22090002, duration=10.053s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=100,ip,in_port=2 actions=set_field:0x1/0xf->reg0,resubmit(,10)
 cookie=0x22090003, duration=10.053s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,in_port=3 actions=set_field:0x2/0xf->reg0,resubmit(,10)
 cookie=0x22090004, duration=10.053s, table=0, n_packets=6, n_bytes=252, idle_age=0, priority=0 actions=drop
 cookie=0x22090005, duration=10.053s, table=10, n_packets=2, n_bytes=196, idle_age=2, priority=100,ip,reg0=0x1/0xf actions=resubmit(,20)
 cookie=0x22090006, duration=10.053s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,reg0=0x2/0xf actions=drop
 cookie=0x22090007, duration=10.053s, table=10, n_packets=0, n_bytes=0, idle_age=10, priority=0 actions=drop
 cookie=0x22090008, duration=10.053s, table=20, n_packets=2, n_bytes=196, idle_age=2, priority=100,ip actions=output:4
 cookie=0x22090009, duration=10.053s, table=20, n_packets=0, n_bytes=0, idle_age=10, priority=0 actions=drop
```

The relevant invariant is table 20 counting two trusted requests and the class-2 rule counting one untrusted request. The table-0 miss rule also counted neighbor-resolution traffic generated by the destination when it attempted replies to the pings; that traffic is not part of the IPv4 class assertion and is not something you need to control for here.

The value here is not that the register stored information that would otherwise be lost; `in_port` was directly available the whole time. The value is that the register stored a conclusion rather than a fact. Table 10 contains three rules, two policy rules and a priority-0 miss rule, and it would still contain those same three rules if there were fifty trusted ports instead of two. Without the register, and holding this literal design fixed, the policy table would need one rule per port, and every port added anywhere would require editing the policy table. Be careful how far you carry that claim: it holds for this shape, where every port converges on one shared policy table. A design that keeps ports of the same class on separate table paths reaches the same result without a register, and Lab 25 measures both shapes side by side rather than assuming either wins. Be precise about what was and was not saved: the per-port mapping rules did not disappear, there are still three of them in table 0, and adding a fifty-first port still means adding a rule there. What the register buys is that the mapping lives in exactly one place and the policy lives in another, so growth in the port list does not multiply the policy rules. The classification stage and the policy stage can now be edited independently.

### Why not output to port 2? Hairpin suppression

OVS suppresses an ordinary literal output to the packet's current ingress port. The special `in_port` output requests intentional hairpin behavior instead. This is documented at `Documentation/ref/ovs-actions.7.rst:456-499` and implemented in `xlate_output_action` at `ofproto/ofproto-dpif-xlate.c:5400-5457`, where the translator performs an ordinary output only `if (port != ctx->xin->flow.in_port.ofp_port)`, and otherwise reports the suppression instead.

See the failure on purpose. Rebuild the pipeline so that a trusted port doubles as its own egress, and trace a packet arriving on exactly that port:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x2209f001,table=0,priority=100,ip,in_port=2 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
cookie=0x2209f002,table=0,priority=0 actions=drop
cookie=0x2209f003,table=10,priority=100,ip,reg0=0x1/0xf actions=resubmit(,20)
cookie=0x2209f004,table=10,priority=0 actions=drop
cookie=0x2209f005,table=20,priority=100,ip actions=output:2
cookie=0x2209f006,table=20,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=2,eth_src=00:00:00:00:00:0b,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=2, priority 100, cookie 0x2209f001
    set_field:0x1/0xf->reg0
    resubmit(,10)
10. ip,reg0=0x1/0xf, priority 100, cookie 0x2209f003
    resubmit(,20)
20. ip, priority 100, cookie 0x2209f005
    output:2
     >> skipping output to input port

Final flow: icmp,reg0=0x1,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=2,nw_frag=no
Datapath actions: drop
```

Every table matched exactly as intended. The register was written correctly, table 10 selected the trusted branch correctly, and table 20 selected its rule correctly. The classification worked perfectly, and the packet still went nowhere: `>> skipping output to input port`, then `Datapath actions: drop`.

Four things follow. An ordinary literal output to the packet's current ingress port is suppressed silently; it is not an error and produces no warning in the flow table, the action is simply not performed. If you genuinely want a packet to leave through the port it arrived on, called hairpin forwarding, use the special `in_port` output rather than the literal port number. Calling this a "hairpin drop" is loose phrasing, because the suppression applies only to that one copy: if an action list contains other outputs, those still happen, and only the copy back to ingress is lost. And notice how a truncated trace would have lied to you here. The table walk alone looks like success at every single step. Only the final `Datapath actions:` line reveals that nothing was actually forwarded, which is exactly why every trace in this lab is shown with that line included, never cropped off.

Restore the working pipeline before continuing to Experiment 10:

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22090001,table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
cookie=0x22090002,table=0,priority=100,ip,in_port=2 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
cookie=0x22090003,table=0,priority=100,ip,in_port=3 actions=load:0x2->NXM_NX_REG0[0..3],resubmit(,10)
cookie=0x22090004,table=0,priority=0 actions=drop
cookie=0x22090005,table=10,priority=100,ip,reg0=0x1/0xf actions=resubmit(,20)
cookie=0x22090006,table=10,priority=100,ip,reg0=0x2/0xf actions=drop
cookie=0x22090007,table=10,priority=0 actions=drop
cookie=0x22090008,table=20,priority=100,ip actions=output:4
cookie=0x22090009,table=20,priority=0 actions=drop
EOF
```

Evidence type: complete simulations for all three source classes, synchronized live counters for the two trusted packets and one denied packet, and a complete negative hairpin trace including its final `Datapath actions:` line. A trusted trace or counter failing to reach port 4, an untrusted packet reaching table 20, or a literal output-to-ingress producing a real datapath output, would disprove the prediction. That is the general shape of the argument for using a register at all: reach for one when a later stage should depend on a conclusion rather than on the raw fields behind it.

## Experiment 10: action timing, isolation, and the stack

This experiment replaces a purely reading-based lifetime summary with four practical, live traces. The action list, the action set, the group action, the clone action, and the explicit stack are five distinct mechanisms, documented starting at `Documentation/ref/ovs-actions.7.rst:55-126` for action lists and sets, `Documentation/ref/ovs-actions.7.rst:851-897` for groups, and `Documentation/ref/ovs-actions.7.rst:1948-2006` for clone and the stack actions together.

### Stage A: action-set writes are delayed

Question: does `write_actions` make `reg0=1` visible to the very next table immediately?

Prediction: table 10 sees zero; the action set writes 1 only after table traversal ends.

State walk: `write_actions` adds the register write to a delayed action set rather than executing it now; `goto_table` reaches table 10 before that write executes; table 10 selects its zero rule; the accumulated action set runs only after table traversal completes.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22100001,table=0,priority=100,ip,in_port=1 actions=write_actions(load:0x1->NXM_NX_REG0[]),goto_table:10
cookie=0x22100002,table=0,priority=0 actions=drop
cookie=0x22100003,table=10,priority=100,ip,reg0=0 actions=write_actions(output:2)
cookie=0x22100004,table=10,priority=100,ip,reg0=0x1 actions=write_actions(output:3)
cookie=0x22100005,table=10,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22100001
    write_actions(set_field:0x1->reg0)
     -> action set is empty
    goto_table:10
    10. ip,reg0=0, priority 100, cookie 0x22100003
            write_actions(output:2)
             -> action set is: set_field:0x1->reg0,output:2
--. Executing action set:
    set_field:0x1->reg0
    output:2

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
```

Immediate action lists, everywhere else in this lab, execute in the order they are written. Action-set work is different: it accumulates and executes only at the end of table traversal. Table 10 selected the `reg0=0` rule, not the `reg0=0x1` rule, because at the moment table 10 made its decision the write from table 0 was still sitting unexecuted in the action set. Port 2 was therefore chosen precisely because `reg0` was still zero; the `reg0=0x1` rule never fired at all. Only after the pipeline finished choosing table 10's rule did OVS execute the composed action set, at which point `reg0` finally became 1, too late to affect any match.

Read the `action set is empty` line at the right strength, because it is easy to over-read. It does not prove the write was discarded or deferred. `xlate_report_action_set` at `ofproto/ofproto-dpif-xlate.c:849-867` builds the executable action list with `ofpacts_execute_action_set` and then prints "empty" whenever that list has zero size. An action set holding a `set_field` and no output action produces an empty executable list, so the message appears whether or not the write was recorded. The write was in fact recorded the moment `write_actions` ran: `xlate_write_actions__` at `:6092` appends it to `ctx->action_set`. The trace confirms this itself two lines later, where the set prints as `set_field:0x1->reg0,output:2` once an output joins it. The evidence that the write was deferred is the rule table 10 actually selected, not the wording of that one line. The source executes the composed set in `xlate_action_set`, confirmed at `ofproto/ofproto-dpif-xlate.c:6101-6121`.

### Stage B: group buckets restore metadata

Question: does a register write inside a group bucket escape into the caller after the group returns?

Prediction: table 10, reached from inside the bucket, sees 1 and outputs to port 2; table 20, reached after the group returns, sees a restored zero and outputs to port 3.

State walk: the group saves the caller's metadata before running its bucket; the bucket writes 1 and resubmits to table 10, whose output is retained; when the group returns, it restores the caller's original zero register; table 20 then selects its own zero rule.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-ofctl -O OpenFlow15 del-groups br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 add-group br-reg "group_id=1,type=all,bucket=load:0x1->NXM_NX_REG0[],resubmit(,10)"
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22100011,table=0,priority=100,ip,in_port=1 actions=group:1,resubmit(,20)
cookie=0x22100012,table=0,priority=0 actions=drop
cookie=0x22100013,table=10,priority=100,ip,reg0=0x1 actions=output:2
cookie=0x22100014,table=10,priority=0 actions=drop
cookie=0x22100015,table=20,priority=100,ip,reg0=0 actions=output:3
cookie=0x22100016,table=20,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22100011
    group:1
    bucket 0
            set_field:0x1->reg0
            resubmit(,10)
        10. ip,reg0=0x1, priority 100, cookie 0x22100013
            output:2
    resubmit(,20)
20. ip,reg0=0, priority 100, cookie 0x22100015
    output:3

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3,4
```

Both outputs happen: `Datapath actions: 3,4` shows the packet leaving twice, once from inside the bucket and once after the group returns. But the bucket's register write is isolated from the caller: table 20, reached by the `resubmit(,20)` that follows the `group:1` action, sees `reg0=0`, not the 1 that the bucket wrote. `Final flow: unchanged` is the trace's own way of confirming that nothing about the caller's working state was permanently altered by the excursion into the bucket.

### Stage C: `clone` restores caller metadata

Question: does a register write inside `clone` escape into the code that follows it?

Prediction: the cloned branch sees 1; the caller resumes with zero.

State walk: `clone` saves the caller's metadata, runs a nested branch that writes 1 and reaches table 10, then restores the caller's original state before the following `resubmit` reaches table 20.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-ofctl -O OpenFlow15 del-groups br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22100021,table=0,priority=100,ip,in_port=1 actions=clone(load:0x1->NXM_NX_REG0[],resubmit(,10)),resubmit(,20)
cookie=0x22100022,table=0,priority=0 actions=drop
cookie=0x22100023,table=10,priority=100,ip,reg0=0x1 actions=output:2
cookie=0x22100024,table=10,priority=0 actions=drop
cookie=0x22100025,table=20,priority=100,ip,reg0=0 actions=output:3
cookie=0x22100026,table=20,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22100021
    clone(set_field:0x1->reg0,resubmit(,10))
    set_field:0x1->reg0
    resubmit(,10)
    10. ip,reg0=0x1, priority 100, cookie 0x22100023
            output:2
    resubmit(,20)
20. ip,reg0=0, priority 100, cookie 0x22100025
    output:3

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3,4
```

Like a group bucket, `clone` isolates the working metadata around its nested actions: the value written inside the clone is visible to table 10 inside that clone, and gone by the time table 20 runs afterward. The result looks identical to Stage B's `Datapath actions: 3,4`.

Do not read that identical result as an identical guarantee, because the two mechanisms isolate different amounts of state. `clone` saves and replaces the whole working context: `xretain_state_save` at `ofproto/ofproto-dpif-xlate.c:519-533` stores the old flow, the old stack, and the old action set, and installs fresh stubs for the latter two. A group bucket saves much less. `xlate_group_bucket` saves `ctx->xin->flow` at `:4691` and the MPLS flag, and nothing else. The in-tree comment at `:4712-4719` states the consequence directly:

```c
     * Note that group buckets are action sets, hence they cannot modify the
     * main action set.  Also any stack actions are ignored when executing an
     * action set, so group buckets cannot directly change the stack either.
     * However, we do allow resubmit actions in group buckets, which could
     * recursively execute actions that do modify the action set or change the
     * stack.  The controller must be careful about what it does to the
     * action_set and stack in the tables resubmitted to from group buckets. */
```

So an ordinary field write is isolated by both, which is what Stages B and C measure and what they correctly show. A `push` executed in a table that a group bucket resubmits to is not isolated: it survives into the caller's stack, where the same `push` inside a `clone` would not. If your pipeline only writes fields inside these constructs the distinction never surfaces. If it manipulates the stack from a table reached through a group bucket, it matters, and the source comment above is telling you to be careful for exactly this reason.

### Stage D: stack push and pop explicitly restore a value

Question: can the OVS action stack save one register value while the pipeline temporarily uses another, and then explicitly restore it?

Prediction: table 10 sees `0x34`; after `pop`, table 20 sees the original `0x12`.

State walk: table 0 writes `0x12`, pushes it onto the stack, overwrites the register with a temporary value `0x34`, and resubmits; after table 10 makes its decision, `pop` explicitly restores `0x12`; table 20 verifies the restored value.

The stack is separate, explicit, last-in-first-out storage. It is not another alias of the register bank, and unlike group and clone isolation, restoration here happens only because the flow rule explicitly asked for it with `pop`.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-reg
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-reg - <<'EOF'
cookie=0x22100031,table=0,priority=100,ip,in_port=1 actions=load:0x12->NXM_NX_REG0[],push:NXM_NX_REG0[],load:0x34->NXM_NX_REG0[],resubmit(,10),pop:NXM_NX_REG0[],resubmit(,20)
cookie=0x22100032,table=0,priority=0 actions=drop
cookie=0x22100033,table=10,priority=100,ip,reg0=0x34 actions=output:2
cookie=0x22100034,table=10,priority=0 actions=drop
cookie=0x22100035,table=20,priority=100,ip,reg0=0x12 actions=output:3
cookie=0x22100036,table=20,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100, cookie 0x22100031
    set_field:0x12->reg0
    push:NXM_NX_REG0[]
    set_field:0x34->reg0
    resubmit(,10)
    10. ip,reg0=0x34, priority 100, cookie 0x22100033
            output:2
    pop:NXM_NX_REG0[]
     -> NXM_NX_REG0[] is now 0x12
    resubmit(,20)
20. ip,reg0=0x12, priority 100, cookie 0x22100035
    output:3

Final flow: icmp,reg0=0x12,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3,4
```

These four stages are why "same bridge" is not, by itself, a complete lifetime rule. Immediate resubmit preserves the working value, which is what every earlier experiment in this lab relied on. Action-set writes are delayed until the pipeline finishes. Group and clone restore the caller's metadata automatically around their own nested contents. Stack restoration happens only when policy explicitly pops the value it earlier pushed. Lab 23 adds one more mechanism to this list: a conntrack continuation, created by `ct(table=N)`, which freezes and later restores registers rather than clearing them the way a patch port does.

Evidence type: four complete `ofproto/trace` simulations. Seeing 1 in Stage A's table 10, a leaked value of 1 in either Stage B's or Stage C's table 20, a stack result other than the restored `0x12` in Stage D, or different final datapath actions in any stage, would disprove the corresponding prediction.

## Corrected lifetime reference

A single "crosses to another bridge" column would be too blunt, because the boundaries below work by genuinely different mechanisms. A patch port clears state; a conntrack continuation restores it; a tunnel serializes only what a tunnel action explicitly put on the wire. These need separate columns.

Read the columns with their evidence in mind, because they are not all backed by the same thing. This lab contains no tunnel, no connection tracking, and no second host, as stated at the top of the document. So the first three columns are measured here, by the experiments named in each row, and the last three are forward references to Lab 24, which builds the two-chassis Geneve topology and the conntrack pipeline that prove them. They are stated here because the table is only useful whole, not because this lab established them. Where a row carries no citation and no experiment number, treat it as a claim you have not yet seen proved.

| State or mechanism | Same immediate `resubmit` | `group` bucket | `clone` | Patch to another bridge | `ct(table=N)` continuation, Lab 24 | Plain Geneve output, Lab 24 | Explicit mapped Geneve option, Lab 24 |
|---|---|---|---|---|---|---|---|
| Numbered register value, Experiments 1 and 8 | preserved | caller's value restored after the bucket, Stage B | caller's value restored after the clone, Stage C | peer starts fresh at zero | frozen and restored | not automatically serialized | selected bits can be copied out; receiver reconstructs new local state |
| `xreg` and `xxreg`, Experiment 7 | same backing bits | restored with the numbered registers | restored with the numbered registers | cleared with numbered registers | raw backing bytes restored | not automatic | same explicit-copy rule |
| OpenFlow `metadata` | preserved | restored with the flow | restored with the flow | cleared | saved and restored | not automatic | can be copied explicitly |
| Action set, Experiment 10 Stage A | accumulates delayed work; a write is not yet executed | a bucket is itself an action set and cannot modify the caller's | replaced with a fresh stub and restored afterward | caller state is restored after the nested peer translation | required state can be saved and restored | not serialized | not serialized |
| Current `ct_state`, `ct_mark`, `ct_label` | current values remain until an action changes them | restored with the flow | restored with the flow | current packet copies are cleared | reinjected branch receives lookup results | not automatically encoded | only explicit encoding crosses |
| Conntrack entry itself | separate subsystem state, not in the packet | unaffected | unaffected | not packet-carried; a later same-host lookup in the same zone may recover committed values | looked up or updated | a remote host normally has an independent table | requires an external synchronization design |
| `tun_id` | local tunnel metadata | restored with the flow | restored with the flow | cleared at patch entry | saved where the continuation preserves tunnel state | low 24 bits become VNI for Geneve or VXLAN when tunnel output encodes it | VNI is distinct from option TLVs |
| Current packet headers | preserved unless rewritten | restored with the flow | restored with the flow | passed through patch processing | current inner bytes continue | inner frame becomes tunnel payload | same |
| Execution stack, Experiment 10 Stage D | preserved; `pop` restores only when policy asks | not isolated: a `push` from a resubmitted table survives into the caller | replaced with a fresh stub, so a nested `push` cannot leak | cleared | preserved across the continuation | not serialized | not serialized |

`ct_mark` and `ct_label` stored on a conntrack entry can outlive one packet, but the current packet's own copies do not ride through a patch port; a later applicable lookup can repopulate them from the same host's conntrack table. A remote chassis normally has entirely separate conntrack state and will recover nothing from it. Lab 23's two chassis, in separate zones 1001 and 2001, demonstrate exactly this.

`tun_id` is local tunnel metadata, not a universal synonym for VNI. It maps to the 24-bit VNI when Geneve or VXLAN output encodes it, and other tunnel types carry other identifiers; whether it reaches the wire at all depends on a tunnel action actually encoding it. The field is described at `lib/meta-flow.xml:1449-1480`.

`metadata` is a 64-bit standard OpenFlow field with essentially the same lifetime rules as a register: it was introduced in OpenFlow 1.1 and gained an OXM encoding in OpenFlow 1.2, so calling it "an OpenFlow 1.3 field" would be imprecise. The numbered registers are a Nicira extension, which is why they carry NXM names; in practice, pipelines lean on registers because there are sixteen of them and only one `metadata`.

## Allocation rule for later labs

This lab gave a full, live experiment to `load`, to `set_field` canonicalization, to `move`, to match masks, and to the action-set, group, clone, and stack mechanisms. When a later lab introduces another register reader or writer, extend your allocation contract before installing that policy, and document both the bit width and every overlapping alias, since a write to `xreg0` or `xxreg0` silently touches numbered registers you may not have been thinking about.

## Troubleshooting

If an OpenFlow port shows as `-1`, inspect the Interface row and the `ovs-vswitchd` log before installing any rule that references it. Do not rewrite the lab around an unexpected port number; find out why the request failed instead.

If a secure bridge appears to forward traffic despite an empty policy, verify the actual fail mode, the controller list, and the complete flow dump. A visible `priority=0 actions=NORMAL` rule means the bridge is behaving as standalone, not as this lab requires; recheck that `fail_mode=secure` was set in the same transaction as `add-br`.

If a trace shows the expected table walk but no traffic actually leaves, read the final `Datapath actions:` line. Experiment 9 showed a complete, correct logical match followed by silent output-to-ingress suppression; the table walk alone does not tell you whether the packet was forwarded.

If counters appear lower than you expect, run `sudo ovs-appctl revalidator/wait` before drawing any conclusion. Do not send extra packets to compensate until you have decided whether the discrepancy is merely the asynchronous accounting explained in Experiment 4.

If a flag rule that used to match stops matching, dump the whole register and check for another writer, including an overlapping `xreg` or `xxreg` write from a stage you forgot was touching that bit range.

## Teardown and exact verification

Remove only the exact lab objects. Deleting each namespace removes its retained veth end, and deleting that end automatically removes its peer from the bridge, so no separate `ip link delete` is needed; this holds because nothing in this lab starts a long-lived process inside a namespace.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-groups br-reg
$ sudo ovs-vsctl --if-exists del-br br-reg2
$ sudo ovs-vsctl --if-exists del-br br-reg
$ sudo ip netns del ns-a
$ sudo ip netns del ns-b
$ sudo ip netns del ns-c
$ sudo ip netns del ns-d
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
$ sudo ovs-appctl dpif/show
system@ovs-system: hit:0 missed:0
```

The `--if-exists` on both bridges matters: `br-reg2` was already deleted at the end of Experiment 8, and without `--if-exists`, `del-br` on a missing bridge fails and stops a copied-and-pasted teardown sequence partway through.

This matches the baseline exactly: no namespaces, no bridges, no datapath interfaces. State that precisely: the objects this lab created are gone. It is not a claim that the whole machine is pristine, because the baseline never established that in the first place. The database UUID on the second line is this machine's; yours will differ.

## Review questions

1. Why can `reg0=1` be correct as a match when a register genuinely holds one scalar, but wrong when it is used to test one bit of a register that some other stage also writes?
2. Why does the Experiment 1 megaflow depend on `in_port` but not directly contain `reg0`?
3. Why can an immediate cached-datapath dump show one packet on a given megaflow while the synchronized OpenFlow rule counter for the same traffic shows two?
4. In Experiment 8, why does the peer bridge's own lookup see `reg0=0` while the `Final flow:` line still prints `reg0=0xabcd`?
5. Of Stage A through Stage D in Experiment 10, which mechanism delays a write until pipeline end, which two isolate a nested write automatically, and which one restores a value only because the flow rule explicitly asked it to?
6. Why must a bit-allocation table for a shared register also list every `xreg` and `xxreg` name that overlaps it, not just the numbered registers in use?

### Answer key

1. A match mask and an exact match test different things. An exact match requires every bit of the 32-bit register to equal the given value, so it is correct when the register is genuinely one scalar and every bit belongs to that one meaning. When a register is used as a row of independent flags, some other stage can legitimately set an unrelated bit, changing the register's whole-value equality without changing the one bit you actually care about. Experiment 3 showed a higher-priority exact match losing to a lower-priority masked match for exactly this reason: the whole value became 3 while bit 0 was still set.

2. Megaflow construction keeps only the packet-field dependencies that actually determined the outcome, not the internal working values computed from them. `in_port=1` is a real packet-field dependency: it is what table 0's rule matched to decide whether to write `reg0` at all, so future packets on a different ingress port must not reuse this cached entry. `reg0` itself is purely derived, computed identically every time from `in_port=1` by the very same rule, so caching the megaflow on `in_port` already guarantees the correct register value without needing to list the register as a separate dependency. This clearing is performed during translation, confirmed at `ofproto/ofproto-dpif-xlate.c:7800-7807` and `lib/flow.c:2088-2098`.

3. Two different counters are being read. The datapath's own cached-flow counter only counts packets that hit that specific cached entry after it was installed; the first packet of a new traffic class is what caused the entry to be installed and is credited directly to the OpenFlow rule during that slow-path translation, never touching the cache. So of two packets in one direction, the datapath entry shows one hit while the OpenFlow rule, once revalidators finish attributing the datapath's own delta back to it, shows two. Running `revalidator/wait` before reading the OpenFlow counter is what makes this value trustworthy rather than a stale snapshot.

4. These two lines report different things. The peer bridge's own lookup, shown in its own `bridge("br-reg2")` section of the trace, is the authoritative record of what that bridge actually matched on, and it matched `reg0=0` because OVS clears registers before entering a peer bridge across a patch port. `Final flow:` is not the peer's state; it is the restored state of the original caller, `br-reg`, after the nested peer translation returned. OVS snapshots the caller's state before crossing the patch port and restores that exact snapshot afterward, so `Final flow:` necessarily shows the caller's original value regardless of what the peer bridge saw.

5. Stage A's `write_actions` delays a write into the action set, which executes only after table traversal ends; table 10 in that stage saw the pre-write value because the write had not run yet. Stage B's group and Stage C's clone both isolate a nested write automatically, without any explicit action to restore state: code after the group or after the clone sees the caller's original value with no `pop` or equivalent required. Stage D's stack is the one that restores a value only because the rule explicitly asked for it, using `pop` to reverse an earlier `push`; without that `pop`, the temporary value from inside the pushed section would have remained.

6. `xreg` and `xxreg` are not separate storage; they are wider views over the same backing bytes as the numbered registers. Writing `xreg0` changes `reg0` and `reg1` together, and writing `xxreg0` changes `reg0` through `reg3` together, without ever naming those numbered registers in the action. A bit-allocation table that lists only `reg0`, `reg1`, and so on can therefore be silently violated by a stage that writes `xreg0` or `xxreg0`, corrupting an allocation that looked, on paper, like it had no conflicts. Experiment 7 demonstrated this collision directly.

The central result of this lab: a fresh ordinary ingress starts with zeroed numbered registers; immediate actions and ordinary resubmit carry working values through one pipeline; write_actions defers a write, group and clone isolate a nested write, and an explicit stack restores a value only on request; a patch port enters a fresh peer pipeline with registers cleared; and no numbered register value is automatically serialized into a forwarded data-plane frame. Lab 23 keeps every one of these facts and adds two more boundaries: a conntrack continuation that freezes and restores registers instead of clearing them, and a Geneve tunnel between two physical machines, where the question becomes what you must do instead when a value genuinely has to reach the far side.
