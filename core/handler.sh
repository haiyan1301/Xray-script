#!/usr/bin/env bash
#
# Copyright (C) 2025 zxcvos
#
# Xray-script:
#   https://github.com/zxcvos/Xray-script
# =============================================================================
# 注释: 通过 Qwen3-Coder 生成。
# 脚本名称: handler.sh
# 功能描述: X-UI 项目的处理器脚本。
#           负责执行具体的操作，如安装/卸载 Xray/Nginx、配置文件生成、
#           启动/停止服务、管理 Docker 容器、处理路由规则等。
#           由 main.sh 调用，根据传入参数执行相应功能。
# 作者: zxcvos
# 时间: 2025-07-25
# 版本: 1.0.0
# 依赖: bash, jq, curl, systemctl, crontab, sed, awk, grep, cut, tr
# 配置:
#   - ${SCRIPT_CONFIG_DIR}/config.json: 读取和写入脚本配置 (如版本、域名、密钥等)
#   - ${I18N_DIR}/${lang}.json: 用于读取具体的提示文本 (i18n 数据文件)
#   - ${CONFIG_DIR}/xray/*.json: 读取 Xray 配置模板
#   - ${CONFIG_DIR}/nginx/conf/*: 读取 Nginx 配置模板
#   - /usr/local/etc/xray/config.json: 读取和写入 Xray 最终配置文件
#   - /usr/local/nginx/conf/*: 读取和写入 Nginx 最终配置文件
#   - ${HOME}/.acme.sh/: 读取和写入 SSL 证书相关文件
# =============================================================================


# set -Eeuxo pipefail

# --- 环境与常量设置 ---
readonly CUR_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly CUR_FILE="$(basename "${BASH_SOURCE[0]}" | sed 's/\..*//')"
readonly PROJECT_ROOT="$(cd -P -- "${CUR_DIR}/.." && pwd -P)"

# 引入公共库
source "${PROJECT_ROOT}/lib/common.sh"
source "${PROJECT_ROOT}/lib/protocols.sh"
source "${PROJECT_ROOT}/lib/mkcp.sh"
source "${PROJECT_ROOT}/lib/nginx.sh"
source "${PROJECT_ROOT}/lib/relay.sh"
source "${PROJECT_ROOT}/lib/relay-menu.sh"
source "${PROJECT_ROOT}/lib/runtime-guard.sh"

# 定义项目内相关目录和脚本的路径
readonly SCRIPT_CONFIG_DIR="${HOME}/.xray-script"
readonly I18N_DIR="${PROJECT_ROOT}/i18n"
readonly CONFIG_DIR="${PROJECT_ROOT}/config"
readonly SERVICE_DIR="${PROJECT_ROOT}/service"
readonly TOOL_DIR="${PROJECT_ROOT}/tool"
readonly SCRIPT_XRAY_DIR="${CONFIG_DIR}/xray"
readonly NGINX_CONFIG_DIR="${NGINX_CONFIG_DIR_OVERRIDE:-/usr/local/nginx/conf}"
readonly NGINX_SERVICE_PATH="${NGINX_SERVICE_PATH_OVERRIDE:-/etc/systemd/system/nginx.service}"
readonly GENERATE_PATH="${CUR_DIR}/generate.sh"
readonly CHECK_PATH="${CUR_DIR}/check.sh"
readonly SHARE_PATH="${CUR_DIR}/share.sh"
readonly READ_PATH="${CUR_DIR}/read.sh"
readonly MENU_PATH="${CUR_DIR}/menu.sh"
readonly NGINX_PATH="${SERVICE_DIR}/nginx.sh"
readonly SSL_PATH="${SERVICE_DIR}/ssl.sh"
readonly DOCKER_PATH="${SERVICE_DIR}/docker.sh"
readonly TRAFFIC_PATH="${TOOL_DIR}/traffic.sh"
readonly GEODATA_PATH="${TOOL_DIR}/geodata.sh"
readonly LAN_PATH="${CUR_DIR}/lan.sh"
readonly XRAY_CONFIG_PATH="${XRAY_CONFIG_PATH_OVERRIDE:-/usr/local/etc/xray/config.json}"
readonly XRAY_BIN_PATH="${XRAY_BIN_PATH_OVERRIDE:-/usr/local/bin/xray}"
readonly SCRIPT_CONFIG_PATH="${SCRIPT_CONFIG_PATH_OVERRIDE:-${SCRIPT_CONFIG_DIR}/config.json}"
# Keep the installer API and its contents stable, including when using a mirror.
readonly XRAY_INSTALL_COMMIT='e42df6a772e60dd7b058f852262c4dbeb0bc231d'
readonly XRAY_INSTALL_SHA256='954666bb028ba8561b2218372b7db76ba051f8252b2db9195321e672263aab94'
readonly ACME_PATH="${HOME}/.acme.sh/acme.sh"
readonly CDN_XRAY_CERT_ROOT="${CDN_XRAY_CERT_DIR_OVERRIDE:-/usr/local/etc/xray/certs/cdn}"
# Keep the old variable as a root-path compatibility alias for callers that
# source handler.sh. New code must derive an identifier/source-specific target.
readonly CDN_XRAY_CERT_DIR="${CDN_XRAY_CERT_ROOT}"

# --- 全局变量声明 ---
declare SCRIPT_CONFIG="$(jq '.' "${SCRIPT_CONFIG_PATH}")"
declare XRAY_CONFIG=""
declare LANG_PARAM=''
declare -A CONFIG_DATA
declare NGINX_CONFIG_CHANGED=0

source "${LAN_PATH}"

function reset_config_data() {
    unset CONFIG_DATA
    declare -gA CONFIG_DATA
}

function get_cdn_backend() {
    normalize_cdn_backend "$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnBackend // ""')"
}

function validate_cdn_split_mode() {
    if [[ -n "$1" && "${2,,}" == 'stream-one' ]]; then
        log_error "$(t ".${CUR_FILE}.cdn_split.mode_invalid")" >&2
        return 1
    fi
}

function validate_sni_domains() {
    local origin="$1" cdn="$2"
    if [[ -n "${origin}" && "${origin,,}" == "${cdn,,}" ]]; then
        log_error "$(t ".${CUR_FILE}.cdn_split.sni_duplicate")" >&2
        return 1
    fi
}

function validate_cdn_split_domains() {
    local uplink downlink
    uplink="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdn // ""')"
    downlink="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')"
    [[ -n "${downlink}" ]] || return 0
    if ! exec_check '--domain-format' "${uplink}" >/dev/null 2>&1 ||
        ! exec_check '--domain-format' "${downlink}" >/dev/null 2>&1; then
        log_error "$(t ".${CUR_FILE}.cdn_split.domain_invalid")" >&2
        return 1
    fi
    if [[ "${uplink,,}" == "${downlink,,}" ]]; then
        log_error "$(t ".${CUR_FILE}.cdn_split.domain_duplicate")" >&2
        return 1
    fi
}

function certificate_path_component() {
    local value="${1,,}"

    [[ -n "${value}" && "${value}" != '.' && "${value}" != '..' ]] || return 1
    value="$(printf '%s' "${value}" | sed 's/[^a-z0-9._-]/_/g')"
    [[ -n "${value}" && "${value}" != '.' && "${value}" != '..' ]] || return 1
    printf '%s' "${value}"
}

function get_cdn_direct_cert_dir() {
    local domain="$1"
    local source="$2"
    local path_component source_dir

    path_component="$(certificate_path_component "${domain}")" || return 1
    case "${source}" in
    1) source_dir='acme' ;;
    2) source_dir='custom' ;;
    *) return 1 ;;
    esac
    printf '%s/%s/%s' "${CDN_XRAY_CERT_ROOT}" "${path_component}" "${source_dir}"
}

function get_hy2_cert_dir() {
    local identifier="$1"
    local source="$2"
    local path_component source_dir

    path_component="$(certificate_path_component "${identifier}")" || return 1
    case "${source}" in
    1|2) source_dir='acme' ;;
    3) source_dir='custom' ;;
    *) return 1 ;;
    esac
    printf '%s/hy2/%s/%s' \
        "${XRAY_CERT_DIR_OVERRIDE:-/usr/local/etc/xray/certs}" \
        "${path_component}" "${source_dir}"
}

function current_protocol_uses_nginx() {
    local config_tag
    config_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')"
    protocol_uses_nginx "${config_tag}" "$(get_cdn_backend)"
}

function is_cdn_direct_mode() {
    local config_tag
    config_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')"
    [[ "${config_tag,,}" == 'cdn' && "$(get_cdn_backend)" == 'xray' ]]
}

function xray_public_listen_address() {
    if [[ -r /proc/net/if_inet6 ]]; then
        printf '::\n'
    else
        printf '0.0.0.0\n'
    fi
}

function xray_runtime_owns_tcp_443() {
    [[ -r "${XRAY_CONFIG_PATH}" ]] || return 1
    jq -e '
        any(.inbounds[]?;
            (.port? == 443) and
            ((.streamSettings.network? // "") | IN("hysteria", "kcp") | not)
        )
    ' "${XRAY_CONFIG_PATH}" >/dev/null 2>&1
}

function xray_runtime_conflicts_with_nginx() {
    # A deleted or edited JSON says nothing about an already running daemon.
    # During a node replacement also check actual TCP/UDP listeners. ss may
    # hide process names in a container but still expose the owning UID.
    local listeners uid
    if [[ "${_XRAY_REPLACE_NODE:-0}" == 1 ]] &&
        listeners="$(ss -H -lntupe '( sport = :80 or sport = :443 )' 2>/dev/null)" && [[ -n "${listeners}" ]]; then
        [[ "${listeners}" == *'("xray",pid='* ]] && return 0
        if uid="$(id -u xray 2>/dev/null)" && [[ "${uid}" =~ ^[1-9][0-9]*$ &&
            "${listeners}" =~ [[:space:]]uid:${uid}([[:space:]]|$) ]]; then
            return 0
        fi
    fi
    [[ -r "${XRAY_CONFIG_PATH}" ]] || return 1
    jq -e '
        any(.inbounds[]?;
            (.port? == 443 or .port? == 80) and
            (((.listen? // "0.0.0.0") | tostring) as $l |
                (($l | startswith("127.")) or $l == "::1" or ($l | startswith("/")) or ($l | startswith("@"))) | not)
        )
    ' "${XRAY_CONFIG_PATH}" >/dev/null 2>&1
}

function get_xray_runtime_cert_dir() {
    local pair cert_file key_file

    [[ -r "${XRAY_CONFIG_PATH}" ]] || return 1
    pair="$(jq -r '
        [
            .inbounds[]?.streamSettings.tlsSettings.certificates[]?
            | select(
                (.certificateFile? | type) == "string" and
                (.keyFile? | type) == "string"
            )
        ][0] // empty
        | [.certificateFile, .keyFile]
        | @tsv
    ' "${XRAY_CONFIG_PATH}" 2>/dev/null)" || return 1
    IFS=$'\t' read -r cert_file key_file <<<"${pair}"
    [[ -n "${cert_file}" && -n "${key_file}" &&
        "$(basename "${cert_file}")" == 'fullchain.pem' &&
        "$(basename "${key_file}")" == 'privkey.pem' &&
        "$(dirname "${cert_file}")" == "$(dirname "${key_file}")" ]] ||
        return 1
    dirname "${cert_file}"
}

function recover_saved_nginx_state() {
    local active="$1" enabled="$2" restore_status=0
    [[ "${active}" =~ ^[01]$ && "${enabled}" =~ ^[01]$ ]] || return 1
    require_managed_nginx owned || return 1
    if [[ "${active}" == 1 ]]; then
        validate_nginx_effective_config || return 1
    fi
    # An unavailable Cloudreve backend must not prevent recovery of the
    # other virtual hosts and listeners on this Nginx instance.
    handler_restore_configured_web_backend || restore_status=1
    # The enclosing rollback decides whether the Xray process is a failed
    # candidate or the only still-running copy of a deleted configuration.
    restore_nginx_service_state "${active}" "${enabled}" keep-xray || return 1
    # An existing master may still have the candidate configuration in memory.
    if [[ "${active}" == 1 ]]; then
        systemctl -q reload nginx && systemctl -q is-active nginx || return 1
    fi
    return "${restore_status}"
}

function handler_recover_runtime_services() {
    local restore_status=0 xray_active="${2:-}" xray_enabled="${3:-}"
    local nginx_active="${4:-}" nginx_enabled="${5:-}"
    local activation_attempted="${6:-1}" keep_running=0
    if [[ -n "${xray_active}${xray_enabled}" ]]; then
        [[ "${xray_active}" =~ ^[01]$ && "${xray_enabled}" =~ ^[01]$ ]] || return 1
    fi
    if systemctl -q is-active xray; then
        if [[ "${xray_active}" == 1 && "${activation_attempted}" == 0 ]]; then
            keep_running=1
        else
            systemctl -q stop xray || return 1
        fi
    fi
    if current_protocol_uses_nginx; then
        if [[ -n "${nginx_active}" ]]; then
            recover_saved_nginx_state "${nginx_active}" "${nginx_enabled}" || restore_status=1
        elif [[ -z "${xray_active}" ]]; then
            handler_restore_configured_web_backend || restore_status=1
            handler_nginx_start recover || restore_status=1
        else
            # No owned Nginx was found when the transaction began.
            restore_status=1
        fi
    elif [[ "${1:-}" == from-nginx ]] && nginx_layout_matches owned; then
        handler_nginx_stop || restore_status=1
        handler_cloudreve_v3 'stop' || restore_status=1
        handler_cloudreve_v4 'stop' || restore_status=1
    fi
    if [[ "${keep_running}" == 1 ]]; then
        systemctl -q is-active xray || restore_status=1
    elif [[ -n "${xray_active}" ]]; then
        handler_restart refresh "${xray_active}" "${xray_enabled}" || restore_status=1
    else
        handler_start || restore_status=1
    fi
    handler_restore_certificate_renewal_hooks || restore_status=1
    return "${restore_status}"
}

function reject_nginx_action_in_cdn_direct_mode() {
    if ! is_cdn_direct_mode; then
        return 0
    fi
    log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_not_used")" >&2
    return 1
}

function set_xray_config_permissions() {
    local target="$1"

    # Runtime JSON contains client passwords and REALITY private keys.
    if id -u xray >/dev/null 2>&1; then
        chown root:xray "${target}" || return 1
        chmod 640 "${target}" || return 1
    else
        chmod 600 "${target}" || return 1
    fi
}

function validate_xray_runtime_config() (
    local config_path="$1" validation_file='' binary="${XRAY_BIN_PATH:-}"

    [[ "${XRAY_CONFIG_VALIDATE:-1}" != '0' ]] || return 0
    if [[ ! -x "${binary}" ]]; then
        cmd_exists xray || return 0
        binary=xray
    fi
    # Xray's test mode opens configured log files. A privileged validation must
    # not create root-owned logs that the User=xray service cannot reopen.
    # Keep the copy beside the candidate so relative configuration paths retain
    # the same base, and leave the configuration being committed unchanged.
    validation_file="$(mktemp "${config_path}.validate.XXXXXX.json")" || return 1
    trap 'rm -f -- "${validation_file}"' EXIT
    jq '.log.access = "none" | .log.error = "none"' "${config_path}" >"${validation_file}" || return 1
    "${binary}" run -test -c "${validation_file}"
)

function prepare_xray_managed_logs() {
    local config_path="$1" managed_logs='' log_path
    local log_dir='/var/log/xray'

    [[ "${EUID}" -eq 0 ]] && id -u xray >/dev/null 2>&1 || return 0
    managed_logs="$(jq -r '
        [.log.access, .log.error] | unique[] |
        select(. == "/var/log/xray/access.log" or . == "/var/log/xray/error.log")
    ' "${config_path}")" || return 1
    [[ -n "${managed_logs}" ]] || return 0
    # Repair only this project's exact default paths. Never follow a managed
    # path into a custom logging location or change a linked file's ownership.
    if [[ -L "${log_dir}" || ( -e "${log_dir}" && ! -d "${log_dir}" ) ]]; then
        echo "Refusing to change an unsafe managed Xray log directory: ${log_dir}" >&2
        return 1
    fi
    if [[ ! -d "${log_dir}" ]]; then
        install -d -m 700 -o xray -g xray -- "${log_dir}" || return 1
    fi
    chown --no-dereference xray:xray -- "${log_dir}" && chmod 700 "${log_dir}" || return 1
    while IFS= read -r log_path; do
        if [[ -L "${log_path}" || ( -e "${log_path}" && ! -f "${log_path}" ) ]]; then
            echo "Refusing to change an unsafe managed Xray log file: ${log_path}" >&2
            return 1
        fi
        [[ -f "${log_path}" ]] || continue
        [[ "$(stat -c '%h' -- "${log_path}")" == 1 ]] || return 1
        chown --no-dereference xray:xray -- "${log_path}" && chmod 600 "${log_path}" || return 1
    done <<<"${managed_logs}"
}

function write_xray_runtime_config() {
    local content="$1"
    local target="${XRAY_CONFIG_PATH}"
    local temp_file validation_output

    if [[ -z "${content}" ]] || ! printf '%s\n' "${content}" | jq empty 2>/dev/null; then
        echo -e "${RED}[Error]${NC} Refusing to write an invalid Xray JSON configuration." >&2
        return 1
    fi

    temp_file="$(mktemp "${target}.tmp.XXXXXX.json")" || return 1
    printf '%s\n' "${content}" >"${temp_file}" || {
        rm -f -- "${temp_file}"
        return 1
    }

    if ! validation_output="$(validate_xray_runtime_config "${temp_file}" 2>&1)"; then
        echo -e "${RED}[Xray]${NC} Configuration validation failed:" >&2
        printf '%s\n' "${validation_output}" >&2
        rm -f -- "${temp_file}"
        return 1
    fi

    prepare_xray_managed_logs "${temp_file}" || {
        rm -f -- "${temp_file}"
        return 1
    }
    set_xray_config_permissions "${temp_file}" || {
        rm -f -- "${temp_file}"
        return 1
    }

    sync "${temp_file}" && runtime_guard_assert_current && mv -fT -- "${temp_file}" "${target}" || {
        rm -f -- "${temp_file}"
        return 1
    }
}

function commit_xray_and_script_config() {
    local runtime_content="$1"
    local script_content="$2"
    local runtime_temp script_temp runtime_backup='' script_backup=''
    local runtime_existed=0 script_existed=0 validation_output
    local runtime_restore_failed=0

    if [[ -z "${runtime_content}" ]] || ! printf '%s\n' "${runtime_content}" | jq empty 2>/dev/null ||
        [[ -z "${script_content}" ]] || ! printf '%s\n' "${script_content}" | jq empty 2>/dev/null; then
        echo -e "${RED}[Error]${NC} Refusing to commit invalid JSON configuration." >&2
        return 1
    fi

    runtime_temp="$(mktemp "${XRAY_CONFIG_PATH}.tmp.XXXXXX.json")" || return 1
    script_temp="$(mktemp "${SCRIPT_CONFIG_PATH}.tmp.XXXXXX")" || {
        rm -f -- "${runtime_temp}"
        return 1
    }
    if ! printf '%s\n' "${runtime_content}" >"${runtime_temp}" ||
        ! printf '%s\n' "${script_content}" >"${script_temp}"; then
        rm -f -- "${runtime_temp}" "${script_temp}"
        return 1
    fi

    if ! validation_output="$(validate_xray_runtime_config "${runtime_temp}" 2>&1)"; then
        echo -e "${RED}[Xray]${NC} Configuration validation failed:" >&2
        printf '%s\n' "${validation_output}" >&2
        rm -f -- "${runtime_temp}" "${script_temp}"
        return 1
    fi

    prepare_xray_managed_logs "${runtime_temp}" || {
        rm -f -- "${runtime_temp}" "${script_temp}"
        return 1
    }
    if [[ -e "${XRAY_CONFIG_PATH}" ]]; then
        runtime_existed=1
        runtime_backup="$(mktemp "${XRAY_CONFIG_PATH}.rollback.XXXXXX")" || {
            rm -f -- "${runtime_temp}" "${script_temp}"
            return 1
        }
        cp -p -- "${XRAY_CONFIG_PATH}" "${runtime_backup}" || {
            rm -f -- "${runtime_temp}" "${script_temp}" "${runtime_backup}"
            return 1
        }
    fi
    set_xray_config_permissions "${runtime_temp}" || {
        rm -f -- "${runtime_temp}" "${script_temp}" "${runtime_backup}"
        return 1
    }

    chmod 600 "${script_temp}" && sync "${runtime_temp}" "${script_temp}" || {
        rm -f -- "${runtime_temp}" "${script_temp}" "${runtime_backup}"
        return 1
    }
    if [[ -e "${SCRIPT_CONFIG_PATH}" ]]; then
        script_existed=1
        script_backup="$(mktemp "${SCRIPT_CONFIG_PATH}.rollback.XXXXXX")" || {
            rm -f -- "${runtime_temp}" "${script_temp}" "${runtime_backup}"
            return 1
        }
        cp -p -- "${SCRIPT_CONFIG_PATH}" "${script_backup}" || {
            rm -f -- "${runtime_temp}" "${script_temp}" "${runtime_backup}" "${script_backup}"
            return 1
        }
    fi

    if declare -F runtime_guard_assert_current >/dev/null && ! runtime_guard_assert_current; then
        rm -f -- "${runtime_temp}" "${script_temp}" "${runtime_backup}" "${script_backup}"
        return 1
    fi
    if ! mv -fT -- "${runtime_temp}" "${XRAY_CONFIG_PATH}"; then
        rm -f -- "${runtime_temp}" "${script_temp}" "${runtime_backup}" "${script_backup}"
        return 1
    fi
    if ! mv -fT -- "${script_temp}" "${SCRIPT_CONFIG_PATH}"; then
        if [[ "${runtime_existed}" -eq 1 ]]; then
            if mv -fT -- "${runtime_backup}" "${XRAY_CONFIG_PATH}"; then
                runtime_backup=''
            else
                runtime_restore_failed=1
            fi
        else
            rm -f -- "${XRAY_CONFIG_PATH}" || runtime_restore_failed=1
        fi
        if [[ "${script_existed}" -eq 0 ]]; then
            rm -f -- "${SCRIPT_CONFIG_PATH}"
        fi
        rm -f -- "${script_temp}" "${script_backup}"
        if [[ "${runtime_restore_failed}" -ne 0 ]]; then
            echo -e "${RED}[Error]${NC} Failed to restore the previous Xray runtime configuration." >&2
            if [[ -n "${runtime_backup}" ]]; then
                printf 'Xray runtime recovery copy retained at: %s\n' "${runtime_backup}" >&2
            else
                printf 'Uncommitted Xray runtime remains at: %s\n' "${XRAY_CONFIG_PATH}" >&2
            fi
        fi
        return 1
    fi

    rm -f -- "${runtime_backup}" "${script_backup}"
    if [[ "${_XRAY_TRANSACTION_ACTIVE:-0}" == 1 ]]; then
        _XRAY_TRANSACTION_COMMITTED=1
    fi
    if [[ "${_XRAY_RUNTIME_GUARD_ARMED:-0}" == 1 ]]; then
        runtime_guard_after_commit "${runtime_content}" "${script_content}" || return 1
    fi
}

function user_route_rules() {
    jq -c '
        def is_derived_rule:
            ((.ruleTag // "") | tostring) as $tag |
            $tag == "api" or
            $tag == "private-ip" or
            $tag == "reverse-portal" or
            ($tag | startswith("anti-steal-")) or
            ($tag | startswith("lan-")) or
            # 可选默认拦截规则（bt/cn-ip/ad-domain）由各自的开关在每次生成时重建，
            # 不属于用户持久化意图；旧版本曾把它们写进 .rules，这里一并过滤，
            # 避免用户关闭开关后旧规则仍从 .rules 被重新合并生效。
            $tag == "bt" or
            $tag == "cn-ip" or
            $tag == "ad-domain" or
            $tag == "xray-script-relay" or
            ($tag | startswith("xray-script-relay-"));
        if type == "array" then map(select(is_derived_rule | not)) else [] end
    '
}

function merge_user_route_rules() {
    local rules="$1"

    XRAY_CONFIG="$(printf '%s\n' "${XRAY_CONFIG}" | jq --argjson rules "${rules}" '
        reduce $rules[] as $rule (.;
            ($rule.ruleTag // "") as $tag |
            if any(.routing.rules[]?; (.ruleTag // "") == $tag) then
                .routing.rules |= map(if (.ruleTag // "") == $tag then $rule else . end)
            else
                .routing.rules += [$rule]
            end
        )
    ')" || return 1
}

# =============================================================================
# 函数名称: xray_rules_reset_is_current
# 功能描述: 判断 .xray.rules.reset=1 是否为「当前脚本版本刚写入」的一次性标志。
#           旧版本（≤ v2026.09.05）把 reset 默认持久化为 1 且永不复位；升级后第一次
#           重建会把这个遗留标志当成用户意图，连刚新增的自定义规则一起抹掉，命令却
#           返回成功。写入方因此同时落一个版本戳 .xray.rules.resetBy：没有戳（旧版本
#           写的）或戳与当前 .version 不一致（升级前写的）都按遗留处理，只清标志。
# 参数: 无（读取全局 SCRIPT_CONFIG）
# 返回值: 0-当前版本写入的标志 1-遗留标志
# =============================================================================
function xray_rules_reset_is_current() {
    local stamped='' current=''
    stamped="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.rules.resetBy // ""')" || return 1
    [[ -n "${stamped}" ]] || return 1
    current="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.version // ""')" || return 1
    [[ "${stamped}" == "${current}" ]]
}

function normalize_and_validate_xray_state() {
    SCRIPT_CONFIG="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq '
        def state_bit($value):
            if $value == null or $value == "" then 0
            else ($value | tonumber? // -1)
            end;
        .xray.warp = state_bit(.xray.warp) |
        .xray.reverse = state_bit(.xray.reverse) |
        .xray.rules.reset = state_bit(.xray.rules.reset) |
        .xray.rules.resetBy = ((.xray.rules.resetBy // "") | tostring) |
        .xray.rules.bt = state_bit(.xray.rules.bt) |
        .xray.rules.cn = state_bit(.xray.rules.cn) |
        .xray.rules.ad = state_bit(.xray.rules.ad) |
        .xray.serverNames = (.xray.serverNames // []) |
        .xray.shortIds = (.xray.shortIds // []) |
        .xray.nodes = (.xray.nodes // []) |
        .xray.firewallRules = (.xray.firewallRules // []) |
        .rules = (.rules // []) |
        if (.xray.lan // null) == null then
            .xray.lan = {enabled:0,role:"hub",port:9443,target:"",serverName:"",serverAddress:"",privateKey:"",publicKey:"",shortId:"",tunName:"xray0",mtu:1400,sites:[]}
        else
            .xray.lan.enabled = state_bit(.xray.lan.enabled) |
            .xray.lan.sites = (.xray.lan.sites // [])
        end
    ')" || return 1

    if ! printf '%s\n' "${SCRIPT_CONFIG}" | jq -e '
        def bit: type == "number" and (. == 0 or . == 1);
        def port: type == "number" and floor == . and . >= 1 and . <= 65535;
        def string_array: type == "array" and all(.[]; type == "string");
        .xray as $x |
        ($x | type) == "object" and
        ($x.tag | type) == "string" and ($x.tag | length) > 0 and
        ($x.port | port) and
        ($x.warp | bit) and
        ($x.reverse | bit) and
        ($x.rules | type) == "object" and
        ($x.rules.reset | bit) and ($x.rules.bt | bit) and
        ($x.rules.cn | bit) and ($x.rules.ad | bit) and
        ($x.serverNames | string_array) and ($x.shortIds | string_array) and
        (($x.path // "") | type) == "string" and
        (($x.privateKey // "") | type) == "string" and
        (($x.target // "") | type) == "string" and
        ($x.nodes | type) == "array" and
        (if ($x.tag | ascii_downcase) == "multi" then
            $x.xdns == null and
            (if any($x.nodes[]; .xdns != null) then
                ([$x.nodes[] | select(.port == 53)] | length) == 1 and
                all($x.nodes[]; .xdns == null or ((.tag | ascii_downcase) == "mkcp" and .port == 53))
            else true end)
        else $x.xdns == null or (($x.tag | ascii_downcase) == "mkcp" and $x.port == 53) end) and
        ($x.firewallRules | type) == "array" and
        all($x.firewallRules[];
            type == "object" and (.feature | type) == "string" and (.feature | length) > 0 and
            (.backend | IN("ufw", "firewalld", "iptables")) and (.port | port) and
            (.protocol | IN("tcp", "udp")) and
            ((.ipv4 | type) == "boolean") and ((.ipv6 | type) == "boolean") and
            (if .backend == "iptables" then (.ipv4 or .ipv6) else true end)
        ) and
        (.rules | type) == "array" and
        all(.rules[]; type == "object" and (.ruleTag | type) == "string" and (.ruleTag | length) > 0) and
        (if $x.reverse == 1 then
            ($x.reversePort | port) and
            ($x.reverseTarget | type) == "string" and ($x.reverseTarget | length) > 0 and
            ($x.reverseUuid | type) == "string" and ($x.reverseUuid | length) > 0
        else true end) and
        ($x.lan | type) == "object" and ($x.lan.enabled | bit) and
        (($x.lan.role // "") | type) == "string" and
        (($x.lan.port // 9443) | port) and
        (($x.lan.target // "") | type) == "string" and
        (($x.lan.serverName // "") | type) == "string" and
        (($x.lan.serverAddress // "") | type) == "string" and
        (($x.lan.privateKey // "") | type) == "string" and
        (($x.lan.publicKey // "") | type) == "string" and
        (($x.lan.shortId // "") | type) == "string" and
        (($x.lan.tunName // "xray0") | type) == "string" and
        (($x.lan.mtu // 1400) | type) == "number" and
        ($x.lan.sites | type) == "array"
    ' >/dev/null; then
        echo -e "${RED}[Error]${NC} Invalid or incomplete Xray script state." >&2
        return 1
    fi

    if [[ "$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reverse')" -eq 1 ]]; then
        local reverse_target config_tag
        reverse_target="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reverseTarget')" || return 1
        config_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag')" || return 1
        if ! parse_host_port "${reverse_target}"; then
            echo -e "${RED}[Error]${NC} Invalid reverse proxy target: ${reverse_target}" >&2
            return 1
        fi
        if ! protocol_supports_reverse "${config_tag}"; then
            echo -e "${RED}[Error]${NC} Reverse proxy is not supported by ${config_tag}." >&2
            return 1
        fi
    fi
}

# A confirmed uninstall must restore typed defaults. Recursive zeroing leaves
# an invalid routing snapshot, empty relay mode, zero ports and empty nodes.
function purged_xray_state() {
    jq -e --arg mode "${1:-purge}" --slurpfile defaults "${PROJECT_ROOT}/config.json" '
        if ($defaults | length) == 1 and ($defaults[0].xray | type) == "object" and
           $defaults[0].xray.version == "" and $defaults[0].xray.relay.mode == "off" and
           $defaults[0].xray.runtimeRoutingSnapshot == null then
            # Nginx can outlive Xray. Keep only its role, not any Xray
            # credentials or user routing rules, for renewal and handoff.
            ((.xray.tag // "") | ascii_downcase) as $tag |
            if $tag == "sni" or ($tag == "cdn" and .xray.cdnBackend != "xray") then
                .nginx.retainedTag = $tag
            else . end |
            if $mode == "purge" then .rules = [] else . end |
            .xray = $defaults[0].xray
        else error("Missing default Xray state") end
    ' <<<"${SCRIPT_CONFIG}"
}

function migrate_legacy_xray_purge() {
    # Only accept the exact old purge shape, with no surviving runtime or
    # binary. Never turn a lost runtime with a real snapshot into a fresh install.
    [[ ! -e "${XRAY_BIN_PATH}" && ! -L "${XRAY_BIN_PATH}" &&
        ! -e "${XRAY_CONFIG_PATH}" && ! -L "${XRAY_CONFIG_PATH}" ]] || return 0
    if jq -e '.xray |
        .tag == "" and .version == "" and .port == 0 and
        .runtimeRoutingSnapshot == {version:0,sha256:""} and
        .relay.mode == "" and .relay.active == "" and
        all(.. | scalars; . == "" or . == 0 or . == false)
    ' <<<"${SCRIPT_CONFIG}" >/dev/null; then
        SCRIPT_CONFIG="$(purged_xray_state migrate)" || return 1
    fi
}

# Compare only deterministic generations of trusted script state. The legacy
# flag reproduces sniffing before routeOnly preservation was introduced.
function runtime_guard_expected_runtime() (
    SCRIPT_CONFIG="$1"
    _XRAY_LEGACY_SNIFFING="${2:-0}"
    _XRAY_LEGACY_RULE_ORDER="${3:-0}"
    _XRAY_GENERATE_ONLY=1
    _XRAY_RUNTIME_GUARD_DRY_RUN=1
    # Only the caller's independently verified legacy address may override loopback.
    local verified_warp_host="${4:-127.0.0.1}"
    obtain_warp_endpoint() { printf '%s\n' "${verified_warp_host}"; }
    handler_xray_config 1 >&2 || return 1
    printf '%s\n' "${XRAY_CONFIG}"
)

# Verify old runtime before rebuilding. Legacy installations are compared with a
# side-effect-free generation from their old disk state, never blindly adopted.
function runtime_guard_preflight() {
    [[ "${_XRAY_RUNTIME_GUARD_DRY_RUN:-0}" != 1 ]] || return 0
    if [[ "${_XRAY_RUNTIME_GUARD_ARMED:-0}" == 1 ]]; then
        runtime_guard_assert_current
        return $?
    fi
    local expected='' old_state=''
    if [[ -f "${XRAY_CONFIG_PATH}" ]] &&
        [[ "$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.runtimeRoutingSnapshot // empty')" == '' ]]; then
        old_state="$(jq -s -e 'if length == 1 and (.[0] | type == "object") then .[0] else error("invalid state") end' "${SCRIPT_CONFIG_PATH}")" || return 1
        local legacy_host=''
        if jq -e '(.xray.warp | tonumber?) == 1' <<<"${old_state}" >/dev/null; then
            legacy_host="$(jq -er '.outbounds[]? | select(.tag=="warp" and .protocol=="socks") |
                .settings.servers[0].address // .settings.address // empty' "${XRAY_CONFIG_PATH}" 2>/dev/null)" || legacy_host=''
            if [[ "${legacy_host}" == 127.0.0.1 ]] || ! valid_ip_literal "${legacy_host}" ||
                ! exec_docker --verify-legacy-warp-address "${legacy_host}"; then
                legacy_host=''
            fi
        fi
        expected="$(runtime_guard_expected_runtime "${old_state}" 0 0 "${legacy_host}")" || {
            runtime_guard_error 'cannot reconstruct the legacy routing baseline / 无法重建旧版路由基准'
            return 1
        }
        # Allow only exact older generator outputs. Never import rules from
        # the live file. Both sniffing variants predate block-first ordering.
        local actual_snapshot='' expected_snapshot='' legacy_expected='' variant
        actual_snapshot="$(runtime_routing_snapshot "$(cat -- "${XRAY_CONFIG_PATH}")")" || actual_snapshot=''
        expected_snapshot="$(runtime_routing_snapshot "${expected}")" || return 1
        if [[ -n "${actual_snapshot}" && "${actual_snapshot}" != "${expected_snapshot}" ]]; then
            local rule_order matched=0 flat_expected
            for rule_order in 0 1; do
                for variant in 0 1; do
                    if [[ "${rule_order}" -eq 0 && "${variant}" -eq 0 ]]; then
                        legacy_expected="${expected}"
                    else
                        legacy_expected="$(runtime_guard_expected_runtime "${old_state}" "${variant}" "${rule_order}" "${legacy_host}")" || return 1
                    fi
                    if [[ "$(runtime_routing_snapshot "${legacy_expected}")" == "${actual_snapshot}" ]]; then
                        expected="${legacy_expected}"
                        matched=1
                        break
                    fi
                    # Compare a second deterministic rendering of the trusted
                    # state. Do not normalize or import the live JSON.
                    flat_expected="$(flatten_managed_outbounds "${legacy_expected}")" || return 1
                    if [[ "$(runtime_routing_snapshot "${flat_expected}")" == "${actual_snapshot}" ]]; then
                        expected="${flat_expected}"
                        matched=1
                        break
                    fi
                done
                [[ "${matched}" -eq 1 ]] && break
            done
        fi
    fi
    runtime_guard_begin "${SCRIPT_CONFIG}" "${expected}"
}

function apply_xray_state_transaction() {
    local previous_script_config="$1"
    local previous_xray_config="$2"
    local rollback_script_config
    runtime_guard_preflight || return 1
    local -a restart_args=()
    local active=0 enabled=0
    if [[ "${3:-}" == refresh ]]; then
        systemctl -q is-active xray && active=1
        systemctl -q is-enabled xray && enabled=1
        restart_args=(refresh "${active}" "${enabled}")
    fi
    local _XRAY_TRANSACTION_ACTIVE=1 _XRAY_TRANSACTION_COMMITTED=0

    if handler_xray_config 1 && handler_restart "${restart_args[@]}"; then
        return 0
    fi

    # A validation/drift failure before the first commit changed neither file
    # nor service. In particular never "roll back" over an external editor.
    if [[ "${_XRAY_TRANSACTION_COMMITTED}" != 1 ]]; then
        SCRIPT_CONFIG="${previous_script_config}"
        XRAY_CONFIG="${previous_xray_config}"
        return 1
    fi
    runtime_guard_assert_current || return 1
    runtime_guard_disarm
    rollback_script_config="$(firewall_rollback_config "${previous_script_config}" "${SCRIPT_CONFIG}")" || return 1
    SCRIPT_CONFIG="${rollback_script_config}"
    XRAY_CONFIG="${previous_xray_config}"
    if ! commit_xray_and_script_config "${previous_xray_config}" "${rollback_script_config}" ||
        ! handler_restart "${restart_args[@]}"; then
        echo 'Xray state rollback failed.' >&2
    fi
    return 1
}

# =============================================================================
# handler.sh 专用函数
# =============================================================================
# _error（打印红色错误标题后 exit 1）由 lib/log.sh 统一提供。

function exec_generate() {
    bash "${GENERATE_PATH}" "$@"
}

function exec_docker() {
    _XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD="${_XRAY_RUNTIME_GUARD_LOCK_FD:-${_XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD:-}}" \
        bash "${DOCKER_PATH}" "$@" || return 1
}

function exec_nginx() {
    _XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD="${_XRAY_RUNTIME_GUARD_LOCK_FD:-${_XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD:-}}" \
        bash "${NGINX_PATH}" "$@"
}

function exec_ssl() {
    bash "${SSL_PATH}" "$@"
}

function exec_check() {
    bash "${CHECK_PATH}" "$@"
}

# =============================================================================
# 函数名称: exec_check_dns
# 功能描述: 调用 core/check.sh 的 DNS 校验，并把本进程探测到的公网地址传下去。
#           公网地址在一次 handler 调用内只探测一次，避免每个域名都重新请求。
# 参数:
#   $1: 待校验的域名
# 返回值: 与 check.sh --dns 一致
# =============================================================================
declare _DNS_PROBE_DONE=0
declare _DNS_PROBE_IPV4=''
declare _DNS_PROBE_IPV6=''

function exec_check_dns() {
    local domain="$1"
    local status=0

    if [[ "${_DNS_PROBE_DONE}" -eq 0 ]]; then
        _DNS_PROBE_DONE=1
        probe_public_ip || true
        _DNS_PROBE_IPV4="${PUBLIC_IPV4}"
        _DNS_PROBE_IPV6="${PUBLIC_IPV6}"
    fi
    export CHECK_DNS_IP_PROBED=1
    export CHECK_DNS_EXPECTED_IPV4="${_DNS_PROBE_IPV4}"
    export CHECK_DNS_EXPECTED_IPV6="${_DNS_PROBE_IPV6}"
    exec_check '--dns' "${domain}" || status=$?
    unset CHECK_DNS_IP_PROBED CHECK_DNS_EXPECTED_IPV4 CHECK_DNS_EXPECTED_IPV6
    return "${status}"
}

# =============================================================================
# 函数名称: list_existing_certs
# 功能描述: 扫描系统中已有的 SSL 证书。
#           1. 扫描 Nginx 证书目录 (/usr/local/nginx/conf/certs/)
#           2. 扫描 Xray 证书目录 (/usr/local/etc/xray/certs/)
#           3. 扫描 acme.sh 管理的证书列表
#           4. 去重后输出证书域名列表（一行一个）
# 参数:
#   $1: cert_type - 证书类型 ("nginx"、"xray" 或仅 "acme")，默认为 "nginx"
# 返回值: 证书域名列表 (echo 输出，一行一个)
# =============================================================================
function list_existing_certs() {
    local cert_type="${1:-nginx}"  # "nginx" 或 "xray"(HY2用)
    local target_identifier="${2:-}"
    local cert_source="${3:-}"
    local certs=()
    local d domain cert_domain c found acme_list
    local local_acme_domain='' local_cert_managed=1

    if [[ "${cert_type}" == "nginx" ]]; then
        # 扫描 Nginx 证书目录
        local cert_base="${NGINX_CONFIG_DIR}/certs"
        if [[ -d "${cert_base}" ]]; then
            for d in "${cert_base}"/*/; do
                [[ -d "${d}" ]] || continue
                domain="$(basename "$d")"
                if [[ -f "${d}fullchain.pem" && -f "${d}privkey.pem" ]]; then
                    certs+=("${domain}")
                fi
            done
        fi
    elif [[ "${cert_type}" == "xray" ]]; then
        if [[ "${cert_source}" =~ ^[12]$ ]]; then
            local_acme_domain="$(echo "${SCRIPT_CONFIG:-{}}" | jq -r '
                (.xray.hy2CertAcmeDomain // "") as $acme_domain |
                if $acme_domain == "" then (.xray.hy2CertDomain // "") else $acme_domain end
            ' 2>/dev/null || true)"
            [[ -n "${local_acme_domain}" ]] ||
                local_acme_domain="${target_identifier}"
            acme_manages_certificate "${local_acme_domain}" ||
                local_cert_managed=0
        fi
        # 扫描当前 HY2 标识符/来源的隔离目录，并兼容旧版固定路径。
        local cert_dir=''
        if cert_dir="$(get_hy2_cert_dir "${target_identifier}" "${cert_source}" 2>/dev/null)" &&
            [[ "${local_cert_managed}" -eq 1 &&
                -f "${cert_dir}/fullchain.pem" &&
                -f "${cert_dir}/privkey.pem" ]]; then
            certs+=("xray-certs")
        fi
        local legacy_cert_dir="${XRAY_CERT_DIR_OVERRIDE:-/usr/local/etc/xray/certs}"
        if [[ "${local_cert_managed}" -eq 1 &&
            -f "${legacy_cert_dir}/fullchain.pem" &&
            -f "${legacy_cert_dir}/privkey.pem" ]]; then
            certs+=("legacy-xray-certs")
        fi
    fi

    # 同时扫描 acme.sh 管理的证书
    if [[ -e "${HOME}/.acme.sh/acme.sh" ]]; then
        # Every install path below uses acme.sh --ecc. Do not offer an
        # RSA-only record that --install-cert --ecc cannot actually install.
        acme_list=$("${HOME}/.acme.sh/acme.sh" --list --home "${HOME}/.acme.sh" 2>/dev/null |
            awk 'NR > 1 {
                key_length = tolower($2)
                gsub(/"/, "", key_length)
                if (key_length ~ /^ec-/) print $1
            }')
        for cert_domain in ${acme_list}; do
            # 去重：检查是否已存在于 certs 数组中
            found=false
            for c in "${certs[@]}"; do
                [[ "${c}" == "${cert_domain}" ]] && found=true && break
            done
            [[ "${found}" == false ]] && certs+=("${cert_domain}")
        done
    fi

    # 输出证书列表（一行一个）
    printf '%s\n' "${certs[@]}"
}

# =============================================================================
# 函数名称: prompt_cert_reuse
# 功能描述: 在非首次安装时询问用户是否复用已有证书。
#           1. 调用 list_existing_certs 获取已有证书列表。
#           2. 如果没有已有证书，返回 "new" 表示需要新申请。
#           3. 如果有已有证书，显示列表（含过期时间）供用户选择。
#           4. 返回用户选择的证书域名或 "new"。
# 参数:
#   $1: target_domain - 当前要配置的域名
#   $2: cert_type - 证书类型 ("nginx"、"xray" 或仅 "acme")，默认为 "nginx"
# 返回值: 选择的证书域名或 "new" (echo 输出)
# =============================================================================
function prompt_cert_reuse() {
    local target_domain="$1"       # 当前要配置的域名
    local cert_type="${2:-nginx}" # 证书类型
    local cert_source="${3:-}"
    local line cert_domain

    # 获取已有证书列表
    local -a cert_list=()
    while IFS= read -r line; do
        [[ -n "${line}" ]] && cert_list+=("${line}")
    done < <(list_existing_certs "${cert_type}" "${target_domain}" "${cert_source}")

    # 如果没有已有证书，直接返回 "new" 表示需要新申请
    if [[ ${#cert_list[@]} -eq 0 ]]; then
        echo "new"
        return
    fi

    # 显示选择提示
    log_config "$(t ".${CUR_FILE}.cert_reuse.prompt")" >&2
    echo -e "  ${GREEN}1)${NC} $(t ".${CUR_FILE}.cert_reuse.option_new")" >&2

    local idx=2
    for cert_domain in "${cert_list[@]}"; do
        # 获取证书过期时间（如果能获取到）
        local expiry_info=""
        local cert_file=""
        if [[ "${cert_type}" == "nginx" ]]; then
            cert_file="${NGINX_CONFIG_DIR}/certs/${cert_domain}/fullchain.pem"
        elif [[ "${cert_type}" == "xray" && "${cert_domain}" == "xray-certs" ]]; then
            local current_xray_cert_dir=''
            current_xray_cert_dir="$(get_hy2_cert_dir "${target_domain}" "${cert_source}" 2>/dev/null || true)"
            cert_file="${current_xray_cert_dir}/fullchain.pem"
        elif [[ "${cert_type}" == "xray" && "${cert_domain}" == "legacy-xray-certs" ]]; then
            cert_file="${XRAY_CERT_DIR_OVERRIDE:-/usr/local/etc/xray/certs}/fullchain.pem"
        fi
        if [[ -n "${cert_file}" && -f "${cert_file}" ]]; then
            expiry_info=$(openssl x509 -enddate -noout -in "${cert_file}" 2>/dev/null | cut -d= -f2)
            [[ -n "${expiry_info}" ]] && expiry_info=" ($(t ".${CUR_FILE}.cert_reuse.expires"): ${expiry_info})"
        fi
        echo -e "  ${GREEN}${idx})${NC} $(t ".${CUR_FILE}.cert_reuse.option_existing") ${cert_domain}${expiry_info}" >&2
        ((idx++))
    done

    echo -e "  ${RED}0)${NC} $(t '.menu.xray_version.option0')" >&2

    local cert_choice='' max_choice=$((1 + ${#cert_list[@]}))
    while true; do
        log_config_prompt "$(t '.menu.choose') [1]: "
        cert_choice="$(read_line_or_abort)" || return 1
        cert_choice="${cert_choice#"${cert_choice%%[![:space:]]*}"}"
        cert_choice="${cert_choice%"${cert_choice##*[![:space:]]}"}"
        cert_choice="${cert_choice:-1}"
        if [[ "${cert_choice}" == '0' ]]; then
            return 1
        fi
        if [[ "${cert_choice}" =~ ^[0-9]+$ ]]; then
            cert_choice="${cert_choice#"${cert_choice%%[!0]*}"}"
            cert_choice="${cert_choice:-0}"
            if [[ "${cert_choice}" -eq 1 ]]; then
                echo "new"
                return 0
            elif [[ "${cert_choice}" -ge 2 && "${cert_choice}" -le "${max_choice}" ]]; then
                echo "${cert_list[$((cert_choice - 2))]}"
                return 0
            fi
        fi
        log_tip "$(t '.menu.invalid_choice')" >&2
    done
}

# =============================================================================
# 函数名称: ensure_service_users
# 功能描述: 确保 nginx 和 xray 服务用户及共享组存在。
#           - 创建系统用户 nginx 和 xray（不可登录）
#           - 创建共享组 xray-nginx 用于 Unix Socket 互通
#           - 将 nginx 和 xray 都加入 xray-nginx 组
# 参数: 无
# 返回值: 无
# =============================================================================
function ensure_service_users() {
    # 创建共享组 xray-nginx（如不存在）
    if ! getent group xray-nginx >/dev/null 2>&1; then
        groupadd -r xray-nginx || return 1
    fi
    # Do not depend on the distribution's USERGROUPS_ENAB default.
    local service_user
    for service_user in nginx xray; do
        if ! getent group "${service_user}" >/dev/null 2>&1; then
            groupadd -r "${service_user}" || return 1
        fi
    done
    # 创建 nginx 系统用户（如不存在）
    if ! id -u nginx >/dev/null 2>&1; then
        useradd -r -g nginx -s /usr/sbin/nologin -d /var/cache/nginx -M nginx || return 1
    fi
    # 创建 xray 系统用户（如不存在）
    if ! id -u xray >/dev/null 2>&1; then
        useradd -r -g xray -s /usr/sbin/nologin -d /var/lib/xray -M xray || return 1
    fi
    # 将 nginx 和 xray 加入 xray-nginx 共享组
    usermod -aG xray-nginx nginx || return 1
    usermod -aG xray-nginx xray || return 1
}


# =============================================================================
# 函数名称: exec_read
# 功能描述: 执行 read.sh 脚本读取用户输入，并进行验证。
#           1. 调用 read.sh 获取用户输入。
#           2. 根据输入类型，调用 check.sh 进行验证。
#           3. 对于特定输入（如 short），进行特殊处理和验证。
#           4. 将验证通过的输入存储到 CONFIG_DATA 关联数组中。
# 参数:
#   $1: 配置项名称 (对应 read.sh 的参数，如 port, uuid, domain 等)
# 返回值: 无 (直接修改全局变量 CONFIG_DATA)
# =============================================================================
# =============================================================================
# exec_read 的字段钩子
# 字段身份与钩子名由 lib/protocols.sh 的 FIELD_HOOK 统一给出，这里只实现
# 「校验 / 默认值 / 副作用」。钩子读写全局 FIELD_VALUE，返回非 0 表示输入无效，
# exec_read 会重新提问（与旧 case 里 continue 的语义一致）。
# =============================================================================
declare FIELD_VALUE=''

function field_hook_version() { exec_check '--xray' "${FIELD_VALUE}"; }
function field_hook_email() { exec_check '--email' "${FIELD_VALUE}"; }
function field_hook_uuid() { exec_check '--uuid' "${FIELD_VALUE}"; }
function field_hook_password() { exec_check '--password' "${FIELD_VALUE}"; }
function field_hook_ss2022_key() { exec_check '--ss2022-key' "${FIELD_VALUE}"; }
function field_hook_target() { exec_check '--domain' "${FIELD_VALUE}"; }
function field_hook_reverse_target() { exec_check '--reverse-target' "${FIELD_VALUE}"; }
function field_hook_dns() { exec_check_dns "${FIELD_VALUE}"; }

function field_hook_default_Y() {
    local parsed=''
    if ! parsed="$(parse_yes_no "${FIELD_VALUE}" y)"; then
        log_tip "$(t '.read.yes_no_invalid')" >&2
        return 1
    fi
    FIELD_VALUE="${parsed^^}"
}

function field_hook_default_N() {
    local parsed=''
    if ! parsed="$(parse_yes_no "${FIELD_VALUE}" n)"; then
        log_tip "$(t '.read.yes_no_invalid')" >&2
        return 1
    fi
    FIELD_VALUE="${parsed^^}"
}

function valid_xray_route_ip_token() {
    local token="$1" addr='' prefix=''
    [[ -n "${token}" && ! "${token}" =~ [[:space:][:cntrl:]] ]] || return 1
    case "${token}" in
    geoip:*)
        [[ "${token}" =~ ^geoip:!?[A-Za-z0-9._-]+$ ]]
        return $?
        ;;
    ext:*)
        [[ "${token}" =~ ^ext:[A-Za-z0-9._/-]+:!?[A-Za-z0-9._-]+$ ]]
        return $?
        ;;
    */*)
        addr="${token%/*}"
        prefix="${token#*/}"
        [[ "${addr}" != */* && "${prefix}" =~ ^[0-9]{1,3}$ ]] || return 1
        if valid_ipv4_literal "${addr}"; then
            ((10#${prefix} >= 0 && 10#${prefix} <= 32))
            return $?
        elif valid_ipv6_literal "${addr}"; then
            ((10#${prefix} >= 0 && 10#${prefix} <= 128))
            return $?
        fi
        return 1
        ;;
    *)
        valid_ip_literal "${token}"
        return $?
        ;;
    esac
}

function valid_xray_route_domain_token() {
    local token="$1" suffix=''
    [[ -n "${token}" && ! "${token}" =~ [[:cntrl:]] ]] || return 1
    case "${token}" in
    geosite:*)
        [[ "${token}" =~ ^geosite:[A-Za-z0-9._!@-]+$ ]]
        return $?
        ;;
    ext:*)
        [[ "${token}" =~ ^ext:[A-Za-z0-9._/-]+:[A-Za-z0-9._!@-]+$ ]]
        return $?
        ;;
    domain:* | full:*)
        suffix="${token#*:}"
        [[ -n "${suffix}" && ! "${suffix}" =~ [[:space:]] && "${suffix}" =~ ^[A-Za-z0-9._-]+$ ]]
        return $?
        ;;
    keyword:*)
        suffix="${token#*:}"
        [[ -n "${suffix}" && ! "${suffix}" =~ [[:space:]] ]]
        return $?
        ;;
    regexp:*)
        suffix="${token#*:}"
        [[ -n "${suffix}" ]]
        return $?
        ;;
    *://*)
        return 1
        ;;
    *)
        [[ ! "${token}" =~ [[:space:]] && "${token}" =~ ^[A-Za-z0-9._-]+$ ]]
        return $?
        ;;
    esac
}

function field_hook_route_ip() {
    local raw_item='' trimmed='' joined=''
    local -a items=()
    IFS=',' read -r -a items <<<"${FIELD_VALUE}"
    for raw_item in "${items[@]}"; do
        trimmed="${raw_item#"${raw_item%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        [[ -n "${trimmed}" ]] || continue
        if ! valid_xray_route_ip_token "${trimmed}"; then
            log_tip "$(t '.read.route_ip_invalid'): ${trimmed}" >&2
            return 1
        fi
        joined+="${joined:+,}${trimmed}"
    done
    if [[ -z "${joined}" ]]; then
        log_tip "$(t '.read.route_ip_invalid')" >&2
        return 1
    fi
    FIELD_VALUE="${joined}"
}

function field_hook_route_domain() {
    local raw_item='' trimmed='' joined=''
    local -a items=()
    IFS=',' read -r -a items <<<"${FIELD_VALUE}"
    for raw_item in "${items[@]}"; do
        trimmed="${raw_item#"${raw_item%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        [[ -n "${trimmed}" ]] || continue
        if ! valid_xray_route_domain_token "${trimmed}"; then
            log_tip "$(t '.read.route_domain_invalid'): ${trimmed}" >&2
            return 1
        fi
        joined+="${joined:+,}${trimmed}"
    done
    if [[ -z "${joined}" ]]; then
        log_tip "$(t '.read.route_domain_invalid')" >&2
        return 1
    fi
    FIELD_VALUE="${joined}"
}

# The container publishes TCP only. A UDP-only node may share its number.
function validate_warp_port_choice() {
    local port="$1" tag="${2:-}"
    [[ "${port}" == 40001 ]] || return 0
    [[ -n "${tag}" ]] || tag="$(jq -r '.xray.tag // ""' <<<"${SCRIPT_CONFIG}")" || return 1
    if [[ "${tag,,}" != 'mkcp' && "${tag,,}" != 'hy2' ]] &&
        jq -e '(.xray.warp | tonumber?) == 1' <<<"${SCRIPT_CONFIG}" >/dev/null; then
        log_error "$(t ".${CUR_FILE}.warp.port_conflict")" >&2
        return 1
    fi
}

# Check actual listeners in both directions, including multi, LAN and reverse
# inbounds. The WARP outbound itself is a client, not a competing listener.
function validate_warp_listeners() {
    if ! jq -e '(.inbounds | type) == "array" and
        all(.inbounds[];
            (.port | tostring) != "40001" or
            ((.streamSettings.network // "raw") | IN("kcp", "hysteria", "hysteria2")) or
            (.settings.network // "") == "udp" or
            ((.listen // "0.0.0.0") | IN("0.0.0.0", "::", "[::]", "localhost", "127.0.0.1", "") | not)
        )' <<<"$1" >/dev/null; then
        log_error "$(t ".${CUR_FILE}.warp.port_conflict")" >&2
        return 1
    fi
}

function protocol_uses_tcp() {
    local tag="${1:-}"
    local transports=''
    if [[ "${tag,,}" == 'cdn' ]]; then
        [[ "$(get_cdn_backend)" == 'xray' ]]
        return $?
    fi
    transports="$(protocol_firewall_transports "${tag}")"
    grep -Fxq 'tcp' <<<"${transports}"
}

# Reject a candidate port that collides with another enabled Xray listener on
# an overlapping transport (LAN and Reverse listen on TCP; UDP-only protocols
# such as mKCP and HY2 may safely share a port number with them).
function validate_feature_port_conflict() {
    local port="$1" role="${2:-xray}" tag="${3:-}"
    [[ -n "${port}" ]] || return 0

    local needs_tcp=1
    if [[ "${role}" == 'xray' ]]; then
        [[ -n "${tag}" ]] || tag="$(jq -r '.xray.tag // ""' <<<"${SCRIPT_CONFIG}")" || return 1
        if [[ -n "${tag}" && "${tag,,}" != 'multi' ]] && ! protocol_uses_tcp "${tag}"; then
            needs_tcp=0
        fi
    fi

    # Both LAN (raw/VLESS) and Reverse (tunnel) are TCP-only listeners.
    [[ "${needs_tcp}" -eq 1 ]] || return 0

    local conflict=''
    if [[ "${role}" != 'lan' ]] &&
        jq -e --argjson port "${port}" '((.xray.lan.enabled // 0) | tonumber?) == 1 and ((.xray.lan.port // 0) | tonumber?) == $port' <<<"${SCRIPT_CONFIG}" >/dev/null; then
        conflict='LAN'
    elif [[ "${role}" != 'reverse' ]] &&
        jq -e --argjson port "${port}" '((.xray.reverse // 0) | tonumber?) == 1 and ((.xray.reversePort // 8443) | tonumber?) == $port' <<<"${SCRIPT_CONFIG}" >/dev/null; then
        conflict='Reverse'
    elif [[ "${role}" == 'reverse' || "${role}" == 'lan' ]]; then
        local active_tag active_port node_tag
        active_tag="$(jq -r '.xray.tag // ""' <<<"${SCRIPT_CONFIG}")" || return 1
        if [[ "${active_tag,,}" == 'multi' ]]; then
            while IFS= read -r node_tag; do
                [[ -n "${node_tag}" ]] || continue
                if protocol_uses_tcp "${node_tag}"; then
                    conflict='Xray'
                    break
                fi
            done < <(jq -r --argjson port "${port}" '.xray.nodes[]? | select(((.port // 0) | tonumber?) == $port) | .tag // empty' <<<"${SCRIPT_CONFIG}")
        elif [[ -n "${active_tag}" ]] && protocol_uses_nginx "${active_tag}" "$(get_cdn_backend)"; then
            if [[ "${port}" == '443' || "${port}" == '80' ]]; then
                conflict='Nginx'
            fi
        elif [[ -n "${active_tag}" ]] && protocol_uses_tcp "${active_tag}"; then
            active_port="$(jq -r 'if ((.xray.tag // "") | ascii_downcase) == "cdn" then 443 else ((.xray.port // 0) | tonumber? // 0) end' <<<"${SCRIPT_CONFIG}")" || return 1
            if [[ "${active_port}" == "${port}" ]]; then
                conflict='Xray'
            fi
        fi
    fi

    if [[ -n "${conflict}" ]]; then
        log_error "$(t ".${CUR_FILE}.port.conflict" | sed -e "s/{port}/${port}/g" -e "s/{feature}/${conflict}/g")" >&2
        return 1
    fi
}

function field_hook_port() {
    exec_check '--port' "${FIELD_VALUE}" || return 1
    [[ -n "${FIELD_VALUE}" ]] && FIELD_VALUE="$((10#${FIELD_VALUE}))"
    validate_warp_port_choice "${FIELD_VALUE}" "${CONFIG_DATA[tag]:-}" || return 1
    validate_feature_port_conflict "${FIELD_VALUE}" xray "${CONFIG_DATA[tag]:-}"
}

function field_hook_reverse_port() {
    FIELD_VALUE="${FIELD_VALUE:-8443}"
    exec_check '--port' "${FIELD_VALUE}" || return 1
    FIELD_VALUE="$((10#${FIELD_VALUE}))"
    validate_warp_port_choice "${FIELD_VALUE}" reverse || return 1
    validate_feature_port_conflict "${FIELD_VALUE}" reverse
}

function field_hook_xhttp_mode() {
    FIELD_VALUE="${FIELD_VALUE:-auto}"
    exec_check '--xhttp-mode' "${FIELD_VALUE}" || return 1
    FIELD_VALUE="${FIELD_VALUE,,}"
    validate_cdn_split_mode "${CONFIG_DATA[cdn-down]:-}" "${FIELD_VALUE}"
}

function field_hook_domain() {
    # Reality/SNI 域名仍需解析到当前服务器
    exec_check_dns "${FIELD_VALUE}" || return 1
    local tag="${CONFIG_DATA[tag]:-}" cdn="${CONFIG_DATA[cdn]:-}"
    if [[ -z "${tag}" ]]; then
        tag="$(jq -r '.xray.tag // ""' <<<"${SCRIPT_CONFIG}")" || return 1
        cdn="$(jq -r '.nginx.cdn // ""' <<<"${SCRIPT_CONFIG}")" || return 1
    fi
    if [[ "${tag,,}" == sni ]]; then
        validate_sni_domains "${FIELD_VALUE}" "${cdn}" || return 1
    fi
    CONFIG_DATA['target']="${FIELD_VALUE}"
}

function field_hook_cdn() {
    local config_tag="${CONFIG_DATA['tag']:-}"
    local configured_down=''

    [[ -z "${config_tag}" ]] && config_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')"
    if [[ "${config_tag,,}" == 'cdn' || "${config_tag,,}" == 'sni' ]]; then
        # CDN 域名应解析到 CDN 节点，仅校验格式以避免暴露源站 IP
        exec_check '--domain-format' "${FIELD_VALUE}" || return 1
        if [[ "${config_tag,,}" == sni ]]; then
            local origin="${CONFIG_DATA[domain]:-}"
            if [[ -z "${CONFIG_DATA[tag]:-}" ]]; then
                origin="$(jq -r '.nginx.domain // ""' <<<"${SCRIPT_CONFIG}")" || return 1
            fi
            validate_sni_domains "${origin}" "${FIELD_VALUE}" || return 1
        elif [[ -z "${CONFIG_DATA['tag']+set}" ]]; then
            configured_down="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')"
            if [[ -n "${configured_down}" && "${FIELD_VALUE,,}" == "${configured_down,,}" ]]; then
                log_tip "$(t ".${CUR_FILE}.cdn_split.domain_duplicate")" >&2
                return 1
            fi
        fi
    else
        exec_check_dns "${FIELD_VALUE}" || return 1
    fi
}

function field_hook_cdn_down() {
    local uplink_domain=''

    # 下行 CDN 可留空；非空时仅校验格式，避免要求 CDN 域名直解析到源站。
    [[ -n "${FIELD_VALUE}" ]] || return 0
    exec_check '--domain-format' "${FIELD_VALUE}" || return 1
    if [[ -z "${CONFIG_DATA[tag]:-}" ]]; then
        validate_cdn_split_mode "${FIELD_VALUE}" "$(jq -r '.xray.xhttpMode // "auto"' <<<"${SCRIPT_CONFIG}")" || return 1
    fi
    uplink_domain="${CONFIG_DATA['cdn']:-}"
    [[ -n "${uplink_domain}" ]] || uplink_domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdn // ""')"
    if [[ "${FIELD_VALUE,,}" == "${uplink_domain,,}" ]]; then
        log_tip "$(t ".${CUR_FILE}.cdn_split.domain_duplicate")" >&2
        return 1
    fi
}

function field_hook_short() {
    local value parsed_short_ids='' short_ids_valid=true
    local -a values=()

    # 空输入只做一次校验后直接放行（与原实现一致）
    if [[ -z "${FIELD_VALUE}" ]] && exec_check '--short' "${FIELD_VALUE}"; then
        return 0
    fi
    IFS=',' read -r -a values <<<"${FIELD_VALUE}"
    for value in "${values[@]}"; do
        if exec_check '--short' "${value}"; then
            parsed_short_ids+=" ${value}"
        else
            short_ids_valid=false
            break
        fi
    done
    ${short_ids_valid} || return 1
    CONFIG_DATA['short_ids']="${parsed_short_ids# }"
}

function field_hook_path() {
    local config_tag="${CONFIG_DATA['tag']:-}"
    local cdn_backend="${XRAY_PREFILLED_CDN_BACKEND:-}"

    if protocol_uses_xhttp "${config_tag}"; then
        exec_check '--path-required' "${FIELD_VALUE}" || return 1
    else
        exec_check '--path' "${FIELD_VALUE}" || return 1
    fi
    FIELD_VALUE="$(normalize_xhttp_path "${FIELD_VALUE}")"
    [[ -n "${cdn_backend}" ]] || cdn_backend="$(get_cdn_backend)"
    if { [[ "${config_tag,,}" == sni ]] || [[ "${config_tag,,}" == cdn && "${cdn_backend}" == nginx ]]; } &&
        ! validate_nginx_xhttp_path "${FIELD_VALUE}"; then
        log_error "$(t ".${CUR_FILE}.nginx.path_invalid")" >&2
        return 1
    fi
}

# =============================================================================
# 函数名称: exec_read
# 功能描述: 调用 core/read.sh 读取一个字段，并按 lib/protocols.sh 的字段表执行
#           该字段的校验钩子；钩子返回非 0 时重新提问。输入 !q 可取消当前流程。
# 参数:
#   $1: 字段名（= CONFIG_DATA 的键，见 lib/protocols.sh 的 FIELD_ORDER）
# 返回值: 0-成功（结果写入 CONFIG_DATA） 1-取消 / read.sh 失败或字段未登记
# =============================================================================
function exec_read() {
    local opt="${1:-}"
    local flag=true result hook

    if ! field_known "${opt}"; then
        # 字段表是唯一来源：未登记的名字说明调用方与表已经漂移，直接报错而不是
        # 静默写入空值（旧实现会继续执行并留下一个空配置项）。
        log_error "$(t ".${CUR_FILE}.read.unknown_field")${opt}" >&2
        return 1
    fi

    # 循环直到输入有效 (flag 为 false)
    while ${flag}; do
        # 调用 read.sh 脚本获取用户输入
        result="$(bash "${READ_PATH}" "--${opt}")" || return 1
        if [[ "${result}" == '!q' ]]; then
            return 1
        fi
        FIELD_VALUE="${result}"
        hook="$(field_hook_name "${opt}")"
        # 没有钩子的字段原样使用 read.sh 的输出
        if [[ -z "${hook}" ]] || "${hook}"; then
            result="${FIELD_VALUE}"
            flag=false
        else
            log_tip "$(t '.handler.common.retry_or_cancel')" >&2
        fi
    done
    # 将最终的用户输入结果存储到 CONFIG_DATA 关联数组中
    CONFIG_DATA["${opt}"]="${result}"
}

# =============================================================================
# 函数名称: map_protocol_choice_to_tag
# 功能描述: 将用户的菜单选择编号映射为对应的协议配置标签。
# 参数:
#   $1: 用户选择的菜单编号 (1-7)
# 返回值: 对应的协议标签名称 (echo 输出，如 'mKCP', 'Vision', 'XHTTP' 等)
# =============================================================================
function map_protocol_choice_to_tag() {
    protocol_from_multi_menu_choice "$1"
}

function print_multi_protocol_menu() {
    echo -e "------------------ $(t ".${CUR_FILE}.multi.protocol_title") ------------------" >&2
    echo -e "${GREEN}1.${NC} $(t '.menu.protocol_config.option1') (${GREEN}$(t '.menu.status.default')${NC})" >&2
    echo -e "${GREEN}2.${NC} $(t '.menu.protocol_config.option2')" >&2
    echo -e "${GREEN}3.${NC} $(t '.menu.protocol_config.option3')" >&2
    echo -e "${GREEN}4.${NC} $(t '.menu.protocol_config.option4')" >&2
    echo -e "${GREEN}5.${NC} $(t '.menu.protocol_config.option5')" >&2
    echo -e "${GREEN}6.${NC} $(t '.menu.protocol_config.option6')" >&2
    echo -e "${GREEN}7.${NC} $(t '.menu.protocol_config.option7')" >&2
    echo -e "----------------------------------------------------------" >&2
    echo -e "${RED}0.${NC} $(t '.menu.protocol_config.option0')" >&2
}

function read_multi_protocol_tag() {
    local node_index="$1"
    local choose config_tag
    local multi_label="$(t ".${CUR_FILE}.multi.label")"

    while true; do
        echo -e "${GREEN}[${multi_label}]${NC} $(t ".${CUR_FILE}.multi.select_protocol") ${node_index}" >&2
        print_multi_protocol_menu
        printf '%b[%s] %b %s: ' "${YELLOW}" "$(t '.title.tip')" "${NC}" "$(t '.menu.choose')" >&2
        # EOF / stdin 关闭不能当作「回车选了默认协议」：返回非 0 让调用方中止。
        if ! IFS= read -r choose; then
            printf "\n" >&2
            return 1
        fi
        choose="${choose#"${choose%%[![:space:]]*}"}"
        choose="${choose%"${choose##*[![:space:]]}"}"
        choose="${choose:-1}"

        if [[ "${choose}" =~ ^[0-9]+$ ]]; then
            choose="${choose#"${choose%%[!0]*}"}"
            choose="${choose:-0}"
        else
            choose=''
        fi

        if [[ "${choose}" == '0' ]]; then
            return 1
        fi

        if config_tag="$(map_protocol_choice_to_tag "${choose}")" && [[ -n "${config_tag}" ]]; then
            echo "${config_tag}"
            return 0
        fi

        echo -e "${YELLOW}[${multi_label}]${NC} $(t ".${CUR_FILE}.multi.unsupported")" >&2
    done
}

function port_in_list() {
    local needle="$1"
    shift
    local value
    for value in "$@"; do
        [[ "${value}" == "${needle}" ]] && return 0
    done
    return 1
}

function multi_port_conflicts_used() {
    local port="$1"
    local config_tag="$2"
    shift 2
    local transports transport
    transports="$(protocol_firewall_transports "${config_tag}")"
    while IFS= read -r transport; do
        [[ -n "${transport}" ]] || continue
        if port_in_list "${port}" "$@" || port_in_list "${port}/${transport}" "$@"; then
            return 0
        fi
    done <<<"${transports}"
    return 1
}

function generate_unique_multi_port() {
    local requested="$1"
    local config_tag="$2"
    shift 2
    local used_ports=("$@")
    local port="${requested}"
    local attempts=0
    local multi_label="$(t ".${CUR_FILE}.multi.label")"

    if [[ -z "${port}" ]]; then
        if [[ "${config_tag,,}" == 'mkcp' || ${#used_ports[@]} -gt 0 ]]; then
            port="$(exec_generate '--port')" || return 1
        else
            port=443
        fi
    fi

    while [[ "${port}" == "${XRAY_API_PORT}" ]] ||
        multi_port_conflicts_used "${port}" "${config_tag}" "${used_ports[@]}" ||
        ! validate_warp_port_choice "${port}" "${config_tag}" 2>/dev/null ||
        ! validate_feature_port_conflict "${port}" xray "${config_tag}" 2>/dev/null; do
        attempts=$((attempts + 1))
        if ((attempts >= 128)); then
            log_error 'Unable to generate an unused Xray port.' >&2
            return 1
        fi
        echo -e "${YELLOW}[${multi_label}]${NC} $(t ".${CUR_FILE}.multi.port_conflict" | sed "s/{port}/${port}/g")" >&2
        port="$(exec_generate '--port')" || return 1
    done

    [[ "${port}" =~ ^[0-9]{1,5}$ ]] && ((10#${port} >= 1 && 10#${port} <= 65535)) || return 1
    echo "${port}"
}

function build_multi_node_json() {
    local config_tag="$1"
    local node_index="$2"
    local xray_port="$3"
    local node

    node="$(jq -n \
        --arg tag "${config_tag}" \
        --arg name "${config_tag}-${node_index}" \
        --argjson port "${xray_port}" \
        '{tag:$tag,name:$name,port:$port}')" || return 1

    case "${config_tag,,}" in
    trojan)
        local trojan_password
        trojan_password="${CONFIG_DATA['password']:-$(exec_generate '--password')}" || return 1
        node="$(echo "${node}" | jq --arg password "${trojan_password}" '.trojan = $password')"
        ;;
    hy2)
        local hy2_auth
        hy2_auth="${CONFIG_DATA['hy2-auth']:-$(exec_generate '--hy2-auth')}" || return 1
        node="$(echo "${node}" | jq --arg auth "${hy2_auth}" '.hy2auth = $auth')"
        ;;
    ss2022)
        local ss2022_key
        ss2022_key="${CONFIG_DATA['ss2022-password']:-$(exec_generate '--ss2022-key')}" || return 1
        node="$(echo "${node}" | jq --arg key "${ss2022_key}" '.ss2022Key = $key')"
        ;;
    mkcp | vision | xhttp | fallback)
        local xray_uuid=''
        xray_uuid="$(exec_generate '--uuid' "${CONFIG_DATA['uuid']}")" || return 1
        node="$(echo "${node}" | jq --arg uuid "${xray_uuid}" '.uuid = $uuid')"
        ;;
    esac

    case "${config_tag,,}" in
    fallback)
        local fallback_uuid=''
        fallback_uuid="$(exec_generate '--uuid' "${CONFIG_DATA['fallback']:-}")" || return 1
        node="$(echo "${node}" | jq --arg uuid "${fallback_uuid}" '.fallback = $uuid')"
        ;;
    mkcp)
        if [[ -n "${CONFIG_DATA[xdns]:-}" ]]; then
            [[ "${xray_port}" == 53 ]] || return 1
            node="$(jq --argjson xdns "${CONFIG_DATA[xdns]}" '.xdns = $xdns' <<<"${node}")" || return 1
        else
            local kcp_seed
            kcp_seed="${CONFIG_DATA['seed']:-$(exec_generate '--password')}" || return 1
            node="$(echo "${node}" | jq --arg seed "${kcp_seed}" '.kcp = $seed')" || return 1
        fi
        ;;
    esac

    case "${config_tag,,}" in
    vision | xhttp | trojan | fallback)
        local target_domain server_names short_ids
        target_domain="${CONFIG_DATA['target']:-$(exec_generate '--target')}" || return 1
        server_names="$(exec_generate '--server-names' "${target_domain}")" || return 1
        short_ids="$(exec_generate '--short-ids' ${CONFIG_DATA['short_ids']:-${CONFIG_DATA['short']:-'8 8'}})" || return 1
        node="$(echo "${node}" | jq \
            --arg target "${target_domain}" \
            --argjson serverNames "${server_names}" \
            --argjson shortIds "${short_ids}" \
            '.target = $target | .serverNames = $serverNames | .shortIds = $shortIds')"
        ;;
    esac

    case "${config_tag,,}" in
    xhttp | trojan | fallback)
        local xhttp_path
        xhttp_path="${CONFIG_DATA['path']:-$(exec_generate '--path')}" || return 1
        local xhttp_mode="${CONFIG_DATA['xhttp-mode']:-auto}"
        node="$(echo "${node}" | jq --arg path "${xhttp_path}" --arg mode "${xhttp_mode}" '.path = $path | .xhttpMode = $mode')"
        ;;
    esac

    echo "${node}"
}

function read_multi_node_protocol_fields() {
    local config_tag="$1"
    local fields field
    local -a field_list=()

    # 字段清单与顺序来自 lib/protocols.sh 的 PROTOCOL_FIELDS；未定义的协议直接失败，
    # 不再像旧实现那样静默跳过（新增协议忘记补字段时会被立刻发现）。
    fields="$(protocol_fields "${config_tag}")" || return 1
    # Parse the generated field list before prompting.  A `while ... done
    # <<<"${fields}"` loop would redirect fd 0 for its whole body; nested
    # exec_read/read.sh calls would then consume protocol field names as the
    # user's answers (e.g. `target`, `path`, `xhttp-mode`).
    mapfile -t field_list <<<"${fields}"
    for field in "${field_list[@]}"; do
        [[ -n "${field}" ]] || continue
        exec_read "${field}" || return 1
    done
}

function read_hy2_certificate_config() {
    local cert_source server_ip fullchain privkey cert_server_name suggested_name retry_outer

    while true; do
        retry_outer=0
        while true; do
            log_config_prompt "$(t ".${CUR_FILE}.hy2_cert.prompt")"
            cert_source="$(read_line_or_abort)" || return 1
            cert_source="${cert_source#"${cert_source%%[![:space:]]*}"}"
            cert_source="${cert_source%"${cert_source##*[![:space:]]}"}"
            cert_source="${cert_source:-1}"
            case "${cert_source}" in
            0 | '!q') return 1 ;;
            1 | 2 | 3) break ;;
            *) log_tip "$(t ".${CUR_FILE}.hy2_cert.source_invalid")" >&2 ;;
            esac
        done

        CONFIG_DATA['hy2_cert_source']="${cert_source}"
        case "${cert_source}" in
        1)
            exec_read 'hy2-cert-domain' || return 1
            CONFIG_DATA['hy2_cert_domain']="${CONFIG_DATA['hy2-cert-domain']}"
            exec_read 'email' || return 1
            CONFIG_DATA['hy2_cert_email']="${CONFIG_DATA['email']}"
            return 0
            ;;
        2)
            log_config "$(t ".${CUR_FILE}.hy2_cert.ip_prompt")" >&2
            server_ip="$(curl -fsS4 --max-time 10 https://api.ipify.org 2>/dev/null || curl -fsS6 --max-time 10 https://api64.ipify.org 2>/dev/null)"
            if [[ -z "${server_ip}" ]] || ! exec_check '--ip' "${server_ip}"; then
                log_error "$(t ".${CUR_FILE}.hy2_cert.ip_fetch_fail")" >&2
                return 1
            fi
            log_info "$(t ".${CUR_FILE}.hy2_cert.detected_ip") ${server_ip}" >&2
            CONFIG_DATA['hy2_cert_domain']="${server_ip}"
            exec_read 'email' || return 1
            CONFIG_DATA['hy2_cert_email']="${CONFIG_DATA['email']}"
            return 0
            ;;
        3)
            while true; do
                while true; do
                    log_config_prompt "$(t ".${CUR_FILE}.hy2_cert.fullchain")"
                    fullchain="$(read_line_or_abort)" || return 1
                    fullchain="${fullchain#"${fullchain%%[![:space:]]*}"}"
                    fullchain="${fullchain%"${fullchain##*[![:space:]]}"}"
                    if [[ "${fullchain}" == '0' || "${fullchain}" == '!q' ]]; then
                        retry_outer=1
                        break
                    fi
                    [[ -f "${fullchain}" && -r "${fullchain}" ]] && break
                    log_tip "$(t ".${CUR_FILE}.hy2_cert.path_invalid") ($(t '.handler.common.cancel_hint'))" >&2
                done
                [[ "${retry_outer}" -eq 1 ]] && break

                while true; do
                    log_config_prompt "$(t ".${CUR_FILE}.hy2_cert.privkey")"
                    privkey="$(read_line_or_abort)" || return 1
                    privkey="${privkey#"${privkey%%[![:space:]]*}"}"
                    privkey="${privkey%"${privkey##*[![:space:]]}"}"
                    if [[ "${privkey}" == '0' || "${privkey}" == '!q' ]]; then
                        retry_outer=1
                        break
                    fi
                    [[ -f "${privkey}" && -r "${privkey}" ]] && break
                    log_tip "$(t ".${CUR_FILE}.hy2_cert.path_invalid") ($(t '.handler.common.cancel_hint'))" >&2
                done
                [[ "${retry_outer}" -eq 1 ]] && break

                if ! validate_tls_certificate_pair "${fullchain}" "${privkey}"; then
                    log_error "$(t ".${CUR_FILE}.hy2_cert.pair_invalid")" >&2
                    log_tip "$(t '.handler.common.retry_or_cancel')" >&2
                    continue
                fi

                suggested_name="$(extract_certificate_server_name "${fullchain}")"
                while true; do
                    log_config_prompt "$(t ".${CUR_FILE}.hy2_cert.server_name")${suggested_name:+ [${suggested_name}]}: "
                    cert_server_name="$(read_line_or_abort)" || return 1
                    cert_server_name="${cert_server_name#"${cert_server_name%%[![:space:]]*}"}"
                    cert_server_name="${cert_server_name%"${cert_server_name##*[![:space:]]}"}"
                    if [[ "${cert_server_name}" == '!q' ]]; then
                        retry_outer=1
                        break
                    fi
                    cert_server_name="${cert_server_name:-${suggested_name}}"
                    if [[ -z "${cert_server_name}" ]] ||
                        { ! exec_check '--ip' "${cert_server_name}" >/dev/null 2>&1 && ! exec_check '--domain-format' "${cert_server_name}" >/dev/null 2>&1; }; then
                        log_tip "$(t ".${CUR_FILE}.hy2_cert.name_invalid") ($(t '.handler.common.cancel_hint'))" >&2
                        continue
                    fi
                    if ! certificate_matches_server_name "${fullchain}" "${cert_server_name}"; then
                        log_tip "$(t ".${CUR_FILE}.hy2_cert.name_mismatch") ($(t '.handler.common.cancel_hint'))" >&2
                        continue
                    fi
                    break
                done
                [[ "${retry_outer}" -eq 1 ]] && break

                CONFIG_DATA['hy2_cert_fullchain']="${fullchain}"
                CONFIG_DATA['hy2_cert_privkey']="${privkey}"
                CONFIG_DATA['hy2_cert_domain']="${cert_server_name}"
                return 0
            done
            ;;
        esac
    done
}

function validate_tls_certificate_pair() {
    # 公钥匹配 + 未过期，实现与 service/ssl.sh 共用（lib/cert.sh）。
    # 与收敛前的本函数相比多了「可读」与「未过期」两条判定（迁移前只比对公钥），
    # 属于刻意收紧：过期证书在后续 validate_cdn_direct_certificate 处也会被拒，
    # 这里只是把拒绝时机提前到输入/复用阶段，避免带着废证书走完整个流程。
    cert_validate_pair "$1" "$2"
}

function extract_certificate_server_name() {
    local fullchain="$1"
    local san_output server_name

    san_output="$(openssl x509 -in "${fullchain}" -noout -ext subjectAltName 2>/dev/null || true)"
    if [[ -z "${san_output}" ]]; then
        san_output="$(openssl x509 -in "${fullchain}" -noout -text 2>/dev/null | awk '
            /X509v3 Subject Alternative Name/ { capture = 1; next }
            capture && /^[[:space:]]*X509v3 / { exit }
            capture && /^[[:space:]]*Signature Algorithm:/ { exit }
            capture { print }
        ')"
    fi
    server_name="$(printf '%s\n' "${san_output}" | tr ',' '\n' | sed -nE 's/^[[:space:]]*DNS:([^[:space:]]+).*/\1/p' | head -n 1)"
    if [[ -z "${server_name}" ]]; then
        server_name="$(printf '%s\n' "${san_output}" | tr ',' '\n' | sed -nE 's/^[[:space:]]*IP Address:([^[:space:]]+).*/\1/p' | head -n 1)"
    fi
    if [[ -z "${server_name}" ]]; then
        server_name="$(openssl x509 -in "${fullchain}" -noout -subject -nameopt RFC2253 2>/dev/null | sed -nE 's/^subject=.*CN=([^,]+).*$/\1/p' | head -n 1)"
    fi
    printf '%s\n' "${server_name}"
}

function certificate_sha256_fingerprint() {
    local certificate="$1"

    openssl x509 -in "${certificate}" -noout -fingerprint -sha256 2>/dev/null |
        sed 's/^[^=]*=//'
}

function certificate_matches_server_name() {
    local fullchain="$1"
    local server_name="$2"
    local san_output candidate pattern suffix prefix subject common_name
    local match_output match_label

    # OpenSSL 1.1.1/early 3.x print a mismatch but still exit successfully.
    # Require the affirmative result as well as success; do not infer a match
    # from the process status alone. LC_ALL keeps the result text stable.
    if openssl x509 -help 2>&1 | grep -q -- '-checkhost'; then
        if [[ "${server_name}" == *:* || "${server_name}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            match_label='IP'
            match_output="$(LC_ALL=C openssl x509 -in "${fullchain}" -noout -checkip "${server_name}" 2>/dev/null)" || return 1
        else
            match_label='Hostname'
            match_output="$(LC_ALL=C openssl x509 -in "${fullchain}" -noout -checkhost "${server_name}" 2>/dev/null)" || return 1
        fi
        [[ "${match_output}" == "${match_label} ${server_name} does match certificate" ]]
        return
    fi

    # CentOS 7 ships OpenSSL 1.0.2, whose x509 command has no -checkhost or
    # -checkip. Parse SANs as a compatibility fallback instead of rejecting
    # every otherwise valid certificate on a supported distribution.
    san_output="$(openssl x509 -in "${fullchain}" -noout -text 2>/dev/null | awk '
        /X509v3 Subject Alternative Name/ { capture = 1; next }
        capture && /^[[:space:]]*X509v3 / { exit }
        capture && /^[[:space:]]*Signature Algorithm:/ { exit }
        capture { print }
    ')"
    if [[ "${server_name}" == *:* || "${server_name}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        while IFS= read -r candidate; do
            [[ "${candidate,,}" == "${server_name,,}" ]] && return 0
        done < <(printf '%s\n' "${san_output}" | tr ',' '\n' |
            sed -nE 's/^[[:space:]]*IP Address:([^[:space:]]+).*/\1/p')
        return 1
    fi

    while IFS= read -r pattern; do
        pattern="${pattern,,}"
        server_name="${server_name,,}"
        if [[ "${pattern}" == "${server_name}" ]]; then
            return 0
        fi
        if [[ "${pattern}" == \*.* ]]; then
            suffix="${pattern#*.}"
            if [[ "${server_name}" == *".${suffix}" ]]; then
                prefix="${server_name%".${suffix}"}"
                [[ -n "${prefix}" && "${prefix}" != *.* ]] && return 0
            fi
        fi
    done < <(printf '%s\n' "${san_output}" | tr ',' '\n' |
        sed -nE 's/^[[:space:]]*DNS:([^[:space:]]+).*/\1/p')

    # Legacy certificates without a dNSName SAN may still use their CN.
    if printf '%s\n' "${san_output}" | grep -q 'DNS:'; then
        return 1
    fi
    subject="$(openssl x509 -in "${fullchain}" -noout -subject -nameopt RFC2253 2>/dev/null ||
        openssl x509 -in "${fullchain}" -noout -subject 2>/dev/null)" || return 1
    common_name="$(printf '%s\n' "${subject}" |
        sed -nE 's/^subject[[:space:]]*=[[:space:]]*.*CN[[:space:]]*=[[:space:]]*([^,\/]+).*$/\1/p' |
        head -n 1)"
    common_name="${common_name,,}"
    if [[ "${common_name}" == "${server_name}" ]]; then
        return 0
    fi
    if [[ "${common_name}" == \*.* ]]; then
        suffix="${common_name#*.}"
        if [[ "${server_name}" == *".${suffix}" ]]; then
            prefix="${server_name%".${suffix}"}"
            [[ -n "${prefix}" && "${prefix}" != *.* ]]
            return $?
        fi
    fi
    return 1
}

function has_custom_user_rules() {
    local count='0'
    count="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq '.rules // []' | user_route_rules | jq 'length' 2>/dev/null || echo 0)"
    [[ "${count}" =~ ^[0-9]+$ && "${count}" -gt 0 ]]
}

function handler_read_multi_xray_config() {
    local nodes='[]'
    local used_ports=()
    local node_count
    local has_hy2='n'
    local vless_enc_prompted='n'
    local mldsa65_prompted='n'
    local multi_vless_enc_enable=''
    local multi_mldsa65_enable=''
    local multi_github_proxy=''
    local multi_label="$(t ".${CUR_FILE}.multi.label")"

    reset_config_data
    CONFIG_DATA['tag']='multi'

    if has_custom_user_rules; then
        exec_read 'rules' || return 1
    else
        CONFIG_DATA['rules']='N'
    fi
    exec_read 'block-bt' || return 1
    exec_read 'block-cn' || return 1
    exec_read 'block-ad' || return 1
    local multi_rules="${CONFIG_DATA['rules']:-N}"
    local multi_block_bt="${CONFIG_DATA['block-bt']:-Y}"
    local multi_block_cn="${CONFIG_DATA['block-cn']:-Y}"
    local multi_block_ad="${CONFIG_DATA['block-ad']:-Y}"

    while true; do
        printf '%b[%s]%b %s ' "${GREEN}" "${multi_label}" "${NC}" "$(t ".${CUR_FILE}.multi.node_count_prompt")" >&2
        node_count="$(read_line_or_abort)" || return 1
        node_count="${node_count#"${node_count%%[![:space:]]*}"}"
        node_count="${node_count%"${node_count##*[![:space:]]}"}"
        [[ "${node_count}" == '0' || "${node_count}" == '!q' ]] && return 1
        node_count="${node_count:-2}"
        if [[ "${node_count}" =~ ^[0-9]{1,3}$ ]]; then
            node_count="$((10#${node_count}))"
            [[ "${node_count}" -ge 2 && "${node_count}" -le 100 ]] && break
        fi
        echo -e "${YELLOW}[${multi_label}]${NC} $(t ".${CUR_FILE}.multi.node_count_invalid")" >&2
    done

    local i
    for ((i = 1; i <= node_count; i++)); do
        local config_tag
        # read_multi_protocol_tag 在 stdin 关闭时返回 1：中止整个多节点流程。
        config_tag="$(read_multi_protocol_tag "${i}")" || return 1

        reset_config_data
        CONFIG_DATA['tag']="${config_tag}"

        local xray_port
        if [[ "${config_tag,,}" == mkcp ]]; then
            read_mkcp_transport "${used_ports[@]}" || return 1
        fi
        if [[ -n "${CONFIG_DATA[xdns]:-}" ]]; then
            xray_port=53
        else
            echo -e "${GREEN}[${multi_label}]${NC} $(t ".${CUR_FILE}.multi.port_prompt")" >&2
            exec_read 'port' || return 1
            xray_port="$(generate_unique_multi_port "${CONFIG_DATA['port']}" "${config_tag}" "${used_ports[@]}")" || return 1
            read_multi_node_protocol_fields "${config_tag}" || return 1
        fi
        local node_transport node_transports
        node_transports="$(protocol_firewall_transports "${config_tag}")"
        while IFS= read -r node_transport; do
            [[ -n "${node_transport}" ]] || continue
            used_ports+=("${xray_port}/${node_transport}")
        done <<<"${node_transports}"
        echo -e "${GREEN}[${multi_label}]${NC} $(t ".${CUR_FILE}.multi.port_assigned" | sed "s/{port}/${xray_port}/g")" >&2

        protocol_uses_hy2_certificate "${config_tag}" && has_hy2='y'
        if [[ "${config_tag,,}" != 'mkcp' && "${vless_enc_prompted}" == 'n' ]] && protocol_uses_vless_enc "${config_tag}"; then
            # VLESS enc is a shared setting for VLESS nodes. Ask while an
            # applicable node is being configured so a trailing HY2 node does
            # not appear to own this option.
            run_vlessenc_choice || return 1
            multi_vless_enc_enable="${CONFIG_DATA['vless_enc_enable']:-n}"
            vless_enc_prompted='y'
        fi
        if [[ "${mldsa65_prompted}" == 'n' ]] && protocol_uses_reality "${config_tag}"; then
            run_mldsa65_choice || return 1
            multi_mldsa65_enable="${CONFIG_DATA['mldsa65_enable']:-n}"
            mldsa65_prompted='y'
        fi

        local node
        node="$(build_multi_node_json "${config_tag}" "${i}" "${xray_port}")" || return 1
        nodes="$(echo "${nodes}" | jq --argjson node "${node}" '. + [$node]')" || return 1
    done

    if ! cmd_exists 'xray'; then
        run_github_proxy_choice || return 1
        multi_github_proxy="${CONFIG_DATA['github_proxy']:-n}"
    fi

    if [[ "${has_hy2}" == 'y' ]]; then
        echo -e "${YELLOW}[${multi_label}]${NC} $(t ".${CUR_FILE}.multi.hy2_shared_cert")" >&2
        read_hy2_certificate_config || return 1
    fi

    local multi_hy2_cert_source="${CONFIG_DATA['hy2_cert_source']:-}"
    local multi_hy2_cert_domain="${CONFIG_DATA['hy2_cert_domain']:-}"
    local multi_hy2_cert_email="${CONFIG_DATA['hy2_cert_email']:-}"
    local multi_hy2_cert_fullchain="${CONFIG_DATA['hy2_cert_fullchain']:-}"
    local multi_hy2_cert_privkey="${CONFIG_DATA['hy2_cert_privkey']:-}"

    reset_config_data
    CONFIG_DATA['tag']='multi'
    CONFIG_DATA['rules']="${multi_rules}"
    CONFIG_DATA['block-bt']="${multi_block_bt}"
    CONFIG_DATA['block-cn']="${multi_block_cn}"
    CONFIG_DATA['block-ad']="${multi_block_ad}"
    CONFIG_DATA['nodes_json']="${nodes}"
    CONFIG_DATA['vless_enc_enable']="${multi_vless_enc_enable}"
    CONFIG_DATA['mldsa65_enable']="${multi_mldsa65_enable}"
    CONFIG_DATA['github_proxy']="${multi_github_proxy}"
    CONFIG_DATA['hy2_cert_source']="${multi_hy2_cert_source}"
    CONFIG_DATA['hy2_cert_domain']="${multi_hy2_cert_domain}"
    CONFIG_DATA['hy2_cert_email']="${multi_hy2_cert_email}"
    CONFIG_DATA['hy2_cert_fullchain']="${multi_hy2_cert_fullchain}"
    CONFIG_DATA['hy2_cert_privkey']="${multi_hy2_cert_privkey}"
}

function reset_json_fields() {
    local raw_json="$1"   # 获取原始 JSON 字符串
    local target_key="$2" # 获取目标键名
    # 移除前两个参数，剩下的就是需要保留的字段名
    shift 2
    local keep_fields=("$@") # 获取需要保留的字段名数组
    # 将保留字段名数组转换为 jq 可用的 JSON 数组
    local jq_keep=$(printf '%s\n' "${keep_fields[@]}" | jq -R . | jq -s .)
    # 使用 jq 脚本进行重置操作
    raw_json=$(echo "${raw_json}" | jq --arg key "${target_key}" --argjson keep "$jq_keep" '
        # 定义递归函数 clear_recursive，用于清空值
        def clear_recursive:
            if type == "object" then with_entries(.value |= clear_recursive)
            elif type == "array" then map(clear_recursive) | unique
            elif type == "number" then 0
            elif type == "boolean" then false
            else ""
            end;
        # 定义函数 exec_clear，用于判断字段是否需要保留
        def exec_clear:
            if .key | IN($keep[]) then .
            else .value |= clear_recursive
            end;
        # 根据是否指定了目标键来决定重置范围
        if $key != "null" then .[$key] |= with_entries(exec_clear)
        else . |= with_entries(exec_clear)
        end
    ')
    # 输出重置后的 JSON 字符串
    echo "${raw_json}"
}

# =============================================================================
# 函数名称: add_rule
# 功能描述: 在 Xray 配置的 routing.rules 中添加或更新路由规则。
#           1. 检查是否存在具有相同 ruleTag 的规则。
#           2. 如果存在且是 domain 或 ip 规则，则追加新值。
#           3. 如果不存在，则创建新规则。
#           4. 新规则可以插入到指定位置或相对于其他规则的位置。
#           5. 更新后的配置写入 XRAY_CONFIG_PATH 文件。
# 参数:
#   $1: rule_tag - 规则标签 (ruleTag)，用于唯一标识规则
#   $2: domain_or_ip - 规则类型 ("domain" 或 "ip")
#   $3: value - 要添加的值 (可以是逗号分隔的多个值)
#   $4: outboundTag - 出站标签 (例如 "block", "warp")
#   $5: position - (可选) 插入位置或相对于 target_tag 的位置 ("before", "after", 数字索引)
#   $6: target_tag - (可选) 用于定位插入位置的参考规则标签
# 返回值: 无 (仅更新内存中的 XRAY_CONFIG)
# =============================================================================
function add_rule() {
    local rule_tag="$1"
    local rule_field="$2"
    local raw_value="$3"
    local outbound_tag="$4"
    local position="${5:-}"
    local target_tag="${6:-}"
    local values new_rule

    case "${rule_field}" in
    domain | ip | protocol) ;;
    *) return 1 ;;
    esac
    XRAY_CONFIG="${XRAY_CONFIG:-$(jq '.' "${XRAY_CONFIG_PATH}")}" || return 1
    values="$(printf '%s\n' "${raw_value}" | tr ',' '\n' | jq -R 'select(length > 0)' | jq -s 'unique')" || return 1
    [[ "$(printf '%s\n' "${values}" | jq 'length')" -gt 0 ]] || return 1
    new_rule="$(jq -n \
        --arg ruleTag "${rule_tag}" \
        --arg field "${rule_field}" \
        --argjson values "${values}" \
        --arg outboundTag "${outbound_tag}" \
        '{ruleTag:$ruleTag,($field):$values,outboundTag:$outboundTag}')" || return 1

    if printf '%s\n' "${XRAY_CONFIG}" | jq -e --arg tag "${rule_tag}" 'any(.routing.rules[]?; (.ruleTag // "") == $tag)' >/dev/null; then
        XRAY_CONFIG="$(printf '%s\n' "${XRAY_CONFIG}" | jq \
            --arg tag "${rule_tag}" \
            --arg field "${rule_field}" \
            --argjson values "${values}" '
            .routing.rules |= map(
                if (.ruleTag // "") == $tag then
                    .[$field] = (((.[$field] // []) + $values) | unique)
                else . end
            )
        ')" || return 1
        return 0
    fi

    if [[ -n "${target_tag}" ]]; then
        XRAY_CONFIG="$(printf '%s\n' "${XRAY_CONFIG}" | jq \
            --arg target "${target_tag}" \
            --arg position "${position}" \
            --argjson rule "${new_rule}" '
            (.routing.rules | map(.ruleTag // "") | index($target)) as $index |
            if $index == null then .routing.rules += [$rule]
            elif $position == "before" then .routing.rules = (.routing.rules[:$index] + [$rule] + .routing.rules[$index:])
            elif $position == "after" then ($index + 1) as $next | .routing.rules = (.routing.rules[:$next] + [$rule] + .routing.rules[$next:])
            else .routing.rules += [$rule]
            end
        ')" || return 1
    elif [[ "${position}" =~ ^[0-9]+$ ]]; then
        XRAY_CONFIG="$(printf '%s\n' "${XRAY_CONFIG}" | jq \
            --argjson position "${position}" \
            --argjson rule "${new_rule}" \
            '.routing.rules = (.routing.rules[:$position] + [$rule] + .routing.rules[$position:])')" || return 1
    else
        XRAY_CONFIG="$(printf '%s\n' "${XRAY_CONFIG}" | jq --argjson rule "${new_rule}" '.routing.rules += [$rule]')" || return 1
    fi
}

# =============================================================================
# 函数名称: handler_routing
# 功能描述: 处理路由规则配置的处理器。
#           1. WARP 规则：.xray.warp=1 时在读取输入成功后做健康预检（失败先尝试
#              --repair-warp，仍失败给出修复提示并退出）；WARP 未开启时只提示
#              「规则会保存、开启后生效」，允许继续添加。
#           2. 调用 exec_read 读取用户输入的规则值。
#           3. 调用 add_rule 将规则添加到 Xray 配置中。
#           4. 只把本条规则 upsert 到 SCRIPT_CONFIG.rules（不再用运行时全量规则
#              覆盖，避免 WARP 关闭时运行时过滤掉 warp 规则后持久化规则一并丢失）。
#           5. 通过 apply_xray_state_transaction 重建配置并重启。
# 参数:
#   $1: rule_type - 规则类型 ("block" 或 "warp")
#   $2: rule_target - 规则目标 ("ip" 或 "domain")
# 返回值: 0-成功 1-失败
# =============================================================================
function handler_routing() {
    local rule_type="$1"                         # 获取规则类型 (block/warp)
    local rule_target="$2"                       # 获取规则目标 (ip/domain)
    local rule_tag="${rule_type}-${rule_target}" # 构造规则标签
    local warp_status='' previous_script_config='' previous_xray_config=''
    local persisted_user_rules='' script_rule=''

    # 从脚本配置中读取 WARP 状态（缺失/空串/字符串数字都按 0 处理）
    warp_status="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.warp // 0) | tonumber? // 0')" || return 1

    # WARP 未开启时仍允许保存规则（生成侧只在 WARP 开启时输出该规则）。
    if [[ "${rule_type}" == 'warp' && "${warp_status}" -ne 1 ]]; then
        log_tip "$(t ".${CUR_FILE}.warp.rules_pending")" >&2
    fi

    # 调用 exec_read 读取用户输入的规则值
    exec_read "${rule_tag}" || return 1

    # 输入成功后才做健康预检/自动修复：--repair-warp 可能重建容器，如果用户在
    # 输入阶段取消（Ctrl-C/EOF），运行配置仍指向旧容器，此时不能先动容器。
    if [[ "${rule_type}" == 'warp' && "${warp_status}" -eq 1 ]]; then
        if ! exec_docker '--warp-health'; then
            if ! cmd_exists 'docker' || ! exec_docker '--repair-warp'; then
                log_error "$(t ".${CUR_FILE}.warp.unavailable")" >&2
                log_tip "$(t ".${CUR_FILE}.warp.repair_hint")" >&2
                return 1
            fi
        fi
    fi

    previous_script_config="${SCRIPT_CONFIG}"
    previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")" || return 1
    XRAY_CONFIG="${previous_xray_config}"
    # 磁盘上的运行配置在 WARP 关闭时不含 warp 规则；先合并已保存的用户规则，
    # 让 add_rule 对同 tag 规则做并集时保留之前保存的值。
    persisted_user_rules="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq '.rules // []' | user_route_rules)" || return 1
    merge_user_route_rules "${persisted_user_rules}" || return 1
    add_rule "${rule_tag}" "${rule_target}" "${CONFIG_DATA[${rule_tag}]}" "${rule_type}" || return 1

    # 只持久化本条规则：从合并后的配置中取同 tag 的完整规则并 upsert 到 .rules。
    script_rule="$(printf '%s\n' "${XRAY_CONFIG}" | jq -c --arg tag "${rule_tag}" '
        [.routing.rules[]? | select((.ruleTag // "") == $tag)] | first // empty
    ')" || return 1
    [[ -n "${script_rule}" ]] || return 1
    SCRIPT_CONFIG="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq --arg tag "${rule_tag}" --argjson rule "${script_rule}" '
        .rules = (
            (.rules // []) as $rules |
            if any($rules[]; (.ruleTag // "") == $tag) then
                ($rules | map(if (.ruleTag // "") == $tag then $rule else . end))
            else
                $rules + [$rule]
            end
        )
    ')" || return 1

    apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh
}

# =============================================================================
# 函数名称: handler_routing_manage
# 功能描述: 查看与删除已保存的自定义分流规则（block-ip / block-domain / warp-ip /
#           warp-domain），并展示当前默认拦截开关状态（BT / CN / AD）。
# 参数: 无
# 返回值: 0-正常返回 1-失败
# =============================================================================
function handler_routing_manage() {
    local bt_flag cn_flag ad_flag on_text off_text
    local custom_rules entries_json entry_count idx=0
    local choice='' target_idx='' answer='' parsed_answer=''
    local del_tag='' del_field='' del_val=''
    local previous_script_config='' previous_xray_config=''

    on_text="${GREEN}$(t '.menu.status.enabled')${NC}"
    off_text="${RED}$(t '.menu.status.disabled')${NC}"

    while true; do
        bt_flag="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.rules.bt // 0) | tonumber? // 0')"
        cn_flag="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.rules.cn // 0) | tonumber? // 0')"
        ad_flag="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.rules.ad // 0) | tonumber? // 0')"
        custom_rules="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq '.rules // []' | user_route_rules)" || return 1
        entries_json="$(printf '%s\n' "${custom_rules}" | jq -c '
            [
                .[] |
                (.ruleTag // "") as $tag |
                (
                    ((.ip // [])[] | {tag:$tag, field:"ip", value:.}),
                    ((.domain // [])[] | {tag:$tag, field:"domain", value:.}),
                    ((.protocol // [])[] | {tag:$tag, field:"protocol", value:.})
                )
            ]
        ')" || return 1
        entry_count="$(printf '%s\n' "${entries_json}" | jq 'length')" || return 1

        printf '\n' >&2
        echo -e "------------------ $(t '.handler.routing_manage.title') ------------------" >&2
        echo -e "$(t '.handler.routing_manage.default_blocks'): BT=$([[ "${bt_flag}" -eq 1 ]] && echo "${on_text}" || echo "${off_text}")  CN=$([[ "${cn_flag}" -eq 1 ]] && echo "${on_text}" || echo "${off_text}")  AD=$([[ "${ad_flag}" -eq 1 ]] && echo "${on_text}" || echo "${off_text}")" >&2
        echo -e "------------------------------------------------------" >&2
        if [[ "${entry_count}" -eq 0 ]]; then
            log_tip "$(t '.handler.routing_manage.empty')" >&2
        else
            printf '%s\n' "${entries_json}" | jq -r '
                to_entries[] |
                [
                    ((.key + 1) | tostring),
                    (.value.tag | gsub("[\u0000-\u001f\u007f]"; "?")),
                    (.value.value | tostring | gsub("[\u0000-\u001f\u007f]"; "?"))
                ] | "  \(.[0])) [\(.[1])] \(.[2])"
            ' >&2
        fi
        echo -e "------------------------------------------------------" >&2
        echo -e "${GREEN}1.${NC} $(t '.handler.routing_manage.action_delete')" >&2
        echo -e "${GREEN}2.${NC} $(t '.handler.routing_manage.action_clear')" >&2
        echo -e "${RED}0.${NC} $(t '.menu.back')" >&2
        log_config_prompt "$(t '.menu.choose') [0]: "
        choice="$(read_line_or_abort)" || return 0
        choice="${choice#"${choice%%[![:space:]]*}"}"
        choice="${choice%"${choice##*[![:space:]]}"}"

        case "${choice}" in
        '' | 0) return 0 ;;
        1)
            if [[ "${entry_count}" -eq 0 ]]; then
                log_tip "$(t '.handler.routing_manage.empty')" >&2
                continue
            fi
            while true; do
                log_config_prompt "$(t '.handler.routing_manage.delete_prompt') (1-${entry_count}, 0=$(t '.menu.xray_version.option0')): "
                target_idx="$(read_line_or_abort)" || return 0
                target_idx="${target_idx#"${target_idx%%[![:space:]]*}"}"
                target_idx="${target_idx%"${target_idx##*[![:space:]]}"}"
                [[ -z "${target_idx}" || "${target_idx}" == '0' ]] && break
                if [[ "${target_idx}" =~ ^[1-9][0-9]{0,5}$ ]] && ((target_idx <= entry_count)); then
                    idx=$((target_idx - 1))
                    del_tag="$(printf '%s\n' "${entries_json}" | jq -r --argjson idx "${idx}" '.[$idx].tag')" || break
                    del_field="$(printf '%s\n' "${entries_json}" | jq -r --argjson idx "${idx}" '.[$idx].field')" || break
                    del_val="$(printf '%s\n' "${entries_json}" | jq -r --argjson idx "${idx}" '.[$idx].value')" || break
                    previous_script_config="${SCRIPT_CONFIG}"
                    SCRIPT_CONFIG="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq \
                        --arg tag "${del_tag}" \
                        --arg field "${del_field}" \
                        --arg val "${del_val}" '
                        .rules = (
                            (.rules // []) | map(
                                if (.ruleTag // "") == $tag then
                                    (if (.[$field] | type) == "array" then
                                        .[$field] = (.[$field] | map(select(. != $val)))
                                    else . end) |
                                    if (((.ip // []) | length) == 0 and ((.domain // []) | length) == 0 and ((.protocol // []) | length) == 0) then
                                        empty
                                    else . end
                                else . end
                            )
                        )
                    ')" || {
                        SCRIPT_CONFIG="${previous_script_config}"
                        break
                    }
                    if [[ -f "${XRAY_CONFIG_PATH}" ]]; then
                        previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")" || {
                            SCRIPT_CONFIG="${previous_script_config}"
                            break
                        }
                        if apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh; then
                            log_config "$(t '.handler.routing_manage.deleted'): [${del_tag}] ${del_val}" >&2
                        fi
                    elif write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"; then
                        log_config "$(t '.handler.routing_manage.deleted'): [${del_tag}] ${del_val}" >&2
                    else
                        SCRIPT_CONFIG="${previous_script_config}"
                    fi
                    break
                fi
                log_tip "$(t '.menu.invalid_choice')" >&2
            done
            ;;
        2)
            if [[ "${entry_count}" -eq 0 ]]; then
                log_tip "$(t '.handler.routing_manage.empty')" >&2
                continue
            fi
            while true; do
                log_config_prompt "$(t '.handler.routing_manage.clear_confirm') [y/N]: "
                answer="$(read_line_or_abort)" || return 0
                if parsed_answer="$(parse_yes_no "${answer}" n)"; then
                    break
                fi
                log_tip "$(t '.read.yes_no_invalid')" >&2
            done
            if [[ "${parsed_answer}" != 'y' ]]; then
                log_tip "$(t '.handler.routing_manage.clear_cancelled')" >&2
                continue
            fi
            previous_script_config="${SCRIPT_CONFIG}"
            SCRIPT_CONFIG="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq '.rules = []')" || {
                SCRIPT_CONFIG="${previous_script_config}"
                continue
            }
            if [[ -f "${XRAY_CONFIG_PATH}" ]]; then
                previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")" || {
                    SCRIPT_CONFIG="${previous_script_config}"
                    continue
                }
                if apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh; then
                    log_config "$(t '.handler.routing_manage.cleared')" >&2
                fi
            elif write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"; then
                log_config "$(t '.handler.routing_manage.cleared')" >&2
            else
                SCRIPT_CONFIG="${previous_script_config}"
            fi
            ;;
        *)
            log_tip "$(t '.menu.invalid_choice')" >&2
            ;;
        esac
    done
}

# =============================================================================
# 函数名称: handler_reset_script_config
# 功能描述: 重置脚本配置文件 (config.json) 中指定部分的字段。
#           1. 根据目标配置部分 (xray/nginx) 调用 reset_json_fields。
#           2. 保留特定字段不变，其他字段清空。
#           3. 仅在内存中重置，整份配置通过校验后再统一写入。
# 参数:
#   $1: TARGET_CONFIG - 目标配置部分 ("xray" 或 "nginx")，默认为 "xray"
# 返回值: 0-成功 1-失败，仅更新内存中的 SCRIPT_CONFIG
# =============================================================================
function handler_reset_script_config() {
    runtime_guard_preflight || return 1
    local TARGET_CONFIG="${1:-xray}" # 获取目标配置部分，默认为 xray
    # 根据目标配置部分调用 reset_json_fields 进行重置
    case "${TARGET_CONFIG,,}" in
    xray)
        # 保留 CDN 后端和证书来源，才能在重配过程中安全判断 443
        # 当前由 Nginx 还是 Xray 占用，并复用已验证的证书。
        SCRIPT_CONFIG=$(reset_json_fields "${SCRIPT_CONFIG}" 'xray' \
            'version' 'githubProxy' 'warp' 'rules' 'lan' 'firewallRules' 'relay' 'runtimeRoutingSnapshot' \
            'reverse' 'reverseUuid' 'reversePort' 'reverseTarget' 'reverseMode' \
            'cdnBackend' 'cdnCertHostname' 'cdnCertSource' \
            'cdnCertFullchain' 'cdnCertPrivkey' \
            'cdnDownCertHostname' 'cdnDownCertSource' \
            'cdnDownCertFullchain' 'cdnDownCertPrivkey' \
            'hy2CertAcmeDomain') || return 1
        SCRIPT_CONFIG="$(jq 'del(.xray.xdns, .xray.xdnsRiskAcceptedVersion) | .xray.nodes = []' <<<"${SCRIPT_CONFIG}")" || return 1
        ;;
    nginx)
        # 重置 nginx 部分，保留 version, ca 字段
        SCRIPT_CONFIG=$(reset_json_fields "${SCRIPT_CONFIG}" 'nginx' 'version' 'ca')
        ;;
    esac
}

# Inspect the final target/serverNames selection before the first write.
# SNI mode forwards to a local Nginx socket, even though its state has a target.
function check_mldsa65_targets() {
    local tag nodes result reason target sni total limit record required
    local current_tag='' recover_choice='' new_target='' new_server_names=''
    local -a remote_tags=()

    for tag in "${!PROTOCOL_CAPS[@]}"; do
        if [[ "${tag}" != sni ]] && protocol_uses_reality "${tag}"; then
            remote_tags+=("${tag}")
        fi
    done

    while true; do
        [[ "$(configured_mldsa65_enable)" == y ]] || return 0
        nodes="$(jq -ce --args '
            .xray | [if (.tag | ascii_downcase) == "multi" then .nodes[] else . end |
                (.tag | ascii_downcase) as $tag | select($ARGS.positional | index($tag)) |
                {target, serverNames}]
        ' "${remote_tags[@]}" <<<"${SCRIPT_CONFIG}")" || return 1
        [[ "${nodes}" != '[]' ]] || return 0

        log_info "$(t '.handler.mldsa.checking')" >&2
        if result="$(python3 "${PROJECT_ROOT}/lib/reality-cert.py" <<<"${nodes}")" &&
            [[ "${result}" =~ ^[1-9][0-9]*$ ]]; then
            log_info "$(t '.handler.mldsa.checked' | sed "s/{count}/${result}/g")" >&2
            return 0
        fi

        read -r reason target sni total limit record required <<<"${result}"
        case "${reason}" in
        short)
            log_error "$(t '.handler.mldsa.short') target=${target}:443 SNI=${sni} DER=${total} B (> ${limit} B) TLS=${record} B (≥ ${required} B)" >&2
            ;;
        unverified)
            log_error "$(t '.handler.mldsa.unverified') target=${target}:443 SNI=${sni}" >&2
            ;;
        *) log_error "$(t '.handler.mldsa.invalid')" >&2 ;;
        esac

        if [[ ! -t 0 || "${_XRAY_QUICK_INSTALL:-0}" == '1' ]]; then
            return 1
        fi

        current_tag="$(jq -r '.xray.tag // ""' <<<"${SCRIPT_CONFIG}")"
        if [[ "${current_tag,,}" != 'multi' ]]; then
            while true; do
                echo -e "  ${GREEN}1)${NC} $(t '.handler.mldsa.recover_change_target')" >&2
                echo -e "  ${GREEN}2)${NC} $(t '.handler.mldsa.recover_disable')" >&2
                echo -e "  ${RED}0)${NC} $(t '.menu.xray_version.option0')" >&2
                log_config_prompt "$(t '.handler.mldsa.recover_prompt') "
                recover_choice="$(read_line_or_abort)" || return 1
                recover_choice="${recover_choice#"${recover_choice%%[![:space:]]*}"}"
                recover_choice="${recover_choice%"${recover_choice##*[![:space:]]}"}"
                case "${recover_choice}" in
                0) return 1 ;;
                1)
                    exec_read 'target' || return 1
                    new_target="${CONFIG_DATA['target']:-$(exec_generate '--target')}" || return 1
                    new_server_names="$(exec_generate '--server-names' "${new_target}")" || return 1
                    SCRIPT_CONFIG="$(jq \
                        --arg target "${new_target}" \
                        --argjson serverNames "${new_server_names}" \
                        '.xray.target = $target | .xray.serverNames = $serverNames' <<<"${SCRIPT_CONFIG}")" || return 1
                    break
                    ;;
                2)
                    SCRIPT_CONFIG="$(jq '.xray.mldsa65Enable = "n"' <<<"${SCRIPT_CONFIG}")" || return 1
                    CONFIG_DATA['mldsa65_enable']='n'
                    log_tip "$(t '.handler.mldsa.recover_disabled')" >&2
                    return 0
                    ;;
                *) log_tip "$(t '.menu.invalid_choice')" >&2 ;;
                esac
            done
        else
            while true; do
                echo -e "  ${GREEN}1)${NC} $(t '.handler.mldsa.recover_disable')" >&2
                echo -e "  ${RED}0)${NC} $(t '.menu.xray_version.option0')" >&2
                log_config_prompt "$(t '.handler.mldsa.recover_prompt') "
                recover_choice="$(read_line_or_abort)" || return 1
                recover_choice="${recover_choice#"${recover_choice%%[![:space:]]*}"}"
                recover_choice="${recover_choice%"${recover_choice##*[![:space:]]}"}"
                case "${recover_choice}" in
                0) return 1 ;;
                1)
                    SCRIPT_CONFIG="$(jq '.xray.mldsa65Enable = "n"' <<<"${SCRIPT_CONFIG}")" || return 1
                    CONFIG_DATA['mldsa65_enable']='n'
                    log_tip "$(t '.handler.mldsa.recover_disabled')" >&2
                    return 0
                    ;;
                *) log_tip "$(t '.menu.invalid_choice')" >&2 ;;
                esac
            done
        fi
    done
}

function confirm_protocol_install_summary() {
    [[ -t 0 && "${_XRAY_QUICK_INSTALL:-0}" != '1' ]] || return 0

    local tag='' port='' node_count='' vless_enc='' mldsa=''
    local bt='' cn='' ad='' reset='' answer='' parsed=''
    local on_text off_text
    on_text="${GREEN}$(t '.menu.status.enabled')${NC}"
    off_text="${RED}$(t '.menu.status.disabled')${NC}"

    tag="$(jq -r '.xray.tag // ""' <<<"${SCRIPT_CONFIG}")"
    port="$(jq -r '.xray.port // ""' <<<"${SCRIPT_CONFIG}")"
    vless_enc="$(jq -r '.xray.vlessEncEnable // ""' <<<"${SCRIPT_CONFIG}")"
    mldsa="$(jq -r '.xray.mldsa65Enable // ""' <<<"${SCRIPT_CONFIG}")"
    bt="$(jq -r '(.xray.rules.bt // 0) | tonumber? // 0' <<<"${SCRIPT_CONFIG}")"
    cn="$(jq -r '(.xray.rules.cn // 0) | tonumber? // 0' <<<"${SCRIPT_CONFIG}")"
    ad="$(jq -r '(.xray.rules.ad // 0) | tonumber? // 0' <<<"${SCRIPT_CONFIG}")"
    reset="$(jq -r '(.xray.rules.reset // 0) | tonumber? // 0' <<<"${SCRIPT_CONFIG}")"

    printf '\n' >&2
    echo -e "------------------ $(t '.handler.summary.title') ------------------" >&2
    echo -e "  $(t '.handler.summary.protocol'): ${GREEN}${tag}${NC}" >&2
    if [[ "${tag,,}" == 'multi' ]]; then
        node_count="$(jq -r '(.xray.nodes // []) | length' <<<"${SCRIPT_CONFIG}")"
        echo -e "  $(t '.handler.summary.nodes'): ${node_count}" >&2
        jq -r '.xray.nodes[]? | "    - \(.name) (\(.tag), :\(.port))"' <<<"${SCRIPT_CONFIG}" >&2
    elif jq -e '.xray.xdns != null' <<<"${SCRIPT_CONFIG}" >/dev/null 2>&1; then
        echo -e "  $(t '.handler.summary.port'): UDP 53 (XDNS)" >&2
    elif [[ "${tag,,}" == 'cdn' || "${tag,,}" == 'sni' ]]; then
        echo -e "  $(t '.handler.summary.port'): 443" >&2
    elif [[ -n "${port}" ]]; then
        echo -e "  $(t '.handler.summary.port'): ${port}" >&2
    fi
    if [[ "${tag,,}" == 'cdn' && -n "${XRAY_PREFILLED_CDN_BACKEND:-}" ]]; then
        echo -e "  $(t '.handler.summary.cdn_backend'): ${XRAY_PREFILLED_CDN_BACKEND}" >&2
    fi
    if [[ -n "${XRAY_PREFILLED_WEB_BACKEND:-}" ]]; then
        echo -e "  $(t '.handler.summary.web_backend'): ${XRAY_PREFILLED_WEB_BACKEND}" >&2
    fi
    if [[ -n "${XRAY_PREFILLED_NGINX_MODE:-}" ]]; then
        local mode_text
        if [[ "${XRAY_PREFILLED_NGINX_MODE}" == '1' ]]; then
            mode_text="$(t '.handler.nginx.install_mode_prebuilt')"
        else
            mode_text="$(t '.handler.nginx.install_mode_compile')"
        fi
        echo -e "  $(t '.handler.summary.nginx_mode'): ${mode_text}" >&2
    fi
    if [[ -n "${vless_enc}" ]]; then
        echo -e "  VLESS Encryption: $([[ "${vless_enc,,}" == 'y' ]] && echo "${on_text}" || echo "${off_text}")" >&2
    fi
    if [[ -n "${mldsa}" ]]; then
        echo -e "  ML-DSA-65: $([[ "${mldsa,,}" == 'y' ]] && echo "${on_text}" || echo "${off_text}")" >&2
    fi
    echo -e "  $(t '.handler.summary.default_blocks'): BT=$([[ "${bt}" -eq 1 ]] && echo "${on_text}" || echo "${off_text}")  CN=$([[ "${cn}" -eq 1 ]] && echo "${on_text}" || echo "${off_text}")  AD=$([[ "${ad}" -eq 1 ]] && echo "${on_text}" || echo "${off_text}")" >&2
    if [[ "${reset}" -eq 1 ]]; then
        echo -e "  $(t '.handler.summary.custom_rules'): ${YELLOW}$(t '.handler.summary.custom_rules_reset')${NC}" >&2
    fi
    echo -e "------------------------------------------------------" >&2

    while true; do
        log_config_prompt "$(t '.handler.summary.confirm') [Y/n]: "
        answer="$(read_line_or_abort)" || return 1
        if parsed="$(parse_yes_no "${answer}" y)"; then
            break
        fi
        log_tip "$(t '.read.yes_no_invalid')" >&2
    done
    if [[ "${parsed}" != 'y' ]]; then
        log_tip "$(t '.handler.summary.cancelled')" >&2
        return 1
    fi
}

# Check a currently installed core before replacing any settings. On the first
# installation handler_install gates the release before invoking the installer.
function save_protocol_settings() {
    # --cdn-backend 尚未写盘，预检须使用这次安装选择的后端。
    validate_protocol_port_conflicts "${XRAY_PREFILLED_CDN_BACKEND:-}" || return 1
    check_mldsa65_targets || return 1
    # A full install will change the binary after confirmation. Check the
    # selected version here, then probe its features during config generation.
    if [[ "${_XRAY_REPLACE_NODE:-0}" == 1 && -n "${_XRAY_INSTALL_VERSION:-}" ]]; then
        if script_uses_xdns; then
            xdns_authorize_version "${_XRAY_INSTALL_VERSION}" y || return 1
        fi
    elif [[ -x "${XRAY_BIN_PATH}" ]]; then
        prepare_xdns_runtime y || return 1
    fi
    confirm_protocol_install_summary || return 1
    runtime_guard_assert_current || return 1
    SCRIPT_CONFIG="$(jq 'del(.nginx.retainedTag)' <<<"${SCRIPT_CONFIG}")" || return 1
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"
}

function handler_set_cdn_backend() {
    local requested_backend="${1,,}"

    case "${requested_backend}" in
    nginx | xray) ;;
    *)
        log_error "$(t ".${CUR_FILE}.cdn_direct.backend_invalid")" >&2
        return 1
        ;;
    esac

    validate_protocol_port_conflicts "${requested_backend}" || return 1
    if [[ "${requested_backend}" == nginx ]] &&
        ! validate_nginx_xhttp_path "$(normalize_xhttp_path "$(jq -r '.xray.path // ""' <<<"${SCRIPT_CONFIG}")")"; then
        log_error "$(t ".${CUR_FILE}.nginx.path_invalid")" >&2
        return 1
    fi
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq \
        --arg backend "${requested_backend}" '
        .xray.cdnBackend = $backend |
        if $backend == "xray" then .xray.port = 443 else . end
    ')"
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"
}

# =============================================================================
# 函数名称: handler_script_config
# 功能描述: 处理并更新脚本配置文件 (config.json)。
#           1. 打印配置更新提示。
#           2. 调用 handler_reset_script_config 重置配置。
#           3. 从 CONFIG_DATA 中获取或生成配置值。
#           4. 根据配置标签 (tag) 更新不同的字段。
#           5. 将更新后的配置写回 SCRIPT_CONFIG_PATH 文件。
# 参数:
#   $1: CONFIG_TAG - 配置标签 (例如 Vision, XHTTP, SNI 等)，默认从 CONFIG_DATA 获取
# 返回值: 无 (直接修改 SCRIPT_CONFIG 全局变量和 SCRIPT_CONFIG_PATH 文件)
# =============================================================================
function handler_script_config() {
    local requested_tag="${1:-${CONFIG_DATA[tag]:-}}"
    if [[ "${requested_tag,,}" == cdn ]]; then
        validate_cdn_split_mode "${CONFIG_DATA[cdn-down]:-}" "${CONFIG_DATA[xhttp-mode]:-auto}" || return 1
    elif [[ "${requested_tag,,}" == sni ]]; then
        validate_sni_domains "${CONFIG_DATA[domain]:-${CONFIG_DATA[target]:-}}" "${CONFIG_DATA[cdn]:-}" || return 1
    fi
    # 打印绿色的配置更新提示
    log_config "$(t ".${CUR_FILE}.script.config_update")" >&2
    local previous_hy2_domain=''
    previous_hy2_domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertDomain // ""')"
    # 重置脚本配置 (默认重置 xray 部分)
    handler_reset_script_config 'xray' || return 1
    # 从 CONFIG_DATA 或生成器获取配置值
    # 获取配置标签
    local CONFIG_TAG="${1:-${CONFIG_DATA['tag']}}"
    if ! protocol_supports_reverse "${CONFIG_TAG}" &&
        [[ "$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.reverse // 0) | tonumber? // 0')" -eq 1 ]]; then
        log_tip "Reverse proxy is not supported by ${CONFIG_TAG}; disabling reverse proxy." >&2
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '
            .xray.reverse = 0 |
            .xray.reverseUuid = "" |
            .xray.reverseTarget = "" |
            .xray.reverseMode = "" |
            del(.xray.reversePort)
        ')" || return 1
    fi
    # 获取规则状态
    local XRAY_RULES_STATUS="${CONFIG_DATA['rules']:-}"
    # 获取 block bt 状态
    local XRAY_RULES_BT="${CONFIG_DATA['block-bt']:-}"
    # 获取 block cn 状态
    local XRAY_RULES_CN="${CONFIG_DATA['block-cn']:-}"
    # 获取 block ad 状态
    local XRAY_RULES_AD="${CONFIG_DATA['block-ad']:-}"
    if protocol_is_multi_config "${CONFIG_TAG}"; then
        local MULTI_NODES="${CONFIG_DATA['nodes_json']:-[]}"
        # 只有用户显式回答 y/yes 才算「重置自定义规则」；bt/cn/ad 留空时保留原配置值，不再静默归零。
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg reset "${XRAY_RULES_STATUS,,}" ' if ($reset == "y" or $reset == "yes") then (.xray.rules.reset = 1 | .xray.rules.resetBy = (.version // "")) else (.xray.rules.reset = 0 | .xray.rules.resetBy = "") end ')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg bt "${XRAY_RULES_BT,,}" ' if ($bt == "y" or $bt == "yes") then .xray.rules.bt = 1 elif ($bt == "n" or $bt == "no") then .xray.rules.bt = 0 else .xray.rules.bt = ((.xray.rules.bt // 0) | tonumber? // 0) end ')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg cn "${XRAY_RULES_CN,,}" ' if ($cn == "y" or $cn == "yes") then .xray.rules.cn = 1 elif ($cn == "n" or $cn == "no") then .xray.rules.cn = 0 else .xray.rules.cn = ((.xray.rules.cn // 0) | tonumber? // 0) end ')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg ad "${XRAY_RULES_AD,,}" ' if ($ad == "y" or $ad == "yes") then .xray.rules.ad = 1 elif ($ad == "n" or $ad == "no") then .xray.rules.ad = 0 else .xray.rules.ad = ((.xray.rules.ad // 0) | tonumber? // 0) end ')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg tag "${CONFIG_TAG}" '.xray.tag = $tag')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --argjson nodes "${MULTI_NODES}" '.xray.nodes = $nodes')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '.xray.port = ((.xray.nodes[0].port // 443) | tonumber)')"
        if [[ -n "${CONFIG_DATA['vless_enc_enable']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg vlessEncEnable "${CONFIG_DATA['vless_enc_enable']}" '.xray.vlessEncEnable = $vlessEncEnable')"
        fi
        if [[ -n "${CONFIG_DATA['mldsa65_enable']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg mldsa65Enable "${CONFIG_DATA['mldsa65_enable']}" '.xray.mldsa65Enable = $mldsa65Enable')"
        fi
        if [[ -n "${CONFIG_DATA['github_proxy']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg githubProxy "${CONFIG_DATA['github_proxy']}" '.xray.githubProxy = $githubProxy')"
        fi
        if [[ -n "${CONFIG_DATA['vless_enc_decryption']:-}" && -n "${CONFIG_DATA['vless_enc_encryption']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg dec "${CONFIG_DATA['vless_enc_decryption']}" '.xray.vlessEncDecryption = $dec')"
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg enc "${CONFIG_DATA['vless_enc_encryption']}" '.xray.vlessEncEncryption = $enc')"
        fi
        if [[ -n "${CONFIG_DATA['hy2_cert_source']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg cs "${CONFIG_DATA['hy2_cert_source']}" '.xray.hy2CertSource = $cs')"
        fi
        if [[ -n "${CONFIG_DATA['hy2_cert_domain']:-}" ]]; then
            if [[ "${CONFIG_DATA['hy2_cert_domain'],,}" != "${previous_hy2_domain,,}" ]]; then
                SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '.xray.hy2CertAcmeDomain = ""')"
            fi
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg cd "${CONFIG_DATA['hy2_cert_domain']}" '.xray.hy2CertDomain = $cd')"
        fi
        if [[ -n "${CONFIG_DATA['hy2_cert_email']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg ce "${CONFIG_DATA['hy2_cert_email']}" '.nginx.ca = $ce')"
        fi
        if [[ -n "${CONFIG_DATA['hy2_cert_fullchain']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg cf "${CONFIG_DATA['hy2_cert_fullchain']}" '.xray.hy2CertFullchain = $cf')"
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg ck "${CONFIG_DATA['hy2_cert_privkey']}" '.xray.hy2CertPrivkey = $ck')"
        fi
        save_protocol_settings
        return $?
    fi
    # 获取端口，默认 443
    local XRAY_PORT="${CONFIG_DATA['port']:-443}"
    local XRAY_UUID=''
    local FALLBACK_UUID=''
    local TROJAN_PASSWORD=''
    local KCP_SEED=''
    local XHTTP_PATH=''
    local XHTTP_MODE="${CONFIG_DATA['xhttp-mode']:-auto}"

    if protocol_uses_vless_enc "${CONFIG_TAG}"; then
        XRAY_UUID="$(exec_generate '--uuid' "${CONFIG_DATA['uuid']}")" || return 1
    fi
    if [[ "${CONFIG_TAG,,}" == 'fallback' || "${CONFIG_TAG,,}" == 'sni' ]]; then
        FALLBACK_UUID="$(exec_generate '--uuid' "${CONFIG_DATA['fallback']:-}")" || return 1
    fi
    if [[ "${CONFIG_TAG,,}" == 'trojan' ]]; then
        TROJAN_PASSWORD="${CONFIG_DATA['password']:-$(exec_generate '--password')}" || return 1
    fi
    if [[ "${CONFIG_TAG,,}" == 'mkcp' ]]; then
        CONFIG_DATA['vless_enc_enable']='y'
        if [[ -z "${CONFIG_DATA[xdns]:-}" ]]; then
            KCP_SEED="${CONFIG_DATA['seed']:-$(exec_generate '--password')}" || return 1
        fi
    fi
    if protocol_uses_xhttp "${CONFIG_TAG}"; then
        XHTTP_PATH="${CONFIG_DATA['path']:-$(exec_generate '--path')}" || return 1
    fi

    local TARGET_DOMAIN=''
    local NGINX_DOMAIN=''
    local SERVER_NAMES='[]'
    local SHORT_IDS='[]'
    if protocol_uses_reality "${CONFIG_TAG}"; then
        TARGET_DOMAIN="${CONFIG_DATA['target']:-$(exec_generate '--target')}" || return 1
        NGINX_DOMAIN="${CONFIG_DATA['domain']:-${TARGET_DOMAIN}}"
        SERVER_NAMES="$(exec_generate '--server-names' "${TARGET_DOMAIN}")" || return 1
        SHORT_IDS="$(exec_generate '--short-ids' ${CONFIG_DATA['short_ids']:-'8 8'})" || return 1
    fi

    local CDN_DOMAIN="${CONFIG_DATA['cdn']:-}"
    local CDN_DOWN_DOMAIN="${CONFIG_DATA['cdn-down']:-}"
    local CA_EMAIL="${CONFIG_DATA['email']}"
    # 更新脚本配置中的规则状态；bt/cn/ad 留空时保留原配置值，不再静默归零
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg reset "${XRAY_RULES_STATUS,,}" ' if ($reset == "y" or $reset == "yes") then (.xray.rules.reset = 1 | .xray.rules.resetBy = (.version // "")) else (.xray.rules.reset = 0 | .xray.rules.resetBy = "") end ')"
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg bt "${XRAY_RULES_BT,,}" ' if ($bt == "y" or $bt == "yes") then .xray.rules.bt = 1 elif ($bt == "n" or $bt == "no") then .xray.rules.bt = 0 else .xray.rules.bt = ((.xray.rules.bt // 0) | tonumber? // 0) end ')"
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg cn "${XRAY_RULES_CN,,}" ' if ($cn == "y" or $cn == "yes") then .xray.rules.cn = 1 elif ($cn == "n" or $cn == "no") then .xray.rules.cn = 0 else .xray.rules.cn = ((.xray.rules.cn // 0) | tonumber? // 0) end ')"
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg ad "${XRAY_RULES_AD,,}" ' if ($ad == "y" or $ad == "yes") then .xray.rules.ad = 1 elif ($ad == "n" or $ad == "no") then .xray.rules.ad = 0 else .xray.rules.ad = ((.xray.rules.ad // 0) | tonumber? // 0) end ')"
    # 根据配置标签更新特定字段
    case "${CONFIG_TAG,,}" in
    trojan)
        # 更新 Trojan 密码
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg password "${TROJAN_PASSWORD}" '.xray.trojan = $password')"
        ;;
    hy2)
        # 获取或生成 HY2 auth 密码
        local HY2_AUTH
        HY2_AUTH="${CONFIG_DATA['hy2-auth']:-$(exec_generate '--hy2-auth')}" || return 1
        # 更新 HY2 auth 密码
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg auth "${HY2_AUTH}" '.xray.hy2auth = $auth')"
        ;;
    ss2022)
        # 获取或生成 SS2022 pre-shared key (32字节Base64格式)
        local SS2022_KEY
        SS2022_KEY="${CONFIG_DATA['ss2022-password']:-$(exec_generate '--ss2022-key')}" || return 1
        # 更新 SS2022 pre-shared key
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg key "${SS2022_KEY}" '.xray.ss2022Key = $key')"
        ;;
    esac
    if protocol_uses_vless_enc "${CONFIG_TAG}"; then
        # 更新 UUID（使用 VLESS encryption 的协议都带 uuid）
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg uuid "${XRAY_UUID}" '.xray.uuid = $uuid')"
    fi
    # 根据配置标签更新特定字段 (第二部分)
    case "${CONFIG_TAG,,}" in
    fallback)
        # 更新 Fallback UUID
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg uuid "${FALLBACK_UUID}" '.xray.fallback = $uuid')"
        ;;
    mkcp)
        if [[ -n "${CONFIG_DATA[xdns]:-}" ]]; then
            XRAY_PORT=53
            SCRIPT_CONFIG="$(jq --argjson xdns "${CONFIG_DATA[xdns]}" '.xray.xdns = $xdns' <<<"${SCRIPT_CONFIG}")" || return 1
        elif [[ -z "${CONFIG_DATA['port']}" ]]; then
            XRAY_PORT="$(generate_unique_multi_port '' 'mKCP')" || return 1
        else
            XRAY_PORT="${CONFIG_DATA['port']}"
        fi
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg seed "${KCP_SEED}" '.xray.kcp = $seed')"
        ;;
    hy2)
        # HY2 保存证书来源和证书路径到配置
        if [[ -n "${CONFIG_DATA['hy2_cert_source']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg cs "${CONFIG_DATA['hy2_cert_source']}" '.xray.hy2CertSource = $cs')"
        fi
        if [[ -n "${CONFIG_DATA['hy2_cert_domain']:-}" ]]; then
            if [[ "${CONFIG_DATA['hy2_cert_domain'],,}" != "${previous_hy2_domain,,}" ]]; then
                SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '.xray.hy2CertAcmeDomain = ""')"
            fi
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg cd "${CONFIG_DATA['hy2_cert_domain']}" '.xray.hy2CertDomain = $cd')"
        fi
        if [[ -n "${CONFIG_DATA['hy2_cert_email']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg ce "${CONFIG_DATA['hy2_cert_email']}" '.nginx.ca = $ce')"
        fi
        if [[ -n "${CONFIG_DATA['hy2_cert_fullchain']:-}" ]]; then
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg cf "${CONFIG_DATA['hy2_cert_fullchain']}" '.xray.hy2CertFullchain = $cf')"
            SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg ck "${CONFIG_DATA['hy2_cert_privkey']}" '.xray.hy2CertPrivkey = $ck')"
        fi
        ;;
    sni)
        # 更新 Fallback UUID
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg uuid "${FALLBACK_UUID}" '.xray.fallback = $uuid')"
        # 为 SNI 更新 CA 邮箱、域名和 CDN
        [[ -n "${CA_EMAIL}" ]] && SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg ca "${CA_EMAIL}" '.nginx.ca = $ca')"
        # A previous split CDN's downlink can become either SNI hostname.
        # The installation journal already saved the previous roles.
        SCRIPT_CONFIG="$(jq --arg domain "${NGINX_DOMAIN}" --arg cdn "${CDN_DOMAIN}" '
            .nginx.domain = $domain | .nginx.cdn = $cdn | .nginx.cdnDown = "" |
            .nginx.certificates.cdnDown = {hostname:"",source:"",fullchain:"",privkey:""} |
            .xray.cdnDownCertHostname = "" | .xray.cdnDownCertSource = "" |
            .xray.cdnDownCertFullchain = "" | .xray.cdnDownCertPrivkey = ""
        ' <<<"${SCRIPT_CONFIG}")" || return 1
        ;;
    cdn)
        [[ -n "${CA_EMAIL}" ]] && SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg ca "${CA_EMAIL}" '.nginx.ca = $ca')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq \
            --arg cdn "${CDN_DOMAIN}" \
            --arg cdnDown "${CDN_DOWN_DOMAIN}" '
            .nginx.domain = "" |
            .nginx.certificates.domain = {hostname:"",source:"",fullchain:"",privkey:""} |
            .nginx.cdn = $cdn |
            .nginx.cdnDown = $cdnDown |
            .nginx.certificates //= {} |
            if $cdnDown == "" or ((.nginx.certificates.cdnDown.hostname // "") != $cdnDown) then
                .nginx.certificates.cdnDown = {hostname:"",source:"",fullchain:"",privkey:""}
            else . end |
            if $cdnDown == "" or ((.xray.cdnDownCertHostname // "") != $cdnDown) then
                .xray.cdnDownCertHostname = "" |
                .xray.cdnDownCertSource = "" |
                .xray.cdnDownCertFullchain = "" |
                .xray.cdnDownCertPrivkey = ""
            else . end
        ')"
        # 清理从 Reality/SNI 模式遗留的源站目标，CDN 配置不会使用这些字段。
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '
            .xray.target = "" |
            .xray.serverNames = []
        ')"
        ;;
    esac
    # 根据配置标签更新特定字段 (第三部分)
    case "${CONFIG_TAG,,}" in
    xhttp | trojan | fallback | sni | cdn)
        # 更新路径
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg path "${XHTTP_PATH}" '.xray.path = $path')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg mode "${XHTTP_MODE}" '.xray.xhttpMode = $mode')"
        ;;
    esac
    # 根据配置标签更新特定字段 (第四部分)
    case "${CONFIG_TAG,,}" in
    vision | xhttp | trojan | fallback | sni)
        # 更新目标域名、服务器名称和 Short IDs
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg target "${TARGET_DOMAIN}" '.xray.target = $target')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --argjson serverNames "${SERVER_NAMES}" '.xray.serverNames = $serverNames')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --argjson shortIds "${SHORT_IDS}" '.xray.shortIds = $shortIds')"
        ;;
    esac
    # 更新配置标签和端口
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg tag "${CONFIG_TAG}" '.xray.tag = $tag')"
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --argjson port "${XRAY_PORT}" '.xray.port = $port')"
    if [[ -n "${CONFIG_DATA['vless_enc_enable']:-}" ]]; then
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg vlessEncEnable "${CONFIG_DATA['vless_enc_enable']}" '.xray.vlessEncEnable = $vlessEncEnable')"
    fi
    if [[ -n "${CONFIG_DATA['mldsa65_enable']:-}" ]]; then
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg mldsa65Enable "${CONFIG_DATA['mldsa65_enable']}" '.xray.mldsa65Enable = $mldsa65Enable')"
    fi
    if [[ -n "${CONFIG_DATA['github_proxy']:-}" ]]; then
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg githubProxy "${CONFIG_DATA['github_proxy']}" '.xray.githubProxy = $githubProxy')"
    fi
    # 若启用了 VLESS enc，写入 decryption/encryption 到脚本配置
    if [[ -n "${CONFIG_DATA['vless_enc_decryption']:-}" && -n "${CONFIG_DATA['vless_enc_encryption']:-}" ]]; then
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg dec "${CONFIG_DATA['vless_enc_decryption']}" '.xray.vlessEncDecryption = $dec')"
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg enc "${CONFIG_DATA['vless_enc_encryption']}" '.xray.vlessEncEncryption = $enc')"
    fi
    save_protocol_settings
}

# =============================================================================
# 函数名称: handler_x25519_config
# 功能描述: 处理并更新脚本配置文件 (config.json)。
#           1. 获取 X25519 密钥对。
#           2. 将 X25519 密钥对写入 SCRIPT_CONFIG_PATH 文件。
# 参数: 无
# 返回值: 无 (直接修改 SCRIPT_CONFIG 全局变量和 SCRIPT_CONFIG_PATH 文件)
# =============================================================================
function handler_x25519_config() {
    # 打印绿色的配置更新提示
    log_config "$(t ".${CUR_FILE}.script.config_update")" >&2
    # 生成 X25519 密钥对
    local X25519
    if ! X25519="$(exec_generate '--x25519')"; then
        log_error "$(t ".${CUR_FILE}.x25519.generate_fail")" >&2
        return 1
    fi

    local PRIVATE_KEY PUBLIC_KEY HASH32
    IFS=',' read -r PRIVATE_KEY PUBLIC_KEY HASH32 <<<"${X25519}"
    if [[ -z "${PRIVATE_KEY}" || -z "${PUBLIC_KEY}" ]]; then
        log_error "$(t ".${CUR_FILE}.x25519.generate_fail")" >&2
        return 1
    fi

    # 更新脚本配置中的私钥和公钥，以及哈希值
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg privateKey "${PRIVATE_KEY}" '.xray.privateKey = $privateKey')"
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg publicKey "${PUBLIC_KEY}" '.xray.publicKey = $publicKey')"
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg hash32 "${HASH32}" '.xray.hash32 = $hash32')"
    # 将更新后的脚本配置写入文件
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
    # 私钥只写入受限配置文件，不打印到安装日志。
    log_info "$(t ".${CUR_FILE}.x25519.generated")" >&2
}

# =============================================================================
# 函数名称: handler_mldsa65_config
# 功能描述: 处理并更新脚本配置文件中的 ML-DSA-65 后量子密钥。
#           1. 生成 ML-DSA-65 密钥对（Seed 和 Verify）。
#           2. 将 ML-DSA-65 密钥对写入 SCRIPT_CONFIG_PATH 文件。
# 参数: 无
# 返回值: 无 (直接修改 SCRIPT_CONFIG 全局变量和 SCRIPT_CONFIG_PATH 文件)
# =============================================================================
function handler_mldsa65_config() {
    local enable="${1:-n}"
    local existing_seed="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.mldsa65Seed // ""')"
    local existing_verify="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.mldsa65Verify // ""')"

    if [[ "${enable,,}" != "y" ]]; then
        # 禁用 ML-DSA-65，清除已有密钥
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '.xray.mldsa65Enable = "n" | .xray.mldsa65Seed = "" | .xray.mldsa65Verify = ""')"
        write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
        return 0
    fi
    if [[ -n "${existing_seed}" && -n "${existing_verify}" ]]; then
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '.xray.mldsa65Enable = "y"')"
        write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
        return 0
    fi
    # 打印绿色的配置更新提示
    log_config "$(t ".${CUR_FILE}.mldsa.generating")" >&2
    # 生成 ML-DSA-65 密钥对
    local MLDSA65
    if ! MLDSA65="$(exec_generate '--mldsa65')"; then
        log_error "$(t ".${CUR_FILE}.mldsa.generate_fail")" >&2
        return 1
    fi

    local MLDSA65_SEED MLDSA65_VERIFY
    IFS=',' read -r MLDSA65_SEED MLDSA65_VERIFY <<<"${MLDSA65}"
    if [[ -z "${MLDSA65_SEED}" || -z "${MLDSA65_VERIFY}" ]]; then
        log_error "$(t ".${CUR_FILE}.mldsa.generate_fail")" >&2
        return 1
    fi

    # 更新脚本配置中的 ML-DSA-65 密钥
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq \
        --arg seed "${MLDSA65_SEED}" \
        --arg verify "${MLDSA65_VERIFY}" '
        .xray.mldsa65Enable = "y" |
        .xray.mldsa65Seed = $seed |
        .xray.mldsa65Verify = $verify
    ')"
    # 将更新后的脚本配置写入文件
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
    # Seed 是服务端私密材料，不打印到终端。
    log_info "$(t ".${CUR_FILE}.mldsa.generated")" >&2
}

function configured_mldsa65_enable() {
    local configured="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.mldsa65Enable // ""')"
    local existing_seed="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.mldsa65Seed // ""')"
    local existing_verify="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.mldsa65Verify // ""')"

    case "${configured,,}" in
    y | n)
        echo "${configured,,}"
        ;;
    *)
        if [[ -n "${existing_seed}" && -n "${existing_verify}" ]]; then
            echo 'y'
        else
            echo 'n'
        fi
        ;;
    esac
}

function handler_reality_key_config() {
    handler_x25519_config || return 1
    handler_mldsa65_config "$(configured_mldsa65_enable)" || return 1
}

# 防火墙放行规则的实现已全部收敛到 lib/firewall.sh（由 lib/common.sh 聚合引入）：
#   firewall_owned_open / firewall_owned_close / firewall_owned_restore_feature
#   firewall_rule_exists / firewall_rule_remove / firewall_rule_restore

function multi_upsert_route_rule() {
    local rule="$1"

    XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson new_rule "${rule}" '
        if any(.routing.rules[]?; .ruleTag == $new_rule.ruleTag) then
            .routing.rules |= map(if .ruleTag == $new_rule.ruleTag then $new_rule else . end)
        else
            (.routing.rules | map(.ruleTag) | index("private-ip")) as $private_index |
            if $private_index == null then
                .routing.rules += [$new_rule]
            else
                .routing.rules = (.routing.rules[:$private_index] + [$new_rule] + .routing.rules[$private_index:])
            end
        end
    ')" || return 1
}

function multi_add_optional_block_rules() {
    local XRAY_RULES_BT="$1"
    local XRAY_RULES_CN="$2"
    local XRAY_RULES_AD="$3"
    local new_rule

    if [[ "${XRAY_RULES_BT}" -eq 1 ]]; then
        new_rule="$(jq -n '{ruleTag:"bt",protocol:["bittorrent"],outboundTag:"block"}')" || return 1
        multi_upsert_route_rule "${new_rule}" || return 1
    fi
    if [[ "${XRAY_RULES_CN}" -eq 1 ]]; then
        new_rule="$(jq -n '{ruleTag:"cn-ip",ip:["geoip:cn"],outboundTag:"block"}')" || return 1
        multi_upsert_route_rule "${new_rule}" || return 1
    fi
    if [[ "${XRAY_RULES_AD}" -eq 1 ]]; then
        new_rule="$(jq -n '{ruleTag:"ad-domain",domain:["geosite:category-ads-all"],outboundTag:"block"}')" || return 1
        multi_upsert_route_rule "${new_rule}" || return 1
    fi
}

# current_node_tags 已下沉到 lib/protocols.sh（core/check.sh 等不加载 handler 的
# 进程也要用它判定 multi 节点集合）。

# 预检、放行、交接和回收共用同一份公网监听清单（feature、port、protocol）。
# 仅 SNI 直连站点的模板启用 QUIC，CDN 回源通过 Unix socket 转发。
function nginx_firewall_ports() {
    printf 'nginx\t80\ttcp\nnginx\t443\ttcp\n'
    if [[ "${1,,}" == sni ]]; then
        printf 'nginx\t443\tudp\n'
    fi
}

function public_firewall_ports() {
    local tag backend="${1:-}" nodes node_tag port feature transport transports
    tag="$(jq -r '.xray.tag // "" | ascii_downcase' <<<"${SCRIPT_CONFIG}")" || return 1
    [[ -n "${tag}" ]] || return 0
    [[ -n "${backend}" ]] || backend="$(get_cdn_backend)" || return 1
    if protocol_uses_nginx "${tag}" "${backend}"; then
        nginx_firewall_ports "${tag}"
    elif [[ "${tag}" == cdn ]]; then
        printf 'xray\t443\ttcp\n'
    else
        nodes="$(jq -r --arg tag "${tag}" '.xray |
            if $tag == "multi" then .nodes[]? else . end |
            [(.tag | ascii_downcase), .port] | @tsv' <<<"${SCRIPT_CONFIG}")" || return 1
        while IFS=$'\t' read -r node_tag port; do
            [[ -n "${node_tag}" ]] || continue
            feature=xray
            [[ "${tag}" != multi ]] || feature="node:${node_tag}"
            transports="$(protocol_firewall_transports "${node_tag}")" || return 1
            while IFS= read -r transport; do
                [[ -n "${transport}" ]] || continue
                printf '%s\t%s\t%s\n' "${feature}" "${port}" "${transport}"
            done <<<"${transports}"
        done <<<"${nodes}"
    fi
}

function validate_protocol_port_conflicts() {
    local listeners port transport
    listeners="$(public_firewall_ports "${1:-}")" || return 1
    while IFS=$'\t' read -r _ port transport; do
        [[ "${transport}" == tcp ]] || continue
        validate_feature_port_conflict "${port}" public || return 1
    done <<<"${listeners}"
}

function handler_public_firewall_ports() {
    local listeners feature port transport
    listeners="$(public_firewall_ports)" || return 1
    while IFS=$'\t' read -r feature port transport; do
        [[ -n "${feature}" ]] || continue
        firewall_owned_open "${feature}" "${port}" "${transport}" || return 1
    done <<<"${listeners}"
}

# mKCP always needs VLESS encryption. In multi mode vlessEncEnable controls
# only the other VLESS nodes. Never rotate keys during a routing/WARP rebuild.
function prepare_vless_keys() {
    local skip="$1" tag="$2" mandatory=n enabled dec enc
    if [[ "${tag,,}" == mkcp ]] || { [[ "${tag,,}" == multi ]] &&
        jq -e 'any(.xray.nodes[]; (.tag | ascii_downcase) == "mkcp")' <<<"${SCRIPT_CONFIG}" >/dev/null; }; then
        mandatory=y
    fi
    enabled="$(jq -r '.xray.vlessEncEnable // ""' <<<"${SCRIPT_CONFIG}")" || return 1
    if [[ "${mandatory}" != y && "${enabled}" != y ]]; then
        if [[ "${enabled}" == n && "${skip}" != 1 ]]; then
            SCRIPT_CONFIG="$(jq '.xray.vlessEncDecryption = "" | .xray.vlessEncEncryption = ""' <<<"${SCRIPT_CONFIG}")" || return 1
        fi
        return 0
    fi

    dec="$(jq -r '.xray.vlessEncDecryption // ""' <<<"${SCRIPT_CONFIG}")" || return 1
    enc="$(jq -r '.xray.vlessEncEncryption // ""' <<<"${SCRIPT_CONFIG}")" || return 1
    if [[ "${skip}" != 1 && -z "${dec}" && -z "${enc}" ]]; then
        generate_vless_key_pair || return 1
        dec="${CONFIG_DATA[vless_enc_decryption]:-}"
        enc="${CONFIG_DATA[vless_enc_encryption]:-}"
        SCRIPT_CONFIG="$(jq --arg dec "${dec}" --arg enc "${enc}" \
            '.xray.vlessEncDecryption = $dec | .xray.vlessEncEncryption = $enc' <<<"${SCRIPT_CONFIG}")" || return 1
    fi
    if [[ "${mandatory}" == y && ! ( "${_XRAY_RUNTIME_GUARD_DRY_RUN:-0}" == 1 && "${_XRAY_GENERATE_ONLY:-0}" == 1 ) ]] &&
        ! valid_vless_key_pair "${dec}" "${enc}"; then
        log_error "$(t ".handler.xdns.keys_required")" >&2
        return 1
    fi
    if [[ "${tag,,}" == mkcp ]]; then
        SCRIPT_CONFIG="$(jq '.xray.vlessEncEnable = "y"' <<<"${SCRIPT_CONFIG}")" || return 1
    fi
}

function append_warp_outbound() {
    local warp_host outbound
    if ! warp_host="$(obtain_warp_endpoint)" || [[ -z "${warp_host}" ]]; then
        log_error "$(t ".${CUR_FILE}.warp.unavailable")" >&2
        log_tip "$(t ".${CUR_FILE}.warp.repair_hint")" >&2
        return 1
    fi
    outbound="$(jq -cn --arg address "${warp_host}" \
        '{tag:"warp",protocol:"socks",settings:{servers:[{address:$address,port:40001}]}}')" || return 1
    outbound="$(render_managed_outbound "${outbound}")" || return 1
    XRAY_CONFIG="$(jq --argjson outbound "${outbound}" '.outbounds += [$outbound]' <<<"${XRAY_CONFIG}")" || return 1
}

function handler_multi_xray_config() {
    local nodes="$(echo "${SCRIPT_CONFIG}" | jq -c '.xray.nodes // []')"
    local node_count="$(echo "${nodes}" | jq 'length')"
    local PRIVATE_KEY="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.privateKey // ""')"
    local MLDSA65_SEED="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.mldsa65Seed // ""')"
    local XRAY_RULES_STATUS="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.rules.reset')"
    local XRAY_RULES_BT="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.rules.bt')"
    local XRAY_RULES_CN="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.rules.cn')"
    local XRAY_RULES_AD="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.rules.ad')"
    local XRAY_RULES XRAY_RUNTIME_RULES
    XRAY_RULES="$(echo "${SCRIPT_CONFIG}" | jq '.rules // []' | user_route_rules)" || return 1
    # reset 是一次性动作，且只认当前脚本版本写入的标志（见
    # xray_rules_reset_is_current）：本次重建丢弃已保存的用户规则，生成结束时把标志
    # 复位，否则「重置」会变成持久状态，之后每次重建（含 handler_routing 新增规则）
    # 都会再把用户规则抹掉一次。
    if [[ "${XRAY_RULES_STATUS}" -eq 1 ]] && xray_rules_reset_is_current; then
        XRAY_RULES='[]'
    fi
    local WARP_STATUS="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.warp')"
    # 运行时规则：WARP 未开启时只过滤 outboundTag=warp 的规则（持久化 .rules
    # 保留过滤前的完整用户规则，重新开启 WARP 后分流自动生效）。
    XRAY_RUNTIME_RULES="${XRAY_RULES}"
    if [[ "${WARP_STATUS:-0}" -ne 1 ]]; then
        XRAY_RUNTIME_RULES="$(printf '%s\n' "${XRAY_RULES}" | jq -c '[.[] | select((.outboundTag // "") != "warp")]')" || return 1
    fi
    local VLESS_ENC_DECRYPTION="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.vlessEncDecryption // ""')"
    local VLESS_ENC_ENABLE="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.vlessEncEnable // ""')"

    if [[ "${node_count}" -eq 0 ]]; then
        log_error "$(t ".${CUR_FILE}.multi.no_nodes")" >&2
        return 1
    fi

    XRAY_CONFIG="$(jq '.inbounds = [.inbounds[0]]' "${SCRIPT_XRAY_DIR}/XHTTP.json")" || return 1
    # 用户规则始终合并：重置只体现在上面的 XRAY_RULES='[]'（一次性）；
    # WARP 未开启时合并的是过滤掉 warp 规则的运行时副本。
    merge_user_route_rules "${XRAY_RUNTIME_RULES}" || return 1

    local used_listen_ports=("${XRAY_API_PORT}")
    local reserved_port=''
    if [[ "$(jq -r '(.xray.reverse // 0) | tonumber? // 0' <<<"${SCRIPT_CONFIG}")" -eq 1 ]]; then
        reserved_port="$(jq -r '.xray.reversePort // 8443' <<<"${SCRIPT_CONFIG}")"
        [[ -n "${reserved_port}" ]] && used_listen_ports+=("${reserved_port}")
    fi
    if [[ "$(jq -r '(.xray.lan.enabled // 0) | tonumber? // 0' <<<"${SCRIPT_CONFIG}")" -eq 1 ]]; then
        reserved_port="$(jq -r '.xray.lan.port // empty' <<<"${SCRIPT_CONFIG}")"
        [[ -n "${reserved_port}" ]] && used_listen_ports+=("${reserved_port}")
    fi
    if [[ "${WARP_STATUS:-0}" -eq 1 ]]; then
        used_listen_ports+=('40001')
    fi
    local i
    for ((i = 0; i < node_count; i++)); do
        local configured_port
        configured_port="$(echo "${nodes}" | jq -r --argjson i "${i}" '.[$i].port // empty')"
        [[ -n "${configured_port}" ]] && used_listen_ports+=("${configured_port}")
    done

    for ((i = 0; i < node_count; i++)); do
        local suffix="$((i + 1))"
        local node="$(echo "${nodes}" | jq -c --argjson i "${i}" '.[$i]')"
        local node_tag="$(echo "${node}" | jq -r '.tag')"
        local node_tag_lower="${node_tag,,}"
        local node_port="$(echo "${node}" | jq -r '.port')"
        local node_inbounds

        node_inbounds="$(jq '.inbounds[1:]' "${SCRIPT_XRAY_DIR}/${node_tag}.json")"
        node_inbounds="$(echo "${node_inbounds}" | jq --arg suffix "${suffix}" --argjson port "${node_port}" '
            map(.tag = (.tag + "-" + $suffix)) | .[0].port = $port
        ')"

        if [[ "${node_tag_lower}" != mkcp && -n "${VLESS_ENC_DECRYPTION}" && "${VLESS_ENC_ENABLE}" != n ]]; then
            node_inbounds="$(echo "${node_inbounds}" | jq --arg dec "${VLESS_ENC_DECRYPTION}" '
                map(
                    if .protocol? == "vless" and
                        (.settings.decryption? != null) and
                        ((.settings | has("fallbacks")) | not)
                    then .settings.decryption = $dec
                    else .
                    end
                )
            ')"
        fi

        case "${node_tag_lower}" in
        mkcp)
            local node_uuid="$(echo "${node}" | jq -r '.uuid')"
            local mkcp
            mkcp="$(mkcp_inbound_settings "${node}")" || return 1
            node_inbounds="$(jq --arg uuid "${node_uuid}" --argjson mkcp "${mkcp}" --arg dec "${VLESS_ENC_DECRYPTION}" '
                .[0].settings.clients[0].id = $uuid | .[0].settings.decryption = $dec | .[0] += $mkcp
            ' <<<"${node_inbounds}")" || return 1
            ;;
        vision)
            local node_uuid="$(echo "${node}" | jq -r '.uuid')"
            local node_target="$(echo "${node}" | jq -r '.target')"
            local server_names="$(echo "${node}" | jq -c '.serverNames // []')"
            local short_ids="$(echo "${node}" | jq -c '.shortIds // [""]')"
            local anti_port=$((XRAY_API_PORT + suffix))
            while port_in_list "${anti_port}" "${used_listen_ports[@]}"; do
                anti_port=$((anti_port + 1))
            done
            used_listen_ports+=("${anti_port}")
            node_inbounds="$(echo "${node_inbounds}" | jq \
                --arg uuid "${node_uuid}" \
                --arg target "${node_target}" \
                --argjson serverNames "${server_names}" \
                --arg privateKey "${PRIVATE_KEY}" \
                --argjson shortIds "${short_ids}" \
                --arg seed "${MLDSA65_SEED}" \
                --argjson antiPort "${anti_port}" '
                .[0].settings.clients[0].id = $uuid |
                .[0].streamSettings.realitySettings.dest = ("127.0.0.1:" + ($antiPort | tostring)) |
                .[0].streamSettings.realitySettings.serverNames = $serverNames |
                .[0].streamSettings.realitySettings.privateKey = $privateKey |
                .[0].streamSettings.realitySettings.shortIds = $shortIds |
                (if $seed != "" then .[0].streamSettings.realitySettings.mldsa65Seed = $seed else . end) |
                .[1].port = $antiPort |
                .[1].settings.address = $target
            ')"

            local anti_in_tag="$(echo "${node_inbounds}" | jq -r '.[1].tag')"
            local allow_rule block_rule
            allow_rule="$(jq -n --arg ruleTag "anti-steal-allow-${suffix}" --arg inboundTag "${anti_in_tag}" --argjson domains "${server_names}" '{ruleTag:$ruleTag,inboundTag:[$inboundTag],domain:$domains,outboundTag:"direct"}')" || return 1
            block_rule="$(jq -n --arg ruleTag "anti-steal-block-${suffix}" --arg inboundTag "${anti_in_tag}" '{ruleTag:$ruleTag,inboundTag:[$inboundTag],outboundTag:"block"}')" || return 1
            multi_upsert_route_rule "${allow_rule}" || return 1
            multi_upsert_route_rule "${block_rule}" || return 1
            ;;
        xhttp)
            local node_uuid="$(echo "${node}" | jq -r '.uuid')"
            local node_target="$(echo "${node}" | jq -r '.target')"
            local server_names="$(echo "${node}" | jq -c '.serverNames // []')"
            local short_ids="$(echo "${node}" | jq -c '.shortIds // [""]')"
            local xhttp_path="$(normalize_xhttp_path "$(echo "${node}" | jq -r '.path // ""')")"
            if [[ -z "${xhttp_path}" ]] || ! validate_xhttp_path "${xhttp_path}"; then
                log_error "$(t ".${CUR_FILE}.nginx.path_invalid")" >&2
                return 1
            fi
            nodes="$(echo "${nodes}" | jq --argjson i "${i}" --arg path "${xhttp_path}" '.[$i].path = $path')" || return 1
            local xhttp_mode="$(echo "${node}" | jq -r '.xhttpMode // "auto"')"
            node_inbounds="$(echo "${node_inbounds}" | jq \
                --arg uuid "${node_uuid}" \
                --arg target "${node_target}:443" \
                --argjson serverNames "${server_names}" \
                --arg privateKey "${PRIVATE_KEY}" \
                --argjson shortIds "${short_ids}" \
                --arg seed "${MLDSA65_SEED}" \
                --arg path "${xhttp_path}" \
                --arg mode "${xhttp_mode}" '
                .[0].settings.clients[0].id = $uuid |
                .[0].streamSettings.realitySettings.target = $target |
                .[0].streamSettings.realitySettings.serverNames = $serverNames |
                .[0].streamSettings.realitySettings.privateKey = $privateKey |
                .[0].streamSettings.realitySettings.shortIds = $shortIds |
                (if $seed != "" then .[0].streamSettings.realitySettings.mldsa65Seed = $seed else . end) |
                .[0].streamSettings.xhttpSettings.path = $path |
                .[0].streamSettings.xhttpSettings.mode = $mode
            ')"
            ;;
        trojan)
            local trojan_password="$(echo "${node}" | jq -r '.trojan')"
            local node_target="$(echo "${node}" | jq -r '.target')"
            local server_names="$(echo "${node}" | jq -c '.serverNames // []')"
            local short_ids="$(echo "${node}" | jq -c '.shortIds // [""]')"
            local xhttp_path="$(normalize_xhttp_path "$(echo "${node}" | jq -r '.path // ""')")"
            if [[ -z "${xhttp_path}" ]] || ! validate_xhttp_path "${xhttp_path}"; then
                log_error "$(t ".${CUR_FILE}.nginx.path_invalid")" >&2
                return 1
            fi
            nodes="$(echo "${nodes}" | jq --argjson i "${i}" --arg path "${xhttp_path}" '.[$i].path = $path')" || return 1
            local xhttp_mode="$(echo "${node}" | jq -r '.xhttpMode // "auto"')"
            node_inbounds="$(echo "${node_inbounds}" | jq \
                --arg password "${trojan_password}" \
                --arg target "${node_target}:443" \
                --argjson serverNames "${server_names}" \
                --arg privateKey "${PRIVATE_KEY}" \
                --argjson shortIds "${short_ids}" \
                --arg seed "${MLDSA65_SEED}" \
                --arg path "${xhttp_path}" \
                --arg mode "${xhttp_mode}" '
                .[0].settings.clients[0].password = $password |
                .[0].streamSettings.realitySettings.target = $target |
                .[0].streamSettings.realitySettings.serverNames = $serverNames |
                .[0].streamSettings.realitySettings.privateKey = $privateKey |
                .[0].streamSettings.realitySettings.shortIds = $shortIds |
                (if $seed != "" then .[0].streamSettings.realitySettings.mldsa65Seed = $seed else . end) |
                .[0].streamSettings.xhttpSettings.path = $path |
                .[0].streamSettings.xhttpSettings.mode = $mode
            ')"
            ;;
        fallback)
            local node_uuid="$(echo "${node}" | jq -r '.uuid')"
            local fallback_uuid="$(echo "${node}" | jq -r '.fallback')"
            local node_target="$(echo "${node}" | jq -r '.target')"
            local server_names="$(echo "${node}" | jq -c '.serverNames // []')"
            local short_ids="$(echo "${node}" | jq -c '.shortIds // [""]')"
            local xhttp_path="$(normalize_xhttp_path "$(echo "${node}" | jq -r '.path // ""')")"
            if [[ -z "${xhttp_path}" ]] || ! validate_xhttp_path "${xhttp_path}"; then
                log_error "$(t ".${CUR_FILE}.nginx.path_invalid")" >&2
                return 1
            fi
            nodes="$(echo "${nodes}" | jq --argjson i "${i}" --arg path "${xhttp_path}" '.[$i].path = $path')" || return 1
            local xhttp_mode="$(echo "${node}" | jq -r '.xhttpMode // "auto"')"
            local uds_name="@uds2xhttp-${suffix}.sock"
            node_inbounds="$(echo "${node_inbounds}" | jq \
                --arg uuid "${node_uuid}" \
                --arg fallback "${fallback_uuid}" \
                --arg target "${node_target}:443" \
                --argjson serverNames "${server_names}" \
                --arg privateKey "${PRIVATE_KEY}" \
                --argjson shortIds "${short_ids}" \
                --arg seed "${MLDSA65_SEED}" \
                --arg path "${xhttp_path}" \
                --arg mode "${xhttp_mode}" \
                --arg uds "${uds_name}" '
                .[0].settings.clients[0].id = $uuid |
                .[0].settings.fallbacks[0].dest = $uds |
                .[0].streamSettings.realitySettings.target = $target |
                .[0].streamSettings.realitySettings.serverNames = $serverNames |
                .[0].streamSettings.realitySettings.privateKey = $privateKey |
                .[0].streamSettings.realitySettings.shortIds = $shortIds |
                (if $seed != "" then .[0].streamSettings.realitySettings.mldsa65Seed = $seed else . end) |
                .[1].settings.clients[0].id = $fallback |
                .[1].listen = $uds |
                .[1].streamSettings.xhttpSettings.path = $path |
                .[1].streamSettings.xhttpSettings.mode = $mode
            ')"
            ;;
        hy2)
            local hy2_auth="$(echo "${node}" | jq -r '.hy2auth')"
            local hy2_cert_dir=''
            hy2_cert_dir="$(get_hy2_cert_dir \
                "$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertDomain // ""')" \
                "$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertSource // ""')")" ||
                return 1
            local HY2_FULLCHAIN="${hy2_cert_dir}/fullchain.pem"
            local HY2_PRIVKEY="${hy2_cert_dir}/privkey.pem"
            node_inbounds="$(echo "${node_inbounds}" | jq --arg auth "${hy2_auth}" --arg cert "${HY2_FULLCHAIN}" --arg key "${HY2_PRIVKEY}" '
                if (.[0].settings.clients? | type) == "array" then .[0].settings.clients[0].auth = $auth
                elif (.[0].settings.users? | type) == "array" then .[0].settings.users[0].auth = $auth
                else .[0].settings.clients = [{auth:$auth,level:0,email:"hy2@xray.hysteria"}] end |
                .[0].streamSettings.hysteriaSettings.auth = $auth |
                .[0].streamSettings.tlsSettings.certificates[0].certificateFile = $cert |
                .[0].streamSettings.tlsSettings.certificates[0].keyFile = $key
            ')"
            ;;
        ss2022)
            local ss2022_key="$(echo "${node}" | jq -r '.ss2022Key')"
            node_inbounds="$(echo "${node_inbounds}" | jq --arg key "${ss2022_key}" '.[0].settings.password = $key')"
            ;;
        esac

        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson node_inbounds "${node_inbounds}" '.inbounds += $node_inbounds')"
    done

    # 可选默认拦截规则只由各自的开关决定，与「本次是否重置」无关：
    # 之前把它们绑在 reset=1 上，用户选择保留规则时就永远加不上这些默认规则。
    multi_add_optional_block_rules "${XRAY_RULES_BT}" "${XRAY_RULES_CN}" "${XRAY_RULES_AD}" || return 1

    if [[ "${WARP_STATUS:-0}" -eq 1 ]]; then
        append_warp_outbound || return 1
    fi

    local reverse_status=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reverse // 0')
    if [[ "${reverse_status}" -eq 1 ]]; then
        handler_reverse_config || return 1
    fi
    handler_apply_lan_config || return 1
    handler_apply_relay_config || return 1
    local public_listen
    public_listen="$(xray_public_listen_address)"
    XRAY_CONFIG="$(jq --arg listen "${public_listen}" \
        '.inbounds |= map(if .listen? == "0.0.0.0" then .listen = $listen else . end)' \
        <<<"${XRAY_CONFIG}")" || return 1
    relay_validate_runtime_references "${XRAY_CONFIG}" || return 1
    if [[ "${WARP_STATUS:-0}" -eq 1 && "${_XRAY_RUNTIME_GUARD_DRY_RUN:-0}" != 1 ]]; then
        validate_warp_listeners "${XRAY_CONFIG}" || return 1
    fi

    # 持久化过滤前的用户规则：WARP 未开启时运行时被过滤的 warp 规则必须保留，
    # 模板和功能派生规则在每次构建时重建。
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --argjson nodes "${nodes}" --argjson rules "${XRAY_RULES}" '.xray.nodes = $nodes | .rules = $rules | .xray.rules.reset = 0 | .xray.rules.resetBy = ""')" || return 1
    [[ "${_XRAY_GENERATE_ONLY:-0}" != 1 ]] || return 0
    runtime_guard_record_candidate || return 1
    commit_xray_and_script_config "${XRAY_CONFIG}" "${SCRIPT_CONFIG}" || return 1
    handler_public_firewall_ports || return 1

    handler_lan_open_firewall || return 1
    if [[ "${reverse_status}" -eq 1 ]]; then
        local reverse_port=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reversePort // 8443')
        firewall_owned_open 'reverse' "${reverse_port}" tcp || return 1
    fi
}

# =============================================================================
# 函数名称: handler_xray_config
# 功能描述: 处理并更新 Xray 核心配置文件 (/usr/local/etc/xray/config.json)。
#           1. 打印配置更新提示。
#           2. 从脚本配置中读取各项参数。
#           3. 加载对应配置标签的模板文件。
#           4. 根据配置标签和参数替换模板中的占位符。
#           5. 处理路由规则 (始终合并已保存的用户规则；.xray.rules.reset 只在本次
#              生成时丢弃它们，生成结束即复位；bt/cn/ad 默认规则由各自开关决定)。
#           6. 将更新后的配置写回 XRAY_CONFIG_PATH 和 SCRIPT_CONFIG_PATH 文件。
# 参数: 无
# 返回值: 无 (直接修改 XRAY_CONFIG 全局变量和 XRAY_CONFIG_PATH/SCRIPT_CONFIG_PATH 文件)
# =============================================================================
function handler_xray_config() {
    local skip_vlessenc="${1:-0}"
    if [[ "${_XRAY_RUNTIME_GUARD_DRY_RUN:-0}" != 1 ]]; then
        runtime_guard_preflight || return 1
        log_config "$(t ".${CUR_FILE}.xray.config_update")" >&2
    fi
    normalize_and_validate_xray_state || return 1
    normalize_and_validate_relay_state || return 1
    if [[ "${_XRAY_RUNTIME_GUARD_DRY_RUN:-0}" != 1 ]]; then
        validate_protocol_port_conflicts || return 1
    fi
    if [[ "$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.rules.reset')" == 1 ]] && xray_rules_reset_is_current; then
        SCRIPT_CONFIG="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq '.xray.relay.mode = "off" | .xray.relay.active = null | .xray.relay.domains = []')" || return 1
    fi
    # 从脚本配置中读取各项参数
    local CONFIG_TAG="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag')"                # 获取配置标签
    local XRAY_PORT="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.port')"                 # 获取端口
    local XRAY_UUID="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.uuid // ""')"          # 获取 UUID
    local HY2_AUTH="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2auth // ""')"        # 获取 HY2 auth
    local FALLBACK_UUID="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.fallback // ""')"  # 获取 Fallback UUID
    local TROJAN_PASSWORD="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.trojan // ""')" # 获取 Trojan 密码
    local TARGET_DOMAIN="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.target // ""')"    # 获取目标域名
    local SERVER_NAMES="$(echo "${SCRIPT_CONFIG}" | jq -c '.xray.serverNames // []')" # 获取服务器名称
    local PRIVATE_KEY="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.privateKey // ""')"  # 获取私钥
    local SHORT_IDS="$(echo "${SCRIPT_CONFIG}" | jq -c '.xray.shortIds // []')"       # 获取 Short IDs
    local MLDSA65_SEED="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.mldsa65Seed // ""')" # 获取 ML-DSA-65 Seed
    local XHTTP_PATH="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.path // ""')"         # 获取路径
    local XHTTP_MODE="$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.xhttpMode // "") | if . == "" then "auto" else . end')"
    local XRAY_RULES_STATUS="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.rules.reset')" # 获取规则状态
    local XRAY_RULES_BT="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.rules.bt')"        # 获取 bt 规则状态
    local XRAY_RULES_CN="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.rules.cn')"        # 获取 cn 规则状态
    local XRAY_RULES_AD="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.rules.ad')"        # 获取 ad 规则状态
    local XRAY_RULES XRAY_RUNTIME_RULES
    XRAY_RULES="$(echo "${SCRIPT_CONFIG}" | jq '.rules // []' | user_route_rules)" || return 1
    # reset 是一次性动作，且只认当前脚本版本写入的标志（见
    # xray_rules_reset_is_current）：本次重建丢弃已保存的用户规则，生成结束时把标志复位。
    if [[ "${XRAY_RULES_STATUS}" -eq 1 ]] && xray_rules_reset_is_current; then
        XRAY_RULES='[]'
    fi
    local WARP_STATUS="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.warp')"              # 获取 WARP 状态
    # 运行时规则：WARP 未开启时只过滤 outboundTag=warp 的规则（持久化 .rules
    # 保留过滤前的完整用户规则，重新开启 WARP 后分流自动生效）。
    XRAY_RUNTIME_RULES="${XRAY_RULES}"
    if [[ "${WARP_STATUS:-0}" -ne 1 ]]; then
        XRAY_RUNTIME_RULES="$(printf '%s\n' "${XRAY_RULES}" | jq -c '[.[] | select((.outboundTag // "") != "warp")]')" || return 1
    fi
    if [[ "${CONFIG_TAG,,}" == mkcp || "${CONFIG_TAG,,}" == multi ]]; then
        local interactive=n
        [[ "${skip_vlessenc}" == 1 ]] || interactive=y
        prepare_xdns_runtime "${interactive}" || return 1
    fi
    if protocol_uses_vless_enc "${CONFIG_TAG}" || protocol_is_multi_config "${CONFIG_TAG}"; then
        prepare_vless_keys "${skip_vlessenc}" "${CONFIG_TAG}" || return 1
    fi
    local VLESS_ENC_DECRYPTION="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.vlessEncDecryption // ""')"
    local CDN_BACKEND="$(get_cdn_backend)"
    if [[ "${CONFIG_TAG,,}" == 'cdn' ]]; then
        validate_cdn_split_domains || return 1
    fi
    if protocol_is_multi_config "${CONFIG_TAG}"; then
        handler_multi_xray_config
        return $?
    fi
    if protocol_uses_xhttp "${CONFIG_TAG}"; then
        XHTTP_PATH="$(normalize_xhttp_path "${XHTTP_PATH}")"
        if [[ -z "${XHTTP_PATH}" ]] || ! validate_xhttp_path "${XHTTP_PATH}" ||
            { protocol_uses_nginx "${CONFIG_TAG}" "${CDN_BACKEND}" && ! validate_nginx_xhttp_path "${XHTTP_PATH}"; }; then
            log_error "$(t ".${CUR_FILE}.nginx.path_invalid")" >&2
            return 1
        fi
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg path "${XHTTP_PATH}" '.xray.path = $path')"
    fi
    # 加载对应配置标签的 Xray 配置模板
    XRAY_CONFIG="$(jq '.' "${SCRIPT_XRAY_DIR}/${CONFIG_TAG}.json")" || return 1
    # 用户规则始终合并：重置只体现在上面的 XRAY_RULES='[]'（一次性）；
    # WARP 未开启时合并的是过滤掉 warp 规则的运行时副本。
    merge_user_route_rules "${XRAY_RUNTIME_RULES}" || return 1
    if [[ "${CONFIG_TAG,,}" == 'cdn' && "${CDN_BACKEND}" == 'xray' ]]; then
        local CDN_DOMAIN="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdn // ""')"
        local CDN_DOWN_DOMAIN="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')"
        local CDN_CERT_SOURCE="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertSource // ""')"
        local cdn_cert_dir=''
        cdn_cert_dir="$(get_cdn_direct_cert_dir "${CDN_DOMAIN}" "${CDN_CERT_SOURCE}")" ||
            return 1
        local CDN_FULLCHAIN="${cdn_cert_dir}/fullchain.pem"
        local CDN_PRIVKEY="${cdn_cert_dir}/privkey.pem"

        if ! validate_cdn_direct_certificate "${CDN_FULLCHAIN}" "${CDN_PRIVKEY}" "${CDN_DOMAIN}"; then
            log_error "$(t ".${CUR_FILE}.cdn_direct.cert_invalid")" >&2
            return 1
        fi

        XRAY_PORT=443
        local certificates_json=''
        certificates_json="$(jq -n \
            --arg cert "${CDN_FULLCHAIN}" \
            --arg key "${CDN_PRIVKEY}" \
            '[{certificateFile: $cert, keyFile: $key}]')" || return 1
        if [[ -n "${CDN_DOWN_DOMAIN}" ]]; then
            local CDN_DOWN_SOURCE='' cdn_down_cert_dir=''
            CDN_DOWN_SOURCE="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnDownCertSource // ""')" || return 1
            cdn_down_cert_dir="$(get_cdn_direct_cert_dir "${CDN_DOWN_DOMAIN}" "${CDN_DOWN_SOURCE}")" || return 1
            local CDN_DOWN_FULLCHAIN="${cdn_down_cert_dir}/fullchain.pem"
            local CDN_DOWN_PRIVKEY="${cdn_down_cert_dir}/privkey.pem"
            if ! validate_cdn_direct_certificate "${CDN_DOWN_FULLCHAIN}" "${CDN_DOWN_PRIVKEY}" "${CDN_DOWN_DOMAIN}"; then
                log_error "$(t ".${CUR_FILE}.cdn_split.cert_invalid")" >&2
                return 1
            fi
            certificates_json="$(echo "${certificates_json}" | jq \
                --arg cert "${CDN_DOWN_FULLCHAIN}" \
                --arg key "${CDN_DOWN_PRIVKEY}" \
                '. + [{certificateFile: $cert, keyFile: $key}]')" || return 1
        fi
        local cdn_listen=''
        cdn_listen="$(xray_public_listen_address)"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq \
            --arg listen "${cdn_listen}" \
            --argjson certificates "${certificates_json}" '
            .inbounds[1].listen = $listen |
            .inbounds[1].port = 443 |
            .inbounds[1].streamSettings.security = "tls" |
            .inbounds[1].streamSettings.sockopt = (
                (.inbounds[1].streamSettings.sockopt // {}) +
                {trustedXForwardedFor: ["X-Forwarded-For"]}
            ) |
            .inbounds[1].streamSettings.tlsSettings = {
                minVersion: "1.2",
                alpn: ["h2", "http/1.1"],
                certificates: $certificates
            }
        ')"
    fi
    if protocol_reads_public_port "${CONFIG_TAG}"; then
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson port "${XRAY_PORT}" '.inbounds[1].port = $port')"
    fi
    # 若启用了 VLESS enc，将 decryption 写入 VLESS inbounds
    if [[ "${CONFIG_TAG,,}" != mkcp && -n "${VLESS_ENC_DECRYPTION}" ]]; then
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg dec "${VLESS_ENC_DECRYPTION}" '
            .inbounds |= map(
                if .protocol? == "vless" and
                    (.settings.decryption? != null) and
                    ((.settings | has("fallbacks")) | not)
                then .settings.decryption = $dec
                else . end
            )
        ')"
    fi
    # 根据配置标签更新特定字段 (第一部分)
    case "${CONFIG_TAG,,}" in
    mkcp | vision | xhttp | fallback | sni | cdn)
        # 更新客户端 UUID
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg uuid "${XRAY_UUID}" '.inbounds[1].settings.clients[0].id = $uuid')"
        ;;
    trojan)
        # 更新 Trojan 客户端密码
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg password "${TROJAN_PASSWORD}" '.inbounds[1].settings.clients[0].password = $password')"
        ;;
    ss2022)
        # 更新 SS2022 pre-shared key (从 SCRIPT_CONFIG 中获取)
        local SS2022_KEY="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.ss2022Key')"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg key "${SS2022_KEY}" '.inbounds[1].settings.password = $key')"
        ;;
    hy2)
        # Xray 同时兼容 users/clients；模板按随附文档使用 clients。
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg auth "${HY2_AUTH}" '
            if (.inbounds[1].settings.clients? | type) == "array" then
                .inbounds[1].settings.clients[0].auth = $auth
            elif (.inbounds[1].settings.users? | type) == "array" then
                .inbounds[1].settings.users[0].auth = $auth
            else
                .inbounds[1].settings.clients = [{auth:$auth,level:0,email:"hy2@xray.hysteria"}]
            end |
            .inbounds[1].streamSettings.hysteriaSettings.auth = $auth
        ')"
        # 始终使用安全、拥有正确权限的证书路径进行配置，避免权限问题
        local hy2_cert_dir=''
        hy2_cert_dir="$(get_hy2_cert_dir \
            "$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertDomain // ""')" \
            "$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertSource // ""')")" ||
            return 1
        local HY2_FULLCHAIN="${hy2_cert_dir}/fullchain.pem"
        local HY2_PRIVKEY="${hy2_cert_dir}/privkey.pem"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq \
            --arg cert "${HY2_FULLCHAIN}" \
            --arg key "${HY2_PRIVKEY}" '
            .inbounds[1].streamSettings.tlsSettings.certificates[0].certificateFile = $cert |
            .inbounds[1].streamSettings.tlsSettings.certificates[0].keyFile = $key
        ')"
        ;;
    esac
    # 根据配置标签更新特定字段 (第二部分)
    case "${CONFIG_TAG,,}" in
    mkcp)
        local mkcp
        mkcp="$(mkcp_inbound_settings "$(jq -c '.xray' <<<"${SCRIPT_CONFIG}")")" || return 1
        XRAY_CONFIG="$(jq --argjson mkcp "${mkcp}" --arg dec "${VLESS_ENC_DECRYPTION}" '
            .inbounds[1].settings.decryption = $dec | .inbounds[1] += $mkcp
        ' <<<"${XRAY_CONFIG}")" || return 1
        ;;
    vision)
        # 更新 Reality 服务器名称、私钥和 Short IDs
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson serverNames "${SERVER_NAMES}" '.inbounds[1].streamSettings.realitySettings.serverNames = $serverNames')"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg privateKey "${PRIVATE_KEY}" '.inbounds[1].streamSettings.realitySettings.privateKey = $privateKey')"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson shortIds "${SHORT_IDS}" '.inbounds[1].streamSettings.realitySettings.shortIds = $shortIds')"
        # 写入 ML-DSA-65 Seed（如果已生成）
        if [[ -n "${MLDSA65_SEED}" ]]; then
            XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg seed "${MLDSA65_SEED}" '.inbounds[1].streamSettings.realitySettings.mldsa65Seed = $seed')"
        fi
        ;;
    xhttp | trojan | fallback | sni)
        # 如果不是 sni 配置，更新 Reality 目标
        if [[ "${CONFIG_TAG,,}" != 'sni' ]]; then
            XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg target "${TARGET_DOMAIN}:443" '.inbounds[1].streamSettings.realitySettings.target = $target')"
        fi
        # 更新 Reality 服务器名称、私钥和 Short IDs
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson serverNames "${SERVER_NAMES}" '.inbounds[1].streamSettings.realitySettings.serverNames = $serverNames')"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg privateKey "${PRIVATE_KEY}" '.inbounds[1].streamSettings.realitySettings.privateKey = $privateKey')"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson shortIds "${SHORT_IDS}" '.inbounds[1].streamSettings.realitySettings.shortIds = $shortIds')"
        # 写入 ML-DSA-65 Seed（如果已生成）
        if [[ -n "${MLDSA65_SEED}" ]]; then
            XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg seed "${MLDSA65_SEED}" '.inbounds[1].streamSettings.realitySettings.mldsa65Seed = $seed')"
        fi
        ;;
    esac
    # 根据配置标签更新特定字段 (第三部分)
    case "${CONFIG_TAG,,}" in
    xhttp | trojan | cdn)
        # 更新 XHTTP 路径
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg path "${XHTTP_PATH}" '.inbounds[1].streamSettings.xhttpSettings.path = $path')"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg mode "${XHTTP_MODE}" '.inbounds[1].streamSettings.xhttpSettings.mode = $mode')"
        ;;
    fallback | sni)
        # 更新 Fallback 客户端 UUID 和 XHTTP 路径
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg uuid "${FALLBACK_UUID}" '.inbounds[2].settings.clients[0].id = $uuid')"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg path "${XHTTP_PATH}" '.inbounds[2].streamSettings.xhttpSettings.path = $path')"
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg mode "${XHTTP_MODE}" '.inbounds[2].streamSettings.xhttpSettings.mode = $mode')"
        ;;
    esac
    # 处理可选默认规则：只由各自开关决定，与「本次是否重置」无关。
    # 用户规则已在模板规则之上合并（add_rule 对同 tag 规则做并集，重复调用幂等）。
    if [[ "${XRAY_RULES_BT}" -eq 1 ]]; then
        add_rule "bt" "protocol" "bittorrent" "block" 1 || return 1
    fi
    if [[ "${XRAY_RULES_CN}" -eq 1 ]]; then
        add_rule "cn-ip" "ip" "geoip:cn" "block" "after" "private-ip" || return 1
    fi
    if [[ "${XRAY_RULES_AD}" -eq 1 ]]; then
        add_rule "ad-domain" "domain" "geosite:category-ads-all" "block" || return 1
    fi
    # Vision 防偷模式：在路由规则替换之后更新 anti-steal 相关配置
    # 确保 anti-steal-allow 的域名始终与当前 target/serverNames 一致
    if [[ "${CONFIG_TAG,,}" == 'vision' ]]; then
        local anti_port=4431
        local -a reserved_anti_ports=("${XRAY_PORT}" "${XRAY_API_PORT}")
        local reserved_port=''
        if [[ "$(jq -r '(.xray.reverse // 0) | tonumber? // 0' <<<"${SCRIPT_CONFIG}")" -eq 1 ]]; then
            reserved_port="$(jq -r '.xray.reversePort // 8443' <<<"${SCRIPT_CONFIG}")"
            [[ -n "${reserved_port}" ]] && reserved_anti_ports+=("${reserved_port}")
        fi
        if [[ "$(jq -r '(.xray.lan.enabled // 0) | tonumber? // 0' <<<"${SCRIPT_CONFIG}")" -eq 1 ]]; then
            reserved_port="$(jq -r '.xray.lan.port // empty' <<<"${SCRIPT_CONFIG}")"
            [[ -n "${reserved_port}" ]] && reserved_anti_ports+=("${reserved_port}")
        fi
        if [[ "${WARP_STATUS:-0}" -eq 1 ]]; then
            reserved_anti_ports+=('40001')
        fi
        while port_in_list "${anti_port}" "${reserved_anti_ports[@]}"; do
            anti_port=$((anti_port + 1))
        done
        # 更新 anti-steal-in dokodemo-door 的目标地址（仅当 4431 冲突时改用相邻空闲端口）
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg addr "${TARGET_DOMAIN}" --argjson antiPort "${anti_port}" '
            (.inbounds[] | select(.tag == "anti-steal-in")).settings.address = $addr |
            if $antiPort != 4431 then
                (.inbounds[] | select(.tag == "anti-steal-in")).port = $antiPort |
                (.inbounds[] | select(.tag == "VLESS-Vision-REALITY")).streamSettings.realitySettings.dest = ("127.0.0.1:" + ($antiPort | tostring))
            else . end
        ')"
        # 更新 anti-steal-allow 路由规则的域名列表（与 serverNames 保持一致）
        XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson domains "${SERVER_NAMES}" '
            (.routing.rules[] | select(.ruleTag == "anti-steal-allow")).domain = $domains
        ')"
    fi
    # 处理 WARP 状态
    if [[ "${WARP_STATUS:-0}" -eq 1 ]]; then
        append_warp_outbound || return 1
    fi
    # 应用反向代理配置
    local reverse_status=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reverse // 0')
    if [[ "${reverse_status}" -eq 1 ]]; then
        handler_reverse_config || return 1
    fi
    handler_apply_lan_config || return 1
    handler_apply_relay_config || return 1
    local public_listen
    public_listen="$(xray_public_listen_address)"
    XRAY_CONFIG="$(jq --arg listen "${public_listen}" \
        '.inbounds |= map(if .listen? == "0.0.0.0" then .listen = $listen else . end)' \
        <<<"${XRAY_CONFIG}")" || return 1
    relay_validate_runtime_references "${XRAY_CONFIG}" || return 1
    if [[ "${WARP_STATUS:-0}" -eq 1 && "${_XRAY_RUNTIME_GUARD_DRY_RUN:-0}" != 1 ]]; then
        validate_warp_listeners "${XRAY_CONFIG}" || return 1
    fi

    # 持久化过滤前的用户规则：WARP 未开启时运行时被过滤的 warp 规则必须保留，
    # 模板和功能派生规则在每次构建时重建。
    # reset 在本次生成后复位：它描述的是「这一次要不要丢弃旧规则」，不是长期状态。
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --argjson rules "${XRAY_RULES}" '.rules = $rules | .xray.rules.reset = 0 | .xray.rules.resetBy = ""')" || return 1
    [[ "${_XRAY_GENERATE_ONLY:-0}" != 1 ]] || return 0
    runtime_guard_record_candidate || return 1
    commit_xray_and_script_config "${XRAY_CONFIG}" "${SCRIPT_CONFIG}" || return 1

    # 此处只补建/接管入口，旧端口等切换成功后再统一回收。
    handler_public_firewall_ports || return 1
    handler_lan_open_firewall || return 1

    # 反向代理端口放在最后处理，确保其成功后没有其他可失败的防火墙步骤。
    if [[ "${reverse_status}" -eq 1 ]]; then
        local reverse_port=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reversePort // 8443')
        firewall_owned_open 'reverse' "${reverse_port}" tcp || return 1
    fi
}

# =============================================================================
# 为支持可选加密的协议记录选择。mKCP 单独强制生成密钥。
# =============================================================================
function run_vlessenc_choice() {
    local eof_default="${1:-}"
    local vless_enc_reply='' parsed=''
    while true; do
        log_config_prompt "$(t ".${CUR_FILE}.vless_enc.prompt")"
        if ! IFS= read -r vless_enc_reply && [[ -z "${vless_enc_reply}" ]]; then
            printf '\n' >&2
            [[ -n "${eof_default}" ]] || return 1
            vless_enc_reply="${eof_default}"
        fi
        if parsed="$(parse_yes_no "${vless_enc_reply}" n)"; then
            CONFIG_DATA['vless_enc_enable']="${parsed}"
            return 0
        fi
        log_tip "$(t '.read.yes_no_invalid')" >&2
    done
}

function run_mldsa65_choice() {
    local eof_default="${1:-}"
    local mldsa65_reply='' parsed=''
    while true; do
        log_config_prompt "$(t ".${CUR_FILE}.mldsa.prompt")"
        if ! IFS= read -r mldsa65_reply && [[ -z "${mldsa65_reply}" ]]; then
            printf '\n' >&2
            [[ -n "${eof_default}" ]] || return 1
            mldsa65_reply="${eof_default}"
        fi
        if parsed="$(parse_yes_no "${mldsa65_reply}" n)"; then
            CONFIG_DATA['mldsa65_enable']="${parsed}"
            return 0
        fi
        log_tip "$(t '.read.yes_no_invalid')" >&2
    done
}

function run_github_proxy_choice() {
    local eof_default="${1:-}"
    local github_proxy_reply='' parsed=''
    while true; do
        log_config_prompt "$(t ".${CUR_FILE}.gh_proxy.prompt")"
        if ! IFS= read -r github_proxy_reply && [[ -z "${github_proxy_reply}" ]]; then
            printf '\n' >&2
            [[ -n "${eof_default}" ]] || return 1
            github_proxy_reply="${eof_default}"
        fi
        if parsed="$(parse_yes_no "${github_proxy_reply}" n)"; then
            CONFIG_DATA['github_proxy']="${parsed}"
            return 0
        fi
        log_tip "$(t '.read.yes_no_invalid')" >&2
    done
}

function generate_vless_key_pair() {
    local binary="${XRAY_BIN_PATH}" vlessenc_output decryption encryption
    if [[ ! -x "${binary}" && -z "${XRAY_BIN_PATH_OVERRIDE:-}" ]]; then
        binary=xray
    fi
    log_config "$(t ".${CUR_FILE}.vless_enc.running")" >&2
    if ! vlessenc_output="$("${binary}" vlessenc <<<2 2>/dev/null)"; then
        log_error "$(t ".${CUR_FILE}.vless_enc.fail")" >&2
        return 1
    fi
    # The CLI prints *two* pairs. Read the final adjacent pair, never mix a
    # truncated ML-KEM result with the earlier X25519 key.
    local -a fields=()
    mapfile -t fields < <(sed -nE 's/^[[:space:]]*"(decryption|encryption)"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1=\2/p' <<<"${vlessenc_output}" | tail -2)
    [[ "${#fields[@]}" == 2 ]] || {
        log_error "$(t ".${CUR_FILE}.vless_enc.parse_fail")" >&2
        return 1
    }
    decryption="${fields[0]#decryption=}"
    encryption="${fields[1]#encryption=}"
    # Newly generated pairs must use the ML-KEM-768 authentication choice.
    local secret="${decryption##*.}"
    if [[ "${#secret}" != 86 ]] || ! valid_vless_key_pair "${decryption}" "${encryption}"; then
        log_error "$(t ".${CUR_FILE}.vless_enc.parse_fail")" >&2
        return 1
    fi
    CONFIG_DATA['vless_enc_decryption']="${decryption}"
    CONFIG_DATA['vless_enc_encryption']="${encryption}"
}

# =============================================================================
# 函数名称: handler_read_xray_config
# 功能描述: 读取 Xray 配置所需的用户输入。
#           1. 验证配置标签的有效性。
#           2. 根据脚本配置决定是否需要读取规则相关输入。
#           3. 根据配置标签读取对应的各项配置参数。
#           4. 在同一输入阶段收集 VLESS enc 与 ML-DSA-65 启用选项。
# 参数:
#   $1: CONFIG_TAG - 配置标签 (例如 Vision, XHTTP, SNI 等)
# 返回值: 无 (直接修改 CONFIG_DATA 全局关联数组)
# 退出码: 如果配置标签无效，则退出脚本 (exit 1)
# =============================================================================
function handler_read_xray_config() {
    local CONFIG_TAG="${1}" # 获取配置标签
    # 验证配置标签的有效性，无效则退出
    if ! exec_check '--tag' "${CONFIG_TAG}"; then
        exit 1
    fi
    # 将配置标签存储到 CONFIG_DATA
    CONFIG_DATA['tag']="${CONFIG_TAG}"
    if has_custom_user_rules; then
        exec_read 'rules' || return 1
    else
        CONFIG_DATA['rules']='N'
    fi
    exec_read 'block-bt' || return 1
    exec_read 'block-cn' || return 1
    exec_read 'block-ad' || return 1
    if [[ "${CONFIG_TAG,,}" == mkcp ]]; then
        read_mkcp_transport || return 1
    fi
    # SNI/CDN 对外固定由 Nginx 监听 443，询问端口只会产生一个不会生效的值。
    if protocol_reads_public_port "${CONFIG_TAG}" && [[ -z "${CONFIG_DATA[xdns]:-}" ]]; then
        exec_read 'port' || return 1
    fi
    # 协议专属字段：清单与顺序来自 lib/protocols.sh 的 PROTOCOL_FIELDS，
    # 与 multi 节点读取共用同一份定义（未登记的协议跳过，由 exec_check --tag 兜底）。
    local config_fields field
    local -a field_list=()
    config_fields="$(protocol_fields "${CONFIG_TAG}")" || config_fields=''
    [[ -z "${CONFIG_DATA[xdns]:-}" ]] || config_fields=''
    # Keep stdin available for each nested prompt; see the corresponding
    # multi-node reader above for why this is an array loop rather than a
    # here-string-fed while loop.
    mapfile -t field_list <<<"${config_fields}"
    for field in "${field_list[@]}"; do
        [[ -n "${field}" ]] || continue
        exec_read "${field}" || return 1
    done
    if [[ "${CONFIG_TAG,,}" == mkcp ]]; then
        CONFIG_DATA['vless_enc_enable']='y'
    elif protocol_uses_vless_enc "${CONFIG_TAG}"; then
        run_vlessenc_choice || return 1
    fi
    if protocol_uses_reality "${CONFIG_TAG}"; then
        run_mldsa65_choice || return 1
    fi
    if ! cmd_exists 'xray'; then
        run_github_proxy_choice || return 1
    fi
    # Web 模式的证书在创建各自站点时处理，避免 CDN 和 SNI 共用一组提示与路径。
    case "${CONFIG_TAG,,}" in
    hy2)
        read_hy2_certificate_config || return 1
        ;;
    esac
}

function set_xray_certificate_permissions() {
    # 部署权限与 service/ssl.sh 共用（lib/cert.sh）：目录 750 / 证书 640
    cert_set_permissions "$1" xray
}

function validate_cdn_direct_certificate() {
    local fullchain="$1"
    local privkey="$2"
    local domain="$3"

    [[ -n "${domain}" ]] &&
        validate_tls_certificate_pair "${fullchain}" "${privkey}" &&
        openssl x509 -in "${fullchain}" -noout -checkend 0 >/dev/null 2>&1 &&
        certificate_matches_server_name "${fullchain}" "${domain}"
}

function install_custom_xray_certificate_pair() {
    local source_fullchain="$1"
    local source_privkey="$2"
    local domain="$3"
    local target_dir="$4"
    local cert_parent stage_dir backup_dir=''

    validate_cdn_direct_certificate "${source_fullchain}" "${source_privkey}" "${domain}" || return 1
    [[ ! -L "${target_dir}" &&
        ! -L "${target_dir}/fullchain.pem" &&
        ! -L "${target_dir}/privkey.pem" ]] || return 1
    if [[ -d "${target_dir}" ]] &&
        find "${target_dir}" -mindepth 1 -maxdepth 1 \
            ! -name fullchain.pem ! -name privkey.pem -print -quit |
            grep -q .; then
        install_custom_xray_certificate_pair_in_place \
            "${source_fullchain}" "${source_privkey}" "${domain}" "${target_dir}"
        return $?
    fi

    cert_parent="$(dirname "${target_dir}")"
    mkdir -p "${cert_parent}" || return 1
    stage_dir="$(mktemp -d "${cert_parent}/.cdn-cert.XXXXXX")" || return 1
    if ! cp -f "${source_fullchain}" "${stage_dir}/fullchain.pem" ||
        ! cp -f "${source_privkey}" "${stage_dir}/privkey.pem" ||
        ! validate_cdn_direct_certificate "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem" "${domain}"; then
        rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        return 1
    fi

    if ! set_xray_certificate_permissions "${stage_dir}"; then
        rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        return 1
    fi
    if [[ -d "${target_dir}" ]]; then
        if ! backup_dir="$(mktemp -d "${cert_parent}/.cdn-cert-old.XXXXXX")"; then
            rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
            rmdir -- "${stage_dir}" 2>/dev/null || true
            return 1
        fi
        if ! rmdir -- "${backup_dir}"; then
            rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
            rmdir -- "${stage_dir}" 2>/dev/null || true
            return 1
        fi
        if ! mv -- "${target_dir}" "${backup_dir}"; then
            rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
            rmdir -- "${stage_dir}" 2>/dev/null || true
            return 1
        fi
    fi
    if ! mv -- "${stage_dir}" "${target_dir}"; then
        [[ -n "${backup_dir}" && -d "${backup_dir}" ]] &&
            mv -- "${backup_dir}" "${target_dir}" 2>/dev/null || true
        rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        return 1
    fi
    if [[ -n "${backup_dir}" && -d "${backup_dir}" ]]; then
        rm -f -- "${backup_dir}/fullchain.pem" "${backup_dir}/privkey.pem"
        rmdir -- "${backup_dir}" 2>/dev/null || true
    fi
}

function install_custom_xray_certificate_pair_in_place() {
    local source_fullchain="$1"
    local source_privkey="$2"
    local domain="$3"
    local target_dir="$4"
    local cert_parent stage_dir backup_dir
    local had_fullchain=0 had_privkey=0
    local backup_flags=''

    validate_cdn_direct_certificate "${source_fullchain}" "${source_privkey}" "${domain}" || return 1
    [[ ! -L "${target_dir}" &&
        ! -L "${target_dir}/fullchain.pem" &&
        ! -L "${target_dir}/privkey.pem" ]] || return 1
    cert_parent="$(dirname "${target_dir}")"
    mkdir -p "${target_dir}" || return 1
    stage_dir="$(mktemp -d "${cert_parent}/.xray-cert-stage.XXXXXX")" || return 1
    if ! cp -f -- "${source_fullchain}" "${stage_dir}/fullchain.pem" ||
        ! cp -f -- "${source_privkey}" "${stage_dir}/privkey.pem" ||
        ! validate_cdn_direct_certificate \
            "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem" "${domain}" ||
        ! set_xray_certificate_permissions "${stage_dir}"; then
        rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        return 1
    fi
    if ! backup_dir="$(mktemp -d "${cert_parent}/.xray-cert-backup.XXXXXX")"; then
        rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        return 1
    fi

    # 成对备份 / 成对回滚由 lib/cert.sh 负责，本函数只保留目录与暂存文件的清理。
    if ! backup_flags="$(cert_backup_pair "${target_dir}" "${backup_dir}")"; then
        rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        # 备份可能只复制了一半：先删掉已落盘的副本，rmdir 才不会因目录非空失败。
        rm -f -- "${backup_dir}/fullchain.pem" "${backup_dir}/privkey.pem"
        rmdir -- "${backup_dir}" 2>/dev/null || true
        return 1
    fi
    read -r had_fullchain had_privkey <<<"${backup_flags}"

    if ! cp -f -- "${stage_dir}/fullchain.pem" "${target_dir}/fullchain.pem" ||
        ! cp -f -- "${stage_dir}/privkey.pem" "${target_dir}/privkey.pem" ||
        ! validate_cdn_direct_certificate \
            "${target_dir}/fullchain.pem" "${target_dir}/privkey.pem" "${domain}" ||
        ! set_xray_certificate_permissions "${target_dir}"; then
        cert_restore_pair \
            "${target_dir}" "${backup_dir}" \
            "${had_fullchain}" "${had_privkey}" || true
        if [[ "${had_fullchain}" -eq 1 && "${had_privkey}" -eq 1 ]]; then
            set_xray_certificate_permissions "${target_dir}" || true
        fi
        rm -f -- "${backup_dir}/fullchain.pem" "${backup_dir}/privkey.pem"
        rmdir -- "${backup_dir}" 2>/dev/null || true
        rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        return 1
    fi

    rm -f -- "${backup_dir}/fullchain.pem" "${backup_dir}/privkey.pem"
    rmdir -- "${backup_dir}" 2>/dev/null || true
    rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
    rmdir -- "${stage_dir}" 2>/dev/null || true
}

function set_nginx_certificate_permissions() {
    # 部署权限与 service/ssl.sh 共用（lib/cert.sh）：目录 750 / 证书 640
    cert_set_permissions "$1" nginx
}

function report_cert_retry() {
    # run_with_debug_retry 的回调：第二次签发前提示一次
    log_warn "$(t '.cert.retry_debug')"
}

function install_custom_nginx_certificate_pair() {
    local source_fullchain="$1"
    local source_privkey="$2"
    local domain="$3"
    local target_dir="$4"
    local cert_parent stage_dir backup_dir
    local had_fullchain=0 had_privkey=0 target_dir_created=0
    local old_dir_mode='' old_dir_uid='' old_dir_gid=''
    local backup_flags=''
    local restore_status=0

    validate_cdn_direct_certificate \
        "${source_fullchain}" "${source_privkey}" "${domain}" || return 1
    [[ ! -L "${target_dir}" &&
        ! -L "${target_dir}/fullchain.pem" &&
        ! -L "${target_dir}/privkey.pem" ]] || return 1

    cert_parent="$(dirname "${target_dir}")"
    mkdir -p "${cert_parent}" || return 1
    if [[ -e "${target_dir}" && ! -d "${target_dir}" ]]; then
        return 1
    fi
    if [[ ! -d "${target_dir}" ]]; then
        mkdir "${target_dir}" || return 1
        target_dir_created=1
    else
        old_dir_mode="$(stat -c '%a' "${target_dir}")" || return 1
        old_dir_uid="$(stat -c '%u' "${target_dir}")" || return 1
        old_dir_gid="$(stat -c '%g' "${target_dir}")" || return 1
    fi

    stage_dir="$(mktemp -d "${cert_parent}/.nginx-cert-stage.XXXXXX")" || {
        [[ "${target_dir_created}" -eq 0 ]] ||
            rmdir -- "${target_dir}" 2>/dev/null || true
        return 1
    }
    backup_dir="$(mktemp -d "${cert_parent}/.nginx-cert-backup.XXXXXX")" || {
        rmdir -- "${stage_dir}" 2>/dev/null || true
        [[ "${target_dir_created}" -eq 0 ]] ||
            rmdir -- "${target_dir}" 2>/dev/null || true
        return 1
    }

    if ! cp -f -- "${source_fullchain}" "${stage_dir}/fullchain.pem" ||
        ! cp -f -- "${source_privkey}" "${stage_dir}/privkey.pem" ||
        ! validate_cdn_direct_certificate \
            "${stage_dir}/fullchain.pem" \
            "${stage_dir}/privkey.pem" \
            "${domain}"; then
        rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        rmdir -- "${backup_dir}" 2>/dev/null || true
        [[ "${target_dir_created}" -eq 0 ]] ||
            rmdir -- "${target_dir}" 2>/dev/null || true
        return 1
    fi

    # 成对备份 / 成对回滚由 lib/cert.sh 负责；本函数额外负责目录属主与权限的恢复。
    if ! backup_flags="$(cert_backup_pair "${target_dir}" "${backup_dir}")"; then
        rm -f -- "${stage_dir}/fullchain.pem" "${stage_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        # 同 install_custom_xray_certificate_pair_in_place：备份可能只复制了一半。
        rm -f -- "${backup_dir}/fullchain.pem" "${backup_dir}/privkey.pem"
        rmdir -- "${backup_dir}" 2>/dev/null || true
        [[ "${target_dir_created}" -eq 0 ]] ||
            rmdir -- "${target_dir}" 2>/dev/null || true
        return 1
    fi
    read -r had_fullchain had_privkey <<<"${backup_flags}"

    if ! cp -f -- "${stage_dir}/fullchain.pem" "${target_dir}/fullchain.pem" ||
        ! cp -f -- "${stage_dir}/privkey.pem" "${target_dir}/privkey.pem" ||
        ! validate_cdn_direct_certificate \
            "${target_dir}/fullchain.pem" \
            "${target_dir}/privkey.pem" \
            "${domain}" ||
        ! set_nginx_certificate_permissions "${target_dir}"; then
        cert_restore_pair \
            "${target_dir}" "${backup_dir}" \
            "${had_fullchain}" "${had_privkey}" || restore_status=1
        if [[ "${target_dir_created}" -eq 0 ]]; then
            chown "${old_dir_uid}:${old_dir_gid}" "${target_dir}" 2>/dev/null ||
                restore_status=1
            chmod "${old_dir_mode}" "${target_dir}" 2>/dev/null ||
                restore_status=1
        else
            rmdir -- "${target_dir}" 2>/dev/null || restore_status=1
        fi
        rm -f -- \
            "${stage_dir}/fullchain.pem" \
            "${stage_dir}/privkey.pem" \
            "${backup_dir}/fullchain.pem" \
            "${backup_dir}/privkey.pem"
        rmdir -- "${stage_dir}" 2>/dev/null || true
        rmdir -- "${backup_dir}" 2>/dev/null || true
        if [[ "${restore_status}" -ne 0 ]]; then
            log_error "$(t ".${CUR_FILE}.cdn_direct.cert_restore_fail") ${target_dir}" >&2
        fi
        return 1
    fi

    rm -f -- \
        "${stage_dir}/fullchain.pem" \
        "${stage_dir}/privkey.pem" \
        "${backup_dir}/fullchain.pem" \
        "${backup_dir}/privkey.pem"
    rmdir -- "${stage_dir}" 2>/dev/null || true
    rmdir -- "${backup_dir}" 2>/dev/null || true
}

function reload_certificate_consumer() {
    local consumer="$1"

    case "${consumer}" in
    xray)
        if systemctl -q is-active xray; then
            systemctl -q restart xray
        fi
        ;;
    nginx)
        if systemctl -q is-active nginx; then
            require_managed_nginx && /usr/sbin/nginx -t -c "${NGINX_CONFIG_DIR}/nginx.conf" &&
                systemctl -q reload nginx
        fi
        ;;
    *) return 1 ;;
    esac
}

function build_certificate_reload_command() {
    local consumer="$1"
    local target_dir="$2"
    local acme_domain="$3"
    local handler_q acme_domain_q target_dir_q

    case "${consumer}" in
    xray|nginx) ;;
    *) return 1 ;;
    esac

    printf -v handler_q '%q' "${CUR_DIR}/handler.sh"
    [[ -n "${acme_domain}" && "${acme_domain}" != *$'\n'* ]] || return 1
    printf -v acme_domain_q '%q' "${acme_domain}"
    printf -v target_dir_q '%q' "${target_dir}"
    printf 'bash %s --deploy-acme-certificate %s %s' \
        "${handler_q}" "${acme_domain_q}" "${target_dir_q}"
}

function acme_certificate_config_path() {
    local domain="$1" record_dir

    # ACME primary identifiers become path components; never accept paths or
    # follow links when updating the saved renewal configuration.
    valid_ip_literal "${domain}" || valid_domain "${domain#\*.}" || return 1
    record_dir="${HOME}/.acme.sh/${domain}_ecc"
    [[ -d "${record_dir}" && ! -L "${record_dir}" &&
        -f "${record_dir}/${domain}.conf" && ! -L "${record_dir}/${domain}.conf" ]] || return 1
    printf '%s\n' "${record_dir}/${domain}.conf"
}

function read_acme_certificate_webroot() {
    # Read only a literal assignment. Never source an ACME account/domain file
    # just to inspect the challenge type (it may contain executable hooks).
    awk '
        /^Le_Webroot=/ {
            count++
            value = substr($0, 12)
            quote = sprintf("%c", 39)
            if (substr(value, 1, 1) != quote ||
                substr(value, length(value), 1) != quote) exit 1
            value = substr(value, 2, length(value) - 2)
            if (index(value, quote) || value == "") exit 1
            result = value
        }
        END { if (count != 1 || result == "") exit 1; print result }
    ' "$1"
}

function configure_acme_certificate_challenge() {
    local domain="$1" consumer="$2" config_path webroots desired root updated=''
    local temp_config
    local -a roots=()

    case "${consumer}" in
    nginx)
        desired='/var/www/_zerossl'
        mkdir -p -- "${desired}" || return 1
        ;;
    xray) desired='no' ;;
    *) return 1 ;;
    esac
    config_path="$(acme_certificate_config_path "${domain}")" || return 1
    webroots="$(read_acme_certificate_webroot "${config_path}")" || return 1
    [[ "${webroots}" != ,* && "${webroots}" != *, && "${webroots}" != *,,* ]] || return 1
    IFS=',' read -r -a roots <<<"${webroots}"
    for root in "${roots[@]}"; do
        case "${root}" in
        no|/*) root="${desired}" ;;
        dns|dns_*) ;; # DNS validation, including wildcard records, stays intact.
        *) return 1 ;; # Unsupported methods must not silently become HTTP-01.
        esac
        [[ -z "${updated}" ]] || updated+=','
        updated+="${root}"
    done
    [[ "${updated}" != "${webroots}" ]] || return 0
    temp_config="$(mktemp "${config_path}.XXXXXX")" || return 1
    # Change only the challenge list. SANs, CA, profile, renewal interval and
    # user hooks remain byte-for-byte unchanged; keep the original permissions.
    if ! cp -p -- "${config_path}" "${temp_config}" ||
        ! ACME_HTTP_WEBROOT="${updated}" awk '
            BEGIN { value = ENVIRON["ACME_HTTP_WEBROOT"] }
            /^Le_Webroot=/ { printf "Le_Webroot=%c%s%c\n", 39, value, 39; next }
            { print }
        ' "${config_path}" >"${temp_config}" ||
        ! mv -f -- "${temp_config}" "${config_path}"; then
        rm -f -- "${temp_config}"
        return 1
    fi
}

function renew_acme_certificate() {
    local domain="$1" consumer="$2" config_path webroots

    configure_acme_certificate_challenge "${domain}" "${consumer}" || return 1
    config_path="$(acme_certificate_config_path "${domain}")" || return 1
    webroots="$(read_acme_certificate_webroot "${config_path}")" || return 1
    if [[ ",${webroots}," == *,no,* ]]; then
        run_with_nginx_temporarily_stopped \
            "${ACME_PATH}" --renew -d "${domain}" --ecc --force --home "${HOME}/.acme.sh"
    else
        # A webroot challenge needs Nginx to keep serving port 80.
        "${ACME_PATH}" --renew -d "${domain}" --ecc --force --home "${HOME}/.acme.sh"
    fi
}

function install_acme_managed_certificate() {
    local acme_domain="$1"
    local server_name="$2"
    local target_dir="$3"
    local consumer="$4"
    local cert_parent backup_dir had_fullchain=0 had_privkey=0
    local backup_flags=''
    local restore_status=0
    local reload_command=''
    local config_path

    case "${consumer}" in
    xray|nginx) ;;
    *) return 1 ;;
    esac
    reload_command="$(build_certificate_reload_command \
        "${consumer}" "${target_dir}" "${acme_domain}")" ||
        return 1
    config_path="$(acme_certificate_config_path "${acme_domain}")" || return 1

    [[ ! -L "${target_dir}" &&
        ! -L "${target_dir}/fullchain.pem" &&
        ! -L "${target_dir}/privkey.pem" ]] || return 1
    cert_parent="$(dirname "${target_dir}")"
    mkdir -p "${cert_parent}" "${target_dir}" || return 1
    backup_dir="$(mktemp -d "${cert_parent}/.xray-cert-backup.XXXXXX")" || return 1
    # 成对备份由 lib/cert.sh 负责：缺哪个记哪个，回滚时缺的删掉。
    if ! backup_flags="$(cert_backup_pair "${target_dir}" "${backup_dir}")"; then
        rm -f -- "${backup_dir}/fullchain.pem" "${backup_dir}/privkey.pem"
        rmdir -- "${backup_dir}" 2>/dev/null || true
        return 1
    fi
    read -r had_fullchain had_privkey <<<"${backup_flags}"
    if ! cp -p -- "${config_path}" "${backup_dir}/acme.conf"; then
        rm -f -- "${backup_dir}/fullchain.pem" "${backup_dir}/privkey.pem"
        rmdir -- "${backup_dir}" 2>/dev/null || true
        return 1
    fi

    if ! configure_acme_certificate_challenge "${acme_domain}" "${consumer}" ||
        ! "${ACME_PATH}" --install-cert --ecc -d "${acme_domain}" \
            --key-file "${target_dir}/privkey.pem" \
            --fullchain-file "${target_dir}/fullchain.pem" \
            --reloadcmd "${reload_command}" ||
        ! validate_cdn_direct_certificate \
            "${target_dir}/fullchain.pem" \
            "${target_dir}/privkey.pem" \
            "${server_name}" ||
        ! cert_set_permissions "${target_dir}" "${consumer}"; then
        cp -p -- "${backup_dir}/acme.conf" "${config_path}" || restore_status=1
        if ! cert_restore_pair \
            "${target_dir}" "${backup_dir}" \
            "${had_fullchain}" "${had_privkey}"; then
            restore_status=1
        elif [[ "${had_fullchain}" -eq 1 && "${had_privkey}" -eq 1 ]]; then
            # 只有原来就有一整对证书时才恢复权限并重载消费者：半对状态下
            # cert_set_permissions 必然对缺失的那一半失败，会误报回滚失败。
            if ! cert_set_permissions "${target_dir}" "${consumer}" ||
                ! reload_certificate_consumer "${consumer}"; then
                restore_status=1
            fi
        fi
        if [[ "${restore_status}" -ne 0 ]]; then
            log_error "$(t ".${CUR_FILE}.cdn_direct.cert_restore_fail") ${target_dir}; backup: ${backup_dir}" >&2
        else
            rm -f -- "${backup_dir}/fullchain.pem" "${backup_dir}/privkey.pem" "${backup_dir}/acme.conf"
            rmdir -- "${backup_dir}" 2>/dev/null || true
        fi
        return 1
    fi

    rm -f -- "${backup_dir}/fullchain.pem" "${backup_dir}/privkey.pem" "${backup_dir}/acme.conf"
    rmdir -- "${backup_dir}" 2>/dev/null || true
}

function install_acme_xray_certificate() {
    install_acme_managed_certificate "$1" "$2" "$3" 'xray'
}

function install_acme_nginx_certificate() {
    install_acme_managed_certificate "$1" "$2" "$3" 'nginx'
}

function acme_main_domain_for_name() {
    local domain="$1"
    local acme_list

    [[ -x "${ACME_PATH}" && -n "${domain}" &&
        "${domain}" != *[[:space:]]* ]] || return 1
    acme_list="$("${ACME_PATH}" --list --home "${HOME}/.acme.sh" 2>/dev/null)" || return 1
    # Prefer an exact primary record over an exact SAN, and either over a
    # wildcard. A wildcard covers one DNS label only, never the zone apex or
    # an IP. Refuse ambiguous equally specific records instead of rebinding
    # renewal to whichever row acme.sh happened to print first.
    awk -v domain="${domain,,}" '
            function covers(pattern, name, suffix, prefix) {
                if (substr(pattern, 1, 2) != "*." || index(name, ":") ||
                    name ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) return 0
                suffix = substr(pattern, 3)
                if (index(suffix, "*") || length(name) <= length(suffix) + 1 ||
                    substr(name, length(name) - length(suffix)) != "." suffix) return 0
                prefix = substr(name, 1, length(name) - length(suffix) - 1)
                return prefix != "" && !index(prefix, ".") && !index(prefix, "*")
            }
            function remember(main, rank) {
                if (rank > best_rank) {
                    best_rank = rank
                    best_main = main
                    ambiguous = 0
                } else if (rank == best_rank && tolower(main) != tolower(best_main)) {
                    ambiguous = 1
                }
            }
            NR > 1 {
                key_length = tolower($2)
                gsub(/"/, "", key_length)
                if (key_length !~ /^ec-/) next
                main = tolower($1)
                if (main == domain) remember($1, 3)
                else if (covers(main, domain)) remember($1, 1)
                sans = $3
                gsub(/[,;]/, " ", sans)
                count = split(sans, values, /[[:space:]]+/)
                for (i = 1; i <= count; i++) {
                    candidate = tolower(values[i])
                    if (candidate == domain) remember($1, 2)
                    else if (covers(candidate, domain)) remember($1, 1)
                }
            }
            END {
                if (best_main == "" || ambiguous) exit 1
                print best_main
            }
        ' <<<"${acme_list}"
}

function emit_active_acme_certificate_consumer() {
    local requested_main_domain="${1,,}"
    local lookup_name="$2"
    local server_name="$3"
    local consumer="$4"
    local target_dir="$5"
    local managed_domain=''

    case "${consumer}" in
    xray|nginx) ;;
    *) return 1 ;;
    esac
    [[ -n "${lookup_name}" && -n "${server_name}" && -n "${target_dir}" &&
        "${lookup_name}" != *$'\n'* && "${server_name}" != *$'\n'* &&
        "${target_dir}" == /* && "${target_dir}" != '/' &&
        "${target_dir}" != *$'\n'* && "${target_dir}" != *$'\t'* ]] || return 1

    managed_domain="$(acme_main_domain_for_name "${lookup_name}" 2>/dev/null || true)"
    if [[ -z "${managed_domain}" ]]; then
        [[ -n "${requested_main_domain}" ]] && return 0
        return 1
    fi
    if [[ -n "${requested_main_domain}" &&
        "${managed_domain,,}" != "${requested_main_domain}" ]]; then
        return 0
    fi
    printf '%s\t%s\t%s\t%s\n' \
        "${managed_domain}" "${consumer}" "${server_name}" "${target_dir}"
}

function list_active_acme_certificate_consumers() {
    local requested_main_domain="${1:-}"
    local config_tag backend role domain source target_dir
    local acme_domain
    local -a roles=()

    config_tag="$(protocol_tag_with_retained_nginx "${SCRIPT_CONFIG}")" || return 1
    case "${config_tag,,}" in
    cdn)
        backend="$(get_cdn_backend)" || return 1
        roles=(cdn cdnDown)
        for role in "${roles[@]}"; do
            domain="$(echo "${SCRIPT_CONFIG}" | jq -r \
                --arg role "${role}" '.nginx[$role] // ""')" || return 1
            [[ -n "${domain}" ]] || continue
            if [[ "${backend}" == 'xray' ]]; then
                if [[ "${role}" == 'cdn' ]]; then
                    source="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertSource // ""')" || return 1
                else
                    source="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnDownCertSource // ""')" || return 1
                fi
                [[ "${source}" == '1' ]] || continue
                target_dir="$(get_cdn_direct_cert_dir "${domain}" "${source}")" || return 1
                emit_active_acme_certificate_consumer \
                    "${requested_main_domain}" "${domain}" "${domain}" \
                    'xray' "${target_dir}" || return 1
            else
                source="$(echo "${SCRIPT_CONFIG}" | jq -r \
                    --arg role "${role}" '.nginx.certificates[$role].source // ""')" || return 1
                [[ "${source}" == '1' ]] || continue
                emit_active_acme_certificate_consumer \
                    "${requested_main_domain}" "${domain}" "${domain}" \
                    'nginx' "${NGINX_CONFIG_DIR}/certs/${domain}" || return 1
            fi
        done
        ;;
    sni)
        roles=(domain cdn)
        for role in "${roles[@]}"; do
            domain="$(echo "${SCRIPT_CONFIG}" | jq -r \
                --arg role "${role}" '.nginx[$role] // ""')" || return 1
            [[ -n "${domain}" ]] || continue
            source="$(echo "${SCRIPT_CONFIG}" | jq -r \
                --arg role "${role}" '.nginx.certificates[$role].source // ""')" || return 1
            [[ "${source}" == '1' ]] || continue
            emit_active_acme_certificate_consumer \
                "${requested_main_domain}" "${domain}" "${domain}" \
                'nginx' "${NGINX_CONFIG_DIR}/certs/${domain}" || return 1
        done
        ;;
    *)
        # multi 节点集合的取法由 lib/protocols.sh 统一负责（含 multi 逐节点判定）。
        protocol_tag_uses "${config_tag}" protocol_uses_hy2_certificate || return 0
        source="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertSource // ""')" || return 1
        [[ "${source}" =~ ^[12]$ ]] || return 0
        domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertDomain // ""')" || return 1
        acme_domain="$(echo "${SCRIPT_CONFIG}" | jq -r '
            (.xray.hy2CertAcmeDomain // "") as $acme_domain |
            if $acme_domain == "" then (.xray.hy2CertDomain // "") else $acme_domain end
        ')" || return 1
        target_dir="$(get_hy2_cert_dir "${domain}" "${source}")" || return 1
        emit_active_acme_certificate_consumer \
            "${requested_main_domain}" "${acme_domain}" "${domain}" \
            'xray' "${target_dir}" || return 1
        ;;
    esac
}

function handler_deploy_acme_certificate() {
    local acme_domain="$1"
    local source_dir="$2"
    local managed_domain consumer_lines consumer server_name target_dir target_key
    local reload_xray=0 reload_nginx=0 reload_status=0
    local index consumer_count=0
    local -a consumers=() server_names=() target_dirs=()
    local -A target_consumers=()

    [[ -n "${acme_domain}" && "${acme_domain}" != *$'\n'* &&
        "${source_dir}" == /* && "${source_dir}" != '/' &&
        "${source_dir}" != *$'\n'* && ! -L "${source_dir}" &&
        -d "${source_dir}" &&
        -f "${source_dir}/fullchain.pem" && ! -L "${source_dir}/fullchain.pem" &&
        -f "${source_dir}/privkey.pem" && ! -L "${source_dir}/privkey.pem" ]] || return 1
    managed_domain="$(acme_main_domain_for_name "${acme_domain}" 2>/dev/null || true)"
    [[ -n "${managed_domain}" && "${managed_domain,,}" == "${acme_domain,,}" ]] || return 1
    validate_tls_certificate_pair \
        "${source_dir}/fullchain.pem" "${source_dir}/privkey.pem" || return 1

    consumer_lines="$(list_active_acme_certificate_consumers "${managed_domain}")" || return 1
    while IFS=$'\t' read -r managed_domain consumer server_name target_dir; do
        [[ -n "${managed_domain}" ]] || continue
        validate_cdn_direct_certificate \
            "${source_dir}/fullchain.pem" "${source_dir}/privkey.pem" \
            "${server_name}" || return 1
        target_key="${target_dir}"
        if [[ -n "${target_consumers[${target_key}]:-}" ]]; then
            [[ "${target_consumers[${target_key}]}" == "${consumer}" ]] || return 1
            continue
        fi
        target_consumers["${target_key}"]="${consumer}"
        consumers+=("${consumer}")
        server_names+=("${server_name}")
        target_dirs+=("${target_dir}")
        consumer_count=$((consumer_count + 1))
    done <<<"${consumer_lines}"

    for ((index = 0; index < consumer_count; index++)); do
        consumer="${consumers[${index}]}"
        server_name="${server_names[${index}]}"
        target_dir="${target_dirs[${index}]}"
        if [[ "${target_dir}" == "${source_dir}" ]]; then
            if [[ "${consumer}" == 'xray' ]]; then
                set_xray_certificate_permissions "${target_dir}" || return 1
            else
                set_nginx_certificate_permissions "${target_dir}" || return 1
            fi
        elif [[ "${consumer}" == 'xray' ]]; then
            install_custom_xray_certificate_pair \
                "${source_dir}/fullchain.pem" "${source_dir}/privkey.pem" \
                "${server_name}" "${target_dir}" || return 1
        else
            install_custom_nginx_certificate_pair \
                "${source_dir}/fullchain.pem" "${source_dir}/privkey.pem" \
                "${server_name}" "${target_dir}" || return 1
        fi
        if [[ "${consumer}" == 'xray' ]]; then
            reload_xray=1
        else
            reload_nginx=1
        fi
    done

    if [[ "${reload_nginx}" -eq 1 ]]; then
        reload_certificate_consumer nginx || reload_status=1
    fi
    if [[ "${reload_xray}" -eq 1 ]]; then
        reload_certificate_consumer xray || reload_status=1
    fi
    return "${reload_status}"
}

function acme_manages_certificate() {
    [[ -n "$(acme_main_domain_for_name "$1")" ]]
}

# Checking a DNS name alone can match somebody else's wildcard or SAN.
# Require the original source, an exact record that we created, and a
# successful inventory of all active consumers before stopping renewal.
function cleanup_acme_certificate_if_unused() {
    local domain="$1" source="$2" hostname="${3-$1}" managed consumers main rest
    [[ "${source}" == 1 && "${hostname,,}" == "${domain,,}" ]] &&
        script_owns_acme_record "${domain}" || return 0
    local record real_source path sources="${4:-}"
    record="$(realpath -e -- "${HOME}/.acme.sh/${domain}_ecc")" || return 1
    while IFS= read -r path; do
        [[ -n "${path}" ]] || continue
        real_source="$(realpath -m -- "${path}")" || return 1
        [[ "${real_source}" != "${record}/"* ]] || return 0
    done <<<"${sources}"
    managed="$(acme_main_domain_for_name "${domain}")" || return 1
    [[ "${managed}" == "${domain}" ]] || return 0
    consumers="$(list_active_acme_certificate_consumers)" || return 1
    while IFS=$'\t' read -r main rest; do
        [[ "${main,,}" != "${managed,,}" ]] || return 0
    done <<<"${consumers}"
    XRAY_ACME_OWNED_ONLY=1 exec_ssl '--stop-renew' "--domain=${domain}" '--keep-cert'
}

function run_with_nginx_temporarily_stopped() (
    local nginx_was_active=0
    local command_status=0

    function restore_temporary_nginx_state() {
        if [[ "${nginx_was_active}" -eq 1 ]] &&
            ! systemctl -q is-active nginx; then
            systemctl -q start nginx
        fi
    }

    # The subshell keeps this EXIT trap isolated from callers. It also restores
    # Nginx when acme.sh is interrupted instead of only covering normal returns.
    trap 'restore_temporary_nginx_state >/dev/null 2>&1 || true' EXIT
    if systemctl -q is-active nginx && nginx_layout_matches runtime; then
        nginx_was_active=1
        systemctl -q stop nginx || return 90
    fi

    "$@" || command_status=$?

    if [[ "${nginx_was_active}" -eq 1 ]]; then
        if ! systemctl -q start nginx; then
            return 91
        fi
        nginx_was_active=0
    fi
    trap - EXIT
    [[ "${command_status}" -eq 0 ]] || return 1
)

function handler_restore_certificate_renewal_hooks() {
    local consumer_lines managed_domain consumer server_name target_dir domain_key
    local -A restored_domains=()

    consumer_lines="$(list_active_acme_certificate_consumers)" || return 1
    while IFS=$'\t' read -r managed_domain consumer server_name target_dir; do
        [[ -n "${managed_domain}" ]] || continue
        domain_key="${managed_domain,,}"
        if [[ -n "${restored_domains[${domain_key}]:-}" ]]; then
            continue
        fi
        if [[ "${consumer}" == 'xray' ]]; then
            install_acme_xray_certificate \
                "${managed_domain}" "${server_name}" "${target_dir}" || return 1
        else
            install_acme_nginx_certificate \
                "${managed_domain}" "${server_name}" "${target_dir}" || return 1
        fi
        restored_domains["${domain_key}"]=1
    done <<<"${consumer_lines}"
}

function read_current_crontab() {
    local error_file output

    command -v crontab >/dev/null 2>&1 || return 1
    error_file="$(mktemp)" || return 1
    if output="$(LC_ALL=C crontab -l 2>"${error_file}")"; then
        rm -f -- "${error_file}"
        printf '%s' "${output}"
        return 0
    fi
    if grep -Eqi 'no crontab([[:space:]]|$)' "${error_file}"; then
        rm -f -- "${error_file}"
        return 0
    fi
    rm -f -- "${error_file}"
    return 1
}

function configure_hy2_ip_renewal_cron() {
    local cert_source="$1"
    local cert_domain="$2"
    local existing_cron='' rendered_cron='' line
    local removed_managed_line=0

    # This identifier is the ACME primary record, which may be a DNS name
    # when the configured IP is one of that certificate's SANs.
    if [[ "${cert_source}" == '2' ]]; then
        valid_ip_literal "${cert_domain}" || valid_domain "${cert_domain}" || return 1
    fi
    if ! command -v crontab >/dev/null 2>&1; then
        [[ "${cert_source}" != '2' ]]
        return $?
    fi
    existing_cron="$(read_current_crontab)" || return 1
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if is_managed_hy2_ip_cron_line "${line}"; then
            removed_managed_line=1
            continue
        fi
        [[ -n "${line}" ]] && rendered_cron+="${line}"$'\n'
    done <<<"${existing_cron}"

    if [[ "${cert_source}" == '2' ]]; then
        rendered_cron+="17 3 */3 * * ${HOME}/.acme.sh/acme.sh --renew -d ${cert_domain} --ecc --force --home ${HOME}/.acme.sh >/dev/null 2>&1 # xray-script-hy2-ip-renew"$'\n'
    elif [[ "${removed_managed_line}" -eq 0 ]]; then
        return 0
    fi
    printf '%s' "${rendered_cron}" | crontab -
}

function current_config_uses_hy2() {
    protocol_config_uses_current protocol_uses_hy2_certificate
}

function handler_cdn_direct_cert_role() {
    local action="${1:-prepare}"
    local role="${2:-cdn}"
    local domain source cached_hostname custom_fullchain custom_privkey account_email
    local cert_dir=''
    local acme_exists=0 managed_acme_domain=''
    local acme_action='' acme_status=0 cert_reuse_choice='new' new_record=0
    local reused_acme_certificate=0

    if [[ "${role}" == 'cdn' ]]; then
        domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdn // ""')"
        source="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertSource // ""')"
        cached_hostname="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertHostname // ""')"
        custom_fullchain="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertFullchain // ""')"
        custom_privkey="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertPrivkey // ""')"
    else
        domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')"
        source="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnDownCertSource // ""')"
        cached_hostname="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnDownCertHostname // ""')"
        custom_fullchain="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnDownCertFullchain // ""')"
        custom_privkey="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnDownCertPrivkey // ""')"
    fi

    if [[ -z "${domain}" ]] || ! exec_check '--domain-format' "${domain}" >/dev/null 2>&1; then
        log_error "$(t ".${CUR_FILE}.cdn_direct.domain_invalid")" >&2
        return 1
    fi
    if [[ "${cached_hostname}" != "${domain}" ]]; then
        source=''
        custom_fullchain=''
        custom_privkey=''
    fi
    if [[ "${role}" == 'cdnDown' && -z "${source}" ]]; then
        local uplink_source uplink_fullchain uplink_privkey
        uplink_source="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertSource // ""')"
        uplink_fullchain="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertFullchain // ""')"
        uplink_privkey="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertPrivkey // ""')"
        if [[ "${uplink_source}" == '2' ]] &&
            validate_cdn_direct_certificate "${uplink_fullchain}" "${uplink_privkey}" "${domain}"; then
            source='2'
            custom_fullchain="${uplink_fullchain}"
            custom_privkey="${uplink_privkey}"
        fi
    fi

    local retry_source=0
    while true; do
        retry_source=0
        while [[ ! "${source}" =~ ^[12]$ ]]; do
            local cert_prompt='prompt_cdn_direct'
            [[ "${role}" == 'cdnDown' ]] && cert_prompt='prompt_cdn_down_direct'
            log_config_prompt "$(t ".${CUR_FILE}.cert_source.${cert_prompt}")"
            source="$(read_line_or_abort)" || return 1
            source="${source#"${source%%[![:space:]]*}"}"
            source="${source%"${source##*[![:space:]]}"}"
            source="${source:-1}"
            if [[ "${source}" == '0' || "${source}" == '!q' ]]; then
                return 1
            fi
            if [[ ! "${source}" =~ ^[12]$ ]]; then
                log_tip "$(t ".${CUR_FILE}.cert_source.source_invalid")" >&2
            fi
        done
        cert_dir="$(get_cdn_direct_cert_dir "${domain}" "${source}")" || return 1

        if [[ "${source}" == '2' ]]; then
            while true; do
                while [[ -z "${custom_fullchain}" || ! -r "${custom_fullchain}" ]]; do
                    log_config_prompt "$(t ".${CUR_FILE}.cert_source.fullchain")"
                    custom_fullchain="$(read_line_or_abort)" || return 1
                    custom_fullchain="${custom_fullchain#"${custom_fullchain%%[![:space:]]*}"}"
                    custom_fullchain="${custom_fullchain%"${custom_fullchain##*[![:space:]]}"}"
                    if [[ "${custom_fullchain}" == '0' || "${custom_fullchain}" == '!q' ]]; then
                        retry_source=1
                        source=''
                        custom_fullchain=''
                        custom_privkey=''
                        break
                    fi
                    [[ -r "${custom_fullchain}" ]] ||
                        log_tip "$(t ".${CUR_FILE}.cert_source.path_invalid") ($(t '.handler.common.cancel_hint'))" >&2
                done
                [[ "${retry_source}" -eq 1 ]] && break
                while [[ -z "${custom_privkey}" || ! -r "${custom_privkey}" ]]; do
                    log_config_prompt "$(t ".${CUR_FILE}.cert_source.privkey")"
                    custom_privkey="$(read_line_or_abort)" || return 1
                    custom_privkey="${custom_privkey#"${custom_privkey%%[![:space:]]*}"}"
                    custom_privkey="${custom_privkey%"${custom_privkey##*[![:space:]]}"}"
                    if [[ "${custom_privkey}" == '0' || "${custom_privkey}" == '!q' ]]; then
                        retry_source=1
                        source=''
                        custom_fullchain=''
                        custom_privkey=''
                        break
                    fi
                    [[ -r "${custom_privkey}" ]] ||
                        log_tip "$(t ".${CUR_FILE}.cert_source.path_invalid") ($(t '.handler.common.cancel_hint'))" >&2
                done
                [[ "${retry_source}" -eq 1 ]] && break
                if install_custom_xray_certificate_pair \
                    "${custom_fullchain}" "${custom_privkey}" "${domain}" \
                    "${cert_dir}"; then
                    break
                fi
                log_error "$(t ".${CUR_FILE}.cdn_direct.cert_invalid")" >&2
                if [[ "${action}" == 'renew' || "${action}" == 'install' ]]; then
                    return 1
                fi
                log_tip "$(t '.handler.common.retry_or_cancel')" >&2
                custom_fullchain=''
                custom_privkey=''
            done
            [[ "${retry_source}" -eq 1 ]] && continue
        fi
        break
    done

    if [[ "${source}" == '2' ]]; then
        :
    else
        if [[ "${action}" == 'renew' ]]; then
            managed_acme_domain="$(acme_main_domain_for_name "${domain}" 2>/dev/null || true)"
            if [[ -n "${managed_acme_domain}" ]]; then
                acme_exists=1
                acme_action='renew'
            else
                acme_action='issue'
            fi
        elif [[ "${action}" == 'install' ]]; then
            managed_acme_domain="$(acme_main_domain_for_name "${domain}" 2>/dev/null || true)"
            [[ -n "${managed_acme_domain}" ]] || return 1
            acme_exists=1
        else
            cert_reuse_choice="$(prompt_cert_reuse "${domain}" 'acme')" || return 1
            if [[ "${cert_reuse_choice}" == 'new' ]]; then
                acme_action='issue'
            else
                log_info "$(t ".${CUR_FILE}.cert_reuse.reusing") ${cert_reuse_choice}" >&2
                managed_acme_domain="$(acme_main_domain_for_name "${cert_reuse_choice}" 2>/dev/null || true)"
                if [[ -z "${managed_acme_domain}" ]]; then
                    log_error "$(t ".${CUR_FILE}.cert_reuse.main_domain_missing")" >&2
                    return 1
                fi
                acme_exists=1
                reused_acme_certificate=1
            fi
        fi

        if [[ "${acme_action}" == 'issue' ]]; then
            account_email="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.ca // ""')"
            if ! exec_check '--email' "${account_email}" >/dev/null 2>&1; then
                exec_read 'email' || return 1
                account_email="${CONFIG_DATA['email']:-}"
                if ! exec_check '--email' "${account_email}" >/dev/null 2>&1; then
                    log_error "$(t ".${CUR_FILE}.hy2_cert.email_invalid")" >&2
                    return 1
                fi
                SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg email "${account_email}" '.nginx.ca = $email')"
                write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
            fi
        fi

        if [[ -n "${acme_action}" ]]; then
            handler_ssl_install || return 1
            if [[ "${acme_action}" == 'renew' ]]; then
                if renew_acme_certificate "${managed_acme_domain}" 'xray'; then
                    acme_status=0
                else
                    acme_status=$?
                fi
            else
                log_config "$(t ".${CUR_FILE}.hy2_cert.applying")" >&2
                [[ -e "${HOME}/.acme.sh/${domain}_ecc" || -L "${HOME}/.acme.sh/${domain}_ecc" ]] || new_record=1
                if run_with_nginx_temporarily_stopped \
                    run_with_debug_retry report_cert_retry \
                    "${ACME_PATH}" --issue -d "${domain}" \
                    --standalone \
                    --keylength ec-256 \
                    --accountkeylength ec-256 \
                    --accountemail "${account_email}" \
                    --server zerossl \
                    --force; then
                    acme_status=0
                else
                    acme_status=$?
                fi
            fi

            if [[ "${acme_status}" -eq 90 ]]; then
                log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_stop_fail")" >&2
                return 1
            fi
            if [[ "${acme_status}" -eq 91 ]]; then
                log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_restore_fail")" >&2
                return 1
            fi
            if [[ "${acme_status}" -ne 0 ]]; then
                if [[ "${acme_action}" == 'renew' ]]; then
                    log_error "$(t ".${CUR_FILE}.cdn_direct.renew_fail")" >&2
                else
                    log_error "$(t ".${CUR_FILE}.cdn_direct.apply_fail")" >&2
                fi
                return 1
            fi
            if [[ "${new_record}" == 1 ]]; then
                mark_script_acme_record "${domain}" || log_warn "$(t '.main.certificate_marker_failed')" >&2
            fi
            acme_exists=1
            managed_acme_domain="$(acme_main_domain_for_name "${domain}" 2>/dev/null || true)"
            [[ -n "${managed_acme_domain}" ]] || return 1
        fi

        # Reinstall on every prepare, even when the current files are valid.
        # Nginx and Xray use the same ACME domain record, so this rebinds the
        # renewal target and reload command to the selected backend.
        if [[ "${acme_exists}" -ne 1 ]] ||
            ! install_acme_xray_certificate \
                "${managed_acme_domain}" "${domain}" "${cert_dir}"; then
            log_error "$(t ".${CUR_FILE}.cdn_direct.apply_fail")" >&2
            return 1
        fi
        if [[ "${reused_acme_certificate}" -eq 1 ]]; then
            log_info "$(t ".${CUR_FILE}.cert_reuse.reuse_ok")" >&2
        fi
    fi

    validate_cdn_direct_certificate \
        "${cert_dir}/fullchain.pem" \
        "${cert_dir}/privkey.pem" \
        "${domain}" || return 1
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq \
        --arg role "${role}" \
        --arg hostname "${domain}" \
        --arg source "${source}" \
        --arg fullchain "${custom_fullchain}" \
        --arg privkey "${custom_privkey}" '
        if $role == "cdn" then
            .xray.cdnCertHostname = $hostname |
            .xray.cdnCertSource = $source |
            .xray.cdnCertFullchain = $fullchain |
            .xray.cdnCertPrivkey = $privkey
        else
            .xray.cdnDownCertHostname = $hostname |
            .xray.cdnDownCertSource = $source |
            .xray.cdnDownCertFullchain = $fullchain |
            .xray.cdnDownCertPrivkey = $privkey
        end |
        .xray.port = 443
    ')"
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
    log_info "$(t ".${CUR_FILE}.cdn_direct.ready")" >&2
}

function handler_cdn_direct_cert() {
    local action="${1:-prepare}"
    local role role_action domain source managed_domain domain_key cdn_down
    local -a roles=(cdn)
    local -A renewed_domains=()

    cdn_down="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')" || return 1
    if [[ -n "${cdn_down}" ]]; then
        roles+=(cdnDown)
    fi
    for role in "${roles[@]}"; do
        role_action="${action}"
        source=''
        domain_key=''
        if [[ "${action}" == 'renew' ]]; then
            domain="$(echo "${SCRIPT_CONFIG}" | jq -r \
                --arg role "${role}" '.nginx[$role] // ""')" || return 1
            if [[ "${role}" == 'cdn' ]]; then
                source="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnCertSource // ""')" || return 1
            else
                source="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.cdnDownCertSource // ""')" || return 1
            fi
            if [[ "${source}" == '1' ]]; then
                managed_domain="$(acme_main_domain_for_name "${domain}" 2>/dev/null || true)"
                if [[ -n "${managed_domain}" ]]; then
                    domain_key="${managed_domain,,}"
                    if [[ -n "${renewed_domains[${domain_key}]:-}" ]]; then
                        role_action='install'
                    fi
                fi
            fi
        fi
        handler_cdn_direct_cert_role "${role_action}" "${role}" || return 1
        if [[ "${action}" == 'renew' && "${source:-}" == '1' ]]; then
            if [[ -z "${domain_key}" ]]; then
                managed_domain="$(acme_main_domain_for_name "${domain}" 2>/dev/null || true)"
                domain_key="${managed_domain,,}"
            fi
            [[ -z "${domain_key}" ]] || renewed_domains["${domain_key}"]=1
        fi
    done
}

function apply_cdn_down_direct_transaction() (
    local old_config="$1"
    local new_domain="$2"
    local new_acme_preexisting="$3"
    local acme_cert_dir="$4"
    local custom_cert_dir="$5"
    local acme_cert_dir_preexisting="$6"
    local custom_cert_dir_preexisting="$7"
    local backup='' runtime_state=missing xray_attempted=0 xray_active=0 xray_enabled=0
    local candidate_cert_dir kind
    local -A cert_flags=()

    function rollback_cdn_down_direct() {
        local state temp='' failed=0 had_chain had_key existed
        # Do not overwrite an editor's changes or remove a certificate that
        # a concurrently edited runtime could now reference.
        runtime_guard_assert_current || return 1
        state="$(firewall_rollback_config "${old_config}" "${SCRIPT_CONFIG}")" || return 1
        write_config "${state}" "${SCRIPT_CONFIG_PATH}" || return 1
        SCRIPT_CONFIG="${state}"
        if [[ "${runtime_state}" == file ]]; then
            temp="$(mktemp "${XRAY_CONFIG_PATH}.restore.XXXXXX")" || return 1
            if ! cp -p -- "${backup}/runtime.json" "${temp}" ||
                ! runtime_guard_assert_current || ! mv -fT -- "${temp}" "${XRAY_CONFIG_PATH}"; then
                rm -f -- "${temp}"
                return 1
            fi
        else
            runtime_guard_assert_current && rm -f -- "${XRAY_CONFIG_PATH}" || return 1
        fi
        if [[ "${xray_attempted}" == 1 ]]; then
            handler_restart refresh "${xray_active}" "${xray_enabled}" || return 1
        fi
        if [[ "${new_acme_preexisting}" == 0 && -n "${new_domain}" ]] &&
            acme_manages_certificate "${new_domain}"; then
            cleanup_acme_certificate_if_unused "${new_domain}" 1 || failed=1
        fi
        for candidate_cert_dir in "${acme_cert_dir}" "${custom_cert_dir}"; do
            [[ -n "${candidate_cert_dir}" && -d "${candidate_cert_dir}" ]] || continue
            [[ ! -L "${candidate_cert_dir}" && ! -L "${candidate_cert_dir%/*}" && ! -L "${CDN_XRAY_CERT_ROOT}" &&
                ! -L "${candidate_cert_dir}/fullchain.pem" && ! -L "${candidate_cert_dir}/privkey.pem" ]] || return 1
            kind="${candidate_cert_dir##*/}"
            read -r had_chain had_key <<<"${cert_flags[$kind]}"
            cert_restore_pair "${candidate_cert_dir}" "${backup}/${kind}" "${had_chain}" "${had_key}" || failed=1
            existed="${acme_cert_dir_preexisting}"
            [[ "${kind}" != custom ]] || existed="${custom_cert_dir_preexisting}"
            if [[ "${existed}" == 0 && "${failed}" == 0 ]]; then
                rmdir --ignore-fail-on-non-empty -- "${candidate_cert_dir}" || failed=1
            fi
        done
        handler_restore_certificate_renewal_hooks || failed=1
        return "${failed}"
    }

    function finish_cdn_down_direct_transaction() {
        local status="$1"
        txn_finish_enter ignore
        if txn_should_rollback && ! rollback_cdn_down_direct; then
            log_error "CDN downlink rollback failed. Recovery files retained at ${backup}" >&2
            exit 1
        fi
        [[ -z "${backup}" ]] || rm -rf -- "${backup}"
        exit "${status}"
    }

    txn_begin finish_cdn_down_direct_transaction
    runtime_guard_assert_current || return 1
    backup="$(mktemp -d "${SCRIPT_CONFIG_PATH}.cdn-down.XXXXXX")" || return 1
    cp -p -- "${SCRIPT_CONFIG_PATH}" "${backup}/script.json" || return 1
    if [[ -L "${XRAY_CONFIG_PATH}" ]]; then
        return 1
    elif [[ -f "${XRAY_CONFIG_PATH}" ]]; then
        runtime_state='file'
        cp -p -- "${XRAY_CONFIG_PATH}" "${backup}/runtime.json" || return 1
    elif [[ -e "${XRAY_CONFIG_PATH}" ]]; then
        return 1
    fi
    for candidate_cert_dir in "${acme_cert_dir}" "${custom_cert_dir}"; do
        [[ -n "${candidate_cert_dir}" ]] || continue
        [[ ! -L "${candidate_cert_dir}" && ! -L "${candidate_cert_dir%/*}" && ! -L "${CDN_XRAY_CERT_ROOT}" ]] || return 1
        kind="${candidate_cert_dir##*/}"
        mkdir -- "${backup}/${kind}" || return 1
        cert_flags[$kind]="$(cert_backup_pair "${candidate_cert_dir}" "${backup}/${kind}")" || return 1
    done

    systemctl -q is-active xray && xray_active=1
    systemctl -q is-enabled xray && xray_enabled=1
    txn_mark_mutation
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg domain "${new_domain}" '
        .nginx.certificates //= {} |
        .nginx.cdnDown = $domain |
        .nginx.certificates.cdnDown = {hostname:"",source:"",fullchain:"",privkey:""} |
        .xray.cdnDownCertHostname = "" |
        .xray.cdnDownCertSource = "" |
        .xray.cdnDownCertFullchain = "" |
        .xray.cdnDownCertPrivkey = ""
    ')" || return 1
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
    if [[ -n "${new_domain}" ]]; then
        handler_cdn_direct_cert_role 'prepare' 'cdnDown' || return 1
    fi
    handler_xray_config 1 || return 1
    xray_attempted=1
    handler_restart refresh "${xray_active}" "${xray_enabled}" || return 1
    handler_restore_certificate_renewal_hooks || return 1
    runtime_guard_assert_current || return 1
    txn_commit
    return 0
)

function handler_change_cdn_down_direct() {
    local old_config="${SCRIPT_CONFIG}"
    local old_domain new_domain
    local new_acme_preexisting=0
    local acme_cert_dir='' custom_cert_dir=''
    local acme_cert_dir_preexisting=0 custom_cert_dir_preexisting=0

    old_domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')"
    exec_read 'cdn-down' || return 1
    new_domain="${CONFIG_DATA['cdn-down']:-}"
    [[ "${new_domain,,}" != "${old_domain,,}" ]] || return 0

    if [[ -n "${new_domain}" ]]; then
        acme_manages_certificate "${new_domain}" && new_acme_preexisting=1
        acme_cert_dir="$(get_cdn_direct_cert_dir "${new_domain}" '1')" || return 1
        custom_cert_dir="$(get_cdn_direct_cert_dir "${new_domain}" '2')" || return 1
        [[ -e "${acme_cert_dir}" ]] && acme_cert_dir_preexisting=1
        [[ -e "${custom_cert_dir}" ]] && custom_cert_dir_preexisting=1
    fi

    if ! apply_cdn_down_direct_transaction \
        "${old_config}" "${new_domain}" "${new_acme_preexisting}" \
        "${acme_cert_dir}" "${custom_cert_dir}" \
        "${acme_cert_dir_preexisting}" "${custom_cert_dir_preexisting}"; then
        SCRIPT_CONFIG="$(jq '.' "${SCRIPT_CONFIG_PATH}" 2>/dev/null || printf '%s\n' "${old_config}")"
        log_error "$(t ".${CUR_FILE}.cdn_split.config_fail")" >&2
        return 1
    fi

    SCRIPT_CONFIG="$(jq '.' "${SCRIPT_CONFIG_PATH}")" || return 1
    handler_cleanup_previous_sites "${old_config}" || log_warn "$(t '.main.old_sites_cleanup_failed')" >&2
    log_info "$(t ".${CUR_FILE}.cdn_split.updated")" >&2
}

function handler_change_cdn_down_nginx() {
    local old_domain
    old_domain="$(jq -r '.nginx.cdnDown // ""' <<<"${SCRIPT_CONFIG}")" || return 1
    exec_read 'cdn-down' || return 1
    [[ "${CONFIG_DATA[cdn-down]:-}" != "${old_domain}" ]] || return 0
    if ! handler_change_domain cdnDown n y apply; then
        log_error "$(t ".${CUR_FILE}.cdn_split.config_fail")" >&2
        return 1
    fi
    log_info "$(t ".${CUR_FILE}.cdn_split.updated")" >&2
}

# Compare actual deployments across a committed switch. A domain may move
# between roles or backends, and only direct CDN separates sources on disk.
function web_certificate_bindings() {
    local state="$1" tag
    tag="$(protocol_tag_with_retained_nginx "${state}")" || return 1
    jq -ce --arg tag "${tag,,}" '
        . as $cfg |
        [ (if $tag == "sni" then "domain","cdn"
           elif $tag == "cdn" then "cdn","cdnDown" else empty end) as $role |
          ($cfg.nginx[$role] // "") as $host | select($host != "") |
          if $tag == "cdn" and $cfg.xray.cdnBackend == "xray" then
              ($role + "Cert") as $prefix |
              {backend:"xray", host:$host, hostname:$cfg.xray[$prefix+"Hostname"],
               source:$cfg.xray[$prefix+"Source"]}
          else
              ($cfg.nginx.certificates[$role] // {}) + {backend:"nginx",host:$host}
          end | .source = ((.source // "") | tostring)
        ]' <<<"${state}"
}

function cleanup_previous_web_binding() {
    local binding="$1" active="$2" sources="$3" mode="$4"
    local host backend source hostname dir path keep=0
    host="$(jq -er '.host' <<<"${binding}")" || return 1
    valid_domain_filename "${host}" || return 1
    backend="$(jq -er '.backend' <<<"${binding}")" || return 1
    source="$(jq -r '.source' <<<"${binding}")" || return 1
    hostname="$(jq -r '.hostname // ""' <<<"${binding}")" || return 1
    local disposition
    disposition="$(jq -er --argjson old "${binding}" '
        map(select((.host | ascii_downcase) == ($old.host | ascii_downcase)
            and .backend == $old.backend)) |
        if any(.[]; .source == $old.source) then "unchanged"
        elif length > 0 and $old.backend == "nginx" then "replaced"
        else "removed" end' <<<"${active}")" || return 1
    [[ "${disposition}" != unchanged ]] || return 0
    [[ "${disposition}" != replaced ]] || keep=1
    if [[ "${mode}" == all && "${backend}" == nginx && "${keep}" == 0 ]]; then
        nginx_site_can_replace "${host}" || return 1
        rm -f -- "${NGINX_CONFIG_DIR}/sites-enabled/${host}.conf" \
            "${NGINX_CONFIG_DIR}/sites-available/${host}.conf" || return 1
    fi
    cleanup_acme_certificate_if_unused "${host}" "${source}" "${hostname}" "${sources}" || return 1
    [[ "${mode}" == all && "${keep}" == 0 && "${source}" =~ ^[12]$ &&
        "${hostname,,}" == "${host,,}" ]] || return 0
    # A custom input may itself live inside a former deployment or ACME
    # record. Retain its pair, including when reached via a symlink.
    if [[ "${backend}" == nginx ]]; then
        dir="${NGINX_CONFIG_DIR}/certs/${host}"
    else
        dir="$(get_cdn_direct_cert_dir "${host}" "${source}")" || return 1
    fi
    [[ ! -L "${dir}" && ! -L "${dir%/*}" && ! -L "${dir%/*/*}" ]] || return 1
    while IFS= read -r path; do
        [[ -n "${path}" ]] || continue
        if [[ "${path}" == "${dir}/"* || "${path}" -ef "${dir}/fullchain.pem" ||
              "${path}" -ef "${dir}/privkey.pem" ]]; then
            return 0
        fi
    done <<<"${sources}"
    [[ -d "${dir}" ]] || return 0
    rm -f -- "${dir}/fullchain.pem" "${dir}/privkey.pem" || return 1
    rmdir --ignore-fail-on-non-empty -- "${dir}" || return 1
    if [[ "${backend}" == xray ]]; then
        rmdir --ignore-fail-on-non-empty -- "${dir%/*}" || return 1
    fi
    return 0
}

function handler_cleanup_previous_sites() {
    local previous="$1" mode="${2:-all}" old active sources binding status=0
    old="$(web_certificate_bindings "${previous}")" || return 1
    [[ "${old}" != '[]' ]] || return 0
    active="$(web_certificate_bindings "${SCRIPT_CONFIG}")" || return 1
    sources="$(jq -r '
        (.nginx.certificates[]? | .fullchain,.privkey),
        (.xray | .cdnCertFullchain,.cdnCertPrivkey,.cdnDownCertFullchain,
            .cdnDownCertPrivkey,.hy2CertFullchain,.hy2CertPrivkey)
        | strings | select(length > 0)' <<<"${previous}
${SCRIPT_CONFIG}")" || return 1
    while IFS= read -r binding; do
        cleanup_previous_web_binding "${binding}" "${active}" "${sources}" "${mode}" || status=1
    done < <(jq -c '.[]' <<<"${old}")
    return "${status}"
}

# =============================================================================
# 函数名称: handler_hy2_cert
# 功能描述: 处理 HY2 协议的证书申请与安装。
#           1. 根据证书来源 (acme域名/acme IP/自定义路径) 申请或安装证书。
#           2. 使用 acme.sh standalone 模式 (临时监听80端口) 申请证书。
#           3. 配置证书自动续签 (域名90天/IP 5天)。
# 参数: 无
# 返回值: 0-成功 1-失败
# =============================================================================
function handler_hy2_cert() {
    local CERT_SOURCE="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertSource // ""')"
    local CERT_DOMAIN="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertDomain // ""')"
    local ACCOUNT_EMAIL="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.ca // ""')"
    local CERT_ACME_DOMAIN="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertAcmeDomain // ""')"
    local CERT_DIR=''
    local certificate_ready=0
    local acme_status=0

    case "${CERT_SOURCE}" in
    1)
        exec_check '--domain-format' "${CERT_DOMAIN}" >/dev/null 2>&1 || return 1
        ;;
    2)
        exec_check '--ip' "${CERT_DOMAIN}" >/dev/null 2>&1 || return 1
        ;;
    3)
        [[ -n "${CERT_DOMAIN}" && "${CERT_DOMAIN}" != *$'\n'* ]] || return 1
        ;;
    *)
        log_error "$(t ".${CUR_FILE}.hy2_cert.source_invalid")" >&2
        return 1
        ;;
    esac
    CERT_DIR="$(get_hy2_cert_dir "${CERT_DOMAIN}" "${CERT_SOURCE}")" || return 1

    # 证书成功后由 Xray 配置阶段统一开放端口，避免失败时残留规则或重复添加。
    case "${CERT_SOURCE}" in
    1|2)
        # acme.sh 申请证书 (standalone 模式)
        # 非首次安装时，检测已有证书并询问用户
        local cert_reuse_choice
        cert_reuse_choice="$(prompt_cert_reuse "${CERT_DOMAIN}" "xray" "${CERT_SOURCE}")" || return 1

        if [[ "${cert_reuse_choice}" != "new" ]]; then
            # 用户选择复用已有证书
            log_info "$(t ".${CUR_FILE}.cert_reuse.reusing")" >&2
            mkdir -p "${CERT_DIR}"
            local reuse_acme_domain="${cert_reuse_choice}"
            local managed_reuse_acme_domain=''
            if [[ "${cert_reuse_choice}" == "xray-certs" ||
                "${cert_reuse_choice}" == "legacy-xray-certs" ]]; then
                reuse_acme_domain="${CERT_DOMAIN}"
                if [[ -n "${CERT_ACME_DOMAIN}" ]]; then
                    local covered_main=''
                    covered_main="$(acme_main_domain_for_name "${CERT_DOMAIN}" 2>/dev/null || true)"
                    if [[ -n "${covered_main}" && "${covered_main,,}" == "${CERT_ACME_DOMAIN,,}" ]]; then
                        reuse_acme_domain="${CERT_ACME_DOMAIN}"
                    fi
                fi
            fi
            # Automatic certificate sources may only reuse a certificate that
            # still has a matching ECC record in acme.sh. Reinstalling it here
            # also rebinds the renewal target and reload hook to this isolated
            # HY2 directory instead of leaving an old fixed-path hook behind.
            managed_reuse_acme_domain="$(acme_main_domain_for_name "${reuse_acme_domain}" 2>/dev/null || true)"
            if [[ -z "${managed_reuse_acme_domain}" ]] ||
                ! install_acme_xray_certificate \
                    "${managed_reuse_acme_domain}" "${CERT_DOMAIN}" "${CERT_DIR}"; then
                log_error "$(t ".${CUR_FILE}.hy2_cert.apply_fail")" >&2
                return 1
            fi
            CERT_ACME_DOMAIN="${managed_reuse_acme_domain}"
            if [[ ! -r "${CERT_DIR}/fullchain.pem" || ! -r "${CERT_DIR}/privkey.pem" ]]; then
                log_error "$(t ".${CUR_FILE}.hy2_cert.apply_fail")" >&2
                return 1
            fi
            if ! validate_cdn_direct_certificate \
                    "${CERT_DIR}/fullchain.pem" \
                    "${CERT_DIR}/privkey.pem" \
                    "${CERT_DOMAIN}"; then
                log_error "$(t ".${CUR_FILE}.hy2_cert.name_mismatch")" >&2
                return 1
            fi
            set_xray_certificate_permissions "${CERT_DIR}" || return 1
            certificate_ready=1
            log_info "$(t ".${CUR_FILE}.cert_reuse.reuse_ok")" >&2
        else
            # 用户选择重新申请证书
            local previous_cert_fingerprint=''
            local installed_cert_fingerprint=''
            if [[ -r "${CERT_DIR}/fullchain.pem" ]]; then
                previous_cert_fingerprint="$(certificate_sha256_fingerprint "${CERT_DIR}/fullchain.pem" || true)"
            fi
            if ! exec_check '--email' "${ACCOUNT_EMAIL}"; then
                log_error "$(t ".${CUR_FILE}.hy2_cert.email_invalid")" >&2
                return 1
            fi
            # 确保 acme.sh 已安装（安装三步统一走 ssl.sh，与主菜单同一入口）
            if [[ ! -e "${ACME_PATH}" ]] &&
                ! handler_ssl_install; then
                log_error "$(t ".${CUR_FILE}.hy2_cert.apply_fail")" >&2
                return 1
            fi

            # 创建证书存储目录
            mkdir -p "${CERT_DIR}" || return 1

            log_config "$(t ".${CUR_FILE}.hy2_cert.applying")" >&2

            if [[ "${CERT_SOURCE}" == "1" ]]; then
                # 域名证书: 使用 standalone 模式 (临时监听80端口), ZeroSSL
                if run_with_nginx_temporarily_stopped \
                    run_with_debug_retry report_cert_retry \
                    "${ACME_PATH}" --issue -d "${CERT_DOMAIN}" \
                    --standalone \
                    --keylength ec-256 \
                    --accountkeylength ec-256 \
                    --accountemail "${ACCOUNT_EMAIL}" \
                    --server zerossl \
                    --force; then
                    acme_status=0
                else
                    acme_status=$?
                fi
                if [[ "${acme_status}" -ne 0 ]]; then
                    if [[ "${acme_status}" -eq 90 ]]; then
                        log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_stop_fail")" >&2
                    elif [[ "${acme_status}" -eq 91 ]]; then
                        log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_restore_fail")" >&2
                    fi
                    log_error "$(t ".${CUR_FILE}.hy2_cert.apply_fail")" >&2
                    return 1
                fi
            else
                # IP 证书: Let's Encrypt + shortlived profile (仅此 profile 支持 IP 标识符)
                # 证书有效期短 (约一周)，--days 3 设置每 3 天检查续签
                if run_with_nginx_temporarily_stopped \
                    run_with_debug_retry report_cert_retry \
                    "${ACME_PATH}" --issue -d "${CERT_DOMAIN}" \
                    --standalone \
                    --keylength ec-256 \
                    --accountemail "${ACCOUNT_EMAIL}" \
                    --server letsencrypt \
                    --certificate-profile shortlived \
                    --days 3 \
                    --force; then
                    acme_status=0
                else
                    acme_status=$?
                fi
                if [[ "${acme_status}" -ne 0 ]]; then
                    if [[ "${acme_status}" -eq 90 ]]; then
                        log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_stop_fail")" >&2
                    elif [[ "${acme_status}" -eq 91 ]]; then
                        log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_restore_fail")" >&2
                    fi
                    log_error "$(t ".${CUR_FILE}.hy2_cert.apply_fail")" >&2
                    return 1
                fi
            fi

            log_info "$(t ".${CUR_FILE}.hy2_cert.apply_ok")" >&2

            # 安装证书到 Xray 目录
            CERT_ACME_DOMAIN="$(acme_main_domain_for_name "${CERT_DOMAIN}" 2>/dev/null || true)"
            [[ -n "${CERT_ACME_DOMAIN}" ]] || return 1
            install_acme_xray_certificate \
                "${CERT_ACME_DOMAIN}" "${CERT_DOMAIN}" "${CERT_DIR}" || {
                log_error "$(t ".${CUR_FILE}.hy2_cert.apply_fail")" >&2
                return 1
            }

            if ! validate_cdn_direct_certificate \
                    "${CERT_DIR}/fullchain.pem" \
                    "${CERT_DIR}/privkey.pem" \
                    "${CERT_DOMAIN}"; then
                log_error "$(t ".${CUR_FILE}.hy2_cert.apply_fail")" >&2
                return 1
            fi
            installed_cert_fingerprint="$(certificate_sha256_fingerprint "${CERT_DIR}/fullchain.pem" || true)"
            if [[ -z "${installed_cert_fingerprint}" ||
                ( -n "${previous_cert_fingerprint}" &&
                    "${installed_cert_fingerprint}" == "${previous_cert_fingerprint}" ) ]]; then
                # A "new" request must actually install the newly issued
                # certificate. Otherwise an old valid pair can hide an ACME
                # client that printed an error but returned success.
                log_error "$(t ".${CUR_FILE}.hy2_cert.apply_fail")" >&2
                return 1
            fi

            set_xray_certificate_permissions "${CERT_DIR}" || return 1
            certificate_ready=1

            log_info "$(t ".${CUR_FILE}.hy2_cert.install_ok")" >&2

        fi # 结束 cert_reuse_choice 判断
        ;;
    3)
        # 自定义证书: 不需要 acme.sh
        local CUSTOM_FULLCHAIN="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertFullchain')"
        local CUSTOM_PRIVKEY="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.hy2CertPrivkey')"

        if ! validate_cdn_direct_certificate \
                "${CUSTOM_FULLCHAIN}" "${CUSTOM_PRIVKEY}" "${CERT_DOMAIN}"; then
            log_error "$(t ".${CUR_FILE}.hy2_cert.pair_invalid")" >&2
            return 1
        fi

        # 证书与私钥作为一对原子替换，避免第二个复制失败后留下不匹配文件。
        if ! install_custom_xray_certificate_pair_in_place \
                "${CUSTOM_FULLCHAIN}" "${CUSTOM_PRIVKEY}" "${CERT_DOMAIN}" \
                "${CERT_DIR}"; then
            log_error "$(t ".${CUR_FILE}.hy2_cert.path_invalid")" >&2
            return 1
        fi

        certificate_ready=1

        log_info "$(t ".${CUR_FILE}.hy2_cert.install_ok")" >&2
        ;;
    *)
        return 1
        ;;
    esac

    # Only an installed and validated certificate may unlock Xray config
    # generation. This explicit gate prevents an unexpected ACME fallthrough
    # from being treated as success by any caller.
    [[ "${certificate_ready}" -eq 1 ]] || return 1
    if [[ "${CERT_SOURCE}" =~ ^[12]$ ]]; then
        log_config "$(t ".${CUR_FILE}.hy2_cert.cron_setup")" >&2
    fi
    if ! configure_hy2_ip_renewal_cron "${CERT_SOURCE}" "${CERT_ACME_DOMAIN}"; then
        log_error "$(t ".${CUR_FILE}.hy2_cert.cron_fail")" >&2
        return 1
    fi
    if [[ "${CERT_SOURCE}" =~ ^[12]$ ]]; then
        # Domain certificates use acme.sh's normal renewal job. IP
        # certificates additionally use the script-owned short-lived job.
        log_info "$(t ".${CUR_FILE}.hy2_cert.cron_ok")" >&2
    fi
    if [[ "${CERT_SOURCE}" =~ ^[12]$ ]]; then
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq \
            --arg acme_domain "${CERT_ACME_DOMAIN}" \
            '.xray.hy2CertAcmeDomain = $acme_domain')"
    else
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '.xray.hy2CertAcmeDomain = ""')"
    fi
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
}

# =============================================================================
# 函数名称: handler_prepare_protocol_services
# 功能描述: 按协议准备 Nginx/Web 服务，SNI 与 CDN 使用独立分支。
# 参数:
#   $1: web - Web 服务类型 (normal, v3, v4)
# 返回值: 无 (通过调用其他函数执行操作)
# =============================================================================
function handler_prepare_protocol_services() {
    # 从脚本配置中读取当前配置标签
    local CONFIG_TAG="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag')"
    local web="${1}" # 获取 Web 服务类型参数
    if [[ "${CONFIG_TAG,,}" == 'cdn' ]]; then
        validate_cdn_split_domains || return 1
    fi
    if ! current_protocol_uses_nginx; then
        # Keep the old Nginx/Cloudreve stack online until the replacement
        # runtime JSON has passed validation. handler_restart performs the
        # listener handoff. The caller retires Cloudreve after commit.
        return 0
    fi

    validate_protocol_port_conflicts || return 1
    require_managed_nginx || return 1
    # Nginx 的 TCP 80 同时用于 HTTP-01 和重定向，须在首次申请证书前可用。
    # 安装事务会在签发或后续启动失败时按账本差集撤销本次新增规则。
    log_tip "$(t '.firewall.check_cloud')" >&2
    firewall_owned_open nginx 80 tcp || return 1
    if xray_runtime_conflicts_with_nginx && systemctl -q is-active xray; then
        if ! systemctl -q stop xray; then
            log_error "$(t ".${CUR_FILE}.cdn_direct.release_port_fail")" >&2
            return 1
        fi
    fi

    case "${CONFIG_TAG,,}" in
    sni)
        handler_change_domain 'domain' 'n' 'n' || return 1
        handler_change_domain 'cdn' 'n' 'n' || return 1
        handler_web "${web}" 'n' || return 1
        ;;
    cdn)
        # 从 SNI 切换到纯 CDN 时，旧直连站点不能继续被 Nginx 加载。
        local stale_domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.domain // ""')"
        if [[ -n "${stale_domain}" ]] && nginx_site_is_managed "${stale_domain}"; then
            rm -f -- "${NGINX_CONFIG_DIR}/sites-enabled/${stale_domain}.conf" || return 1
        fi
        handler_change_domain 'cdn' 'n' 'n' || return 1
        local cdn_down_domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')"
        if [[ -n "${cdn_down_domain}" ]]; then
            handler_change_domain 'cdnDown' 'n' 'n' || return 1
        fi
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '.nginx.domain = ""')"
        write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
        handler_web "${web}" 'n' || return 1
        ;;
    esac
}

# =============================================================================
# 函数名称: handler_xray_version
# 功能描述: 处理 Xray 版本配置。
#           1. 根据输入参数确定 Xray 版本。
#           2. 从 GitHub API 获取最新版本或自定义版本。
#           3. 将版本信息更新到脚本配置中，或仅解析并输出具体版本。
# 参数:
#   $1: xray_version - 版本指定 ("latest", "custom", 或具体版本号)，默认为 release
#   $2: persist - 是否写入脚本配置，默认为 y；传入 n 时只输出具体版本
# 返回值: persist=n 时输出具体版本；否则将版本写入脚本配置
# =============================================================================
function normalize_xray_version() {
    local version="${1:-}"

    [[ "${version}" =~ ^[vV]?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$ ]] || return 1
    version="${version#[vV]}"
    printf 'v%s\n' "${version}"
}

function fetch_xray_release_tag() {
    local mode="$1"
    local use_proxy="${2:-n}"
    local api_url='' proxy_url='' release_data='' tag='' effective_url=''

    case "${mode}" in
    latest) api_url='https://api.github.com/repos/XTLS/Xray-core/releases' ;;
    release) api_url='https://api.github.com/repos/XTLS/Xray-core/releases/latest' ;;
    *) return 1 ;;
    esac

    local -a urls=()
    if [[ "${use_proxy}" == 'y' ]]; then
        urls+=("https://gh-proxy.com/${api_url}" "${api_url}")
    else
        urls+=("${api_url}")
    fi

    for proxy_url in "${urls[@]}"; do
        if release_data="$(curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 "${proxy_url}" 2>/dev/null)"; then
            if [[ "${mode}" == 'latest' ]]; then
                tag="$(jq -er '[.[] | select(.draft != true)][0].tag_name | strings' <<<"${release_data}" 2>/dev/null || true)"
            else
                tag="$(jq -er '.tag_name | strings' <<<"${release_data}" 2>/dev/null || true)"
            fi
            if [[ -n "${tag}" ]]; then
                printf '%s\n' "${tag}"
                return 0
            fi
        fi
    done

    if [[ "${mode}" == 'release' && "${use_proxy}" == 'y' ]]; then
        effective_url="$(curl -fsSLI --retry 2 --connect-timeout 15 --max-time 30 -o /dev/null -w '%{url_effective}\n' \
            'https://gh-proxy.com/https://github.com/XTLS/Xray-core/releases/latest' 2>/dev/null || true)"
        tag="$(sed -nE 's#.*/releases/tag/(v?[^/?#]+).*#\1#p' <<<"${effective_url}")"
        if [[ -n "${tag}" ]]; then
            printf '%s\n' "${tag}"
            return 0
        fi
    fi
    return 1
}

function handler_xray_version() {
    local xray_version="${1:-release}"
    local persist="${2:-y}"
    local use_proxy=''
    use_proxy="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.githubProxy // "n"')"
    # 根据版本指定参数确定具体版本
    case "${xray_version,,}" in
    latest)
        # 获取最新的 Xray 版本
        if ! CONFIG_DATA['version']="$(fetch_xray_release_tag 'latest' "${use_proxy,,}")"; then
            _error "$(t ".${CUR_FILE}.xray_version.fetch_fail")"
        fi
        ;;
    custom)
        # 读取用户自定义的版本
        exec_read 'version' || return 1
        ;;
    release | '')
        # 获取最新的 release 版本
        if ! CONFIG_DATA['version']="$(fetch_xray_release_tag 'release' "${use_proxy,,}")"; then
            _error "$(t ".${CUR_FILE}.xray_version.fetch_fail")"
        fi
        ;;
    *)
        CONFIG_DATA['version']="${xray_version}"
        ;;
    esac
    if ! CONFIG_DATA['version']="$(normalize_xray_version "${CONFIG_DATA['version']:-}")"; then
        _error "$(t ".${CUR_FILE}.xray_version.fetch_fail")"
    fi
    if [[ "${persist,,}" == 'n' ]]; then
        printf '%s\n' "${CONFIG_DATA['version']}"
        return 0
    fi
    # 更新脚本配置中的 Xray 版本
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg xray "${CONFIG_DATA['version']}" '.xray.version = $xray')"
    # 将更新后的脚本配置写入文件
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
}

function cleanup_stale_xray_firewall_rules() {
    local listeners expected_keys
    local stale_rules active_rules rule port protocol transfer_feature still_used already_tracked
    local kept_rules='[]' had_failure=0 updated_config

    listeners="$(public_firewall_ports)" || return 1
    [[ -n "${listeners}" ]] || return 0
    expected_keys="$(jq -Rn '[inputs | split("\t") |
        {feature:.[0], port:(.[1] | tonumber), protocol:.[2]}]' <<<"${listeners}")" || return 1

    # 不支持 Reverse 的新协议会自动关闭它。等新服务已健康再收回未交接的旧规则，
    # 避免安装回滚时旧 Reverse 失去放行。
    stale_rules="$(jq -c --argjson expected "${expected_keys}" '
        [(.xray.firewallRules // [])[] as $rule |
            select((($rule.feature | IN("xray", "nginx")) or ($rule.feature | startswith("node:")) or
                ($rule.feature == "reverse" and ((.xray.reverse // 0) | tonumber) != 1)) and
                (any($expected[]; .feature == $rule.feature and .port == $rule.port and .protocol == $rule.protocol) | not)) |
            $rule]
    ' <<<"${SCRIPT_CONFIG}")" || return 1
    [[ "${stale_rules}" != '[]' ]] || return 0

    active_rules="$(jq -c --argjson stale "${stale_rules}" '
        [(.xray.firewallRules // [])[] as $rule |
            select(any($stale[];
                .feature == $rule.feature and .backend == $rule.backend and
                .port == $rule.port and .protocol == $rule.protocol
            ) | not) |
            $rule]
    ' <<<"${SCRIPT_CONFIG}")" || return 1

    while IFS= read -r rule; do
        [[ -n "${rule}" ]] || continue
        port="$(jq -r '.port' <<<"${rule}")" || {
            had_failure=1
            kept_rules="$(jq --argjson r "${rule}" '. + [$r]' <<<"${kept_rules}")" || true
            continue
        }
        protocol="$(jq -r '.protocol' <<<"${rule}")" || {
            had_failure=1
            kept_rules="$(jq --argjson r "${rule}" '. + [$r]' <<<"${kept_rules}")" || true
            continue
        }
        transfer_feature="$(jq -r --argjson p "${port}" --arg proto "${protocol}" \
            '([.[] | select(.port == $p and .protocol == $proto)][0].feature) // ""' <<<"${expected_keys}")" || transfer_feature=''
        if [[ -n "${transfer_feature}" ]]; then
            already_tracked="$(jq --arg f "${transfer_feature}" --argjson p "${port}" --arg proto "${protocol}" \
                'any(.[]; .feature == $f and .port == $p and .protocol == $proto)' <<<"${active_rules}")" || already_tracked='false'
            if [[ "${already_tracked}" != 'true' ]]; then
                kept_rules="$(jq --argjson r "${rule}" --arg f "${transfer_feature}" '. + [($r | .feature = $f)]' <<<"${kept_rules}")" || true
            fi
            continue
        fi
        still_used="$(jq --argjson p "${port}" --arg proto "${protocol}" \
            'any(.[]; .port == $p and .protocol == $proto)' <<<"${active_rules}")" || still_used='true'
        if [[ "${still_used}" == 'true' ]]; then
            continue
        fi
        if ! firewall_rule_remove "${rule}"; then
            had_failure=1
            kept_rules="$(jq --argjson r "${rule}" '. + [$r]' <<<"${kept_rules}")" || true
        fi
    done < <(jq -c '.[]' <<<"${stale_rules}")

    updated_config="$(jq --argjson active "${active_rules}" --argjson kept "${kept_rules}" '
        .xray.firewallRules = (($active + $kept) | unique_by([.feature,.port,.protocol]))
    ' <<<"${SCRIPT_CONFIG}")" || return 1
    if [[ "${updated_config}" != "${SCRIPT_CONFIG}" ]]; then
        SCRIPT_CONFIG="${updated_config}"
        write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
    fi
    return "${had_failure}"
}

# =============================================================================
# 函数名称: handler_change_xray_port
# 功能描述: 修改 Xray 端口配置。
# 参数: 无
# 返回值: 无 (直接修改 SCRIPT_CONFIG 全局变量)
# =============================================================================
function handler_change_xray_port() {
    # 默认端口
    local XRAY_PORT="443"
    # 获取配置标签
    local CONFIG_TAG="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag')"
    local previous_script_config="${SCRIPT_CONFIG}" previous_xray_config

    if [[ "${CONFIG_TAG,,}" == mkcp ]] && script_uses_xdns; then
        log_tip "$(t '.handler.xdns.fixed')" >&2
        return 1
    fi
    if ! protocol_reads_public_port "${CONFIG_TAG}"; then
        log_tip "$(t ".${CUR_FILE}.port.fixed")" >&2
        return 1
    fi

    # 读取端口
    exec_read 'port' || return 1

    # 根据配置标签处理端口
    case "${CONFIG_TAG,,}" in
    mkcp)
        # 输入为空，则默认为 mKCP 生成随机端口
        XRAY_PORT="$(generate_unique_multi_port "${CONFIG_DATA['port']:-}" 'mKCP')" || return 1
        ;;
    *)
        # 输入为空，则使用默认端口
        XRAY_PORT="${CONFIG_DATA['port']:-${XRAY_PORT}}"
        validate_feature_port_conflict "${XRAY_PORT}" xray "${CONFIG_TAG}" || return 1
        ;;
    esac

    # 更新脚本配置中的 Xray 端口
    previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")" || return 1
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --argjson port "${XRAY_PORT}" '.xray.port = $port')" || return 1
    apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh || return 1
    if ! cleanup_stale_xray_firewall_rules; then
        log_warn 'Failed to remove stale firewall rules after port change.' >&2
    fi
}

function xray_binary_version_matches() {
    local expected_version="${1:-}"
    local output actual_version

    [[ -n "${expected_version}" && -x "${XRAY_BIN_PATH}" ]] || return 1
    output="$("${XRAY_BIN_PATH}" -version 2>&1)" || return 1
    actual_version="$(sed -nE '1{s/^Xray[[:space:]]+v?([^[:space:]]+).*/\1/p;}' <<<"${output}")"
    [[ -n "${actual_version}" ]] || return 1
    expected_version="${expected_version#v}"
    expected_version="${expected_version#V}"
    actual_version="${actual_version#v}"
    actual_version="${actual_version#V}"
    [[ "${actual_version}" == "${expected_version}" ]]
}

function restore_xray_binary_snapshot() {
    local snapshot_dir="$1"
    local binary_existed="$2"

    if [[ "${binary_existed}" -eq 1 ]]; then
        [[ -e "${snapshot_dir}/xray" || -L "${snapshot_dir}/xray" ]] || return 1
        mv -fT -- "${snapshot_dir}/xray" "${XRAY_BIN_PATH}" || return 1
    else
        rm -f -- "${XRAY_BIN_PATH}" || return 1
    fi
    rmdir -- "${snapshot_dir}" 2>/dev/null || true
}

function restore_xray_install_snapshot() {
    local snapshot_dir="$1" binary_existed="$2"
    local was_active="$3" was_enabled="$4"
    local restore_status=0 service_query_status=0 original_pid="${5:-}" keep_running=0

    # The upstream installer can stop the old daemon or start the replacement
    # before it reports failure. Stop that process before putting the old binary
    # back, then restore the service's previous active/enabled state explicitly.
    if systemctl -q is-active xray; then
        if [[ "${original_pid}" =~ ^[1-9][0-9]*$ &&
            "$(systemctl show -p MainPID --value xray.service 2>/dev/null)" == "${original_pid}" ]]; then
            # --manually-restart-later left the original daemon in memory.
            # It may have no usable config.json to restart from.
            keep_running=1
        elif ! systemctl -q stop xray; then
            echo "Xray install rollback could not stop the replacement service; binary recovery data retained at: ${snapshot_dir}" >&2
            return 1
        fi
    else
        service_query_status=$?
        # is-active: 3 = inactive/failed, 4 = unknown/missing unit. A missing
        # unit is expected after an interrupted first installation, while it
        # cannot establish that an existing daemon was safely stopped.
        if [[ "${service_query_status}" -ne 3 ]] &&
            ! { [[ "${service_query_status}" -eq 4 && "${binary_existed}" -eq 0 &&
                "${was_active}" -eq 0 && "${was_enabled}" -eq 0 ]]; }; then
            echo "Xray install rollback could not determine the service state; binary recovery data retained at: ${snapshot_dir}" >&2
            return 1
        fi
    fi
    if ! restore_xray_binary_snapshot "${snapshot_dir}" "${binary_existed}"; then
        log_error "$(t ".${CUR_FILE}.gh_proxy.binary_restore_fail") ${snapshot_dir}" >&2
        return 1
    fi
    if [[ "${was_enabled}" -eq 1 ]]; then
        if ! systemctl -q is-enabled xray && ! systemctl -q enable xray; then
            restore_status=1
        fi
    elif systemctl -q is-enabled xray && ! systemctl -q disable xray; then
        restore_status=1
    fi
    if [[ "${was_active}" == 1 && "${keep_running}" == 0 ]]; then
        systemctl reset-failed xray 2>/dev/null || true
        if ! systemctl -q start xray || ! systemctl -q is-active xray; then
            restore_status=1
        fi
    fi
    if [[ "${restore_status}" -ne 0 ]]; then
        echo 'Xray binary was restored, but its previous service state could not be fully recovered.' >&2
    fi
    return "${restore_status}"
}

function discard_xray_binary_snapshot() {
    local snapshot_dir="$1"

    [[ -n "${snapshot_dir}" ]] || return 0
    rm -f -- "${snapshot_dir}/xray" || return 1
    rmdir -- "${snapshot_dir}"
}

function fetch_xray_install_script() {
    local use_proxy="${1:-n}"
    local url="https://raw.githubusercontent.com/XTLS/Xray-install/${XRAY_INSTALL_COMMIT}/install-release.sh"
    local content digest

    [[ "${use_proxy}" != 'y' ]] || url="https://gh-proxy.com/${url}"
    if ! content="$(curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 "${url}")"; then
        log_error "$(t ".${CUR_FILE}.gh_proxy.fetch_fail")"
        return 1
    fi
    digest="$(printf '%s\n' "${content}" | sha256sum)" || return 1
    if [[ "${digest%% *}" != "${XRAY_INSTALL_SHA256}" ]]; then
        log_error "$(t ".${CUR_FILE}.gh_proxy.digest_mismatch")"
        return 1
    fi
    if [[ -z "${content}" ]] || ! bash -n <<<"${content}"; then
        log_error "$(t ".${CUR_FILE}.gh_proxy.invalid_script")"
        return 1
    fi
    # Verify the original bytes before applying the mirror URL substitutions.
    if [[ "${use_proxy}" == 'y' ]]; then
        content="$(printf '%s\n' "${content}" | sed 's|https://api\.github\.com|https://gh-proxy.com/https://api.github.com|g; s|https://github\.com|https://gh-proxy.com/https://github.com|g')" || return 1
    fi
    printf '%s\n' "${content}"
}

# =============================================================================
# 函数名称: handler_install
# 功能描述: 安装 Xray 核心。
#           1. 确定要安装的 Xray 版本。
#           2. 检查系统中是否已安装 Xray。
#           3. 如果未安装或强制安装，则从 Xray-install 脚本安装。
# 参数:
#   $1: xray_version - (可选) 要安装的 Xray 版本
#   $2: force_install - (可选) 是否强制安装 ('y' 表示强制)，默认为 'n'
#   $3: resolved_version - (可选) $1 已是具体版本，安装成功后再写入配置 ('y')
# 返回值: 无 (通过调用外部脚本执行安装)
# =============================================================================
# The pinned upstream creates an empty config only for a fresh config directory.
# Remove this known installer artifact so the first managed build starts from
# absence. Never use an arbitrary existing empty/malformed JSON as a baseline.
function cleanup_new_xray_installer_runtime() {
    local was_absent="$1"
    [[ "${was_absent}" == 1 ]] || return 0
    if [[ ! -e "${XRAY_CONFIG_PATH}" && ! -L "${XRAY_CONFIG_PATH}" ]]; then
        return 0
    fi
    if [[ -L "${XRAY_CONFIG_PATH}" || ! -f "${XRAY_CONFIG_PATH}" ]] ||
        ! jq -se 'length == 1 and .[0] == {}' "${XRAY_CONFIG_PATH}" >/dev/null 2>&1; then
        log_error 'The installer created unexpected runtime content; refusing to adopt or remove it.' >&2
        return 1
    fi
    rm -f -- "${XRAY_CONFIG_PATH}"
}

# Called only when the new binary has already rejected the original JSON.
# A legacy install can prove ownership by an exact, read-only reconstruction.
# Never let that check re-arm the caller's guard or adopt unverified routes.
function can_migrate_xray_outbounds() (
    local runtime="$1" snapshot
    jq -e 'any(.outbounds[];
        ((.tag == "warp" and .protocol == "socks") or ((.tag // "") | startswith("xray-script-relay-"))) and
        (.settings.servers? != null or .settings.vnext? != null))' <<<"${runtime}" >/dev/null 2>&1 || return 1
    snapshot="$(runtime_routing_snapshot "${runtime}")" || return 1
    if jq -e '.xray.runtimeRoutingSnapshot == null' <<<"${SCRIPT_CONFIG}" >/dev/null; then
        runtime_guard_disarm
        runtime_guard_preflight >/dev/null 2>&1 || return 1
    fi
    jq -e --argjson snapshot "${snapshot}" '.xray.runtimeRoutingSnapshot == $snapshot' <<<"${SCRIPT_CONFIG}" >/dev/null &&
        xray_requires_flat_outbounds
)

# The upstream installer normally starts the replacement with the old JSON.
# Defer that restart for an existing managed runtime. Validate the new core
# first, and keep the exact original bytes until activation and metadata commit.
function commit_xray_upgrade() {
    local stage="$1" state="$2" active="$3" enabled="$4"
    local runtime snapshot digest backup='' previous_digest="${_XRAY_RUNTIME_GUARD_RUNTIME_DIGEST}"
    local validation_output
    runtime_guard_assert_current || return 1
    runtime="$(cat -- "${XRAY_CONFIG_PATH}")" || return 1
    # Compatible custom JSON stays byte-for-byte intact. Never trust an
    # outbound just because its tag happens to match a script-generated one.
    if ! validation_output="$(validate_xray_runtime_config "${XRAY_CONFIG_PATH}" 2>&1)"; then
        if ! can_migrate_xray_outbounds "${runtime}"; then
            log_error "$(t '.handler.gh_proxy.incompatible_runtime')" >&2
            printf '%s\n' "${validation_output}" >&2
            return 1
        fi
        runtime="$(flatten_managed_outbounds "${runtime}")" || return 1
        snapshot="$(runtime_routing_snapshot "${runtime}")" || return 1
        state="$(jq --argjson snapshot "${snapshot}" '.xray.runtimeRoutingSnapshot = $snapshot' <<<"${state}")" || return 1
        write_config "${state}" "${stage}" || return 1
        digest="$(printf '%s\n' "${runtime}" | sha256sum)" || return 1
        backup="$(mktemp "${XRAY_CONFIG_PATH}.upgrade.XXXXXX")" || return 1
        if ! cp -p -- "${XRAY_CONFIG_PATH}" "${backup}" ||
            ! write_xray_runtime_config "${runtime}"; then
            rm -f -- "${backup}"
            return 1
        fi
        _XRAY_RUNTIME_GUARD_RUNTIME_DIGEST="${digest%% *}"
    fi
    if runtime_guard_assert_current && handler_restart refresh "${active}" "${enabled}" &&
        runtime_guard_assert_current && mv -fT -- "${stage}" "${SCRIPT_CONFIG_PATH}"; then
        SCRIPT_CONFIG="${state}"
        XRAY_CONFIG="${runtime}"
        [[ -z "${backup}" ]] || rm -f -- "${backup}"
        return 0
    fi
    if [[ -n "${backup}" ]]; then
        if [[ "$(runtime_guard_file_digest "${XRAY_CONFIG_PATH}")" == "${_XRAY_RUNTIME_GUARD_RUNTIME_DIGEST}" ]] &&
            mv -fT -- "${backup}" "${XRAY_CONFIG_PATH}"; then
            _XRAY_RUNTIME_GUARD_RUNTIME_DIGEST="${previous_digest}"
        else
            log_error "Xray runtime recovery copy retained at: ${backup}" >&2
        fi
    fi
    return 1
}

function handler_install() {
    local xray_version="${1:-}"   # 获取版本参数
    local force_install="${2:-n}" # 获取强制安装参数，默认为 'n'
    local resolved_version="${3:-n}"
    local staged_config='' staged_script_config=''
    local binary_snapshot_dir='' binary_parent='' binary_existed=0
    local service_was_active=0 service_was_enabled=0 service_query_status=0 service_pid=''
    local runtime_was_absent=0 installer_status=0
    local -a restart_options=()

    force_install="${force_install,,}"
    resolved_version="${resolved_version,,}"
    if [[ "${resolved_version}" == 'y' && "${force_install}" != 'y' ]]; then
        return 1
    fi
    # Direct callers may not have gone through main. Scope byte-only checks
    # to this install so a later incremental operation still verifies routing.
    if [[ "${_XRAY_RUNTIME_GUARD_ARMED:-0}" != 1 ]]; then
        local _XRAY_RUNTIME_GUARD_ARMED=0 _XRAY_RUNTIME_GUARD_RUNTIME_DIGEST _XRAY_RUNTIME_GUARD_SCRIPT_DIGEST
        runtime_guard_track_files || return 1
    fi
    runtime_guard_assert_current || return 1
    if [[ "${_XRAY_RUNTIME_GUARD_RUNTIME_DIGEST}" == absent ]]; then
        runtime_was_absent=1
        local installed=false
        [[ ! -x "${XRAY_BIN_PATH}" ]] || installed=true
        if [[ "${_XRAY_REPLACE_NODE:-0}" != 1 ]] &&
            jq -e --argjson installed "${installed}" '.xray | .runtimeRoutingSnapshot != null or
                ($installed and (.tag // "") != "" and (.version // "") != "")' <<<"${SCRIPT_CONFIG}" >/dev/null; then
            log_error "$(t '.handler.gh_proxy.missing_runtime')" >&2
            return 1
        fi
    fi

    # 宿主机已预装 Xray 且非强制重装时，直接读取本地二进制版本并补齐 .xray.version，
    # 避免无意义访问 GitHub API 或导致 .xray.version 长期为空。
    if [[ -x "${XRAY_BIN_PATH}" && "${force_install}" == 'n' ]]; then
        local existing_version='' detected_output='' detected_version=''
        existing_version="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.version // ""')"
        if [[ -z "${existing_version}" || "${existing_version}" == 'null' ]]; then
            detected_output="$("${XRAY_BIN_PATH}" version 2>/dev/null || "${XRAY_BIN_PATH}" -version 2>/dev/null || true)"
            detected_version="$(sed -nE '1{s/^Xray[[:space:]]+v?([^[:space:]]+).*/\1/p;}' <<<"${detected_output}")"
            if detected_version="$(normalize_xray_version "${detected_version}")"; then
                SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg xray "${detected_version}" '.xray.version = $xray')" || return 1
                write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
                CONFIG_DATA['version']="${detected_version}"
            fi
        else
            CONFIG_DATA['version']="${existing_version}"
        fi
        return 0
    fi

    # 如果提供了版本参数，则处理版本配置
    if [[ "${resolved_version}" == 'y' ]]; then
        CONFIG_DATA['version']="$(normalize_xray_version "${xray_version}")" || return 1
    elif [[ -n "${xray_version}" ]]; then
        CONFIG_DATA['version']="$(handler_xray_version "${xray_version}" 'n')" || return 1
    else
        # 否则从脚本配置中读取版本
        CONFIG_DATA['version']="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.version')"
        if [[ -z "${CONFIG_DATA['version']}" || "${CONFIG_DATA['version']}" == 'null' ]]; then
            CONFIG_DATA['version']="$(handler_xray_version 'release' 'n')" || return 1
        fi
        CONFIG_DATA['version']="$(normalize_xray_version "${CONFIG_DATA['version']}")" || return 1
    fi
    # 检查 Xray 命令是否存在，或是否强制安装
    if [[ ! -x "${XRAY_BIN_PATH}" || "${force_install}" != n ]]; then
        if script_uses_xdns; then
            xdns_authorize_version "${CONFIG_DATA['version']}" y || return 1
        fi
        # The pinned upstream installer already runs its units as User=xray.
        ensure_service_users || return 1
        local use_gh_proxy_reply
        use_gh_proxy_reply="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.githubProxy // ""')"
        case "${use_gh_proxy_reply,,}" in
        y | n)
            use_gh_proxy_reply="${use_gh_proxy_reply,,}"
            ;;
        *)
            # 独立运行安装命令时，配置问卷可能没有先执行，保留交互兜底。
            run_github_proxy_choice 'n' || return 1
            use_gh_proxy_reply="${CONFIG_DATA['github_proxy']}"
            ;;
        esac
        local script_content
        script_content="$(fetch_xray_install_script "${use_gh_proxy_reply}")" || return 1

        if [[ "${runtime_was_absent}" == 0 || "${_XRAY_REPLACE_NODE:-0}" == 1 ]]; then
            restart_options=(--manually-restart-later)
        fi

        # All entry points stage metadata and retain the binary until verified.
        staged_script_config="$(echo "${SCRIPT_CONFIG}" | jq \
            --arg xray "${CONFIG_DATA['version']}" \
            --arg githubProxy "${use_gh_proxy_reply}" \
            '.xray.version = $xray | .xray.githubProxy = $githubProxy')" || return 1
        staged_config="$(mktemp "${SCRIPT_CONFIG_PATH}.version.XXXXXX")" || return 1
        if ! write_config "${staged_script_config}" "${staged_config}"; then
            rm -f -- "${staged_config}"
            staged_config=''
            return 1
        fi

        binary_parent="$(dirname -- "${XRAY_BIN_PATH}")"
        mkdir -p -- "${binary_parent}" || {
            rm -f -- "${staged_config}"
            return 1
        }
        if [[ "${_XRAY_REPLACE_NODE:-0}" == 1 && -n "${_XRAY_INSTALL_BINARY_DIR:-}" ]]; then
            binary_snapshot_dir="${_XRAY_INSTALL_BINARY_DIR}"
            if [[ "${binary_snapshot_dir}" != "${binary_parent}/.xray-install."?????? ||
                ! -d "${binary_snapshot_dir}" || -L "${binary_snapshot_dir}" || ! -O "${binary_snapshot_dir}" ]]; then
                rm -f -- "${staged_config}"
                return 1
            fi
        elif ! binary_snapshot_dir="$(mktemp -d "${binary_parent}/.xray-install.XXXXXX")"; then
            rm -f -- "${staged_config}"
            return 1
        fi
        if [[ -e "${XRAY_BIN_PATH}" || -L "${XRAY_BIN_PATH}" ]]; then
            if [[ -d "${XRAY_BIN_PATH}" ]] ||
                ! cp -a -- "${XRAY_BIN_PATH}" "${binary_snapshot_dir}/xray.tmp" ||
                ! mv -T -- "${binary_snapshot_dir}/xray.tmp" "${binary_snapshot_dir}/xray"; then
                rm -f -- "${staged_config}" "${binary_snapshot_dir}/xray.tmp"
                rmdir -- "${binary_snapshot_dir}" 2>/dev/null || true
                return 1
            fi
            binary_existed=1
        fi
        if systemctl -q is-active xray; then
            service_was_active=1
            if [[ "${#restart_options[@]}" -gt 0 ]]; then
                service_pid="$(systemctl show -p MainPID --value xray.service 2>/dev/null)" || service_pid=''
            fi
        else
            service_query_status=$?
            if [[ "${service_query_status}" -ne 3 && "${service_query_status}" -ne 4 ]]; then
                rm -f -- "${staged_config}"
                discard_xray_binary_snapshot "${binary_snapshot_dir}" || true
                log_error 'Unable to determine the Xray service state; installation was not started.' >&2
                return 1
            fi
        fi
        systemctl -q is-enabled xray && service_was_enabled=1
        if ! runtime_guard_assert_current; then
            rm -f -- "${staged_config}"
            discard_xray_binary_snapshot "${binary_snapshot_dir}" || true
            return 1
        fi
        bash -s -- install --version "${CONFIG_DATA['version']}" "${restart_options[@]}" <<<"${script_content}" || installer_status=$?
        cleanup_new_xray_installer_runtime "${runtime_was_absent}" || installer_status=1
        if [[ "${installer_status}" -ne 0 ]]; then
            log_error "$(t ".${CUR_FILE}.gh_proxy.install_fail")" >&2
        elif ! xray_binary_version_matches "${CONFIG_DATA['version']}"; then
            log_error "$(t ".${CUR_FILE}.gh_proxy.version_mismatch" ".${CUR_FILE}.gh_proxy.xray_missing")" >&2
            installer_status=1
        else
            # A node install tests and activates the new JSON later. Its
            # previous JSON may be missing or unusable by the selected core.
            if [[ "${runtime_was_absent}" == 0 && "${_XRAY_REPLACE_NODE:-0}" != 1 ]]; then
                commit_xray_upgrade "${staged_config}" "${staged_script_config}" \
                    "${service_was_active}" "${service_was_enabled}" || installer_status=1
            elif runtime_guard_assert_current && mv -fT -- "${staged_config}" "${SCRIPT_CONFIG_PATH}"; then
                SCRIPT_CONFIG="${staged_script_config}"
            else
                installer_status=1
            fi
            [[ "${installer_status}" == 0 ]] || log_error "$(t ".${CUR_FILE}.gh_proxy.config_commit_fail")" >&2
        fi
        if [[ "${installer_status}" -ne 0 ]]; then
            rm -f -- "${staged_config}"
            if ! restore_xray_install_snapshot "${binary_snapshot_dir}" "${binary_existed}" \
                "${service_was_active}" "${service_was_enabled}" "${service_pid}"; then
                log_error 'Xray installation rollback failed.' >&2
            fi
            return 1
        fi
        staged_config=''
        if [[ "${_XRAY_RUNTIME_GUARD_ARMED:-0}" == 1 ]]; then
            # Use the bytes this process wrote, not a re-read that could adopt
            # a concurrent state edit. The upgrade has verified the runtime.
            runtime_guard_refresh_script_digest "${SCRIPT_CONFIG}" "${_XRAY_RUNTIME_GUARD_RUNTIME_DIGEST}" || return 1
        fi
        if [[ "${binary_snapshot_dir}" != "${_XRAY_INSTALL_BINARY_DIR:-}" ]] &&
            ! discard_xray_binary_snapshot "${binary_snapshot_dir}"; then
            log_warn "Xray binary recovery data was left at: ${binary_snapshot_dir}" >&2
        fi
    fi
}

# 历史版本没有归属记录。端口和现有规则匹配，也不能据此认定由脚本创建。
function warn_untracked_firewall_rules() {
    local backend listeners port protocol rule
    backend="$(firewall_detect_backend)"
    [[ "${backend}" != none ]] || return 0
    listeners="$(public_firewall_ports)" || return 1
    while IFS=$'\t' read -r _ port protocol; do
        [[ -n "${port}" ]] || continue
        firewall_ledger_port_owned "${port}" "${protocol}" && continue
        rule="$(firewall_rule_json legacy "${backend}" "${port}" "${protocol}" true true)" || return 1
        firewall_rule_exists "${rule}" || continue
        log_warn "$(t ".${CUR_FILE}.purge.legacy_rule_kept") ${port}/${protocol}" >&2
    done <<<"${listeners}"
}

# =============================================================================
# 函数名称: handler_purge
# 功能描述: 卸载 Xray 核心及其配置；Xray 卸载成功后顺带清理 WARP 容器/镜像/
#           注册数据（WARP 清理失败只告警，不阻断卸载）。
# 参数: 无
# 返回值: 无 (通过调用外部脚本执行卸载)
# =============================================================================
function handler_purge() {
    local script_content=''
    local updated_config=''
    local staged_config=''
    local pre_purge_config="${SCRIPT_CONFIG}"
    local owned_features=''
    local owned_feature=''
    local retained_tag retained_ports retained_rules
    local firewall_cleanup_failed=0
    local confirm=''

    # 卸载会同时销毁服务端 Xray 与本脚本的本地状态，且无法回滚，因此必须显式确认。
    if [[ ! -t 0 ]]; then
        log_error "$(t ".${CUR_FILE}.purge.tty_required")" >&2
        return 1
    fi
    log_warn "$(t ".${CUR_FILE}.purge.warning")"
    read -r -p "$(t ".${CUR_FILE}.purge.confirm"): " confirm
    if [[ "${confirm}" != 'yes' ]]; then
        echo "$(t ".${CUR_FILE}.purge.cancelled")"
        return 0
    fi

    # A download/checksum failure must leave the running service's ports intact.
    script_content="$(fetch_xray_install_script "$(jq -r '.xray.githubProxy // "n"' <<<"${SCRIPT_CONFIG}")")" || return 1

    updated_config="$(purged_xray_state)" || return 1
    retained_tag="$(jq -r '.nginx.retainedTag // ""' <<<"${updated_config}")" || return 1
    if [[ "${retained_tag}" == sni || "${retained_tag}" == cdn ]]; then
        # 旧版本会把前置端口记在 xray 或 node 下。只交接仍在监听的已记账规则。
        retained_ports="$(nginx_firewall_ports "${retained_tag}")" || return 1
        retained_rules="$(jq -c --arg ports "${retained_ports}" '
            ($ports | split("\n")) as $keep |
            [.xray.firewallRules[]? | select(
                ("nginx\t\(.port)\t\(.protocol)") as $key | $keep | index($key) != null
            )]' <<<"${SCRIPT_CONFIG}")" || return 1
        pre_purge_config="$(jq --argjson keep "${retained_rules}" '
            .xray.firewallRules = ((.xray.firewallRules // []) - $keep)' <<<"${SCRIPT_CONFIG}")" || return 1
        updated_config="$(jq --argjson keep "${retained_rules}" '
            .xray.firewallRules = ($keep | map(.feature = "nginx"))' <<<"${updated_config}")" || return 1
    fi
    if ! owned_features="$(SCRIPT_CONFIG="${pre_purge_config}" firewall_ledger_features)"; then
        log_error "$(t ".${CUR_FILE}.purge.read_ledger_failed")" >&2
        return 1
    fi
    staged_config="$(mktemp "${SCRIPT_CONFIG_PATH}.purge.XXXXXX")" || return 1
    if ! write_config "${updated_config}" "${staged_config}"; then
        rm -f -- "${staged_config}"
        return 1
    fi

    if ! bash -s -- remove --purge <<<"${script_content}"; then
        rm -f -- "${staged_config}"
        log_error "Xray uninstall failed; local state was preserved." >&2
        return 1
    fi

    # 仅在 Xray 卸载成功后回收有明确归属的规则。空账本也可能来自全新安装。
    if jq -e '.xray.firewallRules == null' <<<"${SCRIPT_CONFIG}" >/dev/null; then
        warn_untracked_firewall_rules || true
    fi
    SCRIPT_CONFIG="${pre_purge_config}"
    while IFS= read -r owned_feature; do
        [[ -n "${owned_feature}" ]] || continue
        if ! firewall_owned_close "${owned_feature}" '' 1; then
            firewall_cleanup_failed=1
            log_warn "$(t ".${CUR_FILE}.purge.close_port_failed" | sed "s/\${owned_feature}/${owned_feature}/")" >&2
        fi
    done <<<"${owned_features}"
    # 延迟写入的账本只剩回收失败的功能。仅将这些记录并入卸载前暂存的默认配置。
    if [[ "${firewall_cleanup_failed}" -eq 1 ]]; then
        if ! updated_config="$(jq -e '
            .xray.firewallRules += (input | .xray.firewallRules)
        ' "${staged_config}" - <<<"${SCRIPT_CONFIG}")" ||
            ! write_config "${updated_config}" "${staged_config}"; then
            rm -f -- "${staged_config}"
            log_error "$(t ".${CUR_FILE}.purge.save_ledger_failed")" >&2
            return 1
        fi
    fi

    if ! mv -fT -- "${staged_config}" "${SCRIPT_CONFIG_PATH}"; then
        log_error "Xray was removed, but the prepared local state could not be committed. Recovery file: ${staged_config}" >&2
        return 1
    fi
    sync
    SCRIPT_CONFIG="${updated_config}"
    rm -rf -- "${SCRIPT_CONFIG_DIR}/lan"

    # Xray 已卸载成功：顺带清理 WARP 容器、镜像与注册数据。WARP 清理失败只告警，
    # 不改变本次卸载的结论（否则用户会误以为整个卸载失败而重试）。
    if cmd_exists 'docker'; then
        log_config "$(t ".${CUR_FILE}.purge.warp_start")" >&2
        if exec_docker '--purge-warp'; then
            log_config "$(t ".${CUR_FILE}.purge.warp_success")" >&2
        else
            log_warn "$(t ".${CUR_FILE}.purge.warp_fail")" >&2
        fi
    elif [[ -e "${SCRIPT_CONFIG_DIR}/docker/cloudflare-warp" ||
        -e "${SCRIPT_CONFIG_DIR}/docker/.warp-reset-transaction" ]] ||
        compgen -G "${SCRIPT_CONFIG_DIR}/docker/.warp-retire.*" >/dev/null ||
        jq -e '(.xray.warp | tonumber?) == 1' <<<"${pre_purge_config}" >/dev/null; then
        log_warn "$(t '.docker.warp.purge.retry') ${SCRIPT_CONFIG_DIR}/docker" >&2
        printf 'bash %q --purge-warp\n' "${DOCKER_PATH}" >&2
    fi

    # 同样尽力清理 Xray 相关的受管计划任务（GeoData / HY2 IP 续签），保留其它 crontab 内容。
    if ! cleanup_xray_managed_crons; then
        log_warn 'Failed to clean up managed Xray cron jobs.' >&2
    fi
}

function cleanup_xray_managed_crons() {
    local current_crontab rendered='' line removed=0
    cmd_exists crontab || return 0
    current_crontab="$(read_current_crontab)" || return 1
    while IFS= read -r line; do
        if is_managed_geodata_cron_line "${line}" "${GEODATA_PATH}" || is_managed_hy2_ip_cron_line "${line}"; then
            removed=1
        else
            rendered+="${line}"$'\n'
        fi
    done <<<"${current_crontab}"
    [[ "${removed}" == 1 ]] || return 0
    printf '%s' "${rendered}" | crontab -
}

# =============================================================================
# 函数名称: handler_start
# 功能描述: 启动 Xray 服务。
#           1. 检查 Xray 服务是否已在运行。
#           2. 如果未运行则启动服务。
#           3. 检查 Xray 服务是否已设置开机自启。
#           4. 如果未设置则启用开机自启。
# 参数: 无
# 返回值: 无 (通过 systemctl 命令执行操作)
# =============================================================================
function report_xray_service_failure() {
    local action="$1"
    local message
    case "${action}" in
    start) message="$(t ".${CUR_FILE}.xray_service.start_fail")" ;;
    restart) message="$(t ".${CUR_FILE}.xray_service.restart_fail")" ;;
    enable) message="$(t ".${CUR_FILE}.xray_service.enable_fail")" ;;
    *) message="$(t ".${CUR_FILE}.xray_service.active_fail")" ;;
    esac
    log_error "${message}" >&2
    systemctl --no-pager --full status xray >&2 || true
}

function handler_start() {
    # 清除此前因 Socket 目录缺失等原因触发的 systemd 启动频率限制。
    systemctl reset-failed xray 2>/dev/null || true
    # 检查 Xray 服务是否活跃，如果不活跃则启动
    if ! systemctl -q is-active xray && ! systemctl -q start xray; then
        report_xray_service_failure start
        return 1
    fi
    # 检查 Xray 服务是否已启用，如果未启用则启用
    if ! systemctl -q is-enabled xray && ! systemctl -q enable xray; then
        report_xray_service_failure enable
        return 1
    fi
    if ! systemctl -q is-active xray; then
        report_xray_service_failure active
        return 1
    fi
}

# =============================================================================
# 函数名称: handler_stop
# 功能描述: 停止 Xray 服务。
#           1. 检查 Xray 服务是否正在运行。
#           2. 如果正在运行则停止服务。
#           3. 检查 Xray 服务是否已设置开机自启。
#           4. 如果已设置则禁用开机自启。
# 参数: 无
# 返回值: 无 (通过 systemctl 命令执行操作)
# =============================================================================
function handler_stop() {
    # 检查 Xray 服务是否活跃，如果活跃则停止
    if systemctl -q is-active xray && ! systemctl -q stop xray; then
        return 1
    fi
    # 检查 Xray 服务是否已启用，如果启用则禁用
    if systemctl -q is-enabled xray && ! systemctl -q disable xray; then
        return 1
    fi
    return 0
}

function restore_nginx_service_state() {
    local should_be_active="$1"
    local should_be_enabled="$2"
    local restore_status=0

    if [[ "${should_be_active}" -eq 1 ]]; then
        # A failed direct-Xray listener may still own TCP/443.
        if [[ "${3:-}" != keep-xray ]] && systemctl -q is-active xray && ! systemctl -q stop xray; then
            restore_status=1
        fi
        if ! systemctl -q is-active nginx && ! systemctl -q start nginx; then
            restore_status=1
        fi
    elif systemctl -q is-active nginx && ! systemctl -q stop nginx; then
        restore_status=1
    fi

    if [[ "${should_be_enabled}" -eq 1 ]]; then
        if ! systemctl -q is-enabled nginx && ! systemctl -q enable nginx; then
            restore_status=1
        fi
    elif systemctl -q is-enabled nginx && ! systemctl -q disable nginx; then
        restore_status=1
    fi
    return "${restore_status}"
}

# =============================================================================
# 函数名称: handler_restart
# 功能描述: 重启 Xray 服务。
#           1. 检查 Xray 服务是否正在运行。
#           2. 如果正在运行则重启服务，否则启动服务。
#           3. 检查 Xray 服务是否已设置开机自启。
#           4. 如果未设置则启用开机自启。
# 参数: 无
# 返回值: 无 (通过 systemctl 命令执行操作)
# =============================================================================
function handler_restart() {
    # 路由和 WARP 只影响 Xray。保留开机策略，原来停机时仅验证和写入配置。
    if [[ "${1:-}" == refresh ]]; then
        if [[ "$2" == 1 ]]; then
            systemctl reset-failed xray 2>/dev/null || true
            if ! systemctl -q restart xray || ! systemctl -q is-active xray; then
                report_xray_service_failure restart
                return 1
            fi
        elif systemctl -q is-active xray; then
            systemctl -q stop xray || return 1
        fi
        if [[ "$3" == 1 ]]; then
            systemctl -q is-enabled xray || systemctl -q enable xray || return 1
        elif systemctl -q is-enabled xray; then
            systemctl -q disable xray || return 1
        fi
        return 0
    fi
    local finalize_non_nginx=0
    local nginx_was_active=0 nginx_was_enabled=0
    # Remove a script-owned short-lived IP renewal job before changing any
    # service state. A crontab read/write error must abort safely while the old
    # runtime is still serving traffic.
    if ! current_config_uses_hy2 &&
        ! configure_hy2_ip_renewal_cron 'cleanup' ''; then
        log_error "$(t ".${CUR_FILE}.hy2_cert.cron_fail")" >&2
        return 1
    fi
    if [[ "${1:-}" == from-nginx ]] && ! current_protocol_uses_nginx && nginx_layout_matches owned; then
        # Certificate and runtime JSON validation have completed by this point.
        # Only now hand any conflicting listener from the old Nginx stack to
        # Xray. Cloudreve remains available until Xray is confirmed healthy.
        systemctl -q is-active nginx && nginx_was_active=1
        systemctl -q is-enabled nginx && nginx_was_enabled=1
        if ! handler_nginx_stop; then
            restore_nginx_service_state \
                "${nginx_was_active}" "${nginx_was_enabled}" || true
            return 1
        fi
        finalize_non_nginx=1
    elif current_protocol_uses_nginx; then
        handler_nginx_restart if-needed || return 1
    fi

    # 允许已经进入 start-limit-hit/failed 状态的服务在修复后立即恢复。
    systemctl reset-failed xray 2>/dev/null || true
    # 检查 Xray 服务是否活跃，如果活跃则重启，否则启动
    if systemctl -q is-active xray; then
        if ! systemctl -q restart xray; then
            report_xray_service_failure restart
            if [[ "${finalize_non_nginx}" -eq 1 ]]; then
                restore_nginx_service_state \
                    "${nginx_was_active}" "${nginx_was_enabled}" || true
            fi
            return 1
        fi
    elif ! systemctl -q start xray; then
        report_xray_service_failure start
        if [[ "${finalize_non_nginx}" -eq 1 ]]; then
            restore_nginx_service_state \
                "${nginx_was_active}" "${nginx_was_enabled}" || true
        fi
        return 1
    fi
    # 检查 Xray 服务是否已启用，如果未启用则启用
    if ! systemctl -q is-enabled xray && ! systemctl -q enable xray; then
        report_xray_service_failure enable
        if [[ "${finalize_non_nginx}" -eq 1 ]]; then
            restore_nginx_service_state \
                "${nginx_was_active}" "${nginx_was_enabled}" || true
        fi
        return 1
    fi
    if ! systemctl -q is-active xray; then
        report_xray_service_failure active
        if [[ "${finalize_non_nginx}" -eq 1 ]]; then
            restore_nginx_service_state \
                "${nginx_was_active}" "${nginx_was_enabled}" || true
        fi
        return 1
    fi
    # The outer install still has to restore ACME hooks. Retire cron and
    # Cloudreve only after that transaction commits.
}

# =============================================================================
# 函数名称: handler_share
# 功能描述: 调用 share.sh 脚本显示分享链接。
# 参数: 无
# 返回值: share.sh 脚本的输出
# =============================================================================
function handler_share() {
    # 执行 share.sh 脚本
    bash "${SHARE_PATH}"
}

# =============================================================================
# 函数名称: handler_traffic
# 功能描述: 调用 traffic.sh 脚本显示流量统计。
# 参数: 无
# 返回值: traffic.sh 脚本的输出
# =============================================================================
function handler_traffic() {
    # 执行 traffic.sh 脚本，并把 API 端口传过去（traffic.sh 是独立进程，不 source 公共库）
    XRAY_API_PORT="${XRAY_API_PORT}" bash "${TRAFFIC_PATH}"
}

# =============================================================================
# 函数名称: handler_geodata_cron
# 功能描述: 管理 GeoData 更新的 Cron 任务。
#           1. 检查 Xray 是否已安装。
#           2. 如果是快速模式 (IS_QUICK=1)，则直接更新 GeoData。
#           3. 否则，检查 Cron 任务是否存在。
#           4. 如果存在则移除，如果不存在则添加，并立即执行一次更新。
# 参数:
#   $1: IS_QUICK - 是否为快速模式 (1 表示是, 0 表示否)，默认为 0
# 返回值: 无 (通过 crontab 命令管理任务，调用 geodata.sh 执行更新)
# =============================================================================
function handler_geodata_cron() {
    local quick="${1:-0}" version current line rendered='' removed=0 cron_cmd
    version="$(jq -r '.xray.version // ""' <<<"${SCRIPT_CONFIG}")" || return 1
    current="$(read_current_crontab)" || return 1
    if [[ -n "${current}" ]]; then
        while IFS= read -r line; do
            if is_managed_geodata_cron_line "${line}" "${GEODATA_PATH}"; then
                removed=1
            else
                rendered+="${line}"$'\n'
            fi
        done <<<"${current}"
    fi
    if [[ "${removed}" == 1 && "${quick}" == 0 ]]; then
        printf '%s' "${rendered}" | crontab - || return 1
        log_info "$(t ".${CUR_FILE}.geodata.close_cron")" >&2
    elif [[ -n "${version}" ]]; then
        log_info "$(t ".${CUR_FILE}.geodata.update")" >&2
        env SCRIPT_CONFIG_PATH="${SCRIPT_CONFIG_PATH}" \
            _XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD="${_XRAY_RUNTIME_GUARD_LOCK_FD:-${_XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD:-}}" \
            bash "${GEODATA_PATH}" || return 1
        # Downloads can take minutes. Do not overwrite intervening crontab edits.
        local latest
        latest="$(read_current_crontab)" || return 1
        if [[ "${latest}" != "${current}" ]]; then
            log_error 'Crontab changed during GeoData update. Retry the schedule change.' >&2
            return 1
        fi
        printf -v cron_cmd '%q' "${GEODATA_PATH}"
        cron_cmd="${cron_cmd//%/\\%}"
        printf '%s30 6 * * * bash %s >/dev/null 2>&1\n' "${rendered}" "${cron_cmd}" | crontab - || return 1
        log_info "$(t ".${CUR_FILE}.geodata.open_cron")" >&2
    fi
}

# =============================================================================
# 函数名称: obtain_warp_endpoint
# 功能描述: 取 WARP 的固定宿主端点，并处理「升级后旧容器未迁移」的场景。
#           旧容器的容器内隧道可能仍是 Connected，但没有发布 127.0.0.1:40001
#           回环端口，service/docker.sh 的 --obtain-container-ip 会拒绝它；若直接
#           取端点，升级用户改端口/域名/重装/加分流等所有配置重建都会失败。
#           因此先做 --warp-health；不健康且 docker 存在时尽力 --repair-warp
#           完成保留 WARP_DIR 的容器迁移，然后再取端点。
#           注意: 本函数 stdout 只输出端点地址，日志全部走 docker.sh 的 stderr。
# 参数: 无
# 返回值: 0-成功（stdout 127.0.0.1）；1-容器不可用（无输出，文案由调用方输出）
# =============================================================================
function obtain_warp_endpoint() {
    local warp_host=''

    if ! exec_docker '--warp-health'; then
        # 自动修复会尝试回收未提交事务，不能对正在验证的候选容器执行。
        [[ "${_WARP_RESET_ACTIVE:-0}" == 0 ]] || return 1
        if cmd_exists 'docker'; then
            # best effort：迁移失败时由下面的 --obtain-container-ip 给出最终结论。
            exec_docker '--repair-warp' || true
        fi
    fi
    warp_host="$(exec_docker '--obtain-container-ip')" || return 1
    [[ -n "${warp_host}" ]] || return 1
    printf '%s\n' "${warp_host}"
}

# =============================================================================
# 函数名称: handler_docker
# 功能描述: 确保 Docker 已安装且 daemon 可用（WARP 相关操作的前置检查）。
#           1. 检查系统中是否存在 docker 命令，不存在则调用 --install；
#           2. 调用 --docker-ready 确认 daemon 可用（必要时由 service/docker.sh
#              尝试 systemctl start docker）。
# 参数: 无
# 返回值: 0-可用 1-安装或启动失败（错误文案在此统一输出）
# =============================================================================
function handler_docker() {
    # 检查 docker 命令是否存在，不存在则安装
    if ! cmd_exists 'docker'; then
        exec_docker '--install' || return 1
    fi
    # 已安装也可能处于停止状态：必须等 daemon 就绪，不能只看命令是否存在。
    if ! exec_docker '--docker-ready'; then
        log_error "$(t ".${CUR_FILE}.docker_unavailable")" >&2
        return 1
    fi
}

# =============================================================================
# 函数名称: handler_warp
# 功能描述: 开启/关闭 WARP Proxy。
#           1. 读取 .xray.warp 并快照当前脚本配置与运行配置。
#           2. 关闭：只把 .xray.warp 置 0，不删除 .rules 中的 WARP 分流规则；
#              事务重建运行配置（生成侧按 bit 过滤 warp 规则）后停止容器。
#              Docker 不可用时只告警，不影响配置层关闭。
#           3. 开启：仅在开启分支确保 Docker/镜像/容器可用，成功后写
#              .xray.warp=1 并事务重建配置；任一步失败都输出结论日志，
#              并在配置事务失败时清理本次新启动的容器。
# 参数: 无
# 返回值: 0-成功 1-失败（失败路径均有 log_error/log_tip 结论）
# =============================================================================
function handler_warp() {
    local warp_status='' previous_script_config='' previous_xray_config=''
    local container_was_running=0 container_ip=''

    warp_status="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.warp // 0) | tonumber? // 0')" || return 1
    previous_script_config="${SCRIPT_CONFIG}"
    if ! previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")"; then
        log_error "$(t ".${CUR_FILE}.warp.config_unavailable")" >&2
        return 1
    fi

    if [[ "${warp_status}" -eq 1 ]]; then
        # 关闭：用户的分流意图与当前生效状态分离——只改状态位，.rules 原样保留；
        # 生成侧在 WARP 关闭时过滤运行时 warp 规则，重新开启后规则继续生效。
        SCRIPT_CONFIG="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq '.xray.warp = 0')" || return 1
        if ! apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh; then
            log_error "$(t ".${CUR_FILE}.warp.disable_config_fail")" >&2
            return 1
        fi
        if cmd_exists 'docker'; then
            if ! exec_docker '--disable-warp'; then
                log_error "$(t ".${CUR_FILE}.warp.disable_container_fail")" >&2
                return 1
            fi
        else
            # 配置已关闭，但无法确认容器和重启策略，向调用方返回失败。
            log_warn "$(t ".${CUR_FILE}.warp.disable_no_docker")" >&2
            return 1
        fi
        log_config "$(t ".${CUR_FILE}.warp.disabled_keep_rules")" >&2
        return 0
    fi

    validate_warp_listeners "${previous_xray_config}" || return 1
    # 开启分支：只有这里才安装/启动 Docker 与构建镜像。
    handler_docker || return 1
    if ! exec_docker '--build-warp'; then
        log_error "$(t ".${CUR_FILE}.warp.enable_fail")" >&2
        log_tip "$(t ".${CUR_FILE}.warp.repair_hint")" >&2
        return 1
    fi
    # 记录本次调用前容器是否已在运行：配置事务失败时只清理「本次新开启」的容器，
    # 不误停原本就在运行的容器（例如 config bit 漂移的场景）。
    case "$(exec_docker '--warp-status')" in
    enabled | unhealthy) container_was_running=1 ;;
    missing | stopped) ;;
    *) log_error "$(t ".${CUR_FILE}.docker_unavailable")" >&2; return 1 ;;
    esac
    if ! container_ip="$(exec_docker '--enable-warp')" || [[ -z "${container_ip}" ]]; then
        # docker 层按契约保留容器便于重试，这里只输出结论与修复提示。
        log_error "$(t ".${CUR_FILE}.warp.enable_fail")" >&2
        log_tip "$(t ".${CUR_FILE}.warp.repair_hint")" >&2
        return 1
    fi
    SCRIPT_CONFIG="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq '.xray.warp = 1')" || {
        SCRIPT_CONFIG="${previous_script_config}"
        log_error "$(t ".${CUR_FILE}.warp.enable_fail")" >&2
        return 1
    }
    if ! apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh; then
        SCRIPT_CONFIG="${previous_script_config}"
        if [[ "${container_was_running}" -eq 0 ]]; then
            exec_docker '--disable-warp' >/dev/null 2>&1 || true
        fi
        log_error "$(t ".${CUR_FILE}.warp.enable_fail")" >&2
        log_tip "$(t ".${CUR_FILE}.warp.repair_hint")" >&2
        return 1
    fi
    log_config "$(t ".${CUR_FILE}.warp.enabled")" >&2
    return 0
}

# =============================================================================
# WARP 重置事务状态（仅 handler_reset_warp 及其 trap 出口使用）。
#   _WARP_RESET_ACTIVE          1-重置事务进行中（EXIT 兜底需要回滚）
#   _WARP_RESET_COMMITTED       1-已 commit，失败不再回滚
#   _WARP_RESET_XRAY_WAS_ACTIVE 1-Xray 本来在运行（回滚后需要重启它）
#                               0-本来未运行（只恢复配置文件，不得启动服务）
# 说明: handler.sh 是 main.sh 拉起的单次子进程，主流程不注册 trap，因此
#       结束时把 trap 解除到默认即可，不会覆盖调用方的全局 trap。
# =============================================================================
declare _WARP_RESET_ACTIVE=0
declare _WARP_RESET_COMMITTED=0
declare _WARP_RESET_XRAY_WAS_ACTIVE=1
declare _WARP_RESET_XRAY_WAS_ENABLED=0
declare _WARP_RESET_APPLY_STARTED=0
declare _WARP_RESET_PREVIOUS_SCRIPT_CONFIG=''
declare _WARP_RESET_PREVIOUS_XRAY_CONFIG=''

# =============================================================================
# 函数名称: _warp_reset_disarm_traps
# 功能描述: 解除重置事务注册的 EXIT/HUP/INT/TERM trap 并清理事务状态。
# 参数: 无
# 返回值: 0
# =============================================================================
function _warp_reset_disarm_traps() {
    trap - EXIT HUP INT TERM
    _WARP_RESET_ACTIVE=0
    _WARP_RESET_COMMITTED=0
    _WARP_RESET_XRAY_WAS_ACTIVE=1
    _WARP_RESET_XRAY_WAS_ENABLED=0
    _WARP_RESET_APPLY_STARTED=0
    _WARP_RESET_PREVIOUS_SCRIPT_CONFIG=''
    _WARP_RESET_PREVIOUS_XRAY_CONFIG=''
}

# =============================================================================
# 回滚容器后复查原 WARP 端点。若无法恢复，尝试成对提交禁用 WARP 的
# 配置并保留分流规则；拒绝覆盖操作期间的手工改动。
function _warp_reset_rollback() {
    local previous_script_config="$1" previous_xray_config="$2"
    local rollback_status=0
    local old_host=''
    local -a restore_check=(--wait-restored-warp)
    old_host="$(jq -r '.outbounds[]? | select(.tag=="warp") |
        .settings.servers[0].address // .settings.address // empty' <<<"${previous_xray_config}")"
    if [[ -n "${old_host}" && "${old_host}" != 127.0.0.1 ]]; then
        restore_check+=("${old_host}")
    fi
    local -a refresh=(refresh "${_WARP_RESET_XRAY_WAS_ACTIVE}" "${_WARP_RESET_XRAY_WAS_ENABLED}")
    _WARP_RESET_ACTIVE=0
    trap - EXIT HUP INT TERM

    SCRIPT_CONFIG="${previous_script_config}"
    XRAY_CONFIG="${previous_xray_config}"
    if ! exec_docker '--rollback-reset-warp'; then
        rollback_status=1
    elif jq -e '(.xray.warp | tonumber?) == 1' <<<"${previous_script_config}" >/dev/null &&
        ! exec_docker "${restore_check[@]}"; then
        rollback_status=1
    elif [[ "${_WARP_RESET_APPLY_STARTED}" == 1 ]]; then
        if ! runtime_guard_assert_current ||
            ! commit_xray_and_script_config "${previous_xray_config}" "${previous_script_config}" ||
            ! handler_restart "${refresh[@]}"; then
            rollback_status=1
        fi
    fi
    if [[ "${rollback_status}" -eq 0 ]]; then
        log_config "$(t ".${CUR_FILE}.warp.reset_recovered")" >&2
        return 0
    fi

    if runtime_guard_assert_current &&
        SCRIPT_CONFIG="$(jq '.xray.warp = 0' <<<"${previous_script_config}")" &&
        handler_xray_config 1 && handler_restart "${refresh[@]}"; then
        log_error "$(t ".${CUR_FILE}.warp.reset_rollback_fail")" >&2
    else
        log_error "$(t ".${CUR_FILE}.warp.reset_recovery_failed")" >&2
    fi
    return 1
}

# =============================================================================
# 函数名称: _warp_reset_exit_handler
# 功能描述: 重置事务的 EXIT 兜底：未提交事务被意外退出（含函数内部 exit）时
#           回滚并恢复旧配置，避免残留事务目录与配置漂移。
# 参数: 无（退出码取自 $?）
# 返回值: 不返回（保持原退出码 exit）
# =============================================================================
function _warp_reset_exit_handler() {
    local exit_status=$?
    trap - EXIT HUP INT TERM
    if [[ "${_WARP_RESET_ACTIVE:-0}" -eq 1 && "${_WARP_RESET_COMMITTED:-0}" -eq 0 ]]; then
        _warp_reset_rollback "${_WARP_RESET_PREVIOUS_SCRIPT_CONFIG}" "${_WARP_RESET_PREVIOUS_XRAY_CONFIG}" || true
    fi
    _WARP_RESET_ACTIVE=0
    _WARP_RESET_XRAY_WAS_ACTIVE=1
    exit "${exit_status}"
}

# =============================================================================
# 函数名称: _warp_reset_signal_exit
# 功能描述: 重置事务收到 HUP/INT/TERM 时的出口：回滚事务、恢复旧配置并给出
#           结论提示，最后按信号约定退出（HUP=129 / INT=130 / TERM=143）。
# 参数:
#   $1: 退出码
# 返回值: 不返回（exit）
# =============================================================================
function _warp_reset_signal_exit() {
    local exit_status="$1"
    trap - EXIT HUP INT TERM
    _warp_reset_rollback "${_WARP_RESET_PREVIOUS_SCRIPT_CONFIG}" "${_WARP_RESET_PREVIOUS_XRAY_CONFIG}" || true
    _WARP_RESET_ACTIVE=0
    _WARP_RESET_XRAY_WAS_ACTIVE=1
    exit "${exit_status}"
}

# =============================================================================
# 函数名称: handler_reset_warp
# 功能描述: 重置（重建镜像/容器）WARP Proxy。
#           1. 先判状态：.xray.warp 未开启且不存在 WARP 容器时直接提示无需重置，
#              不触碰 Docker（不因无意义操作触发 Docker 安装）；
#           2. 仅交互终端询问重置方式：1=保留注册身份（默认）2=重新注册；
#           3. 快照配置与 Xray 运行状态（是否 active）后设置 EXIT/HUP/INT/TERM
#              trap：中断或意外退出时回滚事务并恢复旧配置；
#           4. --clean-container-logs（失败仅告警）→ --prepare-reset-warp <mode>
#              → apply_xray_state_transaction → --commit-reset-warp；
#           5. 任一步失败：回滚容器事务并恢复旧配置（输出 reset_recovered）；
#              仅当 Xray 原本在运行时才重启它，回滚不完整时把 .xray.warp=0
#              落盘并提示再次重置修复（输出 reset_rollback_fail）；
#           6. 成功：配置位为开启时按重置方式输出 reset_keep_done / reset_new_done；
#              进入时为关闭（只残留容器）时停掉新容器并输出 reset_disabled_done，
#              保持「配置位=关闭 / 容器停止」一致。
# 参数: 无
# 返回值: 0-成功或无需重置 1-失败（失败路径均有结论日志）
# =============================================================================
function handler_reset_warp() {
    local warp_status='' reset_mode='keep' mode_reply='' container_present=0
    local previous_script_config='' previous_xray_config='' container_ip=''

    warp_status="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.warp // 0) | tonumber? // 0')" || return 1
    if cmd_exists 'docker' && [[ "${warp_status}" -ne 1 ]]; then
        case "$(exec_docker '--warp-status')" in
        enabled | unhealthy | stopped) container_present=1 ;;
        missing) ;;
        *) log_error "$(t ".${CUR_FILE}.docker_unavailable")" >&2; return 1 ;;
        esac
    fi
    # 先判状态再谈 Docker：配置位未开启且没有容器时本次重置没有可做的事。
    if [[ "${warp_status}" -ne 1 && "${container_present}" -eq 0 ]]; then
        log_tip "$(t ".${CUR_FILE}.warp.reset_none")" >&2
        return 0
    fi

    # 重置方式只在交互终端询问；非交互调用（脚本/管道）默认保留注册身份。
    if [[ -t 0 ]]; then
        while true; do
            echo -e "  ${GREEN}1)${NC} $(t ".${CUR_FILE}.warp.reset_mode_keep")" >&2
            echo -e "  ${GREEN}2)${NC} $(t ".${CUR_FILE}.warp.reset_mode_new")" >&2
            echo -e "  ${RED}0)${NC} $(t '.menu.xray_version.option0')" >&2
            log_config_prompt "$(t ".${CUR_FILE}.warp.reset_mode_prompt")"
            mode_reply="$(read_line_or_abort)" || return 1
            mode_reply="${mode_reply#"${mode_reply%%[![:space:]]*}"}"
            mode_reply="${mode_reply%"${mode_reply##*[![:space:]]}"}"
            case "${mode_reply:-1}" in
            0) return 0 ;;
            1)
                reset_mode='keep'
                break
                ;;
            2)
                reset_mode='new'
                break
                ;;
            *)
                log_tip "$(t ".${CUR_FILE}.warp.reset_mode_invalid")" >&2
                ;;
            esac
        done
    fi

    if ! cmd_exists 'docker'; then
        # 配置位开启或存在残留容器，但 Docker 不可用：明确失败并给出修复方向。
        log_error "$(t ".${CUR_FILE}.docker_unavailable")" >&2
        return 1
    fi
    previous_script_config="${SCRIPT_CONFIG}"
    if ! previous_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")"; then
        log_error "$(t ".${CUR_FILE}.warp.config_unavailable")" >&2
        return 1
    fi
    validate_warp_listeners "${previous_xray_config}" || return 1
    runtime_guard_preflight || return 1
    _WARP_RESET_XRAY_WAS_ACTIVE=0
    _WARP_RESET_XRAY_WAS_ENABLED=0
    _WARP_RESET_APPLY_STARTED=0
    systemctl -q is-active xray && _WARP_RESET_XRAY_WAS_ACTIVE=1
    systemctl -q is-enabled xray && _WARP_RESET_XRAY_WAS_ENABLED=1

    _WARP_RESET_ACTIVE=1
    _WARP_RESET_COMMITTED=0
    _WARP_RESET_PREVIOUS_SCRIPT_CONFIG="${previous_script_config}"
    _WARP_RESET_PREVIOUS_XRAY_CONFIG="${previous_xray_config}"
    trap '_warp_reset_exit_handler' EXIT
    trap '_warp_reset_signal_exit 129' HUP
    trap '_warp_reset_signal_exit 130' INT
    trap '_warp_reset_signal_exit 143' TERM

    # 日志清理失败不影响重置（docker 层对非 json-file 驱动也只告警）。
    if ! exec_docker '--clean-container-logs'; then
        log_warn "$(t ".${CUR_FILE}.warp.log_clean_warn")" >&2
    fi

    if ! container_ip="$(exec_docker '--prepare-reset-warp' "${reset_mode}")" || [[ -z "${container_ip}" ]]; then
        _warp_reset_rollback "${previous_script_config}" "${previous_xray_config}" || true
        _warp_reset_disarm_traps
        return 1
    fi

    _WARP_RESET_APPLY_STARTED=1
    if ! apply_xray_state_transaction "${previous_script_config}" "${previous_xray_config}" refresh; then
        _warp_reset_rollback "${previous_script_config}" "${previous_xray_config}" || true
        _warp_reset_disarm_traps
        return 1
    fi

    if [[ "${warp_status}" -ne 1 ]] && ! exec_docker '--disable-warp'; then
        log_error "$(t ".${CUR_FILE}.warp.disable_container_fail")" >&2
        _warp_reset_rollback "${previous_script_config}" "${previous_xray_config}" || true
        _warp_reset_disarm_traps
        return 1
    fi
    if ! runtime_guard_assert_current || ! exec_docker '--commit-reset-warp' "${warp_status}" defer; then
        _warp_reset_rollback "${previous_script_config}" "${previous_xray_config}" || true
        _warp_reset_disarm_traps
        return 1
    fi
    _WARP_RESET_COMMITTED=1
    _warp_reset_disarm_traps
    exec_docker '--finish-reset-warp' || log_warn "$(t '.docker.warp.reset.cleanup_warn')" >&2
    if [[ "${warp_status}" -ne 1 ]]; then
        log_config "$(t ".${CUR_FILE}.warp.reset_disabled_done")" >&2
        return 0
    fi
    case "${reset_mode}" in
    new) log_config "$(t ".${CUR_FILE}.warp.reset_new_done")" >&2 ;;
    *) log_config "$(t ".${CUR_FILE}.warp.reset_keep_done")" >&2 ;;
    esac
    return 0
}

# =============================================================================
# 函数名称: handler_nginx_install
# 功能描述: 安装 Nginx。
#           1. 检查系统中是否已安装 nginx 命令。
#           2. 如果未安装，则调用 nginx.sh 脚本安装 (带 --brotli 参数)。
#           3. 安装 SSL 证书管理工具。
#           4. 配置 Nginx。
#           5. 获取并保存 Nginx 版本到脚本配置。
# 参数: 无
# 返回值: 无 (通过调用其他脚本执行操作)
# =============================================================================
function handler_nginx_install() {
    local version='' fresh=0
    require_managed_nginx install || return 1
    ensure_service_users || return 1
    # 检查 nginx 命令是否存在
    if [[ ! -x /usr/sbin/nginx ]] || ! nginx_candidate_version /usr/sbin/nginx >/dev/null; then
        fresh=1
        local install_mode_reply="${XRAY_PREFILLED_NGINX_MODE:-}" parsed_compile=''
        if [[ ! "${install_mode_reply}" =~ ^[12]$ ]]; then
            while true; do
                log_config "$(t ".${CUR_FILE}.nginx.install_mode_prompt")" >&2
                echo -e "  ${GREEN}1)${NC} $(t ".${CUR_FILE}.nginx.install_mode_prebuilt")" >&2
                echo -e "  ${GREEN}2)${NC} $(t ".${CUR_FILE}.nginx.install_mode_compile")" >&2
                echo -e "  ${RED}0)${NC} $(t ".${CUR_FILE}.nginx.install_mode_cancel")" >&2
                log_config_prompt "$(t '.menu.choose') [1]: "
                install_mode_reply="$(read_line_or_abort)" || return 1
                install_mode_reply="${install_mode_reply#"${install_mode_reply%%[![:space:]]*}"}"
                install_mode_reply="${install_mode_reply%"${install_mode_reply##*[![:space:]]}"}"
                install_mode_reply="${install_mode_reply:-1}"
                [[ "${install_mode_reply}" == '0' ]] && return 1
                [[ "${install_mode_reply}" =~ ^[12]$ ]] && break
                log_tip "$(t ".${CUR_FILE}.nginx.install_mode_invalid")" >&2
            done
        fi

        if [[ "${install_mode_reply}" == "1" ]]; then
            local status=0
            exec_nginx --install --prebuilt || status=$?
            if [[ "${status}" == 78 ]]; then
                while true; do
                    log_config_prompt "$(t '.nginx.prebuilt.compile_prompt') "
                    install_mode_reply="$(read_line_or_abort)" || return 1
                    if parsed_compile="$(parse_yes_no "${install_mode_reply}" n)"; then
                        break
                    fi
                    log_tip "$(t '.read.yes_no_invalid')" >&2
                done
                [[ "${parsed_compile}" == 'y' ]] || return 1
                exec_nginx --install --brotli || return 1
            elif [[ "${status}" != 0 ]]; then
                return 1
            fi
        else
            exec_nginx --install --brotli || return 1
        fi
    else
        exec_nginx --service-config || return 1
    fi
    version="$(nginx_candidate_version /usr/sbin/nginx)" || {
        log_error "$(t ".${CUR_FILE}.nginx.version_detect_fail")" >&2
        return 1
    }
    if [[ "${fresh}" == 1 || ! -f "${NGINX_CONFIG_DIR}/nginx.conf" ||
        ! -d "${NGINX_CONFIG_DIR}/sites-available" ]]; then
        handler_nginx_config || return 1
    fi
    require_managed_nginx || return 1
    SCRIPT_CONFIG="$(jq --arg version "${version}" '.nginx.version = $version' <<<"${SCRIPT_CONFIG}")" || return 1
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"
}

# =============================================================================
# 函数名称: handler_nginx_update
# 功能描述: 更新 Nginx。
# 参数: 无
# 返回值: 无 (通过调用 nginx.sh 脚本执行更新)
# =============================================================================
function handler_nginx_update() {
    local version=''
    local -a options=()
    [[ "${1:-}" != --prebuilt ]] || options+=(--prebuilt)
    # 调用 nginx.sh 更新 Nginx；其 update 分支会同时刷新 systemd 服务配置。
    exec_nginx --update "${options[@]}" || return 1
    if version="$(nginx_candidate_version /usr/sbin/nginx 2>/dev/null)" && [[ -n "${version}" ]]; then
        SCRIPT_CONFIG="$(jq -e 'select(type == "object")' "${SCRIPT_CONFIG_PATH}")" || return 1
        reject_nginx_action_in_cdn_direct_mode || return 1
        SCRIPT_CONFIG="$(jq -e --arg version "${version}" '.nginx.version = $version' <<<"${SCRIPT_CONFIG}")" || return 1
        write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
        migrate_nginx_http01_redirect || return 1
    else
        log_error "$(t ".${CUR_FILE}.nginx.version_detect_fail")" >&2
        return 1
    fi
}

# =============================================================================
# 函数名称: handler_nginx_purge
# 功能描述: 卸载 Nginx，并重置脚步配置。
# 参数: 无
# 返回值: 无 (通过调用 nginx.sh 脚本执行卸载)
# =============================================================================
function handler_nginx_purge() {
    local previous_site_config="${SCRIPT_CONFIG}"
    local source_paths path resolved prefix="${NGINX_CONFIG_DIR%/conf}"
    local -a preserve=()
    if current_protocol_uses_nginx; then
        log_error "$(t '.handler.nginx.in_use')" >&2
        return 1
    fi
    # Direct CDN and HY2 can use custom inputs inside a former Nginx prefix.
    # Losing the original private key would break certificate replacement.
    source_paths="$(jq -r '.xray | (
        (select(.cdnCertSource == "2") | .cdnCertFullchain,.cdnCertPrivkey),
        (select(.cdnDownCertSource == "2") | .cdnDownCertFullchain,.cdnDownCertPrivkey),
        (select(.hy2CertSource == "3") | .hy2CertFullchain,.hy2CertPrivkey))
        | strings | select(startswith("/"))' <<<"${SCRIPT_CONFIG}")" || return 1
    while IFS= read -r path; do
        [[ -n "${path}" ]] || continue
        resolved="$(realpath -m -- "${path}")" || return 1
        if [[ "${path}" == "${prefix}/"* || "${resolved}" == "${prefix}/"* ]]; then
            log_error "$(t '.handler.nginx.cert_in_use') ${path}" >&2
            return 1
        fi
    done <<<"${source_paths}"
    # Direct CDN still reads these shared hostnames and the ACME email.
    if is_cdn_direct_mode; then
        preserve=(cdn cdnDown ca)
    elif current_config_uses_hy2; then
        preserve=(ca)
    fi
    exec_nginx --purge || return 1
    # Uninstalling a retained front end must also stop its selected backend.
    # Keep the Compose files and volumes for the separate Cloudreve menu.
    case "$(jq -r '.nginx.web // ""' <<<"${previous_site_config}")" in
    v3) handler_cloudreve_v3 stop || log_warn "$(t '.handler.nginx.purge_web')" >&2 ;;
    v4) handler_cloudreve_v4 stop || log_warn "$(t '.handler.nginx.purge_web')" >&2 ;;
    esac
    firewall_owned_close 'nginx' '' 1 || log_warn "$(t '.handler.nginx.purge_firewall')" >&2
    SCRIPT_CONFIG="$(reset_json_fields "${SCRIPT_CONFIG}" nginx "${preserve[@]}")" || return 1
    write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}" || return 1
    handler_cleanup_previous_sites "${previous_site_config}" renew-only || log_warn "$(t '.main.old_sites_cleanup_failed')" >&2
    if ! handler_disable_nginx_cron; then
        log_warn "$(t '.main.nginx_cron_cleanup_failed')" >&2
        return 1
    fi
}

# =============================================================================
# 函数名称: handler_nginx_cron
# 功能描述: 管理 Nginx 更新的 Cron 任务。
#           1. 检查 Nginx 是否已安装。
#           2. 检查 Cron 任务是否存在。
#           3. 如果存在则移除。
#           4. 如果不存在则添加 (每天 3:00 执行更新)。
# 参数: 无
# 返回值: 无 (通过 crontab 命令管理任务)
# =============================================================================
function handler_nginx_cron() {
    local action="${1:-toggle}" current_crontab line rendered='' removed=0
    local cron_cmd version
    version="$(jq -r '.nginx.version // ""' <<<"${SCRIPT_CONFIG}")" || return 1
    current_crontab="$(read_current_crontab)" || return 1
    if [[ -n "${current_crontab}" ]]; then
        while IFS= read -r line; do
            if is_managed_nginx_cron_line "${line}" "${NGINX_PATH}"; then
                removed=1
            else
                rendered+="${line}"$'\n'
            fi
        done <<<"${current_crontab}"
    fi
    if [[ "${removed}" == 1 ]]; then
        printf '%s' "${rendered}" | crontab - || return 1
        log_info "$(t ".${CUR_FILE}.nginx.close_cron")" >&2
    elif [[ "${action}" == toggle && -n "${version}" ]]; then
        printf -v cron_cmd '%q' "${NGINX_PATH}"
        cron_cmd="${cron_cmd//%/\\%}"
        printf '%s0 3 * * * bash %s --update >/dev/null 2>&1\n' "${rendered}" "${cron_cmd}" | crontab - || return 1
        log_info "$(t ".${CUR_FILE}.nginx.open_cron")" >&2
    fi
}

function handler_disable_nginx_cron() {
    cmd_exists crontab || return 0
    handler_nginx_cron disable
}

function render_nginx_site_xhttp_path() {
    local source_file="$1"
    local output_file="$2"
    local xhttp_path="$3"

    [[ -f "${source_file}" && ! -L "${source_file}" ]] || return 1
    [[ "$(head -n 1 "${source_file}" | tr -d '\r')" == '# xray_script' ]] || return 1

    awk -v xhttp_path="${xhttp_path}" '
        {
            comparable_line = $0
            sub(/\r$/, "", comparable_line)
        }
        comparable_line ~ /^[[:space:]]*#[[:space:]]*xhttp path[[:space:]]*$/ {
            print
            if ((getline next_line) <= 0) {
                exit 42
            }
            has_cr = (next_line ~ /\r$/)
            sub(/\r$/, "", next_line)
            if (next_line !~ /^[[:space:]]*location[[:space:]]+[^[:space:]{]+[[:space:]]*\{[[:space:]]*$/) {
                exit 42
            }
            sub(/location[[:space:]]+[^[:space:]{]+[[:space:]]*\{/, "location " xhttp_path " {", next_line)
            print next_line (has_cr ? "\r" : "")
            updated = 1
            next
        }
        { print }
        END {
            if (!updated) {
                exit 42
            }
        }
    ' "${source_file}" >"${output_file}"
}

# Keep backups outside sites-enabled, whose wildcard include would otherwise
# load both the old and the new server block during nginx -T.
function stage_nginx_xhttp_sites() {
    local work="$1" path="$2" domain site enabled staged
    local -A seen=()
    local names=()
    shift 2
    for domain in "$@"; do
        [[ -n "${domain}" ]] || continue
        if ! nginx_site_can_replace "${domain}"; then
            log_error "$(t '.nginx.ownership_conflict') ${domain}" >&2
            return 1
        fi
        [[ -z "${seen[${domain}]:-}" ]] || continue
        seen["${domain}"]=1
        names+=("${domain}.conf")
    done
    [[ "${#names[@]}" -gt 0 ]] || return 1

    # Preflight, render and snapshot the entire pair before touching either site.
    mkdir -- "${work}"/{new,old,enabled,missing} || return 1
    local name
    for name in "${names[@]}"; do
        site="${NGINX_CONFIG_DIR}/sites-available/${name}"
        enabled="${NGINX_CONFIG_DIR}/sites-enabled/${name}"
        staged="${work}/new/${name}"
        render_nginx_site_xhttp_path "${site}" "${staged}" "${path}" || return 1
        if ! cmp -s -- "${site}" "${staged}"; then
            cp -p -- "${site}" "${work}/old/${name}" || return 1
            chmod --reference="${site}" "${staged}" || return 1
            chown --reference="${site}" "${staged}" || return 1
        fi
        # A managed relative symlink is already correct. Migrate legacy copies.
        if [[ ! -L "${enabled}" ]]; then
            if [[ -f "${enabled}" ]]; then
                cp -p -- "${enabled}" "${work}/enabled/${name}" || return 1
            else
                : >"${work}/missing/${name}" || return 1
            fi
        fi
    done

    mkdir -p -- "${NGINX_CONFIG_DIR}/sites-enabled" || return 1
    for name in "${names[@]}"; do
        nginx_site_can_replace "${name%.conf}" || return 1
        site="${NGINX_CONFIG_DIR}/sites-available/${name}"
        enabled="${NGINX_CONFIG_DIR}/sites-enabled/${name}"
        if [[ -f "${work}/old/${name}" ]]; then
            NGINX_CONFIG_CHANGED=1
            mv -fT -- "${work}/new/${name}" "${site}" || return 1
        fi
        if [[ -f "${work}/enabled/${name}" || -f "${work}/missing/${name}" ]]; then
            NGINX_CONFIG_CHANGED=1
            ln -sfnT -- "${site}" "${enabled}" || return 1
        fi
    done
}

function restore_nginx_xhttp_sites() {
    local work="$1" backup name path failed=0
    for backup in "${work}"/{old,enabled,missing}/*.conf; do
        [[ -f "${backup}" ]] || continue
        name="${backup##*/}"
        # A concurrent administrator edit must also survive the rollback.
        if ! nginx_site_can_replace "${name%.conf}"; then
            failed=1
            continue
        fi
        path="${NGINX_CONFIG_DIR}/sites-enabled/${name}"
        case "${backup#"$work"/}" in
        old/*) mv -fT -- "${backup}" "${NGINX_CONFIG_DIR}/sites-available/${name}" || failed=1 ;;
        enabled/*) mv -fT -- "${backup}" "${path}" || failed=1 ;;
        missing/*) rm -f -- "${path}" || failed=1 ;;
        esac
    done
    NGINX_CONFIG_CHANGED=0
    return "${failed}"
}

function handler_sync_nginx_xhttp_path() {
    local config_tag xhttp_path work="${1:-}" domains=()
    NGINX_CONFIG_CHANGED=0
    config_tag="$(jq -r '.xray.tag // ""' <<<"${SCRIPT_CONFIG}")" || return 1
    protocol_uses_nginx "${config_tag}" "$(get_cdn_backend)" || return 0

    xhttp_path="$(normalize_xhttp_path "$(jq -r '.xray.path // ""' <<<"${SCRIPT_CONFIG}")")"
    if [[ -z "${xhttp_path}" ]] || ! validate_nginx_xhttp_path "${xhttp_path}"; then
        log_error "$(t ".${CUR_FILE}.nginx.path_invalid")" >&2
        return 1
    fi
    case "${config_tag,,}" in
    cdn) domains=("$(jq -r '.nginx.cdn // ""' <<<"${SCRIPT_CONFIG}")"
        "$(jq -r '.nginx.cdnDown // ""' <<<"${SCRIPT_CONFIG}")") ;;
    sni) domains=("$(jq -r '.nginx.domain // ""' <<<"${SCRIPT_CONFIG}")"
        "$(jq -r '.nginx.cdn // ""' <<<"${SCRIPT_CONFIG}")") ;;
    esac

    # The service wrapper owns the backups until validation and activation pass.
    if [[ -z "${work}" ]]; then
        work="$(mktemp -d "${NGINX_CONFIG_DIR}/.xhttp.XXXXXX")" || return 1
    fi
    if ! stage_nginx_xhttp_sites "${work}" "${xhttp_path}" "${domains[@]}"; then
        log_error "$(t ".${CUR_FILE}.nginx.path_sync_fail")" >&2
        if [[ -z "${1:-}" ]]; then
            if [[ "${NGINX_CONFIG_CHANGED}" == 1 ]]; then
                restore_nginx_xhttp_sites "${work}" || return 1
            fi
            rm -rf -- "${work}"
        fi
        return 1
    fi
    [[ -n "${1:-}" ]] || rm -rf -- "${work}"
}

function validate_nginx_effective_config() {
    local parsed domain domains
    # -T runs the same test as -t and reports the files actually included.
    parsed="$(/usr/sbin/nginx -T -c "${NGINX_CONFIG_DIR}/nginx.conf")" || return 1
    current_protocol_uses_nginx || return 0
    grep -Fxq "# configuration file ${NGINX_CONFIG_DIR}/modules-enabled/stream.conf:" <<<"${parsed}" &&
        grep -Eq '^[[:space:]]*listen[[:space:]]+443[[:space:]]+reuseport;' <<<"${parsed}" || return 1
    domains="$(jq -er 'if (.xray.tag | ascii_downcase) == "sni"
        then [.nginx.domain,.nginx.cdn] else [.nginx.cdn] + [(.nginx.cdnDown // "") | select(length > 0)] end |
        if all(.[]; type == "string" and length > 0) then .[] else error("missing nginx domain") end' <<<"${SCRIPT_CONFIG}")" || return 1
    while IFS= read -r domain; do
        nginx_site_is_managed "${domain}" &&
            grep -Fxq "# configuration file ${NGINX_CONFIG_DIR}/sites-enabled/${domain}.conf:" <<<"${parsed}" || return 1
    done <<<"${domains}"
}

function handler_nginx_start() {
    handler_apply_nginx "${1:-start}"
}

# =============================================================================
# 函数名称: handler_nginx_stop
# 功能描述: 停止 nginx 服务。
#           1. 检查 nginx 服务是否正在运行。
#           2. 如果正在运行则停止服务。
#           3. 检查 nginx 服务是否已设置开机自启。
#           4. 如果已设置则禁用开机自启。
# 参数: 无
# 返回值: 无 (通过 systemctl 命令执行操作)
# =============================================================================
function handler_nginx_stop() {
    require_managed_nginx owned || return 1
    if systemctl -q is-active nginx && ! systemctl -q stop nginx; then
        log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_stop_fail")" >&2
        return 1
    fi
    if systemctl -q is-enabled nginx && ! systemctl -q disable nginx; then
        log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_disable_fail")" >&2
        return 1
    fi
    return 0
}

function handler_disable_cdn_web_stack() {
    local cleanup_failed=0

    # These are resource cleanups, not listener ownership changes. A Docker or
    # crontab problem must be reported, but must not roll back an already
    # healthy direct-Xray listener and take the node offline.
    handler_disable_nginx_cron || cleanup_failed=1
    (handler_cloudreve_v3 'stop') || cleanup_failed=1
    (handler_cloudreve_v4 'stop') || cleanup_failed=1
    if [[ "${cleanup_failed}" -ne 0 ]]; then
        log_warn "$(t ".${CUR_FILE}.cdn_direct.cleanup_incomplete")" >&2
    fi
    return 0
}

# =============================================================================
# 函数名称: handler_nginx_restart
# 功能描述: 重启 nginx 服务。
#           1. 检查 nginx 服务是否正在运行。
#           2. 如果正在运行则重启服务，否则启动服务。
#           3. 检查 nginx 服务是否已设置开机自启。
#           4. 如果未设置则启用开机自启。
# 参数: 无
# 返回值: 无 (通过 systemctl 命令执行操作)
# =============================================================================
function handler_nginx_restart() {
    handler_apply_nginx "${1:-restart}"
}

function prepare_nginx_restart() {
    local nginx_conf="${NGINX_CONFIG_DIR}/nginx.conf"
    if [[ -f "${nginx_conf}" ]]; then
        sed -i \
            -e 's#^\([[:space:]]*\)ssl_ecdh_curve[[:space:]].*secp256r1.*;#\1ssl_ecdh_curve            X25519:prime256v1:secp384r1;#' \
            -e 's|^\([[:space:]]*\)\(ssl_stapling[[:space:]][^;]*;\)|\1# \2|' \
            -e 's|^\([[:space:]]*\)\(ssl_stapling_verify[[:space:]][^;]*;\)|\1# \2|' \
            "${nginx_conf}" || return 1
    fi

    # 动态检测 nginx 二进制是否包含 brotli 压缩模块，如果不包含，则自动注释 general.conf 中的 brotli 配置，以防 Nginx 启动/重载报错
    if cmd_exists 'nginx' && ! nginx -V 2>&1 | grep -qi 'brotli'; then
        if [[ -f "${NGINX_CONFIG_DIR}/nginxconfig.io/general.conf" ]]; then
            sed -i 's|^\([[:space:]]*\)brotli|\1#brotli|g' "${NGINX_CONFIG_DIR}/nginxconfig.io/general.conf" || return 1
        fi
    fi
}

# Service migration can restart both daemons. Validate the complete site set first.
function migrate_nginx_service_if_needed() {
    # 常用的改域名/切换 Web 流程也会直接走 restart；发现旧的破坏性 unit 时
    # 立即迁移，避免它再次删除 Xray 正在使用的共享 Socket 目录。
    if [[ -f "${NGINX_SERVICE_PATH}" ]]; then
        if grep -Eq 'rm[[:space:]]+-rf[[:space:]]+/dev/shm/nginx(/|[[:space:]]|$)|ExecStopPost=.*dev/shm/nginx' "${NGINX_SERVICE_PATH}" ||
            ! grep -Eq '^UMask=0007[[:space:]]*$' "${NGINX_SERVICE_PATH}" ||
            ! grep -Fq -- '-m 2770 /dev/shm/nginx' "${NGINX_SERVICE_PATH}" ||
            ! grep -Fq 'xray-nginx' "${NGINX_SERVICE_PATH}"; then
            exec_nginx --service-config || return 1
        fi
    fi
}

function apply_nginx_service_state() {
    local mode="$1" was_active="$2" was_enabled="$3"
    # Domain, certificate and web changes must also work during maintenance.
    # Validate the on-disk configuration but leave a stopped master alone.
    if [[ "${mode}" == refresh ]]; then
        [[ "${was_active}" == 1 ]] || return 0
        migrate_nginx_service_if_needed && systemctl -q reload nginx &&
            systemctl -q is-active nginx
        return $?
    fi
    if [[ "${mode}" == restart ]]; then
        migrate_nginx_service_if_needed || return 1
        systemctl reset-failed nginx 2>/dev/null || true
    fi
    if [[ "${was_active}" == 0 ]]; then
        if ! systemctl -q start nginx; then
            log_error "$(t ".${CUR_FILE}.nginx.start_fail")" >&2
            return 1
        fi
    elif [[ "${mode}" == restart ]]; then
        if ! systemctl -q restart nginx; then
            log_error "$(t ".${CUR_FILE}.nginx.restart_fail")" >&2
            return 1
        fi
    elif [[ "${mode}" == recover || "${NGINX_CONFIG_CHANGED}" == 1 ]]; then
        systemctl -q reload nginx || return 1
    fi
    if [[ "${was_enabled}" == 0 ]] && ! systemctl -q enable nginx; then
        log_error "$(t ".${CUR_FILE}.nginx.enable_fail")" >&2
        return 1
    fi
    if ! systemctl -q is-active nginx; then
        log_error "$(t ".${CUR_FILE}.nginx.active_fail")" >&2
        return 1
    fi
}

function handler_apply_nginx() {
    local mode="$1" work result=1 attempted=0 active=0 enabled=0
    require_managed_nginx || return 1
    work="$(mktemp -d "${NGINX_CONFIG_DIR}/.xhttp.XXXXXX")" || return 1
    if handler_sync_nginx_xhttp_path "${work}"; then
        systemctl -q is-active nginx && active=1
        systemctl -q is-enabled nginx && enabled=1
        if [[ "${mode}" == if-needed && ( "${NGINX_CONFIG_CHANGED}" == 1 || "${active}" == 0 || "${enabled}" == 0 ) ]]; then
            mode=restart
        fi
        if { [[ "${mode}" != restart && "${mode}" != refresh ]] || prepare_nginx_restart; } &&
            validate_nginx_effective_config; then
            if [[ "${mode}" == if-needed ]]; then
                result=0
            else
                attempted=1
                apply_nginx_service_state "${mode}" "${active}" "${enabled}" && result=0
            fi
        else
            log_error "$(t ".${CUR_FILE}.nginx.config_invalid")" >&2
        fi
    fi
    if [[ "${result}" != 0 ]]; then
        if [[ "${NGINX_CONFIG_CHANGED}" == 1 ]] && ! restore_nginx_xhttp_sites "${work}"; then
            log_error "$(t ".${CUR_FILE}.nginx.path_sync_fail") ${work}" >&2
            return 1
        fi
        if [[ "${attempted}" == 1 ]]; then
            # Restore the previous listener without stopping Xray or changing
            # the saved Xray lifecycle during a failed Nginx-only operation.
            if [[ "${active}" == 1 ]]; then
                systemctl -q reload-or-restart nginx || log_error "$(t ".${CUR_FILE}.nginx.restart_fail")"
            elif systemctl -q is-active nginx; then
                systemctl -q stop nginx || log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_stop_fail")"
            fi
            if [[ "${enabled}" == 0 ]] && systemctl -q is-enabled nginx; then
                systemctl -q disable nginx || log_error "$(t ".${CUR_FILE}.cdn_direct.nginx_disable_fail")"
            fi
        fi
    fi
    rm -rf -- "${work}" || return 1
    return "${result}"
}

# =============================================================================
# 函数名称: handler_ssl_install
# 功能描述: 安装 SSL 证书管理工具 (acme.sh)。
#           1. 检查 acme.sh 是否已安装。
#           2. 如果未安装，则从脚本配置中读取 CA 邮箱。
#           3. 调用 ssl.sh 脚本安装 acme.sh。
# 参数: 无
# 返回值: 无 (通过调用 ssl.sh 脚本执行安装)
# =============================================================================
function handler_ssl_install() {
    # 检查 acme.sh 脚本是否存在
    if [[ ! -e "${ACME_PATH}" ]]; then
        # 从脚本配置中读取 CA 邮箱
        local CA_EMAIL="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.ca')"
        # 调用 ssl.sh 脚本安装 acme.sh
        exec_ssl '--install' "--email=${CA_EMAIL}" || return 1
    fi
}

function render_managed_site_domain() {
    local source_file="$1"
    local output_file="$2"
    local domain="$3"
    local cert_root="${NGINX_CONFIG_DIR}/certs/${domain}"

    [[ -f "${source_file}" && ! -L "${source_file}" ]] || return 1
    [[ "$(head -n 1 "${source_file}" | tr -d '\r')" == '# xray_script' ]] || return 1
    awk -v domain="${domain}" -v cert_root="${cert_root}" '
        /^[[:space:]]*ssl_certificate[[:space:]]+/ {
            sub(/ssl_certificate[[:space:]]+[^;]+;/, "ssl_certificate              " cert_root "/fullchain.pem;")
        }
        /^[[:space:]]*ssl_certificate_key[[:space:]]+/ {
            sub(/ssl_certificate_key[[:space:]]+[^;]+;/, "ssl_certificate_key          " cert_root "/privkey.pem;")
        }
        /^[[:space:]]*server_name[[:space:]]+/ {
            sub(/server_name[[:space:]]+[^;]+;/, "server_name               " domain ";")
        }
        { print }
    ' "${source_file}" >"${output_file}" || return 1
    strip_nginx_ipv6_listen_if_unsupported "${output_file}"
}

function strip_nginx_ipv6_listen_if_unsupported() {
    local target_file="$1"
    [[ -r /proc/net/if_inet6 ]] && return 0
    [[ -f "${target_file}" && ! -L "${target_file}" ]] || return 0
    sed -i -E '/^[[:space:]]*listen[[:space:]]+\[::\]:/d' "${target_file}"
}

# Normalize CDN site listeners after an existing installation is reused. Older
# releases converted CDN sites to TCP :443 listeners, while newer releases use
# the shared Xray Unix socket. Leaving one old site in place makes nginx reject
# the pair with "duplicate listen options" when the second CDN domain is added.
function normalize_cdn_site_listener() {
    local site_conf="$1"
    local domain="$2"
    local primary="${3:-n}"
    local canonical='    listen                       unix:/dev/shm/nginx/cdn_to_nginx.sock ssl backlog=2048 so_keepalive=on proxy_protocol;'
    local bare='    listen                       unix:/dev/shm/nginx/cdn_to_nginx.sock;'

    [[ -f "${site_conf}" && ! -L "${site_conf}" ]] || return 0
    nginx_site_has_marker "${site_conf}" || return 0
    valid_domain_filename "${domain}" || return 1

    local listener="${bare}"
    [[ "${primary}" == 'y' ]] && listener="${canonical}"
    sed -i -E \
        -e '/^[[:space:]]*listen[[:space:]]+(\[::\]:)?443([[:space:]]|;)/d' \
        -e "/^[[:space:]]*listen[[:space:]]+unix:\/dev\/shm\/nginx\/cdn_to_nginx\.sock[^;]*;/c\\${listener}" \
        "${site_conf}" || return 1

    if ! grep -q 'cdn_to_nginx\.sock' "${site_conf}"; then
        sed -i "/^[[:space:]]*server[[:space:]]*{/a\\${listener}" "${site_conf}" || return 1
    fi

    if grep -q 'cdn_to_nginx\.sock' "${site_conf}"; then
        if grep -q '^[[:space:]]*server_name[[:space:]]' "${site_conf}"; then
            sed -i -E "s|^[[:space:]]*server_name[[:space:]]+[^;]+;|    server_name               ${domain};|" "${site_conf}" || return 1
        else
            sed -i "/^[[:space:]]*server[[:space:]]*{/a\\    server_name               ${domain};" "${site_conf}" || return 1
        fi
    fi
}

function normalize_cdn_site_listeners() {
    local uplink downlink site_conf domain
    uplink="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdn // ""')"
    downlink="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')"
    if [[ -n "${uplink}" ]]; then
        normalize_cdn_site_listener \
            "${NGINX_CONFIG_DIR}/sites-available/${uplink}.conf" "${uplink}" 'y' || return 1
    fi
    if [[ -n "${downlink}" && "${downlink,,}" != "${uplink,,}" ]]; then
        normalize_cdn_site_listener \
            "${NGINX_CONFIG_DIR}/sites-available/${downlink}.conf" "${downlink}" 'n' || return 1
    fi

    # Also normalize stale CDN site files left by older installations. They
    # are not present in .nginx.cdn/cdnDown anymore, but remain under
    # sites-enabled and can still collide on the shared Unix socket. Keep the
    # configured uplink as the sole listener carrying socket options; every
    # other managed CDN server uses a bare listen directive.
    local sites_dir
    for sites_dir in "${NGINX_CONFIG_DIR}/sites-available" "${NGINX_CONFIG_DIR}/sites-enabled"; do
        while IFS= read -r -d '' site_conf; do
            [[ -f "${site_conf}" && ! -L "${site_conf}" ]] || continue
            nginx_site_has_marker "${site_conf}" || continue
            grep -q 'cdn_to_nginx\.sock' "${site_conf}" || continue
            domain="$(basename "${site_conf}" .conf)"
            [[ "${domain,,}" == "${uplink,,}" ]] && continue
            normalize_cdn_site_listener "${site_conf}" "${domain}" 'n' || return 1
        done < <(find "${sites_dir}" -maxdepth 1 -type f -name '*.conf' -print0 2>/dev/null)
    done
}

function render_nginx_stream_config() {
    local output_file="$1"
    local config_tag domain='' cdn cdn_down=''
    local template="${CONFIG_DIR}/nginx/conf/modules-enabled/stream.conf"

    config_tag="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -er '.xray.tag | strings')" || return 1
    cdn="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -er '.nginx.cdn | strings')" || return 1
    valid_domain_filename "${cdn}" || return 1
    cdn="${cdn,,}"
    case "${config_tag,,}" in
    sni)
        domain="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -er '.nginx.domain | strings')" || return 1
        valid_domain_filename "${domain}" || return 1
        domain="${domain,,}"
        [[ "${domain}" != "${cdn}" ]] || return 1
        ;;
    cdn)
        [[ "$(get_cdn_backend)" == 'nginx' ]] || return 1
        # Standalone CDN has no REALITY/SNI origin domain. Both CDN names
        # terminate TLS at the shared Nginx socket, using their own sites.
        cdn_down="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -er '(.nginx.cdnDown // "") | strings')" || return 1
        if [[ -n "${cdn_down}" ]]; then
            valid_domain_filename "${cdn_down}" || return 1
            cdn_down="${cdn_down,,}"
            [[ "${cdn_down}" != "${cdn}" ]] || return 1
        fi
        ;;
    *) return 1 ;;
    esac
    [[ -f "${template}" ]] || return 1

    awk -v domain="${domain}" -v cdn="${cdn}" -v cdn_down="${cdn_down}" '
        { sub(/\r$/, "") }
        $2 == "nginx_to_xray_vision;" {
            if (domain != "") print "        " domain " nginx_to_xray_vision;"
            next
        }
        $2 == "cdn_to_nginx;" {
            print "        " cdn " cdn_to_nginx;"
            if (cdn_down != "") print "        " cdn_down " cdn_to_nginx;"
            next
        }
        { print }
    ' "${template}" >"${output_file}" || return 1
    strip_nginx_ipv6_listen_if_unsupported "${output_file}"
}

function render_nginx_redirect_config() {
    local output_file="$1"
    local config_tag domain='' cdn='' cdn_down=''
    local template="${CONFIG_DIR}/nginx/conf/conf.d/redirect.conf"
    local -a domains=()

    config_tag="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -er '.xray.tag | strings')" || return 1
    case "${config_tag,,}" in
    sni)
        domain="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -er '.nginx.domain | strings')" || return 1
        cdn="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -er '.nginx.cdn | strings')" || return 1
        valid_domain_filename "${domain}" && valid_domain_filename "${cdn}" || return 1
        domains=("${domain,,}" "${cdn,,}")
        ;;
    cdn)
        [[ "$(get_cdn_backend)" == 'nginx' ]] || return 1
        cdn="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -er '.nginx.cdn | strings')" || return 1
        valid_domain_filename "${cdn}" || return 1
        domains=("${cdn,,}")
        cdn_down="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -er '(.nginx.cdnDown // "") | strings')" || return 1
        if [[ -n "${cdn_down}" ]]; then
            valid_domain_filename "${cdn_down}" || return 1
            domains+=("${cdn_down,,}")
        fi
        ;;
    *) return 1 ;;
    esac
    [[ -f "${template}" ]] || return 1

    awk -v names="${domains[*]}" '
        { sub(/\r$/, "") }
        /^[[:space:]]*server_name[[:space:]]+/ {
            print "    server_name " names ";"
            next
        }
        { print }
    ' "${template}" >"${output_file}" || return 1
    strip_nginx_ipv6_listen_if_unsupported "${output_file}"
}

function update_nginx_redirect_config() {
    local redirect_temp
    mkdir -p -- "${NGINX_CONFIG_DIR}/conf.d" || return 1
    redirect_temp="$(mktemp "${NGINX_CONFIG_DIR}/conf.d/redirect.conf.tmp.XXXXXX")" || return 1
    if ! remove_change_domain_transaction_target "${NGINX_CONFIG_DIR}/conf.d/redirect.conf" 'n' ||
        ! render_nginx_redirect_config "${redirect_temp}" ||
        ! mv -f -- "${redirect_temp}" "${NGINX_CONFIG_DIR}/conf.d/redirect.conf"; then
        rm -f -- "${redirect_temp}"
        return 1
    fi
}

# A server-level User-Agent filter also ran on /.well-known/acme-challenge/.
# Upgrade only the exact previous rendering for these names. Leave local
# edits intact, and restore the old file if the master rejects the change.
function migrate_nginx_http01_redirect() (
    local file="${NGINX_CONFIG_DIR}/conf.d/redirect.conf" tag work
    [[ -f "${file}" && ! -L "${file}" && ! -L "${file%/*}" ]] || return 0
    grep -Fxq '    include     nginxconfig.io/limit.conf;' "${file}" || return 0
    tag="$(protocol_tag_with_retained_nginx "${SCRIPT_CONFIG}")" || return 1
    protocol_uses_nginx "${tag}" "$(get_cdn_backend)" || return 0
    require_managed_nginx || return 1
    SCRIPT_CONFIG="$(jq --arg tag "${tag}" '.xray.tag=$tag' <<<"${SCRIPT_CONFIG}")" || return 1
    work="$(mktemp -d "${NGINX_CONFIG_DIR}/.http01.XXXXXX")" || return 1
    trap 'rm -rf -- "${work}"' EXIT
    render_nginx_redirect_config "${work}/new" || return 1
    sed -e '/^    include     nginxconfig\.io\/zerossl\.conf;$/a\    include     nginxconfig.io/limit.conf;' \
        -e '/^        include nginxconfig\.io\/limit\.conf;$/d' "${work}/new" >"${work}/old" || return 1
    cmp -s -- "${work}/old" "${file}" || return 0
    cp -p -- "${file}" "${work}/backup" && chmod --reference="${file}" "${work}/new" &&
        chown --reference="${file}" "${work}/new" && mv -fT -- "${work}/new" "${file}" || return 1
    if ! validate_nginx_effective_config ||
        { systemctl -q is-active nginx && ! systemctl -q reload nginx; }; then
        if ! mv -fT -- "${work}/backup" "${file}"; then
            trap - EXIT
            log_error "Nginx redirect recovery files retained at ${work}" >&2
        fi
        return 1
    fi
)

function change_domain_transaction_relative_path_is_safe() {
    local relative_path="$1"
    local domain

    case "${relative_path}" in
    modules-enabled/stream.conf | conf.d/redirect.conf)
        return 0
        ;;
    sites-available/*.conf | sites-enabled/*.conf)
        domain="${relative_path#*/}"
        domain="${domain%.conf}"
        [[ "${relative_path}" == "sites-available/${domain}.conf" ||
            "${relative_path}" == "sites-enabled/${domain}.conf" ]] &&
            valid_domain_filename "${domain}"
        ;;
    certs/*)
        domain="${relative_path#certs/}"
        [[ "${relative_path}" == "certs/${domain}" ]] &&
            valid_domain_filename "${domain}"
        ;;
    *)
        return 1
        ;;
    esac
}

function change_domain_transaction_dir_is_safe() {
    local transaction_dir="$1"
    local transaction_parent config_parent

    [[ -d "${transaction_dir}" && ! -L "${transaction_dir}" ]] || return 1
    transaction_parent="$(cd -P -- "$(dirname -- "${transaction_dir}")" && pwd -P)" ||
        return 1
    config_parent="$(cd -P -- "$(dirname -- "${SCRIPT_CONFIG_PATH}")" && pwd -P)" ||
        return 1
    [[ "${transaction_parent}" == "${config_parent}" &&
        "$(basename -- "${transaction_dir}")" == .change-domain.* ]]
}

function snapshot_change_domain_transaction_path() {
    local transaction_dir="$1"
    local relative_path="$2"
    local target_path payload_path state

    change_domain_transaction_dir_is_safe "${transaction_dir}" || return 1
    change_domain_transaction_relative_path_is_safe "${relative_path}" || return 1
    target_path="${NGINX_CONFIG_DIR}/${relative_path}"
    payload_path="${transaction_dir}/root/${relative_path}"

    if [[ -L "${target_path}" ]]; then
        state='symlink'
    elif [[ -f "${target_path}" ]]; then
        state='file'
    elif [[ -d "${target_path}" ]]; then
        [[ "${relative_path}" == certs/* ]] || return 1
        state='directory'
    elif [[ -e "${target_path}" ]]; then
        return 1
    else
        state='missing'
    fi

    printf '%s\t%s\n' "${state}" "${relative_path}" \
        >>"${transaction_dir}/manifest.tsv" || return 1
    if [[ "${state}" != 'missing' ]]; then
        mkdir -p -- "$(dirname -- "${payload_path}")" || return 1
        cp -a -- "${target_path}" "${payload_path}" || return 1
    fi
}

function snapshot_change_domain_script_config() {
    local transaction_dir="$1"
    local state

    if [[ -L "${SCRIPT_CONFIG_PATH}" ]]; then
        state='symlink'
    elif [[ -f "${SCRIPT_CONFIG_PATH}" ]]; then
        state='file'
    elif [[ -e "${SCRIPT_CONFIG_PATH}" ]]; then
        return 1
    else
        state='missing'
    fi
    printf '%s\n' "${state}" >"${transaction_dir}/script-config.state" ||
        return 1
    if [[ "${state}" != 'missing' ]]; then
        cp -a -- \
            "${SCRIPT_CONFIG_PATH}" "${transaction_dir}/script-config.payload" ||
            return 1
    fi
}

function remove_change_domain_transaction_target() {
    local target_path="$1"
    local allow_directory="$2"

    if [[ -L "${target_path}" || -f "${target_path}" ]]; then
        rm -f -- "${target_path}"
    elif [[ -d "${target_path}" ]]; then
        [[ "${allow_directory}" == 'y' ]] || return 1
        rm -rf -- "${target_path}"
    elif [[ -e "${target_path}" ]]; then
        return 1
    fi
}

function restore_change_domain_transaction_target() {
    local target_path="$1"
    local state="$2"
    local payload_path="$3"
    local allow_directory="${4:-n}"

    case "${state}" in
    missing | file | symlink) ;;
    directory)
        [[ "${allow_directory}" == 'y' ]] || return 1
        ;;
    *)
        return 1
        ;;
    esac
    if [[ "${state}" != 'missing' ]]; then
        case "${state}" in
        file) [[ -f "${payload_path}" && ! -L "${payload_path}" ]] || return 1 ;;
        symlink) [[ -L "${payload_path}" ]] || return 1 ;;
        directory)
            [[ -d "${payload_path}" && ! -L "${payload_path}" ]] || return 1
            ;;
        esac
    fi

    remove_change_domain_transaction_target \
        "${target_path}" "${allow_directory}" || return 1
    [[ "${state}" != 'missing' ]] || return 0
    mkdir -p -- "$(dirname -- "${target_path}")" || return 1
    cp -a -- "${payload_path}" "${target_path}"
}

function restore_change_domain_transaction() {
    local transaction_dir="$1"
    local state relative_path target_path payload_path script_state=''
    local restore_status=0

    change_domain_transaction_dir_is_safe "${transaction_dir}" || return 1
    [[ -f "${transaction_dir}/manifest.tsv" &&
        ! -L "${transaction_dir}/manifest.tsv" ]] || return 1
    while IFS=$'\t' read -r state relative_path ||
        [[ -n "${state}" || -n "${relative_path}" ]]; do
        if ! change_domain_transaction_relative_path_is_safe "${relative_path}"; then
            restore_status=1
            continue
        fi
        target_path="${NGINX_CONFIG_DIR}/${relative_path}"
        payload_path="${transaction_dir}/root/${relative_path}"
        restore_change_domain_transaction_target \
            "${target_path}" "${state}" "${payload_path}" \
            "$([[ "${relative_path}" == certs/* ]] && printf 'y' || printf 'n')" ||
            restore_status=1
    done <"${transaction_dir}/manifest.tsv"

    [[ "${2:-1}" == 1 ]] || return 1
    if [[ -f "${transaction_dir}/script-config.state" &&
        ! -L "${transaction_dir}/script-config.state" ]] &&
        script_state="$(<"${transaction_dir}/script-config.state")"; then
        restore_change_domain_transaction_target \
            "${SCRIPT_CONFIG_PATH}" "${script_state}" \
            "${transaction_dir}/script-config.payload" 'n' ||
            restore_status=1
    else
        restore_status=1
    fi
    if [[ "${restore_status}" -eq 0 ]]; then
        SCRIPT_CONFIG="$(jq '.' "${SCRIPT_CONFIG_PATH}")" || restore_status=1
    fi
    return "${restore_status}"
}

function cleanup_change_domain_transaction() {
    local transaction_dir="$1"

    change_domain_transaction_dir_is_safe "${transaction_dir}" || return 1
    rm -rf -- "${transaction_dir}"
}

# 域名迁移事务的域名校验失败时给出可见原因：静默 return 1 会让用户完全不知道哪里不对
function _change_domain_invalid() {
    local domain="$1"
    local message
    message="$(t ".${CUR_FILE}.nginx.domain_invalid" |
        sed "s/\${DOMAIN_FILENAME_MAX_LENGTH}/${DOMAIN_FILENAME_MAX_LENGTH}/")"
    log_error "${message}${domain}" >&2
}

function create_change_domain_transaction() {
    local old_domain="$1"
    local new_domain="$2"
    local transaction_parent transaction_dir domain
    local domains=()

    if [[ -n "${old_domain}" ]] && ! valid_domain_filename "${old_domain}"; then
        _change_domain_invalid "${old_domain}"
        return 1
    fi
    if [[ -n "${new_domain}" ]] && ! valid_domain_filename "${new_domain}"; then
        _change_domain_invalid "${new_domain}"
        return 1
    fi
    transaction_parent="$(cd -P -- "$(dirname -- "${SCRIPT_CONFIG_PATH}")" && pwd -P)" ||
        return 1
    transaction_dir="$(
        mktemp -d "${transaction_parent}/.change-domain.XXXXXX"
    )" || return 1
    if ! : >"${transaction_dir}/manifest.tsv" ||
        ! snapshot_change_domain_script_config "${transaction_dir}"; then
        cleanup_change_domain_transaction "${transaction_dir}" 2>/dev/null || true
        return 1
    fi

    [[ -z "${old_domain}" ]] || domains+=("${old_domain}")
    if [[ -n "${new_domain}" && "${new_domain}" != "${old_domain}" ]]; then
        domains+=("${new_domain}")
    fi
    # Web selection and path reconciliation can also touch the companion site.
    local companion companions
    companions="$(jq -r '[.nginx.domain,.nginx.cdn,.nginx.cdnDown] |
        map(select(type == "string" and length > 0)) | unique[]' <<<"${SCRIPT_CONFIG}")" || {
        cleanup_change_domain_transaction "${transaction_dir}" || true
        return 1
    }
    while IFS= read -r companion; do
        if [[ -n "${companion}" && "${companion}" != "${old_domain}" && "${companion}" != "${new_domain}" ]]; then
            domains+=("${companion}")
        fi
    done <<<"${companions}"
    for domain in "${domains[@]}"; do
        if ! snapshot_change_domain_transaction_path \
                "${transaction_dir}" "sites-available/${domain}.conf" ||
            ! snapshot_change_domain_transaction_path \
                "${transaction_dir}" "sites-enabled/${domain}.conf"; then
            cleanup_change_domain_transaction "${transaction_dir}" 2>/dev/null || true
            return 1
        fi
    done
    if ! snapshot_change_domain_transaction_path \
            "${transaction_dir}" 'modules-enabled/stream.conf' ||
        ! snapshot_change_domain_transaction_path \
            "${transaction_dir}" 'conf.d/redirect.conf' ||
        { [[ -n "${new_domain}" ]] && ! snapshot_change_domain_transaction_path \
            "${transaction_dir}" "certs/${new_domain}"; }; then
        cleanup_change_domain_transaction "${transaction_dir}" 2>/dev/null || true
        return 1
    fi
    printf '%s\n' "${transaction_dir}"
}

# Read all certificate choices before removing any site. The caller owns
# the result variables used by the staging and commit helpers below.
function read_domain_certificate_inputs() {
    cert_source_reply="$(echo "${SCRIPT_CONFIG}" | jq -r --arg key "${target_domain}" '.nginx.certificates[$key].source // ""')" || return 1
    local cached_hostname
    cached_hostname="$(echo "${SCRIPT_CONFIG}" | jq -r --arg key "${target_domain}" '.nginx.certificates[$key].hostname // ""')" || return 1
    cached_fullchain="$(echo "${SCRIPT_CONFIG}" | jq -r --arg key "${target_domain}" '.nginx.certificates[$key].fullchain // ""')" || return 1
    cached_privkey="$(echo "${SCRIPT_CONFIG}" | jq -r --arg key "${target_domain}" '.nginx.certificates[$key].privkey // ""')" || return 1

    # 证书缓存只属于它签发时使用的主机名，不能按 SNI/CDN 角色盲目复用。
    if [[ "${cached_hostname}" != "${new_domain}" ]]; then
        cert_source_reply=''
        cached_fullchain=''
        cached_privkey=''
    fi
    if [[ "${target_domain}" == 'cdnDown' && -z "${cert_source_reply}" ]]; then
        local uplink_cert_source uplink_fullchain uplink_privkey
        uplink_cert_source="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.certificates.cdn.source // ""')"
        uplink_fullchain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.certificates.cdn.fullchain // ""')"
        uplink_privkey="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.certificates.cdn.privkey // ""')"
        if [[ "${uplink_cert_source}" == '2' ]] &&
            validate_cdn_direct_certificate "${uplink_fullchain}" "${uplink_privkey}" "${new_domain}"; then
            cert_source_reply='2'
            cached_fullchain="${uplink_fullchain}"
            cached_privkey="${uplink_privkey}"
        fi
    fi

    local retry_source=0
    while true; do
        retry_source=0
        while [[ ! "${cert_source_reply}" =~ ^[12]$ ]]; do
            if [[ -n "${cert_source_reply}" ]]; then
                log_tip "$(t ".${CUR_FILE}.cert_source.source_invalid")" >&2
            fi
            local cert_prompt_key='prompt_cdn'
            if [[ "${CONFIG_TAG,,}" == 'sni' && "${target_domain}" == 'domain' ]]; then
                cert_prompt_key='prompt_sni_domain'
            elif [[ "${CONFIG_TAG,,}" == 'sni' ]]; then
                cert_prompt_key='prompt_sni_cdn'
            elif [[ "${target_domain}" == 'cdnDown' ]]; then
                cert_prompt_key='prompt_cdn_down'
            fi
            log_config_prompt "$(t ".${CUR_FILE}.cert_source.${cert_prompt_key}")"
            cert_source_reply="$(read_line_or_abort)" || return 1
            cert_source_reply="${cert_source_reply#"${cert_source_reply%%[![:space:]]*}"}"
            cert_source_reply="${cert_source_reply%"${cert_source_reply##*[![:space:]]}"}"
            cert_source_reply="${cert_source_reply:-1}"
            if [[ "${cert_source_reply}" == '0' || "${cert_source_reply}" == '!q' ]]; then
                return 1
            fi
        done
        if [[ "${cert_source_reply}" == "2" ]]; then
            local user_fullchain="${cached_fullchain}"
            local user_privkey="${cached_privkey}"
            while true; do
                if [[ -z "${user_fullchain}" || -z "${user_privkey}" || ! -r "${user_fullchain}" || ! -r "${user_privkey}" ]]; then
                    while true; do
                        log_config_prompt "$(t ".${CUR_FILE}.cert_source.fullchain")"
                        user_fullchain="$(read_line_or_abort)" || return 1
                        user_fullchain="${user_fullchain#"${user_fullchain%%[![:space:]]*}"}"
                        user_fullchain="${user_fullchain%"${user_fullchain##*[![:space:]]}"}"
                        if [[ "${user_fullchain}" == '0' || "${user_fullchain}" == '!q' ]]; then
                            retry_source=1
                            cert_source_reply=''
                            cached_fullchain=''
                            cached_privkey=''
                            break
                        fi
                        [[ -z "${user_fullchain}" ]] && continue
                        if [[ ! -r "${user_fullchain}" ]]; then
                            log_warn "$(t ".${CUR_FILE}.cert_source.path_invalid") ($(t '.handler.common.cancel_hint'))" >&2
                            continue
                        fi
                        break
                    done
                    [[ "${retry_source}" -eq 1 ]] && break
                    while true; do
                        log_config_prompt "$(t ".${CUR_FILE}.cert_source.privkey")"
                        user_privkey="$(read_line_or_abort)" || return 1
                        user_privkey="${user_privkey#"${user_privkey%%[![:space:]]*}"}"
                        user_privkey="${user_privkey%"${user_privkey##*[![:space:]]}"}"
                        if [[ "${user_privkey}" == '0' || "${user_privkey}" == '!q' ]]; then
                            retry_source=1
                            cert_source_reply=''
                            cached_fullchain=''
                            cached_privkey=''
                            break
                        fi
                        [[ -z "${user_privkey}" ]] && continue
                        if [[ ! -r "${user_privkey}" ]]; then
                            log_warn "$(t ".${CUR_FILE}.cert_source.path_invalid") ($(t '.handler.common.cancel_hint'))" >&2
                            continue
                        fi
                        break
                    done
                    [[ "${retry_source}" -eq 1 ]] && break
                fi
                if validate_cdn_direct_certificate "${user_fullchain}" "${user_privkey}" "${new_domain}"; then
                    cached_fullchain="${user_fullchain}"
                    cached_privkey="${user_privkey}"
                    return 0
                fi
                log_error "$(t ".${CUR_FILE}.cert_source.cert_invalid")" >&2
                log_tip "$(t '.handler.common.retry_or_cancel')" >&2
                user_fullchain=''
                user_privkey=''
                cached_fullchain=''
                cached_privkey=''
            done
            [[ "${retry_source}" -eq 1 ]] && continue
        else
            cert_reuse_choice="$(prompt_cert_reuse "${new_domain}" "nginx")" || return 1
            if [[ "${cert_reuse_choice}" == new && -z "$(jq -r '.nginx.ca // ""' <<<"${SCRIPT_CONFIG}")" ]]; then
                exec_read email || return 1
            fi
            return 0
        fi
    done
}

# Stage files only. The transaction caller owns rollback on errors and signals.
function stage_domain_files() {
    if [[ "${target_domain}" == 'cdnDown' && -z "${new_domain}" ]]; then
        if [[ -n "${old_domain}" ]] && {
            ! remove_change_domain_transaction_target "${NGINX_CONFIG_DIR}/sites-available/${old_domain}.conf" 'n' ||
            ! remove_change_domain_transaction_target "${NGINX_CONFIG_DIR}/sites-enabled/${old_domain}.conf" 'n';
        }; then
            return 1
        fi
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '
            .nginx.certificates //= {} |
            .nginx.cdnDown = "" |
            .nginx.certificates.cdnDown = {hostname:"",source:"",fullchain:"",privkey:""} |
            .xray.cdnDownCertHostname = "" |
            .xray.cdnDownCertSource = "" |
            .xray.cdnDownCertFullchain = "" |
            .xray.cdnDownCertPrivkey = ""
        ')"
        # Removing the downlink site must also remove its public SNI map
        # entry; otherwise it keeps reaching the uplink/default TLS site.
        if [[ "${CONFIG_TAG,,}" == 'cdn' && "$(get_cdn_backend)" == 'nginx' ]]; then
            local downlink_stream_temp
            downlink_stream_temp="$(mktemp "${NGINX_CONFIG_DIR}/modules-enabled/stream.conf.tmp.XXXXXX")" || {
                return 1
            }
            if ! render_nginx_stream_config "${downlink_stream_temp}" ||
                ! remove_change_domain_transaction_target "${NGINX_CONFIG_DIR}/modules-enabled/stream.conf" 'n' ||
                ! mv -f -- "${downlink_stream_temp}" "${NGINX_CONFIG_DIR}/modules-enabled/stream.conf"; then
                rm -f -- "${downlink_stream_temp}"
                return 1
            fi
            update_nginx_redirect_config || return 1
        fi
        if ! write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"; then
            return 1
        fi
        return 0
    fi
    local site_conf="${NGINX_CONFIG_DIR}/sites-available/${new_domain}.conf"
    local template_domain="${target_domain}"
    [[ "${target_domain}" == 'cdnDown' ]] && template_domain='cdn'
    if [[ -n "${old_domain}" && "${old_domain}" != "${new_domain}" ]]; then
        remove_change_domain_transaction_target "${NGINX_CONFIG_DIR}/sites-available/${old_domain}.conf" n &&
            remove_change_domain_transaction_target "${NGINX_CONFIG_DIR}/sites-enabled/${old_domain}.conf" n || return 1
    fi
    if [[ ! -e "${site_conf}" || "${stop_cert_service}" == n || "${old_domain}" != "${new_domain}" ]]; then
        remove_change_domain_transaction_target "${site_conf}" n &&
            remove_change_domain_transaction_target "${NGINX_CONFIG_DIR}/sites-enabled/${new_domain}.conf" n || return 1
        if ! cp -f \
                "${CONFIG_DIR}/nginx/conf/sites-available/${template_domain}.example.com.conf" \
                "${site_conf}" ||
            ! strip_nginx_ipv6_listen_if_unsupported "${site_conf}" ||
        # 替换配置文件中的 example.com 为实际域名
            ! sed -i "s|example.com|${new_domain}|g" "${site_conf}" ||
        # 替换配置文件中的 /yourpath 为 xhttp path
            ! sed -i "s|/yourpath|${XHTTP_PATH}|g" "${site_conf}"; then
            return 1
        fi
        if [[ "${CONFIG_TAG,,}" == "cdn" && ( "${target_domain}" == "cdn" || "${target_domain}" == "cdnDown" ) ]]; then
            # CDN sites share the Xray Unix socket. Keep that listener and add
            # the domain name; converting both sites to listen 443 creates
            # duplicate listen options when an optional downlink is enabled.
            # Nginx accepts the socket options (ssl/backlog/proxy_protocol)
            # only on the first server block. A second server block that
            # repeats the options is rejected as "duplicate listen options"
            # for the Unix socket, even when the options are identical. Keep
            # the full options on the uplink site and use a bare listen on the
            # downlink site; the shared socket retains SSL/PROXY settings.
            if [[ "${target_domain}" == "cdnDown" ]]; then
                if ! sed -i -E \
                    's|^([[:space:]]*listen[[:space:]]+)unix:/dev/shm/nginx/cdn_to_nginx\.sock[[:space:]]+ssl[^;]*;|\1unix:/dev/shm/nginx/cdn_to_nginx.sock;|' \
                    "${site_conf}"; then
                    return 1
                fi
            fi
            if ! grep -q "server_name" "${site_conf}"; then
                if ! sed -i "/^[[:space:]]*server[[:space:]]*{/a\\    server_name               ${new_domain};" "${site_conf}"; then
                    return 1
                fi
            fi
        fi
    fi
    local cert_ok=false cert_dir="${NGINX_CONFIG_DIR}/certs/${new_domain}"
    if [[ "${cert_source_reply}" == 2 ]]; then
        if install_custom_nginx_certificate_pair \
            "${cached_fullchain}" "${cached_privkey}" \
            "${new_domain}" "${cert_dir}"; then
            cert_ok=true
        else
            log_error "$(t ".${CUR_FILE}.cert_source.cert_invalid")" >&2
        fi
        if [[ "${cert_ok}" == true ]]; then
            log_info "$(t ".${CUR_FILE}.cert_source.install_ok")" >&2
        fi
    fi
    if [[ "${cert_source_reply}" == "2" && "${cert_ok}" != true ]]; then
        log_error "$(t ".${CUR_FILE}.cert_source.path_invalid")" >&2
    fi
    if [[ "${cert_source_reply}" != "2" && "${cert_ok}" != true ]]; then
        local CA_EMAIL="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.ca')"
        # 非首次安装时，检测已有证书并询问用户

        if [[ "${cert_reuse_choice}" != "new" ]]; then
            # 用户选择复用已有证书
            log_info "$(t ".${CUR_FILE}.cert_reuse.reusing") ${cert_reuse_choice}" >&2
            local src_cert_dir="${NGINX_CONFIG_DIR}/certs/${cert_reuse_choice}"
            local dst_cert_dir="${NGINX_CONFIG_DIR}/certs/${new_domain}"
            local managed_reuse_domain=''
            managed_reuse_domain="$(acme_main_domain_for_name "${cert_reuse_choice}" 2>/dev/null || true)"
            if [[ -n "${managed_reuse_domain}" ]]; then
                if install_acme_nginx_certificate \
                    "${managed_reuse_domain}" "${new_domain}" "${dst_cert_dir}"; then
                    cert_ok=true
                fi
            elif [[ "${cert_reuse_choice}" == "${new_domain}" &&
                -f "${dst_cert_dir}/fullchain.pem" &&
                -f "${dst_cert_dir}/privkey.pem" ]]; then
                cert_ok=true
            elif [[ "${cert_reuse_choice}" != "${new_domain}" ]]; then
                if install_custom_nginx_certificate_pair \
                    "${src_cert_dir}/fullchain.pem" \
                    "${src_cert_dir}/privkey.pem" \
                    "${new_domain}" "${dst_cert_dir}"; then
                    cert_ok=true
                fi
            fi
            if [[ "${cert_ok}" != true ]]; then
                log_error "$(t ".${CUR_FILE}.hy2_cert.apply_fail")" >&2
            fi
            if [[ "${cert_ok}" == true ]]; then
                if [[ -z "${managed_reuse_domain}" ]]; then
                    cert_source_reply=2
                    cached_fullchain="${src_cert_dir}/fullchain.pem"
                    cached_privkey="${src_cert_dir}/privkey.pem"
                fi
                log_info "$(t ".${CUR_FILE}.cert_reuse.reuse_ok")" >&2
            fi
        else
            # 用户选择重新申请证书
            # 如果 CA 邮箱为空，则读取邮箱
            if [[ -z "${CA_EMAIL}" ]]; then
                CA_EMAIL="${CONFIG_DATA[email]:-}"
                [[ -n "${CA_EMAIL}" ]] || return 1
                SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg ca "${CA_EMAIL}" '.nginx.ca = $ca')" || return 1
                if ! write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"; then
                    return 1
                fi
            fi
            # 自动申请 SSL 证书。安装或签发任一步失败都进入下方统一
            # 回滚分支，恢复旧站点配置。
            if handler_ssl_install &&
                exec_ssl '--issue' "--domain=${new_domain}"; then
                cert_ok=true
            fi
        fi
    fi
    if [[ "${cert_ok}" == true ]]; then
        # 设置证书目录权限，确保 nginx worker 可读
        if ! validate_tls_certificate_pair "${cert_dir}/fullchain.pem" "${cert_dir}/privkey.pem" ||
            ! certificate_matches_server_name "${cert_dir}/fullchain.pem" "${new_domain}"; then
            cert_ok=false
            log_error "$(t ".${CUR_FILE}.cert_source.cert_invalid")" >&2
        elif ! set_nginx_certificate_permissions "${cert_dir}"; then
            cert_ok=false
            log_error "$(t ".${CUR_FILE}.cert_source.path_invalid")" >&2
        elif ! ln -sfn \
            "${NGINX_CONFIG_DIR}/sites-available/${new_domain}.conf" \
            "${NGINX_CONFIG_DIR}/sites-enabled/${new_domain}.conf"; then
            cert_ok=false
            log_error "$(t ".${CUR_FILE}.nginx.path_sync_fail")" >&2
        fi
    fi
    if [[ "${cert_ok}" != true ]]; then
        return 1
    fi
    # 更新脚本配置中的域名和该站点独立的证书来源。
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg key "${target_domain}" --arg domain "${new_domain}" '.nginx[$key] = $domain')" || return 1
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq \
        --arg key "${target_domain}" \
        --arg hostname "${new_domain}" \
        --arg source "${cert_source_reply}" \
        --arg fullchain "${cached_fullchain}" \
        --arg privkey "${cached_privkey}" '
        .nginx.certificates //= {} |
        .nginx.certificates[$key] = {hostname:$hostname,source:$source,fullchain:$fullchain,privkey:$privkey} |
        del(.nginx.certSource,.nginx.certFullchain,.nginx.certPrivkey)
    ')" || return 1
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg key "${target_domain}" --arg domain "${new_domain}" 'if $key == "domain" then .xray.target = $domain else . end')" || return 1
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg key "${target_domain}" --arg domain "${new_domain}" 'if $key == "domain" then .xray.serverNames = [$domain] else . end')" || return 1
    # SNI and CDN-with-Nginx both need the stream proxy to own public TCP 443.
    # CDN direct-to-Xray deliberately omits it because Xray owns 443 itself.
    if [[ "${CONFIG_TAG,,}" == "sni" ||
        ( "${CONFIG_TAG,,}" == "cdn" && "$(get_cdn_backend)" == "nginx" ) ]]; then
        local stream_temp
        stream_temp="$(mktemp "${NGINX_CONFIG_DIR}/modules-enabled/stream.conf.tmp.XXXXXX")" || {
            return 1
        }
        if ! remove_change_domain_transaction_target \
                "${NGINX_CONFIG_DIR}/modules-enabled/stream.conf" 'n' ||
            ! render_nginx_stream_config "${stream_temp}" ||
            ! mv -f -- "${stream_temp}" \
                "${NGINX_CONFIG_DIR}/modules-enabled/stream.conf"; then
            rm -f -- "${stream_temp}"
            return 1
        fi
        update_nginx_redirect_config || return 1
    else
        if ! remove_change_domain_transaction_target \
            "${NGINX_CONFIG_DIR}/modules-enabled/stream.conf" 'n'; then
            return 1
        fi
    fi
    # 将更新后的脚本配置写入文件
    if ! write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"; then
        return 1
    fi
    # 如果仅更新域名
    if [[ "${CONFIG_DATA['only-change-domain']:-n}" =~ ^[Yy]$ ]]; then
        local old_site_snapshot="${transaction_dir}/root/sites-available/${old_domain}.conf"
        if [[ -z "${old_domain}" ||
            ! -f "${old_site_snapshot}" ||
            -L "${old_site_snapshot}" ]] ||
            ! remove_change_domain_transaction_target \
                "${NGINX_CONFIG_DIR}/sites-available/${new_domain}.conf" 'n' ||
            ! cp -a -- "${old_site_snapshot}" \
                "${NGINX_CONFIG_DIR}/sites-available/${new_domain}.conf"; then
            return 1
        fi
        local site_temp
        site_temp="$(mktemp "${NGINX_CONFIG_DIR}/sites-available/${new_domain}.conf.tmp.XXXXXX")" || {
            return 1
        }
        if ! render_managed_site_domain \
            "${old_site_snapshot}" "${site_temp}" "${new_domain}" ||
            ! mv -f -- "${site_temp}" \
                "${NGINX_CONFIG_DIR}/sites-available/${new_domain}.conf"; then
            rm -f -- "${site_temp}"
            return 1
        fi
        # 创建从 available 到 enabled 的软链接
        if ! ln -sfn \
            "${NGINX_CONFIG_DIR}/sites-available/${new_domain}.conf" \
            "${NGINX_CONFIG_DIR}/sites-enabled/${new_domain}.conf"; then
            return 1
        fi
    fi
    return 0
}

function rollback_change_domain_transaction() {
    local transaction_dir="$1" restore_nginx="$2" result=0
    local copy='' runtime_safe=1 script_safe=1
    if [[ "${_XRAY_RUNTIME_GUARD_ARMED:-0}" == 1 ]]; then
        [[ "$(runtime_guard_file_digest "${XRAY_CONFIG_PATH}")" == "${_XRAY_RUNTIME_GUARD_RUNTIME_DIGEST}" ]] || runtime_safe=0
        [[ "$(runtime_guard_file_digest "${SCRIPT_CONFIG_PATH}")" == "${_XRAY_RUNTIME_GUARD_SCRIPT_DIGEST}" ]] || script_safe=0
    fi
    if [[ "${runtime_safe}" != 1 || "${script_safe}" != 1 ]]; then
        runtime_guard_error 'configuration changed during rollback / 回滚时发现外部配置变更'
        result=1
    fi
    # 独立改域名时，HTTP-01 和重建运行配置都可能新增放行。
    # 若回收失败，将待重试条目并入恢复用配置，避免覆盖后丢失归属。
    if [[ "${script_safe}" == 1 && "${apply_runtime:-}" == apply ]]; then
        local rollback_config payload="${transaction_dir}/script-config.payload"
        if ! rollback_config="$(firewall_rollback_config "${previous_site_config}" "${SCRIPT_CONFIG}")"; then
            script_safe=0
        elif [[ "${rollback_config}" != "${previous_site_config}" ]]; then
            if [[ ! -f "${payload}" || -L "${payload}" ]] || ! write_config "${rollback_config}" "${payload}"; then
                script_safe=0
            fi
        fi
    fi
    restore_change_domain_transaction "${transaction_dir}" "${script_safe}" || result=1
    if [[ -f "${transaction_dir}/runtime.json" && "${runtime_safe}" == 1 ]]; then
        if ! copy="$(mktemp "${XRAY_CONFIG_PATH}.restore.XXXXXX")" ||
            ! cp -p -- "${transaction_dir}/runtime.json" "${copy}" ||
            ! mv -f -- "${copy}" "${XRAY_CONFIG_PATH}"; then
            [[ -z "${copy}" ]] || rm -f -- "${copy}"
            result=1
        fi
    fi
    if [[ "${result}" -eq 0 && "${restore_nginx}" == y ]]; then
        if [[ "${apply_runtime:-}" == apply ]]; then
            handler_restore_configured_web_backend || result=1
            if [[ "${nginx_active}" == 1 ]]; then
                handler_nginx_start recover || result=1
                if [[ "${nginx_enabled}" == 0 ]]; then
                    systemctl -q disable nginx || result=1
                fi
            else
                restore_nginx_service_state 0 "${nginx_enabled}" || result=1
            fi
            if [[ "${xray_attempted}" == 1 ]]; then
                handler_restart refresh "${xray_active}" "${xray_enabled}" || result=1
            fi
            handler_restore_certificate_renewal_hooks || result=1
        else
            handler_nginx_restart || result=1
        fi
    fi
    if [[ "${result}" -eq 0 ]]; then
        cleanup_change_domain_transaction "${transaction_dir}" || result=1
    fi
    if [[ "${result}" -ne 0 ]]; then
        echo "Change-domain rollback failed; transaction retained at: ${transaction_dir}" >&2
    fi
    return "${result}"
}

function apply_domain_transaction() (
    local previous_site_config="${SCRIPT_CONFIG}"
    local transaction_dir='' nginx_attempted=n xray_attempted=0
    local xray_active=0 xray_enabled=0 nginx_active=0 nginx_enabled=0

    function finish_domain_transaction() {
        local status="$1"
        txn_finish_enter ignore
        if txn_should_rollback; then
            rollback_change_domain_transaction "${transaction_dir}" "${nginx_attempted}" || status=1
        elif [[ -n "${transaction_dir}" ]] && ! cleanup_change_domain_transaction "${transaction_dir}"; then
            echo "Change-domain cleanup failed. Recovery files retained at ${transaction_dir}" >&2
        fi
        exit "${status}"
    }

    txn_begin finish_domain_transaction
    transaction_dir="$(create_change_domain_transaction "${old_domain}" "${new_domain}")" || return 1
    if [[ "${apply_runtime}" == apply ]]; then
        runtime_guard_assert_current || return 1
        [[ -f "${XRAY_CONFIG_PATH}" && ! -L "${XRAY_CONFIG_PATH}" ]] || return 1
        cp -p -- "${XRAY_CONFIG_PATH}" "${transaction_dir}/runtime.json" || return 1
        systemctl -q is-active xray && xray_active=1
        systemctl -q is-enabled xray && xray_enabled=1
        systemctl -q is-active nginx && nginx_active=1
        systemctl -q is-enabled nginx && nginx_enabled=1
    fi
    txn_mark_mutation
    # ACME may temporarily load a challenge configuration before the new
    # Xray runtime is validated. Restore the previous live site on that path.
    if [[ "${apply_runtime}" == apply && "${cert_source_reply}" == 1 ]]; then
        if current_protocol_uses_nginx; then
            validate_protocol_port_conflicts || return 1
            firewall_owned_open nginx 80 tcp || return 1
        fi
        nginx_attempted=y
    fi
    stage_domain_files || return 1
    if [[ "${apply_runtime}" == apply ]]; then
        # Validate and commit the Xray pair before exposing the new Nginx site.
        handler_xray_config 1 || return 1
        nginx_attempted=y
        if [[ "${CONFIG_DATA[only-change-domain]:-n}" =~ ^[Yy]$ ]]; then
            handler_nginx_restart refresh || return 1
        else
            handler_web "$(jq -r '.nginx.web // "normal"' <<<"${SCRIPT_CONFIG}")" n refresh || return 1
        fi
        xray_attempted=1
        handler_restart refresh "${xray_active}" "${xray_enabled}" || return 1
        handler_restore_certificate_renewal_hooks || return 1
        runtime_guard_assert_current || return 1
    elif [[ "${restart_nginx}" != n ]]; then
        nginx_attempted=y
        handler_nginx_restart || return 1
    fi
    txn_commit
    # During installation the outer transaction owns all post-commit cleanup.
    if [[ "${apply_runtime}" == apply || "${stop_cert_service}" == y ]]; then
        handler_cleanup_previous_sites "${previous_site_config}" || log_warn "$(t '.main.old_sites_cleanup_failed')" >&2
    fi
    return 0
)

# Standalone management passes "apply". During protocol installation the
# outer installation journal activates all sites and the runtime together.
function handler_change_domain() {
    # 获取 XHTTP PATH
    local XHTTP_PATH CONFIG_TAG
    XHTTP_PATH="$(normalize_xhttp_path "$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.path // ""')")"
    CONFIG_TAG="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')"
    if { protocol_uses_xhttp "${CONFIG_TAG}" && [[ -z "${XHTTP_PATH}" ]]; } ||
        ! validate_nginx_xhttp_path "${XHTTP_PATH}"; then
        log_error "$(t ".${CUR_FILE}.nginx.path_invalid")" >&2
        return 1
    fi
    # 获取目标域名类型参数
    local target_domain="$1"
    # 获取管理停止证书签发服务参数
    local stop_cert_service="${2:-y}"
    local restart_nginx="${3:-y}"
    case "${target_domain}" in
    domain | cdn | cdnDown) ;;
    *) return 1 ;;
    esac
    # 从脚本配置中获取旧域名
    local old_domain="$(echo "${SCRIPT_CONFIG}" | jq -r --arg key "${target_domain}" '.nginx[$key] // ""')"
    # 如果 CONFIG_DATA 中没有新域名，且 stop_cert_service 为 "y"，则读取用户输入
    local input_domain_key="${target_domain}"
    [[ "${target_domain}" == 'cdnDown' ]] && input_domain_key='cdn-down'
    if [[ -z "${CONFIG_DATA["${input_domain_key}"]+set}" && "${stop_cert_service}" == "y" ]]; then
        if [[ -n "${old_domain}" ]]; then
            exec_read 'only-change-domain' || return 1
        fi
        exec_read "${input_domain_key}" || return 1
    elif [[ -z "${CONFIG_DATA["${input_domain_key}"]+set}" ]]; then
        CONFIG_DATA["${input_domain_key}"]="${old_domain}"
    fi
    local new_domain="${CONFIG_DATA["${input_domain_key}"]:-}"
    if [[ "${CONFIG_TAG,,}" == sni ]]; then
        case "${target_domain}" in
        domain) validate_sni_domains "${new_domain}" "$(jq -r '.nginx.cdn // ""' <<<"${SCRIPT_CONFIG}")" || return 1 ;;
        cdn) validate_sni_domains "$(jq -r '.nginx.domain // ""' <<<"${SCRIPT_CONFIG}")" "${new_domain}" || return 1 ;;
        *) return 1 ;;
        esac
    elif [[ "${target_domain}" == 'cdnDown' ]]; then
        local uplink_domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdn // ""')"
        if [[ -n "${new_domain}" && "${new_domain,,}" == "${uplink_domain,,}" ]]; then
            log_error "$(t ".${CUR_FILE}.cdn_split.domain_duplicate")" >&2
            return 1
        fi
    elif [[ "${target_domain}" == 'cdn' ]]; then
        local downlink_domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')"
        if [[ -n "${downlink_domain}" && "${new_domain,,}" == "${downlink_domain,,}" ]]; then
            log_error "$(t ".${CUR_FILE}.cdn_split.domain_duplicate")" >&2
            return 1
        fi
    fi
    local apply_runtime="${4:-}" cert_source_reply='' cached_fullchain='' cached_privkey='' cert_reuse_choice=''
    if ! nginx_site_can_replace "${old_domain}" || ! nginx_site_can_replace "${new_domain}"; then
        log_error "$(t '.nginx.ownership_conflict')" >&2
        return 1
    fi
    if [[ "${apply_runtime}" == apply ]]; then
        require_managed_nginx || return 1
        runtime_guard_preflight || return 1
        if jq -e '(.xray.warp | tonumber?) == 1' <<<"${SCRIPT_CONFIG}" >/dev/null &&
            ! obtain_warp_endpoint >/dev/null; then
            log_error "$(t ".${CUR_FILE}.warp.unavailable")" >&2
            return 1
        fi
    fi
    if [[ -n "${new_domain}" ]]; then
        read_domain_certificate_inputs || return 1
    elif [[ "${target_domain}" != cdnDown ]]; then
        return 1
    fi
    apply_domain_transaction || return 1
    SCRIPT_CONFIG="$(jq -e . "${SCRIPT_CONFIG_PATH}")" || return 1
    if [[ "${_XRAY_RUNTIME_GUARD_ARMED:-0}" == 1 ]]; then
        if [[ "${apply_runtime}" == apply ]]; then
            runtime_guard_disarm
        else
            runtime_guard_refresh_script_digest || return 1
        fi
    fi
    return 0
}

function handler_renew_ssl() {
    local config_tag consumer_lines managed_domain consumer server_name target_dir domain_key
    local -A prepared_domains=()
    local active=0 enabled=0
    systemctl -q is-active xray && active=1
    systemctl -q is-enabled xray && enabled=1

    config_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')"
    if [[ "${config_tag,,}" == 'cdn' && "$(get_cdn_backend)" == 'xray' ]]; then
        handler_cdn_direct_cert 'renew' || return 1
        handler_restart refresh "${active}" "${enabled}"
        return $?
    fi

    # Migrate challenge metadata without installing the current certificate:
    # it may have expired. Keep the existing renew-all behavior, then validate
    # and rebind deployment hooks only after ACME has produced fresh material.
    consumer_lines="$(list_active_acme_certificate_consumers)" || return 1
    while IFS=$'\t' read -r managed_domain consumer server_name target_dir; do
        [[ -n "${managed_domain}" ]] || continue
        domain_key="${managed_domain,,}"
        if [[ -z "${prepared_domains[${domain_key}]:-}" ]]; then
            configure_acme_certificate_challenge "${managed_domain}" "${consumer}" || return 1
            prepared_domains["${domain_key}"]=1
        fi
    done <<<"${consumer_lines}"
    migrate_nginx_http01_redirect || return 1
    exec_ssl '--renew' || return 1
    handler_restore_certificate_renewal_hooks || return 1
    if current_protocol_uses_nginx; then
        handler_nginx_restart refresh || return 1
    fi
    handler_restart refresh "${active}" "${enabled}" || return 1
}

# =============================================================================
# 函数名称: handler_nginx_config
# 功能描述: 配置 Nginx。
#           1. 创建 sites-enabled 目录。
#           2. 备份并复制 Nginx 主配置文件和站点配置模板。
#           3. 从脚本配置中读取域名和 CDN。
#           4. 调用 handler_change_domain 为域名和 CDN 配置 SSL。
# 参数: 无
# 返回值: 无 (通过文件操作执行)
# =============================================================================
function handler_nginx_config() {
    local entry
    for entry in "${NGINX_CONFIG_DIR}" "${NGINX_CONFIG_DIR}"/{nginx.conf,default.conf.bak,conf.d,modules-enabled,nginxconfig.io,web,sites-available,sites-enabled}; do
        [[ ! -L "${entry}" ]] || return 1
    done
    # 创建 Nginx sites-enabled 目录 (如果不存在)
    mkdir -vp \
        "${NGINX_CONFIG_DIR}" \
        "${NGINX_CONFIG_DIR}/sites-available" \
        "${NGINX_CONFIG_DIR}/sites-enabled" || return 1
    # 只保留第一次接管前的原始配置，重复执行不能覆盖这份备份。
    if [[ -f "${NGINX_CONFIG_DIR}/nginx.conf" &&
        ! -f "${NGINX_CONFIG_DIR}/default.conf.bak" ]]; then
        cp -p "${NGINX_CONFIG_DIR}/nginx.conf" "${NGINX_CONFIG_DIR}/default.conf.bak" || return 1
    fi
    # Site templates are rendered from CONFIG_DIR. Never install the examples
    # over existing virtual hosts or treat them as managed live sites.
    for entry in "${CONFIG_DIR}"/nginx/conf/*; do
        case "${entry##*/}" in sites-available|sites-enabled) continue ;; esac
        cp -af -- "${entry}" "${NGINX_CONFIG_DIR}/" || return 1
    done
    if [[ ! -r /proc/net/if_inet6 ]]; then
        local ipv6_conf
        for ipv6_conf in \
            "${NGINX_CONFIG_DIR}/conf.d/redirect.conf" \
            "${NGINX_CONFIG_DIR}/conf.d/restrict.conf" \
            "${NGINX_CONFIG_DIR}/modules-enabled/stream.conf" \
            "${NGINX_CONFIG_DIR}"/sites-available/*.conf; do
            [[ -f "${ipv6_conf}" && ! -L "${ipv6_conf}" ]] || continue
            if [[ "${ipv6_conf}" == "${NGINX_CONFIG_DIR}"/sites-available/* ]]; then
                nginx_site_has_marker "${ipv6_conf}" || continue
            fi
            strip_nginx_ipv6_listen_if_unsupported "${ipv6_conf}" || return 1
        done
    fi

    # Migrate CDN sites created by releases that used TCP :443 listeners.
    # This must run before the first nginx -t so an optional downlink domain
    # cannot leave duplicate listen options behind.
    if [[ "$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""' | tr '[:upper:]' '[:lower:]')" == 'cdn' ]]; then
        normalize_cdn_site_listeners || return 1
    fi

    # 动态检测 nginx 二进制是否包含 brotli 压缩模块，如果不包含，则自动注释 general.conf 中的 brotli 配置，以防 Nginx 启动/重载报错
    if cmd_exists 'nginx' && ! nginx -V 2>&1 | grep -qi 'brotli'; then
        if [[ -f "${NGINX_CONFIG_DIR}/nginxconfig.io/general.conf" ]]; then
            sed -i 's|^\([[:space:]]*\)brotli|\1#brotli|g' "${NGINX_CONFIG_DIR}/nginxconfig.io/general.conf"
        fi
    fi
}

# =============================================================================
# 函数名称: handler_cloudreve_v3
# 功能描述: 管理 Cloudreve v3 Docker 容器。
#           1. 确保 Docker 已安装。
#           2. 根据传入参数调用 docker.sh 执行对应操作。
# 参数:
#   $1: action - 要执行的操作 (install, get, token, reset, purge, start, stop)
# 返回值: 无 (通过调用 docker.sh 脚本执行操作)
# =============================================================================
function handler_cloudreve_v3() {
    # 停止或清理一个从未安装过的容器时，不应反过来安装 Docker。
    if [[ "${1}" == 'stop' || "${1}" == 'purge' ]]; then
        cmd_exists 'docker' || return 0
    else
        handler_docker || return 1
    fi
    # 根据传入的操作参数执行对应动作
    case "${1}" in
    install) exec_docker '--install-cloudreve-v3' ;;   # 安装 Cloudreve v3
    get) exec_docker '--get-cloudreve-v3-admin' ;;     # 获取 Cloudreve v3 管理员信息
    token) exec_docker '--get-aria2-token' ;;          # 获取 Aria2 Token
    reset) exec_docker '--reset-cloudreve-v3-admin' ;; # 重置 Cloudreve v3 管理员
    purge) exec_docker '--purge-cloudreve-v3' ;;       # 卸载 Cloudreve v3
    start) exec_docker '--start-cloudreve-v3' ;;       # 启动 Cloudreve v3
    stop) exec_docker '--stop-cloudreve-v3' ;;         # 停止 Cloudreve v3
    esac
}

# =============================================================================
# 函数名称: handler_cloudreve_v4
# 功能描述: 管理 Cloudreve v4 Docker 容器。
#           1. 确保 Docker 已安装。
#           2. 根据传入参数调用 docker.sh 执行对应操作。
# 参数:
#   $1: action - 要执行的操作 (install, update, purge, start, stop)
# 返回值: 无 (通过调用 docker.sh 脚本执行操作)
# =============================================================================
function handler_cloudreve_v4() {
    if [[ "${1}" == 'stop' || "${1}" == 'purge' ]]; then
        cmd_exists 'docker' || return 0
    else
        handler_docker || return 1
    fi
    # 根据传入的操作参数执行对应动作
    case "${1}" in
    install) exec_docker '--install-cloudreve-v4' ;; # 安装 Cloudreve v4
    update) exec_docker '--update-cloudreve-v4' ;;   # 更新 Cloudreve v4
    purge) exec_docker '--purge-cloudreve-v4' ;;     # 卸载 Cloudreve v4
    start) exec_docker '--start-cloudreve-v4' ;;     # 启动 Cloudreve v4
    stop) exec_docker '--stop-cloudreve-v4' ;;       # 停止 Cloudreve v4
    esac
}

function handler_restore_configured_web_backend() {
    local web restore_status=0

    web="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.web // "normal"')"
    case "${web}" in
    v3)
        handler_cloudreve_v4 'stop' || restore_status=1
        handler_cloudreve_v3 'start' || restore_status=1
        ;;
    v4)
        handler_cloudreve_v3 'stop' || restore_status=1
        handler_cloudreve_v4 'start' || restore_status=1
        ;;
    *)
        handler_cloudreve_v3 'stop' || restore_status=1
        handler_cloudreve_v4 'stop' || restore_status=1
        ;;
    esac
    return "${restore_status}"
}

# =============================================================================
# 函数名称: handler_web
# 功能描述: 配置和管理 Web 服务 (Cloudreve) 与 Nginx 的集成。
#           1. 根据 Web 类型启动/停止对应的 Cloudreve 容器。
#           2. 修改 Nginx 配置文件以包含或排除 Cloudreve 配置片段。
#           3. 调用 handler_nginx_restart 重启 Nginx 服务。
#           4. 调用 handler_restart 重启 Xray 服务。
#           5. 更新脚本配置中的 Web 类型。
# 参数:
#   $1: web - Web 服务类型 ("v3", "v4", 或默认的 "normal")
# 返回值: 无 (通过调用其他函数执行操作)
# =============================================================================
function handler_web() {
    reject_nginx_action_in_cdn_direct_mode || return 1
    require_managed_nginx || return 1

    local web="${1:-normal}"
    local restart_xray="${2:-y}"
    local nginx_mode="${3:-restart}" xray_active=0 xray_enabled=0
    if [[ "${restart_xray}" != n ]]; then
        nginx_mode=refresh
        systemctl -q is-active xray && xray_active=1
        systemctl -q is-enabled xray && xray_enabled=1
    fi
    local previous_script_config="${SCRIPT_CONFIG}"
    local transaction_dir=''
    # 从脚本配置中读取域名和 CDN
    local config_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')"
    local domain="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.domain // ""')"
    local cdn="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdn // ""')"
    local cdn_down="$(echo "${SCRIPT_CONFIG}" | jq -r '.nginx.cdnDown // ""')"
    local site_domains=()
    case "${config_tag,,}" in
    cdn)
        [[ -n "${cdn}" ]] && site_domains+=("${cdn}")
        [[ -n "${cdn_down}" ]] && site_domains+=("${cdn_down}")
        ;;
    sni)
        [[ -n "${domain}" ]] && site_domains+=("${domain}")
        [[ -n "${cdn}" ]] && site_domains+=("${cdn}")
        ;;
    esac
    case "${web}" in
    normal | v3 | v4) ;;
    *) return 1 ;;
    esac
    if [[ "${web}" != 'normal' && "${#site_domains[@]}" -eq 0 ]]; then
        return 1
    fi

    transaction_dir="$(mktemp -d "${SCRIPT_CONFIG_DIR}/web-change.XXXXXX")" || return 1
    local -a site_files=() backup_files=()
    local site_domain site_file backup_file
    for site_domain in "${site_domains[@]}"; do
        site_file="${NGINX_CONFIG_DIR}/sites-available/${site_domain}.conf"
        if ! nginx_site_can_replace "${site_domain}" || [[ ! -f "${site_file}" ]]; then
            rm -rf -- "${transaction_dir}"
            log_error "$(t '.nginx.ownership_conflict')" >&2
            return 1
        fi
        backup_file="${transaction_dir}/${#backup_files[@]}.conf"
        cp -p -- "${site_file}" "${backup_file}" || {
            rm -rf -- "${transaction_dir}"
            return 1
        }
        site_files+=("${site_file}")
        backup_files+=("${backup_file}")
    done

    function rollback_web_change() {
        local index rollback_status=0
        SCRIPT_CONFIG="${previous_script_config}"
        for ((index = 0; index < ${#site_files[@]}; index++)); do
            cp -p -- "${backup_files[index]}" "${site_files[index]}" || rollback_status=1
        done
        handler_restore_configured_web_backend || rollback_status=1
        handler_nginx_restart "${nginx_mode}" || rollback_status=1
        if [[ "${restart_xray}" != 'n' ]]; then
            handler_restart refresh "${xray_active}" "${xray_enabled}" || rollback_status=1
        fi
        if [[ "${rollback_status}" -eq 0 ]]; then
            rm -rf -- "${transaction_dir}"
        else
            echo "Web change rollback failed; recovery files retained at: ${transaction_dir}" >&2
        fi
        return "${rollback_status}"
    }

    case "${web}" in
    v3)
        handler_cloudreve_v4 'stop' && handler_cloudreve_v3 'start' || {
            rollback_web_change || true
            return 1
        }
        ;;
    v4)
        handler_cloudreve_v3 'stop' && handler_cloudreve_v4 'start' || {
            rollback_web_change || true
            return 1
        }
        ;;
    *)
        handler_cloudreve_v3 'stop' && handler_cloudreve_v4 'stop' || {
            rollback_web_change || true
            return 1
        }
        ;;
    esac

    case "${web}" in
    v3 | v4)
        for site_domain in "${site_domains[@]}"; do
            site_file="${NGINX_CONFIG_DIR}/sites-available/${site_domain}.conf"
            if ! sed -i 's|^[[:space:]]*#[[:space:]]*include web/cloudreve\.conf;|  include web/cloudreve.conf;|' \
                    "${site_file}" ||
                [[ "$(grep -Ec '^[[:space:]]*include[[:space:]]+web/cloudreve\.conf;[[:space:]]*$' "${site_file}")" -ne 1 ]] ||
                grep -Eq '^[[:space:]]*#[[:space:]]*include[[:space:]]+web/cloudreve\.conf;' "${site_file}"; then
                rollback_web_change || true
                return 1
            fi
        done
        ;;
    *)
        for site_domain in "${site_domains[@]}"; do
            site_file="${NGINX_CONFIG_DIR}/sites-available/${site_domain}.conf"
            if ! sed -i 's|^[[:space:]]*include web/cloudreve\.conf;|  # include web/cloudreve.conf;|' \
                    "${site_file}" ||
                [[ "$(grep -Ec '^[[:space:]]*#[[:space:]]*include[[:space:]]+web/cloudreve\.conf;[[:space:]]*$' "${site_file}")" -ne 1 ]] ||
                grep -Eq '^[[:space:]]*include[[:space:]]+web/cloudreve\.conf;' "${site_file}"; then
                rollback_web_change || true
                return 1
            fi
        done
        ;;
    esac
    if ! handler_nginx_restart "${nginx_mode}"; then
        rollback_web_change || true
        return 1
    fi
    if [[ "${restart_xray}" != 'n' ]]; then
        if ! handler_restart refresh "${xray_active}" "${xray_enabled}"; then
            rollback_web_change || true
            return 1
        fi
    fi
    SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq --arg web "${web}" '.nginx.web = $web')" || {
        rollback_web_change || true
        return 1
    }
    if ! write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"; then
        rollback_web_change || true
        return 1
    fi
    rm -rf -- "${transaction_dir}"
}

# =============================================================================
# 函数名称: handler_reverse_config
# 功能描述: 将反向代理配置追加到 Xray 配置中 (在保存到文件前调用)。
# 参数: 无
# 返回值: 无 (修改全局变量 XRAY_CONFIG)
# =============================================================================
function handler_reverse_config() {
    local reverse_uuid reverse_port config_tag reverse_network
    reverse_uuid="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reverseUuid // ""')"
    reverse_port="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reversePort // 8443')"
    config_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')"
    protocol_supports_reverse "${config_tag}" || {
        log_error "Reverse proxy is not supported by ${config_tag}." >&2
        return 1
    }
    [[ -n "${reverse_uuid}" ]] || return 1
    [[ "${config_tag,,}" == 'xhttp' ]] && reverse_network='xhttp' || reverse_network='raw'

    XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --arg uuid "${reverse_uuid}" --arg network "${reverse_network}" '
        .inbounds |= map(
            if .protocol? == "vless" and (.streamSettings.network? // "raw") == $network then
                ({
                    "email": "reverse@xtls.reality",
                    "id": $uuid,
                    "flow": (.settings.clients[0].flow // "xtls-rprx-vision"),
                    "reverse": {"tag": "reverse-out"}
                }) as $client |
                if any(.settings.clients[]?; .email == "reverse@xtls.reality") then
                    .settings.clients |= map(if .email == "reverse@xtls.reality" then $client else . end)
                else
                    .settings.clients += [$client]
                end
            else . end
        )
    ')" || return 1
    if ! echo "${XRAY_CONFIG}" | jq -e 'any(.inbounds[]?; any(.settings.clients[]?; .email == "reverse@xtls.reality"))' >/dev/null; then
        return 1
    fi

    # 2. 追加 tunnel 协议的 inbound
    local reverse_listen
    reverse_listen="$(xray_public_listen_address)"
    XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson port "${reverse_port}" --arg listen "${reverse_listen}" '
        if any(.inbounds[]?; .tag == "reverse-portal") then
            .inbounds |= map(if .tag == "reverse-portal" then .listen = $listen | .port = $port else . end)
        else
            .inbounds += [{
                "tag": "reverse-portal",
                "listen": $listen,
                "port": $port,
                "protocol": "tunnel"
            }]
        end
    ')" || return 1

    # 3. 追加对应的路由规则
    local route_rule='{"ruleTag":"reverse-portal","inboundTag":["reverse-portal"],"outboundTag":"reverse-out"}'
    XRAY_CONFIG="$(echo "${XRAY_CONFIG}" | jq --argjson new_rule "${route_rule}" '
        if any(.routing.rules[]?; .ruleTag == "reverse-portal") then
            .routing.rules |= map(if .ruleTag == "reverse-portal" then $new_rule else . end)
        else
            (.routing.rules | map(.ruleTag) | index("private-ip")) as $private_index |
            if $private_index == null then
                .routing.rules += [$new_rule]
            else
                .routing.rules = (.routing.rules[:$private_index] + [$new_rule] + .routing.rules[$private_index:])
            end
        end
    ')" || return 1
}

# =============================================================================
# 函数名称: handler_reverse_toggle
# 功能描述: 开启或关闭反向代理功能。
# 参数: 无
# 返回值: 无
# =============================================================================
function handler_reverse_toggle() {
    local requested_state="${1,,}"
    local original_script_config="${SCRIPT_CONFIG}"
    local original_xray_config=''
    local reverse_status=''
    local reverse_port=''
    local reverse_target=''
    local reverse_uuid=''
    local xray_ver=''

    case "${requested_state}" in
    enable | disable) ;;
    *) return 1 ;;
    esac
    reverse_status="$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.reverse // 0) | tonumber? // 0')" || return 1
    if [[ "${requested_state}" == 'enable' && "${reverse_status}" -eq 1 ]] ||
        [[ "${requested_state}" == 'disable' && "${reverse_status}" -eq 0 ]]; then
        return 0
    fi
    original_xray_config="$(jq '.' "${XRAY_CONFIG_PATH}")" || return 1

    if [[ "${requested_state}" == 'enable' ]]; then
        xray_ver="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.version // ""')" || return 1
        if [[ -z "${xray_ver}" ]]; then
            log_error "$(t ".${CUR_FILE}.reverse.not_installed")" >&2
            return 1
        fi
        local config_tag
        config_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')" || return 1
        if ! protocol_supports_reverse "${config_tag}"; then
            log_error "Reverse proxy is not supported by ${config_tag}." >&2
            return 1
        fi

        exec_read 'reverse-port' || return 1
        exec_read 'reverse-target' || return 1
        exec_read 'reverse-uuid' || return 1

        reverse_port="${CONFIG_DATA['reverse-port']:-8443}"
        reverse_target="${CONFIG_DATA['reverse-target']}"
        reverse_uuid="${CONFIG_DATA['reverse-uuid']}"
        reverse_uuid="$(exec_generate '--uuid' "${reverse_uuid}")" || return 1
        [[ -n "${reverse_uuid}" ]] || return 1
    fi

    if [[ "${requested_state}" == 'disable' ]]; then
        local previous_reverse_port
        previous_reverse_port="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reversePort // 8443')"
        firewall_owned_close 'reverse' "${previous_reverse_port}" 1 || return 1
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq '
            .xray.reverse = 0 |
            .xray.reverseUuid = "" |
            .xray.reverseTarget = "" |
            .xray.reverseMode = "" |
            del(.xray.reversePort)
        ')" || {
            firewall_owned_restore_feature \
                "${original_script_config}" 'reverse' "${previous_reverse_port}" tcp || true
            return 1
        }
        if ! apply_xray_state_transaction "${original_script_config}" "${original_xray_config}" refresh; then
            firewall_owned_restore_feature \
                "${original_script_config}" 'reverse' "${previous_reverse_port}" tcp || true
            return 1
        fi
        log_config "$(t ".${CUR_FILE}.reverse.disabled")" >&2
    else
        SCRIPT_CONFIG="$(echo "${SCRIPT_CONFIG}" | jq \
            --argjson port "${reverse_port}" --arg target "${reverse_target}" --arg uuid "${reverse_uuid}" '
            .xray.reverse = 1 |
            .xray.reversePort = $port |
            .xray.reverseTarget = $target |
            .xray.reverseUuid = $uuid |
            .xray.reverseMode = "forward"
        ')" || return 1
        apply_xray_state_transaction "${original_script_config}" "${original_xray_config}" refresh || return 1
        log_config "$(t ".${CUR_FILE}.reverse.enabled")" >&2
    fi
}

# =============================================================================
# 函数名称: handler_reverse_share
# 功能描述: 生成并打印内网端(Bridge)的配置模板供复制使用。
# 参数: 无
# 返回值: 无
# =============================================================================
function handler_reverse_share() {
    local reverse_status=$(echo "${SCRIPT_CONFIG}" | jq -r '(.xray.reverse // 0) | tonumber? // 0')
    if [[ "${reverse_status}" -ne 1 ]]; then
        log_error "$(t ".${CUR_FILE}.reverse.no_reverse")" >&2
        return 1
    fi

    local reverse_uuid=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reverseUuid // ""')
    local reverse_target=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.reverseTarget // ""')
    local current_tag=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')
    local xray_port=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.port // 443')
    local server_name=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.serverNames[0] // ""')
    local public_key=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.publicKey // ""')
    local short_id=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.shortIds[0] // ""')
    local xhttp_path="$(normalize_xhttp_path "$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.path // ""')")"
    local xhttp_mode=$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.xhttpMode // "auto"')

    if ! protocol_supports_reverse "${current_tag}"; then
        log_error "Reverse proxy sharing is not supported by ${current_tag}." >&2
        return 1
    fi
    if [[ -z "${reverse_uuid}" || -z "${reverse_target}" || -z "${server_name}" || -z "${public_key}" ]]; then
        log_error "Reverse proxy state is incomplete." >&2
        return 1
    fi
    if protocol_uses_xhttp "${current_tag}" &&
        { [[ -z "${xhttp_path}" ]] || ! validate_xhttp_path "${xhttp_path}"; }; then
        log_error "Reverse proxy XHTTP path is missing." >&2
        return 1
    fi
    parse_host_port "${reverse_target}" || return 1
    local target_host="${PARSED_HOST}"
    local target_port="${PARSED_PORT}"
    local target_is_ip=false
    [[ "${PARSED_HOST_IS_IP}" -eq 1 ]] && target_is_ip=true
    reverse_target="$(format_host_port "${target_host}" "${target_port}")" || return 1

    local server_ip
    server_ip="$(curl -fsS4 --max-time 10 https://api.ipify.org 2>/dev/null || curl -fsS6 --max-time 10 https://api64.ipify.org 2>/dev/null)"
    if [[ -z "${server_ip}" ]] || ! valid_ip_literal "${server_ip}"; then
        log_error "$(t ".${CUR_FILE}.reverse.ip_fetch_fail")" >&2
        return 1
    fi

    local vless_encryption='none'
    local inbound_decryption=''
    local mldsa65_verify=''
    if [[ -f "${XRAY_CONFIG_PATH}" ]]; then
        inbound_decryption="$(jq -r '.inbounds[1].settings.decryption? // ""' "${XRAY_CONFIG_PATH}" 2>/dev/null || true)"
        if [[ -n "$(jq -r '.inbounds[1].streamSettings.realitySettings.mldsa65Seed? // ""' "${XRAY_CONFIG_PATH}" 2>/dev/null || true)" ]]; then
            mldsa65_verify="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.mldsa65Verify // ""')"
        fi
    else
        mldsa65_verify="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.mldsa65Verify // ""')"
    fi
    if [[ -n "${inbound_decryption}" && "${inbound_decryption}" != 'none' ]]; then
        vless_encryption="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.vlessEncEncryption // ""')"
        if [[ -z "${vless_encryption}" || "${vless_encryption}" == 'none' ]]; then
            log_error "VLESS Encryption client key is missing." >&2
            return 1
        fi
    fi

    local xhttp_extra='{}'
    if [[ "${current_tag,,}" == "xhttp" ]]; then
        local xhttp_source="${XRAY_CONFIG_PATH}"
        [[ -f "${xhttp_source}" ]] || xhttp_source="${SCRIPT_XRAY_DIR}/XHTTP.json"
        if [[ -f "${xhttp_source}" ]]; then
            xhttp_extra="$(jq -c '
                .inbounds[1].streamSettings.xhttpSettings // {} |
                {xPaddingObfsMode, xPaddingKey, xPaddingHeader, xPaddingPlacement,
                 xPaddingMethod, uplinkHTTPMethod, sessionIDPlacement,
                 sessionKey, seqPlacement, seqKey} |
                with_entries(select(.value != null))
            ' "${xhttp_source}" 2>/dev/null || printf '{}')"
        fi
    fi

    # 构造 VLESS outbound settings
    local vless_settings
    if [[ "${current_tag,,}" == "xhttp" ]]; then
        vless_settings=$(jq -n \
            --arg addr "${server_ip}" \
            --argjson port "${xray_port}" \
            --arg uuid "${reverse_uuid}" \
            --arg enc "${vless_encryption}" \
            '{
                "address": $addr,
                "port": $port,
                "id": $uuid,
                "encryption": $enc,
                "reverse": {
                    "tag": "reverse-in"
                }
            }')
    else
        vless_settings=$(jq -n \
            --arg addr "${server_ip}" \
            --argjson port "${xray_port}" \
            --arg uuid "${reverse_uuid}" \
            --arg flow "xtls-rprx-vision" \
            --arg enc "${vless_encryption}" \
            '{
                "address": $addr,
                "port": $port,
                "id": $uuid,
                "flow": $flow,
                "encryption": $enc,
                "reverse": {
                    "tag": "reverse-in"
                }
            }')
    fi

    # 构造 streamSettings
    local stream_settings
    if [[ "${current_tag,,}" == "xhttp" ]]; then
        stream_settings=$(jq -n \
            --arg sn "${server_name}" \
            --arg pbk "${public_key}" \
            --arg sid "${short_id}" \
            --arg verify "${mldsa65_verify}" \
            --arg path "${xhttp_path}" \
            --arg mode "${xhttp_mode}" \
            --argjson extra "${xhttp_extra}" \
            '{
                "network": "xhttp",
                "security": "reality",
                "realitySettings": ({
                    "serverName": $sn,
                    "publicKey": $pbk,
                    "shortId": $sid,
                    "fingerprint": "chrome",
                    "spiderX": "/"
                } + (if $verify != "" then {"mldsa65Verify": $verify} else {} end)),
                "xhttpSettings": ({
                    "path": $path,
                    "mode": $mode
                } + (if ($extra | length) > 0 then {"extra": $extra} else {} end))
            }')
    else
        stream_settings=$(jq -n \
            --arg sn "${server_name}" \
            --arg pbk "${public_key}" \
            --arg sid "${short_id}" \
            --arg verify "${mldsa65_verify}" \
            '{
                "network": "raw",
                "security": "reality",
                "realitySettings": ({
                    "serverName": $sn,
                    "publicKey": $pbk,
                    "shortId": $sid,
                    "fingerprint": "chrome",
                    "spiderX": "/"
                } + (if $verify != "" then {"mldsa65Verify": $verify} else {} end))
            }')
    fi

    # 构造完整配置
    local config
    config=$(jq -n \
        --argjson vless_s "${vless_settings}" \
        --argjson stream_s "${stream_settings}" \
        --arg target_host "${target_host}" \
        --argjson target_port "${target_port}" \
        --argjson target_is_ip "${target_is_ip}" \
        --arg redirect_str "${reverse_target}" \
        '{
            "log": {
                "loglevel": "warning"
            },
            "routing": {
                "rules": [
                    {
                        "inboundTag": ["reverse-in"],
                        "outboundTag": "reverse-direct"
                    }
                ]
            },
            "outbounds": [
                {
                    "protocol": "freedom"
                },
                {
                    "protocol": "freedom",
                    "tag": "reverse-direct",
                    "settings": {
                        "redirect": $redirect_str,
                        "finalRules": [(
                            {
                                "action": "allow",
                                "network": "tcp",
                                "port": $target_port
                            } + (if $target_is_ip then {ip: [$target_host]} else {} end)
                        )]
                    }
                },
                {
                    "protocol": "vless",
                    "settings": $vless_s,
                    "streamSettings": $stream_s
                }
            ]
        }')

    echo -e "${GREEN}$(t ".${CUR_FILE}.reverse.bridge_title")${NC}"
    echo -e "$(t ".${CUR_FILE}.reverse.bridge_hint")"
    echo "--------------------------------------------------"
    echo "${config}" | jq '.'
    echo "--------------------------------------------------"
    echo -e "$(t ".${CUR_FILE}.reverse.bridge_info")"
}

# =============================================================================
# 函数名称: handler_quick_install
# 功能描述: 执行一键快速安装流程。
#           1. 调用 handler_script_config 配置脚本。
#           2. 调用 handler_install 安装 Xray。
#           3. 调用 handler_geodata_cron 更新 GeoData 并设置 Cron。
#           4. 调用 handler_xray_config 配置 Xray 并持久化默认阻止规则。
#           5. 调用 handler_restart 重启 Xray 服务。
#           6. 调用 handler_share 显示分享链接。
# 参数:
#   $1: quick_install_type - 速安装类型 (例如 Vision, XHTTP, Fallback)，默认为 Vision
# 返回值: 无 (通过调用一系列处理器函数执行完整安装流程)
# =============================================================================
function handler_quick_install() {
    local _XRAY_QUICK_INSTALL=1
    local previous_site_config="${SCRIPT_CONFIG}"
    local transition=''
    if protocol_uses_nginx "$(protocol_tag_with_retained_nginx "${SCRIPT_CONFIG}")" "$(get_cdn_backend)"; then
        transition=from-nginx
    fi
    local quick_install_type="${1:-Vision}" # 获取快速安装类型参数，默认为 Vision
    case "${quick_install_type,,}" in
    vision | xhttp | trojan | fallback | mkcp | ss2022)
        ;;
    *)
        log_error "Quick install (--quick) only supports direct single-node protocols (Vision, XHTTP, Trojan, Fallback, mKCP, ss2022); got: ${quick_install_type}" >&2
        return 1
        ;;
    esac
    # Legacy quick installs still collect both post-quantum choices together,
    # before any package installation output begins.
    if [[ "${quick_install_type,,}" == mkcp ]]; then
        CONFIG_DATA['vless_enc_enable']='y'
    elif protocol_uses_vless_enc "${quick_install_type}"; then
        # Preserve the legacy non-interactive quick-install default on EOF.
        run_vlessenc_choice 'y' || return 1
    fi
    if protocol_uses_reality "${quick_install_type}"; then
        run_mldsa65_choice 'n' || return 1
    fi
    if ! cmd_exists 'xray'; then
        run_github_proxy_choice 'n' || return 1
    fi
    # 快速安装固定启用默认拦截规则（bt/cn/ad），但不再顺带「重置」用户自定义规则：
    # rules=N 保留已保存的 .rules，默认规则由各自的开关单独加入。
    CONFIG_DATA['rules']='N'
    CONFIG_DATA['block-bt']='Y'
    CONFIG_DATA['block-cn']='Y'
    CONFIG_DATA['block-ad']='Y'
    # 配置脚本 (设置各种参数)
    handler_script_config "${quick_install_type}" || return 1
    # 安装 Xray (使用 release 版本)
    handler_install 'release' || return 1
    # HY2 cannot generate a runnable configuration before its certificate is
    # successfully installed and validated.
    if protocol_uses_hy2_certificate "${quick_install_type}"; then
        handler_hy2_cert || return 1
    fi
    if protocol_uses_reality "${quick_install_type}"; then
        handler_reality_key_config || return 1
    fi
    # 先完成 GeoData 更新，避免其失败发生在新运行配置提交之后。
    handler_geodata_cron 1 || return 1
    # 配置 Xray (生成并写入 config.json)
    if protocol_uses_vless_enc "${quick_install_type}"; then
        handler_xray_config || return 1
    else
        handler_xray_config 1 || return 1
    fi
    # 重启 Xray 服务
    handler_restart "${transition}" || return 1
    handler_restore_certificate_renewal_hooks || return 1
    if [[ "${transition}" == from-nginx ]] && nginx_layout_matches owned; then
        handler_disable_cdn_web_stack
    fi
    handler_cleanup_previous_sites "${previous_site_config}" || log_warn "$(t '.main.old_sites_cleanup_failed')" >&2
    cleanup_stale_xray_firewall_rules || log_warn "$(t '.main.old_firewall_cleanup_failed')" >&2
    # 显示分享链接
    handler_share || return 1
}

# =============================================================================
# 函数名称: main
# 功能描述: 脚本的主入口函数。
#           1. 加载国际化数据。
#           2. 根据传入的第一个参数 ($1) 调用对应的处理器函数。
#           3. 将剩余参数传递给处理器函数。
# 参数:
#   $@: 命令行参数，第一个参数决定要调用的处理器函数
# 返回值: 无 (通过调用其他函数执行具体操作)
# =============================================================================
function main() {
    # 加载国际化数据
    load_i18n

    local option="$1" # 获取第一个参数作为操作选项
    shift             # 移除第一个参数，剩下的参数留给具体函数处理
    local _XRAY_REPLACE_NODE=0
    local _XRAY_RUNTIME_GUARD_ARMED=0 _XRAY_RUNTIME_GUARD_RUNTIME_DIGEST _XRAY_RUNTIME_GUARD_SCRIPT_DIGEST

    # Serialize the whole operation through restart/rollback. Read-only
    # commands remain available when a manual routing conflict needs repair.
    case "${option}" in
    --deploy-acme-certificate)
        runtime_guard_acquire_lock callback || return 1
        SCRIPT_CONFIG="$(jq -e 'select(type == "object")' "${SCRIPT_CONFIG_PATH}")" || return 1
        ;;
    --nginx-install|--nginx-update|--nginx-purge|--nginx-cron|--geodata-cron|--web|--version|--renew-certificate|--restart|--start|--stop|--recover-runtime|--recover-retained-nginx|--restore-certificate-hooks|--release-managed-nginx|--retire-web-stack|--cleanup-old-sites)
        # Serialize shared state and service changes, including the whole
        # update. These actions need no Xray routing baseline to repair a site.
        runtime_guard_acquire_lock || return 1
        if runtime_guard_is_install_step; then
            runtime_guard_track_files "${_XRAY_INSTALL_EXPECTED_RUNTIME}" "${_XRAY_INSTALL_EXPECTED_SCRIPT}" || return 1
        fi
        SCRIPT_CONFIG="$(jq -e 'select(type == "object")' "${SCRIPT_CONFIG_PATH}")" || return 1
        ;;
    --relay|--routing|--routing-manage|--warp|--reset-warp|--reverse|--lan-enable|--lan-disable|--lan-add|--lan-remove|--script-config|--xray-config|--change-port|--change-domain|--change-cdn-down|--cdn-backend|--quick|--install)
        runtime_guard_acquire_lock || return 1
        case "${option}" in
        --quick) _XRAY_REPLACE_NODE=1 ;;
        --install|--script-config|--cdn-backend|--xray-config)
            # Only the locked parent installation may replace an old runtime.
            # Standalone config commands keep the incremental routing checks.
            if runtime_guard_is_install_step; then
                runtime_guard_track_files "${_XRAY_INSTALL_EXPECTED_RUNTIME}" "${_XRAY_INSTALL_EXPECTED_SCRIPT}" || return 1
                _XRAY_REPLACE_NODE=1
            fi
            ;;
        esac
        if [[ ( "${option}" == --install || "${option}" == --quick ) && "${_XRAY_RUNTIME_GUARD_ARMED}" == 0 ]]; then
            runtime_guard_track_files || return 1
        fi
        SCRIPT_CONFIG="$(jq -e 'select(type == "object")' "${SCRIPT_CONFIG_PATH}")" || return 1
        case "${option}" in
        --install|--quick|--script-config) migrate_legacy_xray_purge || return 1 ;;
        esac
        if [[ "${_XRAY_REPLACE_NODE}" == 0 && "${option}" != --install ]]; then
            runtime_guard_preflight || return 1
        else
            runtime_guard_assert_current || return 1
        fi
        ;;
    esac

    # acme.sh can invoke its reload command synchronously from --install-cert.
    # Nested handlers verify the inherited descriptor against the lock file.
    local -x _XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD="${_XRAY_RUNTIME_GUARD_LOCK_FD:-${_XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD:-}}"

    # 根据第一个参数调用对应的处理器函数
    case "${option}" in
    --quick) handler_quick_install "$1" ;;    # 一键快速安装
    --install) handler_install "$@" ;;        # 安装 Xray
    --version) handler_xray_version "$1" ;;   # 设置 Xray 版本
    --resolve-version) handler_xray_version "$1" 'n' ;; # 仅解析 Xray 版本
    --purge)
        runtime_guard_acquire_lock || return 1
        SCRIPT_CONFIG="$(jq '.' "${SCRIPT_CONFIG_PATH}")" || return 1
        handler_purge
        ;;
    --nginx-install)
        reject_nginx_action_in_cdn_direct_mode || return 1
        handler_nginx_install
        ;; # 安装 Nginx
    --nginx-update)
        reject_nginx_action_in_cdn_direct_mode || return 1
        handler_nginx_update "$@"
        ;; # 更新 Nginx
    --nginx-purge) handler_nginx_purge ;;     # 卸载 Nginx
    --cdn-backend) handler_set_cdn_backend "$1" ;; # 设置 CDN 回源后端
    --change-cdn-down)
        if [[ "$(get_cdn_backend)" == 'xray' ]]; then
            handler_change_cdn_down_direct
        else
            handler_change_cdn_down_nginx
        fi
        ;;
    --cleanup-old-sites)
        local previous_sites
        previous_sites="$(jq -e 'select(type == "object")')" || return 1
        handler_cleanup_previous_sites "${previous_sites}" "${1:-all}"
        ;;
    --cleanup-stale-firewall)
        runtime_guard_acquire_lock || return 1
        SCRIPT_CONFIG="$(jq '.' "${SCRIPT_CONFIG_PATH}")" || return 1
        cleanup_stale_xray_firewall_rules
        ;;
    --release-managed-nginx)
        handler_nginx_stop || return 1
        local release_status=0
        handler_cloudreve_v3 stop || release_status=1
        handler_cloudreve_v4 stop || release_status=1
        return "${release_status}"
        ;;
    --retire-web-stack)
        current_protocol_uses_nginx && return 1
        require_managed_nginx owned || return 1
        handler_disable_cdn_web_stack
        ;;
    --recover-retained-nginx)
        local recovery_status=0
        recover_saved_nginx_state "$1" "$2" || recovery_status=1
        handler_restore_certificate_renewal_hooks || recovery_status=1
        return "${recovery_status}"
        ;;
    --recover-runtime) handler_recover_runtime_services "$@" ;; # 按当前运行配置恢复服务
    --deploy-acme-certificate) handler_deploy_acme_certificate "$@" ;;
    --restore-certificate-hooks) handler_restore_certificate_renewal_hooks ;;
    --script-config)
        if protocol_is_multi_config "$1"; then
            handler_read_multi_xray_config || return 1
        else
            handler_read_xray_config "$1" || return 1 # 读取 Xray 配置输入
        fi
        handler_script_config || return 1 # 更新脚本配置
        ;;
    --xray-config)
        local current_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag')"
        handler_prepare_protocol_services "${1:-}" || return 1
        if [[ "${current_tag,,}" == 'cdn' && "$(get_cdn_backend)" == 'xray' ]]; then
            handler_cdn_direct_cert || return 1
        fi

        # multi 是否使用某协议特征（以及 multi 节点的 tag 从哪来）由 lib/protocols.sh
        # 统一判定：单协议 tag 直接判定，multi 逐个节点判定。这里不再区分两条分支。
        if protocol_tag_uses "${current_tag}" protocol_uses_hy2_certificate; then
            handler_hy2_cert || return 1
        fi
        if protocol_tag_uses "${current_tag}" protocol_uses_reality; then
            handler_reality_key_config || return 1
        fi
        if protocol_tag_uses "${current_tag}" protocol_uses_vless_enc; then
            handler_xray_config || return 1
        else
            handler_xray_config 1 || return 1
        fi
        ;;
    --relay) handler_relay "$@" ;;
    --routing) handler_routing "$@" ;; # 处理路由规则
    --routing-manage) handler_routing_manage ;; # 查看/删除自定义分流规则
    --change-domain)
        local change_tag="$(echo "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')"
        if [[ "${change_tag,,}" == 'cdn' && "$(get_cdn_backend)" == 'xray' ]]; then
            log_error "$(t ".${CUR_FILE}.cdn_direct.use_reconfigure")" >&2
            return 1
        fi
        handler_change_domain "$1" y y apply
        ;;                                      # 更改域名
    --renew-certificate) handler_renew_ssl ;;   # 强制证书续签
    --web) handler_web "$1" ;;                  # 配置 Web 服务
    --v3-reset) handler_cloudreve_v3 'reset' ;; # 重置 Cloudreve v3
    --share) handler_share ;;                   # 显示分享链接
    --nginx-cron)
        if is_cdn_direct_mode; then
            # A failed post-commit cleanup must remain retryable in direct mode.
            handler_disable_nginx_cron
        else
            handler_nginx_cron
        fi
        ;; # 管理 Nginx Cron
    --geodata-cron) handler_geodata_cron ;;     # 管理 GeoData Cron
    --warp) handler_warp ;;                     # 管理 WARP
    --reset-warp) handler_reset_warp ;;         # 重置 WARP
    --traffic) handler_traffic ;;               # 显示流量统计
    --reverse) handler_reverse_toggle "$1" ;;    # 开启/关闭反向代理
    --reverse-share) handler_reverse_share ;;   # 查看内网端配置模板
    --lan-enable) handler_lan_enable ;;          # 启用异地组网 Hub
    --lan-disable) handler_lan_disable ;;        # 禁用异地组网 Hub
    --lan-add) handler_lan_add_site ;;           # 添加组网站点
    --lan-remove) handler_lan_remove_site ;;     # 删除组网站点
    --lan-list) handler_lan_list ;;              # 查看组网站点
    --lan-export) handler_lan_export_site ;;     # 导出站点端配置包
    --change-port)
        handler_change_xray_port || return 1 # 处理 Xray 端口配置
        handler_share                        # 显示分享链接
        ;;                        # 修改 Xray 端口
    --start) handler_start ;;     # 启动 Xray
    --stop) handler_stop ;;       # 停止 Xray
    --restart) handler_restart "$@" ;; # 重启 Xray
    esac
}

# --- 脚本执行入口 ---
# 将脚本接收到的所有参数传递给 main 函数开始执行
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
