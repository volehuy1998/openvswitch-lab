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
#   Chassis A: ens36 underlay 10.99.99.250, ens33 mgmt 192.168.1.250,
#              local VM-A 10.0.0.10, geneve -> .249, conntrack zone 1001
#   Chassis B: ens36 underlay 10.99.99.249, ens33 mgmt 192.168.1.249,
#              local VM-B 10.0.0.20, geneve -> .250, conntrack zone 2001
# The Geneve tunnel rides ens36. SSH/control rides ens33. Never put an ens33
# address in a tunnel option, and never SSH to a 10.99.99.x address.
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
        CT_ZONE=1001; MGMT_IP="192.168.1.250"
        ;;
    10.99.99.249)
        CHASSIS="B"; LOCAL_PORT="b-br"; LOCAL_NS="ns-b"; LOCAL_VETH="b-ns"
        LOCAL_MAC="00:00:00:00:00:0b"; LOCAL_IP="10.0.0.20"
        PEER_MAC="00:00:00:00:00:0a"; PEER_IP="10.0.0.10"; REMOTE_UNDERLAY="10.99.99.250"
        CT_ZONE=2001; MGMT_IP="192.168.1.249"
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
    # fail_mode=secure in the SAME transaction as add-br. An unset fail mode
    # means standalone (vswitchd/bridge.c:3997-4003), and a standalone bridge
    # with no controller installs a visible priority-0 NORMAL catch-all rule
    # (ofproto/connmgr.c:1881-1897), which would forward by MAC learning and
    # invalidate the lab's "nothing forwards until you write a rule" baseline.
    sudo ovs-vsctl add-br "$BR" -- set Bridge "$BR" fail_mode=secure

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
    # Deleting the namespace removes the veth end inside it, which removes its
    # peer from the bridge, so no explicit link delete is needed.
    sudo ip netns del "$LOCAL_NS" 2>/dev/null || true
    # Flush only this chassis's zone. An unqualified flush-conntrack would
    # delete every OVS conntrack zone on the host.
    sudo ovs-appctl dpctl/flush-conntrack "zone=$CT_ZONE" 2>/dev/null || true
    # Restore the debug lens; these are runtime-only settings that nothing else
    # puts back, and leaving dpif at dbg with its rate limiter off fills the disk.
    debug_off
    sudo ovs-appctl vlog/enable-rate-limit dpif 2>/dev/null || true
    sudo rm -f /tmp/lab23_keys.txt
    echo "chassis $CHASSIS torn down (zone $CT_ZONE flushed, logging restored)"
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
