# Android（已 root 的设备）

Release 里的 `n2n-android-arm64-v8a.tar.gz`（64 位，近几年的手机和平板都是）和
`n2n-android-armeabi-v7a.tar.gz`（32 位，老设备）是用 Android NDK 编译的命令行版
`edge`、`supernode`、`n2n-keygen`，外加启动脚本 `n2n-android.sh`。

**只能在已 root 的设备上用。** 它不是 App（APK）：没有界面，通过终端或 adb
以 root 身份运行。没有 root 的设备上，普通程序不能创建虚拟网卡。

不知道是 64 位还是 32 位：`adb shell getprop ro.product.cpu.abi`，输出
`arm64-v8a` 就用 64 位的包。

## 安装

在电脑上解压，用 adb 推到设备上（`/data/local/n2n` 只有 root 和 shell 能访问）：

```sh
tar xzf n2n-android-arm64-v8a.tar.gz
adb push n2n /data/local/
adb shell su -c "chmod 755 /data/local/n2n/edge /data/local/n2n/supernode /data/local/n2n/n2n-keygen /data/local/n2n/n2n-android.sh"
```

也可以在设备上的终端 App（比如 Termux）里用 `su` 操作，但文件要放在
`/data/local/n2n` 这类允许执行程序的目录里，`/sdcard` 下的文件不能执行。

## 启动和停止

参数和电脑上的 edge 一样，脚本会自己加 `-f`：

```sh
adb shell su -c "sh /data/local/n2n/n2n-android.sh start -c mynetwork -k mysecret -a 10.0.0.5 -l 服务器:443 -l 服务器:8443"
adb shell su -c "sh /data/local/n2n/n2n-android.sh status"
adb shell su -c "sh /data/local/n2n/n2n-android.sh stop"
```

用第 0 步部署（[deploy/step0](../deploy/step0/README.md)）的服务器时，用
`edge-conf` 打印出的参数（用户名 `-I`、密码 `-J`、公钥 `-P` 等）。UDP 被封的网络加 `-S2`。

日志在 `/data/local/n2n/edge.log`。

### 脚本做了什么

1. 在后台启动 `edge ... -f`，日志写到 `edge.log`。
2. 等虚拟网卡拿到地址，最多 30 秒。网卡名默认 `edge0`，可以用命令行或配置文件里的 `-d` 修改。
3. 为这块网卡在 main 表里的每条路由加一条路由规则：`ip rule add to <网段> lookup main pref 5000`。包括虚拟网段本身，以及 `-n` 加的路由。Android
   按自己的规则选路由表，不查内核放网卡路由的 main 表；没有这些规则，设备上的
   App 访问不到虚拟网络里的地址。
4. 后台再留一个小进程，edge 运行期间每 10 秒检查一次，补上新出现的路由的规则。所以 supernode 一时连不上、30 秒内没拿到地址也没关系：脚本照常返回，拿到地址后规则会自动加上。
5. `stop` 时结束 edge 和这个后台进程，并删除所有这些规则。

不用脚本、直接运行 edge 也可以，但要自己加上第 3 步的规则。

## 与电脑版的不同

- **edge 保持 root 身份运行。** 电脑版启动后会降为 nobody 用户。Android 上不在
  inet 组（3003）里的用户可能不能新建网络连接，而 edge 在重连和切换 supernode
  时要新建连接，所以默认不降权。需要降权时用 `-u`、`-g` 指定一个在 inet 组里
  的用户。
- **虚拟网卡设备**是 `/dev/tun`（电脑上是 `/dev/net/tun`），edge 会自动找。
- **端口映射**：连 Wi-Fi 时，UPnP 应该能用；NAT-PMP 要从 `/proc/net/route`
  找网关，而 Android 的默认路由不在那张表里，多半找不到网关。用移动网络时，运营商
  不提供端口映射，edge 照常工作，只是对端在对称 NAT 后面时只能经 supernode 中转。
- **耗电**：有流量时，edge 每 0.5 秒醒一次，每 2 秒 PING 一次 supernode，为了
  在几秒内切换。30 秒没有数据流量后，PING 停掉，主循环改为每秒醒一次，30 秒内只剩
  约 4 个包（定期注册和 supernode 负载比较；以前约 18 个）。系统自己发的广播、
  组播（ARP 请求、mDNS 等）不算流量。代价是空闲期间 supernode 坏了，要等流量恢复
  后约 4 到 6 秒才换走。
- **开机自启**：脚本不负责。可以用 Magisk 的 `service.d` 脚本调用
  `n2n-android.sh start ...`。

## 测试情况

CI 只检查了能编译、架构正确、只依赖系统库（libc、libm、libdl），以及 TCP 模式和
端口映射编进去了；没有在 Android 设备上运行过。启动脚本的逻辑在 Linux 上用
`dash` 测试过（启动、加规则、查看状态、拒绝重复启动、停止、删规则）。在真机上
第一次用时，请检查：

1. `status` 显示 edge 在运行，`edge.log` 里有 `[OK] edge <<< ================ >>> supernode`；
2. `ip rule` 里有 `5000: from all to <虚拟网段> lookup main`；
3. 能 ping 通虚拟网络里的另一台设备：`su -c "ping 10.0.0.1"`。

如果第 3 步不通，先看 `edge.log`、`ip rule` 和 `ip route show table main` 的输出：edge 是否注册成功、规则是否在、main 表里是否有虚拟网段的路由。
