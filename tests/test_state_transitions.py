"""Offline state transitions, using temporary files and service doubles."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_service_audit import ROOT


class HandlerCase(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="xray-state-transitions-")
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)
        self.state = json.loads((ROOT / "config.json").read_text())
        self.config = self.work / "state.json"
        self.runtime = self.work / "runtime.json"

    def run_handler(self, body, **env):
        self.config.write_text(json.dumps(self.state))
        result = subprocess.run(["bash", "-c", """
source core/handler.sh || exit 99
t() { echo "$1"; }
log_error() { echo "$1" >&2; }
log_config() { echo "$1" >&2; }
log_warn() { echo "$1" >&2; }
""" + body], cwd=ROOT, env=os.environ | {
            "HOME": str(self.work),
            "XRAY_BIN_PATH_OVERRIDE": str(self.work / "xray"),
            "SCRIPT_CONFIG_PATH_OVERRIDE": str(self.config),
            "XRAY_CONFIG_PATH_OVERRIDE": str(self.runtime),
            "NGINX_CONFIG_DIR_OVERRIDE": str(self.work / "nginx"),
            "NGINX_SERVICE_PATH_OVERRIDE": str(self.work / "nginx.service"),
        } | env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result


class StateTransitions(HandlerCase):
    def test_nginx_paths_and_stream_one_cdn_selection(self):
        self.run_handler("""
for path in /./ /a/../ /a/./b/ /../a/; do
    if validate_xhttp_path "$path"; then exit 1; fi
done
for path in /.secret/ /a/.well-known/ /.well-known/acme-challenge/; do
    validate_xhttp_path "$path" || exit 2
    if validate_nginx_xhttp_path "$path"; then exit 3; fi
done
validate_nginx_xhttp_path /v1.2/path_test-1/ || exit 4
exec_check() { return 0; }
CONFIG_DATA[tag]=CDN
CONFIG_DATA[cdn-down]=down.example.com
FIELD_VALUE=Stream-One
if field_hook_xhttp_mode; then exit 5; fi
FIELD_VALUE=packet-up
field_hook_xhttp_mode || exit 6
reset_config_data
SCRIPT_CONFIG='{"xray":{"xhttpMode":"stream-one"},"nginx":{"cdn":"up.example.com"}}'
FIELD_VALUE=down.example.com
if field_hook_cdn_down; then exit 7; fi
FIELD_VALUE=''
field_hook_cdn_down || exit 8
""")

    def test_warp_port_checks_account_for_transport_and_listener_addresses(self):
        self.state["xray"]["warp"] = 1
        self.run_handler(r"""
exec_check() { return 0; }
for tag in ss2022 Vision XHTTP multi; do
    CONFIG_DATA[tag]="$tag"
    FIELD_VALUE=040001
    if field_hook_port; then exit 1; fi
done
for tag in mKCP hy2; do
    CONFIG_DATA[tag]="$tag"
    FIELD_VALUE=40001
    field_hook_port || exit 2
done
FIELD_VALUE=40001
if field_hook_reverse_port; then exit 3; fi
for addr in '0.0.0.0' '127.0.0.1' '::' localhost ''; do
    if validate_warp_listeners "$(jq -cn --arg addr "$addr" '{inbounds:[{port:443},{port:40001,listen:$addr}]}')"; then exit 4; fi
done
validate_warp_listeners '{"inbounds":[{"port":40001,"streamSettings":{"network":"kcp"}},
    {"port":40001,"settings":{"network":"udp"}},{"port":40001,"listen":"192.0.2.1"}]}' || exit 5
SCRIPT_CONFIG='{"xray":{"warp":0}}'
validate_warp_port_choice 40001 Vision || exit 6
""")

    def test_legacy_purge_only_migrates_an_empty_tombstone(self):
        self.state["rules"] = [{"ruleTag": "stored"}]
        self.state["xray"] = {
            "tag": "", "port": 0, "version": "", "relay": {"active": "", "mode": "", "nodes": []},
            "runtimeRoutingSnapshot": {"version": 0, "sha256": ""},
        }
        body = 'migrate_legacy_xray_purge && echo "$SCRIPT_CONFIG"'
        migrated = json.loads(self.run_handler(body).stdout)
        self.assertEqual(migrated["xray"], json.loads((ROOT / "config.json").read_text())["xray"])
        self.assertEqual(migrated["rules"], self.state["rules"])
        for existing in [self.runtime, self.work / "xray"]:
            existing.touch()
            self.assertEqual(json.loads(self.run_handler(body).stdout), self.state)
            existing.unlink()
        self.state["xray"]["uuid"] = "still in use"
        self.assertEqual(json.loads(self.run_handler(body).stdout), self.state)

    def test_reset_preserves_both_service_flags_and_verifies_old_endpoint(self):
        self.runtime.write_text('{"inbounds":[]}')
        self.run_handler(r"""
cmd_exists() { return 0; }
runtime_guard_preflight() { :; }
runtime_guard_assert_current() { :; }
handler_xray_config() { :; }
commit_xray_and_script_config() { :; }
report_xray_service_failure() { :; }
systemctl() {
    [[ "${*: -1}" == xray ]] || { touch "$HOME/unexpected"; return 1; }
    case "$*" in
        *is-active*) [[ "$live" == 1 ]] ;;
        *is-enabled*) [[ "$boot" == 1 ]] ;;
        *restart*) live=1 ;;
        *reset-failed*) : ;;
        *) touch "$HOME/unexpected"; return 1 ;;
    esac
}
exec_docker() {
    echo "$*" >>"$HOME/docker"
    case "$1" in
        --warp-status) echo stopped ;;
        --prepare-reset-warp) echo 127.0.0.1 ;;
        --disable-warp) [[ "$failure" != stop ]] ;;
        --commit-reset-warp) [[ "$failure" != commit ]] ;;
        --warp-health) return 1 ;;
        --wait-restored-warp) [[ "$failure" != health ]] ;;
        --clean-container-logs|--rollback-reset-warp|--finish-reset-warp) : ;;
        *) touch "$HOME/unexpected"; return 1 ;;
    esac
}
for live_start in 0 1; do
    for boot_start in 0 1; do
        for failure in none commit stop; do
            live=$live_start boot=$boot_start
            : >"$HOME/docker"
            handler_reset_warp; rc=$?
            [[ "$live" == "$live_start" && "$boot" == "$boot_start" ]] || exit 1
            if [[ "$failure" == none ]]; then
                [[ "$rc" == 0 ]] && grep -qx -- '--commit-reset-warp 0 defer' "$HOME/docker" || exit 2
                grep -qx -- '--finish-reset-warp' "$HOME/docker" || exit 3
            else
                [[ "$rc" == 1 ]] && grep -qx -- '--rollback-reset-warp' "$HOME/docker" || exit 4
                if grep -q -- '--finish-reset-warp' "$HOME/docker"; then exit 5; fi
            fi
        done
    done
done
failure=health
_WARP_RESET_XRAY_WAS_ACTIVE=0
_WARP_RESET_XRAY_WAS_ENABLED=0
live=0 boot=0
if _warp_reset_rollback '{"xray":{"warp":1}}' '{"inbounds":[]}'; then exit 6; fi
grep -qx -- '--wait-restored-warp' "$HOME/docker" || exit 7
jq -e '.xray.warp == 0' <<<"$SCRIPT_CONFIG" || exit 8
test ! -f "$HOME/unexpected"
""")
