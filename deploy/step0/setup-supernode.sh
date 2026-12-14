#!/usr/bin/env bash
# n2n 多端口 supernode 部署脚本（第 0 步：不改代码）
#
# 每个端口运行一个 supernode 进程（同时监听该端口的 UDP 和 TCP），
# 所有进程用同一个联邦名组成联邦。edge 列出全部端口，某个端口被封时
# 切到其他端口；连在不同进程上的 edge 经联邦互通。
#
# 用法（root）：
#   setup-supernode.sh install  --public-ip <IP> --bin-dir <目录> [--ports "443 8443 3478 4500 27015"] [--community <名字>]
#   setup-supernode.sh add-user <用户名>        # 交互输入密码，加入 community.list 并逐个重启进程
#   setup-supernode.sh del-user <用户名>
#   setup-supernode.sh restart                  # 逐个重启全部 supernode 进程
#   setup-supernode.sh status
#   setup-supernode.sh edge-conf <用户名> [tcp] # 打印该用户的 edge 配置模板

set -euo pipefail

ETC=/etc/n2n
STATE=$ETC/deploy.env           # 安装参数，供其他子命令使用
COMMUNITY_FILE=$ETC/community.list
SBIN=/usr/local/sbin
UNIT=/etc/systemd/system/n2n-supernode@.service
LO_UNIT=/etc/systemd/system/n2n-lo-alias.service
MGMT_BASE=5645                  # 第 i 个进程的管理端口 = 5645 + i，只监听 127.0.0.1

die() { echo "错误：$*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "需要 root 运行"; }
# shellcheck source=/dev/null
load_state() { [ -f "$STATE" ] || die "尚未安装，先运行 install"; . "$STATE"; }

# n2n 的长度上限：用户名（设备描述）16 字节、community 20 字节，都含结尾的 \0。
# 只允许这些字符，用户名放进 grep/sed 的模式里也安全
valid_user() {
    printf '%s' "$1" | grep -q -E '^[A-Za-z0-9_-]{1,15}$' \
        || die "用户名 '$1' 无效：1 到 15 个字符，只能用字母、数字、_ 和 -"
}
valid_community() {
    printf '%s' "$1" | grep -q -E '^[A-Za-z0-9_-]{1,19}$' \
        || die "community '$1' 无效：1 到 19 个字符，只能用字母、数字、_ 和 -"
}

port_busy() { # $1 = 端口；UDP 或 TCP 被占用都算
    [ -n "$(ss -Hlun "sport = :$1" 2>/dev/null)" ] || [ -n "$(ss -Hltn "sport = :$1" 2>/dev/null)" ]
}

rolling_restart() {
    load_state
    for p in $PORTS; do
        systemctl restart "n2n-supernode@$p"
        echo "已重启 n2n-supernode@$p"
        sleep 5   # 给 edge 时间切到其他进程再重启下一个
    done
}

cmd_install() {
    local public_ip="" bin_dir="" ports="443 8443 3478 4500 27015" community="mynet"
    while [ $# -gt 0 ]; do
        case "$1" in
            --public-ip) public_ip="$2"; shift 2 ;;
            --bin-dir)   bin_dir="$2"; shift 2 ;;
            --ports)     ports="$2"; shift 2 ;;
            --community) community="$2"; shift 2 ;;
            *) die "未知参数 $1" ;;
        esac
    done
    [ -n "$public_ip" ] || die "缺少 --public-ip（edge 实际访问的公网 IPv4 地址）"
    valid_community "$community"
    [ -n "$bin_dir" ] || die "缺少 --bin-dir（解压后含 supernode、n2n-keygen 的目录）"
    [ -x "$bin_dir/supernode" ] && [ -x "$bin_dir/n2n-keygen" ] || die "$bin_dir 下找不到 supernode 或 n2n-keygen"
    command -v systemctl >/dev/null || die "需要 systemd"
    command -v ss >/dev/null || die "需要 ss（iproute2）"

    if [ -f "$STATE" ]; then
        # shellcheck source=/dev/null
        . "$STATE"
        echo "检测到已有安装，沿用原联邦名；端口改为：$ports"
        local old_ports="$PORTS"
    else
        local old_ports=""
        # 联邦名不能超过 17 个字符：supernode 会截断，而 n2n-keygen -F 用全名算公钥，超长会对不上
        FEDERATION="$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')"   # 16 个十六进制字符
    fi

    for p in $ports; do
        if port_busy "$p" && ! systemctl is-active -q "n2n-supernode@$p"; then
            die "端口 $p（UDP 或 TCP）已被其他程序占用，请从 --ports 里去掉它"
        fi
    done

    install -m 755 "$bin_dir/supernode" "$SBIN/supernode"
    install -m 755 "$bin_dir/n2n-keygen" "$SBIN/n2n-keygen"
    id n2n >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin n2n
    mkdir -p "$ETC"

    # 公网 IP 不在本机网卡上时（云主机的 1:1 NAT），把它加到 lo 上，
    # 这样进程之间经公网 IP 组联邦时流量走本机，联邦里通告给 edge 的也是公网地址。
    if ! ip -o -4 addr show | awk '{print $4}' | cut -d/ -f1 | grep -qx "$public_ip"; then
        cat > "$LO_UNIT" <<EOF
[Unit]
Description=Add n2n public IP to loopback
Before=n2n-supernode@.service
After=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/ip addr replace $public_ip/32 dev lo
ExecStop=/sbin/ip addr del $public_ip/32 dev lo

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now n2n-lo-alias.service
        echo "公网 IP $public_ip 不在网卡上，已加到 lo（n2n-lo-alias.service）"
    fi

    if [ ! -f "$COMMUNITY_FILE" ]; then
        printf '# n2n 允许的 community；用户行（* 用户名 公钥）属于它上面最近的 community\n%s\n' "$community" > "$COMMUNITY_FILE"
    fi
    chown root:n2n "$COMMUNITY_FILE"; chmod 640 "$COMMUNITY_FILE"

    # 每个端口一份配置
    local i=0
    for p in $ports; do
        {
            echo "# 由 setup-supernode.sh 生成"
            echo "-p $p"
            echo "-t $((MGMT_BASE + i))"
            echo "-F $FEDERATION"
            echo "-c $COMMUNITY_FILE"
            for q in $ports; do [ "$q" = "$p" ] || echo "-l $public_ip:$q"; done
        } > "$ETC/sn-$p.conf"
        chmod 600 "$ETC/sn-$p.conf"   # 含联邦名，supernode 以 root 读取后再降权
        i=$((i + 1))
    done

    cat > "$UNIT" <<'EOF'
[Unit]
Description=n2n supernode on port %i
After=network-online.target n2n-lo-alias.service
Wants=network-online.target

[Service]
Type=simple
# 以 root 启动以便绑定 1024 以下端口；绑定后 supernode 自行降权到 n2n 用户
ExecStart=/usr/local/sbin/supernode /etc/n2n/sn-%i.conf -f
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    # 停掉不再使用的端口
    for p in $old_ports; do
        case " $ports " in *" $p "*) ;; *)
            systemctl disable --now "n2n-supernode@$p" 2>/dev/null || true
            rm -f "$ETC/sn-$p.conf" ;;
        esac
    done

    cat > "$STATE" <<EOF
PUBLIC_IP="$public_ip"
PORTS="$ports"
COMMUNITY="$community"
FEDERATION="$FEDERATION"
EOF
    chmod 600 "$STATE"

    systemctl daemon-reload
    for p in $ports; do systemctl enable "n2n-supernode@$p" >/dev/null 2>&1; done
    rolling_restart

    # 本机防火墙
    if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
        for p in $ports; do ufw allow "$p/udp" >/dev/null; ufw allow "$p/tcp" >/dev/null; done
        echo "已在 ufw 放行这些端口"
    elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
        for p in $ports; do firewall-cmd -q --permanent --add-port="$p/udp" --add-port="$p/tcp"; done
        firewall-cmd -q --reload
        echo "已在 firewalld 放行这些端口"
    fi

    echo
    echo "=== 安装完成 ==="
    echo "云安全组需要放行（入站，UDP 和 TCP 都要）：$ports"
    echo "edge 需要的 supernode 公钥：$("$SBIN/n2n-keygen" -F "$FEDERATION")"
    echo "下一步：$0 add-user <用户名>  然后  $0 edge-conf <用户名>"
}

cmd_add_user() {
    need_root; load_state
    local user="${1:-}"; [ -n "$user" ] || die "用法：add-user <用户名>"
    valid_user "$user"
    grep -q "^\* $user " "$COMMUNITY_FILE" && die "用户 $user 已存在"
    local pw pw2
    read -rsp "为 $user 设置密码：" pw; echo
    read -rsp "再输入一次：" pw2; echo
    [ "$pw" = "$pw2" ] || die "两次输入不一致"
    [ -n "$pw" ] || die "密码不能为空"
    local line; line="$("$SBIN/n2n-keygen" "$user" "$pw")"
    case "$line" in "* $user "*) ;; *) die "n2n-keygen 输出异常：$line" ;; esac
    echo "$line" >> "$COMMUNITY_FILE"
    echo "已添加用户 $user"
    rolling_restart
}

cmd_del_user() {
    need_root; load_state
    local user="${1:-}"; [ -n "$user" ] || die "用法：del-user <用户名>"
    valid_user "$user"
    grep -q "^\* $user " "$COMMUNITY_FILE" || die "没有用户 $user"
    sed -i "/^\* $user /d" "$COMMUNITY_FILE"
    echo "已删除用户 $user"
    rolling_restart
}

cmd_status() {
    load_state
    echo "公网 IP：$PUBLIC_IP  端口：$PORTS  community：$COMMUNITY"
    for p in $PORTS; do
        printf '%-6s %s\n' "$p" "$(systemctl is-active "n2n-supernode@$p")"
    done
    echo "用户：$(grep -c '^\* ' "$COMMUNITY_FILE" || true) 个"
}

cmd_edge_conf() {
    need_root; load_state
    local user="${1:-}" mode="${2:-udp}"; [ -n "$user" ] || die "用法：edge-conf <用户名> [tcp]"
    valid_user "$user"
    local pub; pub="$("$SBIN/n2n-keygen" -F "$FEDERATION")"
    echo "# edge 配置：$user（$mode 模式）。把 <...> 换成实际值后保存为 edge.conf"
    echo "-c $COMMUNITY"
    echo "-I $user"
    echo "# 密码建议用环境变量 N2N_PASSWORD 传入；也可以取消下一行注释"
    echo "# -J <密码>"
    echo "-A5"
    echo "-k <整个网络共用的载荷密钥>"
    echo "$pub"
    echo "-a <本设备的虚拟 IP，如 10.88.0.2>"
    [ "$mode" = "tcp" ] && echo "-S2"
    for p in $PORTS; do echo "-l $PUBLIC_IP:$p"; done
}

case "${1:-}" in
    install)   shift; need_root; cmd_install "$@" ;;
    add-user)  shift; cmd_add_user "$@" ;;
    del-user)  shift; cmd_del_user "$@" ;;
    restart)   need_root; rolling_restart ;;
    status)    cmd_status ;;
    edge-conf) shift; cmd_edge_conf "$@" ;;
    *) sed -n '2,17p' "$0"; exit 1 ;;
esac
