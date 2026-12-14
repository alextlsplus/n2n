[![Build](https://github.com/alextlsplus/n2n/actions/workflows/build.yml/badge.svg?branch=tcp-improve)](https://github.com/alextlsplus/n2n/actions/workflows/build.yml)
[![Release](https://img.shields.io/github/v/release/alextlsplus/n2n)](https://github.com/alextlsplus/n2n/releases/latest)


## 关于本 fork（tcp-improve 分支）

本仓库 fork 自 [ntop/n2n](https://github.com/ntop/n2n)，基于 **3.0 稳定版**，主要改进 TCP 模式（`-S2`）和 P2P 直连成功率，供个人使用，不向上游提交。

**下载：** 编译好的程序在 [Releases](https://github.com/alextlsplus/n2n/releases/latest) 页面：

| 文件 | 内容 |
| --- | --- |
| `n2n-linux-x86_64.tar.gz` | `edge`、`supernode`、`n2n-keygen`，用 musl 静态链接，不依赖任何库，任何 x86_64 Linux 发行版都能直接运行（包括 CentOS 7、Debian 9 这类老系统和 Alpine） |
| `n2n-linux-x86_64-aesni.tar.gz` | 同上，但用 Intel AES-NI 指令加速 AES 加密（`-A3`，默认的加密方式），并启用 SSSE3/SSE4 加速其他算法。需要 2010 年以后的 CPU；CPU 不支持时程序启动即退出并提示改用上面的通用版 |
| `n2n-android-arm64-v8a.tar.gz`、`n2n-android-armeabi-v7a.tar.gz` | 已 root 的 Android 设备用的命令行版 `edge`、`supernode`、`n2n-keygen` 和启动脚本（64 位 / 32 位 ARM），不是 App，用法见 [doc/Android.md](doc/Android.md) |
| `n2n-windows-x64.zip` | `edge.exe`、`supernode.exe`、`n2n-keygen.exe`，只依赖系统 DLL；edge 需要先安装 [tap-windows6](https://github.com/OpenVPN/tap-windows6) 驱动 |

**相对 3.0 的改进：**

- **向路由器申请端口映射（NAT-PMP、UPnP）**：edge 默认请局域网里的路由器转发自己的 UDP 端口。映射成功后，即使对端在对称 NAT 后面也能 P2P 直连，否则只能经 supernode 中转。从上游 dev 分支回移并改进：做进 edge 里（上游是单独的 `n2n-portfwd` 工具）、只映射 UDP、映射有一小时期限并定期续期、edge 退出时删除、启动时先拿到映射再注册。miniupnpc 和 libnatpmp 直接编进程序，不需要安装其他库。路由器不支持时 edge 照常工作，启动多等 2 到 3 秒；用 `--no-port-forwarding` 关闭。详见 [doc/PortMapping.md](doc/PortMapping.md)。
- **supernode 故障时几秒内切换**：edge 配了多个 supernode（多个 `-l`，或从联邦学到）时，当前 supernode 停机、端口被封或线路中断，edge 在 4 到 6 秒内换到下一个，UDP 和 TCP 模式都适用（原来 TCP 模式约 18 到 27 秒，UDP 模式在一种情况下一直停在坏掉的 supernode 上）。edge 在 supernode 2 秒没应答时开始 PING，6 秒没应答就切换。同时修复了上游排序比较函数把 64 位差值截成 `int` 的 bug，它会让刚判为失效的 supernode 排到最前。只改 edge，协议不变。30 秒没有数据流量时 PING 自动暂停（省电，对手机、平板有用），有流量时立即恢复。详见 [doc/Failover.md](doc/Failover.md)。
- **直连失效后几秒内回落中转**：edge 之间的 P2P 直连断了（NAT 映射过期、防火墙变化、网络切换），而两边都还连着 supernode 时，流量在 3 到 5 秒内改经 supernode 中转（原来要 10 到 20 秒，期间丢包）。只有一个方向断时也一样。直连恢复后照常重新打洞回到 P2P。只改 edge，协议不变。详见 [doc/Failover.md](doc/Failover.md#direct-path-fallback-peer-to-peer)。
- **TCP 模式重写为非阻塞分帧**：每帧只发一次 `send()`；发送了一半的帧会先补发完整；发送缓冲区满时整帧丢弃（等同于 UDP 丢包），不再断开连接。
- **修复 edge 断线即崩溃的问题**（`FD_ISSET(-1)` 导致 abort）；断线后 1 秒内自动重连并重新注册。
- **Windows 支持 TCP 模式**。原版在 Windows 上禁用了 TCP，现已改为使用 `WSAGetLastError()` 判断错误，并加锁防止 TAP 线程和主线程的帧交错。
- **supernode 稳定性和安全性**：
    - 慢速 edge 不再拖慢整个 supernode；
    - 修复发送失败后的释放后使用（use-after-free）；
    - 空连接和异常帧会被自动清理；
    - 连接数达到上限时不再导致 CPU 空转。
- **修复三个会让网络不通的 bug**（有回归测试 `scripts/regression-tests`）：
    - TCP 模式（`-S2`）不带 `-a`、由 supernode 分配 IP 时，edge 启动时一直卡住拿不到地址；
    - edge 默认的后台模式下，端口映射线程和 supernode 域名解析线程丢失（只有加 `-f` 时正常），映射到期后不再续期；
    - supernode 联邦有 3 个以上 supernode 时，一个 edge 换了 supernode 后，其他 supernode 上的 edge 约 3 分钟连不上它（上游 bug）。
    - TCP 模式下 supernode 端口拒绝连接时，edge 启动阶段 CPU 100% 空转、狂写日志。
    - 所有 supernode 都连不上一阵之后，edge 一直重试最后坏掉的那个，要约 20 秒才找到恢复的那个（现在 1 到 2 秒）。
- **其他稳定性修复**：
    - supernode：edge 从同一地址和端口经新 TCP 连接回来时，改用新连接；清理过期 edge 时不再误关已被其他连接复用的 socket；
    - 多线程：日志时间、`-l` 地址解析和端口映射日志不再使用线程间共享的缓冲区，解析线程的锁在线程启动前初始化；
    - Windows：supernode 最多可接受约 1000 个 TCP 连接（原来约 55 个）；修复线程创建宏把句柄写错的问题；消除会在 GCC 14 上变成编译错误的几处警告。
    - 加密和校验（AES、ChaCha20、Speck、Twofish、包头加密、Pearson 哈希）不再按 4 或 8 字节对齐方式读写数据包：在要求对齐的 CPU（部分 MIPS、ARM 路由器）上可能出错或很慢；修复 Twofish 里的有符号移位未定义行为。由 AddressSanitizer/UndefinedBehaviorSanitizer 测试发现，加密结果与原来逐字节一致（单元测试的测试向量）。
- **其他修复**：
    - `-n` 参数格式错误时可能崩溃；
    - 多处日志格式串错误、socket 泄漏；
    - 未定义行为的移位运算；
    - 在 MIPS/ARM 路由器上可能出错的非对齐内存访问。

**协议兼容性**：线路协议和分帧格式与上游 3.0 相同，但与原版混合使用没有测试过。建议 supernode 和所有 edge 都用本 fork 的版本。

**TCP 模式用法**（运营商封锁 UDP 时使用）：

```sh
# supernode：同一端口同时监听 UDP 和 TCP
supernode -p 443 -f

# edge：通过 TCP 连接 supernode
edge -c mynetwork -k mysecretpass -a 192.168.100.1 -l <supernode地址>:443 -S2 -f
```

TCP 模式下所有流量都经过 supernode 中转，没有 P2P 直连。它只解决"UDP 被封"的问题，不做流量伪装，可能被 DPI 识别。详见 [doc/TcpMode.md](doc/TcpMode.md)。

**自动编译和测试**（[.github/workflows/build.yml](.github/workflows/build.yml)）：每个 pull request 和每次推送到 `tcp-improve` 都会执行以下检查：

- Linux 编译（autotools 和 CMake 各一次）+ `make test`；
- 用 AddressSanitizer 和 UndefinedBehaviorSanitizer 编译，跑 `make test` 和回归测试；
- 用 shellcheck 检查所有脚本；
- Windows 交叉编译、Android 编译；
- TCP 功能测试（[scripts/tcp-tests](scripts/tcp-tests)），在网络命名空间里封掉 UDP，测试以下场景（含 iperf3 吞吐量下限）：
    - 正常网络；
    - 4 Mbit/s、60 ms、乱序切包的劣质链路；
    - 每 15 秒强制断线；
    - 畸形帧和 200 个空连接攻击。
- 端口映射功能测试（[scripts/portmap-tests](scripts/portmap-tests)），在网络命名空间里用真实的 miniupnpd 模拟家用路由器：一个 edge 在普通家用路由器后面，另一个在对称 NAT 后面，测试以下场景：
    - 不映射时两者只能经 supernode 中转；
    - 经 NAT-PMP 或 UPnP 映射后两者 P2P 直连，edge 退出时映射被删除；
    - 路由器不支持映射时 edge 照常经 supernode 工作。
- 直连回落测试（[scripts/p2p-fallback-tests](scripts/p2p-fallback-tests)），两个 P2P 直连的 edge，直连双向或单向中断时，要求 5 秒内改经 supernode 中转、直连恢复后回到 P2P；另外在直连上加 10% 随机丢包、单向发流量 60 秒，不能放弃直连。
- supernode 切换测试（[scripts/failover-tests](scripts/failover-tests)），两个组成联邦的 supernode，UDP 和 TCP 模式下分别让 edge 当前的 supernode 停机、对它封端口，要求 9 秒内切换、中转流量中断不超过 10 秒；另外在 10% 随机丢包下（UDP 和 TCP 模式各一次）运行 90 秒，edge 不能放弃正常的 supernode。
- 回归测试（[scripts/regression-tests](scripts/regression-tests)）：TCP 模式不带 `-a` 自动分配 IP、端口被拒绝时不空转、后台模式线程齐全、3 个 supernode 的联邦切换、所有 supernode 失联后找回恢复的那个。

推送 `v*` 标签时会自动发布 Release。本地运行测试：`sudo scripts/tcp-tests/ci.sh <包含 edge 和 supernode 的目录>`；端口映射测试：`sudo scripts/portmap-tests/run.sh <同上>`（需要 miniupnpd 和 nftables）；切换测试：`sudo scripts/failover-tests/run.sh <同上>`，直连回落测试：`sudo scripts/p2p-fallback-tests/run.sh <同上>`，回归测试：`sudo scripts/regression-tests/run.sh <同上>`（都需要 nftables）。

---

以下为上游原始 README。


# n2n

n2n is a light VPN software which makes it easy to create virtual networks bypassing intermediate firewalls.

In order to start using n2n, two elements are required:

- A _supernode_: it allows edge nodes to announce and discover other nodes. It must have a port publicly accessible on internet.
- _edge_ nodes: the nodes which will be a part of the virtual networks

A virtual network shared between multiple edge nodes in n2n is called a _community_. A single supernode can relay multiple communities and a single computer can be part of multiple communities at the same time. An encryption key can be used by the edge nodes to encrypt the packets within their community.

n2n tries to establish a direct peer-to-peer connection via udp between the edge nodes when possible. When this is not possible (usually due to special NAT devices), the supernode is also used to relay the packets.


## Quick Setup

Some Linux distributions already provide n2n as a package so a simple `sudo apt install n2n` will do the work. Alternatively, up-to-date packages for most distributions are available on [ntop repositories](http://packages.ntop.org/).

On host1 run:

```sh
$ sudo edge -c mynetwork -k mysecretpass -a 192.168.100.1 -f -l supernode.ntop.org:7777
```

On host2 run:

```sh
$ sudo edge -c mynetwork -k mysecretpass -a 192.168.100.2 -f -l supernode.ntop.org:7777
```

Now the two hosts can ping each other.

**IMPORTANT** It is strongly advised to choose a custom community name (`-c`) and a secret encryption key (`-k`) in order to prevent other users from connecting to your computer. For the privacy of your data sent and to reduce the server load of `supernode.ntop.org`, it is also suggested to set up a custom supernode as explained below.


## Setting up a Custom Supernode

You can create your own infrastructure by setting up a supernode on a public server (e.g. a VPS). You just need to open a single port (1234 in the example below) on your firewall (usually `iptables`).

1. Install the n2n package
2. Edit `/etc/n2n/supernode.conf` and add the following:
   ```
   -p=1234
   ```
3. Start the supernode service with `sudo systemctl start supernode`
4. Optionally enable supernode start on boot: `sudo systemctl enable supernode`

Now the supernode service should be up and running on port 1234. On your edge nodes you can now specify `-l your_supernode_ip:1234` to use it. All the edge nodes must use the same supernode.


## Manual Compilation

On Linux, compilation from source is straight forward:

```sh
./autogen.sh
./configure
make

# optionally install
make install
```

Some parts of the code significantly benefit from compiler optimizations and platform features such as NEON, SSE and AVX. To enable, use `./configure CFLAGS="-O3 -march=native"` for configuration instead of `./configure`.

For Windows, MacOS and general building options, please check out [Building documentation](doc/Building.md) for compilation and running.

Windows binaries can also be cross-compiled on Linux with MinGW, as the CI of this fork does:

```sh
mkdir build-win && cd build-win
cmake .. -DCMAKE_SYSTEM_NAME=Windows -DCMAKE_C_COMPILER=x86_64-w64-mingw32-gcc \
         -DCMAKE_RC_COMPILER=x86_64-w64-mingw32-windres \
         -DN2N_OPTION_USE_OPENSSL=OFF -DN2N_OPTION_USE_PTHREAD=OFF -DCMAKE_BUILD_TYPE=Release
make edge supernode n2n-keygen
```

**IMPORTANT** It is generally recommended to use the [latest stable release](https://github.com/ntop/n2n/releases). Please note that the current _dev_ branch usually is not guaranteed to be backward compatible neither with the latest stable release nor with previous _dev_ states. On the other hand, if you dare to try bleeding edge features, you are encouraged to compile from _dev_ – just keep track of sometimes rapidly occuring changes. Feedback in the _Issues_ section is appreciated.


## Security Considerations

When payload encryption is enabled (provide a key using `-k`), the supernode will not be able to decrypt
the traffic exchanged between two edge nodes but it will know that edge A is talking with edge B.

The choice of encryption schemes that can be applied to payload has recently been enhanced. Please have
a look at [Crypto description](doc/Crypto.md) for a quick comparison chart to help make a choice. n2n edge nodes use 
AES encryption by default. Other ciphers can be chosen using the `-A_` option.

A benchmark of the encryption methods is available when compiled from source with `tools/n2n-benchmark`.

The header which contains some metadata like the virtual MAC address of the edge nodes, their IP address, their real 
hostname and the community name optionally can be encrypted applying `-H` on the edges.

By default, anyone can register with a supernode. Restrict it with a `community.list` and the user / password scheme
(`-I`, `-J`, `-P` on the edges, a custom `-F` federation name on the supernodes), see [Authentication](doc/Authentication.md).
Since a supernode parses packets from the internet before any authentication, run it on a host outside internal
networks (a VPS or a DMZ) rather than inside a LAN.


## Advanced Configuration

More information about communities, support for multiple supernodes, routing, traffic restrictions and on how to run an edge as 
a service is available in the [more detailed documentation](doc/Advanced.md).


## Contribution

You can contribute to n2n in various ways:

- Update an [open issue](https://github.com/ntop/n2n/issues) or create a new one with detailed information
- Propose new features
- Improve the documentation
- Provide pull requests with enhancements

For details about the internals of n2n check out the [Hacking guide](https://github.com/ntop/n2n/blob/dev/doc/Hacking.md).


## Further Readings and Related Projects

Answers to frequently asked questions can be found in our [FAQ document](https://github.com/ntop/n2n/blob/dev/doc/Faq.md).

Here is a list of third-party projects connected to this repository:

- Collection of pre-built binaries for Windows: [lucktu](https://github.com/lucktu/n2n)
- n2n for Android: [hin2n](https://github.com/switch-iot/hin2n)
- Docker images: [Docker Hub](https://hub.docker.com/r/supermock/supernode/)
- Go bindings, management daemons and CLIs for n2n edges and supernodes, Docker, Kubernetes & Helm Charts: [pojntfx/gon2n](https://pojntfx.github.io/gon2n/)

---

(C) 2007-2021 - ntop.org and contributors
