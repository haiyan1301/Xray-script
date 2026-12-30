#!/usr/bin/env bash
set -euo pipefail

readonly SOURCE_DIR="$(cd -P -- "$(dirname -- "$0")" && pwd -P)"
readonly INSTALL_DIR="/usr/local/etc/xray-lan"
readonly NET_SCRIPT="/usr/local/libexec/xray-lan-net"
readonly UNIT_FILE="/etc/systemd/system/xray-lan.service"

[[ ${EUID} -eq 0 ]] || { echo "Run this installer as root." >&2; exit 1; }

function check_xray_min_version() {
    local xray_bin="$1" version_output version_line major minor patch
    version_output="$("${xray_bin}" version 2>/dev/null || true)"
    version_line="${version_output%%$'\n'*}"
    if [[ "${version_line}" =~ [Vv]?([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
        major=$((10#${BASH_REMATCH[1]}))
        minor=$((10#${BASH_REMATCH[2]}))
        patch=$((10#${BASH_REMATCH[3]}))
        if ((major < 26 || (major == 26 && minor < 5) || (major == 26 && minor == 5 && patch < 3))); then
            echo "Xray-core >= v26.5.3 is required (found ${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.${BASH_REMATCH[3]})." >&2
            return 1
        fi
    fi
    return 0
}

function stop_edge_if_active() {
    local status
    if systemctl is-active --quiet xray-lan.service; then
        systemctl stop xray-lan.service
    else
        status=$?
        # Only inactive and unknown units are safe to treat as stopped.
        [[ "${status}" == 3 || "${status}" == 4 ]]
    fi
}

function uninstall_edge() {
    local backup_dir
    if [[ -e "${UNIT_FILE}" || -L "${UNIT_FILE}" ]]; then
        systemctl disable --now xray-lan.service || return 1
    else
        stop_edge_if_active || return 1
    fi
    # 服务此前已停止或启动失败时 ExecStopPost 不会触发，卸载前显式清理残留路由/防火墙/sysctl。
    if [[ -x "${NET_SCRIPT}" && -r "${INSTALL_DIR}/site.json" ]]; then
        "${NET_SCRIPT}" stop || return 1
    fi
    rm -f "${UNIT_FILE}" "${NET_SCRIPT}"
    rm -rf "${INSTALL_DIR}"
    for backup_dir in "${INSTALL_DIR}".bak.*; do
        [[ -d "${backup_dir}" && ! -L "${backup_dir}" &&
            "${backup_dir#"${INSTALL_DIR}.bak."}" =~ ^[0-9]{8}_[0-9]{6}$ && -f "${backup_dir}/site.json" ]] || continue
        rm -rf -- "${backup_dir}"
    done
    systemctl daemon-reload
    echo "Xray LAN edge removed."
}

if [[ "${1:-}" == "uninstall" ]]; then
    uninstall_edge
    exit 0
fi

for command_name in xray jq ip awk systemctl; do
    command -v "${command_name}" >/dev/null 2>&1 || { echo "Missing command: ${command_name}" >&2; exit 1; }
done
[[ -c /dev/net/tun ]] || { echo "/dev/net/tun is unavailable." >&2; exit 1; }

XRAY_BIN="$(command -v xray)"
check_xray_min_version "${XRAY_BIN}"

SITE_MODE="$(jq -r '.mode // "host"' "${SOURCE_DIR}/site.json")"
if [[ "${SITE_MODE}" == "gateway" ]]; then
    command -v sysctl >/dev/null 2>&1 || { echo "Gateway mode requires sysctl." >&2; exit 1; }
    if ! command -v iptables >/dev/null 2>&1 &&
        ! command -v nft >/dev/null 2>&1 &&
        ! command -v firewall-cmd >/dev/null 2>&1; then
        echo "Gateway mode requires iptables, nft, or firewall-cmd." >&2
        exit 1
    fi
fi

# Xray 默认 -format=auto 依赖文件扩展名识别格式，必须保留 .json 后缀并显式指定 -format json。
TEST_CONFIG="$(mktemp "${TMPDIR:-/tmp}/xray-lan-test.XXXXXX.json")"
trap 'rm -f "${TEST_CONFIG}"' EXIT
jq '(.inbounds[] | select(.protocol == "tun") | .settings.name) = "xraytest0"' "${SOURCE_DIR}/config.json" >"${TEST_CONFIG}"
"${XRAY_BIN}" run -test -format json -config "${TEST_CONFIG}"
rm -f "${TEST_CONFIG}"
trap - EXIT

if [[ -d "${INSTALL_DIR}" ]]; then
    stop_edge_if_active
    # 若旧服务此前异常退出或已停止，覆盖 site.json 前先按旧配置清理残留转发规则与路由。
    if [[ -x "${NET_SCRIPT}" && -r "${INSTALL_DIR}/site.json" ]]; then
        "${NET_SCRIPT}" stop || exit 1
    fi
    cp -a "${INSTALL_DIR}" "${INSTALL_DIR}.bak.$(date +%Y%m%d_%H%M%S)"
fi
install -d -m 700 "${INSTALL_DIR}"
# /usr/local/libexec 是发行版共享目录：install -d -m 会把已存在目录也 chmod 成 700，
# 影响同机其它服务。只在缺失时按 0755 创建，已存在则保持原权限。
if [[ ! -d /usr/local/libexec ]]; then
    install -d -m 755 /usr/local/libexec
fi
install -m 600 "${SOURCE_DIR}/config.json" "${INSTALL_DIR}/config.json"
install -m 600 "${SOURCE_DIR}/site.json" "${INSTALL_DIR}/site.json"
install -m 755 "${SOURCE_DIR}/xray-lan-net.sh" "${NET_SCRIPT}"
while IFS= read -r unit_line || [[ -n "${unit_line}" ]]; do
    printf '%s\n' "${unit_line//@XRAY_BIN@/${XRAY_BIN}}"
done <"${SOURCE_DIR}/xray-lan.service" >"${UNIT_FILE}"
chmod 644 "${UNIT_FILE}"

systemctl daemon-reload
systemctl enable xray-lan.service
systemctl restart xray-lan.service
systemctl --no-pager --full status xray-lan.service || true
echo "Xray LAN edge installed."
