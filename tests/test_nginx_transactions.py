"""Nginx domain and service rollback checks with no live services."""

import json
import os
import subprocess

from test_service_audit import ROOT
from test_state_transitions import HandlerCase


class NginxTransitions(HandlerCase):
    def setUp(self):
        super().setUp()
        self.base = self.work / "nginx"
        self.available = self.base / "sites-available"
        self.enabled = self.base / "sites-enabled"
        self.stream = self.base / "modules-enabled/stream.conf"
        self.available.mkdir(parents=True)
        self.enabled.mkdir()
        self.stream.parent.mkdir()
        self.stream.write_text("original stream")
        self.state["xray"].update(tag="SNI", path="/demo/", serverNames=["old.example.org"])
        self.state["nginx"].update(domain="old.example.org", cdn="cdn.example.org", web="normal")
        self.runtime.write_text('{"domain":"old.example.org"}\n')
        self.site = self.available / "old.example.org.conf"
        self.link = self.enabled / self.site.name
        self.site.write_text("# xray_script\nserver_name old.example.org;\n")
        self.link.symlink_to(self.site)
        self.cert = self.base / "certs/old.example.org"
        self.cert.mkdir(parents=True)
        (self.cert / "fullchain.pem").write_text("old certificate")
        (self.cert / "privkey.pem").write_text("old key")

    def check_original(self):
        self.assertEqual(json.loads(self.config.read_text()), self.state)
        self.assertEqual(self.runtime.read_text(), '{"domain":"old.example.org"}\n')
        self.assertEqual(self.stream.read_text(), "original stream")
        self.assertEqual(self.site.read_text(), "# xray_script\nserver_name old.example.org;\n")
        self.assertTrue(self.link.is_symlink())
        self.assertEqual(self.link.resolve(), self.site)
        self.assertFalse((self.enabled / "new.example.org.conf").exists())
        self.assertFalse((self.base / "certs/new.example.org").exists())
        self.assertEqual((self.cert / "fullchain.pem").read_text(), "old certificate")
        self.assertFalse((self.work / "retired").exists())

    def test_certificate_input_eof_never_removes_a_site(self):
        for replies in ["", "2\n", f"2\n{self.cert}/fullchain.pem\n"]:
            with self.subTest(replies=replies):
                self.run_handler(r"""
CONFIG_DATA[domain]=new.example.org
if handler_change_domain domain < <(printf '%s' "$ANSWERS"); then exit 1; fi
""", ANSWERS=replies)
                self.check_original()
                self.assertFalse(list(self.work.glob(".change-domain.*")))

    def test_standalone_domain_change_is_one_transaction(self):
        for failure in ["warp", "build", "signal", "nginx", "xray", "hooks", ""]:
            with self.subTest(failure=failure):
                self.state["xray"]["warp"] = int(failure == "warp")
                result = self.run_handler(r"""
sync() { :; }
require_managed_nginx() { :; }
runtime_guard_preflight() { :; }
obtain_warp_endpoint() { return 1; }
read_domain_certificate_inputs() { cert_source_reply=2; }
install_custom_nginx_certificate_pair() {
    mkdir -p "$4" && touch "$4/fullchain.pem" "$4/privkey.pem"
}
validate_tls_certificate_pair() { :; }
certificate_matches_server_name() { :; }
set_nginx_certificate_permissions() { :; }
acme_manages_certificate() { return 0; }
cleanup_acme_certificate_if_unused() { touch "$HOME/retired"; }
systemctl() { return 0; }
handler_xray_config() {
    echo '{"domain":"new.example.org"}' >"$XRAY_CONFIG_PATH"
    if [[ "$FAILURE" == signal ]]; then kill -TERM "$BASHPID"; fi
    [[ "$FAILURE" != build ]]
}
handler_web() { [[ "$FAILURE" != nginx ]]; }
handler_restore_configured_web_backend() { :; }
handler_nginx_start() { [[ "$1" == recover ]] && touch "$HOME/reloaded"; }
handler_restart() { [[ "$FAILURE" != xray || "$SCRIPT_CONFIG" == *old.example.org* ]]; }
handler_restore_certificate_renewal_hooks() {
    [[ ! -f "$HOME/retired" ]] && [[ "$FAILURE" != hooks || "$SCRIPT_CONFIG" == *old.example.org* ]]
}
CONFIG_DATA[domain]=new.example.org
rm -f "$HOME/reloaded"
handler_change_domain domain y y apply
status=$?
if [[ -n "$FAILURE" ]]; then
    test "$status" != 0 || exit 1
    case "$FAILURE" in nginx|xray|hooks) test -f "$HOME/reloaded" || exit 2 ;; esac
else
    test "$status" = 0 || exit 3
fi
""", FAILURE=failure)
                if failure:
                    self.check_original()
                else:
                    self.assertIn("new.example.org", self.stream.read_text())
                    self.assertTrue((self.work / "retired").exists())
                    self.assertEqual(json.loads(self.runtime.read_text())["domain"], "new.example.org")
                self.assertFalse(list(self.work.glob(".change-domain.*")), result.stderr)

    def test_sni_uses_two_distinct_roles_after_split_cdn(self):
        self.state["nginx"].update(cdnDown="down.example.org")
        self.state["xray"].update(tag="CDN", cdnDownCertHostname="down.example.org")
        self.run_handler(r"""
runtime_guard_preflight() { :; }
sync() { :; }
exec_check() { :; }
exec_generate() {
    case "$1" in
        --uuid) echo 11111111-1111-1111-1111-111111111111 ;;
        --server-names) echo '["www.example.org"]' ;;
        --short-ids) echo '["1234"]' ;;
        *) return 9 ;;
    esac
}
CONFIG_DATA[tag]=SNI
CONFIG_DATA[domain]=www.example.org
CONFIG_DATA[target]=www.example.org
CONFIG_DATA[path]=/demo/
CONFIG_DATA[cdn]=WWW.EXAMPLE.ORG
cp "$SCRIPT_CONFIG_PATH" "$HOME/before"
if handler_script_config SNI; then exit 1; fi
cmp "$SCRIPT_CONFIG_PATH" "$HOME/before" || exit 2
CONFIG_DATA[cdn]=down.example.org
handler_script_config SNI || exit 3
jq -e '.nginx.cdnDown == "" and .nginx.cdn == "down.example.org" and
       .nginx.certificates.cdnDown.hostname == "" and .xray.cdnDownCertHostname == ""' \
       "$SCRIPT_CONFIG_PATH" || exit 4
reset_config_data
FIELD_VALUE="WWW.EXAMPLE.ORG"
if field_hook_cdn; then exit 5; fi
CONFIG_DATA[domain]=DOWN.EXAMPLE.ORG
if handler_change_domain domain; then exit 6; fi
""")
        self.assertEqual(json.loads(self.config.read_text())["nginx"]["domain"], "www.example.org")

    def test_early_acme_failure_restores_the_loaded_site(self):
        self.run_handler(r"""
require_managed_nginx() { :; }
runtime_guard_preflight() { :; }
systemctl() { return 0; }
read_domain_certificate_inputs() { cert_source_reply=1; }
stage_domain_files() {
    echo changed >"$NGINX_CONFIG_DIR/modules-enabled/stream.conf"
    return 1
}
handler_restore_configured_web_backend() { :; }
handler_restore_certificate_renewal_hooks() { :; }
handler_nginx_start() {
    grep -Fxq 'original stream' "$NGINX_CONFIG_DIR/modules-enabled/stream.conf" &&
        touch "$HOME/reloaded"
}
CONFIG_DATA[domain]=new.example.org
if handler_change_domain domain y y apply; then exit 1; fi
test -f "$HOME/reloaded"
""")
        self.check_original()

    def test_unit_requires_an_exact_managed_command_pair(self):
        self.run_handler(r"""
unit="$HOME/nginx.service"
for args in "" " -c /usr/local/nginx/conf/nginx.conf"; do
    command="/usr/sbin/nginx$args -g 'daemon on; master_process on;'"
    printf '%s\n' 'ExecStartPre=/usr/bin/install -g xray-nginx -d /dev/shm/nginx' \
        "ExecStart=$command" "ExecReload=$command -s reload" >"$unit"
    nginx_unit_is_managed "$unit" || exit 1
    echo 'ExecReload=/bin/false' >>"$unit"
    if nginx_unit_is_managed "$unit"; then exit 2; fi
    sed -i '$d;s|/usr/sbin/nginx|/usr/sbin/other|' "$unit"
    if nginx_unit_is_managed "$unit"; then exit 3; fi
done
""")

    def test_recovery_validates_then_reloads_a_running_master_and_propagates_failures(self):
        self.run_handler(r"""
require_managed_nginx() { :; }
handler_restore_configured_web_backend() { :; }
handler_restore_certificate_renewal_hooks() { :; }
handler_sync_nginx_xhttp_path() { :; }
handler_start() { :; }
validate_nginx_effective_config() { order+=test; [[ "$fail" != test ]]; }
systemctl() {
    case "$*" in
        '-q is-active xray') return 3 ;;
        '-q reload nginx') order+=reload; [[ "$fail" != reload ]] ;;
        '-q is-active nginx'|'-q is-enabled nginx') return 0 ;;
        *) return 99 ;;
    esac
}
for fail in none test reload; do
    order=''
    handler_recover_runtime_services; status=$?
    case "$fail" in
        none) [[ "$status:$order" == "0:testreload" ]] || exit 1 ;;
        test) [[ "$status:$order" == "1:test" ]] || exit 2 ;;
        reload) [[ "$status:$order" == "1:testreload" ]] || exit 3 ;;
    esac
done
""")

    def test_unmanaged_service_and_site_cannot_be_overwritten(self):
        foreign = self.available / "new.example.org.conf"
        foreign.write_text("custom site\n# xray_script\n")
        self.run_handler(r"""
ensure_service_users() { touch "$HOME/service-changed"; }
systemctl() { touch "$HOME/service-changed"; }
if handler_nginx_install; then exit 1; fi
if handler_nginx_stop; then exit 2; fi
if handler_nginx_restart; then exit 3; fi
if nginx_site_can_replace new.example.org; then exit 4; fi
test ! -e "$HOME/service-changed"
""")
        self.assertEqual(foreign.read_text(), "custom site\n# xray_script\n")

    def test_reinstall_only_disables_old_managed_sites_and_restores_certificates(self):
        previous = self.work / "previous.json"
        previous.write_text(json.dumps(self.state))
        candidate = self.work / "next.json"
        self.state["nginx"]["domain"] = "new.example.org"
        candidate.write_text(json.dumps(self.state))
        foreign = self.enabled / "unrelated.example.org.conf"
        foreign.write_text("private")
        result = subprocess.run(["bash", "-c", r"""
source core/main.sh || exit 1
mkdir -p "$HOME/.xray-script"
journal=$(create_nginx_artifact_journal "$HOME/previous.json" "$HOME/next.json") || exit 2
stage_nginx_site_transition "$HOME/previous.json" "$HOME/next.json" || exit 3
test ! -L "$NGINX_CONFIG_DIR/sites-enabled/old.example.org.conf" || exit 4
echo replaced >"$NGINX_CONFIG_DIR/certs/old.example.org/fullchain.pem"
restore_nginx_artifact_journal "$journal" || exit 5
cleanup_nginx_artifact_journal "$journal" || exit 6
""", str(ROOT / "core/test.sh")], cwd=ROOT, capture_output=True, text=True, timeout=15,
            env=os.environ | {"HOME": str(self.work), "NGINX_CONFIG_DIR_OVERRIDE": str(self.base)})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.link.is_symlink())
        self.assertEqual(foreign.read_text(), "private")
        self.assertEqual((self.cert / "fullchain.pem").read_text(), "old certificate")
