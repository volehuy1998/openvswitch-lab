# Lab 22: OpenFlow registers from zero, on one bridge

This lab teaches the OpenFlow register: what it is, how to write it, how to read it, and exactly where it stops existing. Everything happens on a single bridge with three namespaces. There is no tunnel, no connection tracking, no second host, and no recirculation anywhere in this document. Those belong to later labs, and you do not need them to understand a register.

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
- The behavior of Cisco internal metadata across an ASIC recirculation is platform-specific and frequently it is cleared. Do not carry an assumption in either direction from Cisco to OVS. This lab establishes the OVS boundary by measurement in Experiment 8, and Lab 23 covers the conntrack recirculation case separately.

Take from the analogy only this: a register carries a decision between stages inside one switch, and it is not a header field. Everything else, you will measure.

---

## The one idea to hold in your head

A packet moving through an OpenFlow pipeline carries two different kinds of thing.

Header fields are real bytes in a real frame. The destination MAC, the IP addresses, the TCP ports. They exist because they were physically transmitted, and they continue to exist after the packet leaves.

Registers are scratch state that exists only while `ovs-vswitchd` translates this packet through this one pipeline. You write a register with an action, you read it with a match, and it is available to later tables in the same traversal. It is never transmitted. Nothing downstream of this OpenFlow switch can see it.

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

Each register is a `be32`, a 32-bit field, so it holds values from `0x0` to `0xffffffff`.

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

One bridge, three namespaces, no tunnel and no second host.

```topology
                        +-------------------------------+
                        |      OVS bridge br-reg        |
                        |      fail_mode: secure        |
                        |                               |
                        |  ofport 1   ofport 2  ofport 3|
                        |    v-a        v-b       v-c   |
                        +----|----------|---------|-----+
                             |          |         |
                          (veth)     (veth)    (veth)
                             |          |         |
                        +---------+ +---------+ +---------+
                        | ns-a    | | ns-b    | | ns-c    |
                        |  p-a    | |  p-b    | |  p-c    |
                        |10.0.0.10| |10.0.0.20| |10.0.0.30|
                        |  /24    | |  /24    | |  /24    |
                        |00:...:0a| |00:...:0b| |00:...:0c|
                        +---------+ +---------+ +---------+

  Subnet: 10.0.0.0/24, all three namespaces on the same L2 segment.
  No tunnel, no conntrack, no second chassis anywhere in this lab.

  reg0 through reg15 are scratch state inside br-reg's pipeline only.
  Every register starts at 0 for every packet entering the bridge.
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

If your machine prints anything else, clean it up before continuing. Starting from a dirty state is the most common reason a lab capture fails to reproduce.

---

## Building the topology

Create the bridge, then three namespaces each cabled to it.

```bash
$ sudo ovs-vsctl add-br br-reg
$ sudo ovs-vsctl set bridge br-reg fail-mode=secure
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
```

Pin the OpenFlow port numbers so they match this document:

```bash
$ sudo ovs-vsctl set Interface v-a ofport_request=1
$ sudo ovs-vsctl set Interface v-b ofport_request=2
$ sudo ovs-vsctl set Interface v-c ofport_request=3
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
```

Confirm what was built:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    Bridge br-reg
        fail_mode: secure
        Port v-a
            Interface v-a
        Port br-reg
            Interface br-reg
                type: internal
        Port v-c
            Interface v-c
        Port v-b
            Interface v-b
    ovs_version: "2.17.9"
```

Confirm the OpenFlow port numbers took effect:

```bash
$ sudo ovs-ofctl show br-reg
OFPT_FEATURES_REPLY (xid=0x2): dpid:0000660e6d2e5748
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
 LOCAL(br-reg): addr:66:0e:6d:2e:57:48
     config:     PORT_DOWN
     state:      LINK_DOWN
     speed: 0 Mbps now, 0 Mbps max
OFPT_GET_CONFIG_REPLY (xid=0x4): frags=normal miss_send_len=0
```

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

`reg0=0x1/0x1` is a masked match, written `value/mask`. The mask says which bits to examine and the value says what those bits must be. Mask `0x1` means "look only at bit 0." Every other bit is ignored, whatever it holds. This is the same idea as a wildcard mask in a Cisco ACL.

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

Send real traffic:

```bash
$ sudo ip netns exec ns-a ping -c 2 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=0.313 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=0.047 ms

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1019ms
rtt min/avg/max/mdev = 0.047/0.180/0.313/0.133 ms
```

Both pings succeeded, so the register-driven pipeline really does forward traffic in both directions. Now read the counters:

```bash
$ sudo ovs-ofctl dump-flows br-reg
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=1.070s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[],resubmit(,10)
 cookie=0x0, duration=1.034s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,in_port=2 actions=resubmit(,10)
 cookie=0x0, duration=1.059s, table=0, n_packets=2, n_bytes=84, idle_age=1, priority=100,arp actions=NORMAL
 cookie=0x0, duration=1.051s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,reg0=0x1 actions=output:2
 cookie=0x0, duration=1.043s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=100,ip,reg0=0 actions=output:1
```

This is real evidence, and it is worth reading carefully.

The `reg0=0x1` rule in table 10 counted 1 packet. That is VM-A's echo request: it entered on port 1, got the flag, and matched the flagged rule.

The `reg0=0` rule in table 10 also counted 1 packet. That is VM-B's echo reply: it entered on port 2, whose table 0 rule sets nothing, so its register held the initial value zero and it matched the unflagged rule.

Two packets, two different paths through table 10, and the only thing that distinguished them was a register value written a table earlier. The ARP rule counted 2 packets, one request and one reply.

Why did each rule count only 1 packet when two pings were sent? Because the second ping was handled entirely by the kernel datapath cache. The first packet of a flow goes up to `ovs-vswitchd` for translation, which is what increments these OpenFlow counters. After that, a datapath entry exists and subsequent matching packets are forwarded by the kernel without consulting the OpenFlow tables again. The pings all succeeded, but only the first of each direction is visible here. That gap between what the OpenFlow tables see and what the datapath does is the subject of Labs 11 and 12.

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

Note the token used above is `OXM_OF_PKT_REG0`, not `NXM_NX_XREG0`. The extended registers arrived with OpenFlow 1.3 and use OXM naming, as recorded at `include/openvswitch/meta-flow.h:1044`:

```c
     * OXM: OXM_OF_PKT_REG<N>(<N>) since OF1.3 and v2.4.
```

Typing the NXM form gets you a clear error, which is worth seeing once:

```bash
$ sudo ovs-ofctl add-flow br-reg "table=0,ip,in_port=1 actions=load:0xaaaaaaaabbbbbbbb->NXM_NX_XREG0[],resubmit(,10)"
ovs-ofctl: -:1: NXM_NX_XREG0[]: unknown field `NXM_NX_XREG0'
```

---

## Experiment 8: where the register stops, measured

Everything so far showed a register surviving from table to table. Now find the boundary where it does not survive, because knowing that boundary is what separates using registers from guessing with them.

The boundary is the OpenFlow switch. A register is scoped to one pipeline traversal of one bridge. Send the packet to a different bridge and the registers start again at zero.

Build a second bridge and connect the two with a patch port. A patch port is a virtual cable between two OVS bridges, the software equivalent of a physical cable between two switches.

```bash
$ sudo ovs-vsctl add-br br-reg2 -- set bridge br-reg2 fail-mode=secure
$ sudo ovs-vsctl add-port br-reg patch0 -- set interface patch0 type=patch options:peer=patch1 ofport_request=10
$ sudo ovs-vsctl add-port br-reg2 patch1 -- set interface patch1 type=patch options:peer=patch0 ofport_request=10
```

On the first bridge, load a distinctive value into `reg0` and send the packet across the patch port. On the second bridge, install two rules that report which value arrived: a high-priority rule for the value that was loaded, and a lower-priority rule for zero.

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl del-flows br-reg2
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0xabcd->NXM_NX_REG0[],output:10
EOF
$ sudo ovs-ofctl add-flows br-reg2 - <<'EOF'
table=0,priority=200,ip,reg0=0xabcd actions=drop
table=0,priority=100,ip,reg0=0 actions=drop
EOF
```

Both rules drop, so the outcome is not about forwarding. The question is purely which rule the second bridge selects.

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
 0. ip,reg0=0, priority 100
    drop

Final flow: icmp,reg0=0xabcd,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: drop
```

This is the measurement the whole lab has been building toward.

The trace shows two bridge sections. In `bridge("br-reg")` the load ran and the packet went out the patch port. In `bridge("br-reg2")` the packet matched `reg0=0`, at priority 100, and was dropped. The priority-200 rule for `reg0=0xabcd` was not selected, even though it had the higher priority, because on the second bridge `reg0` was genuinely zero. The register did not cross.

Now notice the apparent contradiction, because it teaches something important. The `Final flow:` line still says `reg0=0xabcd`. How can the register be both `0xabcd` and zero?

Because `Final flow:` reports the end state of the whole translation, and the value written on the first bridge is still sitting in that translation state. It does not describe what the second bridge matched on. The second bridge's own lookup, shown in its bridge section, is the authoritative answer, and it saw zero.

The deeper lesson: `Final flow: reg0=0xabcd` is not a label glued to a packet. It is a line of formatted internal state from `ovs-vswitchd`. No register is ever attached to a frame, and no packet capture will ever show you one. When Experiment 1 said the register was "in" the packet at the end of translation, this is the precise sense in which that was true, and Experiment 8 is where the loose phrasing would have misled you.

So the register's lifetime has a hard edge: one traversal of one OpenFlow switch. Crossing to another bridge resets it. Leaving the host entirely resets it, for the same reason and more obviously, since nothing about a register is ever transmitted. Lab 23 measures that second case across a real tunnel between two physical machines, and shows what you must do instead when a value genuinely has to reach another switch.

---

## Experiment 9: a register that earns its place

A fair objection to Experiment 4: bit 0 there was set purely from `in_port=1`, and `in_port` is still available in table 10. The register was copying something that was never lost. It demonstrated the mechanism but it did not justify it.

Here is a case where the register does real work. Ports 1 and 2 are trusted, port 3 is untrusted. The policy table should not care which specific port a packet came from, only which trust zone it belongs to. Table 0 normalizes many ports into one zone identifier, and the policy table matches the zone.

```bash
$ sudo ovs-ofctl del-flows br-reg
$ sudo ovs-ofctl add-flows br-reg - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
table=0,priority=100,ip,in_port=2 actions=load:0x1->NXM_NX_REG0[0..3],resubmit(,10)
table=0,priority=100,ip,in_port=3 actions=load:0x2->NXM_NX_REG0[0..3],resubmit(,10)
table=10,priority=100,ip,reg0=0x1/0xf actions=resubmit(,20)
table=10,priority=100,ip,reg0=0x2/0xf actions=drop
table=20,priority=100,ip actions=output:2
EOF
```

Zone 1 is trusted, zone 2 is not. Trace a packet from each of the three ports:

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG0[0..3]
10. ip,reg0=0x1/0xf, priority 100
20. ip, priority 100
    output:2
```

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=2,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
 0. ip,in_port=2, priority 100
    load:0x1->NXM_NX_REG0[0..3]
10. ip,reg0=0x1/0xf, priority 100
20. ip, priority 100
    output:2
```

```bash
$ sudo ovs-appctl ofproto/trace br-reg "in_port=3,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8"
 0. ip,in_port=3, priority 100
    load:0x2->NXM_NX_REG0[0..3]
10. ip,reg0=0x2/0xf, priority 100
    drop
```

Ports 1 and 2 produced identical behavior in table 10 despite arriving on different ports, because both normalized to zone 1. Port 3 landed in zone 2 and was dropped.

The value here is not that the register stored information that would otherwise be lost. It is that the register stored a *conclusion* rather than a *fact*. Table 10 contains two rules, and it would still contain exactly two rules if there were fifty trusted ports instead of two. Without the register, the policy table would need one rule per port, and every port added anywhere would require editing the policy table. The classification lives in one place and the policy lives in another.

That is the general shape of the argument for a register: use it when a later stage should depend on a decision rather than on the raw fields that produced the decision.

---

## Experiment 10: registers compared with the other places state can live

A register is one of several fields that can carry information between stages, and choosing correctly means knowing their lifetimes. This experiment is a reading exercise rather than a new pipeline, and it is the piece that lets you move on to Lab 23 without confusion.

| Field | Lifetime | Crosses to another bridge? | On the wire? |
|---|---|---|---|
| `reg0` to `reg15` | one pipeline traversal | no, measured in Experiment 8 | no |
| `xreg0` to `xreg7` | same storage as the above | no | no |
| `metadata` | one pipeline traversal | no | no |
| `ct_mark`, `ct_label` | lifetime of the conntrack entry | yes, via the connection | no |
| `tun_id` (VNI) | the encapsulated packet | yes | yes |
| Header fields | the packet | yes | yes |

Two rows deserve comment now.

`metadata` is a standard OpenFlow 1.3 field, 64 bits wide, with essentially the same lifetime as a register. The registers are a Nicira extension that predates it, which is why they carry NXM names. In practice OVS pipelines use registers because there are sixteen of them and one `metadata`.

`ct_mark` and `ct_label` are the interesting contrast. They are stored on the connection-tracking entry rather than on the packet, so they persist across packets of the same connection and can be read by a later packet entirely. That is a fundamentally different lifetime from a register, which vanishes at the end of one traversal. Labs 18 through 20 cover them.

The row that matters most for Lab 23 is the last two: to move a decision to another switch, it has to be written into something that is physically transmitted. A register never is.

---

## Teardown

Remove everything and return the machine to the state the baseline showed.

```bash
$ sudo ovs-vsctl del-br br-reg2
$ sudo ovs-vsctl del-br br-reg
$ sudo ip netns del ns-a
$ sudo ip netns del ns-b
$ sudo ip netns del ns-c
```

Deleting a namespace deletes the veth end inside it, and deleting that end automatically removes its peer from the bridge, so no separate `ip link delete` is needed.

Confirm the machine is clean, using the same three commands as the baseline:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

This matches the baseline exactly: no namespaces, no bridges, no datapath interfaces.

---

## What you built and why it matters

You wrote a 32-bit scratch field, sliced it into independent flags, matched it two different ways, copied a packet field into it, discovered that a wider register overwrites two narrower ones, and measured the exact boundary where it ceases to exist.

The facts worth carrying forward:

A register is scratch state for one traversal of one OpenFlow switch. It starts at zero on every packet. Sixteen of them exist and none has a built-in meaning.

Writing a slice leaves the other bits alone, and a value that does not fit its destination is rejected at installation.

Testing a flag with an exact match is a latent bug. Use `value/mask`. Experiment 3 showed a higher-priority exact match losing to a lower-priority masked one purely because a second, unrelated bit had been set.

The extended registers overlap the numbered ones, so a bit allocation table needs to cover both.

Use a register when a later stage should depend on a conclusion rather than on the raw fields behind it. If the later stage can just read `in_port`, a register buys nothing.

The register stops at the OpenFlow switch boundary. Experiment 8 measured this with a patch port between two bridges: the second bridge saw zero.

That last fact is the door into Lab 23. There, the boundary is a Geneve tunnel between two physical machines rather than a patch port between two bridges, the consequences are larger, and the question becomes what you must do instead when a value genuinely has to reach the far side.
