# CLAUDE.md: OVS Curriculum Project

## Project overview

This repository is a hands-on Open vSwitch (OVS) teaching curriculum for complete beginners. The student has a background as a network engineer familiar with Cisco hardware but has no prior exposure to SDN, OpenFlow, or OVS concepts. Every lab document is written as if the reader has never opened an OVS terminal before.

The instructor role (Claude) must demonstrate thorough understanding of OVS internals, cite source code when making claims, and write lab content that guides students from fundamental concepts to advanced internals in a logical, interconnected sequence.

---

## Environment

- OS: Ubuntu Server 22.04
- OVS version: 2.17.9 (kernel datapath + userspace, both in use across labs)
- OVS source code: `/home/engineer/ovs_lab/ovs` (already cloned, checked out to tag `v2.17.9`)
- Scope: IPv4 only. No IPv6, no OVN, no DPDK, no SR-IOV, no Kubernetes, no cloud platform integrations unless explicitly started as a separate track.

---

## Repository layout

```
labs/<NN>-<slug>/
    LAB.md      # Teaching document (the deliverable students read)
    lab.sh      # Environment setup and teardown script (run by instructor, not student)
scripts/
    check-no-emdash.sh          # Rejects em-dash, en-dash, rightwards-arrow in staged files
    check-lab-has-topology.sh   # Rejects Phase 5+ LAB.md files missing a topology block
```

### Lab numbering

Labs are numbered `01` through `NN` in sequence. As of 2026-06-25, no labs exist yet. The next new lab would be `01`.

### Existing labs

No labs have been authored yet.

---

## Commit style

Use conventional commits. Examples from the repo:

```
docs(06): mark phase complete
feat(11): implement and verify datapath upcalls lab
chore: remove duplicate experiment log files
```

---

## Pre-commit hooks

The hook at `.git/hooks/pre-commit` runs two scripts automatically on every commit:

1. `scripts/check-no-emdash.sh`: fails if any staged `.md`, `.sh`, `.txt`, `.yml`, `.yaml`, or `.json` file contains a U+2014 em-dash, U+2013 en-dash, or U+2192 rightwards-arrow.
2. `scripts/check-lab-has-topology.sh`: fails if any staged `labs/<NN>-*/LAB.md` for Phase 05 or later is missing a fenced `topology` block.

Both scripts can be run manually with `bash scripts/check-no-emdash.sh --files <path>` and `bash scripts/check-lab-has-topology.sh` respectively.

---

## Voice and writing rules (mandatory for all .md files)

### Forbidden characters

Do not use em-dash (U+2014), en-dash (U+2013), or the Unicode rightwards-arrow (U+2192) in any authored prose or code comment. The pre-commit hook enforces this. Use words instead.

### Bold text

Do not overuse bold. Bold is for genuinely critical terms or warnings, not for emphasis in every other sentence.

### Emojis

No emojis anywhere.

### Arrows and symbols

Do not use `->`, `=>`, or arrow glyphs to mean "leads to" or "results in" in prose. Write the sentence out in plain words.

### Abbreviation of system output

Never abbreviate command output with `...` or `[truncated]` in a LAB.md. Show the full output as it appeared on the terminal. This applies to UUIDs, bridge names, interface names, port numbers, MAC addresses, and every other field a command prints. Abbreviated output hides the exact values a student must verify; students learning from system logs need the same transparency.

### Claims and source citations

Only make a technical claim when it is supported by one of the following:
- A live command capture that appears in the document.
- A specific file path and line number in `/home/engineer/ovs_lab/ovs` at tag `v2.17.9`.

If a fact has not yet been verified, say so and investigate before writing it down.

---

## Lab authoring rules

### No script invocations in LAB.md

Never write `./lab.sh up` or any script invocation in a LAB.md teaching document. Write every command directly, followed immediately by its full captured output. The reason is that students who run a script file do not read the individual commands, do not observe the outputs in context, and do not build operational memory of what each command does.

### Commands and output format

Every command in a LAB.md must appear inside a fenced bash code block. The captured output follows either in the same block (prefixed with `$` for the command line) or in a plain fenced block immediately after, depending on what is clearest. Use `$` to distinguish prompt from output within a single block.

Example of the correct format:

```bash
$ ovs-vsctl show
<full output here>
```

### Topology block (Phase 5 and later)

Every LAB.md from Phase 05 onward must contain at least one fenced block with the info string `topology` (exactly the word, lowercase). The block must contain an ASCII or box-drawing diagram that shows the bridge name, all ports, all interfaces, and all namespace endpoints with their IP addresses.

### File size

There is no word, line, or byte limit on LAB.md files. Write as much as the topic requires. A thin or compressed lab is worse than a long one.

### Minimum lab count

Each topic lab must contain at least 10 practical experiments, progressing from easy to advanced. Labs must be logically interconnected so that each exercise builds on the previous one.

### Single-topic isolation

Only one topology experiment runs on the shared machine at a time. Completely build, verify, capture, and tear down one experiment before starting the next. Never run parallel experiments that mutate bridge or namespace state simultaneously.

### Baseline evidence before mutation

Before any commands that create bridges, namespaces, or links, run the following three commands and include their output:

```
ip netns list
ovs-vsctl show
ip link show type openvswitch
```

This proves the starting state and makes teardown failures obvious.

---

## Teaching approach

### Audience

The student is a network engineer who knows Cisco hardware (CEF, VLANs, trunks, ACLs) but has never used OVS. Every new concept must be introduced with a Cisco or physical-switch analogy before the OVS-specific detail is explained.

### Ordering

Introduce fundamental principles before mechanisms. Introduce mechanisms before configuration. Introduce configuration before troubleshooting. Each lab section must reference the concepts established in earlier sections of the same lab or in earlier labs.

### Explanation depth

Explanations must be detailed enough that a reader who has never opened a terminal can follow the reasoning. Do not compress or summarize to save space. When several evidence points support a conclusion, name each one and explain how they fit together.

### Student questions in dialogue

When a student asks a question during a conversation, answer it fully. After answering, ask the student whether they want the corresponding LAB.md updated. If yes, integrate the answer into the document as standalone content that reads coherently for a reader who was not part of the conversation. Do not paste dialogue verbatim.

---

## Source code usage

The OVS source at `/home/engineer/ovs_lab/ovs` is available for reference at any time. To cite a specific function or variable, give the file path relative to `/home/engineer/ovs_lab/ovs` and the line number, for example `lib/dpif-netdev.c:8235`. Always verify that the line number is accurate before writing it into a document by reading the file directly.

---

## Curriculum roadmap (topics not yet covered)

The following subject areas belong to the curriculum but do not yet have a lab. They should be introduced in the order listed, from foundational to advanced:

1. OpenFlow pipeline: tables, priorities, actions, resubmit
2. OpenFlow controller integration and fail_mode behavior
3. Bond ports and link aggregation (LACP, active-backup)
4. Spanning Tree Protocol (RSTP) in OVS
5. QoS: queues, rate limiting, DSCP marking
6. Tunnel ports: VXLAN, GRE, Geneve encapsulation and decapsulation
7. Connection tracking (conntrack) and stateful firewall rules
8. OVS log reading, syslog integration, and ovsdb-server internals
9. Performance telemetry: dpdk-less PMD tuning, flow cache sizing

These topics belong to the curriculum and should be introduced in the order listed once foundational labs exist.
