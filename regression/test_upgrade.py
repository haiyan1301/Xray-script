"""Core replacement, live routing drift and service failures with a temporary installer."""

from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SETUP = r"""
set -eo pipefail
mkdir "$HOME/.xray-script"
cp config.json "$HOME/.xray-script/config.json"
source core/handler.sh
ensure_service_users() { :; }
set_xray_config_permissions() { chmod 600 "$1"; }
prepare_xray_managed_logs() { :; }
sync() { :; }
log_error() { echo "$*" >&2; }
t() { echo "$1"; }
systemctl() {
    echo "$*" >> "$HOME/calls"
    case "$*" in
        "-q is-active xray") [[ -e "$HOME/running" ]] || return 3 ;;
        "-q is-enabled xray") [[ -e "$HOME/enabled" ]] ;;
        "-q restart xray") rm -f "$HOME/running"; [[ "$failure" != restart ]] && touch "$HOME/running" ;;
        "-q start xray") touch "$HOME/running" ;;
        "-q stop xray") rm -f "$HOME/running" ;;
        "-q enable xray") touch "$HOME/enabled" ;;
        "-q disable xray") rm -f "$HOME/enabled" ;;
        "reset-failed xray") return 0 ;;
        *) return 1 ;;
    esac
}
fetch_xray_install_script() {
    cat <<'INSTALL'
[[ "$*" == "install --version v26.12.22 --manually-restart-later" ]] || exit 7
cp "$HOME/replacement" "$XRAY_BIN_PATH_OVERRIDE"
if [[ "$failure" == drift ]]; then echo "edited externally" > "$XRAY_CONFIG_PATH_OVERRIDE"; fi
INSTALL
}
cat > "$HOME/replacement" <<'BIN'
#!/bin/bash
case "$1 $2" in
    "-version ") echo "Xray 26.12.22 (test)" ;;
    "run -test")
        if [[ "${!#}" == stdin: ]]; then
            touch "$HOME/probed"
            echo 'SOCKS settings.servers has been removed' >&2; exit 1
        fi
        if [[ "$failure" == compatible ]]; then
            jq -e '.log.access=="none"' "${!#}" >/dev/null
            exit $?
        fi
        [[ "$failure" != validation ]] || exit 6
        jq -e '.outbounds[0].settings.address=="127.0.0.1" and
            .outbounds[1].settings.id=="saved-id" and .outbounds[2].settings.pass=="saved-pass" and
            .outbounds[3].settings.servers[0].port==9876 and .log.access=="none"' "${!#}" >/dev/null
        ;;
    *) exit 3 ;;
esac
BIN
chmod 700 "$HOME/replacement"
printf '#!/bin/bash\necho "Xray 26.10.21 (test)"\n' > "$XRAY_BIN_PATH"
chmod 700 "$XRAY_BIN_PATH"
cat > "$XRAY_CONFIG_PATH" <<'JSON'
{
  "log":{"access":"saved-log"},
  "inbounds":[], "routing":{"rules":[]},
  "outbounds":[
    {"tag":"warp","protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":40001}]}},
    {"tag":"xray-script-relay-one","protocol":"vless","settings":{"vnext":[
      {"address":"example.org","port":443,"users":[{"id":"saved-id","encryption":"none"}]}]}},
    {"tag":"xray-script-relay-two","protocol":"socks","settings":{"servers":[
      {"address":"example.org","port":1234,"users":[{"user":"name","pass":"saved-pass"}]}]}},
    {"tag":"external","protocol":"other","settings":{"servers":[{"port":9876}]}}
  ]
}
JSON
XRAY_CONFIG="$(cat "$XRAY_CONFIG_PATH")"
SCRIPT_CONFIG="$(jq '.xray.version="v26.10.21" | .xray.githubProxy="n"' config.json)"
runtime_guard_record_candidate
printf '%s\n' "$SCRIPT_CONFIG" > "$SCRIPT_CONFIG_PATH"
cp "$XRAY_CONFIG_PATH" "$HOME/before"
cp "$SCRIPT_CONFIG_PATH" "$HOME/state"
cp "$XRAY_BIN_PATH" "$HOME/original"
runtime_guard_preflight
export failure=none
"""


class CoreUpgrade(unittest.TestCase):
    def shell(self, body):
        with tempfile.TemporaryDirectory() as home:
            env = dict(HOME=home, TMPDIR=home, PATH="/usr/bin:/bin:/usr/local/bin",
                       XRAY_CONFIG_PATH_OVERRIDE=f"{home}/runtime.json", XRAY_BIN_PATH_OVERRIDE=f"{home}/xray")
            result = subprocess.run(["bash", "-c", SETUP + body], env=env, cwd=ROOT,
                                    capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=25)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

    def test_menu_upgrade_preserves_custom_json_without_adopting_routes(self):
        self.shell(r"""
handler_xray_version() { [[ "$*" == 'release n' ]] && echo v26.12.22; }
failure=compatible
touch "$HOME/running"
for mode in changed legacy custom; do (
    case "$mode" in
    changed) jq '.outbounds[0].settings.servers[0].port=40002' "$HOME/before" > "$XRAY_CONFIG_PATH" ;;
    legacy) jq 'del(.xray.runtimeRoutingSnapshot)' "$HOME/state" > "$SCRIPT_CONFIG_PATH" ;;
    custom) printf ' { "inbounds" : [] }\n\n' > "$XRAY_CONFIG_PATH" ;;
    esac
    cp "$XRAY_CONFIG_PATH" "$HOME/edited"
    jq 'del(.xray.version)' "$SCRIPT_CONFIG_PATH" > "$HOME/old"
    main --install release y > "$HOME/log" 2>&1 || { cat "$HOME/log"; exit 1; }
    cmp "$XRAY_CONFIG_PATH" "$HOME/edited"
    cmp "$HOME/old" <(jq 'del(.xray.version)' "$SCRIPT_CONFIG_PATH")
    jq -e '.xray.version=="v26.12.22"' "$SCRIPT_CONFIG_PATH"
    [[ -f "$HOME/running" && ! -e "$HOME/enabled" && ! -e "$HOME/probed" ]]
    if grep -Eq 'manual outbound|Back up|请先备份|config_update' "$HOME/log"; then exit 2; fi
    cp "$HOME/state" "$SCRIPT_CONFIG_PATH"; cp "$HOME/before" "$XRAY_CONFIG_PATH"
    cp "$HOME/original" "$XRAY_BIN_PATH"
); done
""")

    def test_rejected_custom_runtime_never_migrates_based_on_tag_alone(self):
        self.shell(r"""
jq '.routing.rules += [{"domain":["domain:edited.example"],"outboundTag":"warp"}]' "$HOME/before" > "$XRAY_CONFIG_PATH"
cp "$XRAY_CONFIG_PATH" "$HOME/edited"
if main --install v26.12.22 y y > "$HOME/log" 2>&1; then exit 1; fi
grep -q 'incompatible_runtime' "$HOME/log"
[[ ! -e "$HOME/probed" ]]
cmp "$XRAY_CONFIG_PATH" "$HOME/edited"
cmp "$SCRIPT_CONFIG_PATH" "$HOME/state"
cmp "$XRAY_BIN_PATH" "$HOME/original"
""")

    def test_legacy_migration_requires_a_matching_independent_rendering(self):
        self.shell(r"""
jq 'del(.xray.runtimeRoutingSnapshot)' "$HOME/state" > "$SCRIPT_CONFIG_PATH"
cp "$SCRIPT_CONFIG_PATH" "$HOME/legacy"
runtime_guard_expected_runtime() { cat "$HOME/before"; }
jq '.outbounds[0].settings.servers[0].port=40123' "$HOME/before" > "$XRAY_CONFIG_PATH"
if main --install v26.12.22 y y > "$HOME/log" 2>&1; then exit 1; fi
if grep -Eq 'manual outbound|Back up|请先备份|config_update' "$HOME/log"; then exit 2; fi
cmp "$HOME/legacy" "$SCRIPT_CONFIG_PATH"
cmp "$HOME/original" "$XRAY_BIN_PATH"
cp "$HOME/before" "$XRAY_CONFIG_PATH"
main --install v26.12.22 y y
jq -e '.outbounds[0].settings.address=="127.0.0.1"' "$XRAY_CONFIG_PATH"
snapshot="$(runtime_routing_snapshot "$(cat "$XRAY_CONFIG_PATH")")"
jq -e --argjson snapshot "$snapshot" '.xray.runtimeRoutingSnapshot==$snapshot' "$SCRIPT_CONFIG_PATH"
""")

    def test_core_only_update_with_missing_config_keeps_live_process(self):
        self.shell(r"""
rm "$XRAY_CONFIG_PATH"
touch "$HOME/running"
if main --install v26.12.22 y y > "$HOME/log" 2>&1; then exit 1; fi
grep -q 'missing_runtime' "$HOME/log"
[[ -f "$HOME/running" && ! -e "$HOME/calls" && ! -e "$XRAY_CONFIG_PATH" ]]
cmp "$SCRIPT_CONFIG_PATH" "$HOME/state"
cmp "$XRAY_BIN_PATH" "$HOME/original"
""")

    def test_upgrade_cannot_turn_off_incremental_protection(self):
        self.shell(r"""
runtime_guard_disarm
failure=compatible
jq '.outbounds += [{"tag":"manual","protocol":"freedom"}]' "$HOME/before" > "$XRAY_CONFIG_PATH"
cp "$XRAY_CONFIG_PATH" "$HOME/edited"
main --install v26.12.22 y y
handler_warp() { touch "$HOME/unexpected"; }
handler_relay() { touch "$HOME/unexpected"; }
handler_routing() { touch "$HOME/unexpected"; }
handler_prepare_protocol_services() { touch "$HOME/unexpected"; }
for option in --warp --relay --routing --xray-config --script-config --reset-warp --cdn-backend; do
    if main "$option" > "$HOME/log" 2>&1; then exit 1; fi
    grep -q 'manual outbound/routing/inbound changes' "$HOME/log"
done
[[ ! -e "$HOME/unexpected" ]]
cmp "$XRAY_CONFIG_PATH" "$HOME/edited"
""")

    def test_upgrade_migrates_only_generated_peers_and_preserves_lifecycle(self):
        self.shell(r"""
for mode in stopped running; do (
    if [[ "$mode" == running ]]; then touch "$HOME/running"; else touch "$HOME/enabled"; fi
    handler_install v26.12.22 y y
    runtime_guard_assert_current
    snapshot="$(runtime_routing_snapshot "$(cat "$XRAY_CONFIG_PATH")")"
    jq -e --argjson snapshot "$snapshot" '.xray.runtimeRoutingSnapshot==$snapshot and
        .xray.version=="v26.12.22"' "$SCRIPT_CONFIG_PATH"
    jq -e '.log.access=="saved-log" and .outbounds[0].settings.port==40001 and
        .outbounds[1].settings.encryption=="none" and .outbounds[2].settings.user=="name"' "$XRAY_CONFIG_PATH"
    if [[ "$mode" == running ]]; then
        [[ -e "$HOME/running" && ! -e "$HOME/enabled" ]]
        grep -qx -- '-q restart xray' "$HOME/calls"
    else
        [[ ! -e "$HOME/running" && -e "$HOME/enabled" ]]
        if grep -qE ' (re)?start ' "$HOME/calls"; then exit 1; fi
    fi
    cp "$HOME/before" "$XRAY_CONFIG_PATH"; cp "$HOME/state" "$SCRIPT_CONFIG_PATH"
    cp "$HOME/original" "$XRAY_BIN_PATH"; rm -f "$HOME/enabled" "$HOME/running"
); done
""")

    def test_upgrade_failures_restore_original_files_and_running_service(self):
        self.shell(r"""
touch "$HOME/running" "$HOME/enabled"
mv() {
    if [[ "$failure" == state && "${!#}" == "$SCRIPT_CONFIG_PATH" ]]; then return 5; fi
    command mv "$@"
}
sync() { [[ "$failure" != sync || -z "$1" ]]; }
for failure in validation sync restart state; do
    if handler_install v26.12.22 y y; then exit 1; fi
    runtime_guard_assert_current
    cmp "$XRAY_CONFIG_PATH" "$HOME/before"
    cmp "$SCRIPT_CONFIG_PATH" "$HOME/state"
    cmp "$XRAY_BIN_PATH" "$HOME/original"
    [[ -f "$HOME/running" && -f "$HOME/enabled" ]]
    if compgen -G "$XRAY_CONFIG_PATH.upgrade.*" >/dev/null; then exit 1; fi
done
""")

    def test_new_core_cannot_overwrite_an_intervening_edit(self):
        self.shell(r"""
failure=drift
if handler_install v26.12.22 y y; then exit 1; fi
cmp "$XRAY_BIN_PATH" "$HOME/original"
cmp "$SCRIPT_CONFIG_PATH" "$HOME/state"
[[ "$(cat "$XRAY_CONFIG_PATH")" == 'edited externally' ]]
""")

    def test_migration_will_not_silently_drop_a_second_user(self):
        self.shell(r"""
bad="$(jq '.outbounds[1].settings.vnext[0].users += [{"id":"second"}]' "$XRAY_CONFIG_PATH")"
if flatten_managed_outbounds "$bad"; then exit 1; fi
""")

    def test_missing_binary_still_requires_compatible_managed_runtime(self):
        self.shell(r"""
rm -f "$XRAY_BIN_PATH"
handler_install v26.12.22 y y
runtime_guard_assert_current
jq -e '.outbounds[1].settings.id=="saved-id"' "$XRAY_CONFIG_PATH"
""")

    def test_guard_detects_state_edit_immediately_after_rename(self):
        self.shell(r"""
mv() {
    command mv "$@" || return 1
    echo external > "$SCRIPT_CONFIG_PATH"
}
if write_config "$SCRIPT_CONFIG" "$SCRIPT_CONFIG_PATH"; then exit 1; fi
if write_config "$SCRIPT_CONFIG" "$SCRIPT_CONFIG_PATH"; then exit 2; fi
[[ "$(cat "$SCRIPT_CONFIG_PATH")" == external ]]
""")


if __name__ == "__main__":
    unittest.main()
