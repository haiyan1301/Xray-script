"""Offline LAN rollback and relay link parsing, with no host network changes."""

import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from urllib.parse import urlencode


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("relay_links", ROOT / "lib/relay-links.py")
LINKS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(LINKS)


class RelayLinks(unittest.TestCase):
    def test_xhttp_form_spaces_keep_literal_plus_and_unique_fields(self):
        base = ("vless://11111111-1111-4111-8111-111111111111@[2001:db8::2]:443?"
                "type=xhttp&security=reality&sni=example.com&pbk=" + "A" * 43 +
                "&sid=0123&spx=%2F&fp=chrome&path=%2Fa+b%2Bc&")
        extra = dict(xPaddingObfsMode=True, xPaddingKey="requestId", seqKey="X-Seq")
        link = base + urlencode({"extra": json.dumps(extra)})
        settings = LINKS.parse_link(link)["outbound"]["streamSettings"]["xhttpSettings"]
        self.assertEqual(settings["path"], "/a+b+c")
        self.assertEqual(settings["extra"], extra)
        self.assertEqual(LINKS.query('extra={"value":"a+b%2Bc"}')["extra"], '{"value":"a+b+c"}')
        for bad in (base + urlencode({"extra": '{"seqKey": "A", "seqKey": "B"}'}), link + "&extra={}"):
            with self.assertRaises(ValueError):
                LINKS.parse_link(bad)


class LanNetwork(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = {"PATH": f"{temp.name}:/usr/bin:/bin", "XRAY_LAN_DIR": temp.name}
        for prefix in ("", "FORWARD_", "ROUTE_", "NFT_", "FIREWALLD_"):
            self.env[f"XRAY_LAN_{prefix}STATE_FILE"] = str(self.root / (prefix + "state"))
        self.log = self.root / "calls"
        self.routes = self.root / "ROUTE_state"
        self.firewalld = self.root / "FIREWALLD_state"
        self.network = self.root / "state"
        self.forward = self.root / "FORWARD_state"
        self.nft = self.root / "NFT_state"
        self.site()
        for exe in ("sysctl", "ip", "iptables", "nft", "firewall-cmd"):
            command = self.root / exe
            command.write_text(r"""#!/usr/bin/env bash
name="${0##*/}"
echo "$name $*" >> "$XRAY_LAN_DIR/calls"
case "$name $*" in
    'ip -4 route show exact '*) echo "$ROUTES" ;;
    'ip -4 route add '*) exit "${ADD_ROUTE:-0}" ;;
    'sysctl -n '*) echo 0 ;;
    'sysctl -q -w net.ipv4.ip_forward=0') exit "${RESTORE_SYSCTL:-0}" ;;
    'iptables -C '*) exit "${IPT_CHECK:-0}" ;;
    'iptables -D '*) exit "${IPT_DELETE:-0}" ;;
    'firewall-cmd --state') echo running ;;
    'firewall-cmd --get-zone-of-interface=xray0') echo 'no zone' ;;
    'firewall-cmd --get-zone-of-interface=eth0') echo public ;;
    'firewall-cmd --zone=public --query-forward') exit "${FW_QUERY:-0}" ;;
    'firewall-cmd --zone=public --remove-interface=xray0') exit "${FW_REMOVE:-0}" ;;
    'nft list ruleset'|'nft -a list ruleset') echo "$RULES"; exit "${NFT_QUERY:-0}" ;;
    'nft delete rule '*) exit "${NFT_DELETE:-0}" ;;
esac
""")
            command.chmod(0o700)

    def site(self, mode="gateway"):
        (self.root / "site.json").write_text(json.dumps(dict(
            tunName="xray0", mode=mode, lanInterface="eth0",
            remoteCidrs=["10.2.0.0/24"] if mode == "host" else [],
        )))

    def network_command(self, action, success, **options):
        result = subprocess.run(["bash", ROOT / "config/lan/xray-lan-net.sh", action],
                                env=self.env | options, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        return self.log.read_text()

    def test_reject_foreign_devices_and_route_races(self):
        self.site("host")
        route = "10.2.0.0/24 dev xray0"
        for routes in (route + "1", route + "\n10.2.0.0/24 dev eth0",
                       route + " nexthop via 10.0.1.1 dev eth0"):
            self.network_command("start", False, ROUTES=routes)
            self.assertFalse(self.routes.exists())
        calls = self.network_command("start", False, ADD_ROUTE="2")
        self.assertIn("route add 10.2.0.0/24 dev xray0 metric 5", calls)
        self.assertNotIn("route replace", calls)
        self.assertNotIn("route del", calls)
        self.assertFalse(self.routes.exists())
        self.network_command("start", True, ROUTES=route)
        self.assertEqual(self.routes.read_text(), "10.2.0.0/24\n")

    def test_deletion_failures_and_renumbered_nft_handles(self):
        self.nft.write_text("inet filter forward 9\n")
        self.forward.write_text("-i eth0 -o xray0 -m comment --comment xray-lan -j ACCEPT\n")
        self.firewalld.write_text("zone=public\ntun=xray0\ntun_added=1\nforward_added=1\n")
        rules = '''table inet filter {
    chain forward {
        iifname "eth0" oifname "xray0" accept comment "admin" # handle 9
        iifname "eth0" oifname "xray0" accept comment "xray-lan" # handle 23
    }
}'''
        self.network_command("stop", False, IPT_CHECK="2", NFT_QUERY="4", FW_QUERY="5")
        for path in (self.forward, self.nft, self.firewalld):
            self.assertTrue(path.is_file())
        self.network_command("stop", False, RULES=rules, IPT_DELETE="2", NFT_DELETE="4", FW_REMOVE="5")
        for path in (self.forward, self.nft, self.firewalld):
            self.assertTrue(path.is_file())
        calls = self.network_command("stop", True, RULES=rules)
        self.assertIn("nft delete rule inet filter forward handle 23", calls)
        self.assertNotIn("handle 9", calls)
        for path in (self.forward, self.nft, self.firewalld):
            self.assertFalse(path.exists())

    def test_start_rollback_keeps_previous_firewalld_records(self):
        saved = "zone=public\ntun=xray0\ntun_added=0\nforward_added=1\n"
        self.firewalld.write_text(saved)
        self.network_command("start", False, NFT_QUERY="2")
        self.assertEqual(self.firewalld.read_text(), saved)
        self.assertFalse(self.network.exists())

    def test_double_failure_retains_state_for_stop(self):
        self.network_command("start", False, NFT_QUERY="2", RESTORE_SYSCTL="1", FW_REMOVE="2")
        self.assertIn("tun_added=1", self.firewalld.read_text())
        self.assertIn("ip_forward=0", self.network.read_text())
        self.network_command("stop", True)
        self.assertFalse(self.firewalld.exists())
        self.assertFalse(self.network.exists())


if __name__ == "__main__":
    unittest.main()
