Xray routed virtual LAN edge package

Install:
  sudo bash install.sh

Status and logs:
  systemctl status xray-lan
  journalctl -u xray-lan -e

Uninstall:
  sudo bash install.sh uninstall

Gateway mode:
  Configure static routes for the remote CIDRs with this edge machine's
  physical LAN address as the next hop.
  Prefer pushing static routes directly to LAN clients via DHCP (Option
  121/249). Configuring same-subnet static routes only on a stateful router
  can cause asymmetric (triangle) routing and dropped TCP ACKs unless the
  router allows asymmetric LAN-to-LAN forwarding.

Notes:
  - Requires Xray-core >= v26.5.3 (TUN inbound, simplified VLESS reverse, and
    Freedom finalRules), jq, iproute2, awk, and iptables/nft/firewalld in
    gateway mode.
  - Only the remote private CIDRs are routed through xray0. The default route
    is never changed.
  - Even in host mode, remote sites can reach any IP inside this site's
    declared localCidrs through this edge machine. Declare <host_ip>/32 if
    you only want to expose this machine itself.
  - Broadcast discovery and arbitrary ICMP are not provided by Xray TUN.
  - Use TCP/UDP service checks instead of ping for reachability tests.
