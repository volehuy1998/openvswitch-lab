# CLAUDE.md: OVS Curriculum Project

## Project overview

This repository is a hands-on Open vSwitch (OVS) teaching curriculum for complete beginners. The student has a background as a network engineer familiar with Cisco hardware but has no prior exposure to SDN, OpenFlow, or OVS concepts. Every lab document is written as if the reader has never opened an OVS terminal before.

The instructor role (Claude) must demonstrate thorough understanding of OVS internals, cite source code when making claims, and write lab content that guides students from fundamental concepts to advanced internals in a logical, interconnected sequence.

---

## Environment

- OS: Ubuntu Server 22.04
- OVS version: 2.17.9 (kernel datapath + userspace, both in use across labs)
- OVS source code: `/home/engineer/ovs` (already cloned, checked out to tag `v2.17.9`)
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

Labs are numbered `01` through `NN` in sequence, and the number carries the teaching order: a lab may assume everything numbered below it and must not depend on anything numbered above it. As of 2026-08-08 the highest number in use is `24`, so the next new lab would be `25`.

Renumbering is allowed when the teaching order changes, and it is done with `git mv` so the history records a rename rather than a delete and an add. Commit `f3d0b7b` is the precedent. Two things must be updated in the same commit as any renumber: every prose cross-reference to the moved lab, and any runtime identifier that embeds a lab number. Prefer identifiers that carry no lab number at all, because a captured command output containing `ns24-a` cannot be renamed without re-running the capture that produced it.

Two known numbering defects predate this note and are not yet resolved: `02` is used twice, by `02-access-ports` and `02-classifier-subtable-pipeline`, and `14-classifier-subtable-pipeline` duplicates the latter slug.

### Existing labs

| NN | Slug | Topic |
|---|---|---|
| 01 | `foundation-diagnostic-toolkit` | The commands every later lab relies on |
| 02 | `access-ports` | Untagged ports, one VLAN each |
| 02 | `classifier-subtable-pipeline` | Duplicate number, see the note above |
| 03 | `trunk-ports` | Tagged trunks and allowed VLAN sets |
| 04 | `patch-ports` | Joining two bridges without a wire |
| 05 | `internal-port-bridge-svi` | The bridge's own L3 interface |
| 06 | `native-vlan-trunk-modes` | Native VLAN and the `vlan_mode` values |
| 07 | `mac-learning-fdb-aging` | The forwarding database and how entries expire |
| 08 | `port-mirroring-span-rspan` | Mirrors, and where a mirrored copy is made |
| 09 | `bridge-fail-mode` | `secure` against `standalone`, and fail-open |
| 10 | `multicast-snooping` | IGMP snooping and group state |
| 11 | `datapath-upcalls` | Misses, upcalls, and flow installation |
| 12 | `microflow-megaflow-classifier` | The two caches and their counters |
| 13 | `conjunctive-matches` | `conjunction` and `conj_id` |
| 14 | `classifier-subtable-pipeline` | Duplicate slug, see the note above |
| 15 | `tuple-space-search-cost` | Subtable count and lookup cost |
| 16 | `subtable-sorting-and-tss-lookup` | Why subtables sort by max priority |
| 17 | `openflow-pipeline-tables-resubmit` | Tables, priorities, actions, `resubmit` |
| 18 | `conntrack-fundamentals` | `ct()`, states, and the stateful firewall shape |
| 19 | `ct-zones-metadata-registers` | Zones, and metadata against registers |
| 20 | `recirculation-megaflow-partitioning` | `recirc_id` and how it splits megaflows |
| 21 | `two-chassis-geneve-distributed-conntrack` | Two hosts, Geneve, dual-zone conntrack |
| 22 | `when-registers-are-necessary` | Whether any carrier is needed, which ones qualify, and what the alternatives cost |
| 23 | `openflow-registers-fundamentals` | The register itself, one bridge plus a patch boundary, no tunnel |
| 24 | `openflow-registers-reg0-across-chassis` | Lifetime across conntrack recirculation and a Geneve boundary |

Labs 22 through 24 form one register curriculum and are meant to be read in order. The sequence puts motivation before mechanics: Lab 22 asks whether a carrier is necessary at all, measures which candidates can serve as one, and prices the register-free alternatives; Lab 23 then teaches the register mechanism and its lifetime rules inside one instance; Lab 24 carries those rules through a conntrack recirculation and across a tunnel, where the value stops surviving.

Lab 22 leads because a reader who meets the mechanism first forms the belief that a numbered register is uniquely required, and a later lab then has to retract it. No lab in this curriculum may retract the central justification of an earlier one.

A lab's number, its directory slug, and the `# Lab NN:` heading in its `LAB.md` must agree. They drifted apart once during the register renumbering, and a title claiming the wrong number is invisible to a cross-reference check, because the check reads it as a valid pointer to another lab.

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

The hook at `.git/hooks/pre-commit` runs three scripts automatically on every commit:

1. `scripts/check-no-emdash.sh`: fails if any staged `.md`, `.sh`, `.txt`, `.yml`, `.yaml`, or `.json` file contains a U+2014 em-dash, U+2013 en-dash, or U+2192 rightwards-arrow.
2. `scripts/check-lab-has-topology.sh`: fails if any staged `labs/<NN>-*/LAB.md` for Phase 05 or later is missing a fenced `topology` block.
3. `scripts/check-source-citations.sh`: fails if any staged `.md` file cites source by line number, cites a path that is absolute or has no directory, cites a path that is not in the OVS tree, names an object that is not in the file it is cited from, or leaves a fenced block unclosed.

All three take `--files <path>...`. The citation check also takes `--all` to scan every `labs/*/LAB.md`, and `--resolve <path>:<line>` to name the object at a given line of the OVS tree. It reads the tree from `$OVS_SRC`, defaulting to `/home/engineer/ovs`, and skips the checks that need the tree when it is absent. Captured command output inside fenced blocks is never scanned.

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
- A named object in the OVS source at `/home/engineer/ovs`, tag `v2.17.9`, written as the object followed by the file that holds it, for example `tun_key_to_attr()` in `lib/odp-util.c`.

If a fact has not yet been verified, say so and investigate before writing it down.

Never cite a line number. A line number is true only at one tag, and it tells the reader nothing about what lives there, so a student cannot follow it without opening the file and working out what the code is. A name can be found with `grep -n` in any checkout. See "Source code usage" below for the full citation form.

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

The OVS source at `/home/engineer/ovs` is available for reference at any time.

A citation names the code object, then the file that holds it. Never a line number.

```
`emc_lookup()` in `lib/dpif-netdev.c`
`struct frozen_metadata` in `ofproto/ofproto-dpif-rid.h`
the `MC_HASH_ENTRIES` macro in `datapath/flow_table.c`
the `trunks` column of the `Port` table in `vswitchd/vswitch.xml`
the `action parsing errors` test in `tests/ofp-actions.at`
```

Rules that follow from that form:

- Functions carry `()`. Other objects state their kind, so the reader knows whether to look for a function, a structure, a macro, an enum, a schema column, or a test.
- Paths are relative to the OVS tree and always carry a directory. The forms to avoid, each of which has appeared in this repository, are a bare file name, an absolute path from another machine, and a path relative to the parent of the tree:

```
correct   lib/odp-util.c
wrong     odp-util.c
wrong     /root/ovs/lib/odp-util.c
wrong     ovs/lib/odp-util.c
```

- To point at one statement inside a function, quote the statement and name the function that contains it. The quoted code is the anchor: "its `nl_msg_put_be64(a, OVS_TUNNEL_KEY_ATTR_ID, tun_key->tun_id)` call writes `tun_id` as a 64-bit value".
- A span the reader must read together is described in words, not as a range: "the four `case` branches of `xvlan_output_translate()`".
- Documentation and tests use their own names. A `.rst` citation names the section heading or quotes the sentence. A `.at` citation names the `AT_SETUP` title.

Always verify a citation before writing it into a document by reading the file directly. When working from an older line-numbered note, the resolver prints the enclosing object for a given file and line:

```bash
$ bash scripts/check-source-citations.sh --resolve lib/odp-util.c:3169
function tun_key_to_attr()   in lib/odp-util.c (lines 3159 to 3248)
cited line 3169 reads: nl_msg_put_be64(a, OVS_TUNNEL_KEY_ATTR_ID, tun_key->tun_id);
```

Its answer is a first guess, not an oracle. It cannot tell that a line sits between two definitions rather than inside the one above it, so confirm every answer against the file before writing it down.

A lab that cites source carries this sentence in its preamble:

> Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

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
