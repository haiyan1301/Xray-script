#!/usr/bin/env python3
"""Build both sides of Xray's mKCP/XDNS mask from a small, validated state."""

import errno
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
import time
from urllib.parse import urlsplit


ALPHABET = "abcdefghijklmnopqrstuvwxyz234567"
LABEL = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")


def require(condition):
    if not condition:
        raise ValueError("Invalid XDNS configuration")


def hostname(value):
    require(isinstance(value, str) and value and re.fullmatch(r"[\x21-\x7e]+", value))
    name = value.lower()
    if name.endswith("."):
        name = name[:-1]
    parts = name.split(".")
    require(len(name) <= 253 and len(parts) >= 2 and not parts[-1].isdigit())
    require(all(LABEL.fullmatch(part) for part in parts))
    return name


def tunnel_domain(value):
    name = hostname(value)
    # xdns.NewDomain: reserve the final dot, root and per-label length bytes.
    blocks, rest = divmod(255 - (len(name) + 1) - 1, 64)
    require((blocks * 63 + max(0, rest - 1)) * 5 // 8 >= 17)
    return name


def dns_records(name, kind, deadline, server=None):
    """Read exact-owner records, never unrelated glue, a CNAME or a parent SOA."""
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError
    args = ["dig", "-r", "+time=2", "+tries=1", "+nosearch", "+noall",
            "+comments", "+answer", "+authority"]
    if server is not None:
        args += ["+norecurse", "@" + str(server)]
    try:
        reply = subprocess.run(args + [name + ".", kind], stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, timeout=min(remaining, 4))
    except subprocess.TimeoutExpired:
        return []
    output = reply.stdout.decode("ascii", errors="replace")
    if reply.returncode or "status: NOERROR," not in output:
        return []
    # The tunnel cannot answer yet. We need a delegation from the parent,
    # not the NS answer a recursive resolver would seek from the new server.
    wanted = ";; AUTHORITY SECTION:" if server else ";; ANSWER SECTION:"
    section, records = "", []
    for line in output.splitlines():
        if line.startswith(";;"):
            section = line.strip()
            continue
        fields = line.split()
        if (section != wanted or len(fields) != 5 or fields[0].lower() != name + "."
                or fields[2:4] != ["IN", kind]):
            continue
        try:
            if kind == "NS":
                records.append(hostname(fields[4]))
            else:
                address = ipaddress.ip_address(fields[4])
                if (address.version == (4 if kind == "A" else 6)
                        and address.is_global and not address.is_multicast):
                    records.append(address)
        except ValueError:
            continue
    return records


def check_delegation(domain, expected):
    domain = tunnel_domain(domain)
    local = {ipaddress.ip_address(value) for value in expected if value}
    require(local)
    deadline = time.monotonic() + 25
    labels = domain.split(".")
    parents = []
    # A label between the tunnel and the closest enclosing zone may have
    # no NS record. Stop at the first actual parent zone.
    for pos in range(1, len(labels)):
        parents = dns_records(".".join(labels[pos:]), "NS", deadline)
        if parents:
            break
    require(parents)
    checked = set()
    for parent in parents:
        for kind in ("A", "AAAA"):
            for server in dns_records(parent, kind, deadline):
                if server in checked:
                    continue
                checked.add(server)
                for ns in dns_records(domain, "NS", deadline, server):
                    if ns == domain or ns.endswith("." + domain):
                        continue
                    for rr, family in (("A", 4), ("AAAA", 6)):
                        if any(ip.version == family for ip in local) and local.intersection(
                                dns_records(ns, rr, deadline)):
                            return family
    raise ValueError("Missing delegation or mismatched server IP")


def resolver(value):
    require(isinstance(value, str) and 0 < len(value) <= 512)
    require(re.fullmatch(r"[!-~]+", value) and not any(c in value for c in "\\@?#%"))
    if "://" not in value:
        if value.count(":") > 1 and not value.startswith("["):
            value = "[{}]".format(ipaddress.IPv6Address(value))
        value = "udp://" + value
    parsed = urlsplit(value)
    require(parsed.scheme in {"udp", "tcp", "https"} and parsed.hostname)
    require(not parsed.netloc.endswith(":") and parsed.port != 0)
    try:
        address = ipaddress.ip_address(parsed.hostname)
    except ValueError:
        host = hostname(parsed.hostname)
        require("[" not in parsed.netloc)
    else:
        require(not address.is_unspecified and not address.is_multicast)
        host = "[{}]".format(address) if address.version == 6 else str(address)
    # Never discard characters after an IPv6 bracket or an invalid port.
    require(re.fullmatch(r"(?:\[[^]]+\]|[^:\[\]]+)(?::[0-9]{1,5})?", parsed.netloc))
    if parsed.scheme == "https":
        require(re.fullmatch(r"/[A-Za-z0-9._~/-]*", parsed.path or "/"))
        port = ":{}".format(parsed.port) if parsed.port else ""
        return "https://{}{}{}".format(host, port, parsed.path or "/dns-query")
    require(not parsed.path)
    return "{}://{}:{}".format(parsed.scheme, host, parsed.port or 53)


def options(domain, addresses):
    require(isinstance(addresses, list) and 1 <= len(addresses) <= 8)
    addrs = [resolver(item) for item in addresses]
    require(len(set(addrs)) == len(addrs))
    return {"domain": tunnel_domain(domain), "resolvers": addrs}


def streams(state):
    cfg = options(state["domain"], state["resolvers"])
    family = state.get("ipVersion", 4)
    require(family in (4, 6))
    domain = {"names": [cfg["domain"]], "types": [16], "edns0": 1232}
    if "alphabet" in state:
        require(state["alphabet"] == ALPHABET)
        domain["alphabet"] = ALPHABET
    resolvers = []
    for address in cfg["resolvers"]:
        entry = {"addrs": [address]}
        if address.startswith("https://"):
            entry["tlsConfig"] = {"serverName": urlsplit(address).hostname}
        resolvers.append(entry)

    def stream(settings):
        # TXT works with a 200-byte payload even if EDNS is stripped upstream.
        return {"network": "kcp", "kcpSettings": {"mtu": 200, "tti": 200},
                "finalmask": {"udp": [{"type": "xdns", "settings": settings}]}}

    return {"listen": "::" if family == 6 else "0.0.0.0",
            "server": stream({"domains": [domain]}),
            "client": stream({"domains": [domain], "resolvers": resolvers})}


def core_features(binary):
    # Unknown JSON fields are silently ignored, including "names" by 26.9.30.
    # Run only the core configuration parser; never start a listener.
    stream = streams(options("t.example.com", ["1.1.1.1"]))["server"]
    domain = stream["finalmask"]["udp"][0]["settings"]["domains"][0]
    config = {"inbounds": [{"port": 53, "protocol": "dokodemo-door",
                            "settings": {"address": "127.0.0.1"}, "streamSettings": stream}]}

    def probe():
        return subprocess.run([binary, "run", "-test", "-format", "json", "-config", "stdin:"],
                              input=json.dumps(config).encode(), stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=10)

    require(probe().returncode == 0)
    domain["names"] = ["bad..example.com"]
    negative = probe()
    require(negative.returncode != 0 and b"invalid domain" in negative.stdout)
    domain["names"] = ["t.example.com"]
    domain["alphabet"] = "invalid"
    negative = probe()
    if negative.returncode == 0:
        return {}
    require(b"alphabet" in negative.stdout)
    domain["alphabet"] = ALPHABET
    require(probe().returncode == 0)
    return {"alphabet": ALPHABET}


def check_port(pid):
    # Do not stop local DNS services. An existing socket is reusable only if
    # every conflicting listener belongs to this managed Xray service.
    busy = False
    for family, host in ((socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")):
        try:
            with socket.socket(family, socket.SOCK_DGRAM) as sock:
                if family == socket.AF_INET6:
                    sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                sock.bind((host, 53))
        except OSError as exc:
            if family == socket.AF_INET6 and exc.errno in (errno.EAFNOSUPPORT, errno.EADDRNOTAVAIL):
                continue
            if exc.errno != errno.EADDRINUSE:
                raise
            busy = True
    if not busy:
        return
    require(pid > 1)
    owned = set()
    with os.scandir("/proc/{}/fd".format(pid)) as files:
        for entry in files:
            try:
                owned.add(os.readlink(entry.path))
            except FileNotFoundError:
                continue
    listeners = set()
    for filename in ("/proc/net/udp", "/proc/net/udp6"):
        if not os.path.exists(filename):
            continue
        with open(filename) as table:
            for row in list(table)[1:]:
                fields = row.split()
                if fields[1].endswith(":0035"):
                    listeners.add("socket:[{}]".format(fields[9]))
    require(listeners and listeners <= owned)


def main(args):
    command = args[0]
    if command == "domain":
        print(tunnel_domain(args[1]))
        return
    if command == "delegation":
        print(check_delegation(args[1], args[2:]))
        return
    if command == "options":
        result = options(args[1], [value.strip() for value in args[2].split(",")])
        require(args[3] in {"4", "6"})
        result["ipVersion"] = int(args[3])
    elif command == "streams":
        result = streams(json.load(sys.stdin))
    elif command == "features":
        result = core_features(args[1])
    elif command == "port":
        check_port(int(args[1]))
        return
    else:
        raise ValueError
    print(json.dumps(result, separators=(",", ":")))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (ValueError, TypeError, KeyError, IndexError, OSError, subprocess.SubprocessError):
        # The shell prints localized errors without echoing user input.
        sys.exit(1)
