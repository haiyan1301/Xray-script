"""Offline WARP lifecycle checks. All service operations run against local models."""

import json
import os
from pathlib import Path
import pty
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
DOCKER = r"""
source <(sed '/^main "\$@"/,$d' service/docker.sh) || exit 2
tx="$WARP_TRANSACTION_DIR"
mkdir -p "$WARP_DIR"
echo active > "$WARP_DIR/reg.json"
"""
STUBS = r"""
set -e
systemctl() { return 1; }
docker() { return 1; }
sync() { :; }
sleep() { :; }
timeout() { return 1; }
export -f docker systemctl timeout sleep
"""


class WarpTests(unittest.TestCase):
    def shell(self, body, handler=False, confirm=False):
        with tempfile.TemporaryDirectory() as home:
            state = Path(home) / ".xray-script/config.json"
            state.parent.mkdir()
            config = json.loads((ROOT / "config.json").read_text())
            config["xray"].update(warp=1, tag="Trojan", path="/test/", trojan="test",
                                  target="example.org", serverNames=["example.org"])
            state.write_text(json.dumps(config))
            env = dict(PATH="/usr/bin:/bin:/usr/local/bin", HOME=home,
                       DOCKER_HOST=f"unix://{home}/offline.sock", SYSTEMD_OFFLINE="1",
                       XRAY_CONFIG_PATH_OVERRIDE=f"{home}/runtime", XRAY_BIN_PATH_OVERRIDE=f"{home}/xray")
            code = ("source core/handler.sh || exit 2\n" if handler else DOCKER) + STUBS + body
            master, slave = pty.openpty()
            try:
                if confirm:
                    os.write(master, b"yes\n")
                result = subprocess.run(["bash", "-c", code, "service/docker.sh"], env=env, cwd=ROOT,
                                        capture_output=True, text=True, timeout=25,
                                        stdin=slave if confirm else subprocess.DEVNULL)
            finally:
                os.close(master)
                os.close(slave)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_standalone_mutations_cannot_invalidate_an_inflight_reset(self):
        self.shell(r"""
exec {outer}>"$SCRIPT_CONFIG_PATH.operation.lock"
flock -n "$outer"
disable_warp() { touch "$HOME/disabled"; }
if main --disable-warp; then exit 1; fi
[[ ! -f "$HOME/disabled" ]]
_XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD="$outer" main --disable-warp
[[ -e "$HOME/disabled" ]]
if flock -n "$SCRIPT_CONFIG_PATH.operation.lock" true; then exit 1; fi
""")

    def test_purge_unknown_state_failed_removal_and_retry(self):
        self.shell(r"""
mkdir "$tx"
touch "$tx/backup" "$HOME/live"
docker() {
    case "$1" in
        info) [[ "$failure" != offline ]] ;;
        inspect) [[ "$failure" != inspect && "${!#}" == "$WARP_NAME" && -e "$HOME/live" ]] && echo running ;;
        container) if [[ -e "$HOME/live" ]]; then echo "$WARP_NAME"; fi ;;
        rm) [[ "$failure" != rm ]] || return 1; [[ "$failure" == lingering ]] || rm "$HOME/live" ;;
        image) if [[ "$2" == ls ]]; then echo "$WARP_IMAGE"; fi ;;
        run) [[ "$*" == *"registration delete"* ]] ;;
        *) return 1 ;;
    esac
}
for failure in offline inspect rm lingering; do
    if main --purge-warp 2>"$HOME/log"; then exit 1; fi
    grep -q -- --purge-warp "$HOME/log"
    [[ -f "$tx/backup" && -f "$WARP_DIR/reg.json" && -e "$HOME/live" ]]
done
failure=none
main --purge-warp
[[ ! -e "$WARP_DIR" && ! -e "$tx" && ! -e "$HOME/live" ]]
main --purge-warp
""")

    def test_purge_without_image_retains_credentials_for_rebuild_and_retry(self):
        self.shell(r"""
docker() {
    case "$1 $2" in
        "info "|"container "*) return 0 ;;
        "image ls") if [[ "$rebuilt" == yes ]]; then echo "$WARP_IMAGE"; fi ;;
        "run "*) [[ "$*" == *"$WARP_IMAGE"* ]] && touch "$HOME/retired" ;;
        "image rm") return 0 ;;
        *) return 1 ;;
    esac
}
rebuilt=no
if main --purge-warp; then exit 1; fi
pending=("$DOCKER_DIR"/.warp-retire.*)
[[ "$(cat "$pending/data/reg.json")" == active && ! -e "$HOME/retired" ]]
touch "$pending/pinned"
rebuilt=yes
main --purge-warp
[[ ! -e "$pending" && ! -e "$WARP_DIR" && -f "$HOME/retired" ]]
""")

    def test_retirement_resumes_between_docker_tag_and_pin_marker(self):
        self.shell(r"""
quarantined="$(mktemp -d "$DOCKER_DIR/.warp-retire.XXXXXXXXXX")"
mkdir "$quarantined/data"
echo old > "$quarantined/data/reg.json"
tag="xray-script-warp:retire-${quarantined##*.}"
docker() {
    case "$1 $2" in
        "image ls") echo "$tag" ;;
        "run "*) [[ "$*" == *"src=$quarantined/data,"* && "$*" == *"$tag"* ]] && touch "$HOME/retired" ;;
        "image rm") [[ "$3" == "$tag" && -f "$HOME/retired" ]] && touch "$HOME/deleted" ;;
        *) return 1 ;;
    esac
}
main --retry-warp-retirements
[[ ! -e "$quarantined" && -f "$HOME/deleted" && "$(cat "$WARP_DIR/reg.json")" == active ]]
""")

    def test_retired_identity_needs_no_image_or_second_deletion(self):
        self.shell(r"""
pending="$(mktemp -d "$DOCKER_DIR/.warp-retire.XXXXXXXXXX")"
mkdir "$pending/data"
touch "$pending/data/reg.json" "$pending/pinned" "$pending/retired"
docker() {
    [[ "$1 $2" == "image ls" ]] || { touch "$HOME/unexpected"; return 1; }
    [[ "$listed" == yes ]]
}
listed=no
if main --retry-warp-retirements; then exit 1; fi
[[ -d "$pending" ]]
listed=yes
main --retry-warp-retirements
[[ ! -e "$pending" && ! -e "$HOME/unexpected" ]]
""")

    def test_missing_cli_warns_after_xray_uninstall(self):
        self.shell(r"""
fetch_xray_install_script() { echo 'exit 0'; }
cmd_exists() { return 1; }
cleanup_xray_managed_crons() { :; }
main --purge 2>"$HOME/log"
grep -q -- --purge-warp "$HOME/log"
jq -e '.xray.warp == 0' "$SCRIPT_CONFIG_PATH"
""", handler=True, confirm=True)

    def test_interrupted_reset_purge_preserves_failed_retirement(self):
        self.shell(r"""
mkdir -p "$tx/data"
echo previous > "$tx/data/reg.json"
touch "$tx/new-registration"
docker() {
    case "$1" in
        info|container|tag) return 0 ;;
        image) if [[ "$2" == ls ]]; then echo "$WARP_IMAGE"; fi ;;
        run) [[ "$online" == yes ]] ;;
        *) return 1 ;;
    esac
}
online=no
if main --purge-warp; then exit 1; fi
[[ "$(cat "$DOCKER_DIR"/.warp-retire.*/data/reg.json | sort)" == $'active\nprevious' ]]
online=yes
main --purge-warp
[[ ! -e "$tx" && ! -e "$WARP_DIR" ]]
if compgen -G "$DOCKER_DIR/.warp-retire.*" >/dev/null; then exit 1; fi
""")

    def test_purge_inherits_lock_and_deregisters_stopped_device(self):
        self.shell(r"""
base="$SCRIPT_CONFIG_DIR/docker"
mkdir -p "$base/cloudflare-warp"
touch "$base/cloudflare-warp/reg.json"
fetch_xray_install_script() { echo 'exit 0'; }
cleanup_xray_managed_crons() { :; }
docker() {
    case "$1" in
        info|container) return 0 ;;
        image) if [[ "$2" == ls ]]; then echo xray-script-warp:latest; fi ;;
        run) [[ "$*" == *'.warp-retire.'* && "$*" == *'registration delete'* ]] && touch "$HOME/retired" ;;
        *) return 1 ;;
    esac
}
export -f docker
main --purge
[[ -e "$HOME/retired" && ! -e "$base/cloudflare-warp" ]]
if compgen -G "$base/.warp-retire.*" >/dev/null; then exit 1; fi
""", handler=True, confirm=True)

    def test_rollback_retires_only_new_identity(self):
        self.shell(r"""
for mode in keep new; do
    mkdir -p "$tx/data"
    echo original > "$tx/data/reg.json"
    echo candidate > "$WARP_DIR/reg.json"
    touch "$tx/$mode-registration" "$tx/created" "$tx/candidate-started" "$tx/data-snapshot"
    docker() {
        case "$1" in
            container|image) return 0 ;;
            run) [[ "$*" == *"src=$WARP_TRANSACTION_DIR/discarded/data,"* && "$*" == *'registration delete'* ]] || return 1
                 cat "$WARP_TRANSACTION_DIR/discarded/data/reg.json" >> "$HOME/deleted" ;;
            *) return 1 ;;
        esac
    }
    rollback_warp_reset
    [[ "$(cat "$WARP_DIR/reg.json")" == original && ! -e "$tx" ]]
    if [[ "$mode" == keep ]]; then [[ ! -e "$HOME/deleted" ]]; fi
done
[[ "$(cat "$HOME/deleted")" == candidate ]]
""")

    def test_ambiguous_docker_state_keeps_transaction_until_cleanup_is_confirmed(self):
        self.shell(r"""
mkdir "$tx"; touch "$tx/committed" "$HOME/backup"
docker() {
    case "$1 $2" in
        "container ls") if [[ -e "$HOME/backup" ]]; then echo "$WARP_BACKUP_RUNNING"; fi ;;
        "inspect "*) [[ "${!#}" == "$WARP_BACKUP_RUNNING" && -e "$HOME/backup" ]] && echo exited ;;
        "rm -f") if [[ "$failure" != lingering ]]; then rm "$HOME/backup"; fi ;;
        "image ls") [[ "$failure" != query ]] || return 1; echo "$WARP_BACKUP_IMAGE" ;;
        "image rm") [[ "$failure" != remove ]] || return 1; echo "$3" >> "$HOME/images" ;;
        *) return 1 ;;
    esac
}
for failure in lingering query remove; do
    if _warp_recover_pending_transaction; then exit 1; fi
    [[ -e "$tx/committed" && ! -e "$HOME/images" ]]
done
failure=none
_warp_recover_pending_transaction
[[ ! -e "$tx" && "$(cat "$HOME/images")" == "$WARP_BACKUP_IMAGE" ]]
""")

    def test_only_successful_connected_status_passes_all_health_checks(self):
        self.shell(r"""
export WARP_STATE_DIR="$WARP_DIR" WARP_CONNECT_TIMEOUT=08
touch "$WARP_DIR/ready"
timeout() {
    if [[ "$*" == *warp-cli* ]]; then
        printf '%s\n' "$WARP_STATUS_SAMPLE"
        return "$rc"
    fi
}
export -f timeout
export WARP_STATUS_SAMPLE rc=0
for WARP_STATUS_SAMPLE in 'Not connected' 'Status update: Disconnected' 'Status update: Connectedness' \
        'Unable to get connected' 'Connected' $'Status update: Connected\nNetwork: healthy'; do
    for rc in 0 124; do
        expected=1
        if [[ "$rc" == 0 && ( "$WARP_STATUS_SAMPLE" == Connected || "$WARP_STATUS_SAMPLE" == 'Status update: Connected'$'\n'* ) ]]; then
            expected=0
        fi
        for check in host health startup; do
            result=0
            case "$check" in
                host) _warp_container_connected || result=$? ;;
                health) bash config/cloudflare-warp/healthcheck.sh || result=$? ;;
                startup) (
                    source <(sed '/^prepare_state_dir$/,$d' config/cloudflare-warp/startup.sh)
                    warp_svc_pid=$$
                    probe_proxy_port() { :; }
                    trap - EXIT
                    if [[ "$expected" == 0 ]]; then wait_for_connected; else status_connected; fi
                ) || result=$? ;;
            esac
            [[ "$result" == "$expected" ]] || { echo "$check $WARP_STATUS_SAMPLE $rc"; exit 1; }
        done
    done
done
""")

    def test_failed_retirement_is_isolated_and_retryable(self):
        self.shell(r"""
mkdir -p "$tx/data"
touch "$tx/committed" "$tx/new-registration"
echo previous > "$tx/data/reg.json"
docker() {
    case "$1" in
        run) [[ "$*" != *"src=$WARP_DIR,"* && "$online" == yes ]] ;;
        container|tag) return 0 ;;
        image) if [[ "$2" == ls ]]; then echo "xray-script-warp:retire-${pending##*.}"; fi ;;
        *) return 1 ;;
    esac
}
online=no
main --finish-reset-warp
pending=("$DOCKER_DIR"/.warp-retire.*)
[[ ! -e "$tx" && "$(cat "$pending/data/reg.json")" == previous ]]
[[ "$(stat -c %a "$pending")" == 700 && -f "$pending/pinned" ]]
_warp_recover_pending_transaction
if main --retry-warp-retirements; then exit 1; fi
online=yes
main --retry-warp-retirements
[[ ! -e "$pending" && "$(cat "$WARP_DIR/reg.json")" == active ]]
""")

    def test_reenable_timeout_preserves_disabled_policy_then_retries(self):
        self.shell(r"""
_warp_recover_pending_transaction() { :; }
build_warp() { :; }
_warp_container_has_expected_runtime() { :; }
_warp_container_state() { echo stopped; }
wait_for_warp() { [[ "$ready" == yes ]] && echo 127.0.0.1; }
docker() { [[ "$1" == info ]] || echo "$*" >> "$HOME/calls"; }
ready=no
if enable_warp; then exit 1; fi
[[ "$(cat "$HOME/calls")" == "$(printf 'start %s\nstop %s' "$WARP_NAME" "$WARP_NAME")" ]]
ready=yes
enable_warp
grep -q '^update --restart=unless-stopped ' "$HOME/calls"
""")

    def test_recovery_checks_usable_endpoint_without_upgrading(self):
        self.shell(r"""
_warp_image_assets_label() { echo outdated; }
_warp_container_ready() { [[ "$ready" == yes ]]; }
docker() {
    case "$*" in
        *PortBindings*) echo '{"40001/tcp":[{"HostIp":"127.0.0.1","HostPort":"40001"}]}' ;;
        *State.Status*) echo running ;;
        *) return 1 ;;
    esac
}
WARP_REPAIR_TIMEOUT=0
ready=yes
main --wait-restored-warp
ready=no
if main --wait-restored-warp; then exit 1; fi
""")

    def test_legacy_runtime_requires_trusted_mount_and_exact_projection(self):
        self.shell(r"""
dir="$SCRIPT_CONFIG_DIR/docker/cloudflare-warp"
mkdir -p "$dir"
docker() {
    [[ "$*" == 'container inspect xray-script-warp' ]] || return 1
    jq -cn --arg src "$SOURCE" '[{Name:"/xray-script-warp", State:{Status:"running"},
        Config:{Image:"xray-script-warp"}, Mounts:[{Type:"bind",RW:true,Source:$src,
        Destination:"/var/lib/cloudflare-warp"}],NetworkSettings:{Networks:{bridge:{IPAddress:"172.17.0.2"}}}}]'
}
export -f docker
runtime_guard_expected_runtime "$SCRIPT_CONFIG" 1 1 172.17.0.2 > "$XRAY_CONFIG_PATH"
export SOURCE="$dir"
(runtime_guard_preflight)
flatten_managed_outbounds "$(cat "$XRAY_CONFIG_PATH")" > "$HOME/flat"
mv "$HOME/flat" "$XRAY_CONFIG_PATH"
(runtime_guard_preflight)
SOURCE="$HOME/wrong"
if (runtime_guard_preflight); then exit 1; fi
SOURCE="$dir"
jq '.outbounds[0].tag="manual"' "$XRAY_CONFIG_PATH" > "$HOME/edited"
mv "$HOME/edited" "$XRAY_CONFIG_PATH"
if (runtime_guard_preflight); then exit 1; fi
""", handler=True)


if __name__ == "__main__":
    unittest.main()
