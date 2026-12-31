#!/usr/bin/env bash
# =============================================================================
# 注释: 通过 Qwen3-Coder 生成。
# 脚本名称: main.sh
# 脚本仓库: https://github.com/zxcvos/Xray-script
# 功能描述: X-UI 项目的主要管理脚本。
#           提供交互式菜单和命令行接口，用于安装、配置、管理 Xray-core
#           和相关服务（如 Nginx, GeoIP, WARP 等），支持多语言。
# 作者: zxcvos
# 时间: 2025-07-25
# 版本: 1.0.0
# 依赖: bash, jq, cut, sed
# 配置:
#   - ${SCRIPT_CONFIG_DIR}/config.json: 用于读取语言设置 (language) 和脚本配置
#   - ${I18N_DIR}/${lang}.json: 用于读取具体的提示文本 (i18n 数据文件)
#
# Copyright (C) 2025 zxcvos
# =============================================================================

# set -Eeuxo pipefail

# --- 环境与常量设置 ---
readonly CUR_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly CUR_FILE="$(basename "${BASH_SOURCE[0]}" | sed 's/\..*//')"
readonly PROJECT_ROOT="$(cd -P -- "${CUR_DIR}/.." && pwd -P)"

# 引入公共库
source "${PROJECT_ROOT}/lib/common.sh"
source "${PROJECT_ROOT}/lib/protocols.sh"
source "${PROJECT_ROOT}/lib/nginx.sh"
source "${PROJECT_ROOT}/lib/runtime-guard.sh"

# 定义配置文件和相关目录/脚本的路径
readonly SCRIPT_CONFIG_DIR="${HOME}/.xray-script"
readonly I18N_DIR="${PROJECT_ROOT}/i18n"
readonly CONFIG_DIR="${PROJECT_ROOT}/config"
readonly MENU_PATH="${CUR_DIR}/menu.sh"
readonly HANDLER_PATH="${CUR_DIR}/handler.sh"
readonly SCRIPT_CONFIG_PATH="${SCRIPT_CONFIG_DIR}/config.json"
readonly XRAY_RUNTIME_CONFIG_PATH="${XRAY_CONFIG_PATH_OVERRIDE:-/usr/local/etc/xray/config.json}"
readonly NGINX_CONFIG_DIR="${NGINX_CONFIG_DIR_OVERRIDE:-/usr/local/nginx/conf}"

# --- 全局变量声明 ---
declare LANG_PARAM=''
declare SCRIPT_CONFIG=''


# 注: 本脚本原先自带一份 _error（且未加 >&2，与注释所述不符），但全脚本零调用；
# 已删除，需要「打印后退出」时使用 lib/log.sh 的 _error / log_error。

# =============================================================================
# 函数名称: exec_menu
# 功能描述: 执行菜单脚本 (menu.sh)，并将菜单脚本的退出码作为返回值。
# 参数:
#   $@: 传递给 menu.sh 脚本的参数
# 返回值: menu.sh 脚本的退出码 (通过 return ${OPTION} 返回)
# =============================================================================

function exec_menu() {
    local OPTION=0 # 初始化局部变量 OPTION 为 0
    # 执行菜单脚本，并传递所有参数
    bash "${MENU_PATH}" "$@"
    # 获取菜单脚本执行后的退出码 ($?)
    OPTION=$?
    # 返回菜单脚本的退出码
    return ${OPTION}
}

# =============================================================================
# 函数名称: exec_handler
# 功能描述: 执行处理器脚本 (handler.sh)。
# 参数:
#   $@: 传递给 handler.sh 脚本的参数
# 返回值: 无 (handler.sh 的退出码即为当前函数的退出码)
# =============================================================================

function exec_handler() {
    # 执行处理器脚本，并传递所有参数
    bash "${HANDLER_PATH}" "$@"
}

# =============================================================================
# 函数名称: choose_web_backend / install_protocol
# 功能描述: 选择可选的伪装站点，并通过统一顺序完成协议安装。
# 参数:
#   install_protocol $1: 协议标签
#   install_protocol $2: 可选的、已解析的 Xray 具体版本
# =============================================================================

function choose_web_backend() {
    exec_menu '--web'
    # 必须捕获上一条命令的退出码，拆成两条语句会被 local 重置为 0
    # shellcheck disable=SC2155
    local choose=$?
    case ${choose} in
    1) echo 'normal' ;;
    2) echo 'v3' ;;
    3) echo 'v4' ;;
    *) return 1 ;;
    esac
}

function choose_cdn_backend() {
    exec_menu '--cdn-backend'
    # 必须捕获上一条命令的退出码，拆成两条语句会被 local 重置为 0
    # shellcheck disable=SC2155
    local choose=$?
    case ${choose} in
    1) echo 'nginx' ;;
    2) echo 'xray' ;;
    *) return 1 ;;
    esac
}

function choose_nginx_install_mode() {
    local install_mode_reply=''
    while true; do
        log_config "$(t '.handler.nginx.install_mode_prompt')" >&2
        echo -e "  ${GREEN}1)${NC} $(t '.handler.nginx.install_mode_prebuilt')" >&2
        echo -e "  ${GREEN}2)${NC} $(t '.handler.nginx.install_mode_compile')" >&2
        echo -e "  ${RED}0)${NC} $(t '.handler.nginx.install_mode_cancel')" >&2
        log_config_prompt "$(t '.menu.choose') [1]: "
        install_mode_reply="$(read_line_or_abort)" || return 1
        install_mode_reply="${install_mode_reply#"${install_mode_reply%%[![:space:]]*}"}"
        install_mode_reply="${install_mode_reply%"${install_mode_reply##*[![:space:]]}"}"
        install_mode_reply="${install_mode_reply:-1}"
        case "${install_mode_reply}" in
        0) return 1 ;;
        1 | 2)
            printf '%s\n' "${install_mode_reply}"
            return 0
            ;;
        *) log_tip "$(t '.handler.nginx.install_mode_invalid')" >&2 ;;
        esac
    done
}

function pause_for_menu() {
    [[ -t 0 ]] || return 0
    printf '\n%b[%s]%b %s' "${YELLOW}" "$(t '.title.tip')" "${NC}" "$(t '.menu.press_enter')" >&2
    local _unused=''
    IFS= read -r _unused || true
}

function xray_is_installed() {
    local version=''
    version="$(jq -r '.xray.version // ""' "${SCRIPT_CONFIG_PATH}" 2>/dev/null || true)"
    [[ -n "${version}" ]]
}

function restore_protocol_snapshot() {
    local snapshot="$1"
    local target="$2"
    local restore_file

    [[ -f "${snapshot}" && ! -L "${snapshot}" && ! -L "${target}" ]] || return 1
    restore_file="$(mktemp "${target}.restore.XXXXXX")" || return 1
    if ! cp -p -- "${snapshot}" "${restore_file}" ||
        ! mv -fT -- "${restore_file}" "${target}"; then
        rm -f -- "${restore_file}"
        return 1
    fi
}

function nginx_artifact_relative_path_is_safe() {
    local relative_path="$1"
    local domain

    case "${relative_path}" in
    modules-enabled/stream.conf | conf.d/redirect.conf)
        return 0
        ;;
    certs/*/fullchain.pem | certs/*/privkey.pem)
        domain="${relative_path#certs/}"
        domain="${domain%/*}"
        [[ ! -L "${NGINX_CONFIG_DIR}/certs" && ! -L "${NGINX_CONFIG_DIR}/certs/${domain}" ]] &&
            valid_domain_filename "${domain}"
        ;;
    sites-available/*.conf)
        domain="${relative_path#sites-available/}"
        domain="${domain%.conf}"
        [[ "${relative_path}" == "sites-available/${domain}.conf" ]] &&
            valid_domain_filename "${domain}"
        ;;
    sites-enabled/*.conf)
        domain="${relative_path#sites-enabled/}"
        domain="${domain%.conf}"
        [[ "${relative_path}" == "sites-enabled/${domain}.conf" ]] &&
            valid_domain_filename "${domain}"
        ;;
    *)
        return 1
        ;;
    esac
}

function collect_nginx_artifact_domains() {
    local config_file domain_output domain_json domain existing found
    local domains=()

    for config_file in "$@"; do
        [[ -r "${config_file}" ]] || return 1
        domain_output="$(jq -c '
            [
                (.nginx.domain // ""),
                (.nginx.cdn // ""),
                (.nginx.cdnDown // "")
            ][]
        ' "${config_file}")" || return 1
        while IFS= read -r domain_json || [[ -n "${domain_json}" ]]; do
            [[ "${domain_json}" == '""' ]] && continue
            # Compact JSON keeps each config value on one manifest-input line.
            # A valid domain needs no JSON escapes and contains only this set.
            [[ "${domain_json}" =~ ^\"[a-zA-Z0-9.-]+\"$ ]] || return 1
            domain="${domain_json:1:${#domain_json}-2}"
            valid_domain_filename "${domain}" || return 1
            found=0
            for existing in "${domains[@]}"; do
                if [[ "${existing}" == "${domain}" ]]; then
                    found=1
                    break
                fi
            done
            if [[ "${found}" -eq 0 ]]; then
                domains+=("${domain}")
                printf '%s\n' "${domain}"
            fi
        done <<<"${domain_output}"
    done
}

function snapshot_nginx_artifact_entry() {
    local journal_dir="$1"
    local relative_path="$2"
    local target_path payload_path state

    nginx_artifact_relative_path_is_safe "${relative_path}" || return 1
    target_path="${NGINX_CONFIG_DIR}/${relative_path}"
    payload_path="${journal_dir}/root/${relative_path}"

    if [[ -L "${target_path}" ]]; then
        state='symlink'
    elif [[ -f "${target_path}" ]]; then
        state='file'
    elif [[ -e "${target_path}" ]]; then
        return 1
    else
        state='missing'
    fi

    printf '%s\t%s\n' "${state}" "${relative_path}" \
        >>"${journal_dir}/manifest.tsv" || return 1
    if [[ "${state}" != 'missing' ]]; then
        mkdir -p -- "$(dirname -- "${payload_path}")" || return 1
        cp -a -- "${target_path}" "${payload_path}" || return 1
    fi
}

function restore_nginx_artifact_entry() {
    local journal_dir="$1"
    local state="$2"
    local relative_path="$3"
    local target_path payload_path restore_file

    nginx_artifact_relative_path_is_safe "${relative_path}" || return 1
    case "${state}" in
    missing | file | symlink) ;;
    *) return 1 ;;
    esac

    target_path="${NGINX_CONFIG_DIR}/${relative_path}"
    payload_path="${journal_dir}/root/${relative_path}"
    if [[ -e "${target_path}" || -L "${target_path}" ]]; then
        [[ -f "${target_path}" || -L "${target_path}" ]] || return 1
    fi

    if [[ "${state}" == 'missing' ]]; then
        if [[ -e "${target_path}" || -L "${target_path}" ]]; then
            rm -f -- "${target_path}" || return 1
        fi
        return 0
    fi

    if [[ "${state}" == 'file' ]]; then
        [[ -f "${payload_path}" && ! -L "${payload_path}" ]] || return 1
    else
        [[ -L "${payload_path}" ]] || return 1
    fi

    mkdir -p -- "$(dirname -- "${target_path}")" || return 1
    restore_file="$(mktemp "${target_path}.restore.XXXXXX")" || return 1
    if ! rm -f -- "${restore_file}" ||
        ! cp -a -- "${payload_path}" "${restore_file}"; then
        rm -f -- "${restore_file}"
        return 1
    fi
    if [[ -e "${target_path}" || -L "${target_path}" ]]; then
        rm -f -- "${target_path}" || {
            rm -f -- "${restore_file}"
            return 1
        }
    fi
    if ! mv -- "${restore_file}" "${target_path}"; then
        rm -f -- "${restore_file}"
        return 1
    fi
}

function restore_nginx_artifact_journal() {
    local journal_dir="$1"
    local state relative_path
    local restore_status=0

    [[ -d "${journal_dir}" && ! -L "${journal_dir}" &&
        -f "${journal_dir}/manifest.tsv" &&
        ! -L "${journal_dir}/manifest.tsv" ]] || return 1
    while IFS=$'\t' read -r state relative_path ||
        [[ -n "${state}" || -n "${relative_path}" ]]; do
        if ! restore_nginx_artifact_entry \
            "${journal_dir}" "${state}" "${relative_path}"; then
            restore_status=1
        fi
    done <"${journal_dir}/manifest.tsv"
    return "${restore_status}"
}

function cleanup_nginx_artifact_journal() {
    local journal_dir="$1"
    local state relative_path payload_path directory
    local cleanup_status=0

    [[ -n "${journal_dir}" ]] || return 0
    [[ -d "${journal_dir}" && ! -L "${journal_dir}" &&
        -f "${journal_dir}/manifest.tsv" &&
        ! -L "${journal_dir}/manifest.tsv" ]] || return 1

    while IFS=$'\t' read -r state relative_path ||
        [[ -n "${state}" || -n "${relative_path}" ]]; do
        if ! nginx_artifact_relative_path_is_safe "${relative_path}"; then
            cleanup_status=1
            continue
        fi
        case "${state}" in
        missing | file | symlink) ;;
        *)
            cleanup_status=1
            continue
            ;;
        esac
        payload_path="${journal_dir}/root/${relative_path}"
        if [[ -e "${payload_path}" || -L "${payload_path}" ]]; then
            if [[ -f "${payload_path}" || -L "${payload_path}" ]]; then
                rm -f -- "${payload_path}" || cleanup_status=1
            else
                cleanup_status=1
            fi
        fi
    done <"${journal_dir}/manifest.tsv"

    [[ "${cleanup_status}" -eq 0 ]] || return 1
    for directory in \
        "${journal_dir}/root/sites-available" \
        "${journal_dir}/root/sites-enabled" \
        "${journal_dir}/root/modules-enabled" \
        "${journal_dir}/root/conf.d" \
        "${journal_dir}"/root/certs/* \
        "${journal_dir}/root/certs" \
        "${journal_dir}/root"; do
        if [[ -L "${directory}" ]]; then
            return 1
        fi
        if [[ -d "${directory}" ]] && ! rmdir -- "${directory}"; then
            return 1
        fi
    done
    rm -f -- "${journal_dir}/manifest.tsv" || return 1
    rmdir -- "${journal_dir}"
}

function create_nginx_artifact_journal() {
    local old_script_config="$1"
    local new_script_config="$2"
    local journal_dir domain_output domain

    journal_dir="$(mktemp -d "${SCRIPT_CONFIG_PATH}.nginx-journal.XXXXXX")" ||
        return 1
    if ! : >"${journal_dir}/manifest.tsv"; then
        rmdir -- "${journal_dir}" 2>/dev/null || true
        return 1
    fi
    if ! domain_output="$(
        collect_nginx_artifact_domains \
            "${old_script_config}" "${new_script_config}"
    )"; then
        cleanup_nginx_artifact_journal "${journal_dir}" >/dev/null 2>&1 || true
        return 1
    fi

    while IFS= read -r domain || [[ -n "${domain}" ]]; do
        [[ -n "${domain}" ]] || continue
        if ! snapshot_nginx_artifact_entry \
                "${journal_dir}" "sites-available/${domain}.conf" ||
            ! snapshot_nginx_artifact_entry \
                "${journal_dir}" "sites-enabled/${domain}.conf" ||
            ! snapshot_nginx_artifact_entry "${journal_dir}" "certs/${domain}/fullchain.pem" ||
            ! snapshot_nginx_artifact_entry "${journal_dir}" "certs/${domain}/privkey.pem"; then
            cleanup_nginx_artifact_journal "${journal_dir}" >/dev/null 2>&1 || true
            return 1
        fi
    done <<<"${domain_output}"
    if ! snapshot_nginx_artifact_entry \
            "${journal_dir}" 'modules-enabled/stream.conf' ||
        ! snapshot_nginx_artifact_entry \
            "${journal_dir}" 'conf.d/redirect.conf'; then
        cleanup_nginx_artifact_journal "${journal_dir}" >/dev/null 2>&1 || true
        return 1
    fi
    printf '%s\n' "${journal_dir}"
}

# Use the original roles, before --script-config overwrote the hostnames.
# Only remove owned links covered by the outer journal. A changed upstream
# must not share the old listener's reuseport/proxy_protocol options.
function stage_nginx_site_transition() {
    local previous="$1" candidate="$2" old_domains new_domains domain
    old_domains="$(collect_nginx_artifact_domains "${previous}")" || return 1
    new_domains="$(jq -r '
        (.xray.tag | ascii_downcase) as $tag |
        if $tag == "sni" then [.nginx.domain,.nginx.cdn]
        elif $tag == "cdn" and .xray.cdnBackend != "xray" then [.nginx.cdn,.nginx.cdnDown]
        else [] end | .[] | select(type == "string" and length > 0)
    ' "${candidate}")" || return 1
    while IFS= read -r domain; do
        [[ -n "${domain}" ]] || continue
        if ! grep -Fxq -- "${domain}" <<<"${new_domains}" && nginx_site_is_managed "${domain}"; then
            rm -f -- "${NGINX_CONFIG_DIR}/sites-enabled/${domain}.conf" || return 1
        fi
    done <<<"${old_domains}"
}

function read_protocol_crontab() {
    local target="$1"
    local error_file error_text status
    local no_crontab_regex='^[[:space:]]*(crontab:[[:space:]]*)?no[[:space:]]+crontab([[:space:]]+for[[:space:]]+[^[:space:]]+)?[[:space:]]*$'

    CRONTAB_READ_STATE='error'
    error_file="$(mktemp "${target}.error.XXXXXX")" || return 1
    if LC_ALL=C crontab -l >"${target}" 2>"${error_file}"; then
        CRONTAB_READ_STATE='present'
        rm -f -- "${error_file}"
        return 0
    else
        status=$?
    fi

    error_text="$(<"${error_file}")"
    if [[ "${status}" -eq 1 && "${error_text}" =~ ${no_crontab_regex} ]]; then
        : >"${target}"
        CRONTAB_READ_STATE='absent'
        rm -f -- "${error_file}"
        return 0
    fi

    cat "${error_file}" >&2
    rm -f -- "${error_file}"
    return 1
}

function protocol_config_file_uses_hy2() {
    protocol_config_file_uses "$1" protocol_uses_hy2_certificate
}

function snapshot_managed_hy2_ip_cron() {
    local current_crontab="$1"
    local snapshot="$2"
    local line

    : >"${snapshot}" || return 1
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if is_managed_hy2_ip_cron_line "${line}"; then
            printf '%s\n' "${line}" >>"${snapshot}" || return 1
        fi
    done <"${current_crontab}"
}

function restore_managed_hy2_ip_cron() {
    local snapshot="$1"
    local snapshot_state="$2"
    local current_crontab rendered_crontab current_state line
    local restore_status=0

    [[ -f "${snapshot}" ]] || return 0
    case "${snapshot_state}" in
    present | absent) ;;
    *) return 1 ;;
    esac

    current_crontab="$(mktemp "${SCRIPT_CONFIG_PATH}.cron-current.XXXXXX")" ||
        return 1
    rendered_crontab="$(mktemp "${SCRIPT_CONFIG_PATH}.cron-restore.XXXXXX")" || {
        rm -f -- "${current_crontab}"
        return 1
    }
    if ! read_protocol_crontab "${current_crontab}"; then
        rm -f -- "${current_crontab}" "${rendered_crontab}"
        return 1
    fi
    current_state="${CRONTAB_READ_STATE}"
    : >"${rendered_crontab}"

    while IFS= read -r line || [[ -n "${line}" ]]; do
        if ! is_managed_hy2_ip_cron_line "${line}"; then
            printf '%s\n' "${line}" >>"${rendered_crontab}" || {
                restore_status=1
                break
            }
        fi
    done <"${current_crontab}"
    if [[ "${restore_status}" -eq 0 ]]; then
        while IFS= read -r line || [[ -n "${line}" ]]; do
            printf '%s\n' "${line}" >>"${rendered_crontab}" || {
                restore_status=1
                break
            }
        done <"${snapshot}"
    fi

    if [[ "${restore_status}" -eq 0 ]]; then
        if [[ "${snapshot_state}" == 'absent' && ! -s "${rendered_crontab}" ]]; then
            if [[ "${current_state}" != 'absent' ]]; then
                crontab -r >/dev/null 2>&1 || restore_status=1
            fi
        else
            crontab "${rendered_crontab}" >/dev/null 2>&1 ||
                restore_status=1
        fi
    fi
    rm -f -- "${current_crontab}" "${rendered_crontab}"
    return "${restore_status}"
}

function snapshot_protocol_service() {
    local service="$1" active=0 enabled=0
    if systemctl -q is-active "${service}"; then
        active=1
    else
        case $? in
        3|4) ;; # inactive or absent
        *) log_error "$(t '.main.service_query_fail') ${service}" >&2; return 1 ;;
        esac
    fi
    systemctl -q is-enabled "${service}" && enabled=1
    printf '%s %s\n' "${active}" "${enabled}"
}

function rollback_protocol_install() {
    local script_snapshot="$1"
    local runtime_snapshot="${2:-}"
    local cron_snapshot="${3:-}"
    local cron_snapshot_state="${4:-unavailable}"
    local nginx_artifact_journal="${5:-}"
    local transition="${6:-}"
    local retained_active="${7:-}" retained_enabled="${8:-}"
    local xray_active="${9:-}" xray_enabled="${10:-}"
    local activation_attempted="${11:-1}"
    local rollback_status=0
    local nginx_artifacts_restored=1
    local first_install_runtime_retained=0
    local script_snapshot_restored=1
    local runtime_snapshot_restored=1
    local cron_snapshot_restored=1
    local previous_config='' attempted_config='' new_firewall_rules='[]'
    local failed_firewall_rules='[]' firewall_rule rollback_config=''

    # Config generation opens and records ports before the service is restarted.
    # Reconcile that candidate ledger before restoring the old JSON; otherwise a
    # failed install leaves its new ports open with no remaining ownership record.
    if previous_config="$(jq -e 'select(type == "object")' "${script_snapshot}")" &&
        attempted_config="$(jq -e 'select(type == "object")' "${SCRIPT_CONFIG_PATH}")" &&
        new_firewall_rules="$(firewall_ledger_delta "${previous_config}" "${attempted_config}")"; then
        while IFS= read -r firewall_rule; do
            [[ -n "${firewall_rule}" ]] || continue
            if ! firewall_rule_remove "${firewall_rule}"; then
                firewall_rule_restore "${firewall_rule}" ||
                    echo 'Firewall rollback failed while restoring an unremoved installation rule.' >&2
                failed_firewall_rules="$(jq --argjson rule "${firewall_rule}" '. + [$rule]' <<<"${failed_firewall_rules}")" || return 1
                rollback_status=1
            fi
        done < <(jq -c '.[]' <<<"${new_firewall_rules}")
        if [[ "${failed_firewall_rules}" != '[]' ]]; then
            rollback_config="$(jq --argjson failed "${failed_firewall_rules}" '
                .xray.firewallRules = (((.xray.firewallRules // []) + $failed) |
                    unique_by([.feature,.backend,.port,.protocol]))
            ' <<<"${previous_config}")" || return 1
            if ! write_config "${rollback_config}" "${SCRIPT_CONFIG_PATH}"; then
                script_snapshot_restored=0
                rollback_status=1
            fi
            echo 'Some installation firewall rules could not be removed; ownership records were retained.' >&2
        elif ! restore_protocol_snapshot "${script_snapshot}" "${SCRIPT_CONFIG_PATH}"; then
            script_snapshot_restored=0
            rollback_status=1
        fi
    else
        # Without both ledgers we cannot safely discard the candidate ownership
        # records. Keep the original snapshot for manual recovery.
        rollback_status=1
        script_snapshot_restored=0
    fi
    if [[ -n "${runtime_snapshot}" ]]; then
        if ! restore_protocol_snapshot "${runtime_snapshot}" "${XRAY_RUNTIME_CONFIG_PATH}"; then
            rollback_status=1
            runtime_snapshot_restored=0
        fi
    fi
    if [[ -n "${nginx_artifact_journal}" ]]; then
        if ! restore_nginx_artifact_journal "${nginx_artifact_journal}"; then
            rollback_status=1
            nginx_artifacts_restored=0
        fi
    fi
    if [[ "${script_snapshot_restored}" == 1 && "${nginx_artifacts_restored}" == 1 &&
          -n "${attempted_config}" ]] &&
        ! exec_handler '--cleanup-old-sites' renew-only <<<"${attempted_config}"; then
        rollback_status=1
    fi
    if [[ -n "${runtime_snapshot}" ]]; then
        if [[ "${script_snapshot_restored}${runtime_snapshot_restored}${nginx_artifacts_restored}" != 111 ]] ||
            ! exec_handler '--recover-runtime' "${transition}" "${xray_active}" "${xray_enabled}" \
                "${retained_active}" "${retained_enabled}" "${activation_attempted}" >/dev/null; then
            rollback_status=1
            script_snapshot_restored=0
            runtime_snapshot_restored=0
            nginx_artifacts_restored=0
        fi
    else
        # There is no old JSON to restart from. Keep a still-running old
        # daemon until activation, otherwise stop the failed candidate and
        # restore the old boot policy. Only the proven candidate may be removed.
        if [[ "${xray_active}" == 1 && "${activation_attempted}" == 0 ]] && systemctl -q is-active xray; then
            :
        elif [[ -n "${xray_enabled}" ]]; then
            exec_handler '--restart' refresh 0 "${xray_enabled}" >/dev/null || first_install_runtime_retained=1
            if [[ "${xray_active}" == 1 ]]; then
                log_error "$(t '.main.missing_runtime_rollback')" >&2
                rollback_status=1
            fi
        elif [[ -e "${XRAY_RUNTIME_CONFIG_PATH}" || -x "${XRAY_BIN_PATH_OVERRIDE:-/usr/local/bin/xray}" ]]; then
            exec_handler '--stop' >/dev/null 2>&1 || first_install_runtime_retained=1
        fi
        if [[ "${first_install_runtime_retained}" == 1 ]] ||
            { [[ -e "${XRAY_RUNTIME_CONFIG_PATH}" ]] && ! rm -f -- "${XRAY_RUNTIME_CONFIG_PATH}"; }; then
            rollback_status=1
            first_install_runtime_retained=1
        fi
    fi
    if [[ -z "${runtime_snapshot}" && -n "${retained_active}" ]]; then
        if ! exec_handler '--recover-retained-nginx' "${retained_active}" "${retained_enabled}"; then
            rollback_status=1
            nginx_artifacts_restored=0
            script_snapshot_restored=0
        fi
    elif [[ -z "${runtime_snapshot}" && "${transition}" == from-nginx ]] &&
        ! exec_handler '--release-managed-nginx'; then
        rollback_status=1
        nginx_artifacts_restored=0
        script_snapshot_restored=0
    fi
    if [[ -n "${cron_snapshot}" && "${cron_snapshot_state}" != 'unavailable' ]]; then
        if ! restore_managed_hy2_ip_cron "${cron_snapshot}" "${cron_snapshot_state}"; then
            rollback_status=1
            cron_snapshot_restored=0
        fi
    fi
    if [[ -n "${nginx_artifact_journal}" &&
        "${nginx_artifacts_restored}" -eq 1 ]]; then
        cleanup_nginx_artifact_journal "${nginx_artifact_journal}" ||
            rollback_status=1
    fi
    if [[ "${script_snapshot_restored}" -eq 1 ]]; then
        rm -f -- "${script_snapshot}"
    fi
    if [[ -n "${runtime_snapshot}" && "${runtime_snapshot_restored}" -eq 1 ]]; then
        rm -f -- "${runtime_snapshot}"
    fi
    if [[ -n "${cron_snapshot}" && "${cron_snapshot_restored}" -eq 1 ]]; then
        rm -f -- "${cron_snapshot}"
    fi
    if [[ "${rollback_status}" -ne 0 ]]; then
        log_error "$(t ".${CUR_FILE}.rollback_fail")" >&2
        [[ "${script_snapshot_restored}" -eq 1 ]] ||
            printf 'Script config recovery copy retained at: %s\n' "${script_snapshot}" >&2
        [[ -z "${runtime_snapshot}" || "${runtime_snapshot_restored}" -eq 1 ]] ||
            printf 'Xray runtime recovery copy retained at: %s\n' "${runtime_snapshot}" >&2
        [[ -z "${cron_snapshot}" || "${cron_snapshot_restored}" -eq 1 ]] ||
            printf 'Cron recovery copy retained at: %s\n' "${cron_snapshot}" >&2
        [[ -z "${nginx_artifact_journal}" || "${nginx_artifacts_restored}" -eq 1 ]] ||
            printf 'Nginx recovery journal retained at: %s\n' "${nginx_artifact_journal}" >&2
        [[ "${first_install_runtime_retained}" -eq 0 ]] ||
            printf 'Failed runtime retained because Xray could not be stopped: %s\n' "${XRAY_RUNTIME_CONFIG_PATH}" >&2
    fi
    return "${rollback_status}"
}

function install_protocol() (
    local config_tag xray_version="${2:-}" script_snapshot='' runtime_snapshot=''
    local xray_bin="${XRAY_BIN_PATH_OVERRIDE:-/usr/local/bin/xray}" binary_snapshot_dir=''
    local -a install_args=()
    local cron_snapshot='' cron_snapshot_state='unavailable' cron_current=''
    local nginx_artifact_journal=''
    local install_lock_fd=''
    local rollback_transition='' previous_stack='' old_tag old_backend
    local retained_active='' retained_enabled='' xray_active='' xray_enabled='' xray_pid='' state
    local collecting_config=0 activation_attempted=0
    local digest_file='' digest_reader _XRAY_INSTALL_DIGEST_FD
    local expected_runtime=absent expected_script

    function protocol_files_match_install() {
        local runtime script
        while read -r runtime script <&"${digest_reader}"; do
            [[ "${runtime}" == '-' ]] || expected_runtime="${runtime}"
            expected_script="${script}"
        done
        runtime="$(runtime_guard_file_digest "${XRAY_RUNTIME_CONFIG_PATH}")" &&
            script="$(runtime_guard_file_digest "${SCRIPT_CONFIG_PATH}")" &&
            [[ "${runtime}" == "${expected_runtime}" && "${script}" == "${expected_script}" ]]
    }

    function run_protocol_step() {
        protocol_files_match_install || return 1
        local -x _XRAY_INSTALL_EXPECTED_RUNTIME="${expected_runtime}" _XRAY_INSTALL_EXPECTED_SCRIPT="${expected_script}"
        local -x _XRAY_INSTALL_VERSION="${xray_version}" _XRAY_INSTALL_BINARY_DIR="${binary_snapshot_dir}"
        exec_handler "$@" && protocol_files_match_install
    }

    function rollback_current_protocol_install() {
        txn_begin_rollback || return 0
        # --restart can fail during cron or Nginx preparation, before it
        # touches Xray. Keep the original daemon if systemd still sees it.
        if [[ "${xray_pid}" =~ ^[1-9][0-9]*$ &&
            "$(systemctl show -p MainPID --value xray.service 2>/dev/null)" == "${xray_pid}" ]]; then
            activation_attempted=0
        fi
        rollback_protocol_install \
            "${script_snapshot}" "${runtime_snapshot}" \
            "${cron_snapshot}" "${cron_snapshot_state}" \
            "${nginx_artifact_journal}" "${rollback_transition}" \
            "${retained_active}" "${retained_enabled}" "${xray_active}" "${xray_enabled}" "${activation_attempted}"
    }

    function finish_protocol_install_transaction() {
        local status="$1"

        txn_finish_enter
        [[ -z "${digest_file}" ]] || rm -f -- "${digest_file}"
        if ! txn_is_committed; then
            if txn_is_mutation_started && ! protocol_files_match_install; then
                # Never overwrite a manual edit, or remove a newly created
                # runtime we cannot attribute to this transaction.
                log_error "$(t '.main.install_config_changed')" >&2
                printf '%s\n' "${script_snapshot}" "${runtime_snapshot}" "${nginx_artifact_journal}" "${cron_snapshot}" "${binary_snapshot_dir}" |
                    sed '/^$/d' >&2
                exit 1
            fi
            unset _XRAY_INSTALL_DIGEST_FD
            # Put the old binary back before recovering any services. The
            # installer already restores it on failures within --install.
            if [[ -n "${binary_snapshot_dir}" && ( -e "${binary_snapshot_dir}/xray" || -L "${binary_snapshot_dir}/xray" ) ]] &&
                ! mv -fT -- "${binary_snapshot_dir}/xray" "${xray_bin}"; then
                log_error "$(t '.handler.gh_proxy.binary_restore_fail') ${binary_snapshot_dir}" >&2
                printf '%s\n' "${script_snapshot}" "${runtime_snapshot}" "${nginx_artifact_journal}" "${cron_snapshot}" | sed '/^$/d' >&2
                exit 1
            fi
            # Input validation and risk refusal can fail before the first
            # write. Do not stop/restart an untouched live service in that case.
            if txn_is_mutation_started && { [[ "${collecting_config}" == 0 ]] ||
                ! cmp -s -- "${script_snapshot}" "${SCRIPT_CONFIG_PATH}"; }; then
                rollback_current_protocol_install || status=1
            else
                rm -f -- \
                    "${script_snapshot}" "${runtime_snapshot}" \
                    "${cron_snapshot}" "${cron_current}"
                if [[ -n "${nginx_artifact_journal}" ]]; then
                    cleanup_nginx_artifact_journal \
                        "${nginx_artifact_journal}" >/dev/null 2>&1 || true
                fi
            fi
        fi
        if [[ -n "${binary_snapshot_dir}" && -d "${binary_snapshot_dir}" ]]; then
            rm -f -- "${binary_snapshot_dir}/xray" && rmdir -- "${binary_snapshot_dir}" ||
                log_warn "$(t '.main.post_install_cleanup_fail') ${binary_snapshot_dir}" >&2
        fi
        exit "${status}"
    }

    # 事务调度骨架（trap / 信号码 / 提交与回滚标记）在 lib/transaction.sh；
    # 快照集合与回滚体仍留在本函数（三套事务的这些部分互不相同）。
    txn_begin finish_protocol_install_transaction

    config_tag="$(protocol_template_tag "$1")" || return 1
    command -v flock >/dev/null 2>&1 || return 1
    local previous_umask lock_open_status=0
    previous_umask="$(umask)"
    umask 077
    exec {install_lock_fd}>"${SCRIPT_CONFIG_PATH}.operation.lock" || lock_open_status=$?
    umask "${previous_umask}"
    [[ "${lock_open_status}" -eq 0 ]] || return 1
    if ! flock -n "${install_lock_fd}"; then
        exec {install_lock_fd}>&-
        log_warn "$(t '.main.install_busy')" >&2
        return 1
    fi
    # 供本事务拉起的子 handler.sh 复用已持有的操作锁，同时阻塞其它并发操作进程。
    export _XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD="${install_lock_fd}"

    # 前置收集所有架构级交互决策（CDN 回源后端 / 伪装站点 / Nginx 安装方式），
    # 避免写盘或安装内核后中途取消触发回滚，也让 --script-config 可在填参阶段即做路径校验并展示完整摘要。
    local cdn_backend='' web='' nginx_install_mode=''
    if [[ "${config_tag,,}" == 'cdn' ]]; then
        if ! cdn_backend="$(choose_cdn_backend)"; then
            return 1
        fi
    fi
    if protocol_uses_nginx "${config_tag}" "${cdn_backend}"; then
        if ! web="$(choose_web_backend)"; then
            return 1
        fi
        if [[ ! -x /usr/sbin/nginx ]] || ! nginx_candidate_version /usr/sbin/nginx >/dev/null 2>&1; then
            if ! nginx_install_mode="$(choose_nginx_install_mode)"; then
                return 1
            fi
        fi
    fi
    export XRAY_PREFILLED_CDN_BACKEND="${cdn_backend}"
    export XRAY_PREFILLED_WEB_BACKEND="${web}"
    export XRAY_PREFILLED_NGINX_MODE="${nginx_install_mode}"

    [[ -f "${SCRIPT_CONFIG_PATH}" && ! -L "${SCRIPT_CONFIG_PATH}" &&
        ! -L "${XRAY_RUNTIME_CONFIG_PATH}" && ( ! -e "${XRAY_RUNTIME_CONFIG_PATH}" || -f "${XRAY_RUNTIME_CONFIG_PATH}" ) ]] || return 1
    script_snapshot="$(mktemp "${SCRIPT_CONFIG_PATH}.install.XXXXXX")" || return 1
    if ! cp -p -- "${SCRIPT_CONFIG_PATH}" "${script_snapshot}"; then
        rm -f -- "${script_snapshot}"
        return 1
    fi
    if [[ -f "${XRAY_RUNTIME_CONFIG_PATH}" ]]; then
        runtime_snapshot="$(mktemp "${XRAY_RUNTIME_CONFIG_PATH}.install.XXXXXX")" || {
            rm -f -- "${script_snapshot}"
            return 1
        }
        if ! cp -p -- "${XRAY_RUNTIME_CONFIG_PATH}" "${runtime_snapshot}"; then
            rm -f -- "${script_snapshot}" "${runtime_snapshot}"
            return 1
        fi
    fi
    # The old configuration matters too: changing from HY2/IP to another
    # protocol removes the managed renewal line during restart. Snapshot it so
    # a later service failure can restore the old, still-active deployment.
    if command -v crontab >/dev/null 2>&1 &&
        {
            # 新配置是 hy2 / multi（可能含 hy2 节点）时直接快照；否则看旧快照是否用过 HY2。
            protocol_uses_hy2_certificate "${config_tag}" ||
                protocol_is_multi_config "${config_tag}" ||
                protocol_config_file_uses_hy2 "${script_snapshot}"
        }; then
        cron_snapshot="$(mktemp "${SCRIPT_CONFIG_PATH}.cron.XXXXXX")" || {
            rm -f -- "${script_snapshot}" "${runtime_snapshot}"
            return 1
        }
        cron_current="$(mktemp "${SCRIPT_CONFIG_PATH}.cron-current.XXXXXX")" || {
            rm -f -- "${script_snapshot}" "${runtime_snapshot}" "${cron_snapshot}"
            return 1
        }
        if ! read_protocol_crontab "${cron_current}"; then
            rm -f -- \
                "${script_snapshot}" "${runtime_snapshot}" \
                "${cron_snapshot}" "${cron_current}"
            return 1
        fi
        cron_snapshot_state="${CRONTAB_READ_STATE}"
        if ! snapshot_managed_hy2_ip_cron "${cron_current}" "${cron_snapshot}"; then
            rm -f -- \
                "${script_snapshot}" "${runtime_snapshot}" \
                "${cron_snapshot}" "${cron_current}"
            return 1
        fi
        rm -f -- "${cron_current}"
        cron_current=''
    fi

    old_tag="$(protocol_tag_with_retained_nginx "$(cat -- "${script_snapshot}")")" || return 1
    old_backend="$(jq -r '.xray.cdnBackend // ""' "${script_snapshot}")" || return 1
    protocol_uses_nginx "${old_tag}" "${old_backend}" && previous_stack=from-nginx
    if [[ -n "${runtime_snapshot}" || -x "${xray_bin}" ]]; then
        state="$(snapshot_protocol_service xray)" || return 1
        read -r xray_active xray_enabled <<<"${state}"
        if [[ "${xray_active}" == 1 ]]; then
            xray_pid="$(systemctl show -p MainPID --value xray.service 2>/dev/null)" || xray_pid=''
        fi
    fi
    if [[ "${previous_stack}" == from-nginx ]] && nginx_layout_matches owned; then
        state="$(snapshot_protocol_service nginx)" || return 1
        read -r retained_active retained_enabled <<<"${state}"
    fi
    expected_script="$(runtime_guard_file_digest "${script_snapshot}")" || return 1
    if [[ -n "${runtime_snapshot}" ]]; then
        expected_runtime="$(runtime_guard_file_digest "${runtime_snapshot}")" || return 1
    fi
    # Separate file offsets let the parent consume only new records. Unlink
    # before launching any child so no path can be replaced during the install.
    digest_file="$(mktemp "${SCRIPT_CONFIG_PATH}.digests.XXXXXX")" || return 1
    exec {digest_reader}<"${digest_file}" || return 1
    exec {_XRAY_INSTALL_DIGEST_FD}>>"${digest_file}" || return 1
    rm -f -- "${digest_file}" || return 1
    digest_file=''
    export _XRAY_INSTALL_DIGEST_FD
    collecting_config=1
    txn_mark_mutation
    if ! run_protocol_step '--script-config' "${config_tag}"; then
        return 1
    fi
    collecting_config=0

    if ! nginx_artifact_journal="$(
        create_nginx_artifact_journal \
            "${script_snapshot}" "${SCRIPT_CONFIG_PATH}"
    )"; then
        return 1
    fi

    # Confirm node settings first. Keep the installer's binary snapshot until
    # the new runtime, Nginx and renewal hooks have all succeeded.
    if [[ -n "${xray_version}" ]]; then
        install_args=("${xray_version}" y y)
    fi
    if [[ ( -n "${xray_version}" || ! -x "${xray_bin}" ) && ( -e "${xray_bin}" || -L "${xray_bin}" ) ]]; then
        binary_snapshot_dir="$(mktemp -d "$(dirname -- "${xray_bin}")/.xray-install.XXXXXX")" || return 1
    fi
    run_protocol_step '--install' "${install_args[@]}" || return 1
    if [[ "${config_tag,,}" == 'cdn' ]]; then
        if ! run_protocol_step '--cdn-backend' "${cdn_backend}"; then
            return 1
        fi
    fi

    if protocol_uses_nginx "${config_tag}" "${cdn_backend}"; then
        if ! run_protocol_step '--nginx-install'; then
            return 1
        fi
        rollback_transition=from-nginx
        stage_nginx_site_transition "${script_snapshot}" "${SCRIPT_CONFIG_PATH}" || return 1
    fi

    if ! run_protocol_step '--xray-config' "${web}"; then
        return 1
    fi
    activation_attempted=1
    if ! run_protocol_step '--restart' "${previous_stack}"; then
        return 1
    fi
    if [[ "${previous_stack}" == from-nginx && -z "${rollback_transition}" ]] && nginx_layout_matches owned; then
        stage_nginx_site_transition "${script_snapshot}" "${SCRIPT_CONFIG_PATH}" || return 1
    fi
    if ! run_protocol_step '--restore-certificate-hooks'; then
        return 1
    fi

    # The new runtime is healthy: from here on, cleanup/share failures are
    # post-commit warnings and must never roll back a working installation.
    txn_commit
    unset _XRAY_INSTALL_DIGEST_FD
    if [[ "${previous_stack}" == from-nginx && -z "${rollback_transition}" ]] && nginx_layout_matches owned; then
        exec_handler '--retire-web-stack' || log_warn "$(t '.handler.cdn_direct.cleanup_incomplete')" >&2
    fi
    if ! exec_handler '--cleanup-old-sites' < "${script_snapshot}"; then
        log_warn "$(t '.main.old_sites_cleanup_failed')" >&2
    fi
    if ! exec_handler '--cleanup-stale-firewall'; then
        log_warn "$(t '.main.old_firewall_cleanup_failed')" >&2
    fi
    if ! cleanup_nginx_artifact_journal "${nginx_artifact_journal}"; then
        log_warn "$(t '.main.post_install_cleanup_fail') ${nginx_artifact_journal}" >&2
    else
        nginx_artifact_journal=''
    fi
    rm -f -- "${script_snapshot}" "${runtime_snapshot}" "${cron_snapshot}" ||
        true
    if ! exec_handler '--share'; then
        log_warn "$(t '.main.share_after_install_fail')" >&2
    fi
    return 0
)

# =============================================================================
# 函数名称: choose_xray_version / choose_xray_protocol / processes_xray_config
# 功能描述: 处理 Xray 配置相关的流程。
#           1. 选择 Xray 版本或协议。
#           2. 使用集中映射把菜单选项转换为协议标签。
#           3. 所有协议进入同一个安装流程，CDN/SNI 的差异由能力表处理。
# 参数: 无
# 返回值: 无 (通过调用其他函数和脚本执行操作)
# =============================================================================

function choose_xray_version() {
    exec_menu '--xray'
    local choose=$?
    case ${choose} in
    0) return 0 ;;
    1) echo 'latest' ;;
    2) echo 'release' ;;
    3) echo 'custom' ;;
    *) return 1 ;;
    esac
}

function choose_xray_protocol() {
    exec_menu '--config'
    local choose=$?
    protocol_from_menu_choice "${choose}"
}

function processes_xray_config() {
    local XTLS_CONFIG
    XTLS_CONFIG="$(choose_xray_protocol)" || return 0
    install_protocol "${XTLS_CONFIG}" || true
    pause_for_menu
}

# =============================================================================
# 函数名称: processes_xray
# 功能描述: 处理 Xray 安装相关的流程。
#           1. 显示 Xray 安装菜单。
#           2. 根据用户选择确定 Xray 版本 (release, latest, custom)。
#           3. 立即安装选择的版本。
# 参数: 无
# 返回值: 无 (通过调用其他函数和脚本执行操作)
# =============================================================================

function processes_xray() {
    local version
    version="$(choose_xray_version)" || return 1
    [[ -n "${version}" ]] || return 0
    exec_handler '--install' "${version}" 'y' || true # 安装指定版本的 Xray
    pause_for_menu
}

# =============================================================================
# 函数名称: processes_full_installation
# 功能描述: 先选择 Xray 版本，再进入协议选择并执行完整安装。
# 参数: 无
# 返回值: 无 (通过调用其他函数和脚本执行操作)
# =============================================================================

function processes_full_installation() {
    local version resolved_version XTLS_CONFIG
    version="$(choose_xray_version)" || return 1
    [[ -n "${version}" ]] || return 0
    resolved_version="$(exec_handler '--resolve-version' "${version}")" || {
        pause_for_menu
        return 1
    }
    [[ -n "${resolved_version}" ]] || {
        pause_for_menu
        return 1
    }
    XTLS_CONFIG="$(choose_xray_protocol)" || return 0

    install_protocol "${XTLS_CONFIG}" "${resolved_version}" || true
    pause_for_menu
}

# =============================================================================
# 函数名称: processes_routing
# 功能描述: 处理路由规则配置相关的流程。
#           1. 显示路由规则菜单。
#           2. 根据用户选择执行不同的路由配置操作 (WARP, Block/WARP IP/Domain, 中转, 规则管理)。
# 参数: 无
# 返回值: 0 返回上级，255 表示 EOF/超时中止
# =============================================================================

function processes_routing() {
    local choose=0
    while true; do
        # 显示路由规则菜单
        choose=0
        exec_menu '--route' || choose=$?
        [[ "${choose}" -ge 126 ]] && return 255
        # 根据用户选择执行不同的路由配置操作
        case ${choose} in
        0) return 0 ;;
        1) exec_handler '--warp' || true; pause_for_menu ;;
        2) exec_handler '--reset-warp' || true; pause_for_menu ;;
        3) exec_handler '--routing' 'block' 'ip' || true; pause_for_menu ;;
        4) exec_handler '--routing' 'block' 'domain' || true; pause_for_menu ;;
        5) exec_handler '--routing' 'warp' 'ip' || true; pause_for_menu ;;
        6) exec_handler '--routing' 'warp' 'domain' || true; pause_for_menu ;;
        7) exec_handler '--relay' || true ;;
        8) exec_handler '--routing-manage' || true ;;
        *) return 0 ;;
        esac
    done
}

# =============================================================================
# 函数名称: processes_web_mode_config
# 功能描述: 根据当前模式显示互不混用的 CDN 或 SNI 站点管理菜单。
# 参数: 无
# 返回值: 0 返回上级，255 表示 EOF/超时中止
# 退出码: 当前配置不是 CDN/SNI 时提示 .main.not_support 并返回 1
# =============================================================================

function change_web_backend() {
    local web
    web="$(choose_web_backend)" || return 1
    exec_handler '--web' "${web}"
}

function processes_web_mode_config() {
    local tag='' cdn_backend='' choose=0
    while true; do
        # 每轮重新读取配置：例如在低资源 CDN 菜单切换回 Nginx 后可立即刷新对应菜单。
        tag="$(jq -r '.xray.tag // ""' "${SCRIPT_CONFIG_PATH}")"
        cdn_backend="$(normalize_cdn_backend "$(jq -r '.xray.cdnBackend // ""' "${SCRIPT_CONFIG_PATH}")")"
        choose=0
        case "${tag,,}" in
        sni) exec_menu '--sni' || choose=$? ;;
        cdn)
            if [[ "${cdn_backend}" == 'xray' ]]; then
                exec_menu '--cdn-direct-config' || choose=$?
            else
                exec_menu '--cdn-config' || choose=$?
            fi
            ;;
        *)
            log_tip "$(t ".${CUR_FILE}.not_support")" >&2
            return 1
            ;;
        esac
        [[ "${choose}" -eq 0 ]] && return 0
        [[ "${choose}" -ge 126 ]] && return 255

        if [[ "${tag,,}" == 'sni' ]]; then
            case ${choose} in
            1) exec_handler '--change-domain' 'domain' || true; pause_for_menu ;;
            2) exec_handler '--change-domain' 'cdn' || true; pause_for_menu ;;
            3) exec_handler '--renew-certificate' || true; pause_for_menu ;;
            4) exec_handler '--nginx-update' || true; pause_for_menu ;;
            5) exec_handler '--nginx-cron' || true; pause_for_menu ;;
            6) change_web_backend || true; pause_for_menu ;;
            7) exec_handler '--v3-reset' || true; pause_for_menu ;;
            *) return 0 ;;
            esac
        elif [[ "${cdn_backend}" == 'nginx' ]]; then
            case ${choose} in
            1) exec_handler '--change-domain' 'cdn' || true; pause_for_menu ;;
            2) exec_handler '--change-cdn-down' || true; pause_for_menu ;;
            3) exec_handler '--renew-certificate' || true; pause_for_menu ;;
            4) exec_handler '--nginx-update' || true; pause_for_menu ;;
            5) exec_handler '--nginx-cron' || true; pause_for_menu ;;
            6) change_web_backend || true; pause_for_menu ;;
            7) exec_handler '--v3-reset' || true; pause_for_menu ;;
            *) return 0 ;;
            esac
        else
            case ${choose} in
            1) install_protocol 'CDN' || true; pause_for_menu ;;
            2) exec_handler '--change-cdn-down' || true; pause_for_menu ;;
            3) exec_handler '--renew-certificate' || true; pause_for_menu ;;
            *) return 0 ;;
            esac
        fi
    done
}

# =============================================================================
# 函数名称: processes_language
# 功能描述: 处理语言设置相关的流程。
#           1. 显示语言设置菜单。
#           2. 根据用户选择设置不同的语言（zh: 中文，en: 英语，0: 取消）。
# 参数: 无
# 返回值: 0 返回上级循环（自动以新语言重绘），255 表示 EOF/超时中止
# =============================================================================

function processes_language() {
    local choose=0
    # 显示语言设置菜单
    exec_menu '--language' || choose=$?
    [[ "${choose}" -ge 126 ]] && {
        log_tip "$(t '.menu.aborted')" >&2
        return 255
    }
    # 根据用户选择设置不同的语言
    case ${choose} in
    0) return 0 ;;           # 取消，不修改配置
    1) LANG_PARAM="zh" ;;    # 选择中文
    2) LANG_PARAM="en" ;;    # 选择英文
    *)
        log_tip "$(t '.menu.aborted')" >&2
        return 0
        ;;
    esac
    # 更新配置文件中的语言设置
    (
        runtime_guard_acquire_lock || exit 1
        backup_config "${SCRIPT_CONFIG_PATH}" || exit 1
        SCRIPT_CONFIG="$(jq --arg language "${LANG_PARAM}" '.language = $language' "${SCRIPT_CONFIG_PATH}")" || exit 1
        write_config "${SCRIPT_CONFIG}" "${SCRIPT_CONFIG_PATH}"
    ) || return 1
    # load_i18n 每次都从 config.json 读语言，就地重新加载后返回上层循环重绘即可，避免递归调用。
    load_i18n
}

# =============================================================================
# 函数名称: processes_reverse
# 功能描述: 处理反向代理配置流程。
# 参数: 无
# 返回值: 0 返回上级，255 表示 EOF/超时中止
# =============================================================================
function processes_reverse() {
    local choose=0
    while true; do
        choose=0
        exec_menu '--reverse' || choose=$?
        [[ "${choose}" -ge 126 ]] && return 255
        case ${choose} in
        0) return 0 ;;
        1) exec_handler '--reverse' 'enable' || true; pause_for_menu ;;
        2) exec_handler '--reverse' 'disable' || true; pause_for_menu ;;
        3) exec_handler '--reverse-share' || true; pause_for_menu ;;
        *) return 0 ;;
        esac
    done
}

function processes_lan() {
    local choose=0
    while true; do
        choose=0
        exec_menu '--lan' || choose=$?
        [[ "${choose}" -ge 126 ]] && return 255
        case ${choose} in
        0) return 0 ;;
        1) exec_handler '--lan-enable' || true; pause_for_menu ;;
        2) exec_handler '--lan-add' || true; pause_for_menu ;;
        3) exec_handler '--lan-remove' || true; pause_for_menu ;;
        4) exec_handler '--lan-list' || true; pause_for_menu ;;
        5) exec_handler '--lan-export' || true; pause_for_menu ;;
        6) exec_handler '--lan-disable' || true; pause_for_menu ;;
        *) return 0 ;;
        esac
    done
}

# =============================================================================
# 函数名称: processes_config
# 功能描述: 处理主配置管理相关的流程，与 menu_config 共享 config_menu_items
#           单源顺序，确保菜单编号与功能分发严格一致。
# 参数: 无
# 返回值: 0 返回主菜单，255 表示 EOF/超时中止
# =============================================================================
function processes_config() {
    local choose=0 config_tag='' has_xdns='0' action='' sub_status=0
    local -a menu_actions=()

    while true; do
        choose=0
        exec_menu '--management' || choose=$?
        [[ "${choose}" -eq 0 ]] && return 0
        [[ "${choose}" -ge 126 ]] && return 255

        config_tag="$(jq -r '.xray.tag // ""' "${SCRIPT_CONFIG_PATH}")"
        has_xdns='0'
        if jq -e '.xray.xdns != null' "${SCRIPT_CONFIG_PATH}" >/dev/null 2>&1; then
            has_xdns='1'
        fi
        mapfile -t menu_actions < <(config_menu_items "${config_tag}" "${has_xdns}")
        if [[ "${choose}" -lt 1 || "${choose}" -gt "${#menu_actions[@]}" ]]; then
            log_tip "$(t '.menu.invalid_choice')" >&2
            continue
        fi
        action="${menu_actions[choose - 1]}"
        sub_status=0
        case "${action}" in
        reconfigure) processes_xray_config ;;
        routing)
            processes_routing || sub_status=$?
            [[ "${sub_status}" -eq 255 ]] && return 255
            ;;
        web_mode)
            processes_web_mode_config || sub_status=$?
            [[ "${sub_status}" -eq 255 ]] && return 255
            ;;
        change_port) exec_handler '--change-port' || true; pause_for_menu ;;
        geodata_cron) exec_handler '--geodata-cron' || true; pause_for_menu ;;
        language)
            processes_language || sub_status=$?
            [[ "${sub_status}" -eq 255 ]] && return 255
            ;;
        reverse)
            processes_reverse || sub_status=$?
            [[ "${sub_status}" -eq 255 ]] && return 255
            ;;
        lan)
            processes_lan || sub_status=$?
            [[ "${sub_status}" -eq 255 ]] && return 255
            ;;
        *) return 0 ;;
        esac
    done
}

# =============================================================================
# 函数名称: processes_index
# 功能描述: 处理脚本主界面的流程。
#           1. 显示 Banner、状态和主菜单。
#           2. 根据用户选择执行不同的主操作 (安装/重装节点, Xray 安装, 卸载, 启动, 停止, 重启, 分享链接, 流量统计, 配置管理)。
# 参数: 无
# 返回值: 无 (通过调用其他函数和脚本执行操作)
# =============================================================================

function processes_index() {
    local choose=0 sub_status=0
    # 主菜单是纯交互流程：stdin 不是终端时拿不到真实选择，直接拒绝而不是执行默认项。
    if [[ ! -t 0 ]]; then
        log_error "$(t ".${CUR_FILE}.tty_required")" >&2
        exit 1
    fi
    while true; do
        # Banner、状态与主菜单由 menu.sh 一次渲染，避免三次 fork。
        choose=0
        exec_menu '--index' || choose=$?
        [[ "${choose}" -ge 126 ]] && exit 0
        # 根据用户选择执行不同的主操作
        case ${choose} in
        0) exit 0 ;;
        1) processes_full_installation || true ;; # 选择 1：选择版本、协议并执行完整安装
        2) processes_xray || true ;;              # 选择 2：进入 Xray 安装流程
        3) exec_handler '--purge' || true; pause_for_menu ;;
        4 | 5 | 6 | 7 | 8)
            if ! xray_is_installed; then
                log_tip "$(t ".${CUR_FILE}.xray_not_installed")" >&2
                pause_for_menu
                continue
            fi
            case ${choose} in
            4) exec_handler '--start' || true ;;
            5) exec_handler '--stop' || true ;;
            6) exec_handler '--restart' || true ;;
            7) exec_handler '--share' || true ;;
            8) exec_handler '--traffic' || true ;;
            esac
            pause_for_menu
            ;;
        9)
            sub_status=0
            processes_config || sub_status=$?
            [[ "${sub_status}" -eq 255 ]] && exit 0
            ;;
        *) exit 0 ;;
        esac
    done
}

# =============================================================================
# 函数名称: main
# 功能描述: 脚本的主入口函数。
#           1. 加载国际化数据。
#           2. 检查传入的第一个参数 ($1)。
#           3. 协议快捷参数直接进入同一个完整安装流程。
#           4. 否则，进入主索引流程 (processes_index)。
# 参数:
#   $1: 命令行选项 (例如 --vision, --hy2, --cdn, --sni)
#   $2: 传递给 processes_index 的第二个参数 (如果主流程被调用)
# 返回值: 无 (通过调用其他函数和脚本执行操作)
# =============================================================================

function main() {
    # 加载国际化数据
    load_i18n
    # 将第一个参数转换为小写进行匹配
    case "${1,,}" in
    --vision) install_protocol 'Vision' ;;
    --xhttp) install_protocol 'XHTTP' ;;
    --fallback) install_protocol 'Fallback' ;;
    --hy2) install_protocol 'hy2' ;;
    --cdn) install_protocol 'CDN' ;;
    --sni) install_protocol 'SNI' ;;
    --ss2022) install_protocol 'ss2022' ;;
    --mkcp) install_protocol 'mKCP' ;;
    --trojan) install_protocol 'Trojan' ;;
    --multi) install_protocol 'multi' ;;
    --lan) processes_lan ;;
    # 对于其他参数，进入主索引流程，并将第二个参数传递给它
    *) processes_index "$2" ;;
    esac
}

# --- 脚本执行入口 ---
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
