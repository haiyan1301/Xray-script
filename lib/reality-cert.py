#!/usr/bin/env python3
"""Check the certificate chain sent by the configured REALITY target for each SNI."""

import base64
import json
import re
import subprocess
import sys

# XTLS/Xray-docs-next: mldsa65Seed requires > 3500 bytes. Xray's tls ping
# sums len(cert.Raw) for the certificates actually sent, including intermediates.
CHAIN_LIMIT = 3500
# XTLS/REALITY 4bb46b2afd8b, handshake_server_tls13.go and conn.go.
# The temporary certificate is 3509 DER bytes. Add the TLS Certificate message
# framing (13), record header (5), inner type (1) and authentication tag (16).
CERT_RECORD = 3509 + 13 + 5 + 1 + 16

HOST = re.compile(r"(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}")
PEM = re.compile(rb"-----BEGIN CERTIFICATE-----\s+([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----")
# OpenSSL -msg prints the 5 header bytes on the line following RecordHeader.
INCOMING = re.compile(rb"^<<< [^\n]*RecordHeader[^\n]*\n\s*17 03 03 ([\da-fA-F]{2} [\da-fA-F]{2})\s*$", re.M)


def measure(output):
    chain = PEM.findall(output)
    if not chain or len(chain) != output.count(b"-----BEGIN CERTIFICATE-----"):
        raise ValueError
    total = sum(len(base64.b64decode(b"".join(pem.split()), validate=True)) for pem in chain)
    records = [5 + int(pair.replace(b" ", b""), 16) for pair in INCOMING.findall(output)]
    if not records:
        raise ValueError
    # REALITY tls.go: first encrypted record > 512 means the entire server
    # flight is coalesced. Include EncryptedExtensions with SNI (10),
    # CertificateVerify (72) and Finished (4 + hash size).
    if records[0] > 512:
        cipher = re.search(rb"Cipher is TLS_\S+_SHA(256|384)\b", output)
        if not cipher:
            raise ValueError
        return total, records[0], CERT_RECORD + 10 + 72 + 4 + int(cipher[1]) // 8
    if len(records) < 2:
        raise ValueError
    return total, records[1], CERT_RECORD


def probe(target, sni):
    # A new installation may not have Xray yet. Measure both quantities in
    # one verified TLS 1.3 handshake, connecting to target even if SNI differs.
    result = subprocess.run(
        ["openssl", "s_client", "-connect", target + ":443", "-servername", sni,
         "-verify_hostname", sni, "-verify_return_error", "-tls1_3", "-alpn", "h2,http/1.1",
         "-showcerts", "-msg"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, timeout=8, check=True)
    return measure(result.stdout)


def pairs(nodes):
    seen = set()
    for node in nodes:
        target, names = node["target"], node["serverNames"]
        if not isinstance(names, list) or not names:
            raise ValueError
        for sni in names:
            if not all(isinstance(s, str) and len(s) <= 253 and HOST.fullmatch(s) for s in (target, sni)):
                raise ValueError
            if (target, sni) not in seen:
                seen.add((target, sni))
                yield target, sni


def main():
    checks = list(pairs(json.load(sys.stdin)))
    if not checks:
        raise ValueError
    for target, sni in checks:
        try:
            total, record, required = probe(target, sni)
        except (OSError, ValueError, subprocess.SubprocessError):
            print("unverified", target, sni)
            return 1
        if total <= CHAIN_LIMIT or record < required:
            print("short", target, sni, total, CHAIN_LIMIT, record, required)
            return 1
    print(len(checks))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (KeyError, ValueError, TypeError):
        sys.exit(1)
