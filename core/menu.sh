#!/usr/bin/env bash
#
# Copyright (C) 2025 zxcvos
#
# Xray-script:
#   https://github.com/zxcvos/Xray-script
# =============================================================================
# 注释: 通过 Qwen3-Coder 生成。
# 脚本名称: menu.sh
# 功能描述: 提供交互式菜单界面，用于 Xray-script 项目的主控制台。
#           显示各种配置选项、状态信息和操作菜单，支持多语言。
# 作者: zxcvos
# 时间: 2025-07-25
# 版本: 1.0.0
# 依赖: bash, jq, sed, base64
# 配置:
#   - ${SCRIPT_CONFIG_DIR}/config.json: 用于读取语言、Xray 版本、配置标签等设置
#   - ${I18N_DIR}/${lang}.json: 用于读取具体的菜单文本 (i18n 数据文件)
# =============================================================================

# set -Eeuxo pipefail

# --- 环境与常量设置 ---
readonly CUR_DIR="$(cd -P -- "$(dirname -- "$0")" && pwd -P)"
readonly CUR_FILE="$(basename "$0" | sed 's/\..*//')"
readonly PROJECT_ROOT="$(cd -P -- "${CUR_DIR}/.." && pwd -P)"

# 引入公共库
source "${PROJECT_ROOT}/lib/common.sh"
source "${PROJECT_ROOT}/lib/protocols.sh"

# 定义配置文件和相关目录的路径
readonly SCRIPT_CONFIG_DIR="${HOME}/.xray-script"
readonly I18N_DIR="${PROJECT_ROOT}/i18n"
readonly CONFIG_DIR="${PROJECT_ROOT}/config"
readonly GENERATE_PATH="${CUR_DIR}/generate.sh"
readonly SCRIPT_CONFIG_PATH="${SCRIPT_CONFIG_DIR}/config.json"

# --- 全局变量声明 ---
declare LANG_PARAM=''


# =============================================================================
# 函数名称: menu_language
# 功能描述: 显示语言选择菜单。
# 参数: 无
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function menu_language() {
    # 打印中文选项
    echo -e "${GREEN}1.${NC} 中文"
    # 打印英文选项
    echo -e "${GREEN}2.${NC} English"
    echo -e "${RED}0.${NC} 取消 / Cancel"
}

# =============================================================================
# 函数名称: menu_index
# 功能描述: 显示主菜单。
# 参数: 无 (直接使用全局变量 SCRIPT_CONFIG_PATH 和 I18N)
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function menu_index() {
    # 从配置文件中读取脚本版本号
    local version=$(jq -r '.version' "${SCRIPT_CONFIG_PATH}")

    # 打印主菜单标题和版本信息
    echo -e "--------------- Xray-script ------------------"
    echo -e "Version      : ${GREEN}${version}${NC}"
    # 从 i18n 数据中读取描述信息
    echo -e "Description  : $(t ".${CUR_FILE}.index.description")"

    # 打印安装选项部分
    echo -e "------------------ $(t ".${CUR_FILE}.index.installation") ------------------"
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.index.option1")"
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.index.option2")"
    echo -e "${GREEN}3.${NC} $(t ".${CUR_FILE}.index.option3")"

    # 打印操作选项部分
    echo -e "------------------ $(t ".${CUR_FILE}.index.operation") ------------------"
    echo -e "${GREEN}4.${NC} $(t ".${CUR_FILE}.index.option4")"
    echo -e "${GREEN}5.${NC} $(t ".${CUR_FILE}.index.option5")"
    echo -e "${GREEN}6.${NC} $(t ".${CUR_FILE}.index.option6")"

    # 打印配置选项部分
    echo -e "------------------ $(t ".${CUR_FILE}.index.configuration") ------------------"
    echo -e "${GREEN}7.${NC} $(t ".${CUR_FILE}.index.option7")"
    echo -e "${GREEN}8.${NC} $(t ".${CUR_FILE}.index.option8")"
    echo -e "${GREEN}9.${NC} $(t ".${CUR_FILE}.index.option9")"

    # 打印退出选项
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.index.option0")"
}

# =============================================================================
# 函数名称: menu_xray
# 功能描述: 显示 Xray 版本选择菜单。
# 参数: 无 (直接使用全局变量 I18N)
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function menu_xray() {
    # 打印 Xray 版本菜单标题
    echo -e "------------------ $(t ".${CUR_FILE}.xray_version.title") ------------------"
    # 打印选项 1
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.xray_version.option1")"
    # 打印选项 2 (默认)
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.xray_version.option2")(${GREEN}$(t ".${CUR_FILE}.status.default")${NC})"
    # 打印选项 3
    echo -e "${GREEN}3.${NC} $(t ".${CUR_FILE}.xray_version.option3")"

    # 打印分隔线
    echo -e "------------------------------------------------------"
    # 打印选项 1 的说明信息
    echo -e "1. $(t ".${CUR_FILE}.xray_version.info1")"
    # 打印选项 2 的说明信息
    echo -e "2. $(t ".${CUR_FILE}.xray_version.info2")"
    # 打印选项 3 的说明信息
    echo -e "3. $(t ".${CUR_FILE}.xray_version.info3")"
    # 打印分隔线
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.xray_version.option0")"
}

# =============================================================================
# 函数名称: menu_xray_config
# 功能描述: 显示 Xray 协议配置菜单。
# 参数: 无 (直接使用全局变量 I18N)
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function menu_xray_config() {
    echo -e "------------------ $(t ".${CUR_FILE}.protocol_config.title") ------------------"
    echo -e "$(t ".${CUR_FILE}.protocol_config.group_reality")"
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.protocol_config.option1") (${GREEN}$(t ".${CUR_FILE}.status.default")${NC})"
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.protocol_config.option2")"
    echo -e "${GREEN}3.${NC} $(t ".${CUR_FILE}.protocol_config.option3")"
    echo -e "${GREEN}4.${NC} $(t ".${CUR_FILE}.protocol_config.option4")"

    echo -e "$(t ".${CUR_FILE}.protocol_config.group_standalone")"
    echo -e "${GREEN}5.${NC} $(t ".${CUR_FILE}.protocol_config.option5")"
    echo -e "${GREEN}6.${NC} $(t ".${CUR_FILE}.protocol_config.option6")"
    echo -e "${GREEN}7.${NC} $(t ".${CUR_FILE}.protocol_config.option7")"

    echo -e "$(t ".${CUR_FILE}.protocol_config.group_web")"
    echo -e "${GREEN}8.${NC} $(t ".${CUR_FILE}.protocol_config.option8")"
    echo -e "${GREEN}9.${NC} $(t ".${CUR_FILE}.protocol_config.option9")"

    echo -e "$(t ".${CUR_FILE}.protocol_config.group_advanced")"
    echo -e "${GREEN}10.${NC} $(t ".${CUR_FILE}.protocol_config.option10")"

    echo -e "------------------------------------------------------"
    echo -e "$(t ".${CUR_FILE}.protocol_config.note_hy2")"
    echo -e "$(t ".${CUR_FILE}.protocol_config.note_web")"
    echo -e "$(t ".${CUR_FILE}.protocol_config.note_multi")"
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.protocol_config.option0")"
}

# =============================================================================
# 函数名称: menu_web_config
# 功能描述: 显示 Web 服务器配置菜单。
# 参数: 无 (直接使用全局变量 I18N)
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function menu_web_config() {
    # 打印 Web 配置菜单标题
    echo -e "------------------ $(t ".${CUR_FILE}.web_config.title") ------------------"
    # 打印选项 1 (默认)
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.web_config.option1")(${GREEN}$(t ".${CUR_FILE}.status.default")${NC})"
    # 打印选项 2
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.web_config.option2")"
    # 打印选项 3
    echo -e "${GREEN}3.${NC} $(t ".${CUR_FILE}.web_config.option3")"

    # 打印分隔线
    echo -e "------------------------------------------------------"
    # 打印选项 2 的说明信息
    echo -e "2. $(t ".${CUR_FILE}.web_config.info1")"
    # 打印选项 3 的说明信息
    echo -e "3. $(t ".${CUR_FILE}.web_config.info2")"
    # 打印分隔线
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.web_config.option0")"
}

function menu_cdn_backend() {
    echo -e "------------------ $(t ".${CUR_FILE}.cdn_backend.title") ------------------"
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.cdn_backend.option1")(${GREEN}$(t ".${CUR_FILE}.status.default")${NC})"
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.cdn_backend.option2")"
    echo -e "------------------------------------------------------"
    echo -e "1. $(t ".${CUR_FILE}.cdn_backend.info1")"
    echo -e "2. $(t ".${CUR_FILE}.cdn_backend.info2")"
    echo -e "   $(t ".${CUR_FILE}.cdn_backend.warning")"
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.cdn_backend.option0")"
}

function _cron_status_tag() {
    local raw_path="$1"
    local escaped_path="${raw_path}"
    local cron_path=''
    local current_crontab=''

    if [[ "${escaped_path}" =~ [[:space:]\'\"\\\&\|\;\<\>\(\)\$\`\*?\[\]#~=%] ]]; then
        printf -v escaped_path '%q' "${raw_path}"
    fi
    cron_path="${escaped_path//%/\\%}"
    if cmd_exists crontab; then
        current_crontab="$(LC_ALL=C crontab -l 2>/dev/null || true)"
    fi
    local active=0 line
    while IFS= read -r line; do
        if [[ "${raw_path}" == */service/nginx.sh ]]; then
            is_managed_nginx_cron_line "${line}" "${raw_path}" || continue
        elif [[ "${line}" != *"${raw_path}"* && "${line}" != *"${escaped_path}"* &&
            "${line}" != *"${cron_path}"* ]]; then
            continue
        fi
        active=1
        break
    done <<<"${current_crontab}"
    if [[ "${active}" == 1 ]]; then
        printf '[%s%s%s]\n' "${GREEN}" "$(t ".${CUR_FILE}.status.enabled")" "${NC}"
    else
        printf '[%s%s%s]\n' "${RED}" "$(t ".${CUR_FILE}.status.disabled")" "${NC}"
    fi
}

function _config_menu_action_option_key() {
    case "$1" in
    reconfigure) echo 'option1' ;;
    routing) echo 'option2' ;;
    web_mode) echo 'option3' ;;
    change_port) echo 'option4' ;;
    geodata_cron) echo 'option5' ;;
    language) echo 'option6' ;;
    reverse) echo 'option7' ;;
    lan) echo 'option8' ;;
    esac
}

function _config_menu_action_info_key() {
    case "$1" in
    reconfigure) echo 'info1' ;;
    routing) echo 'info2' ;;
    web_mode) echo 'info3' ;;
    change_port) echo 'info4' ;;
    geodata_cron) echo 'info5' ;;
    reverse) echo 'info6' ;;
    lan) echo 'info7' ;;
    *) echo '' ;;
    esac
}

# =============================================================================
# 函数名称: menu_config
# 功能描述: 显示配置管理菜单。使用 config_menu_items 单源定义，确保选项编号与
#           说明区编号始终连续对齐，避免跳号与不支持项暴露。
# 参数: 无 (直接使用全局变量 I18N)
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function menu_config() {
    local config_tag='' has_xdns='0' action='' option_key='' info_key='' label='' idx=1 i=0
    local -a items=()

    config_tag="$(jq -r '.xray.tag // ""' "${SCRIPT_CONFIG_PATH}")"
    if jq -e '.xray.xdns != null' "${SCRIPT_CONFIG_PATH}" >/dev/null 2>&1; then
        has_xdns='1'
    fi

    echo -e "------------------ $(t ".${CUR_FILE}.config_management.title") ------------------"
    while IFS= read -r action; do
        [[ -n "${action}" ]] || continue
        items+=("${action}")
        option_key="$(_config_menu_action_option_key "${action}")"
        label="$(t ".${CUR_FILE}.config_management.${option_key}")"
        if [[ "${action}" == 'geodata_cron' ]]; then
            label="${label} $(_cron_status_tag "${PROJECT_ROOT}/tool/geodata.sh")"
        fi
        echo -e "${GREEN}${idx}.${NC} ${label}"
        idx=$((idx + 1))
    done < <(config_menu_items "${config_tag}" "${has_xdns}")

    echo -e "------------------------------------------------------"
    for ((i = 0; i < ${#items[@]}; i++)); do
        info_key="$(_config_menu_action_info_key "${items[i]}")"
        [[ -n "${info_key}" ]] || continue
        echo -e "$((i + 1)). $(t ".${CUR_FILE}.config_management.${info_key}")"
    done
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.back")"
}

# =============================================================================
# 函数名称: menu_route
# 功能描述: 显示路由规则管理菜单。
# 参数: 无 (直接使用全局变量 I18N)
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function menu_route() {
    local warp_badge=''
    warp_badge="[$(warp_status_text)]"

    # 打印路由管理菜单标题
    echo -e "------------------ $(t ".${CUR_FILE}.route_management.title") ------------------"
    # 打印选项 1
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.route_management.option1") ${warp_badge}"
    # 打印选项 2
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.route_management.option2")"
    # 打印选项 3
    echo -e "${GREEN}3.${NC} $(t ".${CUR_FILE}.route_management.option3")"
    # 打印选项 4
    echo -e "${GREEN}4.${NC} $(t ".${CUR_FILE}.route_management.option4")"
    # 打印选项 5
    echo -e "${GREEN}5.${NC} $(t ".${CUR_FILE}.route_management.option5")"
    # 打印选项 6
    echo -e "${GREEN}6.${NC} $(t ".${CUR_FILE}.route_management.option6")"

    echo -e "${GREEN}7.${NC} $(t ".${CUR_FILE}.route_management.option7")"
    echo -e "${GREEN}8.${NC} $(t ".${CUR_FILE}.route_management.option8")"

    # 打印分隔线
    echo -e "------------------------------------------------------"
    # 打印选项 1 的说明信息
    echo -e "1.1. $(t ".${CUR_FILE}.route_management.info1")"
    echo -e "1.2. $(t ".${CUR_FILE}.route_management.info2")"
    echo -e "1.3. $(t ".${CUR_FILE}.route_management.info3")"
    # 打印选项 2 的说明信息
    echo -e "2. $(t ".${CUR_FILE}.route_management.info4")"
    # 打印选项 3 的说明信息
    echo -e "3. $(t ".${CUR_FILE}.route_management.info5")"
    # 打印选项 4 的说明信息
    echo -e "4. $(t ".${CUR_FILE}.route_management.info6")"
    # 打印选项 5 的说明信息
    echo -e "5. $(t ".${CUR_FILE}.route_management.info7")"
    # 打印选项 6 的说明信息
    echo -e "6. $(t ".${CUR_FILE}.route_management.info8")"
    echo -e "7. $(t ".${CUR_FILE}.route_management.info9")"
    echo -e "8. $(t ".${CUR_FILE}.route_management.info10")"
    # 打印分隔线
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.back")"
}

# =============================================================================
# 函数名称: menu_sni_config
# 功能描述: 显示 SNI 配置菜单。
# 参数: 无 (直接使用全局变量 I18N)
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function menu_sni_config() {
    local nginx_cron_badge=''
    nginx_cron_badge="$(_cron_status_tag "${PROJECT_ROOT}/service/nginx.sh")"

    # 打印 SNI 配置菜单标题
    echo -e "------------------ $(t ".${CUR_FILE}.sni_config.title") ------------------"
    # 打印选项 1
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.sni_config.option1")"
    # 打印选项 2
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.sni_config.option2")"
    # 打印选项 3
    echo -e "${GREEN}3.${NC} $(t ".${CUR_FILE}.sni_config.option3")"
    # 打印选项 4
    echo -e "${GREEN}4.${NC} $(t ".${CUR_FILE}.sni_config.option4")"
    # 打印选项 5
    echo -e "${GREEN}5.${NC} $(t ".${CUR_FILE}.sni_config.option5") ${nginx_cron_badge}"
    # 打印选项 6
    echo -e "${GREEN}6.${NC} $(t ".${CUR_FILE}.sni_config.option6")"
    # 打印选项 7
    echo -e "${GREEN}7.${NC} $(t ".${CUR_FILE}.sni_config.option7")"

    # 打印分隔线
    echo -e "------------------------------------------------------"
    # 打印选项 1 的说明信息
    echo -e "1. $(t ".${CUR_FILE}.sni_config.info1")"
    # 打印选项 2 的说明信息
    echo -e "2. $(t ".${CUR_FILE}.sni_config.info2")"
    # 打印分隔线
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.back")"
}

function menu_cdn_config() {
    local nginx_cron_badge='' option='' label=''
    nginx_cron_badge="$(_cron_status_tag "${PROJECT_ROOT}/service/nginx.sh")"

    echo -e "------------------ $(t ".${CUR_FILE}.cdn_config.title") ------------------"
    for option in 1 2 3 4 5 6 7; do
        label="$(t ".${CUR_FILE}.cdn_config.option${option}")"
        if [[ "${option}" == '5' ]]; then
            label="${label} ${nginx_cron_badge}"
        fi
        echo -e "${GREEN}${option}.${NC} ${label}"
    done
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.back")"
}

function menu_cdn_direct_config() {
    echo -e "------------------ $(t ".${CUR_FILE}.cdn_direct_config.title") ------------------"
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.cdn_direct_config.option1")"
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.cdn_direct_config.option2")"
    echo -e "${GREEN}3.${NC} $(t ".${CUR_FILE}.cdn_direct_config.option3")"
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.back")"
}

# =============================================================================
# 函数名称: menu_reverse
# 功能描述: 显示反向代理配置菜单。
# 参数: 无 (直接使用全局变量 I18N)
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function menu_reverse() {
    # 打印反向代理菜单标题
    echo -e "------------------ $(t ".${CUR_FILE}.reverse.title") ------------------"
    # 打印选项 1
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.reverse.option1")"
    # 打印选项 2
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.reverse.option2")"
    # 打印选项 3
    echo -e "${GREEN}3.${NC} $(t ".${CUR_FILE}.reverse.option3")"

    # 打印分隔线
    echo -e "------------------------------------------------------"
    # 打印选项 1 的说明信息
    echo -e "1. $(t ".${CUR_FILE}.reverse.info1")"
    # 打印选项 2 的说明信息
    echo -e "2. $(t ".${CUR_FILE}.reverse.info2")"
    # 打印选项 3 的说明信息
    echo -e "3. $(t ".${CUR_FILE}.reverse.info3")"
    # 打印分隔线
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.back")"
}

function menu_lan() {
    echo -e "------------------ $(t ".${CUR_FILE}.lan.title") ------------------"
    echo -e "${GREEN}1.${NC} $(t ".${CUR_FILE}.lan.option1")"
    echo -e "${GREEN}2.${NC} $(t ".${CUR_FILE}.lan.option2")"
    echo -e "${GREEN}3.${NC} $(t ".${CUR_FILE}.lan.option3")"
    echo -e "${GREEN}4.${NC} $(t ".${CUR_FILE}.lan.option4")"
    echo -e "${GREEN}5.${NC} $(t ".${CUR_FILE}.lan.option5")"
    echo -e "${GREEN}6.${NC} $(t ".${CUR_FILE}.lan.option6")"
    echo -e "------------------------------------------------------"
    echo -e "$(t ".${CUR_FILE}.lan.info")"
    echo -e "------------------------------------------------------"
    echo -e "${RED}0.${NC} $(t ".${CUR_FILE}.back")"
}

# =============================================================================
# 函数名称: print_banner
# 功能描述: 随机打印一个 ASCII 艺术风格的 Banner。
# 参数: 无
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function print_banner() {
    # 生成一个 0 或 1 的随机数
    case $(($(bash "${GENERATE_PATH}" '--random' 1 100) % 2)) in
    # 如果是 0，打印第一个 Banner (解码后)
    0)
        echo "IBtbMDsxOzM1Ozk1bV8bWzA7MTszMTs5MW1fG1swbSAgIBtbMDsxOzMyOzkybV9fG1swbSAgG1swOzE7MzQ7OTRtXxtbMG0gICAgG1swOzE7MzE7OTFtXxtbMG0gICAbWzA7MTszMjs5Mm1fG1swOzE7MzY7OTZtX18bWzA7MTszNDs5NG1fXxtbMDsxOzM1Ozk1bV9fG1swbSAgIBtbMDsxOzMzOzkzbV8bWzA7MTszMjs5Mm1fXxtbMDsxOzM2Ozk2bV9fG1swOzE7MzQ7OTRtX18bWzBtICAgG1swOzE7MzE7OTFtXxtbMDsxOzMzOzkzbV9fG1swOzE7MzI7OTJtX18bWzBtICAKIBtbMDsxOzMxOzkxbVwbWzBtIBtbMDsxOzMzOzkzbVwbWzBtIBtbMDsxOzMyOzkybS8bWzBtIBtbMDsxOzM2Ozk2bS8bWzBtIBtbMDsxOzM0Ozk0bXwbWzBtIBtbMDsxOzM1Ozk1bXwbWzBtICAbWzA7MTszMzs5M218G1swbSAbWzA7MTszMjs5Mm18G1swbSAbWzA7MTszNjs5Nm18XxtbMDsxOzM0Ozk0bV8bWzBtICAgG1swOzE7MzE7OTFtX18bWzA7MTszMzs5M218G1swbSAbWzA7MTszMjs5Mm18XxtbMDsxOzM2Ozk2bV8bWzBtICAgG1swOzE7MzU7OTVtX18bWzA7MTszMTs5MW18G1swbSAbWzA7MTszMzs5M218G1swbSAgG1swOzE7MzI7OTJtXxtbMDsxOzM2Ozk2bV8bWzBtIBtbMDsxOzM0Ozk0bVwbWzBtIAogIBtbMDsxOzMyOzkybVwbWzBtIBtbMDsxOzM2Ozk2bVYbWzBtIBtbMDsxOzM0Ozk0bS8bWzBtICAbWzA7MTszNTs5NW18G1swbSAbWzA7MTszMTs5MW18G1swOzE7MzM7OTNtX18bWzA7MTszMjs5Mm18G1swbSAbWzA7MTszNjs5Nm18G1swbSAgICAbWzA7MTszNTs5NW18G1swbSAbWzA7MTszMTs5MW18G1swbSAgICAgICAbWzA7MTszNDs5NG18G1swbSAbWzA7MTszNTs5NW18G1swbSAgICAbWzA7MTszMjs5Mm18G1swbSAbWzA7MTszNjs5Nm18XxtbMDsxOzM0Ozk0bV8pG1swbSAbWzA7MTszNTs5NW18G1swbQogICAbWzA7MTszNjs5Nm0+G1swbSAbWzA7MTszNDs5NG08G1swbSAgIBtbMDsxOzMxOzkxbXwbWzBtICAbWzA7MTszMjs5Mm1fXxtbMG0gIBtbMDsxOzM0Ozk0bXwbWzBtICAgIBtbMDsxOzMxOzkxbXwbWzBtIBtbMDsxOzMzOzkzbXwbWzBtICAgICAgIBtbMDsxOzM1Ozk1bXwbWzBtIBtbMDsxOzMxOzkxbXwbWzBtICAgIBtbMDsxOzM2Ozk2bXwbWzBtICAbWzA7MTszNDs5NG1fG1swOzE7MzU7OTVtX18bWzA7MTszMTs5MW0vG1swbSAKICAbWzA7MTszNDs5NG0vG1swbSAbWzA7MTszNTs5NW0uG1swbSAbWzA7MTszMTs5MW1cG1swbSAgG1swOzE7MzM7OTNtfBtbMG0gG1swOzE7MzI7OTJtfBtbMG0gIBtbMDsxOzM0Ozk0bXwbWzBtIBtbMDsxOzM1Ozk1bXwbWzBtICAgIBtbMDsxOzMzOzkzbXwbWzBtIBtbMDsxOzMyOzkybXwbWzBtICAgICAgIBtbMDsxOzMxOzkxbXwbWzBtIBtbMDsxOzMzOzkzbXwbWzBtICAgIBtbMDsxOzM0Ozk0bXwbWzBtIBtbMDsxOzM1Ozk1bXwbWzBtICAgICAKIBtbMDsxOzM0Ozk0bS8bWzA7MTszNTs5NW1fLxtbMG0gG1swOzE7MzE7OTFtXBtbMDsxOzMzOzkzbV9cG1swbSAbWzA7MTszMjs5Mm18G1swOzE7MzY7OTZtX3wbWzBtICAbWzA7MTszNTs5NW18XxtbMDsxOzMxOzkxbXwbWzBtICAgIBtbMDsxOzMyOzkybXwbWzA7MTszNjs5Nm1ffBtbMG0gICAgICAgG1swOzE7MzM7OTNtfBtbMDsxOzMyOzkybV98G1swbSAgICAbWzA7MTszNTs5NW18XxtbMDsxOzMxOzkxbXwbWzBtICAgICAKCkNvcHlyaWdodCAoQykgenhjdm9zIHwgaHR0cHM6Ly9naXRodWIuY29tL3p4Y3Zvcy9YcmF5LXNjcmlwdAoK" | base64 --decode
        ;;
    # 如果是 1，打印第二个 Banner (解码后)
    1)
        echo "IBtbMDsxOzM0Ozk0bV9fG1swbSAgIBtbMDsxOzM0Ozk0bV9fG1swbSAgG1swOzE7MzQ7OTRtXxtbMG0gICAgG1swOzE7MzQ7OTRtXxtbMG0gICAbWzA7MzRtX19fX19fXxtbMG0gICAbWzA7MzRtX19fG1swOzM3bV9fX18bWzBtICAgG1swOzM3bV9fX19fG1swbSAgCiAbWzA7MTszNDs5NG1cG1swbSAbWzA7MTszNDs5NG1cG1swbSAbWzA7MTszNDs5NG0vG1swbSAbWzA7MTszNDs5NG0vG1swbSAbWzA7MzRtfBtbMG0gG1swOzM0bXwbWzBtICAbWzA7MzRtfBtbMG0gG1swOzM0bXwbWzBtIBtbMDszNG18X18bWzBtICAgG1swOzM3bV9ffBtbMG0gG1swOzM3bXxfXxtbMG0gICAbWzA7MzdtX198G1swbSAbWzA7MzdtfBtbMG0gIBtbMDsxOzMwOzkwbV9fG1swbSAbWzA7MTszMDs5MG1cG1swbSAKICAbWzA7MzRtXBtbMG0gG1swOzM0bVYbWzBtIBtbMDszNG0vG1swbSAgG1swOzM0bXwbWzBtIBtbMDszNG18X198G1swbSAbWzA7MzdtfBtbMG0gICAgG1swOzM3bXwbWzBtIBtbMDszN218G1swbSAgICAgICAbWzA7MzdtfBtbMG0gG1swOzE7MzA7OTBtfBtbMG0gICAgG1swOzE7MzA7OTBtfBtbMG0gG1swOzE7MzA7OTBtfF9fKRtbMG0gG1swOzE7MzA7OTBtfBtbMG0KICAgG1swOzM0bT4bWzBtIBtbMDszNG08G1swbSAgIBtbMDszN218G1swbSAgG1swOzM3bV9fG1swbSAgG1swOzM3bXwbWzBtICAgIBtbMDszN218G1swbSAbWzA7MzdtfBtbMG0gICAgICAgG1swOzE7MzA7OTBtfBtbMG0gG1swOzE7MzA7OTBtfBtbMG0gICAgG1swOzE7MzA7OTBtfBtbMG0gIBtbMDsxOzM0Ozk0bV9fXy8bWzBtIAogIBtbMDszN20vG1swbSAbWzA7MzdtLhtbMG0gG1swOzM3bVwbWzBtICAbWzA7MzdtfBtbMG0gG1swOzM3bXwbWzBtICAbWzA7MzdtfBtbMG0gG1swOzE7MzA7OTBtfBtbMG0gICAgG1swOzE7MzA7OTBtfBtbMG0gG1swOzE7MzA7OTBtfBtbMG0gICAgICAgG1swOzE7MzA7OTBtfBtbMG0gG1swOzE7MzQ7OTRtfBtbMG0gICAgG1swOzE7MzQ7OTRtfBtbMG0gG1swOzE7MzQ7OTRtfBtbMG0gICAgIAogG1swOzM3bS9fLxtbMG0gG1swOzM3bVxfXBtbMG0gG1swOzE7MzA7OTBtfF98G1swbSAgG1swOzE7MzA7OTBtfF98G1swbSAgICAbWzA7MTszMDs5MG18X3wbWzBtICAgICAgIBtbMDsxOzM0Ozk0bXxffBtbMG0gICAgG1swOzE7MzQ7OTRtfF8bWzA7MzRtfBtbMG0gICAgIAoKQ29weXJpZ2h0IChDKSB6eGN2b3MgfCBodHRwczovL2dpdGh1Yi5jb20venhjdm9zL1hyYXktc2NyaXB0Cgo=" | base64 --decode
        ;;
    esac
}

# =============================================================================
# 函数名称: warp_status_text
# 功能描述: 结合 config.json 的开关位与 WARP 容器的真实状态，生成状态栏文案。
#           1. 开关为 1 且容器已连接 → 绿色「已启用」；
#           2. 开关为 1 但容器缺失/停止/未连接/Docker 不可用 → 黄色「已启用（容器异常）」；
#           3. 开关为 0 但检测到仍在运行的容器 → 黄色「未启动（检测到遗留容器）」；
#           4. 其余 → 红色「未启动」。
#           探测通过 service/docker.sh --warp-status 完成，有 timeout 时限，失败不阻塞菜单。
# 参数: 无 (读取全局变量 SCRIPT_CONFIG_PATH)
# 返回值: 无 (echo 带颜色的状态文本)
# =============================================================================
function warp_status_text() {
    local config_warp='0' container_state='' probe_prefix=''

    config_warp="$(jq -r '(.xray.warp // 0) | tonumber? // 0' "${SCRIPT_CONFIG_PATH}" 2>/dev/null || echo 0)"
    [[ "${config_warp}" =~ ^[0-9]+$ ]] || config_warp=0
    if cmd_exists docker; then
        cmd_exists timeout && probe_prefix='timeout 8'
        container_state="$(${probe_prefix} bash "${PROJECT_ROOT}/service/docker.sh" --warp-status 2>/dev/null | head -n 1)" || container_state=''
    fi

    if [[ "${config_warp}" -eq 1 ]]; then
        case "${container_state}" in
        enabled) printf '%s%s%s\n' "${GREEN}" "$(t ".${CUR_FILE}.status.enabled")" "${NC}" ;;
        *) printf '%s%s%s\n' "${YELLOW}" "$(t ".${CUR_FILE}.status.warp_abnormal")" "${NC}" ;;
        esac
    else
        case "${container_state}" in
        enabled) printf '%s%s%s\n' "${YELLOW}" "$(t ".${CUR_FILE}.status.warp_orphan")" "${NC}" ;;
        *) printf '%s%s%s\n' "${RED}" "$(t ".${CUR_FILE}.status.disabled")" "${NC}" ;;
        esac
    fi
}

# =============================================================================
# 函数名称: print_status
# 功能描述: 打印当前脚本配置的状态信息，包括 Xray 版本、配置标签和 WARP 状态。
# 参数: 无 (直接使用全局变量 SCRIPT_CONFIG_PATH 和 I18N)
# 返回值: 无 (直接打印到标准错误输出 >&2)
# =============================================================================
function print_status() {
    # 读取脚本配置文件的完整 JSON 内容
    local SCRIPT_CONFIG
    SCRIPT_CONFIG="$(jq '.' "${SCRIPT_CONFIG_PATH}")"

    # 从配置中提取 Xray 版本、配置标签和各子系统状态
    local XRAY_VERSION CONFIG_TAG WARP_STATUS_TEXT='' RELAY_STATUS_TEXT=''
    local REVERSE_STATUS LAN_STATUS
    local xray_state='' config_detail='' cdn_backend='' xray_port='' node_count=''
    local relay_mode='' relay_active_id='' relay_active_name='' relay_domain_count=''
    local reverse_port='' lan_port='' lan_sites=''

    XRAY_VERSION="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.version // ""')"
    CONFIG_TAG="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.tag // ""')"
    REVERSE_STATUS="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.reverse // 0) | tonumber? // 0')"
    LAN_STATUS="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.enabled // 0) | tonumber? // 0')"

    # 从 i18n 数据中读取状态描述文本
    local not_installed not_configured enabled disabled
    not_installed="$(t ".${CUR_FILE}.status.not_installed")"
    not_configured="$(t ".${CUR_FILE}.status.not_configured")"
    enabled="$(t ".${CUR_FILE}.status.enabled")"
    disabled="$(t ".${CUR_FILE}.status.disabled")"

    # Xray 版本 + systemd 实时运行状态
    if [[ -n "${XRAY_VERSION}" ]]; then
        if cmd_exists systemctl; then
            if systemctl is-active --quiet xray 2>/dev/null; then
                xray_state=" (${GREEN}$(t ".${CUR_FILE}.status.running")${NC})"
            else
                xray_state=" (${RED}$(t ".${CUR_FILE}.status.stopped")${NC})"
            fi
        fi
        XRAY_VERSION="${GREEN}${XRAY_VERSION}${NC}${xray_state}"
    else
        XRAY_VERSION="${RED}${not_installed}${NC}"
    fi

    # 配置标签 + 关键模式/端口摘要
    if [[ -n "${CONFIG_TAG}" ]]; then
        case "${CONFIG_TAG,,}" in
        multi)
            node_count="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.nodes // []) | length')"
            config_detail=" (${node_count} $(t ".${CUR_FILE}.status.nodes_suffix"))"
            ;;
        cdn)
            cdn_backend="$(normalize_cdn_backend "$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.cdnBackend // ""')")"
            if [[ "${cdn_backend}" == 'xray' ]]; then
                config_detail=" (Xray Direct, :443)"
            else
                config_detail=" (Nginx)"
            fi
            ;;
        sni)
            config_detail=" (Nginx, :443)"
            ;;
        mkcp)
            if printf '%s\n' "${SCRIPT_CONFIG}" | jq -e '.xray.xdns != null' >/dev/null 2>&1; then
                config_detail=" (XDNS, UDP:53)"
            else
                xray_port="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.port // ""')"
                [[ -n "${xray_port}" ]] && config_detail=" (:${xray_port})"
            fi
            ;;
        *)
            xray_port="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.port // ""')"
            [[ -n "${xray_port}" ]] && config_detail=" (:${xray_port})"
            ;;
        esac
        CONFIG_TAG="${GREEN}${CONFIG_TAG}${NC}${config_detail}"
    else
        CONFIG_TAG="${RED}${not_configured}${NC}"
    fi

    # WARP 状态同时参考 config bit 与容器真实状态（见 warp_status_text），
    # 避免容器已停止/被删除时状态栏仍显示「已启用」。
    WARP_STATUS_TEXT="$(warp_status_text)"

    # 出站中转状态
    relay_mode="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.relay.mode // "off"')"
    relay_active_id="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.relay.active // ""')"
    relay_active_name="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r --arg id "${relay_active_id}" '
        (.xray.relay.nodes // []) | map(select(.id == $id)) | .[0].name // "" |
        gsub("[\u0000-\u001f\u007f]"; "?")
    ')"
    case "${relay_mode}" in
    all)
        RELAY_STATUS_TEXT="${GREEN}$(t ".${CUR_FILE}.status.relay_all")${NC}${relay_active_name:+ (${relay_active_name})}"
        ;;
    domains)
        relay_domain_count="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.relay.domains // []) | length')"
        RELAY_STATUS_TEXT="${GREEN}$(t ".${CUR_FILE}.status.relay_domains")${NC} (${relay_domain_count}${relay_active_name:+, ${relay_active_name}})"
        ;;
    *)
        RELAY_STATUS_TEXT="${RED}${disabled}${NC}"
        ;;
    esac

    # 反向代理状态
    if [[ "${REVERSE_STATUS}" -eq 1 ]]; then
        reverse_port="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.reversePort // ""')"
        REVERSE_STATUS="${GREEN}${enabled}${NC}${reverse_port:+ (:${reverse_port})}"
    else
        REVERSE_STATUS="${RED}${disabled}${NC}"
    fi

    # 异地组网状态
    if [[ "${LAN_STATUS}" -eq 1 ]]; then
        lan_port="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '.xray.lan.port // ""')"
        lan_sites="$(printf '%s\n' "${SCRIPT_CONFIG}" | jq -r '(.xray.lan.sites // []) | length')"
        LAN_STATUS="${GREEN}${enabled}${NC} (${lan_port:+:${lan_port}, }${lan_sites} $(t ".${CUR_FILE}.status.sites_suffix"))"
    else
        LAN_STATUS="${RED}${disabled}${NC}"
    fi

    # 打印状态信息
    echo -e "------------------------------------------------------"
    echo -e "Xray           : ${XRAY_VERSION}"
    echo -e "CONFIG         : ${CONFIG_TAG}"
    echo -e "WARP Proxy     : ${WARP_STATUS_TEXT}"
    echo -e "Outbound Relay : ${RELAY_STATUS_TEXT}"
    echo -e "Reverse Proxy  : ${REVERSE_STATUS}"
    echo -e "Virtual LAN    : ${LAN_STATUS}"
    echo -e "------------------------------------------------------"
    echo
}

# =============================================================================
# 函数名称: menu_option_max
# 功能描述: 返回各菜单允许的最大选项编号（0 = 取消/返回，不计入）。get_choose 用它做
#           范围校验：Bash 的退出状态只有 0～255，超范围数字直接 return 会回绕成
#           另一个合法选项（例如主菜单输入 259 会回绕成 3 = 卸载）。
# 参数:
#   $1: 菜单标志（与 menu.sh 的入口参数一致）
# 返回值: stdout 输出最大编号；未登记的菜单输出空串（调用方不做范围校验）
# =============================================================================
function menu_option_max() {
    case "$1" in
    --language) echo 2 ;;
    --index) echo 9 ;;
    --xray) echo 3 ;;
    --config) echo 10 ;;
    --web) echo 3 ;;
    --cdn-backend) echo 2 ;;
    --management)
        local config_tag='' has_xdns='0'
        if [[ -r "${SCRIPT_CONFIG_PATH}" ]]; then
            config_tag="$(jq -r '.xray.tag // ""' "${SCRIPT_CONFIG_PATH}" 2>/dev/null || true)"
            if jq -e '.xray.xdns != null' "${SCRIPT_CONFIG_PATH}" >/dev/null 2>&1; then
                has_xdns='1'
            fi
        fi
        config_menu_items "${config_tag}" "${has_xdns}" | wc -l | tr -d '[:space:]'
        ;;
    --route) echo 8 ;;
    --sni) echo 7 ;;
    --cdn-config) echo 7 ;;
    --cdn-direct-config) echo 3 ;;
    --reverse) echo 3 ;;
    --lan) echo 6 ;;
    *) echo '' ;;
    esac
}

# =============================================================================
# 函数名称: get_choose
# 功能描述: 提示用户输入选择，并对输入进行基本验证和处理。
# 参数:
#   $1: 用于区分是否是语言选择菜单的标志 (例如 '--language')
# 返回值: 用户输入的选择数字 (通过 return 返回；255 = 未收到输入)
# =============================================================================
function get_choose() {
    local i18n="$1" # 获取参数
    local choose='' # 用户输入
    local max_option=''

    max_option="$(menu_option_max "${i18n}")"

    while true; do
        # 根据参数决定提示信息
        if [[ "$i18n" == '--language' ]]; then
            printf "请选择你的语言 / Select language (默认/default: 1, 0=取消/Cancel): " >&2
        else
            # 从 i18n 数据中读取通用提示信息
            printf '%b[%s] %b %s: ' "${YELLOW}" "$(t '.title.tip')" "${NC}" "$(t ".${CUR_FILE}.choose")" >&2
        fi

        # 从标准输入读取用户输入。EOF 或超时都不得当作「用户选择了默认项」，
        # 否则非交互调用会静默执行默认操作（可能是写配置、装协议这类不可逆动作）。
        if ! read -r -t 300 choose; then
            printf "\n" >&2
            if [[ "$i18n" == '--language' ]]; then
                printf "No input received; no language selected.\n" >&2
            else
                printf "%s\n" "$(t ".${CUR_FILE}.aborted")" >&2
            fi
            return 255
        fi

        # 去除首尾空白，避免用户多输入一个空格被误判为非法选项
        choose="${choose#"${choose%%[![:space:]]*}"}"
        choose="${choose%"${choose##*[![:space:]]}"}"

        # 空输入仅采用当前菜单标注的默认项；显式输入 0 始终表示取消/返回。
        if [[ -z "${choose}" ]]; then
            case "${i18n}" in
            --language | --config | --web | --cdn-backend) return 1 ;;
            --xray) return 2 ;;
            *) return 0 ;;
            esac
        fi

        # 非纯数字提示重输，不再静默按 0 退出或误选默认项
        if [[ ! "${choose}" =~ ^[0-9]+$ ]]; then
            printf "\n" >&2
            if [[ "$i18n" == '--language' ]]; then
                printf "Invalid choice. Enter 1, 2, or 0.\n" >&2
            else
                printf "%s\n" "$(t ".${CUR_FILE}.invalid_choice")" >&2
            fi
            continue
        fi
        # 移除前导零 (例如 01 -> 1)；"0"/"00" 归一化为 0
        choose="${choose#"${choose%%[!0]*}"}"
        choose="${choose:-0}"

        # 先比位数再比数值：位数超出时不进算术比较，避免 20 位数字在 Bash 的
        # 64 位算术里回绕成一个「合法」的小数字（例如 ...617 变成 1）。
        if [[ -z "${max_option}" ]] ||
            { [[ "${#choose}" -le "${#max_option}" ]] && [[ "${choose}" -le "${max_option}" ]]; }; then
            return "${choose}"
        fi

        # 超出该菜单的选项范围：提示后重新提问，不把无效值交给调用方。
        printf "\n" >&2
        if [[ "$i18n" == '--language' ]]; then
            printf "Invalid choice. Enter 1, 2, or 0.\n" >&2
        else
            printf "%s\n" "$(t ".${CUR_FILE}.invalid_choice")" >&2
        fi
    done
}

# =============================================================================
# 函数名称: main
# 功能描述: 脚本的主入口函数。
#           1. 根据传入的第一个参数决定要执行的操作。
#           2. 如果是语言选择，则显示语言菜单；否则加载 i18n 并显示相应菜单。
#           3. 显示指定的菜单或信息。
#           4. 除非是 banner 或 status，否则提示用户输入选择。
# 参数:
#   $@: 所有命令行参数
# 返回值: 无 (协调调用其他函数完成整个流程)
# =============================================================================
function main() {
    # 检查第一个参数是否为 --language，如果是则显示语言菜单
    if [[ "$1" == "--language" ]]; then
        menu_language >&2
    else
        # 否则加载国际化数据
        load_i18n
    fi

    # 使用 case 语句根据第一个参数调用对应的菜单或信息显示函数
    case "$1" in
    --index)
        # Banner、状态和主菜单一次渲染：主界面只需要一个 menu.sh 进程。
        print_banner >&2
        print_status >&2
        menu_index >&2
        ;; # 显示主界面
    --xray) menu_xray >&2 ;;              # 显示 Xray 版本菜单
    --config) menu_xray_config >&2 ;;     # 显示协议配置菜单
    --web) menu_web_config >&2 ;;         # 显示 Web 配置菜单
    --cdn-backend) menu_cdn_backend >&2 ;; # 显示 CDN 回源后端菜单
    --management) menu_config >&2 ;;      # 显示配置管理菜单
    --route) menu_route >&2 ;;            # 显示路由管理菜单
    --sni) menu_sni_config >&2 ;;         # 显示 SNI 配置菜单
    --cdn-config) menu_cdn_config >&2 ;;  # 显示 CDN 配置菜单
    --cdn-direct-config) menu_cdn_direct_config >&2 ;; # 显示低资源 CDN 管理菜单
    --reverse) menu_reverse >&2 ;;         # 显示反向代理配置菜单
    --lan) menu_lan >&2 ;;                 # 显示异地组网菜单
    --banner) print_banner >&2 ;;         # 显示 Banner
    --status) print_status >&2 ;;         # 显示状态信息
    esac

    # 如果不是显示 banner 或状态信息，则提示用户输入选择
    if [[ "$1" != "--banner" && "$1" != "--status" ]]; then
        get_choose "$1"
    fi
}

# --- 脚本执行入口 ---
# 将脚本接收到的所有参数传递给 main 函数开始执行
main "$@"
