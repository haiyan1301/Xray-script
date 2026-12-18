"""Release and source-update regression tests, isolated from system paths."""

import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import tarfile
import tempfile
import unittest

from test_service_audit import ROOT, definitions


FLAGS = ("--prefix=/usr/local/nginx --with-stream --with-stream_ssl_preread_module "
         "--with-http_ssl_module --with-http_v2_module --with-http_v3_module "
         "--with-google_perftools_module")


class NginxUpdateTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="nginx-build-audit-")
        self.addCleanup(folder.cleanup)
        self.work = Path(folder.name)
        self.prefix = self.work / "nginx"
        self.binary = self.prefix / "sbin/nginx"
        self.binary.parent.mkdir(parents=True)
        (self.prefix / "modules").mkdir()
        self.write_binary(self.binary)
        (self.work / "tmp").mkdir()

    @staticmethod
    def write_binary(path, flags=FLAGS):
        path.write_text(f"#!/bin/sh\necho 'nginx version: nginx/1.31.11' >&2\n"
                        f"echo 'configure arguments: {flags}' >&2\n")
        path.chmod(0o755)

    def run_nginx(self, script, *, fail=False, **env):
        functions = definitions(
            "service/nginx.sh", "_version_ge", "_error_detect", "nginx_build_method",
            "record_nginx_build", "nginx_build_is_current", "install_changed_nginx_build",
            "nginx_build_files_match", "prune_nginx_update_backups", "source_update",
            "resolve_nginx_source_inputs", "main",
        )
        # The embedded stock nginx.conf contains unindented closing braces.
        source = (ROOT / "service/nginx.sh").read_text()
        functions += "\n" + source[source.index("function prebuilt_install()"):
                                   source.index("function reload_nginx_after_binary_update()")]
        body = f"source {shlex.quote(str(ROOT / 'lib/nginx.sh'))}\n" + functions + r"""
NGINX_PATH="$TEST_WORK/nginx"
TMPFILE_DIR="$TEST_WORK/tmp"
NGINX_LOG_PATH="$TEST_WORK/logs"
IS_ENABLE_BROTLI=Y
NGINX_CHANGED=0
load_i18n() { :; }
t() { echo "$1"; }
log_error() { echo "$*" >&2; }
print_error() { echo "$*" >&2; exit 1; }
print_info() { :; }
print_warn() { :; }
check_os() { :; }
require_managed_nginx() { :; }
systemctl_config_nginx() { touch "$TEST_WORK/service-config"; }
id() { return 0; }
ln() { exit 97; }
chown() { exit 98; }
""" + script
        result = subprocess.run(["bash", "-c", body], cwd=self.work, text=True, capture_output=True,
                                env=os.environ | {"TEST_WORK": str(self.work)} | env, timeout=15)
        if fail:
            self.assertNotEqual(result.returncode, 0, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_candidate_must_load_and_use_the_right_config_and_static_modules(self):
        for flags in [FLAGS, FLAGS.replace("--with-stream ", "--with-stream=dynamic "),
                      FLAGS.replace("/usr/local/nginx", "/etc/nginx"), FLAGS + " --conf-path=/etc/nginx/nginx.conf",
                      FLAGS.replace(" --with-stream_ssl_preread_module", "")]:
            with self.subTest(flags=flags):
                self.write_binary(self.binary, flags)
                self.run_nginx('nginx_candidate_version "$NGINX_PATH/sbin/nginx"', fail=flags != FLAGS)

    def test_legacy_prebuilt_and_old_brotli_cron_stay_prebuilt(self):
        for arch in ["", "-arm64"]:
            with self.subTest(arch=arch):
                self.write_binary(self.binary, FLAGS + f" --with-openssl=/runner/nginx-boringssl{arch}-build/boringssl")
                result = self.run_nginx(r"""
prebuilt_install() { echo release; }
source_update() { exit 91; }
main --update --brotli
""")
                self.assertEqual(result.stdout.strip(), "release")
                self.assertFalse((self.work / "service-config").exists())

    def test_source_updates_skip_unchanged_inputs_and_identical_artifacts(self):
        self.run_nginx(r"""
fetch_latest_nginx_version() { echo nginx-1.31.11; }
revision=one
nginx_remote_revision() { echo "$revision"; }
gen_cflags() { cflags=(-O2); }
compile_dependencies() { echo dependencies >>"$TEST_WORK/events"; }
source_compile() {
    echo build >>"$TEST_WORK/events"
    mkdir -p objs
    cp "$NGINX_PATH/sbin/nginx" objs/nginx
    if [[ "$revision" == two ]]; then echo '# new build' >>objs/nginx; fi
}
install_nginx_update_transaction() {
    echo restart >>"$TEST_WORK/events"
    cp "$1" "$NGINX_PATH/sbin/nginx"
}
source_update || exit 1
source_update || exit 2
revision=two
source_update || exit 3
source_update || exit 4
""")
        self.assertEqual((self.work / "events").read_text().splitlines(),
                         ["dependencies", "build", "dependencies", "build", "restart"])
        record = json.loads((self.prefix / ".xray-script-build.json").read_text())
        self.assertEqual(record["method"], "source")
        self.assertIn(":two:two:", record["inputs"])
        self.assertEqual(record["binary"], hashlib.sha256(self.binary.read_bytes()).hexdigest())

    def test_backups_prune_only_successful_updates(self):
        backups = self.prefix / "backups"
        for index in range(5):
            entry = backups / f"update-test-{index}"
            entry.mkdir(parents=True)
            if index != 2:
                (entry / ".update-complete").touch()
            os.utime(entry, (index + 1000, index + 1000))
        (backups / "other").mkdir()
        self.run_nginx("prune_nginx_update_backups")
        self.assertEqual(sorted(p.name for p in backups.iterdir()),
                         ["other", "update-test-2", "update-test-3", "update-test-4"])

    def test_legacy_amd64_archive_missing_mime_map_fails_before_install(self):
        label = "20261214-191724-nginx-1.31.11-boringssl-20261214-deda5db0cad7"
        archive = self.work / (label + ".tar.gz")
        with tarfile.open(archive, "w:gz") as output:
            output.add(self.binary, arcname=label + "/sbin/nginx")
        self.binary.unlink()
        releases = [{"draft": False, "prerelease": False, "assets": [{
            "name": archive.name,
            "digest": "sha256:" + hashlib.sha256(archive.read_bytes()).hexdigest(),
            "browser_download_url": f"https://github.com/haiyan1301/Xray-script/releases/download/{label}/{archive.name}",
        }]}]
        result = self.run_nginx(r"""
uname() { echo x86_64; }
install_nginx_runtime_dependencies() { :; }
curl() {
    case "${*: -1}" in
        *api.github.com*) echo "$RELEASES" ;;
        */mime.types) return 22 ;;
        *) cp "$TEST_WORK/$ARCHIVE" "$ARCHIVE" ;;
    esac
}
main --install --prebuilt
""", fail=True, RELEASES=json.dumps(releases), ARCHIVE=archive.name)
        self.assertIn(".nginx.prebuilt.fetch_fail", result.stderr)
        self.assertFalse(self.binary.exists())
        self.assertFalse((self.prefix / "conf").exists())
        self.assertFalse((self.work / "service-config").exists())

    def test_incompatible_or_tampered_archive_cannot_modify_installation(self):
        label = "20261214-191724-nginx-1.31.11-boringssl-20261214-deda5db0cad7-amd64"
        name = label + ".tar.gz"
        bad = self.work / "candidate"
        bad.write_text("#!/bin/sh\necho GLIBC_2.38 >&2\nexit 127\n")
        bad.chmod(0o755)
        archive = self.work / name
        with tarfile.open(archive, "w:gz") as output:
            output.add(bad, arcname=label + "/sbin/nginx")
        before = self.binary.read_bytes()
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        for value in [digest, "0" * 64]:
            with self.subTest(digest=value):
                releases = [{"draft": False, "prerelease": False, "assets": [{
                    "name": name, "digest": "sha256:" + value,
                    "browser_download_url": f"https://github.com/haiyan1301/Xray-script/releases/download/{label}/{name}",
                }]}]
                result = self.run_nginx(r"""
uname() { echo x86_64; }
install_nginx_runtime_dependencies() { :; }
curl() {
    if [[ "$*" == *api.github.com* ]]; then
        echo "$RELEASES"
    else
        cp "$TEST_WORK/$ARCHIVE" "$ARCHIVE"
    fi
}
main --install --prebuilt
""", fail=True, RELEASES=json.dumps(releases), ARCHIVE=name)
                self.assertEqual(result.returncode, 78 if value == digest else 1, result.stderr)
                self.assertIn("incompatible" if value == digest else "digest_failed", result.stderr)
                self.assertEqual(self.binary.read_bytes(), before)
                self.assertFalse((self.work / "service-config").exists())
                self.assertFalse((self.prefix / "backups").exists())
