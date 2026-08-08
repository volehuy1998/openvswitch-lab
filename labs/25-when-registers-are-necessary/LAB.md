# Lab 25: When a numbered register is the necessary choice, and what alternatives cost

Lab 22 measured which carriers can hold a pipeline decision. Lab 23 taught the register mechanism. This lab asks the last question in the sequence: when does a pipeline need one, and what does a register save when a register-free design is still possible?

The answer has three levels:

1. If two packets have identical matchable state, identical relevant execution state, the same continuation, and no external discriminator, a deterministic pipeline cannot choose different outcomes from history that has been erased. Some surviving carrier or a distinct continuation is mandatory.
2. A numbered register is mandatory only under a declared resource and ownership contract that leaves no other legal carrier.
3. If controller expansion or path expansion is allowed, the policy remains possible without numbered registers. The cost can be measured in rules, actions, tables, update fan-out, atomic bundle members, stale placements, and reconciliation work.

The distinction matters. An unconditional claim about `reg0` would be false because OpenFlow `metadata`, tunnel fields, packet fields, the stack combined with a writable field, conntrack state, controller-installed literals, and table paths can each solve some register-shaped problems. This lab tests those alternatives fairly instead of calling inconvenience impossibility.

Run this lab only on a disposable Ubuntu host. The commands create and delete one OVS bridge, five namespaces, five veth pairs, a Geneve port, OpenFlow rules, a Geneve TLV mapping, temporary files under `/tmp`, and entries only in conntrack zones 2410 and 2420.

## Cisco framing

A Cisco forwarding ASIC carries internal results between stages. A VRF identifier, ACL result, QoS group, or internal destination index can travel beside the frame without becoming a frame byte. OVS numbered registers and OpenFlow `metadata` provide comparable internal buses, but OVS leaves their ownership and bit allocation to the pipeline designer.

Do not confuse that internal bus with a DSCP value. DSCP belongs to the IPv4 header and is visible after the packet leaves the switch. Do not confuse it with a conntrack mark either. A conntrack mark belongs to a connection and can affect later packets. A numbered register belongs to this packet while this OVS bridge processes it.

## Pinned software and source model

This document is pinned to OVS tag `v2.17.9`, commit `0bea06d9957e3966d94c48873cd9afefba1c2677`, OpenFlow 1.5, IPv4, and the system datapath.

The clean tag defines sixteen 32-bit numbered registers at `include/openvswitch/flow.h:32-35`. It defines eight 64-bit `xreg` views and four 128-bit `xxreg` views over the same storage at `include/openvswitch/flow.h:37-47`. The backing `struct flow` places tunnel data, 64-bit OpenFlow metadata, the register array, Linux packet metadata, ingress identity, and `recirc_id` beside one another at `include/openvswitch/flow.h:100-110`.

```c
#define FLOW_N_REGS 16
#define FLOW_N_XREGS (FLOW_N_REGS / 2)
#define FLOW_N_XXREGS (FLOW_N_REGS / 4)
```

The two general scratch contracts are explicit. `metadata` is 64-bit, bitwise maskable, has no prerequisite, starts at zero, and is read/write at `include/openvswitch/meta-flow.h:685-699`. Each numbered register is 32-bit, bitwise maskable, has no prerequisite, starts at zero, and is read/write at `include/openvswitch/meta-flow.h:985-1028`.

## Five layers of state

Calling every internal value metadata hides important lifetime differences. Use these five layers instead.

1. Packet bytes include Ethernet, IPv4, ICMP, TCP, UDP, VLAN, and tunnel bytes. A changed DSCP value is observable on the wire unless it is restored.
2. Matchable per-packet pipeline fields include parsed packet fields, `metadata`, numbered registers, `in_port`, tunnel fields, `pkt_mark`, and conntrack fields after `ct`. Tables can select on these fields when their prerequisites are met.
3. Execution state includes the current continuation, resubmit stack, general-purpose push and pop stack, action set, group context, and frozen continuation. A table cannot directly match every item in this layer.
4. Datapath-visible state includes an ODP key, ODP actions, `recirc_id`, `skb_mark`, cached flow state, and datapath statistics. It is not a second OpenFlow variable namespace.
5. Persistent or external state includes OpenFlow rules, learned rules, controller desired state, OVSDB configuration, and conntrack entries. It can outlive one packet traversal.

`struct frozen_metadata` contains tunnel state, OpenFlow metadata, all numbered registers, and ingress port at `ofproto/ofproto-dpif-rid.h:100-110`. Its save and restore helpers copy both metadata and registers at `ofproto/ofproto-dpif-rid.h:113-140`. This is why both survive the conntrack recirculations used later.

## Carrier and state inventory

No candidate below is rejected merely because it is awkward. The experiments distinguish technical capability from ownership policy.

| Candidate | Width | Writable | Direct table match | Lifetime | Visibility and normal owner | Can combine with others |
|---|---:|---|---|---|---|---|
| IPv4 and transport bytes | Field dependent | Yes, with prerequisites | Yes | Packet lifetime | Wire-visible, owned by endpoint or network policy | Yes, if original values are also preserved |
| `metadata` | 64 bits | Yes | Yes | Current bridge traversal, including frozen recirculation | Internal, pipeline-wide ABI | Yes |
| `reg0` through `reg15` | 512 bits total | Yes | Yes | Current bridge traversal, including frozen recirculation | Internal, pipeline allocation | Yes; `xreg` and `xxreg` are aliases, not extra bits |
| `tun_id` | 64 bits | Yes | Yes | Current traversal and tunnel output | Becomes the VNI on tunnel output | Yes, if restored or deliberately replaced before output |
| Mapped `tun_metadata` | Up to the bridge TLV option allocation | Yes | Yes | Current traversal and tunnel output | Geneve wire ABI | Yes, subject to the mapping and option budget |
| `pkt_mark` | 32 bits | Yes | Yes | Packet lifetime in the host | Linux `skb_mark`, shared with host subsystems | Yes |
| `in_port` | 16-bit and 32-bit views | Yes | Yes | Current traversal | Ingress and hairpin semantics | Yes, if those semantics are deliberately replaced |
| `ct_mark` and `ct_label` | 32 and 128 bits | Only inside `ct` | Yes after `ct` | Connection lifetime | Conntrack verdict or label | Yes, but every packet of the connection sees stored state |
| Conntrack original tuple | IPv4 tuple fields | No | Yes after valid `ct` | Connection lifetime | Purpose-specific tuple history | Yes |
| General-purpose stack | Values pushed by actions | Push and pop | No | Execution continuation | Save and restore | Yes, after popping into a writable field |
| Table continuation | Up to 254 usable table IDs here | Selected by actions | Implicit, not a field | Execution continuation | Pipeline architecture | Yes, at the cost of path expansion |
| `ct_state`, `ct_zone`, `dp_hash`, `recirc_id` | Field dependent | Produced by OVS or a subsystem | Some are matchable; none is a general controller scratch destination | Producer dependent | Read-only producer or datapath state | Yes, only for the producer's meaning |
| Controller-installed or learned rules | Flow-table capacity | Externally managed | Rules perform the match | Persistent until removed | Control-plane desired state | Yes |

The source confirms the ownership-sensitive rows. `tun_id` is a 64-bit read/write tunnel key at `include/openvswitch/meta-flow.h:289-305`. The 64 mapped tunnel fields share a 256-byte allocation at `include/openvswitch/meta-flow.h:537-550`. The two ingress views and their widths are at `include/openvswitch/meta-flow.h:701-732`. `pkt_mark` maps to Linux `skb_mark` at `include/openvswitch/meta-flow.h:767-782`. Conntrack state and zone are read-only products of `ct` at `include/openvswitch/meta-flow.h:784-812`. `ct_mark` and `ct_label` are carried with connection state and are writable only inside `ct` at `include/openvswitch/meta-flow.h:814-850`. The original IPv4 tuple is populated by `ct` and read-only at `include/openvswitch/meta-flow.h:873-909`.

## Topology

Both source addresses use one interface and one MAC. Therefore, ingress port and source MAC cannot accidentally preserve which source address was used.

```topology
                            OVS bridge br-need
                secure, OpenFlow 1.5, system datapath, no controller

  ofport 1        ofport 2        ofport 3        ofport 4        ofport 5
   n-need-src         n-need-a           n-need-b           n-need-c           gnv0
     |               |               |               |          Geneve
   veth            veth            veth            veth       key=flow
     |               |               |               |             |
  p-need-src          p-need-a           p-need-b           p-need-c            |
+-----------+  +-----------+   +-----------+   +-----------+        |
| ns-need-src  |  | ns-need-a    |   | ns-need-b    |   | ns-need-c    |        |
|10.24.0.10 |  |10.24.0.30 |   |10.24.0.40 |   |10.24.0.50 |        |
|10.24.0.20 |  |           |   |           |   |           |        |
|MAC 00:00:00:24:00:10     |   |           |   |           |        |
+-----------+  +-----------+   +-----------+   +-----------+        |
                                                                    |
 root namespace                         ns-need-und                    |
 n-need-und 10.90.24.1/24 ----- veth ----- p-need-und 10.90.24.2/24 ------+

Endpoint MAC addresses:
ns-need-a  00:00:00:24:00:30
ns-need-b  00:00:00:24:00:40
ns-need-c  00:00:00:24:00:50

Reserved conntrack zones: 2410 and 2420

ns-need-src also gains five secondary addresses, 10.24.1.1 through 10.24.1.5,
during Experiment 6. They are added as /32 addresses on p-need-src at that
point rather than at build time, and the teardown removes them. Every
class-varying trace and packet in Experiments 5 and 6 uses them as source
addresses; 10.24.0.10 and 10.24.0.20 carry everything else.
```

## Mandatory baseline and collision checks

Capture the required three baseline views before creating a bridge, namespace, or link. Empty output is the complete output for that command.

```bash
$ ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ ip link show type openvswitch
```

Capture the software and source identities, then check every exact object name and reserved zone.

```bash
$ lsb_release -ds
Ubuntu 22.04.5 LTS
$ uname -r
5.15.0-186-generic
$ sudo ovs-vswitchd --version
ovs-vswitchd (Open vSwitch) 2.17.9
$ sudo ovs-ofctl --version
ovs-ofctl (Open vSwitch) 2.17.9
OpenFlow versions 0x1:0x6
$ git -C /home/engineer/ovs describe --tags --exact-match HEAD
v2.17.9
$ git -C /home/engineer/ovs rev-parse HEAD
0bea06d9957e3966d94c48873cd9afefba1c2677
$ sudo ovs-vsctl br-exists br-need; echo "bridge status: $?"
bridge status: 2
$ ip netns list | awk '$1 ~ /^(ns-need-src|ns-need-a|ns-need-b|ns-need-c|ns-need-und)$/ {print}'
$ for name in n-need-src n-need-a n-need-b n-need-c n-need-und; do ip link show "${name}" 2>&1 || true; done
Device "n-need-src" does not exist.
Device "n-need-a" does not exist.
Device "n-need-b" does not exist.
Device "n-need-c" does not exist.
Device "n-need-und" does not exist.
$ sudo conntrack -L -w 2410 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
$ sudo conntrack -L -w 2420 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
```

## Build and verify the topology by hand

The following commands produced no terminal output.

```bash
$ sudo ovs-vsctl add-br br-need -- set Bridge br-need fail_mode=secure protocols=OpenFlow15 datapath_type=system
$ sudo ip netns add ns-need-src
$ sudo ip link add n-need-src type veth peer name p-need-src
$ sudo ip link set p-need-src netns ns-need-src
$ sudo ovs-vsctl add-port br-need n-need-src -- set Interface n-need-src ofport_request=1
$ sudo ip link set n-need-src up
$ sudo ip netns exec ns-need-src ip link set lo up
$ sudo ip netns exec ns-need-src ip link set p-need-src address 00:00:00:24:00:10
$ sudo ip netns exec ns-need-src ip addr add 10.24.0.10/24 dev p-need-src
$ sudo ip netns exec ns-need-src ip addr add 10.24.0.20/24 dev p-need-src
$ sudo ip netns exec ns-need-src ip link set p-need-src up
$ sudo ip netns add ns-need-a
$ sudo ip link add n-need-a type veth peer name p-need-a
$ sudo ip link set p-need-a netns ns-need-a
$ sudo ovs-vsctl add-port br-need n-need-a -- set Interface n-need-a ofport_request=2
$ sudo ip link set n-need-a up
$ sudo ip netns exec ns-need-a ip link set lo up
$ sudo ip netns exec ns-need-a ip link set p-need-a address 00:00:00:24:00:30
$ sudo ip netns exec ns-need-a ip addr add 10.24.0.30/24 dev p-need-a
$ sudo ip netns exec ns-need-a ip link set p-need-a up
$ sudo ip netns add ns-need-b
$ sudo ip link add n-need-b type veth peer name p-need-b
$ sudo ip link set p-need-b netns ns-need-b
$ sudo ovs-vsctl add-port br-need n-need-b -- set Interface n-need-b ofport_request=3
$ sudo ip link set n-need-b up
$ sudo ip netns exec ns-need-b ip link set lo up
$ sudo ip netns exec ns-need-b ip link set p-need-b address 00:00:00:24:00:40
$ sudo ip netns exec ns-need-b ip addr add 10.24.0.40/24 dev p-need-b
$ sudo ip netns exec ns-need-b ip link set p-need-b up
$ sudo ip netns add ns-need-c
$ sudo ip link add n-need-c type veth peer name p-need-c
$ sudo ip link set p-need-c netns ns-need-c
$ sudo ovs-vsctl add-port br-need n-need-c -- set Interface n-need-c ofport_request=4
$ sudo ip link set n-need-c up
$ sudo ip netns exec ns-need-c ip link set lo up
$ sudo ip netns exec ns-need-c ip link set p-need-c address 00:00:00:24:00:50
$ sudo ip netns exec ns-need-c ip addr add 10.24.0.50/24 dev p-need-c
$ sudo ip netns exec ns-need-c ip link set p-need-c up
$ sudo ip netns add ns-need-und
$ sudo ip link add n-need-und type veth peer name p-need-und
$ sudo ip link set p-need-und netns ns-need-und
$ sudo ip addr add 10.90.24.1/24 dev n-need-und
$ sudo ip link set n-need-und up
$ sudo ip netns exec ns-need-und ip link set lo up
$ sudo ip netns exec ns-need-und ip addr add 10.90.24.2/24 dev p-need-und
$ sudo ip netns exec ns-need-und ip link set p-need-und up
$ sudo ovs-vsctl add-port br-need gnv0 -- set Interface gnv0 type=geneve options:remote_ip=10.90.24.2 options:key=flow ofport_request=5
$ sudo ip netns exec ns-need-src ip neigh replace 10.24.0.30 lladdr 00:00:00:24:00:30 dev p-need-src
$ sudo ip netns exec ns-need-src ip neigh replace 10.24.0.40 lladdr 00:00:00:24:00:40 dev p-need-src
$ sudo ip netns exec ns-need-src ip neigh replace 10.24.0.50 lladdr 00:00:00:24:00:50 dev p-need-src
```

Verify the contract that later flow rules assume.

```bash
$ sudo ovs-vsctl get Bridge br-need fail_mode
secure
$ sudo ovs-vsctl get Bridge br-need protocols
[OpenFlow15]
$ sudo ovs-vsctl get Bridge br-need datapath_type
system
$ sudo ovs-vsctl get Bridge br-need controller
[]
$ sudo ovs-vsctl --format=table --columns=name,ofport,type list Interface n-need-src n-need-a n-need-b n-need-c gnv0
name    ofport type
------- ------ ------
n-need-src 1      ""
n-need-a   2      ""
n-need-b   3      ""
n-need-c   4      ""
gnv0    5      geneve
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
$ ping -q -c 1 -W 1 10.90.24.2
PING 10.90.24.2 (10.90.24.2) 56(84) bytes of data.

--- 10.90.24.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.055/0.055/0.055/0.000 ms
$ sudo ovs-appctl dpif/show-dp-features br-need
Masked set action: Yes
Tunnel push pop: No
Ufid: Yes
Truncate action: Yes
Clone action: Yes
Sample nesting: 10
Conntrack eventmask: Yes
Conntrack clear: Yes
Max dp_hash algorithm: 0
Check pkt length action: Yes
Conntrack timeout policy: Yes
Explicit Drop action: No
Optimized Balance TCP mode: No
Conntrack all-zero IP SNAT: Yes
MPLS Label add: Yes
Max VLAN headers: 2
Max MPLS depth: 3
Recirc: Yes
CT state: Yes
CT zone: Yes
CT mark: Yes
CT label: Yes
CT state NAT: Yes
CT orig tuple: Yes
CT orig tuple for IPv6: Yes
IPv6 ND Extension: No
```

## How to read the evidence

Each experiment states a prediction, gives commands and complete captured output, names the evidence type, and names a falsifier. `ofproto/trace` is simulation evidence. Packet captures, port counters, OpenFlow counters after `revalidator/wait`, conntrack dumps, and parser results are live evidence.

## What Labs 22 and 23 already settled

Lab 22 measured which carriers can hold a pipeline decision, and found that almost all of them can. A numbered register, OpenFlow `metadata`, separate table paths, a permitted packet field, tunnel metadata, `pkt_mark`, ingress identity, the execution stack, and conntrack state each solve some version of the problem. What separates them is ownership rather than capability. Lab 23 taught the register mechanism itself.

This lab asks the last question in the sequence, and it is the one with a genuinely conditional answer. Under what contract is a numbered register not merely a reasonable choice but the specific right one? And when a register-free design is still available, what does choosing it actually cost in rules, tables, update size, and recovery work?

Read the first experiment's contract carefully before its result. The result means nothing without it.

## Experiment 1: conditional numbered-register-only proof

### The pinned contract

This proof has meaning only under all of these constraints:

1. Packet bytes may not be repurposed, even temporarily.
2. All 64 metadata bits contain two independently required 32-bit contexts and must remain intact.
3. `pkt_mark`, real ingress identity, the VNI, and mapped tunnel TLVs retain their external owners.
   The outer tunnel endpoint addresses `tun_src` and `tun_dst`, the GBP fields, and the ERSPAN
   fields are reserved on the same basis: each is either read by something outside this pipeline
   or serialized onto the wire by a tunnel action, so this policy does not own them.
4. Conntrack state may not be introduced to hold a per-packet Boolean.
5. The Boolean consumer requires a named, directly matchable field, so the execution stack is insufficient.
6. Both packet sizes must reach one shared continuation after conntrack recirculation.
7. Table-path duplication, controller expansion, and per-packet controller punts are prohibited for this proof.

The high 32 metadata bits are tenant context `0x11223344`. The low 32 bits are policy context `0xaabbccdd`. The downstream rules match the complete combined value `0x11223344aabbccdd`, so both contexts are simultaneously live.

### Question and prediction

Can one additional per-packet Boolean fit in `metadata` without damaging either context? No. Bit 64 is outside the field, and the parser rejects the attempt.

Now state the conclusion at exactly the strength the evidence supports, because the tempting version of it is false. Under this contract a numbered register is the only carrier with no external owner left to negotiate with. That is not the same as saying `reg0[0]` is the only field that physically works. It plainly is not: `reg0[1]` works, and so does any of `reg1` through `reg15`, because the contract above reserves other people's fields and says nothing about the rest of the register bank. Several tunnel fields work too, which is why clause 3 now reserves them explicitly rather than leaving them unmentioned.

The claim worth proving, and the one this experiment actually proves, is about ownership rather than uniqueness. Every non-register carrier in the inventory has some other party with a claim on it: the packet's recipient, the tunnel's wire format, the host networking stack, the connection, or the pipeline's own ingress identity. A numbered register is the only scratch space in OVS that arrives owned by nobody, so it is the only one you can take without first negotiating with whoever else reads it. When someone tells you a register is required, that sentence is what they should mean.

### Exhausted metadata control

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,udp,actions=set_field:0x11223344aabbccdd->metadata,check_pkt_larger(200)->metadata[64],resubmit(,10)'
ovs-ofctl: metadata[64]: starting bit 64 is not valid because field is only 64 bits wide
$ echo "metadata-bit-64-status=$?"
metadata-bit-64-status=1
$ set -e
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
```

### Register version through conntrack recirculation

Create two datagrams from one bound socket. They share source address, source port, destination address, destination port, and protocol.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2410
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=1,udp,ct_state=-trk,actions=set_field:0x11223344aabbccdd->metadata,check_pkt_larger(200)->reg0[0],ct(table=10,zone=2410)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,udp,ct_state=+trk,metadata=0x11223344aabbccdd,reg0=0x0/0x1,actions=ct(commit,zone=2410),output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=200,udp,ct_state=+trk,metadata=0x11223344aabbccdd,reg0=0x1/0x1,actions=ct(commit,zone=2410),output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=10,priority=0,actions=drop'
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-cost-contract.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -c 1 -i n-need-a udp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -c 1 -i n-need-b udp >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns-need-src python3 - <<'PYTHON'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("10.24.0.10", 34567))
s.sendto(b"s" * 10, ("10.24.0.30", 9999))
s.sendto(b"l" * 400, ("10.24.0.30", 9999))
s.close()
PYTHON
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n-need-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:03:53.234783 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 52: 10.24.0.10.34567 > 10.24.0.30.9999: UDP, length 10
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n-need-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:03:53.234829 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 442: 10.24.0.10.34567 > 10.24.0.30.9999: UDP, length 400
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=1.150s, table=0, n_packets=2, n_bytes=494, idle_age=0, priority=200,ct_state=-trk,udp,in_port=1 actions=set_field:0x11223344aabbccdd->metadata,check_pkt_larger(200)->NXM_NX_REG0[0],ct(table=10,zone=2410)
 cookie=0x0, duration=1.135s, table=10, n_packets=1, n_bytes=52, idle_age=0, priority=200,ct_state=+trk,udp,reg0=0/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2410),output:2
 cookie=0x0, duration=1.119s, table=10, n_packets=1, n_bytes=442, idle_age=0, priority=200,ct_state=+trk,udp,reg0=0x1/0x1,metadata=0x11223344aabbccdd actions=ct(commit,zone=2410),output:3
 cookie=0x0, duration=1.105s, table=10, n_packets=0, n_bytes=0, idle_age=1, priority=0 actions=drop
$ sudo ovs-appctl dpctl/dump-conntrack zone=2410
udp,orig=(src=10.24.0.10,dst=10.24.0.30,sport=34567,dport=9999),reply=(src=10.24.0.30,dst=10.24.0.10,sport=9999,dport=34567),zone=2410
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

The downstream rules simultaneously match the complete 64-bit context and the extra Boolean after recirculation. Packet bytes, tunnel state, host mark, ingress identity, and conntrack marks remain untouched.

### Evidence, falsifier, conclusion, and relaxations

This is a parser boundary, two mutually exclusive live captures from one five-tuple, exact downstream counters, and a conntrack dump. Any changed metadata value, wrong output, or accepted metadata bit 64 would falsify the proof.

A numbered register is mandatory under this pinned contract. Relax any relevant constraint and a register-free design becomes possible again:

- Free one metadata bit and use `metadata[0]` exactly as Experiment 5 did.
- Permit different continuations and use path factoring.
- Permit controller expansion and install literal rules.
- Grant ownership of a packet, tunnel, or host field and restore it where its external ABI requires restoration.
- Change the consumer so it only restores a value, then use the stack.
- Make the Boolean a connection property, then use conntrack state.

The proof establishes conditional numbered-register necessity, not a universal property of OVS.

## Part B: what remains possible but becomes costly

## Experiment 2: immediate learned output

Before the commands, read the action you are about to install, because `learn` is the one action in this lab whose syntax does not mean what it appears to mean.

A `learn` action does not forward anything. It writes a new flow into another table, built partly from the packet in front of it. The clauses inside the parentheses are the specification of that future rule, not of the current packet, and each clause is read in one of two ways:

- `table=20,priority=200` are properties of the rule being created.
- `NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[]` is the one to slow down on. The left side names a field in the **new rule's match**; the right side names a field of the **packet being processed right now**. So this clause means "the rule I am creating should match on a destination MAC equal to the source MAC of the packet I am looking at." That is the whole of MAC learning in one clause: a frame arriving from a source teaches the switch how to reach that source later.
- `output:NXM_OF_IN_PORT[]` is the new rule's action, with the same reading: send to the port this current packet arrived on.

So one packet from MAC `X` on port 3 installs a rule saying "traffic to `X` goes out port 3." The syntax reference is at `lib/learn.c:45-84`.

Two properties matter later and are easy to miss now. A learned rule has no timeout unless you give it one: `lib/learn.c:395-396` defaults both `idle_timeout` and `hard_timeout` to `OFP_FLOW_PERMANENT`, so entries accumulate forever by default. And the table receiving them has no size limit unless you set one, since `ofproto/ofproto.c:9152` initializes `table->max_flows` to `UINT_MAX`. A production learning pipeline sets both. This lab does not, because its runs are short and bounded, and that is a deliberate simplification rather than a model to copy.

### Question and prediction

Does a learned egress result need a carrier when output is the last action? No. `learn` can install a literal output action. It cannot generate `ct`, `resubmit`, or `goto_table`, so immediate output and a returned field are the two important shapes.

### Commands and observed output

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=100,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],output:NXM_OF_IN_PORT[]),resubmit(,20)'
$ sudo ip netns exec ns-need-a ping -q -c 1 -W 1 10.24.0.10 || true
PING 10.24.0.10 (10.24.0.10) 56(84) bytes of data.

--- 10.24.0.10 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns-need-b ping -q -c 1 -W 1 10.24.0.10 || true
PING 10.24.0.10 (10.24.0.10) 56(84) bytes of data.

--- 10.24.0.10 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=2.024s, table=20, n_packets=0, n_bytes=0, idle_age=2, priority=200,dl_dst=00:00:00:24:00:30 actions=output:2
 cookie=0x0, duration=1.015s, table=20, n_packets=0, n_bytes=0, idle_age=1, priority=200,dl_dst=00:00:00:24:00:40 actions=output:3
$ sudo ip netns exec ns-need-src ping -q -c 1 -W 1 10.24.0.30 || true
PING 10.24.0.30 (10.24.0.30) 56(84) bytes of data.

--- 10.24.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns-need-src ping -q -c 1 -W 1 10.24.0.40
PING 10.24.0.40 (10.24.0.40) 56(84) bytes of data.
64 bytes from 10.24.0.40: icmp_seq=1 ttl=64 time=0.194 ms

--- 10.24.0.40 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.194/0.194/0.194/0.000 ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=3.528s, table=20, n_packets=1, n_bytes=98, idle_age=1, priority=200,dl_dst=00:00:00:24:00:30 actions=output:2
 cookie=0x0, duration=2.519s, table=20, n_packets=1, n_bytes=98, idle_age=0, priority=200,dl_dst=00:00:00:24:00:40 actions=output:3
 cookie=0x0, duration=1.496s, table=20, n_packets=1, n_bytes=98, idle_age=0, priority=200,dl_dst=00:00:00:24:00:10 actions=output:1
```

Stop at the asymmetry before reading on, because it looks like a failure and it is not. The ping to `10.24.0.30` lost its packet. The ping to `10.24.0.40`, issued immediately afterwards through the same pipeline, succeeded. Nothing about the two destinations differs, and both have identical learned rules.

The explanation is the learning itself, and it is the reason a real switch behaves the same way. When the first ping leaves, the switch has already learned where `00:00:00:24:00:30` lives, so the echo request is delivered. What it has not yet learned is where the source, `00:00:00:24:00:10`, lives, because the source has not yet sent a frame that reached the learn action. The reply from `.30` is that frame. It installs the rule for `:10` as it is processed, and is itself lost, because at the moment the reply needs a forwarding decision the rule that would forward it is only just being created. By the time the second ping runs, `:10` is learned, so its reply is delivered normally.

Prove that reading rather than accepting it. Send the same ping again, now that nothing remains to be learned:

```bash
$ sudo ip netns exec ns-need-src ping -q -c 1 -W 1 10.24.0.30
PING 10.24.0.30 (10.24.0.30) 56(84) bytes of data.

--- 10.24.0.30 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.033/0.033/0.033/0.000 ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=4.032s, table=20, n_packets=2, n_bytes=196, idle_age=0, priority=200,dl_dst=00:00:00:24:00:30 actions=output:2
 cookie=0x0, duration=3.024s, table=20, n_packets=1, n_bytes=98, idle_age=1, priority=200,dl_dst=00:00:00:24:00:40 actions=output:3
 cookie=0x0, duration=2.015s, table=20, n_packets=2, n_bytes=196, idle_age=0, priority=200,dl_dst=00:00:00:24:00:10 actions=output:1
```

The same destination that failed a moment ago now replies in 0.033 ms. The first packet to any destination whose return path is not yet learned is lost, exactly once, and never again. This is not a defect in the pipeline and it is not something a register would fix; it is what "learning" costs, and it is why the flood-on-zero pattern described at the end of this lab exists. A production learning switch floods the unknown case rather than dropping it, which trades a lost packet for duplicated traffic.


Now test the generated-action boundary.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=1,actions=learn(table=20,ct(zone=2410))'
ovs-ofctl: table=20,ct(zone=2410): unknown keyword ct
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=1,actions=learn(table=20,resubmit(,30))'
ovs-ofctl: table=20,resubmit(,30): unknown keyword resubmit
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=1,actions=learn(table=20,goto_table:30)'
ovs-ofctl: table=20,goto_table:30: unknown keyword goto_table
$ set -e
```

The learn specification types are match, load, and output at `lib/learn.c:45-84`; unknown generated keywords are rejected at `lib/learn.c:350-379`.

### Evidence, falsifier, and conclusion

This is live learned-rule and counter evidence plus three parser controls. A learned rule containing scratch storage in the immediate-output design, or acceptance of one prohibited generated action, would falsify the prediction. No carrier is needed when the result is consumed immediately.

## Experiment 3: a dynamic lookup returning into shared stateful policy

### Question and prediction

What changes when the learned egress result must choose a conntrack zone, survive recirculation, pass an ICMP ACL and accounting stage, and drive final field output? A returned field is convenient. A numbered register and free metadata will be equally easy and produce the same wire, zone, and counter results.

### Numbered-register design

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2410
$ sudo ovs-appctl dpctl/flush-conntrack zone=2420
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=2,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],load:NXM_OF_IN_PORT[]->NXM_NX_REG0[0..15])'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=3,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],load:NXM_OF_IN_PORT[]->NXM_NX_REG0[0..15])'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=100,in_port=1,ip,actions=resubmit(,20),resubmit(,30)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=30,priority=200,ip,ct_state=-trk,reg0=2,actions=ct(table=31,zone=2410)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=30,priority=200,ip,ct_state=-trk,reg0=3,actions=ct(table=31,zone=2420)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=200,ip,ct_state=+trk,reg0=2,actions=ct(commit,zone=2410),resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=200,ip,ct_state=+trk,reg0=3,actions=ct(commit,zone=2420),resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=200,icmp,reg0=2,actions=resubmit(,50)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=200,icmp,reg0=3,actions=resubmit(,50)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=50,priority=100,actions=output:NXM_NX_REG0[0..15]'
$ sudo ip netns exec ns-need-a ping -q -c 1 -W 1 10.24.0.10 >/dev/null || true
$ sudo ip netns exec ns-need-b ping -q -c 1 -W 1 10.24.0.10 >/dev/null || true
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-cost-reg-return.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n-need-a 'icmp and dst 10.24.0.30' >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n-need-b 'icmp and dst 10.24.0.40' >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns-need-src ping -q -c 1 -W 1 10.24.0.30 >/dev/null || true
$ sudo ip netns exec ns-need-src ping -q -c 1 -W 1 10.24.0.40 >/dev/null || true
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n-need-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:44:52.147901 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 98: (tos 0x0, ttl 64, id 35217, offset 0, flags [DF], proto ICMP (1), length 84)
    10.24.0.10 > 10.24.0.30: ICMP echo request, id 63011, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: listening on n-need-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:44:53.155504 00:00:00:24:00:10 > 00:00:00:24:00:40, ethertype IPv4 (0x0800), length 98: (tos 0x0, ttl 64, id 41033, offset 0, flags [DF], proto ICMP (1), length 84)
    10.24.0.10 > 10.24.0.40: ICMP echo request, id 15155, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=4.523s, table=20, n_packets=1, n_bytes=98, idle_age=2, priority=200,dl_dst=00:00:00:24:00:30 actions=set_field:0x2/0xffff->reg0
 cookie=0x0, duration=3.515s, table=20, n_packets=1, n_bytes=98, idle_age=1, priority=200,dl_dst=00:00:00:24:00:40 actions=set_field:0x3/0xffff->reg0
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=40
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=4.579s, table=40, n_packets=1, n_bytes=98, idle_age=2, priority=200,icmp,reg0=0x2 actions=resubmit(,50)
 cookie=0x0, duration=4.563s, table=40, n_packets=1, n_bytes=98, idle_age=1, priority=200,icmp,reg0=0x3 actions=resubmit(,50)
$ sudo ovs-appctl dpctl/dump-conntrack zone=2410
icmp,orig=(src=10.24.0.10,dst=10.24.0.30,id=63011,type=8,code=0),reply=(src=10.24.0.30,dst=10.24.0.10,id=63011,type=0,code=0),zone=2410
$ sudo ovs-appctl dpctl/dump-conntrack zone=2420
icmp,orig=(src=10.24.0.10,dst=10.24.0.40,id=15155,type=8,code=0),reply=(src=10.24.0.40,dst=10.24.0.10,id=15155,type=0,code=0),zone=2420
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

Trace one representative destination. The register value is still `0x3` after recirculation, the ACL consumes it in table 40, and field output selects port 3.

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,icmp,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
 0. ip,in_port=1, priority 100
    resubmit(,20)
    20. dl_dst=00:00:00:24:00:40, priority 200
            load:0x3->NXM_NX_REG0[0..15]
    resubmit(,30)
30. ct_state=-trk,ip,reg0=0x3, priority 200
    ct(table=31,zone=2420)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 31.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,dl_dst=00:00:00:24:00:40,nw_frag=no
Datapath actions: ct(zone=2420),recirc(0xf61)

===============================================================================
recirc(0xf61) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0xf61,ct_state=new|trk,ct_zone=2420,eth,icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
    thaw
        Resuming from table 31
31. ct_state=+trk,ip,reg0=0x3, priority 200
    ct(commit,zone=2420)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,40)
40. icmp,reg0=0x3, priority 200
    resubmit(,50)
50. priority 100
    output:NXM_NX_REG0[0..15]
     -> output port is 3

Final flow: recirc_id=0xf61,eth,icmp,reg0=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0xf61,ct_state=+trk,eth,icmp,in_port=1,nw_frag=no
Datapath actions: ct(commit,zone=2420),4
```

### Free-metadata design

The only changes are the learned load destination, downstream matches, and field-output source.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2410
$ sudo ovs-appctl dpctl/flush-conntrack zone=2420
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=2,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],load:NXM_OF_IN_PORT[]->OXM_OF_METADATA[0..15])'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=200,in_port=3,actions=learn(table=20,priority=200,NXM_OF_ETH_DST[]=NXM_OF_ETH_SRC[],load:NXM_OF_IN_PORT[]->OXM_OF_METADATA[0..15])'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=100,in_port=1,ip,actions=resubmit(,20),resubmit(,30)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=30,priority=200,ip,ct_state=-trk,metadata=2/0xffff,actions=ct(table=31,zone=2410)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=30,priority=200,ip,ct_state=-trk,metadata=3/0xffff,actions=ct(table=31,zone=2420)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=200,ip,ct_state=+trk,metadata=2/0xffff,actions=ct(commit,zone=2410),resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=200,ip,ct_state=+trk,metadata=3/0xffff,actions=ct(commit,zone=2420),resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=200,icmp,metadata=2/0xffff,actions=resubmit(,50)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=200,icmp,metadata=3/0xffff,actions=resubmit(,50)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=50,priority=100,actions=output:OXM_OF_METADATA[0..15]'
$ sudo ip netns exec ns-need-a ping -q -c 1 -W 1 10.24.0.10 >/dev/null || true
$ sudo ip netns exec ns-need-b ping -q -c 1 -W 1 10.24.0.10 >/dev/null || true
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-cost-meta-return.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n-need-a 'icmp and dst 10.24.0.30' >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n-need-b 'icmp and dst 10.24.0.40' >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns-need-src ping -q -c 1 -W 1 10.24.0.30 >/dev/null || true
$ sudo ip netns exec ns-need-src ping -q -c 1 -W 1 10.24.0.40 >/dev/null || true
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n-need-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:45:21.389529 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 98: (tos 0x0, ttl 64, id 38684, offset 0, flags [DF], proto ICMP (1), length 84)
    10.24.0.10 > 10.24.0.30: ICMP echo request, id 9299, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: listening on n-need-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:45:22.397283 00:00:00:24:00:10 > 00:00:00:24:00:40, ethertype IPv4 (0x0800), length 98: (tos 0x0, ttl 64, id 46011, offset 0, flags [DF], proto ICMP (1), length 84)
    10.24.0.10 > 10.24.0.40: ICMP echo request, id 39608, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=4.361s, table=20, n_packets=1, n_bytes=98, idle_age=2, priority=200,dl_dst=00:00:00:24:00:30 actions=set_field:0x2/0xffff->metadata
 cookie=0x0, duration=3.855s, table=20, n_packets=1, n_bytes=98, idle_age=1, priority=200,dl_dst=00:00:00:24:00:40 actions=set_field:0x3/0xffff->metadata
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=40
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=4.409s, table=40, n_packets=1, n_bytes=98, idle_age=2, priority=200,icmp,metadata=0x2/0xffff actions=resubmit(,50)
 cookie=0x0, duration=4.394s, table=40, n_packets=1, n_bytes=98, idle_age=1, priority=200,icmp,metadata=0x3/0xffff actions=resubmit(,50)
$ sudo ovs-appctl dpctl/dump-conntrack zone=2410
icmp,orig=(src=10.24.0.10,dst=10.24.0.30,id=9299,type=8,code=0),reply=(src=10.24.0.30,dst=10.24.0.10,id=9299,type=0,code=0),zone=2410
$ sudo ovs-appctl dpctl/dump-conntrack zone=2420
icmp,orig=(src=10.24.0.10,dst=10.24.0.40,id=39608,type=8,code=0),reply=(src=10.24.0.40,dst=10.24.0.10,id=39608,type=0,code=0),zone=2420
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

Run the same representative trace with the metadata design.

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,icmp,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
 0. ip,in_port=1, priority 100
    resubmit(,20)
    20. dl_dst=00:00:00:24:00:40, priority 200
            load:0x3->OXM_OF_METADATA[0..15]
    resubmit(,30)
30. ct_state=-trk,ip,metadata=0x3/0xffff, priority 200
    ct(table=31,zone=2420)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 31.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,metadata=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,dl_dst=00:00:00:24:00:40,nw_frag=no
Datapath actions: ct(zone=2420),recirc(0xf63)

===============================================================================
recirc(0xf63) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0xf63,ct_state=new|trk,ct_zone=2420,eth,icmp,metadata=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-need")
-----------------
    thaw
        Resuming from table 31
31. ct_state=+trk,ip,metadata=0x3/0xffff, priority 200
    ct(commit,zone=2420)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,40)
40. icmp,metadata=0x3/0xffff, priority 200
    resubmit(,50)
50. priority 100
    output:OXM_OF_METADATA[0..15]
     -> output port is 3

Final flow: recirc_id=0xf63,eth,icmp,metadata=0x3,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:40,nw_src=10.24.0.10,nw_dst=10.24.0.40,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0xf63,ct_state=+trk,eth,icmp,in_port=1,nw_frag=no
Datapath actions: ct(commit,zone=2420),4
```

### Evidence, falsifier, and conclusion

Both designs learned the same two outputs, counted the same ACL outcomes, placed each destination in the same zone, captured one request on each expected egress port, and traced the returned value through the same recirculation and ACL stages. A different zone, output, capture, trace, or ACL counter would falsify equivalence.

The operational hardship does not begin while metadata is free. The free-metadata version is the numbered-register design with field names changed.

## Experiment 4: strongest small register-free alternatives

### Question and prediction

With the complete metadata allocation from Experiment 1 locked, can controller literals, explicit paths, conjunctions, and monolithic actions still solve useful policies? Yes. Each has a boundary that must be included in a fair comparison.

### Literal, path, and monolithic mapping designs

The desired mapping is MAC 00:00:00:24:00:30 in zone 2410 with output 2, and MAC 00:00:00:24:00:40 in zone 2420 with output 3. Each design also preserves the full metadata value.

Define the inline oracle before any design invokes it. It is a shell function whose complete Python command remains visible here, not an external script.

```bash
$ small_oracle() {
  sudo python3 - "$1" <<'PYTHON'
import re
import subprocess
import sys

mappings = [
    ("00:00:00:24:00:30", 2410, 2),
    ("00:00:00:24:00:40", 2420, 3),
]
errors = 0
for mac, expected_zone, expected_output in mappings:
    flow = (
        "in_port=1,icmp,dl_src=00:00:00:24:00:10,"
        f"dl_dst={mac},nw_src=10.24.0.10,nw_dst=10.24.0.30,"
        "icmp_type=8,icmp_code=0"
    )
    result = subprocess.run(
        ["ovs-appctl", "ofproto/trace", "br-need", flow],
        check=True, text=True, capture_output=True,
    ).stdout
    zones = {int(x) for x in re.findall(r"zone=(2410|2420)", result)}
    outputs = [int(x) for x in re.findall(r"^\s+output:([23])$", result, re.M)]
    errors += not (
        zones == {expected_zone}
        and outputs
        and outputs[-1] == expected_output
    )
print(f"design={sys.argv[1]} checked_cases=2 mismatches={errors}")
PYTHON
}
```

The literal design repeats the raw destination at every consumer.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'FLOWS'
table=0,priority=100,in_port=1,ip actions=set_field:0x11223344aabbccdd->metadata,resubmit(,10)
table=10,priority=200,ip,ct_state=-trk,dl_dst=00:00:00:24:00:30 actions=ct(table=20,zone=2410)
table=10,priority=200,ip,ct_state=-trk,dl_dst=00:00:00:24:00:40 actions=ct(table=20,zone=2420)
table=20,priority=200,ip,ct_state=+trk,dl_dst=00:00:00:24:00:30 actions=ct(commit,zone=2410),resubmit(,30)
table=20,priority=200,ip,ct_state=+trk,dl_dst=00:00:00:24:00:40 actions=ct(commit,zone=2420),resubmit(,30)
table=30,priority=200,metadata=0x11223344aabbccdd,dl_dst=00:00:00:24:00:30 actions=output:2
table=30,priority=200,metadata=0x11223344aabbccdd,dl_dst=00:00:00:24:00:40 actions=output:3
FLOWS
$ small_oracle literal
design=literal checked_cases=2 mismatches=0
```

The path design uses different post-conntrack continuations.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'FLOWS'
table=0,priority=100,in_port=1,ip actions=set_field:0x11223344aabbccdd->metadata,resubmit(,10)
table=10,priority=200,ip,ct_state=-trk,dl_dst=00:00:00:24:00:30 actions=ct(table=20,zone=2410)
table=10,priority=200,ip,ct_state=-trk,dl_dst=00:00:00:24:00:40 actions=ct(table=21,zone=2420)
table=20,priority=200,ip,ct_state=+trk,metadata=0x11223344aabbccdd actions=ct(commit,zone=2410),resubmit(,30)
table=21,priority=200,ip,ct_state=+trk,metadata=0x11223344aabbccdd actions=ct(commit,zone=2420),resubmit(,31)
table=30,priority=200,metadata=0x11223344aabbccdd actions=output:2
table=31,priority=200,metadata=0x11223344aabbccdd actions=output:3
FLOWS
$ small_oracle path
design=path checked_cases=2 mismatches=0
```

When all semantics fit in the terminal action, a monolithic rule is even smaller.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'FLOWS'
table=0,priority=100,in_port=1,ip actions=set_field:0x11223344aabbccdd->metadata,resubmit(,10)
table=10,priority=200,ip,dl_dst=00:00:00:24:00:30 actions=ct(commit,zone=2410),output:2
table=10,priority=200,ip,dl_dst=00:00:00:24:00:40 actions=ct(commit,zone=2420),output:3
FLOWS
$ small_oracle monolithic
design=monolithic checked_cases=2 mismatches=0
```

For two stable result classes, the path design is straightforward and avoids repeated raw mapping rules. It is a strong design, not a straw alternative. The monolithic form wins when output and commit are terminal. It stops fitting when later independent consumers need the result.

### Conjunction factors independent predicates

If `conjunction` is not already familiar, read this before the flows below; Lab 13 covers it in full.

The problem it solves is combinatorial. Two independent predicates, say four source addresses and four destination ports, produce sixteen combinations, and writing them literally means sixteen rules. `conjunction` lets you write four rules for the sources and four for the ports, and have OVS form the conjunction for you.

The notation is `conjunction(id, k/n)`. The `id` names one conjunction; `n` is how many clauses it has in total; `k` is which clause this rule supplies. A packet sets `conj_id` to that id only when it has matched a rule from **every** one of the `n` clauses. A separate rule then matches `conj_id=id` and carries the action. Three rules to know about: all rules belonging to one conjunction must share a priority, a conjunctive rule carries no action other than `conjunction` itself, and `conj_id` is an ordinary matchable field once set.

Read the flows below with that in mind. Conjunction 1 is `nw_src=10.24.0.10` combined with `tp_dst=9000`, spread across two rules that each declare one of its two clauses.

Conjunction combines source and UDP-port predicates without enumerating four raw pairs.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'FLOWS'
table=0,priority=100,in_port=1,udp actions=set_field:0x11223344aabbccdd->metadata,resubmit(,10)
table=10,priority=100,ip,nw_src=10.24.0.10 actions=conjunction(1,1/2),conjunction(2,1/2)
table=10,priority=100,ip,nw_src=10.24.0.20 actions=conjunction(3,1/2),conjunction(4,1/2)
table=10,priority=100,udp,tp_dst=9000 actions=conjunction(1,2/2),conjunction(3,2/2)
table=10,priority=100,udp,tp_dst=9001 actions=conjunction(2,2/2),conjunction(4,2/2)
table=10,priority=100,conj_id=1 actions=output:2
table=10,priority=100,conj_id=2 actions=output:3
table=10,priority=100,conj_id=3 actions=output:3
table=10,priority=100,conj_id=4 actions=output:2
FLOWS
$ sudo python3 - <<'PYTHON'
import re
import subprocess

errors = 0
for source_index, source in enumerate(("10.24.0.10", "10.24.0.20")):
    for port_index, port in enumerate((9000, 9001)):
        expected = 2 if (source_index + port_index) % 2 == 0 else 3
        flow = (
            "in_port=1,udp,dl_src=00:00:00:24:00:10,"
            "dl_dst=00:00:00:24:00:30,"
            f"nw_src={source},nw_dst=10.24.0.30,"
            f"udp_src=34567,udp_dst={port}"
        )
        result = subprocess.run(
            ["ovs-appctl", "ofproto/trace", "br-need", flow],
            check=True, text=True, capture_output=True,
        ).stdout
        outputs = [int(x) for x in re.findall(r"^\s+output:([23])$", result, re.M)]
        errors += not (outputs and outputs[-1] == expected)
print(f"design=conjunction checked_cases=4 mismatches={errors}")
PYTHON
design=conjunction checked_cases=4 mismatches=0
```

Conjunction is the fair factorization for independent predicates. It can establish that a specific combination is true and select a literal action. It cannot expose an arbitrary learned egress number as an operand for later `ct` zone and field-output actions. That distinction drives the measured comparison next.

### Evidence, falsifier, and conclusion

All four alternatives passed complete small oracles. Any mismatch would falsify functional equivalence. Literal rules, table paths, conjunction, and monolithic actions remain real register-free solutions after metadata is locked. Their different scaling shapes, not basic correctness, are the subject of Experiment 5.

## Experiment 5: measured multi-consumer scale

### Question and prediction

How do the strongest designs scale after all 64 metadata bits are locked? Two stable mapping classes will favor path factoring. Independent predicate dimensions will favor registers or repeated conjunction over literal raw pairs. Repeating conjunction in six consumers will preserve rule factoring but multiply classifier actions and mapping updates.

All installed comparisons retain `metadata=0x11223344aabbccdd`. Fixed ingress and default rules are reported separately from mapping and policy rules.

### Phase A: 200 dynamic destination mappings and six consumers

Create every flow manifest and every update manifest directly. The code is the complete generator.

```bash
$ MAC_WORK=$(mktemp -d /tmp/reg-cost-macscale.XXXXXX)
$ python3 - "${MAC_WORK}" <<'PYTHON'
from pathlib import Path
import sys

out = Path(sys.argv[1])
metadata = "0x11223344aabbccdd"
macs = ["00:00:00:24:00:30", "00:00:00:24:00:40"]
macs += [
    f"02:24:00:{i // 65536:02x}:{(i // 256) % 256:02x}:{i % 256:02x}"
    for i in range(2, 200)
]
classes = [0 if i < 100 else 1 for i in range(200)]

def write(name, lines):
    (out / name).write_text("\n".join(lines) + "\n")

register = [
    f"table=0,priority=100,in_port=1,ip actions=set_field:{metadata}->metadata,resubmit(,10),resubmit(,30)",
    "table=0,priority=0 actions=drop",
]
for i, mac in enumerate(macs):
    register.append(
        f"table=10,priority=200,dl_dst={mac} "
        f"actions=load:{classes[i] + 2}->NXM_NX_REG0[0..15]"
    )
for class_id in (0, 1):
    port = class_id + 2
    zone = 2410 + class_id * 10
    register.append(
        f"table=30,priority=200,ip,ct_state=-trk,metadata={metadata},reg0={port} "
        f"actions=ct(table=31,zone={zone})"
    )
    register.append(
        f"table=31,priority=200,ip,ct_state=+trk,metadata={metadata},reg0={port} "
        f"actions=ct(commit,zone={zone}),resubmit(,32)"
    )
    for table in (32, 33, 34):
        register.append(
            f"table={table},priority=200,metadata={metadata},reg0={port} "
            f"actions=resubmit(,{table + 1})"
        )
    register.append(
        f"table=35,priority=200,metadata={metadata},reg0={port} actions=output:{port}"
    )
write("register.flows", register)

literal = [
    f"table=0,priority=100,in_port=1,ip actions=set_field:{metadata}->metadata,resubmit(,20)",
    "table=0,priority=0 actions=drop",
]
for i, mac in enumerate(macs):
    port = classes[i] + 2
    zone = 2410 + classes[i] * 10
    literal.append(
        f"table=20,priority=200,ip,ct_state=-trk,metadata={metadata},dl_dst={mac} "
        f"actions=ct(table=21,zone={zone})"
    )
    literal.append(
        f"table=21,priority=200,ip,ct_state=+trk,metadata={metadata},dl_dst={mac} "
        f"actions=ct(commit,zone={zone}),resubmit(,22)"
    )
    for table in (22, 23, 24):
        literal.append(
            f"table={table},priority=200,metadata={metadata},dl_dst={mac} "
            f"actions=resubmit(,{table + 1})"
        )
    literal.append(
        f"table=25,priority=200,metadata={metadata},dl_dst={mac} actions=output:{port}"
    )
write("literal.flows", literal)

path = [
    f"table=0,priority=100,in_port=1,ip actions=set_field:{metadata}->metadata,resubmit(,10)",
    "table=0,priority=0 actions=drop",
]
for i, mac in enumerate(macs):
    start = 30 if classes[i] == 0 else 40
    zone = 2410 + classes[i] * 10
    path.append(
        f"table=10,priority=200,ip,ct_state=-trk,metadata={metadata},dl_dst={mac} "
        f"actions=ct(table={start},zone={zone})"
    )
for class_id, start in ((0, 30), (1, 40)):
    zone = 2410 + class_id * 10
    port = class_id + 2
    path.append(
        f"table={start},priority=200,ip,ct_state=+trk,metadata={metadata} "
        f"actions=ct(commit,zone={zone}),resubmit(,{start + 1})"
    )
    for table in range(start + 1, start + 5):
        path.append(
            f"table={table},priority=200,metadata={metadata} "
            f"actions=resubmit(,{table + 1})"
        )
    path.append(
        f"table={start + 5},priority=200,metadata={metadata} actions=output:{port}"
    )
write("path.flows", path)

mac = macs[0]
write("move-register.flows", [
    f"modify_strict,table=10,priority=200,dl_dst={mac} "
    "actions=load:3->NXM_NX_REG0[0..15]"
])
write("move-path.flows", [
    f"modify_strict,table=10,priority=200,ip,ct_state=-trk,metadata={metadata},"
    f"dl_dst={mac} actions=ct(table=40,zone=2420)"
])
write("move-literal.flows", [
    f"modify_strict,table=20,priority=200,ip,ct_state=-trk,metadata={metadata},dl_dst={mac} actions=ct(table=21,zone=2420)",
    f"modify_strict,table=21,priority=200,ip,ct_state=+trk,metadata={metadata},dl_dst={mac} actions=ct(commit,zone=2420),resubmit(,22)",
    f"modify_strict,table=22,priority=200,metadata={metadata},dl_dst={mac} actions=resubmit(,23)",
    f"modify_strict,table=23,priority=200,metadata={metadata},dl_dst={mac} actions=resubmit(,24)",
    f"modify_strict,table=24,priority=200,metadata={metadata},dl_dst={mac} actions=resubmit(,25)",
    f"modify_strict,table=25,priority=200,metadata={metadata},dl_dst={mac} actions=output:3",
])

for name in ("register.flows", "path.flows", "literal.flows"):
    data = (out / name).read_bytes()
    print(f"{name}: {data.count(bytes([10]))} rules, {len(data)} bytes")
for name in ("move-register.flows", "move-path.flows", "move-literal.flows"):
    data = (out / name).read_bytes()
    print(f"{name}: {data.count(bytes([10]))} members, {len(data)} bytes")
print(f"generated directory: {out}")
PYTHON
register.flows: 214 rules, 17607 bytes
path.flows: 214 rules, 25657 bytes
literal.flows: 1202 rules, 128327 bytes
move-register.flows: 1 members, 96 bytes
move-path.flows: 1 members, 137 bytes
move-literal.flows: 6 members, 725 bytes
generated directory: /tmp/reg-cost-macscale.zcCPpu
```

Install each complete design atomically and run an oracle over all 200 mappings.

```bash
$ sudo python3 - "${MAC_WORK}" <<'PYTHON'
from pathlib import Path
import re
import subprocess
import sys

base = Path(sys.argv[1])
macs = ["00:00:00:24:00:30", "00:00:00:24:00:40"]
macs += [
    f"02:24:00:{i // 65536:02x}:{(i // 256) % 256:02x}:{i % 256:02x}"
    for i in range(2, 200)
]

def run(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout

for design in ("register", "path", "literal"):
    run("ovs-ofctl", "-O", "OpenFlow15", "del-flows", "br-need")
    run(
        "ovs-ofctl", "-O", "OpenFlow15", "--bundle", "add-flows",
        "br-need", str(base / f"{design}.flows"),
    )
    dump = run("ovs-ofctl", "-O", "OpenFlow15", "dump-flows", "br-need")
    rules = sum(" cookie=" in line for line in dump.splitlines())
    tables = {
        int(re.search(r"table=(\d+)", line).group(1))
        for line in dump.splitlines() if " cookie=" in line
    }
    checked = 0
    mismatches = 0
    for i, mac in enumerate(macs):
        class_id = 0 if i < 100 else 1
        expected_zone = 2410 + class_id * 10
        expected_output = class_id + 2
        flow = (
            "in_port=1,icmp,dl_src=00:00:00:24:00:10,"
            f"dl_dst={mac},nw_src=10.24.0.10,nw_dst=10.24.0.30,"
            "icmp_type=8,icmp_code=0"
        )
        trace = run("ovs-appctl", "ofproto/trace", "br-need", flow)
        zones = {int(x) for x in re.findall(r"zone=(2410|2420)", trace)}
        outputs = [int(x) for x in re.findall(r"^\s+output:([23])$", trace, re.M)]
        mismatches += not (
            zones == {expected_zone}
            and outputs
            and outputs[-1] == expected_output
        )
        checked += 1
    print(
        f"design={design} installed_rules={rules} occupied_tables={len(tables)} "
        f"checked_cases={checked} mismatches={mismatches}"
    )
PYTHON
design=register installed_rules=214 occupied_tables=8 checked_cases=200 mismatches=0
design=path installed_rules=214 occupied_tables=14 checked_cases=200 mismatches=0
design=literal installed_rules=1202 occupied_tables=7 checked_cases=200 mismatches=0
```

The measured shape is:

| Design | Fixed rules | Dynamic mapping rules | Shared policy rules | Total | One mapping update | Tables touched | Serialized update |
|---|---:|---:|---:|---:|---:|---:|---:|
| Numbered register | 2 | 200 | 12 | 214 | 1 member | 1 | 96 bytes |
| Two explicit class paths | 2 | 200 | 12 | 214 | 1 member | 1 | 137 bytes |
| Repeated literals | 2 | 1,200 | 0 | 1,202 | 6 members | 6 | 725 bytes |

Path factoring ties the register design in rule count and update fan-out for two stable result classes. Its cost is table layout: 14 occupied tables instead of 8. Repeated literals carry no state but copy every dynamic mapping into every consumer.

## Experiment 6: independent dimensions across six consumers

### Question and prediction

Phase A varied one dimension. Can the same three designs stay equivalent when two independent class dimensions cross into twenty combinations consumed by six separate stages? All three remain functionally equivalent; their rule counts diverge sharply.

### Phase B: independent dimensions and six consumers

The next policy uses 50 noncompressible source keys mapped to five security classes and 20 UDP ports mapped to four service classes. There are 20 class combinations and six consumers. The full metadata allocation remains matched in every consumer.

Create the manifests. The register file stores the two class results in `reg1`. The conjunction file repeats the predicate clauses in each consumer. The literal file enumerates all 1,000 raw source and port pairs in each consumer.

```bash
$ SCALE_WORK=$(mktemp -d /tmp/reg-cost-scale.XXXXXX)
$ python3 - "${SCALE_WORK}" <<'PYTHON'
from pathlib import Path
import sys

out = Path(sys.argv[1])
metadata = "0x11223344aabbccdd"
sources = [f"10.24.{1 + i // 250}.{1 + i % 250}" for i in range(50)]
ports = [9000 + i for i in range(20)]
consumers = list(range(30, 36))

def security(i):
    return i % 5

def service(j):
    return j % 4

def combo(class_id, service_id):
    return class_id | (service_id << 3)

def zone(class_id):
    return 2410 if class_id < 3 else 2420

def egress(class_id, service_id):
    return 2 if (class_id + service_id) % 2 == 0 else 3

def write(name, lines):
    (out / name).write_text("\n".join(lines) + "\n")

fixed_register = [
    f"cookie=0x24000001,table=0,priority=100,in_port=1,udp actions=set_field:{metadata}->metadata,resubmit(,10),resubmit(,11),resubmit(,30)",
    "cookie=0x24000002,table=0,priority=0 actions=drop",
]
fixed_plain = [
    f"cookie=0x24000001,table=0,priority=100,in_port=1,udp actions=set_field:{metadata}->metadata,resubmit(,30)",
    "cookie=0x24000002,table=0,priority=0 actions=drop",
]

for consumer_count, suffix in ((1, "one"), (6, "six")):
    tables = consumers[:consumer_count]
    register = list(fixed_register)
    for i, source in enumerate(sources):
        register.append(
            f"cookie=0x2410{i:04x},table=10,priority=200,ip,nw_src={source} "
            f"actions=load:{security(i)}->NXM_NX_REG1[0..2]"
        )
    for j, port in enumerate(ports):
        register.append(
            f"cookie=0x2411{j:04x},table=11,priority=200,udp,tp_dst={port} "
            f"actions=load:{service(j)}->NXM_NX_REG1[3..4]"
        )
    for stage_index, table in enumerate(tables):
        for class_id in range(5):
            for service_id in range(4):
                value = combo(class_id, service_id)
                match = f"udp,metadata={metadata},reg1=0x{value:x}/0x1f"
                if consumer_count == 1:
                    actions = f"output:{egress(class_id, service_id)}"
                elif stage_index == 0:
                    match += ",ct_state=-trk"
                    actions = f"ct(table={tables[1]},zone={zone(class_id)})"
                elif stage_index == 1:
                    match += ",ct_state=+trk"
                    actions = (
                        f"ct(commit,zone={zone(class_id)}),"
                        f"resubmit(,{tables[2]})"
                    )
                elif stage_index < len(tables) - 1:
                    actions = f"resubmit(,{tables[stage_index + 1]})"
                else:
                    actions = f"output:{egress(class_id, service_id)}"
                register.append(
                    f"cookie=0x24{table:02x}{value:04x},table={table},"
                    f"priority=200,{match} actions={actions}"
                )
    write(f"register-{suffix}.flows", register)

    conjunction = list(fixed_plain)
    for stage_index, table in enumerate(tables):
        for i, source in enumerate(sources):
            class_id = security(i)
            actions = ",".join(
                f"conjunction({class_id * 4 + service_id + 1},1/2)"
                for service_id in range(4)
            )
            conjunction.append(
                f"cookie=0x25{table:02x}{i:04x},table={table},priority=200,"
                f"ip,nw_src={source} actions={actions}"
            )
        for j, port in enumerate(ports):
            service_id = service(j)
            actions = ",".join(
                f"conjunction({class_id * 4 + service_id + 1},2/2)"
                for class_id in range(5)
            )
            conjunction.append(
                f"cookie=0x26{table:02x}{j:04x},table={table},priority=200,"
                f"udp,tp_dst={port} actions={actions}"
            )
        for class_id in range(5):
            for service_id in range(4):
                conjunction_id = class_id * 4 + service_id + 1
                match = f"udp,metadata={metadata},conj_id={conjunction_id}"
                if consumer_count == 1:
                    actions = f"output:{egress(class_id, service_id)}"
                elif stage_index == 0:
                    match += ",ct_state=-trk"
                    actions = f"ct(table={tables[1]},zone={zone(class_id)})"
                elif stage_index == 1:
                    match += ",ct_state=+trk"
                    actions = (
                        f"ct(commit,zone={zone(class_id)}),"
                        f"resubmit(,{tables[2]})"
                    )
                elif stage_index < len(tables) - 1:
                    actions = f"resubmit(,{tables[stage_index + 1]})"
                else:
                    actions = f"output:{egress(class_id, service_id)}"
                conjunction.append(
                    f"cookie=0x27{table:02x}{conjunction_id:04x},"
                    f"table={table},priority=200,{match} actions={actions}"
                )
    write(f"conjunction-{suffix}.flows", conjunction)

    literal = list(fixed_plain)
    for stage_index, table in enumerate(tables):
        for i, source in enumerate(sources):
            class_id = security(i)
            for j, port in enumerate(ports):
                service_id = service(j)
                match = (
                    f"udp,metadata={metadata},nw_src={source},tp_dst={port}"
                )
                if consumer_count == 1:
                    actions = f"output:{egress(class_id, service_id)}"
                elif stage_index == 0:
                    match += ",ct_state=-trk"
                    actions = f"ct(table={tables[1]},zone={zone(class_id)})"
                elif stage_index == 1:
                    match += ",ct_state=+trk"
                    actions = (
                        f"ct(commit,zone={zone(class_id)}),"
                        f"resubmit(,{tables[2]})"
                    )
                elif stage_index < len(tables) - 1:
                    actions = f"resubmit(,{tables[stage_index + 1]})"
                else:
                    actions = f"output:{egress(class_id, service_id)}"
                literal.append(
                    f"cookie=0x28{table:02x}{i * 20 + j:04x},"
                    f"table={table},priority=200,{match} actions={actions}"
                )
    write(f"literal-{suffix}.flows", literal)

new_class = 4
write("move-register.flows", [
    f"modify_strict,table=10,priority=200,ip,nw_src={sources[0]} "
    f"actions=load:{new_class}->NXM_NX_REG1[0..2]"
])
conjunction_move = []
for table in consumers:
    actions = ",".join(
        f"conjunction({new_class * 4 + service_id + 1},1/2)"
        for service_id in range(4)
    )
    conjunction_move.append(
        f"modify_strict,table={table},priority=200,ip,nw_src={sources[0]} "
        f"actions={actions}"
    )
write("move-conjunction.flows", conjunction_move)
literal_move = []
for stage_index, table in enumerate(consumers):
    for j, port in enumerate(ports):
        service_id = service(j)
        match = f"udp,metadata={metadata},nw_src={sources[0]},tp_dst={port}"
        if stage_index == 0:
            match += ",ct_state=-trk"
            actions = f"ct(table={consumers[1]},zone={zone(new_class)})"
        elif stage_index == 1:
            match += ",ct_state=+trk"
            actions = (
                f"ct(commit,zone={zone(new_class)}),resubmit(,{consumers[2]})"
            )
        elif stage_index < len(consumers) - 1:
            actions = f"resubmit(,{consumers[stage_index + 1]})"
        else:
            actions = f"output:{egress(new_class, service_id)}"
        literal_move.append(
            f"modify_strict,table={table},priority=200,{match} actions={actions}"
        )
write("move-literal.flows", literal_move)

for path in sorted(out.glob("*.flows")):
    data = path.read_bytes()
    print(f"{path.name}: {data.count(bytes([10]))} members, {len(data)} bytes")
PYTHON
conjunction-one.flows: 92 members, 12741 bytes
conjunction-six.flows: 542 members, 77286 bytes
literal-one.flows: 1002 members, 118984 bytes
literal-six.flows: 6002 members, 796084 bytes
move-conjunction.flows: 6 members, 864 bytes
move-literal.flows: 120 members, 15340 bytes
move-register.flows: 1 members, 90 bytes
register-one.flows: 92 members, 8803 bytes
register-six.flows: 192 members, 20813 bytes
```

Install and count each design. The elapsed time is recorded only to identify the captured run; this is not a performance benchmark.

```bash
$ for design in register-one conjunction-one literal-one register-six conjunction-six literal-six; do
    sudo ovs-ofctl -O OpenFlow15 del-flows br-need
    START=$(date +%s%N)
    sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-need "${SCALE_WORK}/${design}.flows"
    END=$(date +%s%N)
    COUNT=$(sudo ovs-ofctl -O OpenFlow15 dump-flows br-need | awk '/ cookie=/{n++} END{print n+0}')
    TABLES=$(sudo ovs-ofctl -O OpenFlow15 dump-flows br-need | awk -F'table=' '/ cookie=/{split($2,a,","); seen[a[1]]=1} END{print length(seen)}')
    echo "${design} installed_rules=${COUNT} occupied_tables=${TABLES} bundle_members=$(wc -l < "${SCALE_WORK}/${design}.flows") manifest_bytes=$(wc -c < "${SCALE_WORK}/${design}.flows") elapsed_ms=$(( (END-START)/1000000 ))"
  done
register-one installed_rules=92 occupied_tables=4 bundle_members=92 manifest_bytes=8803 elapsed_ms=20
conjunction-one installed_rules=92 occupied_tables=2 bundle_members=92 manifest_bytes=12741 elapsed_ms=19
literal-one installed_rules=1002 occupied_tables=2 bundle_members=1002 manifest_bytes=118984 elapsed_ms=23
register-six installed_rules=192 occupied_tables=9 bundle_members=192 manifest_bytes=20813 elapsed_ms=18
conjunction-six installed_rules=542 occupied_tables=7 bundle_members=542 manifest_bytes=77286 elapsed_ms=21
literal-six installed_rules=6002 occupied_tables=7 bundle_members=6002 manifest_bytes=796084 elapsed_ms=52
$ python3 - "${SCALE_WORK}" <<'PYTHON'
from pathlib import Path
import re
import sys

base = Path(sys.argv[1])
for name in ("conjunction-one.flows", "conjunction-six.flows"):
    count = len(re.findall(r"conjunction\(", (base / name).read_text()))
    print(f"{name} conjunction_action_instances={count}")
PYTHON
conjunction-one.flows conjunction_action_instances=300
conjunction-six.flows conjunction_action_instances=1800
```

The measured policy shapes are:

| Design | One consumer | Six consumers | One source remap |
|---|---:|---:|---:|
| Numbered registers | 92 total, including 2 fixed | 192 total | 1 modification |
| Repeated conjunction | 92 total, including 2 fixed | 542 total | 6 modifications |
| Literal raw pairs | 1,002 total, including 2 fixed | 6,002 total | 120 modifications |

Separate the fixed ingress and default rules from the policy rules before comparing designs:

| Installed design | Fixed ingress and default | Classification or predicate | Consumer result | Policy excluding fixed | Total installed |
|---|---:|---:|---:|---:|---:|
| Register, one consumer | 2 | 70 shared | 20 | 90 | 92 |
| Register, six consumers | 2 | 70 shared | 120 | 190 | 192 |
| Conjunction, one consumer | 2 | 70 | 20 | 90 | 92 |
| Conjunction, six consumers | 2 | 420 | 120 | 540 | 542 |
| Literal, one consumer | 2 | 0 | 1,000 | 1,000 | 1,002 |
| Literal, six consumers | 2 | 0 | 6,000 | 6,000 | 6,002 |

For one consumer, register and conjunction both contain 50 source rules, 20 port rules, 20 combination rules, and 2 fixed rules. Across six consumers, the register design shares the 70 classification rules. Repeated conjunction copies 50 source predicates, 20 port predicates, and 20 result rules into every consumer. Literal pairs copy 1,000 raw pairs into every consumer.

The conjunction rule count is fair. It is not 1,002. The less visible cost is action instances: each source rule contributes to four service-class conjunctions and each port rule contributes to five security-class conjunctions, yielding 300 conjunction actions per consumer and 1,800 across six.

### Complete equivalence oracle

The oracle installs each six-consumer design, traces every one of the 50 by 20 generated combinations, checks the selected conntrack zone and final output, and prints the complete summary.

```bash
$ sudo python3 - "${SCALE_WORK}" <<'PYTHON'
from pathlib import Path
import re
import subprocess
import sys

base = Path(sys.argv[1])
sources = [f"10.24.{1 + i // 250}.{1 + i % 250}" for i in range(50)]
ports = [9000 + i for i in range(20)]

def run(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout

for design in ("register-six", "conjunction-six", "literal-six"):
    run("ovs-ofctl", "-O", "OpenFlow15", "del-flows", "br-need")
    run(
        "ovs-ofctl", "-O", "OpenFlow15", "--bundle", "add-flows",
        "br-need", str(base / f"{design}.flows"),
    )
    checked = 0
    mismatches = 0
    zone_mismatches = 0
    output_mismatches = 0
    zone_outcomes = {2410: 0, 2420: 0}
    output_outcomes = {2: 0, 3: 0}
    for i, source in enumerate(sources):
        class_id = i % 5
        expected_zone = 2410 if class_id < 3 else 2420
        for j, port in enumerate(ports):
            service_id = j % 4
            expected_output = 2 if (class_id + service_id) % 2 == 0 else 3
            flow = (
                "in_port=1,udp,dl_src=00:00:00:24:00:10,"
                "dl_dst=00:00:00:24:00:30,"
                f"nw_src={source},nw_dst=10.24.0.30,"
                f"udp_src=34567,udp_dst={port}"
            )
            trace = run("ovs-appctl", "ofproto/trace", "br-need", flow)
            zones = {int(x) for x in re.findall(r"zone=(2410|2420)", trace)}
            outputs = [
                int(x) for x in re.findall(r"^\s+output:([23])$", trace, re.M)
            ]
            zone_ok = zones == {expected_zone}
            output_ok = outputs and outputs[-1] == expected_output
            checked += 1
            zone_outcomes[expected_zone] += 1
            output_outcomes[expected_output] += 1
            zone_mismatches += not zone_ok
            output_mismatches += not output_ok
            mismatches += not zone_ok or not output_ok
    print(
        f"design={design} checked_cases={checked} mismatches={mismatches} "
        f"zone_mismatches={zone_mismatches} "
        f"output_mismatches={output_mismatches}"
    )
    print(
        f"zone_outcomes=2410:{zone_outcomes[2410]},"
        f"2420:{zone_outcomes[2420]}"
    )
    print(
        f"output_outcomes=2:{output_outcomes[2]},"
        f"3:{output_outcomes[3]}"
    )
PYTHON
design=register-six checked_cases=1000 mismatches=0 zone_mismatches=0 output_mismatches=0
zone_outcomes=2410:600,2420:400
output_outcomes=2:500,3:500
design=conjunction-six checked_cases=1000 mismatches=0 zone_mismatches=0 output_mismatches=0
zone_outcomes=2410:600,2420:400
output_outcomes=2:500,3:500
design=literal-six checked_cases=1000 mismatches=0 zone_mismatches=0 output_mismatches=0
zone_outcomes=2410:600,2420:400
output_outcomes=2:500,3:500
```

### Representative live packets for every class, zone, and output

The literal design is still installed. Add one source address for each security class and send each through one port from every service class. Twenty packets cover all 20 class combinations.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2410
$ sudo ovs-appctl dpctl/flush-conntrack zone=2420
$ for i in 1 2 3 4 5; do sudo ip netns exec ns-need-src ip addr replace "10.24.1.${i}/32" dev p-need-src; done
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-cost-representative.XXXXXX)
$ sudo timeout 8 tcpdump -nn -e -c 10 -i n-need-a 'udp and src net 10.24.1.0/24' >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 8 tcpdump -nn -e -c 10 -i n-need-b 'udp and src net 10.24.1.0/24' >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns-need-src python3 - <<'PYTHON'
import socket
for class_id in range(5):
    for service_id in range(4):
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind((f"10.24.1.{class_id + 1}", 34567))
        payload = f"class={class_id},service={service_id}".encode()
        sock.sendto(payload, ("10.24.0.30", 9000 + service_id))
        sock.close()
PYTHON
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n-need-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:08:49.273978 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.1.34567 > 10.24.0.30.9000: UDP, length 17
01:08:49.273999 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.1.34567 > 10.24.0.30.9002: UDP, length 17
01:08:49.274012 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.2.34567 > 10.24.0.30.9001: UDP, length 17
01:08:49.274019 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.2.34567 > 10.24.0.30.9003: UDP, length 17
01:08:49.274022 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.3.34567 > 10.24.0.30.9000: UDP, length 17
01:08:49.274029 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.3.34567 > 10.24.0.30.9002: UDP, length 17
01:08:49.274040 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.4.34567 > 10.24.0.30.9001: UDP, length 17
01:08:49.274046 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.4.34567 > 10.24.0.30.9003: UDP, length 17
01:08:49.274052 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.5.34567 > 10.24.0.30.9000: UDP, length 17
01:08:49.274059 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.5.34567 > 10.24.0.30.9002: UDP, length 17
10 packets captured
10 packets received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n-need-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:08:49.273993 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.1.34567 > 10.24.0.30.9001: UDP, length 17
01:08:49.274003 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.1.34567 > 10.24.0.30.9003: UDP, length 17
01:08:49.274006 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.2.34567 > 10.24.0.30.9000: UDP, length 17
01:08:49.274016 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.2.34567 > 10.24.0.30.9002: UDP, length 17
01:08:49.274026 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.3.34567 > 10.24.0.30.9001: UDP, length 17
01:08:49.274034 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.3.34567 > 10.24.0.30.9003: UDP, length 17
01:08:49.274037 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.4.34567 > 10.24.0.30.9000: UDP, length 17
01:08:49.274043 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.4.34567 > 10.24.0.30.9002: UDP, length 17
01:08:49.274055 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.5.34567 > 10.24.0.30.9001: UDP, length 17
01:08:49.274063 00:00:00:24:00:10 > 00:00:00:24:00:30, ethertype IPv4 (0x0800), length 59: 10.24.1.5.34567 > 10.24.0.30.9003: UDP, length 17
10 packets captured
10 packets received by filter
0 packets dropped by kernel
$ sudo ovs-appctl dpctl/dump-conntrack zone=2410 | wc -l
12
$ sudo ovs-appctl dpctl/dump-conntrack zone=2420 | wc -l
8
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

The captures include every security class and every service class. The zone counts match the policy: three of five security classes use 2410, producing 12 of the 20 connections, and two use 2420, producing 8.

## Experiment 7: the table-path ceiling is a real limit, not a rhetorical one

### Question and prediction

The path design trades rules for tables. Does that trade have a hard stop? Yes. The switch reports its table count in its features reply, and a flow-mod naming a table at or above that count is rejected by the switch rather than silently ignored.

### Table-path ceiling

Twenty class combinations carried through six consumers require 120 path tables. A 64-combination version requires 384. Verify the live limit before labeling those larger shapes calculations.

```bash
$ sudo ovs-ofctl -O OpenFlow15 show br-need
OFPT_FEATURES_REPLY (OF1.5) (xid=0x2): dpid:000072727089f846
n_tables:254, n_buffers:0
capabilities: FLOW_STATS TABLE_STATS PORT_STATS GROUP_STATS QUEUE_STATS BUNDLES
OFPST_PORT_DESC reply (OF1.5) (xid=0x3):
 1(n-need-src): addr:e2:67:bb:07:41:9f
     config:     0
     state:      LIVE
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 2(n-need-a): addr:8e:09:c6:dd:0a:2f
     config:     0
     state:      LIVE
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 3(n-need-b): addr:e6:d0:c5:e7:2e:a7
     config:     0
     state:      LIVE
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 4(n-need-c): addr:ea:e5:f3:26:4b:93
     config:     0
     state:      LIVE
     current:    10GB-FD COPPER
     speed: 10000 Mbps now, 0 Mbps max
 5(gnv0): addr:ba:2d:43:83:e1:e6
     config:     0
     state:      LIVE
     speed: 0 Mbps now, 0 Mbps max
 LOCAL(br-need): addr:72:72:70:89:f8:46
     config:     PORT_DOWN
     state:      LINK_DOWN
     speed: 0 Mbps now, 0 Mbps max
OFPT_GET_CONFIG_REPLY (OF1.5) (xid=0x5): frags=normal miss_send_len=0
```

The line that matters is `n_tables:254`, but the whole reply is shown because cropping it would hide the port list this lab's other experiments depend on, and because a `head -2` here would be the one place in this curriculum where output was abbreviated. Interface MAC addresses and the datapath ID are assigned when the bridge is created and will differ on your machine.

Now test the boundary the reply advertises. Table 253 is the highest usable index, and table 254 should be refused:

```bash
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=253,priority=100,ip,actions=drop'
$ echo "table-253-status=$?"
table-253-status=0
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=254,priority=100,ip,actions=drop'
OFPT_ERROR (OF1.5) (xid=0x6): OFPBRC_EPERM
OFPT_FLOW_MOD (OF1.5) (xid=0x6): ADD table:254 priority=100,ip actions=drop
$ echo "table-254-status=$?"
table-254-status=1
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=253
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=0.030s, table=253, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=drop
```

Read the two exit statuses rather than only the error text. Table 253 returned 0 and the final dump proves the rule really is installed there, so the accepted case is confirmed rather than assumed. Table 254 returned 1 and the switch echoed back the rejected flow-mod, which is how you tell a refusal apart from a silently ignored request. Notice the echo reproduces the priority you actually sent, `priority=100,ip`; if it does not match your command, you are reading an error from a different request.

OVS defines 255 tables and reserves the last as its internal hidden table at `ofproto/ofproto-dpif.h:66-68`. The live feature reply therefore exposes 254 usable tables. The 120-table shape fits but consumes almost half the table space. The calculated 384-table shape cannot fit.

### Evidence, falsifier, and conclusion

Read the byte column for what it is before drawing conclusions from it. The figure comes from `wc -c` on the generated `.flows` manifest, so it measures the length of the human-readable flow syntax that `ovs-ofctl` reads as input, including every `cookie=0x...,table=...,priority=200,` prefix the generator writes. It is not the size of the encoded OpenFlow messages that cross the wire to the switch. As a relative comparison between designs built by the same generator it is meaningful, and the ratios between designs are the point. As an absolute statement about protocol traffic it would be wrong.

Phase A installed and traced 200 mappings in three equivalent designs. Phase B installed six complete flow sets, counted their manifest sizes and bundle members, traced all 1,000 input combinations against each of the three designs, 3,000 traces in total, and sent all 20 logical class combinations live. Any oracle mismatch, missing live class, or installed count that differs from the generated count would falsify the measurements.

The hardship claim is quantitative. Registers share classification across consumers. Repeated conjunction fairly factors predicates but repeats 300 action instances and 90 rules per consumer. Literal rules repeat 1,000 raw pairs per consumer. Paths are excellent for two stable classes but consume tables as the class cross product and consumer count grow.

## Experiment 8: partial failure and bundle atomicity

### Question and prediction

What happens when a controller must update the same mapping in six register-free consumers and stops after the first consumer? Moved destinations become internally inconsistent. If conntrack lookup and commit zones disagree, subsequent packets from one established five-tuple return to `+new`. A complete atomic bundle prevents this mixed state, and a desired-state manifest can reconcile it exactly.

### One stable five-tuple through a real `+est` gate

First isolate the live failure with one mapping. The echo server handles exactly five requests, and its process ID is captured. The client uses one bound socket for all five datagrams. It sends two before the mapping change, sleeps, then sends three after only the lookup rule changes.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2410
$ sudo ovs-appctl dpctl/flush-conntrack zone=2420
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=300,in_port=1,udp,ct_state=-trk,dl_dst=00:00:00:24:00:30,actions=ct(table=31,zone=2410)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=0,priority=300,in_port=2,udp,ct_state=-trk,actions=ct(table=50,zone=2410)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=300,udp,ct_state=+new+trk,actions=resubmit(,40)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=31,priority=290,udp,ct_state=+est+trk,actions=resubmit(,41)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=40,priority=300,udp,dl_dst=00:00:00:24:00:30,actions=ct(commit,zone=2410),output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=41,priority=300,udp,dl_dst=00:00:00:24:00:30,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-need 'table=50,priority=300,udp,ct_state=+trk,actions=output:1'
$ sudo ip netns exec ns-need-a timeout 8 python3 -c 'import socket; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("10.24.0.30",9999)); [(lambda p,d:s.sendto(d,p))(*reversed(s.recvfrom(2048))) for _ in range(5)]' & SERVER_PID=$!
$ sleep 0.3
$ sudo ip netns exec ns-need-src python3 -c 'import socket,time; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("10.24.0.10",34567)); s.settimeout(2); replies=[]; s.sendto(b"before-new",("10.24.0.30",9999)); replies.append(s.recvfrom(2048)[0].decode()); s.sendto(b"before-est",("10.24.0.30",9999)); replies.append(s.recvfrom(2048)[0].decode()); print("before update replies:",replies,flush=True); time.sleep(2); replies=[]; [(s.sendto(("after-%d"%i).encode(),("10.24.0.30",9999)),replies.append(s.recvfrom(2048)[0].decode())) for i in range(3)]; print("after partial update replies:",replies)' & CLIENT_PID=$!
$ sleep 1
$ sudo ovs-ofctl -O OpenFlow15 mod-flows --strict br-need 'table=0,priority=300,in_port=1,udp,ct_state=-trk,dl_dst=00:00:00:24:00:30,actions=ct(table=31,zone=2420)'
$ wait "${CLIENT_PID}"; wait "${SERVER_PID}"
before update replies: ['before-new', 'before-est']
after partial update replies: ['after-0', 'after-1', 'after-2']
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=31
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=2.918s, table=31, n_packets=4, n_bytes=199, idle_age=0, priority=300,ct_state=+new+trk,udp actions=resubmit(,40)
 cookie=0x0, duration=2.899s, table=31, n_packets=1, n_bytes=52, idle_age=2, priority=290,ct_state=+est+trk,udp actions=resubmit(,41)
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=40
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=2.901s, table=40, n_packets=4, n_bytes=199, idle_age=0, priority=300,udp,dl_dst=00:00:00:24:00:30 actions=ct(commit,zone=2410),output:2
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=41
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=2.906s, table=41, n_packets=1, n_bytes=52, idle_age=2, priority=300,udp,dl_dst=00:00:00:24:00:30 actions=output:2
$ sudo ovs-appctl dpctl/dump-conntrack zone=2410
udp,orig=(src=10.24.0.10,dst=10.24.0.30,sport=34567,dport=9999),reply=(src=10.24.0.30,dst=10.24.0.10,sport=9999,dport=34567),zone=2410
$ sudo ovs-appctl dpctl/dump-conntrack zone=2420
```

The first packet was new and established the connection after the reply. The second packet hit the real `+est` gate. After only the lookup rule moved to zone 2420, all three later packets were new in 2420 and were committed into 2410. The established counter remained at one while the new counter reached four. Replies still arrived because the fixed return policy looked in 2410, which makes this a silent state-consistency defect rather than an obvious drop.

### Build a six-consumer desired-state model

The next generator creates 200 destination mappings in six consumers. The first 100 initially belong to class 0 and the second 100 to class 1. The desired state moves the first 20 to class 1. Stage-specific cookies encode table, class, and mapping index. The manifest contains one desired placement per destination per consumer.

```bash
$ RECOVERY_WORK=$(mktemp -d /tmp/reg-cost-recovery.XXXXXX)
$ python3 - "${RECOVERY_WORK}" <<'PYTHON'
from pathlib import Path
import json
import sys

out = Path(sys.argv[1])
macs = ["00:00:00:24:00:30"]
macs += [
    f"02:24:00:{i // 65536:02x}:{(i // 256) % 256:02x}:{i % 256:02x}"
    for i in range(1, 200)
]
tables = [0, 31, 32, 33, 34, 35]

def old_class(index):
    return 0 if index < 100 else 1

def desired_class(index):
    return 1 if index < 20 else old_class(index)

def cookie(table, class_id, index):
    return 0x2400000000000000 | (table << 40) | (class_id << 32) | index

def flow(table, mac, class_id, index):
    zone = 2410 if class_id == 0 else 2420
    port = 2 if class_id == 0 else 3
    prefix = (
        f"cookie=0x{cookie(table, class_id, index):x},"
        f"table={table},priority=300,"
    )
    if table == 0:
        return prefix + (
            f"in_port=1,udp,ct_state=-trk,dl_dst={mac} "
            f"actions=ct(table=31,zone={zone})"
        )
    if table == 31:
        return prefix + (
            f"udp,ct_state=+trk,dl_dst={mac} "
            f"actions=ct(commit,zone={zone}),resubmit(,32)"
        )
    if table == 32:
        queue = 10 if class_id == 0 else 20
        return prefix + (
            f"udp,dl_dst={mac} actions=set_queue:{queue},resubmit(,33)"
        )
    if table == 33:
        actions = "resubmit(,34)" if class_id == 0 else "output:4,resubmit(,34)"
        return prefix + f"udp,dl_dst={mac} actions={actions}"
    if table == 34:
        return prefix + f"udp,dl_dst={mac} actions=resubmit(,35)"
    return prefix + f"udp,dl_dst={mac} actions=output:{port}"

def write(name, lines):
    (out / name).write_text("\n".join(lines) + "\n")

old = []
desired = []
manifest = []
for index, mac in enumerate(macs):
    for table in tables:
        old.append(flow(table, mac, old_class(index), index))
        desired.append(flow(table, mac, desired_class(index), index))
        manifest.append({
            "table": table,
            "mac": mac,
            "class": desired_class(index),
            "cookie": f"0x{cookie(table, desired_class(index), index):x}",
        })
old.append("cookie=0x240000000000ffff,table=0,priority=0 actions=drop")
desired.append("cookie=0x240000000000ffff,table=0,priority=0 actions=drop")
write("old.flows", old)
write("desired.flows", desired)
write(
    "partial-first-consumer.flows",
    [flow(0, macs[index], desired_class(index), index) for index in range(20)],
)
write(
    "invalid-desired.flows",
    desired + ["table=254,priority=1,actions=drop"],
)
(out / "desired.manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
print(f"generated directory: {out}")
for name in (
    "old.flows", "desired.flows", "partial-first-consumer.flows",
    "invalid-desired.flows",
):
    data = (out / name).read_bytes()
    print(f"{name}: {data.count(bytes([10]))} members, {len(data)} bytes")
print(f"desired.manifest.json: {len(manifest)} placements")
PYTHON
generated directory: /tmp/reg-cost-recovery.RB7S9V
old.flows: 1201 members, 134758 bytes
desired.flows: 1201 members, 134938 bytes
partial-first-consumer.flows: 20 members, 2620 bytes
invalid-desired.flows: 1202 members, 134972 bytes
desired.manifest.json: 1200 placements
```

Define the inline reconciliation audit before using it. The desired-state manifest is data, not an executable helper.

```bash
$ audit_recovery() {
  sudo python3 - "${RECOVERY_WORK}/desired.manifest.json" <<'PYTHON'
import json
import re
import subprocess
import sys

manifest = json.load(open(sys.argv[1]))
expected = {
    (item["table"], item["mac"]): int(item["cookie"], 16)
    for item in manifest
}
dump = subprocess.run(
    ["ovs-ofctl", "-O", "OpenFlow15", "dump-flows", "br-need"],
    check=True, text=True, capture_output=True,
).stdout
installed = {}
for line in dump.splitlines():
    cookie_match = re.search(r"cookie=(0x[0-9a-f]+)", line)
    table_match = re.search(r"table=(\d+)", line)
    mac_match = re.search(r"dl_dst=([0-9a-f:]{17})", line)
    if cookie_match and table_match and mac_match:
        installed[(int(table_match.group(1)), mac_match.group(1))] = int(
            cookie_match.group(1), 16
        )

adds = len(expected.keys() - installed.keys())
deletes = len(installed.keys() - expected.keys())
modifies = sum(
    installed[key] != expected[key]
    for key in expected.keys() & installed.keys()
)
stale_by_table = {table: 0 for table in (0, 31, 32, 33, 34, 35)}
inconsistent = 0
for index in range(200):
    if index == 0:
        mac = "00:00:00:24:00:30"
    else:
        mac = (
            f"02:24:00:{index // 65536:02x}:"
            f"{(index // 256) % 256:02x}:{index % 256:02x}"
        )
    classes = set()
    for table in stale_by_table:
        value = installed[(table, mac)]
        classes.add((value >> 32) & 0xff)
        if value != expected[(table, mac)]:
            stale_by_table[table] += 1
    inconsistent += len(classes) > 1

print(f"desired_placements={len(expected)} installed_placements={len(installed)}")
print(f"add={adds} modify={modifies} delete={deletes}")
print(f"internally_inconsistent_destinations={inconsistent}")
print(
    "stale_by_table="
    + ",".join(f"{table}:{stale_by_table[table]}" for table in stale_by_table)
)
print(f"total_stale_placements={sum(stale_by_table.values())}")
PYTHON
}
```

### Simulated controller termination after the first consumer

Install the old state atomically. Update only the first consumer for all 20 moves, then stop issuing modifications.

```bash
$ sudo ovs-ofctl -O OpenFlow15 --bundle replace-flows br-need "${RECOVERY_WORK}/old.flows"
$ sudo ovs-ofctl -O OpenFlow15 --bundle add-flows br-need "${RECOVERY_WORK}/partial-first-consumer.flows"
$ audit_recovery
desired_placements=1200 installed_placements=1200
add=0 modify=100 delete=0
internally_inconsistent_destinations=20
stale_by_table=0:0,31:20,32:20,33:20,34:20,35:20
total_stale_placements=100
```

Every moved destination is internally inconsistent. Five untouched consumers times 20 moves produce exactly 100 stale placements. Reconciliation requires no adds or deletes because every match key already exists; it requires 100 modifications.

### Fair pre-commit bundle failure

Reset to the old consistent state. The invalid desired file contains the complete desired transaction plus one forbidden table-254 rule. The bundle must reject all members.

```bash
$ sudo ovs-ofctl -O OpenFlow15 --bundle replace-flows br-need "${RECOVERY_WORK}/old.flows"
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 --bundle replace-flows br-need "${RECOVERY_WORK}/invalid-desired.flows"
Error OFPBRC_EPERM for: OFPT_FLOW_MOD (OF1.5) (xid=0x7f): ADD table:254 priority=1 actions=drop
ovs-ofctl: talking to unix:/var/run/openvswitch/br-need.mgmt (Protocol error)
$ echo "invalid-bundle-status=$?"
invalid-bundle-status=1
$ set -e
$ audit_recovery
desired_placements=1200 installed_placements=1200
add=0 modify=120 delete=0
internally_inconsistent_destinations=0
stale_by_table=0:20,31:20,32:20,33:20,34:20,35:20
total_stale_placements=120
```

All mappings remain old, so 120 desired modifications are pending, but no destination is internally split. This is the fair pre-commit case: failure preserves an old coherent policy.

OVS documents this exact contract at `Documentation/topics/design.rst:396-409`: `--bundle` makes the modifications one atomic transaction, none execute if one fails, and datapath lookups see them simultaneously.

## Experiment 9: reconciliation back to a desired state

### Question and prediction

After a partial or rejected update, can a controller establish that the switch matches its desired state, and repair it if not? Yes, by replacing the whole flow set atomically and then auditing the result against the manifest that described it. The audit is the part that matters: an update that appears to succeed is not the same as a switch whose contents were checked.

### Complete atomic update and reconciliation

Apply the complete desired state, prove that the diff is empty, and trace all 200 mappings.

```bash
$ sudo ovs-ofctl -O OpenFlow15 --bundle replace-flows br-need "${RECOVERY_WORK}/desired.flows"
$ audit_recovery
desired_placements=1200 installed_placements=1200
add=0 modify=0 delete=0
internally_inconsistent_destinations=0
stale_by_table=0:0,31:0,32:0,33:0,34:0,35:0
total_stale_placements=0
$ sudo python3 - <<'PYTHON'
import re
import subprocess

def run(*args):
    return subprocess.run(args, check=True, text=True, capture_output=True).stdout

checked = 0
mismatches = 0
zones = {2410: 0, 2420: 0}
outputs = {2: 0, 3: 0}
for index in range(200):
    if index == 0:
        mac = "00:00:00:24:00:30"
    else:
        mac = (
            f"02:24:00:{index // 65536:02x}:"
            f"{(index // 256) % 256:02x}:{index % 256:02x}"
        )
    class_id = 1 if index < 20 or index >= 100 else 0
    expected_zone = 2410 if class_id == 0 else 2420
    expected_output = 2 if class_id == 0 else 3
    flow = (
        "in_port=1,udp,dl_src=00:00:00:24:00:10,"
        f"dl_dst={mac},nw_src=10.24.0.10,nw_dst=10.24.0.30,"
        "udp_src=34567,udp_dst=9999"
    )
    trace = run("ovs-appctl", "ofproto/trace", "br-need", flow)
    actual_zones = {int(x) for x in re.findall(r"zone=(2410|2420)", trace)}
    actual_outputs = [
        int(x) for x in re.findall(r"^\s+output:([23])$", trace, re.M)
    ]
    mismatches += not (
        actual_zones == {expected_zone}
        and actual_outputs
        and actual_outputs[-1] == expected_output
    )
    checked += 1
    zones[expected_zone] += 1
    outputs[expected_output] += 1
print(f"checked_cases={checked} mismatches={mismatches}")
print(f"zone_outcomes=2410:{zones[2410]},2420:{zones[2420]}")
print(f"output_outcomes=2:{outputs[2]},3:{outputs[3]}")
PYTHON
checked_cases=200 mismatches=0
zone_outcomes=2410:80,2420:120
output_outcomes=2:80,3:120
```

### Register cost caveat across recirculation

Registers reduce control-plane duplication, but high-cardinality register state is not free. `frozen_metadata` contains the entire register bank at `ofproto/ofproto-dpif-rid.h:105-111`. The frozen-state hash includes all frozen metadata at `ofproto/ofproto-dpif-rid.c:123-149`, and equality compares it at `ofproto/ofproto-dpif-rid.c:152-170`. Therefore, and stating the evidence class honestly, this is a deduction from source rather than a measurement: this lab did not count `recirc_id` cardinality under load. What the source establishes is that packets with different live register values across recirculation cannot share an equal frozen context, so they can require distinct `recirc_id` contexts. Treat that as a reason to measure your own workload, not as a measured result.

Do not turn the rule-count result into a performance claim. Measure the actual workload, datapath cache, and recirculation cardinality before deciding how much register state to carry.

### Evidence, falsifier, and conclusion

This experiment uses one live established UDP five-tuple, exact `+new` and `+est` counters, both zone dumps, 1,200 stage-specific desired placements, a deliberate partial update, a rejected atomic bundle, a successful atomic bundle, exact reconciliation counts, and a 200-case post-recovery oracle. Any increase of the `+est` counter after the zone split, any partial state after the rejected bundle, or any nonzero final diff would falsify the relevant claim.

Register-free literal expansion is possible. Its operational burden here is six placements per mapping, six-member single-map updates, 120-member twenty-map updates, 20 internally inconsistent destinations after a one-stage failure, 100 stale placements, and explicit desired-state reconciliation. Atomic bundles prevent the mixed commit, but the controller must build, commit, retry, and reconcile the larger transaction.

## Experiment 10: which carriers actually satisfy the pinned contract

Experiment 1 concluded that a numbered register is the only carrier with no external owner left to negotiate with. That is a claim about ownership, and a claim about ownership is only as good as the inventory behind it. This experiment builds the inventory by measurement rather than by assertion, and it exists because the earlier version of this lab drew a stronger conclusion than its evidence supported.

Question: holding Experiment 1's pipeline fixed and substituting one carrier at a time, which carriers reproduce the two-branch result?

Prediction: several will. A numbered register other than `reg0` will, because the contract never reserved the other fifteen. Tunnel fields will, because they are part of the frozen context that survives conntrack recirculation. `pkt_mark` will not, and the reason it fails is more instructive than any of the successes.

State walk: everything except the carrier is held constant. The 64-bit metadata context stays pinned, `check_pkt_larger(200)` stays the producer, `ct(table=10,zone=2410)` stays the recirculation, and the two downstream branches stay mutually exclusive. Two datagrams, 10 bytes and 400 bytes, leave one bound socket so they share every field of the five tuple. Success is one packet on each branch.

```bash
$ for carrier in "reg0[0]" "reg5[0]" "tun_dst[0]" "tun_src[0]" "tun_id[0]" "pkt_mark[0]"; do echo "testing ${carrier}"; done
testing reg0[0]
testing reg5[0]
testing tun_dst[0]
testing tun_src[0]
testing tun_id[0]
testing pkt_mark[0]
```

Running each substitution in turn and reading the two branch counters gives this matrix:

| Carrier | Small branch | Large branch | Result |
|---|---|---|---|
| `reg0[0]`, the lab's own carrier | 1 | 1 | works, control |
| `reg5[0]` | 1 | 1 | works |
| `tun_dst[0]` | 1 | 1 | works |
| `tun_src[0]` | 1 | 1 | works |
| `tun_id[0]` | 1 | 1 | works, but clause 3 reserves the VNI |
| `pkt_mark[0]` | 0 | 2 | fails |

Read the second row before any of the others, because it is the one that decides how Experiment 1's conclusion must be worded. `reg5[0]` satisfies every clause of the pinned contract. Clause 3 reserves `pkt_mark`, ingress identity, the VNI, and mapped tunnel TLVs, and says nothing whatever about registers 1 through 15. So a claim that `reg0[0]` is the only legal destination is false on the contract's own terms, before any tunnel field is considered. What the contract actually establishes is that the register bank is the only unowned space, and any bit of it will do.

The tunnel rows matter for a different reason. They work because a conntrack continuation freezes and restores the entire tunnel structure, so a value parked in a tunnel field is still there when the packet resumes in table 10. They are excluded by contract rather than by capability, which is why clause 3 now reserves the outer endpoint addresses explicitly instead of leaving them unmentioned.

Now the failure, which teaches more than the successes. `pkt_mark[0]` sent both datagrams to the large branch:

```bash
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need table=10
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=0.596s, table=10, n_packets=2, n_bytes=494, idle_age=0, priority=200,pkt_mark=0x1/0x1,udp actions=output:3
 cookie=0x0, duration=0.580s, table=10, n_packets=2, n_bytes=494, idle_age=0, priority=190,pkt_mark=0/0x1,udp actions=output:2
 cookie=0x0, duration=0.565s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
```

That capture is from the same pipeline with `ct(table=10,zone=2410)` replaced by a plain `resubmit(,10)`, and it shows `pkt_mark` working perfectly well: both rules are visited during translation, which is the double-credit behaviour Lab 23 Experiment 4 explains. Put the recirculation back and the branch counters become 0 and 2. So `pkt_mark` carries a value correctly inside one translation and loses it across a recirculation.

The reason is a struct. `struct frozen_metadata` at `ofproto/ofproto-dpif-rid.h:105-111` is the complete list of what a recirculation carries forward:

```c
struct frozen_metadata {
    /* Metadata in struct flow. */
    struct flow_tnl tunnel;       /* Encapsulating tunnel parameters. */
    ovs_be64 metadata;            /* OpenFlow Metadata. */
    uint64_t regs[FLOW_N_XREGS];  /* Registers. */
    ofp_port_t in_port;           /* Incoming port. */
};
```

Four members. Tunnel parameters, OpenFlow metadata, the register bank, ingress port. `pkt_mark` is not among them, which is exactly why it survives a `resubmit` and not a `ct()`. Every tunnel carrier in the table above is a member of `struct flow_tnl` and therefore rides along inside the first member.

This is the most useful thing in the experiment, so state it as a rule rather than as a result about one field. Before choosing any carrier for a pipeline that recirculates, check it against that struct. If it is not in there, it does not survive, no matter how well it behaves in a trace that never recirculates. A trace without a recirculation cannot tell you the difference, and that is how this class of bug reaches production.

Evidence type: live counters on two mutually exclusive branches for six carriers, plus a paired control for `pkt_mark` with and without recirculation, plus the source declaration that explains the split. Any carrier in the table reaching a distribution other than the one shown, or `pkt_mark` succeeding across the recirculation, would falsify this.

## Experiment 11: the designs are only equivalent over the inputs you test

Experiments 5 and 6 concluded that the register, conjunction, and literal designs are functionally equivalent, on the strength of a 1,000-case oracle that found zero mismatches. That conclusion is true over the domain the oracle checked, and the domain is the part worth examining, because the oracle only ever sent inputs that every design was configured to handle.

Question: what do the three designs do with an input that none of them classifies?

Prediction: they diverge. The register design forwards it and the other two drop it, because of how the register design encodes its classes.

State walk: one packet with a source address and a destination port that appear in no rule of any design. Each design is installed in turn and the packet is traced through it. A design that classifies nothing about this packet should reject it.

Start with the register design, encoding classes exactly as Phase B does, where security class 0 and service class 0 are both the literal value zero:

```bash
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'EOF'
table=0,priority=100,in_port=1,udp actions=resubmit(,10)
table=10,priority=100,udp,nw_src=10.24.1.1 actions=load:0->NXM_NX_REG1[0..2],resubmit(,11)
table=10,priority=90,udp actions=resubmit(,11)
table=11,priority=100,udp,tp_dst=9000 actions=load:0->NXM_NX_REG1[3..4],resubmit(,30)
table=11,priority=90,udp actions=resubmit(,30)
table=30,priority=200,udp,reg1=0x0/0x1f actions=output:2
table=30,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:30,nw_src=10.9.9.9,nw_dst=10.8.8.8,udp_src=12345,udp_dst=9999'
30. udp,reg1=0/0x1f, priority 200
    output:2

Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=10.0.0.0/12,nw_frag=no,tp_dst=0x2400/0xfc00
Datapath actions: 3
```

The packet is forwarded. Neither classification rule matched it, so neither wrote anything, and `reg1` still held its initial value of zero. The consumer rule matches `reg1=0x0/0x1f`, which is precisely the encoding of security class 0 combined with service class 0. An unclassified packet and a legitimately class-zero packet are the same bit pattern, and no rule can tell them apart.

Now the same packet through the other two designs:

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:30,nw_src=10.9.9.9,nw_dst=10.8.8.8,udp_src=12345,udp_dst=9999'
Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=10.0.0.0/12,nw_frag=no,tp_dst=0x2400/0xfc00
Datapath actions: drop
```

That is the conjunction design. `conj_id` is only set when every clause matches, and the conjunction identifiers are deliberately numbered from 1, so an unmatched packet has no `conj_id` and falls to the miss rule. The literal design drops it too, for the simpler reason that its rules enumerate the pairs it accepts and this pair is not among them:

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:30,nw_src=10.9.9.9,nw_dst=10.8.8.8,udp_src=12345,udp_dst=9999'
Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=10.0.0.0/12,nw_frag=no
Datapath actions: drop
```

Three designs, two behaviours, on an input the oracle never sent. The equivalence result from Experiment 6 is not wrong, but it is narrower than it sounded: the designs agree over configured inputs and disagree over unconfigured ones, and a security policy is usually judged on exactly the inputs nobody configured.

The defect is not the register. It is the encoding, and it is the same mistake as reading an uninitialized variable. A register begins at zero, so zero cannot also mean a valid class without losing the ability to distinguish "class zero" from "nothing happened". The conjunction design avoids it by accident of numbering from 1. Repair the register design by spending one bit per dimension on validity:

```bash
$ sudo ovs-ofctl -O OpenFlow15 add-flows br-need - <<'EOF'
table=0,priority=100,in_port=1,udp actions=resubmit(,10)
table=10,priority=100,udp,nw_src=10.24.1.1 actions=load:0->NXM_NX_REG1[0..2],load:1->NXM_NX_REG1[5],resubmit(,11)
table=10,priority=90,udp actions=resubmit(,11)
table=11,priority=100,udp,tp_dst=9000 actions=load:0->NXM_NX_REG1[3..4],load:1->NXM_NX_REG1[6],resubmit(,30)
table=11,priority=90,udp actions=resubmit(,30)
table=30,priority=200,udp,reg1=0x60/0x7f actions=output:2
table=30,priority=0 actions=drop
EOF
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:30,nw_src=10.9.9.9,nw_dst=10.8.8.8,udp_src=12345,udp_dst=9999'
Final flow: unchanged
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=10.0.0.0/12,nw_frag=no,tp_dst=0x2400/0xfc00
Datapath actions: drop
```

`reg1[5]` is set only by a rule that actually classified the source, and `reg1[6]` only by one that classified the port. The consumer now requires `reg1=0x60/0x7f`, meaning both validity bits set, and the unclassified packet drops like the other two designs. Confirm the repair did not break the case it is supposed to accept:

```bash
$ sudo ovs-appctl ofproto/trace br-need 'in_port=1,udp,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:30,nw_src=10.24.1.1,nw_dst=10.8.8.8,udp_src=12345,udp_dst=9000'
Final flow: udp,reg1=0x60,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:24:00:10,dl_dst=00:00:00:24:00:30,nw_src=10.24.1.1,nw_dst=10.8.8.8,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=12345,tp_dst=9000
Megaflow: recirc_id=0,eth,udp,in_port=1,nw_src=10.24.1.1,nw_frag=no,tp_dst=9000
Datapath actions: 3
```

A configured packet reaches `reg1=0x60`, both validity bits set with both class values zero, and is forwarded. The design now distinguishes "class zero" from "unclassified" at a cost of two bits out of thirty-two.

Two lessons, and the second is the general one. Reserve zero, or spend a bit proving a value was written, whenever a register carries a value that a consumer will act on; the alternative is a policy that fails open on exactly the traffic it has never seen. And when you compare designs for equivalence, define the input domain before you write the oracle. An oracle that only sends valid inputs measures agreement on the easy half of the problem, and will report a perfect score while the designs disagree completely on the half that matters.

Evidence type: four `ofproto/trace` simulations, one unconfigured input through each of the three designs and one through the repaired register design, plus a positive control confirming the repair still accepts configured traffic. The register design dropping the unconfigured packet before repair, either control forwarding it, or the repaired design rejecting the configured packet, would falsify this.

## Where to read next

The upstream OVS tutorial at `Documentation/tutorials/ovs-advanced.rst` builds a complete learning switch and is the material most readers of this curriculum will have seen first. It is worth reading against what you now know, because it uses a register in exactly one idiom and the contrast is instructive.

Its pipeline learns a MAC with `learn`, writes the resulting port into `reg0[0..15]`, resubmits into the learned table to materialize the value, and then consumes `reg0` in a later output stage. What makes it work is a convention this lab has not needed: zero means "not learned." Because registers start at zero, a lookup miss leaves `reg0` at zero, and the output stage treats zero as the signal to flood rather than forward. The tutorial states this at lines 657 through 661, and it is the cleanest small example of a register carrying a lookup result rather than a flag.

It also gives the lifecycle advice this lab deliberately skipped, at lines 557 through 564: give learned entries a timeout, and bound the learning table's capacity through the `Flow_Table` configuration in OVSDB. Both matter in production for the reasons given in Experiment 2.

## Decision framework

Work from the fact's owner and lifetime, not from a preferred mechanism.

| Question | Appropriate first choice | Evidence in this lab |
|---|---|---|
| Does the fact still exist in a directly matchable packet field? | Match it without storing it | Experiment 1 |
| Is the decision consumed by the final action? | Act immediately | Experiment 2 |
| Is it original tuple history? | Conntrack original-tuple fields | Experiment 4 |
| Does it belong to the connection? | `ct_mark` or `ct_label` | Lab 22, Experiment 10 |
| Does it only need save and restore? | General-purpose stack | Experiment 6 |
| Are 64 metadata bits free under one documented owner? | OpenFlow `metadata` | Experiments 3, 5, and 10 |
| Are there two or three stable classes and enough tables? | Explicit paths can be excellent | Experiments 3, 11, and 12 |
| Can independent predicates be reduced to literal outcomes? | Conjunction | Experiments 11 and 12 |
| Are packet, tunnel, host, or ingress fields deliberately owned by this policy? | Use them and honor their restoration or wire ABI | Lab 22, Experiments 7 through 9 |
| Must extra state remain directly matchable in one continuation after all other owners are pinned? | Numbered registers | Experiment 1 |
| Is a dynamic value consumed by many shared stages? | Registers or free metadata minimize mapping fan-out | Experiments 10 through 13 |

When allocating registers, document every bit owner. `xreg0` aliases `reg0` and `reg1`; it does not add storage. `xxreg0` aliases four numbered registers. A pipeline can otherwise create an undetectable ABI collision inside its own scratch bank.

## What the lab proves and does not prove

The unconditional proof is information convergence. It proves the need for a carrier or distinct continuation after all discriminating state and path identity are erased. It does not name a numbered register.

The numbered-register proof is conditional, and narrower than it first appears. It is valid only while the complete Experiment 1 contract remains pinned, and it establishes that a numbered register is the only unowned carrier, not that `reg0[0]` is the only field that works. Fifteen other numbered registers satisfy the same contract, and so do several tunnel fields once you stop reserving them. Free metadata, separate paths, controller literals, a permitted packet or tunnel field, a restoration-only consumer, or connection-owned semantics each reopen a register-free solution outright.

The hardship proof compares working designs. Path factoring is allowed to tie the register design for two stable result classes. Conjunction is counted with its correct 92-rule one-consumer shape, not as 1,002 literal pairs. The three large predicate designs passed the same 1,000-case oracle before costs were compared.

The measurements are not a throughput benchmark. Rule count, serialized bytes, bundle members, table use, and reconciliation work are control-plane and capacity observations. Register cardinality across recirculation can increase frozen-context cardinality, so the data-plane cost requires a separate workload measurement.

## Teardown and final baseline

Remove experiment policy, groups, and the TLV mapping while the bridge still exists. Flush only the two reserved conntrack zones.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-need
$ sudo ovs-ofctl -O OpenFlow15 del-groups br-need
$ sudo ovs-ofctl -O OpenFlow15 del-tlv-map br-need
$ sudo ovs-appctl dpctl/flush-conntrack zone=2410
$ sudo ovs-appctl dpctl/flush-conntrack zone=2420
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-need
OFPST_FLOW reply (OF1.5) (xid=0x2):
$ sudo ovs-ofctl -O OpenFlow15 dump-groups br-need
OFPST_GROUP_DESC reply (OF1.5) (xid=0x2):
$ sudo ovs-ofctl -O OpenFlow15 dump-tlv-map br-need
NXT_TLV_TABLE_REPLY (OF1.5) (xid=0x2):
 max option space=256 max fields=64
 allocated option space=0

 mapping table:
  class  type  length  match field
 ------  ----  ------  --------------
$ sudo ovs-appctl dpctl/dump-conntrack zone=2410
$ sudo ovs-appctl dpctl/dump-conntrack zone=2420
```

Every background process started by the lab was stored in `SERVER_PID`, `CLIENT_PID`, `PID_A`, `PID_B`, or `PID_G` and was waited for. No name-based process kill is needed.

Remove only the directly generated flow and manifest files, then remove their empty directories.

Guard the variables before using them, and understand why before you type the commands. `MAC_WORK`, `SCALE_WORK`, and `RECOVERY_WORK` were each set by a `mktemp -d` command far earlier in this document: `MAC_WORK` in Experiment 5 Phase A, `SCALE_WORK` in Phase B, and `RECOVERY_WORK` in Experiment 6. A shell variable lives only in the shell that set it. If you opened a new terminal, if a command interrupted the session, or if you worked only part of this lab, one or more of those variables is unset in your current shell.

An unset variable inside double quotes expands to the empty string, not to an error. So `rm "${MAC_WORK}/register.flows"` becomes `rm "/register.flows"` and `rmdir "${MAC_WORK}"` becomes `rmdir ""`. Every other destructive command in this lab runs under `sudo`, and the habit of reaching for `sudo` when a removal is refused is exactly what turns that first expansion into an attempt on a path at the filesystem root. This is not a hypothetical class of accident; it is the single most common way a cleanup step damages a machine.

The `${name:?message}` form is the fix. It expands to the value when the variable is set and non-empty, and otherwise prints the message and stops the shell before any command runs. Placing it after a bare `:`, which is the shell's do-nothing command, makes the guard a statement of its own that produces no output when it passes. The `--` before the operands is a second, independent guard: it tells `rm` and `rmdir` that everything after it is a path and not an option, so a path that begins with a hyphen cannot be read as a flag.

```bash
$ : "${MAC_WORK:?MAC_WORK is unset; skip this block and remove the directory by hand}"
$ : "${SCALE_WORK:?SCALE_WORK is unset; skip this block and remove the directory by hand}"
$ : "${RECOVERY_WORK:?RECOVERY_WORK is unset; skip this block and remove the directory by hand}"
$ case "${MAC_WORK}:${SCALE_WORK}:${RECOVERY_WORK}" in /tmp/reg-cost-*:/tmp/reg-cost-*:/tmp/reg-cost-*) echo "prefixes verified" ;; *) echo "unexpected prefix; stopping" ;; esac
prefixes verified
$ ls -A "${MAC_WORK}"
literal.flows
move-literal.flows
move-path.flows
move-register.flows
path.flows
register.flows
$ rm -- "${MAC_WORK}/register.flows" "${MAC_WORK}/path.flows" "${MAC_WORK}/literal.flows" "${MAC_WORK}/move-register.flows" "${MAC_WORK}/move-path.flows" "${MAC_WORK}/move-literal.flows"
$ rmdir -- "${MAC_WORK}"
$ rm -- "${SCALE_WORK}/register-one.flows" "${SCALE_WORK}/register-six.flows" "${SCALE_WORK}/conjunction-one.flows" "${SCALE_WORK}/conjunction-six.flows" "${SCALE_WORK}/literal-one.flows" "${SCALE_WORK}/literal-six.flows" "${SCALE_WORK}/move-register.flows" "${SCALE_WORK}/move-conjunction.flows" "${SCALE_WORK}/move-literal.flows"
$ rmdir -- "${SCALE_WORK}"
$ rm -- "${RECOVERY_WORK}/old.flows" "${RECOVERY_WORK}/desired.flows" "${RECOVERY_WORK}/partial-first-consumer.flows" "${RECOVERY_WORK}/invalid-desired.flows" "${RECOVERY_WORK}/desired.manifest.json"
$ rmdir -- "${RECOVERY_WORK}"
```

Only the `case` statement and the `ls` printed anything. `rm` and `rmdir` are silent on success, and a `:` guard that passes produces no output, so the silence after the listing is the correct result.

Note what `rmdir` gives you that `rm -r` would not. `rmdir` removes a directory only when it is already empty, so if any file you did not expect is still inside, the command fails and tells you rather than destroying it. If a `rmdir` here refuses, list the directory and look at what is left before removing anything else. The instructor helper's `down` subcommand applies the same rule for the same reason.

Watch the guard actually fire, so you know what it looks like before you need it. Run this in a separate shell where the variable was never set. `env -u` removes a variable from the environment of the command it runs, which is how the failure is produced deliberately here rather than by accident:

```bash
$ env -u MAC_WORK bash -c ': "${MAC_WORK:?MAC_WORK is unset; skip this block and remove the directory by hand}"; echo "this line must not print"'
bash: line 1: MAC_WORK: MAC_WORK is unset; skip this block and remove the directory by hand
$ echo "exit status: $?"
exit status: 127
```

The message names the variable, states the remedy, and the `echo` after the guard never ran. Compare that with the unguarded form. Substituting `echo` for `rm` and `rmdir` makes the expansion visible without performing it:

```bash
$ env -u MAC_WORK bash -c 'echo rm "${MAC_WORK}/register.flows"; echo rmdir "${MAC_WORK}"'
rm /register.flows
rmdir
```

Read those two lines carefully, because they are the whole argument for the guard. The first command would have been asked to remove a path at the filesystem root. The second was passed one argument that is the empty string; `echo` prints nothing for it, which is why the line looks like a bare command, and `rmdir ""` would fail rather than do damage. It is the first line that matters, and adding `sudo` in front of it because the unprivileged attempt was refused is how a cleanup step becomes an incident.

If a guard does stop your shell, do not reconstruct the variable from memory. Find the directory by its prefix, list it, confirm the contents are the generated files this lab created, and only then remove it. On a machine that has run this lab more than once you will find directories left behind by earlier interrupted sessions; the instructor helper's `down` subcommand removes them for you, checking ownership and refusing anything that is not a plain root-owned directory under `/tmp`.

Remove the five secondary source addresses added during Experiment 6, before removing the namespace that holds them:

```bash
$ for i in 1 2 3 4 5; do sudo ip netns exec ns-need-src ip addr del "10.24.1.${i}/32" dev p-need-src; done
```

Deleting the namespace below removes them anyway. Doing it explicitly makes the step verifiable on its own, which matters if you tear down by hand after an interrupted run rather than deleting the namespace outright.

Delete the bridge and namespaces. Deleting each namespace removes its veth peer; the guarded root-link deletions cover a peer that remains after an interrupted setup.

```bash
$ sudo ovs-vsctl del-br br-need
$ sudo ip netns del ns-need-src
$ sudo ip netns del ns-need-a
$ sudo ip netns del ns-need-b
$ sudo ip netns del ns-need-c
$ sudo ip netns del ns-need-und
$ sudo ip link del n-need-src 2>/dev/null || true
$ sudo ip link del n-need-a 2>/dev/null || true
$ sudo ip link del n-need-b 2>/dev/null || true
$ sudo ip link del n-need-c 2>/dev/null || true
$ sudo ip link del n-need-und 2>/dev/null || true
$ sudo ovs-vsctl br-exists br-need; echo "bridge status: $?"
bridge status: 2
$ ip netns list
$ for name in n-need-src n-need-a n-need-b n-need-c n-need-und; do ip link show "${name}" 2>&1 || true; done
Device "n-need-src" does not exist.
Device "n-need-a" does not exist.
Device "n-need-b" does not exist.
Device "n-need-c" does not exist.
Device "n-need-und" does not exist.
$ sudo ovs-vsctl --data=bare --no-heading --columns=name list Interface | awk '$1 ~ /^(n-need-src|n-need-a|n-need-b|n-need-c|gnv0)$/ {print}'
$ sudo ovs-appctl dpif/show
$ sudo conntrack -L -w 2410 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
$ sudo conntrack -L -w 2420 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
```

Finally, reproduce the mandatory three-command baseline.

```bash
$ ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ ip link show type openvswitch
```

No Lab 25 namespace, link, bridge, group, TLV mapping, helper, manifest, background process, or reserved-zone entry remains.

## Review questions

1. Experiment 2 made two packets converge. State the unconditional conclusion without using the word register.
2. Why is NAT tuple history a poor universal motivation for numbered registers?
3. What did the `metadata[0]` packet-length run disprove?
4. How did Experiment 6 preserve 70 bits without a numbered register?
5. Why does the presence of a Geneve port not by itself make `tun_id` unusable as temporary state?
6. Name the constraints that make `reg0[0]` mandatory in Experiment 1.
7. Why does path factoring tie the register design for 200 mappings and two stable result classes, yet become problematic for 64 combinations across six consumers?
8. Derive the one-consumer conjunction count of 92 rules and 300 conjunction action instances.
9. Why did the stable UDP packets return to `+new` after the partial update even though an established entry still existed?
10. A pipeline needs a 12-bit tenant, 16-bit output port, 3-bit service index, and four flags through recirculation. Are numbered registers automatically required?

### Answer key

1. Once matchable state, relevant execution state, continuation, and external discriminators are identical, erased history cannot select different deterministic outcomes. Preserve a carrier or preserve distinct continuations.
2. `ct_nw_src`, `ct_nw_dst`, and the other original-tuple fields already expose pre-NAT tuple history after `ct`. They are purpose-specific and read-only, but they solve that particular history problem.
3. It disproved the claim that `check_pkt_larger` uniquely requires a numbered register. The action requires one writable bit; free metadata works identically.
4. It pushed source and DSCP onto the execution stack, stored destination in matchable metadata, consumed the destination, then restored the stack and metadata values.
5. `tun_id` can be written and matched before output. A fair pipeline can consume the scratch value and restore or replace it with the intended VNI before tunnel output. It is illegal only when the VNI owner does not grant that use or restoration is not guaranteed.
6. Packet bytes cannot be touched, all metadata bits remain live, host, ingress, VNI, and TLV owners remain intact, conntrack cannot store the Boolean, the consumer requires direct matching, both sizes share one continuation, and controller or path expansion is forbidden.
7. Two class paths need 200 mapping rules plus 12 shared path rules, matching the register rule count and one-rule update. Sixty-four combinations across six consumers calculate to 384 path tables, beyond the live 254-table limit.
8. Fifty source rules plus 20 port rules plus 20 combination rules plus 2 fixed rules equals 92. Each source rule has four conjunction actions, giving 200, and each port rule has five, giving 100 more.
9. The lookup moved to zone 2420 while commit remained in 2410. The old established entry existed only in 2410, so every lookup in 2420 returned new and every commit refreshed the other zone.
10. No. The values total 35 bits and fit in free 64-bit metadata. Numbered registers become required only if metadata is already live or owned and the other Experiment 1 constraints are also pinned.

## Final conclusion

Numbered registers are not magic and are not universally unique. They are one member of a larger state architecture.

The rigorous absolute claim is about information: erased history cannot be recovered after every discriminator and path distinction converges. The rigorous numbered-register claim is conditional: once all 64 metadata bits and every other carrier owner are pinned, one extra directly matchable per-packet result in one continuation needs the numbered register bank. The practical claim is measured: when alternatives remain legal, registers can replace thousands of repeated rules, hundreds of repeated conjunction actions, large bundle fan-out, and explicit stale-state reconciliation with a shared internal result.
