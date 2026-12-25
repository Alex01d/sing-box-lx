#!/bin/sh
set -eu
umask 077

tun_device=lxd-tun0
tun_ip=172.19.0.1
client_dns=9.9.9.9
guard=/etc/nftables.d/90-lxd-lan-vpn.nft

usage() {
    cat <<'EOF'
Usage: lxd-openwrt-lan-setup.sh [--check | --apply | --restore BACKUP_DIR]
  --check    Check a stock OpenWrt 25.12 LAN and print the plan (default).
  --apply    Back up firewall and DHCP, then require the VPN for LAN internet.
  --restore  Restore those two files after stopping the LAN VPN core.
Install and pair sing-box lxd separately. Apply its VPN-only config after --apply.
EOF
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

mode=${1:---check}
case "$mode:$#" in
    --help:1|-h:1) usage; exit 0 ;;
    --check:0|--check:1|--apply:1|--restore:2) ;;
    *) usage >&2; exit 2 ;;
esac

[ "$(id -u)" = 0 ] || die 'Run as root on the router.'
[ -r /etc/openwrt_release ] || die 'OpenWrt is required.'
. /etc/openwrt_release
[ "${DISTRIB_ID:-}" = OpenWrt ] || die 'Stock OpenWrt is required.'
case "${DISTRIB_RELEASE:-}" in
    25.12.*) ;;
    *) die 'This recipe targets the OpenWrt 25.12 stable series.' ;;
esac

for cmd in uci fw4 nft ip flock; do
    command -v "$cmd" >/dev/null || die "Missing command: $cmd."
done

if [ "$mode" != --check ]; then
    exec 9>/var/lock/lxd-lan-vpn.lock
    flock -n 9 || die 'Another LAN VPN setup or restore is running.'
fi

for config in firewall dhcp; do
    changes=$(uci changes "$config")
    [ -z "$changes" ] || die "Save or discard pending UCI changes to $config first."
done

if ip link show dev "$tun_device" >/dev/null 2>&1; then
    die "Stop the core using $tun_device before changing the router configuration."
fi

reload_dhcp() {
    /etc/init.d/dnsmasq restart || return 1
    if [ -x /etc/init.d/odhcpd ]; then
        /etc/init.d/odhcpd restart || return 1
    fi
}

restore_configs() {
    # Discard partial staging before putting the saved persistent files back.
    uci -q revert firewall || :
    uci -q revert dhcp || :
    cp -p "$backup/firewall" /etc/config/firewall || return 1
    cp -p "$backup/dhcp" /etc/config/dhcp || return 1
    rm -f "$guard" || return 1
    fw4 check || return 1
    fw4 reload || fw4 start || return 1
    reload_dhcp
}

if [ "$mode" = --restore ]; then
    backup=$2
    [ -f "$backup/firewall" ] && [ -f "$backup/dhcp" ] ||
        die 'The backup directory must contain the saved firewall and dhcp files.'
    restore_configs || die "Restore failed. The saved files are in $backup."
    printf 'Restored firewall and DHCP from %s. Renew the LAN DHCP leases.\n' "$backup"
    exit 0
fi

[ "$(uci -q get network.lan.proto)" = static ] || die 'Expected a static network.lan.'
lan_device=$(uci -q get network.lan.device) || die 'network.lan.device is missing.'
case "$lan_device" in
    ''|*[!a-zA-Z0-9_.-]*) die 'Unsupported LAN device name.' ;;
esac
ip link show dev "$lan_device" >/dev/null || die "LAN device $lan_device is down."
[ "$(fw4 device "$lan_device")" = lan ] || die "$lan_device must belong to the firewall zone lan."
[ "$(uci -q get dhcp.lan.interface)" = lan ] || die 'Expected a dhcp.lan section for network lan.'
[ "$(uci -q get dhcp.lan.ignore || :)" != 1 ] || die 'Enable LAN DHCP before applying this recipe.'
[ "$(uci -q get dhcp.lan.dhcpv4 || :)" != disabled ] || die 'Enable LAN DHCPv4 first.'
[ -x /etc/init.d/dnsmasq ] || die 'The LAN DHCP server must be dnsmasq.'
[ -c /dev/net/tun ] || die 'Install kmod-tun with apk and check /dev/net/tun.'
[ ! -e "$guard" ] && [ ! -L "$guard" ] || die "Already configured or conflicting file: $guard."

for option in dhcp_option dhcp_option_force; do
    values=$(uci -q get "dhcp.lan.$option" || :)
    case " $values " in
        *" 3,"*|*" 6,"*|*" option:router,"*|*" option:dns-server,"*)
            die "Remove the existing LAN gateway or DNS override in dhcp.lan.$option first."
            ;;
    esac
done

firewall_config=$(uci show firewall)
if printf '%s\n' "$firewall_config" |
    grep -Eq "^firewall\.lxdlan_(tun|forward|tcp)=|^firewall\..*\.name='lxdlan_tun'$"; then
    die 'Conflicting firewall section or zone named lxdlan_tun, lxdlan_forward or lxdlan_tcp.'
fi
fw4 check

printf 'LAN device: %s\nTUN: %s (%s/30)\nClient DNS: %s\n' \
    "$lan_device" "$tun_device" "$tun_ip" "$client_dns"
printf 'Plan: allow routed LAN IPv4 through the TUN, block other forwarding and router DNS.\n'
[ "$mode" = --apply ] || exit 0

backup=$(mktemp -d /root/lxd-lan-vpn-backup.XXXXXX)
cp -p /etc/config/firewall /etc/config/dhcp "$backup/"
printf 'Saved firewall and DHCP to %s\n' "$backup"

rollback_on_error() {
    status=$?
    trap - EXIT
    if [ "$status" -ne 0 ]; then
        printf 'Apply failed. Restoring firewall and DHCP from %s.\n' "$backup" >&2
        restore_configs || printf 'Automatic restore failed. Use --restore %s.\n' "$backup" >&2
    fi
    exit "$status"
}
trap rollback_on_error EXIT
trap 'exit 1' HUP INT TERM

# Close the stock LAN forwarding path as well as guarding all routed egress.
forwardings=$(printf '%s\n' "$firewall_config" | sed -n 's/^\(firewall\.[^.=]*\)=forwarding$/\1/p')
for section in $forwardings; do
    if [ "$(uci -q get "$section.src" || :)" = lan ]; then
        uci set "$section.enabled=0"
    fi
done
uci set 'firewall.@defaults[0].flow_offloading=0'
uci set 'firewall.@defaults[0].flow_offloading_hw=0'
uci set firewall.lxdlan_tun=zone
uci set firewall.lxdlan_tun.name=lxdlan_tun
uci add_list "firewall.lxdlan_tun.device=$tun_device"
uci set firewall.lxdlan_tun.input=REJECT
uci set firewall.lxdlan_tun.output=ACCEPT
uci set firewall.lxdlan_tun.forward=REJECT
uci set firewall.lxdlan_forward=forwarding
uci set firewall.lxdlan_forward.src=lan
uci set firewall.lxdlan_forward.dest=lxdlan_tun
uci set firewall.lxdlan_forward.family=ipv4
# The system stack reinjects TCP into a local listener on the TUN address.
uci set firewall.lxdlan_tcp=rule
uci set firewall.lxdlan_tcp.name=Allow-lxdlan-systemstack-TCP
uci set firewall.lxdlan_tcp.src=lxdlan_tun
uci set "firewall.lxdlan_tcp.dest_ip=$tun_ip"
uci set firewall.lxdlan_tcp.proto=tcp
uci set firewall.lxdlan_tcp.target=ACCEPT

# Earlier hooks also cover established flows and permissive zone rules.
cat > "$guard" <<EOF
chain lxdlan_guard_forward {
    type filter hook forward priority -1; policy accept;
    iifname "$lan_device" meta nfproto ipv6 counter drop
    iifname "$lan_device" oifname != "$tun_device" counter drop
}

chain lxdlan_guard_input {
    type filter hook input priority -1; policy accept;
    iifname "$lan_device" meta l4proto { tcp, udp } th dport { 53, 853 } counter drop
}
EOF

fw4 check
uci commit firewall
fw4 reload
nft list chain inet fw4 lxdlan_guard_forward | grep -Fq "oifname != \"$tun_device\"" ||
    die 'The LAN forwarding guard did not load.'
nft list chain inet fw4 lxdlan_guard_input | grep -Fq 'th dport { 53, 853 }' ||
    die 'The LAN DNS guard did not load.'
nft list chain inet fw4 forward_lan | grep -Fq 'jump accept_to_lxdlan_tun' ||
    die 'The LAN-to-TUN forwarding rule did not load.'

uci add_list "dhcp.lan.dhcp_option=6,$client_dns"
uci set dhcp.lan.ra=disabled
uci set dhcp.lan.dhcpv6=disabled
uci set dhcp.lan.ndp=disabled
uci commit dhcp
reload_dhcp
trap - EXIT HUP INT TERM

printf 'LAN VPN policy is active. Apply the VPN-only core config and renew LAN leases.\n'
printf 'To undo after stopping the core: sh %s --restore %s\n' "$0" "$backup"
