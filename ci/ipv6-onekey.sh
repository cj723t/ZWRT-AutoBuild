#!/bin/sh
# ipv6-onekey —— 一键 IPv6 上网（适配 USB 手机共享 RNDIS / 以太网 DHCP / PPPoE）
# 用法:  ipv6-onekey            自动判断（有 PD 走服务端，否则走中继）
#        ipv6-onekey auto       同上
#        ipv6-onekey relay      强制中继模式（手机 USB 共享最常见）
#        ipv6-onekey nat6       强制 NAT66（上游只给 /64 且中继不通时兜底）
#        ipv6-onekey off        撤销本工具的设置
#        ipv6-onekey status     查看现状
# 开机自启由 /etc/init.d/ipv6-onekey 控制，/etc/config/ipv6onekey 里 enabled=0 可关掉

set -u
CFG=/etc/config/ipv6onekey

log() { echo "[ipv6-onekey] $*"; }

wan_dev() {
	local d
	d=$(ubus call network.interface.wan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)
	[ -n "${d:-}" ] && { echo "$d"; return; }
	d=$(ip -6 route show default 2>/dev/null | awk '/^default/{print $5; exit}')
	[ -n "${d:-}" ] && { echo "$d"; return; }
	d=$(ip -4 route show default 2>/dev/null | awk '/^default/{print $5; exit}')
	[ -n "${d:-}" ] && { echo "$d"; return; }
	for c in usb0 usb1 wwan0 eth1 wan; do
		[ -d "/sys/class/net/$c" ] && { echo "$c"; return; }
	done
	echo ""
}

sysctl_apply() {
	local d="$1"
	mkdir -p /etc/sysctl.d
	{
		echo "net.ipv6.conf.all.forwarding=1"
		echo "net.ipv6.conf.all.accept_ra=2"
		echo "net.ipv6.conf.default.accept_ra=2"
		echo "net.ipv6.conf.${d}.accept_ra=2"
		echo "net.ipv6.conf.${d}.autoconf=1"
		echo "net.ipv6.conf.${d}.accept_ra_defrtr=1"
		echo "net.ipv6.conf.${d}.accept_ra_pinfo=1"
		echo "net.ipv6.conf.${d}.accept_ra_rtr_pref=1"
		echo "net.ipv6.conf.${d}.disable_ipv6=0"
		echo "net.ipv6.conf.br-lan.accept_ra=0"
	} > /etc/sysctl.d/99-ipv6-onekey.conf
	sysctl -p /etc/sysctl.d/99-ipv6-onekey.conf >/dev/null 2>&1
	log "内核参数已写入 /etc/sysctl.d/99-ipv6-onekey.conf (上行 $d)"
}

ensure_wan6() {
	local d="$1"
	if uci -q get network.wan6 >/dev/null 2>&1; then
		uci -q get network.wan6.device >/dev/null 2>&1 || uci set network.wan6.device="$d"
		return
	fi
	uci set network.wan6=interface
	uci set network.wan6.proto='dhcpv6'
	uci set network.wan6.device="$d"
	uci set network.wan6.reqaddress='try'
	uci set network.wan6.reqprefix='auto'
	log "已补建 wan6 (dhcpv6 @ $d)"
}

zone_add_wan6() {
	local z
	for z in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\(@zone\[[0-9]*\]\)\.name='wan'$/\1/p"); do
		uci -q del_list firewall.$z.network='wan6' 2>/dev/null
		uci add_list firewall.$z.network='wan6'
		uci set firewall.$z.masq6='0'
		log "防火墙 zone $z 已纳管 wan6"
	done
}

save_mode() { uci set ipv6onekey.@main[0].mode="$1" 2>/dev/null || true; }

mode_relay() {
	uci set dhcp.lan.dhcpv6='relay'
	uci set dhcp.lan.ra='relay'
	uci set dhcp.lan.ndp='relay'
	uci -q delete dhcp.lan.ra_management 2>/dev/null
	uci set dhcp.lan.ra_default='1'
	uci set dhcp.wan=dhcp
	uci set dhcp.wan.interface='wan'
	uci set dhcp.wan.master='1'
	uci set dhcp.wan.ignore='1'
	uci set dhcp.wan.ra='relay'
	uci set dhcp.wan.dhcpv6='relay'
	uci set dhcp.wan.ndp='relay'
	log "模式: 中继(relay) —— LAN 直接沿用上游 /64"
	save_mode relay
}

mode_server() {
	uci set dhcp.lan.dhcpv6='server'
	uci set dhcp.lan.ra='server'
	uci set dhcp.lan.ndp='disabled'
	uci set dhcp.lan.ra_default='1'
	uci -q delete dhcp.wan.master 2>/dev/null
	log "模式: 服务端(server) —— 用拿到的 PD 前缀下发"
	save_mode server
}

mode_nat6() {
	uci set dhcp.lan.dhcpv6='server'
	uci set dhcp.lan.ra='server'
	uci set dhcp.lan.ndp='disabled'
	uci set dhcp.lan.ra_default='1'
	local z
	for z in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\(@zone\[[0-9]*\]\)\.name='wan'$/\1/p"); do
		uci set firewall.$z.masq6='1'
	done
	log "模式: NAT66 —— 上游只给 /64 且中继不通时兜底"
	save_mode nat6
}

ensure_cfg() {
	uci -q get ipv6onekey.@main[0] >/dev/null 2>&1 && return
	uci set ipv6onekey=ipv6onekey
	uci set ipv6onekey.main=main
	uci set ipv6onekey.main.enabled='1'
	uci set ipv6onekey.main.mode='auto'
}

commit_all() {
	uci commit network 2>/dev/null || true
	uci commit dhcp 2>/dev/null || true
	uci commit firewall 2>/dev/null || true
	uci commit ipv6onekey 2>/dev/null || true
}

reload_all() {
	/etc/init.d/network reload >/dev/null 2>&1
	/etc/init.d/firewall reload >/dev/null 2>&1
	/etc/init.d/odhcpd restart >/dev/null 2>&1
}

do_status() {
	local d
	d=$(wan_dev)
	echo "上行接口 : ${d:-未识别}"
	[ -n "${d:-}" ] && ip -6 addr show dev "$d" 2>/dev/null | sed -n 's/^ *inet6 /  addr: /p'
	echo "默认路由 : $(ip -6 route show default 2>/dev/null | head -1)"
	echo "wan6 前缀: $(ifstatus wan6 2>/dev/null | jsonfilter -e '@["ipv6-prefix"][0].address' 2>/dev/null)"
	echo "当前模式 : $(uci -q get ipv6onekey.@main[0].mode || echo 未设置)"
	echo "dhcp.lan : ra=$(uci -q get dhcp.lan.ra) dhcpv6=$(uci -q get dhcp.lan.dhcpv6) ndp=$(uci -q get dhcp.lan.ndp)"
}

do_off() {
	uci set dhcp.lan.dhcpv6='server'
	uci set dhcp.lan.ra='server'
	uci set dhcp.lan.ndp='disabled'
	uci -q delete dhcp.wan.master 2>/dev/null
	local z
	for z in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\(@zone\[[0-9]*\]\)\.name='wan'$/\1/p"); do
		uci set firewall.$z.masq6='0'
	done
	save_mode off
	commit_all
	reload_all
	log "已撤销 IPv6 一键设置"
}

do_auto() {
	local d pd
	d=$(wan_dev)
	if [ -z "$d" ]; then
		log "错误: 找不到上行接口，请确认 USB 共享/网线已就绪"
		return 1
	fi
	sysctl_apply "$d"
	ensure_wan6 "$d"
	zone_add_wan6
	commit_all
	/etc/init.d/network reload >/dev/null 2>&1
	sleep 4
	pd=$(ifstatus wan6 2>/dev/null | jsonfilter -e '@["ipv6-prefix"][0].address' 2>/dev/null)
	if [ -n "${pd:-}" ]; then
		mode_server
	else
		mode_relay
	fi
	commit_all
	reload_all
	sleep 2
	log "完成。当前状态："
	do_status
}

ensure_cfg
case "${1:-auto}" in
	auto)   do_auto ;;
	relay)  d=$(wan_dev); [ -n "$d" ] && sysctl_apply "$d"; ensure_wan6 "$(wan_dev)"; zone_add_wan6; mode_relay; commit_all; reload_all ;;
	nat6)   d=$(wan_dev); [ -n "$d" ] && sysctl_apply "$d"; ensure_wan6 "$(wan_dev)"; zone_add_wan6; mode_nat6; commit_all; reload_all ;;
	off)    do_off ;;
	status) do_status ;;
	*)      echo "用法: ipv6-onekey [auto|relay|nat6|off|status]"; exit 1 ;;
esac
exit 0
