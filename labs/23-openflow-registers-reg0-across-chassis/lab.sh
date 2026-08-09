#!/usr/bin/env bash
#
# Per-host instructor helper for Lab 23. Students type the commands in LAB.md
# instead of invoking this file.

set -euo pipefail

readonly BR=br-int
readonly GENEVE_KEY=42
readonly OPENFLOW=OpenFlow15
readonly SOURCE_COMMIT=0bea06d9957e3966d94c48873cd9afefba1c2677
readonly SOURCE_TREE=/home/engineer/ovs
readonly STATE_FILE=/tmp/lab24_vlog_state
readonly KEYS_FILE=/tmp/lab24_keys.txt
readonly RAW_LOG_A=/tmp/lab24_log_A.raw
readonly RAW_LOG_B=/tmp/lab24_log_B.raw
readonly LOG_MARK_FILE=/tmp/lab24_log_mark
readonly LOG_INODE_FILE=/tmp/lab24_log_inode
readonly -a DBG_MODULES=(ofproto_dpif_upcall ofproto_dpif_xlate dpif)

if [[ ${EUID} -eq 0 ]]; then
    SUDO=()
else
    SUDO=(sudo)
fi

run_root() {
    "${SUDO[@]}" "$@"
}

require_commands() {
    local command_name
    for command_name in awk cat chmod cut git grep ip ls modinfo nft ovs-appctl ovs-ofctl \
        ovs-vsctl ovs-vswitchd ovsdb-server pidof ping rm sed sysctl tee wc; do
        if ! command -v "${command_name}" >/dev/null 2>&1; then
            echo "Required command not found: ${command_name}" >&2
            exit 1
        fi
    done
}

ENS36_IP=$(ip -4 -brief addr show ens36 2>/dev/null | awk '{print $3}' | cut -d/ -f1)
readonly ENS36_IP

case "${ENS36_IP}" in
    10.99.99.250)
        readonly CHASSIS=A LOCAL_PORT=a-br LOCAL_NS=ns-a LOCAL_VETH=a-ns
        readonly LOCAL_MAC=00:00:00:00:00:0a LOCAL_IP=10.0.0.10
        readonly PEER_MAC=00:00:00:00:00:0b PEER_IP=10.0.0.20
        readonly REMOTE_UNDERLAY=10.99.99.249 CT_ZONE=1001 MGMT_IP=192.168.1.250
        ;;
    10.99.99.249)
        readonly CHASSIS=B LOCAL_PORT=b-br LOCAL_NS=ns-b LOCAL_VETH=b-ns
        readonly LOCAL_MAC=00:00:00:00:00:0b LOCAL_IP=10.0.0.20
        readonly PEER_MAC=00:00:00:00:00:0a PEER_IP=10.0.0.10
        readonly REMOTE_UNDERLAY=10.99.99.250 CT_ZONE=2001 MGMT_IP=192.168.1.249
        ;;
    *)
        echo "ens36 has IPv4 address '${ENS36_IP}', not a Lab 23 underlay address." >&2
        exit 1
        ;;
esac

namespace_exists() {
    ip netns list | awk '{print $1}' | grep -Fxq "$1"
}

link_exists() {
    ip link show dev "$1" >/dev/null 2>&1
}

bridge_exists() {
    run_root ovs-vsctl br-exists "$1" >/dev/null 2>&1
}

delete_link_if_present() {
    local name=$1

    if link_exists "${name}" && ! run_root ip link del "${name}" 2>/dev/null; then
        if link_exists "${name}"; then
            echo "Could not remove Lab 23 interface ${name}." >&2
            return 1
        fi
    fi
}

interface_row_exists() {
    run_root ovs-vsctl --data=bare --no-heading --columns=name \
        find Interface "name=$1" | grep -Fxq "$1"
}

log_file() {
    local pid
    pid=$(pidof ovs-vswitchd)
    run_root ls -l "/proc/${pid}/fd" 2>/dev/null | \
        awk '$NF ~ /\/ovs-vswitchd\.log$/ {print $NF; found=1; exit} END {exit !found}'
}

assert_no_collisions() {
    local name collision=0

    if bridge_exists "${BR}"; then
        echo "Collision: OVS bridge ${BR} already exists." >&2
        collision=1
    fi
    if namespace_exists "${LOCAL_NS}"; then
        echo "Collision: namespace ${LOCAL_NS} already exists." >&2
        collision=1
    fi
    for name in "${LOCAL_PORT}" "${LOCAL_VETH}" gnv0; do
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
        echo "No objects were changed. Resolve only the named Lab 23 collisions and retry." >&2
        exit 1
    fi
}

assert_no_temp_collisions() {
    local name collision=0

    for name in "${STATE_FILE}" "${KEYS_FILE}" "${RAW_LOG_A}" "${RAW_LOG_B}" "${LOG_MARK_FILE}" "${LOG_INODE_FILE}"; do
        if [[ -e ${name} ]]; then
            echo "Collision: Lab 23 temporary path ${name} already exists." >&2
            collision=1
        fi
    done
    if (( collision != 0 )); then
        echo "No objects were changed. Inspect the named files before removing them." >&2
        exit 1
    fi
}

save_debug_state() {
    local listing module file_level rate_state=enabled

    if [[ -e ${STATE_FILE} ]]; then
        echo "Refusing to overwrite existing ${STATE_FILE}. Restore or remove it deliberately." >&2
        return 1
    fi
    listing=$(run_root ovs-appctl vlog/list)
    {
        for module in "${DBG_MODULES[@]}"; do
            file_level=$(awk -v wanted="${module}" '$1 == wanted {print $4}' <<<"${listing}")
            [[ -n ${file_level} ]] || {
                echo "Could not read vlog state for ${module}." >&2
                return 1
            }
            printf '%s=%s\n' "${module}" "${file_level}"
        done
        if awk '$1 == "dpif" && /rate limiting disabled/ {found=1} END {exit !found}' <<<"${listing}"; then
            rate_state=disabled
        fi
        printf 'dpif_rate_limit=%s\n' "${rate_state}"
    } | run_root tee "${STATE_FILE}" >/dev/null
    run_root chmod 600 "${STATE_FILE}"
    echo "Saved original vlog file levels and dpif rate-limit state in ${STATE_FILE}."
}

restore_debug_state() {
    local key value listing expected_rate='' unknown_rate=0

    if [[ ! -f ${STATE_FILE} ]]; then
        echo "No saved debug state exists; no vlog setting was changed."
        return 0
    fi

    while IFS='=' read -r key value; do
        case "${key}" in
            ofproto_dpif_upcall|ofproto_dpif_xlate|dpif)
                case "${value}" in
                    OFF|EMER|ERR|WARN|INFO|DBG)
                        run_root ovs-appctl vlog/set "${key}:file:${value,,}"
                        ;;
                    *)
                        echo "Invalid saved vlog level '${value}' for ${key}." >&2
                        return 1
                        ;;
                esac
                ;;
            dpif_rate_limit)
                case "${value}" in
                    enabled)
                        run_root ovs-appctl vlog/enable-rate-limit dpif
                        expected_rate=enabled
                        ;;
                    disabled)
                        run_root ovs-appctl vlog/disable-rate-limit dpif
                        expected_rate=disabled
                        ;;
                    *)
                        echo "Invalid saved dpif rate-limit state '${value}'." >&2
                        return 1
                        ;;
                esac
                ;;
            *)
                echo "Unexpected key '${key}' in ${STATE_FILE}." >&2
                return 1
                ;;
        esac
    done < <(run_root cat "${STATE_FILE}")

    listing=$(run_root ovs-appctl vlog/list)
    while IFS='=' read -r key value; do
        case "${key}" in
            ofproto_dpif_upcall|ofproto_dpif_xlate|dpif)
                [[ $(awk -v wanted="${key}" '$1 == wanted {print $4}' <<<"${listing}") == "${value}" ]] || {
                    echo "Vlog restoration verification failed for ${key}." >&2
                    return 1
                }
                ;;
            dpif_rate_limit) ;;
            *) unknown_rate=1 ;;
        esac
    done < <(run_root cat "${STATE_FILE}")
    (( unknown_rate == 0 )) || return 1
    if [[ ${expected_rate} == disabled ]]; then
        awk '$1 == "dpif" && /rate limiting disabled/ {found=1} END {exit !found}' <<<"${listing}" || {
            echo "Vlog restoration verification failed for the dpif rate limiter." >&2
            return 1
        }
    elif [[ ${expected_rate} == enabled ]]; then
        if awk '$1 == "dpif" && /rate limiting disabled/ {found=1} END {exit !found}' <<<"${listing}"; then
            echo "Vlog restoration verification failed for the dpif rate limiter." >&2
            return 1
        fi
    fi
    run_root rm -f "${STATE_FILE}"
    echo "Restored and verified captured vlog and dpif rate-limit state."
}

show_provenance() {
    command -v ovs-vswitchd ovsdb-server ovs-vsctl ovs-ofctl ovs-appctl
    ovs-vswitchd --version | sed -n '1,2p'
    ovsdb-server --version | sed -n '1,2p'
    ovs-vsctl --version | sed -n '1,2p'
    ovs-ofctl --version | sed -n '1,2p'
    run_root ovs-appctl version
    uname -r
    run_root modinfo -n openvswitch
    run_root ovs-appctl dpif/show
    [[ $(git -C "${SOURCE_TREE}" describe --tags --exact-match HEAD) == v2.17.9 ]] || {
        echo "Source tree ${SOURCE_TREE} is not at tag v2.17.9." >&2
        return 1
    }
    [[ $(git -C "${SOURCE_TREE}" rev-parse HEAD) == "${SOURCE_COMMIT}" ]] || {
        echo "Source tree ${SOURCE_TREE} is not at audited commit ${SOURCE_COMMIT}." >&2
        return 1
    }
    echo "Source tag: v2.17.9"
    echo "Source commit: ${SOURCE_COMMIT}"
}

baseline() {
    echo "Chassis ${CHASSIS}: management ${MGMT_IP} on ens33, underlay ${ENS36_IP} on ens36"
    echo "ip netns list"
    run_root ip netns list
    echo "ovs-vsctl show"
    run_root ovs-vsctl show
    echo "ip link show type openvswitch"
    run_root ip link show type openvswitch
}

preflight() {
    local selected_log ct_output management_ip route_output underlay_mtu

    baseline
    assert_no_collisions
    assert_no_temp_collisions
    echo "provenance"
    show_provenance
    echo "management and underlay addresses"
    ip -4 -brief addr show dev ens33
    ip -4 -brief addr show dev ens36
    management_ip=$(ip -4 -brief addr show dev ens33 | awk '{print $3}' | cut -d/ -f1)
    [[ ${management_ip} == "${MGMT_IP}" ]] || {
        echo "ens33 has management address ${management_ip}, expected ${MGMT_IP}." >&2
        return 1
    }
    route_output=$(ip route get "${REMOTE_UNDERLAY}")
    printf '%s\n' "${route_output}"
    grep -qw 'dev ens36' <<<"${route_output}" || {
        echo "The underlay route to ${REMOTE_UNDERLAY} does not select ens36." >&2
        return 1
    }
    ping -c 1 -W 1 "${REMOTE_UNDERLAY}"
    ip -o link show dev ens36
    underlay_mtu=$(ip -o link show dev ens36 | awk '{for (i=1; i<=NF; i++) if ($i == "mtu") {print $(i+1); exit}}')
    [[ ${underlay_mtu} == 1500 ]] || {
        echo "ens36 MTU is ${underlay_mtu}, expected the validated Lab 23 value 1500." >&2
        return 1
    }
    echo "UDP 6081 firewall rules, if explicitly present"
    if run_root nft list ruleset 2>/dev/null | grep -E '6081|geneve'; then
        :
    else
        echo "No nftables rule explicitly mentions UDP 6081 or Geneve."
    fi
    echo "Lab conntrack zone ${CT_ZONE}"
    if ct_output=$(run_root ovs-appctl dpctl/dump-conntrack "zone=${CT_ZONE}" 2>&1); then
        printf '%s' "${ct_output}"
    elif grep -q 'no datapaths exist' <<<"${ct_output}"; then
        echo "No datapath exists, so zone ${CT_ZONE} cannot contain an OVS conntrack entry."
    else
        printf '%s\n' "${ct_output}" >&2
        return 1
    fi
    selected_log=$(log_file) || {
        echo "ovs-vswitchd has no open file ending in ovs-vswitchd.log." >&2
        return 1
    }
    echo "ovs-vswitchd file log: ${selected_log}"
    run_root test -r "${selected_log}"
    echo "No Lab 23 collisions found; underlay and log preflight passed."
}

remove_topology() {
    local name

    run_root ovs-vsctl --if-exists del-br "${BR}"
    if namespace_exists "${LOCAL_NS}"; then
        run_root ip netns del "${LOCAL_NS}"
    fi
    for name in "${LOCAL_PORT}" "${LOCAL_VETH}" gnv0; do
        delete_link_if_present "${name}"
    done
}

verify_topology() {
    local local_ofport geneve_ofport

    bridge_exists "${BR}" || { echo "Missing bridge ${BR}." >&2; return 1; }
    [[ $(run_root ovs-vsctl get Bridge "${BR}" fail_mode) == secure ]] || {
        echo "Bridge ${BR} is not in secure fail mode." >&2
        return 1
    }
    run_root ovs-vsctl get Bridge "${BR}" protocols | grep -qw "${OPENFLOW}" || {
        echo "Bridge ${BR} does not allow ${OPENFLOW}." >&2
        return 1
    }
    [[ $(run_root ovs-vsctl get Bridge "${BR}" controller) == '[]' ]] || {
        echo "Bridge ${BR} unexpectedly has a controller." >&2
        return 1
    }
    namespace_exists "${LOCAL_NS}" || { echo "Missing namespace ${LOCAL_NS}." >&2; return 1; }
    local_ofport=$(run_root ovs-vsctl get Interface "${LOCAL_PORT}" ofport)
    geneve_ofport=$(run_root ovs-vsctl get Interface gnv0 ofport)
    [[ ${local_ofport} == 1 ]] || {
        echo "Interface ${LOCAL_PORT} has ofport ${local_ofport}, expected 1." >&2
        return 1
    }
    [[ ${geneve_ofport} == 10 ]] || {
        echo "Interface gnv0 has ofport ${geneve_ofport}, expected 10." >&2
        return 1
    }
    [[ $(run_root sysctl -n "net.ipv6.conf.${LOCAL_PORT}.disable_ipv6") == 1 ]] || {
        echo "IPv6 is not disabled on ${LOCAL_PORT}." >&2
        return 1
    }
    [[ $(run_root ip netns exec "${LOCAL_NS}" sysctl -n net.ipv6.conf.all.disable_ipv6) == 1 ]] || {
        echo "IPv6 is not disabled in ${LOCAL_NS}." >&2
        return 1
    }
    echo "Verified Chassis ${CHASSIS}: secure ${BR}, ${OPENFLOW}, no controller, local ofport 1, Geneve ofport 10."
}

verify_clean() {
    local name failed=0 ct_output dpif_output

    if bridge_exists "${BR}"; then
        echo "Teardown failure: bridge ${BR} remains." >&2
        failed=1
    fi
    if namespace_exists "${LOCAL_NS}"; then
        echo "Teardown failure: namespace ${LOCAL_NS} remains." >&2
        failed=1
    fi
    for name in "${LOCAL_PORT}" "${LOCAL_VETH}" gnv0; do
        if link_exists "${name}"; then
            echo "Teardown failure: interface ${name} remains." >&2
            failed=1
        fi
    done
    dpif_output=$(run_root ovs-appctl dpif/show)
    for name in "${BR}" "${LOCAL_PORT}" gnv0; do
        if grep -Eq "(^|[[:space:]])${name}([[:space:]]|:|$)" <<<"${dpif_output}"; then
            echo "Teardown failure: datapath mapping for ${name} remains." >&2
            failed=1
        fi
    done
    if ct_output=$(run_root ovs-appctl dpctl/dump-conntrack "zone=${CT_ZONE}" 2>&1); then
        if [[ -n ${ct_output} ]]; then
            echo "Teardown failure: conntrack zone ${CT_ZONE} is not empty:" >&2
            printf '%s\n' "${ct_output}" >&2
            failed=1
        fi
    elif ! grep -q 'no datapaths exist' <<<"${ct_output}"; then
        echo "Could not verify conntrack zone ${CT_ZONE}:" >&2
        printf '%s\n' "${ct_output}" >&2
        failed=1
    fi
    for name in "${STATE_FILE}" "${KEYS_FILE}" "${RAW_LOG_A}" "${RAW_LOG_B}" "${LOG_MARK_FILE}" "${LOG_INODE_FILE}"; do
        if [[ -e ${name} ]]; then
            echo "Teardown failure: temporary file ${name} remains." >&2
            failed=1
        fi
    done
    (( failed == 0 )) || return 1
    echo "Verified Chassis ${CHASSIS}: exact lab objects, zone ${CT_ZONE}, and temporary files are absent."
}

up() {
    assert_no_collisions
    trap 'echo "Setup failed; removing only Lab 23 objects created after the collision check." >&2; remove_topology' ERR

    run_root ovs-vsctl add-br "${BR}" -- set Bridge "${BR}" \
        fail_mode=secure protocols="${OPENFLOW}"
    run_root ip netns add "${LOCAL_NS}"
    run_root ip link add "${LOCAL_VETH}" type veth peer name "${LOCAL_PORT}"
    run_root ip link set "${LOCAL_VETH}" netns "${LOCAL_NS}"

    run_root sysctl -qw "net.ipv6.conf.${LOCAL_PORT}.disable_ipv6=1"
    run_root ip netns exec "${LOCAL_NS}" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    run_root ip netns exec "${LOCAL_NS}" sysctl -qw net.ipv6.conf.default.disable_ipv6=1
    run_root ip netns exec "${LOCAL_NS}" sysctl -qw \
        "net.ipv6.conf.${LOCAL_VETH}.disable_ipv6=1"

    run_root ip netns exec "${LOCAL_NS}" ip link set lo up
    run_root ip netns exec "${LOCAL_NS}" ip link set "${LOCAL_VETH}" address "${LOCAL_MAC}"
    run_root ip netns exec "${LOCAL_NS}" ip addr add "${LOCAL_IP}/24" dev "${LOCAL_VETH}"
    run_root ip netns exec "${LOCAL_NS}" ip link set "${LOCAL_VETH}" up
    run_root ovs-vsctl add-port "${BR}" "${LOCAL_PORT}" -- \
        set Interface "${LOCAL_PORT}" ofport_request=1
    run_root ip link set "${LOCAL_PORT}" up

    run_root ovs-vsctl add-port "${BR}" gnv0 -- set Interface gnv0 \
        type=geneve options:remote_ip="${REMOTE_UNDERLAY}" \
        options:key="${GENEVE_KEY}" ofport_request=10
    run_root ip netns exec "${LOCAL_NS}" ip neigh replace "${PEER_IP}" \
        lladdr "${PEER_MAC}" dev "${LOCAL_VETH}" nud permanent

    verify_topology
    if [[ $(run_root ovs-ofctl -O "${OPENFLOW}" dump-flows "${BR}" | wc -l) -ne 1 ]]; then
        echo "Expected an empty secure OpenFlow table immediately after setup." >&2
        return 1
    fi
    trap - ERR
    echo "Chassis ${CHASSIS} topology ready. The ${OPENFLOW} flow table is empty."
}

debug_on() {
    local module selected_log

    selected_log=$(log_file) || {
        echo "ovs-vswitchd file logging is not available." >&2
        return 1
    }
    save_debug_state
    trap 'echo "DEBUG setup failed; restoring captured vlog state." >&2; restore_debug_state' ERR
    for module in "${DBG_MODULES[@]}"; do
        run_root ovs-appctl vlog/set "${module}:file:dbg"
    done
    run_root ovs-appctl vlog/disable-rate-limit dpif
    echo "Debug file: ${selected_log}"
    run_root ovs-appctl vlog/list | grep -E '^(dpif|ofproto_dpif_upcall|ofproto_dpif_xlate) '
    trap - ERR
}

down() {
    local flush_output

    if bridge_exists "${BR}"; then
        run_root ovs-ofctl -O "${OPENFLOW}" del-flows "${BR}"
        run_root ovs-ofctl -O "${OPENFLOW}" del-tlv-map "${BR}"
    fi
    if flush_output=$(run_root ovs-appctl dpctl/flush-conntrack "zone=${CT_ZONE}" 2>&1); then
        :
    elif ! grep -q 'no datapaths exist' <<<"${flush_output}"; then
        printf '%s\n' "${flush_output}" >&2
        return 1
    fi
    remove_topology
    restore_debug_state
    run_root rm -f "${KEYS_FILE}" "${RAW_LOG_A}" "${RAW_LOG_B}" "${LOG_MARK_FILE}" "${LOG_INODE_FILE}"
    verify_clean
}

status() {
    baseline
    run_root ovs-appctl dpif/show
    run_root ovs-appctl dpctl/show || true
    run_root ovs-appctl dpctl/dump-conntrack "zone=${CT_ZONE}" || true
}

require_commands

case "${1:-}" in
    baseline) baseline ;;
    preflight) preflight ;;
    up) up ;;
    verify) verify_topology ;;
    debug-on) debug_on ;;
    debug-off) restore_debug_state ;;
    down) down ;;
    status) status ;;
    *)
        echo "Usage: $0 {baseline|preflight|up|verify|debug-on|debug-off|down|status}" >&2
        exit 1
        ;;
esac
