"""Exercise real handler functions with temporary state and no live services."""

from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SETUP = r"""
set -eo pipefail
mkdir -p "$HOME/.xray-script" "$HOME/nginx"/{modules-enabled,conf.d,certs,sites-available,sites-enabled}
cp config.json "$HOME/.xray-script/config.json"
source core/handler.sh
load_i18n() { :; }
t() { echo "$1"; }
log_config() { :; }
log_config_prompt() { :; }
sync() { :; }
systemctl() { return 1; }
ufw() { echo 'Status: inactive'; }
firewall_detect_backend() { return 1; }
handler_ssl_install() { return 1; }
exec_ssl() { echo "$*" >> "$HOME/ssl"; return 1; }
"""


class LifecycleTests(unittest.TestCase):
    def shell(self, body):
        with tempfile.TemporaryDirectory() as home:
            env = dict(HOME=home, TMPDIR=home, PATH="/usr/local/bin:/usr/bin:/bin",
                       XRAY_BIN_PATH_OVERRIDE=f"{home}/xray", XRAY_CONFIG_PATH_OVERRIDE=f"{home}/runtime",
                       NGINX_CONFIG_DIR_OVERRIDE=f"{home}/nginx", NGINX_SERVICE_PATH_OVERRIDE=f"{home}/unit",
                       CDN_XRAY_CERT_DIR_OVERRIDE=f"{home}/cdn")
            result = subprocess.run(["bash", "-c", SETUP + body], env=env, cwd=ROOT, timeout=40,
                                    stdin=subprocess.DEVNULL, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

    def test_geodata_cron_and_uninstall_only_recognize_exact_owned_jobs(self):
        self.shell(r"""
export XRAY_DIR_OVERRIDE="$HOME/assets" GEOIP_URL_OVERRIDE=ip GEOSITE_URL_OVERRIDE=site
curl() {
    [[ "$SCRIPT_CONFIG_PATH" == "$HOME/.xray-script/config.json" ]] || return 1
    while [[ $# -gt 0 && "$1" != -o ]]; do shift; done
    echo "$3" > "$2"
    if [[ -e "$HOME/edit" ]]; then echo manual >> "$HOME/cron"; fi
}
export -f curl systemctl
crontab() { case "$1" in -l) cat "$HOME/cron";; -) cat > "$HOME/cron";; *) return 2;; esac; }
printf '%s\n' "# $GEODATA_PATH" "0 2 * * * cp $GEODATA_PATH /backup" \
    "30 6 * * * bash $GEODATA_PATH --local" > "$HOME/other"
cp "$HOME/other" "$HOME/cron"
jq '.xray.version="v26.12.22"' config.json > "$SCRIPT_CONFIG_PATH"
main --geodata-cron 2>"$HOME/log"
if grep -q 'readonly variable' "$HOME/log"; then exit 1; fi
[[ "$(cat "$HOME/assets/geoip.dat")" == ip && "$(cat "$HOME/assets/geosite.dat")" == site ]]
grep -Fxq "30 6 * * * bash $GEODATA_PATH >/dev/null 2>&1" "$HOME/cron"
if bash "$GEODATA_PATH"; then exit 2; fi
main --geodata-cron
cmp "$HOME/other" "$HOME/cron"
echo "30 6 * * * $GEODATA_PATH >/dev/null 2>&1" >> "$HOME/cron"
cleanup_xray_managed_crons
cmp "$HOME/other" "$HOME/cron"
touch "$HOME/edit"
if main --geodata-cron; then exit 3; fi
grep -qx manual "$HOME/cron"
""")

    def test_web_and_manual_renewal_leave_stopped_services_stopped(self):
        self.shell(r"""
SCRIPT_CONFIG="$(jq '.xray.tag="CDN" | .xray.cdnBackend="nginx" |
    .nginx.cdn="site.example.org" | .xray.path="/api/"' config.json)"
cp config/nginx/conf/sites-available/cdn.example.com.conf "$NGINX_CONFIG_DIR/sites-available/site.example.org.conf"
require_managed_nginx() { :; }
validate_nginx_effective_config() { touch "$HOME/validated"; }
handler_cloudreve_v3() { :; }
handler_cloudreve_v4() { :; }
list_active_acme_certificate_consumers() { :; }
exec_ssl() { [[ "$1" == --renew ]]; }
systemctl() {
    case "$*" in
        '-q is-active '*|'-q is-enabled '*) return 3 ;;
        *) echo "$*" >> "$HOME/unexpected"; return 1 ;;
    esac
}
handler_web normal
handler_renew_ssl
[[ -e "$HOME/validated" && ! -e "$HOME/unexpected" ]]
SCRIPT_CONFIG="$(jq '.xray.cdnBackend="xray"' <<<"$SCRIPT_CONFIG")"
handler_cdn_direct_cert() { [[ "$1" == renew ]]; }
handler_renew_ssl
[[ ! -e "$HOME/unexpected" ]]
""")

    def test_only_stock_http01_redirects_migrate_and_failed_reload_rolls_back(self):
        self.shell(r"""
SCRIPT_CONFIG="$(jq '.xray.tag="CDN" | .xray.cdnBackend="nginx" |
    .nginx.cdn="up.example.org" | .nginx.cdnDown="down.example.org"' config.json)"
require_managed_nginx() { :; }
validate_nginx_effective_config() { [[ "$fail" != validate ]]; }
systemctl() {
    case "$*" in
        '-q is-active nginx') [[ "$active" == yes ]] ;;
        '-q reload nginx') echo reload >> "$HOME/events"; [[ "$fail" != reload ]] ;;
        *) return 1 ;;
    esac
}
redirect="$NGINX_CONFIG_DIR/conf.d/redirect.conf"
cat > "$HOME/prior" <<'OLD'
# HTTP redirect
server {
    listen      80 reuseport;
    listen      [::]:80 reuseport;
    server_name up.example.org down.example.org;
    include     nginxconfig.io/zerossl.conf;
    include     nginxconfig.io/limit.conf;

    location / {
        return 301 https://$host$request_uri;
    }
}
OLD
strip_nginx_ipv6_listen_if_unsupported "$HOME/prior"
cp "$HOME/prior" "$redirect"
active=yes
for fail in validate reload; do
    if migrate_nginx_http01_redirect; then exit 1; fi
    cmp "$HOME/prior" "$redirect"
done
fail=none
migrate_nginx_http01_redirect
render_nginx_redirect_config "$HOME/expected"
cmp "$HOME/expected" "$redirect"
migrate_nginx_http01_redirect
active=no
cp "$HOME/prior" "$redirect"
migrate_nginx_http01_redirect
cmp "$HOME/expected" "$redirect"
echo '# administrator setting' >> "$HOME/prior"
cp "$HOME/prior" "$redirect"
migrate_nginx_http01_redirect
cmp "$HOME/prior" "$redirect"
[[ "$(wc -l < "$HOME/events")" == 2 ]]
""")

    def test_manual_renewal_can_invoke_nested_deployment_under_the_same_lock(self):
        self.shell(r"""
mkdir -p "$HOME/.acme.sh" "$HOME/pair"
openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 2 \
    -subj /CN=api.example.org -addext 'subjectAltName=DNS:api.example.org' \
    -keyout "$HOME/pair/privkey.pem" -out "$HOME/pair/fullchain.pem"
cat > "$ACME_PATH" <<'ACME'
#!/bin/sh
case "$1" in
    --list) printf 'Main_Domain KeyLength SAN_Domains\napi.example.org ec-256 no\n' ;;
    --cron)
        if flock -n "$HOME/.xray-script/config.json.operation.lock" true; then exit 2; fi
        timeout 5 bash core/handler.sh --deploy-acme-certificate api.example.org "$HOME/pair" || exit 3
        touch "$HOME/deployed" ;;
    *) exit 4 ;;
esac
ACME
chmod 700 "$ACME_PATH"
exec_ssl() { bash service/ssl.sh "$@"; }
main --renew-certificate
[[ -f "$HOME/deployed" ]]
if bash service/ssl.sh --renew; then exit 1; fi
""")

    def test_nginx_failed_enable_restores_service_without_site_edits(self):
        self.shell(r"""
require_managed_nginx() { :; }
handler_sync_nginx_xhttp_path() { NGINX_CONFIG_CHANGED=0; }
validate_nginx_effective_config() { :; }
systemctl() {
    case "$*" in
        "-q is-active nginx") [[ -f "$HOME/started" ]] ;;
        "-q start nginx") touch "$HOME/started" ;;
        "-q enable nginx") touch "$HOME/attempt"; return 1 ;;
        "-q stop nginx") rm "$HOME/started" ;;
        *) return 1 ;;
    esac
}
if handler_nginx_start; then exit 1; fi
[[ -f "$HOME/attempt" && ! -f "$HOME/started" ]]
""")

    def test_purge_protects_custom_xray_input_inside_the_nginx_tree(self):
        self.shell(r"""
mkdir -p "$NGINX_CONFIG_DIR/certs/old"
touch "$NGINX_CONFIG_DIR/certs/old/privkey.pem"
ln -s "$NGINX_CONFIG_DIR/certs/old/privkey.pem" "$HOME/key"
SCRIPT_CONFIG="$(jq --arg path "$HOME/key" '.xray.tag="CDN" |
    .xray.cdnBackend="xray" | .xray.cdnCertSource="2" | .xray.cdnCertPrivkey=$path' config.json)"
exec_nginx() { touch "$HOME/purge"; }
if handler_nginx_purge; then exit 1; fi
[[ ! -e "$HOME/purge" && -f "$HOME/key" ]]
SCRIPT_CONFIG="$(jq --arg path "$HOME/key" '.xray.tag="hy2" |
    .xray.hy2CertSource="3" | .xray.hy2CertPrivkey=$path' config.json)"
if handler_nginx_purge; then exit 1; fi
[[ ! -e "$HOME/purge" && -f "$HOME/key" ]]
SCRIPT_CONFIG="$(jq '.xray.hy2CertSource="2" | .nginx.ca="hy2@example.org"' <<<"$SCRIPT_CONFIG")"
handler_nginx_purge
[[ -e "$HOME/purge" ]]
jq -e '.nginx.ca=="hy2@example.org"' "$SCRIPT_CONFIG_PATH"
""")

    def test_alternate_certificate_path_cannot_reload_the_host_service(self):
        self.shell(r"""
printf '#!/bin/sh\ntouch "$HOME/contacted"\nexit 0\n' > "$HOME/service"
chmod 700 "$HOME/service"
export NGINX_CONFIG_PATH_OVERRIDE="$NGINX_CONFIG_DIR" SSL_SYSTEMCTL_COMMAND_OVERRIDE="$HOME/service"
if bash service/ssl.sh --reload-managed-nginx; then exit 1; fi
[[ ! -e "$HOME/contacted" ]]
""")

    def test_local_reuse_records_real_source_and_restores_hooks(self):
        self.shell(r"""
jq '.xray.tag="CDN" | .xray.cdnBackend="nginx" | .nginx.cdn="new.example.org" |
    .xray.path="/api/"' config.json > "$SCRIPT_CONFIG_PATH"
SCRIPT_CONFIG="$(cat "$SCRIPT_CONFIG_PATH")"
set_nginx_certificate_permissions() { :; }
old="$NGINX_CONFIG_DIR/certs/old.example.org"
new="$NGINX_CONFIG_DIR/certs/new.example.org"
mkdir "$old"
openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 2 \
    -subj /CN=old.example.org -addext 'subjectAltName=DNS:old.example.org,DNS:new.example.org' \
    -keyout "$old/privkey.pem" -out "$old/fullchain.pem"
handler_change_domain cdn n n <<< $'1\n2'
cmp "$new/fullchain.pem" "$old/fullchain.pem"
cmp "$new/privkey.pem" "$old/privkey.pem"
jq -e --arg dir "$old" '.nginx.certificates.cdn | .source=="2" and
    .fullchain==($dir+"/fullchain.pem") and .privkey==($dir+"/privkey.pem")' "$SCRIPT_CONFIG_PATH"
handler_restore_certificate_renewal_hooks
[[ ! -e "$HOME/ssl" ]]
""")

    def test_owned_exact_unused_record_only(self):
        self.shell(r"""
name=old.example.org
dir="$HOME/.acme.sh/${name}_ecc"
mkdir -p "$dir"
printf "Le_Domain='%s'\nLe_Alt='no'\n" "$name" > "$dir/$name.conf"
acme_main_domain_for_name() { echo "$name"; }
exec_ssl() { [[ "$XRAY_ACME_OWNED_ONLY" == 1 ]] && echo "$*" >> "$HOME/ssl"; }
cleanup_acme_certificate_if_unused "$name" 1
mark_script_acme_record "$name"
cleanup_acme_certificate_if_unused "$name" 2
cleanup_acme_certificate_if_unused "$name" 1 ""
ln -s "$dir/$name.conf" "$HOME/borrowed"
cleanup_acme_certificate_if_unused "$name" 1 "$name" "$HOME/borrowed"
SCRIPT_CONFIG="$(jq --arg n "$name" '.xray.tag="CDN"|.xray.cdnBackend="xray"|
    .nginx.cdn=$n | .xray.cdnCertSource="1"' config.json)"
cleanup_acme_certificate_if_unused "$name" 1
SCRIPT_CONFIG="$(cat config.json)"
sed -i "s/Alt='no'/Alt='*.example.org'/" "$dir/$name.conf"
cleanup_acme_certificate_if_unused "$name" 1
sed -i "s/Alt='.*'/Alt='no'/" "$dir/$name.conf"
( list_active_acme_certificate_consumers() { return 1; }
  if cleanup_acme_certificate_if_unused "$name" 1; then exit 1; fi )
[[ ! -e "$HOME/ssl" ]]
cleanup_acme_certificate_if_unused "$name" 1
[[ "$(cat "$HOME/ssl")" == "--stop-renew --domain=$name --keep-cert" ]]
""")

    def test_committed_site_change_keeps_reused_sources_and_unrelated_files(self):
        self.shell(r"""
old="$(jq '.xray.tag="SNI" | .nginx.domain="old.example.org" | .nginx.cdn="up.example.org" |
    .nginx.certificates.domain={source:"2",hostname:.nginx.domain,privkey:"/external/key"} |
    .nginx.certificates.cdn={source:"2",hostname:.nginx.cdn}' config.json)"
for host in old.example.org up.example.org; do
    conf="$NGINX_CONFIG_DIR/sites-available/$host.conf"
    echo '# xray_script' > "$conf"
    ln -s "$conf" "$NGINX_CONFIG_DIR/sites-enabled/$host.conf"
    mkdir "$NGINX_CONFIG_DIR/certs/$host"
    touch "$NGINX_CONFIG_DIR/certs/$host/"{privkey.pem,fullchain.pem,unrelated}
done
acme_main_domain_for_name() { echo example.org; }
key="$NGINX_CONFIG_DIR/certs/old.example.org/privkey.pem"
jq --arg key "$key" '.nginx.domain="up.example.org" | .nginx.cdn="new.example.org" |
    .nginx.certificates.domain=.nginx.certificates.cdn |
    .nginx.certificates.cdn={source:"2",hostname:.nginx.cdn,privkey:$key}' <<<"$old" > "$SCRIPT_CONFIG_PATH"
main --cleanup-old-sites <<<"$old"
[[ -f "$key" && ! -e "$NGINX_CONFIG_DIR/sites-available/old.example.org.conf" ]]
[[ -L "$NGINX_CONFIG_DIR/sites-enabled/up.example.org.conf" ]]
SCRIPT_CONFIG="$(cat config.json)"
handler_cleanup_previous_sites "$old"
[[ ! -e "$key" && -f "${key%/*}/unrelated" && ! -e "$HOME/ssl" ]]
""")

    def test_removing_custom_downlink_on_both_backends(self):
        self.shell(r"""
acme_main_domain_for_name() { echo example.org; }
host=down.example.org
for backend in xray nginx; do
    old="$(jq --arg b "$backend" --arg h "$host" '.xray.tag="CDN"| .xray.cdnBackend=$b |
        .nginx.cdnDown=$h | .nginx.certificates.cdnDown={hostname:$h,source:"2"} |
        .xray.cdnDownCertSource="2" | .xray.cdnDownCertHostname=$h' config.json)"
    SCRIPT_CONFIG="$(jq '.nginx.cdnDown=""' <<<"$old")"
    dir="$NGINX_CONFIG_DIR/certs/$host"
    if [[ "$backend" == xray ]]; then dir="$(get_cdn_direct_cert_dir "$host" 2)"; fi
    mkdir -p "$dir"; touch "$dir"/{privkey.pem,fullchain.pem}
    handler_cleanup_previous_sites "$old" renew-only
    [[ -f "$dir/privkey.pem" ]]
    handler_cleanup_previous_sites "$old"
    [[ ! -e "$dir" && ! -e "$HOME/ssl" ]]
done
""")

    def test_update_serializes_and_merges_only_version(self):
        self.shell(r"""
nginx_candidate_version() { echo 1.31.1; }
bash() {
    [[ "$1" == "$NGINX_PATH" && "$2" == --update ]] || return 1
    [[ -n "$_XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD" ]] || return 1
    if flock -n "$SCRIPT_CONFIG_PATH.operation.lock" true; then return 1; fi
    # Also simulate a writer outside the managed lock.
    jq '.xray.warp=1 | .rules=[{outboundTag:"warp"}] | .xray.runtimeRoutingSnapshot.sha256="abc"' \
        config.json > "$SCRIPT_CONFIG_PATH"
}
main --nginx-update
jq -e '.nginx.version=="1.31.1" and .xray.warp==1 and .rules[0].outboundTag=="warp" and
       .xray.runtimeRoutingSnapshot.sha256=="abc"' "$SCRIPT_CONFIG_PATH"
""")

    def test_purging_nginx_keeps_direct_cdn_and_removes_only_owned_jobs(self):
        self.shell(r"""
exec_nginx() { [[ "$1" == --purge ]]; }
crontab() {
    case "$1" in -l) cat "$HOME/cron";; -) cat > "$HOME/cron";; *) return 2;; esac
}
echo "0 3 * * * $NGINX_PATH --update --local" > "$HOME/user"
cp "$HOME/user" "$HOME/cron"
jq '.xray.tag="CDN" | .nginx.version="1.30" | .nginx.cdn="up.example.org" |
    .nginx.cdnDown="down.example.org" | .nginx.ca="a@example.org" | .xray.cdnBackend="nginx"' \
    config.json > "$SCRIPT_CONFIG_PATH"
main --nginx-cron
grep -Fq "bash $NGINX_PATH --update " "$HOME/cron"
if main --nginx-purge; then exit 1; fi
jq '.xray.cdnBackend="xray"' <<<"$SCRIPT_CONFIG" > "$SCRIPT_CONFIG_PATH"
main --nginx-purge
jq -e '.nginx | .version=="" and .cdn=="up.example.org" and .cdnDown=="down.example.org" and
       .ca=="a@example.org"' "$SCRIPT_CONFIG_PATH"
cmp "$HOME/user" "$HOME/cron"
echo "0 3 * * * $NGINX_PATH --update --brotli >/dev/null 2>&1" >> "$HOME/cron"
main --nginx-cron
cmp "$HOME/user" "$HOME/cron"
""")

    def test_xray_purge_keeps_renewal_target_until_port_handoff(self):
        self.shell(r"""
acme_main_domain_for_name() { echo "$1"; }
nginx_layout_matches() { return 0; }
configure_hy2_ip_renewal_cron() { :; }
handler_disable_cdn_web_stack() { touch "$HOME/retired"; }
nginx_live=1
xray_live=0
systemctl() {
    case "$*" in
        '-q is-active nginx') [[ "$nginx_live" == 1 ]] ;;
        '-q stop nginx') nginx_live=0 ;;
        '-q is-active xray') [[ "$xray_live" == 1 ]] ;;
        '-q start xray') [[ "$nginx_live" == 0 ]] || return 1; xray_live=1 ;;
        '-q is-enabled nginx'|'-q is-enabled xray'|'-q disable nginx'|'reset-failed xray') return 0 ;;
        *) return 2 ;;
    esac
}
SCRIPT_CONFIG="$(jq '.xray.tag="CDN" | .xray.cdnBackend="nginx" | .xray.warp=1 |
    .nginx.cdn="up.example.org" | .nginx.certificates.cdn.source="1" |
    .rules=[{outboundTag:"warp"}]' config.json)"
before="$(list_active_acme_certificate_consumers)"
SCRIPT_CONFIG="$(purged_xray_state)"
[[ -n "$before" && "$(list_active_acme_certificate_consumers)" == "$before" ]]
jq -e '.xray.warp==0 and .rules==[] and .xray.tag==""' <<<"$SCRIPT_CONFIG"
protocol_uses_nginx "$(protocol_tag_with_retained_nginx "$SCRIPT_CONFIG")" "$(get_cdn_backend)"
SCRIPT_CONFIG="$(jq '.xray.tag="Vision" | .xray.port=443' <<<"$SCRIPT_CONFIG")"
handler_restart from-nginx
[[ "$nginx_live" == 0 && "$xray_live" == 1 && ! -e "$HOME/retired" ]]
""")

    def test_relay_and_reverse_edits_leave_stopped_services_disabled(self):
        self.shell(r"""
cp -R config/nginx/conf/. "$NGINX_CONFIG_DIR/"
jq '.xray.tag="SNI" | .xray.version="26.1.1" | .xray.path="/yourpath/" |
    .nginx.version="1.30.0" | .nginx.domain="domain.example.com" | .nginx.cdn="cdn.example.com" |
    .xray.relay.nodes=[{id:"r1",name:"sample",address:"192.0.2.1",port:1080,protocol:"socks"}]'     config.json >"$SCRIPT_CONFIG_PATH"
SCRIPT_CONFIG="$(cat "$SCRIPT_CONFIG_PATH")"
require_managed_nginx() { :; }
validate_nginx_effective_config() { :; }
nginx() { echo brotli; }
ip() { :; }
validate_xray_runtime_config() { jq -e '.inbounds and .routing' "$1" >/dev/null; }
prepare_xray_managed_logs() { :; }
set_xray_config_permissions() { :; }
firewall_owned_open() { :; }
firewall_owned_close() { :; }
firewall_owned_restore_feature() { :; }
exec_read() { CONFIG_DATA[reverse-target]='127.0.0.1:9000'; }
exec_generate() { echo 12345678-1234-4234-9234-123456789012; }
declare -A running=() autostart=()
systemctl() {
    [[ "$1" != -q ]] || shift
    case "$1" in
        is-active) [[ "${running[$2]:-0}" == 1 ]] ;;
        is-enabled) [[ "${autostart[$2]:-0}" == 1 ]] ;;
        start|restart) running[$2]=1 ;;
        enable) autostart[$2]=1 ;;
        reset-failed) return 0 ;;
        *) return 2 ;;
    esac
}
handler_xray_config 1
handler_sync_nginx_xhttp_path
main --relay <<< $'4\n1\ny\n0'
jq -e '.xray.relay.nodes==[]' "$SCRIPT_CONFIG_PATH"
[[ "${#running[@]}${#autostart[@]}" == 00 ]]
for action in enable disable; do
    main --reverse "$action"
    [[ "${#running[@]}${#autostart[@]}" == 00 ]]
done
""")

    def test_direct_downlink_rollback_restores_existing_key_and_keeps_unrelated_files(self):
        self.shell(r"""
SCRIPT_CONFIG="$(jq '.xray.tag="CDN" | .xray.cdnBackend="xray" | .nginx.cdn="up.example.org"' config.json)"
write_config "$SCRIPT_CONFIG" "$SCRIPT_CONFIG_PATH"
host=down.example.org
acme="$(get_cdn_direct_cert_dir "$host" 1)"
custom="$(get_cdn_direct_cert_dir "$host" 2)"
mkdir -p "$custom"
echo original-cert > "$custom/fullchain.pem"
echo original-key > "$custom/privkey.pem"
touch "$custom/extra"
echo original > "$XRAY_CONFIG_PATH"
exec_read() { CONFIG_DATA[cdn-down]="$host"; }
acme_manages_certificate() { return 1; }
handler_cdn_direct_cert_role() {
    mkdir -p "$acme"
    touch "$acme/extra"
    for folder in "$acme" "$custom"; do
        echo changed > "$folder/fullchain.pem"
        echo changed > "$folder/privkey.pem"
    done
}
handler_xray_config() { echo changed > "$XRAY_CONFIG_PATH"; }
handler_restart() { [[ "$(cat "$XRAY_CONFIG_PATH")" == original ]]; }
handler_restore_certificate_renewal_hooks() { touch "$HOME/restored"; }
if handler_change_cdn_down_direct; then exit 1; fi
[[ "$(cat "$custom/fullchain.pem")" == original-cert && "$(cat "$custom/privkey.pem")" == original-key ]]
[[ -e "$custom/extra" && -e "$acme/extra" && ! -e "$acme/fullchain.pem" && ! -e "$acme/privkey.pem" ]]
[[ -e "$HOME/restored" && "$(cat "$XRAY_CONFIG_PATH")" == original ]]
jq -e '.nginx.cdnDown==""' "$SCRIPT_CONFIG_PATH"
if compgen -G "$SCRIPT_CONFIG_PATH.cdn-down.*" >/dev/null; then exit 1; fi
""")

    def test_direct_downlink_concurrent_edit_keeps_protected_recovery_copies(self):
        self.shell(r"""
SCRIPT_CONFIG="$(jq '.xray.tag="CDN" | .xray.cdnBackend="xray" |
    .nginx.cdn="up.example.org" | .nginx.cdnDown="down.example.org"' config.json)"
XRAY_CONFIG='{"inbounds":[],"routing":{"rules":[]},"outbounds":[]}'
runtime_guard_record_candidate
write_config "$SCRIPT_CONFIG" "$SCRIPT_CONFIG_PATH"
printf '%s\n' "$XRAY_CONFIG" > "$XRAY_CONFIG_PATH"
runtime_guard_begin "$SCRIPT_CONFIG"
exec_read() { CONFIG_DATA[cdn-down]=''; }
handler_xray_config() { :; }
handler_restart() { :; }
handler_restore_certificate_renewal_hooks() { echo external > "$XRAY_CONFIG_PATH"; }
if handler_change_cdn_down_direct; then exit 1; fi
[[ "$(cat "$XRAY_CONFIG_PATH")" == external ]]
saved=("$SCRIPT_CONFIG_PATH".cdn-down.*)
[[ "${#saved[@]}" == 1 && "$(stat -c %a "$saved")" == 700 ]]
[[ "$(cat "$saved/runtime.json")" == "$XRAY_CONFIG" ]]
jq -e '.nginx.cdnDown=="down.example.org"' "$saved/script.json"
""")

    def test_direct_downlink_removal_waits_for_commit_and_preserves_stop(self):
        self.shell(r"""
jq '.xray.tag="CDN" | .xray.cdnBackend="xray" | .nginx.cdn="up.example.org" |
    .nginx.cdnDown="down.example.org" | .xray.cdnDownCertHostname=.nginx.cdnDown |
    .xray.cdnDownCertSource="2"' config.json > "$SCRIPT_CONFIG_PATH"
SCRIPT_CONFIG="$(cat "$SCRIPT_CONFIG_PATH")"
dir="$(get_cdn_direct_cert_dir down.example.org 2)"
mkdir -p "$dir"; touch "$dir"/{privkey.pem,fullchain.pem}
echo old > "$XRAY_CONFIG_PATH"
exec_read() { CONFIG_DATA[cdn-down]=''; }
handler_xray_config() { echo new > "$XRAY_CONFIG_PATH"; }
handler_restart() { [[ "$*" == 'refresh 0 0' ]] || touch "$HOME/unexpected-start"; }
handler_restore_certificate_renewal_hooks() { [[ -f "$dir/privkey.pem" && "$fail" == no ]]; }
fail=yes
if handler_change_cdn_down_direct; then exit 1; fi
[[ -f "$dir/privkey.pem" && "$(cat "$XRAY_CONFIG_PATH")" == old ]]
jq -e '.nginx.cdnDown=="down.example.org"' "$SCRIPT_CONFIG_PATH"
fail=no
handler_change_cdn_down_direct
[[ ! -e "$dir" && ! -e "$HOME/unexpected-start" ]]
jq -e '.nginx.cdnDown=="" and .xray.cdnDownCertSource==""' "$SCRIPT_CONFIG_PATH"
""")

    def test_update_archive_restores_legacy_cron_permissions_and_respects_lock(self):
        self.shell(r"""
command bash -e <<'SH'
source install.sh
sync() { :; }
PROJECT_ROOT="$HOME/project"
mkdir "$PROJECT_ROOT"
touch "$PROJECT_ROOT/before"
download_xray_script_files() {
    cp -R core lib service tool config i18n install.sh config.json "$1/"
    chmod 600 "$1/service/nginx.sh" "$1/tool/geodata.sh"
}
version="$(jq -r .version config.json)"
[[ "$SCRIPT_VERSION" == "$version" ]]
script_version_is_newer "$version" v2026.12.20
exec {other}>"$SCRIPT_CONFIG_PATH.operation.lock"
flock -n "$other"
if update_xray_script_transaction "$version" "$PROJECT_ROOT/install.sh"; then exit 1; fi
[[ -f "$PROJECT_ROOT/before" ]]
flock -u "$other"
jq '.xray.warp=1' config.json > "$SCRIPT_CONFIG_PATH"
update_xray_script_transaction "$version" "$PROJECT_ROOT/install.sh"
jq -e '.xray.warp==1' "$SCRIPT_CONFIG_PATH"
[[ -x "$PROJECT_ROOT/service/nginx.sh" && -x "$PROJECT_ROOT/tool/geodata.sh" ]]
SH
""")

    def test_install_hook_failure_restores_retained_nginx_before_retiring_cron(self):
        self.shell(r"""
command bash -e <<'SH'
source core/main.sh
nginx_layout_matches() { return 0; }
systemctl() { [[ "$*" == '-q is-active nginx' ]]; }
sync() { :; }
t() { :; }
jq '.nginx.retainedTag="cdn" | .nginx.cdn="up.example.org"' config.json > "$SCRIPT_CONFIG_PATH"
cp "$SCRIPT_CONFIG_PATH" "$HOME/before"
touch "$HOME/cron"
exec_handler() {
    case "$1" in
    --script-config)
        write_config "$(jq '.xray.tag="Vision" | del(.nginx.retainedTag)' "$HOME/before")" "$SCRIPT_CONFIG_PATH" ;;
    --xray-config)
        echo '{}' > "$XRAY_RUNTIME_CONFIG_PATH"
        XRAY_CONFIG_PATH="$XRAY_RUNTIME_CONFIG_PATH" runtime_guard_after_commit '{}' "$(cat "$SCRIPT_CONFIG_PATH")" ;;
    --restart) [[ "$2" == from-nginx ]] && touch "$HOME/started" ;;
    --restore-certificate-hooks) [[ "$fail" == no && -e "$HOME/cron" ]] ;;
    --retire-web-stack) txn_is_committed && rm "$HOME/cron" ;;
    --recover-retained-nginx) [[ "$*" == '--recover-retained-nginx 1 0' ]] && touch "$HOME/restored" ;;
    --stop|--install|--cleanup-stale-firewall|--cleanup-old-sites|--share) return 0 ;;
    *) return 1 ;;
    esac
}
fail=yes
if install_protocol Vision; then exit 1; fi
cmp "$HOME/before" "$SCRIPT_CONFIG_PATH"
[[ -e "$HOME/started" && -e "$HOME/restored" && -e "$HOME/cron" && ! -e "$XRAY_RUNTIME_CONFIG_PATH" ]]
fail=no
install_protocol Vision
[[ ! -e "$HOME/cron" && -e "$XRAY_RUNTIME_CONFIG_PATH" ]]
SH
""")

    def test_nginx_config_does_not_modify_foreign_sites_or_redirected_directories(self):
        self.shell(r"""
SCRIPT_CONFIG="$(jq '.xray.tag="cdn" | .nginx.cdn="cdn.example.com"' config.json)"
site="$NGINX_CONFIG_DIR/sites-available/cdn.example.com.conf"
printf '%s\n' '# local site' '# xray_script' 'server {' '    listen 443 ssl;' '}' > "$site"
cp "$site" "$HOME/before"
mkdir "$HOME/foreign"
rmdir "$NGINX_CONFIG_DIR/conf.d"
ln -s "$HOME/foreign" "$NGINX_CONFIG_DIR/conf.d"
if handler_nginx_config; then exit 1; fi
[[ ! -e "$HOME/foreign/redirect.conf" ]]
rm "$NGINX_CONFIG_DIR/conf.d"
handler_nginx_config
cmp "$HOME/before" "$site"
[[ -f "$NGINX_CONFIG_DIR/conf.d/redirect.conf" && ! -e "$NGINX_CONFIG_DIR/sites-available/domain.example.com.conf" ]]
""")

    def test_nginx_purge_only_stops_its_selected_web_backend_after_removal(self):
        self.shell(r"""
exec_nginx() { [[ "$1" == --purge && "$fail" == no ]]; }
handler_cloudreve_v3() { echo "v3 $1" >> "$HOME/stops"; }
handler_cloudreve_v4() { echo "v4 $1" >> "$HOME/stops"; }
handler_disable_nginx_cron() { :; }
for web in v3 v4 normal; do
    SCRIPT_CONFIG="$(jq --arg web "$web" '.nginx.web=$web' config.json)"
    fail=yes
    if handler_nginx_purge; then exit 1; fi
    [[ ! -e "$HOME/stops" ]]
    fail=no
    handler_nginx_purge
    if [[ "$web" == normal ]]; then
        [[ ! -e "$HOME/stops" ]]
    else
        [[ "$(cat "$HOME/stops")" == "$web stop" ]]
        rm "$HOME/stops"
    fi
done
""")

    def test_protocol_rollback_captures_each_service_and_rejects_failed_queries(self):
        self.shell(r"""
command bash -e <<'SH'
source core/main.sh
sync() { :; }
t() { echo "$1"; }
nginx_layout_matches() { return 0; }
systemctl() {
    case "$*" in
    '-q is-active xray') return "$query" ;;
    '-q is-active nginx'|'-q is-enabled xray') return 0 ;;
    *) return 1 ;;
    esac
}
jq '.xray.tag="SNI" | .nginx.cdn="web.example.org" | .nginx.domain="www.example.org"' config.json > "$SCRIPT_CONFIG_PATH"
echo '{"old":true}' > "$XRAY_RUNTIME_CONFIG_PATH"
cp "$SCRIPT_CONFIG_PATH" "$HOME/before"
exec_handler() {
    case "$1" in
    --script-config)
        touch "$HOME/written"
        write_config "$(jq '.xray.tag="Vision"' "$HOME/before")" "$SCRIPT_CONFIG_PATH" ;;
    --xray-config)
        echo '{}' > "$XRAY_RUNTIME_CONFIG_PATH"
        XRAY_CONFIG_PATH="$XRAY_RUNTIME_CONFIG_PATH" runtime_guard_after_commit '{}' "$(cat "$SCRIPT_CONFIG_PATH")" ;;
    --restart) return 1 ;;
    --recover-runtime) echo "$3 $4 $5 $6" > "$HOME/states" ;;
    --install|--cleanup-old-sites) return 0 ;;
    *) return 1 ;;
    esac
}
query=1
if install_protocol Vision; then exit 1; fi
[[ ! -e "$HOME/written" && ! -e "$HOME/states" ]]
query=3
if install_protocol Vision; then exit 1; fi
[[ "$(cat "$HOME/states")" == "0 1 1 0" ]]
cmp "$HOME/before" "$SCRIPT_CONFIG_PATH"
jq -e '.old' "$XRAY_RUNTIME_CONFIG_PATH"
SH
""")

    def test_protocol_rollback_restores_independent_service_states_and_reloads_active_master(self):
        self.shell(r"""
current_protocol_uses_nginx() { return 0; }
handler_restore_configured_web_backend() { :; }
handler_restore_certificate_renewal_hooks() { echo hooks >> "$HOME/log"; }
require_managed_nginx() { :; }
validate_nginx_effective_config() { echo test >> "$HOME/log"; }
declare -A running boot
systemctl() {
    [[ "$1" == reset-failed ]] && return 0
    local service=$3
    case "$2" in
    is-active) [[ "${running[$service]}" == 1 ]] ;;
    is-enabled) [[ "${boot[$service]}" == 1 ]] ;;
    stop) running[$service]=0 ;;
    start|restart) running[$service]=1 ;;
    enable) boot[$service]=1 ;;
    disable) boot[$service]=0 ;;
    reload) echo reload >> "$HOME/log" ;;
    *) return 1 ;;
    esac
}
for old in '0 0 0 0' '0 1 1 0' '1 0 0 1' '1 1 1 1'; do
    read -r xa xe na ne <<<"$old"
    running[xray]=1 boot[xray]=1 running[nginx]=1 boot[nginx]=1
    : > "$HOME/log"
    handler_recover_runtime_services '' "$xa" "$xe" "$na" "$ne"
    [[ "${running[xray]} ${boot[xray]} ${running[nginx]} ${boot[nginx]}" == "$old" ]]
    if [[ "$na" == 1 ]]; then
        [[ "$(cat "$HOME/log")" == $'test\nreload\nhooks' ]]
    else
        [[ "$(cat "$HOME/log")" == hooks ]]
    fi
done
""")

    def test_install_child_reports_writes_before_failure_and_preserves_concurrent_edits(self):
        self.shell(r"""
command bash -e <<'SH'
source core/main.sh
sync() { :; }
systemctl() { return 3; }
t() { echo "$1"; }
exec_handler() {
    case "$1" in
    --script-config)
        if [[ "$fail" == input ]]; then
            echo '{"manual":true}' > "$SCRIPT_CONFIG_PATH"
            return 1
        fi
        command bash -e <<'CHILD'
source core/handler.sh
sync() { :; }
runtime_guard_acquire_lock
[[ "$_XRAY_RUNTIME_GUARD_LOCK_INHERITED" == 1 ]]
runtime_guard_begin "$(cat "$SCRIPT_CONFIG_PATH")"
write_config "$(jq '.xray.tag="Vision"' "$SCRIPT_CONFIG_PATH")" "$SCRIPT_CONFIG_PATH"
CHILD
        ;;
    --xray-config)
        command bash -e <<'CHILD' || return 1
source core/handler.sh
sync() { :; }
runtime_guard_acquire_lock
runtime_guard_begin "$(cat "$SCRIPT_CONFIG_PATH")"
validate_xray_runtime_config() { :; }
prepare_xray_managed_logs() { :; }
set_xray_config_permissions() { :; }
commit_xray_and_script_config '{"candidate":true}' "$(cat "$SCRIPT_CONFIG_PATH")"
CHILD
        [[ "$fail" != firewall ]] ;;
    --restart)
        case "$fail" in
        edit) echo '{"manual":true}' > "$XRAY_RUNTIME_CONFIG_PATH"; return 1 ;;
        hooks) return 0 ;;
        *) return 1 ;;
        esac ;;
    --restore-certificate-hooks) echo '{"manual":true}' > "$SCRIPT_CONFIG_PATH" ;;
    --stop) touch "$HOME/stopped" ;;
    --install|--cleanup-old-sites) return 0 ;;
    *) return 1 ;;
    esac
}
for fail in firewall edit hooks input; do
    cp config.json "$SCRIPT_CONFIG_PATH"
    rm -f -- "$HOME/stopped" "$XRAY_RUNTIME_CONFIG_PATH" "$SCRIPT_CONFIG_PATH".install.*
    if install_protocol Vision; then exit 1; fi
    if [[ "$fail" == firewall ]]; then
        cmp "$SCRIPT_CONFIG_PATH" config.json
        [[ -e "$HOME/stopped" && ! -e "$XRAY_RUNTIME_CONFIG_PATH" ]]
        continue
    fi
    [[ ! -e "$HOME/stopped" ]]
    cmp "$SCRIPT_CONFIG_PATH".install.* config.json
    if [[ "$fail" == edit ]]; then
        jq -e '.manual' "$XRAY_RUNTIME_CONFIG_PATH"
    else
        jq -e '.manual' "$SCRIPT_CONFIG_PATH"
        [[ "$fail" == input ]] || jq -e '.candidate' "$XRAY_RUNTIME_CONFIG_PATH"
    fi
done
SH
""")

    def test_failed_flush_does_not_publish_web_or_paired_state(self):
        self.shell(r"""
SCRIPT_CONFIG="$(jq '.xray.tag="CDN" | .xray.cdnBackend="nginx" | .nginx.web="normal" |
    .nginx.cdn="site.example.org" | .xray.path="/api/"' config.json)"
write_config "$SCRIPT_CONFIG" "$SCRIPT_CONFIG_PATH"
cp "$SCRIPT_CONFIG_PATH" "$HOME/before"
site="$NGINX_CONFIG_DIR/sites-available/site.example.org.conf"
cp config/nginx/conf/sites-available/cdn.example.com.conf "$site"
require_managed_nginx() { :; }
handler_nginx_restart() { :; }
handler_cloudreve_v3() { echo "$1" >> "$HOME/v3"; }
handler_cloudreve_v4() { :; }
sync() { return 1; }
if handler_web v3; then exit 1; fi
cmp "$SCRIPT_CONFIG_PATH" "$HOME/before"
cmp "$site" config/nginx/conf/sites-available/cdn.example.com.conf
[[ "$(cat "$HOME/v3")" == $'start\nstop' ]]
validate_xray_runtime_config() { :; }
prepare_xray_managed_logs() { :; }
set_xray_config_permissions() { :; }
echo '{"old":true}' > "$XRAY_CONFIG_PATH"
if commit_xray_and_script_config '{}' '{}'; then exit 1; fi
cmp "$SCRIPT_CONFIG_PATH" "$HOME/before"
jq -e .old "$XRAY_CONFIG_PATH"
if compgen -G "$XRAY_CONFIG_PATH.*" || compgen -G "$SCRIPT_CONFIG_PATH.*"; then exit 1; fi
""")
