# openvswitch-lab

Hands-on notes from working through Open vSwitch internals one mechanism at a time: the classifier, the kernel/userspace split, OpenFlow tables, conntrack, tunneling, and the register file. Every lab pairs a live capture on a running switch with the exact function and line in the OVS source that explains why the capture looks the way it does.

I started this because the usual OVS material stops at "here is how to write a flow rule" and never says what the switch actually does with it. The gap between the two got interesting enough that it turned into 24 labs and counting.

## Scope

- Open vSwitch 2.17.9, both the Linux kernel datapath and the userspace datapath, run side by side where the comparison matters.
- IPv4 only. No IPv6, no OVN, no DPDK, no SR-IOV.
- Every claim in a lab is backed by either a command captured on a real running bridge or a citation into the OVS source tree at tag `v2.17.9` (file path and line number). If I couldn't verify something, the lab says so instead of asserting it.

## Layout

```
labs/<NN>-<slug>/
    LAB.md      teaching document: goal, topology, experiments, captured output, source citations
    lab.sh      environment setup/teardown for the lab's bridges and namespaces
```

Labs are numbered in teaching order. A given lab may assume everything in a lower-numbered lab and must not depend on anything higher.

## What's covered so far

**Bridging and ports (01-10)**
Diagnostic toolkit, access and trunk ports, patch ports, the internal port as the bridge's own L3 interface, native VLAN handling, MAC learning and FDB aging, port mirroring, fail-mode behavior, multicast snooping.

**The classifier and the two flow caches (11-16)**
Datapath upcalls and how a miss becomes an installed flow, the microflow/megaflow distinction, conjunctive matches, and two labs that walk the Tuple Space Search lookup itself against `lib/classifier.c`, down to why subtables are sorted by max priority.

**OpenFlow pipeline (17)**
Tables, priorities, actions, and `resubmit` as the mechanism that actually implements multi-table lookups.

**Conntrack and tunneling (18-21)**
The `ct()` action and connection state, zones versus registers for carrying metadata, how `recirc_id` partitions megaflows across a recirculation, and a two-chassis lab running real distributed conntrack over Geneve between two separate hosts.

**Registers (22-24)**
The register file itself and its lifetime rules inside one pipeline stage, what survives a conntrack recirculation and a Geneve boundary and what doesn't, and, closing the sequence, whether a numbered register was ever strictly necessary against the alternatives that don't use one.

## Running a lab

Everything a lab needs is written out as literal commands inside its `LAB.md`, in the order to run them, with the output each command actually produced. That's deliberate: reading a script and running it hides what each step does. `lab.sh` exists only to reset the machine to a clean baseline between labs, not to be executed as a substitute for reading.

Each `LAB.md` opens with a baseline capture (`ip netns list`, `ovs-vsctl show`, `ip link show type openvswitch`) before touching anything, so you can see the starting state and confirm teardown actually worked.

## Requirements

- Ubuntu Server 22.04 (or similar), Open vSwitch 2.17.9
- Root/sudo for the OVS control utilities and network namespace commands
- A clone of the OVS source tree at tag `v2.17.9` if you want to follow the source citations rather than take them on faith

## Status

Active. New labs get added as I work through the next topic; existing labs get corrected in place when a rerun turns up a stale claim or a bad citation, with the fix noted in the commit.
