#!/usr/bin/env bash
#
# lab.sh for Lab 21: Two chassis, a Geneve tunnel, and a distributed
# stateful firewall.
#
# Instructor use only. Students never run this file; they type the commands
# from LAB.md by hand so they observe each command and its output in context.
#
# This lab spans TWO hosts. Run this script ON EACH host. It auto-detects
# which chassis it is running on from the ens36 (tunnel underlay) address:
#
#   ens36 = 10.99.99.250  ->  Chassis A: VM-A 10.0.0.10, zone 1001 (client)
#   ens36 = 10.99.99.249  ->  Chassis B: VM-B 10.0.0.20, zone 2001 (web server)
#
# Both hosts run Open vSwitch 2.17.9 built from source (no apt package). The
# Geneve tunnel rides ens36; SSH/management rides ens33 and is never touched.
#
# Usage (run on BOTH hosts):
#   bash lab.sh up          Build br-int + local VM namespace + geneve port + pipeline.
#   bash lab.sh down        Tear everything down and flush conntrack.
#   bash lab.sh baseline    Print the mandatory baseline evidence.
#   bash lab.sh pipeline    (Re)install this chassis's firewall pipeline only.
#   bash lab.sh crossconn   Install the naive cross-connect (Exp 1, prove Geneve, no CT).
#   bash lab.sh debug-on    Raise the three pipeline modules to file:dbg + disable dpif rate limit.
#   bash lab.sh debug-off   Return those three modules to file:info.
#
# Debug levels are runtime state only: an ovs-vswitchd restart resets every
# module to file:info, so re-run debug-on afterward on that host.

set -u

BR=br-int
VNI=42
DBG_MODULES="ofproto_dpif_upcall ofproto_dpif_xlate dpif"

# Detect chassis role from the ens36 underlay address.
ENS36_IP=$(ip -4 -o addr show ens36 2>/dev/null | awk '{print $4}' | cut -d/ -f1)

case "$ENS36_IP" in
    10.99.99.250)
        ROLE=A; LOCAL_UNDERLAY=10.99.99.250; REMOTE_UNDERLAY=10.99.99.249
        NS=ns-a; VETH_NS=a-ns; VETH_BR=a-br
        VM_IP=10.0.0.10; VM_MAC=00:00:00:00:00:0a
        PEER_IP=10.0.0.20; PEER_MAC=00:00:00:00:00:0b
        ZONE=1001 ;;
    10.99.99.249)
        ROLE=B; LOCAL_UNDERLAY=10.99.99.249; REMOTE_UNDERLAY=10.99.99.250
        NS=ns-b; VETH_NS=b-ns; VETH_BR=b-br
        VM_IP=10.0.0.20; VM_MAC=00:00:00:00:00:0b
        PEER_IP=10.0.0.10; PEER_MAC=00:00:00:00:00:0a
        ZONE=2001 ;;
    *)
        echo "ERROR: ens36 address '$ENS36_IP' is neither 10.99.99.250 nor 10.99.99.249."
        echo "This host is not one of the two lab chassis; refusing to run."
        exit 1 ;;
esac

baseline () {
    echo "=== chassis $ROLE (ens36 $LOCAL_UNDERLAY) ==="
    echo "=== ip netns list ==="
    sudo ip netns list
    echo "=== ovs-vsctl show ==="
    sudo ovs-vsctl show
    echo "=== ip link show type openvswitch ==="
    sudo ip link show type openvswitch
}

pipeline () {
    # Common tables 0 (side classify), 10 (ct lookup in this zone), 30 (L2 out).
    sudo ovs-ofctl del-flows "$BR"
    sudo ovs-ofctl add-flow "$BR" "table=0,priority=100,ip,in_port=1 actions=load:0x1->NXM_NX_REG14[],resubmit(,10)"
    sudo ovs-ofctl add-flow "$BR" "table=0,priority=100,ip,in_port=10 actions=load:0x2->NXM_NX_REG14[],resubmit(,10)"
    sudo ovs-ofctl add-flow "$BR" "table=10,priority=100,ip,ct_state=-trk actions=ct(table=20,zone=$ZONE)"
    sudo ovs-ofctl add-flow "$BR" "table=20,priority=120,ip,ct_state=+est+trk actions=resubmit(,30)"

    if [ "$ROLE" = "B" ]; then
        # Web server chassis: open inbound TCP 80 and ICMP from the tunnel side.
        sudo ovs-ofctl add-flow "$BR" "table=20,priority=116,tcp,ct_state=+new+trk,reg14=0x2,tcp_dst=80 actions=ct(commit,zone=$ZONE),resubmit(,30)"
        sudo ovs-ofctl add-flow "$BR" "table=20,priority=115,icmp,ct_state=+new+trk,reg14=0x2 actions=ct(commit,zone=$ZONE),resubmit(,30)"
    fi

    # Local VM egress: commit new connections originated by the local VM.
    sudo ovs-ofctl add-flow "$BR" "table=20,priority=110,ip,ct_state=+new+trk,reg14=0x1 actions=ct(commit,zone=$ZONE),resubmit(,30)"
    sudo ovs-ofctl add-flow "$BR" "table=20,priority=100,ip,ct_state=+inv+trk actions=drop"
    sudo ovs-ofctl add-flow "$BR" "table=20,priority=10,ip actions=drop"

    # Table 30: forward by destination MAC. Local VM out ofport 1, remote over tunnel ofport 10.
    sudo ovs-ofctl add-flow "$BR" "table=30,priority=100,ip,dl_dst=$VM_MAC actions=output:1"
    sudo ovs-ofctl add-flow "$BR" "table=30,priority=100,ip,dl_dst=$PEER_MAC actions=output:10"

    echo "installed chassis $ROLE firewall pipeline (zone $ZONE)"
    sudo ovs-ofctl dump-flows "$BR"
}

crossconn () {
    # Naive cross-connect for Experiment 1: prove Geneve with no conntrack.
    sudo ovs-ofctl del-flows "$BR"
    sudo ovs-ofctl add-flow "$BR" "priority=100,in_port=1,actions=output:10"
    sudo ovs-ofctl add-flow "$BR" "priority=100,in_port=10,actions=output:1"
    echo "installed naive cross-connect on chassis $ROLE (no conntrack)"
}

up () {
    sudo ovs-vsctl add-br "$BR"

    sudo ip netns add "$NS"
    sudo ip link add "$VETH_NS" type veth peer name "$VETH_BR"
    sudo ip link set "$VETH_NS" netns "$NS"
    sudo ip netns exec "$NS" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    sudo ip netns exec "$NS" sysctl -qw net.ipv6.conf.default.disable_ipv6=1
    sudo ip netns exec "$NS" ip link set lo up
    sudo ip netns exec "$NS" ip link set "$VETH_NS" address "$VM_MAC"
    sudo ip netns exec "$NS" ip addr add "$VM_IP/24" dev "$VETH_NS"
    sudo ip netns exec "$NS" ip link set "$VETH_NS" up
    sudo ip link set "$VETH_BR" up
    sudo ovs-vsctl add-port "$BR" "$VETH_BR" -- set interface "$VETH_BR" ofport_request=1

    # Geneve tunnel to the peer chassis, shared key, ofport 10.
    sudo ovs-vsctl add-port "$BR" gnv0 \
        -- set interface gnv0 type=geneve options:remote_ip="$REMOTE_UNDERLAY" options:key="$VNI" ofport_request=10

    # Static ARP so no ARP frames enter the pipeline.
    sudo ip netns exec "$NS" ip neigh replace "$PEER_IP" lladdr "$PEER_MAC" dev "$VETH_NS"

    pipeline

    echo "chassis $ROLE up: $BR with $NS ($VM_IP, ofport 1) and gnv0 -> $REMOTE_UNDERLAY (key $VNI, ofport 10)"
}

down () {
    for p in $(sudo ip netns exec "$NS" ss -ltnp 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u); do
        sudo kill "$p" 2>/dev/null || true
    done
    sudo ovs-vsctl --if-exists del-br "$BR"
    sudo ip netns del "$NS" 2>/dev/null || true
    sudo ip link del "$VETH_BR" 2>/dev/null || true
    sudo ovs-appctl dpctl/flush-conntrack 2>/dev/null || true
    echo "chassis $ROLE torn down"
}

debug_on () {
    for m in $DBG_MODULES; do
        sudo ovs-appctl vlog/set "$m:file:dbg"
    done
    sudo ovs-appctl vlog/disable-rate-limit dpif
    echo "debug on (file:dbg + disable-rate-limit dpif) for: $DBG_MODULES"
    sudo ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
}

debug_off () {
    for m in $DBG_MODULES; do
        sudo ovs-appctl vlog/set "$m:file:info"
    done
    sudo ovs-appctl vlog/enable-rate-limit dpif
    echo "debug off (file:info) for: $DBG_MODULES"
}

case "${1:-}" in
    up) up ;;
    down) down ;;
    baseline) baseline ;;
    pipeline) pipeline ;;
    crossconn) crossconn ;;
    debug-on) debug_on ;;
    debug-off) debug_off ;;
    *) echo "usage: bash lab.sh {up|down|baseline|pipeline|crossconn|debug-on|debug-off}  (auto-detects chassis A/B from ens36)"; exit 1 ;;
esac
