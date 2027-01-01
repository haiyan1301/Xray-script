#!/usr/bin/env bash
# =============================================================================
# 脚本名称: firewall.sh
# 功能描述: 防火墙放行规则的唯一实现层（只定义函数）。
#           1) 账本访问器：读写 SCRIPT_CONFIG.xray.firewallRules[]；
#           2) 后端规则操作：存在性查询 / 删除 / 恢复（ufw、firewalld、iptables）；
#           3) 以 feature 为单位的高层 API：放行、回收、回滚。
#           所有放行都必须经由本文件的 firewall_owned_open 记录账本，否则卸载时
#           无法回收（旧版 open_xray_firewall_port 只改防火墙不记账本，已删除）。
#
# 账本条目结构（core/handler.sh 的 normalize_and_validate_xray_state 校验）:
#   {feature, backend, port, protocol, ipv4, ipv6}
#   - feature: 当前归属（'xray' / 'nginx' / 'node:<tag>' / 'lan' / 'reverse'）
#   - backend: ufw | firewalld | iptables
#   - ipv4/ipv6: 仅 iptables 后端有意义，记录本次实际插入的地址族，回滚时只删自己插的
#
# 约定:
#   - 只操作 INPUT 链：账本 schema 不含 chain/table/host，边缘网关的 FORWARD 规则
#     由 config/lan/xray-lan-net.sh 自行管理，不走本账本。
#   - 只定义函数：颜色 / PATH 由调用方提供（lib/common.sh），因此本文件不会与
#     service/*.sh、core/read.sh 等独立进程的 readonly 定义冲突。
#
# 作者: zxcvos
# 时间: 2025-07-25
# 版本: 1.0.0
#
# Copyright (C) 2025 zxcvos
# =============================================================================

# 防止重复 source
[[ -n "${_FIREWALL_SH_LOADED:-}" ]] && return 0
readonly _FIREWALL_SH_LOADED=1

# =============================================================================
# 内部工具
# =============================================================================

# 规则字段回传（避免在每个调用点重复 5 次 jq 取值）：
# firewall_rule_fields 成功后读取 _FW_BACKEND / _FW_PORT / _FW_PROTOCOL /
# _FW_IPV4 / _FW_IPV6。与 lib/protocols.sh 的 _PATH_ERROR 同一约定。
_FW_BACKEND=''
_FW_PORT=''
_FW_PROTOCOL=''
_FW_IPV4=''
_FW_IPV6=''

# =============================================================================
# 函数名称: firewall_rule_fields
# 功能描述: 从账本条目 JSON 中解出 5 个后端字段，写入 _FW_* 回传变量。
# 参数:
#   $1: 账本条目 JSON
# 返回值: 0-解析成功 1-字段缺失或不是合法 JSON
# =============================================================================
function firewall_rule_fields() {
    local parsed

    parsed="$(jq -er '
        select((.backend | IN("ufw","firewalld","iptables")) and
            (.port | type == "number" and floor == . and . >= 1 and . <= 65535) and
            (.protocol | IN("tcp","udp")) and
            (.ipv4 | type == "boolean") and (.ipv6 | type == "boolean")) |
        [.backend, .port, .protocol, .ipv4, .ipv6] | @tsv
    ' <<<"$1")" || return 1
    IFS=$'\t' read -r _FW_BACKEND _FW_PORT _FW_PROTOCOL _FW_IPV4 _FW_IPV6 <<<"${parsed}"
}

# =============================================================================
# 函数名称: firewall_rule_json
# 功能描述: 构造一条账本条目 JSON（单行紧凑格式）。
# 参数:
#   $1: feature  $2: backend  $3: port  $4: protocol  $5: ipv4  $6: ipv6
# 输出: 单行 JSON
# 返回值: 0-成功 1-参数不合法
# =============================================================================
function firewall_rule_json() {
    jq -n \
        --arg feature "$1" --arg backend "$2" \
        --argjson port "$3" --arg protocol "$4" \
        --argjson ipv4 "$5" --argjson ipv6 "$6" \
        '{feature:$feature,backend:$backend,port:$port,protocol:$protocol,ipv4:$ipv4,ipv6:$ipv6}'
}

# =============================================================================
# 函数名称: firewall_detect_backend
# 功能描述: 探测当前生效的防火墙后端，分支顺序与 firewall_owned_open 一致。
# 参数: 无
# 输出: ufw | firewalld | iptables | none
# 返回值: 总是 0
# =============================================================================
function firewall_detect_backend() {
    if command -v ufw &>/dev/null; then
        if grep -Eiq '^Status:[[:space:]]+active([[:space:]]|$)' <<<"$(LC_ALL=C ufw status 2>/dev/null || true)"; then
            printf 'ufw\n'
            return 0
        fi
        printf 'none\n'
        return 0
    fi
    if command -v firewall-cmd &>/dev/null; then
        if [[ "$(LC_ALL=C firewall-cmd --state 2>/dev/null || true)" == 'running' ]]; then
            printf 'firewalld\n'
            return 0
        fi
        printf 'none\n'
        return 0
    fi
    if command -v iptables &>/dev/null; then
        printf 'iptables\n'
        return 0
    fi
    printf 'none\n'
}

# =============================================================================
# 函数名称: firewall_ledger_features
# 功能描述: 列出账本中出现过的 feature（去重，每行一个）。
# 参数: 无
# 返回值: 0-成功 1-jq 失败
# =============================================================================
function firewall_ledger_features() {
    jq -r '(.xray.firewallRules // []) |
        if type == "array" and all(.[]; .feature | type == "string" and length > 0)
        then map(.feature) | unique[] else error("invalid firewall ledger") end' <<<"${SCRIPT_CONFIG}"
}

# =============================================================================
# 函数名称: firewall_ledger_rules
# 功能描述: 取出某个 feature 的账本条目（可按端口再过滤）。
# 参数:
#   $1: feature
#   $2: port（可选；空串表示该 feature 的全部端口）
# 输出: 单行 JSON 数组
# 返回值: 0-成功 1-jq 失败
# =============================================================================
function firewall_ledger_rules() {
    local feature="$1"
    local port="${2:-}"

    echo "${SCRIPT_CONFIG}" | jq -c \
        --arg feature "${feature}" --arg port "${port}" '
        [.xray.firewallRules[]? | select(.feature == $feature and ($port == "" or (.port | tostring) == $port))]
    '
}

# =============================================================================
# 函数名称: firewall_ledger_port_owned
# 功能描述: 判断某个端口/协议是否已被账本中任意 feature 接管。
#           历史规则提示用它跳过已记账的端口。
# 参数:
#   $1: port  $2: protocol
# 返回值: 0-已被接管 1-未被接管
# =============================================================================
function firewall_ledger_port_owned() {
    local found

    found="$(echo "${SCRIPT_CONFIG}" | jq -r \
        --argjson port "$1" --arg protocol "$2" \
        '[.xray.firewallRules[]? | select(.port == $port and .protocol == $protocol)][0] // empty')" || return 1
    [[ -n "${found}" ]]
}

# =============================================================================
# 函数名称: firewall_ledger_add
# 功能描述: 把一条规则并入账本（同 feature/port/protocol 去重），并更新 SCRIPT_CONFIG。
#           不落盘：由调用方决定何时写配置。
# 参数:
#   $1: 规则 JSON
# 返回值: 0-成功 1-失败（SCRIPT_CONFIG 保持不变）
# =============================================================================
function firewall_ledger_add() {
    local rule="$1"
    local updated

    updated="$(echo "${SCRIPT_CONFIG}" | jq --argjson rule "${rule}" '
        .xray.firewallRules = ((.xray.firewallRules // []) + [$rule] | unique_by([.feature,.port,.protocol]))
    ')" || return 1
    SCRIPT_CONFIG="${updated}"
}

# =============================================================================
# 函数名称: firewall_ledger_drop
# 功能描述: 从账本中移除某个 feature（可按端口再过滤）的条目，并更新 SCRIPT_CONFIG。
#           不落盘：由调用方决定何时写配置。
# 参数:
#   $1: feature
#   $2: port（可选；空串表示该 feature 的全部端口）
# 返回值: 0-成功 1-失败（SCRIPT_CONFIG 保持不变）
# =============================================================================
function firewall_ledger_drop() {
    local feature="$1"
    local port="${2:-}"
    local updated

    updated="$(echo "${SCRIPT_CONFIG}" | jq \
        --arg feature "${feature}" --arg port "${port}" '
        .xray.firewallRules = [
            .xray.firewallRules[]? |
            select(.feature != $feature or ($port != "" and (.port | tostring) != $port))
        ]
    ')" || return 1
    SCRIPT_CONFIG="${updated}"
}

# =============================================================================
# 函数名称: firewall_ledger_delta
# 功能描述: 计算 candidate 相对 previous 新增的账本条目（回滚时需要撤销的集合）。
# 参数:
#   $1: previous 配置 JSON
#   $2: candidate 配置 JSON
# 输出: JSON 数组
# 返回值: 无法核实新旧账本时返回失败，保留快照与当前记录。
# =============================================================================
function firewall_ledger_delta() {
    # 后端规则没有 feature 字段。切换协议仅变更归属时，回滚不能撤销原有的放行。
    jq -n \
        --argjson previous "$1" \
        --argjson candidate "$2" '
        def rules:
            (.xray.firewallRules // []) |
            if type == "array" then . else error("invalid firewall ledger") end;
        ($previous | rules) as $old |
        [($candidate | rules)[] as $rule |
            select(any($old[];
                .backend == $rule.backend and
                .port == $rule.port and .protocol == $rule.protocol
            ) | not) | $rule]
    '
}

# Permanent and runtime firewalld settings may diverge. A missing permanent
# rule alone is not proof that a live listener has been closed.
function firewalld_owned_port_state() {
    local port="$1" protocol="$2" code
    _FW_LIVE=0
    _FW_PERMANENT=0
    command -v firewall-cmd &>/dev/null || return 1
    [[ "$(LC_ALL=C firewall-cmd --state 2>/dev/null)" == running ]] || return 1
    if firewall-cmd --permanent --query-port="${port}/${protocol}" >/dev/null 2>&1; then
        _FW_PERMANENT=1
    else
        code=$?
        [[ "${code}" == 1 ]] || return 1
    fi
    if firewall-cmd --query-port="${port}/${protocol}" >/dev/null 2>&1; then
        _FW_LIVE=1
    else
        code=$?
        [[ "${code}" == 1 ]] || return 1
    fi
    return 0
}

# =============================================================================
# 后端规则操作
# =============================================================================

# =============================================================================
# 函数名称: firewall_rule_exists
# 功能描述: 查询一条账本条目对应的后端规则是否存在。
# 参数:
#   $1: 规则 JSON
# 返回值: 0-存在 1-不存在 2-后端不可用（无法判断）
# =============================================================================
function firewall_rule_exists() {
    local backend port protocol ipv4 ipv6 present=1 status

    firewall_rule_fields "$1" || return 2
    backend="${_FW_BACKEND}"
    port="${_FW_PORT}"
    protocol="${_FW_PROTOCOL}"
    ipv4="${_FW_IPV4}"
    ipv6="${_FW_IPV6}"

    case "${backend}" in
    ufw)
        command -v ufw &>/dev/null || return 2
        status="$(LC_ALL=C ufw show added 2>/dev/null)" || return 2
        grep -Eq "^ufw allow ${port}/${protocol}([[:space:]]|$)" <<<"${status}"
        ;;
    firewalld)
        firewalld_owned_port_state "${port}" "${protocol}" || return 2
        [[ "${_FW_PERMANENT}" == 1 || "${_FW_LIVE}" == 1 ]]
        ;;
    iptables)
        if [[ "${ipv4}" == 'true' ]]; then
            command -v iptables &>/dev/null || return 2
            if iptables -C INPUT -p "${protocol}" --dport "${port}" -j ACCEPT 2>/dev/null; then
                present=0
            else
                iptables -S INPUT >/dev/null 2>&1 || return 2
            fi
        fi
        if [[ "${ipv6}" == 'true' ]]; then
            command -v ip6tables &>/dev/null || return 2
            if ip6tables -C INPUT -p "${protocol}" --dport "${port}" -j ACCEPT 2>/dev/null; then
                present=0
            else
                ip6tables -S INPUT >/dev/null 2>&1 || return 2
            fi
        fi
        return "${present}"
        ;;
    *) return 2 ;;
    esac
}

# =============================================================================
# 函数名称: firewall_rule_remove_fields
# 功能描述: 按字段删除一条后端规则（规则不存在时视为成功）。
# 参数:
#   $1: backend  $2: port  $3: protocol  $4: ipv4  $5: ipv6
# 返回值: 0-成功 1-失败
# =============================================================================
function firewall_rule_remove_fields() {
    local backend="$1"
    local port="$2"
    local protocol="$3"
    local ipv4="$4"
    local ipv6="$5"
    local status=''

    case "${backend}" in
    ufw)
        command -v ufw &>/dev/null || return 1
        status="$(LC_ALL=C ufw show added 2>/dev/null)" || return 1
        if grep -Eq "^ufw allow ${port}/${protocol}([[:space:]]|$)" <<<"${status}"; then
            ufw delete allow "${port}"/"${protocol}" >/dev/null 2>&1
        fi
        ;;
    firewalld)
        firewalld_owned_port_state "${port}" "${protocol}" || return 1
        if [[ "${_FW_LIVE}" == 1 ]]; then
            firewall-cmd --remove-port="${port}/${protocol}" >/dev/null 2>&1 || return 1
        fi
        if [[ "${_FW_PERMANENT}" == 1 ]]; then
            firewall-cmd --permanent --remove-port="${port}/${protocol}" >/dev/null 2>&1 || return 1
        fi
        ;;
    iptables)
        if [[ "${ipv4}" == 'true' ]]; then
            command -v iptables &>/dev/null || return 1
            if iptables -C INPUT -p "${protocol}" --dport "${port}" -j ACCEPT 2>/dev/null; then
                iptables -D INPUT -p "${protocol}" --dport "${port}" -j ACCEPT >/dev/null 2>&1 || return 1
            else
                iptables -S INPUT >/dev/null 2>&1 || return 1
            fi
        fi
        if [[ "${ipv6}" == 'true' ]]; then
            command -v ip6tables &>/dev/null || return 1
            if ip6tables -C INPUT -p "${protocol}" --dport "${port}" -j ACCEPT 2>/dev/null; then
                ip6tables -D INPUT -p "${protocol}" --dport "${port}" -j ACCEPT >/dev/null 2>&1 || return 1
            else
                ip6tables -S INPUT >/dev/null 2>&1 || return 1
            fi
        fi
        ;;
    *) return 1 ;;
    esac
}

# =============================================================================
# 函数名称: firewall_rule_remove
# 功能描述: 删除一条账本条目对应的后端规则。
# 参数:
#   $1: 规则 JSON
# 返回值: 0-成功 1-失败
# =============================================================================
function firewall_rule_remove() {
    firewall_rule_fields "$1" || return 1
    firewall_rule_remove_fields \
        "${_FW_BACKEND}" "${_FW_PORT}" "${_FW_PROTOCOL}" "${_FW_IPV4}" "${_FW_IPV6}"
}

# =============================================================================
# 函数名称: firewall_rule_restore
# 功能描述: 恢复一条账本条目对应的后端规则（回滚时的补偿动作，已存在则跳过）。
# 参数:
#   $1: 规则 JSON
# 返回值: 0-成功 1-失败
# =============================================================================
function firewall_rule_restore() {
    local status

    firewall_rule_fields "$1" || return 1

    case "${_FW_BACKEND}" in
    ufw)
        command -v ufw &>/dev/null || return 1
        status="$(LC_ALL=C ufw show added 2>/dev/null)" || return 1
        grep -Eq "^ufw allow ${_FW_PORT}/${_FW_PROTOCOL}([[:space:]]|$)" <<<"${status}" ||
            ufw allow "${_FW_PORT}"/"${_FW_PROTOCOL}" >/dev/null 2>&1
        ;;
    firewalld)
        command -v firewall-cmd &>/dev/null || return 1
        [[ "$(LC_ALL=C firewall-cmd --state 2>/dev/null)" == 'running' ]] || return 1
        firewall-cmd --permanent --add-port="${_FW_PORT}"/"${_FW_PROTOCOL}" >/dev/null 2>&1 &&
            firewall-cmd --add-port="${_FW_PORT}"/"${_FW_PROTOCOL}" >/dev/null 2>&1
        ;;
    iptables)
        if [[ "${_FW_IPV4}" == 'true' ]]; then
            command -v iptables &>/dev/null || return 1
            iptables -C INPUT -p "${_FW_PROTOCOL}" --dport "${_FW_PORT}" -j ACCEPT 2>/dev/null ||
                iptables -I INPUT -p "${_FW_PROTOCOL}" --dport "${_FW_PORT}" -j ACCEPT 2>/dev/null || return 1
        fi
        if [[ "${_FW_IPV6}" == 'true' ]]; then
            command -v ip6tables &>/dev/null || return 1
            ip6tables -C INPUT -p "${_FW_PROTOCOL}" --dport "${_FW_PORT}" -j ACCEPT 2>/dev/null ||
                ip6tables -I INPUT -p "${_FW_PROTOCOL}" --dport "${_FW_PORT}" -j ACCEPT 2>/dev/null || return 1
        fi
        ;;
    *) return 1 ;;
    esac
}

# =============================================================================
# 函数名称: firewall_rules_restore
# 功能描述: 批量恢复账本条目（任一条失败都继续，最终返回 1）。
# 参数:
#   $@: 规则 JSON 列表
# 返回值: 0-全部成功 1-至少一条失败
# =============================================================================
function firewall_rules_restore() {
    local rule restore_status=0

    for rule in "$@"; do
        firewall_rule_restore "${rule}" || restore_status=1
    done
    return "${restore_status}"
}

# =============================================================================
# 高层 API（调用方只应使用这一层）
# =============================================================================

# 回滚运行配置或域名事务时只撤销新增放行。删除失败的规则须留在恢复后的账本中。
function firewall_rollback_config() {
    local previous="$1" candidate="$2" added rule failed='[]'
    added="$(firewall_ledger_delta "${previous}" "${candidate}")" || return 1
    while IFS= read -r rule; do
        [[ -n "${rule}" ]] || continue
        if ! firewall_rule_remove "${rule}"; then
            firewall_rule_restore "${rule}" || true
            failed="$(jq --argjson rule "${rule}" '. + [$rule]' <<<"${failed}")" || return 1
        fi
    done < <(jq -c '.[]' <<<"${added}")
    if [[ "${failed}" == '[]' ]]; then
        printf '%s\n' "${previous}"
    else
        echo 'Some newly opened firewall rules could not be removed; ownership records were retained.' >&2
        jq --argjson failed "${failed}" '.xray.firewallRules += $failed' <<<"${previous}"
    fi
}

# 检查目标端口上的现有策略，包括来源限制和拒绝规则。命中时输出 keep，
# 没有匹配则不输出。查询失败须中止，不能把读不到的白名单当作空白。
function firewall_port_policy() {
    local backend="$1" port="$2" protocol="$3" status="${4:-}" service='' command_name
    local permanent
    if [[ "${protocol}" == tcp ]]; then
        case "${port}" in
        80) service=http ;;
        443) service=https ;;
        esac
    fi
    case "${backend}" in
    ufw)
        [[ -n "${status}" ]] || status="$(LC_ALL=C ufw status 2>/dev/null)" || return 1
        # UFW 可显示端口、应用配置名、接口及 IPv6 标记，只匹配入站的目的端。
        awk -v p="${port}" -v proto="${protocol}" -v service="${service}" '
            /[[:space:]](ALLOW|LIMIT|DENY|REJECT)[[:space:]]/ && !/ (OUT|FWD) / {
                sub(/[[:space:]]+(ALLOW|LIMIT|DENY|REJECT)[[:space:]].*/, "")
                if (service == "http" && /^(Apache|WWW)( \(v6\))?$/) { print "keep"; exit }
                if (service && /^(Nginx|Apache|WWW) / &&
                    ($2 == "Full" || tolower($2) == service ||
                     (service == "https" && $2 == "Secure"))) { print "keep"; exit }
                for (i = 1; i <= NF; i++) {
                    split($i, spec, "/")
                    if (spec[2] && spec[2] != proto) continue
                    n = split(spec[1], ports, ",")
                    for (j = 1; j <= n; j++) {
                        if (ports[j] !~ /^[0-9]+(:[0-9]+)?$/) continue
                        k = split(ports[j], range, ":")
                        if (range[1]+0 <= p && p <= range[k]+0) { print "keep"; exit }
                    }
                }
            }' <<<"${status}"
        ;;
    firewalld)
        # 除独立端口外，服务名和 rich rule 也可放行特定来源。
        status="$(LC_ALL=C firewall-cmd --list-all 2>/dev/null)" || return 1
        permanent="$(LC_ALL=C firewall-cmd --permanent --list-all 2>/dev/null)" || return 1
        status+=$'\n'"${permanent}"
        awk -v p="${port}" -v proto="${protocol}" -v service="${service}" '
            function covers(spec, parts, n) {
                if (spec !~ /^[0-9]+(-[0-9]+)?$/) return 0
                n = split(spec, parts, "-")
                return parts[1]+0 <= p && p <= parts[n]+0
            }
            {
                for (i=1; i<=NF; i++) {
                    if (service && ($i == service || ($i == "service" &&
                        $(i+1) == "name=\"" service "\""))) { print "keep"; exit }
                    split($i, fields, "/")
                    if (fields[2] == proto && covers(fields[1])) { print "keep"; exit }
                    if ($i == "port" && $(i+1) ~ /^port="/ && $(i+2) == "protocol=\"" proto "\"") {
                        split($(i+1), value, "\"")
                        if (covers(value[2])) { print "keep"; exit }
                    }
                }
            }' <<<"${status}"
        ;;
    iptables)
        for command_name in iptables ip6tables; do
            [[ "${command_name}" != ip6tables || -r /proc/net/if_inet6 ]] || continue
            command -v "${command_name}" &>/dev/null || continue
            status="$("${command_name}" -S INPUT 2>/dev/null)" || return 1
            # 无限制的标准 ACCEPT 交给各地址族的 -C 精确匹配，允许补回缺失的另一族。
            if awk -v p="${port}" -v proto="${protocol}" '
                $0 ~ ("^-A INPUT -p " proto " (-m " proto " )?--dport " p " -j ACCEPT$") { next }
                $1 == "-A" && $2 == "INPUT" && index($0, " -p " proto " ") {
                    for (i = 3; i < NF; i++) if ($i ~ /^--dports?$/) {
                        n = split($(i+1), ports, ",")
                        for (j = 1; j <= n; j++) {
                            k = split(ports[j], range, ":")
                            if (range[1]+0 <= p && p <= range[k]+0) found = 1
                        }
                    }
                }
                END {exit !found}' <<<"${status}"; then
                echo keep
                return 0
            fi
        done
        ;;
    *) return 1 ;;
    esac
}

# =============================================================================
# 函数名称: firewall_owned_open
# 功能描述: 放行一个端口并记账本。
#           - 账本里已有同 port/protocol 的记录：补偿缺失的规则并交接归属；
#           - 后端里规则已存在（先于本脚本存在）：视为已放行，但不记账本，
#             因为无权在卸载时删除别人的规则；
#           - 后端未启用 / 没有后端：告警后返回 0（不视为失败）；
#           - 记账本失败：回滚刚插入的规则，保证账本与后端一致。
# 参数:
#   $1: feature  $2: port  $3: protocol(tcp|udp)
# 返回值: 0-已放行（含无需放行） 1-放行或记账失败
# =============================================================================
function firewall_owned_open() {
    local feature="$1"
    local port="$2"
    local protocol="$3"
    local backend='' ipv4=false ipv6=false rule existing_rule
    local policy updated_config previous_script_config ufw_status firewalld_status existence=0 partial=0

    [[ -n "${feature}" ]] || return 1
    # 字符串层先归一化再算术，理由同 core/check.sh 的 check_port：20 位十进制串在
    # Bash 的 64 位算术里会回绕（18446744073709551617 → 1），不做限位就可能给一个
    # 完全不同的端口放行。这里是与 core/check.sh 同源的守卫，调用方漏校验也兜得住。
    [[ "${port}" =~ ^[0-9]+$ ]] || return 1
    port="${port#"${port%%[!0]*}"}"
    port="${port:-0}"
    [[ "${#port}" -le 5 ]] || return 1
    port=$((10#${port}))
    ((port >= 1 && port <= 65535)) || return 1
    [[ "${protocol}" =~ ^(tcp|udp)$ ]] || return 1
    existing_rule="$(echo "${SCRIPT_CONFIG}" | jq -cr \
        --argjson port "${port}" --arg protocol "${protocol}" \
        '[.xray.firewallRules[]? | select(.port == $port and .protocol == $protocol)][0] // empty')" ||
        return 1
    if [[ -n "${existing_rule}" ]]; then
        firewall_rule_exists "${existing_rule}" || existence=$?
        [[ "${existence}" != 2 ]] || return 1
        if [[ "${existence}" == 1 || "${_FW_BACKEND}" == iptables ]]; then
            policy="$(firewall_port_policy "${_FW_BACKEND}" "${port}" "${protocol}")" || return 1
            if [[ -n "${policy}" ]]; then
                log_warn "$(t '.firewall.existing_policy') ${port}/${protocol}" >&2
            else
                firewall_rule_restore "${existing_rule}" || return 1
            fi
        fi
        if [[ "$(jq -r '.feature' <<<"${existing_rule}")" != "${feature}" ]]; then
            updated_config="$(jq --argjson rule "${existing_rule}" --arg feature "${feature}" '
                (.xray.firewallRules[] | select(. == $rule)).feature = $feature
            ' <<<"${SCRIPT_CONFIG}")" || return 1
            write_config "${updated_config}" "${SCRIPT_CONFIG_PATH}" || return 1
            SCRIPT_CONFIG="${updated_config}"
        fi
        return 0
    fi

    log_config "$(t '.firewall.open') ${feature} ${port}/${protocol}" >&2
    if command -v ufw &>/dev/null; then
        ufw_status="$(LC_ALL=C ufw status 2>/dev/null)" || return 1
        if grep -Eiq '^Status:[[:space:]]+active([[:space:]]|$)' <<<"${ufw_status}"; then
            policy="$(firewall_port_policy ufw "${port}" "${protocol}" "${ufw_status}")" || return 1
            if [[ -n "${policy}" ]]; then
                log_warn "$(t '.firewall.existing_policy') ${port}/${protocol}" >&2
                return 0
            fi
            if ! ufw allow "${port}"/"${protocol}" >/dev/null 2>&1; then
                _firewall_fail "${port}" "${protocol}"
                return 1
            fi
            backend='ufw'
        else
            log_warn "$(t '.firewall.inactive')" >&2
            return 0
        fi
    elif command -v firewall-cmd &>/dev/null; then
        firewalld_status="$(LC_ALL=C firewall-cmd --state 2>/dev/null || true)"
        [[ "${firewalld_status,,}" == 'running' ]] || {
            log_warn "$(t '.firewall.inactive')" >&2
            return 0
        }
        if firewall-cmd --permanent --query-port="${port}"/"${protocol}" >/dev/null 2>&1; then
            log_info "$(t '.firewall.ok') ${port}/${protocol}" >&2
            return 0
        else
            [[ "$?" == 1 ]] || return 1
        fi
        policy="$(firewall_port_policy firewalld "${port}" "${protocol}")" || return 1
        if [[ -n "${policy}" ]]; then
            log_warn "$(t '.firewall.existing_policy') ${port}/${protocol}" >&2
            return 0
        fi
        if ! firewall-cmd --permanent --add-port="${port}"/"${protocol}" >/dev/null 2>&1; then
            _firewall_fail "${port}" "${protocol}"
            return 1
        fi
        # 逐条修改运行时规则。全量 reload 会清空管理员未持久化的白名单。
        if ! firewall-cmd --add-port="${port}"/"${protocol}" >/dev/null 2>&1; then
            _firewall_fail "${port}" "${protocol}" || true
            firewall-cmd --permanent --remove-port="${port}"/"${protocol}" >/dev/null 2>&1 && return 1
            partial=1
        fi
        backend='firewalld'
    elif command -v iptables &>/dev/null; then
        policy="$(firewall_port_policy iptables "${port}" "${protocol}")" || return 1
        if [[ -n "${policy}" ]]; then
            log_warn "$(t '.firewall.existing_policy') ${port}/${protocol}" >&2
            return 0
        fi
        if ! iptables -C INPUT -p "${protocol}" --dport "${port}" -j ACCEPT 2>/dev/null; then
            if ! iptables -I INPUT -p "${protocol}" --dport "${port}" -j ACCEPT 2>/dev/null; then
                _firewall_fail "${port}" "${protocol}"
                return 1
            fi
            ipv4=true
        fi
        if [[ -r /proc/net/if_inet6 ]] && command -v ip6tables &>/dev/null &&
            ! ip6tables -C INPUT -p "${protocol}" --dport "${port}" -j ACCEPT 2>/dev/null; then
            if ip6tables -I INPUT -p "${protocol}" --dport "${port}" -j ACCEPT 2>/dev/null; then
                ipv6=true
            else
                _firewall_fail "${port}" "${protocol}" || true
                [[ "${ipv4}" == true ]] || return 1
                iptables -D INPUT -p "${protocol}" --dport "${port}" -j ACCEPT >/dev/null 2>&1 && return 1
                partial=1
            fi
        fi
        if [[ "${ipv4}" != 'true' && "${ipv6}" != 'true' ]]; then
            log_info "$(t '.firewall.ok') ${port}/${protocol}" >&2
            return 0
        fi
        backend='iptables'
    else
        log_warn "$(t '.firewall.skip')" >&2
        return 0
    fi

    rule="$(firewall_rule_json "${feature}" "${backend}" "${port}" "${protocol}" "${ipv4}" "${ipv6}")" || {
        firewall_rule_remove_fields \
            "${backend}" "${port}" "${protocol}" "${ipv4}" "${ipv6}" || true
        return 1
    }
    previous_script_config="${SCRIPT_CONFIG}"
    if ! firewall_ledger_add "${rule}"; then
        firewall_rule_remove "${rule}" || true
        SCRIPT_CONFIG="${previous_script_config}"
        return 1
    fi
    if ! write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"; then
        if firewall_rule_remove "${rule}"; then
            SCRIPT_CONFIG="${previous_script_config}"
        fi
        # 删除失败时保留内存中的归属记录，交给外层状态事务重试或落盘。
        return 1
    fi
    # 单个地址族或持久化规则未能撤销。先留下归属，再由外层事务重试。
    [[ "${partial}" == 0 ]] || return 1
    log_info "$(t '.firewall.ok') ${port}/${protocol}" >&2
}

# =============================================================================
# 函数名称: firewall_owned_close
# 功能描述: 回收某个 feature（可按端口过滤）的账本规则，并从账本中删除条目。
#           任一步失败都会做补偿回滚，保证「后端规则」与「账本」不会半途失配。
# 参数:
#   $1: feature
#   $2: port（可选；空串表示该 feature 的全部端口）
#   $3: defer_write（可选，1 = 只改内存不落盘，由外层事务统一写）
# 返回值: 0-成功 1-失败
# =============================================================================
function firewall_owned_close() {
    local feature="$1"
    local port="${2:-}"
    local defer_write="${3:-0}"
    local records rule existence_status
    local previous_script_config="${SCRIPT_CONFIG}"
    local -a removed_rules=()

    records="$(firewall_ledger_rules "${feature}" "${port}")" || return 1

    while IFS= read -r rule; do
        [[ -n "${rule}" ]] || continue
        if firewall_rule_exists "${rule}"; then
            if ! firewall_rule_remove "${rule}"; then
                firewall_rule_restore "${rule}" ||
                    echo 'Firewall rollback failed for the current owned port.' >&2
                firewall_rules_restore "${removed_rules[@]}" ||
                    echo 'Firewall rollback failed while closing owned ports.' >&2
                return 1
            fi
            removed_rules+=("${rule}")
        else
            existence_status=$?
            if [[ "${existence_status}" -eq 2 ]]; then
                firewall_rules_restore "${removed_rules[@]}" ||
                    echo 'Firewall rollback failed while closing owned ports.' >&2
                return 1
            fi
        fi
    done < <(echo "${records}" | jq -c '.[]')

    if ! firewall_ledger_drop "${feature}" "${port}"; then
        firewall_rules_restore "${removed_rules[@]}" ||
            echo 'Firewall rollback failed after state update failure.' >&2
        return 1
    fi
    if [[ "${defer_write}" -eq 1 ]]; then
        return 0
    fi
    if ! write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"; then
        SCRIPT_CONFIG="${previous_script_config}"
        firewall_rules_restore "${removed_rules[@]}" ||
            echo 'Firewall rollback failed after configuration write failure.' >&2
        return 1
    fi
}

# =============================================================================
# 函数名称: firewall_owned_restore_feature
# 功能描述: 回滚一个 feature 的放行状态：先恢复上一次的配置内容，再重新放行端口。
# 参数:
#   $1: 上一次的配置 JSON  $2: feature  $3: port  $4: protocol
# 返回值: 0-成功 1-失败
# =============================================================================
function firewall_owned_restore_feature() {
    local previous_script_config="$1"
    local feature="$2"
    local port="$3"
    local protocol="$4"
    local restore_status=0

    SCRIPT_CONFIG="${previous_script_config}"
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || restore_status=1
    firewall_owned_open "${feature}" "${port}" "${protocol}" || restore_status=1
    if [[ "${restore_status}" -ne 0 ]]; then
        echo "Failed to restore ${feature} firewall ownership state." >&2
    fi
    return "${restore_status}"
}

# =============================================================================
# 内部函数: _firewall_fail
# 功能描述: 打印放行失败日志（i18n 文案 + 端口/协议）。
# 参数: $1 port  $2 protocol
# 返回值: 总是 1
# =============================================================================
function _firewall_fail() {
    log_error "$(t '.firewall.fail') $1/$2" >&2
    return 1
}
