#!/bin/sh
# 99-custom.sh 就是immortalwrt固件首次启动时运行的脚本 位于固件内的/etc/uci-defaults/99-custom.sh
# Log file for debugging
LOGFILE="/etc/config/uci-defaults-log.txt"
echo "Starting 99-custom.sh at $(date)" >>$LOGFILE
# 设置默认防火墙规则，方便单网口虚拟机首次访问 WebUI 
# 因为本项目中 单网口模式是dhcp模式 直接就能上网并且访问web界面 避免新手每次都要修改/etc/config/network中的静态ip
# 当你刷机运行后 都调整好了 你完全可以在web页面自行关闭 wan口防火墙的入站数据
# 具体操作方法：网络——防火墙 在wan的入站数据 下拉选项里选择 拒绝 保存并应用即可。
uci set firewall.@zone[1].input='ACCEPT'

# 设置主机名映射，解决安卓原生 TV 无法联网的问题
uci add dhcp domain
uci set "dhcp.@domain[-1].name=time.android.com"
uci set "dhcp.@domain[-1].ip=203.107.6.88"

# 检查配置文件pppoe-settings是否存在 该文件由build.sh动态生成
SETTINGS_FILE="/etc/config/pppoe-settings"
if [ ! -f "$SETTINGS_FILE" ]; then
    echo "PPPoE settings file not found. Skipping." >>$LOGFILE
else
    # 读取pppoe信息($enable_pppoe、$pppoe_account、$pppoe_password)
    . "$SETTINGS_FILE"
fi

# 1. 先获取所有物理接口列表
ifnames=""
for iface in /sys/class/net/*; do
    iface_name=$(basename "$iface")
    if [ -e "$iface/device" ] && echo "$iface_name" | grep -Eq '^eth|^en'; then
        ifnames="$ifnames $iface_name"
    fi
done
ifnames=$(echo "$ifnames" | awk '{$1=$1};1')

count=$(echo "$ifnames" | wc -w)
echo "Detected physical interfaces: $ifnames" >>$LOGFILE
echo "Interface count: $count" >>$LOGFILE

# 2. 根据板子型号映射WAN和LAN接口
board_name=$(cat /tmp/sysinfo/board_name 2>/dev/null || echo "unknown")
echo "Board detected: $board_name" >>$LOGFILE

wan_ifname=""
lan_ifnames=""
# 此处特殊处理个别开发板网口顺序问题
case "$board_name" in
    "radxa,e20c"|"friendlyarm,nanopi-r5c")
        wan_ifname="eth1"
        lan_ifnames="eth0"
        echo "Using $board_name mapping: WAN=$wan_ifname LAN=$lan_ifnames" >>"$LOGFILE"
        ;;
    *)
        # 默认第一个接口为WAN，其余为LAN
        wan_ifname=$(echo "$ifnames" | awk '{print $1}')
        lan_ifnames=$(echo "$ifnames" | cut -d ' ' -f2-)
        echo "Using default mapping: WAN=$wan_ifname LAN=$lan_ifnames" >>"$LOGFILE"
        ;;
esac

# 3. 配置网络
if [ "$count" -eq 1 ]; then
    # 单网口设备，DHCP模式
    uci set network.lan.proto='dhcp'
    uci delete network.lan.ipaddr
    uci delete network.lan.netmask
    uci delete network.lan.gateway
    uci delete network.lan.dns
    uci commit network
elif [ "$count" -eq 4 ] && [ "$ifnames" = "eth0 eth1 eth2 eth3" ]; then
    # long1 四网口主路由布局（按截图）：
    # lan=br-lan(eth0) 10.0.0.1/24，wan=eth1 PPPoE，
    # lan1=eth2 10.0.2.1/24，lan2=eth3 10.0.3.1/24。
    # wan 的 IPv6 使用 auto，自动生成 wan_6 DHCPv6 客户端并接收 PD。
    echo "Using long1 four-port layout: lan=eth0 wan=eth1 lan1=eth2 lan2=eth3" >>$LOGFILE

    # br-lan 只包含 eth0
    section=$(uci show network | awk -F '[.=]' '/\.@?device\[\d+\]\.name=.br-lan.$/ {print $2; exit}')
    if [ -z "$section" ]; then
        section=$(uci add network device)
        uci set "network.$section.name=br-lan"
        uci set "network.$section.type=bridge"
    fi
    uci -q delete "network.$section.ports"
    uci add_list "network.$section.ports=eth0"

    # lan / lan1 / lan2：三个独立的静态 LAN 网段，各分一个 /64
    uci set network.lan=interface
    uci set network.lan.device='br-lan'
    uci set network.lan.proto='static'
    uci -q delete network.lan.ipaddr
    uci add_list network.lan.ipaddr='10.0.0.1/24'
    uci -q delete network.lan.netmask
    uci -q delete network.lan.gateway
    uci -q delete network.lan.dns
    uci set network.lan.ip6assign='64'
    uci set network.lan.ip6hint='0'

    uci set network.lan1=interface
    uci set network.lan1.device='eth2'
    uci set network.lan1.proto='static'
    uci -q delete network.lan1.ipaddr
    uci add_list network.lan1.ipaddr='10.0.2.1/24'
    uci set network.lan1.ip6assign='64'
    uci set network.lan1.ip6hint='1'
    uci set network.lan1.auto='1'

    uci set network.lan2=interface
    uci set network.lan2.device='eth3'
    uci set network.lan2.proto='static'
    uci -q delete network.lan2.ipaddr
    uci add_list network.lan2.ipaddr='10.0.3.1/24'
    uci set network.lan2.ip6assign='64'
    uci set network.lan2.ip6hint='2'
    uci set network.lan2.auto='1'

    # wan=eth1 固定为 PPPoE。构建时填写了账号则写入；
    # 未填写时保留升级前已有的 PPPoE 账号密码，不改成 DHCP。
    uci set network.wan=interface
    uci set network.wan.device='eth1'
    uci set network.wan.proto='pppoe'
    uci set network.wan.auto='1'
    uci set network.wan.ipv6='auto'
    uci set network.wan.peerdns='1'
    uci -q delete network.wan6
    if [ "$enable_pppoe" = "yes" ] && [ -n "$pppoe_account" ] && [ -n "$pppoe_password" ]; then
        echo "PPPoE credentials supplied at build time, updating eth1 WAN..." >>$LOGFILE
        uci set network.wan.username="$pppoe_account"
        uci set network.wan.password="$pppoe_password"
    else
        echo "No PPPoE credentials supplied at build time; keeping existing WAN credentials if any." >>$LOGFILE
    fi
    uci commit network

    # 三个 LAN 都提供 DHCPv4、DHCPv6 和 RA
    for dhcp_if in lan lan1 lan2; do
        uci set "dhcp.$dhcp_if=dhcp"
        uci set "dhcp.$dhcp_if.interface=$dhcp_if"
        uci set "dhcp.$dhcp_if.start=100"
        uci set "dhcp.$dhcp_if.limit=150"
        uci set "dhcp.$dhcp_if.leasetime=12h"
        uci set "dhcp.$dhcp_if.dhcpv4=server"
        uci set "dhcp.$dhcp_if.dhcpv6=server"
        uci set "dhcp.$dhcp_if.ra=server"
        uci set "dhcp.$dhcp_if.ra_management=1"
        uci -q delete "dhcp.$dhcp_if.ignore"
    done
    uci commit dhcp

    # lan/lan1/lan2 同属 lan 防火墙区域；wan/wan_6 同属 wan 区域。
    # 这是主路由布局，覆盖脚本开头为单网口模式放开的 WAN 入站。
    lan_zone=$(uci show firewall | awk -F '[.=]' '/\.@zone\[\d+\]\.name=.lan.$/ {print $2; exit}')
    wan_zone=$(uci show firewall | awk -F '[.=]' '/\.@zone\[\d+\]\.name=.wan.$/ {print $2; exit}')
    if [ -n "$lan_zone" ]; then
        uci set "firewall.$lan_zone.input=ACCEPT"
        uci set "firewall.$lan_zone.output=ACCEPT"
        uci set "firewall.$lan_zone.forward=ACCEPT"
        uci -q delete "firewall.$lan_zone.network"
        uci add_list "firewall.$lan_zone.network=lan"
        uci add_list "firewall.$lan_zone.network=lan1"
        uci add_list "firewall.$lan_zone.network=lan2"
    fi
    if [ -n "$wan_zone" ]; then
        uci set "firewall.$wan_zone.input=REJECT"
        uci set "firewall.$wan_zone.output=ACCEPT"
        uci set "firewall.$wan_zone.forward=REJECT"
        uci set "firewall.$wan_zone.masq=1"
        uci set "firewall.$wan_zone.mtu_fix=1"
        uci -q delete "firewall.$wan_zone.network"
        uci add_list "firewall.$wan_zone.network=wan"
        uci add_list "firewall.$wan_zone.network=wan_6"
    fi
    if ! uci show firewall | grep -Eq "\.src='lan'$"; then
        forwarding=$(uci add firewall forwarding)
        uci set "firewall.$forwarding.src=lan"
        uci set "firewall.$forwarding.dest=wan"
    fi
    uci commit firewall
elif [ "$count" -gt 1 ]; then
    # 多网口设备配置
    # 配置WAN
    uci set network.wan=interface
    uci set network.wan.device="$wan_ifname"
    uci set network.wan.proto='dhcp'

    # 配置WAN6
    uci set network.wan6=interface
    uci set network.wan6.device="$wan_ifname"
    uci set network.wan6.proto='dhcpv6'

    # 查找 br-lan 设备 section
    section=$(uci show network | awk -F '[.=]' '/\.@?device\[\d+\]\.name=.br-lan.$/ {print $2; exit}')
    if [ -z "$section" ]; then
        echo "error：cannot find device 'br-lan'." >>$LOGFILE
    else
        # 删除原有ports
        uci -q delete "network.$section.ports"
        # 添加LAN接口端口
        for port in $lan_ifnames; do
            uci add_list "network.$section.ports"="$port"
        done
        echo "Updated br-lan ports: $lan_ifnames" >>$LOGFILE
    fi

    # LAN口设置静态IP
    uci set network.lan.proto='static'
    # 多网口设备 支持修改为别的管理后台地址 在Github Action 的UI上自行输入即可 
    uci set network.lan.netmask='255.255.255.0'
    # 设置路由器管理后台地址
    IP_VALUE_FILE="/etc/config/custom_router_ip.txt"
    if [ -f "$IP_VALUE_FILE" ]; then
        CUSTOM_IP=$(cat "$IP_VALUE_FILE")
        # 用户在UI上设置的路由器后台管理地址
        uci set network.lan.ipaddr=$CUSTOM_IP
        echo "custom router ip is $CUSTOM_IP" >> $LOGFILE
    else
        uci set network.lan.ipaddr='192.168.100.1'
        echo "default router ip is 192.168.100.1" >> $LOGFILE
    fi

    # PPPoE设置
    echo "enable_pppoe value: $enable_pppoe" >>$LOGFILE
    if [ "$enable_pppoe" = "yes" ]; then
        echo "PPPoE enabled, configuring..." >>$LOGFILE
        uci set network.wan.proto='pppoe'
        uci set network.wan.username="$pppoe_account"
        uci set network.wan.password="$pppoe_password"
        uci set network.wan.peerdns='1'
        uci set network.wan.auto='1'
        uci set network.wan6.proto='none'
        echo "PPPoE config done." >>$LOGFILE
    else
        echo "PPPoE not enabled." >>$LOGFILE
    fi

    uci commit network
fi

# 设置所有网口可访问网页终端
uci delete ttyd.@ttyd[0].interface

# 设置所有网口可连接 SSH
uci set dropbear.@dropbear[0].Interface=''
uci commit

# 设置编译作者信息
FILE_PATH="/etc/openwrt_release"
NEW_DESCRIPTION="Packaged by wukongdaily"
sed -i "s/DISTRIB_DESCRIPTION='[^']*'/DISTRIB_DESCRIPTION='$NEW_DESCRIPTION'/" "$FILE_PATH"

# 若luci-app-advancedplus (进阶设置)已安装 则去除zsh的调用 防止命令行报 /usb/bin/zsh: not found的提示
if [ -f /usr/lib/lua/luci/controller/advancedplus.lua ]; then
    sed -i '/\/usr\/bin\/zsh/d' /etc/profile
    sed -i '/\/bin\/zsh/d' /etc/init.d/advancedplus
    sed -i '/\/usr\/bin\/zsh/d' /etc/init.d/advancedplus
    echo "fix ttyd show msg: /usb/bin/zsh: not found" >>$LOGFILE
fi

# 只有安装了 luci-app-quickfile 才执行
if [ -f /usr/bin/quickfile ]; then
    uci set nginx.global.uci_enable='true'
    uci del nginx._lan 2>/dev/null
    uci del nginx._redirect2ssl 2>/dev/null

    uci add nginx server
    uci rename nginx.@server[-1]='_lan'

    uci set nginx._lan.server_name='_lan'
    uci add_list nginx._lan.listen='80 default_server'
    uci add_list nginx._lan.listen='[::]:80 default_server'
    uci add_list nginx._lan.include='conf.d/*.locations'
    uci set nginx._lan.access_log='off; # logd openwrt'

    uci commit nginx
    echo "fix quickfile nginx config" >>$LOGFILE
fi

# 若安装了dockerd 则设置docker的防火墙规则
# 扩大docker涵盖的子网范围 '172.16.0.0/12'
# 方便各类docker容器的端口顺利通过防火墙 
if command -v dockerd >/dev/null 2>&1; then
    echo "检测到 Docker，正在配置防火墙规则..."
    FW_FILE="/etc/config/firewall"

    # 删除所有名为 docker 的 zone
    uci delete firewall.docker

    # 先获取所有 forwarding 索引，倒序排列删除
    for idx in $(uci show firewall | grep "=forwarding" | cut -d[ -f2 | cut -d] -f1 | sort -rn); do
        src=$(uci get firewall.@forwarding[$idx].src 2>/dev/null)
        dest=$(uci get firewall.@forwarding[$idx].dest 2>/dev/null)
        echo "Checking forwarding index $idx: src=$src dest=$dest"
        if [ "$src" = "docker" ] || [ "$dest" = "docker" ]; then
            echo "Deleting forwarding @forwarding[$idx]"
            uci delete firewall.@forwarding[$idx]
        fi
    done
    # 提交删除
    uci commit firewall

# 追加新的 zone + forwarding 配置
cat <<EOF >>"$FW_FILE"

config zone 'docker'
  option input 'ACCEPT'
  option output 'ACCEPT'
  option forward 'ACCEPT'
  option name 'docker'
  list subnet '172.16.0.0/12'

config forwarding
  option src 'docker'
  option dest 'lan'

config forwarding
  option src 'docker'
  option dest 'wan'

config forwarding
  option src 'lan'
  option dest 'docker'
EOF

else
    echo "未检测到 Docker，跳过防火墙配置。"
fi

exit 0
