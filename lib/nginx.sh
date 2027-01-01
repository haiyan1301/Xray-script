#!/usr/bin/env bash
# The unit, command link and server must agree on one installation. Never
# opportunistically adopt another package's nginx service, even when inactive.

function nginx_candidate_version() {
    local binary="$1" output version flag
    if ! output="$("${binary}" -V 2>&1)"; then
        printf '%s\n' "${output}" >&2
        return 1
    fi
    version="$(sed -n 's#^nginx version: nginx/\([0-9.]*\)$#\1#p' <<<"${output}")"
    [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    local args=" ${output##*configure arguments: } "
    for flag in --prefix=/usr/local/nginx --with-stream --with-stream_ssl_preread_module \
        --with-http_ssl_module --with-http_v2_module --with-http_v3_module --with-google_perftools_module; do
        [[ "${args}" == *" ${flag} "* ]] || return 1
    done
    [[ "${args}" != *' --conf-path='* || "${args}" == *' --conf-path=/usr/local/nginx/conf/nginx.conf '* ]] || return 1
    printf '%s\n' "${version}"
}

function nginx_unit_is_managed() {
    local unit="$1" command suffix
    [[ -f "${unit}" && ! -L "${unit}" ]] || return 1
    # Recognize only the script's legacy or explicit-config command pair.
    # Legacy units (before the shared-socket migration) do not reference the
    # xray-nginx group; they are migrated later by systemctl_config_nginx.
    grep -Fq '/dev/shm/nginx' "${unit}" || return 1
    [[ "$(grep -Ec '^[[:space:]]*(ExecStart|ExecReload)[[:space:]]*=' "${unit}")" == 2 ]] || return 1
    for suffix in '' ' -c /usr/local/nginx/conf/nginx.conf'; do
        command="/usr/sbin/nginx${suffix} -g 'daemon on; master_process on;'"
        if grep -Fxq "ExecStart=${command}" "${unit}" &&
            grep -Fxq "ExecReload=${command} -s reload" "${unit}"; then
            return 0
        fi
    done
    return 1
}

function nginx_layout_matches() {
    local phase="$1" prefix=/usr/local/nginx command=/usr/sbin/nginx
    local pending="${prefix}/.xray-script-service-pending"
    local unit="${NGINX_SERVICE_PATH:-/etc/systemd/system/nginx.service}"
    local conf="${NGINX_CONFIG_DIR:-/usr/local/nginx/conf}" resolved fragment overrides path
    [[ "${conf}" == "${prefix}/conf" && "${unit}" == /etc/systemd/system/nginx.service ]] || return 1
    for path in "${prefix}" "${prefix}/sbin" "${prefix}/sbin/nginx" "${conf}" "${conf}/nginx.conf" \
        "${conf}/sites-available" "${conf}/sites-enabled" "${conf}/modules-enabled" \
        "${conf}/conf.d" "${conf}/nginxconfig.io" "${conf}/web" "${conf}/certs" "${unit}"; do
        [[ ! -L "${path}" ]] || return 1
    done
    resolved="$(type -P nginx 2>/dev/null)" || resolved=''
    [[ -z "${resolved}" || "${resolved}" -ef "${prefix}/sbin/nginx" ]] || return 1
    if [[ -e "${command}" || -L "${command}" ]]; then
        [[ -L "${command}" && "$(readlink -f -- "${command}")" == "${prefix}/sbin/nginx" ]] || return 1
    elif [[ "${phase}" != install || -e "${prefix}/sbin/nginx" || -e "${conf}/nginx.conf" ]]; then
        return 1
    fi
    if [[ -e "${unit}" ]]; then
        nginx_unit_is_managed "${unit}" || return 1
    elif [[ ( "${phase}" == owned || ( "${phase}" == install && -d "${pending}" && ! -L "${pending}" ) ) &&
        ! -e /lib/systemd/system/nginx.service &&
        ! -e /usr/lib/systemd/system/nginx.service && ! -e /etc/init.d/nginx ]] &&
        nginx_candidate_version "${prefix}/sbin/nginx" >/dev/null 2>&1; then
        # The script-built binary is present but its unit was removed: allow
        # --service-config to recreate it and --purge to clean up. An interrupted
        # first install can also retry its own pending service configuration.
        :
    elif [[ "${phase}" != install || -e /lib/systemd/system/nginx.service ||
        -e /usr/lib/systemd/system/nginx.service || -e /etc/init.d/nginx || -e "${conf}/nginx.conf" ]]; then
        return 1
    fi
    fragment="$(systemctl show -p FragmentPath --value nginx.service 2>/dev/null)" || return 1
    overrides="$(systemctl show -p DropInPaths --value nginx.service 2>/dev/null)" || return 1
    [[ ( -z "${fragment}" || "${fragment}" == "${unit}" ) && -z "${overrides}" ]] || return 1
    if [[ "${phase}" == runtime ]]; then
        [[ -f "${conf}/nginx.conf" ]] && nginx_candidate_version "${command}" >/dev/null || return 1
    fi
    return 0
}

function require_managed_nginx() {
    nginx_layout_matches "${1:-runtime}" && return 0
    log_error "$(t '.nginx.ownership_conflict')" >&2
    return 1
}

function nginx_site_has_marker() {
    [[ "$(head -n 1 -- "$1" | tr -d '\r')" == '# xray_script' ]]
}

# An enabled site can be a regular file (old releases) or a link to the
# corresponding file in sites-available. Never unlink a foreign target.
function nginx_site_is_managed() {
    local domain="$1" base="${NGINX_CONFIG_DIR}" enabled available
    valid_domain_filename "${domain}" || return 1
    enabled="${base}/sites-enabled/${domain}.conf"
    available="${base}/sites-available/${domain}.conf"
    [[ ! -L "${base}/sites-enabled" && ! -L "${base}/sites-available" && ! -L "${available}" ]] || return 1
    if [[ -L "${enabled}" ]]; then
        [[ "$(readlink -f -- "${enabled}")" == "${available}" ]] || return 1
    fi
    [[ -f "${enabled}" ]] && nginx_site_has_marker "${enabled}"
}

function nginx_site_can_replace() {
    local domain="$1" available="${NGINX_CONFIG_DIR}/sites-available/$1.conf"
    local enabled="${NGINX_CONFIG_DIR}/sites-enabled/$1.conf"
    [[ -n "${domain}" ]] || return 0
    valid_domain_filename "${domain}" || return 1
    [[ ! -L "${NGINX_CONFIG_DIR}" && ! -L "${NGINX_CONFIG_DIR}/sites-available" && ! -L "${NGINX_CONFIG_DIR}/sites-enabled" &&
        ! -L "${NGINX_CONFIG_DIR}/certs" && ! -L "${NGINX_CONFIG_DIR}/certs/${domain}" &&
        ! -L "${available}" ]] || return 1
    if [[ -e "${available}" ]]; then
        [[ -f "${available}" ]] && nginx_site_has_marker "${available}" || return 1
    fi
    if [[ -e "${enabled}" || -L "${enabled}" ]]; then
        nginx_site_is_managed "${domain}" || return 1
    fi
    return 0
}

# A retained front end still needs renewal callbacks after Xray is removed.
# For pre-marker installations, require a managed enabled site as evidence.
function protocol_tag_with_retained_nginx() {
    local state="$1" tag cdn
    tag="$(jq -r 'if (.xray.tag // "") != "" then .xray.tag
        elif (.nginx.retainedTag | IN("cdn","sni")) then .nginx.retainedTag
        else "" end' <<<"${state}")" || return 1
    if [[ -z "${tag}" ]]; then
        cdn="$(jq -r '.nginx.cdn // ""' <<<"${state}")" || return 1
        if [[ -n "${cdn}" ]] && nginx_site_is_managed "${cdn}" && nginx_layout_matches owned; then
            tag=cdn
            if jq -e '(.nginx.domain // "") != ""' <<<"${state}" >/dev/null; then
                tag=sni
            fi
        fi
    fi
    printf '%s\n' "${tag}"
}
