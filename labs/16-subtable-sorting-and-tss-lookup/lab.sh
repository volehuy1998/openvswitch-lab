#!/usr/bin/env bash
#
# lab.sh for Lab 16: Subtable sorting and the TSS lookup.
#
# Instructor use only. Students never run this file; they type the commands
# from LAB.md by hand. This script only builds and tears down the topology so
# the instructor can capture output and reset between runs.
#
# This lab depends on the appctl command "ofproto/dump-subtables", which is
# only present in the locally patched ovs-vswitchd (see the lab 15 build note).
# The "check" subcommand verifies the running daemon has it.
#
# Usage:
#   bash lab.sh up        Build br-tss with two namespace hosts h1 and h2.
#   bash lab.sh down       Tear everything down.
#   bash lab.sh check      Report whether ofproto/dump-subtables is available.
#   bash lab.sh baseline   Print the mandatory baseline evidence.

set -u

BR=br-tss

baseline () {
    echo "=== ip netns list ==="
    ip netns list
    echo "=== ovs-vsctl show ==="
    sudo ovs-vsctl show
    echo "=== ip link show type openvswitch ==="
    ip link show type openvswitch
}

check () {
    if sudo ovs-appctl list-commands 2>/dev/null | grep -q "ofproto/dump-subtables"; then
        echo "ofproto/dump-subtables: present"
    else
        echo "ofproto/dump-subtables: MISSING (running daemon is not the patched build)"
        echo "Re-swap the patched ovs-vswitchd before running this lab."
        return 1
    fi
}

up () {
    sudo ovs-vsctl add-br "$BR"

    sudo ip netns add h1
    sudo ip netns add h2

    sudo ip link add h1-eth0 type veth peer name h1-port
    sudo ip link add h2-eth0 type veth peer name h2-port

    sudo ip link set h1-eth0 netns h1
    sudo ip link set h2-eth0 netns h2

    sudo ovs-vsctl add-port "$BR" h1-port
    sudo ovs-vsctl add-port "$BR" h2-port

    sudo ip link set h1-port up
    sudo ip link set h2-port up

    sudo ip netns exec h1 ip link set h1-eth0 address 00:00:00:00:00:01
    sudo ip netns exec h2 ip link set h2-eth0 address 00:00:00:00:00:02
    sudo ip netns exec h1 ip addr add 10.0.0.1/24 dev h1-eth0
    sudo ip netns exec h2 ip addr add 10.0.0.2/24 dev h2-eth0
    sudo ip netns exec h1 ip link set h1-eth0 up
    sudo ip netns exec h2 ip link set h2-eth0 up
    sudo ip netns exec h1 ip link set lo up
    sudo ip netns exec h2 ip link set lo up

    echo "built $BR with h1 (10.0.0.1) and h2 (10.0.0.2)"
}

down () {
    sudo ovs-vsctl --if-exists del-br "$BR"
    sudo ip netns del h1 2>/dev/null || true
    sudo ip netns del h2 2>/dev/null || true
    sudo ip link del h1-port 2>/dev/null || true
    sudo ip link del h2-port 2>/dev/null || true
    echo "torn down"
}

case "${1:-}" in
    up) up ;;
    down) down ;;
    check) check ;;
    baseline) baseline ;;
    *) echo "usage: bash lab.sh {up|down|check|baseline}"; exit 1 ;;
esac
