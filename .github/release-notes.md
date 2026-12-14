基于 ntop/n2n **3.0 稳定版**，改进了 TCP 模式（`-S2`）和 P2P 直连成功率。完整说明见 [README](https://github.com/alextlsplus/n2n#readme)、[doc/TcpMode.md](https://github.com/alextlsplus/n2n/blob/tcp-improve/doc/TcpMode.md)、[doc/Failover.md](https://github.com/alextlsplus/n2n/blob/tcp-improve/doc/Failover.md) 和 [doc/PortMapping.md](https://github.com/alextlsplus/n2n/blob/tcp-improve/doc/PortMapping.md)。

### 下载

| 文件 | 内容 |
| --- | --- |
| `n2n-linux-x86_64.tar.gz` | `edge`、`supernode`、`n2n-keygen`（Linux x86_64，静态链接，任何发行版都能直接运行，包括 CentOS 7 这类老系统） |
| `n2n-linux-x86_64-aesni.tar.gz` | 同上，用 AES-NI 加速 AES 加密；需要 2010 年以后的 CPU（`grep -w aes /proc/cpuinfo` 有输出即可），否则启动时提示改用通用版 |
| `n2n-android-arm64-v8a.tar.gz` / `n2n-android-armeabi-v7a.tar.gz` | 已 root 的 Android 设备用的命令行版 `edge`、`supernode`、`n2n-keygen` 和启动脚本 `n2n-android.sh`（64 位 / 32 位 ARM，不是 App，见 doc/Android.md） |
| `n2n-windows-x64.zip` | `edge.exe`、`supernode.exe`、`n2n-keygen.exe`（edge 需要先安装 tap-windows6 驱动） |

### 主要改进

- 有多个 supernode 时，当前 supernode 停机、端口被封或线路中断，edge 在 4 到 6 秒内切换到下一个（UDP 和 TCP 模式）。
- edge 之间的直连断了时，3 到 5 秒内改经 supernode 中转（原来 10 到 20 秒）。
- 30 秒没有数据流量时，edge 暂停对 supernode 的存活 PING，空闲时发往 supernode 的包从每 30 秒约 18 个降到约 4 个，省电；有流量时立即恢复。
- edge 默认向路由器申请 UDP 端口映射（NAT-PMP、UPnP），对端在对称 NAT 后面时也能 P2P 直连；`--no-port-forwarding` 关闭。
- TCP 模式改为非阻塞分帧：拥塞时丢包而不是断线，断线后自动重连。
- 修复 edge 在 TCP 断线时崩溃的问题。
- 修复 TCP 模式不带 `-a`（由 supernode 分配 IP）时 edge 启动卡住的问题。
- 修复后台模式（不加 `-f`）下端口映射和域名解析线程丢失的问题。
- 修复 3 个以上 supernode 组成联邦时，edge 换 supernode 后其他 edge 约 3 分钟连不上它的问题。
- 修复 TCP 模式端口被拒绝时 edge 启动阶段 CPU 空转的问题。
- 所有 supernode 都连不上一阵后，edge 在 1 到 2 秒内找到恢复的那个（原来约 20 秒）。
- Windows 版 supernode 最多可接受约 1000 个 TCP 连接（原来约 55 个）。
- 加密和哈希代码不再对数据包做非对齐的 4/8 字节读写（部分 MIPS、ARM 路由器上可能出错）。
- 版本号里的提交数改为真实值（原来 CI 编译的版本号都是 `r1`）。
- Windows 支持 TCP 模式。
- supernode：慢速 edge 不再拖慢整体；修复释放后使用；自动清理空连接和畸形连接。
- 修复多处崩溃隐患、格式串错误和资源泄漏。

### 快速使用

```sh
supernode -p 443 -f
edge -c mynetwork -k mysecretpass -a 192.168.100.1 -l <supernode地址>:443 -S2 -f
```

Windows 版和 Android 版都是在 Linux 上交叉编译的，CI 只检查了编译以及 TCP 和端口映射功能是否编进去，没有在 Windows 或 Android 真机上自动测试。

压缩包里的 `LICENSE.miniupnpc`、`LICENSE.libnatpmp` 是编进程序的两个库的许可证（BSD-3-Clause）。
