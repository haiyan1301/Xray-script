#!/usr/bin/env bash
# =============================================================================
# 注释: 通过 Qwen3-Coder 生成。
# 脚本名称: install.sh
# 脚本仓库: https://github.com/zxcvos/Xray-script
# 功能描述: Xray-script 项目的安装引导脚本。
#           负责检查和安装系统依赖、下载项目文件、处理命令行参数、
#           初始化配置、设置语言以及启动主菜单。
# 作者: zxcvos
# 时间: 2025-07-25
# 版本: 1.0.0
# 依赖: bash, curl, wget, git, jq, sed, awk, grep
# 配置:
#   - 从 GitHub 下载项目文件到指定目录
#   - ${SCRIPT_CONFIG_DIR}/config.json: 用于读取/设置语言和版本信息
# Xray 官方链接:
#   - Xray-core: https://github.com/XTLS/Xray-core
#   - REALITY: https://github.com/XTLS/REALITY
#   - XHTTP: https://github.com/XTLS/Xray-core/discussions/4113
# Xray 配置模板:
#   - Xray 配置示例: https://github.com/chika0801/Xray-examples
#   - 最优组合示例: https://github.com/lxhao61/integrated-examples
#   - xhttp 五合一配置: https://github.com/XTLS/Xray-core/discussions/4118
#
# Copyright (C) 2025 zxcvos
# =============================================================================

# set -Eeuxo pipefail

# --- 环境与常量设置 ---
PATH="/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:${HOME}/bin:/snap/bin:${PATH:-}"
export PATH

# 获取当前脚本的目录绝对路径和文件名
readonly CUR_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly CUR_FILE="$(basename "${BASH_SOURCE[0]}")"

# 定义配置文件和相关目录的路径
readonly SCRIPT_CONFIG_DIR="${HOME}/.xray-script"
readonly SCRIPT_CONFIG_PATH="${SCRIPT_CONFIG_DIR}/config.json"

# GitHub 仓库设置
readonly SCRIPT_REPO_OWNER="haiyan1301"
readonly SCRIPT_REPO_NAME="Xray-script"
readonly SCRIPT_VERSION="v2026.12.30"

# --- 引入公共库 ---
# install.sh 可能在项目下载之前运行，因此需要内联后备函数
if [[ -f "${CUR_DIR}/lib/common.sh" ]]; then
    source "${CUR_DIR}/lib/common.sh"
else
    # 内联最小公共函数集（项目尚未下载时使用）
    readonly GREEN='\033[32m'
    readonly YELLOW='\033[33m'
    readonly RED='\033[31m'
    readonly NC='\033[0m'
    # 与 lib/common.sh / lib/system.sh 保持一致；此处为项目尚未下载时的后备定义
    readonly MIN_UBUNTU=20
    readonly MIN_DEBIAN=10
    readonly MIN_CENTOS=7
    function cmd_exists() { command -v "$1" >/dev/null 2>&1; }
    function _os() {
        local os=""
        if [[ -f "/etc/debian_version" ]]; then
            if [[ -f "/etc/os-release" ]]; then
                os="$(source /etc/os-release 2>/dev/null && printf -- '%s' "${ID:-}")"
            fi
            printf -- "%s" "${os}" && return
        fi
        if [[ -f "/etc/redhat-release" ]]; then
            printf -- "centos" && return
        fi
    }
    function _os_full() {
        local pretty=''
        if [[ -f /etc/os-release ]]; then
            pretty="$(source /etc/os-release 2>/dev/null && printf -- '%s' "${PRETTY_NAME:-}")"
            if [[ -n "${pretty}" ]]; then
                printf -- '%s\n' "${pretty}"
                return
            fi
        fi
        if [[ -f /etc/redhat-release ]]; then
            head -n 1 /etc/redhat-release && return
        fi
        if [[ -f /etc/lsb-release ]]; then
            awk -F'[="]+' '/DESCRIPTION/{print $2}' /etc/lsb-release && return
        fi
    }
    function _os_ver() {
        local main_ver=''
        if [[ -f /etc/os-release ]]; then
            main_ver="$(source /etc/os-release 2>/dev/null && printf -- '%s' "${VERSION_ID:-}")"
            if [[ "${main_ver}" =~ ^([0-9]+) ]]; then
                printf -- "%s" "${BASH_REMATCH[1]}"
                return
            fi
        fi
        if [[ -f /etc/redhat-release ]]; then
            main_ver="$(grep -oE '[0-9]+(\.[0-9]+)?' /etc/redhat-release | head -n 1)"
            if [[ -n "${main_ver}" ]]; then
                printf -- "%s" "${main_ver%%.*}"
                return
            fi
        fi
        main_ver="$(_os_full | grep -oE '[0-9]+(\.[0-9]+)?' | head -n 1)"
        printf -- "%s" "${main_ver%%.*}"
    }
    function write_config() {
        local content="$1"
        local target="$2"
        local temp_file
        if [[ -z "${content}" ]] || ! printf '%s\n' "${content}" |
            jq -se 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1; then
            echo -e "${RED}[错误]${NC} 拒绝写入空内容到 $2" >&2
            return 1
        fi
        temp_file="$(mktemp "${target}.tmp.XXXXXX")" || return 1
        if ! printf '%s\n' "${content}" >"${temp_file}"; then
            rm -f -- "${temp_file}"
            return 1
        fi
        chmod 600 "${temp_file}" || {
            rm -f -- "${temp_file}"
            return 1
        }
        mv -f -- "${temp_file}" "${target}" || {
            rm -f -- "${temp_file}"
            return 1
        }
        sync
    }
    function backup_config() {
        [[ -f "$1" ]] && cp -f "$1" "$1.bak.$(date +%Y%m%d_%H%M%S)"
    }
fi

# --- 全局变量声明 ---
# 注意：这是 bootstrap 期的异构实现（脚本运行时项目文件可能尚未下载，
# 不能 source lib/i18n.sh），键名与 lib/i18n.sh 的 I18N 表刻意不同，
# 改动文案时两处需同步。
declare -A I18N_DATA=(
    ['error']='错误'
    ['root']='请使用 root 权限运行该脚本'
    ['supported']="不支持当前系统，请切换到 Ubuntu ${MIN_UBUNTU}+、Debian ${MIN_DEBIAN}+、CentOS ${MIN_CENTOS}+"
    ['ubuntu']="不支持当前版本，请切换到 Ubuntu ${MIN_UBUNTU}+ 重试"
    ['debian']="不支持当前版本，请切换到 Debian ${MIN_DEBIAN}+ 重试"
    ['centos']="不支持当前版本，请切换到 CentOS ${MIN_CENTOS}+ 重试"
    ['tip']='更新提示'
    ['new']='发现有新脚本, 是否更新'
    ['now']='是否更新 [Y/n] '
    ['promptly']='请及时更新脚本'
    ['completed']='更新完成'
    ['download']='正在下载'
    ['failed']='下载失败'
    ['downloaded']='文件已下载到'
    ['path_invalid']='安装目录必须是安全的绝对路径，且不能是系统根目录'
    ['path_fallback']='保存的安装目录无效，已回退到 /usr/local/xray-script'
    ['language_invalid']='语言只允许 zh、en 或 auto'
    ['no_input']='未收到语言选择输入，已中止安装；请用 --lang=zh 或 --lang=en 指定语言'
    ['option_invalid']='未知选项'
)
declare PROJECT_ROOT=''
declare I18N_DIR=''
declare CORE_DIR=''
declare SERVICE_DIR=''
declare CONFIG_DIR=''
declare TOOL_DIR=''
declare QUICK_INSTALL=''
declare SCRIPT_CONFIG=''
declare LANG_PARAM=''
# 本次调用的原始参数（数组，保留空格与特殊字符）；自更新重启时原样转交。
declare -a ORIGINAL_ARGS=()

declare SHOW_HELP=0
declare EFFECTIVE_LANG='zh'

# =============================================================================
# 函数名称: show_help
# 功能描述: 显示脚本帮助信息（遵循 --lang / 配置语言）。
# =============================================================================
function show_help() {
    if [[ "${EFFECTIVE_LANG}" == 'en' ]]; then
        cat <<EOF
Usage: bash $0 [options]

Options:
  --vision       Install Vision + REALITY
  --xhttp        Install XHTTP + REALITY
  --trojan       Install Trojan + XHTTP + REALITY
  --fallback     Install Vision fallback to XHTTP
  --hy2          Install Hysteria2
  --ss2022       Install Shadowsocks 2022
  --mkcp         Install encrypted mKCP (seed or XDNS)
  --xdns-json    Export configured XDNS client JSON only
  --cdn          Install standalone CDN mode
  --sni          Install combined SNI mode
  --multi        Install multi-node configuration
  --lan          Manage virtual LAN
  --lang=<code>  Set language (zh/en/auto)
  -d <path>      Custom install directory
  --help         Show this help message
  --version      Show version

Examples:
  bash $0                    # Launch interactive menu
  bash $0 --vision           # Install Vision
  bash $0 --hy2              # Install Hysteria2
  bash $0 --cdn              # Install standalone CDN mode
  bash $0 --multi            # Configure multiple nodes
  bash $0 --lan              # Manage virtual LAN
  bash $0 --lang=en          # Use English UI
  bash $0 -d /opt/xray       # Install into custom directory
EOF
    else
        cat <<EOF
用法: bash $0 [选项]

选项:
  --vision       安装 Vision + REALITY
  --xhttp        安装 XHTTP + REALITY
  --trojan       安装 Trojan + XHTTP + REALITY
  --fallback     安装 Vision 回落 XHTTP
  --hy2          安装 Hysteria2
  --ss2022       安装 Shadowsocks 2022
  --mkcp         安装加密 mKCP（seed 或 XDNS）
  --xdns-json    仅导出已配置的 XDNS 客户端 JSON
  --cdn          安装 CDN 独立模式
  --sni          安装 SNI 复合模式
  --multi        安装多节点组合配置
  --lan          管理异地组网
  --lang=<code>  设置语言 (zh/en/auto)
  -d <path>      自定义安装目录
  --help         显示此帮助信息
  --version      显示版本号

示例:
  bash $0                    # 启动交互式菜单
  bash $0 --vision           # 安装 Vision
  bash $0 --hy2              # 安装 Hysteria2
  bash $0 --cdn              # 安装纯 CDN 模式
  bash $0 --multi            # 生成多个节点
  bash $0 --lan              # 管理异地组网
  bash $0 --lang=en          # 使用英文界面
  bash $0 -d /opt/xray       # 安装到自定义目录
EOF
    fi
    exit 0
}

# =============================================================================
# 函数名称: parse_args
# 功能描述: 解析命令行参数。
# 参数:
#   $@: 所有命令行参数
# 返回值: 无 (直接修改全局变量 QUICK_INSTALL, PROJECT_ROOT, LANG_PARAM)
# =============================================================================
function parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --vision | --xhttp | --trojan | --fallback | --hy2 | --ss2022 | --mkcp | --cdn | --sni | --multi | --lan | --xdns-json)
            QUICK_INSTALL="$1"
            ;;
        --lang=*)
            case "${1#*=}" in
            zh | en | auto) LANG_PARAM="${1}" ;;
            *) _error "${I18N_DATA['language_invalid']}: ${1#*=}" ;;
            esac
            ;;
        -d)
            if [[ $# -lt 2 || -z "${2:-}" || "${2}" == -* ]]; then
                _error "${I18N_DATA['path_invalid']}"
            fi
            PROJECT_ROOT="$2"
            shift
            ;;
        --help)
            SHOW_HELP=1
            ;;
        --version)
            echo "Xray-script ${SCRIPT_VERSION}"
            exit 0
            ;;
        *)
            _error "${I18N_DATA['option_invalid']}: $1"
            ;;
        esac
        shift
    done
}

# =============================================================================
# 函数名称: load_i18n
# 功能描述: 加载国际化 (i18n) 数据。
# 参数: 无
# 返回值: 无 (直接修改全局变量 I18N_DATA)
# =============================================================================
function load_i18n() {
    local lang="${LANG_PARAM#*=}" # 从 LANG_PARAM 中提取语言代码

    # 如果存在脚本配置文件，则尝试从文件中获取语言代码
    if [[ -z "${lang}" && -f "${SCRIPT_CONFIG_PATH}" ]]; then
        # 尝试从脚本配置文件中获取语言代码
        lang="$(jq -r '.language // ""' "${SCRIPT_CONFIG_PATH}")"
    fi

    # 如果语言设置为 "auto"，则使用系统环境变量 LANG 的第一部分作为语言代码
    if [[ "$lang" == "auto" ]]; then
        lang="${LANG:-}"
        lang="${lang%%.*}"
        lang="${lang%%_*}"
        [[ "${lang,,}" == 'zh' ]] && lang='zh' || lang='en'
    fi
    [[ "${lang}" == 'en' ]] && EFFECTIVE_LANG='en' || EFFECTIVE_LANG='zh'

    # 如果语言设置为 "en"，则加载英文提示信息
    if [[ "$lang" == "en" ]]; then
        I18N_DATA=(
            ['error']='Error'
            ['root']='This script must be run as root'
            ['supported']="Not supported OS, please change to Ubuntu ${MIN_UBUNTU}+, Debian ${MIN_DEBIAN}+ or CentOS ${MIN_CENTOS}+ and try again."
            ['ubuntu']="Not supported OS, please change to Ubuntu ${MIN_UBUNTU}+ and try again."
            ['debian']="Not supported OS, please change to Debian ${MIN_DEBIAN}+ and try again."
            ['centos']="Not supported OS, please change to CentOS ${MIN_CENTOS}+ and try again."
            ['tip']='Update Notice'
            ['new']='A new version of the script is available. Do you want to update?'
            ['now']='Update now? [Y/n] '
            ['promptly']='Please update the script promptly.'
            ['completed']='Update completed'
            ['download']='Downloading'
            ['failed']='Download failed'
            ['downloaded']='The file has been downloaded to'
            ['path_invalid']='The install directory must be a safe absolute path and not a system root directory'
            ['path_fallback']='The saved install directory is invalid; using /usr/local/xray-script'
            ['language_invalid']='Language must be zh, en, or auto'
            ['no_input']='No language selection received; aborting. Pass --lang=zh or --lang=en to choose a language'
            ['option_invalid']='Unknown option'
        )
    fi
}

# =============================================================================
# 函数名称: _error
# 功能描述: 以红色打印错误信息并退出脚本。
# 参数:
#   $@: 错误消息内容
# 返回值: 无 (直接打印到标准错误输出 >&2，然后 exit 1)
# =============================================================================
function _error() {
    # 用红色打印错误标题（全部写 stderr，与注释所述一致）
    printf '%b[%s] %b' "${RED}" "${I18N_DATA['error']}" "${NC}" >&2
    # 打印传入的错误消息
    printf -- "%s" "$@" >&2
    # 打印换行符
    printf "\n" >&2
    # 退出脚本，错误码为 1
    exit 1
}

# =============================================================================
# 函数名称: check_os
# 功能描述: 检查操作系统是否受支持。
# 参数: 无
# 返回值: 无 (如果不支持则调用 _error 退出)
# =============================================================================
function check_os() {
    local os_name os_ver
    os_name="$(_os)"
    os_ver="$(_os_ver)"
    # 检查操作系统类型和版本（下限见 lib/common.sh 的 MIN_* 常量）
    case "${os_name}" in
    # CentOS 系列
    centos)
        # 检查版本号是否大于等于 MIN_CENTOS
        if [[ ! "${os_ver}" =~ ^[0-9]+$ ]] || ((os_ver < MIN_CENTOS)); then
            _error "${I18N_DATA['centos']}"
        fi
        ;;
    # Ubuntu 系列
    ubuntu)
        # 检查版本号是否大于等于 MIN_UBUNTU
        if [[ ! "${os_ver}" =~ ^[0-9]+$ ]] || ((os_ver < MIN_UBUNTU)); then
            _error "${I18N_DATA['ubuntu']}"
        fi
        ;;
    # Debian 系列
    debian)
        # Debian testing/sid 无数字 VERSION_ID，/etc/debian_version 形如 trixie/sid
        if [[ -z "${os_ver}" && -r /etc/debian_version ]] && grep -qi '/sid' /etc/debian_version; then
            return 0
        fi
        # 检查版本号是否大于等于 MIN_DEBIAN
        if [[ ! "${os_ver}" =~ ^[0-9]+$ ]] || ((os_ver < MIN_DEBIAN)); then
            _error "${I18N_DATA['debian']}"
        fi
        ;;
    # 其他不支持的操作系统
    *)
        _error "${I18N_DATA['supported']}"
        ;;
    esac
}

# =============================================================================
# 函数名称: check_dependencies
# 功能描述: 检查必要的依赖软件是否已安装。
# 参数: 无
# 返回值: 0-所有依赖都已安装 1-有依赖缺失 (由命令检查结果决定)
# =============================================================================
function check_dependencies() {
    # 定义基础必需的软件包列表
    local packages=("ca-certificates" "openssl" "curl" "wget" "git" "jq" "tzdata" "qrencode" "socat" "python3" "util-linux" "coreutils")
    local missing_packages=() # 声明数组存储缺失的包

    # 根据操作系统类型检查特定的软件包
    case "$(_os)" in
    centos)
        # 为 CentOS/RHEL 添加系统管理工具
        packages+=("crontabs" "iproute" "procps-ng" "bind-utils")
        # 遍历包列表，检查是否安装
        for pkg in "${packages[@]}"; do
            if ! rpm -q "$pkg" &>/dev/null; then
                missing_packages+=("$pkg") # 如果未安装，添加到缺失列表
            fi
        done
        ;;
    debian | ubuntu)
        # 为 Debian/Ubuntu 添加系统管理工具
        packages+=("cron" "bsdmainutils" "iproute2" "procps" "dnsutils")
        # 遍历包列表，检查是否安装
        for pkg in "${packages[@]}"; do
            if [[ "$pkg" == "dnsutils" ]]; then
                # Debian 12+ 将 dnsutils 重命名为 bind9-dnsutils
                if ! dpkg -s "dnsutils" &>/dev/null && ! dpkg -s "bind9-dnsutils" &>/dev/null; then
                    missing_packages+=("$pkg")
                fi
            elif ! dpkg -s "$pkg" &>/dev/null; then
                missing_packages+=("$pkg") # 如果未安装，添加到缺失列表
            fi
        done
        ;;
    esac

    # 如果缺失包列表为空，则返回 0 (成功)
    [[ ${#missing_packages[@]} -eq 0 ]]
}

# =============================================================================
# 函数名称: install_dependencies
# 功能描述: 根据操作系统类型安装必要的依赖包。
# 参数: 无
# 返回值: 无 (执行包管理器命令安装软件)
# =============================================================================
function install_dependencies() {
    # 定义基础必需的软件包列表
    local packages=("ca-certificates" "openssl" "curl" "wget" "git" "jq" "tzdata" "qrencode" "socat" "python3" "util-linux" "coreutils")

    # 根据操作系统类型添加特定的软件包并执行安装
    case "$(_os)" in
    centos)
        # 为 CentOS/RHEL 添加系统管理工具
        packages+=("crontabs" "iproute" "procps-ng" "bind-utils")
        # 检查是否使用 dnf 包管理器 (较新版本)
        if cmd_exists "dnf"; then
            # 刷新仓库元数据并安装依赖（避免 dnf update 触发全系统升级）
            dnf makecache || return 1
            dnf install -y epel-release dnf-plugins-core || return 1
            dnf makecache || return 1
            for pkg in "${packages[@]}"; do
                dnf install -y "${pkg}" || return 1
            done
        else
            # 使用 yum 包管理器 (较旧版本)
            yum makecache || return 1
            yum install -y epel-release yum-utils || return 1
            yum makecache || return 1
            for pkg in "${packages[@]}"; do
                yum install -y "${pkg}" || return 1
            done
        fi
        ;;
    ubuntu | debian)
        # 为 Debian/Ubuntu 添加系统管理工具
        packages+=("cron" "bsdmainutils" "iproute2" "procps" "dnsutils")
        # 更新包列表并安装软件包
        apt update -y || return 1
        for pkg in "${packages[@]}"; do
            DEBIAN_FRONTEND=noninteractive apt install -y "${pkg}" || return 1
        done
        ;;
    esac
}

# =============================================================================
# 函数名称: download_github_files
# 功能描述: 从 GitHub API 下载指定目录的文件。
# 参数:
#   $1: 本地目标目录
#   $2: GitHub API 项目 URL
# 返回值: 无 (执行文件下载和解压过程)
# =============================================================================
function download_github_files() (
    local target_dir="$1"     # 本地目标目录
    local github_api_url="$2" # GitHub API 项目 URL
    local archive

    archive="$(mktemp "${TMPDIR:-/tmp}/xray-script.XXXXXX.tar.gz")" || return 1
    trap 'rm -f -- "${archive}"' EXIT

    # 创建目标目录
    mkdir -p -- "${target_dir}" ||
        _error "${I18N_DATA['failed']}: ${target_dir}"
    # 切换到目标目录
    cd -- "${target_dir}" ||
        _error "${I18N_DATA['failed']}: ${target_dir}"

    # 打印开始下载的信息
    echo -e "${GREEN}[${I18N_DATA['download']}]${NC} ${github_api_url}"
    # 使用 curl 从 GitHub API 下载 tar.gz 格式的文件，并解压
    if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 300 \
        -o "${archive}" "${github_api_url}" ||
        ! tar -tzf "${archive}" >/dev/null ||
        ! tar -xzf "${archive}" --strip-components=1 --no-same-owner --no-same-permissions; then
        # 如果下载失败，则调用 _error 退出
        _error "${I18N_DATA['failed']}: ${github_api_url}"
    fi
)

# =============================================================================
# 函数名称: download_xray_script_files
# 功能描述: 下载 Xray-script 项目的全部文件。
# 参数:
#   $1: 本地目标根目录
# 返回值: 无 (调用 download_github_files 下载项目)
# =============================================================================
function download_xray_script_files() {
    local target_dir="$1" # 本地目标根目录
    # 定义 GitHub API 项目 URL（使用本仓库）
    local script_github_api="https://api.github.com/repos/${SCRIPT_REPO_OWNER}/${SCRIPT_REPO_NAME}/tarball/main"

    # 调用 download_github_files 下载项目
    download_github_files "${target_dir}" "${script_github_api}"
}

# Download defaults separately from persistent state. A failed/truncated response
# must never replace an existing configuration (including a recoverable backup).
function download_default_script_config() (
    local config_temp=''
    config_temp="$(mktemp "${SCRIPT_CONFIG_PATH}.download.XXXXXX")" || return 1
    trap 'rm -f -- "${config_temp}"' EXIT
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 60 \
        -o "${config_temp}" \
        "https://raw.githubusercontent.com/${SCRIPT_REPO_OWNER}/${SCRIPT_REPO_NAME}/main/config.json" || return 1
    jq -se 'length == 1 and (.[0] | type == "object" and
        (.xray | type == "object") and (.nginx | type == "object"))' \
        "${config_temp}" >/dev/null || return 1
    if [[ -e "${SCRIPT_CONFIG_PATH}" ]]; then
        backup_config "${SCRIPT_CONFIG_PATH}" || return 1
    fi
    chmod 600 "${config_temp}" || return 1
    mv -f -- "${config_temp}" "${SCRIPT_CONFIG_PATH}"
)

function valid_script_version() {
    [[ "$1" =~ ^v[0-9]{4}\.[0-9]{2}\.[0-9]{2}$ ]]
}

function script_version_is_newer() {
    local candidate="$1"
    local current="$2"
    local newest

    valid_script_version "${candidate}" || return 1
    valid_script_version "${current}" || return 1
    [[ "${candidate}" != "${current}" ]] || return 1

    newest="$(printf '%s\n%s\n' "${current#v}" "${candidate#v}" | sort -V | tail -n 1)"
    [[ "${newest}" == "${candidate#v}" ]]
}

function normalize_project_root() {
    local candidate="$1"
    local normalized=''

    [[ -n "${candidate}" && "${candidate}" == /* && "${candidate}" != *$'\n'* ]] || return 1
    normalized="$(realpath -m -- "${candidate}" 2>/dev/null)" || return 1

    case "${normalized}" in
    / | /bin | /boot | /dev | /etc | /home | /lib | /lib64 | /media | /mnt | /opt | /proc | /root | /run | /sbin | /srv | /sys | /tmp | /usr | /usr/local | /var)
        return 1
        ;;
    esac

    # 配置目录中保存着独立于项目代码的持久状态，不能被项目更新覆盖或删除。
    case "${SCRIPT_CONFIG_DIR}/" in
    "${normalized%/}/"*) return 1 ;;
    esac

    printf '%s\n' "${normalized}"
}

function choose_project_root() {
    local requested_path="$1"
    local saved_path="$2"
    local candidate=''

    if [[ -n "${requested_path}" ]]; then
        candidate="${requested_path}"
    elif [[ -n "${saved_path}" && "${saved_path}" != 'null' ]]; then
        candidate="${saved_path}"
    else
        candidate='/usr/local/xray-script'
    fi

    normalize_project_root "${candidate}"
}

function project_installation_complete() {
    local project_root="$1"
    local installed_version=''

    installed_version="$(jq -r '.version // ""' "${project_root}/config.json" 2>/dev/null || true)"
    validate_xray_script_archive "${project_root}" "${installed_version}"
}

function validate_xray_script_archive() {
    local archive_root="$1"
    local expected_version="$2"
    local relative_path=''
    local archive_version=''
    # 清单 = 运行依赖（脚本 + 模板 + 数据文件）。模板缺失只有在用户选中对应协议或
    # 功能时才暴露，因此必须在这里拦住；下面的 find 只能校验「已存在的文件」语法正确。
    local -a required_files=(
        'install.sh'
        'core/main.sh'
        'core/handler.sh'
        'core/generate.sh'
        'core/share.sh'
        'core/check.sh'
        'core/read.sh'
        'core/menu.sh'
        'core/lan.sh'
        'lib/common.sh'
        'lib/i18n.sh'
        'lib/log.sh'
        'lib/system.sh'
        'lib/firewall.sh'
        'lib/cert.sh'
        'lib/transaction.sh'
        'lib/nginx.sh'
        'lib/protocols.sh'
        'lib/mkcp.sh'
        'lib/xdns.py'
        'lib/reality-cert.py'
        'lib/relay.sh'
        'lib/relay-menu.sh'
        'lib/relay-probe.py'
        'lib/relay-links.py'
        'lib/runtime-guard.sh'
        'service/docker.sh'
        'service/nginx.sh'
        'service/ssl.sh'
        'tool/geodata.sh'
        'tool/traffic.sh'
        'config.json'
        'i18n/zh.json'
        'i18n/en.json'
        # Xray 协议模板（handler 按 CONFIG_TAG 取 ${SCRIPT_XRAY_DIR}/<tag>.json）
        'config/xray/Vision.json'
        'config/xray/XHTTP.json'
        'config/xray/Trojan.json'
        'config/xray/Fallback.json'
        'config/xray/hy2.json'
        'config/xray/mKCP.json'
        'config/xray/ss2022.json'
        'config/xray/CDN.json'
        'config/xray/SNI.json'
        # Nginx 模板（cp -af config/nginx/conf/. 整体部署）
        'config/nginx/conf/nginx.conf'
        'config/nginx/conf/conf.d/redirect.conf'
        'config/nginx/conf/conf.d/restrict.conf'
        'config/nginx/conf/modules-enabled/stream.conf'
        'config/nginx/conf/nginxconfig.io/general.conf'
        'config/nginx/conf/nginxconfig.io/grpc.conf'
        'config/nginx/conf/nginxconfig.io/limit.conf'
        'config/nginx/conf/nginxconfig.io/limit2.conf'
        'config/nginx/conf/nginxconfig.io/proxy.conf'
        'config/nginx/conf/nginxconfig.io/security.conf'
        'config/nginx/conf/nginxconfig.io/zerossl.conf'
        'config/nginx/conf/sites-available/cdn.example.com.conf'
        'config/nginx/conf/sites-available/domain.example.com.conf'
        'config/nginx/conf/web/cloudreve.conf'
        # 异地组网导出物（handler_lan_export 逐个 cp 给边缘节点）
        'config/lan/install-edge.sh'
        'config/lan/xray-lan-net.sh'
        'config/lan/xray-lan.service'
        'config/lan/README.txt'
        # 容器构建与编排文件
        'config/cloudflare-warp/Dockerfile'
        'config/cloudflare-warp/startup.sh'
        'config/cloudflare-warp/healthcheck.sh'
        'config/cloudreve/v3/docker-compose.yaml'
        'config/cloudreve/v4/docker-compose.yaml'
    )
    valid_script_version "${expected_version}" || return 1
    for relative_path in "${required_files[@]}"; do
        [[ -f "${archive_root}/${relative_path}" &&
            ! -L "${archive_root}/${relative_path}" &&
            -s "${archive_root}/${relative_path}" ]] || return 1
    done
    # Validate every shipped script and JSON file. The launcher invokes files
    # outside the small entry-point set above, so checking only a subset can
    # leave a broken partial update that passes installation validation.
    while IFS= read -r -d '' relative_path; do
        bash -n "${relative_path}" >/dev/null 2>&1 || return 1
    done < <(find "${archive_root}" -type f -name '*.sh' -print0)
    while IFS= read -r -d '' relative_path; do
        jq empty "${relative_path}" >/dev/null 2>&1 || return 1
    done < <(find "${archive_root}" -type f -name '*.json' -print0)

    # Parse production Python helpers without executing archive code or
    # creating bytecode. Test programs can require newer Python than runtime.
    for relative_path in 'lib/relay-links.py' 'lib/relay-probe.py' 'lib/xdns.py' 'lib/reality-cert.py'; do
        python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read(), filename=sys.argv[1])' \
            "${archive_root}/${relative_path}" >/dev/null 2>&1 || return 1
    done

    archive_version="$(jq -r '.version // ""' "${archive_root}/config.json" 2>/dev/null || true)"
    [[ "${archive_version}" == "${expected_version}" ]]
}

# Use the same lock as handler.sh, even when running as a standalone launcher.
# Call only from a subshell so the descriptor closes before entering the menu.
function lock_launcher_state() {
    local old_umask
    old_umask="$(umask)"
    umask 077
    exec {launcher_lock_fd}>"${SCRIPT_CONFIG_PATH}.operation.lock" || return 1
    umask "${old_umask}"
    flock -n "${launcher_lock_fd}"
}

function update_launcher_field() (
    local field="$1" value="$2" updated
    lock_launcher_state || return 1
    updated="$(jq -e --arg field "${field}" --arg value "${value}" '.[$field] = $value' "${SCRIPT_CONFIG_PATH}")" || return 1
    if [[ "${field}" != version ]]; then
        backup_config "${SCRIPT_CONFIG_PATH}" || return 1
    fi
    write_config "${updated}" "${SCRIPT_CONFIG_PATH}"
)

function update_xray_script_transaction() (
    local remote_version="$1"
    local restart_script="$2"
    local safe_project_root=''
    local project_parent=''
    local project_name=''
    local staging_dir=''
    local project_backup=''
    local launcher_temp=''
    local launcher_backup=''
    local launcher_external=0
    local launcher_original_exists=0
    local launcher_touched=0
    local config_snapshot_dir=''
    local config_backup=''
    local config_touched=0
    local committed=0
    local updated_config=''

    function finish_xray_script_update_transaction() {
        local status="$1"
        local rollback_failed=0

        trap - EXIT HUP INT TERM

        if [[ "${committed}" -eq 0 ]]; then
            if [[ "${config_touched}" -eq 1 && -n "${config_backup}" ]]; then
                if [[ -e "${config_backup}" || -L "${config_backup}" ]]; then
                    if mv -fT -- "${config_backup}" "${SCRIPT_CONFIG_PATH}"; then
                        config_backup=''
                    else
                        rollback_failed=1
                    fi
                else
                    rollback_failed=1
                fi
            fi

            if [[ "${launcher_touched}" -eq 1 ]]; then
                if [[ "${launcher_original_exists}" -eq 1 ]]; then
                    if [[ -e "${launcher_backup}" || -L "${launcher_backup}" ]]; then
                        if mv -fT -- "${launcher_backup}" "${restart_script}"; then
                            launcher_backup=''
                        else
                            rollback_failed=1
                        fi
                    else
                        rollback_failed=1
                    fi
                elif ! rm -f -- "${restart_script}"; then
                    rollback_failed=1
                fi
            fi

            if [[ -e "${project_backup}" || -L "${project_backup}" ]]; then
                if [[ -e "${PROJECT_ROOT}" || -L "${PROJECT_ROOT}" ]]; then
                    if [[ ! -e "${staging_dir}" && ! -L "${staging_dir}" ]]; then
                        if ! mv -T -- "${PROJECT_ROOT}" "${staging_dir}"; then
                            rollback_failed=1
                        fi
                    else
                        rollback_failed=1
                    fi
                fi
                if [[ ! -e "${PROJECT_ROOT}" && ! -L "${PROJECT_ROOT}" ]]; then
                    if mv -T -- "${project_backup}" "${PROJECT_ROOT}"; then
                        project_backup=''
                    else
                        rollback_failed=1
                    fi
                else
                    rollback_failed=1
                fi
            fi
        fi

        if [[ "${committed}" -eq 1 || "${rollback_failed}" -eq 0 ]]; then
            [[ -n "${launcher_temp}" ]] && rm -f -- "${launcher_temp}"
            [[ -n "${launcher_backup}" ]] && rm -f -- "${launcher_backup}"
            [[ -n "${config_snapshot_dir}" ]] && rm -rf -- "${config_snapshot_dir}"
            [[ -n "${staging_dir}" ]] && rm -rf -- "${staging_dir}"
            [[ -n "${project_backup}" ]] && rm -rf -- "${project_backup}"
        else
            printf 'Xray-script update rollback failed; transaction artifacts were retained:\n' >&2
            [[ -n "${staging_dir}" ]] && printf '  staging: %s\n' "${staging_dir}" >&2
            [[ -n "${project_backup}" ]] && printf '  project backup: %s\n' "${project_backup}" >&2
            [[ -n "${launcher_backup}" ]] && printf '  launcher backup: %s\n' "${launcher_backup}" >&2
            [[ -n "${config_snapshot_dir}" ]] && printf '  config snapshot: %s\n' "${config_snapshot_dir}" >&2
            status=1
        fi

        exit "${status}"
    }

    trap 'finish_xray_script_update_transaction "$?"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    safe_project_root="$(normalize_project_root "${PROJECT_ROOT}")" || return 1
    PROJECT_ROOT="${safe_project_root}"
    valid_script_version "${remote_version}" || return 1
    [[ "${restart_script}" == /* && "${restart_script}" != *$'\n'* ]] || return 1
    [[ -d "${PROJECT_ROOT}" && ! -L "${PROJECT_ROOT}" ]] || return 1

    case "${restart_script}" in
    "${PROJECT_ROOT}/install.sh")
        ;;
    "${PROJECT_ROOT}/"*)
        return 1
        ;;
    /proc/* | /dev/*)
        ;;
    *)
        if [[ -f "${restart_script}" && ! -L "${restart_script}" && -w "$(dirname -- "${restart_script}")" ]]; then
            launcher_external=1
        fi
        ;;
    esac

    project_parent="$(dirname -- "${PROJECT_ROOT}")"
    project_name="$(basename -- "${PROJECT_ROOT}")"
    staging_dir="$(mktemp -d -- "${project_parent}/.${project_name}.update.XXXXXXXXXX")" || return 1
    project_backup="${staging_dir}.backup"

    download_xray_script_files "${staging_dir}" || return 1
    if ! validate_xray_script_archive "${staging_dir}" "${remote_version}"; then
        printf '%s\n' "${I18N_DATA['failed']}: invalid Xray-script archive" >&2
        return 1
    fi
    # Existing crontabs invoke the scripts directly. Preserve executability
    # even for archives extracted with restrictive permissions.
    chmod u+x "${staging_dir}/service/nginx.sh" "${staging_dir}/tool/geodata.sh" || return 1
    lock_launcher_state || return 1

    if ! mv -T -- "${PROJECT_ROOT}" "${project_backup}"; then
        return 1
    fi
    if ! mv -T -- "${staging_dir}" "${PROJECT_ROOT}"; then
        return 1
    fi

    if [[ "${launcher_external}" -eq 1 ]]; then
        local launcher_parent=''
        local launcher_name=''
        launcher_parent="$(dirname -- "${restart_script}")"
        launcher_name="$(basename -- "${restart_script}")"
        [[ -d "${launcher_parent}" ]] || return 1

        launcher_temp="$(mktemp -- "${launcher_parent}/.${launcher_name}.update.XXXXXXXXXX")" || return 1
        if ! cp -f -- "${PROJECT_ROOT}/install.sh" "${launcher_temp}"; then
            return 1
        fi
        chmod --reference="${PROJECT_ROOT}/install.sh" "${launcher_temp}" 2>/dev/null ||
            chmod 755 "${launcher_temp}" || return 1

        if [[ -e "${restart_script}" || -L "${restart_script}" ]]; then
            launcher_original_exists=1
            launcher_backup="${launcher_temp}.backup"
            cp -a -- "${restart_script}" "${launcher_backup}" || return 1
        fi
        launcher_touched=1
        if ! mv -fT -- "${launcher_temp}" "${restart_script}"; then
            return 1
        fi
        launcher_temp=''
    fi

    local config_parent=''
    local config_name=''
    config_parent="$(dirname -- "${SCRIPT_CONFIG_PATH}")"
    config_name="$(basename -- "${SCRIPT_CONFIG_PATH}")"
    config_snapshot_dir="$(mktemp -d -- "${config_parent}/.${config_name}.update.XXXXXXXXXX")" || return 1
    config_backup="${config_snapshot_dir}/original"
    cp -a -- "${SCRIPT_CONFIG_PATH}" "${config_backup}" || return 1

    updated_config="$(jq --arg ver "${remote_version}" '.version = $ver' "${SCRIPT_CONFIG_PATH}")" || return 1
    config_touched=1
    write_config "${updated_config}" "${SCRIPT_CONFIG_PATH}" || return 1

    committed=1
)

# =============================================================================
# 函数名称: check_xray_script_version
# 功能描述: 检查本地安装的 Xray-script 版本与 GitHub 上的最新版本是否一致。
#           如果不一致，则提示用户。
# 参数: 无 (直接使用全局变量 PROJECT_ROOT)
# 返回值: 无 (打印版本检查信息到标准输出)
# =============================================================================
function check_xray_script_version() {
    # 定义 GitHub API URL 和本地版本文件路径（使用本仓库）
    local script_config_github_url="https://raw.githubusercontent.com/${SCRIPT_REPO_OWNER}/${SCRIPT_REPO_NAME}/main/config.json"
    local is_update='' # 初始化更新标志，直接回车时使用默认更新
    local remote_config=''
    local installed_config="${PROJECT_ROOT}/config.json"
    local local_version=''
    local remote_version=''
    local state_version=''

    # 以实际安装代码快照的 config.json 为准，而不是可变的用户状态文件。
    local_version="$(jq -r '.version // ""' "${installed_config}" 2>/dev/null || true)"
    if ! valid_script_version "${local_version}"; then
        echo -e "${YELLOW}[${I18N_DATA['tip']}]${NC} ${I18N_DATA['failed']}: invalid local script version" >&2
        return 0
    fi

    # 菜单从用户状态文件显示版本；发现漂移时同步到实际安装版本。
    state_version="$(jq -r '.version // ""' "${SCRIPT_CONFIG_PATH}" 2>/dev/null || true)"
    if [[ "${state_version}" != "${local_version}" ]]; then
        update_launcher_field version "${local_version}" || return 1
    fi

    # 从 GitHub API 获取远程版本号
    if ! remote_config="$(curl -fsSL --retry 2 --connect-timeout 15 --max-time 30 "${script_config_github_url}")"; then
        echo -e "${YELLOW}[${I18N_DATA['tip']}]${NC} ${I18N_DATA['failed']}: ${script_config_github_url}" >&2
        return 0
    fi
    remote_version="$(jq -er '.version | select(type == "string")' <<<"${remote_config}" 2>/dev/null || true)"

    if ! valid_script_version "${remote_version}"; then
        echo -e "${YELLOW}[${I18N_DATA['tip']}]${NC} ${I18N_DATA['failed']}: invalid script version" >&2
        return 0
    fi

    # 仅当远程版本严格更新时提示，避免网络异常或远端落后导致降级。
    if script_version_is_newer "${remote_version}" "${local_version}"; then
        # 如果不一致，则提示用户有新版本
        echo -e "${GREEN}[${I18N_DATA['tip']}]${NC} ${I18N_DATA['new']}"
        # 询问用户是否更新。非交互 stdin（`curl | bash` 时 stdin 就是脚本自身，read 会
        # 读到脚本文本）与 EOF（Ctrl-D）都不能当成「回车取默认 = 更新」：按不更新处理。
        if [[ ! -t 0 ]]; then
            echo -e "${YELLOW}[${I18N_DATA['tip']}]${NC} ${I18N_DATA['promptly']}"
            is_update='n'
        elif ! read -rp "${I18N_DATA['now']}" -e is_update; then
            is_update='n'
        fi

        # 根据用户选择决定是否更新
        case "${is_update,,}" in # ${is_update,,} 转换为小写
        '' | y | yes)
            # 如果用户选择更新
            local safe_project_root=''
            safe_project_root="$(normalize_project_root "${PROJECT_ROOT}")" || _error "${I18N_DATA['path_invalid']}: ${PROJECT_ROOT}"
            PROJECT_ROOT="${safe_project_root}"
            local restart_script="${CUR_DIR}/${CUR_FILE}"
            if [[ "${CUR_DIR}" == "${PROJECT_ROOT}" ||
                "${restart_script}" == /proc/* || "${restart_script}" == /dev/* ||
                ! -f "${restart_script}" || -L "${restart_script}" ||
                ! -w "$(dirname -- "${restart_script}")" ]]; then
                restart_script="${PROJECT_ROOT}/install.sh"
            fi
            update_xray_script_transaction "${remote_version}" "${restart_script}" ||
                _error "${I18N_DATA['failed']}: ${PROJECT_ROOT}"
            sleep 1
            # 打印更新完成信息
            echo -e "${GREEN}[${I18N_DATA['tip']}]${NC} ${I18N_DATA['completed']}"
            # 重启脚本：用数组原样转交本次参数（保留空格与特殊字符），
            # 并把新进程的退出状态作为本进程的退出状态返回。
            bash "${restart_script}" "${ORIGINAL_ARGS[@]}"
            exit $?
            ;;
        *)
            # 如果用户选择不更新，则提示及时更新
            echo -e "${YELLOW}[${I18N_DATA['tip']}]${NC} ${I18N_DATA['promptly']}"
            ;;
        esac
    fi
}

# =============================================================================
# 函数名称: main
# 功能描述: 脚本的主入口函数。
#           1. 解析命令行参数。
#           2. 加载国际化数据。
#           3. 检查 root 权限。
#           4. 检查操作系统。
#           5. 检查并安装依赖。
#           6. 处理项目目录和配置。
#           7. 启动主脚本。
# 参数:
#   $@: 所有命令行参数
# 返回值: 无 (协调调用其他函数完成整个安装流程)
# =============================================================================
function main() {
    # 保存原始参数：更新后重启新脚本时要原样转交（快捷安装意图、--lang 等都靠它）。
    ORIGINAL_ARGS=("$@")
    # 解析命令行参数
    parse_args "$@"
    # 加载国际化数据
    load_i18n
    [[ "${SHOW_HELP}" -eq 1 ]] && show_help

    # 检查是否以 root 权限运行
    [[ $EUID -ne 0 ]] && _error "${I18N_DATA['root']}"

    # A redirected client export must not install packages, update the script,
    # change state or mix terminal messages into the JSON.
    if [[ "${QUICK_INSTALL}" == --xdns-json ]]; then
        local saved_root export_root
        saved_root="$(jq -r '.path // ""' "${SCRIPT_CONFIG_PATH}")" || return 1
        export_root="$(choose_project_root "${PROJECT_ROOT}" "${saved_root}")" || return 1
        if [[ ! -r "${export_root}/lib/xdns.py" || ! -r "${export_root}/core/share.sh" ]]; then
            _error "${I18N_DATA['failed']}: ${export_root}/core/share.sh"
        fi
        bash "${export_root}/core/share.sh" --xdns-json
        return $?
    fi

    # 检查操作系统
    check_os

    # 检查依赖，如果缺失则安装
    if ! check_dependencies; then
        install_dependencies ||
            _error "${I18N_DATA['failed']}: dependencies"
        check_dependencies ||
            _error "${I18N_DATA['failed']}: dependencies"
    fi

    # 检查脚本配置目录和配置文件是否存在，如果不存在或损坏则创建并下载默认配置
    if [[ ! -d "${SCRIPT_CONFIG_DIR}" ]]; then
        mkdir -p -- "${SCRIPT_CONFIG_DIR}" ||
            _error "${I18N_DATA['failed']}: ${SCRIPT_CONFIG_DIR}"
    fi
    # 如果配置文件不存在，或内容为空/不是有效 JSON，则重新下载
    if [[ ! -f "${SCRIPT_CONFIG_PATH}" ]] || ! jq -se 'length == 1 and
        (.[0] | type == "object" and (.xray | type == "object") and (.nginx | type == "object"))' \
        "${SCRIPT_CONFIG_PATH}" >/dev/null 2>&1; then
        if ! download_default_script_config; then
            _error "${I18N_DATA['failed']}: config.json"
        fi
    fi

    # 从脚本配置文件中读取已记录的安装路径
    local script_path="$(jq -r '.path // ""' "${SCRIPT_CONFIG_PATH}")"
    local requested_path="${PROJECT_ROOT}"
    if ! PROJECT_ROOT="$(choose_project_root "${requested_path}" "${script_path}")"; then
        if [[ -n "${requested_path}" ]]; then
            _error "${I18N_DATA['path_invalid']}: ${requested_path}"
        fi
        echo -e "${YELLOW}[${I18N_DATA['tip']}]${NC} ${I18N_DATA['path_fallback']}" >&2
        PROJECT_ROOT="$(normalize_project_root '/usr/local/xray-script')" ||
            _error "${I18N_DATA['path_invalid']}: /usr/local/xray-script"
    fi

    # 显式 -d 始终优先于历史保存路径；同时把默认值或规范化后的路径写回配置。
    if [[ "${script_path}" != "${PROJECT_ROOT}" ]]; then
        update_launcher_field path "${PROJECT_ROOT}" || _error "${I18N_DATA['failed']}: ${SCRIPT_CONFIG_PATH}"
    fi

    # 设置各个子目录的路径
    I18N_DIR="${PROJECT_ROOT}/i18n"
    CORE_DIR="${PROJECT_ROOT}/core"
    SERVICE_DIR="${PROJECT_ROOT}/service"
    CONFIG_DIR="${PROJECT_ROOT}/config"
    TOOL_DIR="${PROJECT_ROOT}/tool"

    # 检查项目根目录是否存在
    if project_installation_complete "${PROJECT_ROOT}"; then
        # 如果存在，则检查版本更新
        check_xray_script_version || _error "${I18N_DATA['failed']}: version state"
    else
        # 目录不存在或安装不完整时重新下载缺失文件。
        download_xray_script_files "${PROJECT_ROOT}" || _error "${I18N_DATA['failed']}: ${PROJECT_ROOT}"
        project_installation_complete "${PROJECT_ROOT}" || _error "${I18N_DATA['failed']}: invalid Xray-script archive"
    fi

    # 检查配置文件中的语言设置
    local lang="$(jq -r '.language // ""' "${SCRIPT_CONFIG_PATH}")"
    if [[ -z "${lang}" && -z "${LANG_PARAM}" ]]; then
        # 如果语言未设置且未通过命令行指定，则运行菜单脚本选择语言
        bash "${CORE_DIR}/menu.sh" '--language'
        case $? in
        1) LANG_PARAM="zh" ;; # 选择中文（空回车由 menu.sh 返回 1）
        2) LANG_PARAM="en" ;; # 选择英文
        0)
            exit 0
            ;;
        *)
            # 255 = 菜单在 EOF / 超时下没拿到输入（见 get_choose）。不能当成「选了默认
            # 中文」：首次安装会在用户完全没参与的情况下定下语言并继续装下去。
            _error "${I18N_DATA['no_input']}"
            ;;
        esac
        update_launcher_field language "${LANG_PARAM}" || _error "${I18N_DATA['failed']}: ${SCRIPT_CONFIG_PATH}"
    elif [[ "${LANG_PARAM}" =~ ^--lang= ]]; then
        update_launcher_field language "${LANG_PARAM#*=}" || _error "${I18N_DATA['failed']}: ${SCRIPT_CONFIG_PATH}"
    fi

    # 启动主脚本，并传递快速安装选项
    bash "${CORE_DIR}/main.sh" "${QUICK_INSTALL}"
}

# --- 脚本执行入口 ---
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
