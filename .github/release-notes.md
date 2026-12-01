基于 ntop/n2n **3.0 稳定版**，改进了 TCP 模式（`-S2`）。完整说明见 [README](https://github.com/alextlsplus/n2n#readme) 和 [doc/TcpMode.md](https://github.com/alextlsplus/n2n/blob/tcp-improve/doc/TcpMode.md)。

### 下载

| 文件 | 内容 |
| --- | --- |
| `n2n-linux-x86_64.tar.gz` | `edge`、`supernode`、`n2n-keygen`（Linux x86_64，可在 Ubuntu 24.04 / 26.04 上运行） |
| `n2n-windows-x64.zip` | `edge.exe`、`supernode.exe`、`n2n-keygen.exe`（edge 需要先安装 tap-windows6 驱动） |

### 主要改进

- TCP 模式改为非阻塞分帧：拥塞时丢包而不是断线，断线后自动重连。
- 修复 edge 在 TCP 断线时崩溃的问题。
- Windows 支持 TCP 模式。
- supernode：慢速 edge 不再拖慢整体；修复释放后使用；自动清理空连接和畸形连接。
- 修复多处崩溃隐患、格式串错误和资源泄漏。

### 快速使用

```sh
supernode -p 443 -f
edge -c mynetwork -k mysecretpass -a 192.168.100.1 -l <supernode地址>:443 -S2 -f
```

Windows 版是在 Linux 上交叉编译的，CI 只检查了编译和 TCP 功能是否编进去，没有在 Windows 真机上自动测试。
