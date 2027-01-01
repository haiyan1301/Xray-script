#!/usr/bin/env bash
set -euo pipefail

readonly CONFIG_DIR="${XRAY_LAN_DIR:-/usr/local/etc/xray-lan}"
readonly META_FILE="${CONFIG_DIR}/site.json"
readonly STATE_FILE="${XRAY_LAN_STATE_FILE:-/run/xray-lan-network.state}"
readonly ROUTE_STATE_FILE="${XRAY_LAN_ROUTE_STATE_FILE:-/run/xray-lan-routes.state}"
# 本次放行的 FORWARD 规则（每行一条 iptables 参数串）。与 STATE_FILE 分开存放，
# 避免混入 sysctl 状态文件。
readonly FORWARD_STATE_FILE="${XRAY_LAN_FORWARD_STATE_FILE:-/run/xray-lan-forward.state}"
readonly FIREWALLD_STATE_FILE="${XRAY_LAN_FIREWALLD_STATE_FILE:-/run/xray-lan-firewalld.state}"
readonly NFT_STATE_FILE="${XRAY_LAN_NFT_STATE_FILE:-/run/xray-lan-nft.state}"

[[ -r "${META_FILE}" ]] || { echo "Missing ${META_FILE}" >&2; exit 1; }

TUN_NAME="$(jq -r '.tunName // ""' "${META_FILE}")"
MODE="$(jq -r '.mode // "host"' "${META_FILE}")"
LAN_INTERFACE="$(jq -r '.lanInterface // ""' "${META_FILE}")"
[[ "${TUN_NAME}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$ ]] || { echo "Invalid tunName: ${TUN_NAME}" >&2; exit 1; }
if [[ -n "${LAN_INTERFACE}" && ! "${LAN_INTERFACE}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,14}$ ]]; then
    echo "Invalid lanInterface: ${LAN_INTERFACE}" >&2
    exit 1
fi
mapfile -t REMOTE_CIDRS < <(jq -r '.remoteCidrs[]?' "${META_FILE}")
FORWARD_SPEC_LAN_TO_TUN=()
FORWARD_SPEC_TUN_TO_LAN=()

function wait_for_tun() {
    local attempt
    for ((attempt = 0; attempt < 100; attempt++)); do
        ip link show dev "${TUN_NAME}" >/dev/null 2>&1 && return 0
        sleep 0.1
    done
    echo "TUN interface ${TUN_NAME} was not created" >&2
    return 1
}

function forward_rule_specs() {
    FORWARD_SPEC_LAN_TO_TUN=(-i "${LAN_INTERFACE}" -o "${TUN_NAME}" -m comment --comment xray-lan -j ACCEPT)
    # ESTABLISHED,RELATED 是 iptables 的单个参数值，不是数组元素分隔符（shellcheck 误报）
    # shellcheck disable=SC2054
    FORWARD_SPEC_TUN_TO_LAN=(-i "${TUN_NAME}" -o "${LAN_INTERFACE}" -m conntrack --ctstate ESTABLISHED,RELATED -m comment --comment xray-lan -j ACCEPT)
}

function firewalld_is_running() {
    command -v firewall-cmd >/dev/null 2>&1 &&
        [[ "$(LC_ALL=C firewall-cmd --state 2>/dev/null || true)" == "running" ]]
}

# 从状态文件中删除一条已记录（或已回收）的规则参数串。
function forward_state_drop() {
    local spec="$1" line
    local -a kept=()

    [[ -r "${FORWARD_STATE_FILE}" ]] || return 0
    while IFS= read -r line; do
        if [[ -n "${line}" && "${line}" != "${spec}" ]]; then
            kept+=("${line}")
        fi
    done <"${FORWARD_STATE_FILE}"
    if ((${#kept[@]})); then
        if printf '%s\n' "${kept[@]}" >"${FORWARD_STATE_FILE}.tmp" &&
            mv -fT -- "${FORWARD_STATE_FILE}.tmp" "${FORWARD_STATE_FILE}"; then
            return 0
        fi
        rm -f -- "${FORWARD_STATE_FILE}.tmp"
        return 1
    else
        rm -f -- "${FORWARD_STATE_FILE}"
    fi
}

function nft_state_drop() {
    local entry="$1" line
    local -a kept=()

    [[ -r "${NFT_STATE_FILE}" ]] || return 0
    while IFS= read -r line; do
        if [[ -n "${line}" && "${line}" != "${entry}" ]]; then
            kept+=("${line}")
        fi
    done <"${NFT_STATE_FILE}"
    if ((${#kept[@]})); then
        if printf '%s\n' "${kept[@]}" >"${NFT_STATE_FILE}.tmp" &&
            mv -fT -- "${NFT_STATE_FILE}.tmp" "${NFT_STATE_FILE}"; then
            return 0
        fi
        rm -f -- "${NFT_STATE_FILE}.tmp"
        return 1
    else
        rm -f -- "${NFT_STATE_FILE}"
    fi
}

# 枚举具有 policy drop 的 IPv4/双栈 forward 基链（输出: family table chain）。
# 若 iptables 已处理 ip/filter/FORWARD，或 firewalld 正在运行，则跳过各自管理的链避免重复。
function nft_list_drop_forward_chains() {
    local skip_ip_filter="${1:-0}" skip_firewalld="${2:-0}"
    nft list ruleset 2>/dev/null | awk -v skip_ip="${skip_ip_filter}" -v skip_fw="${skip_firewalld}" '
        /^table[[:space:]]+/ {
            family = $2
            table = $3
            sub(/\{.*/, "", table)
            chain = ""
            next
        }
        /^[[:space:]]*chain[[:space:]]+/ {
            chain = $2
            sub(/\{.*/, "", chain)
            next
        }
        /type[[:space:]]+filter[[:space:]]+hook[[:space:]]+forward/ && /policy[[:space:]]+drop/ {
            if (family != "ip" && family != "inet") next
            if (table == "" || chain == "") next
            if (skip_ip == "1" && family == "ip" && table == "filter" && chain == "FORWARD") next
            if (skip_fw == "1" && family == "inet" && table == "firewalld") next
            print family, table, chain
        }
    '
}

function add_firewalld_forward_rules() {
    local lan_zone='' old_tun_zone='' query_status=0 failed=0
    local key value prev_zone='' prev_tun='' prev_old_zone='' prev_tun_added='0' prev_forward_added='0'
    local write_tun_added='0' write_forward_added='0' write_prev_zone=''

    firewalld_is_running || return 0
    if [[ -f "${FIREWALLD_STATE_FILE}" ]]; then
        previous_firewalld_state="$(cat -- "${FIREWALLD_STATE_FILE}")" || return 1
    fi
    lan_zone="$(LC_ALL=C firewall-cmd --get-zone-of-interface="${LAN_INTERFACE}" 2>/dev/null || true)"
    if [[ -z "${lan_zone}" || "${lan_zone}" == "no zone" ]]; then
        lan_zone="$(LC_ALL=C firewall-cmd --get-default-zone 2>/dev/null || true)"
    fi
    [[ -n "${lan_zone}" ]] || return 0

    old_tun_zone="$(LC_ALL=C firewall-cmd --get-zone-of-interface="${TUN_NAME}" 2>/dev/null || true)"
    if [[ "${old_tun_zone}" != "${lan_zone}" ]]; then
        if [[ -n "${old_tun_zone}" && "${old_tun_zone}" != "no zone" ]]; then
            firewall-cmd --zone="${lan_zone}" --change-interface="${TUN_NAME}" >/dev/null
            firewalld_zone="${lan_zone}"
            firewalld_prev_tun_zone="${old_tun_zone}"
        else
            firewall-cmd --zone="${lan_zone}" --add-interface="${TUN_NAME}" >/dev/null
            firewalld_zone="${lan_zone}"
            firewalld_tun_added=1
        fi
    fi
    if firewall-cmd --zone="${lan_zone}" --query-forward >/dev/null 2>&1; then
        :
    else
        query_status=$?
        # 退出码 1 表示该区域尚未开启区域内转发；其它非零值可能代表旧版 firewalld 不支持 --add-forward。
        if [[ "${query_status}" -eq 1 ]]; then
            if firewall-cmd --zone="${lan_zone}" --add-forward >/dev/null; then
                firewalld_zone="${lan_zone}"
                firewalld_forward_added=1
            else
                # Record any interface change even if enabling forwarding failed.
                failed=1
            fi
        fi
    fi

    if [[ "${firewalld_tun_added}" -eq 1 || "${firewalld_forward_added}" -eq 1 || -n "${firewalld_prev_tun_zone}" ]]; then
        if [[ -r "${FIREWALLD_STATE_FILE}" ]]; then
            while IFS='=' read -r key value; do
                case "${key}" in
                zone) prev_zone="${value}" ;;
                tun) prev_tun="${value}" ;;
                prev_tun_zone) prev_old_zone="${value}" ;;
                tun_added) prev_tun_added="${value}" ;;
                forward_added) prev_forward_added="${value}" ;;
                esac
            done <"${FIREWALLD_STATE_FILE}"
        fi
        write_tun_added="${firewalld_tun_added}"
        write_forward_added="${firewalld_forward_added}"
        write_prev_zone="${firewalld_prev_tun_zone}"
        if [[ "${prev_zone}" == "${firewalld_zone}" && "${prev_tun}" == "${TUN_NAME}" ]]; then
            [[ "${prev_tun_added}" == '1' ]] && write_tun_added='1'
            [[ "${prev_forward_added}" == '1' ]] && write_forward_added='1'
            [[ -n "${prev_old_zone}" && -z "${write_prev_zone}" ]] && write_prev_zone="${prev_old_zone}"
        fi
        {
            printf 'zone=%s\n' "${firewalld_zone}"
            printf 'tun=%s\n' "${TUN_NAME}"
            printf 'prev_tun_zone=%s\n' "${write_prev_zone}"
            printf 'tun_added=%s\n' "${write_tun_added}"
            printf 'forward_added=%s\n' "${write_forward_added}"
        } >"${FIREWALLD_STATE_FILE}.tmp" && mv -fT -- "${FIREWALLD_STATE_FILE}.tmp" "${FIREWALLD_STATE_FILE}" || return 1
    fi
    return "${failed}"
}

function remove_firewalld_forward_rules() {
    local key value zone='' tun='' prev_tun_zone='' tun_added='0' forward_added='0'

    [[ -r "${FIREWALLD_STATE_FILE}" ]] || return 0
    while IFS='=' read -r key value; do
        case "${key}" in
        zone) zone="${value}" ;;
        tun) tun="${value}" ;;
        prev_tun_zone) prev_tun_zone="${value}" ;;
        tun_added) tun_added="${value}" ;;
        forward_added) forward_added="${value}" ;;
        esac
    done <"${FIREWALLD_STATE_FILE}"

    firewalld_is_running && [[ -n "${zone}" ]] || return 1
    if [[ -n "${tun}" && ( -n "${prev_tun_zone}" || "${tun_added}" == 1 ) ]]; then
        if firewall-cmd --zone="${zone}" --query-interface="${tun}" >/dev/null 2>&1; then
            if [[ -n "${prev_tun_zone}" ]]; then
                firewall-cmd --zone="${prev_tun_zone}" --change-interface="${tun}" >/dev/null || return 1
            else
                firewall-cmd --zone="${zone}" --remove-interface="${tun}" >/dev/null || return 1
            fi
        else
            [[ "$?" == 1 ]] || return 1
        fi
    fi
    if [[ "${forward_added}" == 1 ]]; then
        if firewall-cmd --zone="${zone}" --query-forward >/dev/null 2>&1; then
            firewall-cmd --zone="${zone}" --remove-forward >/dev/null || return 1
        else
            [[ "$?" == 1 ]] || return 1
        fi
    fi
    rm -f -- "${FIREWALLD_STATE_FILE}"
}

function add_nft_forward_rules() {
    local skip_ip_filter="$1" skip_firewalld="$2"
    local family table chain chain_dump output handle entry chains
    local -a recorded=()

    command -v nft >/dev/null 2>&1 || return 0

    chains="$(nft_list_drop_forward_chains "${skip_ip_filter}" "${skip_firewalld}")" || return 1
    while read -r family table chain; do
        [[ -n "${family}" && -n "${table}" && -n "${chain}" ]] || continue
        chain_dump="$(nft -a list chain "${family}" "${table}" "${chain}")" || return 1
        if ! grep -F "iifname \"${LAN_INTERFACE}\" oifname \"${TUN_NAME}\"" <<<"${chain_dump}" |
            grep -F 'comment "xray-lan"' >/dev/null; then
            output="$(nft --echo --handle insert rule "${family}" "${table}" "${chain}" \
                iifname "\"${LAN_INTERFACE}\"" oifname "\"${TUN_NAME}\"" accept comment '"xray-lan"')"
            handle="$(awk '/# handle [0-9]+$/ { print $NF }' <<<"${output}" | tail -n 1)"
            if [[ -n "${handle}" ]]; then
                entry="${family} ${table} ${chain} ${handle}"
                added_nft_handles+=("${entry}")
                recorded+=("${entry}")
            fi
        fi
        if ! grep -F "iifname \"${TUN_NAME}\" oifname \"${LAN_INTERFACE}\"" <<<"${chain_dump}" |
            grep -F 'comment "xray-lan"' >/dev/null; then
            output="$(nft --echo --handle insert rule "${family}" "${table}" "${chain}" \
                iifname "\"${TUN_NAME}\"" oifname "\"${LAN_INTERFACE}\"" ct state established,related accept comment '"xray-lan"')"
            handle="$(awk '/# handle [0-9]+$/ { print $NF }' <<<"${output}" | tail -n 1)"
            if [[ -n "${handle}" ]]; then
                entry="${family} ${table} ${chain} ${handle}"
                added_nft_handles+=("${entry}")
                recorded+=("${entry}")
            fi
        fi
    done <<<"${chains}"

    if ((${#recorded[@]})); then
        printf '%s\n' "${recorded[@]}" >>"${NFT_STATE_FILE}" || return 1
    fi
}

function remove_nft_forward_rules() {
    local family table chain handle rules failed=0

    if ! command -v nft >/dev/null 2>&1; then
        [[ ! -s "${NFT_STATE_FILE}" ]]
        return $?
    fi
    [[ "${MODE}" == gateway || -s "${NFT_STATE_FILE}" ]] || return 0
    # Handles can be reused after a ruleset reload. Resolve the script's
    # marked forwarding rules again before deleting anything.
    rules="$(nft -a list ruleset | awk '
        /^table[[:space:]]+/ {
            family = $2
            table = $3
            sub(/\{.*/, "", table)
            chain = ""
            next
        }
        /^[[:space:]]*chain[[:space:]]+/ {
            chain = $2
            sub(/\{.*/, "", chain)
            next
        }
        /iifname / && /oifname / && /comment "xray-lan"/ && /# handle [0-9]+$/ {
            if ((family == "ip" || family == "inet") && table != "" && chain != "") {
                print family, table, chain, $NF
            }
        }
    ')" || return 1
    while read -r family table chain handle; do
        [[ -n "${family}" && -n "${table}" && -n "${chain}" && "${handle}" =~ ^[0-9]+$ ]] || continue
        nft delete rule "${family}" "${table}" "${chain}" handle "${handle}" || failed=1
    done <<<"${rules}"
    [[ "${failed}" == 0 ]] || return 1
    rm -f -- "${NFT_STATE_FILE}"
}

function add_forward_rules() {
    local has_iptables=0 has_firewalld=0 has_nft=0

    [[ "${MODE}" == "gateway" ]] || return 0
    [[ -n "${LAN_INTERFACE}" ]] || { echo "Gateway mode requires lanInterface" >&2; return 1; }

    command -v iptables >/dev/null 2>&1 && has_iptables=1
    firewalld_is_running && has_firewalld=1
    command -v nft >/dev/null 2>&1 && has_nft=1

    if [[ "${has_iptables}" -eq 0 && "${has_firewalld}" -eq 0 && "${has_nft}" -eq 0 ]]; then
        echo "Gateway mode requires iptables, nft, or firewalld" >&2
        return 1
    fi

    if [[ "${has_iptables}" -eq 1 ]]; then
        forward_rule_specs
        if iptables -C FORWARD "${FORWARD_SPEC_LAN_TO_TUN[@]}" 2>/dev/null; then
            :
        else
            [[ "$?" == 1 ]] || return 1
            iptables -I FORWARD 1 "${FORWARD_SPEC_LAN_TO_TUN[@]}"
            forward_lan_to_tun_added=1
            printf '%s\n' "${FORWARD_SPEC_LAN_TO_TUN[*]}" >>"${FORWARD_STATE_FILE}" || return 1
        fi
        if iptables -C FORWARD "${FORWARD_SPEC_TUN_TO_LAN[@]}" 2>/dev/null; then
            :
        else
            [[ "$?" == 1 ]] || return 1
            iptables -I FORWARD 1 "${FORWARD_SPEC_TUN_TO_LAN[@]}"
            forward_tun_to_lan_added=1
            printf '%s\n' "${FORWARD_SPEC_TUN_TO_LAN[*]}" >>"${FORWARD_STATE_FILE}" || return 1
        fi
    fi

    if [[ "${has_firewalld}" -eq 1 ]]; then
        add_firewalld_forward_rules
    fi

    if [[ "${has_nft}" -eq 1 ]]; then
        add_nft_forward_rules "${has_iptables}" "${has_firewalld}"
    fi
}

function remove_forward_rules() {
    local line failed=0
    local -a spec=() records=()
    if [[ -r "${FORWARD_STATE_FILE}" ]]; then
        mapfile -t records <"${FORWARD_STATE_FILE}" || return 1
    elif [[ "${MODE}" == gateway && -n "${LAN_INTERFACE}" ]] && command -v iptables >/dev/null; then
        # /run may have been cleared. Match only the two marked rules.
        forward_rule_specs
        records=("${FORWARD_SPEC_LAN_TO_TUN[*]}" "${FORWARD_SPEC_TUN_TO_LAN[*]}")
    fi
    for line in "${records[@]}"; do
        [[ -n "${line}" ]] || continue
        read -r -a spec <<<"${line}"
        if iptables -C FORWARD "${spec[@]}" 2>/dev/null; then
            iptables -D FORWARD "${spec[@]}" || failed=1
        elif [[ "$?" != 1 ]] || ! iptables -S FORWARD >/dev/null 2>&1; then
            failed=1
        fi
    done
    if [[ "${failed}" == 0 ]]; then
        rm -f -- "${FORWARD_STATE_FILE}" || failed=1
    fi
    remove_firewalld_forward_rules || failed=1
    remove_nft_forward_rules || failed=1
    return "${failed}"
}

# Match the complete device token on every route. A substring check for
# " dev xray0" also accepts xray01 and can silently adopt a foreign route.
function route_uses_tun() {
    awk -v tun="${TUN_NAME}" '
        NF {
            seen=1; found=0
            for (i=1; i<NF; i++) {
                if ($i == "dev") {
                    if ($(i+1) == tun) found=1
                    else invalid=1
                }
            }
            if (!found) invalid=1
        }
        END { exit (!seen || invalid) }
    ' <<<"$1"
}

# 过滤 ip route show 中内核附加的只读状态标记（如 linkdown），保证回滚时 ip route replace 可接受。
function sanitize_route_spec() {
    awk '{
        out=""
        for (i=1; i<=NF; i++) {
            if ($i == "linkdown" || $i == "dead" || $i == "pervasive" || $i == "offload" || $i == "trap" || $i == "notify") continue
            out = (out == "" ? $i : out " " $i)
        }
        if (out != "") print out
    }' <<<"$1"
}

# 检测目标网段是否与现有非 TUN 路由存在精确匹配、子网覆盖或超网包含冲突（排除默认路由）。
function find_conflicting_routes() {
    local cidr="$1"
    local routes line

    routes="$(ip -4 route show root "${cidr}")" || return 1
    while IFS= read -r line; do
        [[ -n "${line}" ]] || continue
        if ! route_uses_tun "${line}"; then
            printf '%s\n' "${line}"
            return 0
        fi
    done <<<"${routes}"

    routes="$(ip -4 route show match "${cidr}")" || return 1
    while IFS= read -r line; do
        [[ -n "${line}" ]] || continue
        [[ "${line}" =~ ^(default|0\.0\.0\.0/0)([[:space:]]|$) ]] && continue
        if ! route_uses_tun "${line}"; then
            printf '%s\n' "${line}"
            return 0
        fi
    done <<<"${routes}"
    return 0
}

function start_network() (
    local route_state_temp=''
    local network_committed=0
    local rollback_status=0
    local gateway_state_created=0
    local gateway_sysctl_captured=0
    local forward_lan_to_tun_added=0
    local forward_tun_to_lan_added=0
    local firewalld_zone=''
    local previous_firewalld_state=''
    local firewalld_prev_tun_zone=''
    local firewalld_tun_added=0
    local firewalld_forward_added=0
    local old_ip_forward='' old_rp_filter='' old_tun_rp_filter='' old_lan_rp_filter=''
    local tun_sysctl="${TUN_NAME//./\/}" lan_sysctl="${LAN_INTERFACE//./\/}"
    local -a added_routes=()
    local -a removed_route_specs=()
    local -a added_nft_handles=()
    route_state_temp="$(mktemp "${ROUTE_STATE_FILE}.tmp.XXXXXX")" || return 1

    function rollback_network_start() {
        local cidr entry family table chain handle
        local status=0 fw_failed=0 sysctl_failed=0
        local -a route_spec=()

        # Undo only routes created by this attempt and restore routes removed
        # during reconciliation. Existing routes on the interface are left
        # untouched because they were not created by this transaction.
        for cidr in ${added_routes[@]+"${added_routes[@]}"}; do
            ip -4 route del "${cidr}" dev "${TUN_NAME}" 2>/dev/null || status=1
        done
        # 按删除时记录下来的完整路由属性恢复，不再假定原路由的 metric。
        for cidr in ${removed_route_specs[@]+"${removed_route_specs[@]}"}; do
            route_spec=()
            read -r -a route_spec <<<"${cidr}"
            ((${#route_spec[@]})) || continue
            ip -4 route replace "${route_spec[@]}" || status=1
        done
        # Remove only rules inserted by this attempt. A matching rule may have
        # existed before start_network and belongs to the running setup.
        if [[ "${forward_lan_to_tun_added}" -eq 1 || "${forward_tun_to_lan_added}" -eq 1 ]]; then
            forward_rule_specs
            if [[ "${forward_lan_to_tun_added}" -eq 1 ]]; then
                iptables -D FORWARD "${FORWARD_SPEC_LAN_TO_TUN[@]}" &&
                    forward_state_drop "${FORWARD_SPEC_LAN_TO_TUN[*]}" || status=1
            fi
            if [[ "${forward_tun_to_lan_added}" -eq 1 ]]; then
                iptables -D FORWARD "${FORWARD_SPEC_TUN_TO_LAN[@]}" &&
                    forward_state_drop "${FORWARD_SPEC_TUN_TO_LAN[*]}" || status=1
            fi
        fi
        if [[ "${firewalld_tun_added}" -eq 1 || "${firewalld_forward_added}" -eq 1 || -n "${firewalld_prev_tun_zone}" ]]; then
            if firewalld_is_running && [[ -n "${firewalld_zone}" ]]; then
                if [[ -n "${firewalld_prev_tun_zone}" ]]; then
                    firewall-cmd --zone="${firewalld_prev_tun_zone}" --change-interface="${TUN_NAME}" >/dev/null 2>&1 || fw_failed=1
                elif [[ "${firewalld_tun_added}" -eq 1 ]]; then
                    firewall-cmd --zone="${firewalld_zone}" --remove-interface="${TUN_NAME}" >/dev/null 2>&1 || fw_failed=1
                fi
                if [[ "${firewalld_forward_added}" -eq 1 ]]; then
                    firewall-cmd --zone="${firewalld_zone}" --remove-forward >/dev/null 2>&1 || fw_failed=1
                fi
            else
                fw_failed=1
            fi
            if ((fw_failed)); then
                status=1
            elif [[ -n "${previous_firewalld_state}" ]]; then
                printf '%s\n' "${previous_firewalld_state}" >"${FIREWALLD_STATE_FILE}.tmp" &&
                    mv -fT -- "${FIREWALLD_STATE_FILE}.tmp" "${FIREWALLD_STATE_FILE}" || status=1
            else
                rm -f -- "${FIREWALLD_STATE_FILE}" || status=1
            fi
        fi
        for entry in ${added_nft_handles[@]+"${added_nft_handles[@]}"}; do
            read -r family table chain handle <<<"${entry}"
            if [[ -n "${family}" && -n "${table}" && -n "${chain}" && "${handle}" =~ ^[0-9]+$ ]]; then
                nft delete rule "${family}" "${table}" "${chain}" handle "${handle}" 2>/dev/null &&
                    nft_state_drop "${entry}" || status=1
            fi
        done
        if [[ "${gateway_sysctl_captured}" -eq 1 ]]; then
            sysctl -q -w "net.ipv4.ip_forward=${old_ip_forward}" || sysctl_failed=1
            sysctl -q -w "net.ipv4.conf.all.rp_filter=${old_rp_filter}" || sysctl_failed=1
            if [[ "${old_tun_rp_filter}" == '1' && -e "/proc/sys/net/ipv4/conf/${TUN_NAME}/rp_filter" ]]; then
                sysctl -q -w "net.ipv4.conf.${tun_sysctl}.rp_filter=${old_tun_rp_filter}" || sysctl_failed=1
            fi
            if [[ "${old_lan_rp_filter}" == '1' && -n "${lan_sysctl}" && -e "/proc/sys/net/ipv4/conf/${LAN_INTERFACE}/rp_filter" ]]; then
                sysctl -q -w "net.ipv4.conf.${lan_sysctl}.rp_filter=${old_lan_rp_filter}" || sysctl_failed=1
            fi
        fi
        if ((sysctl_failed)); then
            status=1
        elif [[ "${gateway_state_created}" -eq 1 ]]; then
            rm -f -- "${STATE_FILE}" || status=1
        fi
        return "${status}"
    }

    function finish_network_start() {
        local status="$1"

        trap - EXIT
        if [[ "${status}" -ne 0 && "${network_committed}" -eq 0 ]]; then
            rollback_network_start || rollback_status=1
        fi
        [[ -z "${route_state_temp}" ]] || rm -f -- "${route_state_temp}"
        [[ "${rollback_status}" -eq 0 ]] || status=1
        exit "${status}"
    }

    trap 'finish_network_start "$?"' EXIT

    wait_for_tun
    ip link set dev "${TUN_NAME}" up

    local cidr existing conflict route_line sanitized
    local -a old_routes=()
    local -a del_spec=()
    local route_is_current=0
    if [[ -r "${ROUTE_STATE_FILE}" ]]; then
        mapfile -t old_routes <"${ROUTE_STATE_FILE}"
    fi
    for cidr in ${old_routes[@]+"${old_routes[@]}"}; do
        [[ -n "${cidr}" ]] || continue
        route_is_current=0
        local current_cidr
        for current_cidr in ${REMOTE_CIDRS[@]+"${REMOTE_CIDRS[@]}"}; do
            if [[ "${cidr}" == "${current_cidr}" ]]; then
                route_is_current=1
                break
            fi
        done
        if [[ "${route_is_current}" -eq 0 ]]; then
            existing="$(ip -4 route show exact "${cidr}")" || return 1
            # 只回收本脚本建在 TUN 上的路由，并按行记录完整属性以便回滚时原样恢复；
            # 已被管理员改到其它设备的路由保持不动，也不写入新的状态文件。
            if route_uses_tun "${existing}"; then
                while IFS= read -r route_line; do
                    [[ -n "${route_line}" ]] || continue
                    sanitized="$(sanitize_route_spec "${route_line}")"
                    [[ -n "${sanitized}" ]] || continue
                    del_spec=()
                    read -r -a del_spec <<<"${sanitized}"
                    ((${#del_spec[@]})) || continue
                    ip -4 route del "${del_spec[@]}" || return 1
                    removed_route_specs+=("${sanitized}")
                done <<<"${existing}"
            fi
        fi
    done
    for cidr in ${REMOTE_CIDRS[@]+"${REMOTE_CIDRS[@]}"}; do
        [[ -n "${cidr}" ]] || continue
        conflict="$(find_conflicting_routes "${cidr}")" || return 1
        if [[ -n "${conflict}" ]]; then
            echo "Refusing to overlap existing route: ${conflict}" >&2
            return 1
        fi
        existing="$(ip -4 route show exact "${cidr}")" || return 1
        if [[ -z "${existing}" ]]; then
            # A route can appear after the overlap checks. Never overwrite
            # or record another interface's route as our own.
            ip -4 route add "${cidr}" dev "${TUN_NAME}" metric 5 || return 1
            added_routes+=("${cidr}")
        elif ! route_uses_tun "${existing}"; then
            echo "Refusing to replace existing route: ${existing}" >&2
            return 1
        fi
        printf '%s\n' "${cidr}" >>"${route_state_temp}"
    done
    if [[ "${MODE}" == "gateway" ]]; then
        old_ip_forward="$(sysctl -n net.ipv4.ip_forward)"
        old_rp_filter="$(sysctl -n net.ipv4.conf.all.rp_filter)"
        old_tun_rp_filter="$(sysctl -n "net.ipv4.conf.${tun_sysctl}.rp_filter" 2>/dev/null || true)"
        if [[ -n "${lan_sysctl}" ]]; then
            old_lan_rp_filter="$(sysctl -n "net.ipv4.conf.${lan_sysctl}.rp_filter" 2>/dev/null || true)"
        fi
        gateway_sysctl_captured=1
        if [[ ! -f "${STATE_FILE}" ]]; then
            {
                echo "ip_forward=${old_ip_forward}"
                echo "rp_filter=${old_rp_filter}"
                echo "tun_name=${TUN_NAME}"
                if [[ -n "${LAN_INTERFACE}" ]]; then
                    echo "lan_interface=${LAN_INTERFACE}"
                fi
                if [[ "${old_tun_rp_filter}" == '1' ]]; then
                    echo "tun_rp_filter=${old_tun_rp_filter}"
                fi
                if [[ "${old_lan_rp_filter}" == '1' ]]; then
                    echo "lan_rp_filter=${old_lan_rp_filter}"
                fi
            } >"${STATE_FILE}"
            gateway_state_created=1
        fi
        sysctl -q -w net.ipv4.ip_forward=1
        sysctl -q -w net.ipv4.conf.all.rp_filter=0
        # Linux 生效值为 max(all.rp_filter, iface.rp_filter)；RHEL/CentOS 默认
        # default.rp_filter=1，仅改 all 仍会在严格校验下丢弃经 TUN 转发的回包。
        if [[ "${old_tun_rp_filter}" == '1' ]]; then
            sysctl -q -w "net.ipv4.conf.${tun_sysctl}.rp_filter=0"
        fi
        if [[ "${old_lan_rp_filter}" == '1' && -n "${lan_sysctl}" ]]; then
            sysctl -q -w "net.ipv4.conf.${lan_sysctl}.rp_filter=0"
        fi
        add_forward_rules
    fi
    mv -fT -- "${route_state_temp}" "${ROUTE_STATE_FILE}"
    route_state_temp=''
    network_committed=1
)

function stop_network() {
    local cidr existing route_state_temp key value
    local ip_forward='' rp_filter='' tun_rp_filter='' lan_rp_filter=''
    local saved_tun_name="${TUN_NAME}" saved_lan_interface="${LAN_INTERFACE}"
    local tun_sysctl='' lan_sysctl=''
    local cleanup_status=0
    local -a remaining_routes=()
    local -a routes_to_remove=()
    remove_forward_rules || cleanup_status=1
    if [[ -r "${ROUTE_STATE_FILE}" ]]; then
        mapfile -t routes_to_remove <"${ROUTE_STATE_FILE}"
    elif ((${#REMOTE_CIDRS[@]})); then
        routes_to_remove=("${REMOTE_CIDRS[@]}")
    fi
    for cidr in ${routes_to_remove[@]+"${routes_to_remove[@]}"}; do
        [[ -n "${cidr}" ]] || continue
        if ! existing="$(ip -4 route show exact "${cidr}")"; then
            remaining_routes+=("${cidr}")
            cleanup_status=1
        elif route_uses_tun "${existing}" && ! ip -4 route del "${cidr}" dev "${TUN_NAME}"; then
            remaining_routes+=("${cidr}")
            cleanup_status=1
        fi
    done
    if ((${#remaining_routes[@]})); then
        # Keep failed entries for the next stop rather than forgetting routes
        # after a transient netlink failure. Preserve the old ledger on IO error.
        if route_state_temp="$(mktemp "${ROUTE_STATE_FILE}.tmp.XXXXXX")"; then
            if ! { printf '%s\n' "${remaining_routes[@]}" >"${route_state_temp}" &&
                mv -fT -- "${route_state_temp}" "${ROUTE_STATE_FILE}"; }; then
                rm -f -- "${route_state_temp}"
            fi
        fi
        echo "Failed to remove LAN routes; keeping ${ROUTE_STATE_FILE} for retry." >&2
    else
        rm -f -- "${ROUTE_STATE_FILE}" || cleanup_status=1
    fi

    if [[ -f "${STATE_FILE}" ]]; then
        local restore_status=0
        # 逐行解析白名单键，避免以 root 身份直接 source 状态文件带来命令注入风险。
        while IFS='=' read -r key value; do
            case "${key}" in
            ip_forward) ip_forward="${value}" ;;
            rp_filter) rp_filter="${value}" ;;
            tun_name) [[ "${value}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$ ]] && saved_tun_name="${value}" ;;
            lan_interface) [[ "${value}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,14}$ ]] && saved_lan_interface="${value}" ;;
            tun_rp_filter) tun_rp_filter="${value}" ;;
            lan_rp_filter) lan_rp_filter="${value}" ;;
            esac
        done <"${STATE_FILE}"
        tun_sysctl="${saved_tun_name//./\/}"
        lan_sysctl="${saved_lan_interface//./\/}"
        if [[ "${ip_forward}" == 0 || "${ip_forward}" == 1 ]]; then
            sysctl -q -w "net.ipv4.ip_forward=${ip_forward}" || restore_status=1
        fi
        # rp_filter 的合法取值是 0/1/2（2=松散反向路径校验），只恢复 0/1 会丢掉 2。
        if [[ "${rp_filter}" =~ ^[0-2]$ ]]; then
            sysctl -q -w "net.ipv4.conf.all.rp_filter=${rp_filter}" || restore_status=1
        fi
        if [[ "${tun_rp_filter}" =~ ^[0-2]$ && -n "${saved_tun_name}" && -e "/proc/sys/net/ipv4/conf/${saved_tun_name}/rp_filter" ]]; then
            sysctl -q -w "net.ipv4.conf.${tun_sysctl}.rp_filter=${tun_rp_filter}" || restore_status=1
        fi
        if [[ "${lan_rp_filter}" =~ ^[0-2]$ && -n "${saved_lan_interface}" && -e "/proc/sys/net/ipv4/conf/${saved_lan_interface}/rp_filter" ]]; then
            sysctl -q -w "net.ipv4.conf.${lan_sysctl}.rp_filter=${lan_rp_filter}" || restore_status=1
        fi
        if [[ "${restore_status}" -eq 0 ]]; then
            rm -f "${STATE_FILE}"
        else
            echo "Failed to restore gateway sysctl values; keeping ${STATE_FILE} for retry." >&2
        fi
        [[ "${restore_status}" -eq 0 ]] || cleanup_status=1
    fi
    return "${cleanup_status}"
}

case "${1:-}" in
start) start_network ;;
stop) stop_network ;;
*) echo "Usage: $0 {start|stop}" >&2; exit 2 ;;
esac
