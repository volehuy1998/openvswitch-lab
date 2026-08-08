#!/usr/bin/env bash
#
# Instructor-only topology helper for Lab 25. Students type the individual
# commands in LAB.md. This helper installs no experiment flows and creates no
# traffic generators.

set -euo pipefail

readonly BRIDGE=br-need
readonly OPENFLOW=OpenFlow15
readonly TUNNEL_PORT=gnv0
readonly UNDERLAY_LOCAL=10.90.24.1
readonly UNDERLAY_REMOTE=10.90.24.2
readonly SECOND_SOURCE_IP=10.24.0.20
readonly UNDERLAY_NS=ns-need-und
readonly UNDERLAY_HOST_PORT=n-need-und
readonly UNDERLAY_NS_PORT=p-need-und
readonly -a ZONES=(2410 2420)
# Every directory the experiments create with mktemp -d shares this prefix, so
# teardown can find them without being told which run created which one.
readonly WORK_PREFIX=/tmp/reg-cost-
readonly -a NAMESPACES=(ns-need-src ns-need-a ns-need-b ns-need-c)
readonly -a HOST_PORTS=(n-need-src n-need-a n-need-b n-need-c)
readonly -a NS_PORTS=(p-need-src p-need-a p-need-b p-need-c)
readonly -a MACS=(
    00:00:00:24:00:10
    00:00:00:24:00:30
    00:00:00:24:00:40
    00:00:00:24:00:50
)
readonly -a IPS=(10.24.0.10 10.24.0.30 10.24.0.40 10.24.0.50)

require_root() {
    if [[ ${EUID} -ne 0 ]]; then
        echo "Run this instructor helper as root." >&2
        exit 1
    fi
}

require_commands() {
    local command_name

    for command_name in awk conntrack find grep ip ls ovs-appctl ovs-ofctl \
        ovs-vsctl ping python3 rmdir stat sysctl tcpdump; do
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
            echo "Could not remove Lab 25 interface ${name}." >&2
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
    ip netns exec "${UNDERLAY_NS}" sysctl -qw net.ipv6.conf.default.disable_ipv6=1
    ip netns exec "${UNDERLAY_NS}" sysctl -qw \
        "net.ipv6.conf.${UNDERLAY_NS_PORT}.disable_ipv6=1"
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

# Static neighbour entries in both directions, so no experiment depends on ARP
# resolving through whatever pipeline that experiment happens to have installed.
#
# The forward entries let the source namespace reach each endpoint. The reverse
# entries let each endpoint answer the source. Both source addresses are pinned
# because the experiments alternate between them and both resolve to one MAC on
# one interface, which is the property the topology relies on.
#
# Without the reverse entries, any experiment whose evidence depends on an
# endpoint originating a reply fails from a clean baseline: the endpoint has no
# entry for the source, so it broadcasts an ARP request that a policy pipeline
# with no ARP rule silently drops.
pin_neighbours() {
    local index

    for index in 1 2 3; do
        ip netns exec "${NAMESPACES[0]}" ip neigh replace "${IPS[index]}" \
            lladdr "${MACS[index]}" dev "${NS_PORTS[0]}" nud permanent
        ip netns exec "${NAMESPACES[index]}" ip neigh replace "${IPS[0]}" \
            lladdr "${MACS[0]}" dev "${NS_PORTS[index]}" nud permanent
        ip netns exec "${NAMESPACES[index]}" ip neigh replace \
            "${SECOND_SOURCE_IP}" lladdr "${MACS[0]}" \
            dev "${NS_PORTS[index]}" nud permanent
    done
}

verify_neighbours() {
    local index

    for index in 1 2 3; do
        ip netns exec "${NAMESPACES[0]}" ip neigh show dev "${NS_PORTS[0]}" | \
            grep -Fq "${IPS[index]} lladdr ${MACS[index]} PERMANENT"
        ip netns exec "${NAMESPACES[index]}" ip neigh show \
            dev "${NS_PORTS[index]}" | \
            grep -Fq "${IPS[0]} lladdr ${MACS[0]} PERMANENT"
        ip netns exec "${NAMESPACES[index]}" ip neigh show \
            dev "${NS_PORTS[index]}" | \
            grep -Fq "${SECOND_SOURCE_IP} lladdr ${MACS[0]} PERMANENT"
    done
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
    done
    ip netns exec ns-need-src ip -4 -o addr show dev p-need-src | \
        grep -Fq "${SECOND_SOURCE_IP}/24"
    namespace_exists "${UNDERLAY_NS}"
    link_exists "${UNDERLAY_HOST_PORT}"
    [[ $(ovs-vsctl get Interface "${TUNNEL_PORT}" ofport) == 5 ]]
    ping -q -c 1 -W 1 "${UNDERLAY_REMOTE}" >/dev/null
    verify_neighbours
    for zone in "${ZONES[@]}"; do
        zone_is_empty "${zone}"
    done

    echo "Verified ${BRIDGE}: secure, ${OPENFLOW}, system datapath, no controller, ofports 1 through 5, all addresses, underlay reachability, forward and reverse permanent neighbours, and empty reserved zones."
}

up() {
    local index

    assert_clean
    trap 'echo "Setup failed; run down to remove only Lab 25 objects." >&2' ERR
    ovs-vsctl add-br "${BRIDGE}" -- set Bridge "${BRIDGE}" \
        fail_mode=secure "protocols=${OPENFLOW}" datapath_type=system
    for index in "${!NAMESPACES[@]}"; do
        build_endpoint "${index}"
    done
    ip netns exec ns-need-src ip addr add "${SECOND_SOURCE_IP}/24" dev p-need-src
    build_underlay
    pin_neighbours
    verify
    trap - ERR
    echo "Lab 25 topology is up. No experiment flows were installed."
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

# Remove the flow manifests and audit files the experiments generate, and then
# the directories that held them.
#
# Deliberately conservative, because this runs as root. The prefix is refused
# unless it is a non-empty path under /tmp. Each candidate must be a directory,
# must be owned by uid 0, and must not be a symlink. Only the generated file
# extensions are removed, and the directory itself goes with rmdir rather than
# rm -r, so anything unexpected inside blocks removal loudly instead of being
# destroyed silently.
remove_generated_work() {
    local candidate leftover removed=0

    if [[ -z ${WORK_PREFIX} || ${WORK_PREFIX} != /tmp/?* ]]; then
        echo "Refusing to clean generated work: unsafe prefix '${WORK_PREFIX}'." >&2
        return 1
    fi

    for candidate in "${WORK_PREFIX}"*; do
        [[ -e ${candidate} ]] || continue
        if [[ -L ${candidate} || ! -d ${candidate} ]]; then
            echo "Skipping ${candidate}: not a plain directory." >&2
            continue
        fi
        if [[ $(stat -c %u -- "${candidate}") != 0 ]]; then
            echo "Skipping ${candidate}: not owned by root." >&2
            continue
        fi
        find "${candidate}" -maxdepth 1 -type f \
            \( -name '*.flows' -o -name '*.manifest.json' -o -name '*.txt' \
            -o -name '*.py' -o -name '*.pcap' -o -name '*.json' \) \
            -delete
        if ! rmdir -- "${candidate}" 2>/dev/null; then
            leftover=$(ls -A -- "${candidate}" | tr '\n' ' ')
            echo "Left ${candidate} in place; unexpected contents: ${leftover}" >&2
            continue
        fi
        removed=$((removed + 1))
    done

    echo "Removed ${removed} generated work directory or directories under ${WORK_PREFIX}."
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
    remove_generated_work
    assert_clean
    echo "Lab 25 topology, bridge-owned groups and TLV mappings, reserved-zone entries, and generated work directories are absent."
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
