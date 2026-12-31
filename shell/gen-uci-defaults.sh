#!/bin/sh
# 生成 files/etc/uci-defaults/99-custom (固件首次开机时执行一次)
# 环境变量: LAN_IP, LAN_GATEWAY, FLOAT_IP, ENABLE_DOCKER, ROUTER_MODE (bypass/main), ENABLE_ADGUARDHOME, ENABLE_TGCHECKIN, ENABLE_NIKKI
OUT="files/etc/uci-defaults/99-custom"
mkdir -p files/etc/uci-defaults

cat > "$OUT" << EOF
#!/bin/sh
# ---- 首次开机: 后台IP / 网关 / 主机名 / 时区 ----
uci set network.lan.proto='static'
uci set network.lan.ipaddr='${LAN_IP:-192.168.50.2}'
uci set network.lan.netmask='255.255.255.0'
uci set network.lan.gateway='${LAN_GATEWAY:-192.168.50.1}'
uci set network.lan.dns='223.5.5.5'
uci set network.lan.ip6assign='60'
uci set system.@system[0].hostname='ImmortalWrt'
uci set system.@system[0].timezone='CST-8'
uci set system.@system[0].zonename='Asia/Shanghai'
uci commit system
uci commit network

# ---- ttyd 监听所有地址 (防 br-lan 多 IP 时绑错导致终端空白) ----
uci delete ttyd.@ttyd[0].interface 2>/dev/null
uci commit ttyd 2>/dev/null || true
EOF

# ---- 旁路由模式: 关闭 LAN 口 DHCPv4 服务 (由主路由分配, 防冲突; dhcpv6/RA 保持开) ----
if [ "${ROUTER_MODE:-bypass}" = "bypass" ]; then
cat >> "$OUT" << 'EOF'

# ---- 旁路由模式: DHCPv4 服务关闭 (主路由负责分配; dhcpv6/RA 保持默认开) ----
uci set dhcp.lan.ignore='1'
uci set dhcp.lan.dhcpv4='disabled'
uci commit dhcp

# ---- 旁路由模式: IPv6 自动获取 (DHCPv6 客户端, 挂在 lan 上) ----
uci set network.lan6='interface'
uci set network.lan6.proto='dhcpv6'
uci set network.lan6.device='@lan'
uci set network.lan6.reqaddress='try'
uci set network.lan6.reqprefix='auto'
uci set network.lan6.norelease='1'
uci commit network
EOF
fi

# ---- 防火墙预置 (与 50.2 现行一致) ----
# FullCone NAT 开 / NAT6 关 / 流量卸载无 / 丢弃无效包关 (后三项为默认关, 不写即是关;
# 旁路由路径不对称, 丢弃无效包开了会误杀断流, 切勿打开)
cat >> "$OUT" << 'EOF'

# ---- 防火墙: FullCone + 默认拒绝入站/转发 ----
uci set firewall.@defaults[0].input='REJECT'
uci set firewall.@defaults[0].output='ACCEPT'
uci set firewall.@defaults[0].forward='REJECT'
uci set firewall.@defaults[0].fullcone='1'
uci set firewall.@defaults[0].synflood_protect='1'
uci commit firewall
EOF

if [ "$ENABLE_DOCKER" = "true" ]; then
cat >> "$OUT" << 'EOF'

# ---- Docker 防火墙 ----
# 注意: zone 必须用 network='docker' (指向 network.docker 接口); 写 device='docker0'
# 会让 ImmortalWrt 25.12 的 fw4 渲染报错, 整个防火墙起不来 (50.2 实测)。
# network.docker 接口由 dockerd 首次启动时自动创建, zone 先建好不影响。
if ! uci show firewall | grep -q "name='docker'"; then
  uci add firewall zone > /dev/null
  uci set firewall.@zone[-1].name='docker'
  uci set firewall.@zone[-1].network='docker'
  uci set firewall.@zone[-1].input='ACCEPT'
  uci set firewall.@zone[-1].output='ACCEPT'
  uci set firewall.@zone[-1].forward='ACCEPT'
  uci add firewall forwarding > /dev/null
  uci set firewall.@forwarding[-1].src='lan'
  uci set firewall.@forwarding[-1].dest='docker'
  uci commit firewall
fi
EOF
fi

# ---- 浮动 IP (floatip): 旁路由对外服务地址, 与 50.2 现行一致 ----
if [ -n "$FLOAT_IP" ]; then
cat >> "$OUT" << EOF

# ---- 浮动 IP (floatip): ${FLOAT_IP} ----
uci set floatip.main='floatip'
uci set floatip.main.enabled='1'
uci set floatip.main.role='main'
uci set floatip.main.set_ip='${FLOAT_IP}'
uci commit floatip
/etc/init.d/floatip enable 2>/dev/null || true
EOF
fi

# ---- AdGuardHome 53 端口自动配置 (按路由模式) ----
# rufengsuixing 的 init 脚本 (do_redirect) 会在服务启动时自动处理
# dnsmasq 端口冲突和 iptables 重定向规则，这里只需设好 UCI 模式
if [ "$ENABLE_ADGUARDHOME" = "true" ]; then
if [ "${ROUTER_MODE:-bypass}" = "bypass" ]; then
# 旁路由: AdGuardHome 重定向53端口模式，劫持全网 DNS (含写死 8.8.8.8 的设备)
cat >> "$OUT" << 'EOF'

# ---- AdGuardHome (旁路由模式): 重定向53端口 ----
uci set AdGuardHome.@AdGuardHome[0].enabled='1'
uci set AdGuardHome.@AdGuardHome[0].redirect='redirect'
uci set AdGuardHome.@AdGuardHome[0].httpport='3000'
uci commit AdGuardHome
# dnsmasq DNS 让到 5335 端口 (53 给 AdGuardHome, 本地解析走 5335)
uci set dhcp.@dnsmasq[0].port='5335'
uci commit dhcp
# AdGuardHome 上游指向 OpenClash DNS (127.0.0.1:7874), 否则 DNS 绕过 Clash
# 等待 AdGuardHome 生成配置文件后修改 (首次启动时)
(
for _i in $(seq 1 30); do
  [ -f /etc/AdGuardHome.yaml ] && break
  sleep 10
done
[ -f /etc/AdGuardHome.yaml ] || exit 0
# 备份原配置
cp /etc/AdGuardHome.yaml /etc/AdGuardHome.yaml.bak 2>/dev/null
# 用 python3 修改 upstream_dns (如无 python3 则跳过, 需手动在 UI 里改)
python3 << 'PYEOF' 2>/dev/null || exit 0
import re
p = '/etc/AdGuardHome.yaml'
s = open(p).read()
# 替换 upstream_dns 段为 7874 + 公网 DoH
new_upstream = """  upstream_dns:
    - 127.0.0.1:7874
    - https://223.5.5.5/dns-query
    - https://doh.pub/dns-query"""
s = re.sub(r'  upstream_dns:.*?(?=\n  [a-z_]+:)', new_upstream + '\n', s, flags=re.DOTALL)
open(p, 'w').write(s)
PYEOF
# 重启 AdGuardHome 生效
/etc/init.d/AdGuardHome restart 2>/dev/null || true
) &
EOF
else
# 主路由: AdGuardHome 直接占用53替换 dnsmasq，dnsmasq 仅保留 DHCP
cat >> "$OUT" << 'EOF'

# ---- AdGuardHome (主路由模式): 53端口替换 dnsmasq ----
uci set AdGuardHome.@AdGuardHome[0].enabled='1'
uci set AdGuardHome.@AdGuardHome[0].redirect='exchange'
uci set AdGuardHome.@AdGuardHome[0].httpport='3000'
uci commit AdGuardHome
# dnsmasq DNS 让到 5335 端口 (53 给 AdGuardHome, 本地解析走 5335)
uci set dhcp.@dnsmasq[0].port='5335'
uci commit dhcp
# AdGuardHome 上游指向 OpenClash DNS (127.0.0.1:7874), 否则 DNS 绕过 Clash
# 等待 AdGuardHome 生成配置文件后修改 (首次启动时)
(
for _i in $(seq 1 30); do
  [ -f /etc/AdGuardHome.yaml ] && break
  sleep 10
done
[ -f /etc/AdGuardHome.yaml ] || exit 0
cp /etc/AdGuardHome.yaml /etc/AdGuardHome.yaml.bak 2>/dev/null
python3 << 'PYEOF' 2>/dev/null || exit 0
import re
p = '/etc/AdGuardHome.yaml'
s = open(p).read()
new_upstream = """  upstream_dns:
    - 127.0.0.1:7874
    - https://223.5.5.5/dns-query
    - https://doh.pub/dns-query"""
s = re.sub(r'  upstream_dns:.*?(?=\n  [a-z_]+:)', new_upstream + '\n', s, flags=re.DOTALL)
open(p, 'w').write(s)
PYEOF
/etc/init.d/AdGuardHome restart 2>/dev/null || true
) &
EOF
fi
fi

# ---- dnsmasq: router.local 指向网关 (修 192.168.0.1 残留) ----
# 注意: dnsmasq 自带的 "DNS 重定向" 保持关闭, DNS 劫持只由 AdGuardHome 做;
# AdGuardHome 上游自动设为 127.0.0.1:7874 (OpenClash DNS 的 listen 端口, 见你的
# Clash YAML 里 dns.listen 字段, 本例为 7874; redir-host 模式下返回真实 IP,
# AGH 可放心开缓存), 链路: 客户端→AdGuardHome(53)→OpenClash DNS(7874)→上游。
# 另加 127.0.0.1:5335 做本地解析 (router.local 等走 dnsmasq)。
cat >> "$OUT" << EOF
uci delete dhcp.@dnsmasq[0].address 2>/dev/null
uci add_list dhcp.@dnsmasq[0].address='/router.local/router.lan/${LAN_GATEWAY:-192.168.50.1}'
uci commit dhcp
EOF

# dnsmasq 本地解析上游指 OpenClash DNS, 缓存关 (AdGuardHome/OpenClash 已做缓存)
if [ "$ENABLE_OPENCLASH" = "true" ]; then
cat >> "$OUT" << 'EOF'
uci set dhcp.@dnsmasq[0].noresolv='1'
uci delete dhcp.@dnsmasq[0].server 2>/dev/null
uci add_list dhcp.@dnsmasq[0].server='127.0.0.1#7874'
uci set dhcp.@dnsmasq[0].cachesize='0'
uci set dhcp.@dnsmasq[0].min_cache_ttl='3600'
uci set dhcp.@dnsmasq[0].use_stale_cache='3600'
uci set dhcp.@dnsmasq[0].filter_aaaa='0'
uci commit dhcp
EOF
fi

# ---- Nikki 旁路由模式预置 (不启用, 备用) ----
# 如安装了 luci-app-nikki, 按旁路由优化配置但保持关闭 (OpenClash 为主用)
# 关键: Nikki 自身 IPv6 关闭 / TUN 关闭 / DNS 劫持关闭 (AdGuardHome 接管 DNS)
if [ "$ENABLE_NIKKI" = "true" ]; then
cat >> "$OUT" << 'EOF'

# ---- Nikki (旁路由模式, 默认不启用) ----
uci set nikki.config.enabled='0'
uci set nikki.mixin.ipv6='0'
uci set nikki.mixin.tun_enabled='0'
uci set nikki.mixin.dns_ipv6='0'
uci set nikki.mixin.dns_listen='0.0.0.0:1053'
uci set nikki.mixin.dns_mode='redir-host'
uci set nikki.proxy.udp_mode='redirect'
uci set nikki.proxy.ipv4_dns_hijack='0'
uci set nikki.proxy.ipv6_dns_hijack='0'
uci commit nikki
EOF
fi

if [ "$ENABLE_TGCHECKIN" = "true" ]; then
cat >> "$OUT" << 'EOF'

# ---- TG 打卡定时任务 (每天 8:30 北京时间; 脚本已预置在 /root/tg-checkin/, 权限正确) ----
grep -q 'tg-checkin/run.sh' /etc/crontabs/root 2>/dev/null || \
  echo '30 8 * * * /root/tg-checkin/run.sh' >> /etc/crontabs/root
/etc/init.d/cron restart > /dev/null 2>&1 || true
EOF
fi

echo 'exit 0' >> "$OUT"
chmod +x "$OUT"
echo "已生成 $OUT (Docker: $ENABLE_DOCKER, 路由模式: ${ROUTER_MODE:-bypass}, AdGuardHome: $ENABLE_ADGUARDHOME)"
