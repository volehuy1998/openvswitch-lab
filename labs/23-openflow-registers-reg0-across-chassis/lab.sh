#!/usr/bin/env bash
#
# lab.sh for Lab 23: OpenFlow registers, reg0, and the tunnel boundary.
#
# Instructor use only. Students never run this file; they type the commands
# from LAB.md by hand so they observe each command and its output in context.
# This script only builds and tears down the two-chassis topology so the
# instructor can capture output and reset both machines between experiments.
#
# This is a TWO-CHASSIS lab, identical in shape to Lab 21:
#   Chassis A = 10.99.99.250 (ens36), local VM-A 10.0.0.10, geneve -> .249
#   Chassis B = 10.99.99.249 (ens36), local VM-B 10.0.0.20, geneve -> .250
# The Geneve tunnel rides ens36; SSH/control rides ens33 (management).
#
# The script auto-detects which chassis it is running on by its ens36 address
# and builds that chassis's half. Run it once on each host. The pipelines
# themselves are written by hand inside LAB.md, not here; this only stands up
# br-int, the local namespace, and the Geneve port, with IPv6 disabled and
# static ARP pinned, matching the Build section of LAB.md.
#
# Usage (run on EACH chassis):
#   bash lab.sh up         Build br-int + local host + geneve on this chassis.
#   bash lab.sh down       Tear this chassis down and flush conntrack.
#   bash lab.sh baseline   Print the mandatory baseline evidence.
#   bash lab.sh debug-on   Raise the three pipeline modules to file:dbg and
#                          disable the dpif rate limiter (needed for the log).
#   bash lab.sh debug-off  Return those three modules to file:info.
#
# Debug levels (Experiments 4/10) are runtime state only: an ovs-vswitchd
# restart resets every module to file:info, so re-run debug-on afterward.

set -u

BR=br-int
GENEVE_KEY=42
DBG_MODULES="ofproto_dpif_upcall ofproto_dpif_xlate dpif"

# Detect chassis by ens36 (underlay/tunnel) address.
ENS36_IP="$(ip -4 -brief addr show ens36 2>/dev/null | awk '{print $3}' | cut -d/ -f1)"

case "$ENS36_IP" in
    10.99.99.250)
        CHASSIS="A"; LOCAL_PORT="a-br"; LOCAL_NS="ns-a"; LOCAL_VETH="a-ns"
        LOCAL_MAC="00:00:00:00:00:0a"; LOCAL_IP="10.0.0.10"
        PEER_MAC="00:00:00:00:00:0b"; PEER_IP="10.0.0.20"; REMOTE_UNDERLAY="10.99.99.249"
        ;;
    10.99.99.249)
        CHASSIS="B"; LOCAL_PORT="b-br"; LOCAL_NS="ns-b"; LOCAL_VETH="b-ns"
        LOCAL_MAC="00:00:00:00:00:0b"; LOCAL_IP="10.0.0.20"
        PEER_MAC="00:00:00:00:00:0a"; PEER_IP="10.0.0.10"; REMOTE_UNDERLAY="10.99.99.250"
        ;;
    *)
        echo "ens36 address '$ENS36_IP' is neither 10.99.99.250 (A) nor 10.99.99.249 (B)."
        echo "This lab expects the two-chassis testbed from Lab 21. Aborting."
        exit 1
        ;;
esac

baseline () {
    echo "=== chassis $CHASSIS (ens36 $ENS36_IP) ==="
    echo "=== ip netns list ==="
    sudo ip netns list
    echo "=== ovs-vsctl show ==="
    sudo ovs-vsctl show
    echo "=== ip link show type openvswitch ==="
    sudo ip link show type openvswitch
}

up () {
    echo "building chassis $CHASSIS: $BR + $LOCAL_NS ($LOCAL_IP) + geneve gnv0 -> $REMOTE_UNDERLAY"
    sudo ovs-vsctl add-br "$BR"

    sudo ip netns add "$LOCAL_NS"
    sudo ip link add "$LOCAL_VETH" type veth peer name "$LOCAL_PORT"
    sudo ip link set "$LOCAL_VETH" netns "$LOCAL_NS"
    sudo ip netns exec "$LOCAL_NS" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    sudo ip netns exec "$LOCAL_NS" sysctl -qw net.ipv6.conf.default.disable_ipv6=1
    sudo ip netns exec "$LOCAL_NS" ip link set lo up
    sudo ip netns exec "$LOCAL_NS" ip link set "$LOCAL_VETH" address "$LOCAL_MAC"
    sudo ip netns exec "$LOCAL_NS" ip addr add "$LOCAL_IP/24" dev "$LOCAL_VETH"
    sudo ip netns exec "$LOCAL_NS" ip link set "$LOCAL_VETH" up
    sudo ip link set "$LOCAL_PORT" up
    sudo ovs-vsctl add-port "$BR" "$LOCAL_PORT" -- set interface "$LOCAL_PORT" ofport_request=1

    sudo ovs-vsctl add-port "$BR" gnv0 \
        -- set interface gnv0 type=geneve \
           options:remote_ip="$REMOTE_UNDERLAY" options:key="$GENEVE_KEY" ofport_request=10

    # Static ARP so the pipeline is purely about IP, conntrack, and registers.
    sudo ip netns exec "$LOCAL_NS" ip neigh replace "$PEER_IP" lladdr "$PEER_MAC" dev "$LOCAL_VETH"

    echo "built chassis $CHASSIS: $LOCAL_PORT ofport 1 ($LOCAL_IP), gnv0 ofport 10 key $GENEVE_KEY"
}

down () {
    sudo ovs-vsctl --if-exists del-br "$BR"
    sudo ip netns del "$LOCAL_NS" 2>/dev/null || true
    sudo ip link del "$LOCAL_PORT" 2>/dev/null || true
    sudo ovs-appctl dpctl/flush-conntrack 2>/dev/null || true
    echo "chassis $CHASSIS torn down"
}

debug_on () {
    for m in $DBG_MODULES; do
        sudo ovs-appctl vlog/set "$m:file:dbg"
    done
    sudo ovs-appctl vlog/disable-rate-limit dpif
    echo "debug on (file:dbg + dpif rate limit disabled) on chassis $CHASSIS for: $DBG_MODULES"
    sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
}

debug_off () {
    for m in $DBG_MODULES; do
        sudo ovs-appctl vlog/set "$m:file:info"
    done
    echo "debug off (file:info) on chassis $CHASSIS for: $DBG_MODULES"
}

case "${1:-}" in
    up) up ;;
    down) down ;;
    baseline) baseline ;;
    debug-on) debug_on ;;
    debug-off) debug_off ;;
    *) echo "usage: bash lab.sh {up|down|baseline|debug-on|debug-off}  (run on each chassis)"; exit 1 ;;
esac
