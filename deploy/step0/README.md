# 第 0 步：n2n 多端口 supernode 部署方案（不改代码）

目标：在 n3 完成之前，用现有的 n2n fork（`tcp-improve` 分支的 Release）得到 n3 连通性里最实用的一部分：

- 服务器同时开**多个端口**，某个端口被封时 edge 自动换到别的端口；
- 每个端口同时支持 **UDP 和 TCP**，UDP 全封的网络用 TCP 模式（`-S2`）；
- 能直连时照常 **P2P**（UDP 模式）。

只用 n2n 3.0 已有的功能（supernode 联邦、edge 多 supernode 切换、用户名密码认证），不改一行代码。

部署本身不需要改代码，supernode 用哪个版本都行。edge 建议用 PR #1 合并之后的 `tcp-improve`：换端口从几十秒缩短到 4 到 6 秒（见第 5 节），另外还会向路由器申请端口映射、直连断开时几秒内改走中转。目前还没有包含这些改动的 Release，要么从源码编译，要么等推送下一个 `v*` 标签后自动发布的 Release。

## 1. 架构

```
                    同一台服务器（公网 IP：203.0.113.10）
   ┌───────────────────────────────────────────────────────────┐
   │ supernode :443   supernode :8443   supernode :3478  ...   │  每个端口一个进程，
   │      UDP+TCP          UDP+TCP           UDP+TCP           │  同时监听 UDP 和 TCP
   │        └──────── 联邦（同一个 -F 联邦名）────────┘          │
   └───────────────────────────────────────────────────────────┘
          ▲                    ▲                     ▲
   edge A（UDP）         edge B（UDP，443 被封）    edge C（-S2，UDP 全封）
   -l :443 -l :8443 ...  自动换到 :8443            经 TCP 连某个端口
          └──────── A 与 B 之间尽量 P2P 直连 ────────┘
```

**为什么每个端口一个进程，而不是一个进程加 iptables 把多个端口转到它？**
我核对了 n2n 代码：edge 按 supernode 的 MAC 地址识别和匹配 supernode 列表项（`src/n2n.c` 的 `add_sn_to_list_by_mac_or_sock`，以及 `src/edge_utils.c` 处理 PONG 的地方）。同一个进程的所有端口共用一个 MAC，edge 配置的多个 `-l` 条目会在收到回应后混成一项，换端口就靠不住了。每个进程启动时随机生成自己的 MAC，n2n 就把它们当成联邦里的不同 supernode，这正是 n2n 设计好的多 supernode 切换路径。

连在不同进程上的 edge 经联邦互通：同一台机器上多一跳本机转发，开销可以忽略。P2P 打洞照常进行。

## 2. 端口怎么选

默认 `443 8443 3478 4500 27015`。原则是**分散**：不同网络封的端口不同，多样性比数量重要。

| 端口 | 理由 |
| --- | --- |
| 443 | TCP 443 几乎处处放行；UDP 443 是 QUIC，放行也越来越多 |
| 8443 | 常见的备用 HTTPS 端口 |
| 3478 | STUN/TURN，音视频会议常用，很多网络放行 UDP |
| 4500 | IPsec NAT-T，企业网络常放行 UDP |
| 27015 | 游戏常用的高端口，作为普通高端口的代表 |

注意：

- 每个端口的 **UDP 和 TCP 都必须空闲**。如果服务器上已经有网站占着 TCP 443，就从列表里去掉 443（或换一台机器）。脚本会检查端口，发现冲突会拒绝安装。
- 不要用 53（DNS）、123（NTP）：很多运营商会透明劫持这两个端口。
- 不建议超过 5 到 6 个：edge 会对所有 supernode 定期发 ping，端口越多，后台流量越大。

## 3. 前提

- Linux 服务器，有 systemd，有 root 权限，有一个公网 IPv4 地址。
- 云主机的安全组可以自己配置。
- supernode 和所有 edge 都用这个 fork 的版本（README 说和原版 n2n 混用没有测试过）。

## 4. 部署步骤

### 4.1 下载程序

```bash
mkdir -p /opt/n2n && cd /opt/n2n
curl -LO https://github.com/alextlsplus/n2n/releases/latest/download/n2n-linux-x86_64.tar.gz
tar xzf n2n-linux-x86_64.tar.gz
ls n2n   # 解压到子目录 n2n，里面有 supernode、edge、n2n-keygen
```

程序是静态链接的，任何 x86_64 Linux 都能直接运行。supernode 不解密 edge 之间的数据，用这个通用版就够了；`n2n-linux-x86_64-aesni.tar.gz` 版加速的是 edge 的 AES 加密，适合流量大的 Linux edge（CPU 要支持 AES-NI：`grep -qw aes /proc/cpuinfo && echo yes`）。

### 4.2 安装 supernode

把本目录的 `setup-supernode.sh` 复制到服务器上，然后运行：

```bash
sudo ./setup-supernode.sh install --public-ip 203.0.113.10 --bin-dir /opt/n2n/n2n --community mynet
```

参数说明：

- `--public-ip`：edge 实际访问的公网 IP。
- `--bin-dir`：含 `supernode` 和 `n2n-keygen` 的目录（按上面的步骤解压就是 `/opt/n2n/n2n`）。
- `--ports`：可选，默认 `"443 8443 3478 4500 27015"`。
- `--community`：网络名，默认 `mynet`。1 到 19 个字符，只能用字母、数字、`_` 和 `-`。

脚本会做这些事：

1. 把 `supernode`、`n2n-keygen` 装到 `/usr/local/sbin`，创建系统用户 `n2n`。
2. 随机生成一个联邦名（16 个字符），只保存在服务器的 `/etc/n2n` 里（权限 600）。
3. 为每个端口生成 `/etc/n2n/sn-<端口>.conf`。每个进程用 `-l 公网IP:其他端口` 与其他进程组成联邦，管理端口依次为 5645、5646……，只监听 127.0.0.1。
4. 安装 systemd 模板 `n2n-supernode@.service`，逐个启动 `n2n-supernode@443` 等实例。进程以 root 启动以便绑定低端口，绑定后 supernode 自己降权到 `n2n` 用户。
5. **公网 IP 不在本机网卡上时**（阿里云、AWS 等 1:1 NAT 的云主机常见这种情况），把公网 IP 加到 `lo` 上（`n2n-lo-alias.service`）。原因：进程之间用公网 IP 组联邦，联邦又会把这个地址告诉 edge，所以必须是公网地址，同时还要能在本机直接送达。外部进来的流量不受影响。
6. 如果 ufw 或 firewalld 在运行，自动放行这些端口。
7. 打印需要在**云安全组**放行的端口（UDP 和 TCP 都要），以及 edge 要用的 supernode 公钥（`-P ...`）。

### 4.3 添加用户

每台设备一个用户名（方便吊销，管理端口里也能看出是谁）。用户名 1 到 15 个字符，只能用字母、数字、`_` 和 `-`，更长的名字 n2n 会截断，导致认证失败：

```bash
sudo ./setup-supernode.sh add-user laptop
```

```bash
sudo ./setup-supernode.sh add-user nas
```

`add-user` 会交互输入密码，用 `n2n-keygen` 算出公钥写进 `/etc/n2n/community.list`，然后**逐个**重启 supernode 进程，每个之间间隔 5 秒，在线的 edge 会先切到其他进程，不会全部断开。删除用户（比如设备丢失）用 `del-user <用户名>`。

### 4.4 生成 edge 配置

```bash
sudo ./setup-supernode.sh edge-conf laptop
```

```bash
sudo ./setup-supernode.sh edge-conf laptop tcp
```

第一条是 UDP 模式（能 P2P），第二条是 TCP 模式（UDP 被封的网络）。输出类似：

```
-c mynet
-I laptop
-A5
-k <整个网络共用的载荷密钥>
-P <supernode 公钥>
-a <本设备的虚拟 IP，如 10.88.0.2>
-l 203.0.113.10:443
-l 203.0.113.10:8443
-l 203.0.113.10:3478
-l 203.0.113.10:4500
-l 203.0.113.10:27015
```

把 `<...>` 换成实际值，保存为设备上的 `edge.conf`。各项含义：

- `-k`：所有设备相同的载荷加密密钥，supernode 看不到明文。用户名密码认证要求配合 `-A4`（ChaCha20）或 `-A5`（Speck）这类流密码，所以模板里固定 `-A5`。
- 密码：建议用环境变量 `N2N_PASSWORD` 传入，不写进文件，也不会出现在进程列表里。
- `-l`：**列出全部端口**。只列一个的话，那个端口恰好被封时 edge 启动就连不上；之后它也能从联邦里学到其他端口，但第一次连接必须成功。

在设备上运行：

```bash
sudo N2N_PASSWORD='设备密码' edge edge.conf -f
```

Windows 先装 [tap-windows6](https://github.com/OpenVPN/tap-windows6)，用 Release 里的 `edge.exe`，配置相同。

### 4.5 验证

在服务器上：

```bash
sudo ./setup-supernode.sh status
```

```bash
journalctl -u 'n2n-supernode@*' -f
```

在两台设备上互相 ping 虚拟 IP。UDP 模式下，edge 日志或管理端口里能看到对端从经 supernode 中转变为 P2P。

## 5. 换端口的实际效果

切换时间取决于 edge 的版本。下面是在网络命名空间里实测的结果：两个 supernode 进程组成联邦（与本方案相同，一个端口一个进程），edge 的流量经 supernode 中转，让 edge 正在用的那个进程停机，或只对这台 edge 封掉它的端口。测试脚本见 [`scripts/failover-tests`](../../scripts/failover-tests)。

**用当前 `tcp-improve` 的 edge（推荐，PR #1 合并后的版本，包含 supernode 秒级切换）**：edge 在 supernode 2 秒没应答时开始 PING，6 秒没应答就换下一个。

| 场景 | 换到另一个 supernode | 中转流量最长中断 |
| --- | --- | --- |
| UDP 模式，进程停机 | 4.6 到 5.6 秒 | 4.7 到 5.9 秒 |
| UDP 模式，端口被封 | 4.3 到 5.0 秒 | 4.3 到 5.3 秒 |
| TCP 模式（`-S2`），进程停机 | 4.3 到 4.5 秒 | 4.7 秒左右 |
| TCP 模式，端口被封 | 4.4 到 4.5 秒 | 4.5 到 4.7 秒 |

数据来自 3 轮测试。另外在 edge 的线路上加 10% 随机丢包运行 90 秒，edge 一次都没有误判 supernode 失效。只需要更新 edge，supernode 不用换。

**用旧版 edge（PR #1 合并之前的 `tcp-improve`，以及原版 n2n 3.0）**：

- TCP 模式：换走用了 10 到 18 秒，中转流量中断 10 到 26 秒。
- UDP 模式：结果没有规律。上游选择 supernode 的排序函数有 bug（PR #1 已修复），edge 判定当前 supernode 失效后可能又选回它，测试中有一次 90 秒内一直没恢复；另一次 edge 恰好因为定期的负载比较先换走了，没有中断。**不要依赖旧版 edge 的 UDP 切换。**

在你自己的网络里，上线前仍建议按下面的方法实测一次。

**测试方法**（模拟某个端口被封）：

```bash
sudo iptables -I INPUT -p udp --dport 443 -j DROP
```

观察 edge 日志：新版会先出现 `supernode [...] has not answered for 6 s, moving on`，然后是 `supernode not responding, now trying [...]`；同时看两台设备之间的 ping 恢复所需的时间。测完删除规则：

```bash
sudo iptables -D INPUT -p udp --dport 443 -j DROP
```

TCP 模式同理，把 `udp` 换成 `tcp`。

## 6. 安全要点

- **联邦名就是密钥**：edge 的数据包头的动态密钥由它派生。它只存在于服务器的 `/etc/n2n/deploy.env` 和 `sn-*.conf` 里（权限 600），不要外传。edge 只需要由它算出的公钥 `-P`。
- **一设备一用户**：设备丢失时 `del-user`，它就再也无法注册。
- `-k` 载荷密钥所有设备共用，泄露后需要给所有设备换新。
- 管理端口只监听 127.0.0.1，外部访问不到。
- supernode 在任何认证之前就要解析来自公网的数据包，n2n 上游的建议是把它放在 VPS 或 DMZ，不要放在内网。

## 7. 已知局限（这一步不解决的）

- **流量没有伪装**：TCP 模式是裸的 n2n 协议，不是 TLS，DPI 能识别。
- **TLS 包装暂不建议**：可以在外面用 stunnel、sing-box 等给 TCP 模式包一层 TLS，但有个坑：联邦会把各 supernode 的真实地址告诉 edge，edge 可能按负载切到这些地址，从而**绕开**包装。要做的话需要另起一个不加入联邦的独立 supernode 专门给包装后的连接用。建议等这一步跑稳了再单独处理。
- 换端口比 n3 慢（见第 5 节）；没有端口跳动、QUIC、链路组。
- 只有 IPv4（脚本按 IPv4 写）。
- `community.list` 改动后需要重启进程才能生效，脚本用逐个重启的方式处理。

## 8. 回滚和卸载

```bash
for u in $(systemctl list-units --plain --no-legend 'n2n-supernode@*' | awk '{print $1}'); do sudo systemctl disable --now "$u"; done
```

```bash
sudo systemctl disable --now n2n-lo-alias.service 2>/dev/null; sudo rm -f /etc/systemd/system/n2n-supernode@.service /etc/systemd/system/n2n-lo-alias.service && sudo systemctl daemon-reload
```

`/etc/n2n` 保留着配置和用户列表，确认不再需要后再手动删除。

## 9. 本方案依据的代码事实

- supernode 在 `-p` 指定的端口上同时开 UDP 和 TCP（`src/supernode.c`，`open_socket(... 1 /* TCP */)`）。
- supernode 先以 root 绑定端口，然后降权到 `n2n` 或 `nobody` 用户（`src/supernode.c` 中的 `getpwnam("n2n")`）。
- 配置文件之后的命令行参数会继续解析，所以 `supernode /etc/n2n/sn-443.conf -f` 可行。
- supernode 的 MAC 每次启动随机生成；`-m` 指定 MAC 需要编译时开 `SN_MANUAL_MAC`，Release 版没有。edge 按地址找回重启后换了 MAC 的 supernode（`add_sn_to_list_by_mac_or_sock` 会按 socket 匹配并更新 MAC），所以逐个重启是安全的。
- 联邦名被截断到 17 个字符（`N2N_COMMUNITY_SIZE` 为 20，`-F` 前面还要加 `*`），而 `n2n-keygen -F` 用全名计算公钥，所以脚本生成 16 个字符的联邦名。
