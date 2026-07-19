#!/usr/bin/env bash
#
# lab.sh for Lab 19: Connection tracking zones, metadata, and registers.
#
# Instructor use only. Students never run this file; they type the commands
# from LAB.md by hand so they observe each command and its output in context.
# This script only builds and tears down the topology so the instructor can
# capture output and reset the machine between experiments.
#
# The physical topology is identical to Lab 18: one bridge br-ct with ns-a
# (10.0.0.10, ofport 1) and ns-b (10.0.0.20, ofport 2), IPv6 disabled and
# static ARP pinned. What differs in Lab 19 is the pipeline, which is written
# by hand inside LAB.md and drives one connection through two conntrack zones
# (1001 and 2001). None of that pipeline lives here.
#
# This lab needs only stock 2.17.9 tooling: ovs-ofctl (dump-flows, add-flow),
# ovs-appctl ofproto/trace, and ovs-appctl dpctl/{dump-flows,dump-conntrack,
# flush-conntrack}. No patched daemon is required.
#
# Usage:
#   bash lab.sh up         Build br-ct with ns-a and ns-b.
#   bash lab.sh down       Tear everything down and flush conntrack.
#   bash lab.sh baseline   Print the mandatory baseline evidence.
#   bash lab.sh debug-on   Raise the three pipeline modules to file:dbg and
#                          disable the dpif shared rate limiter.
#   bash lab.sh debug-off  Return those three modules to file:info and
#                          re-enable the dpif rate limiter.
#
# Debug levels and the rate-limit toggle are runtime state only: an
# ovs-vswitchd restart resets every module to file:info and re-enables the
# limiter, so re-run debug-on afterward. Disabling the dpif rate limiter is
# mandatory for a reliable Experiment 10 capture; without it the flow-install
# lines are dropped by background revalidator chatter that shares the same
# token bucket (see Lab 18, Experiment 11).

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
    echo "debug on (file:dbg) for: $DBG_MODULES; dpif rate limiter disabled"
    sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
}

debug_off () {
    for m in $DBG_MODULES; do
        sudo ovs-appctl vlog/set "$m:file:info"
    done
    sudo ovs-appctl vlog/enable-rate-limit dpif
    echo "debug off (file:info) for: $DBG_MODULES; dpif rate limiter re-enabled"
}

case "${1:-}" in
    up) up ;;
    down) down ;;
    baseline) baseline ;;
    debug-on) debug_on ;;
    debug-off) debug_off ;;
    *) echo "usage: bash lab.sh {up|down|baseline|debug-on|debug-off}"; exit 1 ;;
esac
