#!/usr/bin/env bash
#
# lab.sh for Lab 20: Recirculation, recirc_id, and megaflow partitioning.
#
# Instructor use only. Students never run this file; they type the commands
# from LAB.md by hand so they observe each command and its output in context.
# This script only builds and tears down the topology, installs the canonical
# pipeline, and toggles the debug lens so the instructor can capture output
# and reset the machine between experiments.
#
# The topology is identical to Lab 18 and Lab 19: br-ct with ns-a (10.0.0.10,
# ofport 1) and ns-b (10.0.0.20, ofport 2), IPv6 disabled and static ARP
# pinned. The pipeline is the Lab 18 single-zone stateful firewall, reused so
# that all attention goes to the datapath cache underneath it.
#
# This lab does NOT need the patched ovs-vswitchd. Its instruments are
# ovs-ofctl, ovs-appctl ofproto/trace, ovs-appctl dpctl/{dump-flows,show,
# flush-conntrack,del-flows}, and the vswitchd debug log, all present in the
# stock 2.17.9 daemon.
#
# Usage:
#   bash lab.sh up         Build br-ct with ns-a and ns-b.
#   bash lab.sh pipeline   Install the Lab 18 single-zone firewall pipeline.
#   bash lab.sh down       Tear everything down and flush conntrack.
#   bash lab.sh baseline   Print the mandatory baseline evidence.
#   bash lab.sh debug-on   Raise the three pipeline modules to file:dbg and
#                          disable the shared dpif rate limiter.
#   bash lab.sh debug-off  Return those three modules to file:info.
#   bash lab.sh restart    Full daemon restart to clear a wedged datapath.
#
# Wedge note (see LAB.md baseline section): after heavy bridge/flow churn the
# kernel datapath can stop installing megaflows while still forwarding through
# the OpenFlow pipeline (dpctl/dump-flows empty but ping works and OF counters
# climb). A full daemon restart clears it. The restart also resets every vlog
# level to default, so re-run debug-on afterward. Take each experiment's live
# capture in one clean pass; repeated flush/del-flows churn is what wedges it.

set -u

BR=br-ct
DBG_MODULES="ofproto_dpif_upcall ofproto_dpif_xlate dpif"

baseline () {
    echo "=== ip netns list ==="
    sudo ip netns list
    echo "=== ovs-vsctl show ==="
    sudo ovs-vsctl show
    echo "=== ip link show type openvswitch ==="
    sudo ip link show type openvswitch
}

up () {
    sudo ovs-vsctl add-br "$BR"

    # Host A: 10.0.0.10, ofport 1
    sudo ip netns add ns-a
    sudo ip link add a-ns type veth peer name a-br
    sudo ip link set a-ns netns ns-a
    sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    sudo ip netns exec ns-a sysctl -qw net.ipv6.conf.default.disable_ipv6=1
    sudo ip netns exec ns-a ip link set lo up
    sudo ip netns exec ns-a ip link set a-ns address 00:00:00:00:00:0a
    sudo ip netns exec ns-a ip addr add 10.0.0.10/24 dev a-ns
    sudo ip netns exec ns-a ip link set a-ns up
    sudo ip link set a-br up
    sudo ovs-vsctl add-port "$BR" a-br -- set interface a-br ofport_request=1

    # Host B: 10.0.0.20, ofport 2
    sudo ip netns add ns-b
    sudo ip link add b-ns type veth peer name b-br
    sudo ip link set b-ns netns ns-b
    sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    sudo ip netns exec ns-b sysctl -qw net.ipv6.conf.default.disable_ipv6=1
    sudo ip netns exec ns-b ip link set lo up
    sudo ip netns exec ns-b ip link set b-ns address 00:00:00:00:00:0b
    sudo ip netns exec ns-b ip addr add 10.0.0.20/24 dev b-ns
    sudo ip netns exec ns-b ip link set b-ns up
    sudo ip link set b-br up
    sudo ovs-vsctl add-port "$BR" b-br -- set interface b-br ofport_request=2

    # Static ARP so the pipeline is purely about IP and conntrack.
    sudo ip netns exec ns-a ip neigh replace 10.0.0.20 lladdr 00:00:00:00:00:0b dev a-ns
    sudo ip netns exec ns-b ip neigh replace 10.0.0.10 lladdr 00:00:00:00:00:0a dev b-ns

    echo "built $BR with ns-a (10.0.0.10, ofport 1) and ns-b (10.0.0.20, ofport 2)"
}

pipeline () {
    # The Lab 18 single-zone stateful firewall, zone 1.
    sudo ovs-ofctl del-flows "$BR"
    sudo ovs-ofctl add-flow "$BR" "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)"
    sudo ovs-ofctl add-flow "$BR" "table=0,priority=100,ip,in_port=2 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)"
    sudo ovs-ofctl add-flow "$BR" "table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=1)"
    sudo ovs-ofctl add-flow "$BR" "table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)"
    sudo ovs-ofctl add-flow "$BR" "table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=1),resubmit(,30)"
    sudo ovs-ofctl add-flow "$BR" "table=20,priority=100,ip,ct_state=+inv+trk actions=drop"
    sudo ovs-ofctl add-flow "$BR" "table=20,priority=10,ip actions=drop"
    sudo ovs-ofctl add-flow "$BR" "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0b actions=output:2"
    sudo ovs-ofctl add-flow "$BR" "table=30,priority=100,ip,dl_dst=00:00:00:00:00:0a actions=output:1"
    echo "installed single-zone firewall pipeline on $BR"
    sudo ovs-ofctl dump-flows "$BR"
}

down () {
    sudo ovs-vsctl --if-exists del-br "$BR"
    sudo ip netns del ns-a 2>/dev/null || true
    sudo ip netns del ns-b 2>/dev/null || true
    sudo ip link del a-br 2>/dev/null || true
    sudo ip link del b-br 2>/dev/null || true
    sudo ovs-appctl dpctl/flush-conntrack 2>/dev/null || true
    echo "torn down"
}

debug_on () {
    for m in $DBG_MODULES; do
        sudo ovs-appctl vlog/set "$m:file:dbg"
    done
    sudo ovs-appctl vlog/disable-rate-limit dpif
    echo "debug on (file:dbg, dpif rate-limit disabled) for: $DBG_MODULES"
    sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
}

debug_off () {
    for m in $DBG_MODULES; do
        sudo ovs-appctl vlog/set "$m:file:info"
    done
    echo "debug off (file:info) for: $DBG_MODULES"
}

restart () {
    # Clears a wedged datapath. Preserves bridge/namespaces (OVSDB + kernel),
    # reloads saved OpenFlow flows, resets all vlog levels to default.
    sudo /usr/share/openvswitch/scripts/ovs-ctl restart --system-id=random
    echo "daemons restarted; re-run 'bash lab.sh debug-on' to restore the debug lens"
}

case "${1:-}" in
    up) up ;;
    pipeline) pipeline ;;
    down) down ;;
    baseline) baseline ;;
    debug-on) debug_on ;;
    debug-off) debug_off ;;
    restart) restart ;;
    *) echo "usage: bash lab.sh {up|pipeline|down|baseline|debug-on|debug-off|restart}"; exit 1 ;;
esac
