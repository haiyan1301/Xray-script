"""Exercise Cloudreve and Nginx integration with a local Docker model."""

from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
MODEL = r"""
set -eo pipefail
source <(sed '/^main "\$@"/,$d' service/docker.sh)
mkdir -p "$SCRIPT_CONFIG_DIR"
cp config.json "$SCRIPT_CONFIG_PATH"
sync() { :; }
docker() {
    echo "$*" >> "$HOME/calls"
    case "$*" in
        info) [[ "$fail" != offline ]] ;;
        "ps -aq --filter label=com.docker.compose.project.working_dir=$dir")
            [[ "$fail" != list ]] || return 1
            echo "sidecar-$ver" ;;
        "ps -a --format {{.Names}}") [[ "$fail" != list ]] ;;
        "ps --format {{.Names}}") echo "cloudreve_$ver" ;;
        "inspect --format "*".Config.Labels"*)
            if [[ "$fail" == foreign ]]; then echo /unrelated; else echo "$dir"; fi ;;
        "inspect --format "*".Mounts"*)
            if [[ "$fail" == mounted ]]; then echo project-volume; fi ;;
        "compose down") [[ "$fail" != teardown ]] ;;
        "compose down -v") return 1 ;;
        "compose up -d") return 1 ;;
        "volume ls "*)
            [[ "$fail" != volumes ]] || return 1
            if [[ "$fail" =~ ^(mounted|foreign|labeled)$ && "$*" =~ =(redis_data|temp_data)$ ]]; then
                echo project-volume
            fi ;;
        "volume inspect project-volume")
            hash="$(printf '%s' "$dir" | sha256sum)"
            if [[ "$fail" == foreign ]]; then hash=other; fi
            jq -cn --arg owner "${hash%% *}" '[{Labels:{"xray-script.cloudreve.owner":$owner}}]' ;;
        "volume rm project-volume") touch "$HOME/deleted" ;;
        "rm -f sidecar-$ver") [[ "$fail" != removal ]] ;;
        *) return 2 ;;
    esac
}
"""


class WebBackend(unittest.TestCase):
    def run_model(self, body):
        for version in ("v3", "v4"):
            with self.subTest(version=version), tempfile.TemporaryDirectory(prefix="web & ") as home:
                env = dict(HOME=home, PATH="/usr/bin:/bin", DOCKER_HOST=f"unix://{home}/offline.sock",
                           SYSTEMD_OFFLINE="1", ver=version)
                result = subprocess.run(
                    ["bash", "-c", MODEL + '\ndir="$DOCKER_DIR/cloudreve/$ver"\n' + body, "service/docker.sh"],
                    env=env, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=25,
                )
                self.assertEqual(result.returncode, 0, result.stdout)

    def test_compose_teardown_even_when_only_support_containers_remain(self):
        self.run_model(r"""
fail=offline
main "--stop-cloudreve-$ver"
mkdir -p "$dir"
touch "$dir/docker-compose.yaml"
if main "--stop-cloudreve-$ver"; then exit 1; fi
fail=none
main "--stop-cloudreve-$ver"
grep -qx 'compose down' "$HOME/calls"
[[ -e "$dir/docker-compose.yaml" ]]
rm "$dir/docker-compose.yaml"
main "--stop-cloudreve-$ver"
grep -qx "rm -f sidecar-$ver" "$HOME/calls"
if grep -qE 'volume|down -v' "$HOME/calls"; then exit 1; fi
""")

    def test_orphan_discovery_and_removal_errors_preserve_data_for_retry(self):
        self.run_model(r"""
mkdir -p "$dir"
echo original > "$dir/data"
for fail in list removal volumes; do
    if (main "--purge-cloudreve-$ver"); then exit 1; fi
    [[ "$(cat "$dir/data")" == original ]]
done
fail=none
main "--purge-cloudreve-$ver"
[[ ! -e "$dir" ]]
""")

    def test_failed_install_never_purges_existing_volumes(self):
        self.run_model(r"""
fail=list
if (main "--install-cloudreve-$ver"); then exit 1; fi
[[ ! -e "$dir" ]]
fail=none
if (main "--install-cloudreve-$ver"); then exit 2; fi
[[ ! -f "$dir/docker-compose.yaml" ]]
fail=teardown
if (main "--install-cloudreve-$ver"); then exit 3; fi
file="$dir/docker-compose.yaml"
[[ -s "$file" && "$(stat -c %a "$file")" == 600 ]]
grep -Fq "container_name: cloudreve_$ver" "$file"
hash="$(printf '%s' "$dir" | sha256sum)"
grep -Fq "xray-script.cloudreve.owner: \"${hash%% *}\"" "$file"
if [[ "$ver" == v3 ]]; then
    grep -Eq 'RPC_SECRET=[0-9a-f]{64}$' "$file"
    grep -Fq "$dir/uploads:" "$file"
fi
grep -qx 'compose down' "$HOME/calls"
if grep -qE 'volume rm|down -v' "$HOME/calls"; then exit 4; fi
""")

    def test_generic_project_name_or_container_name_does_not_authorize_reuse_or_removal(self):
        self.run_model(r"""
mkdir -p "$dir"
fail=foreign
if main "--start-cloudreve-$ver"; then exit 1; fi
if (main "--purge-cloudreve-$ver"); then exit 2; fi
[[ -d "$dir" && ! -e "$HOME/deleted" ]]
if grep -qE '^(rm -f|compose |volume rm)' "$HOME/calls"; then exit 3; fi
for fail in mounted labeled; do
    mkdir -p "$dir"
    main "--start-cloudreve-$ver"
    main "--purge-cloudreve-$ver"
    [[ ! -d "$dir" && -f "$HOME/deleted" ]]
    rm "$HOME/deleted"
done
""")

    def test_symlinked_project_aborts_before_docker(self):
        self.run_model(r"""
mkdir -p "$DOCKER_DIR/cloudreve" "$HOME/foreign"
ln -s "$HOME/foreign" "$dir"
touch "$HOME/foreign/data"
if main "--purge-cloudreve-$ver"; then exit 1; fi
[[ -f "$HOME/foreign/data" && ! -f "$HOME/calls" ]]
""")


if __name__ == "__main__":
    unittest.main()
