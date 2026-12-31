#!/usr/bin/env bash
# =============================================================================
# 注释: 通过 Qwen3-Coder 生成。
# 脚本名称: nginx.sh
# 脚本仓库: https://github.com/zxcvos/Xray-script
# 功能描述: 用于从源代码编译、安装、更新和卸载 Nginx 的脚本。
#           支持集成最新版 BoringSSL 和可选的 Brotli 压缩模块。
#           负责管理 Nginx 的 systemd 服务配置。
# 作者: zxcvos
# 时间: 2025-07-25
# 版本: 1.0.0
# 依赖: bash, curl, wget, git, gcc, make, awk, grep, sed, sort, tr, systemctl, jq,
#       dnf/yum/apt (用于安装编译依赖)
# 配置:
#   - ${TMPFILE_DIR}/: 用于下载和编译的临时工作目录
#   - ${NGINX_PATH}/: Nginx 的安装目录 (/usr/local/nginx)
#   - ${NGINX_LOG_PATH}/: Nginx 的日志目录 (/var/log/nginx)
#   - /etc/systemd/system/nginx.service: Nginx systemd 服务文件
#   - ${SCRIPT_CONFIG_DIR}/config.json: 用于读取语言设置 (language)
#   - ${I18N_DIR}/${lang}.json: 用于读取具体的提示文本 (i18n 数据文件)
# 相关链接:
#   - NGINX 官方文档: https://nginx.org/en/linux_packages.html
#   - NGINX 更新参考: https://zhuanlan.zhihu.com/p/193078620
#   - GCC 优化参考: https://github.com/kirin10000/Xray-script
#   - Brotli 模块参考: https://www.nodeseek.com/post-37224-1
#   - ngx_brotli 模块: https://github.com/google/ngx_brotli
#
# Copyright (C) 2025 zxcvos
# =============================================================================

# set -Eeuxo pipefail

# --- 环境与常量设置 ---
PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin:/snap/bin
export PATH

# 定义颜色代码，用于在终端输出带颜色的信息
readonly RED='\033[31m'    # 红色
readonly GREEN='\033[32m'  # 绿色
readonly YELLOW='\033[33m' # 黄色
readonly NC='\033[0m'      # 无颜色（重置）

# 支持的最低系统版本。本脚本不 source lib/common.sh（保持可独立执行），
# 因此这里用同一组默认值兜底；若外部已定义常量则沿用外部值。
readonly MIN_UBUNTU="${MIN_UBUNTU:-20}"
readonly MIN_DEBIAN="${MIN_DEBIAN:-10}"
readonly MIN_CENTOS="${MIN_CENTOS:-7}"

# 获取当前脚本的目录、文件名（不含扩展名）和项目根目录的绝对路径
readonly CUR_DIR="$(cd -P -- "$(dirname -- "$0")" && pwd -P)" # 当前脚本所在目录
readonly CUR_FILE="$(basename "$0" | sed 's/\..*//')"         # 当前脚本文件名 (不含扩展名)
readonly PROJECT_ROOT="$(cd -P -- "${CUR_DIR}/.." && pwd -P)" # 项目根目录

# 定义项目中各个重要目录与配置文件的路径
readonly SCRIPT_CONFIG_DIR="${HOME}/.xray-script"              # 主配置文件目录
readonly I18N_DIR="${PROJECT_ROOT}/i18n"                       # 国际化文件目录
readonly SCRIPT_CONFIG_PATH="${SCRIPT_CONFIG_PATH_OVERRIDE:-${SCRIPT_CONFIG_DIR}/config.json}"

# 复用统一的子库（i18n 取值 / 日志 / 系统探测）。它们只定义函数，不定义颜色、
# PATH 等常量，因此不与本脚本自己的 readonly 定义冲突。
source "${PROJECT_ROOT}/lib/i18n.sh"
source "${PROJECT_ROOT}/lib/log.sh"
source "${PROJECT_ROOT}/lib/system.sh"
# 事务调度骨架（trap 注册 / 信号码 / 提交与回滚标记）与 core/main.sh、
# service/ssl.sh 共用，见 lib/transaction.sh。
source "${PROJECT_ROOT}/lib/transaction.sh"
source "${PROJECT_ROOT}/lib/nginx.sh"
source "${PROJECT_ROOT}/lib/runtime-guard.sh" || exit 1

# Never inherit a cleanup target. Help, delegated actions and purge need no
# build directory, including when this checkout is read-only.
TMPFILE_DIR=''

# 定义 Nginx 和其日志的安装/存储路径
readonly NGINX_PATH="/usr/local/nginx"   # Nginx 安装主目录
readonly NGINX_LOG_PATH="/var/log/nginx" # Nginx 日志目录
readonly NGINX_PENDING_DIR="${NGINX_PATH}/.xray-script-service-pending"

# --- 全局变量声明 ---
# 声明用于存储是否启用 Brotli 模块选项、语言参数和国际化数据的全局变量
declare IS_ENABLE_BROTLI="Y" # 存储用户是否选择启用 Brotli ('Y' 或 '')，默认启用
declare IS_PREBUILT=""      # 存储用户是否选择使用预编译版本 ('Y' 或 '')
declare LANG_PARAM=''       # (未在脚本中实际使用，可能是预留)
# 声明用于存储编译器优化标志的全局数组
declare -a cflags=() # 存储 GCC 编译优化选项
declare NGINX_CHANGED=0
declare NGINX_SOURCE_VERSION='' NGINX_BORINGSSL_REV='' NGINX_BROTLI_REV='' NGINX_INPUTS=''

# =============================================================================
# 函数名称: egress
# 功能描述: 在脚本退出时执行的清理操作。
#           主要用于删除临时工作目录。
# 参数: 无
# 返回值: 无 (直接执行清理命令)
# =============================================================================
function egress() {
    trap - EXIT HUP INT TERM
    [[ "${TMPFILE_DIR:-}" == "${PROJECT_ROOT}"/nginxtemp.???????? &&
        -d "${TMPFILE_DIR}" && ! -L "${TMPFILE_DIR}" ]] || return 0
    # 如果 swap 文件存在，则关闭 swap
    [[ -e "${TMPFILE_DIR}/swap" ]] && swapoff "${TMPFILE_DIR}/swap" 2>/dev/null || true
    # 删除临时工作目录
    rm -rf -- "${TMPFILE_DIR}"
}

trap egress EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# print_info / print_warn / print_error 由 lib/log.sh 统一提供。
# cmd_exists / _os / _os_full / _os_ver 由 lib/system.sh 统一提供。

# =============================================================================
# 函数名称: _error_detect
# 功能描述: 执行命令并检查其退出状态，如果失败则打印错误并退出。
# 参数:
#   $@: 命令及其参数（保持参数边界，不经过 shell 二次解析）
# 返回值: 无 (执行成功或失败后退出)
# =============================================================================
function _error_detect() {
    local cmd message
    printf -v cmd '%q ' "$@"
    cmd="${cmd% }"
    message="$(t '.nginx.compile.executing')"
    print_info "${message//'${cmd}'/"${cmd}"}"
    if ! "$@"; then
        message="$(t '.nginx.compile.fail_exec_cmd')"
        print_error "${message//'${cmd}'/"${cmd}"}"
    fi
}

# =============================================================================
# 函数名称: _version_ge
# 功能描述: 比较两个版本号字符串，判断第一个是否大于等于第二个。
# 参数:
#   $1: 第一个版本号
#   $2: 第二个版本号
# 返回值: 0-第一个版本 >= 第二个版本 1-否则 (由 test 命令决定)
# =============================================================================
function _version_ge() {
    # 使用 sort -rV (版本号逆序排序) 来比较版本
    test "$(echo "$@" | tr " " "\n" | sort -rV | head -n 1)" == "$1"
}

function rpm_package_installed() {
    local package_name="$1"
    rpm -q "${package_name}" >/dev/null 2>&1 ||
        rpm -qa --qf '%{NAME}\n' 2>/dev/null | grep -Fxiq -- "${package_name}"
}

# =============================================================================
# 函数名称: fetch_latest_nginx_version
# 功能描述: 从官方源码目录解析最新 Nginx 版本号。
# 参数: 无
# 返回值: 最新版本源码目录名 (例如 nginx-1.29.3)
# =============================================================================
function fetch_latest_nginx_version() {
    curl -fsSL https://nginx.org/download/ 2>/dev/null \
        | grep -oE 'nginx-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz' \
        | sed 's/\.tar\.gz$//' \
        | sort -V \
        | tail -n 1
}

# =============================================================================
# 函数名称: _install
# 功能描述: 根据操作系统类型安装指定的软件包。
# 参数:
#   $@: 要安装的软件包名称列表
# 返回值: 无 (执行包管理器命令安装软件)
# =============================================================================
function is_centos_stream() {
    [[ -f /etc/os-release ]] || return 1
    local os_id='' os_name=''
    os_id="$(. /etc/os-release && printf '%s' "${ID:-}")"
    os_name="$(. /etc/os-release && printf '%s %s' "${NAME:-}" "${PRETTY_NAME:-}")"
    [[ "${os_id}" == 'centos' && "${os_name,,}" == *stream* ]]
}

function _install() {
    local -a packages_name=("$@")
    local package_name os_ver

    case "$(_os)" in # 根据操作系统类型进行分支处理
    centos)
        # 检查是否使用 dnf 包管理器 (较新版本 CentOS/Fedora)
        if cmd_exists "dnf"; then
            os_ver="$(_os_ver)"
            # 添加必要的 dnf 插件和 EPEL 源；epel-next-release 仅存在于 CentOS Stream 8/9
            if is_centos_stream && [[ "${os_ver}" == '8' || "${os_ver}" == '9' ]]; then
                packages_name=(dnf-plugins-core epel-release epel-next-release "${packages_name[@]}")
            else
                packages_name=(dnf-plugins-core epel-release "${packages_name[@]}")
            fi
            # 针对 CentOS/RHEL 9 系的特殊处理
            if [[ -n "${os_ver}" && "${os_ver}" -eq 9 ]]; then
                # 启用 EPEL 和 Remi 仓库
                if [[ "${packages_name[*],,}" == *geoip-devel* ]] && ! rpm_package_installed GeoIP-devel; then
                    dnf makecache
                    if ! rpm_package_installed dnf-plugins-core; then
                        _error_detect dnf install -y dnf-plugins-core
                    fi
                    # 安装 EPEL（及 CentOS Stream 9 上的 EPEL-Next）和 Remi 源
                    _error_detect dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm
                    if is_centos_stream; then
                        _error_detect dnf install -y https://dl.fedoraproject.org/pub/epel/epel-next-release-latest-9.noarch.rpm
                    fi
                    _error_detect dnf install -y https://rpms.remirepo.net/enterprise/remi-release-9.rpm
                    # 启用 Remi 模块化仓库
                    _error_detect dnf config-manager --set-enabled remi-modular
                    # 刷新包信息（避免 dnf update 触发全系统升级）
                    _error_detect dnf makecache --refresh
                    # 安装 GeoIP-devel，指定使用 Remi 仓库
                    _error_detect dnf --enablerepo=remi install -y GeoIP-devel
                fi
            # 针对 CentOS 8 的特殊处理
            elif [[ -n "${os_ver}" && "${os_ver}" -eq 8 ]]; then
                # 禁用可能冲突的 container-tools 模块流
                if ! dnf module list 2>/dev/null | grep container-tools | grep -iwq "\[x\]"; then
                    _error_detect dnf module disable -y container-tools
                fi
            fi
            dnf makecache # 刷新包缓存
            # 遍历并安装每个包（如果尚未安装）
            for package_name in "${packages_name[@]}"; do
                if ! rpm_package_installed "${package_name}"; then
                    _error_detect dnf install -y "${package_name}"
                fi
            done
        else
            # 使用 yum 包管理器 (较旧版本 CentOS)
            packages_name=(epel-release yum-utils "${packages_name[@]}")
            yum makecache
            for package_name in "${packages_name[@]}"; do
                if ! rpm_package_installed "${package_name}"; then
                    _error_detect yum install -y "${package_name}"
                fi
            done
        fi
        ;;
    # 处理 Debian 和 Ubuntu 系统
    ubuntu | debian)
        apt update -y                                            # 更新包列表
        for package_name in "${packages_name[@]}"; do
            if ! dpkg -s "${package_name}" >/dev/null 2>&1; then
                _error_detect env DEBIAN_FRONTEND=noninteractive apt install -y "${package_name}"
            fi
        done
        ;;
    esac
}

# 安装预编译 Nginx 运行时需要的 gperftools profiler 库。
function install_nginx_runtime_dependencies() {
    case "$(_os)" in
    debian | ubuntu)
        # Ubuntu 24.04/Noble renamed the runtime package to *4t64; older
        # Debian/Ubuntu releases use *4 or the historical *2 name.
        _install libbrotli1 libpcre2-8-0 zlib1g
        for package_name in libgoogle-perftools4t64 libgoogle-perftools4 libgoogle-perftools2; do
            if apt-cache show "${package_name}" >/dev/null 2>&1; then
                _install "${package_name}"
                return 0
            fi
        done
        print_error "$(t '.nginx.prebuilt.runtime_dependency_fail')"
        ;;
    centos)
        _install gperftools-libs brotli pcre2 zlib
        ;;
    esac
}

# =============================================================================
# 函数名称: check_os
# 功能描述: 检查操作系统是否受支持。
# 参数: 无
# 返回值: 无 (受支持则继续，不受支持则 print_error 退出)
# =============================================================================
# 读取 .nginx.os.* 提示，并把 ${MIN_*} 占位符替换为实际下限，避免文案与判断条件写歪
function nginx_os_message() {
    t ".nginx.os.$1" |
        sed -e "s/\${MIN_UBUNTU}/${MIN_UBUNTU}/g" \
            -e "s/\${MIN_DEBIAN}/${MIN_DEBIAN}/g" \
            -e "s/\${MIN_CENTOS}/${MIN_CENTOS}/g"
}

function check_os() {
    local os_name os_ver
    os_name="$(_os)"
    os_ver="$(_os_ver)"

    # 检查是否能识别操作系统
    [[ -z "${os_name}" ]] && print_error "$(nginx_os_message 'unsupported_os')"

    # 根据识别到的操作系统进行版本检查（下限见文件头的 MIN_* 常量）
    case "${os_name}" in
    ubuntu)
        [[ -n "${os_ver}" && "${os_ver}" -lt "${MIN_UBUNTU}" ]] && print_error "$(nginx_os_message 'unsupported_ubuntu')"
        ;;
    debian)
        [[ -n "${os_ver}" && "${os_ver}" -lt "${MIN_DEBIAN}" ]] && print_error "$(nginx_os_message 'unsupported_debian')"
        ;;
    centos)
        [[ -n "${os_ver}" && "${os_ver}" -lt "${MIN_CENTOS}" ]] && print_error "$(nginx_os_message 'unsupported_centos')"
        ;;
    *)
        # 其他识别到但不支持的系统
        print_error "$(nginx_os_message 'unsupported_os')"
        ;;
    esac
    return 0
}

# =============================================================================
# 函数名称: swap_on
# 功能描述: 创建并启用临时 swap 空间。
# 参数:
#   $1: 请求的 swap 大小 (MB)
# 返回值: 无 (执行 swap 文件创建和启用)
# =============================================================================
function swap_on() {
    local mem=${1}                # 获取请求的 swap 大小 (MB)
    if [[ ${mem} -ne '0' ]]; then # 如果大小不为 0
        # 使用 dd 创建 swap 文件
        if dd if=/dev/zero of="${TMPFILE_DIR}/swap" bs=1M count="${mem}" 2>&1; then
            chmod 0600 "${TMPFILE_DIR}/swap" # 设置文件权限
            mkswap "${TMPFILE_DIR}/swap"     # 格式化为 swap
            swapon "${TMPFILE_DIR}/swap"     # 启用 swap
        fi
    fi
}

# =============================================================================
# 函数名称: compile_dependencies
# 功能描述: 安装编译 Nginx 所需的依赖包。
# 参数: 无
# 返回值: 无 (调用 _install 安装依赖)
# =============================================================================
function compile_dependencies() {
    # 打印安装依赖信息
    print_info "$(t '.nginx.compile.install_deps')"
    # 安装基础工具和库
    _install ca-certificates curl wget gcc make git openssl tzdata socat cmake pkg-config
    case "$(_os)" in
    centos)
        # 安装 CentOS 特定的工具和开发库
        _install bind-utils gcc-c++ perl-IPC-Cmd perl-Getopt-Long perl-Data-Dumper perl-Time-Piece golang ninja-build
        _install pcre2-devel zlib-devel libxml2-devel libxslt-devel gd-devel geoip-devel perl-ExtUtils-Embed gperftools-devel perl-devel brotli-devel
        # 检查并安装 Perl 模块 FindBin
        if ! perl -e "use FindBin" &>/dev/null; then
            _install perl-FindBin
        fi
        ;;
    debian | ubuntu)
        # 安装 Debian/Ubuntu 特定的工具和开发库
        _install dnsutils g++ perl-base perl golang-go ninja-build
        _install libpcre2-dev zlib1g-dev libxml2-dev libxslt1-dev libgd-dev libgeoip-dev libgoogle-perftools-dev libperl-dev libbrotli-dev
        ;;
    esac
}

# =============================================================================
# 函数名称: gen_cflags
# 功能描述: 生成优化的 C 编译器标志 (CFLAGS)。
# 参数: 无
# 返回值: 无 (直接修改全局数组 cflags)
# =============================================================================
function gen_cflags() {
    # Keep compiler hardening enabled for this public-facing TLS service.
    local flag
    cflags=('-g0' '-O2' '-D_FORTIFY_SOURCE=2')
    for flag in -fstack-protector-strong -fstack-clash-protection -fcf-protection=full; do
        if gcc -Werror "${flag}" -x c -c /dev/null -o /dev/null >/dev/null 2>&1; then
            cflags+=("${flag}")
        fi
    done
}

# =============================================================================
# 函数名称: prebuilt_install
# 功能描述: 从 GitHub Releases 下载预编译的 Nginx+BoringSSL 二进制文件并安装。
#           不需要本地编译环境（Go、cmake、ninja 等）。
# 参数: 无
# 返回值: 无 (执行下载和安装过程)
# =============================================================================
function install_nginx_file_atomically() {
    local source_file="$1"
    local target_file="$2"
    local mode="$3"
    local staged_file=''

    staged_file="$(mktemp "${target_file}.new.XXXXXX")" || return 1
    if ! install -m "${mode}" "${source_file}" "${staged_file}" ||
        ! mv -fT -- "${staged_file}" "${target_file}"; then
        rm -f -- "${staged_file}"
        return 1
    fi
}

function install_nginx_binary_atomically() {
    install_nginx_file_atomically "$1" "$2" 755
}

function install_nginx_modules_atomically() {
    local source_dir="$1"
    local target_dir="$2"
    local module=''

    [[ -d "${source_dir}" ]] || return 0
    while IFS= read -r -d '' module; do
        install_nginx_file_atomically \
            "${module}" "${target_dir}/$(basename -- "${module}")" 755 || return 1
    done < <(find "${source_dir}" -maxdepth 1 -type f -name '*.so' -print0)
}

# Only successful updates carry a marker. Failed rollbacks and legacy
# recovery copies are never pruned.
function prune_nginx_update_backups() {
    local root="${NGINX_PATH}/backups" entry path count=0
    [[ -d "${root}" && ! -L "${root}" ]] || return 1
    while IFS= read -r -d '' entry; do
        path="${entry#* }"
        [[ -n "${path}" && -f "${path}/.update-complete" && ! -L "${path}/.update-complete" ]] || continue
        count=$((count + 1))
        if ((count > 2)); then
            rm -rf -- "${path}" || return 1
        fi
    done < <(find "${root}" -mindepth 1 -maxdepth 1 -type d -name 'update-*' -printf '%T@ %p\0' |
        sort -zrn)
}

function nginx_build_files_match() {
    local binary="$1" modules="$2" module
    cmp -s -- "${binary}" "${NGINX_PATH}/sbin/nginx" || return 1
    for module in "${modules}"/*.so; do
        [[ -f "${module}" ]] || continue
        cmp -s -- "${module}" "${NGINX_PATH}/modules/${module##*/}" || return 1
    done
    for module in "${NGINX_PATH}"/modules/*.so; do
        [[ ! -f "${module}" || -f "${modules}/${module##*/}" ]] || return 1
    done
}

function nginx_build_method() {
    local record="${NGINX_PATH}/.xray-script-build.json" method='' output
    if [[ -f "${record}" && ! -L "${record}" ]]; then
        method="$(jq -er '.method | select(. == "prebuilt" or . == "source")' "${record}")" || return 1
        printf '%s\n' "${method}"
        return 0
    fi
    # Legacy CI archives include the runner's staging path in nginx -V.
    output="$("${NGINX_PATH}/sbin/nginx" -V 2>&1)" || return 1
    if [[ "${output}" == *'/nginx-boringssl'*'-build/boringssl'* ]]; then
        printf 'prebuilt\n'
    else
        printf 'source\n'
    fi
}

function nginx_build_is_current() {
    local method="$1" inputs="$2" record="${NGINX_PATH}/.xray-script-build.json" hash
    [[ -f "${record}" && ! -L "${record}" && -x "${NGINX_PATH}/sbin/nginx" ]] || return 1
    hash="$(sha256sum -- "${NGINX_PATH}/sbin/nginx")" || return 1
    jq -e --arg method "${method}" --arg inputs "${inputs}" --arg binary "${hash%% *}" \
        '.method == $method and .inputs == $inputs and .binary == $binary' "${record}" >/dev/null
}

function mark_nginx_service_pending() {
    [[ ! -L "${NGINX_PENDING_DIR}" ]] || return 1
    [[ -d "${NGINX_PENDING_DIR}" ]] || mkdir -m 700 -- "${NGINX_PENDING_DIR}"
}

function record_nginx_build() {
    local method="$1" inputs="$2" version="$3" hash temp
    # The build can be current while installation of its unit or shared socket
    # permissions still needs a retry. Persist this before publishing the hash.
    mark_nginx_service_pending || return 1
    hash="$(sha256sum -- "${NGINX_PATH}/sbin/nginx")" || return 1
    temp="$(mktemp "${NGINX_PATH}/.build.XXXXXX")" || return 1
    if ! jq -n --arg method "${method}" --arg inputs "${inputs}" --arg binary "${hash%% *}" --arg version "${version}" \
        '{method:$method,inputs:$inputs,binary:$binary,version:$version}' >"${temp}" ||
        ! mv -fT -- "${temp}" "${NGINX_PATH}/.xray-script-build.json"; then
        rm -f -- "${temp}"
        return 1
    fi
}

function install_changed_nginx_build() {
    if nginx_build_files_match "$1" "$2"; then
        print_info "$(t '.nginx.update.unchanged')"
        return 0
    fi
    install_nginx_update_transaction "$1" "$2" || return 1
    NGINX_CHANGED=1
}

function install_nginx_update_transaction() (
    local new_binary="$1"
    local new_modules_dir="$2"
    local backup_root="${NGINX_PATH}/backups"
    local backup_dir='' staged_modules='' module=''
    local old_modules_exist=0 command_link_existed=0
    local nginx_was_active=0 cleanup_backup=1

    function cleanup_nginx_update_transaction() {
        if [[ -n "${staged_modules}" && -e "${staged_modules}" ]]; then
            rm -rf -- "${staged_modules}"
        fi
        if [[ "${cleanup_backup}" -eq 1 &&
            -n "${backup_dir}" && -d "${backup_dir}" ]]; then
            rm -rf -- "${backup_dir}"
        fi
    }

    function restore_previous_nginx_update() {
        local restore_status=0
        local failed_modules="${backup_dir}/failed-modules"

        txn_begin_rollback || true
        # A second signal during rollback must leave the backup available for
        # manual recovery instead of letting the EXIT cleanup remove it.
        cleanup_backup=0
        if [[ "${old_modules_exist}" -eq 1 ]]; then
            if [[ -d "${backup_dir}/modules" ]]; then
                if [[ -e "${NGINX_PATH}/modules" ]]; then
                    mv -- "${NGINX_PATH}/modules" "${failed_modules}" ||
                        restore_status=1
                fi
                if [[ "${restore_status}" -eq 0 ]]; then
                    mv -- "${backup_dir}/modules" "${NGINX_PATH}/modules" ||
                        restore_status=1
                fi
            elif [[ ! -d "${NGINX_PATH}/modules" ]]; then
                restore_status=1
            fi
        else
            if [[ -e "${NGINX_PATH}/modules" ]]; then
                mv -- "${NGINX_PATH}/modules" "${failed_modules}" ||
                    restore_status=1
            fi
            if [[ "${restore_status}" -eq 0 ]]; then
                mkdir -p -- "${NGINX_PATH}/modules" || restore_status=1
            fi
        fi
        if [[ -f "${backup_dir}/nginx.conf" ]]; then
            local staged_conf=''
            staged_conf="$(mktemp "${NGINX_PATH}/conf/nginx.conf.restore.XXXXXX")" ||
                restore_status=1
            if [[ -n "${staged_conf}" ]]; then
                if ! cp -p -- "${backup_dir}/nginx.conf" "${staged_conf}" ||
                    ! mv -fT -- "${staged_conf}" "${NGINX_PATH}/conf/nginx.conf"; then
                    rm -f -- "${staged_conf}"
                    restore_status=1
                fi
            fi
        fi
        if [[ -f "${backup_dir}/nginx" ]]; then
            install_nginx_binary_atomically \
                "${backup_dir}/nginx" "${NGINX_PATH}/sbin/nginx" ||
                restore_status=1
        else
            restore_status=1
        fi
        rm -f -- /usr/sbin/nginx || restore_status=1
        if [[ "${command_link_existed}" -eq 1 ]]; then
            cp -a -- "${backup_dir}/usr-sbin-nginx" /usr/sbin/nginx ||
                restore_status=1
        fi
        if [[ "${restore_status}" -eq 0 ]]; then
            reload_nginx_after_binary_update "${nginx_was_active}" ||
                restore_status=1
        fi
        if [[ "${restore_status}" -ne 0 ]]; then
            print_warn "Nginx update rollback failed; retained at: ${backup_dir}"
        else
            cleanup_backup=1
        fi
        return "${restore_status}"
    }

    function finish_nginx_update_transaction() {
        local status="$1"

        txn_finish_enter
        if txn_should_rollback && ! txn_rollback_attempted; then
            restore_previous_nginx_update || status=1
        fi
        cleanup_nginx_update_transaction
        exit "${status}"
    }

    # 事务调度骨架（trap / 信号码 / 提交与回滚标记）在 lib/transaction.sh；
    # 快照集合与回滚体仍留在本函数。
    txn_begin finish_nginx_update_transaction

    [[ -x "${new_binary}" && -x "${NGINX_PATH}/sbin/nginx" &&
        -f "${NGINX_PATH}/conf/nginx.conf" ]] || return 1
    if systemctl is-active --quiet nginx; then
        nginx_was_active=1
    fi

    [[ ! -L "${backup_root}" ]] && mkdir -p -- "${backup_root}" || return 1
    backup_dir="$(mktemp -d "${backup_root}/update-$(date +%Y%m%d_%H%M%S)-XXXXXX")" || return 1
    staged_modules="$(mktemp -d "${NGINX_PATH}/modules.new.XXXXXX")" || return 1
    if [[ -d "${new_modules_dir}" ]]; then
        while IFS= read -r -d '' module; do
            install -m 755 "${module}" "${staged_modules}/$(basename -- "${module}")" || return 1
        done < <(find "${new_modules_dir}" -maxdepth 1 -type f -name '*.so' -print0)
    fi

    cp -p -- "${NGINX_PATH}/sbin/nginx" "${backup_dir}/nginx" || return 1
    cp -p -- "${NGINX_PATH}/conf/nginx.conf" "${backup_dir}/nginx.conf" || return 1
    if [[ -e /usr/sbin/nginx || -L /usr/sbin/nginx ]]; then
        cp -a -- /usr/sbin/nginx "${backup_dir}/usr-sbin-nginx" || return 1
        command_link_existed=1
    fi
    if [[ -d "${NGINX_PATH}/modules" ]]; then
        old_modules_exist=1
    fi
    txn_mark_mutation
    if [[ "${old_modules_exist}" -eq 1 ]]; then
        if ! mv -- "${NGINX_PATH}/modules" "${backup_dir}/modules"; then
            restore_previous_nginx_update || true
            return 1
        fi
    fi
    if ! mv -- "${staged_modules}" "${NGINX_PATH}/modules"; then
        restore_previous_nginx_update || true
        return 1
    fi
    staged_modules=''
    if ! migrate_nginx_runtime_config ||
        ! "${new_binary}" -t -p "${NGINX_PATH}/" -c conf/nginx.conf; then
        restore_previous_nginx_update || true
        return 1
    fi
    if ! install_nginx_binary_atomically \
        "${new_binary}" "${NGINX_PATH}/sbin/nginx"; then
        restore_previous_nginx_update || true
        return 1
    fi

    if ! ln -sfn "${NGINX_PATH}/sbin/nginx" /usr/sbin/nginx ||
        ! reload_nginx_after_binary_update "${nginx_was_active}"; then
        restore_previous_nginx_update || true
        return 1
    fi

    txn_commit
    cleanup_backup=0
    print_info "Nginx update backup: ${backup_dir}"
    if ! touch "${backup_dir}/.update-complete" || ! prune_nginx_update_backups; then
        print_warn "$(t '.nginx.update.prune_failed')"
    fi
)

function prebuilt_install() {
    print_info "$(t '.nginx.prebuilt.downloading')"
    # 获取当前仓库的 GitHub Releases，并按当前 CPU 架构选择最新的可用产物。
    local repo_owner="haiyan1301"
    local repo_name="Xray-script"
    local machine_arch="$(uname -m)"
    local release_arch
    local fresh_install=0
    case "${machine_arch}" in
    x86_64 | amd64)
        release_arch="amd64"
        ;;
    aarch64 | arm64)
        release_arch="arm64"
        ;;
    *)
        print_error "Unsupported architecture for prebuilt Nginx: ${machine_arch}"
        ;;
    esac

    local api_url="https://api.github.com/repos/${repo_owner}/${repo_name}/releases?per_page=100"
    local release_info
    release_info="$(curl -fsSL "${api_url}" 2>/dev/null)" || print_error "$(t '.nginx.prebuilt.fetch_fail')"

    # 新产物带架构后缀；AMD64 同时兼容已有的无架构后缀历史产物。
    local asset download_url archive_name release_dir digest expected_version candidate_version inputs file_hash
    asset="$(jq -cer --arg arch "${release_arch}" '
        [.[] | select(.draft == false and .prerelease == false) | .assets[] |
          select(.name | test("^[0-9]{8}-[0-9]{6}-nginx-[0-9]+[.][0-9]+[.][0-9]+-boringssl-[0-9]{8}-[0-9a-f]{12}" +
              (if $arch == "amd64" then "(-amd64)?" else "-arm64" end) + "[.]tar[.]gz$"))][0] // empty
    ' <<<"${release_info}")" || print_error "$(t '.nginx.prebuilt.no_release')"
    archive_name="$(jq -er '.name' <<<"${asset}")" || print_error "$(t '.nginx.prebuilt.no_release')"
    download_url="$(jq -er '.browser_download_url' <<<"${asset}")" ||
        print_error "$(t '.nginx.prebuilt.digest_failed')"
    digest="$(jq -er '.digest | select(type == "string")' <<<"${asset}")" || digest=''
    release_dir="${archive_name%.tar.gz}"
    if [[ ! "${archive_name}" =~ ^[0-9]{8}-[0-9]{6}-nginx-([0-9]+\.[0-9]+\.[0-9]+)-boringssl-[0-9]{8}-[a-f0-9]{12}(-amd64|-arm64)?\.tar\.gz$ ]]; then
        print_error "$(t '.nginx.prebuilt.no_release')"
    fi
    expected_version="${BASH_REMATCH[1]}"
    [[ "${download_url}" == "https://github.com/${repo_owner}/${repo_name}/releases/download/${release_dir}/${archive_name}" &&
        "${digest}" =~ ^sha256:[a-f0-9]{64}$ ]] || print_error "$(t '.nginx.prebuilt.digest_failed')"
    inputs="${release_dir}:${digest}"
    if nginx_build_is_current prebuilt "${inputs}"; then
        print_info "$(t '.nginx.update.unchanged')"
        return 0
    fi
    local current=''
    if [[ -x "${NGINX_PATH}/sbin/nginx" ]] &&
        current="$(nginx_candidate_version "${NGINX_PATH}/sbin/nginx")" &&
        ! _version_ge "${expected_version}" "${current}"; then
        print_info "$(t '.nginx.update.unchanged')"
        return 0
    fi

    cd "${TMPFILE_DIR}" || print_error "Failed to enter directory: ${TMPFILE_DIR}"
    print_info "$(t '.nginx.prebuilt.downloading') ${archive_name}"
    _error_detect curl -fsSL --retry 3 --connect-timeout 15 --max-time 300 -o "${archive_name}" "${download_url}"
    file_hash="$(sha256sum -- "${archive_name}")" || return 1
    [[ "${file_hash%% *}" == "${digest#sha256:}" ]] || print_error "$(t '.nginx.prebuilt.digest_failed')"
    _error_detect tar -zxf "${archive_name}" --no-same-owner --no-same-permissions

    # Check the dynamic loader and compiled modules before mutating the live
    # prefix or command link. Exit 78 offers an explicit source build in the UI.
    install_nginx_runtime_dependencies || return 1
    if [[ ! -f "${release_dir}/sbin/nginx" || -L "${release_dir}/sbin/nginx" ]] ||
        ! candidate_version="$(nginx_candidate_version "${release_dir}/sbin/nginx")" ||
        [[ "${candidate_version}" != "${expected_version}" ]]; then
        log_error "$(t '.nginx.prebuilt.incompatible')" >&2
        return 78
    fi
    # New releases ship their matching MIME map. Fully stage the legacy
    # fallback before changing any file in the installation prefix.
    local mime="${release_dir}/conf/mime.types"
    if [[ ! -f "${NGINX_PATH}/conf/mime.types" ]]; then
        if [[ ! -f "${mime}" || -L "${mime}" ]]; then
            mime="${TMPFILE_DIR}/mime.types"
            curl -fsSL --retry 3 --connect-timeout 15 --max-time 90 -o "${mime}" \
                "https://raw.githubusercontent.com/nginx/nginx/release-${expected_version}/conf/mime.types" ||
                print_error "$(t '.nginx.prebuilt.fetch_fail')"
        fi
        grep -Eq '^[[:space:]]*types[[:space:]]*\{' "${mime}" || print_error "$(t '.nginx.prebuilt.fetch_fail')"
    fi
    if ! id -u nginx &>/dev/null; then
        useradd --system --no-create-home --shell /usr/sbin/nologin nginx || return 1
    fi

    # 安装二进制文件到标准路径
    print_info "$(t '.nginx.install.start_install')"
    mkdir -p "${NGINX_PATH}/sbin" "${NGINX_PATH}/modules" "${NGINX_PATH}/conf" "${NGINX_PATH}/logs" "${NGINX_PATH}/html" || return 1
    if [[ ! -f "${NGINX_PATH}/conf/mime.types" ]]; then
        install_nginx_file_atomically "${mime}" "${NGINX_PATH}/conf/mime.types" 644 || return 1
    fi
    if [[ -x "${NGINX_PATH}/sbin/nginx" ]]; then
        [[ -f "${NGINX_PATH}/conf/nginx.conf" ]] ||
            print_error "Refusing to update Nginx without its current configuration"
        install_changed_nginx_build \
            "${release_dir}/sbin/nginx" "${release_dir}/modules" ||
            print_error "Failed to validate, install, or reload the prebuilt Nginx update"
    else
        [[ ! -e "${NGINX_PATH}/sbin/nginx" && ! -L "${NGINX_PATH}/sbin/nginx" ]] ||
            print_error "Refusing to overwrite a non-executable Nginx binary"
        fresh_install=1
        install_nginx_binary_atomically \
            "${release_dir}/sbin/nginx" "${NGINX_PATH}/sbin/nginx" ||
            print_error "Failed to install the prebuilt Nginx binary"
        install_nginx_modules_atomically \
            "${release_dir}/modules" "${NGINX_PATH}/modules" ||
            print_error "Failed to install the prebuilt Nginx modules"
    fi
    # 如果是全新安装且 conf 目录为空，拷贝默认配置
    if [[ ! -f "${NGINX_PATH}/conf/nginx.conf" ]]; then
        # 从 release 中复制日志目录内容或创建默认配置
        cat >"${TMPFILE_DIR}/nginx.conf" <<'CONFEOF' || return 1
worker_processes  auto;
events {
    worker_connections  1024;
}
http {
    include       mime.types;
    default_type  application/octet-stream;
    sendfile      on;
    keepalive_timeout  65;
    server {
        listen       80;
        server_name  localhost;
        location / {
            root   html;
            index  index.html index.htm;
        }
    }
}
CONFEOF
        install_nginx_file_atomically "${TMPFILE_DIR}/nginx.conf" "${NGINX_PATH}/conf/nginx.conf" 644 || return 1
    fi
    mkdir -p "${NGINX_LOG_PATH}" || return 1
    chown -R nginx:nginx "${NGINX_LOG_PATH}" || return 1
    if [[ "${fresh_install}" -eq 1 ]]; then
        ln -sf "${NGINX_PATH}/sbin/nginx" /usr/sbin/nginx ||
            print_error "Failed to create the Nginx command link"
        NGINX_CHANGED=1
    fi
    record_nginx_build prebuilt "${inputs}" "${candidate_version}" || return 1
}

function reload_nginx_after_binary_update() {
    local nginx_was_active="${1:-0}"

    "${NGINX_PATH}/sbin/nginx" -t -c "${NGINX_PATH}/conf/nginx.conf" || return 1
    if [[ "${nginx_was_active}" -eq 1 ]]; then
        systemctl restart nginx
    fi
}

# =============================================================================
# 函数名称: source_compile
# 功能描述: 下载源码并编译 Nginx。
# 参数: 无
# 返回值: 无 (执行下载、配置和编译过程)
# =============================================================================
# Resolve once, then build these exact revisions. Never record a different
# revision merely because an upstream branch moved during the build.
function nginx_remote_revision() {
    local response revision
    response="$(GIT_TERMINAL_PROMPT=0 timeout 45 git ls-remote --exit-code "$1" HEAD)" || return 1
    revision="${response%%[[:space:]]*}"
    [[ "${revision}" =~ ^[a-f0-9]{40}$ ]] || return 1
    printf '%s\n' "${revision}"
}

function resolve_nginx_source_inputs() {
    local recipe compiler
    NGINX_SOURCE_VERSION="$(fetch_latest_nginx_version)" || return 1
    [[ "${NGINX_SOURCE_VERSION}" =~ ^nginx-[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    NGINX_BORINGSSL_REV="$(nginx_remote_revision https://github.com/google/boringssl)" || return 1
    NGINX_BROTLI_REV=off
    if [[ "${IS_ENABLE_BROTLI}" =~ ^[Yy]$ ]]; then
        NGINX_BROTLI_REV="$(nginx_remote_revision https://github.com/google/ngx_brotli)" || return 1
    fi
    compute_nginx_inputs
}

# The recipe depends on the installed compiler, so recompute it after
# compile_dependencies may have installed or upgraded gcc.
function compute_nginx_inputs() {
    local recipe compiler
    gen_cflags
    compiler="$(gcc -dumpfullversion -dumpversion 2>/dev/null || true)"
    recipe="$( { declare -f source_compile gen_cflags; printf '%s\n' "${cflags[*]}" "${compiler}" "$(uname -m)"; } | sha256sum)" || return 1
    NGINX_INPUTS="${NGINX_SOURCE_VERSION}:${NGINX_BORINGSSL_REV}:${NGINX_BROTLI_REV}:${recipe%% *}"
}

function checkout_nginx_dependency() {
    local name="$1" revision="$2" prev_dir="${PWD}"
    [[ "${name}" == boringssl || "${name}" == ngx_brotli ]] || return 1
    [[ "${revision}" =~ ^[a-f0-9]{40}$ ]] || return 1
    _error_detect git init -q "${name}"
    cd -- "${name}" || print_error "Failed to enter directory: ${name}"
    _error_detect git remote add origin "https://github.com/google/${name}"
    _error_detect git fetch --depth=1 origin "${revision}"
    _error_detect git checkout --detach -q "${revision}"
    if [[ "${name}" == ngx_brotli ]]; then
        _error_detect git submodule update --init --recursive
    fi
    cd -- "${prev_dir}" || print_error "Failed to return to directory: ${prev_dir}"
}

function source_compile() {
    cd "${TMPFILE_DIR}" || print_error "Failed to enter directory: ${TMPFILE_DIR}" # 切换到临时目录
    print_info "$(t '.nginx.compile.fetch_versions')"
    # 从官方下载页获取最新的 Nginx 源码版本，BoringSSL 使用 main 分支源码。
    if [[ -z "${NGINX_INPUTS}" ]]; then
        resolve_nginx_source_inputs || print_error "$(t '.nginx.update.revision_failed')"
    fi
    local nginx_version="${NGINX_SOURCE_VERSION}"

    print_info "$(t '.nginx.compile.download_nginx')"
    # 下载 Nginx 源码包
    _error_detect curl -fsSL --retry 3 --connect-timeout 15 --max-time 300 -o "${nginx_version}.tar.gz" "https://nginx.org/download/${nginx_version}.tar.gz"
    # 解压 Nginx 源码
    _error_detect tar -zxf "${nginx_version}.tar.gz" --no-same-owner --no-same-permissions

    print_info "$(t '.nginx.compile.download_boringssl')"
    # 只编译 Nginx 需要的 BoringSSL 静态库，避免构建上游的测试程序。
    checkout_nginx_dependency boringssl "${NGINX_BORINGSSL_REV}" || return 1
    mkdir -p boringssl/build || print_error "Failed to create directory: boringssl/build"
    cd boringssl/build || print_error "Failed to enter directory: boringssl/build"
    _error_detect cmake -GNinja -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=0 ..
    _error_detect ninja "-j$(nproc)" ssl crypto
    cd "${TMPFILE_DIR}" || print_error "Failed to enter directory: ${TMPFILE_DIR}"

    # 查找 BoringSSL 静态库（兼容不同版本/生成器的输出路径）。
    local libssl_path="$(find "${TMPFILE_DIR}/boringssl/build" -name 'libssl.a' -print -quit 2>/dev/null)"
    local libcrypto_path="$(find "${TMPFILE_DIR}/boringssl/build" -name 'libcrypto.a' -print -quit 2>/dev/null)"
    if [[ -z "${libssl_path}" || -z "${libcrypto_path}" ]]; then
        print_error "BoringSSL build failed: libssl.a or libcrypto.a not found in build directory"
    fi

    # 创建 .openssl shim 目录，让 Nginx 的 configure 通过标准 OpenSSL 探测路径
    # ($OPENSSL/.openssl/include/openssl/ssl.h) 找到 BoringSSL 的头文件和库文件。
    local shim_dir="${TMPFILE_DIR}/boringssl/.openssl"
    mkdir -p "${shim_dir}/include" "${shim_dir}/lib"
    ln -sf "${TMPFILE_DIR}/boringssl/include/openssl" "${shim_dir}/include/openssl"
    cp "${libssl_path}" "${shim_dir}/lib/"
    cp "${libcrypto_path}" "${shim_dir}/lib/"
    # Dummy Makefile 放在 boringssl 根目录，因为 Nginx 执行 'cd $OPENSSL && make'
    printf 'all:\n\t@echo "BoringSSL already built"\ninstall:\n\t@echo "skip"\ninstall_sw:\n\t@echo "skip"\nclean:\n\t@echo "skip"\n' > "${TMPFILE_DIR}/boringssl/Makefile"
    # Dummy config 脚本——安全兆底，以防 Makefile 规则被触发时调用 ./config
    printf '#!/bin/sh\nexit 0\n' > "${TMPFILE_DIR}/boringssl/config"
    chmod +x "${TMPFILE_DIR}/boringssl/config"

    # 如果启用了 Brotli，则下载并初始化 ngx_brotli 模块
    if [[ "${IS_ENABLE_BROTLI}" =~ ^[Yy]$ ]]; then
        print_info "$(t '.nginx.compile.fetch_brotli')"
        checkout_nginx_dependency ngx_brotli "${NGINX_BROTLI_REV}" || return 1
        cd "${TMPFILE_DIR}" || print_error "Failed to enter directory: ${TMPFILE_DIR}" # 返回临时目录
    fi

    # 进入 Nginx 源码目录
    cd "${nginx_version}" || print_error "Failed to enter directory: ${nginx_version}"

    # 对 Nginx 源码进行一些 sed 修改，以优化 Perl 模块的编译
    sed -i "s/OPTIMIZE[ \\t]*=>[ \\t]*'-O'/OPTIMIZE          => '-O3'/g" src/http/modules/perl/Makefile.PL
    sed -i 's/NGX_PERL_CFLAGS="$CFLAGS `$NGX_PERL -MExtUtils::Embed -e ccopts`"/NGX_PERL_CFLAGS="`$NGX_PERL -MExtUtils::Embed -e ccopts` $CFLAGS"/g' auto/lib/perl/conf
    sed -i 's/NGX_PM_CFLAGS=`$NGX_PERL -MExtUtils::Embed -e ccopts`/NGX_PM_CFLAGS="`$NGX_PERL -MExtUtils::Embed -e ccopts` $CFLAGS"/g' auto/lib/perl/conf

    # 执行 Nginx 的 configure 脚本，使用 BoringSSL 头文件和静态库。
    print_info "$(t '.nginx.compile.configure')"
    local cc_opts="${cflags[*]} -I${TMPFILE_DIR}/boringssl/include"
    local ssl_lib_dir="$(dirname "${libssl_path}")"
    local crypto_lib_dir="$(dirname "${libcrypto_path}")"
    local ld_opts="-L${ssl_lib_dir}"
    if [[ "${crypto_lib_dir}" != "${ssl_lib_dir}" ]]; then
        ld_opts="${ld_opts} -L${crypto_lib_dir}"
    fi
    # NOTE: -lstdc++ must come AFTER libcrypto.a in the final link command.
    # --with-openssl causes Nginx to append .a paths AFTER --with-ld-opt flags,
    # so we patch objs/Makefile after configure instead of putting -lstdc++ here.
    local configure_args=(
        --prefix="${NGINX_PATH}"
        --user=nginx
        --group=nginx
        --with-openssl="${TMPFILE_DIR}/boringssl"
        --with-threads
        --with-file-aio
        --with-pcre-jit
        --with-http_ssl_module
        --with-http_v2_module
        --with-http_v3_module
        --with-http_realip_module
        --with-http_addition_module
        --with-http_xslt_module=dynamic
        --with-http_image_filter_module=dynamic
        --with-http_geoip_module=dynamic
        --with-http_sub_module
        --with-http_dav_module
        --with-http_gunzip_module
        --with-http_gzip_static_module
        --with-http_auth_request_module
        --with-http_random_index_module
        --with-http_secure_link_module
        --with-http_degradation_module
        --with-http_slice_module
        --with-http_stub_status_module
        --with-http_perl_module=dynamic
        --with-mail=dynamic
        --with-mail_ssl_module
        --with-stream
        --with-stream_ssl_module
        --with-stream_realip_module
        --with-stream_geoip_module=dynamic
        --with-stream_ssl_preread_module
        --with-google_perftools_module
        --with-compat
        --with-cc-opt="${cc_opts}"
        --with-ld-opt="${ld_opts}"
    )
    if [[ "${IS_ENABLE_BROTLI}" =~ ^[Yy]$ ]]; then
        # 如果启用 Brotli，则添加 --add-module 选项
        configure_args+=(--add-module="../ngx_brotli")
    fi
    if ! ./configure "${configure_args[@]}"; then
        print_error "$(t '.nginx.compile.fail_exec_cmd' | sed 's|${cmd}|./configure|')"
    fi

    # 修复链接顺序：-lstdc++ 必须在 libcrypto.a 之后。
    sed -i 's|libcrypto\.a|libcrypto.a -lstdc++|g' objs/Makefile

    # Touch ssl.h 必须在 sed 之后——sed -i 会更新 objs/Makefile 的时间戳，
    # 所以 ssl.h 必须最后触发 touch 来保证比 objs/Makefile 更新，
    # 防止 make 重新触发 OpenSSL 构建规则。
    touch "${TMPFILE_DIR}/boringssl/.openssl/include/openssl/ssl.h"

    print_info "$(t '.nginx.compile.swap')"
    # 创建并启用 512MB swap 空间以辅助编译
    swap_on 512

    print_info "$(t '.nginx.compile.start_compile')"
    # 使用所有 CPU 核心并行编译
    _error_detect make "-j$(nproc)"
}

# =============================================================================
# 函数名称: source_install
# 功能描述: 编译并安装 Nginx。
# 参数: 无
# 返回值: 无 (执行编译和安装过程)
# =============================================================================
function source_install() {
    source_compile || return 1
    local version
    version="$(nginx_candidate_version objs/nginx)" || return 1
    [[ "${version}" == "${NGINX_SOURCE_VERSION#nginx-}" ]] || return 1
    if [[ -x "${NGINX_PATH}/sbin/nginx" ]]; then
        install_changed_nginx_build objs/nginx objs || return 1
        record_nginx_build source "${NGINX_INPUTS}" "${version}"
        return $?
    fi
    print_info "$(t '.nginx.install.start_install')"
    # 确保 nginx 用户和组存在
    if ! id -u nginx &>/dev/null; then
        _error_detect useradd --system --no-create-home --shell /usr/sbin/nologin nginx
    fi
    # 安装失败后不得继续生成服务或上报成功；与编译阶段使用同一错误出口。
    _error_detect make install
    _error_detect mkdir -p /var/log/nginx
    _error_detect chown -R nginx:nginx /var/log/nginx
    _error_detect ln -sf "${NGINX_PATH}/sbin/nginx" /usr/sbin/nginx
    NGINX_CHANGED=1
    record_nginx_build source "${NGINX_INPUTS}" "${version}" || return 1
}

# =============================================================================
# Update on a version, dependency or build-option change. The legacy
# --update --brotli cron entry still respects the saved installation method.
function source_update() {
    local current version
    print_info "$(t '.nginx.update.fetch_versions')"
    resolve_nginx_source_inputs || print_error "$(t '.nginx.update.revision_failed')"
    current="$(nginx_candidate_version "${NGINX_PATH}/sbin/nginx")" || return 1
    if ! _version_ge "${NGINX_SOURCE_VERSION#nginx-}" "${current}" ||
        nginx_build_is_current source "${NGINX_INPUTS}"; then
        print_info "$(t '.nginx.update.unchanged')"
        return 0
    fi
    compile_dependencies || return 1
    compute_nginx_inputs || return 1
    source_compile || return 1
    version="$(nginx_candidate_version objs/nginx)" || return 1
    [[ "${version}" == "${NGINX_SOURCE_VERSION#nginx-}" ]] || return 1
    print_info "$(t '.nginx.update.start_update')"
    install_changed_nginx_build objs/nginx objs ||
        print_error "Failed to validate, install, or reload the compiled Nginx update"
    record_nginx_build source "${NGINX_INPUTS}" "${version}" || return 1
}

# =============================================================================
# 函数名称: purge_nginx
# 功能描述: 完全卸载 Nginx。
# 参数: 无
# 返回值: 无 (执行卸载操作)
# =============================================================================
function purge_nginx() {
    local unit=/etc/systemd/system/nginx.service
    local wants=/etc/systemd/system/multi-user.target.wants/nginx.service
    local load_state active_state saved_unit='' site
    # A managed master can also serve an administrator's sites. Verify them
    # before stopping the service or removing the installation prefix.
    for site in "${NGINX_PATH}"/conf/sites-{available,enabled}/{*,.[!.]*,..?*}; do
        [[ -e "${site}" || -L "${site}" ]] || continue
        if [[ ! -f "${site}" ]] ||
            { [[ -L "${site}" ]] && [[ "$(readlink -f -- "${site}")" != "${NGINX_PATH}/conf/sites-available/${site##*/}" ]]; } ||
            ! nginx_site_has_marker "${site}"; then
            log_error "$(t '.nginx.ownership_conflict') ${site}" >&2
            return 1
        fi
    done
    print_info "$(t '.nginx.purge.start_purge')"
    if [[ -f "${unit}" ]]; then
        saved_unit="$(mktemp "${unit%/*}/.nginx-unit.XXXXXX")" || return 1
        if ! systemctl stop nginx || ! systemctl disable nginx ||
            ! mv -fT -- "${unit}" "${saved_unit}"; then
            rm -f -- "${saved_unit}"
            return 1
        fi
    else
        # Deleting a unit file does not unload a running master. Do not treat
        # a failed systemd query as proof that it has stopped.
        load_state="$(systemctl show -p LoadState --value nginx.service)" || return 1
        active_state="$(systemctl show -p ActiveState --value nginx.service)" || return 1
        [[ "${load_state}" == not-found || "${load_state}" == loaded ]] || return 1
        case "${active_state}" in
        inactive | failed) ;;
        active | reloading | activating | deactivating)
            systemctl stop nginx || return 1
            active_state="$(systemctl show -p ActiveState --value nginx.service)" || return 1
            [[ "${active_state}" == inactive ]] || return 1
            ;;
        *) return 1 ;;
        esac
    fi
    # Keep the complete installation available for retry if systemd fails.
    if ! systemctl daemon-reload; then
        [[ -z "${saved_unit}" ]] || mv -fT -- "${saved_unit}" "${unit}"
        return 1
    fi
    [[ -z "${saved_unit}" ]] || rm -f -- "${saved_unit}" || return 1
    # systemctl disable fails when the unit is gone. Remove only the
    # dangling enable link pointing to this exact managed unit.
    if [[ -L "${wants}" && ! -L "${wants%/*}" &&
        "$(readlink -f -- "${wants}")" == "${unit}" ]]; then
        rm -f -- "${wants}" || return 1
    fi
    rm -rf -- "${NGINX_PATH}" || return 1
    rm -f -- /usr/sbin/nginx /etc/tmpfiles.d/xray-nginx-shm.conf || return 1
    # /var/log/nginx 可能还包含其他实例的日志，保留它。
    print_info "$(t '.nginx.purge.purged')"
}

# =============================================================================
# 函数名称: migrate_nginx_runtime_config
# 功能描述: 迁移旧 Nginx 配置中 BoringSSL 不支持的曲线别名和 OCSP 指令。
# 参数: 无
# 返回值: 无
# =============================================================================
function migrate_nginx_runtime_config() {
    local nginx_conf="${NGINX_PATH}/conf/nginx.conf"
    [[ -f "${nginx_conf}" ]] || return 0

    sed -i \
        -e 's#^\([[:space:]]*\)ssl_ecdh_curve[[:space:]].*secp256r1.*;#\1ssl_ecdh_curve            X25519:prime256v1:secp384r1;#' \
        -e 's|^\([[:space:]]*\)\(ssl_stapling[[:space:]][^;]*;\)|\1# \2|' \
        -e 's|^\([[:space:]]*\)\(ssl_stapling_verify[[:space:]][^;]*;\)|\1# \2|' \
        "${nginx_conf}"
}

# =============================================================================
# 函数名称: systemctl_config_nginx
# 功能描述: 配置 Nginx 的 systemd 服务文件。
# 参数: 无
# 返回值: 无 (创建服务文件并重新加载 systemd)
# =============================================================================
function systemctl_config_nginx() {
    print_info "$(t '.nginx.service.configure')"
    mark_nginx_service_pending || return 1
    migrate_nginx_runtime_config || return 1

    # Persist required restarts before writing the unit or group membership.
    # Otherwise a failure after the write hides the change on the next retry.
    local service state
    if [[ -f /etc/systemd/system/nginx.service ]]; then
        if grep -Eq 'rm[[:space:]]+-rf[[:space:]]+/dev/shm/nginx(/|[[:space:]]|$)|ExecStopPost=.*dev/shm/nginx' /etc/systemd/system/nginx.service ||
            ! grep -Eq '^UMask=0007[[:space:]]*$' /etc/systemd/system/nginx.service ||
            ! grep -Fq -- '-m 2770 /dev/shm/nginx' /etc/systemd/system/nginx.service ||
            ! grep -Fq 'xray-nginx' /etc/systemd/system/nginx.service; then
            mkdir -p -- "${NGINX_PENDING_DIR}/"{nginx,xray} || return 1
        fi
    fi

    # Nginx 与 Xray 通过 /dev/shm/nginx 下的 Unix Socket 通信。共享组和
    # setgid 目录保证双方都能创建或访问 Socket，且重启 Nginx 时不会误删
    # Xray 正在使用的 Socket/lock 文件。
    if ! getent group xray-nginx >/dev/null 2>&1; then
        groupadd -r xray-nginx || return 1
    fi
    if ! id -u nginx >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin nginx || return 1
    fi
    usermod -aG xray-nginx nginx || return 1
    if id -u xray >/dev/null 2>&1; then
        if ! id -nG xray | tr ' ' '\n' | grep -Fxq xray-nginx; then
            mkdir -p -- "${NGINX_PENDING_DIR}/xray" || return 1
        fi
        usermod -aG xray-nginx xray || return 1
    fi

    install -d -o nginx -g xray-nginx -m 2770 /dev/shm/nginx || return 1
    install -d -o nginx -g xray-nginx -m 2770 /dev/shm/nginx/tcmalloc || return 1
    install -d -m 0755 /etc/tmpfiles.d || return 1
    cat >"${TMPFILE_DIR}/xray-nginx-shm.conf" <<EOF || return 1
d /dev/shm/nginx 2770 nginx xray-nginx -
d /dev/shm/nginx/tcmalloc 2770 nginx xray-nginx -
EOF
    install_nginx_file_atomically "${TMPFILE_DIR}/xray-nginx-shm.conf" /etc/tmpfiles.d/xray-nginx-shm.conf 644 || return 1
    systemd-tmpfiles --create /etc/tmpfiles.d/xray-nginx-shm.conf || return 1

    # 使用 here document 创建服务文件内容
    cat >"${TMPFILE_DIR}/nginx.service" <<EOF || return 1
# Managed by Xray-script
[Unit]
Description=The NGINX HTTP and reverse proxy server
After=syslog.target network-online.target remote-fs.target nss-lookup.target
Wants=network-online.target

[Service]
Type=forking
PIDFile=/run/nginx.pid
UMask=0007
# 保留 Xray 创建的 Socket，仅清理 Nginx 自己可能遗留的监听 Socket
ExecStartPre=/usr/bin/install -d -o nginx -g xray-nginx -m 2770 /dev/shm/nginx
ExecStartPre=/usr/bin/install -d -o nginx -g xray-nginx -m 2770 /dev/shm/nginx/tcmalloc
ExecStartPre=/bin/rm -f /dev/shm/nginx/default_backend.sock /dev/shm/nginx/cdn_to_nginx.sock /dev/shm/nginx/xray_reality_to_nginx.sock
# 测试配置文件
ExecStartPre=/usr/sbin/nginx -c /usr/local/nginx/conf/nginx.conf -t -q -g 'daemon on; master_process on;'
# 启动 Nginx
ExecStart=/usr/sbin/nginx -c /usr/local/nginx/conf/nginx.conf -g 'daemon on; master_process on;'
# 重载 Nginx
ExecReload=/usr/sbin/nginx -c /usr/local/nginx/conf/nginx.conf -g 'daemon on; master_process on;' -s reload
# 停止 Nginx
ExecStop=/bin/kill -s QUIT \$MAINPID
TimeoutStopSec=5
KillMode=mixed
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    install_nginx_file_atomically "${TMPFILE_DIR}/nginx.service" /etc/systemd/system/nginx.service 644 || return 1
    systemctl daemon-reload || return 1

    # 旧 unit 的 UMask 只有完整重启 master 才会生效；同时让 Xray 获取新增的
    # supplementary group，并恢复此前因目录/权限问题进入 failed 的服务。
    for service in nginx xray; do
        [[ -d "${NGINX_PENDING_DIR}/${service}" && ! -L "${NGINX_PENDING_DIR}/${service}" ]] || continue
        # A node install activates Xray after generating and testing its new
        # config. Restarting it here would load the stale or deleted JSON.
        if [[ "${service}" == xray ]] && runtime_guard_is_install_step; then
            rmdir -- "${NGINX_PENDING_DIR}/${service}" || return 1
            continue
        fi
        # Do not reactivate a service stopped by the administrator between retries.
        state="$(systemctl show -p ActiveState --value "${service}.service")" || return 1
        case "${state}" in
        active | reloading) systemctl restart "${service}" || return 1 ;;
        failed)
            systemctl reset-failed "${service}" || return 1
            systemctl start "${service}" || return 1
            ;;
        inactive) ;;
        *) return 1 ;;
        esac
        rmdir -- "${NGINX_PENDING_DIR}/${service}" || return 1
    done
    rmdir -- "${NGINX_PENDING_DIR}" || return 1
    print_info "$(t '.nginx.service.complete')"
}

# =============================================================================
# 函数名称: show_help
# 功能描述: 显示脚本使用帮助信息。
# 参数: 无
# 返回值: 无 (打印帮助信息到标准输出并 exit 0)
# =============================================================================
function show_help() {
    # 从 i18n 数据中读取帮助信息的各个部分
    local usage="$(t '.nginx.help.usage' | sed "s|\${script_name}|$0|")"
    local options_title="$(t '.nginx.help.options_title')"
    local opt_install="$(t '.nginx.help.opt_install')"
    local opt_update="$(t '.nginx.help.opt_update')"
    local opt_service_config="$(t '.nginx.help.opt_service_config')"
    local opt_prebuilt="$(t '.nginx.help.opt_prebuilt')"
    local opt_brotli="$(t '.nginx.help.opt_brotli')"
    local opt_purge="$(t '.nginx.help.opt_purge')"
    local opt_help="$(t '.nginx.help.opt_help')"

    # 使用 here document 打印帮助信息
    cat <<EOF
${usage}
${options_title}:
  --install    ${opt_install}
  --update     ${opt_update}
  --service-config ${opt_service_config}
  --prebuilt   ${opt_prebuilt}
  --brotli     ${opt_brotli}
  --purge      ${opt_purge}
  --help       ${opt_help}
EOF
    # 退出脚本，状态码为 0 (成功)
    exit 0
}

# =============================================================================
# 函数名称: main
# 功能描述: 脚本的主入口函数。
#           1. 检查操作系统。
#           2. 解析命令行参数。
#           3. 根据参数执行安装、更新或卸载操作。
# 参数:
#   $@: 所有命令行参数
# 返回值: 无 (协调调用其他函数完成 Nginx 管理)
# =============================================================================
function main() {
    # 加载国际化数据
    load_i18n

    # 初始化 action 变量
    local action=''

    # 使用 while 循环解析命令行参数
    while [[ $# -gt 0 ]]; do
        case "$1" in
        # 处理主要操作参数
        --install | --update | --service-config | --purge)
            action="${1#--}" # 移除 '--' 前缀，获取操作名称
            ;;
        # 使用预编译二进制（从 GitHub Releases 下载）
        --prebuilt)
            IS_PREBUILT='Y'
            ;;
        # 处理 Brotli 选项
        --brotli)
            IS_ENABLE_BROTLI='Y' # 设置启用 Brotli 的标志
            ;;
        # 处理帮助选项
        --help)
            show_help # 显示帮助信息并退出
            ;;
        # 处理无效选项
        *)
            print_error "$(t '.nginx.main.invalid_option' | sed "s|\${option}|$1|")"
            ;;
        esac
        shift # 移动到下一个参数
    done

    # Direct invocations (including legacy cron jobs) share handler.sh's lock.
    # Nested calls reuse the verified descriptor until this process exits.
    if [[ -n "${action}" ]]; then
        [[ -d "${SCRIPT_CONFIG_DIR}" ]] || mkdir -m 700 -- "${SCRIPT_CONFIG_DIR}" || return 1
        runtime_guard_acquire_lock || return 1
    fi

    # Cron and direct invocations must use the same protocol guard, version
    # write and purge cleanup as the menu. The handler calls back with the
    # verified lock descriptor, so only the outer invocation delegates.
    if [[ ( "${action}" == update || "${action}" == purge ) && -f "${SCRIPT_CONFIG_PATH}" &&
        "${_XRAY_RUNTIME_GUARD_LOCK_INHERITED:-0}" != 1 && -f "${PROJECT_ROOT}/core/handler.sh" ]]; then
        local -a options=()
        [[ "${IS_PREBUILT}" != Y || "${action}" != update ]] || options+=(--prebuilt)
        _XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD="${_XRAY_RUNTIME_GUARD_LOCK_FD}" \
            bash "${PROJECT_ROOT}/core/handler.sh" "--nginx-${action}" "${options[@]}"
        return $?
    fi

    # Check mktemp itself. A declaration with command substitution would hide
    # its failure and make service-file staging resolve to the filesystem root.
    case "${action}" in
    install|update|service-config)
        if [[ -z "${TMPFILE_DIR}" ]]; then
            TMPFILE_DIR="$(mktemp -d -- "${PROJECT_ROOT}/nginxtemp.XXXXXXXX")" || return 1
            [[ -n "${TMPFILE_DIR}" && -d "${TMPFILE_DIR}" ]] || return 1
        fi
        ;;
    esac
    # 根据解析出的 action 执行相应的操作。
    # 系统版本检查只挡编译/安装：--help、--purge、--service-config 在不被支持的
    # 系统上仍应可用，否则用户连卸载旧 Nginx 都做不到。
    case "${action}" in
    install) require_managed_nginx install || return 1 ;;
    purge) require_managed_nginx owned || return 1 ;;
    service-config)
        require_managed_nginx owned && nginx_candidate_version /usr/sbin/nginx >/dev/null || return 1
        ;;
    update)
        # Repair a previous partial update before the build cache or a network
        # failure can short-circuit this run. The first install may lack a unit.
        if [[ -d "${NGINX_PENDING_DIR}" && ! -L "${NGINX_PENDING_DIR}" ]]; then
            require_managed_nginx owned && nginx_candidate_version /usr/sbin/nginx >/dev/null &&
                [[ -f "${NGINX_PATH}/conf/nginx.conf" ]] || return 1
            systemctl_config_nginx || return 1
        fi
        require_managed_nginx || return 1
        ;;
    esac
    case "${action}" in
    install)
        check_os || return 1
        if [[ "${IS_PREBUILT}" =~ ^[Yy]$ ]]; then
            prebuilt_install || return $?
        else
            compile_dependencies || return 1
            source_install || return 1
        fi
        ;;
    update)
        check_os || return 1
        local method
        method="$(nginx_build_method)" || return 1
        if [[ "${IS_PREBUILT}" =~ ^[Yy]$ || "${method}" == prebuilt ]]; then
            IS_PREBUILT=Y
            prebuilt_install || return $?
        else
            source_update || return 1
        fi
        ;;
    service-config)
        systemctl_config_nginx || return 1
        ;;
    purge)
        purge_nginx || return 1
        ;;
    esac
    if [[ "${action}" == install || ( "${action}" == update && -d "${NGINX_PENDING_DIR}" ) ]]; then
        systemctl_config_nginx || return 1
        if [[ "${IS_PREBUILT}" == Y && "${NGINX_CHANGED}" == 1 ]]; then
            print_info "$(t '.nginx.prebuilt.install_ok')"
        fi
    fi
}

# --- 脚本执行入口 ---
# 调用 main 函数，并将所有命令行参数传递给它
main "$@"
