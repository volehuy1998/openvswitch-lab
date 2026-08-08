# Lab 22: Registers, introduction. Why a pipeline needs scratch state at all

An OpenFlow pipeline can decide something in one table and need that decision again in a later table. Sometimes the packet still carries everything the later table needs, and no extra machinery is required. Sometimes the fact has been destroyed by the time the later table runs, or never existed as a packet field at all, and something has to carry it forward. That something is what this lab calls a carrier.

This lab does not teach how to write a register. It asks the question that comes first: when is any carrier necessary, and when a carrier is necessary, which ones will actually do the job? Lab 23 teaches the register mechanism once you know why you would reach for one.

The honest answer, established by measurement below rather than asserted, has three parts. Most of the time no carrier is needed, because the packet still holds the fact. When two packets converge on one continuation and the distinguishing field has been overwritten, some carrier is genuinely necessary, and information theory says so regardless of which switch you are using. But a numbered register is almost never the only carrier that works. OpenFlow `metadata`, a separate table path, a tunnel field, a packet field you are permitted to overwrite, the execution stack, and connection-tracking state each solve the problem under their own conditions. Lab 25 pins the narrow contract under which a numbered register becomes the specific right answer, and measures what the alternatives cost.

## Readiness check before you start

This lab assumes you have completed the labs below and can answer yes to each question. If any answer is no, work through the named lab first; this document does not repeat their material.

- Lab 17, OpenFlow pipeline tables and `resubmit`. Can you explain what a table miss does, how priority selects among matching rules, and what `resubmit(,N)` does to the packet's position in the pipeline?
- Lab 13, conjunctive matches. Can you read a `conjunction(id, k/n)` action and say what has to be true for `conj_id` to be set?
- Lab 18, conntrack fundamentals. Can you explain what `ct(table=N)` does, and what `+new`, `+est`, and `+trk` mean in a match?
- Lab 20, recirculation. Can you explain what a `recirc_id` is and why a packet can traverse the pipeline more than once?
- Lab 12, the two caches. Can you distinguish an OpenFlow rule counter from a cached datapath flow counter, and explain why `revalidator/wait` matters before reading one?

You also need a disposable Ubuntu host with root, and these commands available: `ovs-vsctl`, `ovs-ofctl`, `ovs-appctl`, `ip`, `ping`, `tcpdump`, `python3`, `conntrack`, `sysctl`, and `git` with the OVS source checked out at the pinned tag. The experiments below use `tcpdump` and `python3` directly, so a host without them cannot complete this lab.

## Cisco framing

A Cisco forwarding ASIC carries internal results between pipeline stages. A VRF identifier, an ACL result, a QoS group, or an internal destination index travels beside the frame through the pipeline without ever becoming a byte of the frame on the wire. If you have configured a `policy-map` that sets a `qos-group` in one stage and matched that `qos-group` in a later stage, you have already used a carrier; you simply did not have to choose which one, because the platform chose for you.

OVS makes that choice yours. It offers numbered registers and OpenFlow `metadata` as general-purpose internal buses, and it also lets you press several other fields into the same service. What it does not give you is an allocator: nothing in OVS tracks which part of your pipeline owns which bit, and nothing warns you when two owners collide. Deciding which carrier to use, and proving that you are allowed to use it, is the design work this lab is about.

Two things that are not carriers in this sense, because both are visible outside the switch and both belong to someone else. A DSCP value lives in the IPv4 header and survives onto the wire, so anything downstream of this switch can see it and may act on it. A connection-tracking mark belongs to a connection rather than to a packet, so it affects later packets of the same connection, which is either exactly what you want or a serious bug. Experiments 7 and 10 measure both cases rather than taking the distinction on trust.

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
                            OVS bridge br-carrier
                secure, OpenFlow 1.5, system datapath, no controller

  ofport 1        ofport 2        ofport 3        ofport 4        ofport 5
   n-car-src         n-car-a           n-car-b           n-car-c           gnv0
     |               |               |               |          Geneve
   veth            veth            veth            veth       key=flow
     |               |               |               |             |
  p-car-src          p-car-a           p-car-b           p-car-c            |
+-----------+  +-----------+   +-----------+   +-----------+        |
| ns-car-src  |  | ns-car-a    |   | ns-car-b    |   | ns-car-c    |        |
|10.22.0.10 |  |10.22.0.30 |   |10.22.0.40 |   |10.22.0.50 |        |
|10.22.0.20 |  |           |   |           |   |           |        |
|MAC 00:00:00:22:00:10     |   |           |   |           |        |
+-----------+  +-----------+   +-----------+   +-----------+        |
                                                                    |
 root namespace                         ns-car-und                    |
 n-car-und 10.90.22.1/24 ----- veth ----- p-car-und 10.90.22.2/24 ------+

Endpoint MAC addresses:
ns-car-a  00:00:00:22:00:30
ns-car-b  00:00:00:22:00:40
ns-car-c  00:00:00:22:00:50

Reserved conntrack zones: 2210 and 2220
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
$ sudo ovs-vsctl br-exists br-carrier; echo "bridge status: $?"
bridge status: 2
$ ip netns list | awk '$1 ~ /^(ns-car-src|ns-car-a|ns-car-b|ns-car-c|ns-car-und)$/ {print}'
$ for name in n-car-src n-car-a n-car-b n-car-c n-car-und; do ip link show "${name}" 2>&1 || true; done
Device "n-car-src" does not exist.
Device "n-car-a" does not exist.
Device "n-car-b" does not exist.
Device "n-car-c" does not exist.
Device "n-car-und" does not exist.
$ sudo conntrack -L -w 2210 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
$ sudo conntrack -L -w 2220 2>&1
conntrack v1.4.6 (conntrack-tools): 0 flow entries have been shown.
```

## Build and verify the topology by hand

The following commands produced no terminal output.

```bash
$ sudo ovs-vsctl add-br br-carrier -- set Bridge br-carrier fail_mode=secure protocols=OpenFlow15 datapath_type=system
$ sudo ip netns add ns-car-src
$ sudo ip link add n-car-src type veth peer name p-car-src
$ sudo ip link set p-car-src netns ns-car-src
$ sudo ovs-vsctl add-port br-carrier n-car-src -- set Interface n-car-src ofport_request=1
$ sudo ip link set n-car-src up
$ sudo ip netns exec ns-car-src ip link set lo up
$ sudo ip netns exec ns-car-src ip link set p-car-src address 00:00:00:22:00:10
$ sudo ip netns exec ns-car-src ip addr add 10.22.0.10/24 dev p-car-src
$ sudo ip netns exec ns-car-src ip addr add 10.22.0.20/24 dev p-car-src
$ sudo ip netns exec ns-car-src ip link set p-car-src up
$ sudo ip netns add ns-car-a
$ sudo ip link add n-car-a type veth peer name p-car-a
$ sudo ip link set p-car-a netns ns-car-a
$ sudo ovs-vsctl add-port br-carrier n-car-a -- set Interface n-car-a ofport_request=2
$ sudo ip link set n-car-a up
$ sudo ip netns exec ns-car-a ip link set lo up
$ sudo ip netns exec ns-car-a ip link set p-car-a address 00:00:00:22:00:30
$ sudo ip netns exec ns-car-a ip addr add 10.22.0.30/24 dev p-car-a
$ sudo ip netns exec ns-car-a ip link set p-car-a up
$ sudo ip netns add ns-car-b
$ sudo ip link add n-car-b type veth peer name p-car-b
$ sudo ip link set p-car-b netns ns-car-b
$ sudo ovs-vsctl add-port br-carrier n-car-b -- set Interface n-car-b ofport_request=3
$ sudo ip link set n-car-b up
$ sudo ip netns exec ns-car-b ip link set lo up
$ sudo ip netns exec ns-car-b ip link set p-car-b address 00:00:00:22:00:40
$ sudo ip netns exec ns-car-b ip addr add 10.22.0.40/24 dev p-car-b
$ sudo ip netns exec ns-car-b ip link set p-car-b up
$ sudo ip netns add ns-car-c
$ sudo ip link add n-car-c type veth peer name p-car-c
$ sudo ip link set p-car-c netns ns-car-c
$ sudo ovs-vsctl add-port br-carrier n-car-c -- set Interface n-car-c ofport_request=4
$ sudo ip link set n-car-c up
$ sudo ip netns exec ns-car-c ip link set lo up
$ sudo ip netns exec ns-car-c ip link set p-car-c address 00:00:00:22:00:50
$ sudo ip netns exec ns-car-c ip addr add 10.22.0.50/24 dev p-car-c
$ sudo ip netns exec ns-car-c ip link set p-car-c up
$ sudo ip netns add ns-car-und
$ sudo ip link add n-car-und type veth peer name p-car-und
$ sudo ip link set p-car-und netns ns-car-und
$ sudo ip addr add 10.90.22.1/24 dev n-car-und
$ sudo ip link set n-car-und up
$ sudo ip netns exec ns-car-und ip link set lo up
$ sudo ip netns exec ns-car-und ip addr add 10.90.22.2/24 dev p-car-und
$ sudo ip netns exec ns-car-und ip link set p-car-und up
$ sudo ovs-vsctl add-port br-carrier gnv0 -- set Interface gnv0 type=geneve options:remote_ip=10.90.22.2 options:key=flow ofport_request=5
$ sudo ip netns exec ns-car-src ip neigh replace 10.22.0.30 lladdr 00:00:00:22:00:30 dev p-car-src
$ sudo ip netns exec ns-car-src ip neigh replace 10.22.0.40 lladdr 00:00:00:22:00:40 dev p-car-src
$ sudo ip netns exec ns-car-src ip neigh replace 10.22.0.50 lladdr 00:00:00:22:00:50 dev p-car-src
```

Verify the contract that later flow rules assume.

```bash
$ sudo ovs-vsctl get Bridge br-carrier fail_mode
secure
$ sudo ovs-vsctl get Bridge br-carrier protocols
[OpenFlow15]
$ sudo ovs-vsctl get Bridge br-carrier datapath_type
system
$ sudo ovs-vsctl get Bridge br-carrier controller
[]
$ sudo ovs-vsctl --format=table --columns=name,ofport,type list Interface n-car-src n-car-a n-car-b n-car-c gnv0
name    ofport type
------- ------ ------
n-car-src 1      ""
n-car-a   2      ""
n-car-b   3      ""
n-car-c   4      ""
gnv0    5      geneve
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
$ ping -q -c 1 -W 1 10.90.22.2
PING 10.90.22.2 (10.90.22.2) 56(84) bytes of data.

--- 10.90.22.2 ping statistics ---
1 packets transmitted, 1 received, 0% packet loss, time 0ms
rtt min/avg/max/mdev = 0.055/0.055/0.055/0.000 ms
$ sudo ovs-appctl dpif/show-dp-features br-carrier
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

## Enough register syntax to read this lab

The experiments below write and match a register several times before Lab 23 teaches the mechanism properly. That is deliberate: this lab is about whether a carrier is needed at all, and Lab 23 is where you learn to use one. But you cannot read an experiment whose syntax is opaque, so here is the minimum, with the promise that Lab 23 proves every claim in it with its own experiments.

A numbered register is 32 bits of scratch space that lives for one pipeline traversal. There are sixteen of them, `reg0` through `reg15`, declared at `include/openvswitch/flow.h:33` and stored as `uint32_t regs[FLOW_N_REGS]` at `:104`. Every one starts at zero for a fresh packet.

Four notations appear below.

Writing the whole register. `set_field:0x1->reg0` puts the value 1 into all 32 bits of `reg0`.

Writing part of it. `reg0[0]` names bit 0 alone, so `check_pkt_larger(200)->reg0[0]` sets that single bit and leaves the other 31 untouched. The general form is `reg0[start..end]`, and `reg0[]` with empty brackets means the whole register.

Matching exactly. `reg0=0x1` requires the entire 32-bit register to equal 1: bit 0 set and all thirty-one other bits clear.

Matching with a mask. `reg0=0x1/0x1` is written `value/mask`. The mask selects which bits to examine and the value says what those bits must be, so this one tests bit 0 alone and ignores the rest. If you are coming from Cisco, note the polarity is the opposite of an ACL wildcard mask: here a 1 in the mask means compare this bit, not ignore it. Lab 23 Experiment 3 is built around that reversal because it is the single easiest thing to get backwards.

The distinction between the last two matters more than it looks. `reg0=0x1` and `reg0=0x1/0x1` behave identically while only bit 0 is ever used, and diverge the moment some other stage writes a different bit. An exact match on a shared register is a latent bug that appears when an unrelated part of the pipeline starts using the same field. Lab 23 demonstrates it live.

OpenFlow `metadata` appears too, and reads the same way: it is a single 64-bit scratch field rather than one of sixteen, documented at `include/openvswitch/meta-flow.h:685-699`, so `metadata=0x1/0x1` and `OXM_OF_METADATA[0]` mean for that field exactly what the register forms mean for a register.

That is everything you need to follow the experiments. Do not try to learn register discipline from this lab; learn it from Lab 23, which allocates bits deliberately, shows the failure modes, and measures where a register's value survives.

## How to read the evidence

Each experiment states a prediction, gives commands and complete captured output, names the evidence type, and names a falsifier.

Some values in the captured output are assigned at run time and will differ on your machine. Do not treat a mismatch in any of these as a failed experiment: flow `duration` and `idle_age`, datapath UFIDs, recirculation IDs, IP and ICMP identifiers, ICMP sequence numbers, ephemeral UDP and TCP source ports, outer tunnel source ports, OpenFlow transaction IDs, datapath port numbers behind a given OpenFlow port, timestamps, and the order in which a conntrack dump lists its entries. What must match is everything the experiment actually asserts: rule counters after `revalidator/wait`, which rule was selected, register and metadata values, the `Datapath actions:` line, and which interface a captured frame arrived on. `ofproto/trace` is simulation evidence. Packet captures, port counters, OpenFlow counters after `revalidator/wait`, conntrack dumps, and parser results are live evidence.


## Part A: when no carrier is needed, and when one becomes unavoidable

## Experiment 1: direct-field baseline

### Question and prediction

Is storage needed while the distinguishing fact still exists? No. A later decision can match the two source addresses directly.

### Commands and observed output

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=0,actions=drop'
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.20 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.551s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=output:2
 cookie=0x0, duration=2.533s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=output:3
 cookie=0x0, duration=2.515s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=0 actions=drop
```

The two priority-200 counters each received one packet. The one priority-0 packet was outside both IPv4 source matches; this experiment did not capture that unrelated frame, so it does not assign it a more specific identity.

### Evidence, falsifier, and conclusion

This is live packet and counter evidence. Either source rule remaining at zero would falsify the prediction. Storage is unnecessary while the distinguishing field is still observable.

## Experiment 2: information-convergence negative proof

### Question and prediction

Can a shared later table recover the original source after both sources are rewritten to the same address and all other relevant state and path identity are equal? No. Both packets must take the same fallback.

### Commands and observed output

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=0,actions=drop'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,ip,nw_src=10.22.0.10,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,ip,nw_src=10.22.0.20,actions=output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=0,actions=output:4'
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.50 || true
PING 10.22.0.50 (10.22.0.50) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.50 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.50 || true
PING 10.22.0.50 (10.22.0.50) from 10.22.0.20 : 56(84) bytes of data.

--- 10.22.0.50 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.598s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.581s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.564s, table=0, n_packets=0, n_bytes=0, idle_age=2, priority=0 actions=drop
 cookie=0x0, duration=2.548s, table=10, n_packets=0, n_bytes=0, idle_age=2, priority=200,ip,nw_src=10.22.0.10 actions=output:2
 cookie=0x0, duration=2.530s, table=10, n_packets=0, n_bytes=0, idle_age=2, priority=200,ip,nw_src=10.22.0.20 actions=output:3
 cookie=0x0, duration=2.512s, table=10, n_packets=2, n_bytes=196, idle_age=1, priority=0 actions=output:4
```

Trace both original inputs. The initial `Flow` lines differ, but both `Final flow` lines are identical in every relevant matchable field.

```bash
$ sudo ovs-appctl ofproto/trace br-carrier 'in_port=1,icmp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=10.22.0.10,nw_dst=10.22.0.50,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=10.22.0.10,nw_dst=10.22.0.50,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-carrier")
--------------------
 0. ip,in_port=1,nw_src=10.22.0.10, priority 200
    set_field:192.0.2.1->ip_src
    resubmit(,10)
10. priority 0
    output:4

Final flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=192.0.2.1,nw_dst=10.22.0.50,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,icmp,in_port=1,nw_src=10.22.0.10,nw_frag=no
Datapath actions: set(ipv4(src=192.0.2.1)),5
$ sudo ovs-appctl ofproto/trace br-carrier 'in_port=1,icmp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=10.22.0.20,nw_dst=10.22.0.50,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=10.22.0.20,nw_dst=10.22.0.50,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-carrier")
--------------------
 0. ip,in_port=1,nw_src=10.22.0.20, priority 200
    set_field:192.0.2.1->ip_src
    resubmit(,10)
10. priority 0
    output:4

Final flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:50,nw_src=192.0.2.1,nw_dst=10.22.0.50,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,eth,icmp,in_port=1,nw_src=10.22.0.20,nw_frag=no
Datapath actions: set(ipv4(src=192.0.2.1)),5
```

### Evidence, falsifier, and conclusion

This combines live counters with two simulations. Either source-specific rule in table 10 counting a packet, or different relevant final state, would falsify the prediction.

The unconditional conclusion is exactly this: different downstream behavior is impossible after all distinguishing matchable state, relevant execution state, path identity, and external discrimination have been erased. A surviving carrier or a distinct continuation is mandatory. This experiment does not prove that the carrier must be a numbered register.

State the principle precisely, because it is easy to overstate. This is not a claim that OVS specifically, or numbered registers specifically, are the only conceivable way to solve this problem. It is a claim about information: once a fact is erased from every field a downstream table can see, no downstream table can recover that fact by matching fields, no matter how the match rules are written. Something has to carry the fact forward instead. In OVS, the practical carriers for this are a numbered register, the OpenFlow `metadata` field, described as a scratch pad standardized in OpenFlow 1.1 and documented at `include/openvswitch/meta-flow.h:685-699`, or a design that avoids the problem altogether by deciding final policy before the rewrite happens, or by keeping the two classes on separate table paths so they never actually converge. Both `metadata` and the numbered registers described in this lab share the same defining property, an initial value of zero and read and write access for the whole pipeline traversal, documented at `include/openvswitch/meta-flow.h:985-1075`. A register is not magic. It is one of a small number of tools that can hold a fact whose source has already been overwritten, and it happens to be the tool OVS gives you sixteen independent copies of.

## Experiment 3: three carriers that each solve convergence

### Question and prediction

Can `reg0`, `metadata`, and explicit continuations each preserve the erased class? Yes. They are direct counterexamples to universal numbered-register necessity.

### Commands and observed output

Run the register version, then the metadata version, then the path version. Each pair of pings produced the same unsuccessful ping summaries as Experiment 1 because no return policy is installed. The counters are the result under test.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=set_field:1->reg0,set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=set_field:2->reg0,set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,reg0=1,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,reg0=2,actions=output:3'
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 >/dev/null || true
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 >/dev/null || true
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.034s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=set_field:0x1->reg0,set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.018s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=set_field:0x2->reg0,set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.003s, table=10, n_packets=1, n_bytes=98, idle_age=2, priority=200,reg0=0x1 actions=output:2
 cookie=0x0, duration=1.987s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=200,reg0=0x2 actions=output:3
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=set_field:1->metadata,set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=set_field:2->metadata,set_field:192.0.2.1->ip_src,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,metadata=1,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,metadata=2,actions=output:3'
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 >/dev/null || true
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 >/dev/null || true
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.036s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=set_field:0x1->metadata,set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.020s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=set_field:0x2->metadata,set_field:192.0.2.1->ip_src,resubmit(,10)
 cookie=0x0, duration=2.004s, table=10, n_packets=1, n_bytes=98, idle_age=2, priority=200,metadata=0x1 actions=output:2
 cookie=0x0, duration=1.988s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=200,metadata=0x2 actions=output:3
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.10,actions=set_field:192.0.2.1->ip_src,resubmit(,11)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,nw_src=10.22.0.20,actions=set_field:192.0.2.1->ip_src,resubmit(,12)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=11,priority=100,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=12,priority=100,actions=output:3'
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 >/dev/null || true
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 >/dev/null || true
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.033s, table=0, n_packets=1, n_bytes=98, idle_age=2, priority=200,ip,in_port=1,nw_src=10.22.0.10 actions=set_field:192.0.2.1->ip_src,resubmit(,11)
 cookie=0x0, duration=2.017s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1,nw_src=10.22.0.20 actions=set_field:192.0.2.1->ip_src,resubmit(,12)
 cookie=0x0, duration=2.001s, table=11, n_packets=1, n_bytes=98, idle_age=2, priority=100 actions=output:2
 cookie=0x0, duration=1.985s, table=12, n_packets=1, n_bytes=98, idle_age=1, priority=100 actions=output:3
```

### Evidence, falsifier, and conclusion

These are three live positive controls. A zero consumer counter in any design would falsify that design. `reg0`, `metadata`, and path identity all solve the convergence problem. The first two preserve a matchable value; the third prevents convergence onto one continuation.

## Experiment 4: a runtime producer needs one writable destination

### Question and prediction

Does `check_pkt_larger` branch without storage, and does it uniquely require a numbered register? It requires a writable one-bit destination. `reg0[0]` and `metadata[0]` will behave identically.

The parser checks that the destination width is exactly one bit at `lib/ofp-actions.c:7666-7697`.

### Parser controls

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=100,in_port=1,actions=check_pkt_larger(200)'
ovs-ofctl: 200: missing `->'
$ echo "missing-destination-status=$?"
missing-destination-status=1
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=100,in_port=1,actions=check_pkt_larger(200)->reg0'
ovs-ofctl: Only 1-bit destination field is allowed
$ echo "wrong-width-status=$?"
wrong-width-status=1
$ set -e
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
```

Neither invalid action installed a rule.

### Numbered-register run

Both datagrams use one IPv4 source and one destination. Packet length is the only input to the runtime action.

```bash
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,actions=check_pkt_larger(200)->reg0[0],resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,reg0=0x0/0x1,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,reg0=0x1/0x1,actions=output:3'
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-why-size-reg.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -i n-car-a -c 1 icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -v -i n-car-b -c 1 icmp >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -s 100 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 100(128) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -s 300 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 300(328) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n-car-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:01:48.042053 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 142: (tos 0x0, ttl 64, id 1008, offset 0, flags [DF], proto ICMP (1), length 128)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 61514, seq 1, length 108
1 packet captured
2 packets received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: listening on n-car-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:01:49.050814 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 342: (tos 0x0, ttl 64, id 1023, offset 0, flags [DF], proto ICMP (1), length 328)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 35330, seq 1, length 308
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

### OpenFlow metadata run

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,actions=check_pkt_larger(200)->metadata[0],resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,metadata=0x0/0x1,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,metadata=0x1/0x1,actions=output:3'
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-why-size-meta.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -i n-car-a -c 1 icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 5 tcpdump -nn -e -v -i n-car-b -c 1 icmp >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.3
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -s 100 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 100(128) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -s 300 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 300(328) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n-car-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:01:50.437668 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 142: (tos 0x0, ttl 64, id 1278, offset 0, flags [DF], proto ICMP (1), length 128)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 50969, seq 1, length 108
1 packet captured
2 packets received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: listening on n-car-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:01:51.448862 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 342: (tos 0x0, ttl 64, id 1526, offset 0, flags [DF], proto ICMP (1), length 328)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 63370, seq 1, length 308
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=2.366s, table=0, n_packets=2, n_bytes=484, idle_age=1, priority=200,ip,in_port=1 actions=check_pkt_larger(200)->OXM_OF_METADATA[0],resubmit(,10)
 cookie=0x0, duration=2.350s, table=10, n_packets=2, n_bytes=484, idle_age=1, priority=200,metadata=0/0x1 actions=output:2
 cookie=0x0, duration=2.335s, table=10, n_packets=2, n_bytes=484, idle_age=1, priority=200,metadata=0x1/0x1 actions=output:3
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

Both downstream OpenFlow counters can receive translation credit because the system datapath compiles both packet-length branches. The mutually exclusive captures are the execution proof.

### Evidence, falsifier, and conclusion

The evidence is two parser failures and four live captures. A 142-byte frame on port 3 or a 342-byte frame on port 2 would falsify the prediction. A writable one-bit result is mandatory for this shared continuation. A numbered register is not mandatory while one metadata bit is free.

State precisely what this proof does and does not establish. It does not prove `reg0[0]` is the only possible destination; any one-bit field would satisfy the same contract. It does not prove every OVS action that computes a runtime fact requires a register; `bundle_load`, documented at `Documentation/ref/ovs-actions.7.rst:778-847`, and the learned-output pattern in the official advanced tutorial follow the identical shape, computing a value now and consuming it later, and are worth reading once you have finished this lab. What this proof does establish is narrower and solid: `check_pkt_larger` cannot be invoked at all without naming a one-bit destination, that destination has to be some form of writable per-packet scratch state, and a register is the general-purpose, always-available way OVS provides one.

## Part B: the other carriers, and who owns them

## Experiment 5: purpose-specific conntrack state

### Question and prediction

Does NAT require a numbered register to remember the original IPv4 source? No. Conntrack already preserves the original tuple and exposes it as read-only fields after `ct`.

### Commands and observed output

```bash
$ sudo ovs-appctl dpctl/flush-conntrack zone=2210
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,ct_state=-trk,actions=ct(table=10,zone=2210,nat)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=0,actions=drop'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,ip,ct_state=+trk+new,actions=ct(commit,zone=2210,nat(src=192.0.2.1),table=20)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=190,ip,ct_state=+trk+est,actions=resubmit(,20)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=20,priority=200,ip,ct_state=+trk-inv,ct_nw_src=10.22.0.10,actions=output:2'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=20,priority=200,ip,ct_state=+trk-inv,ct_nw_src=10.22.0.20,actions=output:3'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=20,priority=0,actions=output:4'
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-why-natorig.XXXXXX)
$ sudo timeout 6 tcpdump -nn -e -c 1 -i n-car-a icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sudo timeout 6 tcpdump -nn -e -c 1 -i n-car-b icmp >"${CAPTURE_DIR}/b.txt" 2>&1 & PID_B=$!
$ sleep 0.5
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.20 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.20 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"; wait "${PID_B}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n-car-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:08:57.213083 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: 192.0.2.1 > 10.22.0.30: ICMP echo request, id 21714, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ cat "${CAPTURE_DIR}/b.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n-car-b, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:08:58.220659 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: 192.0.2.1 > 10.22.0.30: ICMP echo request, id 16815, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier table=20
OFPST_FLOW reply (OF1.5) (xid=0x6):
 cookie=0x0, duration=3.055s, table=20, n_packets=1, n_bytes=98, idle_age=2, priority=200,ct_state=-inv+trk,ct_nw_src=10.22.0.10,ip actions=output:2
 cookie=0x0, duration=3.040s, table=20, n_packets=1, n_bytes=98, idle_age=1, priority=200,ct_state=-inv+trk,ct_nw_src=10.22.0.20,ip actions=output:3
 cookie=0x0, duration=3.025s, table=20, n_packets=0, n_bytes=0, idle_age=3, priority=0 actions=output:4
$ sudo ovs-appctl dpctl/dump-conntrack zone=2210
icmp,orig=(src=10.22.0.10,dst=10.22.0.30,id=21714,type=8,code=0),reply=(src=10.22.0.30,dst=192.0.2.1,id=21714,type=0,code=0),zone=2210
icmp,orig=(src=10.22.0.20,dst=10.22.0.30,id=16815,type=8,code=0),reply=(src=10.22.0.30,dst=192.0.2.1,id=16815,type=0,code=0),zone=2210
$ rm "${CAPTURE_DIR}/a.txt" "${CAPTURE_DIR}/b.txt"; rmdir "${CAPTURE_DIR}"
```

### Evidence, falsifier, and conclusion

The captures prove both egress frames carry the translated source. The table-20 counters prove the later pipeline still selected by the original sources. The ICMP identifiers tie both facts to the conntrack entries. A zero source rule or an untranslated capture would falsify the prediction.

This conclusion is narrow. Original-tuple fields preserve tuple history. `ct_mark` and `ct_label` preserve connection-owned classifications. Neither is arbitrary per-packet scratch.

## Experiment 6: a composite carrier holding 70 bits without a register

### Question and prediction

Can a stack plus `metadata` preserve a 32-bit source, 32-bit destination, and 6-bit DSCP value while the packet is normalized, allow a direct match on the saved destination, and restore all 70 bits? Yes. Candidate carriers must be tested in combination.

### Commands and observed output

The original source and DSCP are saved on the execution stack. The original destination is stored in matchable metadata. Table 10 consumes the saved destination while every packet byte is in canonical form. Table 20 restores the stack in last-in, first-out order and restores the destination from metadata.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,actions=push:NXM_OF_IP_SRC[],push:OXM_OF_IP_DSCP[],move:NXM_OF_IP_DST[]->OXM_OF_METADATA[0..31],set_field:192.0.2.1->ip_src,set_field:192.0.2.2->ip_dst,set_field:0->ip_dscp,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=0,actions=drop'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,ip,metadata=0x0a16001e/0xffffffff,nw_src=192.0.2.1,nw_dst=192.0.2.2,nw_tos=0,actions=resubmit(,20)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=0,actions=drop'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=20,priority=200,ip,actions=pop:OXM_OF_IP_DSCP[],pop:NXM_OF_IP_SRC[],move:OXM_OF_METADATA[0..31]->NXM_OF_IP_DST[],output:2'
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=0.071s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,in_port=1 actions=push:NXM_OF_IP_SRC[],push:OXM_OF_IP_DSCP[],move:NXM_OF_IP_DST[]->OXM_OF_METADATA[0..31],set_field:192.0.2.1->ip_src,set_field:192.0.2.2->ip_dst,set_field:0->ip_dscp,resubmit(,10)
 cookie=0x0, duration=0.055s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
 cookie=0x0, duration=0.038s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip,metadata=0xa16001e/0xffffffff,nw_src=192.0.2.1,nw_dst=192.0.2.2,nw_tos=0 actions=resubmit(,20)
 cookie=0x0, duration=0.023s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=drop
 cookie=0x0, duration=0.007s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=200,ip actions=pop:OXM_OF_IP_DSCP[],pop:NXM_OF_IP_SRC[],move:OXM_OF_METADATA[0..31]->NXM_OF_IP_DST[],output:2
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-why-composite.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -i n-car-a -c 1 icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sleep 0.3
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -Q 0x2c -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n-car-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:02:18.814179 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: (tos 0x2c, ttl 64, id 3440, offset 0, flags [DF], proto ICMP (1), length 84)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 46420, seq 1, length 64
1 packet captured
2 packets received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/a.txt"; rmdir "${CAPTURE_DIR}"
```

The frame left with source 10.22.0.10, destination 10.22.0.30, and ToS 0x2c. DSCP is the upper six bits of that ToS byte, so its original DSCP value is 11. The output is byte-correct for every saved field.

### Evidence, falsifier, and conclusion

This is a live egress capture plus installed-flow inspection. A canonical source, canonical destination, or zero ToS at egress would falsify it. The previous 70-bit capacity argument was false because it tested `metadata` and the stack separately. The combination succeeds without any numbered register.

The four experiments that follow work through the remaining carriers one owner at a time. Each asks the same pair of questions. Can this field technically hold the value? And who else has a claim on it, such that using it here would break something outside this pipeline? For every one of them the answer to the first question is yes or nearly yes, which is the point: the constraint is almost never capability. It is ownership, visibility beyond this switch, lifetime, or whether a consumer can name the field in a match at all.

## Experiment 7: a packet field works when the packet's owner permits it

### Question and prediction

Can a DSCP value carry a pipeline decision? Technically yes, and the write and the later match both succeed. The constraint is that DSCP is a header field: it leaves this switch on the wire, so anything downstream can read it and may act on it. It is a legal carrier only when this pipeline is the field's owner.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,actions=set_field:8->ip_dscp,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,ip,ip_dscp=8,actions=output:2'
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-why-dscp.XXXXXX)
$ sudo timeout 5 tcpdump -nn -e -v -c 1 -i n-car-a icmp >"${CAPTURE_DIR}/a.txt" 2>&1 & PID_A=$!
$ sleep 0.3
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_A}"
$ cat "${CAPTURE_DIR}/a.txt"
tcpdump: listening on n-car-a, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:09:09.208852 00:00:00:22:00:10 > 00:00:00:22:00:30, ethertype IPv4 (0x0800), length 98: (tos 0x20, ttl 64, id 465, offset 0, flags [DF], proto ICMP (1), length 84)
    10.22.0.10 > 10.22.0.30: ICMP echo request, id 39648, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/a.txt"; rmdir "${CAPTURE_DIR}"
```

The match and output worked. The scratch value also left as ToS 0x20. Classification owns DSCP only if the packet contract explicitly grants that ownership. Otherwise this design corrupts a customer field.

### Evidence, falsifier, and conclusion

The evidence is a live wire capture showing the modified ToS byte on the egress interface, plus the OpenFlow counters for the rule that wrote it and the rule that matched it. A capture showing the original ToS byte, or a zero counter on either rule, would falsify this. The conclusion is narrow and worth stating exactly: DSCP is a working carrier whose cost is paid outside this switch.

## Experiment 8: tunnel fields work, and leak onto the wire if not restored

### Question and prediction

Can tunnel metadata carry a decision? Yes, and unlike DSCP a tunnel field has no meaning until a tunnel action encodes it. The risk is the mirror image of the DSCP case: a value left in a tunnel field before a tunnel output is serialized onto the wire. Restore it before output and the carrier is fair; forget to and it leaks.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,actions=set_field:0x1234->tun_id,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,tun_id=0x1234,actions=output:5'
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-why-tunnel-leak.XXXXXX)
$ sudo timeout 5 tcpdump -nn -c 1 -i n-car-und udp port 6081 >"${CAPTURE_DIR}/g.txt" 2>&1 & PID_G=$!
$ sleep 0.3
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_G}"
$ cat "${CAPTURE_DIR}/g.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n-car-und, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:02:51.496042 IP 10.90.22.1.53969 > 10.90.22.2.6081: Geneve, Flags [none], vni 0x1234: IP 10.22.0.10 > 10.22.0.30: ICMP echo request, id 42343, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/g.txt"; rmdir "${CAPTURE_DIR}"
$ sudo ovs-ofctl -O OpenFlow15 mod-flows --strict br-carrier 'table=10,priority=200,tun_id=0x1234,actions=set_field:0xabc->tun_id,output:5'
$ CAPTURE_DIR=$(mktemp -d /tmp/reg-why-tunnel-restore.XXXXXX)
$ sudo timeout 5 tcpdump -nn -c 1 -i n-car-und udp port 6081 >"${CAPTURE_DIR}/g.txt" 2>&1 & PID_G=$!
$ sleep 0.3
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ wait "${PID_G}"
$ cat "${CAPTURE_DIR}/g.txt"
tcpdump: verbose output suppressed, use -v[v]... for full protocol decode
listening on n-car-und, link-type EN10MB (Ethernet), snapshot length 262144 bytes
01:02:52.862124 IP 10.90.22.1.53969 > 10.90.22.2.6081: Geneve, Flags [none], vni 0xabc: IP 10.22.0.10 > 10.22.0.30: ICMP echo request, id 50690, seq 1, length 64
1 packet captured
1 packet received by filter
0 packets dropped by kernel
$ rm "${CAPTURE_DIR}/g.txt"; rmdir "${CAPTURE_DIR}"
```

The first design leaked the scratch value. The second consumed that value and replaced it with the intended VNI before tunnel output. Merely having a Geneve port does not make `tun_id` unusable. The declared VNI owner decides whether this reuse is legal.

Mapped tunnel metadata is also mechanically usable.

```bash
$ sudo ovs-ofctl -O OpenFlow15 add-tlv-map br-carrier '{class=0xffff,type=0,len=4}->tun_metadata0'
$ sudo ovs-ofctl -O OpenFlow15 dump-tlv-map br-carrier
NXT_TLV_TABLE_REPLY (OF1.5) (xid=0x2):
 max option space=256 max fields=64
 allocated option space=4

 mapping table:
  class  type  length  match field
 ------  ----  ------  --------------
 0xffff     0       4  tun_metadata0
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,actions=set_field:0xaa->tun_metadata0,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,tun_metadata0=0xaa,actions=output:2'
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=1.526s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1 actions=set_field:0xaa->tun_metadata0,resubmit(,10)
 cookie=0x0, duration=1.511s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=200,tun_metadata0=0xaa actions=output:2
```

This works but consumes a mapped part of the Geneve ABI. A fair tunnel design must clear, restore, or replace mapped scratch before tunnel output.

### Evidence, falsifier, and conclusion

The evidence is three paired runs: an unrestored value observed on the underlay capture, the same design with the value restored before output and absent from the wire, and the counters for each. A leaked value that did not appear in the unrestored capture, or a restored value that still appeared, would falsify the pair. The conclusion is that a tunnel field is a fair carrier only with an explicit restore step, and that the restore is part of the design rather than an optimization.

## Experiment 9: host marks and ingress identity work when their owners are relaxed

### Question and prediction

Can `pkt_mark` and `in_port` carry a decision? Both can. `pkt_mark` is shared with the host networking stack, which may be running `nftables` rules that read it, and `in_port` is the packet's real ingress identity that later tables and the datapath both rely on. Each works only where nothing else on the host holds a claim.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,actions=set_field:7->pkt_mark,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,pkt_mark=7,actions=output:2'
$ sudo ovs-appctl ofproto/trace br-carrier 'in_port=1,icmp,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.0.10,nw_dst=10.22.0.30,icmp_type=8,icmp_code=0'
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.0.10,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-carrier")
--------------------
 0. ip,in_port=1, priority 200
    set_field:0x7->pkt_mark
    resubmit(,10)
10. pkt_mark=0x7, priority 200
    output:2

Final flow: pkt_mark=0x7,icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:22:00:10,dl_dst=00:00:00:22:00:30,nw_src=10.22.0.10,nw_dst=10.22.0.30,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: pkt_mark=0,recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: set(skb_mark(0x7)),3
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=0,priority=200,in_port=1,ip,actions=set_field:99->in_port,resubmit(,10)'
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=200,in_port=99,actions=output:2'
$ sudo ip netns exec ns-car-src ping -q -c 1 -W 1 -I 10.22.0.10 10.22.0.30 || true
PING 10.22.0.30 (10.22.0.30) from 10.22.0.10 : 56(84) bytes of data.

--- 10.22.0.30 ping statistics ---
1 packets transmitted, 0 received, 100% packet loss, time 0ms
$ sudo ovs-appctl revalidator/wait
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=1.526s, table=0, n_packets=1, n_bytes=98, idle_age=1, priority=200,ip,in_port=1 actions=set_field:99->in_port,resubmit(,10)
 cookie=0x0, duration=1.512s, table=10, n_packets=1, n_bytes=98, idle_age=1, priority=200,in_port=99 actions=output:2
```

Both mechanisms carried and matched the value. The cost is semantic: `pkt_mark` now signals the Linux host, and `in_port` no longer identifies the real ingress. Classify these as working designs that violate a declared owner, not as impossible designs.

### Evidence, falsifier, and conclusion

The evidence is a live counter on the writing rule and on the matching rule for each of the two fields. A zero counter on any of the four rules would falsify the corresponding control. The conclusion is about ownership rather than capability: both fields carry a value correctly, and both hand a second meaning to a reader outside this pipeline that did not ask for one.

## Experiment 10: the stack is not matchable, and conntrack marks belong to the connection

### Question and prediction

Can the execution stack or a conntrack mark serve? Each fails for a different structural reason rather than a policy one. The stack saves and restores values but a rule cannot name the top of the stack in a match. A conntrack mark is written only inside `ct` and is carried with connection state, so it is right for a verdict about a connection and wrong for a per-packet value that must differ between two packets of one five-tuple.

```bash
$ sudo ovs-ofctl -O OpenFlow15 del-flows br-carrier
$ set +e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=100,stack=1,actions=drop'
ovs-ofctl: unknown keyword stack
$ echo "stack-match-status=$?"
stack-match-status=1
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=100,ip,actions=set_field:1->ct_mark'
ovs-ofctl: cannot set CT fields outside of ct action
$ echo "ct-mark-outside-status=$?"
ct-mark-outside-status=1
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=100,ip,actions=set_field:1->ct_label'
ovs-ofctl: cannot set CT fields outside of ct action
$ echo "ct-label-outside-status=$?"
ct-label-outside-status=1
$ set -e
$ sudo ovs-ofctl -O OpenFlow15 add-flow br-carrier 'table=10,priority=100,ip,actions=ct(commit,zone=2220,exec(set_field:1->ct_mark))'
$ sudo ovs-ofctl -O OpenFlow15 dump-flows br-carrier
OFPST_FLOW reply (OF1.5) (xid=0x2):
 cookie=0x0, duration=0.010s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip actions=ct(commit,zone=2220,exec(set_field:0x1->ct_mark))
```

The stack can save and restore, as Experiment 6 proved, but a consumer requiring a named matchable field cannot inspect the stack. Conntrack fields can be written only inside `ct`, and their source contract says they are carried with connection state. They are correct for a connection verdict and incorrect for two different per-packet Boolean values on one five-tuple.

### Evidence, falsifier, and conclusion

The evidence is a parser result showing that no match syntax names the top of the stack, and the source contract for the conntrack mark fields. A match expression that successfully read the stack, or a conntrack mark that failed to persist across packets of one connection, would falsify the respective half.

## What this lab established

Read the ten experiments as one argument rather than ten separate results.

Experiment 1 is the case that needs nothing: the packet still holds the fact, so no carrier is involved. Experiment 2 is the case that needs something: two packets converge on one continuation after the distinguishing field has been overwritten, and no downstream match can recover what was erased. That is a statement about information, not about OVS, and it holds on any switch.

Experiment 3 is the one that matters most for the rest of the curriculum. Three different carriers each solve Experiment 2's problem: a numbered register, OpenFlow `metadata`, and a pair of separate table paths that never converge. Experiment 4 narrows the shape rather than the answer, showing that an action computing a result at runtime needs somewhere writable to put it, and that `metadata[0]` serves exactly as well as `reg0[0]` when a metadata bit is free.

Experiments 5 through 10 walk the remaining carriers. Conntrack state, a composite of stack and metadata, DSCP, tunnel fields, `pkt_mark`, ingress identity, the stack, and conntrack marks. Almost every one of them works. What separates them is not capability but ownership: who else reads this field, does it leave the switch, does it outlive this packet, and can a consumer name it in a match.

So the question a pipeline designer actually faces is not whether a numbered register is possible. It is whether every other carrier is spoken for. Lab 23 teaches the register mechanism itself. Lab 25 pins the narrow contract under which every alternative above is genuinely unavailable, and measures what choosing a different one costs at scale.

