#!/usr/bin/env bash
#
# Instructor helper for Lab 23. Students type the commands in LAB.md instead
# of invoking this file.

set -euo pipefail

readonly BRIDGE=br-reg
readonly BRIDGE2=br-reg2
readonly OPENFLOW=OpenFlow15
readonly -a NAMESPACES=(ns-a ns-b ns-c ns-d)
readonly -a HOST_PORTS=(v-a v-b v-c v-d)
readonly -a NS_PORTS=(p-a p-b p-c p-d)
readonly -a MACS=(00:00:00:00:00:0a 00:00:00:00:00:0b 00:00:00:00:00:0c 00:00:00:00:00:0d)
readonly -a IPS=(10.0.0.10 10.0.0.20 10.0.0.30 10.0.0.40)

require_root() {
    if [[ ${EUID} -ne 0 ]]; then
        echo "Run this instructor helper as root." >&2
        exit 1
    fi
}

require_commands() {
    local command_name
    for command_name in awk grep ip ovs-appctl ovs-ofctl ovs-vsctl sysctl wc; do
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

bridge_exists() {
    ovs-vsctl br-exists "$1" >/dev/null 2>&1
}

delete_link_if_present() {
    local name=$1

    if link_exists "${name}" && ! ip link del "${name}" 2>/dev/null; then
        if link_exists "${name}"; then
            echo "Could not remove Lab 23 interface ${name}." >&2
            return 1
        fi
    fi
}

interface_row_exists() {
    ovs-vsctl --data=bare --no-heading --columns=name find Interface "name=$1" | \
        grep -Fxq "$1"
}

assert_no_collisions() {
    local name collision=0

    for name in "${BRIDGE}" "${BRIDGE2}"; do
        if bridge_exists "${name}"; then
            echo "Collision: OVS bridge ${name} already exists." >&2
            collision=1
        fi
    done
    for name in "${NAMESPACES[@]}"; do
        if namespace_exists "${name}"; then
            echo "Collision: network namespace ${name} already exists." >&2
            collision=1
        fi
    done
    for name in "${HOST_PORTS[@]}" "${NS_PORTS[@]}" patch0 patch1; do
        if link_exists "${name}"; then
            echo "Collision: Linux interface ${name} already exists." >&2
            collision=1
        fi
        if interface_row_exists "${name}"; then
            echo "Collision: OVSDB Interface row ${name} already exists." >&2
            collision=1
        fi
    done

    if (( collision != 0 )); then
        echo "No objects were changed. Resolve only the named lab collisions and retry." >&2
        exit 1
    fi
}

baseline() {
    echo "ip netns list"
    ip netns list
    echo "ovs-vsctl show"
    ovs-vsctl show
    echo "ip link show type openvswitch"
    ip link show type openvswitch
    echo "ovs-appctl dpif/show"
    ovs-appctl dpif/show
    echo "exact lab-name collision check"
    assert_no_collisions
    echo "No Lab 23 name collisions found."
}

remove_lab_objects() {
    local name

    if bridge_exists "${BRIDGE}"; then
        ovs-vsctl clear Bridge "${BRIDGE}" flow_tables
    fi
    ovs-vsctl --if-exists del-br "${BRIDGE2}"
    ovs-vsctl --if-exists del-br "${BRIDGE}"
    for name in "${NAMESPACES[@]}"; do
        if namespace_exists "${name}"; then
            ip netns del "${name}"
        fi
    done
    for name in "${HOST_PORTS[@]}" "${NS_PORTS[@]}" patch0 patch1; do
        delete_link_if_present "${name}"
    done
}

verify_topology() {
    local index actual

    bridge_exists "${BRIDGE}" || { echo "Missing bridge ${BRIDGE}." >&2; return 1; }
    [[ $(ovs-vsctl get Bridge "${BRIDGE}" fail_mode) == secure ]] || {
        echo "Bridge ${BRIDGE} is not in secure fail mode." >&2
        return 1
    }
    ovs-vsctl get Bridge "${BRIDGE}" protocols | grep -qw "${OPENFLOW}" || {
        echo "Bridge ${BRIDGE} does not allow ${OPENFLOW}." >&2
        return 1
    }
    [[ $(ovs-vsctl get Bridge "${BRIDGE}" controller) == '[]' ]] || {
        echo "Bridge ${BRIDGE} unexpectedly has a controller." >&2
        return 1
    }

    for index in "${!NAMESPACES[@]}"; do
        namespace_exists "${NAMESPACES[index]}" || {
            echo "Missing namespace ${NAMESPACES[index]}." >&2
            return 1
        }
        link_exists "${HOST_PORTS[index]}" || {
            echo "Missing host port ${HOST_PORTS[index]}." >&2
            return 1
        }
        actual=$(ovs-vsctl get Interface "${HOST_PORTS[index]}" ofport)
        [[ ${actual} == $((index + 1)) ]] || {
            echo "Interface ${HOST_PORTS[index]} has ofport ${actual}, expected $((index + 1))." >&2
            return 1
        }
        [[ $(sysctl -n "net.ipv6.conf.${HOST_PORTS[index]}.disable_ipv6") == 1 ]] || {
            echo "IPv6 is not disabled on ${HOST_PORTS[index]}." >&2
            return 1
        }
        [[ $(ip netns exec "${NAMESPACES[index]}" sysctl -n net.ipv6.conf.all.disable_ipv6) == 1 ]] || {
            echo "IPv6 is not disabled in ${NAMESPACES[index]}." >&2
            return 1
        }
    done

    echo "Verified ${BRIDGE}: secure, ${OPENFLOW}, no controller, ofports 1 through 4, IPv4-only lab links."
}

verify_clean() {
    local name failed=0 dpif_output

    for name in "${BRIDGE}" "${BRIDGE2}"; do
        if bridge_exists "${name}"; then
            echo "Teardown failure: bridge ${name} remains." >&2
            failed=1
        fi
    done
    for name in "${NAMESPACES[@]}"; do
        if namespace_exists "${name}"; then
            echo "Teardown failure: namespace ${name} remains." >&2
            failed=1
        fi
    done
    for name in "${HOST_PORTS[@]}" "${NS_PORTS[@]}" patch0 patch1; do
        if link_exists "${name}"; then
            echo "Teardown failure: interface ${name} remains." >&2
            failed=1
        fi
    done
    dpif_output=$(ovs-appctl dpif/show)
    for name in "${BRIDGE}" "${BRIDGE2}" "${HOST_PORTS[@]}" patch0 patch1; do
        if grep -Eq "(^|[[:space:]])${name}([[:space:]]|:|$)" <<<"${dpif_output}"; then
            echo "Teardown failure: datapath mapping for ${name} remains." >&2
            failed=1
        fi
    done

    (( failed == 0 )) || return 1
    echo "Verified: all exact Lab 23 bridge, namespace, and interface names are absent."
}

up() {
    local index ofport

    assert_no_collisions
    trap 'echo "Setup failed; removing only Lab 23 objects created after the collision check." >&2; remove_lab_objects' ERR

    ovs-vsctl add-br "${BRIDGE}" -- set Bridge "${BRIDGE}" \
        fail_mode=secure protocols="${OPENFLOW}"

    for index in "${!NAMESPACES[@]}"; do
        ofport=$((index + 1))
        ip netns add "${NAMESPACES[index]}"
        ip link add "${HOST_PORTS[index]}" type veth peer name "${NS_PORTS[index]}"
        ip link set "${NS_PORTS[index]}" netns "${NAMESPACES[index]}"

        sysctl -qw "net.ipv6.conf.${HOST_PORTS[index]}.disable_ipv6=1"
        ip netns exec "${NAMESPACES[index]}" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
        ip netns exec "${NAMESPACES[index]}" sysctl -qw net.ipv6.conf.default.disable_ipv6=1
        ip netns exec "${NAMESPACES[index]}" sysctl -qw \
            "net.ipv6.conf.${NS_PORTS[index]}.disable_ipv6=1"

        ovs-vsctl add-port "${BRIDGE}" "${HOST_PORTS[index]}" -- \
            set Interface "${HOST_PORTS[index]}" ofport_request="${ofport}"
        ip link set "${HOST_PORTS[index]}" up
        ip netns exec "${NAMESPACES[index]}" ip link set lo up
        ip netns exec "${NAMESPACES[index]}" ip link set \
            "${NS_PORTS[index]}" address "${MACS[index]}"
        ip netns exec "${NAMESPACES[index]}" ip addr add \
            "${IPS[index]}/24" dev "${NS_PORTS[index]}"
        ip netns exec "${NAMESPACES[index]}" ip link set "${NS_PORTS[index]}" up
    done

    verify_topology
    if [[ $(ovs-ofctl -O "${OPENFLOW}" dump-flows "${BRIDGE}" | wc -l) -ne 1 ]]; then
        echo "Expected an empty secure OpenFlow table immediately after setup." >&2
        return 1
    fi
    trap - ERR
    echo "Topology ready. The ${OPENFLOW} flow table is empty."
}

down() {
    remove_lab_objects
    verify_clean
}

status() {
    echo "ip netns list"
    ip netns list
    echo "ovs-vsctl show"
    ovs-vsctl show
    echo "ip link show type openvswitch"
    ip link show type openvswitch
    echo "ovs-appctl dpif/show"
    ovs-appctl dpif/show
}

require_root
require_commands

case "${1:-}" in
    baseline) baseline ;;
    up) up ;;
    verify) verify_topology ;;
    down) down ;;
    status) status ;;
    *)
        echo "Usage: $0 {baseline|up|verify|down|status}" >&2
        exit 1
        ;;
esac
