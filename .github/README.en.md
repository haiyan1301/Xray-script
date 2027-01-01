<!-- Translated by AI -->
[中文](/README.md) | English
# Xray Management Script :sparkles:

* An Xray management script using Bash, jq and Python 3
* Optional configurations:
  * [Encrypted mKCP with seed or XDNS](#encrypted-mkcp-and-xdns)
  * Vision (VLESS-Vision-REALITY)
  * XHTTP (VLESS-XHTTP-REALITY)
  * trojan (Trojan-XHTTP-REALITY)
  * Fallback (includes VLESS-Vision-REALITY, VLESS-XHTTP-REALITY)
  * Hysteria2 (HY2 over QUIC + TLS)
  * Shadowsocks 2022 (TCP + UDP)
  * CDN-only mode (VLESS-XHTTP-TLS, without REALITY)
  * SNI (includes Vision_REALITY, XHTTP_REALITY, XHTTP_TLS)
  * Multi-node composite configuration
* mKCP requires VLESS Encryption with ML-KEM-768. Other supported modes can opt in.
* Optional ML-DSA-65 post-quantum signature verification for REALITY
* CDN and SNI are separate modes: CDN deploys XHTTP over TLS with either an Nginx backend or a low-resource direct Xray TLS backend; SNI enables REALITY and SNI traffic splitting
* HY2 supports domain, short-lived IP, and custom certificates; custom certificates are checked against their key and SAN/CN
* SNI share links implement bidirectional separation (upstream: xhttp+TLS+CDN | downstream: xhttp+Reality, upstream: xhttp+Reality | downstream: xhttp+TLS+CDN)
* CDN and SNI certificates are stored independently; direct Xray CDN and HY2 additionally isolate certificate directories by hostname/IP and automatic/custom source so stale renewal hooks cannot overwrite the active pair
* CDN-only mode can use an optional second domain so separate CDNs carry uplink and downlink connections
* Rule configurations and custom entries:
  * Block BitTorrent traffic (optional)
  * Block China IP traffic (optional)
  * Ad blocking (optional)
  * Add custom WARP Proxy rules
  * Add custom block rules
* Cloudflare WARP Proxy toggle (🐳 Docker deployment)
* Geodata auto-update toggle
* Site-to-site routed virtual LAN:
  * Connects multiple sites with Xray's native TUN inbound and VLESS reverse channels
  * Supports non-overlapping private IPv4 CIDRs and Linux host/gateway modes
  * Generates isolated credentials, restricted routes, and a deployable systemd package for each site
* Xray ports default/fill:
  * Ordinary mKCP uses a random port by default. XDNS always uses UDP 53.
  * ALL-REALITY: 443
* UUID default/fill:
  * Randomly generated
  * Custom standard UUID input
  * Non-standard UUID mapping conversion
* kcp(seed) and trojan(password) default/fill:
  * Random generation (format: cw-GEMDYgwIV3_g#)
  * Custom input
* REALITY target selection
  * SNI mode uses local Nginx. For the first domain, point a hostname you control directly to the server's public IP and turn off CDN proxying. Use a different hostname for the CDN.
  * In modes with a remote REALITY target, leave it blank to choose a random entry from `target` in `config.json`. Custom domains go through DNS, TCP 443, TLS 1.3 and X25519 checks. Without a preset `serverNames` list, the domain itself is the only SNI.
  * With ML-DSA-65 enabled, the installer connects to the remote `target:443` with each configured SNI. [Xray requires](https://github.com/XTLS/Xray-docs-next/blob/3bb8619a1c4bbd57a9d1f27248f661756231daf1/docs/config/transports/reality.md#L130-L136) the server's certificate chain to total **more than 3500 DER bytes**. To check this value, run `xray tls ping -ip TARGET_IP SNI_NAME` and look under `Pinging with SNI`.
  * The installer also checks the TLS record size required by [the current REALITY implementation](https://github.com/XTLS/REALITY/blob/4bb46b2afd8b4f1f082fbaccae34fd3c7a3f8973/conn.go#L551-L576). Including the 5-byte header, a separate Certificate record needs at least 3544 bytes. A combined handshake record needs at least 3662 bytes with SHA-256 or 3678 with SHA-384.
  * If any SNI falls short, times out or fails certificate verification, installation stops before saving settings. The full SNI list stays intact. SNI mode using local Nginx skips this check.
* shortId default/fill:
  * Random generation (default two shortIds e.g.: 01234567, 0123456789abcdef)
  * Custom shortId input
  * Numeric input 0-8 generates 0-16 length shortIds
  * Comma-separated multiple values
* path default/fill:
  * Random generation (format: /8ugSUeNJ.9OEnTErb.dVZMUAFu)
  * Custom input (format: /8ugSUeNJ, with/without `/`)

## Recent Features and Flow Changes

* Vision collects routing/block choices, port, UUID, target, Short ID, VLESS Encryption, ML-DSA-65, and the first-install GitHub proxy choice before downloading or installing Xray. Post-install stages consume the saved configuration without reading input again.
* Multi-node mode now has complete Chinese and English menus and messages. mKCP always uses encryption. The other VLESS nodes share one optional encryption choice, while ML-DSA-65 is asked once at the first REALITY node. Pure HY2 configurations do not show unrelated VLESS Encryption prompts.
* VLESS Encryption parameters are generated per inbound. A public Vision inbound with `fallbacks` keeps `decryption: "none"`, so its share link does not incorrectly include `encryption`; eligible VLESS inbounds still receive the parameter.
* The ML-DSA-65 choice is persisted. Existing complete key pairs are reused, the server Seed is not printed in installation logs, and the client Verify value is included in REALITY share links.
* The GitHub proxy choice is persisted for the Xray download stage. A standalone install command still prompts when no saved choice is available.
* CDN, SNI, and XHTTP templates use the current XHTTP session ID field, `sessionIDPlacement`, keeping session parameters consistent across all three modes.

## Issues

1. If the installation is successful but does not work properly, please check whether the server port is open. You can verify port accessibility through `https://tcp.ping.pe/ip:port`
2. For automatic CDN/SNI certificates, open HTTP(80) and HTTPS(443) and temporarily disable CDN proxying. Certificate failure stops the flow before an unusable runtime config is generated
3. HY2 uses UDP. Open the selected UDP port in both the host firewall and provider security group
4. Switching from managed Nginx to the direct Xray backend disables the managed web service and its update job. Xray then listens on port 443.
5. Direct Xray CDN requires an HTTPS origin mode (Cloudflare Full or Full (strict), never Flexible). Enable HTTP/2/gRPC at the CDN for streaming XHTTP, and restrict origin port 443 to CDN source IPs in the VPS firewall/security group where possible. This mode has no camouflage site or Cloudreve
6. For upstream/downstream separation details, see [XHTTP: Beyond REALITY][XHTTP] and [xhttp 五合一配置][xhttp 五合一配置]
7. When using SNI to obtain a certificate and encountering the error ["Could not get nonce, let's try again"], please check the [ZeroSSL Status Page](https://status.zerossl.com/) . It is highly likely that ZeroSSL's "Free ACME Service" is experiencing "Service disruption" or "Service outage"
8. WARP Proxy notes:
   1. 【"Manage Configuration"】 -> 【"Custom Routing"】 -> 【"Enable/Disable WARP Proxy"】 toggles WARP. Disabling keeps existing WARP routing rules (they take effect again after re-enabling) and changes the container restart policy to manual so host/Docker restarts will not bring it back.
   2. Reset keeps the current registration by default. Re-registration isolates the old data and waits for the replacement and Xray configuration to commit before attempting to retire the old device. A warning indicates that the old device may still be registered. When WARP is off, reset verifies that the replacement is stopped with automatic restart disabled.
   3. After a script upgrade, the first WARP enable automatically detects the image content fingerprint and rebuilds the image/container if needed (registration data is kept), so new container startup logic takes effect without a manual reset.
   4. WARP proxy mode only supports TCP; UDP traffic (QUIC, games, etc.) is not guaranteed to work.
   5. WARP reserves `127.0.0.1:40001/tcp`. Choose a different TCP inbound port. Blocking takes precedence over overlapping WARP routes regardless of relay mode. WARP and routing changes preserve Xray's running and boot states.
   6. If initial registration times out, the container may still be registering while routing stays off. Check `docker logs --tail 100 xray-script-warp`, then enable WARP again once ready. To cancel or retry an incomplete stop, confirm routing is off and run `bash service/docker.sh --disable-warp` in the installation directory.
   7. Uninstalling Xray clears custom routing rules and attempts to remove WARP. If Docker is unavailable or container removal or device deregistration fails, credentials are kept for retry. Once Docker is available, run `bash service/docker.sh --purge-warp` in the installation directory. If the local image is missing, run `bash service/docker.sh --build-warp` first. To retry only pending deregistrations, run `bash service/docker.sh --retry-warp-retirements`.
9. Version v2026.07.28 fixes Nginx CDN path drift, VLESS enc prompts on pure-HY2 multi-node setups, config generation after HY2 certificate failure, ACME email validation, current X25519 output parsing, continuation after service failures, and accidental script self-update downgrades.
10. Version v2026.12.30 validates and migrates managed WARP and relay outbounds during Xray upgrades. Failed protocol installations restore previous service states and preserve recovery copies if someone edits the configuration. This update also fixes Nginx certificate validation, WARP deregistration retries and firewall cleanup.
11. Version v2026.12.31 keeps compatible runtime files intact during core-only updates. Reinstalling or reconfiguring a node generates a new runtime from the confirmed settings, even if `/usr/local/etc/xray/config.json` was deleted. Changes made only in the previous runtime file do not carry over.

## Encrypted mKCP and XDNS

Select mKCP in the single or multi-node menu, or run `bash "$HOME/Xray-script.sh" --mkcp`. Press Enter for ordinary seed mode or type `y` for XDNS. Both modes require a VLESS Encryption key pair. Recreate any plaintext mKCP nodes.

1. Point an unproxied A or AAAA record for `ns.example.com` at the server’s public IP.
2. Delegate `t.example.com` to `ns.example.com` with an NS record. The NS host must be outside the delegated subdomain. Allow inbound UDP 53 in the cloud firewall and make sure local DNS services do not occupy this port.
3. Enter `t.example.com`. The script uses `dig` to check the parent’s delegation and verify that an NS address matches the server’s public IP. It stops if it cannot confirm this. No A record is required for the tunnel subdomain. When an AAAA record matches, the listener and exported client settings use IPv6.
4. Enter recursive resolvers for the client, for example `1.1.1.1,8.8.8.8` or `https://dns.google/dns-query`. The script generates the UUID and leaves system DNS unchanged. Only one XDNS listener can bind UDP 53.

**Version safety** The installer still uses official releases. Both ends need support for the [`names` and `addrs` format](https://github.com/XTLS/Xray-core/blob/8822721443495f2e03a5eb468924d522b87d6b7d/infra/conf/transport_finalmask.go#L864-L965). Prefer a release containing [the server crash fix](https://github.com/XTLS/Xray-core/pull/7507). v26.10.21 and v26.11.9 lack the fix. The script cancels on affected versions unless you type `YES`. It probes for `alphabet` support automatically. For `tcp://` resolvers the client should also include [the TCP fix](https://github.com/XTLS/Xray-core/pull/7354).

Import the `vless://` link with a [v2rayN build supporting `fm`](https://github.com/2dust/v2rayN/blob/c7d410653685b9a656335ac69690d40bf219d141/v2rayN/ServiceLib/Handler/Fmt/BaseFmt.cs#L79-L85). `security=none` means the transport omits TLS. The `encryption` parameter supplies VLESS Encryption. The share view includes the client JSON. To save only the JSON on the server, run

```sh
umask 077
bash "$HOME/Xray-script.sh" --xdns-json > "$HOME/xdns-client.json"
```

Keep the link and JSON private. Copy the file securely to the client and run `xray run -c xdns-client.json` for a local SOCKS5 proxy at `127.0.0.1:10808`. With an older launcher, run `bash core/share.sh --xdns-json` from the installed script directory.

## Share Links

Based on [VMessAEAD / VLESS 分享链接标准提案](https://github.com/XTLS/Xray-core/discussions/716) and [v2rayN](https://github.com/2dust/v2rayN). Modify links manually if other clients have compatibility issues.

CDN-only mode uses `.nginx.cdn` for uplink and optional `.nginx.cdnDown` for downlink. The domains must differ and both CDN routes must reach the same Xray XHTTP inbound with the same UUID, path, and mode. A missing or empty `cdnDown` preserves the existing single-CDN behavior.

When `cdnDown` is set, the primary share-link address, SNI, and host still use `.nginx.cdn`. Its URL-encoded XHTTP `extra` gains a `downloadSettings` object whose address, SNI, and host use `.nginx.cdnDown`; it uses port 443, TLS, XHTTP, H2, the Chrome fingerprint, and the same path and mode. Existing XHTTP obfuscation fields are merged into the same object.

`auto` remains supported, but use `packet-up` or `stream-up` when independent uplink/downlink connections are required. `stream-one` does not support split transports. It cannot be paired with a separate downlink domain. Legacy split CDN configurations export the uplink alone in this mode, and SNI omits the two split links. The Nginx backend creates one TLS site per domain and sends both to the same XHTTP Unix socket. The direct Xray backend keeps one inbound and places one or two certificates in its TLS certificate array for SNI selection. Custom certificates may be separate, or one certificate may be reused if it covers both domains.

Certificate metadata is stored separately under `.nginx.certificates.cdn` / `.nginx.certificates.cdnDown` and, for the direct backend, `.xray.cdnCertHostname/Source/Fullchain/Privkey` / `.xray.cdnDownCertHostname/Source/Fullchain/Privkey`. Clearing the downlink domain also removes its managed site, metadata, and renewal task.

In SNI configurations, CDN share links default Alpn to H2. For H3 requirements, modify client settings manually.

## Usage

v2026.10.28 fixes `bash: unknown option -- -`: the current upstream Xray installer no longer accepts `-u`. The installer is pinned to a commit and checked with SHA-256. Failed installs and version mismatches preserve the saved version and restore the binary backup. Update the management script and select “Install or reinstall nodes” again.

This release also stops on failed downloads, removes shell re-evaluation from Nginx commands, restricts Xray configuration permissions, and preserves compiler security protections. New Cloudreve Web ports bind to `127.0.0.1:5212` for access through Nginx; existing container configurations require a manual port-binding change.

* Download:
  ```sh
  wget -O "${HOME}/Xray-script.sh" https://raw.githubusercontent.com/haiyan1301/Xray-script/main/install.sh
  ```
  
* Usage
  * Launch interface

    ```sh
    bash "${HOME}/Xray-script.sh"
    ```

  * Install a specific mode directly

    ```sh
    bash "${HOME}/Xray-script.sh" --vision
    bash "${HOME}/Xray-script.sh" --hy2
    bash "${HOME}/Xray-script.sh" --cdn
    bash "${HOME}/Xray-script.sh" --sni
    bash "${HOME}/Xray-script.sh" --multi
    ```

    Other flags: `--xhttp`, `--trojan`, `--fallback`, `--ss2022`, and `--mkcp`.

  * Manage site-to-site LAN

    ```sh
    bash "${HOME}/Xray-script.sh" --lan
    ```

    Initialize the Hub, add at least two sites, and export each edge package. An edge requires Xray-core with TUN support, `jq`, and `iproute2`; gateway mode also requires `iptables`. Only declared remote private CIDRs are routed. Layer-2 broadcast, mDNS, and network-neighborhood discovery are not supported.

* Quick start (with interface)
  ```sh
  wget -O "${HOME}/Xray-script.sh" https://raw.githubusercontent.com/haiyan1301/Xray-script/main/install.sh && bash "${HOME}/Xray-script.sh"
  ```

## Script Interface

```sh
 __   __  _    _   _______   _______   _____  
 \ \ / / | |  | | |__   __| |__   __| |  __ \ 
  \ V /  | |__| |    | |       | |    | |__) |
   > <   |  __  |    | |       | |    |  ___/ 
  / . \  | |  | |    | |       | |    | |     
 /_/ \_\ |_|  |_|    |_|       |_|    |_|     

Copyright (C) zxcvos | https://github.com/zxcvos/Xray-script

-------------------------------------------
Xray       : v25.7.26
CONFIG     : VLESS-XHTTP-REALITY
WARP Proxy : Enabled
-------------------------------------------

--------------- Xray-script ---------------
 Version      : v2025-07-25
 Description  : Xray Management Script
----------------- Installation ----------------
1. Install or reconfigure a node
2. Update Xray core only
3. Uninstall
----------------- Operation -----------------
4. Start
5. Stop
6. Restart
----------------- Configuration -------------
7. Share links & QR codes
8. Statistics
9. Manage configuration
-------------------------------------------
0. Exit
```

## Tested Systems

| Platform | Version    |
| -------- | ---------- |
| Debian   | 10, 11, 12 |
| Ubuntu   | 20, 22, 24 |
| CentOS   | 7, 8, 9    |
| Rocky    | 8, 9       |

All tested on Vultr instances. Other Debian/Red Hat derivatives might work but are untested.

## Installation Time Notes

Manage CDN/SNI domains and certificates under `Manage Configuration -> CDN / SNI Site Management`. Camouflage content is available only with Nginx; direct mode can reconfigure the backend or renew/reload the Xray certificate.

Leaving the managed Nginx backend disables that service and keeps its files. The installer stops when it detects a system package, an unrelated unit or a systemd drop-in. Check existing sites and port 443 before continuing. Routing and WARP changes leave independent websites alone.

Reinstallation and domain changes preserve the affected sites, certificates and configuration for rollback. If service recovery fails, keep the reported recovery directory private. It can contain private keys. Port 80 supports certificate challenges. Other HTTP requests can be closed by the default site with status 444.

Avoid standalone `.` and `..` segments in XHTTP paths. The Nginx backend also rejects leading dots in path segments, including `/.well-known/`. Paths such as `/v1.2/api/` remain valid.

Installation flow: choose a protocol -> enter applicable routing/block, port, UUID/Short ID, VLESS Encryption, ML-DSA-65, and first-install GitHub proxy settings once -> choose the CDN backend when applicable -> install or reuse Xray -> generate or reuse keys from the saved choices -> only Nginx-backed modes choose camouflage content and install/reuse Nginx -> configure and verify certificates -> generate and validate the configuration -> start services -> print share links.

### Installation Time Reference (1CPU/1GB)

| Process                 | Duration           |
| ----------------------- | ------------------ |
| Update system packages  | 0-10 minutes       |
| Install dependencies    | 0-5 minutes        |
| Install Docker          | 1-2 minutes        |
| Install Cloudreve       | 3-5 minutes        |
| Install Cloudflare-warp | 3-5 minutes        |
| Install Xray            | < half a minute    |
| Install Nginx           | 13-15 minutes      |
| Issue certificates      | 1-2 minutes        |
| Configuration files     | < 100 milliseconds |

### Nginx Installation

The installer checks the release SHA-256, version, required modules and runtime compatibility before installing a prebuilt package. Older artifacts may require a newer glibc. Choose local compilation if prompted. The updated release workflows build on Debian 12.

Manual and scheduled updates retain the build method recorded in `/usr/local/nginx/.xray-script-build.json`. Release updates compare the asset identity and digest. Source updates track the Nginx version, BoringSSL and Brotli revisions and compiler options. Older source installations may need one initial build. Identical output skips replacement and restart.

The two newest marked successful backups are retained under `/usr/local/nginx/backups/`. Unmarked legacy backups and failed recovery directories remain available for manual review.

## Installation Paths


**Xray-script:** `/usr/local/etc/xray-script`

**Nginx:** `/usr/local/nginx`

**Cloudreve:** `$HOME/.xray-script/docker/cloudreve`

**Cloudflare-warp:** `$HOME/.xray-script/docker/cloudflare-warp` (contains WARP device registration credentials; treat as sensitive data when backing up or cleaning up)

**Xray:** See **[Xray-install](https://github.com/XTLS/Xray-install)**


## Dependencies

CDN/SNI configuration may install these dependencies:

| Purpose                                           | Debian-based Systems                        | Red Hat-based Systems |
| ------------------------------------------------- | ------------------------------------------- | --------------------- |
| yumdb set (mark packages for manual installation) |                                             | yum-utils             |
| dnf config-manager                                |                                             | dnf-plugins-core      |
| IP retrieval                                      | iproute2                                    | iproute               |
| DNS resolution                                    | dnsutils                                    | bind-utils            |
| wget                                              | wget                                        | wget                  |
| curl                                              | curl                                        | curl                  |
| wget/curl https                                   | ca-certificates                             | ca-certificates       |
| kill/pkill/ps/sysctl/free                         | procps                                      | procps-ng             |
| epel repository                                   |                                             | epel-release          |
| epel repository                                   |                                             | epel-next-release     |
| remi repository                                   |                                             | remi-release          |
| Firewall                                          | ufw                                         | firewalld             |
| **Compilation Basics:**                           |                                             |                       |
| Download source files                             | wget                                        | wget                  |
| Unzip tar source files                            | tar                                         | tar                   |
| Unzip tar.gz source files                         | gzip                                        | gzip                  |
| gcc                                               | gcc                                         | gcc                   |
| g++                                               | g++                                         | gcc-c++               |
| make                                              | make                                        | make                  |
| **acme.sh Dependencies:**                         |                                             |                       |
|                                                   | curl                                        | curl                  |
|                                                   | openssl                                     | openssl               |
|                                                   | cron                                        | crontabs              |
| **Compile openssl:**                              |                                             |                       |
|                                                   | perl-base (included in libperl-dev)         | perl-IPC-Cmd          |
|                                                   | perl-modules-5.32 (included in libperl-dev) | perl-Getopt-Long      |
|                                                   | libperl5.32 (included in libperl-dev)       | perl-Data-Dumper      |
|                                                   |                                             | perl-FindBin          |
| **Compile Brotli:**                               |                                             |                       |
|                                                   | git                                         | git                   |
|                                                   | libbrotli-dev                               | brotli-devel          |
| **Compile Nginx:**                                |                                             |                       |
|                                                   | libpcre2-dev                                | pcre2-devel           |
|                                                   | zlib1g-dev                                  | zlib-devel            |
| --with-http_xslt_module                           | libxml2-dev                                 | libxml2-devel         |
| --with-http_xslt_module                           | libxslt1-dev                                | libxslt-devel         |
| --with-http_image_filter_module                   | libgd-dev                                   | gd-devel              |
| --with-google_perftools_module                    | libgoogle-perftools-dev                     | gperftools-devel      |
| --with-http_geoip_module                          | libgeoip-dev                                | geoip-devel           |
| --with-http_perl_module                           |                                             | perl-ExtUtils-Embed   |
|                                                   | libperl-dev                                 | perl-devel            |

## Credits

[Xray-core][Xray-core]

[REALITY][REALITY]

[XHTTP: Beyond REALITY][XHTTP]

[integrated-examples][lxhao61/integrated-examples]

[xhttp 五合一配置][xhttp 五合一配置]

[部署 Cloudflare WARP Proxy][haoel]

[cloudflare-warp 镜像][e7h4n]

[V2Ray 路由规则文件加强版][v2ray-rules-dat]

[kirin10000/Xray-script][kirin10000/Xray-script]

[Cloudreve][cloudreve]

**This script is for educational purposes only. Do not use it for illegal activities.**

[Xray-core]: https://github.com/XTLS/Xray-core (THE NEXT FUTURE)
[REALITY]: https://github.com/XTLS/REALITY (THE NEXT FUTURE)
[XHTTP]: https://github.com/XTLS/Xray-core/discussions/4113 (XHTTP: Beyond REALITY)
[lxhao61/integrated-examples]: https://github.com/lxhao61/integrated-examples (以 V2Ray（v4 版） 或 Xray、Nginx 或 Caddy（v2 版）、Hysteria 等打造常用科学上网的优化配置及最优组合示例，且提供集成特定插件的 Caddy（v2 版） 文件，分享给大家食用及自己备份。)
[xhttp 五合一配置]: https://github.com/XTLS/Xray-core/discussions/4118 (xhttp 五合一配置 \( reality 直连与过 CDN 共存, 附小白可抄的配置\))
[haoel]: https://github.com/haoel/haoel.github.io#943-docker-%E4%BB%A3%E7%90%86 (使用 Docker 快速部署 Cloudflare WARP Proxy)
[e7h4n]: https://github.com/e7h4n/cloudflare-warp (cloudflare-warp 镜像)
[v2ray-rules-dat]: https://github.com/Loyalsoldier/v2ray-rules-dat (V2Ray 路由规则文件加强版)
[kirin10000/Xray-script]: https://github.com/kirin10000/Xray-script (kirin10000/Xray-script)
[cloudreve]: https://github.com/cloudreve/cloudreve (cloudreve)
