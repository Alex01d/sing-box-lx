# Route the OpenWrt LAN through sing-box lxd

> 🌐 Русская версия: **[openwrt-vpn-lan.ru.md](openwrt-vpn-lan.ru.md)**.

Use the router's existing LAN ports as a VPN gateway. Routed IPv4 traffic from
LAN clients, including DNS, goes through the VPN. The firewall blocks other
routed traffic from LAN, including IPv6, and keeps blocking it if the core stops.
The router keeps its upstream connection for the VPN transport and its own
services. Clients can still reach the router by IP and communicate within the
same Ethernet segment.

This is a draft for stock OpenWrt **25.12.7**, the stable release as of
2026-12-25. Router testing is pending. [OpenWrt downloads](https://downloads.openwrt.org/releases/25.12.7/targets/)

## 1. Connect the router and prepare the daemon

Connect the upstream network to the router's **WAN** port. Connect the test
computer to a **LAN** port. Use the OpenWrt router as the DHCP server and default
gateway for that LAN. The LAN subnet must differ from the WAN and VPN subnets.
The examples use the stock LAN address `192.168.1.1` and the device `br-lan`.
Every AP attached to `lan` shares this policy. For a wired-only test, use
Ethernet on the client and turn off its other network connections.

Check WAN connectivity and install TUN support on the router.

```sh
ip -4 route show default
nslookup openwrt.org
apk update
apk add kmod-tun
ls -l /dev/net/tun
uci get network.lan.device
df -h /overlay
```

From your computer, save a backup of the router configuration. Use the actual
LAN IP in place of `192.168.1.1` throughout this guide.

```sh
umask 077
ssh root@192.168.1.1 'sysupgrade -b /tmp/pre-lan-vpn.tar.gz && cat /tmp/pre-lan-vpn.tar.gz' > pre-lan-vpn.tar.gz
```

Install the architecture-matched sing-box-lx release binary and the
`sing-box-lxd` procd service using [the daemon guide](lxd-daemon.md#83-openwrt--procd-routers).
Leave the core idle until step 3. If you use singbox-launcher, pair it now using
the [daemon's LAN address and mTLS](lxd-daemon.md#9-pairing-a-client-the-same-on-every-os).
Verify that `172.19.0.0/30` is free on this router and does not overlap your VPN
addresses or the routes of another tunnel.

## 2. Require the tunnel at the firewall

From the repository root on the wired computer, upload the
[LAN setup script](../scripts-lx/openwrt/lxd-openwrt-lan-setup.sh) over SSH and
run it on the router.

```sh
ssh root@192.168.1.1 'cat > /tmp/lxd-lan-setup.sh' < scripts-lx/openwrt/lxd-openwrt-lan-setup.sh
ssh root@192.168.1.1 'sh /tmp/lxd-lan-setup.sh --check'
ssh root@192.168.1.1 'sh /tmp/lxd-lan-setup.sh --apply'
```

`--check` checks the prerequisites and prints the LAN device the core must
capture. `--apply` prints the path to its separate firewall and DHCP backup in
`/root/lxd-lan-vpn-backup.*`. Once the new firewall is active, LAN internet access
waits for the VPN config in step 3. The script validates the rules with
`fw4 check` and attempts to restore its backup if apply fails.

1. Disables existing `lan` source-zone forwardings and adds an IPv4 forwarding
   from `lan` to the `lxdlan_tun` zone bound to `lxd-tun0`. It disables software
   and hardware flow offload so packets pass through the firewall checks.
2. Adds early nftables chains under `/etc/nftables.d/90-lxd-lan-vpn.nft`. The
   forward chain drops IPv6 arriving from the LAN device and any routed LAN
   packet whose outgoing device is outside the TUN. It runs before fw4 accepts
   established connections. The input chain blocks LAN access to the router's
   DNS ports (TCP and UDP 53 and 853). DHCP, SSH and LuCI still use the
   existing LAN input policy.
3. Advertises `9.9.9.9` in DHCPv4 option 6 and turns off LAN RA, DHCPv6 and NDP
   proxying. Clients with static IPv4 settings should use `9.9.9.9` for DNS.
   The router's DNS no longer serves LAN names to these clients.
4. Allows the TUN system stack's reinjected TCP packets to reach the local
   listener on `172.19.0.1`. The rule matches only TCP from `lxdlan_tun` to
   that address. See [the system-stack packet path](openwrt-vpn-ssid.md#81-without-sbtun_tcp-fw4-silently-drops-tcp-under-stack-system).

## 3. Apply a VPN-only core config

Set the TUN inbound in the config you apply to the daemon. Use the LAN device
printed by `--check` in `include_interface`.

```json
{
  "type": "tun",
  "tag": "tun-in",
  "interface_name": "lxd-tun0",
  "address": ["172.19.0.1/30"],
  "mtu": 1400,
  "auto_route": true,
  "auto_redirect": false,
  "strict_route": true,
  "dns_mode": "disabled",
  "include_interface": ["br-lan"],
  "stack": "system"
}
```

Use an actual VPN outbound or endpoint that can carry IPv4 TCP and UDP and
reach `9.9.9.9`. Set `route.final` to its tag and `route.auto_detect_interface`
to `true`. Remove direct routes and fallback members for LAN traffic.
The firewall sees packets entering the TUN, so the core config controls
where they exit. Keep client DNS as ordinary tunneled traffic with
`dns_mode: "disabled"`. If a config explicitly hijacks DNS, its client
resolvers must also use the VPN.

For a [WireGuard endpoint](../docs/configuration/endpoint/wireguard.md) tagged
`vpn`, use the provider's tunnel address, keys and peer IP and port. The peer's
`allowed_ips` must cover `0.0.0.0/0` for this example. The matching route is
`{"final":"vpn","auto_detect_interface":true}`. ICMP and other protocols depend
on the selected VPN. The firewall still blocks direct WAN forwarding for
packets the VPN cannot carry.

In singbox-launcher, use **Remote machine → Gateway mode (share to LAN)** and
set **LAN interfaces** to `br-lan`. In the TUN settings, use the name, address,
stack and strict-route value above. Review the generated JSON before applying,
especially the outbound and DNS rules. Apply it via the launcher or the
[daemon's authenticated apply route](lxd-daemon.md#10-admin-rest-reference).

## 4. Test with a wired client

Renew the Ethernet DHCP lease. Verify that the client has a LAN IPv4 address,
the OpenWrt LAN IP as its default gateway and `9.9.9.9` as its DNS resolver.
Inspect the route and firewall on the router.

```sh
ip -4 rule show
ip link show dev lxd-tun0
fw4 check
nft list chain inet fw4 forward_lan
nft list chain inet fw4 lxdlan_guard_forward
nft list chain inet fw4 lxdlan_guard_input
```

Look for a policy rule matching the LAN device and a forwarding rule to
`lxdlan_tun`. Leave the tunnel up for the following checks on the **wired
client**.

- `curl -4 --max-time 10 https://api.ipify.org` returns the VPN exit address.
- `nslookup openwrt.org 9.9.9.9` succeeds. The same query to `192.168.1.1`
  fails. This also tests a client that still has the old resolver configured.
- `curl -6 --max-time 10 'https://[2606:4700:4700::1111]/'` fails, even with
  IPv6 connectivity on the upstream WAN.
- SSH to the LAN address works. Record the router's own WAN path separately
  with `ip -4 route get 9.9.9.9` on the router.

Then stop `/etc/init.d/sing-box-lxd` with its `stop` command and retry DNS
and HTTPS from the client. Include an IPv4 literal such as
`curl -4 --max-time 10 https://1.1.1.1/` so the test cannot fail solely due
to DNS. Both cached and new client connections should stop passing internet
traffic while SSH stays reachable. Restart the service, bring the saved core
config up, and check that the VPN exit returns. Repeat after a router reboot.
On the test setup, also check loss of the VPN peer while its TUN remains
present. Client internet should stop in that case as well.

## 5. Restore the original LAN

On the router, stop and disable the VPN service so the core cannot recreate its
LAN policy route. Use the backup path printed by `--apply` in the restore
command. Renew the client's DHCP lease after the restore.

```sh
/etc/init.d/sing-box-lxd stop
/etc/init.d/sing-box-lxd disable
sh /tmp/lxd-lan-setup.sh --restore /root/lxd-lan-vpn-backup.REPLACE_ME
```

`--restore` also removes the nftables snippet. It restores the whole saved
firewall and DHCP files, including settings changed in them since the backup.
The full backup from step 1 can also recover the router through
`sysupgrade -r`. If you use that method, remove the added nftables snippet and
reboot after the restore.

For firmware upgrades, keep the daemon files as described in the
[daemon guide](lxd-daemon.md#83-openwrt--procd-routers). Include
`/etc/nftables.d/90-lxd-lan-vpn.nft` in `/etc/sysupgrade.conf` and use
`sysupgrade -l` to confirm that the snippet, `/etc/config/firewall` and
`/etc/config/dhcp` are in the upgrade backup. Reinstall the matching `kmod-tun`
if needed after upgrading and repeat the wired tests.
