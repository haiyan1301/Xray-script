#!/usr/bin/env bash

# VLESS Encryption pairs printed by xray vlessenc. The public and private
# halves have different lengths for ML-KEM-768. Keep existing X25519 pairs.
function valid_vless_public_key() {
    [[ "$1" =~ ^mlkem768x25519plus\.native\.[01]rtt\.([A-Za-z0-9_-]{43}|[A-Za-z0-9_-]{1579})$ ]]
}

function valid_vless_key_pair() {
    local private="$1" public="$2"
    valid_vless_public_key "${public}" || return 1
    [[ "${private}" =~ ^mlkem768x25519plus\.native\.[0-9]+s\.[A-Za-z0-9_-]+$ ]] || return 1
    private="${private##*.}"
    public="${public##*.}"
    [[ ( "${#private}" == 86 && "${#public}" == 1579 ) ||
        ( "${#private}" == 43 && "${#public}" == 43 ) ]] && [[ "${private}" != "${public}" ]]
}

function xdns_tool() {
    python3 "${PROJECT_ROOT}/lib/xdns.py" "$@"
}

function read_mkcp_transport() {
    local answer parsed_answer domain raw_domain family addresses pid=0
    unset 'CONFIG_DATA[xdns]'
    while true; do
        log_config_prompt "$(t '.handler.xdns.prompt')"
        answer="$(read_line_or_abort)" || return 1
        if parsed_answer="$(parse_yes_no "${answer}" n)"; then
            break
        fi
        log_tip "$(t '.handler.xdns.invalid_choice')" >&2
    done
    [[ "${parsed_answer}" == 'y' ]] || return 0
    if port_in_list 53 "$@" || port_in_list '53/udp' "$@"; then
        log_error "$(t '.handler.xdns.busy')" >&2
        return 1
    fi
    if [[ -r "${XRAY_CONFIG_PATH}" ]] && jq -e '
        any(.inbounds[]?; .port == 53 and .streamSettings.network == "kcp")
    ' "${XRAY_CONFIG_PATH}" >/dev/null; then
        pid="$(systemctl show -p MainPID --value xray 2>/dev/null)" || pid=0
        [[ "${pid}" =~ ^[0-9]+$ && "/proc/${pid}/exe" -ef "${XRAY_BIN_PATH}" ]] || pid=0
    fi
    if ! xdns_tool port "${pid}"; then
        log_error "$(t '.handler.xdns.busy')" >&2
        return 1
    fi
    while true; do
        log_config_prompt "$(t '.handler.xdns.domain') ($(t '.handler.common.cancel_hint')): "
        raw_domain="$(read_line_or_abort)" || return 1
        [[ "${raw_domain}" == '0' || "${raw_domain}" == '!q' ]] && return 1
        if ! domain="$(xdns_tool domain "${raw_domain}")"; then
            log_tip "$(t '.handler.xdns.bad_domain')" >&2
            continue
        fi
        log_config "$(t '.handler.xdns.checking')" >&2
        if ! probe_public_ip ||
            ! family="$(xdns_tool delegation "${domain}" "${PUBLIC_IPV4}" "${PUBLIC_IPV6}")" ||
            [[ "${family}" != 4 && "${family}" != 6 ]]; then
            log_tip "$(t '.handler.xdns.no_delegation')" >&2
            continue
        fi
        break
    done
    while true; do
        log_config_prompt "$(t '.handler.xdns.resolvers') ($(t '.handler.common.cancel_hint')): "
        addresses="$(read_line_or_abort)" || return 1
        [[ "${addresses}" == '0' || "${addresses}" == '!q' ]] && return 1
        if CONFIG_DATA['xdns']="$(xdns_tool options "${domain}" "${addresses}" "${family}")"; then
            break
        fi
        log_tip "$(t '.handler.xdns.bad_resolver')" >&2
    done
    if jq -e 'any(.resolvers[]; startswith("tcp://"))' <<<"${CONFIG_DATA[xdns]}" >/dev/null; then
        log_warn "$(t '.handler.xdns.tcp_warning')" >&2
    fi
    CONFIG_DATA['port']=53
}

function script_uses_xdns() {
    jq -e '.xray | if ((.tag // "") | ascii_downcase) == "multi" then .nodes[]? else . end |
        select(.xdns != null)' <<<"${SCRIPT_CONFIG}" >/dev/null
}

# The installer can restart an existing service. Gate a version switch before
# running it, then verify the installed binary again before building a listener.
function xdns_authorize_version() {
    local version="${1#v}" interactive="$2" revision="${3:-}" date_code answer
    if [[ ! "${version}" =~ ^([0-9]{1,2})\.([0-9]{1,2})\.([0-9]{1,2})([-+].*)?$ ]]; then
        log_error "$(t '.handler.xdns.unsupported')" >&2
        return 1
    fi
    date_code=$((10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[2]} * 100 + 10#${BASH_REMATCH[3]}))
    if ((date_code < 261021)); then
        log_error "$(t '.handler.xdns.unsupported')" >&2
        return 1
    fi
    # XTLS/Xray-core#7507 (ded8443) landed on 2026-11-27. The verified
    # post-fix main build still identifies itself as version 26.11.9.
    if ((date_code > 261127)) || [[ "${revision}" == ded8443 || "${revision}" == 8822721 ]]; then
        # A future downgrade to an affected release needs fresh consent.
        SCRIPT_CONFIG="$(jq 'del(.xray.xdnsRiskAcceptedVersion)' <<<"${SCRIPT_CONFIG}")" || return 1
        return 0
    fi
    if jq -e --arg version "v${version}" '.xray.xdnsRiskAcceptedVersion == $version' <<<"${SCRIPT_CONFIG}" >/dev/null; then
        return 0
    fi
    log_warn "Xray v${version} $(t '.handler.xdns.risk')" >&2
    [[ "${interactive}" == y ]] || return 1
    log_config_prompt "$(t '.handler.xdns.accept') "
    answer="$(read_line_or_abort)" || return 1
    [[ "${answer}" == YES ]] || return 1
    SCRIPT_CONFIG="$(jq --arg version "v${version}" '.xray.xdnsRiskAcceptedVersion = $version' <<<"${SCRIPT_CONFIG}")" || return 1
}

function prepare_xdns_runtime() {
    local interactive="$1" statement version revision features
    script_uses_xdns || return 0
    # The runtime drift guard must reconstruct the prior file, including
    # whichever optional fields the previous binary understood.
    if [[ "${_XRAY_RUNTIME_GUARD_DRY_RUN:-0}" == 1 && "${_XRAY_GENERATE_ONLY:-0}" == 1 ]]; then
        return 0
    fi
    if ! statement="$("${XRAY_BIN_PATH}" version 2>/dev/null)" ||
        ! features="$(xdns_tool features "${XRAY_BIN_PATH}")"; then
        log_error "$(t '.handler.xdns.unsupported')" >&2
        return 1
    fi
    version="$(awk 'NR == 1 && $1 == "Xray" {print $2}' <<<"${statement}")"
    revision="$(sed -nE '1s/^Xray [^ ]+ \(.*\) ([[:xdigit:]]{7}) \(.*/\1/p' <<<"${statement}")"
    xdns_authorize_version "${version}" "${interactive}" "${revision}" || return 1
    SCRIPT_CONFIG="$(jq --argjson features "${features}" '
        def update_mask: if .xdns != null then .xdns |= (del(.alphabet) + $features) else . end;
        .xray |= (if ((.tag // "") | ascii_downcase) == "multi" then .nodes |= map(update_mask) else update_mask end)
    ' <<<"${SCRIPT_CONFIG}")" || return 1
}

function mkcp_inbound_settings() {
    local node="$1" data
    if jq -e '.xdns != null' <<<"${node}" >/dev/null; then
        if ! data="$(jq -ce 'select(.port == 53 and (.kcp // "") == "") | .xdns' <<<"${node}")" ||
            ! data="$(xdns_tool streams <<<"${data}")"; then
            log_error "$(t '.handler.xdns.invalid_state')" >&2
            return 1
        fi
        jq -ce '{listen, streamSettings: .server}' <<<"${data}"
    else
        local seed
        seed="$(jq -er '.kcp | select(type == "string" and length > 0)' <<<"${node}")" || return 1
        jq -ce --arg seed "${seed}" '.inbounds[1] | {listen, streamSettings} |
            .streamSettings.finalmask.udp[0].settings.value = $seed' "${SCRIPT_XRAY_DIR}/mKCP.json"
    fi
}
