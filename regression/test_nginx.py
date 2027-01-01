"""Offline Nginx regressions using a private prefix and mocked systemd."""

import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
from tempfile import TemporaryDirectory
import unittest

ROOT = Path(__file__).resolve().parents[1]

# 在副本中替换外部命令。保留真实的归属检查、更新事务、构建记录、服务文件生成和卸载。
MOCKS = r"""
check_os() { :; }
install_nginx_runtime_dependencies() { :; }
compile_dependencies() { :; }
resolve_nginx_source_inputs() { NGINX_SOURCE_VERSION=nginx-1.29.3; NGINX_INPUTS=fixture; }
compute_nginx_inputs() { :; }
source_compile() { mkdir -p objs && cp "$HOME/candidate" objs/nginx; }
uname() { echo x86_64; }
curl() {
    case "$*" in
        *api.github.com*) cat "$HOME/releases.json" ;;
        *releases/download*) cp "$HOME/asset.tar.gz" "$archive_name" ;;
        *) return 1 ;;
    esac
}
getent() { return 0; }
id() { echo xray-nginx; }
chown() { :; }
usermod() { echo "$*" >> "$HOME/users"; [[ "$FAIL" != usermod ]]; }
install() {
    if [[ "$1" == -d ]]; then mkdir -p -- "${!#}"; else command install "$@"; fi
}
systemd-tmpfiles() { :; }
systemctl() {
    local unit="$HOME/etc/systemd/system/nginx.service"
    echo "$*" >> "$HOME/systemctl"
    [[ "$FAIL" != "$1" ]] || return 1
    case "$1" in
        show)
            [[ "$FAIL" != "$3" ]] || return 1
            case "$3" in
                FragmentPath) if [[ -f "$unit" ]]; then echo "$unit"; fi ;;
                LoadState) echo "${LOAD:-not-found}" ;;
                ActiveState) if [[ -f "$HOME/stopped" ]]; then echo inactive; else echo "$ACTIVE"; fi ;;
            esac ;;
        stop) [[ -f "$unit" || "$ACTIVE" == active ]] && touch "$HOME/stopped" ;;
        disable) [[ -f "$unit" ]] ;;
        is-active|is-failed) return 3 ;;
        daemon-reload|restart) return 0 ;;
        *) return 1 ;;
    esac
}
"""

PATHS = r"/(?:usr/local/nginx|usr/sbin/nginx|usr/lib/systemd|lib/systemd|etc/systemd|etc/tmpfiles.d|etc/init.d|dev/shm/nginx|var/log/nginx)"


class NginxService(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = self.root = Path(temp.name).resolve()
        self.prefix = root / "usr/local/nginx"
        self.unit = root / "etc/systemd/system/nginx.service"
        self.link = root / "usr/sbin/nginx"
        self.tmpfiles = root / "etc/tmpfiles.d/xray-nginx-shm.conf"
        self.users = root / "users"
        self.messages = json.loads((ROOT / "i18n/zh.json").read_text())["nginx"]
        for folder in ("service", "lib", "i18n", "bin", "etc/systemd/system", "usr/sbin", "etc/tmpfiles.d"):
            (root / folder).mkdir(parents=True)
        # Executable allowlist excludes systemctl, the network, package and account tools.
        for tool in ("bash basename cat chmod cmp cp date dirname find flock grep head install jq ln "
                     "mkdir mktemp mv readlink rm rmdir sed sha256sum sort tar gzip touch tr").split():
            (root / "bin" / tool).symlink_to(shutil.which(tool))
        for path in (ROOT / "lib").glob("*.sh"):
            (root / "lib" / path.name).write_text(self.redirect(path))
        shutil.copy(ROOT / "i18n/zh.json", root / "i18n")
        script = re.sub(r"^PATH=.*$", 'PATH="$HOME/usr/sbin:$HOME/bin"', self.redirect("service/nginx.sh"), flags=re.M)
        self.assertTrue(script.rstrip().endswith('main "$@"'))
        (root / "service/nginx.sh").write_text(script.rsplit('main "$@"', 1)[0] + MOCKS + '\nmain "$@"\n')

    def redirect(self, path):
        return re.sub(PATHS, lambda m: str(self.root) + m[0], (ROOT / path).read_text())

    def execute(self, *args, fail="", active="inactive", status=0, **env):
        result = subprocess.run(["bash", "service/nginx.sh", *args], cwd=self.root, text=True,
            env=dict(HOME=str(self.root), PATH=str(self.root / "bin"), FAIL=fail, ACTIVE=active, **env),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
        self.assertEqual(result.returncode, status, result.stdout)
        return result.stdout

    def binary(self, path, version):
        path.write_text(f"""#!/bin/sh
[ "$1" = -t ] && exit 0
[ "$1" = -V ] || exit 1
echo 'nginx version: nginx/{version}'
echo 'configure arguments: --prefix={self.prefix} --with-stream --with-stream_ssl_preread_module --with-http_ssl_module --with-http_v2_module --with-http_v3_module --with-google_perftools_module'
""")
        path.chmod(0o755)

    def layout(self, with_unit=True):
        for directory in ("sbin", "conf", "modules"):
            (self.prefix / directory).mkdir(parents=True, exist_ok=True)
        self.binary(self.prefix / "sbin/nginx", "1.28.0")
        (self.prefix / "conf/nginx.conf").touch()
        (self.prefix / "conf/mime.types").touch()
        self.link.symlink_to(self.prefix / "sbin/nginx")
        if with_unit:
            self.unit.write_text(self.redirect("config/nginx/nginx.service"))

    def release(self, missing_url=False):
        name = "20260101-000000-nginx-1.29.3-boringssl-20260101-abcdef123456-amd64"
        self.binary(self.root / "candidate", "1.29.3")
        (self.root / "mime.types").write_text("types {\n}\n")
        archive = self.root / "asset.tar.gz"
        with tarfile.open(archive, "w:gz") as tar:
            tar.add(self.root / "candidate", arcname=f"{name}/sbin/nginx")
            tar.add(self.root / "mime.types", arcname=f"{name}/conf/mime.types")
        asset = {"name": f"{name}.tar.gz", "digest": "sha256:" + hashlib.sha256(archive.read_bytes()).hexdigest()}
        if not missing_url:
            asset["browser_download_url"] = f"https://github.com/haiyan1301/Xray-script/releases/download/{name}/{name}.tar.gz"
        (self.root / "releases.json").write_text(json.dumps([{"draft": False, "prerelease": False, "assets": [asset]}]))

    def test_staging_failure_stops_mutation_without_blocking_help_or_purge(self):
        self.layout()
        foreign = self.root / "manual"
        foreign.mkdir()
        (self.root / "bin/mktemp").unlink()
        for op in ("--install", "--service-config", "--update"):
            self.execute(op, status=1, TMPFILE_DIR=foreign)
        self.assertFalse((self.root / "systemctl").exists())
        self.assertFalse(self.users.exists())
        self.execute("--help", TMPFILE_DIR=foreign)
        self.execute("--purge", status=1)
        self.assertFalse((self.root / "stopped").exists())
        # A unit backup under systemd still works if the project is read-only.
        tool = self.root / "bin/mktemp"
        tool.write_text(f'#!/bin/sh\n[ "$1" != -d ] || exit 1\nexec {shutil.which("mktemp")} "$@"\n')
        tool.chmod(0o755)
        self.execute("--purge", TMPFILE_DIR=foreign)
        self.assertTrue(foreign.is_dir())
        self.assertFalse(self.prefix.exists())

    def test_cron_cannot_race_handler_but_inherited_lock_works(self):
        self.layout()
        self.release()
        (self.root / ".xray-script").mkdir()
        shutil.copy(ROOT / "config.json", self.root / ".xray-script")
        shutil.copytree(ROOT / "core", self.root / "core")
        (self.root / "core/handler.sh").write_text(self.redirect("core/handler.sh"))
        result = subprocess.run(["bash", "-es"], cwd=self.root, text=True, capture_output=True,
            env=dict(HOME=str(self.root), PATH=str(self.root / "bin")), timeout=20, input=r"""
source core/handler.sh
runtime_guard_acquire_lock
if bash "$NGINX_PATH" --update --brotli; then exit 1; fi
[[ ! -f "$HOME/systemctl" ]]
exec_nginx --update --brotli
if bash "$NGINX_PATH" --update --brotli; then exit 2; fi
runtime_guard_release_lock
bash "$NGINX_PATH" --update --brotli
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.tmpfiles.exists())
        config = self.root / ".xray-script/config.json"
        state = json.loads(config.read_text())
        self.assertEqual(state["nginx"]["version"], "1.29.3")
        state["xray"]["tag"] = "SNI"
        config.write_text(json.dumps(state))
        self.execute("--purge", status=1)
        self.assertTrue(self.link.exists())

    def test_purge_refuses_unowned_sites_before_stopping(self):
        self.layout()
        path = self.prefix / "conf/sites-enabled/custom.conf"
        path.parent.mkdir()
        path.write_text("server {}")
        self.execute("--purge", status=1)
        self.assertEqual(path.read_text(), "server {}")
        path.rename(path.with_name(".saved.conf"))
        self.execute("--purge", status=1)
        self.assertEqual(path.with_name(".saved.conf").read_text(), "server {}")
        self.assertFalse((self.root / "stopped").exists())

    def test_purge_missing_unit_requires_known_systemd_state(self):
        self.layout(False)
        self.tmpfiles.touch()
        wants = self.unit.parent / "multi-user.target.wants/nginx.service"
        wants.parent.mkdir()
        wants.symlink_to("../nginx.service")
        for fail in ("FragmentPath", "LoadState", "ActiveState", "stop"):
            self.execute("--purge", active="active", fail=fail, status=1)
        self.execute("--purge", fail="daemon-reload", status=1)
        self.execute("--purge", LOAD="error", status=1)
        self.assertTrue(self.link.exists() and self.tmpfiles.exists() and wants.is_symlink())
        self.execute("--purge")
        self.assertFalse(self.prefix.exists() or self.link.is_symlink() or self.tmpfiles.exists() or wants.is_symlink())

    def test_purge_loaded_master_with_deleted_unit(self):
        self.layout(False)
        self.execute("--purge", active="active", LOAD="loaded")
        self.assertTrue((self.root / "stopped").exists())
        self.assertFalse(self.prefix.exists())

    def test_purge_failure_keeps_managed_installation_for_retry(self):
        self.layout()
        before = self.unit.read_bytes()
        for fail in ("stop", "disable", "daemon-reload"):
            self.execute("--purge", fail=fail, status=1)
            self.assertTrue(self.link.exists())
            self.assertEqual(self.unit.read_bytes(), before)
        self.execute("--purge")
        self.assertFalse(self.unit.exists() or self.prefix.exists())

    def test_current_build_retries_failed_service_configuration_once(self):
        self.release()
        for args in (["--prebuilt"], []):
            with self.subTest(args=args):
                self.layout()
                out = self.execute("--update", *args, fail="usermod", status=1)
                self.assertNotIn(self.messages["prebuilt"]["install_ok"], out)
                self.assertFalse(self.tmpfiles.exists())
                self.users.unlink()
                self.execute("--update")
                self.assertTrue(self.users.exists() and self.tmpfiles.exists())
                self.users.unlink()
                self.execute("--update")
                self.assertFalse(self.users.exists())
                self.execute("--purge")
                self.assertFalse(self.prefix.exists())

    def test_first_install_retries_and_success_follows_configuration(self):
        self.release()
        args = ("--install", "--prebuilt")
        out = self.execute(*args, fail="usermod", status=1)
        self.assertNotIn(self.messages["prebuilt"]["install_ok"], out)
        self.assertFalse(self.unit.exists())
        self.execute(*args)
        self.assertTrue(self.unit.exists())
        self.execute("--purge")
        out = self.execute(*args)
        self.assertLess(out.index(self.messages["service"]["complete"]), out.index(self.messages["prebuilt"]["install_ok"]))

    def test_restart_retry_after_replacing_legacy_unit(self):
        self.layout()
        self.unit.write_text(self.unit.read_text().replace("UMask=0007", "UMask=0022"))
        self.execute("--service-config", active="active", fail="daemon-reload", status=1)
        self.execute("--service-config", active="active")
        calls = (self.root / "systemctl").read_text()
        self.assertIn("restart nginx", calls)
        self.assertIn("restart xray", calls)

    def test_protocol_install_defers_legacy_unit_xray_restart_until_new_json(self):
        self.layout()
        self.unit.write_text(self.unit.read_text().replace("UMask=0007", "UMask=0022"))
        (self.root / ".xray-script").mkdir()
        shutil.copy(ROOT / "config.json", self.root / ".xray-script")
        result = subprocess.run(["bash", "-es"], cwd=self.root, text=True, capture_output=True,
            env=dict(HOME=str(self.root), PATH=str(self.root / "bin"), ACTIVE="active", FAIL=""), timeout=20,
            input=r"""
exec {lock}>"$HOME/.xray-script/config.json.operation.lock"
flock -n "$lock"
exec {writes}>>"$HOME/digests"
export _XRAY_RUNTIME_GUARD_INHERITED_LOCK_FD="$lock" _XRAY_INSTALL_DIGEST_FD="$writes"
export _XRAY_INSTALL_EXPECTED_RUNTIME=absent
digest="$(sha256sum < "$HOME/.xray-script/config.json")"
export _XRAY_INSTALL_EXPECTED_SCRIPT="${digest%% *}"
bash service/nginx.sh --service-config
""")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = (self.root / "systemctl").read_text()
        self.assertIn("restart nginx", calls)
        self.assertNotIn("restart xray", calls)
        self.assertFalse((self.prefix / ".xray-script-service-pending").exists())

    def test_release_errors_have_diagnostics(self):
        (self.root / "releases.json").write_text("[]")
        self.assertIn(self.messages["prebuilt"]["no_release"], self.execute("--install", "--prebuilt", status=1))
        self.release(missing_url=True)
        self.assertIn(self.messages["prebuilt"]["digest_failed"], self.execute("--install", "--prebuilt", status=1))


class NginxSites(unittest.TestCase):
    def run_handler(self, body):
        with TemporaryDirectory() as tmp:
            work = Path(tmp)
            state = json.loads((ROOT / "config.json").read_text())
            state["xray"].update(tag="CDN", cdnBackend="nginx", path="/v1.2/api/")
            state["nginx"].update(cdn="up.example.com", cdnDown="down.example.com")
            config = work / "config.json"
            config.write_text(json.dumps(state))
            result = subprocess.run(["bash", "-es"], input=r"""
source core/handler.sh
require_managed_nginx() { :; }
cmd_exists() { return 1; }
systemctl() { [[ "$2" != "$FAIL" ]]; }
validate_nginx_effective_config() {
    grep -q 'location /v1.2/api/ {' "$up" && [[ -L "$down" && "$FAIL" != test ]]
}
t() { echo "$1"; }
mkdir -p "$NGINX_CONFIG_DIR"/{sites-available,sites-enabled}
for host in up down; do
    cp config/nginx/conf/sites-available/cdn.example.com.conf "$NGINX_CONFIG_DIR/sites-available/$host.example.com.conf"
done
up="$NGINX_CONFIG_DIR/sites-enabled/up.example.com.conf"
down="$NGINX_CONFIG_DIR/sites-enabled/down.example.com.conf"
ln -s ../sites-available/up.example.com.conf "$up"
""" + body, cwd=ROOT, env=dict(HOME=tmp, SCRIPT_CONFIG_PATH_OVERRIDE=str(config),
                NGINX_CONFIG_DIR_OVERRIDE=str(work / "nginx"), NGINX_SERVICE_PATH_OVERRIDE=str(work / "unit")),
                text=True, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(list((work / "nginx").glob(".xhttp.*")))

    def test_foreign_enabled_site_aborts_entire_pair(self):
        self.run_handler(r"""
echo private > "$down"
if handler_nginx_restart; then exit 1; fi
[[ ! -L "$down" && "$(cat "$down")" == private ]]
mv "$down" "$HOME/private"
ln -s "$HOME/private" "$down"
if handler_sync_nginx_xhttp_path; then exit 2; fi
[[ "$down" -ef "$HOME/private" ]]
grep -q 'location /yourpath {' "$up"
""")

    def test_rollback_and_commit_of_site_pair(self):
        self.run_handler(r"""
cp "$up" "$down"
for FAIL in test restart; do
    if handler_nginx_restart if-needed; then exit 1; fi
    [[ ! -L "$down" ]]
    grep -q 'location /yourpath {' "$up"
    grep -q 'location /yourpath {' "$down"
done
rm "$down"
FAIL=reload
if handler_nginx_start recover; then exit 2; fi
[[ ! -L "$down" ]]
FAIL=none
handler_nginx_restart if-needed
grep -q 'location /v1.2/api/ {' "$down"
[[ "$(readlink "$up")" == ../sites-available/up.example.com.conf ]]
FAIL=restart
handler_nginx_restart if-needed
""")

    def test_limit_conf_conflicts_only_reject_nginx_paths(self):
        self.run_handler(r"""
for word in WordPress WP-ADMIN wp-content wp-includes phpinfo wlwmanifest phpMyAdmin xmlrpc; do
    path="/api/pre${word}Suffix/"
    validate_xhttp_path "$path"
    if validate_nginx_xhttp_path "$path"; then exit 1; fi
done
validate_nginx_xhttp_path /v1.2/wpadmin/
SCRIPT_CONFIG="$(jq '.xray.path="/wp-admin/api/"' <<<"$SCRIPT_CONFIG")"
if handler_sync_nginx_xhttp_path; then exit 2; fi
grep -q 'location /yourpath {' "$up"
""")


if __name__ == "__main__":
    unittest.main()
