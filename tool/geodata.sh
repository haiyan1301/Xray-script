#!/usr/bin/env bash

set -Eeuo pipefail

XRAY_DIR="${XRAY_DIR_OVERRIDE:-/usr/local/share/xray}"

SCRIPT_CONFIG_PATH="${SCRIPT_CONFIG_PATH:-${HOME}/.xray-script/config.json}"
# Cron must not restart Xray in the middle of install, purge or rollback.
# A manual tool-only installation without a script state keeps its own lock.
if [[ -f "${SCRIPT_CONFIG_PATH}" ]]; then
    source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/runtime-guard.sh"
    runtime_guard_acquire_lock
fi
GITHUB_PROXY_PREFIX=''
if [[ -z "${GEOIP_URL_OVERRIDE:-}" && -z "${GEOSITE_URL_OVERRIDE:-}" &&
    -f "${SCRIPT_CONFIG_PATH}" ]] && command -v jq >/dev/null 2>&1; then
    if [[ "$(jq -r '.xray.githubProxy // "n"' "${SCRIPT_CONFIG_PATH}" 2>/dev/null || printf 'n')" == 'y' ]]; then
        GITHUB_PROXY_PREFIX='https://gh-proxy.com/'
    fi
fi

GEOIP_URL="${GEOIP_URL_OVERRIDE:-${GITHUB_PROXY_PREFIX}https://github.com/Loyalsoldier/v2ray-rules-dat/raw/release/geoip.dat}"
GEOSITE_URL="${GEOSITE_URL_OVERRIDE:-${GITHUB_PROXY_PREFIX}https://github.com/Loyalsoldier/v2ray-rules-dat/raw/release/geosite.dat}"
GEOIP_SHA256_URL="${GEOIP_SHA256_URL_OVERRIDE:-}"
GEOSITE_SHA256_URL="${GEOSITE_SHA256_URL_OVERRIDE:-}"
if [[ -z "${GEOIP_SHA256_URL}" && -z "${GEOIP_URL_OVERRIDE:-}" ]]; then
    GEOIP_SHA256_URL="${GEOIP_URL}.sha256sum"
fi
if [[ -z "${GEOSITE_SHA256_URL}" && -z "${GEOSITE_URL_OVERRIDE:-}" ]]; then
    GEOSITE_SHA256_URL="${GEOSITE_URL}.sha256sum"
fi

function verify_geodata_sha256() {
    local data_file="$1"
    local sha_url="$2"
    local sha_file="${data_file}.sha256sum"
    local expected_sha='' actual_sha=''

    [[ -n "${sha_url}" ]] || return 0
    curl -fsSL --connect-timeout 15 --max-time 60 --retry 3 -o "${sha_file}" "${sha_url}"
    expected_sha="$(awk 'NF {print $1; exit}' "${sha_file}")"
    if [[ ! "${expected_sha}" =~ ^[0-9a-fA-F]{64}$ ]]; then
        printf 'Invalid GeoData SHA-256 checksum format from %s\n' "${sha_url}" >&2
        return 1
    fi
    actual_sha="$(sha256sum "${data_file}" | awk '{print $1}')"
    if [[ "${actual_sha,,}" != "${expected_sha,,}" ]]; then
        printf 'GeoData SHA-256 mismatch for %s\n' "$(basename -- "${data_file}")" >&2
        return 1
    fi
}

mkdir -p -- "${XRAY_DIR}"
command -v flock >/dev/null 2>&1 || { echo "flock is required for GeoData updates." >&2; exit 1; }
# Cron and manual updates share one transaction. Keep the lock inode in place;
# unlinking it would let a third updater lock a different inode concurrently.
exec {geodata_lock_fd}>"${XRAY_DIR}/.geodata.lock"
if ! flock -n "${geodata_lock_fd}"; then
    echo "Another GeoData update is in progress." >&2
    exit 1
fi
for target in "${XRAY_DIR}/geoip.dat" "${XRAY_DIR}/geosite.dat"; do
    if [[ -L "${target}" || ( -e "${target}" && ! -f "${target}" ) ]]; then
        printf 'Refusing to replace non-regular GeoData path %s\n' "${target}" >&2
        exit 1
    fi
done
temp_dir="$(mktemp -d "${XRAY_DIR}/.geodata.XXXXXX")"
geoip_existed=0
geosite_existed=0
replacement_started=0
commit_complete=0
xray_was_active=0

function restore_geodata() {
    local restore_status=0
    if [[ "${geoip_existed}" -eq 1 ]]; then
        cp -p --remove-destination -T -- "${temp_dir}/geoip.dat.old" "${XRAY_DIR}/geoip.dat" || restore_status=1
    else
        rm -f -- "${XRAY_DIR}/geoip.dat" || restore_status=1
    fi
    if [[ "${geosite_existed}" -eq 1 ]]; then
        cp -p --remove-destination -T -- "${temp_dir}/geosite.dat.old" "${XRAY_DIR}/geosite.dat" || restore_status=1
    else
        rm -f -- "${XRAY_DIR}/geosite.dat" || restore_status=1
    fi
    if [[ "${xray_was_active}" -eq 1 ]]; then
        systemctl restart xray >/dev/null 2>&1 || restore_status=1
    fi
    return "${restore_status}"
}

function cleanup_geodata_transaction() {
    local status="$1"
    local cleanup_temp=1

    trap - EXIT HUP INT TERM
    if [[ "${status}" -ne 0 && "${replacement_started}" -eq 1 && "${commit_complete}" -eq 0 ]]; then
        if ! restore_geodata; then
            cleanup_temp=0
            printf 'GeoData rollback failed; recovery files retained at: %s\n' "${temp_dir}" >&2
        fi
    fi
    if [[ "${cleanup_temp}" -eq 1 ]]; then
        rm -rf -- "${temp_dir}"
    fi
    exit "${status}"
}
trap 'cleanup_geodata_transaction "$?"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

curl -fsSL --connect-timeout 15 --max-time 300 --retry 3 -o "${temp_dir}/geoip.dat.new" "${GEOIP_URL}"
curl -fsSL --connect-timeout 15 --max-time 300 --retry 3 -o "${temp_dir}/geosite.dat.new" "${GEOSITE_URL}"
[[ -s "${temp_dir}/geoip.dat.new" && -s "${temp_dir}/geosite.dat.new" ]]
verify_geodata_sha256 "${temp_dir}/geoip.dat.new" "${GEOIP_SHA256_URL}"
verify_geodata_sha256 "${temp_dir}/geosite.dat.new" "${GEOSITE_SHA256_URL}"
# 显式赋予 0644，避免 root 的严格 umask (如 077) 导致非 root 的 xray 服务无法读取数据文件。
chmod 0644 -- "${temp_dir}/geoip.dat.new" "${temp_dir}/geosite.dat.new"

if [[ -f "${XRAY_DIR}/geoip.dat" ]]; then
    cp -p -- "${XRAY_DIR}/geoip.dat" "${temp_dir}/geoip.dat.old"
    geoip_existed=1
fi
if [[ -f "${XRAY_DIR}/geosite.dat" ]]; then
    cp -p -- "${XRAY_DIR}/geosite.dat" "${temp_dir}/geosite.dat.old"
    geosite_existed=1
fi
systemctl -q is-active xray && xray_was_active=1 || true

replacement_started=1
mv -fT -- "${temp_dir}/geoip.dat.new" "${XRAY_DIR}/geoip.dat"
mv -fT -- "${temp_dir}/geosite.dat.new" "${XRAY_DIR}/geosite.dat"
if [[ "${xray_was_active}" -eq 1 ]]; then
    systemctl restart xray
    systemctl -q is-active xray
fi
commit_complete=1
