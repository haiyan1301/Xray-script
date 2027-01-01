"""Offline listener, firewall ownership and rollback tests."""

import os
from pathlib import Path
import pty
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
STUBS = r"""
set -eo pipefail
mkdir "$HOME/.xray-script"
cp config.json "$HOME/.xray-script/config.json"
source core/handler.sh
t() { echo "$1"; }
sync() { :; }
cmd_exists() { return 1; }
systemctl() { return 1; }
fetch_xray_install_script() { echo 'exit 0'; }
handler_disable_nginx_cron() { :; }
bash() { [[ "$1" == -s || "$2" == --purge ]]; }
runtime_guard_preflight() { :; }
commit_xray_and_script_config() { write_config "$2" "$SCRIPT_CONFIG_PATH"; }
validate_cdn_direct_certificate() { :; }
: > "$HOME/rules"
: > "$HOME/log"
ufw() {
    case "$*" in
    status) echo 'Status: active'; sed 's/$/ ALLOW Anywhere/' "$HOME/rules"; echo "$MOCK_POLICY" ;;
    'show added') sed 's/^/ufw allow /' "$HOME/rules" ;;
    allow*) echo "$*" >> "$HOME/log"; echo "$2" >> "$HOME/rules" ;;
    'delete allow '*)
        echo "$*" >> "$HOME/log"
        [[ "$3" != "$fail_delete" ]] || return 1
        sed -i "\|^$3$|d" "$HOME/rules" ;;
    *) return 1 ;;
    esac
}
cdn() {
    SCRIPT_CONFIG="$(jq --arg backend "$1" '.xray.tag="CDN" | .xray.cdnBackend=$backend |
        .nginx.cdn="up.example.org" | .xray.cdnCertSource="1" | .xray.path="/api/"' <<<"$SCRIPT_CONFIG")"
}
"""


class FirewallTests(unittest.TestCase):
    def shell(self, body, confirmations=0):
        with tempfile.TemporaryDirectory() as home:
            env = dict(HOME=home, PATH="/usr/bin:/bin:/usr/local/bin", TMPDIR=home,
                       XRAY_BIN_PATH_OVERRIDE=f"{home}/xray", XRAY_CONFIG_PATH_OVERRIDE=f"{home}/runtime",
                       NGINX_CONFIG_DIR_OVERRIDE=f"{home}/nginx", CDN_XRAY_CERT_DIR_OVERRIDE=f"{home}/cert")
            master, slave = pty.openpty()
            try:
                if confirmations:
                    os.write(master, b"yes\n" * confirmations)
                result = subprocess.run(["bash", "-c", STUBS + body], env=env, cwd=ROOT, timeout=30,
                                        stdin=slave if confirmations else subprocess.DEVNULL,
                                        capture_output=True, text=True)
            finally:
                os.close(master)
                os.close(slave)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

    def test_empty_or_missing_ledger_never_claims_user_rule(self):
        self.shell(r"""
echo 443/tcp > "$HOME/rules"
cdn xray
firewall_owned_open xray 443 tcp
[[ -z "$(firewall_ledger_features)" ]]
handler_purge
cdn xray
SCRIPT_CONFIG="$(jq 'del(.xray.firewallRules)' <<<"$SCRIPT_CONFIG")"
handler_purge
[[ ! -s "$HOME/log" && "$(cat "$HOME/rules")" == 443/tcp ]]
""", confirmations=2)

    def test_source_restrictions_are_not_broadened(self):
        self.shell(r"""
MOCK_POLICY=$'80,443/tcp (v6)  ALLOW IN  2001:db8::/32\n443/udp on eth0 LIMIT 203.0.113.0/24'
SCRIPT_CONFIG="$(jq '.xray.tag="SNI"' config.json)"
handler_public_firewall_ports
[[ ! -s "$HOME/log" && -z "$(firewall_ledger_features)" ]]
firewall-cmd() { echo 'rule family="ipv4" source address="192.0.2.0/24" port port="443" protocol="tcp" accept'; }
iptables() { echo '-A INPUT -s 192.0.2.0/24 -p tcp -m multiport --dports 80,443 -j ACCEPT'; }
ip6tables() { :; }
for backend in firewalld iptables; do
    [[ "$(firewall_port_policy "$backend" 443 tcp)" == keep ]]
    [[ -z "$(firewall_port_policy "$backend" 443 udp)" ]]
done
firewall-cmd() {
    [[ "$1" == --permanent ]] || return 0
    echo '  ports: 10-20/udp 80/tcp'
    echo '  rule family="ipv4" source address="192.0.2.0/24" port port="440-450" protocol="tcp" reject'
}
[[ "$(firewall_port_policy firewalld 443 tcp)" == keep ]]
[[ "$(firewall_port_policy firewalld 20 udp)" == keep ]]
[[ -z "$(firewall_port_policy firewalld 21 udp)" && -z "$(firewall_port_policy firewalld 443 udp)" ]]
""")

    def test_candidate_listener_conflicts_before_side_effects(self):
        self.shell(r"""
check_mldsa65_targets() { :; }
confirm_protocol_install_summary() { :; }
SCRIPT_CONFIG="$(jq '.xray.tag="SNI" | .xray.reverse=1 | .xray.reversePort=443' config.json)"
if save_protocol_settings; then exit 1; fi
SCRIPT_CONFIG="$(jq '.xray.tag="multi" | .xray.nodes=[{tag:"Vision",port:443}]' <<<"$SCRIPT_CONFIG")"
if save_protocol_settings; then exit 1; fi
SCRIPT_CONFIG="$(jq '.xray.nodes[0].tag="mKCP"' <<<"$SCRIPT_CONFIG")"
validate_protocol_port_conflicts
cdn xray
SCRIPT_CONFIG="$(jq '.xray.reverse=0 | .xray.lan.enabled=1 | .xray.lan.port=80' <<<"$SCRIPT_CONFIG")"
if XRAY_PREFILLED_CDN_BACKEND=nginx save_protocol_settings; then exit 1; fi
jq -e '.xray.tag==""' "$SCRIPT_CONFIG_PATH"
XRAY_PREFILLED_CDN_BACKEND=xray save_protocol_settings
[[ ! -s "$HOME/log" ]]
""")

    def test_reverse_handoff_and_quic_cleanup(self):
        self.shell(r"""
firewall_owned_open reverse 443 tcp
previous="$SCRIPT_CONFIG"
cdn xray
handler_xray_config 1
cleanup_stale_xray_firewall_rules
[[ "$(firewall_ledger_features)" == xray && "$(firewall_ledger_delta "$previous" "$SCRIPT_CONFIG")" == '[]' ]]
SCRIPT_CONFIG="$(jq '.xray.tag="SNI"' <<<"$SCRIPT_CONFIG")"
handler_public_firewall_ports
cdn nginx
handler_xray_config 1
cleanup_stale_xray_firewall_rules
[[ "$(firewall_ledger_features)" == nginx ]]
diff -u <(printf '%s\n' 'allow 443/tcp' 'allow 80/tcp' 'allow 443/udp' 'delete allow 443/udp') "$HOME/log"
""")

    def test_certificate_failure_rolls_back_only_new_ports(self):
        self.shell(r"""
firewall_owned_open reverse 443 tcp
cp "$SCRIPT_CONFIG_PATH" "$HOME/snapshot"
cdn nginx
require_managed_nginx() { :; }
handler_change_domain() { grep -Fxq '80/tcp' "$HOME/rules" && touch "$HOME/challenge"; return 1; }
if handler_prepare_protocol_services normal; then exit 1; fi
[[ -f "$HOME/challenge" ]]
export -f ufw sync
command bash -ec 'source core/main.sh; exec_handler() { :; }; rollback_protocol_install "$HOME/snapshot" ""'
[[ "$(cat "$HOME/rules")" == 443/tcp ]]
jq -e '.xray.firewallRules | map(.feature) == ["reverse"]' "$SCRIPT_CONFIG_PATH"
""")

    def test_xray_purge_keeps_nginx_and_retryable_failures(self):
        self.shell(r"""
cdn nginx
firewall_owned_open xray 443 tcp
firewall_owned_open nginx 80 tcp
firewall_owned_open reverse 8443 tcp
fail_delete=8443/tcp
handler_purge
jq -e '.nginx.retainedTag=="cdn" and ([.xray.firewallRules[].feature] | sort == ["nginx","nginx","reverse"])' "$SCRIPT_CONFIG_PATH"
handler_nginx_purge
[[ "$(cat "$HOME/rules")" == 8443/tcp && "$(firewall_ledger_features)" == reverse ]]
""", confirmations=1)

    def test_domain_rollback_retains_user_rules_and_failed_cleanup(self):
        self.shell(r"""
cdn nginx
write_config "$SCRIPT_CONFIG" "$SCRIPT_CONFIG_PATH"
echo '{}' >"$XRAY_CONFIG_PATH"
echo 443/tcp >"$HOME/rules"
apply_runtime=apply cert_source_reply=1 old_domain=up.example.org new_domain=new.example.org
stage_domain_files() {
    grep -Fxq 80/tcp "$HOME/rules" || return 1
    SCRIPT_CONFIG="$(jq '.nginx.cdn="new.example.org"' <<<"$SCRIPT_CONFIG")"
    write_config "$SCRIPT_CONFIG" "$SCRIPT_CONFIG_PATH"
}
handler_web() { touch "$HOME/staged"; return 1; }
restore_nginx_service_state() { :; }
handler_restore_certificate_renewal_hooks() { :; }
handler_restore_configured_web_backend() { :; }
for fail_delete in '' 80/tcp; do
    if apply_domain_transaction; then exit 1; fi
    [[ -e "$HOME/staged" ]]
    rm "$HOME/staged"
    grep -Fxq 443/tcp "$HOME/rules"
    jq -e --arg fail "$fail_delete" '.nginx.cdn=="up.example.org" and
        ([.xray.firewallRules[].port] == (if $fail=="" then [] else [80] end))' "$SCRIPT_CONFIG_PATH"
done
""")

    def test_firewalld_keeps_runtime_whitelist_on_other_ports(self):
        self.shell(r"""
command() { [[ "$1 $2" != "-v ufw" ]] && builtin command "$@"; }
firewall-cmd() {
    case "$*" in
        --state) echo running ;;
        --list-all) echo 'rule family="ipv4" source address="192.0.2.0/24" service name="https" accept' ;;
        '--permanent --list-all') : ;;
        '--permanent --query-port=80/tcp'|'--query-port=80/tcp') [[ -e "$HOME/open" ]] ;;
        '--permanent --query-port=443/tcp') return 1 ;;
        '--permanent --add-port=80/tcp') touch "$HOME/open" ;;
        '--permanent --remove-port=80/tcp') [[ -z "$fail_remove" ]] && rm "$HOME/open" ;;
        '--add-port=80/tcp') [[ -z "$fail_open" ]] && echo "$*" >>"$HOME/log" ;;
        *) echo "$*" >>"$HOME/log" ;;
    esac
}
cdn nginx
handler_public_firewall_ports
firewall_owned_close nginx
[[ ! -e "$HOME/open" ]]
diff -u <(printf '%s\n' '--add-port=80/tcp' '--remove-port=80/tcp') "$HOME/log"
fail_open=1
if handler_public_firewall_ports; then exit 1; fi
[[ ! -e "$HOME/open" && -z "$(firewall_ledger_features)" ]]
fail_remove=1
if handler_public_firewall_ports; then exit 1; fi
[[ -e "$HOME/open" && "$(firewall_ledger_features)" == nginx ]]
""")

    def test_firewalld_purge_keeps_ledger_until_both_layers_are_checked(self):
        self.shell(r"""
firewall-cmd() {
    case "$*" in
        --state) echo running ;;
        '--permanent --query-port=443/tcp') return 1 ;;
        '--query-port=443/tcp') [[ -z "$offline" ]] || return 25; [[ -e "$HOME/live" ]] ;;
        '--remove-port=443/tcp') rm "$HOME/live" ;;
        *) echo "$*" >> "$HOME/log"; return 1 ;;
    esac
}
firewall_ledger_add "$(firewall_rule_json nginx firewalld 443 tcp false false)"
touch "$HOME/live"
offline=yes
if firewall_owned_close nginx; then exit 1; fi
[[ -f "$HOME/live" && "$(firewall_ledger_features)" == nginx ]]
offline=''
firewall_owned_close nginx
[[ ! -f "$HOME/live" && ! -s "$HOME/log" && -z "$(firewall_ledger_features)" ]]
if firewall_ledger_delta "$SCRIPT_CONFIG" '{"xray":{"firewallRules":{}}}'; then exit 1; fi
if firewall_rule_fields '{"backend":"ufw","port":443,"protocol":"tcp"}'; then exit 1; fi
""")

    def test_long_nft_chain_does_not_duplicate_existing_rules(self):
        self.shell(r"""
source <(sed -n '/^function add_nft_forward_rules()/,/^}/p' config/lan/xray-lan-net.sh)
LAN_INTERFACE=eth0 TUN_NAME=tun0 NFT_STATE_FILE="$HOME/nft"
nft_list_drop_forward_chains() { echo 'inet filter forward'; }
nft() {
    [[ "$1" == -a ]] || { echo "$*" >>"$HOME/log"; return 1; }
    awk 'BEGIN { for (i=0; i<5000; i++) {
        print "iifname \"eth0\" oifname \"tun0\" accept comment \"xray-lan\""
        print "iifname \"tun0\" oifname \"eth0\" accept comment \"xray-lan\""
    }}'
}
add_nft_forward_rules 0 0
[[ ! -s "$HOME/log" ]]
""")


if __name__ == "__main__":
    unittest.main()
