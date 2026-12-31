"""Run the menu transaction across real handler processes with isolated files."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SETUP = r"""
set -eo pipefail
mkdir -p "$HOME/.xray-script"
source core/main.sh
jq '.language="zh" | .xray += {tag:"Vision",version:"v26.10.21",githubProxy:"n",
    runtimeRoutingSnapshot:{version:1,sha256:("0"*64)}}' config.json > "$SCRIPT_CONFIG_PATH"
cp "$SCRIPT_CONFIG_PATH" "$HOME/before"
load_i18n
export failure=none
cat > "$HOME/services" <<'SH'
sync() { :; }
systemctl() {
    echo "$*" >> "$HOME/services.log"
    case "$*" in
        '-q is-active xray') [[ -f "$HOME/live" ]] || return 3 ;;
        '-q is-enabled xray') [[ -f "$HOME/enabled" ]] ;;
        'show -p MainPID --value xray.service') cat "$HOME/live" ;;
        '-q start xray'|'-q restart xray') echo 102 > "$HOME/live" ;;
        '-q stop xray') rm -f "$HOME/live" ;;
        '-q enable xray') touch "$HOME/enabled" ;;
        '-q disable xray') rm -f "$HOME/enabled" ;;
        'reset-failed xray') return 0 ;;
        *) return 1 ;;
    esac
}
SH
source "$HOME/services"
cat > "$HOME/worker" <<'SH'
source core/handler.sh
source "$HOME/services"
ensure_service_users() { :; }
prepare_xray_managed_logs() { :; }
set_xray_config_permissions() { chmod 600 "$1"; }
handler_public_firewall_ports() { [[ "$failure" != firewall ]]; }
handler_lan_open_firewall() { :; }
handler_restore_certificate_renewal_hooks() {
    [[ "$failure" != permanent ]] || return 1
    [[ "$failure" != hooks ]] || jq -e '.xray.tag == "Vision"' "$SCRIPT_CONFIG_PATH" >/dev/null
}
configure_hy2_ip_renewal_cron() { [[ "$failure" != cron ]]; }
handler_cleanup_previous_sites() { :; }
cleanup_stale_xray_firewall_rules() { :; }
handler_share() { :; }
exec_check_dns() { [[ "$1" == direct.example.org ]]; }
fetch_xray_install_script() {
    cat <<'INSTALL'
[[ "$*" == 'install --version v26.12.31 --manually-restart-later' ]] || exit 10
echo install >> "$HOME/events"
cp "$HOME/new" "$XRAY_BIN_PATH_OVERRIDE"
[[ "$failure" != installer ]] || exit 4
if [[ "$failure" == empty ]]; then echo '{}' > "$XRAY_CONFIG_PATH_OVERRIDE"; fi
INSTALL
}
if [[ "$failure" == editor && "$1" == --xray-config ]]; then
    echo '{"external":true}' > "$XRAY_CONFIG_PATH"
fi
main "$@"
SH
cat > "$HOME/new" <<'BIN'
#!/bin/bash
case "$1 $2" in
    '-version ') echo 'Xray 26.12.31 (test)' ;;
    'run -test')
        [[ "${!#}" != stdin: ]] || exit 0
        echo validate >> "$HOME/events"
        jq -e '.inbounds[1].port==18443 and .log.access=="none"' "${!#}" >/dev/null ;;
    *) exit 1 ;;
esac
BIN
sed 's/26.12.31/26.10.21/' "$HOME/new" > "$XRAY_BIN_PATH_OVERRIDE"
chmod 700 "$HOME/new" "$XRAY_BIN_PATH_OVERRIDE"
cp "$XRAY_BIN_PATH_OVERRIDE" "$HOME/old"
exec_handler() {
    echo "$*" >> "$HOME/steps"
    bash "$HOME/worker" "$@"
}
run_install() {
    printf 'n\nn\nn\n18443\n\nn\n' | install_protocol ss2022 "$@"
}
check_clean() {
    if compgen -G "$HOME/.xray-install.*" || compgen -G "$SCRIPT_CONFIG_PATH.install.*" ||
        compgen -G "$XRAY_RUNTIME_CONFIG_PATH.install.*" || compgen -G "$SCRIPT_CONFIG_PATH.nginx-journal.*"; then
        exit 7
    fi
}
"""


class ReinstallTests(unittest.TestCase):
    def shell(self, body, *, stdin=subprocess.DEVNULL):
        with tempfile.TemporaryDirectory() as home:
            env = dict(HOME=home, TMPDIR=home, PATH="/usr/bin:/bin:/usr/local/bin",
                       XRAY_CONFIG_PATH_OVERRIDE=f"{home}/runtime.json", XRAY_BIN_PATH_OVERRIDE=f"{home}/xray",
                       NGINX_CONFIG_DIR_OVERRIDE=f"{home}/nginx")
            result = subprocess.run(["bash", "-c", SETUP + body], env=env, cwd=ROOT,
                                    capture_output=True, text=True, stdin=stdin, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            self.assertNotRegex(result.stderr, "manual outbound|请先备份|检测到手动修改")
            return result.stderr

    def test_replacement_rebuilds_missing_malformed_and_changed_runtime(self):
        for case, version in (("deleted", "v26.12.31"), ("empty", "v26.12.31"),
                              ("malformed", "v26.12.31"), ("changed", ""), ("deleted", "")):
            with self.subTest(case=case, version=version):
                output = self.shell(f"failure={case}\n" + r"""
case "$failure" in
    malformed) echo 'broken JSON' > "$XRAY_RUNTIME_CONFIG_PATH" ;;
    changed) echo '{"inbounds":[],"outbounds":[],"routing":{"rules":[]}}' > "$XRAY_RUNTIME_CONFIG_PATH" ;;
esac
echo 101 > "$HOME/live"
""" + f"run_install {version}\n" + r"""
[[ "$(head -1 "$HOME/steps")" == '--script-config ss2022' ]]
[[ "$(cat "$HOME/live")" == 102 && -f "$HOME/enabled" ]]
[[ "$(grep -cx validate "$HOME/events")" == 1 ]]
if grep -q -- '--install v26.12.31 y y' "$HOME/steps"; then
    cmp "$HOME/new" "$XRAY_BIN_PATH_OVERRIDE"
    jq -e '.xray.version=="v26.12.31"' "$SCRIPT_CONFIG_PATH"
else
    cmp "$HOME/old" "$XRAY_BIN_PATH_OVERRIDE"
fi
bash -ec 'source core/handler.sh; runtime_guard_preflight'
check_clean
""")
                self.assertEqual(output.count("正在更新 Xray 配置"), 1)

    def test_cancel_before_confirming_sni_does_not_install_or_touch_existing_node(self):
        output = self.shell(r"""
choose_web_backend() { echo v4; }
choose_nginx_install_mode() { echo 1; }
echo 'existing' > "$XRAY_RUNTIME_CONFIG_PATH"
if printf 'n\nn\nn\n\n\nthird-party.example\ndirect.example.org\n!q\n' | install_protocol SNI v26.12.31; then exit 1; fi
cmp "$HOME/before" "$SCRIPT_CONFIG_PATH"
cmp "$HOME/old" "$XRAY_BIN_PATH_OVERRIDE"
[[ "$(cat "$XRAY_RUNTIME_CONFIG_PATH")" == existing && ! -e "$HOME/events" ]]
[[ "$(cat "$HOME/steps")" == '--script-config SNI' ]]
check_clean
""")
        self.assertEqual(output.count("请将自己的域名直接解析到本机公网 IP"), 2)
        self.assertEqual(output.count("供 CDN 使用"), 1)

    def test_declining_interactive_summary_leaves_missing_json_and_old_daemon_alone(self):
        # Only a terminal displays the final confirmation after all fields.
        master, slave = os.openpty()
        with os.fdopen(master, "wb", buffering=0) as keyboard, os.fdopen(slave, "rb") as terminal:
            keyboard.write(b"n\nn\nn\n18443\n\nn\nn\n")
            output = self.shell(r"""
echo 101 > "$HOME/live"
if install_protocol ss2022 v26.12.31; then exit 1; fi
cmp "$HOME/before" "$SCRIPT_CONFIG_PATH"
cmp "$HOME/old" "$XRAY_BIN_PATH_OVERRIDE"
[[ "$(cat "$HOME/live")" == 101 && ! -e "$XRAY_RUNTIME_CONFIG_PATH" && ! -e "$HOME/events" ]]
[[ "$(cat "$HOME/steps")" == '--script-config ss2022' ]]
check_clean
""", stdin=terminal)
        self.assertIn("已取消安装，未做任何改动", output)

    def test_failed_hook_restores_original_core_and_custom_files(self):
        self.shell(r"""
echo '{"untouched":true}' > "$XRAY_RUNTIME_CONFIG_PATH"
failure=hooks
if run_install v26.12.31; then exit 1; fi
grep -q -- '--restore-certificate-hooks' "$HOME/steps"
cmp "$HOME/before" "$SCRIPT_CONFIG_PATH"
cmp "$HOME/old" "$XRAY_BIN_PATH_OVERRIDE"
[[ "$(cat "$XRAY_RUNTIME_CONFIG_PATH")" == '{"untouched":true}' && ! -e "$HOME/live" && ! -e "$HOME/enabled" ]]
check_clean
""")

    def test_failed_reinstall_without_json_preserves_old_process_until_activation(self):
        self.shell(r"""
echo 101 > "$HOME/live"
for failure in installer firewall cron; do
    if run_install v26.12.31; then exit 1; fi
    cmp "$HOME/before" "$SCRIPT_CONFIG_PATH"
    cmp "$HOME/old" "$XRAY_BIN_PATH_OVERRIDE"
    [[ ! -e "$XRAY_RUNTIME_CONFIG_PATH" && "$(cat "$HOME/live")" == 101 ]]
    check_clean
done
if grep -qE ' (stop|start|restart|enable|disable) xray' "$HOME/services.log"; then exit 2; fi
""")

    def test_unrecoverable_old_hooks_keep_recovery_copies(self):
        self.shell(r"""
echo '{"old":true}' > "$XRAY_RUNTIME_CONFIG_PATH"
failure=permanent
if run_install v26.12.31; then exit 1; fi
grep -q -- '--recover-runtime' "$HOME/steps"
cmp "$HOME/old" "$XRAY_BIN_PATH_OVERRIDE"
cmp "$HOME/before" "$SCRIPT_CONFIG_PATH".install.*
cmp "$XRAY_RUNTIME_CONFIG_PATH" "$XRAY_RUNTIME_CONFIG_PATH".install.*
""")

    def test_deleted_runtime_rollback_keeps_previous_boot_policy(self):
        self.shell(r"""
touch "$HOME/enabled"
failure=hooks
if run_install v26.12.31; then exit 1; fi
grep -q -- '--restore-certificate-hooks' "$HOME/steps"
cmp "$HOME/before" "$SCRIPT_CONFIG_PATH"
cmp "$HOME/old" "$XRAY_BIN_PATH_OVERRIDE"
[[ ! -e "$XRAY_RUNTIME_CONFIG_PATH" && ! -e "$HOME/live" && -e "$HOME/enabled" ]]
check_clean
""")

    def test_deleted_runtime_never_leaves_a_failed_candidate_running(self):
        output = self.shell(r"""
echo 101 > "$HOME/live"
failure=hooks
if run_install v26.12.31; then exit 1; fi
cmp "$HOME/before" "$SCRIPT_CONFIG_PATH"
cmp "$HOME/old" "$XRAY_BIN_PATH_OVERRIDE"
[[ ! -e "$XRAY_RUNTIME_CONFIG_PATH" && ! -e "$HOME/live" && ! -e "$HOME/enabled" ]]
check_clean
""")
        self.assertIn("安装前已缺少 config.json，无法重新启动原节点", output)

    def test_missing_runtime_uses_live_xray_listeners_before_nginx_handover(self):
        self.shell(r"""
bash -e <<'SH'
source core/handler.sh
ss() {
    [[ "$*" == *':80 or sport = :443'* ]] || return 1
    echo "$listener"
}
id() { [[ "$*" == '-u xray' ]] && echo 983; }
listener='tcp LISTEN 0 4096 *:443 *:* users:(("xray",pid=101,fd=3))'
if xray_runtime_conflicts_with_nginx; then exit 1; fi
_XRAY_REPLACE_NODE=1
xray_runtime_conflicts_with_nginx
listener='udp UNCONN 0 0 *:443 *:* uid:983 ino:42'
xray_runtime_conflicts_with_nginx
listener='tcp LISTEN 0 4096 *:443 *:* users:(("nginx",pid=102,fd=4)) uid:9830 ino:43'
if xray_runtime_conflicts_with_nginx; then exit 2; fi
SH
""")

    def test_missing_runtime_restores_nginx_even_if_cloudreve_fails(self):
        self.shell(r"""
bash -e <<'SH'
source core/handler.sh
require_managed_nginx() { :; }
validate_nginx_effective_config() { :; }
handler_restore_configured_web_backend() { return 1; }
handler_restore_certificate_renewal_hooks() { echo hooks >> "$HOME/log"; }
systemctl() { echo "$*" >> "$HOME/log"; }
if main --recover-retained-nginx 1 1; then exit 1; fi
grep -Fxq -- '-q reload nginx' "$HOME/log"
grep -Fxq hooks "$HOME/log"
if grep -q xray "$HOME/log"; then exit 2; fi
handler_cloudreve_v3() { return 1; }
handler_cloudreve_v4() { echo "v4 $1" >> "$HOME/log"; }
if main --release-managed-nginx; then exit 3; fi
grep -Fxq 'v4 stop' "$HOME/log"
SH
""")

    def test_new_file_between_parent_check_and_child_preflight_is_preserved(self):
        self.shell(r"""
failure=editor
if run_install v26.12.31; then exit 1; fi
jq -e '.external' "$XRAY_RUNTIME_CONFIG_PATH"
cmp "$HOME/before" "$SCRIPT_CONFIG_PATH".install.*
cmp "$HOME/old" "$HOME"/.xray-install.*/xray
[[ ! -e "$HOME/live" ]]
""")
