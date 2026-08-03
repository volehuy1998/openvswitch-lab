# Lab 22: OpenFlow registers from zero, on one bridge and across one boundary

This lab teaches the OpenFlow register: what it is, how to write it, how to read it, and exactly where its value stops being preserved. Experiments 1 through 7 and 9 all run on a single bridge with four namespaces. Experiment 8 deliberately adds a second bridge, joined by a patch port, because a boundary cannot be demonstrated from inside one switch. There is no tunnel, no connection tracking, no second host, and no recirculation anywhere in this document. Those belong to later labs, and you do not need them to understand a register.

A note on wording used throughout. A register field never stops existing: the peer bridge in Experiment 8 has all sixteen registers, and they are initialized to zero. What the boundary resets is the register's current value. Where this lab says a register "stops," read "its current value is not carried across."

The action this lab is built around looks like this:

```
actions=load:0x1->NXM_NX_REG0[]
```

Read aloud, that says "write the value 1 into register 0."

## Where this lab sits

Read Lab 17 first. That lab teaches OpenFlow tables, priorities, and the `resubmit` action, and this lab uses all three from its first experiment. If you can read a `dump-flows` line and explain what `resubmit(,10)` does, you are ready.

You do not need Labs 18 through 21. This lab is a prerequisite for the register work in Lab 23, not a sequel to it.

---

## Cisco framing before any OVS detail

You have used per-packet scratch state on a Cisco box, even if you never called it that.

When a Cisco router classifies a packet, it can stamp an internal label on it that a later stage reads. Under the Modular QoS CLI, a policy-map class can set a `qos-group`, and a later QoS policy can match that `qos-group`. The number is attached to the packet inside the box, it is not part of any header, and nothing about it appears on the wire. The router decides something early, writes it into internal state, and consults it later without redoing the classification.

An OpenFlow register is the same shape of idea: per-packet state that carries a decision from the stage that made it to the stage that acts on it.

That analogy is a useful first approximation, and it is worth being precise about where it stops, because the differences are exactly what the rest of this lab teaches.

- A `qos-group` is a single-purpose QoS classification value consumed by the queueing and policing engine. An OpenFlow register is general-purpose scratch space whose meaning is defined entirely by whoever writes the flow rules. Nothing in OVS knows what your `reg0` means.
- A `qos-group` is set as one whole integer. An OpenFlow register can be written and matched one bit at a time, which turns a single register into a row of independent flags. Experiments 2 and 3 do exactly this.
- What happens to Cisco internal metadata across an ASIC recirculation is platform-specific and release-specific, and this lab does not assert a general rule about it. Do not carry an assumption in either direction from Cisco to OVS. This lab establishes the OVS boundary by trace and by live counters in Experiment 8, and Lab 23 covers the conntrack recirculation case separately.

Take from the analogy only this: a register carries a decision between stages inside one switch, and it is not a header field. Everything else, you will measure.

---

## The one idea to hold in your head

A packet moving through an OpenFlow pipeline carries two different kinds of thing.

Header fields are real bytes in a real frame. The destination MAC, the IP addresses, the TCP ports. They describe the packet's bytes at the current point in processing, and they are observable on the wire when the packet leaves. Actions can rewrite, encapsulate, or strip them along the way, so "the header" means the current value, not a value fixed at ingress.

Registers are scratch state that exists only while `ovs-vswitchd` translates this packet through this one pipeline. You write a register with an action, you read it with a match, and it is available to later tables in the same traversal. It is not serialized into the forwarded packet, so nothing downstream of this OpenFlow switch reads it out of the frame.

Hold that contrast. Every experiment below is a measurement of one side of it.

---

## What a register is, in the source

Before writing one, look at the definition rather than trusting a description.

OVS provides sixteen general-purpose registers named `reg0` through `reg15`. They are declared in `include/openvswitch/meta-flow.h`, and the block for the numbered registers begins at `include/openvswitch/meta-flow.h:986`:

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
     * NXM: NXM_NX_REG0(0) since v1.1.        <0>
```

Four facts from that comment shape this entire lab.

Each register is a `be32`, a 32-bit field, so it holds values from `0x0` to `0xffffffff`. Read `be32` as a statement about the field's representation at the meta-flow and OpenFlow protocol boundary, not about how the bytes sit in memory. The backing storage you will see a few lines below is a host-order `uint32_t`, and OVS converts between the two with `htonl` and `ntohl` at the field-access boundary, for example at `lib/meta-flow.c:797` and `lib/meta-flow.c:1556`. Keeping those two ideas apart now will save you confusion the first time you read register-handling code.

Its initial value is 0. This is why an untouched register always reads zero, and it is the fact Experiment 8 depends on.

It is maskable bitwise. Strictly, maskability describes matching: you can match on selected bits and ignore the rest. Partial writes come from a different property, that the field has read/write access and OVS actions accept a subfield as a destination. Both together are what make bit-level flag work possible, and Experiments 2 and 3 use each one separately.

Its NXM name, the token you type in a flow, is `NXM_NX_REG0` for register 0. NXM stands for Nicira Extended Match, the naming scheme OVS uses for fields that predate the OpenFlow standard's own names. In most places you can write `reg0` as a shorthand; the long form appears in action destinations.

The storage is declared in `include/openvswitch/flow.h:104`:

```c
    uint32_t regs[FLOW_N_REGS]; /* Registers. */
```

with `FLOW_N_REGS` fixed at 16, at `include/openvswitch/flow.h:33`:

```c
#define FLOW_N_REGS 16
```

One caution about how to read that. `struct flow` is the userspace representation OVS builds while it extracts, matches, and translates. It is not a structure bolted onto every packet buffer travelling through the kernel. When a packet hits an already-installed datapath flow, it is forwarded by the kernel without any of this being replayed. So the honest sentence is: during translation, OVS represents this packet's headers and pipeline metadata in `struct flow`, and `regs[]` is where the registers live in that representation.

---

## Topology

One bridge, four namespaces, no tunnel and no second host. Experiment 8 adds a second bridge to this base topology and its own diagram appears there.

```topology
                  +----------------------------------------------+
                  |             OVS bridge br-reg                |
                  |             fail_mode: secure                |
                  |                                              |
                  |  ofport 1   ofport 2   ofport 3   ofport 4    |
                  |    v-a        v-b        v-c        v-d       |
                  +----|----------|----------|----------|---------+
                       |          |          |          |
                    (veth)     (veth)     (veth)     (veth)
                       |          |          |          |
                  +---------+ +---------+ +---------+ +---------+
                  | ns-a    | | ns-b    | | ns-c    | | ns-d    |
                  |  p-a    | |  p-b    | |  p-c    | |  p-d    |
                  |10.0.0.10| |10.0.0.20| |10.0.0.30| |10.0.0.40|
                  |  /24    | |  /24    | |  /24    | |  /24    |
                  |00:...:0a| |00:...:0b| |00:...:0c| |00:...:0d|
                  +---------+ +---------+ +---------+ +---------+

  Subnet: 10.0.0.0/24, all four namespaces on the same L2 segment.
  No tunnel, no conntrack, no second chassis anywhere in this lab.

  Roles in Experiment 9: ports 1 and 2 are the trusted sources,
  port 3 is the untrusted source, port 4 is the dedicated egress.
  Port 4 exists because OVS suppresses an ordinary output back to
  a packet's own ingress port, so the egress must not be a source.

  reg0 through reg15 are scratch state inside br-reg's pipeline only.
  Every register starts at 0 for a fresh packet entering the bridge.
```

Two words in that diagram may be new.

A network namespace is a separate copy of the Linux network stack: its own interfaces, its own routing table, its own ARP cache. Each one here stands in for a virtual machine.

A veth pair is a virtual patch cable. It is created as two linked interfaces; whatever enters one end comes out the other. One end is placed inside the namespace, the other is attached to the OVS bridge, so `ns-a` reaching `v-a` is the software equivalent of a server cabled into a switch port.

`fail_mode: secure` means that with no controller connected, the bridge forwards only what your flow rules say to forward. Without it, the bridge would fall back to acting like a normal learning switch and your experiments would be contaminated by traffic you did not authorize.

`ofport` is the OpenFlow port number, which is what flow rules use. It is a separate namespace from Linux interface names and from the datapath port numbers you would see in a `dpctl` dump. Ports 1, 2, and 3 below are assigned explicitly with `ofport_request` so that the numbers in this document are stable.

---

## Baseline evidence before building anything

Prove the machine is empty before touching it.

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

Two of those printed nothing at all, which is the point: no namespaces exist and no OVS datapath interfaces exist. `ovs-vsctl show` printed only the database UUID and the version, with no bridges under it.

Be precise about what this baseline does and does not prove. It proves that these three specific views are empty right now. It does not prove the whole machine is unused, and an empty `ovs-vsctl show` is not a licence to assume nothing else on the host matters.

Run this lab only on a disposable VM or a dedicated lab host. Every experiment below creates and deletes bridges, veth pairs, namespaces, and OpenFlow rules. Do not run it on a production OpenStack network node or any machine whose forwarding someone else depends on.

If your machine prints anything at all in those three commands, **stop rather than deleting things**. Unfamiliar bridges or namespaces may belong to something you did not build, and "clean it up" is the wrong instinct on a shared host. Check specifically for collisions with the names this lab uses, which is a question with a definite answer:

```bash
$ sudo ovs-vsctl br-exists br-reg
$ sudo ovs-vsctl br-exists br-reg2
$ ip netns list
$ ip link show v-a
$ ip link show v-b
$ ip link show v-c
$ ip link show v-d
```

`br-exists` returns exit status 0 if the bridge is present and 2 if it is absent, and prints nothing either way, so read the status with `echo $?` rather than looking for output. If none of these lab names exist, you can proceed even if the host has other unrelated state. If one of them does exist, decide deliberately whether it is yours to remove before you touch it. Starting from a dirty state is the most common reason a lab capture fails to reproduce.

---

## Building the topology

Create the bridge, then three namespaces each cabled to it.

```bash
$ sudo ovs-vsctl add-br br-reg -- set bridge br-reg fail-mode=secure
$ sudo ip netns add ns-a
$ sudo ip link add v-a type veth peer name p-a
$ sudo ip link set p-a netns ns-a
$ sudo ovs-vsctl add-port br-reg v-a
$ sudo ip link set v-a up
$ sudo ip netns add ns-b
$ sudo ip link add v-b type veth peer name p-b
$ sudo ip link set p-b netns ns-b
$ sudo ovs-vsctl add-port br-reg v-b
$ sudo ip link set v-b up
$ sudo ip netns add ns-c
$ sudo ip link add v-c type veth peer name p-c
$ sudo ip link set p-c netns ns-c
$ sudo ovs-vsctl add-port br-reg v-c
$ sudo ip link set v-c up
$ sudo ip netns add ns-d
$ sudo ip link add v-d type veth peer name p-d
$ sudo ip link set p-d netns ns-d
$ sudo ovs-vsctl add-port br-reg v-d
$ sudo ip link set v-d up
```

The bridge and its fail mode are created in one `ovs-vsctl` transaction, joined by `--`. Doing it in two commands would leave a brief window in which the bridge exists in standalone mode, and a standalone bridge with no controller installs a priority-0 `NORMAL` catch-all rule of its own. That rule would contaminate a lab whose whole premise is that only your rules forward anything. Lab 23's setup gets this wrong, and correcting it there is one of the reasons that lab's baseline claim needed revisiting.

Pin the OpenFlow port numbers so they match this document:

```bash
$ sudo ovs-vsctl set Interface v-a ofport_request=1
$ sudo ovs-vsctl set Interface v-b ofport_request=2
$ sudo ovs-vsctl set Interface v-c ofport_request=3
$ sudo ovs-vsctl set Interface v-d ofport_request=4
```

Address the namespace ends, with fixed MAC addresses so the captures below are reproducible:

```bash
$ sudo ip netns exec ns-a ip addr add 10.0.0.10/24 dev p-a
$ sudo ip netns exec ns-a ip link set p-a address 00:00:00:00:00:0a
$ sudo ip netns exec ns-a ip link set p-a up
$ sudo ip netns exec ns-b ip addr add 10.0.0.20/24 dev p-b
$ sudo ip netns exec ns-b ip link set p-b address 00:00:00:00:00:0b
$ sudo ip netns exec ns-b ip link set p-b up
$ sudo ip netns exec ns-c ip addr add 10.0.0.30/24 dev p-c
$ sudo ip netns exec ns-c ip link set p-c address 00:00:00:00:00:0c
$ sudo ip netns exec ns-c ip link set p-c up
$ sudo ip netns exec ns-d ip addr add 10.0.0.40/24 dev p-d
$ sudo ip netns exec ns-d ip link set p-d address 00:00:00:00:00:0d
$ sudo ip netns exec ns-d ip link set p-d up
```

Confirm what was built:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    Bridge br-reg
        fail_mode: secure
        Port v-a
            Interface v-a
        Port v-d
            Interface v-d
        Port v-c
            Interface v-c
        Port br-reg
            Interface br-reg
                type: internal
        Port v-b
            Interface v-b
    ovs_version: "2.17.9"
```

The port order in that output is not sorted and carries no meaning; OVSDB prints rows in its own order. The database UUID on the first line and the bridge DPID in the next capture are specific to one machine and one run, so expect different values on yours.

Confirm the OpenFlow port numbers took effect:

```bash
$ sudo ovs-ofctl show br-reg
OFPT_FEATURES_REPLY (xid=0x2): dpid:00000225d46b9e43
n_tables:254, n_buffers:0
capabilities: FLOW_STATS TABLE_STATS PORT_STATS QUEUE_STATS ARP_MATCH_IP
actions: output enqueue set_vlan_vid set_vlan_pcp strip_vlan mod_dl_src mod_dl_dst mod_nw_src mod_nw_dst mod_nw_tos mod_tp_src mod_tp_dst
 1(v-a): addr:ea:43:4c:24:5b:c3
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 2(v-b): addr:26:e1:7f:2e:e7:b0
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 3(v-c): addr:5a:09:09:d9:3e:19
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 4(v-d): addr:32:b5:0d:d0:53:a7
     config:     0
     state:      0
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 LOCAL(br-reg): addr:02:25:d4:6b:9e:43
     config:     PORT_DOWN
     state:      LINK_DOWN
     speed: 0 Mbps now, 0 Mbps max
OFPT_GET_CONFIG_REPLY (xid=0x4): frags=normal miss_send_len=0
```

The requested numbers took effect: `1(v-a)`, `2(v-b)`, `3(v-c)`, `4(v-d)`. The bridge-side veth MAC addresses and the DPID are generated per run and will differ on your machine; the port numbers are what this document depends on. If any interface had shown up as `-1` instead of its requested number, the `ofport_request` did not take and the later experiments would match the wrong port.

Ports 1, 2, and 3 are `v-a`, `v-b`, and `v-c` as requested. `LOCAL` is the bridge's own internal port, always present, and unused in this lab. The MAC addresses on the bridge side are randomly generated by the kernel and will differ on your machine; the namespace-side addresses were pinned above and will match.

---

## Experiment 1: write a whole register and match it

Start with the action this lab is named for.

Install two rules. Table 0 loads the value 1 into the whole of register 0 and resubmits to table 10. Table 10 matches packets whose `reg0` equals 1 and sends them to port 2.

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flow br-reg "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-reg "table=10,priority=100,ip,reg0=0x1 actions=output:2"
$ sudo ovs-ofctl dump-flows br-reg
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.015s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)
 cookie=0x0, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,reg0=0x1 actions=output:2
```

Read the `load` action piece by piece, because every part of it is deliberate.

`load` writes an immediate value into a field. The value is `0x1`, the literal 1. The destination is `NXM_NX_REG0`, register 0. The `[]` after the destination is a bit range, and an empty range means the entire field, all 32 bits. So `load:0x1->NXM_NX_REG0[]` means "set register 0 to 1."

In table 10, `reg0=0x1` is a match, not an action. It fires only for packets whose register 0 currently holds exactly 1.

Now walk a packet through with `ofproto/trace`. Be clear about what this tool is: it is a simulator. It builds a hypothetical packet from the description you type and walks it through the pipeline, printing each step. It is the closest OVS equivalent of the Cisco `packet-tracer`. It is excellent for seeing translation logic, and it is not evidence that any real packet ever moved. Experiment 4 supplies that separately.

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[]
    resubmit(,10)
10. ip,reg0=0x1, priority 100
    output:2

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
```

Follow it. In table 0 the packet matches the ingress rule, runs the load, and resubmits to table 10. In table 10 it now matches `reg0=0x1`, because the load in the previous table set it, and it is output to port 2.

Compare the first line with the `Final flow:` line. The opening `Flow:` has no `reg0` in it. The `Final flow:` has `reg0=0x1`. Those two lines are the whole point of the experiment: the register was zero when translation began and holds 1 when translation ends.

Two details in that output are worth naming now so they never confuse you later.

The opening `Flow:` line does not show `reg0=0` explicitly. The formatter omits zero-valued fields. Absence in this output means "zero," not "does not exist."

`Datapath actions: 3` says 3 where the flow rule said `output:2`. These are different numbering systems. `output:2` is an OpenFlow port number. The `3` is a datapath port number, assigned independently by the kernel datapath. Seeing one number in a flow rule and a different number in a datapath line is normal and is not a misconfiguration.

---

## Experiment 2: write single bits and ranges

The `[]` meant "the whole 32-bit register." A register is far more useful sliced into pieces, because one 32-bit field can then hold many independent facts at once.

The bit numbering is: bit 0 is the least significant bit. `NXM_NX_REG0[0]` is one bit. `NXM_NX_REG0[4..7]` is four bits, bits 4 through 7 inclusive.

Write two separate slices in one action list and see them coexist:

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],load:0x5->NXM_NX_REG0[4..7],resubmit(,10)
table=10,priority=100,ip actions=output:2
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
    load:0x5->NXM_NX_REG0[4..7]
10. ip, priority 100
Final flow: icmp,reg0=0x51,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

`reg0=0x51`. Verify that by hand, because this arithmetic is the foundation of every flag pipeline you will ever read.

`0x51` in binary is `0101 0001`. Bit 0 is set, which came from the first load. Bits 4 through 7 hold `0101`, which is 5, which came from the second load. The two writes did not disturb each other. A write to a slice leaves every bit outside that slice untouched.

Clearing a bit is the same action with the value 0. Set all of the low eight bits, then clear just bit 2:

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0xff->NXM_NX_REG0[],load:0->NXM_NX_REG0[2],resubmit(,10)
table=10,priority=100,ip actions=output:2
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
    load:0xff->NXM_NX_REG0[]
    load:0->NXM_NX_REG0[2]
Final flow: icmp,reg0=0xfb,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

`0xff` is `1111 1111`. Clearing bit 2 gives `1111 1011`, which is `0xfb`. Exactly one bit changed.

A slice has a width, and the value must fit. OVS rejects a value that does not, at rule-installation time rather than silently truncating:

```bash
$ sudo ovs-ofctl add-flow br-reg "table=0,ip,in_port=1 actions=load:0x3->NXM_NX_REG0[0],resubmit(,10)"
ovs-ofctl: 0x3->NXM_NX_REG0[0]: value 0x3 does not fit into 1 bits
```

`0x3` needs two bits and the destination `[0]` is one bit wide. The rule is refused. This is a good error to have seen once deliberately, so that you recognize it instantly when it happens by accident.

---

## Experiment 3: exact match versus masked match

This is the most important experiment in the lab, and the one most often learned too late.

Once a register holds several independent flags, testing one of them requires saying which bits you care about. There are two ways to write a register match and they are not interchangeable.

`reg0=0x1` is an exact match. It requires the entire 32-bit register to equal exactly 1, meaning bit 0 set and all thirty-one other bits clear.

`reg0=0x1/0x1` is a masked match, written `value/mask`. The mask says which bits to examine and the value says what those bits must be. Mask `0x1` means "look only at bit 0." Every other bit is ignored, whatever it holds.

Stop here if you are coming from Cisco, because this is the single easiest thing in the lab to get backwards. An OVS match mask and a Cisco ACL wildcard mask use **opposite bit polarity**:

| Mask system | Bit value 1 means | Bit value 0 means |
|---|---|---|
| OVS or OXM match mask | Compare this bit | Ignore this bit |
| Cisco ACL wildcard mask | Ignore this bit | Compare this bit |

So OVS mask `0x1` examines bit 0, while a Cisco wildcard mask would need a `0` in that position to examine it. The two systems are solving the same problem, selecting which bits are significant, but a wildcard mask copied straight across from an ACL will mean exactly the inverse of what you intended. The closer Cisco analogue to an OVS match mask is a subnet mask, where a 1 bit is the part that must match. The OVS convention is documented at `lib/meta-flow.xml:742-756`.

Set two flags, then let both kinds of match compete for the same packet. To make the result unmistakable, the exact match is given the higher priority:

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],load:0x1->NXM_NX_REG0[1],resubmit(,10)
table=10,priority=200,ip,reg0=0x1 actions=output:2
table=10,priority=100,ip,reg0=0x1/0x1 actions=output:3
table=10,priority=10,ip actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
    load:0x1->NXM_NX_REG0[1]
10. ip,reg0=0x1/0x1, priority 100
    output:3
Final flow: icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

Study which rule won.

Both flags were set, so `reg0` is `0x3`, binary `11`. The priority-200 rule `reg0=0x1` did not match, because `0x3` is not equal to `0x1`. Priority could not save it: a rule that does not match is not considered at all, no matter how high its priority. The priority-100 masked rule `reg0=0x1/0x1` did match, because under mask `0x1` only bit 0 is examined, bit 0 is set, and bit 1 is ignored. The packet went to port 3.

This is the trap. An exact match on a flag bit works perfectly right up until some other stage sets a different bit in the same register, and then it silently stops matching. The rule is still there, still high priority, and now dead. Nothing warns you.

The habit to build: when a register holds flags, always test them with a mask. Write `reg0=0x1/0x1`, not `reg0=0x1`. Use an exact match only when the register genuinely holds one whole value and you mean to test all 32 bits of it.

---

## Experiment 4: live traffic, not a simulation

Every capture so far came from `ofproto/trace`, which is a simulator. Now prove the same mechanism with real packets, using flow counters as the evidence.

Build a pipeline where the register decides the output port, and where the two directions take visibly different paths. Table 0 stamps bit 0 only for traffic from port 1. Table 10 sends flagged traffic to port 2 and unflagged traffic to port 1. ARP is handled separately with `NORMAL` so that address resolution can complete; without that rule the namespaces could never learn each other's MAC addresses and no IP traffic would ever start.

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flow br-reg "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-reg "table=0,priority=100,arp actions=NORMAL"
$ sudo ovs-ofctl add-flow br-reg "table=10,priority=100,ip,reg0=0x1 actions=output:2"
$ sudo ovs-ofctl add-flow br-reg "table=10,priority=100,ip,reg0=0 actions=output:1"
$ sudo ovs-ofctl add-flow br-reg "table=0,priority=100,ip,in_port=2 actions=resubmit(,10)"
```

Before sending anything, make the starting state deterministic. Wait for the revalidator threads to finish acting on the policy you just installed, clear any datapath entries left from an earlier experiment, and flush both namespaces' ARP caches so the ARP counts below are predictable rather than depending on what was already cached:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-appctl dpctl/del-flows
$ sudo ip netns exec ns-a ip neigh flush dev p-a
$ sudo ip netns exec ns-b ip neigh flush dev p-b
```

Send real traffic:

```bash
$ sudo ip netns exec ns-a ping -c 2 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=0.585 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=0.054 ms

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1024ms
rtt min/avg/max/mdev = 0.054/0.319/0.585/0.265 ms
```

Both pings succeeded, so the register-driven pipeline really does forward traffic in both directions. Note the round-trip times: the first packet took roughly ten times as long as the second. That difference is the subject of what follows.

Now read the counters immediately, with no waiting:

```bash
$ sudo ovs-ofctl dump-flows br-reg
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=1.590s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)
 cookie=0x0, duration=1.561s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,in_port=2 actions=resubmit(,10)
 cookie=0x0, duration=1.583s, table=0, n_packets=2, n_bytes=84, idle_age=1, priority=100,arp actions=NORMAL
 cookie=0x0, duration=1.576s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,reg0=0x1 actions=output:2
 cookie=0x0, duration=1.569s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,reg0=0 actions=output:1
```

Two pings were sent, so four IP packets crossed the bridge: two echo requests and two echo replies. Yet each IP rule reports `n_packets=1`. Before reading on, predict what a second identical dump would show, and write down your prediction. The obvious answer, that the cached packets simply never reach these counters, is wrong, and this is the most valuable mistake in the lab to make deliberately.

Now wait for the revalidator threads and dump the very same rules again, without sending any new traffic:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl dump-flows br-reg
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=8.549s, table=0, n_packets=2, n_bytes=196, idle_age=6, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)
 cookie=0x0, duration=8.520s, table=0, n_packets=2, n_bytes=196, idle_age=6, priority=100,ip,in_port=2 actions=resubmit(,10)
 cookie=0x0, duration=8.542s, table=0, n_packets=4, n_bytes=168, idle_age=2, priority=100,arp actions=NORMAL
 cookie=0x0, duration=8.535s, table=10, n_packets=2, n_bytes=196, idle_age=6, priority=100,ip,reg0=0x1 actions=output:2
 cookie=0x0, duration=8.528s, table=10, n_packets=2, n_bytes=196, idle_age=6, priority=100,ip,reg0=0 actions=output:1
```

Every IP rule now reads `n_packets=2` and `n_bytes=196`, and the ARP rule reads 4. No packet was sent between the two dumps. The counters changed because of a bookkeeping process, not because of traffic.

This is real evidence, and it is worth reading carefully.

The `reg0=0x1` rule in table 10 counted the echo requests. Those entered on port 1, got the flag, and matched the flagged rule. The `reg0=0` rule counted the echo replies. Those entered on port 2, whose table 0 rule sets nothing, so their register held the initial value zero and they matched the unflagged rule.

Two directions, two different paths through table 10, and the only thing that selected between them was a register value written a table earlier. Table 10's two rules match on nothing but the register. The packets also differed in ingress port, source and destination MAC, source and destination IP, and ICMP type, so it is not that the register was the only difference between the packets. It is that table 10's policy was deliberately written to consult only the register, which is the whole point of the design.

Now the important part, the reason the same rules reported 1 and then 2.

The first packet in each direction missed the datapath cache. It went up to `ovs-vswitchd`, which translated the OpenFlow pipeline, credited the rules it selected, and installed a datapath flow. That is the slow path. The second packet in each direction hit that installed datapath flow and was forwarded by executing its cached actions, without `ovs-vswitchd` re-running OpenFlow rule selection. That is the fast path, and it is why the second ping's round-trip time was so much lower.

What the first dump did not show is that the fast-path packets were still being counted, just not yet where you were looking. The datapath maintains its own packet and byte counters on each cached flow. Revalidator threads inside `ovs-vswitchd` periodically read those counters, compute the delta since they last looked, and credit that delta to the OpenFlow rules that participated in the original translation. The delta arithmetic is at `ofproto/ofproto-dpif-upcall.c:2353-2358`, and the attribution back to a rule happens through the translation cache at `ofproto/ofproto-dpif-xlate-cache.c:106`, where an `XC_RULE` entry calls `rule_dpif_credit_stats`.

So the correct statement is this: a fast-path packet does not re-run OpenFlow rule selection, but its datapath statistics are asynchronously credited to the OpenFlow rules that participated in translation. An immediate flow dump can therefore be stale. `revalidator/wait` blocks until the revalidators have finished a pass, which is what turned 1 into 2 with no traffic in between.

This is not a quirk of this lab. OVS's own test suite asserts it: `tests/ofproto-dpif.at:8191-8208` sends ten identical packets, of which only the first can be a cache miss, and then expects the OpenFlow rule to report `n_packets=10`.

The practical rule to carry into every later lab: **before asserting an exact OpenFlow counter value, run `sudo ovs-appctl revalidator/wait`.** The wait changes nothing about register semantics or forwarding; it only makes the statistics observation deterministic. Byte counts additionally depend on packet size and headers, so do not assert exact `n_bytes` unless you control those too.

There is a related asymmetry worth knowing now, because it looks like a contradiction when you first meet it in Lab 23. The OpenFlow rule counter and the datapath flow counter are counting different things. The miss packet is credited directly to the rule during translation, but the datapath flow it installs did not exist when that packet arrived, so a cached entry can show one hit while the OpenFlow rule that created it shows two packets. Neither number is wrong; they have different denominators. Labs 11 and 12 examine the cache itself in detail.

---

## Experiment 5: two independent flags across three tables

Now the pattern registers actually exist for: several stages each recording one fact, and a later stage reading them independently.

Bit 0 will mean "came from port 1." Bit 1 will mean "is TCP to port 80." These are unrelated facts, decided by different tables, stored in one register.

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0],resubmit(,5)
table=0,priority=100,ip,in_port=2 actions=resubmit(,5)
table=5,priority=100,tcp,tp_dst=80 actions=load:0x1->NXM_NX_REG0[1],resubmit(,10)
table=5,priority=90,ip actions=resubmit(,10)
table=10,priority=100,ip,reg0=0x2/0x2 actions=output:2
table=10,priority=90,ip actions=output:3
EOF
```

Table 0 sets bit 0 for anything from port 1. Table 5 independently sets bit 1 for TCP to port 80, and has a catch-all at lower priority so non-web traffic still proceeds. Table 10 tests bit 1 alone, with a mask, ignoring bit 0 entirely.

Trace web traffic from port 1, which should set both bits:

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,tcp,nw_src=10.0.0.10,nw_dst=10.0.0.20,tcp_dst=80"
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
    resubmit(,5)
 5. tcp,tp_dst=80, priority 100
    load:0x1->NXM_NX_REG0[1]
    resubmit(,10)
10. ip,reg0=0x2/0x2, priority 100
    output:2
```

Both bits set, so the masked test on bit 1 fired and the packet went to port 2.

Now trace ICMP from the same port, which should set only bit 0:

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0]
    resubmit(,5)
 5. ip, priority 90
    resubmit(,10)
10. ip, priority 90
    output:3
```

In table 5 it fell through to the priority-90 catch-all, so bit 1 stayed clear. In table 10 the `reg0=0x2/0x2` test did not match and it fell to the catch-all there too, going to port 3.

One register carried two unrelated facts. Each was written by a different table without knowledge of the other, and each was testable independently. This is the idiom that lets a production pipeline carry a dozen decisions in one field.

Which brings up the discipline that makes it survivable at scale. Bits in a shared register are a namespace, and if two stages both decide to use bit 3 for different purposes they will silently corrupt each other. Real pipelines keep an allocation table, and you should write one for any pipeline you build:

| Bits | Meaning | Written by | Read by |
|---|---|---|---|
| `reg0[0]` | arrived from port 1 | table 0 | table 10 |
| `reg0[1]` | TCP to port 80 | table 5 | table 10 |
| `reg0[2..31]` | unallocated | | |

---

## Experiment 6: `move`, copying a field instead of a constant

`load` writes a constant. `move` copies the current contents of one field into another, which is how a register captures something about the packet rather than something you decided in advance.

Copy the input port number into the low sixteen bits of `reg1`:

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=move:NXM_OF_IN_PORT[]->NXM_NX_REG1[0..15],resubmit(,10)
table=10,priority=100,ip actions=output:2
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
 0. ip,in_port=1, priority 100
    move:NXM_OF_IN_PORT[]->NXM_NX_REG1[0..15]
10. ip, priority 100
Final flow: icmp,reg1=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

`reg1=0x1`, the input port number, copied rather than hard-coded. The source and destination slices must be the same width, which is why `NXM_OF_IN_PORT[]`, a 16-bit field, is copied into a 16-bit destination slice `[0..15]`.

Note also that this wrote `reg1`, not `reg0`. There are sixteen registers and nothing makes `reg0` special. The name `reg0` carries no built-in meaning anywhere in OVS. Any meaning it has in a given pipeline was assigned by whoever wrote that pipeline's rules.

---

## Experiment 7: `xreg`, and why writing one register can change another

The sixteen 32-bit registers are also addressable as eight 64-bit registers named `xreg0` through `xreg7`, and as four 128-bit registers named `xxreg0` through `xxreg3`. These are not additional storage. They are wider windows onto the same bits. `xreg0` spans `reg0` and `reg1`.

You will meet this the first time you read a production OVN flow dump, and it is much better to meet it deliberately here. The definition is at `include/openvswitch/flow.h:41`:

```c
#define FLOW_N_XREGS (FLOW_N_REGS / 2)
```

Sixteen registers divided by two gives eight extended registers. Prove the overlap with a single 64-bit write:

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0xaaaaaaaabbbbbbbb->OXM_OF_PKT_REG0[],resubmit(,10)
table=10,priority=100,ip actions=output:2
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
    load:0xaaaaaaaabbbbbbbb->OXM_OF_PKT_REG0[]
Final flow: icmp,reg0=0xaaaaaaaa,reg1=0xbbbbbbbb,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
```

One action wrote one field, and two registers changed. The high half of the 64-bit value landed in `reg0` and the low half in `reg1`.

The practical warning: if your pipeline uses `reg1` for something, and some other stage writes `xreg0`, that stage has just destroyed your `reg1` without ever naming it. Add the extended registers to your allocation table, not just the numbered ones.

Note the token used above is `OXM_OF_PKT_REG0`, not `NXM_NX_XREG0`. The extended registers use OXM naming rather than Nicira naming, and the same declaration block records two separate historical facts that are easy to merge into one wrong statement. Read the whole comment at `include/openvswitch/meta-flow.h:1032-1044`:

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

Two facts, not one. The concept of a 64-bit packet register was standardized in **OpenFlow 1.5**, which is what the description line says. Separately, OVS has accepted the `OXM_OF_PKT_REG<N>` encoding **since OVS 2.4, in an OpenFlow 1.3 context**, which is what the OXM line says. Those are a standardization date and an OVS compatibility date, and collapsing them into "extended registers arrived with OpenFlow 1.3" would be wrong.

One more thing about the command above, because it looks like it contradicts what you just read. No command in this lab passes `-O`, so `ovs-ofctl` negotiated its default protocol, not OpenFlow 1.5, and the write still worked. That is because `ovs-ofctl` resolves a field name like `OXM_OF_PKT_REG0` in its own parser before any protocol encoding is chosen; the name is a way of identifying the field, not a declaration of wire format. If you want to exercise a genuine OpenFlow 1.5 encoding rather than the alias behavior shown here, you must set `Bridge.protocols` and then pass `-O OpenFlow15` consistently to every command in the sequence, not just one. This lab deliberately stays with the default protocol and demonstrates only the internal aliasing.

Typing the NXM form gets you a clear error, which is worth seeing once:

```bash
$ sudo ovs-ofctl add-flow br-reg "table=0,ip,in_port=1 actions=load:0xaaaaaaaabbbbbbbb->NXM_NX_XREG0[],resubmit(,10)"
ovs-ofctl: -:1: NXM_NX_XREG0[]: unknown field `NXM_NX_XREG0'
```

There is a third alias family, `xxreg0` through `xxreg3`, each 128 bits wide and overlapping four numbered registers. `xxreg0` covers `reg0` through `reg3`, so a single `xxreg0` write can destroy four of your allocations at once. This lab does not run a separate experiment for it, but the hazard is the same one Experiment 7 just demonstrated, scaled up. The alias layout is defined at `lib/flow.h:141-173`.

---

## Experiment 8: where the register value stops, traced and then measured

Everything so far showed a register surviving from table to table. Now find the boundary where it does not survive, because knowing that boundary is what separates using registers from guessing with them.

The boundary is the OpenFlow switch. A register is scoped to one pipeline traversal of one bridge. Send the packet to a different bridge and the registers start again at zero.

Build a second bridge and connect the two with a patch port. A patch port is a virtual cable between two OVS bridges, the software equivalent of a physical cable between two switches.

```bash
$ sudo ovs-vsctl add-br br-reg2 -- set bridge br-reg2 fail-mode=secure
$ sudo ovs-vsctl add-port br-reg patch0 -- set interface patch0 type=patch options:peer=patch1 ofport_request=10
$ sudo ovs-vsctl add-port br-reg2 patch1 -- set interface patch1 type=patch options:peer=patch0 ofport_request=10
```

Both patch ports requested OpenFlow port 10. Verify that the request took effect before installing any rule that says `output:10`, because a failed request leaves the interface at `-1` and every later rule would then reference a port that does not exist:

```bash
$ sudo ovs-vsctl get Interface patch0 ofport
10
$ sudo ovs-vsctl get Interface patch1 ofport
10
```

Both are 10. The same number on two bridges is not a conflict: OpenFlow port numbers are scoped to one bridge, so each bridge has its own port 10.

On the first bridge, load a distinctive value into `reg0` and send the packet across the patch port. On the second bridge, install two rules that report which value arrived: a high-priority rule for the value that was loaded, and a lower-priority rule for zero. Give each a distinct cookie, which is an opaque label you choose; it does nothing to forwarding but it lets you identify exactly which rule matched, both in the trace and in the counters.

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl del-flows br-reg2
$ sudo ovs-ofctl add-flow br-reg "table=0,priority=100,ip,in_port=1 actions=load:0xabcd->NXM_NX_REG0[],output:10"
$ sudo ovs-ofctl add-flows br-reg2 - <<'EOF'
cookie=0x22080001,table=0,priority=200,ip,reg0=0xabcd actions=drop
cookie=0x22080002,table=0,priority=100,ip,reg0=0 actions=drop
EOF
```

Both rules drop, so the outcome is not about forwarding. The question is purely which rule the second bridge selects.

This experiment is run in two stages, because they are two different kinds of evidence. Stage A traces the packet to explain the mechanism. Stage B sends real packets and reads counters to prove the mechanism governs live traffic. Neither stage alone is sufficient: a trace cannot prove a packet moved, and a counter cannot explain why.

### Stage A: the trace, which explains the mechanism

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100
    load:0xabcd->NXM_NX_REG0[]
    output:10

bridge("br-reg2")
-----------------
 0. ip,reg0=0, priority 100, cookie 0x22080002
    drop

Final flow: icmp,reg0=0xabcd,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: drop
```

This is the result the whole lab has been building toward. Be precise about what kind of result it is: the block above is `ofproto/trace` output, which is simulation, exactly as stated in Experiment 1. It explains the mechanism authoritatively but it does not prove a real packet moved. Stage B below supplies the live evidence.

The trace shows two bridge sections. In `bridge("br-reg")` the load ran and the packet went out the patch port. In `bridge("br-reg2")` the packet matched `reg0=0`, at priority 100, and was dropped. The priority-200 rule for `reg0=0xabcd` was not selected, even though it had the higher priority, because on the second bridge `reg0` was genuinely zero. The register's value did not cross.

Now notice the apparent contradiction, because it teaches something important. The `Final flow:` line still says `reg0=0xabcd`. How can the register be both `0xabcd` and zero?

The answer is a save, clear, and restore sequence inside the translator. When translation crosses the patch port, OVS snapshots the calling bridge's state, clears the registers and other bridge-local metadata for entry into the peer bridge, runs the peer's lookup against that cleared state, and then restores the caller's snapshot when the nested translation returns. You can read both halves in the source: the clearing at `ofproto/ofproto-dpif-xlate.c:3987-3996` and the restoration at `ofproto/ofproto-dpif-xlate.c:4042-4073`.

So `Final flow:` reports the end state of the caller's restored translation state, not what the peer bridge matched on. The second bridge's own lookup, shown in its bridge section, is the authoritative answer, and it saw zero. This is why the final display alone can never prove the peer preserved a register: it would print `0xabcd` either way.

The deeper lesson: `Final flow: reg0=0xabcd` is not a label glued to a packet. It is a line of formatted internal state from `ovs-vswitchd`. No register is attached to a forwarded frame, and no capture of a veth, a physical interface, or a tunnel will show you one. One honest qualification, so you are not surprised later: registers do have OpenFlow control-plane encodings, so a capture of an OpenFlow control connection between a controller and OVS can legitimately contain register matches and values. The claim is about the forwarded data plane, not about every wire in the system.

### Stage B: live packets, which prove it governs real traffic

The trace explained the mechanism. Now confirm that real packets select the same rule. Clear the datapath so nothing cached from an earlier experiment can execute, then check that both counters start at zero:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-appctl dpctl/del-flows
$ sudo ovs-ofctl dump-flows br-reg2
NXST_FLOW reply (xid=0x4):
 cookie=0x22080001, duration=7.535s, table=0, n_packets=0, n_bytes=0, idle_age=7, priority=200,ip,reg0=0xabcd actions=drop
 cookie=0x22080002, duration=7.535s, table=0, n_packets=0, n_bytes=0, idle_age=7, priority=100,ip,reg0=0 actions=drop
```

Send real packets. Expect the ping to fail completely, because both rules on the second bridge drop; that is the design, not a fault:

```bash
$ sudo ip netns exec ns-a ping -c 2 -W 1 10.0.0.20
--- 10.0.0.20 ping statistics ---
2 packets transmitted, 0 received, 100% packet loss, time 1019ms
```

Now synchronize the statistics, using the habit from Experiment 4, and read which rule the real packets hit:

```bash
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl dump-flows br-reg2
NXST_FLOW reply (xid=0x4):
 cookie=0x22080001, duration=10.041s, table=0, n_packets=0, n_bytes=0, idle_age=10, priority=200,ip,reg0=0xabcd actions=drop
 cookie=0x22080002, duration=10.041s, table=0, n_packets=2, n_bytes=196, idle_age=1, priority=100,ip,reg0=0 actions=drop
```

That is the measurement. Two real packets crossed the patch port into `br-reg2`, and both matched cookie `0x22080002`, the `reg0=0` rule. The `reg0=0xabcd` rule, cookie `0x22080001`, is still at `n_packets=0` despite having the **higher** priority. Priority only decides between rules that both match, and on the second bridge the `0xabcd` rule never matched at all, because `reg0` really was zero there.

What would have disproved the prediction: any nonzero count on cookie `0x22080001`. That would have meant the value crossed the boundary. It did not.

So the register value's lifetime has a firm edge at the OpenFlow switch boundary: crossing to another bridge through a patch port resets it. Leaving the host entirely resets it too, and more obviously, since a register is not serialized into the forwarded packet. Two honest limits on how far to generalize that. First, a patch port is not the only kind of boundary inside one bridge: `write_actions` defers a write to the action set rather than executing it immediately, and group buckets and `clone` save and restore metadata around their contents, so "same bridge" does not mean every inner write escapes. Second, the conntrack continuation created by `ct(table=...)` deliberately freezes and restores the register bank, so it preserves values rather than resetting them. Lab 23 measures the tunnel case across two physical machines and covers the conntrack continuation, and shows what you must do instead when a value genuinely has to reach another switch.

Remove the second bridge now, so Experiment 9 runs on the base topology:

```bash
$ sudo ovs-vsctl del-br br-reg2
```

---

## Experiment 9: a register that earns its place

A fair objection to Experiment 4: bit 0 there was set purely from `in_port=1`, and `in_port` is still available in table 10. The register was copying something that was never lost. It demonstrated the mechanism but it did not justify it.

Here is a case where the register does real work. Ports 1 and 2 are trusted, port 3 is untrusted, and port 4 is the destination the trusted traffic is allowed to reach. The policy table should not care which specific port a packet came from, only which class it belongs to. Table 0 normalizes many ports into one class identifier, and the policy table matches the class.

A naming caution before the rules. This lab calls the value in `reg0[0..3]` an **ingress class**, and earlier drafts of this material called it a "trust zone." That phrasing is best avoided, because OVS has an unrelated and very specific concept called a conntrack zone, written `ct(zone=N)`, which Labs 18 through 21 and Lab 23 use heavily. The nibble here is an arbitrary number whose meaning you invented; it has nothing to do with conntrack zones.

Note also why the egress is port 4 rather than one of the trusted ports. OVS suppresses an ordinary output back to the packet's own ingress port, so if table 20 said `output:2`, the packet that arrived on port 2 would have no egress at all. A demonstration further down shows exactly that failure, because it is a trap worth seeing on purpose.

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
table=0,priority=100,ip,in_port=2 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
table=0,priority=100,ip,in_port=3 actions=load:0x2->NXM_NX_REG0[0..3],resubmit(,10)
table=10,priority=100,ip,reg0=0x1/0xf actions=resubmit(,20)
table=10,priority=100,ip,reg0=0x2/0xf actions=drop
table=20,priority=100,ip actions=output:4
EOF
```

Class 1 is trusted, class 2 is not. Trace a packet from each of the three source ports. Each trace uses that namespace's own MAC address and IP address, and sets `nw_ttl=64`; if you omit the TTL, `ofproto/trace` synthesizes a packet with `nw_ttl=0`, which no real host would send. Every trace below is shown in full, including the `Datapath actions:` line, because that line is the only one that tells you whether the packet actually had an egress:

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0..3]
    resubmit(,10)
10. ip,reg0=0x1/0xf, priority 100
    resubmit(,20)
20. ip, priority 100
    output:4

Final flow: icmp,reg0=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.10,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: 5
```

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=2,eth_src=00:00:00:00:00:0b,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=2, priority 100
    load:0x1->NXM_NX_REG0[0..3]
    resubmit(,10)
10. ip,reg0=0x1/0xf, priority 100
    resubmit(,20)
20. ip, priority 100
    output:4

Final flow: icmp,reg0=0x1,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=2,nw_frag=no
Datapath actions: 5
```

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=3,eth_src=00:00:00:00:00:0c,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.30,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=3,vlan_tci=0x0000,dl_src=00:00:00:00:00:0c,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.30,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=3, priority 100
    load:0x2->NXM_NX_REG0[0..3]
    resubmit(,10)
10. ip,reg0=0x2/0xf, priority 100
    drop

Final flow: icmp,reg0=0x2,in_port=3,vlan_tci=0x0000,dl_src=00:00:00:00:00:0c,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.30,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=3,nw_frag=no
Datapath actions: drop
```

Read the last line of each. Ports 1 and 2 both produced `Datapath actions: 5`, the datapath port number behind OpenFlow port 4, so both were really forwarded to the same destination. Port 3 produced `Datapath actions: drop`. The `5` versus `output:4` mismatch is the OpenFlow-versus-datapath numbering difference introduced in Experiment 1, not an error.

Ports 1 and 2 produced identical behavior all the way through the pipeline despite arriving on different ports, because both normalized to class 1: same table 10 rule, same table 20 rule, same final egress. Port 3 landed in class 2 and was dropped before reaching table 20.

The value here is not that the register stored information that would otherwise be lost. It is that the register stored a *conclusion* rather than a *fact*. Table 10 contains two rules, and it would still contain exactly two rules if there were fifty trusted ports instead of two. Without the register, the policy table would need one rule per port, and every port added anywhere would require editing the policy table.

Be precise about what was saved, though. The per-port mapping rules did not disappear; there are still three of them in table 0, and adding a fifty-first port still means adding a rule there. What the register bought is that the mapping lives in exactly one place and the policy lives in another, so growth in the port list does not multiply the policy rules. The classification stage and the policy stage can now be edited independently.

### The trap worth seeing on purpose

Return to the question of why table 20 outputs to port 4. Replace the pipeline with the version that reuses a trusted port as the egress, and trace the packet that arrives on that same port:

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=2 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
table=10,priority=100,ip,reg0=0x1/0xf actions=resubmit(,20)
table=20,priority=100,ip actions=output:2
EOF
$ sudo ovs-appctl ofproto/trace br-reg "in_port=2,eth_src=00:00:00:00:00:0b,eth_dst=00:00:00:00:00:0d,icmp,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_ttl=64,icmp_type=8"
Flow: icmp,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-reg")
----------------
 0. ip,in_port=2, priority 100
    load:0x1->NXM_NX_REG0[0..3]
    resubmit(,10)
10. ip,reg0=0x1/0xf, priority 100
    resubmit(,20)
20. ip, priority 100
    output:2
     >> skipping output to input port

Final flow: icmp,reg0=0x1,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0d,nw_src=10.0.0.20,nw_dst=10.0.0.40,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=2,nw_frag=no
Datapath actions: drop
```

Every table matched exactly as intended. The register was written, table 10 selected the trusted branch, and table 20 selected its rule. The classification worked perfectly, and the packet still went nowhere: `>> skipping output to input port`, then `Datapath actions: drop`.

An ordinary literal output to the packet's current ingress port is suppressed. It is not an error and it produces no warning in the flow table; the action is simply not performed. The behavior is documented at `Documentation/ref/ovs-actions.7.rst:456-500` and implemented at `ofproto/ofproto-dpif-xlate.c:5439-5445`, where the translator outputs only `if (port != ctx->xin->flow.in_port.ofp_port)` and otherwise reports the message you just saw.

Three things follow. If you genuinely want a packet to leave through the port it arrived on, which is called hairpin forwarding, use the special `in_port` output rather than the literal port number. Calling this a "hairpin drop" is loose phrasing: the suppression applies to that one copy, so if the action list contains other outputs, those still happen and only the copy back to ingress is lost. And note how the truncated trace would have lied to you. The table walk alone looks like success at every step. Only the `Datapath actions:` line reveals that nothing was forwarded, which is why every trace in this lab shows it.

Restore the working pipeline before continuing:

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
table=0,priority=100,ip,in_port=2 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
table=0,priority=100,ip,in_port=3 actions=load:0x2->NXM_NX_REG0[0..3],resubmit(,10)
table=10,priority=100,ip,reg0=0x1/0xf actions=resubmit(,20)
table=10,priority=100,ip,reg0=0x2/0xf actions=drop
table=20,priority=100,ip actions=output:4
EOF
```

That is the general shape of the argument for a register: use it when a later stage should depend on a decision rather than on the raw fields that produced the decision.

---

## Experiment 10: registers compared with the other places state can live

A register is one of several fields that can carry information between stages, and choosing correctly means knowing their lifetimes. This experiment is a reading exercise rather than a new pipeline, and it is the piece that lets you move on to Lab 23 without confusion.

A single "crosses to another bridge" column would be too blunt, because the boundaries in the list below work by different mechanisms. A patch port clears state, a conntrack continuation restores it, and a tunnel serializes only what a tunnel action put on the wire. Those need separate columns:

| State | Later table in the same traversal | `ct(table=N)` reinjection | Patch port into another bridge | Serialized into the forwarded packet |
|---|---|---|---|---|
| `reg0` to `reg15` | preserved and immediately visible | frozen and restored | cleared before the peer lookup, Experiment 8 | no |
| `xreg0` to `xreg7`, `xxreg0` to `xxreg3` | same bits as the numbered registers | preserved, because the backing bytes are | cleared with the numbered registers | no |
| `metadata` | preserved | saved and restored in the continuation | cleared for peer entry | no |
| Action set | accumulates delayed work; written is not executed | required state can be saved and restored | caller state is restored after the nested peer translation | no |
| `ct_state` on the current packet | populated only after conntrack runs | the reinjected branch receives the result | current value is cleared | no |
| `ct_mark`, `ct_label` on the current packet | populated from the entry after a lookup | the reinjected branch receives them | current values are cleared | no |
| The conntrack entry itself | separate subsystem state, not in the packet | looked up or updated by the `ct` action | a later local lookup in the same zone can repopulate the packet's fields | no |
| `tun_id` | available as local tunnel metadata | preserved where the continuation saves tunnel state | tunnel metadata is cleared at patch entry | for Geneve and VXLAN, the low 24 bits become the VNI when a tunnel action encodes it |
| Header fields | current values unless an action rewrites them | the copy continues with current headers | passed through the patch processing path | yes, that is what a header is |

Four rows deserve comment now.

`metadata` is a 64-bit standard OpenFlow field with essentially the same lifetime as a register. It was introduced in OpenFlow 1.1 and has had an OXM encoding since 1.2, so calling it "an OpenFlow 1.3 field" would be imprecise. The registers are a Nicira extension, which is why they carry NXM names. In practice OVS pipelines use registers because there are sixteen of them and one `metadata`.

`ct_mark` and `ct_label` are the interesting contrast, and the distinction is easy to state wrongly. The values are stored on the conntrack entry, not on the packet, so they outlive any single packet. But they do not ride along with a packet across a patch port: the current packet's copies are cleared at the boundary along with the registers. What lets a later stage see them again is a **new `ct` lookup** against the same conntrack subsystem, with a matching tuple, direction, and zone, which repopulates the packet's fields from the stored entry. They were looked up again, not carried across. A remote machine normally has an entirely independent conntrack table and will recover nothing, which is exactly what Lab 23's two chassis demonstrate with separate zones 1001 and 2001. Labs 18 through 20 cover the mechanics.

`tun_id` is not a synonym for VNI in general. It is local tunnel metadata that maps to the VNI for Geneve and VXLAN, while other tunnel types carry other identifiers, and whether it reaches the wire at all depends on a tunnel action encoding it.

The two rows that matter most for Lab 23 are the last two, and the reason is the last column. To move a decision to another switch you must either write it into something that is actually serialized, or have the far side compute its own answer from what it does receive. A register is not serialized, so Lab 23's remote chassis computes its own `reg0` locally.

---

## Teardown

Remove everything and return the machine to the state the baseline showed.

```bash
$ sudo ovs-vsctl --if-exists del-br br-reg2
$ sudo ovs-vsctl --if-exists del-br br-reg
$ sudo ip netns del ns-a
$ sudo ip netns del ns-b
$ sudo ip netns del ns-c
$ sudo ip netns del ns-d
```

The `--if-exists` on the bridges matters because `br-reg2` was already deleted at the end of Experiment 8; without it, `del-br` on a missing bridge fails and stops a copied-and-pasted sequence.

Deleting a namespace deletes the veth end inside it, and deleting that end automatically removes its peer from the bridge, so no separate `ip link delete` is needed. This holds because nothing in this lab starts a long-lived process inside a namespace; a process holding a namespace open would keep it alive past the `ip netns del`.

Confirm the lab's objects are gone, using the same three commands as the baseline:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

This matches the baseline exactly: no namespaces, no bridges, no datapath interfaces. State that precisely: the objects this lab created are gone. It is not a claim that the whole machine is pristine, because the baseline never established that in the first place. The database UUID on the second line is this machine's; yours will differ.

---

## What you built and why it matters

You wrote a 32-bit scratch field, sliced it into independent flags, matched it two different ways, copied a packet field into it, discovered that a wider register overwrites two narrower ones, and measured the exact boundary where its value is reset.

The facts worth carrying forward:

A register is scratch state for one traversal of one OpenFlow switch. In OVS 2.17.9 there are sixteen of them and none has a built-in meaning. A fresh ordinary data-plane packet arriving on a port starts with every register at zero, which is the case this lab builds on throughout. Three paths can supply a nonzero starting value instead, and you will meet them later rather than here: an OpenFlow 1.5 packet-out can seed register metadata, `ofproto/trace` can be handed a nonzero register in its synthetic input, and a frozen continuation such as the one `ct(table=N)` creates restores whatever the registers held before the freeze.

Writing a slice leaves the other bits alone, and a value that does not fit its destination is rejected at installation.

Testing one flag inside a shared register with an exact match is a latent bug. Use `value/mask`. Experiment 3 showed a higher-priority exact match losing to a lower-priority masked one purely because a second, unrelated bit had been set. Exact whole-register matching is not wrong in itself: it is the right tool when you genuinely mean "this register equals exactly this value" and you own every bit in it. The bug is using it to test one bit of storage that something else also writes.

The extended registers overlap the numbered ones, so a bit allocation table needs to cover both.

Use a register when a later stage should depend on a conclusion rather than on the raw fields behind it. A register earns its place when it normalizes many inputs into one decision, when it lets one downstream rule serve many upstream cases, or when it carries derived state that no single header field holds. It buys nothing only when it adds none of those, as in Experiment 4 where bit 0 merely restated an `in_port` the later table could read directly. Experiment 9 is the contrast: there the register collapsed three ingress ports into two policy rules, and it would still be two rules with fifty trusted ports.

The register stops at the OpenFlow switch boundary. Experiment 8 measured this with a patch port between two bridges: the second bridge saw zero.

That last fact is the door into Lab 23. There, the boundary is a Geneve tunnel between two physical machines rather than a patch port between two bridges, the consequences are larger, and the question becomes what you must do instead when a value genuinely has to reach the far side.
