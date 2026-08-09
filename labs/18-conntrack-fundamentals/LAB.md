# Lab 18: Connection tracking, the stateful firewall, and the birth of recirculation

This lab is the first of a short arc on connection tracking, usually written `conntrack` or `ct`. Conntrack is the single feature that turns Open vSwitch from a fast packet forwarder into a stateful firewall. It is also the feature that every cloud network platform, OpenStack and OVN included, leans on to implement Security Groups. Before you can read what those platforms generate, you have to build the mechanism by hand and watch it work. That is what this lab does.

By the end you will have hand written an OpenFlow pipeline that lets host A open a connection to host B, automatically lets B's replies come back, and refuses any connection that B tries to open on its own. That single behavior, "replies are allowed but unsolicited traffic is not," is the whole point of a stateful firewall, and you will see it decided packet by packet from live counters, from the conntrack table, and from the datapath cache.

Everything below is a live capture from the switch on this machine at OVS 2.17.9. Source citations point into the OVS source tree checked out at tag v2.17.9. Paths are given relative to the tree, for example the `CS_STATES` macro in `lib/packets.h`.

This lab builds directly on Lab 17. In Lab 17 you learned that an OpenFlow switch is a numbered sequence of tables and that `resubmit` moves a packet from one table to another and comes back. Every pipeline in this lab is written with `resubmit`, so if the word is not yet automatic for you, read Lab 17 first.

---

## Cisco framing before any OVS detail

You have almost certainly configured the stateful behavior in this lab before, on a Cisco box, under a different name.

On an IOS router the classic tool is the reflexive access list, or its successor, Context Based Access Control (CBAC), and later the Zone Based Firewall. The idea is always the same. You permit outbound traffic from the inside to the outside, and the router remembers each flow it permitted. When the return traffic arrives from the outside, the router checks it against the flows it remembers. If the inbound packet belongs to a flow that an inside host started, it is allowed in. If it does not, it is dropped, even though there is no explicit inbound permit for it.

The `established` keyword on an old style ACL is the crude ancestor of this. `permit tcp any any established` lets in any TCP segment whose ACK bit is set, on the theory that an ACK means the connection already exists. It is stateless and easily spoofed. Reflexive ACLs and CBAC replaced it with a real per flow memory: the router keeps a table of connections it has seen, and it matches return traffic against that table.

Open vSwitch conntrack is exactly this per flow memory, exposed as an OpenFlow action. The table of remembered connections is the conntrack table. The action that consults it is `ct()`. The rule you write to allow return traffic is a rule that matches "this packet belongs to a connection I already know," which OVS spells `ct_state=+est`. The rule that records a new permitted connection is `ct(commit)`. Once you see that mapping, the rest of the lab is detail.

One difference matters up front. On the Cisco box the stateful engine is welded into the platform and you configure it with a handful of high level commands. In OVS there is no welded in firewall. There is a general purpose action, `ct()`, and you assemble the firewall yourself out of flow table rules. That is more work, and it is the reason this lab exists: assembling it by hand is the only way to understand what a system like OVN is doing when it assembles it for you.

---

## The one contrast to hold in your head

Everything in this lab is a demonstration of the difference between two operations on the conntrack table.

- A conntrack lookup asks a question and changes nothing. When a packet hits `ct()`, OVS looks the packet up in the conntrack table and attaches the answer to the packet as a set of state bits, then continues the pipeline. The table itself is not modified. A packet that is looked up but never committed leaves no trace behind.
- A conntrack commit writes a row. When a packet hits `ct(commit)`, OVS creates or updates an entry in the conntrack table for that packet's connection. From then on, both directions of that connection are known, and future packets that are looked up will come back marked as belonging to an established connection.

The stateful firewall is built out of this ordering. You always look up first, in one table. You inspect the answer, in the next table. Only for a packet that both belongs to a brand new connection and is permitted by policy do you commit. Everything else is either allowed because the lookup said it belongs to a known connection, or dropped.

Hold that sentence in your head. Look up, inspect, then commit only the new and permitted. The experiments below each illuminate one part of it.

---

## What `ct_state` is, in the source

When `ct()` looks a packet up, the answer it attaches is a set of connection state bits in a field called `ct_state`. You will read these bits in every experiment, so it is worth seeing their exact definition rather than trusting a table someone typed from memory.

The bits are defined by the `CS_STATES` macro in `lib/packets.h`:

```c
/* Connection states.
 *
 * Names like CS_RELATED are bit values, e.g. 1 << 2.
 * Names like CS_RELATED_BIT are bit indexes, e.g. 2. */
#define CS_STATES                               \
    CS_STATE(NEW,         0, "new")             \
    CS_STATE(ESTABLISHED, 1, "est")             \
    CS_STATE(RELATED,     2, "rel")             \
    CS_STATE(REPLY_DIR,   3, "rpl")             \
    CS_STATE(INVALID,     4, "inv")             \
    CS_STATE(TRACKED,     5, "trk")             \
    CS_STATE(SRC_NAT,     6, "snat")            \
    CS_STATE(DST_NAT,     7, "dnat")
```

The second column of each line is the bit index, so each state's numeric value is `1` shifted left by that index. If the phrase "shifted left" is not familiar, the idea is simple: each state owns one bit in a single byte, and moving to the next state doubles the value. Bit 0 is worth 1, bit 1 is worth 2, bit 2 is worth 4, bit 3 is worth 8, and so on, each one twice the last. This is the same idea as a subnet mask, where each bit position carries a fixed power-of-two value; here the byte is a set of independent yes or no flags rather than an address. Written out, the bits you will meet in this lab are:

```text
+new   NEW          bit 0    value 0x01   part of a new connection, not yet established
+est   ESTABLISHED  bit 1    value 0x02   part of a connection conntrack already knows
+rel   RELATED      bit 2    value 0x04   related to an existing connection (for example ICMP errors)
+rpl   REPLY_DIR    bit 3    value 0x08   travelling in the reply direction of its connection
+inv   INVALID      bit 4    value 0x10   conntrack could not make sense of this packet
+trk   TRACKED      bit 5    value 0x20   this packet has been through ct(), the state bits are valid
```

The `+trk` bit is the master switch. Before a packet passes through `ct()` it is untracked, written `-trk`, and none of the other bits mean anything. After `ct()` it is tracked, written `+trk`, and the remaining bits carry the lookup result. This is why the first rule in every stateful pipeline matches `ct_state=-trk`: it catches packets that have not been looked up yet and sends them through `ct()`.

You will see these exact hexadecimal values in the datapath dump in the last experiment. When the kernel prints `ct_state(0x21/0x23)`, the `0x21` is `0x20 | 0x01`. The vertical bar is a bitwise OR, which here just means "lay these bits side by side in the same byte": take the `+trk` bit (`0x20`) and the `+new` bit (`0x01`), set both, and the combined value is `0x21`. Reading it back the other way, any hex value can be split into the individual flags it contains, so `0x21` decodes to `+trk+new`. The `0x23` after the slash is the mask, which we come back to when we read the datapath dump. Nothing is hidden; every number is just some of the bits from the macro above, added together.

---

## Topology

One bridge, two namespace hosts, both on the same IPv4 subnet. Host A is the client that is allowed to initiate. Host B is the server that may answer A but may not initiate on its own. The datapath port numbers in parentheses are the internal numbering the kernel uses; the OpenFlow port numbers are the `ofport` values 1 and 2 that your flow rules reference.

```topology
                         bridge: br-ct
             +---------------------------------------+
             |                                       |
  ns-a       |   a-br (ofport 1)     b-br (ofport 2)  |       ns-b
 +--------+  |   [dp port 2]         [dp port 3]      |   +--------+
 | a-ns   |==|                                        |==| b-ns   |
 |10.0.0.10  |          br-ct (internal, LOCAL)       |  |10.0.0.20|
 |00:..:0a|  |                                        |  |00:..:0b|
 +--------+  |                                        |  +--------+
             +---------------------------------------+

 ns-a  a-ns  10.0.0.10/24  MAC 00:00:00:00:00:0a  joined by a veth pair to a-br  ofport 1
 ns-b  b-ns  10.0.0.20/24  MAC 00:00:00:00:00:0b  joined by a veth pair to b-br  ofport 2

 Policy goal: A may open connections to B. B's replies are allowed back.
              B may NOT open connections to A on its own.
```

Three things in that diagram are worth naming before you build it, because they are OVS vocabulary a Cisco engineer has not met yet.

The bridge `br-ct` is the software switch itself. It is the exact counterpart of a physical switch chassis: ports plug into it, and it forwards frames between them according to rules. You will create it with a single command.

The port drawn as `br-ct (internal, LOCAL)` is the bridge's own interface, the one that carries the same name as the bridge. Every OVS bridge automatically gets one. Its type is `internal`, meaning it is a virtual interface living on the host rather than a wire to somewhere else, and OpenFlow refers to it by the special port name `LOCAL`. The closest Cisco analogy is the switch's own management or SVI interface: it belongs to the switch as a device, not to any attached host. No lab traffic ever uses it, so you can ignore it in every flow rule and every dump; it is drawn only so the diagram is complete.

The two host ports `a-br` and `b-br` are the ends of veth pairs, and `ns-a` and `ns-b` are network namespaces. Both terms are explained in the Build section just below, at the moment you first create them.

---

## Baseline evidence

Before building anything, prove the machine is empty. If these three commands show a leftover bridge or namespace from an earlier experiment, tear it down before continuing, because conntrack state and datapath flows from a previous run will corrupt every capture in this lab.

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

The netns list is empty, `ovs-vsctl show` prints only the bare Open vSwitch record with no bridges, and there are no openvswitch link devices. This is a clean machine. The Open vSwitch daemons are already running; if `ovs-vsctl show` had instead failed with a database connection error, you would start them with `sudo /usr/share/openvswitch/scripts/ovs-ctl start --system-id=random` and re-run the baseline.

---

## Build the topology

Create the bridge, then two namespaces, each connected by a veth pair to the bridge. Two OVS building blocks appear here for the first time, so before the commands, here is what each one is.

A network namespace is an isolated network stack inside one Linux host. It has its own interfaces, its own IP addresses, its own ARP and neighbor table, and its own routing table, all separate from the host and from every other namespace. The closest Cisco idea you already know is a VRF: a private routing and forwarding context that shares the physical box but keeps its addresses and tables to itself. In this lab each namespace stands in for a separate host, so `ns-a` behaves like one machine at 10.0.0.10 and `ns-b` like another at 10.0.0.20, even though both live on this one server.

A veth pair is a virtual patch cable. It is created as two linked interfaces, and whatever enters one end comes out the other. You put one end inside a namespace and plug the other end into the bridge, exactly as you would run a real cable from a host's NIC to a switch port. In the commands below, `a-ns` is the end that lives inside namespace `ns-a` (the host's NIC), and `a-br` is the end that plugs into the bridge (the switch port). The same pattern builds `b-ns` and `b-br` for the second host.

With those two ideas in hand, the build is just: make the bridge, make each namespace, run a veth cable from each namespace to the bridge, and give each host an address. Two details in the commands are deliberate and worth naming.

First, IPv6 is disabled inside each namespace. A Linux namespace with an IPv6 capable interface immediately emits IPv6 multicast listener (MLD) frames. Those frames are not part of the lesson, and they would clutter every flow dump with table miss drops. Disabling IPv6 keeps the captures readable.

Second, each interface is given a fixed MAC and a fixed `ofport_request`, so that A is always OpenFlow port 1 and B is always OpenFlow port 2. Stable port numbers make the flow rules below reproducible on your machine.

```bash
$ sudo ovs-vsctl add-br br-ct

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
$ sudo ovs-vsctl add-port br-ct a-br -- set interface a-br ofport_request=1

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
$ sudo ovs-vsctl add-port br-ct b-br -- set interface b-br ofport_request=2
```

Confirm the result:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    Bridge br-ct
        Port br-ct
            Interface br-ct
                type: internal
        Port a-br
            Interface a-br
        Port b-br
            Interface b-br
    ovs_version: "2.17.9"

$ sudo ip netns list
ns-b (id: 1)
ns-a (id: 0)

$ sudo ovs-vsctl --columns=name,ofport list interface a-br b-br
name                : a-br
ofport              : 1

name                : b-br
ofport              : 2

$ sudo ip netns exec ns-a ip -brief addr show
lo               UNKNOWN        127.0.0.1/8
a-ns@if12        UP             10.0.0.10/24

$ sudo ip netns exec ns-b ip -brief addr show
lo               UNKNOWN        127.0.0.1/8
b-ns@if14        UP             10.0.0.20/24
```

The bridge has both host ports, A is `ofport` 1 and B is `ofport` 2 as requested, and each host holds its single IPv4 address with IPv6 gone.

One more preparation. Because this lab is about connection tracking and not about address resolution, pin a static ARP entry in each namespace so that no ARP traffic ever enters the bridge. Address resolution and its flooding were covered in the earlier labs; here it would only be noise. With static neighbors, every frame the bridge sees is an IPv4 packet, and the pipeline can be written purely in terms of the IP and conntrack story.

```bash
$ sudo ip netns exec ns-a ip neigh replace 10.0.0.20 lladdr 00:00:00:00:00:0b dev a-ns
$ sudo ip netns exec ns-b ip neigh replace 10.0.0.10 lladdr 00:00:00:00:00:0a dev b-ns

$ sudo ip netns exec ns-a ip neigh show
10.0.0.20 dev a-ns lladdr 00:00:00:00:00:0b PERMANENT

$ sudo ip netns exec ns-b ip neigh show
10.0.0.10 dev b-ns lladdr 00:00:00:00:00:0a PERMANENT
```

---

## Experiment 1: a plain switch has no memory

Start by proving the problem you are about to solve. Install a single flow that forwards everything the way a dumb learning switch would, with the `NORMAL` action, and confirm that both hosts can reach each other freely.

The `NORMAL` action deserves a word before you use it. Every other rule in this lab tells the switch exactly what to do with a packet: send it to `ct()`, output it to a port, drop it. `NORMAL` is different. It is a single keyword that hands the packet to the switch's own built-in Layer 2 forwarding logic, the same MAC learning and flooding a plain unmanaged switch does on its own. It is the OpenFlow way of saying "forget my flow tables for this packet and just behave like an ordinary switch." On a Cisco box the equivalent is a switchport with no ACL and no policy applied: frames are forwarded purely by the MAC address table. You use it here precisely because it has no notion of connections or direction, which is the limitation the rest of the lab removes.

```bash
$ sudo ovs-ofctl del-flows br-ct
$ sudo ovs-ofctl add-flow br-ct "priority=0,actions=NORMAL"
$ sudo ovs-ofctl dump-flows br-ct
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=0 actions=NORMAL
```

Read the one line that came back, because you will read many more like it and most of its fields are bookkeeping you can safely ignore at first. The `NXST_FLOW reply (xid=0x4)` header is just the wire framing of the reply from the switch to the `dump-flows` request, an internal transaction identifier; it carries no information about your rule and you can skip it every time. On the flow line itself, `cookie=0x0` is an optional label a controller can stamp on a rule to find it later, here left at zero; `duration=0.007s` is how long the rule has existed, seven milliseconds because you just installed it; and `idle_age=0` is how many seconds have passed since a packet last matched it. The fields that actually matter for reading a pipeline are four: `table=` (which table the rule lives in), the match (here `priority=0`, meaning it matches every packet since it names no header fields), `actions=` (what happens to a matching packet), and `n_packets`, the hit counter, which is the star of Experiment 5. For now every counter reads zero because no traffic has crossed yet.

One field on that line, `priority=0`, is worth pinning down now because the entire firewall later depends on it. When more than one rule in the same table could match a packet, the switch does not run all of them; it runs only the one with the highest priority number. This is the rule you met in Lab 17: within a single table, highest priority wins, and a `priority=0` rule is the lowest possible, a catch all that only matches when nothing more specific does. In Experiment 4 you will stack four rules in one table at priorities 120, 110, 100, and 10, and the whole policy works only because the switch evaluates them highest first.

Now ping in both directions:

```bash
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=0.304 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=0.086 ms

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1032ms
rtt min/avg/max/mdev = 0.086/0.195/0.304/0.109 ms

$ sudo ip netns exec ns-b ping -c2 -W1 10.0.0.10
PING 10.0.0.10 (10.0.0.10) 56(84) bytes of data.
64 bytes from 10.0.0.10: icmp_seq=1 ttl=64 time=0.035 ms
64 bytes from 10.0.0.10: icmp_seq=2 ttl=64 time=0.071 ms

--- 10.0.0.10 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1016ms
rtt min/avg/max/mdev = 0.035/0.053/0.071/0.018 ms
```

Both directions succeed with zero loss. This is a switch with no memory of who started what. A can reach B, and B can reach A, and nothing in the switch distinguishes a connection that A opened from one that B opened. On a Cisco box this is `permit ip any any` in both directions. It is the state you are about to leave behind.

---

## Experiment 2: the first `ct()` and the state it attaches

Replace the `NORMAL` flow with the smallest pipeline that uses conntrack, so you can watch a packet acquire its `ct_state`. Table 0 sends every IPv4 packet from A into `ct()`, asking the connection table about it and resuming at table 20. Table 20 has one rule that matches a tracked, new packet and forwards it.

One piece of the `ct()` action appears here for the first time and is worth a one-line preview: the `zone=1`. The conntrack table is a single global table shared across the whole datapath, and a zone is a number that carves it into independent partitions, much as a VRF carves one box into independent routing tables. Every `ct()` in this lab uses `zone=1`, so all its connections live in one partition. Why zones exist and how to use more than one is the whole subject of Experiment 6 and of Lab 19; for now just read `zone=1` as "the one partition this lab uses."

```bash
$ sudo ovs-ofctl del-flows br-ct
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=1 actions=ct(table=20,zone=1)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=100,ip,ct_state=+trk+new actions=output:2"
$ sudo ovs-ofctl dump-flows br-ct
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.014s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=ct(table=20,zone=1)
 cookie=0x0, duration=0.008s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=+new+trk,ip actions=output:2
```

Rather than send real traffic, use `ofproto/trace`. If you have ever run `packet-tracer` on a Cisco ASA or Firepower, this tool is its exact counterpart. On the ASA you type in a synthetic packet, a source, a destination, a protocol, a port, and the firewall shows you that imaginary packet walking through every stage of its policy, naming the access rule, the NAT rule, and the inspection engine it hits, and printing the final verdict of allow or drop. No packet ever touches the wire; you are asking the box "if a packet like this arrived, what would you do with it, and why." `ofproto/trace` is the OVS version of exactly that. You describe a packet by its header fields, and the switch walks it through every table in the pipeline, printing which rule it matched in each table and what action ran, without a single real frame being sent. It is the single most valuable troubleshooting tool in this lab, because it lets you inspect the pipeline's decision for any packet you can imagine, including ones that would be hard to produce on demand, such as an invalid TCP segment or a reply arriving before its request.

`ofproto/trace` walks a hypothetical packet through the pipeline and prints every step. The `-generate` flag tells the trace to resume the pipeline after `ct()` with a concrete `ct_state` filled in, rather than stopping at the conntrack side trip. As the trace output itself says a few lines down, it resumes "with default `ct_state=trk|new`", meaning it assumes the packet is a brand new, tracked connection. That default is exactly right for this first example, because the packet really is a new connection. It is important to know the limit, though: `-generate` does not look the packet up against connections that are actually committed in the table, it always resumes with that new and tracked default. To force a different resume state (an established reply, or an invalid packet) you use the `--ct-next` flag, which you will meet in Experiments 8 and 9. And to prove real established or invalid behavior against genuine committed state, you use live traffic and read the connection table, as in Experiments 5 through 7, rather than trusting the trace.

```bash
$ sudo ovs-appctl ofproto/trace br-ct "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" -generate
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-ct")
---------------
 0. ip,in_port=1, priority 100
    ct(table=20,zone=1)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: unchanged
Megaflow: recirc_id=0,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(zone=1),recirc(0x3)

===============================================================================
recirc(0x3) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0x3,ct_state=new|trk,ct_zone=1,eth,icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-ct")
---------------
    thaw
        Resuming from table 20
20. ct_state=+new+trk,ip, priority 100
    output:2

Final flow: unchanged
Megaflow: recirc_id=0x3,ct_state=+new+trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: 3
```

Read this trace slowly, because it contains the single most important mechanism in the lab.

The packet enters at table 0 and matches the `ct(table=20,zone=1)` rule. The trace then prints two remarkable lines. The first says a clone of the packet is forked to recirculate and will resume at table 20. The second says the packet is set to an untracked state and all conntrack fields are cleared. This is not decoration; it is the literal behavior of the `ct` action in the translator. The function `compose_conntrack_action()` in `ofproto/ofproto-dpif-xlate.c` calls `compose_recirculate_and_fork()` whenever the action names a resume table, then clears the conntrack fields with a call to `flow_clear_conntrack()` and reports exactly the message you see through the `xlate_report()` call that closes out the function.

The key idea is that `ct()` cannot finish inside the current pass through the pipeline. Looking a packet up in the connection table is a side trip out of the OpenFlow pipeline and into the conntrack subsystem. To model that, OVS freezes the packet's progress, runs the lookup, and then resumes the pipeline from the top with the answer attached. That resume point is identified by a number the kernel assigns, called the `recirc_id`. Here it is `0x3`. You did not choose that number and you cannot choose it; the switch allocated it to name this particular continuation.

After the recirculation, the second half of the trace shows the packet arriving with `ct_state=new|trk` and `ct_zone=1`. The connection table had never seen this flow, so conntrack classified it as new, and because it has now been through `ct()`, it is tracked. It matches the table 20 rule for `+new+trk` and is output to port 2. The `Datapath actions: 3` at the very end is the kernel's internal port number for `b-br`, which is datapath port 3 as the topology block noted.

Two other lines in the trace output are worth naming so they do not sit there unexplained. Each half of the trace ends with a `Final flow:` line and a `Megaflow:` line. The `Final flow:` line is the packet as it looks after that pass, and `unchanged` simply means this pass rewrote none of its header fields. The `Megaflow:` line is a preview of the cached kernel rule this packet would produce, listing only the fields that rule would actually match on. You do not need to read it closely yet; it becomes the entire subject of Experiment 10, where the same information appears as real entries in the datapath cache. For now, notice only that the trace is already telling you what the kernel will remember.

This is what "a packet acquires its `ct_state`" means in practice. It went in as an ordinary ICMP packet and came out of `ct()` carrying two extra bits, `+trk` and `+new`, that the rest of the pipeline can now test.

---

## Experiment 3: why you must look up before you commit

The pipeline in Experiment 2 looked a packet up and forwarded it, but it never recorded anything. Nothing was written to the connection table, so a reply from B would still be a stranger. To build a firewall you need to record permitted connections, and the ordering of that recording is the crux of the whole design.

The rule is: look up first, decide second, commit last, and commit only for packets that are both new and permitted by policy. Spelled out as a sequence of tables:

```text
packet arrives, untracked (ct_state=-trk)
        |
        v
table 10 runs ct(): look the packet up, attach ct_state, resume at table 20
        |
        v
table 20 inspects ct_state:
        |
        +-- +est  : this belongs to a connection we already committed. Allow it.
        |
        +-- +new and from the permitted side : this is a fresh, allowed connection.
        |            run ct(commit) to record it, then allow it.
        |
        +-- +inv  : conntrack could not place this packet. Drop it.
        |
        +-- anything else (a +new from the wrong side) : drop it.
```

Two things about this ordering are easy to get wrong and worth stating plainly.

You cannot commit before you look up, because until `ct()` has run, the packet has no `ct_state` and you have no basis for a decision. The `+trk` bit is not set, so a rule that tries to match `+new` would not match at all.

You must not commit every packet. If you committed on the lookup itself, then B's unsolicited connection attempts would be recorded just as readily as A's, and the firewall would allow everything. The commit is gated behind a policy check, and that check is the line `reg14=0x1` in the rule below, meaning "only commit when the new connection came in on A's port." That is where the direction awareness of the firewall actually lives.

The `reg14` in that check is an OpenFlow register, which the next experiment introduces in full. For now, read it as a small scratch pad that travels with the packet: the pipeline writes A's port number into it at the very start, and the policy rule reads it back later to tell which side opened the connection. It is the internal marking you might set on a Cisco box to remember, deep in the pipeline, which interface a packet arrived on.

The next experiment turns this outline into real rules.

---

## Experiment 4: the full stateful firewall pipeline

Install the complete pipeline. It has four tables. Table 0 records which host a packet came from by loading a small number into register 14: 1 for A, 2 for B. Table 10 sends every untracked IP packet through `ct()`. Table 20 is the policy. Table 30 does the final Layer 2 forwarding by destination MAC.

The register field `reg14` is an ordinary OpenFlow register, a scratch pad that travels with the packet through the pipeline. OpenFlow gives you sixteen of these registers, `reg0` through `reg15`, each a small box of bits that starts empty and holds whatever you write into it until the packet leaves the switch. Nothing in the packet header changes; the register is metadata that rides alongside the packet through table after table. Loading the ingress port into it in table 0 lets table 20 test which side a connection was opened from, long after table 0 has finished. This is exactly the technique a system like OVN uses to carry a logical port identity through its pipeline, and you will meet it again in Lab 19.

The syntax that writes a register also appears here for the first time, so read it once slowly. The action `load:0x1->NXM_NX_REG14[]` has three parts. `load:0x1` is the value to store, the constant 1 written in hexadecimal. The `->` is part of the OVS action syntax and means "into this field" (it is not the forbidden prose arrow; it is literally how you type the action). `NXM_NX_REG14[]` names the destination, which is register 14; `NXM_NX_REG14` is just the formal, fully spelled out name OVS uses for `reg14`, and the empty square brackets `[]` mean "the whole field, every bit of it." So the whole action reads: write the number 1 into all of register 14. The companion rule for B's port writes `0x2` the same way. Later, in Lab 19, you will see brackets with numbers inside them, like `[0..15]`, which select just a range of bits rather than the whole register.

```bash
$ sudo ovs-ofctl del-flows br-ct
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=0,priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)"
$ sudo ovs-ofctl add-flow br-ct "table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=1),resubmit(,30)"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=100,ip,ct_state=+inv+trk actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=20,priority=10,ip actions=drop"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
$ sudo ovs-ofctl add-flow br-ct "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1"
```

Read the whole thing back:

```bash
$ sudo ovs-ofctl dump-flows br-ct
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.067s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)
 cookie=0x0, duration=0.058s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)
 cookie=0x0, duration=0.050s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=1)
 cookie=0x0, duration=0.043s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=0.034s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=1),resubmit(,30)
 cookie=0x0, duration=0.027s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=0.020s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
 cookie=0x0, duration=0.014s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2
 cookie=0x0, duration=0.006s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
```

The four rules in table 20 encode the entire firewall policy, in priority order:

- Priority 120, `+est+trk`: the packet belongs to a connection conntrack already knows. Allow it, regardless of direction. This is the rule that lets B's replies back in.
- Priority 110, `+new+trk` and `reg14=0x1`: a brand new connection arriving on A's port. Record it with `ct(commit,zone=1)` and allow it. The `reg14=0x1` is the policy gate: only A may open connections.
- Priority 100, `+inv+trk`: conntrack could not classify this packet. Drop it.
- Priority 10, `ip`: the catch all. Any IP packet that reached here is a new connection from the wrong side, or otherwise unwanted. Drop it. This is where B's unsolicited attempts die.

Note carefully that there is no rule permitting a new connection from B. That absence is the firewall. B is not blocked by an explicit deny of B; it is blocked by the lack of any rule that would let a new connection from B through, so such packets fall to the priority 10 default drop.

---

## Experiment 5: the decisive test, read from the counters

This is the experiment the whole lab was built for. Flush the connection table so you start from a known empty state, then ping from A to B, which should succeed, and from B to A, which should fail completely.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=0.512 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=0.382 ms

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1030ms
rtt min/avg/max/mdev = 0.382/0.447/0.512/0.065 ms

$ sudo ip netns exec ns-b ping -c2 -W1 10.0.0.10
PING 10.0.0.10 (10.0.0.10) 56(84) bytes of data.

--- 10.0.0.10 ping statistics ---
2 packets transmitted, 0 received, 100% packet loss, time 1017ms
```

A to B: two sent, two received, zero loss. B to A: two sent, zero received, total loss. That is a stateful firewall. A can reach B, and B's replies come back, but B cannot open anything toward A.

The proof of why is in the flow counters. Read table 10 and table 20 back after the two pings:

```bash
$ sudo ovs-ofctl dump-flows br-ct | grep -E "table=20|table=10"
 cookie=0x0, duration=9.568s, table=10, n_packets=6, n_bytes=588, idle_age=1, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=1)
 cookie=0x0, duration=9.561s, table=20, n_packets=3, n_bytes=294, idle_age=2, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=9.552s, table=20, n_packets=1, n_bytes=98, idle_age=3, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=1),resubmit(,30)
 cookie=0x0, duration=9.545s, table=20, n_packets=0, n_bytes=0, idle_age=9, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=9.538s, table=20, n_packets=2, n_bytes=196, idle_age=1, priority=10,ip actions=drop
```

Every packet is accounted for, and the counts tell the whole story.

Table 10, the conntrack lookup, saw 6 packets. That is A's two echo requests, B's two echo replies to them, and B's two unsolicited echo requests. Every IP packet, in every direction, is looked up. Conntrack lookup is cheap and universal; it is the decision afterward that differs.

Table 20 priority 110, the new and permitted rule, fired exactly once. That is A's first echo request. It was new, it came in on A's port, so it was committed and allowed. A's second echo request was no longer new, so it did not hit this rule.

Table 20 priority 120, the established rule, fired three times. Those are: B's reply to A's first request, A's second request (which by now belongs to the committed connection and so reads as established), and B's reply to that second request. All three are established traffic on a connection A opened, and all three are allowed with no direction check at all.

Table 20 priority 10, the default drop, fired twice. Those are B's two unsolicited echo requests. They were looked up, came back as new, but there is no rule that permits a new connection from B, so they fell through to the drop. This is the exact packet count of B's failed ping, and it is where the 100 percent loss came from.

One plus three plus two is six, matching the lookup count. Nothing is unexplained. The firewall's entire behavior is visible in five counters.

---

## Experiment 6: read the connection table itself

The counters showed the policy decisions. Now look at what conntrack actually remembered. The connection table is global to the datapath, shared across all bridges, and partitioned by a number called the zone, which you set in the `ct()` action. Everything in this lab used `zone=1`, so filter to that zone.

```bash
$ sudo ovs-appctl dpctl/dump-conntrack | grep "zone=1$\|zone=1,"
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=62114,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=62114,type=0,code=0),zone=1
```

There is exactly one entry, and it is worth dwelling on. A single conntrack entry describes both directions of a connection. The `orig` tuple is the original direction, A to B, an ICMP echo request, type 8. The `reply` tuple is the return direction, B to A, an ICMP echo reply, type 0, sharing the same ICMP identifier. Conntrack computed the expected reply tuple at commit time, which is how a reply from B can be recognized as established even though B never appeared in any rule.

Two absences are as instructive as the entry itself.

There is only one entry, not four, even though four ICMP packets crossed in A's successful ping. Conntrack keys an ICMP flow on the addresses, the protocol, and the ICMP identifier, but not on the sequence number. All of A's echo requests share one identifier, so they share one entry. You will see this reused for the four packet ping in Lab 21.

There is no entry at all for B's failed ping. B's echo requests were looked up and classified as new, but they were dropped before ever reaching `ct(commit)`. A lookup that is not followed by a commit writes nothing. This is the concrete proof of the "look up changes nothing, commit writes the row" contrast from the top of the lab: B's traffic was looked up twice and left no trace, because it was never committed.

---

## Experiment 7: the same firewall, now over TCP

ICMP made the state machine easy to see, but the firewall is protocol general. Prove it with a real TCP service. Start a small HTTP server inside B, then fetch a page from A.

```bash
$ sudo ip netns exec ns-b bash -c 'cd /tmp && printf "hello from vm-b\n" > index.html'
$ sudo ip netns exec ns-b python3 -m http.server 80 --bind 10.0.0.20 --directory /tmp >/tmp/lab18-httpd.log 2>&1 &
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a curl -s --max-time 5 http://10.0.0.20:80/index.html
hello from vm-b
```

The fetch succeeds and returns the page. The three way handshake, the request, and the response all flowed, and not one of them needed a rule that mentions B as an initiator. A opened the connection, it was committed on the first SYN, and every subsequent segment in both directions read as established.

Look at the connection table immediately after the fetch:

```bash
$ sudo ovs-appctl dpctl/dump-conntrack | grep "tcp" | grep "10.0.0.10.*10.0.0.20\|zone=1"
tcp,orig=(src=10.0.0.10,dst=10.0.0.20,sport=57284,dport=80),reply=(src=10.0.0.20,dst=10.0.0.10,sport=80,dport=57284),zone=1,protoinfo=(state=TIME_WAIT)
```

Two new things compared with the ICMP entry. First, a TCP connection is keyed on the full four tuple of source and destination address and port, so the `orig` and `reply` tuples name the ephemeral client port 57284 and the server port 80. Second, the entry carries `protoinfo=(state=TIME_WAIT)`, a real TCP state machine that conntrack tracks alongside the connection. By the time you ran the dump, `curl` had already closed the connection, so conntrack has moved it to `TIME_WAIT`, the state a closed TCP connection sits in briefly before it is forgotten.

To see the connection while it is actually open, hold one up deliberately. Open a listener in B and a client in A that both sleep for a few seconds, and dump the table in the middle.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-b bash -c 'timeout 8 python3 -c "import socket;s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind((\"10.0.0.20\",9999));s.listen(1);c,_=s.accept();import time;time.sleep(6)"' &
$ sudo ip netns exec ns-a bash -c 'timeout 8 python3 -c "import socket,time;s=socket.socket();s.connect((\"10.0.0.20\",9999));time.sleep(6)"' &
$ sudo ovs-appctl dpctl/dump-conntrack | grep "dport=9999\|sport=9999"
tcp,orig=(src=10.0.0.10,dst=10.0.0.20,sport=57392,dport=9999),reply=(src=10.0.0.20,dst=10.0.0.10,sport=9999,dport=57392),zone=1,protoinfo=(state=ESTABLISHED)
```

Now the entry reads `protoinfo=(state=ESTABLISHED)`. This is the connection at rest with the handshake complete and both ends holding it open. It is the same entry from Experiment 6 in spirit, but with the TCP protocol's own state attached.

Finally, confirm the firewall refuses TCP from B just as it refused ICMP. Start a listener in A and try to reach it from B.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ip netns exec ns-a bash -c 'timeout 6 python3 -m http.server 80 --bind 10.0.0.10 --directory /tmp >/dev/null 2>&1' &
$ sudo ip netns exec ns-b curl -s --max-time 3 http://10.0.0.10:80/index.html; echo "curl exit code: $?"
curl exit code: 28

$ sudo ovs-appctl dpctl/dump-conntrack | grep "dport=80" | grep "zone=1" || echo "(no committed entry for B->A:80 in zone 1)"
(no committed entry for B->A:80 in zone 1)
```

Curl exits 28, which is its code for a timeout, because B's SYN toward A was a new connection from the wrong side and hit the default drop. No entry was committed, because B never got past the policy. The stateful firewall behaves identically for TCP and ICMP, which is the point: the policy is written in terms of connection state, not protocol details.

---

## Experiment 8: the reply direction bit, `+rpl`

The established rule in table 20 allowed B's replies without ever testing direction, because `ct_state=+est` was enough. But conntrack does distinguish direction, in the `+rpl` bit, and it is worth seeing directly. Use `ofproto/trace` with the `--ct-next` flag, which lets you tell the trace what the conntrack lookup should return, so you can walk the reply path without arranging live traffic for it.

Trace a packet arriving on B's port, headed for A, as if it were the reply of an established connection. The state you inject is `trk,est,rpl`.

```bash
$ sudo ovs-appctl ofproto/trace br-ct "in_port=2,eth_src=00:00:00:00:00:0b,eth_dst=00:00:00:00:00:0a,icmp,nw_src=10.0.0.20,nw_dst=10.0.0.10,icmp_type=0" --ct-next "trk,est,rpl"
Flow: icmp,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0a,nw_src=10.0.0.20,nw_dst=10.0.0.10,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-ct")
---------------
 0. ip,in_port=2, priority 100
    load:0x2->NXM_NX_REG14[]
    resubmit(,10)
10. ct_state=-trk,ip, priority 100
    ct(table=20,zone=1)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg14=0x2,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0a,nw_src=10.0.0.20,nw_dst=10.0.0.10,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=2,nw_frag=no
Datapath actions: ct(zone=1),recirc(0xa)

===============================================================================
recirc(0xa) - resume conntrack with ct_state=est|rpl|trk
===============================================================================

Flow: recirc_id=0xa,ct_state=est|rpl|trk,ct_zone=1,eth,icmp,reg14=0x2,in_port=2,vlan_tci=0x0000,dl_src=00:00:00:00:00:0b,dl_dst=00:00:00:00:00:0a,nw_src=10.0.0.20,nw_dst=10.0.0.10,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=0,icmp_code=0

bridge("br-ct")
---------------
    thaw
        Resuming from table 20
20. ct_state=+est+trk,ip, priority 120
    resubmit(,30)
30. ip,dl_dst=00:00:00:00:00:0a, priority 100
    output:1

Final flow: unchanged
Megaflow: recirc_id=0xa,ct_state=+est+trk,eth,ip,in_port=2,dl_dst=00:00:00:00:00:0a,nw_frag=no
Datapath actions: 2
```

The packet came in on B's port, so table 0 loaded `reg14=0x2`. After the conntrack lookup, it carries `ct_state=est|rpl|trk`: established, reply direction, tracked. In table 20 it matches the priority 120 established rule and is forwarded to A on port 1. The `+rpl` bit is present and correct, but notice that the rule did not need to test it. Matching `+est` was sufficient to allow the reply. The reply direction bit is available if a policy wants to distinguish, for example, the two halves of a connection, but the basic stateful firewall does not need it: knowing the packet is part of a known connection is enough.

This is precisely the reflexive ACL behavior from the Cisco framing. B's reply is allowed inbound not because of any rule about B, but because it belongs to a connection the switch remembers A opening.

---

## Experiment 9: an invalid packet, `+inv`

The last state bit to see in action is `+inv`, which conntrack sets when it cannot make sense of a packet: a TCP segment that belongs to no known connection and is not a valid opening SYN, for example a bare ACK arriving out of nowhere. Trace such a packet with `--ct-next "trk,inv"`.

```bash
$ sudo ovs-appctl ofproto/trace br-ct "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,tcp,nw_src=10.0.0.10,nw_dst=10.0.0.20,tcp_dst=80,tcp_flags=ack" --ct-next "trk,inv"
Flow: tcp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=0,tp_dst=80,tcp_flags=ack

bridge("br-ct")
---------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG14[]
    resubmit(,10)
10. ct_state=-trk,ip, priority 100
    ct(table=20,zone=1)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: tcp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=0,tp_dst=80,tcp_flags=ack
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(zone=1),recirc(0xb)

===============================================================================
recirc(0xb) - resume conntrack with ct_state=inv|trk
===============================================================================

Flow: recirc_id=0xb,ct_state=inv|trk,ct_zone=1,eth,tcp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,tp_src=0,tp_dst=80,tcp_flags=ack

bridge("br-ct")
---------------
    thaw
        Resuming from table 20
20. ct_state=+inv+trk,ip, priority 100
    drop

Final flow: unchanged
Megaflow: recirc_id=0xb,ct_state=-new-est+inv+trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: drop
```

Even though this packet arrived on A's port, the permitted side, it is dropped. It is not `+new`, so the priority 110 commit rule does not match it, and it is not `+est`, so the priority 120 established rule does not match either. It is `+inv`, so it lands on the priority 100 invalid drop. An invalid packet is refused no matter which side it came from, which is the behavior you want: a firewall should not forward garbage just because it entered from the trusted interface.

Look at the megaflow line the trace predicts for the resumed pass: `ct_state=-new-est+inv+trk`. The datapath will match this flow only for packets that are invalid, tracked, and specifically not new and not established. That negative form is not an accident; it is how the datapath keeps this drop rule from stealing packets that belong to the `+new` or `+est` rules. You will see why that matters in the next experiment and in Lab 20.

---

## Experiment 10: what the kernel actually caches

Everything so far has been the OpenFlow view, the pipeline of tables you wrote. The kernel does not run that pipeline for every packet. It runs it once, in userspace, for the first packet of a flow, and then caches the collapsed result as a datapath megaflow so that later packets are handled entirely in the kernel. This is the machinery you studied in Labs 11 through 16. Conntrack interacts with it in a specific and visible way, and seeing that interaction is the bridge into Lab 20.

The split between two places doing the work is the key mental model for this experiment, and it maps cleanly onto hardware you already know. Open vSwitch runs in two parts. There is `ovs-vswitchd`, a normal program running in userspace, which holds the full OpenFlow pipeline you wrote and can reason about every table and rule. And there is the datapath, living in the Linux kernel, which is fast but simple: it does not know about tables or priorities, it only holds a flat cache of already decided flows. This is the same division a Cisco engineer knows as the control plane versus the data plane, or the route processor versus the line card. The clever, slow thinking happens once in userspace; the result is programmed down into the kernel so the fast path can repeat it without asking again. A megaflow is one entry in that kernel cache: a single collapsed rule that says "a packet matching this pattern gets these actions," with all the table lookups already flattened out of it.

Before you read the dump, learn how to read one line of it, because each line is long and most of it is noise. Every field is printed as `value/mask`. The mask says which bits of that field the rule actually cares about: a mask of all zeros, printed as `(0/0)` or as `0.0.0.0` for an address, means "do not care, match anything," and a nonzero mask means "these bits must match exactly." This is the same value-and-wildcard idea as a Cisco ACL with a wildcard mask. In practice most fields in every line below are `(0/0)`, pure wildcard, and you should skip straight past them. The only fields that carry meaning in this experiment are `recirc_id`, `in_port`, `ct_state`, the destination MAC in `eth(...)`, and the `actions:` at the end. Read those five and ignore the rest.

Two more tokens appear in every line and can be read once and then ignored. Each line begins with `ufid:` followed by a long hex string; that is the flow's unique identifier, the kernel's internal serial number for this one cached entry, and you never match on it. And the `packets:` and `bytes:` near the end are simple hit counters for that entry.

Flush both the connection table and the datapath cache, send one clean ping from A to B, and dump the datapath flows with masks shown. The command ends with a `grep "eth_type(0x0800)"`, which keeps only the lines for IPv4 traffic. That hex value, `0x0800`, is the EtherType for IPv4: it is the two byte code an Ethernet frame carries to announce "the payload inside me is an IPv4 packet." It is a fixed, standardized number, the Ethernet world's way of saying IPv4, and it appears in every megaflow line below because every packet in this lab is IPv4. Filtering on it simply drops any stray non-IPv4 datapath flow from the output so the five you care about stand alone. Expect five entries: two pre-conntrack flows whose `recirc_id` is `0`, and three post-conntrack flows whose `recirc_id` is nonzero. Read only the five meaningful fields named just above.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ovs-appctl dpctl/del-flows
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo ovs-appctl dpctl/dump-flows -m | grep -E "recirc_id|actions:ct|actions:drop" | grep "eth_type(0x0800)"
ufid:579c6e1e-132d-4a9d-b6ad-c70d139eb4c1, recirc_id(0xc),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(commit,zone=1),b-br
ufid:320ef110-1556-4c3b-bd19-59b5be3dcb16, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:ct(zone=1),recirc(0xd)
ufid:0bf9597e-7b4a-4f6f-8a4a-3058c847159c, recirc_id(0xd),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:a-br
ufid:daf218ba-6f58-4565-8e25-feff812279ac, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:ct(zone=1),recirc(0xc)
ufid:1d350902-7797-4ee5-9b08-2f134c3df45a, recirc_id(0xc),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:b-br
```

There are five datapath megaflows here, and they fall into two groups by their `recirc_id`.

The two flows with `recirc_id(0)` are the pre conntrack megaflows, one per ingress port. Look at A's, in the fourth line. Its `ct_state` is `(0/0x20)`, which means the flow matches packets whose `+trk` bit (`0x20`) is zero: untracked packets. Its action is `ct(zone=1),recirc(0xc)`. This is table 0 plus table 10 collapsed into one datapath entry: an untracked packet from A is sent through conntrack and told to resume at continuation `0xc`. The kernel chose `0xc` for A's continuation and `0xd` for B's; those are the same recirculation identifiers you met in the traces, now made concrete by real traffic.

The three flows with a nonzero `recirc_id` are the post conntrack megaflows. Two of them share `recirc_id(0xc)`, A's continuation, and this is the payoff of the entire lab. They differ only in their `ct_state` mask:

- `ct_state(0x21/0x23)`, that is `+trk+new`, has the action `ct(commit,zone=1),b-br`. A's first, new packet is committed and forwarded.
- `ct_state(0x22/0x22)`, that is `+trk+est`, has the action `b-br` with no commit. A's later, established packets are forwarded but not re-committed.

One recirculation point, two separate cache entries, split apart purely by the connection state. This is why a single ongoing connection can produce more than one datapath flow: the first packet of a connection is new and must be committed, while every packet after it is established and must not be, so the kernel needs two different cached actions for what is, at the OpenFlow level, the same pair of rules in table 20. Lab 20 is devoted entirely to this split and to reading these masks, so if the `0x21/0x23` notation is not yet comfortable, that is where it becomes second nature.

The remaining `recirc_id(0xd)` flow is B's reply path: an established packet from B, forwarded to A, with no commit. It is the datapath form of the reply you traced in Experiment 8.

For completeness, look at the cache statistics, which count how the kernel served this traffic:

```bash
$ sudo ovs-appctl dpctl/show -s
system@ovs-system:
  lookups: hit:47 missed:27 lost:0
  flows: 0
  masks: hit:121 total:0 hit/pkt:1.64
  cache: hit:18 hit-rate:24.32%
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 1: br-ct (internal)
    RX packets:0 errors:0 dropped:0 overruns:0 frame:0
    TX packets:0 errors:0 dropped:0 aborted:0 carrier:0
    collisions:0
    RX bytes:0  TX bytes:0
  port 2: a-br
    RX packets:20 errors:0 dropped:0 overruns:0 frame:0
    TX packets:30 errors:0 dropped:0 aborted:0 carrier:0
```

The `missed` counter is the number of packets that had to go to userspace to build a megaflow; the `hit` counter is the number served entirely from the datapath cache. As you repeat traffic on an established connection, misses stop and hits climb, because the megaflows above already cover the traffic. Note also that `port 2` here is `a-br`: the datapath numbers ports from 0, and `a-br` is datapath port 2 even though it is OpenFlow port 1. That is the same offset that made the earlier traces end in `Datapath actions: 2` and `3` rather than `1` and `2`.

---

## Experiment 11: watching the slow path in the debug log

Every capture so far read the switch's state after the fact: the flow counters, the connection table, the cached megaflows. None of them showed the one event where the work actually happens, the moment a packet that has no cache entry is handed up to userspace, run through the whole pipeline you wrote, and turned into a megaflow. Open vSwitch can show you that moment directly, in its debug log. This experiment turns it on and reads it, so that the abstract "slow path" from Lab 11 becomes a set of lines you can point at.

### Cisco framing

On an IOS box you have reached for `debug ip packet` when you needed to watch forwarding decisions as they happen. You also know its most important property, usually learned the hard way: it only shows process switched packets. A packet that hits the CEF fast path is forwarded by the optimized path and never reaches the route processor, so it never appears in your debug output. `debug ip packet` is a window onto the slow path only, and on a busy box most traffic is invisible to it.

Open vSwitch debug logging works the same way, for the same reason. A packet served by a kernel megaflow, the fast path you built in Experiment 10, is handled entirely in the kernel and produces no log line at all. Only a cache miss, the packet that gets punted up to `ovs-vswitchd` for a full pipeline evaluation, is logged. Keep that parallel in mind for the rest of the experiment: the OVS debug log is your `debug ip packet`, and it shows you upcalls, not fast path traffic.

### The logging model: modules, destinations, levels

OVS logging is controlled per module. Each subsystem of `ovs-vswitchd` is a separate log module with its own name and its own levels. Ask the running daemon to list them, filtered to the three that narrate the packet path:

```bash
$ sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
dpif               OFF        ERR       INFO
ofproto_dpif_upcall   OFF        ERR       INFO
ofproto_dpif_xlate   OFF        ERR       INFO
```

Each module has three independent destinations, shown in the three columns: `console` (the daemon's own terminal, normally off), `syslog` (the system log), and `file` (the vswitchd log file). Each destination carries its own level, and the levels run from quietest to loudest: `off`, `emer`, `err`, `warn`, `info`, `dbg`. The default for the file is `info`. That is exactly why the messages you want are hidden right now: they are emitted at `dbg`, which sits one step past `info`, so at the default level they are dropped before they are ever written.

The file these lines go to is the vswitchd log:

```bash
$ sudo ls -l /var/log/openvswitch/ovs-vswitchd.log
-rw-r----- 1 root root 820803 Jul 19 17:05 /var/log/openvswitch/ovs-vswitchd.log
```

It is owned by root and is not world readable, so every command that reads it below runs under `sudo`.

### Enabling debug on the pipeline modules

Resist the urge to raise everything to `dbg` with a bare `vlog/set dbg`. The revalidator (the background thread inside `ovs-vswitchd` that continuously re-checks the kernel's cached flows and ages out the stale ones, introduced in Lab 11) and the memory modules alone will bury the four lines you care about under thousands of lines a second. Raise exactly the three modules that tell the upcall story: `dpif`, the datapath interface, which prints each upcall it receives and each flow it installs into the kernel; `ofproto_dpif_upcall`, the upcall handler; and `ofproto_dpif_xlate`, the translator that runs the OpenFlow pipeline. The `:file:dbg` argument means "set only the file destination of this module to level dbg," leaving console and syslog alone.

```bash
$ sudo ovs-appctl vlog/set ofproto_dpif_upcall:file:dbg
$ sudo ovs-appctl vlog/set ofproto_dpif_xlate:file:dbg
$ sudo ovs-appctl vlog/set dpif:file:dbg
$ sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
dpif               OFF        ERR        DBG
ofproto_dpif_upcall   OFF        ERR        DBG
ofproto_dpif_xlate   OFF        ERR        DBG
```

The file column now reads `DBG` for all three modules.

Raising the level is necessary but not sufficient, and skipping the next step is the most common reason this experiment appears to fail. The `dpif` module sends all of its DBG output through a single shared rate limiter, and that output includes the routine port and statistics bookkeeping the revalidator threads emit several times a second. That steady background chatter draws from the same token bucket as the flow installs and upcall dumps you are trying to see, and it can empty the bucket before your packet ever arrives. When that happens the switch discards the very lines you want and writes a terse `Dropped N log messages in last M seconds ... due to excessive rate` in their place, so a correctly leveled capture can still come back empty. Turn the rate limiter off for the `dpif` module so that every install and every upcall is written no matter how much bookkeeping surrounds it:

```bash
$ sudo ovs-appctl vlog/disable-rate-limit dpif
```

The shared limiter and the exact source line that declares it are examined in the second of the three limits at the end of this experiment. For now it is enough to know that without this command the capture below is unreliable, and with it the four flow installs appear every single time.

### One ping, seen from the inside

The topology and the full firewall pipeline from Experiment 4 are still in place. Flush the connection table and the datapath cache so the next packet is guaranteed to miss the kernel and generate an upcall, record how many lines the log holds right now, then send a single ping from A to B.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack
$ sudo ovs-appctl dpctl/del-flows
$ before=$(sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}')
$ sudo ip netns exec ns-a ping -c1 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk -v n="$before" '{print $1 - n, "new lines"}'
59 new lines
```

One ping produced fifty-nine new log lines, and the exact count varies from run to run because it is dominated by the revalidator sweeps, port dumps, and statistics queries that run continuously in the background, which the rate limiter is no longer trimming now that you disabled it. Only four of those lines matter, each of which is the daemon writing one megaflow into the kernel. Pull just those with a filter on the `put[create]` operation:

```bash
$ sudo awk -v n="$before" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep "put\[create\]"
2026-07-19T17:49:53.992Z|00011|dpif(handler14)|DBG|system@ovs-system: put[create] ufid:8eb21fb5-b6d0-4a0d-8c31-82d57f1bd5c8 recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(zone=1),recirc(0xf)
2026-07-19T17:49:53.992Z|00006|dpif(handler15)|DBG|system@ovs-system: put[create] ufid:9cc7b159-b0b2-4ab6-950b-f013bfd14fc4 recirc_id(0xf),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(commit,zone=1),3
2026-07-19T17:49:53.992Z|00014|dpif(handler14)|DBG|system@ovs-system: put[create] ufid:7d62f8ec-41fd-4fc8-93a3-4c4c08d6ea3d recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:ct(zone=1),recirc(0x10)
2026-07-19T17:49:53.992Z|00009|dpif(handler15)|DBG|system@ovs-system: put[create] ufid:d2856817-65e5-4b48-ab2f-45b3977b1ed5 recirc_id(0x10),dp_hash(0/0),skb_priority(0/0),in_port(3),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:2
```

These four lines are the megaflows from Experiment 10 being born, one at a time, and they arrive in the exact order the packets forced them. Read them against the `ct_state` bit table from the top of the lab:

- Line one installs A's pre conntrack flow. Its match is `ct_state(0/0x20)`, untracked, in `in_port(2)` which is A's datapath port. Its action is `ct(zone=1),recirc(0xf)`. This is A's echo request arriving with no cache entry, so the daemon builds the flow that sends it through conntrack and resumes at continuation `0xf`.
- Line two installs A's post conntrack flow, at `recirc_id(0xf)`. Its match is `ct_state(0x21/0x23)`, which is `+trk+new`, and its action is `ct(commit,zone=1),3`: commit the connection and output to datapath port 3, which is B. This is the request coming back from the conntrack lookup as a new connection and being committed.
- Line three installs B's reply pre conntrack flow, at `in_port(3)`, again untracked, again sending the packet through conntrack, this time resuming at `0x10`.
- Line four installs B's reply post conntrack flow, at `recirc_id(0x10)`. Its match is `ct_state(0x2a/0x22)`. That value `0x2a` is `0x20 | 0x08 | 0x02`, which is `+trk+rpl+est`: tracked, reply direction, established. Its action is a bare `2`, output to A's port with no commit. This is exactly the reply you traced by hand in Experiment 8, now captured as a real kernel install, and the `+rpl` bit is present in it.

One new field appears in lines two and four that you did not see in Experiment 10, and it is worth a moment because it is easy to misread. The two post conntrack lines carry `ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0)`. This is the connection tuple that conntrack matched the packet against: the addresses, the protocol, and the transport ports of the flow the packet belongs to. It appears only in the post conntrack lines and never in the pre conntrack lines because before `ct()` runs the packet has not yet been looked up, so there is no connection tuple to name; only after the lookup does the packet carry the identity of the connection it matched. One label in it is a trap for anyone coming from a TCP or UDP world. The fields are called `tp_src` and `tp_dst`, the transport source and destination ports, but this is an ICMP packet, which has no ports. For ICMP, OVS reuses those two slots to carry the ICMP type and code instead: `tp_src=8` is not source port 8, it is ICMP type 8, the echo request, and `tp_dst=0` is ICMP code 0. So the same `ct_tuple4` field means "ports" for TCP and UDP but "type and code" for ICMP, and reading `tp_src=8` as a port number would be a mistake. You will see the genuine port meaning of these slots in Experiment 7's TCP entries, where `tp_src` really is an ephemeral client port.

The recirculation identifiers here are `0xf` and `0x10`, where Experiment 10 saw `0xc` and `0xd`. That difference is the point the whole lab has been making: the kernel allocates these numbers, they are not yours to choose, and they vary from run to run. What does not vary is the structure: one pre conntrack flow and one post conntrack flow per direction, split by `ct_state`.

Notice also that the four lines carry two different handler thread names, `handler14` and `handler15`, and that their per thread sequence numbers interleave. Upcalls are processed by a pool of handler threads in parallel, so the order of sequence numbers across threads is not meaningful. What matters is the causal order within a flow, which the `recirc_id` values make unambiguous.

One more line is worth seeing, because it answers a question Lab 11 raised: what happens to the very packet that missed? It is not dropped while the flow is built. The daemon executes the translated actions on it directly. Filter for the commit execution:

```bash
$ sudo awk -v n="$before" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep -A1 "execute ct(commit"
2026-07-19T17:49:53.992Z|00007|dpif(handler15)|DBG|system@ovs-system: execute ct(commit,zone=1),3 on packet icmp,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0 icmp_csum:142a
 with metadata skb_priority(0),skb_mark(0),ct_state(0x21),ct_zone(0x1),ct_tuple4(src=10.0.0.10,dst=10.0.0.20,proto=1,tp_src=8,tp_dst=0),in_port(2) mtu 0
```

The daemon both installed the megaflow for future packets and executed its actions, `ct(commit,zone=1),3`, on this exact packet. This is why the first packet of a connection is never lost: the slow path serves it and caches the answer in one pass, precisely as Lab 11 described.

To see the upcall itself, filter for the `miss upcall:` message, which prints the full flow key of the packet that could not be found in the cache. Show the first one:

```bash
$ sudo awk -v n="$before" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep -A2 "miss upcall" | head -3
2026-07-19T17:49:53.992Z|00003|dpif(handler14)|DBG|system@ovs-system: miss upcall:
recirc_id(0),dp_hash(0),skb_priority(0),in_port(2),skb_mark(0),ct_state(0),ct_zone(0),ct_mark(0),ct_label(0),eth(src=00:00:00:00:00:0a,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10,dst=10.0.0.20,proto=1,tos=0,ttl=64,frag=no),icmp(type=8,code=0)
icmp,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=64,nw_frag=no,icmp_type=8,icmp_code=0 icmp_csum:142a
```

This is the packet the kernel could not match, printed with its complete flow key on the second line and its parsed header on the third. It is A's echo request, `recirc_id(0)`, untracked, and it is what triggered the install in the first `put[create]` line above. That `miss upcall:` text is emitted by the `VLOG_DBG` call inside `dpif_print_packet()` in `lib/dpif.c`.

### Three honest limits

Debug logging is a real diagnostic aid for this series, but it is not a complete recorder, and using it well means knowing exactly what it cannot show.

First, cache hits are invisible, and you can prove it. The megaflows now exist, so repeat the traffic and count how many new upcall or install lines a fully cached flow produces. Warm the flows with a few pings, mark the log, then ping again.

```bash
$ sudo ip netns exec ns-a ping -c3 -W1 10.0.0.20 >/dev/null 2>&1
$ mark=$(sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}')
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20 >/dev/null 2>&1
$ sudo awk -v n="$mark" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep -Ec 'miss upcall|put\[create\]'
0
```

Zero. Two successful pings, and not a single new upcall or install line, because the kernel served every packet from the megaflows already in place. This is the CEF analogy made concrete: steady, established traffic is fast path traffic, and fast path traffic never reaches the debug log. It also means the debug log is the wrong tool for confirming that ongoing traffic is flowing; for that you read the flow counters or `dpctl/show -s`, as in the earlier experiments.

Second, even the upcalls you do see are rate limited, so under load the log is not a complete audit. The upcall print and the flow install messages share a single token bucket. It is the file-scope static variable `dpmsg_rl` in `lib/dpif.c`:

```c
static struct vlog_rate_limit dpmsg_rl = VLOG_RATE_LIMIT_INIT(600, 600);
```

and `dpif_print_packet()` in `lib/dpif.c` checks it with a `VLOG_DROP_DBG(&dpmsg_rl)` guard before printing. In the macro `VLOG_RATE_LIMIT_INIT(RATE, BURST)` the first number is the sustained rate and the second is the burst size, so this limiter permits a burst of 600 messages and 600 per second after that. The number that matters more than the value, though, is that there is only one bucket, and it is shared by every DBG message the `dpif` module emits, not just upcalls and installs. The routine `port_dump` and `get_stats` bookkeeping the revalidator runs several times a second draws from the same bucket. That is why the capture earlier in this experiment began by turning the limiter off with `vlog/disable-rate-limit dpif`: without that step the background bookkeeping can empty the bucket on its own, and when it does the switch prints a single line of the form `Dropped N log messages in last M seconds ... due to excessive rate` in place of the install and upcall lines it discarded, so a capture of a single ping can come back with all four of the lines you wanted missing. The same failure happens for a different reason on a box taking thousands of new connections a second: there the upcalls themselves overflow the bucket. In both cases the `Dropped` line is your warning that the log did not show you every upcall, and you must not read it as a complete audit.

Third, the kernel is a blind spot for conntrack state. Throughout this lab the connection tracking itself runs inside the Linux kernel's `nf_conntrack` module, not inside `ovs-vswitchd`. The debug log shows the OpenFlow action `ct(zone=1)` being composed and the megaflow being installed, but the internal TCP state transitions of a connection, `SYN_SENT` to `ESTABLISHED` to `TIME_WAIT`, never appear here. To watch those you read the connection table with `dpctl/dump-conntrack`, exactly as you did in Experiments 6 and 7. The division of labor is clean: the debug log narrates the switch's decisions, and the conntrack table narrates the connection's life.

### Turning it back off

vlog levels are runtime state. They are held in the daemon's memory and are not written to any configuration file, so a restart of `ovs-vswitchd` returns every module to its default of `file:info`. If you restart the daemon, for example to clear a wedged datapath, you must re-run the three `vlog/set` commands to get debug back. To lower a single module by hand without a restart, set its file level back to `info`:

```bash
$ sudo ovs-appctl vlog/set dpif:file:info
```

Leaving the three modules at `dbg` for the rest of this arc is harmless and useful, since Labs 19 through 21 all benefit from the same window onto the upcall path. The `vlog/disable-rate-limit dpif` setting is runtime state in exactly the same way, and it too is forgotten on a daemon restart. Just remember, after any daemon restart, to re-run both the three `vlog/set ...:file:dbg` commands and `vlog/disable-rate-limit dpif`.

---

## Teardown

Honor the single topology rule: fully dismantle this experiment before starting Lab 19. Kill any background listeners left over from Experiment 7, delete the bridge, and delete the namespaces.

```bash
$ sudo pkill -f "http.server 80"
$ sudo ovs-vsctl --if-exists del-br br-ct
$ sudo ip netns del ns-a
$ sudo ip netns del ns-b
$ sudo ip link del a-br 2>/dev/null
$ sudo ip link del b-br 2>/dev/null
```

Confirm the machine is clean again, matching the baseline you started from:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

Empty namespace list, a bare Open vSwitch record, and no openvswitch links. The board is clear for the next lab.

One point of hygiene specific to conntrack: the connection table is global to the datapath, not owned by the bridge you deleted. Entries in it age out on their own timeouts, but if you want a guaranteed clean slate for the next lab, run `sudo ovs-appctl dpctl/flush-conntrack` after teardown. This lab flushed the table at the start of each experiment for exactly that reason.

---

## What you built and why it matters

You built a stateful firewall out of four flow tables and one action, and you watched every part of its decision from live evidence.

The mechanism rests on the contrast stated at the top. A conntrack lookup, `ct()`, asks the connection table about a packet and attaches the answer as `ct_state` bits, changing nothing. A conntrack commit, `ct(commit)`, records a connection so that both of its directions become known. The firewall looks up every packet, commits only new connections that arrive from the permitted side, and then relies on the established state to wave through everything that belongs to a connection it already recorded. That is the whole of a reflexive ACL, rebuilt from primitives.

Along the way you saw three things that the rest of this arc depends on. First, `ct()` cannot complete in place; it freezes the packet and resumes the pipeline at a kernel assigned `recirc_id`, which is why conntrack and recirculation are inseparable. Second, the connection state drives the datapath cache to split one logical rule into separate megaflows for new and established traffic. Third, the connection table is global and partitioned by a zone number, which so far has always been 1.

You also added one instrument to your kit that the rest of the arc reuses: the debug log, enabled with `ovs-appctl vlog/set ...:file:dbg`, which lets you watch the slow path upcalls and megaflow installs directly. Like `debug ip packet` on a Cisco box, it stays silent for fast path traffic, it is rate limited under load, and it never shows the kernel's own conntrack state, so it complements rather than replaces `ofproto/trace`, `dpctl/dump-flows`, and `dpctl/dump-conntrack`.

That zone number is the hinge into Lab 19. In a cloud, many tenants run the same addresses, and one host may enforce policy for several of them at once. A single global connection table would confuse their identical flows. The zone is how conntrack keeps them apart, and metadata and registers are how the pipeline decides which zone a packet belongs to. Lab 19 builds exactly that: the same firewall, but multiplied across zones that isolate identical traffic, which is the real reason cloud platforms lean on conntrack the way they do.
