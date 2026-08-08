#!/usr/bin/env bash
#
# Instructor-only topology helper for Lab 22. Students type the individual
# commands in LAB.md. This helper installs no experiment flows and creates no
# traffic generators.

set -euo pipefail

readonly BRIDGE=br-need
readonly OPENFLOW=OpenFlow15
readonly TUNNEL_PORT=gnv0
readonly UNDERLAY_LOCAL=10.90.22.1
readonly UNDERLAY_REMOTE=10.90.22.2
readonly SECOND_SOURCE_IP=10.22.0.20
readonly UNDERLAY_NS=ns22-und
readonly UNDERLAY_HOST_PORT=n22-und
readonly UNDERLAY_NS_PORT=p22-und
readonly -a ZONES=(2210 2220)
readonly -a NAMESPACES=(ns22-src ns22-a ns22-b ns22-c)
readonly -a HOST_PORTS=(n22-src n22-a n22-b n22-c)
readonly -a NS_PORTS=(p22-src p22-a p22-b p22-c)
readonly -a MACS=(
    00:00:00:22:00:10
    00:00:00:22:00:30
    00:00:00:22:00:40
    00:00:00:22:00:50
)
readonly -a IPS=(10.22.0.10 10.22.0.30 10.22.0.40 10.22.0.50)

require_root() {
    if [[ ${EUID} -ne 0 ]]; then
        echo "Run this instructor helper as root." >&2
        exit 1
    fi
}

require_commands() {
    local command_name

    for command_name in awk conntrack grep ip ovs-appctl ovs-ofctl ovs-vsctl ping sysctl; do
        if ! command -v "${command_name}" >/dev/null 2>&1; then
            echo "Required command not found: ${command_name}" >&2
            exit 1
        fi
    done
}

namespace_exists() {
    ip netns list | awk '{print $1}' | grep -Fxq "$1"
}

link_exists() {
    ip link show dev "$1" >/dev/null 2>&1
}

delete_link_if_present() {
    local name=$1

    if link_exists "${name}" && ! ip link del "${name}" 2>/dev/null; then
        if link_exists "${name}"; then
            echo "Could not remove Lab 22 interface ${name}." >&2
            return 1
        fi
    fi
}

bridge_exists() {
    ovs-vsctl br-exists "${BRIDGE}" >/dev/null 2>&1
}

interface_row_exists() {
    ovs-vsctl --data=bare --no-heading --columns=name \
        find Interface "name=$1" | grep -Fxq "$1"
}

zone_is_empty() {
    local output

    output=$(conntrack -L -w "$1" 2>/dev/null)
    [[ -z ${output} ]]
}

assert_clean() {
    local collision=0 name zone

    if bridge_exists; then
        echo "Collision: bridge ${BRIDGE} exists." >&2
        collision=1
    fi
    for name in "${NAMESPACES[@]}" "${UNDERLAY_NS}"; do
        if namespace_exists "${name}"; then
            echo "Collision: namespace ${name} exists." >&2
            collision=1
        fi
    done
    for name in "${HOST_PORTS[@]}" "${NS_PORTS[@]}" \
        "${UNDERLAY_HOST_PORT}" "${UNDERLAY_NS_PORT}"; do
        if link_exists "${name}"; then
            echo "Collision: interface ${name} exists." >&2
            collision=1
        fi
    done
    for name in "${HOST_PORTS[@]}" "${TUNNEL_PORT}"; do
        if interface_row_exists "${name}"; then
            echo "Collision: OVSDB Interface row ${name} exists." >&2
            collision=1
        fi
    done
    for zone in "${ZONES[@]}"; do
        if ! zone_is_empty "${zone}"; then
            echo "Collision: conntrack zone ${zone} is not empty." >&2
            collision=1
        fi
    done
    if (( collision != 0 )); then
        echo "No objects were changed." >&2
        return 1
    fi
}

build_endpoint() {
    local index=$1
    local namespace=${NAMESPACES[index]}
    local host_port=${HOST_PORTS[index]}
    local namespace_port=${NS_PORTS[index]}
    local ofport=$((index + 1))

    ip netns add "${namespace}"
    ip link add "${host_port}" type veth peer name "${namespace_port}"
    ip link set "${namespace_port}" netns "${namespace}"
    sysctl -qw "net.ipv6.conf.${host_port}.disable_ipv6=1"
    ip netns exec "${namespace}" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    ip netns exec "${namespace}" sysctl -qw net.ipv6.conf.default.disable_ipv6=1
    ip netns exec "${namespace}" sysctl -qw \
        "net.ipv6.conf.${namespace_port}.disable_ipv6=1"
    ovs-vsctl add-port "${BRIDGE}" "${host_port}" -- \
        set Interface "${host_port}" "ofport_request=${ofport}"
    ip link set "${host_port}" up
    ip netns exec "${namespace}" ip link set lo up
    ip netns exec "${namespace}" ip link set "${namespace_port}" \
        address "${MACS[index]}"
    ip netns exec "${namespace}" ip addr add "${IPS[index]}/24" \
        dev "${namespace_port}"
    ip netns exec "${namespace}" ip link set "${namespace_port}" up
}

build_underlay() {
    ip netns add "${UNDERLAY_NS}"
    ip link add "${UNDERLAY_HOST_PORT}" type veth peer name "${UNDERLAY_NS_PORT}"
    ip link set "${UNDERLAY_NS_PORT}" netns "${UNDERLAY_NS}"
    sysctl -qw "net.ipv6.conf.${UNDERLAY_HOST_PORT}.disable_ipv6=1"
    ip netns exec "${UNDERLAY_NS}" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    ip addr add "${UNDERLAY_LOCAL}/24" dev "${UNDERLAY_HOST_PORT}"
    ip link set "${UNDERLAY_HOST_PORT}" up
    ip netns exec "${UNDERLAY_NS}" ip link set lo up
    ip netns exec "${UNDERLAY_NS}" ip addr add "${UNDERLAY_REMOTE}/24" \
        dev "${UNDERLAY_NS_PORT}"
    ip netns exec "${UNDERLAY_NS}" ip link set "${UNDERLAY_NS_PORT}" up
    ovs-vsctl add-port "${BRIDGE}" "${TUNNEL_PORT}" -- \
        set Interface "${TUNNEL_PORT}" type=geneve \
        "options:remote_ip=${UNDERLAY_REMOTE}" options:key=flow ofport_request=5
}

pin_neighbours() {
    ip netns exec ns22-src ip neigh replace 10.22.0.30 \
        lladdr 00:00:00:22:00:30 dev p22-src nud permanent
    ip netns exec ns22-src ip neigh replace 10.22.0.40 \
        lladdr 00:00:00:22:00:40 dev p22-src nud permanent
    ip netns exec ns22-src ip neigh replace 10.22.0.50 \
        lladdr 00:00:00:22:00:50 dev p22-src nud permanent
    ip netns exec ns22-a ip neigh replace 10.22.0.10 \
        lladdr 00:00:00:22:00:10 dev p22-a nud permanent
    ip netns exec ns22-b ip neigh replace 10.22.0.10 \
        lladdr 00:00:00:22:00:10 dev p22-b nud permanent
    ip netns exec ns22-c ip neigh replace 10.22.0.10 \
        lladdr 00:00:00:22:00:10 dev p22-c nud permanent
}

verify() {
    local actual index zone

    bridge_exists || {
        echo "Missing bridge ${BRIDGE}." >&2
        return 1
    }
    [[ $(ovs-vsctl get Bridge "${BRIDGE}" fail_mode) == secure ]]
    [[ $(ovs-vsctl get Bridge "${BRIDGE}" datapath_type) == system ]]
    ovs-vsctl get Bridge "${BRIDGE}" protocols | grep -qw "${OPENFLOW}"
    [[ $(ovs-vsctl get Bridge "${BRIDGE}" controller) == '[]' ]]

    for index in "${!NAMESPACES[@]}"; do
        namespace_exists "${NAMESPACES[index]}"
        link_exists "${HOST_PORTS[index]}"
        actual=$(ovs-vsctl get Interface "${HOST_PORTS[index]}" ofport)
        [[ ${actual} == $((index + 1)) ]]
        ip netns exec "${NAMESPACES[index]}" ip -4 -o addr show \
            dev "${NS_PORTS[index]}" | grep -Fq "${IPS[index]}/24"
        [[ $(sysctl -n "net.ipv6.conf.${HOST_PORTS[index]}.disable_ipv6") == 1 ]]
        [[ $(ip netns exec "${NAMESPACES[index]}" \
            sysctl -n net.ipv6.conf.all.disable_ipv6) == 1 ]]
    done
    ip netns exec ns22-src ip -4 -o addr show dev p22-src | \
        grep -Fq "${SECOND_SOURCE_IP}/24"
    namespace_exists "${UNDERLAY_NS}"
    link_exists "${UNDERLAY_HOST_PORT}"
    [[ $(ovs-vsctl get Interface "${TUNNEL_PORT}" ofport) == 5 ]]
    ping -q -c 1 -W 1 "${UNDERLAY_REMOTE}" >/dev/null
    ip netns exec ns22-a ip neigh show 10.22.0.10 dev p22-a | \
        grep -Fq '00:00:00:22:00:10 PERMANENT'
    ip netns exec ns22-b ip neigh show 10.22.0.10 dev p22-b | \
        grep -Fq '00:00:00:22:00:10 PERMANENT'
    ip netns exec ns22-c ip neigh show 10.22.0.10 dev p22-c | \
        grep -Fq '00:00:00:22:00:10 PERMANENT'
    for zone in "${ZONES[@]}"; do
        zone_is_empty "${zone}"
    done

    echo "Verified ${BRIDGE}: secure, ${OPENFLOW}, system datapath, no controller, ofports 1 through 5, all addresses, underlay reachability, and empty reserved zones."
}

up() {
    local index

    assert_clean
    trap 'echo "Setup failed; run down to remove only Lab 22 objects." >&2' ERR
    ovs-vsctl add-br "${BRIDGE}" -- set Bridge "${BRIDGE}" \
        fail_mode=secure "protocols=${OPENFLOW}" datapath_type=system
    for index in "${!NAMESPACES[@]}"; do
        build_endpoint "${index}"
    done
    ip netns exec ns22-src ip addr add "${SECOND_SOURCE_IP}/24" dev p22-src
    build_underlay
    pin_neighbours
    verify
    trap - ERR
    echo "Lab 22 topology is up. No experiment flows were installed."
}

flush_zone() {
    local zone=$1 output

    if output=$(conntrack -L -w "${zone}" 2>/dev/null) && [[ -n ${output} ]]; then
        if ovs-appctl dpctl/show >/dev/null 2>&1; then
            ovs-appctl dpctl/flush-conntrack "zone=${zone}"
        else
            conntrack -D -w "${zone}" >/dev/null
        fi
    fi
    zone_is_empty "${zone}"
}

down() {
    local name zone

    if bridge_exists; then
        ovs-ofctl "-O${OPENFLOW}" del-flows "${BRIDGE}" || true
        ovs-ofctl "-O${OPENFLOW}" del-groups "${BRIDGE}" || true
        ovs-ofctl "-O${OPENFLOW}" del-tlv-map "${BRIDGE}" || true
    fi
    for zone in "${ZONES[@]}"; do
        flush_zone "${zone}"
    done
    if bridge_exists; then
        ovs-vsctl --if-exists del-br "${BRIDGE}"
    fi
    for name in "${NAMESPACES[@]}" "${UNDERLAY_NS}"; do
        if namespace_exists "${name}"; then
            ip netns del "${name}"
        fi
    done
    for name in "${HOST_PORTS[@]}" "${NS_PORTS[@]}" \
        "${UNDERLAY_HOST_PORT}" "${UNDERLAY_NS_PORT}"; do
        delete_link_if_present "${name}"
    done
    assert_clean
    echo "Lab 22 topology, bridge-owned groups and TLV mappings, and reserved-zone entries are absent."
}

status() {
    local zone

    echo "== bridge =="
    if bridge_exists; then
        ovs-vsctl show
        ovs-ofctl "-O${OPENFLOW}" dump-flows "${BRIDGE}"
        ovs-ofctl "-O${OPENFLOW}" dump-groups "${BRIDGE}"
        ovs-ofctl "-O${OPENFLOW}" dump-tlv-map "${BRIDGE}"
    else
        echo "${BRIDGE} absent"
    fi
    echo "== namespaces =="
    ip netns list
    echo "== reserved conntrack zones =="
    for zone in "${ZONES[@]}"; do
        echo "zone ${zone}"
        conntrack -L -w "${zone}" 2>&1 || true
    done
}

usage() {
    echo "Usage: $0 {up|verify|status|down}" >&2
    exit 1
}

main() {
    require_root
    require_commands

    case "${1:-}" in
        up) up ;;
        verify) verify ;;
        status) status ;;
        down) down ;;
        *) usage ;;
    esac
}

main "$@"
