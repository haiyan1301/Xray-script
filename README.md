中文 | [English](/.github/README.en.md)

# Xray 管理脚本 :sparkles:

* 基于 Bash、jq 和 Python 3 的 Xray 管理脚本
* 可选配置:
  * [加密 mKCP（seed 或 XDNS）](#加密-mkcp-与-xdns)
  * Vision (VLESS-Vision-REALITY)
  * XHTTP (VLESS-XHTTP-REALITY)
  * trojan (Trojan-XHTTP-REALITY)
  * Fallback (包含 VLESS-Vision-REALITY、VLESS-XHTTP-REALITY)
  * Hysteria2 (HY2 over QUIC + TLS)
  * Shadowsocks 2022 (TCP + UDP)
  * CDN 独立模式 (VLESS-XHTTP-TLS，不包含 REALITY)
  * SNI (包含 Vision_REALITY、XHTTP_REALITY、XHTTP_TLS)
  * 多节点组合配置
* mKCP 强制使用 VLESS Encryption（ML-KEM-768），其他支持该功能的协议可选启用
* REALITY 支持可选的 ML-DSA-65 后量子签名验证
* CDN 与 SNI 是两个独立安装模式：CDN 只部署 XHTTP over TLS，并可选择 Nginx 或 Xray 直接 TLS 低资源后端；SNI 才启用 REALITY 与 SNI 分流
* HY2 支持域名证书、短期 IP 证书和自定义证书，自定义证书会校验私钥及 SAN/CN
* SNI 分享链接实现了上下行分离(上行 xhttp+TLS+CDN | 下行 xhttp+Reality、上行 xhttp+Reality | 下行 xhttp+TLS+CDN)
   * CDN/SNI 的站点证书分别保存，均支持自动申请或自行填写证书路径；Xray 直连 CDN 与 HY2 还会按域名/IP、自动/自定义来源隔离证书目录，避免旧续签任务覆盖当前证书
   * CDN 可选配置第二个下行域名，实现两个 CDN 分别承载上行和下行连接
* Nginx 模板默认启用 limit.conf 基础防护（常见扫描与恶意 UA 拦截）
* 规则配置与自填:
  * 禁止 bittorrent 流量(可选)
  * 禁止回国 ip 流量(可选)
  * 屏蔽广告(可选)
  * 添加自定义 WARP Proxy 分流
  * 添加自定义屏蔽分流
  * 出站中转：粘贴 VLESS、Trojan、HY2、SS2022 分享链接自动导入，支持全流量或域名策略；[支持范围与手工 JSON 保护说明](docs/relay.md)
* 开关 Cloudflare WARP Proxy( :whale: Docker 部署)
* 开关 geodata 自动更新功能
* 异地组网（路由型虚拟局域网）:
  * 使用 Xray 原生 TUN 与 VLESS 反向通道连接多个地点
  * 支持多个不重叠的 IPv4 私网网段和 Linux 本机/网关模式
  * 为每个地点生成独立凭据、受限路由和可部署的 systemd 配置包
* xray 端口默认与自填:
  * 普通 mKCP 留空时随机生成，XDNS 固定使用 UDP 53
  * ALL-REALITY: 443
* UUID 默认与自填:
  * 随机生成
  * 自定义输入标准 UUID
  * 非标准 UUID 映射转化为 UUID
* kcp(seed) 和 trojan(password) 默认与自填:
  * 随机生成(格式: cw-GEMDYgwIV3_g#)
  * 自定义输入
* REALITY 目标域名（`target`）
  * SNI 复合模式使用本机 Nginx。第一个域名用于 REALITY 直连，请将自己的域名直接解析到本机公网 IP，关闭 CDN 代理。第二个域名用于 CDN，须与第一个域名不同。
  * 使用远程目标的 REALITY 模式允许留空，脚本会从 `config.json` 的 `target` 列表随机选择。自填域名会检查解析、TCP 443、TLS 1.3 和 X25519。没有预设 `serverNames` 时，仅使用该域名作为 SNI。
  * 启用 ML-DSA-65 时，安装程序用每个 SNI 连接远端 `target:443`。按[官方要求](https://github.com/XTLS/Xray-docs-next/blob/3bb8619a1c4bbd57a9d1f27248f661756231daf1/docs/config/transports/reality.md#L130-L136)，服务端发送的证书链 DER 总长度必须 **大于 3500 字节**。可用 `xray tls ping -ip 目标IP SNI域名` 查看 `Pinging with SNI` 下的总长度。
  * 脚本还会核对[当前 REALITY 实现](https://github.com/XTLS/REALITY/blob/4bb46b2afd8b4f1f082fbaccae34fd3c7a3f8973/conn.go#L551-L576)所需的 TLS 记录长度（含 5 字节记录头）。独立证书记录至少 3544 字节，合并握手记录至少 3662 字节（SHA-256）或 3678 字节（SHA-384）。
  * 任一 SNI 长度不足、连接超时或证书验证失败，安装都会在保存配置前停止，保留完整 SNI 列表。使用本机 Nginx 的 SNI 复合模式跳过此检查。
* shortId 默认与自填:
  * 随机生成(默认两个 shortId 例如: 01234567, 0123456789abcdef)
  * 实现自填 shortId
  * 实现输入值为 0 到 8, 则自动生成对 0-16 长度的 shortId
  * 支持逗号分隔的多个值
* path 默认与自填:
  * 随机生成(格式: /8ugSUeNJ.9OEnTErb.dVZMUAFu/)
  * 自定义输入(格式: /8ugSUeNJ/，必须以 `/` 开头和结尾)

## 最新功能与流程调整

* Vision 安装会在下载和安装 Xray 前一次性收集路由/屏蔽选项、端口、UUID、目标、Short ID、VLESS Encryption、ML-DSA-65，以及首次安装时的 GitHub 加速选择；安装后阶段只消费已保存配置，不会再次读取输入。
* 多节点模式已完整支持中英文菜单和提示。mKCP 始终加密，其他 VLESS 节点在首次可选时询问一次加密偏好，ML-DSA-65 在第一个 REALITY 节点处询问一次；纯 HY2 配置不会显示无关的 VLESS Encryption 选项。
* VLESS Encryption 参数按实际入站生成。带 `fallbacks` 的公共 Vision 入站保持 `decryption: "none"`，分享链接不会错误携带 `encryption`；可用的 VLESS 入站仍会生成对应参数。
* ML-DSA-65 选择会写入脚本配置。已存在的完整密钥对会直接复用，服务端 Seed 不输出到安装日志，客户端 Verify 会加入 REALITY 分享链接。
* GitHub 加速选择会持久化供 Xray 下载阶段使用；独立执行安装命令且没有保存选择时，仍会提供交互式兜底询问。
* CDN、SNI 与 XHTTP 模板使用当前 XHTTP 会话 ID 字段 `sessionIDPlacement`，保持三种模式的会话参数一致。

## 问题

1. 如果安装成功，但无法使用，请检查服务器是否开启对应端口，可通过 `https://tcp.ping.pe/ip:port` 验证服务器端口是否开放。
2. CDN/SNI 自动申请证书时，请确保 VPS 的 HTTP(80) 与 HTTPS(443) 端口开放，并暂时关闭 CDN 代理。证书失败会立即中止，不会生成不可用配置。
3. HY2 使用 UDP；除开放所选 UDP 端口外，还需确认服务商安全组允许 UDP。
4. 选择自行填写证书路径时，请确保 fullchain/privkey 文件存在可读，否则流程会中止且不会自动回退到 ACME 申请。
5. CDN 的 Nginx 后端会重建托管站点。切换到 Xray 直连后端时，脚本会停用原先托管的 Nginx，并移除对应的更新任务，由 Xray 直接监听 443。
6. 上下行分离详情请看 [XHTTP: Beyond REALITY][XHTTP] 与 [xhttp 五合一配置][xhttp 五合一配置] 了解。
7. 使用 SNI 获取证书时遇到 【Could not get nonce, let's try again】 请查看 [ZeroSSL 状态页](https://status.zerossl.com/)，大概率是 ZeroSSL 的【Free ACME Service】处于 【Service disruption】或【Service outage】状态。
8. WARP Proxy 说明：
   1. 【管理配置】->【自定义分流】->【开/关 WARP Proxy】用于开启/关闭。关闭 WARP 时**已配置的 WARP 分流规则会保留**，重新开启后继续生效；容器重启策略会同步改为手动，主机/Docker 重启后不会自动恢复。
   2. 【重置 WARP Proxy】默认保留注册身份。选择重新注册时，脚本将旧数据单独保存，验证新容器和 Xray 配置并完成提交后，才会尝试注销旧设备。如果整次操作回滚，脚本会恢复原身份并尝试注销本次创建的设备。注销失败时会隔离待处理的注册数据。在安装目录运行 `bash service/docker.sh --retry-warp-retirements` 可重试注销。原来关闭 WARP 时，重置还会确认容器已停止且自动重启已禁用。
   3. 脚本升级后首次开启 WARP 会自动检测镜像内容指纹并按需重建镜像/容器（保留注册数据），升级后无需手动重置即可让新的容器启动逻辑生效。
   4. WARP Proxy 仅提供 TCP 代理（proxy 模式不支持 UDP），QUIC、游戏等 UDP 流量不保证可用。
   5. 启用 WARP 后，`127.0.0.1:40001/tcp` 由容器使用。请选择其他 TCP 入站端口。屏蔽规则优先于重叠的 WARP 分流规则，开启或关闭中转都一样。调整分流或 WARP 会保留 Xray 原有的运行和开机启动状态。
   6. 首次启用超时后，容器可能还在完成注册，分流仍关闭。可用 `docker logs --tail 100 xray-script-warp` 查看进度，确认就绪后重新选择开启。要取消等待，先确认 WARP 分流已关闭，再在脚本安装目录执行 `bash service/docker.sh --disable-warp`。关闭时 Docker 状态无法确认，也可用这条命令重试。重新启用原本已停用的容器若超时，会恢复其停止状态和原重启策略。
   7. 确认卸载 Xray 后，脚本会清空自定义分流规则，同时尝试清理 WARP。若 Docker 不可用、无法确认容器已移除或设备注销失败，会保留注册数据并发出警告。恢复 Docker 后，在安装目录运行 `bash service/docker.sh --purge-warp` 重试卸载。若提示缺少本地 WARP 镜像，先运行 `bash service/docker.sh --build-warp`，再重试卸载。
9. Xray 直连 CDN 要求 CDN 使用 HTTPS 回源（Cloudflare 为 Full 或 Full (strict)，不能使用 Flexible）；使用流式 XHTTP 时还需在 CDN 开启 HTTP/2/gRPC。建议在 VPS 防火墙/安全组中将源站 443 仅放行 CDN 回源 IP；该模式不提供伪装站点或 Cloudreve。
10. v2026.07.28 修复 CDN 路径未同步 Nginx、多节点纯 HY2 误显示 VLESS enc、HY2 证书失败后仍生成配置，以及 ACME 邮箱误校验、X25519 新版输出解析、服务失败后仍继续分享和脚本自更新误降级等安装流程问题。
11. v2026.08.16 修复 ACME ECC 证书列表解析、HY2/CDN 证书复用选择和重复申请失败问题；重新申请证书会强制使用 `--force`，复用证书则只重新部署已有 ACME 证书。
12. v2026.08.17 修复独立分享脚本未加载公网 IP 校验函数导致分享链接生成失败的问题，并修复 Xray 证书部署时错误调用不支持的 systemd reload。
13. v2026.08.18 修复脚本更新提示预填 `Y` 导致用户输入 `y` 被识别为 `Yy`、从而无法执行更新的问题；直接回车或输入 `y` 均会按默认确认更新。
14. v2026.09.08 公共能力收敛到 `lib/`（i18n 取值、日志、系统探测、防火墙账本、证书/ACME、事务调度），并修复一批审计问题：默认规则模式清除新增自定义路由后仍报成功、EOF 被当作空输入导致必填项反复重试、超大端口号回绕绕过范围与保留端口检查、Cloudreve 容器崩溃时仍上报安装成功、停止后再卸载/更新静默无操作、彻底卸载残留数据卷、ACME 挑战请求被默认 HTTP 虚拟主机拒绝、菜单数字回绕映射到有效操作等。
15. v2026.09.09 修复协议字段读取时标准输入被嵌套读取消耗导致的 XHTTP/shortId 输入错位；改进 Nginx 版本检测失败时的错误输出；预编译 Nginx 安装自动补齐 gperftools 运行时依赖；修复 CDN 上行/下行双域名生成重复 `listen 443` 选项的问题。
16. v2026.09.10 修复已有 CDN 配置从旧版 TCP `:443` 监听迁移到共享 Unix Socket 时的兼容性问题；为 CDN 下行站点使用无重复选项的 socket 监听，避免 Nginx 因 `duplicate listen options` 校验失败。
17. v2026.09.11 继续清理失败回滚或旧版本遗留的 CDN 站点配置，扫描 `sites-available` 和 `sites-enabled` 中所有受脚本管理的 CDN Socket 配置，避免残留域名再次触发重复监听选项。
18. v2026.09.12 修复 CDN 使用 Nginx 回源时误删 `stream.conf` 导致公网 443 未监听的问题；该模式现在会正确生成并加载 TCP 443 分流配置，CDN 直连 Xray 模式仍由 Xray 负责监听 443。
19. v2026.11.11 WARP 全链路修复：就绪判定改为 WARP 隧道 `Connected` + ready 标记（不再只探 socat 端口）、开启/重置超时可配且失败不再静默退出；镜像按内容指纹自动重建并在升级后自动迁移旧容器（保留 WARP 注册数据）；端点固定发布到 `127.0.0.1:40001`；关闭 WARP 保留已有分流规则且重启 Docker/主机不会让容器复活；重置支持「保留注册身份」/「重新注册」两种模式；卸载会清理 WARP 容器/镜像/注册数据；修复关闭 WARP 时会永久删除分流规则、状态栏误报等问题。
20. v2026.11.15 新增出站中转：粘贴分享链接自动导入独立协议节点，支持全流量/域名策略、TCP/UDP 测试与事务回滚；发现运行 JSON 的手工出站或路由变化时停止覆盖。详见 [中转说明](docs/relay.md)。
21. v2026.12.17 修复 WARP 重置和分流、Nginx 站点切换与回滚、上下行分享链接，以及卸载后无法重装的问题。
22. v2026.12.30 升级 Xray 时校验并迁移脚本管理的 WARP 和中转出站。协议安装失败时恢复原有服务状态，发现外部修改时保留恢复副本。修复 Nginx 证书验证、WARP 注销重试及防火墙清理问题。
23. v2026.12.31 「仅更新 Xray 内核」保留兼容的运行配置。「安装或重装节点」和「重新配置」按确认的参数重新生成配置，原 `/usr/local/etc/xray/config.json` 已删除时也能重装。只存在于旧运行文件的手工配置不会继承。[查看配置保护和回滚说明](docs/relay.md#手动修改-xray-json-后会怎样)

## 加密 mKCP 与 XDNS

从菜单选择 mKCP 或运行 `bash "$HOME/Xray-script.sh" --mkcp`。在多节点中也可选择 mKCP。直接回车保留普通 seed 模式，输入 `y` 启用 XDNS。两种模式都要求生成完整的 VLESS 加密密钥对，明文节点请重新创建。

1. 先给 `ns.example.com` 添加 A 或 AAAA 记录，指向本机公网 IP，关闭 CDN 代理。
2. 给 `t.example.com` 添加 NS 记录，目标填 `ns.example.com`。该 NS 主机必须位于委派子域之外。确保云防火墙允许入站 UDP 53，主机上的其他 DNS 服务未占用此端口。
3. 在脚本里填 `t.example.com`。脚本用 `dig` 向上级权威服务器查询该子域的委派，并核对 NS 主机的地址。无法确认本机公网 IP、委派缺失或地址不匹配时，配置会中止。无需给 `t.example.com` 本身添加 A 记录。匹配到 AAAA 记录时，脚本会使用 IPv6 监听并在客户端配置中填写本机公网 IPv6。
4. 输入客户端使用的递归解析器，例如 `1.1.1.1,8.8.8.8` 或 `https://dns.google/dns-query`。脚本自动生成 UUID，每台服务器只能配置一个 XDNS 监听。脚本不会修改系统 DNS。

**版本风险**　脚本沿用正式版安装流程。内核须支持 [XDNS 的 `names` 和 `addrs` 字段](https://github.com/XTLS/Xray-core/blob/8822721443495f2e03a5eb468924d522b87d6b7d/infra/conf/transport_finalmask.go#L864-L965)。v26.10.21 和 v26.11.9 都缺少 [服务端崩溃修复 #7507](https://github.com/XTLS/Xray-core/pull/7507)。建议使用包含该修复的版本。遇到受影响的版本，默认取消，只有明确输入大写 `YES` 才继续。脚本会实际探测 `alphabet` 支持情况。使用 `tcp://` 解析器的客户端还应包含 [TCP 修复 #7354](https://github.com/XTLS/Xray-core/pull/7354)。

使用支持 [`fm` 参数的 v2rayN](https://github.com/2dust/v2rayN/blob/c7d410653685b9a656335ac69690d40bf219d141/v2rayN/ServiceLib/Handler/Fmt/BaseFmt.cs#L79-L85) 导入 `vless://` 链接。`security=none` 表示传输层没有 TLS，`encryption` 携带 VLESS 加密参数。也可使用安装或查看节点时显示的客户端 JSON，或在服务器上单独导出。

```sh
umask 077
bash "$HOME/Xray-script.sh" --xdns-json > "$HOME/xdns-client.json"
```

妥善保管链接和 JSON。把 JSON 安全传到客户端后，可用 `xray run -c xdns-client.json` 启动，本机 SOCKS5 地址为 `127.0.0.1:10808`。若使用旧版启动脚本，可执行安装目录下的 `bash core/share.sh --xdns-json`。

## 分享链接

基于[VMessAEAD / VLESS 分享链接标准提案](https://github.com/XTLS/Xray-core/discussions/716)与[v2rayN](https://github.com/2dust/v2rayN)实现，如果其他客户端无法正常使用，请自行根据分享链接进行修改。

CDN 独立模式的配置字段为 `.nginx.cdn`（上行）和 `.nginx.cdnDown`（可选下行，空字符串表示关闭）。两个域名必须不同，并且都要回源到同一个 Xray XHTTP 入站；UUID、path 和 mode 保持一致。旧配置缺少 `cdnDown` 时会按空值处理，不需要迁移。

```json
{
  "nginx": {
    "cdn": "upload-cdn.example.com",
    "cdnDown": "download-cdn.example.net"
  },
  "xray": {
    "path": "/same-xhttp-path/",
    "xhttpMode": "packet-up"
  }
}
```

填写 `cdnDown` 后，CDN 分享链接仍以 `.nginx.cdn` 作为 `address`、`serverName` 和 `host`，并在 URL 编码的 XHTTP `extra` 中生成 `downloadSettings`。下行设置的 `address`、`serverName`、`host` 来自 `.nginx.cdnDown`，使用 443/TLS/XHTTP、H2 ALPN、Chrome 指纹，并复用相同的 path 和 mode；现有 XHTTP 混淆字段会与它合并。没有下行域名时不会生成该字段，继续保持单 CDN 链接。

需要独立上下行时可选择 `packet-up` 或 `stream-up`。`auto` 由客户端决定是否分离。`stream-one` 只支持单连接，不能配置独立下行域名。旧版双域名配置在此模式下只导出上行域名的单 CDN 链接，SNI 会跳过两条分离链接。

XHTTP 路径不能包含单独的 `.` 或 `..` 路径段。Nginx 后端还会拒绝以点开头的路径段，包括 `/.well-known/`，避免与隐藏文件和证书验证规则冲突。还会拒绝命中 `nginxconfig.io/limit.conf` 拦截规则的路径，例如 `/wp-admin/api/`。`/v1.2/api/` 可用。

Nginx 后端会为两个域名生成各自的 443 TLS 站点，两个站点使用相同的 XHTTP path、伪装站点和 Unix socket。Xray 直连后端只保留一个 XHTTP TLS 入站，并在同一个 `tlsSettings.certificates` 数组中写入一套或两套证书，由 SNI 选择证书。两侧可分别申请证书或分别填写自定义证书；同一张覆盖两个域名的证书可以复用。CDN 必须使用 HTTPS 回源（Cloudflare 使用 Full 或 Full (strict)，不能使用 Flexible）。

证书元数据分别保存在 `.nginx.certificates.cdn` / `.nginx.certificates.cdnDown`，以及直连后端的 `.xray.cdnCertHostname/Source/Fullchain/Privkey` / `.xray.cdnDownCertHostname/Source/Fullchain/Privkey`。复用非 ACME 证书时会记录自定义来源和原文件路径。更换域名或清除下行后，脚本会在配置生效后清理不再使用的受管站点和证书副本。仍被引用的原文件会保留。

脚本只会自动停止由它新签发、带有 `.xray-script-issued` 标记且已无使用者的单域名证书续期。外部证书、旧版无标记记录、通配符和多域名记录会保留，可用 `~/.acme.sh/acme.sh --list` 核对。

SNI 配置中，CDN 的分享链接 Alpn 默认为 H2，如有 H3 需求，请自行在客户端修改。

## 如何使用

v2026.10.28 修复 `bash: unknown option -- -`：当前 Xray 官方安装器已移除 `-u` 参数。安装器固定到提交并校验 SHA-256，安装失败或版本不符时保留原版本记录并恢复内核备份。更新管理脚本后，重新选择“安装或重装节点”即可。

此版本还修复了下载失败未正确中止、Nginx 命令字符串被二次解释的问题，收紧 Xray 配置文件权限，并保留 Nginx 编译器安全保护。新建 Cloudreve 的 Web 端口仅绑定本机 `127.0.0.1:5212`，通过 Nginx 提供访问；已有容器配置需自行调整才会改变端口绑定。

* 获取

  ```sh
  wget -O "${HOME}/Xray-script.sh" https://raw.githubusercontent.com/haiyan1301/Xray-script/main/install.sh
  ```

* 使用
  * 启动界面

    ```sh
    bash "${HOME}/Xray-script.sh"
    ```

  * 直接安装指定模式

    ```sh
    bash "${HOME}/Xray-script.sh" --vision
    bash "${HOME}/Xray-script.sh" --hy2
    bash "${HOME}/Xray-script.sh" --cdn
    bash "${HOME}/Xray-script.sh" --sni
    bash "${HOME}/Xray-script.sh" --multi
    ```

    其余可用参数：`--xhttp`、`--trojan`、`--fallback`、`--ss2022`、`--mkcp`。

  * 管理异地组网

    ```sh
    bash "${HOME}/Xray-script.sh" --lan
    ```

    Hub 初始化后至少添加两个地点，再分别导出地点端部署包。地点端需要支持 TUN 的 Xray-core、`jq`、`iproute2`；网关模式还需要 `iptables`。该功能只添加远端私网路由，不修改默认路由，不支持二层广播、mDNS 或网上邻居发现。

* 快速启动(界面)

  ```sh
  wget -O "${HOME}/Xray-script.sh" https://raw.githubusercontent.com/haiyan1301/Xray-script/main/install.sh && bash "${HOME}/Xray-script.sh"
  ```

## 脚本界面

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
CONFIG     : VLESS-Vision-REALITY
WARP Proxy : 已启用
-------------------------------------------

--------------- Xray-script ---------------
 Version      : v2025-07-25
 Description  : Xray 管理脚本
----------------- 装载管理 ----------------
1. 安装或重装节点
2. 仅更新 Xray 内核
3. 卸载
----------------- 操作管理 ----------------
4. 启动
5. 停止
6. 重启
----------------- 配置管理 ----------------
7. 分享链接与二维码
8. 信息统计
9. 管理配置
-------------------------------------------
0. 退出
```

## 已测试系统

| Platform | Version    |
| -------- | ---------- |
| Debian   | 10, 11, 12 |
| Ubuntu   | 20, 22, 24 |
| CentOS   | 7, 8, 9    |
| Rocky    | 8, 9       |

以上发行版均通过 Vultr 测试安装。

其他 Debian 基系统与 Red Hat 基系统可能能用，但未测试过，可能存在问题。

## 安装时长说明

CDN/SNI 的域名和证书可在「管理配置 -> CDN / SNI 站点管理」中维护；伪装站点仅在 Nginx 后端提供。低资源模式可重新配置后端或单独续签/加载 Xray 证书。

离开 Nginx 后端时，脚本只停用自己管理的 Nginx，保留安装目录。检测到系统包、其他服务单元或自定义覆盖配置时会停止接管。请先确认现有站点用途和 443 端口归属。WARP 和分流设置不会停用独立网站。

仅卸载 Xray 时会保留受管 Nginx 站点、续期部署目标和对应的防火墙规则。重装交接监听端口后，脚本会在新服务和续期钩子都正常时移除旧的 Nginx 更新任务。卸载独立的 Nginx 时会保留直连 CDN 使用的域名和 ACME 邮箱。

Nginx 入口需要 TCP 80 和 443，SNI 的 QUIC 还需要 UDP 443。脚本只回收有创建记录的规则。若已有来源限制，请自行核对允许的回源地址和云安全组。

重装或改域名时，脚本在启用新站点前保存受影响的站点、链接、证书和配置。失败后会恢复这些文件并重新加载原站点。如果服务仍无法恢复，请按提示保留恢复目录。目录中可能含私钥，切勿公开。默认 80 端口为证书验证保留，普通请求可能被默认站点以 444 关闭。

### 安装时长参考

安装流程：选择协议 -> 一次性输入路由/屏蔽、端口、UUID/Short ID、VLESS Encryption、ML-DSA-65 与首次安装 GitHub 加速等适用参数 -> CDN 选择 Nginx 或 Xray 直连后端 -> 安装或复用 Xray -> 按已保存选择生成或复用密钥 -> 仅 Nginx 后端选择伪装站点并安装/复用 Nginx -> 配置并验证证书 -> 生成并校验配置 -> 启动服务 -> 输出分享链接。

**这是一台单核1G的服务器的平均安装时长，仅供参考：**

| 项目                | 时长      |
| ------------------- | --------- |
| 更新系统管理包      | 0-10分钟  |
| 安装依赖            | 0-5分钟   |
| 安装Docker          | 1-2分钟   |
| 安装Cloudreve       | 3-5分钟   |
| 安装Cloudflare-warp | 3-5分钟   |
| 安装Xray            | <半分钟   |
| 安装Nginx           | 13-15分钟 |
| 申请证书            | 1-2分钟   |
| 配置文件            | <半分钟  |

### Nginx 安装方式

默认从 GitHub Releases 下载预编译包。安装前会检查 SHA-256、版本、所需模块和本机运行库。旧版包可能要求更高版本的 glibc。若无法运行，可按提示选择本地编译，无需替换系统 glibc。新版发布流程在 Debian 12 容器中构建。

手动和定时更新会沿用原安装方式。预编译包按发布标识和摘要检查，源码构建按 Nginx 版本、BoringSSL 和 Brotli 修订、编译选项检查。安装记录位于 `/usr/local/nginx/.xray-script-build.json`。旧版源码安装首次检查时可能需要编译一次。产物未变时跳过替换。若上次配置服务中断，脚本会保留 `/usr/local/nginx/.xray-script-service-pending`，下次更新会先重试服务配置和待完成的重启。

`/usr/local/nginx/backups/` 保留最近两份有成功标记的更新备份。旧版本未标记的备份和回滚失败的恢复目录需自行确认后处理。

## 安装位置

**Xray-script:** `/usr/local/xray-script`

**Nginx:** `/usr/local/nginx`

**Cloudreve:** `$HOME/.xray-script/docker/cloudreve`

**Cloudflare-warp:** `$HOME/.xray-script/docker/cloudflare-warp`、同级的 `.warp-reset-transaction` 和 `.warp-retire.*` 都可能包含 WARP 注册凭据。备份或清理时按敏感数据处理。

**Xray:** 见 **[Xray-install](https://github.com/XTLS/Xray-install)**

## 依赖列表

使用 CDN/SNI 配置时，脚本可能自动安装以下依赖：
| 用途                            | Debian基系统                         | Red Hat基系统       |
| ------------------------------- | ------------------------------------ | ------------------- |
| yumdb set(标记包手动安装)       |                                      | yum-utils           |
| dnf config-manager              |                                      | dnf-plugins-core    |
| IP 获取                         | iproute2                             | iproute             |
| DNS 解析                        | dnsutils                             | bind-utils          |
| wget                            | wget                                 | wget                |
| curl                            | curl                                 | curl                |
| wget/curl https                 | ca-certificates                      | ca-certificates     |
| kill/pkill/ps/sysctl/free       | procps                               | procps-ng           |
| epel源                          |                                      | epel-release        |
| epel源                          |                                      | epel-next-release   |
| remi源                          |                                      | remi-release        |
| 防火墙                          | ufw                                  | firewalld           |
| **编译基础：**                  |                                      |                     |
| 下载源码文件                    | wget                                 | wget                |
| 解压tar源码文件                 | tar                                  | tar                 |
| 解压tar.gz源码文件              | gzip                                 | gzip                |
| gcc                             | gcc                                  | gcc                 |
| g++                             | g++                                  | gcc-c++             |
| make                            | make                                 | make                |
| **acme.sh依赖：**               |                                      |                     |
|                                 | curl                                 | curl                |
|                                 | openssl                              | openssl             |
|                                 | cron                                 | crontabs            |
| **编译openssl：**               |                                      |                     |
|                                 | perl-base(包含于libperl-dev)         | perl-IPC-Cmd        |
|                                 | perl-modules-5.32(包含于libperl-dev) | perl-Getopt-Long    |
|                                 | libperl5.32(包含于libperl-dev)       | perl-Data-Dumper    |
|                                 |                                      | perl-FindBin        |
| **编译Brotli：**                |                                      |                     |
|                                 | git                                  | git                 |
|                                 | libbrotli-dev                        | brotli-devel        |
| **编译Nginx：**                 |                                      |                     |
|                                 | libpcre2-dev                         | pcre2-devel         |
|                                 | zlib1g-dev                           | zlib-devel          |
| --with-http_xslt_module         | libxml2-dev                          | libxml2-devel       |
| --with-http_xslt_module         | libxslt1-dev                         | libxslt-devel       |
| --with-http_image_filter_module | libgd-dev                            | gd-devel            |
| --with-google_perftools_module  | libgoogle-perftools-dev              | gperftools-devel    |
| --with-http_geoip_module        | libgeoip-dev                         | geoip-devel         |
| --with-http_perl_module         |                                      | perl-ExtUtils-Embed |
|                                 | libperl-dev                          | perl-devel          |

## 致谢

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

**此脚本仅供交流学习使用，请勿使用此脚本行违法之事。网络非法外之地，行非法之事，必将接受法律制裁。**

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
