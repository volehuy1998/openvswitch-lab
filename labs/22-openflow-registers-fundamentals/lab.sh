#!/usr/bin/env bash
#
# lab.sh for Lab 22: OpenFlow registers from zero, on one bridge.
#
# Instructor use only. Students never run this file; they type the commands
# from LAB.md directly so that they read each one and see its output in
# context.
#
# Single bridge, four namespaces, no tunnel and no conntrack. Experiment 8
# additionally builds a second bridge (br-reg2) joined by a patch port, to
# measure the register reset at the OpenFlow switch boundary; teardown removes
# both bridges.
#
# Ports 1 (v-a) and 2 (v-b) are the two trusted sources in Experiment 9, port 3
# (v-c) is the untrusted source, and port 4 (v-d) is the dedicated egress. The
# fourth port matters: OVS suppresses an ordinary output back to the packet's
# own ingress port, so reusing port 2 as the egress would silently drop the
# port-2 packet and break the experiment's conclusion.
#
# Usage:
#   sudo ./lab.sh up        build the topology
#   sudo ./lab.sh down      tear it down
#   sudo ./lab.sh status    show current state

set -euo pipefail

BRIDGE=br-reg
BRIDGE2=br-reg2
NAMESPACES=(a b c d)

require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "This script must run as root (use sudo)." >&2
        exit 1
    fi
}

up() {
    ovs-vsctl add-br "$BRIDGE"
    ovs-vsctl set bridge "$BRIDGE" fail-mode=secure

    for n in "${NAMESPACES[@]}"; do
        ip netns add "ns-$n"
        ip link add "v-$n" type veth peer name "p-$n"
        ip link set "p-$n" netns "ns-$n"
        ovs-vsctl add-port "$BRIDGE" "v-$n"
        ip link set "v-$n" up
    done

    ovs-vsctl set Interface v-a ofport_request=1
    ovs-vsctl set Interface v-b ofport_request=2
    ovs-vsctl set Interface v-c ofport_request=3
    ovs-vsctl set Interface v-d ofport_request=4

    ip netns exec ns-a ip addr add 10.0.0.10/24 dev p-a
    ip netns exec ns-a ip link set p-a address 00:00:00:00:00:0a
    ip netns exec ns-a ip link set p-a up

    ip netns exec ns-b ip addr add 10.0.0.20/24 dev p-b
    ip netns exec ns-b ip link set p-b address 00:00:00:00:00:0b
    ip netns exec ns-b ip link set p-b up

    ip netns exec ns-c ip addr add 10.0.0.30/24 dev p-c
    ip netns exec ns-c ip link set p-c address 00:00:00:00:00:0c
    ip netns exec ns-c ip link set p-c up

    ip netns exec ns-d ip addr add 10.0.0.40/24 dev p-d
    ip netns exec ns-d ip link set p-d address 00:00:00:00:00:0d
    ip netns exec ns-d ip link set p-d up

    echo "Topology up. Ports: 1=v-a 2=v-b 3=v-c 4=v-d"
    ovs-vsctl show
}

down() {
    # br-reg2 exists only while Experiment 8 is set up; ignore if absent.
    ovs-vsctl --if-exists del-br "$BRIDGE2"
    ovs-vsctl --if-exists del-br "$BRIDGE"

    for n in "${NAMESPACES[@]}"; do
        # Deleting the namespace removes the veth end inside it, which in turn
        # removes its peer from the bridge, so no explicit link delete is
        # needed here.
        ip netns del "ns-$n" 2>/dev/null || true
    done

    echo "Teardown complete. Verifying clean state:"
    status
}

status() {
    echo "--- ip netns list ---"
    ip netns list || true
    echo "--- ovs-vsctl show ---"
    ovs-vsctl show
    echo "--- ip link show type openvswitch ---"
    ip link show type openvswitch || true
}

require_root

case "${1:-}" in
    up)     up ;;
    down)   down ;;
    status) status ;;
    *)
        echo "Usage: sudo $0 {up|down|status}" >&2
        exit 1
        ;;
esac
