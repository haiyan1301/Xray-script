#!/usr/bin/env bash

# Routed virtual LAN support. This file is sourced by handler.sh and uses its
# SCRIPT_CONFIG/XRAY_CONFIG globals and common helper functions.

function lan_text() {
    local key="$1"
    local text
    text="$(t "handler.lan.${key}")"
    printf '%s' "${text:-${key}}"
}

function lan_trim() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf -- "%s" "${value}"
}

function lan_ipv4_to_int() {
    local ip="$1"
    local a b c d
    # 每位最多 3 个数字：超长十进制串在 Bash 的 64 位算术里会回绕成合法八位组
    # （例如 18446744073709551617 会变成 1），必须先在字符串层拦下，同时拒绝尾随点。
    [[ "${ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS='.' read -r a b c d <<<"${ip}"
    a=$((10#${a}))
    b=$((10#${b}))
    c=$((10#${c}))
    d=$((10#${d}))
    ((a <= 255 && b <= 255 && c <= 255 && d <= 255)) || return 1
    printf -- "%u" "$(((a << 24) | (b << 16) | (c << 8) | d))"
}

function lan_int_to_ipv4() {
    local value="$1"
    printf -- "%d.%d.%d.%d" \
        "$(((value >> 24) & 255))" \
        "$(((value >> 16) & 255))" \
        "$(((value >> 8) & 255))" \
        "$((value & 255))"
}

function lan_is_private_range() {
    local start="$1"
    local end="$2"
    ((start >= 167772160 && end <= 184549375)) && return 0
    ((start >= 2886729728 && end <= 2887778303)) && return 0
    ((start >= 3232235520 && end <= 3232301055)) && return 0
    return 1
}

function lan_normalize_cidr() {
    local cidr="$1"
    local ip prefix ip_int mask network broadcast

    [[ "${cidr}" == */* ]] || return 1
    ip="${cidr%/*}"
    prefix="${cidr##*/}"
    # 前缀位数先限位再转数字，理由同 lan_ipv4_to_int：合法值只有 8~32。
    [[ "${prefix}" =~ ^[0-9]{1,2}$ ]] || return 1
    prefix=$((10#${prefix}))
    ((prefix >= 8 && prefix <= 32)) || return 1
    ip_int="$(lan_ipv4_to_int "${ip}")" || return 1

    if ((prefix == 32)); then
        mask=4294967295
    else
        mask=$(((4294967295 << (32 - prefix)) & 4294967295))
    fi
    network=$((ip_int & mask))
    broadcast=$((network | (4294967295 ^ mask)))
    lan_is_private_range "${network}" "${broadcast}" || return 1
    printf -- "%s/%s" "$(lan_int_to_ipv4 "${network}")" "${prefix}"
}

function lan_cidr_bounds() {
    local cidr="$1"
    local ip prefix start mask end
    ip="${cidr%/*}"
    prefix="${cidr##*/}"
    start="$(lan_ipv4_to_int "${ip}")" || return 1
    if ((prefix == 32)); then
        mask=4294967295
    else
        mask=$(((4294967295 << (32 - prefix)) & 4294967295))
    fi
    start=$((start & mask))
    end=$((start | (4294967295 ^ mask)))
    printf -- "%s %s" "${start}" "${end}"
}

function lan_cidrs_overlap() {
    local left="$1"
    local right="$2"
    local left_start left_end right_start right_end
    read -r left_start left_end <<<"$(lan_cidr_bounds "${left}")" || return 1
    read -r right_start right_end <<<"$(lan_cidr_bounds "${right}")" || return 1
    ((left_start <= right_end && right_start <= left_end))
}

function lan_parse_cidrs() {
    local raw="$1"
    local cidrs='[]'
    local item normalized existing pending
    local -a values=()
    IFS=',' read -r -a values <<<"${raw}"

    ((${#values[@]} > 0)) || return 1
    for item in "${values[@]}"; do
        item="$(lan_trim "${item}")"
        normalized="$(lan_normalize_cidr "${item}")" || return 1
        if echo "${cidrs}" | jq -e --arg cidr "${normalized}" 'index($cidr) != null' >/dev/null; then
            continue
        fi
        while IFS= read -r pending; do
            [[ -z "${pending}" ]] && continue
            lan_cidrs_overlap "${normalized}" "${pending}" && return 2
        done < <(echo "${cidrs}" | jq -r '.[]')
        while IFS= read -r existing; do
            [[ -z "${existing}" ]] && continue
            if lan_cidrs_overlap "${normalized}" "${existing}"; then
                return 2
            fi
        done < <(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.sites[]?.localCidrs[]?')
        cidrs="$(echo "${cidrs}" | jq --arg cidr "${normalized}" '. + [$cidr]')"
    done
    echo "${cidrs}"
}

function lan_validate_site_id() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]
}

function lan_validate_host() {
    local value="$1"
    valid_ip_literal "${value}" || valid_hostname "${value}"
}

function lan_validate_server_name() {
    local value="$1"
    valid_domain "${value}"
}

function lan_check_xray_version() {
    local version_output version_line major minor patch
    command -v xray >/dev/null 2>&1 || return 1
    version_output="$(xray version 2>/dev/null || true)"
    version_line="${version_output%%$'\n'*}"
    if [[ "${version_line}" =~ [Vv]?([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
        major=$((10#${BASH_REMATCH[1]}))
        minor=$((10#${BASH_REMATCH[2]}))
        patch=$((10#${BASH_REMATCH[3]}))
        if ((major < 26 || (major == 26 && minor < 5) || (major == 26 && minor == 5 && patch < 3))); then
            return 2
        fi
    fi
    return 0
}

function lan_listen_address() {
    local server_address="$1"
    local proc_if_inet6="${LAN_PROC_IF_INET6:-/proc/net/if_inet6}"
    if valid_ipv6_literal "${server_address}"; then
        printf '%s' '::'
    elif valid_ipv4_literal "${server_address}"; then
        printf '%s' '0.0.0.0'
    elif [[ -r "${proc_if_inet6}" ]] && grep -q '[^[:space:]]' "${proc_if_inet6}" 2>/dev/null; then
        # /proc/net/if_inet6 在 procfs 中 st_size 恒为 0，必须读取内容判断是否启用了 IPv6；
        # Go/Xray 在 Linux 上监听 "::" 时默认开启双栈（IPV6_V6ONLY=0），
        # 同时兼容 IPv4 与 IPv6 边缘节点。
        printf '%s' '::'
    else
        printf '%s' '0.0.0.0'
    fi
}

function lan_port_is_available() {
    local port="$1"
    local active_tag cdn_backend=''
    # 与 core/check.sh 的 check_port 同一套：先做字符串层限位再做算术。20 位十进制串
    # 进入 Bash 的 64 位算术会回绕（18446744073709551617 → 1），超大输入就会被当成
    # 合法端口，随后经 firewall_owned_open 放行到别的端口上。`^[1-9][0-9]*$` 已排除
    # 前导零，故长度闸即可覆盖。
    [[ "${port}" =~ ^[1-9][0-9]*$ ]] || return 1
    [[ "${#port}" -le 5 ]] || return 1
    ((port >= 1 && port <= 65535)) || return 1
    [[ "${port}" -ne "${XRAY_API_PORT}" ]] || return 1

    if echo "${SCRIPT_CONFIG}" | jq -e --argjson port "${port}" '
        ((.xray.port // 0) | tonumber?) == $port or
        any(.xray.nodes[]?; ((.port // 0) | tonumber?) == $port) or
        (((.xray.reverse // 0) | tonumber?) == 1 and ((.xray.reversePort // 8443) | tonumber?) == $port) or
        (((.xray.warp // 0) | tonumber?) == 1 and $port == 40001)
    ' >/dev/null 2>&1; then
        return 1
    fi

    active_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""' 2>/dev/null || true)"
    if [[ -n "${active_tag}" ]]; then
        if declare -F get_cdn_backend >/dev/null; then
            cdn_backend="$(get_cdn_backend)"
        else
            cdn_backend="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnBackend // "nginx"' 2>/dev/null || echo 'nginx')"
        fi
        if [[ "${active_tag,,}" == 'sni' || ("${active_tag,,}" == 'cdn' && "${cdn_backend}" != 'xray') ]]; then
            [[ "${port}" -ne 80 && "${port}" -ne 443 ]] || return 1
        elif [[ "${active_tag,,}" == 'cdn' && "${cdn_backend}" == 'xray' ]]; then
            [[ "${port}" -ne 443 ]] || return 1
        fi
    fi

    if [[ "${LAN_SKIP_SOCKET_CHECK:-0}" != '1' ]] && command -v ss >/dev/null 2>&1; then
        if [[ -n "$(ss -H -ltn "sport = :${port}" 2>/dev/null || true)" ]]; then
            return 1
        fi
    fi
    return 0
}

function lan_strip_xray_config() {
    XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq '
        .inbounds = ((.inbounds // []) | map(select((.tag // "") != "lan-hub-in"))) |
        .routing.rules = ((.routing.rules // []) | map(select(
            (((.ruleTag // "") | startswith("lan-")) | not)
        )))
    ')" || return 1
}

function handler_apply_lan_config() {
    lan_strip_xray_config || return 1

    local enabled site_count
    enabled="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.enabled // 0')" || return 1
    site_count="$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.sites // []) | length')" || return 1
    [[ "${enabled}" -eq 1 && "${site_count}" -gt 0 ]] || return 0

    if ! echo "${SCRIPT_CONFIG}" | jq -e '
        .xray.lan as $lan |
        ($lan.port | type) == "number" and $lan.port >= 1 and $lan.port <= 65535 and
        all([$lan.target,$lan.serverName,$lan.serverAddress,$lan.privateKey,$lan.publicKey,$lan.shortId][];
            type == "string" and length > 0
        ) and
        ($lan.sites | type) == "array" and ($lan.sites | length) > 0 and
        all($lan.sites[];
            (.id | type) == "string" and
            (.id | test("^[a-z0-9][a-z0-9_-]{0,31}$")) and
            (.accessUuid | type) == "string" and (.accessUuid | length) > 0 and
            (.reverseUuid | type) == "string" and (.reverseUuid | length) > 0 and
            (.reverseTag | type) == "string" and (.reverseTag | length) > 0 and
            (.localCidrs | type) == "array" and (.localCidrs | length) > 0 and
            all(.localCidrs[]; type == "string" and length > 0)
        )
    ' >/dev/null; then
        echo -e "${RED}[LAN]${NC} $(lan_text invalid_state)" >&2
        return 1
    fi

    local port target server_name server_address listen_addr private_key short_id sites clients inbound route_rules block_rule
    port="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.port')" || return 1
    target="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.target')" || return 1
    server_name="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.serverName')" || return 1
    server_address="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.serverAddress')" || return 1
    private_key="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.privateKey')" || return 1
    short_id="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.shortId')" || return 1
    sites="$(echo "${SCRIPT_CONFIG}" | jq -c '.xray.lan.sites')" || return 1
    listen_addr="$(lan_listen_address "${server_address}")"

    clients="$(echo "${sites}" | jq '[.[] | [
        {
            email: ("lan-access-" + .id),
            id: .accessUuid,
            flow: "xtls-rprx-vision",
            level: 0
        },
        {
            email: ("lan-reverse-" + .id),
            id: .reverseUuid,
            flow: "xtls-rprx-vision",
            level: 0,
            reverse: {tag: .reverseTag}
        }
    ]] | add')" || return 1

    inbound="$(jq -n \
        --arg listen "${listen_addr}" \
        --argjson port "${port}" \
        --argjson clients "${clients}" \
        --arg target "${target}:443" \
        --arg serverName "${server_name}" \
        --arg privateKey "${private_key}" \
        --arg shortId "${short_id}" '
        {
            tag: "lan-hub-in",
            listen: $listen,
            port: $port,
            protocol: "vless",
            settings: {
                clients: $clients,
                decryption: "none"
            },
            streamSettings: {
                network: "raw",
                security: "reality",
                realitySettings: {
                    show: false,
                    dest: $target,
                    xver: 0,
                    serverNames: [$serverName],
                    privateKey: $privateKey,
                    shortIds: [$shortId]
                }
            },
            sniffing: {
                enabled: false
            }
        }
    ')" || return 1

    # 仅允许其它站点的 access 用户路由至本站 reverse 隧道，避免站点自回环；
    # 仅有一个站点时不生成空 user 数组规则（Xray 空 user 会匹配任意用户）。
    route_rules="$(echo "${sites}" | jq --argjson sites "${sites}" '
        [ .[] as $site |
            ($sites | map(select(.id != $site.id) | "lan-access-" + .id)) as $otherUsers |
            select(($otherUsers | length) > 0) |
            {
                ruleTag: ("lan-route-" + $site.id),
                inboundTag: ["lan-hub-in"],
                user: $otherUsers,
                ip: $site.localCidrs,
                outboundTag: $site.reverseTag
            }
        ]
    ')" || return 1
    block_rule="$(echo "${sites}" | jq '
        [.[].id as $id | "lan-access-" + $id, "lan-reverse-" + $id] as $users |
        {
            ruleTag: "lan-deny-undeclared",
            inboundTag: ["lan-hub-in"],
            user: $users,
            outboundTag: "block"
        }
    ')" || return 1

    # 将 lan-* 规则固定在 api/reverse-/anti-steal- 等特殊规则之后、所有普通业务/用户/拦截规则之前，
    # 即使 private-ip 规则被删除也不会退化到末尾被其它规则劫持或绕过默认拦截。
    XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq \
        --argjson inbound "${inbound}" \
        --argjson routeRules "${route_rules}" \
        --argjson blockRule "${block_rule}" '
        .inbounds += [$inbound] |
        ((.routing.rules | map(((.ruleTag // "") | test("^(api$|reverse-|anti-steal-)")) | not) | index(true)) // (.routing.rules | length)) as $insertIndex |
        .routing.rules = (.routing.rules[:$insertIndex] + $routeRules + [$blockRule] + .routing.rules[$insertIndex:])
    ')" || return 1
}

function handler_lan_open_firewall() {
    local enabled port
    enabled="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.enabled // 0')"
    [[ "${enabled}" -eq 1 ]] || return 0
    port="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.port // empty')"
    [[ -n "${port}" ]] || return 0
    firewall_owned_open 'lan' "${port}" tcp
}

function handler_lan_close_firewall() {
    local port="$1"
    local defer_write="${2:-0}"
    firewall_owned_close 'lan' "${port}" "${defer_write}"
}

function handler_lan_add_site() {
    local defer_commit="${1:-0}"
    local enabled site_id site_name cidr_input cidrs_result parse_status mode_choice mode lan_interface access_uuid reverse_uuid reverse_tag site
    local previous_script_config="${SCRIPT_CONFIG}" previous_xray_config=''
    enabled="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.enabled // 0')"
    if [[ "${enabled}" -ne 1 ]]; then
        echo -e "${RED}[$(lan_text error)]${NC} $(lan_text not_enabled)" >&2
        return 1
    fi

    while true; do
        printf "${GREEN}[LAN]${NC} %s" "$(lan_text site_id_prompt)" >&2
        site_id="$(read_line_or_abort)" || return 1
        site_id="${site_id,,}"
        if ! lan_validate_site_id "${site_id}"; then
            echo -e "${YELLOW}[LAN]${NC} $(lan_text site_id_invalid)" >&2
            continue
        fi
        if echo "${SCRIPT_CONFIG}" | jq -e --arg id "${site_id}" 'any(.xray.lan.sites[]?; .id == $id)' >/dev/null; then
            echo -e "${YELLOW}[LAN]${NC} $(lan_text site_exists)" >&2
            continue
        fi
        break
    done

    printf "${GREEN}[LAN]${NC} %s" "$(lan_text site_name_prompt)" >&2
    site_name="$(read_line_or_abort)" || return 1
    site_name="${site_name:-${site_id}}"

    while true; do
        printf "${GREEN}[LAN]${NC} %s" "$(lan_text cidrs_prompt)" >&2
        cidr_input="$(read_line_or_abort)" || return 1
        cidrs_result="$(lan_parse_cidrs "${cidr_input}")"
        parse_status=$?
        if [[ "${parse_status}" -eq 0 ]]; then
            break
        elif [[ "${parse_status}" -eq 2 ]]; then
            echo -e "${YELLOW}[LAN]${NC} $(lan_text cidrs_overlap)" >&2
        else
            echo -e "${YELLOW}[LAN]${NC} $(lan_text cidrs_invalid)" >&2
        fi
    done

    while true; do
        printf '%b[LAN]%b %s' "${GREEN}" "${NC}" "$(lan_text mode_prompt)" >&2
        mode_choice="$(read_line_or_abort)" || return 1
        mode_choice="${mode_choice#"${mode_choice%%[![:space:]]*}"}"
        mode_choice="${mode_choice%"${mode_choice##*[![:space:]]}"}"
        mode_choice="${mode_choice:-1}"
        if [[ "${mode_choice}" == '1' || "${mode_choice}" == '2' ]]; then
            break
        fi
        echo -e "${YELLOW}[LAN]${NC} $(lan_text mode_invalid)" >&2
    done
    mode='host'
    lan_interface=''
    if [[ "${mode_choice}" == '2' ]]; then
        mode='gateway'
        while true; do
            printf '%b[LAN]%b %s' "${GREEN}" "${NC}" "$(lan_text interface_prompt)" >&2
            lan_interface="$(read_line_or_abort)" || return 1
            lan_interface="${lan_interface#"${lan_interface%%[![:space:]]*}"}"
            lan_interface="${lan_interface%"${lan_interface##*[![:space:]]}"}"
            if [[ "${lan_interface}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,14}$ ]]; then
                break
            fi
            echo -e "${YELLOW}[LAN]${NC} $(lan_text interface_invalid)" >&2
        done
    fi

    access_uuid="$(exec_generate '--uuid')" || return 1
    reverse_uuid="$(exec_generate '--uuid')" || return 1
    [[ -n "${access_uuid}" && -n "${reverse_uuid}" ]] || return 1
    reverse_tag="lan-reverse-${site_id}"
    site="$(jq -n \
        --arg id "${site_id}" \
        --arg name "${site_name}" \
        --argjson cidrs "${cidrs_result}" \
        --arg mode "${mode}" \
        --arg lanInterface "${lan_interface}" \
        --arg accessUuid "${access_uuid}" \
        --arg reverseUuid "${reverse_uuid}" \
        --arg reverseTag "${reverse_tag}" '
        {
            id: $id,
            name: $name,
            localCidrs: $cidrs,
            mode: $mode,
            lanInterface: $lanInterface,
            accessUuid: $accessUuid,
            reverseUuid: $reverseUuid,
            reverseTag: $reverseTag
        }
    ')"
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --argjson site "${site}" '.xray.lan.sites += [$site]')" || return 1
    if [[ "${defer_commit}" == '1' ]]; then
        return 0
    fi
    previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")" || {
        SCRIPT_CONFIG="${previous_script_config}"
        return 1
    }
    apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh || return 1
    if ! handler_lan_export_all; then
        echo -e "${YELLOW}[LAN]${NC} $(lan_text export_failed)" >&2
    fi
    echo -e "${GREEN}[LAN]${NC} $(lan_text site_added): ${site_id}" >&2
    echo -e "${YELLOW}[LAN]${NC} $(lan_text redeploy_required)" >&2
}

function handler_lan_enable() {
    local enabled xray_version version_status port default_port saved_port
    local target main_tag main_target server_name saved_server_name
    local server_address saved_server_address entered_server_address
    local key_pair private_key public_key short_id existing_site_count
    local previous_script_config="${SCRIPT_CONFIG}" previous_xray_config=''
    enabled="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.enabled // 0')" || return 1
    if [[ "${enabled}" -eq 1 ]]; then
        echo -e "${YELLOW}[LAN]${NC} $(lan_text already_enabled)" >&2
        return 0
    fi
    xray_version="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.version // ""')" || return 1
    if [[ -z "${xray_version}" ]] || ! command -v xray >/dev/null 2>&1 ||
        [[ ! -f "${XRAY_CONFIG_PATH}" || -L "${XRAY_CONFIG_PATH}" ]]; then
        echo -e "${RED}[LAN]${NC} $(lan_text xray_required)" >&2
        return 1
    fi
    version_status=0
    lan_check_xray_version || version_status=$?
    if [[ "${version_status}" -eq 2 ]]; then
        echo -e "${RED}[LAN]${NC} $(lan_text xray_version_too_old)" >&2
        return 1
    elif [[ "${version_status}" -ne 0 ]]; then
        echo -e "${RED}[LAN]${NC} $(lan_text xray_required)" >&2
        return 1
    fi

    saved_port="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.port // empty')" || return 1
    saved_server_name="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.serverName // ""')" || return 1
    saved_server_address="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.serverAddress // ""')" || return 1
    existing_site_count="$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.sites // []) | length')" || return 1

    default_port='9443'
    if [[ -n "${saved_port}" ]] && lan_port_is_available "${saved_port}"; then
        default_port="${saved_port}"
    fi
    local port_label
    port_label="$(lan_text port_prompt)"
    port_label="${port_label%:[[:space:]]}"
    port_label="${port_label%:}"
    while true; do
        printf '%b[LAN]%b %s [%s]: ' "${GREEN}" "${NC}" "${port_label}" "${default_port}" >&2
        port="$(read_line_or_abort)" || return 1
        port="${port:-${default_port}}"
        lan_port_is_available "${port}" && break
        echo -e "${YELLOW}[LAN]${NC} $(lan_text port_invalid)" >&2
    done

    target=''
    if [[ -n "${saved_server_name}" ]] && lan_validate_server_name "${saved_server_name}"; then
        target="${saved_server_name}"
    else
        main_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')" || return 1
        main_target="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.target // ""')" || return 1
        if [[ "${main_tag,,}" != 'sni' && -n "${main_target}" ]] && lan_validate_server_name "${main_target}"; then
            target="${main_target}"
        fi
    fi
    target="${target:-www.microsoft.com}"
    while true; do
        printf '%b[LAN]%b %s [%s]: ' "${GREEN}" "${NC}" "$(lan_text target_prompt)" "${target}" >&2
        server_name="$(read_line_or_abort)" || return 1
        server_name="${server_name:-${target}}"
        if ! lan_validate_server_name "${server_name}"; then
            echo -e "${YELLOW}[LAN]${NC} $(lan_text host_invalid)" >&2
            continue
        fi
        if [[ "${LAN_SKIP_DOMAIN_CHECK:-0}" != '1' ]] && declare -F exec_check >/dev/null; then
            if ! exec_check '--domain' "${server_name}"; then
                echo -e "${YELLOW}[LAN]${NC} $(lan_text target_check_failed)" >&2
                continue
            fi
        fi
        break
    done
    target="${server_name}"

    server_address="${saved_server_address}"
    local addr_label
    addr_label="$(lan_text server_address_prompt)"
    addr_label="${addr_label%:[[:space:]]}"
    addr_label="${addr_label%:}"
    while true; do
        if [[ -n "${server_address}" ]]; then
            printf '%b[LAN]%b %s [%s]: ' "${GREEN}" "${NC}" "${addr_label}" "${server_address}" >&2
        else
            printf '%b[LAN]%b %s: ' "${GREEN}" "${NC}" "${addr_label}" >&2
        fi
        entered_server_address="$(read_line_or_abort)" || return 1
        entered_server_address="${entered_server_address:-${server_address}}"
        if lan_validate_host "${entered_server_address}"; then
            server_address="${entered_server_address}"
            break
        fi
        echo -e "${YELLOW}[LAN]${NC} $(lan_text host_invalid)" >&2
    done

    # 已存在身份时默认复用：禁用只是关掉 enabled，密钥与站点都会保留；再次启用
    # 若静默轮换密钥，已部署客户端（配置里固定了旧公钥 / Short ID）会全部失联。
    # 需要换身份时，先清空 .xray.lan 的 privateKey/publicKey/shortId 再启用。
    private_key="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.privateKey // ""')" || return 1
    public_key="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.publicKey // ""')" || return 1
    short_id="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.shortId // ""')" || return 1
    if [[ -n "${private_key}" && -n "${public_key}" && -n "${short_id}" ]]; then
        echo -e "${GREEN}[LAN]${NC} $(lan_text identity_reused)" >&2
    else
        key_pair="$(exec_generate '--x25519')"
        private_key="$(echo "${key_pair}" | cut -d, -f1)"
        public_key="$(echo "${key_pair}" | cut -d, -f2)"
        short_id="$(exec_generate '--short-id' 8)"
    fi
    if [[ -z "${private_key}" || -z "${public_key}" || -z "${short_id}" ]]; then
        echo -e "${RED}[LAN]${NC} $(lan_text keygen_failed)" >&2
        return 1
    fi

    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq \
        --argjson port "${port}" \
        --arg target "${target}" \
        --arg serverName "${server_name}" \
        --arg serverAddress "${server_address}" \
        --arg privateKey "${private_key}" \
        --arg publicKey "${public_key}" \
        --arg shortId "${short_id}" '
        .xray.lan = ((.xray.lan // {}) + {
            enabled: 1,
            role: "hub",
            port: $port,
            target: $target,
            serverName: $serverName,
            serverAddress: $serverAddress,
            privateKey: $privateKey,
            publicKey: $publicKey,
            shortId: $shortId,
            tunName: (.xray.lan.tunName // "xray0"),
            mtu: (.xray.lan.mtu // 1400),
            sites: (.xray.lan.sites // [])
        })
    ')" || return 1

    if [[ "$(echo "${SCRIPT_CONFIG}" | jq '.xray.lan.sites | length')" -eq 0 ]]; then
        if ! handler_lan_add_site 1; then
            SCRIPT_CONFIG="${previous_script_config}"
            return 1
        fi
    fi
    previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")" || {
        SCRIPT_CONFIG="${previous_script_config}"
        return 1
    }
    apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh || return 1
    if ! handler_lan_export_all; then
        echo -e "${YELLOW}[LAN]${NC} $(lan_text export_failed)" >&2
    fi
    echo -e "${GREEN}[LAN]${NC} $(lan_text enabled)" >&2
    if [[ "${existing_site_count}" -gt 0 ]] &&
        [[ "${port}" != "${saved_port}" || "${server_name}" != "${saved_server_name}" || "${server_address}" != "${saved_server_address}" ]]; then
        echo -e "${YELLOW}[LAN]${NC} $(lan_text redeploy_required)" >&2
    fi
}

function handler_lan_disable() {
    local port enabled previous_script_config="${SCRIPT_CONFIG}" previous_xray_config
    enabled="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.enabled // 0')"
    [[ "${enabled}" -eq 1 ]] || return 0
    port="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.port // empty')"
    previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")" || return 1
    handler_lan_close_firewall "${port}" 1 || return 1
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '.xray.lan.enabled = 0')" || {
        firewall_owned_restore_feature \
            "${previous_script_config}" 'lan' "${port}" tcp || true
        return 1
    }
    if ! apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh; then
        firewall_owned_restore_feature \
            "${previous_script_config}" 'lan' "${port}" tcp || true
        return 1
    fi
    echo -e "${GREEN}[LAN]${NC} $(lan_text disabled)" >&2
}

function handler_lan_list() {
    local enabled count
    enabled="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.enabled // 0')"
    count="$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.sites // []) | length')"
    echo -e "${GREEN}$(lan_text status_title)${NC}"
    echo "$(lan_text status_enabled): ${enabled}"
    echo "$(lan_text status_port): $(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.port // "-"')"
    echo "$(lan_text status_server): $(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.serverAddress // "-"')"
    echo "$(lan_text status_sites): ${count}"
    echo "------------------------------------------------------"
    echo "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.sites // []) | to_entries[] | "\(.key + 1))\t\(.value.id)\t\(.value.name)\t\(.value.mode)\t\(.value.localCidrs | join(","))"'
}

# 支持按序号 (1..N) 或地点 ID 选择站点；输入 0 或空串取消。
function lan_select_site_id() {
    local prompt_key="$1"
    local site_count choice resolved
    site_count="$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.sites // []) | length')" || return 1
    if [[ "${site_count}" -eq 0 ]]; then
        echo -e "${RED}[LAN]${NC} $(lan_text no_sites)" >&2
        return 1
    fi
    handler_lan_list >&2
    while true; do
        printf '%b[LAN]%b %s' "${GREEN}" "${NC}" "$(lan_text "${prompt_key}")" >&2
        choice="$(read_line_or_abort)" || return 1
        choice="${choice#"${choice%%[![:space:]]*}"}"
        choice="${choice%"${choice##*[![:space:]]}"}"
        [[ -z "${choice}" || "${choice}" == '0' ]] && return 1
        # 先做长度闸门再进入 Bash 64 位算术，防止 2^64 / 2^64+1 回绕成 0/-1 或 1 误选站点。
        if [[ "${choice}" =~ ^[1-9][0-9]*$ && "${#choice}" -le "${#site_count}" ]] && ((choice <= site_count)); then
            resolved="$(echo "${SCRIPT_CONFIG}" | jq -r --argjson idx "$((choice - 1))" '.xray.lan.sites[$idx].id // empty')"
            if [[ -n "${resolved}" ]]; then
                printf '%s\n' "${resolved}"
                return 0
            fi
        fi
        choice="${choice,,}"
        if lan_validate_site_id "${choice}" &&
            echo "${SCRIPT_CONFIG}" | jq -e --arg id "${choice}" 'any(.xray.lan.sites[]?; .id == $id)' >/dev/null; then
            printf '%s\n' "${choice}"
            return 0
        fi
        echo -e "${YELLOW}[LAN]${NC} $(lan_text site_not_found)" >&2
    done
}

function handler_lan_remove_site() {
    local site_id site_count remaining_count enabled port close_firewall=0 confirm parsed_confirm
    local previous_script_config="${SCRIPT_CONFIG}" previous_xray_config
    site_id="$(lan_select_site_id remove_prompt)" || return 0
    site_count="$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.sites // []) | length')" || return 1
    enabled="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.enabled // 0')" || return 1
    if [[ "${site_count}" -eq 1 && "${enabled}" -eq 1 ]]; then
        echo -e "${YELLOW}[LAN]${NC} $(lan_text remove_last_warning)" >&2
    fi
    while true; do
        printf '%b[LAN]%b %s' "${YELLOW}" "${NC}" "$(lan_text remove_confirm | sed "s/{site}/${site_id}/g")" >&2
        confirm="$(read_line_or_abort)" || return 1
        if parsed_confirm="$(parse_yes_no "${confirm}" n)"; then
            break
        fi
        echo -e "${YELLOW}[LAN]${NC} $(t '.handler.xdns.invalid_choice')" >&2
    done
    if [[ "${parsed_confirm}" != 'y' ]]; then
        echo -e "${YELLOW}[LAN]${NC} $(lan_text remove_cancelled)" >&2
        return 0
    fi
    if [[ "${enabled}" -eq 1 ]]; then
        port="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.port // empty')" || return 1
        previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")" || return 1
        if [[ "${site_count}" -eq 1 ]]; then
            handler_lan_close_firewall "${port}" 1 || return 1
            close_firewall=1
        fi
    fi
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg id "${site_id}" '
        .xray.lan.sites |= map(select(.id != $id)) |
        if (.xray.lan.sites | length) == 0 then .xray.lan.enabled = 0 else . end
    ')" || {
        if [[ "${close_firewall}" -eq 1 ]]; then
            firewall_owned_restore_feature \
                "${previous_script_config}" 'lan' "${port}" tcp || true
        fi
        return 1
    }
    if [[ "${enabled}" -eq 1 ]]; then
        if ! apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh; then
            if [[ "${close_firewall}" -eq 1 ]]; then
                firewall_owned_restore_feature \
                    "${previous_script_config}" 'lan' "${port}" tcp || true
            fi
            return 1
        fi
    else
        # 组网已禁用时移除站点不影响运行中的 Xray 配置，直接落盘脚本状态避免无谓重启服务。
        if ! write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"; then
            SCRIPT_CONFIG="${previous_script_config}"
            return 1
        fi
    fi
    rm -rf -- "${SCRIPT_CONFIG_DIR}/lan/${site_id}"
    rm -f -- "${SCRIPT_CONFIG_DIR}/lan/xray-lan-${site_id}.tar.gz"
    remaining_count="$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.sites // []) | length')" || remaining_count=0
    echo -e "${GREEN}[LAN]${NC} $(lan_text site_removed): ${site_id}" >&2
    if [[ "${remaining_count}" -gt 0 ]]; then
        if ! handler_lan_export_all; then
            echo -e "${YELLOW}[LAN]${NC} $(lan_text export_failed)" >&2
        fi
        echo -e "${YELLOW}[LAN]${NC} $(lan_text redeploy_required)" >&2
    fi
}

function handler_lan_export_site() {
    local site_id site site_count server_address port server_name public_key short_id tun_name mtu remote_cidrs local_cidrs mode lan_interface
    local access_uuid reverse_uuid reverse_in stream_settings config metadata export_root export_dir archive
    site_count="$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.sites // []) | length')" || return 1
    if [[ "${site_count}" -eq 0 ]]; then
        echo -e "${RED}[LAN]${NC} $(lan_text no_sites)" >&2
        return 1
    fi
    site_id="${1:-}"
    if [[ -z "${site_id}" ]]; then
        site_id="$(lan_select_site_id export_prompt)" || return 0
    else
        site_id="${site_id,,}"
        lan_validate_site_id "${site_id}" || return 1
    fi
    site="$(echo "${SCRIPT_CONFIG}" | jq -c --arg id "${site_id}" '.xray.lan.sites[]? | select(.id == $id)')" || return 1
    if [[ -z "${site}" ]]; then
        echo -e "${RED}[LAN]${NC} $(lan_text site_not_found)" >&2
        return 1
    fi

    if ! echo "${SCRIPT_CONFIG}" | jq -e --arg id "${site_id}" '
        .xray.lan as $lan |
        ($lan.port | type) == "number" and $lan.port >= 1 and $lan.port <= 65535 and
        (($lan.mtu // 1400) | type) == "number" and ($lan.mtu // 1400) >= 576 and
        all([$lan.serverAddress, $lan.serverName, $lan.publicKey, $lan.shortId][];
            type == "string" and length > 0
        ) and
        any($lan.sites[]?;
            .id == $id and
            (.accessUuid | type) == "string" and (.accessUuid | length) > 0 and
            (.reverseUuid | type) == "string" and (.reverseUuid | length) > 0 and
            (.localCidrs | type) == "array" and (.localCidrs | length) > 0 and
            all(.localCidrs[]; type == "string" and length > 0)
        )
    ' >/dev/null; then
        echo -e "${RED}[LAN]${NC} $(lan_text invalid_state)" >&2
        return 1
    fi

    server_address="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.serverAddress')" || return 1
    port="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.port')" || return 1
    server_name="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.serverName')" || return 1
    public_key="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.publicKey')" || return 1
    short_id="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.shortId')" || return 1
    tun_name="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.tunName // "xray0"')" || return 1
    mtu="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.mtu // 1400')" || return 1
    remote_cidrs="$(echo "${SCRIPT_CONFIG}" | jq -c --arg id "${site_id}" '[.xray.lan.sites[] | select(.id != $id) | .localCidrs[]] | unique')" || return 1
    local_cidrs="$(echo "${site}" | jq -c '.localCidrs')" || return 1
    mode="$(echo "${site}" | jq -r '.mode // "host"')" || return 1
    lan_interface="$(echo "${site}" | jq -r '.lanInterface // ""')" || return 1
    access_uuid="$(echo "${site}" | jq -r '.accessUuid')" || return 1
    reverse_uuid="$(echo "${site}" | jq -r '.reverseUuid')" || return 1
    reverse_in="lan-in-${site_id}"

    stream_settings="$(jq -n \
        --arg serverName "${server_name}" \
        --arg publicKey "${public_key}" \
        --arg shortId "${short_id}" '
        {
            network: "raw",
            security: "reality",
            realitySettings: {
                serverName: $serverName,
                publicKey: $publicKey,
                shortId: $shortId,
                fingerprint: "chrome",
                spiderX: "/"
            }
        }
    ')" || return 1

    config="$(jq -n \
        --arg tunName "${tun_name}" \
        --argjson mtu "${mtu}" \
        --arg reverseIn "${reverse_in}" \
        --arg address "${server_address}" \
        --argjson port "${port}" \
        --arg accessUuid "${access_uuid}" \
        --arg reverseUuid "${reverse_uuid}" \
        --argjson stream "${stream_settings}" \
        --argjson localCidrs "${local_cidrs}" \
        --argjson remoteCidrs "${remote_cidrs}" '
        {
            log: {loglevel: "warning"},
            routing: {
                rules: (
                    [
                        {ruleTag: "lan-reverse-local", inboundTag: [$reverseIn], ip: $localCidrs, outboundTag: "lan-local"},
                        {ruleTag: "lan-reverse-deny", inboundTag: [$reverseIn], outboundTag: "block"}
                    ] +
                    (if ($remoteCidrs | length) > 0 then
                        [{ruleTag: "lan-tun-to-hub", inboundTag: ["lan-tun"], ip: $remoteCidrs, outboundTag: "lan-to-hub"}]
                    else [] end) +
                    [
                        {ruleTag: "lan-tun-deny", inboundTag: ["lan-tun"], outboundTag: "block"}
                    ]
                )
            },
            inbounds: [
                {
                    tag: "lan-tun",
                    port: 0,
                    protocol: "tun",
                    settings: {name: $tunName, mtu: $mtu}
                }
            ],
            outbounds: [
                {
                    tag: "lan-to-hub",
                    protocol: "vless",
                    settings: {
                        address: $address,
                        port: $port,
                        id: $accessUuid,
                        flow: "xtls-rprx-vision-udp443",
                        encryption: "none"
                    },
                    streamSettings: $stream
                },
                {
                    tag: "lan-reverse-to-hub",
                    protocol: "vless",
                    settings: {
                        address: $address,
                        port: $port,
                        id: $reverseUuid,
                        flow: "xtls-rprx-vision",
                        encryption: "none",
                        reverse: {tag: $reverseIn}
                    },
                    streamSettings: $stream
                },
                {
                    tag: "lan-local",
                    protocol: "freedom",
                    settings: {
                        finalRules: [
                            {action: "allow", network: "tcp,udp", ip: $localCidrs}
                        ]
                    }
                },
                {tag: "block", protocol: "blackhole"}
            ]
        }
    ')" || return 1
    metadata="$(jq -n \
        --arg id "${site_id}" \
        --arg tunName "${tun_name}" \
        --argjson mtu "${mtu}" \
        --arg mode "${mode}" \
        --arg lanInterface "${lan_interface}" \
        --argjson localCidrs "${local_cidrs}" \
        --argjson remoteCidrs "${remote_cidrs}" '
        {
            siteId: $id,
            tunName: $tunName,
            mtu: $mtu,
            mode: $mode,
            lanInterface: $lanInterface,
            localCidrs: $localCidrs,
            remoteCidrs: $remoteCidrs
        }
    ')" || return 1

    export_root="${SCRIPT_CONFIG_DIR}/lan"
    export_dir="${export_root}/${site_id}"
    archive="${export_root}/xray-lan-${site_id}.tar.gz"
    (
        umask 077
        mkdir -p "${export_dir}" || exit 1
        chmod 700 "${export_root}" "${export_dir}" || exit 1
        printf '%s\n' "${config}" >"${export_dir}/config.json" || exit 1
        printf '%s\n' "${metadata}" >"${export_dir}/site.json" || exit 1
        cp -f "${CONFIG_DIR}/lan/install-edge.sh" "${export_dir}/install.sh" || exit 1
        cp -f "${CONFIG_DIR}/lan/xray-lan-net.sh" "${export_dir}/xray-lan-net.sh" || exit 1
        cp -f "${CONFIG_DIR}/lan/xray-lan.service" "${export_dir}/xray-lan.service" || exit 1
        cp -f "${CONFIG_DIR}/lan/README.txt" "${export_dir}/README.txt" || exit 1
        chmod 600 "${export_dir}/config.json" "${export_dir}/site.json" || exit 1
        chmod 700 "${export_dir}/install.sh" "${export_dir}/xray-lan-net.sh" || exit 1
        if command -v tar &>/dev/null; then
            tar -C "${export_root}" -czf "${archive}" "${site_id}" || exit 1
            chmod 600 "${archive}" || exit 1
        fi
    ) || return 1
    echo -e "${GREEN}[LAN]${NC} $(lan_text exported): ${export_dir}" >&2
    [[ -f "${archive}" ]] && echo -e "${GREEN}[LAN]${NC} $(lan_text archive): ${archive}" >&2
}

function handler_lan_export_all() {
    local site_id status=0
    while IFS= read -r site_id; do
        [[ -n "${site_id}" ]] || continue
        handler_lan_export_site "${site_id}" || status=1
    done < <(echo "${SCRIPT_CONFIG}" | jq -r '.xray.lan.sites[]?.id')
    return "${status}"
}
