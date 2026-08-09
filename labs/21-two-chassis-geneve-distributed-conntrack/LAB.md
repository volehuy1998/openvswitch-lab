# Lab 21: Two chassis, a Geneve tunnel, and a distributed stateful firewall

This is the capstone of the connection tracking arc. In Labs 18, 19, and 20 you built a stateful firewall by hand, learned that conntrack zones partition the connection table, and watched recirculation split one connection into separate datapath megaflows. Every one of those labs ran on a single machine with a single bridge. This lab takes the same hand written pipeline and stretches it across two real hosts joined by a Geneve tunnel, which is exactly the shape a cloud network platform such as OVN runs in production.

By the end you will have two physical machines, each carrying one tenant virtual machine in a namespace, joined by an encapsulated overlay. Host A's virtual machine may open connections to host B's, B's replies come back automatically, and B may not open anything toward A. That is the same stateful behavior as Lab 18, but now the connection is tracked independently on each host, in its own conntrack zone, and the tenant traffic crosses the wire wrapped in a Geneve header. You will prove every part of it from live captures: the encapsulated frame on the underlay, the two conntrack tables on the two hosts, the datapath megaflows that push and pop the tunnel, and the debug log on both machines.

This lab also folds in and replaces an earlier design document that walked five OVN Security Group scenarios on paper. Everything that document asserted with illustrative numbers, this lab now shows with captured numbers from real hosts.

Everything below is a live capture taken on two machines running Open vSwitch 2.17.9 built from source.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

---

## Cisco framing before any OVS detail

Two ideas from your Cisco background carry almost the entire weight of this lab: the overlay versus underlay split, and the distributed firewall.

The overlay and underlay split you already know from GRE, DMVPN, and MPLS L3VPN. When you build a GRE tunnel between two routers, the tunnel is a point to point association between two routable IP addresses. The traffic riding inside the tunnel, the customer's packets, is the overlay. The network that carries the encapsulated tunnel packets from one endpoint to the other is the underlay. The tunnel does not care what the underlay is. It does a route lookup for the tunnel destination, wraps the customer packet in an outer header, and sends it. The two endpoints could be across a continent or in the same rack. Geneve, which stands for Generic Network Virtualization Encapsulation, is the same idea with a different encapsulation. It wraps the inner Ethernet frame in an outer UDP packet on destination port 6081, and it carries a 24 bit virtual network identifier, the VNI, so that one tunnel can carry many isolated overlays. The word encapsulation, often shortened to encap, just means wrapping the original frame inside an outer header for transport; the reverse, stripping that outer header back off at the far end, is decapsulation, or decap. In OVS the VNI is called the tunnel key, and you will see the very same value under three different names as it travels: `key=42` when you configure the port, `vni 0x2a` on the wire in a packet capture, and `tun_id=0x2a` inside the switch's own datapath actions. They are all the number 42.

The distributed firewall is the second idea. On a Cisco campus you might place an ASA at each site, and each ASA independently enforces the security policy for the hosts behind it. A connection that crosses two sites is inspected twice, once by each firewall, and each firewall keeps its own state table entry for that connection. A cloud platform does exactly this, except the firewall is not a separate appliance. It is the conntrack engine on each hypervisor, enforcing the security group of the virtual machine that hypervisor happens to host. A connection between two virtual machines on two hypervisors is tracked twice, once in a zone on each host. This lab builds precisely that: two hosts, each running the conntrack firewall for its own local virtual machine, in its own zone.

Two words from that paragraph need pinning down, because both mean something different here than a Cisco engineer expects. First, chassis. In cloud networking a chassis is not a hardware switch enclosure like a Catalyst 6500; it is simply one machine that runs the virtual switch, that is, one hypervisor host. This lab has two chassis because it has two physical hosts, each running its own copy of Open vSwitch. When you read "Chassis A," read "host A." Second, Security Group. A Security Group is a per virtual machine stateful firewall policy: a small list of permit rules bound to one VM's port, default deny for everything else, with return traffic allowed automatically because it is stateful. It is the cloud equivalent of an ACL or an ASA rule set attached to a single interface, except it follows the virtual machine and is enforced on whichever host that VM runs on. When this lab says host B opens inbound TCP port 80, that is B's Security Group in action; when it says B may not initiate toward A, that is A's Security Group refusing an unsolicited inbound connection.

One more mapping ties the conntrack zone to something you know. A zone is to the connection table what a VRF is to the routing table: a name that keeps two otherwise identical entries from colliding in one shared instance. Lab 19 established this on one host with two zones. Here the two zones live on two different hosts, which is the natural place for them.

---

## What OVN does, and what you are about to do by hand

The design document this lab replaces described an OpenStack deployment using OVN. It is worth stating clearly what OVN automates, because this lab does all of it by hand, and doing it by hand is the only way to understand what OVN generates for you.

In an OVN deployment, a control plane process called `ovn-northd` compiles the tenant's Security Groups into logical flows, and a per host agent called `ovn-controller` compiles those logical flows into the OpenFlow rules that this lab writes directly. OVN assigns each logical switch a datapath key, carries it in the OpenFlow `metadata` field, and uses that same value as the Geneve VNI on the wire. It assigns each virtual machine port a key carried in registers `reg14` and `reg15`. It allocates a conntrack zone per virtual machine per host. When a packet crosses the tunnel, the receiving host reads the tunnel metadata and resumes the logical pipeline rather than starting over.

You are going to write the OpenFlow rules that `ovn-controller` would have written, pick the register values it would have picked, choose the zone numbers, and configure the Geneve tunnel. The whole point is that after this lab, when you read the flows OVN installs on a real `br-int`, you will recognize every construct, because you built each one yourself.

One simplification is worth flagging so it does not confuse you when you read the captures. OVN carries the logical datapath identity in the OpenFlow `metadata` field and separately sets the Geneve VNI. This lab collapses that: it carries the tenant identity only as the Geneve tunnel key (VNI 42), and it does not use the `metadata` field at all. You practised the `metadata` field on its own in Lab 19, so there is no need to repeat it here, and leaving it out keeps the pipeline shorter. If you go looking for `metadata` in this lab's flow dumps, you will not find it, and that is deliberate; the tenant identifier lives in the tunnel key instead.

The concrete values used throughout this lab are chosen to match the design document so the mapping is exact:

```text
Overlay tenant subnet   10.0.0.0/24
VM-A (client)           10.0.0.10   MAC 00:00:00:00:00:0a   on Chassis A, conntrack zone 1001
VM-B (web server)       10.0.0.20   MAC 00:00:00:00:00:0b   on Chassis B, conntrack zone 2001
Geneve VNI (tunnel key) 42 (0x2a)   the design document's Datapath_Binding.tunnel_key
Underlay (ens36)        Chassis A 10.99.99.250, Chassis B 10.99.99.249
Management (ens33)      Chassis A 192.168.1.250, Chassis B 192.168.1.249 (SSH only, never in the datapath)
```

The register that carries which side a packet arrived from, exactly as in Lab 19, is `reg14`: value 1 for a packet that arrived from the local virtual machine, value 2 for a packet that arrived from the tunnel. That single register is what lets the policy tables tell a locally originated connection from one that came in over the overlay.

---

## Topology

Two hosts, each with one bridge named `br-int`, each carrying one tenant namespace on the shared overlay subnet, joined by a Geneve tunnel that rides the `ens36` underlay. Management traffic, including the SSH used to drive Chassis A, travels a separate interface, `ens33`, and never touches the datapath.

```topology
  Chassis A  (host 10.99.99.250, hostname lab-openvswitch)        Chassis B  (host 10.99.99.249, hostname lab-openvswitch2)
  ====================================================            ====================================================

    ns-a                 bridge: br-int                              bridge: br-int                  ns-b
  +---------+       +------------------------+                    +------------------------+       +---------+
  | a-ns    |=======| a-br (ofport 1)        |                    |     (ofport 1)  b-br   |=======| b-ns    |
  |10.0.0.10|       |   [dp port 2]          |                    |          [dp port 2]   |       |10.0.0.20|
  |MAC ..0a |       |                        |                    |                        |       |MAC ..0b |
  +---------+       |  gnv0 (ofport 10)      |                    |  gnv0 (ofport 10)      |       +---------+
   zone 1001        |   [dp port 3]          |                    |   [dp port 3]          |        zone 2001
                    |  type: geneve          |                    |  type: geneve          |
                    |  key=42                |                    |  key=42                |
                    |  remote=10.99.99.249   |                    |  remote=10.99.99.250   |
                    +-----------+------------+                    +-----------+------------+
                                | ens36                                ens36  |
                          10.99.99.250/24  <==== Geneve, UDP 6081, VNI 0x2a ====>  10.99.99.249/24
                                          underlay network 10.99.99.0/24

  Overlay tenant subnet 10.0.0.0/24. Management (ens33 192.168.1.0/24) carries SSH only and is not shown in the datapath.

  Policy goal: VM-A (client) may open connections to VM-B. VM-B's replies are allowed back automatically.
               VM-B (web server) permits inbound TCP 80 and ICMP. VM-B may NOT open unsolicited connections to VM-A.
```

The datapath port numbers in brackets are the kernel's internal numbering, which starts at zero for the datapath and so does not line up with the OpenFlow `ofport` values. The local virtual machine port is OpenFlow port 1 but datapath port 2, and the Geneve port is OpenFlow port 10 but datapath port 3. This is the same offset you saw in Labs 18 through 20, and it is why the traces below end in `Datapath actions: 2` and `3` rather than `1` and `10`.

---

## Baseline evidence

Before building anything, prove both machines are empty. Run the three baseline commands on each host. Because Chassis A is reached over SSH on the management network, its commands are shown as they were run through that channel; the outputs are the real outputs from the remote daemon.

Chassis A (10.99.99.250):

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

Chassis B (10.99.99.249):

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

On both hosts the namespace list is empty, `ovs-vsctl show` prints only the bare Open vSwitch record with its own system UUID and no bridges, and there are no openvswitch link devices. The two system UUIDs differ because these are two separate machines, each with its own Open vSwitch database. Both hosts run Open vSwitch 2.17.9 built from source, not the distribution package.

Confirm the underlay before you rely on it. The tunnel will ride `ens36`, so that interface must carry traffic between the two hosts, and the Geneve kernel module must be present.

Chassis A:

```bash
$ ip -brief addr show ens36
ens36            UP             10.99.99.250/24 fe80::20c:29ff:fe9d:fe1f/64
$ ip -brief addr show ens33
ens33            UP             192.168.1.250/24 fe80::20c:29ff:fe9d:fe15/64
$ ping -c2 -W1 -I ens36 10.99.99.249
PING 10.99.99.249 (10.99.99.249) from 10.99.99.250 ens36: 56(84) bytes of data.
64 bytes from 10.99.99.249: icmp_seq=1 ttl=64 time=0.276 ms
64 bytes from 10.99.99.249: icmp_seq=2 ttl=64 time=0.369 ms

--- 10.99.99.249 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1019ms
rtt min/avg/max/mdev = 0.276/0.322/0.369/0.046 ms
```

Chassis B:

```bash
$ ip -brief addr show ens36
ens36            UP             10.99.99.249/24 fe80::20c:29ff:fea8:409b/64
$ ip -brief addr show ens33
ens33            UP             192.168.1.249/24 fe80::20c:29ff:fea8:4091/64
$ ping -c2 -W1 -I ens36 10.99.99.250
PING 10.99.99.250 (10.99.99.250) from 10.99.99.249 ens36: 56(84) bytes of data.
64 bytes from 10.99.99.250: icmp_seq=1 ttl=64 time=0.324 ms
64 bytes from 10.99.99.250: icmp_seq=2 ttl=64 time=0.328 ms

--- 10.99.99.250 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1016ms
rtt min/avg/max/mdev = 0.324/0.326/0.328/0.002 ms
```

The two hosts reach each other over `ens36` at roughly a third of a millisecond, which is the underlay the tunnel will use. Confirm the Geneve kernel driver is available on each host. Because that module loads on demand when the first tunnel port is created, check its availability with `modinfo`, which reports the driver on disk regardless of whether anything has loaded it yet.

Chassis A:

```bash
$ modinfo -F filename geneve
/lib/modules/5.15.0-181-generic/kernel/drivers/net/geneve.ko
```

Chassis B:

```bash
$ modinfo -F filename geneve
/lib/modules/5.15.0-185-generic/kernel/drivers/net/geneve.ko
```

The Geneve driver is present on both hosts, at slightly different kernel patch levels, which does not matter for this lab. The `openvswitch` and `nf_conntrack` modules are already loaded because the daemon is running and the earlier labs exercised conntrack. Confirm that on Chassis B with `lsmod`, filtered to the modules this lab depends on:

```bash
$ lsmod | grep -E 'geneve|openvswitch|nf_conntrack|nf_nat'
geneve                 45056  0
ip6_udp_tunnel         16384  1 geneve
udp_tunnel             20480  1 geneve
nf_conntrack_netlink    49152  0
nfnetlink              20480  3 nfnetlink_cttimeout,nf_conntrack_netlink
openvswitch           176128  4
nsh                    16384  1 openvswitch
nf_conncount           24576  1 openvswitch
nf_nat                 49152  1 openvswitch
nf_conntrack          172032  5 nf_nat,nfnetlink_cttimeout,openvswitch,nf_conntrack_netlink,nf_conncount
nf_defrag_ipv6         24576  2 nf_conntrack,openvswitch
nf_defrag_ipv4         16384  1 nf_conntrack
libcrc32c              16384  5 nf_conntrack,nf_nat,openvswitch,btrfs,raid456
```

The `openvswitch` module is loaded and the `nf_conntrack` module sits underneath it, which is the connection tracking engine this whole arc has been driving. The `geneve` line reads `0` in its last column, meaning zero tunnels are using it yet; it will still be zero until you create the first Geneve port later in this lab. The machine is ready.

The one operational note that matters for this lab: SSH to Chassis A runs on the management interface `ens33` (192.168.1.250), deliberately kept off the tunnel underlay `ens36`. If the control channel and the tunnel shared one wire, a mistake in the overlay pipeline could sever the very connection used to fix it. Keeping management and tunnel on separate interfaces is the same discipline as keeping an out of band management VLAN on a physical switch.

---

## Build the topology

The build is symmetric. Each host gets a bridge, one namespace holding its tenant virtual machine, IPv6 disabled inside the namespace, a static ARP entry so no ARP frames enter the pipeline, and a Geneve port pointing at the other host's underlay address. The two Geneve ports are mirror images: each names the other host as its remote, and both carry the same key, 42.

The reason IPv6 is disabled and ARP is static is the same as in the earlier labs. A namespace with an IPv6 interface emits multicast listener frames that clutter every flow dump, and address resolution traffic is not the subject here. With static neighbors and no IPv6, every frame the bridge sees is an IPv4 packet, and the pipeline can be written purely in terms of the IP and conntrack story.

Build Chassis A (10.99.99.250):

```bash
$ sudo ovs-vsctl add-br br-int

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

$ sudo ovs-vsctl add-port br-int gnv0 \
      -- set interface gnv0 type=geneve options:remote_ip=10.99.99.249 options:key=42 ofport_request=10

$ sudo ip netns exec ns-a ip neigh replace 10.0.0.20 lladdr 00:00:00:00:00:0b dev a-ns
```

Build Chassis B (10.99.99.249), the mirror image, with its Geneve port pointing back at Chassis A:

```bash
$ sudo ovs-vsctl add-br br-int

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

$ sudo ovs-vsctl add-port br-int gnv0 \
      -- set interface gnv0 type=geneve options:remote_ip=10.99.99.250 options:key=42 ofport_request=10

$ sudo ip netns exec ns-b ip neigh replace 10.0.0.10 lladdr 00:00:00:00:00:0a dev b-ns
```

Confirm the result on Chassis A:

```bash
$ sudo ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    Bridge br-int
        Port br-int
            Interface br-int
                type: internal
        Port gnv0
            Interface gnv0
                type: geneve
                options: {key="42", remote_ip="10.99.99.249"}
        Port a-br
            Interface a-br
    ovs_version: "2.17.9"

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
a-ns@if6         UP             10.0.0.10/24

$ sudo ip netns exec ns-a ip neigh show
10.0.0.20 dev a-ns lladdr 00:00:00:00:00:0b PERMANENT
```

And on Chassis B:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    Bridge br-int
        Port b-br
            Interface b-br
        Port br-int
            Interface br-int
                type: internal
        Port gnv0
            Interface gnv0
                type: geneve
                options: {key="42", remote_ip="10.99.99.250"}
    ovs_version: "2.17.9"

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
b-ns@if44        UP             10.0.0.20/24

$ sudo ip netns exec ns-b ip neigh show
10.0.0.10 dev b-ns lladdr 00:00:00:00:00:0a PERMANENT
```

Each bridge has its local tenant port at `ofport` 1 and its Geneve port at `ofport` 10, the Geneve options name the correct remote and the shared key 42, and each namespace holds its single overlay address with a static neighbor entry for the other virtual machine. The overlay MACs are fixed, so the pipeline can forward on destination MAC without ever resolving an address.

---

## Enable the debug lens on both hosts

This lab, like the previous three, uses the Open vSwitch debug log as a diagnostic lens. Enable the three pipeline modules to log at the file level on both hosts, and disable the shared rate limiter on the `dpif` module. The rate limiter step is the one discovered in Lab 18: without it, the routine revalidator bookkeeping shares one token bucket with the flow install messages and can suppress exactly the lines you want to see.

Run on both Chassis A and Chassis B:

```bash
$ sudo ovs-appctl vlog/set ofproto_dpif_upcall:file:dbg
$ sudo ovs-appctl vlog/set ofproto_dpif_xlate:file:dbg
$ sudo ovs-appctl vlog/set dpif:file:dbg
$ sudo ovs-appctl vlog/disable-rate-limit dpif
$ sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
dpif               OFF        ERR        DBG
ofproto_dpif_upcall   OFF        ERR        DBG
ofproto_dpif_xlate   OFF        ERR        DBG
```

Remember from Lab 18 that these levels are runtime state held in the daemon's memory. A restart of `ovs-vswitchd` returns every module to `file:info`, so after any daemon restart on either host you must re-run these commands to get the debug lens back.

---

## Experiment 1: prove the tunnel carries the overlay on the wire

Before layering any policy on the tunnel, prove that it actually encapsulates. Install the smallest possible cross connect on each bridge, one that simply forwards the local virtual machine's traffic to the tunnel and the tunnel's traffic to the local virtual machine, with no conntrack at all. Then ping across it while capturing the underlay with `tcpdump`, and confirm a genuine Geneve frame appears.

On Chassis A, a minimal cross connect (local port 1 to tunnel port 10, and back):

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flow br-int "priority=100,in_port=1,actions=output:10"
$ sudo ovs-ofctl add-flow br-int "priority=100,in_port=10,actions=output:1"
```

The mirror on Chassis B:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flow br-int "priority=100,in_port=1,actions=output:10"
$ sudo ovs-ofctl add-flow br-int "priority=100,in_port=10,actions=output:1"
```

Now, on Chassis A, start a capture on the underlay interface filtered to the Geneve UDP port, and send two pings from VM-A to VM-B:

```bash
$ sudo timeout 8 tcpdump -nn -v -i ens36 udp port 6081 -c 4 &
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
```

The ping succeeds, and the capture shows the encapsulated frames:

```bash
00:00:26.917758 IP (tos 0x0, ttl 64, id 18150, offset 0, flags [DF], proto UDP (17), length 134)
    10.99.99.250.13584 > 10.99.99.249.6081: Geneve, Flags [none], vni 0x2a
	IP (tos 0x0, ttl 64, id 57224, offset 0, flags [DF], proto ICMP (1), length 84)
    10.0.0.10 > 10.0.0.20: ICMP echo request, id 11096, seq 1, length 64
00:00:26.918926 IP (tos 0x0, ttl 64, id 24781, offset 0, flags [DF], proto UDP (17), length 134)
    10.99.99.249.5294 > 10.99.99.250.6081: Geneve, Flags [none], vni 0x2a
	IP (tos 0x0, ttl 64, id 37184, offset 0, flags [none], proto ICMP (1), length 84)
    10.0.0.20 > 10.0.0.10: ICMP echo reply, id 11096, seq 1, length 64
00:00:27.919663 IP (tos 0x0, ttl 64, id 18364, offset 0, flags [DF], proto UDP (17), length 134)
    10.99.99.250.13584 > 10.99.99.249.6081: Geneve, Flags [none], vni 0x2a
	IP (tos 0x0, ttl 64, id 57238, offset 0, flags [DF], proto ICMP (1), length 84)
    10.0.0.10 > 10.0.0.20: ICMP echo request, id 11096, seq 2, length 64
00:00:27.920524 IP (tos 0x0, ttl 64, id 24977, offset 0, flags [DF], proto UDP (17), length 134)
    10.99.99.249.5294 > 10.99.99.250.6081: Geneve, Flags [none], vni 0x2a
	IP (tos 0x0, ttl 64, id 37321, offset 0, flags [none], proto ICMP (1), length 84)
    10.0.0.20 > 10.0.0.10: ICMP echo reply, id 11096, seq 2, length 64
```

Read one frame carefully, because it is the whole point of the experiment. The outer packet is a UDP datagram from `10.99.99.250` (Chassis A's underlay address) to `10.99.99.249:6081` (Chassis B's underlay address on the Geneve port). Its payload is announced as `Geneve, Flags [none], vni 0x2a`: the tunnel key 42 you configured, written in hexadecimal. Inside that Geneve header sits the original inner IP packet, `10.0.0.10 > 10.0.0.20`, an ICMP echo request. The overlay packet has been wrapped whole inside an underlay packet.

The outer frame is 134 bytes where the inner packet is 84, a 50 byte encapsulation overhead: 14 bytes of outer Ethernet are not counted in the IP length, so the 50 bytes are 20 bytes of outer IP, 8 of UDP, 8 of the Geneve base header, and the 14 byte inner Ethernet header that Geneve carries because it is an Ethernet in IP tunnel. This overhead is why tunneled networks need a larger underlay MTU or a smaller overlay MTU; it is the same tax GRE and VXLAN charge.

The Geneve default port 6081 is not arbitrary. It is defined by the `GENEVE_DST_PORT` macro in `lib/netdev-vport.c`:

```c
#define GENEVE_DST_PORT 6081
```

The tunnel works and carries the overlay. From here on, every experiment layers real policy on top of this proven transport.

---

## Experiment 2: the distributed dual-zone pipeline

Now replace the naive cross connect with the real firewall. The design is the Lab 18 stateful pipeline, split across two hosts, with each host tracking connections in its own zone. Each host runs four logical stages: table 0 records which side a packet came from into `reg14`, table 10 runs the conntrack lookup in the host's zone, table 20 is the policy, and table 30 does the final forwarding by destination MAC.

Because this is the capstone, it uses four notations from earlier labs at once, and it is worth gathering them in one place before you read the rules, so no single line is a puzzle. First, `load:0x1->NXM_NX_REG14[]` writes the value `1` into register 14. `reg14` is the friendly name of that register, one of sixteen scratch-pad fields that ride along with a packet; `NXM_NX_REG14` is its formal OpenFlow field name, which is the spelling a `load` action requires, and the empty brackets `[]` mean "the whole field." So `load:0x1->NXM_NX_REG14[]` and the phrase "load 1 into reg14" describe the same action. Second, `resubmit(,10)` sends the packet to table 10 to keep matching and then returns, the pipeline's function call from Lab 17. Third, `ct(table=20,zone=1001)` runs the conntrack lookup and resumes the pipeline at table 20, and `ct(commit,zone=1001)` records the connection, both from Lab 18. Fourth, the `ct_state` tokens: `+trk` means the packet has been through `ct()` and its state bits are valid, `-trk` means it has not; `+new` is the first packet of a connection conntrack has not seen before; `+est` is a packet of a connection conntrack already knows; `+inv` is a packet conntrack could not place; and `+rpl`, which appears later, marks a packet travelling in the reply direction. A leading `+` means "this bit must be set" and a leading `-` means "this bit must be clear," so `ct_state=+new+trk` matches a tracked, new packet and `ct_state=-trk` matches an untracked one. Lab 18 develops every one of these from first principles; this recap is only so the pipeline below reads without a detour.

The asymmetry between the two hosts is the entire security policy. Chassis A hosts the client, VM-A, so its policy permits VM-A to open connections outbound and lets replies back, but opens nothing inbound. Chassis B hosts the web server, VM-B, so its policy additionally opens the specific inbound services the server offers, TCP port 80 and ICMP, to traffic arriving from the tunnel.

Install the Chassis A pipeline, zone 1001:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)
table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1001)
table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=1001),resubmit(,30)
table=20,priority=100,ip,ct_state=+inv+trk actions=drop
table=20,priority=10,ip actions=drop
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
EOF
```

Read the Chassis A flows back:

```bash
$ sudo ovs-ofctl dump-flows br-int
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)
 cookie=0x0, duration=0.007s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=10 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)
 cookie=0x0, duration=0.007s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=1001)
 cookie=0x0, duration=0.007s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=0.007s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=1001),resubmit(,30)
 cookie=0x0, duration=0.007s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=0.007s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
 cookie=0x0, duration=0.006s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:10
 cookie=0x0, duration=0.006s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1
```

Install the Chassis B pipeline, zone 2001, which adds the two inbound-service rules:

```bash
$ sudo ovs-ofctl del-flows br-int
$ sudo ovs-ofctl add-flows br-int - <<'EOF'
table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)
table=0,priority=100,ip,in_port=10 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)
table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=2001)
table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)
table=20,priority=116,tcp,ct_state=+new+trk,reg14=0x2,tcp_dst=80 actions=ct(commit,zone=2001),resubmit(,30)
table=20,priority=115,icmp,ct_state=+new+trk,reg14=0x2 actions=ct(commit,zone=2001),resubmit(,30)
table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=2001),resubmit(,30)
table=20,priority=100,ip,ct_state=+inv+trk actions=drop
table=20,priority=10,ip actions=drop
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:1
table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:10
EOF
```

Read the Chassis B flows back:

```bash
$ sudo ovs-ofctl dump-flows br-int
NXST_FLOW reply (xid=0x4):
 cookie=0x0, duration=0.009s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)
 cookie=0x0, duration=0.009s, table=0, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,in_port=10 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)
 cookie=0x0, duration=0.008s, table=10, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=-trk,ip actions=ct(table=20,zone=2001)
 cookie=0x0, duration=0.008s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=120,ct_state=+est+trk,ip actions=resubmit(,30)
 cookie=0x0, duration=0.008s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=116,ct_state=+new+trk,tcp,reg14=0x2,tp_dst=80 actions=ct(commit,zone=2001),resubmit(,30)
 cookie=0x0, duration=0.008s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=115,ct_state=+new+trk,icmp,reg14=0x2 actions=ct(commit,zone=2001),resubmit(,30)
 cookie=0x0, duration=0.008s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=110,ct_state=+new+trk,ip,reg14=0x1 actions=ct(commit,zone=2001),resubmit(,30)
 cookie=0x0, duration=0.008s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=100,ct_state=+inv+trk,ip actions=drop
 cookie=0x0, duration=0.008s, table=20, n_packets=0, n_bytes=0, idle_age=0, priority=10,ip actions=drop
 cookie=0x0, duration=0.008s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:1
 cookie=0x0, duration=0.008s, table=30, n_packets=0, n_bytes=0, idle_age=0, priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:10
```

One small thing in the readback can look like a typo but is not. You typed the web-server rule with `tcp_dst=80`, and the dump prints it back as `tp_dst=80`. OVS accepts several friendly spellings for the transport destination port on input (`tcp_dst`, `udp_dst`) and normalizes them all to the generic `tp_dst` (transport port, destination) when it stores and displays the rule. It is the same field under a canonical name, not a changed rule.

Compare the two policy tables side by side, because their difference is the security policy expressed in flows.

Both hosts share three rules in table 20. Priority 120 allows any packet that conntrack already knows, `+est+trk`, regardless of direction; this is the rule that carries replies. Priority 110 commits and allows a brand new connection that arrived from the local virtual machine, `+new+trk,reg14=0x1`; this lets each host's own virtual machine originate outbound. Priority 100 drops invalid packets, and priority 10 drops everything else.

Chassis B has two extra rules that Chassis A does not, at priorities 116 and 115. These open inbound services from the tunnel side, `reg14=0x2`: priority 116 commits a new TCP connection whose destination port is 80, and priority 115 commits a new ICMP flow. These two rules are the web server's security group. They are the only reason a connection that VM-A opens can be committed at Chassis B and thus delivered to VM-B. Chassis A has no such inbound-opening rules, which is precisely why VM-B cannot open a connection to VM-A: when B's unsolicited packet reaches Chassis A over the tunnel it arrives as `reg14=0x2,+new`, and there is no rule at Chassis A that commits a new connection from the tunnel, so it falls to the default drop.

The firewall is not written as a set of denies. It is written as a small set of permits, and everything not permitted falls to the default drop. The absence of an inbound-open rule on Chassis A is the wall that protects VM-A.

One more difference between the two hosts is easy to misread, so name it directly: table 30, the final forwarding table, looks like it has the same two rules on both hosts but sends them to opposite ports. On Chassis A, the rule for `dl_dst=00:00:00:00:00:0b` (VM-B's MAC) outputs to port 10, the tunnel, while the rule for `dl_dst=00:00:00:00:00:0a` (VM-A's MAC) outputs to port 1, the local VM. On Chassis B the two are flipped: VM-B's MAC goes to port 1 and VM-A's MAC goes to port 10. This is not a mistake, it is the whole point of a distributed switch. Each host forwards a packet destined for its own local VM straight to the local port, and a packet destined for the remote VM out the tunnel toward the other host. VM-B is local on Chassis B and remote on Chassis A, so its MAC forwards to the local port on B and to the tunnel on A, and VM-A's MAC does the mirror. Table 30 is simply each host answering the question "is this destination mine, or does it live across the tunnel?" and the two hosts answer it oppositely because the two VMs live on opposite hosts.

---

## Experiment 3: the decisive ICMP test, tracked in both zones

This is the experiment the whole lab was built for. Flush the connection table on both hosts, then ping from VM-A to VM-B, which should succeed, and from VM-B to VM-A, which should fail. Then read each host's conntrack table in its own zone.

Flush both hosts and run the two pings:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack        # on both Chassis A and Chassis B

# From Chassis A:
$ sudo ip netns exec ns-a ping -c2 -W1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=1.43 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=1.02 ms

--- 10.0.0.20 ping statistics ---
2 packets transmitted, 2 received, 0% packet loss, time 1002ms
rtt min/avg/max/mdev = 1.018/1.225/1.433/0.207 ms

# From Chassis B:
$ sudo ip netns exec ns-b ping -c2 -W1 10.0.0.10
PING 10.0.0.10 (10.0.0.10) 56(84) bytes of data.

--- 10.0.0.10 ping statistics ---
2 packets transmitted, 0 received, 100% packet loss, time 1021ms
```

VM-A reaches VM-B with zero loss; VM-B cannot reach VM-A at all. That is the distributed stateful firewall working across two hosts. Now read each host's conntrack table, filtered to its own zone:

```bash
# Chassis A, zone 1001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep "zone=1001"
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=9668,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=9668,type=0,code=0),zone=1001

# Chassis B, zone 2001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep "zone=2001"
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=9668,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=9668,type=0,code=0),zone=2001
icmp,orig=(src=10.0.0.20,dst=10.0.0.10,id=52829,type=8,code=0),reply=(src=10.0.0.10,dst=10.0.0.20,id=52829,type=0,code=0),zone=2001
```

Study the two tables. This is the single most important result in the lab.

Chassis A's zone 1001 holds exactly one entry: the connection VM-A opened to VM-B, ICMP identifier 9668. Chassis A committed this connection because the echo request arrived from its local virtual machine, `reg14=0x1`.

Chassis B's zone 2001 holds two entries. The first is the very same connection VM-A opened, ICMP identifier 9668, with an identical original and reply tuple. This is the crux: one end to end connection has a separate conntrack entry on each host, in each host's own zone. Chassis B committed it because the request arrived from the tunnel and matched the priority 115 inbound-ICMP rule. The two hosts track the same connection independently, exactly as two Cisco firewalls at two sites would each keep their own state entry for a connection crossing both.

The second entry in zone 2001, ICMP identifier 52829, is VM-B's own failed ping toward VM-A. Look at where it lives and where it does not. VM-B's outbound echo request was committed at Chassis B, because Chassis B's priority 110 rule allows its own virtual machine to originate outbound. But that packet, once it crossed the tunnel to Chassis A, was dropped: there is no matching entry for it in zone 1001 on Chassis A, and Chassis A never committed it, because Chassis A opens nothing inbound. VM-B's connection got out of its own host but died at the destination's host. The drop happened at VM-A's chassis, in VM-A's zone, which is exactly where VM-A's security policy is enforced.

This is the distributed nature of the firewall made concrete. Each host enforces the ingress policy of its own virtual machine. A connection is only end to end permitted if both the originating host's egress policy and the destination host's ingress policy allow it.

---

## Experiment 4: the same firewall over TCP, the web service

ICMP made the zones easy to read. Now prove the firewall is protocol general and that the port specific rule works, using a real TCP web service. Start an HTTP server inside VM-B and fetch a page from VM-A across the tunnel.

On Chassis B, start the server bound to VM-B's overlay address:

```bash
$ sudo ip netns exec ns-b bash -c 'printf "hello from vm-b over geneve\n" > /tmp/index.html'
$ sudo ip netns exec ns-b python3 -m http.server 80 --bind 10.0.0.20 --directory /tmp >/tmp/lab21-httpd.log 2>&1 &
$ sudo ip netns exec ns-b ss -ltnp
State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
LISTEN 0      5          10.0.0.20:80        0.0.0.0:*     users:(("python3",pid=486438,fd=3))
```

Flush conntrack on both hosts, then fetch the page from VM-A:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack        # on both hosts

# From Chassis A:
$ sudo ip netns exec ns-a curl -s --max-time 5 http://10.0.0.20:80/index.html
hello from vm-b over geneve
```

The fetch succeeds. The full three way handshake, the request, and the response all crossed the Geneve tunnel, and not one of them needed a rule that names VM-B as an initiator. Look at the TCP entry on each host:

```bash
# Chassis A, zone 1001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep tcp | grep "zone=1001"
tcp,orig=(src=10.0.0.10,dst=10.0.0.20,sport=44664,dport=80),reply=(src=10.0.0.20,dst=10.0.0.10,sport=80,dport=44664),zone=1001,protoinfo=(state=TIME_WAIT)

# Chassis B, zone 2001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep tcp | grep "zone=2001"
tcp,orig=(src=10.0.0.10,dst=10.0.0.20,sport=44664,dport=80),reply=(src=10.0.0.20,dst=10.0.0.10,sport=80,dport=44664),zone=2001,protoinfo=(state=TIME_WAIT)
```

The same TCP four tuple, ephemeral client port 44664 to server port 80, is tracked in zone 1001 on Chassis A and in zone 2001 on Chassis B. Both entries carry a full TCP state machine, here `TIME_WAIT`, because `curl` closed the connection before the dump. Each host's conntrack independently followed the same TCP connection through its states. This is the TCP form of the same result Experiment 3 showed for ICMP: one connection, two independent conntrack entries, one per zone per host.

The connection was committed at Chassis B by the priority 116 rule, the one that matches new TCP with destination port 80 from the tunnel. That is the web server's security group opening exactly the one service it offers.

---

## Experiment 5: the security group is port specific

The web server opened port 80 and nothing else. Prove the security group is precise by trying a port it did not open. Start a second listener inside VM-B on port 8080, a port the pipeline never permits, and fetch it from VM-A.

On Chassis B:

```bash
$ sudo ip netns exec ns-b python3 -m http.server 8080 --bind 10.0.0.20 --directory /tmp >/tmp/lab21-httpd8080.log 2>&1 &
$ sudo ip netns exec ns-b ss -ltnp
State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
LISTEN 0      5          10.0.0.20:80        0.0.0.0:*     users:(("python3",pid=486438,fd=3))
LISTEN 0      5          10.0.0.20:8080      0.0.0.0:*     users:(("python3",pid=486857,fd=3))
```

Flush conntrack on both hosts, then fetch port 8080 from VM-A:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack        # on both hosts

# From Chassis A:
$ sudo ip netns exec ns-a curl -s --max-time 4 http://10.0.0.20:8080/index.html; echo "curl exit: $?"
curl exit: 28
```

Curl exits 28, its code for a timeout, not 7, its code for a refused connection. That distinction matters. A refusal would mean the SYN reached VM-B and the operating system answered with a reset because nothing was tracking it; a timeout means the SYN was silently dropped by the firewall and no answer of any kind came back. The listener on 8080 is running and would have answered, so the timeout proves the packet never reached it: it was dropped in the pipeline.

Now find where in the two zones the connection lives, and where it does not:

```bash
# Chassis A, zone 1001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep "dport=8080" | grep "zone=1001"
tcp,orig=(src=10.0.0.10,dst=10.0.0.20,sport=60110,dport=8080),reply=(src=10.0.0.20,dst=10.0.0.10,sport=8080,dport=60110),zone=1001,protoinfo=(state=SYN_SENT)

# Chassis B, zone 2001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep "dport=8080" | grep "zone=2001"
(no output)
```

This is the distributed enforcement point seen from a new angle. Zone 1001 on Chassis A holds a half open entry for the 8080 connection, stuck in `SYN_SENT`. VM-A's own security group permits VM-A to open outbound connections, so Chassis A dutifully committed the SYN and forwarded it over the tunnel. But zone 2001 on Chassis B has no entry at all: when the SYN arrived from the tunnel with destination port 8080, it matched neither the priority 116 rule, which requires port 80, nor the priority 115 rule, which requires ICMP, nor the priority 110 rule, which requires arrival from the local virtual machine. It fell to the default drop, and a dropped packet is never committed. Because the SYN was dropped, no SYN and ACK ever returned, so the entry at Chassis A stays in `SYN_SENT` until it times out.

A connection can be committed at the source host and refused at the destination host. Each host independently enforces its own virtual machine's security group, and a connection succeeds end to end only if it survives both. The web server's security group opened one port, and one port is all that works.

---

## Experiment 6: the reverse direction is refused symmetrically

Experiment 3 showed VM-B could not ping VM-A. Confirm the same for TCP, and read the mirror image of the half open state from Experiment 5. Start a web server inside VM-A this time, and try to reach it from VM-B.

On Chassis A:

```bash
$ sudo ip netns exec ns-a bash -c 'printf hello-from-vm-a > /tmp/index.html'
$ sudo ip netns exec ns-a python3 -m http.server 80 --bind 10.0.0.10 --directory /tmp >/tmp/lab21-httpd-a.log 2>&1 &
$ sudo ip netns exec ns-a ss -ltnp
State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
LISTEN 0      5          10.0.0.10:80        0.0.0.0:*     users:(("python3",pid=12784,fd=3))
```

Flush conntrack on both hosts, then fetch VM-A's server from VM-B:

```bash
$ sudo ovs-appctl dpctl/flush-conntrack        # on both hosts

# From Chassis B:
$ sudo ip netns exec ns-b curl -s --max-time 4 http://10.0.0.10:80/index.html; echo "curl exit: $?"
curl exit: 28
```

Curl times out again, exit 28. VM-B cannot open a connection to VM-A even though VM-A is now running a real server on port 80. Read the two zones:

```bash
# Chassis B, zone 2001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep "dport=80" | grep "zone=2001"
tcp,orig=(src=10.0.0.20,dst=10.0.0.10,sport=49560,dport=80),reply=(src=10.0.0.10,dst=10.0.0.20,sport=80,dport=49560),zone=2001,protoinfo=(state=SYN_SENT)

# Chassis A, zone 1001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep "dport=80" | grep "zone=1001"
(no output)
```

This is the exact mirror of Experiment 5. Zone 2001 on Chassis B holds a half open `SYN_SENT` entry, because VM-B's own security group permits VM-B to originate outbound, so Chassis B committed and forwarded the SYN. But zone 1001 on Chassis A has nothing, because Chassis A opens no inbound service to the tunnel at all; the SYN hit the default drop, was never committed, and never got a reply.

The asymmetry between the two hosts, one that opens inbound services and one that does not, is the whole of the policy. VM-A, the client, can reach the server; VM-B, the server, cannot turn around and initiate to the client. It does not matter that both machines run identical software; the direction a connection may travel is decided entirely by which host committed the first packet's connection at the destination.

---

## Experiment 7: the freeze and the tunnel, in an ofproto trace

Before looking at the datapath cache, use `ofproto/trace` on Chassis A to see how the pipeline composes the tunnel output for VM-A's request. The trace walks a hypothetical packet through the tables and shows both the conntrack recirculation you know from the earlier labs and the tunnel action that is new here. The `-generate` flag, as Lab 18 explained, tells the trace to run the conntrack side trip and resume with a filled-in `ct_state` rather than stopping at the lookup; here it resumes with the default `new|trk`, which is correct because a fresh request really is a new connection. Bear in mind the limit from Lab 18: `-generate` does not consult connections actually committed in the table, it always resumes new and tracked, so it is the right tool for showing pipeline structure but not for proving established behavior. That is why the established and reply results in this lab come from live traffic and the connection table, not from traces.

```bash
$ sudo ovs-appctl ofproto/trace br-int "in_port=1,eth_src=00:00:00:00:00:0a,eth_dst=00:00:00:00:00:0b,icmp,nw_src=10.0.0.10,nw_dst=10.0.0.20,icmp_type=8" -generate
Flow: icmp,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
 0. ip,in_port=1, priority 100
    load:0x1->NXM_NX_REG14[]
    resubmit(,10)
10. ct_state=-trk,ip, priority 100
    ct(table=20,zone=1001)
    drop
     -> A clone of the packet is forked to recirculate. The forked pipeline will be resumed at table 20.
     -> Sets the packet to an untracked state, and clears all the conntrack fields.

Final flow: icmp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0,ct_state=-trk,eth,ip,in_port=1,nw_frag=no
Datapath actions: ct(zone=1001),recirc(0x11)

===============================================================================
recirc(0x11) - resume conntrack with default ct_state=trk|new (use --ct-next to customize)
===============================================================================

Flow: recirc_id=0x11,ct_state=new|trk,ct_zone=1001,eth,icmp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0

bridge("br-int")
----------------
    thaw
        Resuming from table 20
20. ct_state=+new+trk,ip,reg14=0x1, priority 110
    ct(commit,zone=1001)
    drop
     -> Sets the packet to an untracked state, and clears all the conntrack fields.
    resubmit(,30)
30. ip,dl_dst=00:00:00:00:00:0b, priority 100
    output:10
     -> output to kernel tunnel

Final flow: recirc_id=0x11,eth,icmp,reg14=0x1,in_port=1,vlan_tci=0x0000,dl_src=00:00:00:00:00:0a,dl_dst=00:00:00:00:00:0b,nw_src=10.0.0.10,nw_dst=10.0.0.20,nw_tos=0,nw_ecn=0,nw_ttl=0,nw_frag=no,icmp_type=8,icmp_code=0
Megaflow: recirc_id=0x11,ct_state=+new-est+trk,eth,ip,in_port=1,dl_dst=00:00:00:00:00:0b,nw_ecn=0,nw_frag=no
Datapath actions: ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
```

Read the two passes. The first pass ends exactly as in Lab 18: the `ct` action cannot complete in place, so the packet is frozen and told to resume at table 20 under a kernel assigned `recirc_id`, here `0x11`. Conntrack runs first, in zone 1001, before the packet is ever handed to the tunnel; the firewall decision precedes the encapsulation.

The second pass, after the recirculation, is where the tunnel appears. The packet resumes at table 20 carrying `ct_state=new|trk` and `reg14=0x1`, matches the priority 110 rule, commits the connection in zone 1001, then reaches table 30, matches the destination MAC of VM-B, and outputs to port 10. The trace annotates that output with `output to kernel tunnel`, which is the translator recognizing that port 10 is a Geneve port on the kernel datapath. The resulting datapath actions on the last line are the whole story of an egress packet: `ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3`. Commit the connection, set the tunnel metadata with key 0x2a toward the remote underlay address, and output to datapath port 3, the Geneve device.

The `set(tunnel(...))` action carries several fields, and one of them, `flags(...)`, is a compact list of switches on the tunnel header that is easy to skip past but worth reading once. `tun_id=0x2a` is the tunnel key, the VNI, the same 42 you configured. `dst=10.99.99.249` is the remote underlay address the encapsulated packet is sent to, and `tp_dst=6081` is the destination UDP port, the standard Geneve port. `ttl=64` is the time-to-live written into the outer IP header. The `flags(df|key)` part lists two boolean flags separated by a vertical bar, both turned on here: `df` means the outer IP header will carry the Don't Fragment bit, so the underlay must deliver the encapsulated packet whole rather than splitting it, and `key` means the tunnel actually carries a key, that is, the VNI `tun_id` is present in the header rather than absent. When you read the decapsulation side in the next experiment you will see the received form of these flags written as `flags(-df-csum+key)`, where a leading `-` means the flag was clear on the packet that arrived and a leading `+` means it was set: so `-df` is a received packet whose Don't Fragment bit was not set, `-csum` is a packet that carried no outer UDP checksum (Geneve commonly leaves it zero), and `+key` is a packet that did carry a VNI. The same `+`/`-` convention you use for `ct_state` bits applies here to tunnel flags.

The register `reg14=0x1` in the resumed flow is the ingress side identity that survived the freeze, the same behavior Lab 20 proved from the `frozen_metadata` struct: registers, metadata, and the input port are checkpointed across recirculation, while `ct_state` is cleared and re-derived by the lookup. That is why the second pass can still test `reg14` in table 20 even though conntrack cleared the connection fields.

---

## Experiment 8: what the kernel caches, the tunnel push and pop

Now the datapath view. Flush conntrack and the datapath cache on both hosts, send one ping from VM-A, and dump the datapath megaflows with masks shown. This is the fast path that Labs 11 through 16 studied, now carrying a Geneve tunnel.

Two terms recur in this experiment and are worth fixing first. To push a tunnel is to add the outer Geneve header onto a frame on the way out (the encap from the framing section); to pop it is to strip that outer header back off on the way in (the decap). In the datapath dumps below, a push shows up as a `set(tunnel(...))` action followed by output to the Geneve device, and a pop shows up as a match on `tunnel(...),in_port(genev_sys_6081)`, a packet that already arrived on the Geneve device with its outer header removed. Read the megaflow lines the way the earlier labs taught: every field is `value/mask`, `(0/0)` is a wildcard to skip, `ufid:` is the entry's serial number, and the `ct_state` hex values are the same bits from Lab 18 (`0x20` is `+trk`, so `0x21/0x23` is `+trk+new`, `0x22/0x22` is `+trk+est`, and `0x2a/0x22` is `+trk+rpl+est`). Several fields in each line are pure noise for this experiment and you can pass over them the moment you see them: `dp_hash(0/0)` is a datapath hash used only for load balancing across bonds, always wildcarded here; `skb_priority` and `skb_mark` are Linux socket buffer tags the lab never sets; and inside `ipv4(...)` the `tos` byte carries the two low ECN bits, which is why you will occasionally see `tos=0/0x3` on a flow that matched them, a detail with no bearing on the tunnel or conntrack story. The five fields that carry the meaning here are `recirc_id`, the `tunnel(...)` block when present, `in_port`, `ct_state`, and the `actions:` at the end.

On Chassis A, immediately after the ping:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | grep "eth_type(0x0800)"
ufid:469d32a9-05d1-48f8-8f6d-5467b1c3a94c, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:ct(zone=1001),recirc(0xf)
ufid:3ed7dd99-5e65-448d-9c3f-9f0dff1f4539, recirc_id(0xf),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0x3,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),genev_sys_6081
ufid:54b0e35e-78cc-4be5-8c14-96dc80467310, recirc_id(0xf),dp_hash(0/0),skb_priority(0/0),in_port(a-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0x3,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),genev_sys_6081
ufid:06bb7fc2-fa63-46f4-9b1c-b89b78843ab8, recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:0.008s, dp:ovs, actions:ct(zone=1001),recirc(0x10)
ufid:cae3a603-31ea-4468-9eda-341d1dba562a, recirc_id(0x10),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:a-br
```

Read the two flows that matter most. The second flow, at `recirc_id(0xf)` with `ct_state(0x21/0x23)`, is VM-A's new outbound packet after the conntrack lookup. Its action is `ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),genev_sys_6081`. This one datapath entry commits the connection in zone 1001, then sets the tunnel metadata (key 0x2a, destination the remote underlay address, UDP port 6081), then outputs to `genev_sys_6081`, the kernel's Geneve device. That `set(tunnel(...))` is the encapsulation instruction. The kernel Geneve device reads the tunnel metadata and builds the outer header you saw on the wire in Experiment 1.

The fourth and fifth flows are the reply coming back. Their match begins with `tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,...),in_port(genev_sys_6081)`: a packet that arrived on the Geneve device carrying tunnel key 0x2a from the remote host. This is decapsulation seen as a match. The kernel has already stripped the outer header and recovered the tunnel metadata, and the pipeline matches on it. The final flow, at `recirc_id(0x10)` with `ct_state(0x22/0x22)`, recognizes the decapsulated reply as established and outputs it to `a-br`, VM-A's port.

On Chassis B, the same ping produces the mirror set:

```bash
$ sudo ovs-appctl dpctl/dump-flows -m | grep "eth_type(0x0800)"
ufid:32f5fc26-4097-48f1-a921-f6cd81e00eaf, recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:7.408s, dp:ovs, actions:ct(zone=2001),recirc(0x1a)
ufid:fe78a4ad-5841-494f-9ad4-06d8f5fb8313, recirc_id(0x1a),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=1,tos=0/0,ttl=0/0,frag=no),icmp(type=0/0,code=0/0), packets:0, bytes:0, used:never, dp:ovs, actions:ct(commit,zone=2001),b-br
ufid:ecf3c67d-b895-4e7a-ae8b-d89c571dca67, recirc_id(0x1a),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=0/0,flags(-df-csum+key)),in_port(genev_sys_6081),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:0, bytes:0, used:never, dp:ovs, actions:b-br
ufid:53503a67-4c2b-4032-811c-690c6b51f0ce, recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:00/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0,ttl=0/0,frag=no), packets:1, bytes:98, used:7.408s, dp:ovs, actions:ct(zone=2001),recirc(0x1b)
ufid:8a0da6b2-f42c-4bca-9fa7-1770da730fdb, recirc_id(0x1b),dp_hash(0/0),skb_priority(0/0),in_port(b-br),skb_mark(0/0),ct_state(0x22/0x22),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:00/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=0.0.0.0/0.0.0.0,dst=0.0.0.0/0.0.0.0,proto=0/0,tos=0/0x3,ttl=0/0,frag=no), packets:1, bytes:98, used:7.408s, dp:ovs, actions:set(tunnel(tun_id=0x2a,dst=10.99.99.250,ttl=64,tp_dst=6081,flags(df|key))),genev_sys_6081
```

Chassis B is the same story reflected. Its first two flows match on `tunnel(...src=10.99.99.250...),in_port(genev_sys_6081)`, the decapsulated request from Chassis A. The second, at `recirc_id(0x1a)` with `ct_state(0x21/0x23)`, commits the new connection in zone 2001 and outputs to `b-br`, delivering the request to VM-B. The last flow, at `recirc_id(0x1b)`, is VM-B's reply on its way out: it matches the local port `b-br` and its action is `set(tunnel(tun_id=0x2a,dst=10.99.99.250,...)),genev_sys_6081`, encapsulating the reply back toward Chassis A. Each host both pushes and pops the tunnel, once per direction.

The encapsulation is composed by `compose_output_action__()` in `ofproto/ofproto-dpif-xlate.c`. A word on one branch condition first: OVS has two ways to build a tunnel header. Native tunneling builds the outer header entirely in the userspace or userspace-datapath code, while the kernel datapath used in this lab hands the tunnel metadata to a kernel Geneve device, which builds the header itself. This lab runs on the kernel datapath, so native tunneling is off and the kernel-tunnel branch is taken. In that branch, `compose_output_action__()` reports "output to kernel tunnel" through its `xlate_report()` call, then hands off to `commit_odp_tunnel_action()`:

```c
            xlate_report(ctx, OFT_DETAIL, "output to kernel tunnel");
            tnl_type = tnl_port_get_type(xport->ofport);
            commit_odp_tunnel_action(flow, &ctx->base_flow,
                                     ctx->odp_actions, tnl_type);
```

That call is what emits the `set(tunnel(...))` datapath action you see in the megaflow. The tunnel key itself is written into the action as the identifier attribute `OVS_TUNNEL_KEY_ATTR_ID` by a statement inside `tun_key_to_attr()` in `lib/odp-util.c`:

```c
        nl_msg_put_be64(a, OVS_TUNNEL_KEY_ATTR_ID, tun_key->tun_id);
```

The actual pushing of the outer Geneve header onto the packet is done by the Linux kernel's Geneve device, not by `ovs-vswitchd`; the switch only sets the metadata and hands the packet to that device. This is the same division of labor as conntrack, where the switch composes the `ct()` action but the kernel's `nf_conntrack` does the tracking.

---

## Experiment 9: the slow path across two hosts, in the debug log

The datapath dump above is the state after the fact. The debug log shows the moment each of those megaflows was born, when a packet with no cache entry was punted to userspace, run through the pipeline, and turned into a megaflow. Because the connection crosses two hosts, the work is split between the two `ovs-vswitchd` daemons, and you can read each half in its own host's log.

This reads the log with the same marking idiom as Labs 18 and 20: before the ping, record how many lines each host's log already holds in a shell variable named `before`, then afterward print only the lines added since the mark. Two details matter here that did not in the single-host labs. First, each host has its own log and its own shell, so you must take the mark on each host separately, in that host's own shell; the `before` on Chassis A and the `before` on Chassis B are independent numbers. Second, take both marks before you send the one ping, because the single ping produces installs on both hosts at once. Mark each host and flush its connection table, running this in the Chassis A shell and again in the Chassis B shell:

```bash
$ before=$(sudo wc -l /var/log/openvswitch/ovs-vswitchd.log | awk '{print $1}')
$ sudo ovs-appctl dpctl/flush-conntrack
```

Now send exactly one ping from VM-A to VM-B, which crosses both hosts, from the Chassis A shell:

```bash
$ sudo ip netns exec ns-a ping -c1 -W1 10.0.0.20 >/dev/null 2>&1
```

On Chassis A, filter the log for the flow installs from that ping. The `awk -v n="$before" 'NR>n'` prints only the lines added after the mark, and `grep "put\[create\]"` keeps just the installs, exactly as in Lab 20:

```bash
$ sudo awk -v n="$before" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep "put\[create\]"
2026-07-20T00:04:32.491Z|00061|dpif(handler3)|DBG|system@ovs-system: put[create] ufid:469d32a9-05d1-48f8-8f6d-5467b1c3a94c recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(zone=1001),recirc(0xf)
2026-07-20T00:04:32.492Z|00034|dpif(handler1)|DBG|system@ovs-system: put[create] ufid:3ed7dd99-5e65-448d-9c3f-9f0dff1f4539 recirc_id(0xf),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0x3,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(commit,zone=1001),set(tunnel(tun_id=0x2a,dst=10.99.99.249,ttl=64,tp_dst=6081,flags(df|key))),3
2026-07-20T00:04:32.493Z|00076|dpif(handler4)|DBG|system@ovs-system: put[create] ufid:06bb7fc2-fa63-46f4-9b1c-b89b78843ab8 recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=64/0,tp_src=5294/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:ct(zone=1001),recirc(0x10)
2026-07-20T00:04:32.493Z|00043|dpif(handler2)|DBG|system@ovs-system: put[create] ufid:cae3a603-31ea-4468-9eda-341d1dba562a recirc_id(0x10),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.249,dst=10.99.99.250,ttl=64/0,tp_src=5294/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x3e9/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:2
```

The second line is the encapsulation install on Chassis A, and it carries the tunnel key in the datapath action, `set(tunnel(tun_id=0x2a,dst=10.99.99.249,...))`, exactly matching the megaflow from Experiment 8. Its match field `ct_zone(0x3e9/0)` is the hexadecimal of 1001, the zone Chassis A commits into. The `ct_state(0x21/0x23)` is `+trk+new`, the first packet of the connection.

On Chassis B, the same ping installs the mirror flows:

```bash
$ sudo awk -v n="$before" 'NR>n' /var/log/openvswitch/ovs-vswitchd.log | grep "put\[create\]"
2026-07-20T00:04:32.510Z|00066|dpif(handler26)|DBG|system@ovs-system: put[create] ufid:32f5fc26-4097-48f1-a921-f6cd81e00eaf recirc_id(0),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=64/0,tp_src=13584/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(zone=2001),recirc(0x1a)
2026-07-20T00:04:32.510Z|00037|dpif(handler27)|DBG|system@ovs-system: put[create] ufid:fe78a4ad-5841-494f-9ad4-06d8f5fb8313 recirc_id(0x1a),dp_hash(0/0),skb_priority(0/0),tunnel(tun_id=0x2a,src=10.99.99.250,dst=10.99.99.249,ttl=64/0,tp_src=13584/0,tp_dst=6081/0,flags(-df-csum+key)),in_port(3),skb_mark(0/0),ct_state(0x21/0x23),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0a/00:00:00:00:00:00,dst=00:00:00:00:00:0b),eth_type(0x0800),ipv4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1,tos=0/0,ttl=64/0,frag=no),icmp(type=8/0,code=0/0), actions:ct(commit,zone=2001),2
2026-07-20T00:04:32.510Z|00002|dpif(handler29)|DBG|system@ovs-system: put[create] ufid:53503a67-4c2b-4032-811c-690c6b51f0ce recirc_id(0),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0/0x20),ct_zone(0/0),ct_mark(0/0),ct_label(0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a/00:00:00:00:00:00),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:ct(zone=2001),recirc(0x1b)
2026-07-20T00:04:33.512Z|00069|dpif(handler26)|DBG|system@ovs-system: put[create] ufid:8a0da6b2-f42c-4bca-9fa7-1770da730fdb recirc_id(0x1b),dp_hash(0/0),skb_priority(0/0),in_port(2),skb_mark(0/0),ct_state(0x2a/0x22),ct_zone(0x7d1/0),ct_mark(0/0),ct_label(0/0),ct_tuple4(src=10.0.0.10/0.0.0.0,dst=10.0.0.20/0.0.0.0,proto=1/0,tp_src=8/0,tp_dst=0/0),eth(src=00:00:00:00:00:0b/00:00:00:00:00:00,dst=00:00:00:00:00:0a),eth_type(0x0800),ipv4(src=10.0.0.20/0.0.0.0,dst=10.0.0.10/0.0.0.0,proto=1/0,tos=0/0x3,ttl=64/0,frag=no),icmp(type=0/0,code=0/0), actions:set(tunnel(tun_id=0x2a,dst=10.99.99.250,ttl=64,tp_dst=6081,flags(df|key))),3
```

Chassis B's second install commits into `ct_zone(0x7d1/0)`, which is the hexadecimal of 2001. So the two hosts' debug logs together show the full journey: Chassis A commits the request in zone 0x3e9 (1001) and pushes it into the tunnel toward 10.99.99.249, and Chassis B receives it from the tunnel, commits it in zone 0x7d1 (2001), and delivers it to VM-B. The reply retraces the path, and the last install on Chassis B, at `recirc_id(0x1b)` with `ct_state(0x2a/0x22)`, which is `+trk+rpl+est`, encapsulates VM-B's reply back toward Chassis A.

The committed lines also carry the `ct_tuple4(src=...,dst=...,proto=...,tp_src=...,tp_dst=...)` field, which is the connection's own identity, the addresses, protocol, and ports that conntrack matched, present only once a packet is tracked, exactly as in Lab 20. It appears in the post-conntrack installs and not in the pre-conntrack ones, for the same reason: the tuple is known only after the lookup.

The recirculation identifiers differ between the two hosts, `0xf` and `0x10` on Chassis A, `0x1a` and `0x1b` on Chassis B, because each host allocates its own from its own pool. Nothing about a `recirc_id` crosses the tunnel; only the tunnel key does. This is the point the design document made in prose, now visible in two real logs: the continuation identifiers are local bookkeeping, private to each `ovs-vswitchd`, while the tunnel key is the one value that travels on the wire to tie the two halves together.

---

## Experiment 10: the ICMP conntrack entry counts packets, not identifiers

One last observation ties this lab back to Lab 18's Experiment 6 and confirms the same behavior holds across the tunnel. Flush conntrack on both hosts and send a longer ping, four echo requests, from VM-A. Then count the ICMP entries in each zone.

```bash
$ sudo ovs-appctl dpctl/flush-conntrack        # on both hosts
$ sudo ip netns exec ns-a ping -c4 -W1 10.0.0.20
PING 10.0.0.20 (10.0.0.20) 56(84) bytes of data.
64 bytes from 10.0.0.20: icmp_seq=1 ttl=64 time=1.80 ms
64 bytes from 10.0.0.20: icmp_seq=2 ttl=64 time=1.80 ms
64 bytes from 10.0.0.20: icmp_seq=3 ttl=64 time=0.501 ms
64 bytes from 10.0.0.20: icmp_seq=4 ttl=64 time=0.709 ms

--- 10.0.0.20 ping statistics ---
4 packets transmitted, 4 received, 0% packet loss, time 3024ms
rtt min/avg/max/mdev = 0.501/1.201/1.799/0.601 ms

# Chassis A, zone 1001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep "zone=1001" | wc -l
1
$ sudo ovs-appctl dpctl/dump-conntrack | grep "zone=1001"
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=49406,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=49406,type=0,code=0),zone=1001
# Chassis B, zone 2001:
$ sudo ovs-appctl dpctl/dump-conntrack | grep "zone=2001" | wc -l
1
$ sudo ovs-appctl dpctl/dump-conntrack | grep "zone=2001"
icmp,orig=(src=10.0.0.10,dst=10.0.0.20,id=49406,type=8,code=0),reply=(src=10.0.0.20,dst=10.0.0.10,id=49406,type=0,code=0),zone=2001
```

Four echo requests and four replies crossed the tunnel, eight packets in all, yet each zone holds exactly one conntrack entry. Conntrack keys an ICMP flow on the addresses, the protocol, and the ICMP identifier, but not the sequence number, and all four of VM-A's echo requests share one identifier. So the whole ping is one connection on each host, tracked once per zone, and the second through fourth round trips ran entirely on the datapath megaflows built for the first. This is the same result Lab 18 showed on one host, now confirmed to hold when the connection is split across two hosts and a tunnel. The behavior of conntrack does not change because the packets are encapsulated; the tunnel is transparent to the connection state.

---

## Reconciling this lab with the five OVN scenarios

This lab replaces an earlier design document that walked five OpenStack Security Group scenarios through an OVN deployment, step by step, using illustrative table numbers such as 17 and 18 and illustrative recirculation identifiers such as 0xA101. Every mechanism that document described you have now built and captured by hand. The table below maps the document's constructs to what this lab proved live.

```text
Design document (OVN)                     This lab (hand built, captured)
-------------------------------------     ------------------------------------------------
Datapath_Binding.tunnel_key = 0x2a        Geneve options:key=42 (0x2a), seen as vni 0x2a on the wire (Exp 1)
metadata = logical datapath key           the Geneve tunnel key; carried on the wire, not a recirc_id
reg14 = logical ingress port key          reg14 loaded in table 0: 1 for local VM, 2 for tunnel (Exp 2)
CT Zone 1001 on chassisA                  zone=1001 committed on Chassis A (Exp 3, 4)
CT Zone 2001 on chassisB                  zone=2001 committed on Chassis B (Exp 3, 4)
ct(table=17,zone=1001)                    ct(table=20,zone=1001); table numbers are a teaching choice, not fixed
megaflow pre-CT: ct(zone),recirc(0xA101)  ct(zone=1001),recirc(0xf) on A; recirc is host-local (Exp 8, 9)
post-CT commit + tunnel output            ct(commit,zone=1001),set(tunnel(tun_id=0x2a,...)),genev_sys_6081 (Exp 8)
allow-related (stateful) Security Group    the +est allow rule (priority 120) plus commit of new (Exp 2 to 4)
```

The document's central claim, that a single end to end connection can have a conntrack entry in zone 1001 on one chassis and in zone 2001 on the other, is Experiment 3 and Experiment 4 of this lab, shown with real identifiers on two real hosts.

The five scenarios in that document varied whether each virtual machine's Security Group was stateful or stateless, over TCP and over ICMP:

```text
Scenario   VM-A SG     VM-B SG      Protocol   Outcome
--------   --------    --------     --------   -------------------------------------------------
1          stateful    stateful     TCP/HTTP   handshake completes, replies auto-allowed both ways
2          stateful    stateless    TCP        VM-B's reply is not auto-allowed; handshake fails
3          stateless   stateful     TCP        VM-A's return path is not auto-allowed; handshake fails
4          stateful    stateful     ICMP       echo and reply both flow; one entry per zone
5          stateful    stateless    ICMP       request delivered, reply dropped at VM-B's egress
```

This lab builds the stateful case on both sides, so it reproduces scenarios 1 and 4 directly and with live captures: scenario 1 is Experiment 4, the TCP web fetch, and scenario 4 is Experiment 10, the four packet ping. Both show the connection committed in both zones and the replies flowing back automatically because each host's priority 120 `+est` rule waves through anything conntrack already knows.

The stateless scenarios, 2, 3, and 5, differ in one mechanism: a stateless Security Group permits the current packet but does not commit a connection, so no automatic reverse permission is ever created. In this lab's pipeline, statefulness is exactly the `ct(commit,...)` action in table 20 and the `+est` allow at priority 120. Remove the commit for one side, and that side stops creating return state, so the reply is no longer recognized as established and falls to the default drop; the handshake then fails in precisely the direction the scenario predicts. The lab does not build those variants live, because faithfully modeling a stateless Security Group also requires modeling OVN's default egress rules, which is beyond the pure conntrack mechanism this arc teaches. What the arc does establish, and what those scenarios rest on, is the load bearing fact proved four times over in Labs 18 through 21: a lookup changes nothing, and only a commit creates the state that makes a reply automatically allowed. A stateless rule is simply one that never commits.

With its five scenarios reproduced or accounted for by the live pipeline here, the design document has served its purpose and is retired; this lab is its replacement.

---

## Teardown

Honor the single topology rule and dismantle the experiment on both hosts. Kill any web servers left running in the namespaces by their process id, found through `ss`, rather than by a pattern match, then delete the bridges, namespaces, and links. The reason to avoid a pattern kill is the one learned while building this lab: a command such as `pkill -f http.server` can match the very shell running the command.

On both Chassis A and Chassis B:

```bash
$ for p in $(sudo ip netns exec ns-a ss -ltnp 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u); do sudo kill "$p"; done   # ns-b on Chassis B
$ sudo ovs-vsctl --if-exists del-br br-int
$ sudo ip netns del ns-a        # ns-b on Chassis B
$ sudo ip link del a-br 2>/dev/null   # b-br on Chassis B
$ sudo ovs-appctl dpctl/flush-conntrack
```

Confirm each host is clean again, matching the baseline:

Chassis A:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
77d225f4-5ccd-425c-b61a-339b4f165901
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

Chassis B:

```bash
$ sudo ip netns list
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
$ sudo ip link show type openvswitch
```

Empty namespace lists, bare Open vSwitch records, and no openvswitch links on both machines. The conntrack table is global to each datapath and not owned by the bridge you deleted, so `dpctl/flush-conntrack` on each host guarantees a clean slate for whatever runs next.

---

## What you built and why it matters

You built a distributed stateful firewall across two real hosts, joined by a Geneve tunnel, with the connection tracked independently on each host in its own zone. You proved every layer of it from live evidence on both machines.

The mechanism rests on three ideas from earlier labs, now combined. From Lab 18, the stateful firewall: look up every packet, commit only new connections that arrive from the permitted side, and rely on the established state to wave through everything that belongs to a connection already recorded. From Lab 19, the zone: a conntrack zone isolates one tracking instance from another, and here the two instances live on two hosts. From Lab 20, recirculation: the `ct()` action freezes the packet and resumes it under a host local `recirc_id`, which is why the datapath cache splits one connection into a pre conntrack and a post conntrack megaflow on each host.

The new idea is the tunnel. A Geneve port encapsulates the overlay frame in an outer UDP packet on the underlay, carrying a tunnel key that identifies the overlay. On the kernel datapath this appears as a `set(tunnel(...))` action that outputs to the kernel Geneve device on egress, and as a `tunnel(...)` match on the Geneve device on ingress. The switch composes the metadata; the kernel builds and strips the outer header. The firewall decision always runs before encapsulation on egress and after decapsulation on ingress, so conntrack sees the inner packet, never the outer one.

The result is the shape every cloud network platform runs: many hosts, each carrying some tenant virtual machines, each enforcing its own machines' security groups in its own conntrack zones, all joined by tunnels carrying a per tenant key. You have now built that shape by hand, from a bridge and a handful of flow rules, on two machines. When you next read the flows a system like OVN installs on a production `br-int`, you will recognize the register that carries port identity, the zone that isolates a tenant, the `ct(commit)` that makes a connection stateful, the `set(tunnel(...))` that encapsulates, and the recirculation that stitches it together, because every one of them is something you wrote and watched work.
