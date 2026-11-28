# HomeVPN

把你的树莓派 5（美国、1 Gbps 对称光纤、有公网 IPv4）变成一台 **WireGuard 家庭 VPN 服务器**。
在中国大陆用手机/电脑连上它，就像直接坐在美国家里的网络上：

- 出口 IP 是你美国的公网 IP，看 Netflix / YouTube / ChatGPT / 美区 App 都按美国本地处理；
- 全隧道：所有流量走加密隧道，运营商只能看到「到某个美国 IP 的 UDP 包」；
- 一条命令装完，端口默认 **UDP 6066**，只需要在路由器上做一条端口转发；
- 内核态 WireGuard，**常驻内存几乎为 0**，不影响 Pi 上其他服务。

```
 中国手机/笔记本                美国 · 树莓派 5
 ┌──────────────┐   UDP 6066   ┌────────────────────┐        ┌──────────┐
 │ WireGuard 客户端 │ ───────────► │ wg0  10.66.66.1/24 │ ─NAT─► │  互联网  │
 │ 10.66.66.2   │ ◄─────────── │ 公网 IPv4:6066      │        └──────────┘
 └──────────────┘   加密隧道     └────────────────────┘
```

---

## 目录

- [一分钟部署](#一分钟部署)
- [部署前你需要确认的三件事](#部署前你需要确认的三件事)
- [第 1 步：在树莓派上安装](#第-1-步在树莓派上安装)
- [第 2 步：路由器端口转发](#第-2-步路由器端口转发)
- [第 3 步：创建客户端并连接](#第-3-步创建客户端并连接)
- [TLS 隧道：降低被识别风险](#tls-隧道降低被识别风险)
- [Web 管理面板（可选）](#web-管理面板可选)
- [常用命令](#常用命令)
- [它会不会影响树莓派上的其他服务](#它会不会影响树莓派上的其他服务)
- [实际速度大概是多少](#实际速度大概是多少)
- [在中国大陆使用的注意事项](#在中国大陆使用的注意事项)
- [安全说明](#安全说明)
- [故障排查](#故障排查)
- [升级 / 卸载](#升级--卸载)
- [English quick start](#english-quick-start)

---

## 一分钟部署

树莓派上（Raspberry Pi OS Bookworm / Debian 12 及以上）：

```bash
git clone https://github.com/luotao9728/homevpn.git
cd homevpn
sudo ./install.sh          # 装依赖、生成密钥、开 NAT、启动服务，全程约 30 秒
sudo hvctl add-client phone # 生成手机配置 + 二维码
```

然后在路由器上把 **UDP 6066** 转发到树莓派的局域网 IP，用 WireGuard App 扫码即可。

安装脚本是幂等的：重复执行只会升级脚本，**不会**覆盖已有密钥、客户端和配置。

---

## 部署前你需要确认的三件事

| 检查项 | 怎么确认 | 不满足会怎样 |
| --- | --- | --- |
| **真的有公网 IPv4** | `curl -4 ifconfig.me` 得到的地址，和你路由器 WAN 口地址一致 | 如果路由器 WAN 口是 `10.x` / `100.64.x` / `192.168.x`，说明运营商做了 CGNAT，端口转发无效，请看 [docs/02-tailscale-fallback.md](docs/02-tailscale-fallback.md) |
| **UDP 出口没被封** | 装完后 `sudo hvctl doctor` 会检查 | 少数 ISP 封 UDP；可以换 443/53 端口，见 [docs/03-china-network.md](docs/03-china-network.md) |
| **树莓派 LAN IP 固定** | 路由器里给 Pi 做 DHCP 绑定（推荐） | 路由器重启后转发规则失效，客户端连不上 |

> 住宅宽带的公网 IP 可能会变。变化后客户端配置里的 `Endpoint` 就失效了。
> 解决办法二选一：① 用 DDNS 域名（推荐，`sudo hvctl set-endpoint myhome.duckdns.org`）；
> ② IP 变了就重新生成客户端配置。装完 `hvctl doctor` 会提示 IP 是否和配置不一致。

---

## 第 1 步：在树莓派上安装

### 系统要求

- Raspberry Pi OS Bookworm（64 位）或 Debian 12 / Ubuntu 22.04+；
- 内核 6.1 以上（Pi OS Bookworm 自带 6.6，`wireguard` 已内置，无需 DKMS 编译）；
- systemd；
- 不需要 Docker，不需要 Python，不需要编译。

### 安装

```bash
sudo apt update && sudo apt full-upgrade -y   # 可选，确保内核够新
git clone https://github.com/luotao9728/homevpn.git
cd homevpn
sudo ./install.sh
```

安装脚本会做这些事，并在每一步告诉你结果：

1. `apt-get install wireguard-tools qrencode`（缺什么装什么）；
2. 检测公网 IP，交互式确认「客户端要连的地址」和「监听端口（默认 6066）」；
3. 生成服务端密钥，写 `/etc/wireguard/wg0.conf`（含 NAT/转发规则）；
4. 写 `/etc/homevpn/homevpn.env`（**你的配置，升级时永不覆盖**）；
5. 打开 `net.ipv4.ip_forward`（只增不改，写在 `/etc/sysctl.d/99-homevpn.conf`）；
6. 如果检测到 ufw / firewalld 正在运行，询问后放行 UDP 6066；
7. 注册并启动 `homevpn@wg0.service`，设置开机自启；
8. 打印下一步要做什么，以及树莓派的局域网 IP。

### 无人值守 / 自定义

```bash
sudo ./install.sh --yes                                  # 全部用默认值，不提问
sudo ./install.sh --yes --port 6066 --endpoint 203.0.113.7
sudo ./install.sh --yes --endpoint myhome.duckdns.org    # 用 DDNS 域名
sudo ./install.sh --yes --lan-cidr 10.8.0.0/24           # 换隧道网段
sudo ./install.sh --yes --client-dns ""                  # 不给客户端下发 DNS
sudo ./install.sh --reset-config                         # 重新生成配置和密钥（慎用）
```

全部选项：`./install.sh --help`。

### 装完马上自检

```bash
sudo hvctl doctor
```

它会逐项检查：内核模块、服务状态、IP 转发、NAT 规则、UDP 端口监听、公网 IP 是否 CGNAT、防火墙、客户端握手情况，并给出**具体该敲什么命令**的提示。

---

## 第 2 步：路由器端口转发

只开 **一个 UDP 端口**，其他一概不开。

1. 找到树莓派的局域网 IP（安装脚本最后会打印，也可以 `hostname -I`）；
2. 登录路由器 → 端口转发 / Port Forwarding / 虚拟服务器；
3. 新建规则：

| 字段 | 值 |
| --- | --- |
| 名称 | HomeVPN |
| 协议 | **UDP**（不是 TCP，也不是 Both） |
| 外部端口 | 6066 |
| 内部 IP | 树莓派的局域网 IP（如 192.168.1.50） |
| 内部端口 | 6066 |
| 启用 | ✔ |

4. 同时给树莓派做 **DHCP 地址保留**，否则 IP 一变规则就失效。

各品牌路由器的具体路径、双 NAT（光猫 + 路由器）怎么处理，见
[docs/01-port-forwarding.md](docs/01-port-forwarding.md)。

> **6066 被占用或想换端口？** `sudo hvctl set-port 443`，然后改路由器和客户端配置。
> UDP 443 通常最不容易被干扰，见 [docs/03-china-network.md](docs/03-china-network.md)。

---

## 第 3 步：创建客户端并连接

### 生成客户端

```bash
sudo hvctl add-client phone            # 手机
sudo hvctl add-client laptop --dns 8.8.8.8
```

输出长这样：

```
  Config file : /etc/wireguard/clients/phone.conf
  Tunnel IP   : 10.66.66.2/32
  Endpoint    : 203.0.113.7:6066/udp
  AllowedIPs  : 0.0.0.0/0

  Scan this with the WireGuard app:
  ██████████████████████
  ...
```

终端里直接出现二维码，手机扫码即可，不需要传文件。

### 客户端 App

| 平台 | App | 导入方式 |
| --- | --- | --- |
| iOS / Android | WireGuard（官方，App Store / Play 或官网 APK） | 「+」→ 扫描二维码 |
| Windows / macOS | WireGuard（wireguard.com/install） | 「导入隧道」→ 选择 `.conf` |
| Linux | `wireguard-tools` | `sudo cp phone.conf /etc/wireguard/ && sudo wg-quick up phone` |

### 需要把配置文件传到手机上？

```bash
sudo hvctl qr phone                 # 在终端重印二维码
sudo hvctl show phone               # 打印完整配置文本
sudo hvctl export phone /tmp        # 复制一份到 /tmp，再用 scp 取走
```

### 验证连接成功

手机上连上后，在树莓派执行：

```bash
sudo hvctl list
```

```
NAME             TUNNEL IP      HANDSHAKE     RX          TX          ENDPOINT
--------------------------------------------------------------------------------
phone            10.66.66.2     12s ago       4.21 MiB    18.90 MiB   198.51.100.23:51820
```

`HANDSHAKE` 不是 `never` 就说明隧道通了。再在手机上打开 <https://ifconfig.me>，
显示的应该是你家美国的公网 IP。

---

## TLS 隧道：降低被识别风险

裸 WireGuard 的特征很明显：**固定的 148 字节 UDP 握手 + 长期向同一境外 IP 发 UDP**。
DPI 不需要解密就能识别，识别后可能限速、丢包或封端口。

一条命令把它藏进 HTTPS：

```bash
sudo hvctl tls enable
```

```
客户端                                    树莓派 5
┌──────────────┐                    ┌───────────────────────────┐
│ WireGuard    │                    │  wstunnel  TCP 443        │
│ Endpoint     │                    │  (TLS + WebSocket)        │
│ 127.0.0.1:   │                    │         │                 │
│   1270       │  ── TLS/HTTPS ──►  │         ▼                 │
│      ▲       │      TCP 443       │  WireGuard                │
│ wstunnel     │                    │  127.0.0.1:51820          │
│ client       │                    │  （只监听回环）             │
└──────────────┘                    └───────────────────────────┘
```

它做三件事：

1. **TLS 包裹** —— 网络上只看到一条普通 HTTPS 长连接，没有 UDP 特征；
2. **MTU 降到 1280** —— TLS + WebSocket + TCP 头会再吃掉 100+ 字节，1420 必然分片，跨境分片等于灾难；
3. **验证并启用 BBR** —— 这条连接是 TCP，BBR 在丢包链路上通常能提升数倍吞吐（裸 UDP 模式下 BBR 对隧道无效）。

```bash
sudo hvctl tls status      # 看状态
sudo hvctl tls disable     # 恢复裸 WireGuard
```

**代价要说清楚**：客户端除了 WireGuard 还要跑一个 wstunnel 进程。
电脑没问题，**手机很不方便**（iOS 基本不可行，Android 要 Termux）。
所以现实建议是——手机继续用裸 WireGuard，固定设备用 TLS，两套配置并存。

细节、MTU 计算过程和排障见 [docs/06-tls-tunnel.md](docs/06-tls-tunnel.md)。

---

## Web 管理面板（可选）

不想敲命令的话，可以开一个浏览器管理界面（**默认端口 6067**）：

```bash
sudo ./install.sh --with-web        # 安装时一起装
# 或已经装过：
sudo hvctl web enable
```

打开 `http://<树莓派局域网IP>:6067/`，用安装时打印的用户名/密码登录，就能：

- 看隧道状态、在线人数、总流量、服务器公钥、内存占用；
- 看每个用户的隧道 IP、在线状态、最后握手时间、收发流量、来源地址；
- **添加**用户 → 当场弹出二维码，也可以直接**下载二维码 PNG** 或 **下载 .conf 文件**；
- **删除**用户 → 立即吊销，无需重启。

```
┌─────────────────────────────────────────────────────────────┐
│ ● HomeVPN 管理面板          wg0 · 6066/udp · 2/3 在线  刷新 │
├──────────┬──────────┬──────────┬──────────┐                 │
│ 运行中   │ 2 / 3    │ 1.24 GiB │ 386 MiB  │                 │
├──────────┴──────────┴──────────┴──────────┴─────────────────┤
│ 名称       隧道 IP      状态        下行      上行    操作   │
│ phone      10.66.66.2   在线 3秒前  1.1 GiB   350 MiB  ⋯    │
│ laptop     10.66.66.3   离线 2天前  80 MiB    20 MiB   ⋯    │
└─────────────────────────────────────────────────────────────┘
```

安全上是这么设计的：面板进程用独立低权限用户运行，提权只能调一个固定脚本，
密码常量时间比较、失败锁定、CSRF 防护、systemd 沙箱。细节和「怎么从公网安全访问」
见 [docs/05-web-panel.md](docs/05-web-panel.md)。

常用：

```bash
sudo hvctl web status           # 看状态和 URL
sudo hvctl web reset-password   # 改密码
sudo hvctl web disable          # 关掉（配置保留）
```

---

## 常用命令

所有命令都在 `hvctl` 下，`sudo hvctl help` 查看完整列表。

### 客户端管理

| 命令 | 作用 |
| --- | --- |
| `sudo hvctl add-client <名字>` | 新建客户端，打印配置和二维码 |
| `sudo hvctl add-client <名字> --dns 8.8.8.8` | 指定下发的 DNS |
| `sudo hvctl list` | 列出所有客户端：握手时间、收发流量、来源地址 |
| `sudo hvctl show <名字>` | 打印客户端配置（重装手机后找回） |
| `sudo hvctl qr <名字>` | 重新生成二维码 |
| `sudo hvctl export <名字> /tmp` | 导出配置文件 |
| `sudo hvctl remove-client <名字>` | **立即吊销**：运行时和配置文件里同时删除密钥 |

### 服务器管理

| 命令 | 作用 |
| --- | --- |
| `sudo hvctl status` | 接口状态、服务内存占用、总流量、客户端列表 |
| `sudo hvctl doctor` | 一键体检，失败项直接给修复命令 |
| `sudo hvctl web status` | Web 面板状态、URL、用户名 |
| `sudo hvctl tls enable` / `disable` / `status` | TLS 包裹开关（降低被识别风险） |
| `sudo hvctl start` / `stop` / `restart` | 启停隧道 |
| `sudo hvctl set-endpoint <IP或域名>` | 改客户端连接地址（IP 变了、换域名时用） |
| `sudo hvctl set-port <端口>` | 改监听端口 |
| `sudo hvctl update` | `git pull` 并重新安装（保留配置） |
| `sudo hvctl uninstall [--purge]` | 卸载；默认保留配置，并先打一个 tar 备份 |

### 几个典型场景

```bash
# 朋友要临时用一下，用完立刻收回
sudo hvctl add-client friend-temp
# ... 用完 ...
sudo hvctl remove-client friend-temp

# 家里 IP 变了
sudo hvctl set-endpoint 198.51.100.99
sudo hvctl remove-client phone && sudo hvctl add-client phone   # 重新生成配置

# 只看家里局域网，不把全部流量绕到美国（省流量、低延迟）
# 编辑 /etc/homevpn/homevpn.env：HV_ALLOWED_IPS=192.168.1.0/24
sudo hvctl restart
```

---

## 它会不会影响树莓派上的其他服务

**不会。** 具体原因：

1. **内核态实现**：WireGuard 是内核模块，加解密在软中断里完成，没有常驻用户态进程。
   `wg-quick up` 把接口配好后就退出，服务单元是 `Type=oneshot` + `RemainAfterExit=yes`，
   **不占用常驻内存**（报告里显示的是几 MiB 的瞬时值，随后释放）。

2. **systemd 硬性限制**：单元里写了
   `MemoryMax=64M` / `MemoryHigh=48M` / `Nice=5` / `CPUWeight=50`，
   即使将来 wg-quick 行为变化，也绝不会吃光内存、抢光 CPU。

3. **不碰你的其他东西**：安装脚本只写自己的文件——
   `/etc/wireguard/wg0.conf`、`/etc/homevpn/`、`/opt/homevpn/`、
   `/etc/sysctl.d/99-homevpn.conf`、`/etc/systemd/system/homevpn@.service`、
   `/usr/local/bin/hvctl`。
   **不会**动你已有的其他 WireGuard 接口（`wg1`…）、不会 reset 防火墙、不会改别人的服务。

4. **带宽是共享的**：跑满隧道会占用 CPU 和 1 Gbps 的网卡。Pi 5 的 CPU 余量很大
   （见下一节），但如果你同时跑 NAS/Samba 之类的大流量服务，建议用 `tc` 给 wg0 限速，
   或者干脆在路由器上给 VPN 流量设 QoS。

安装完成后可以自己看内存：

```bash
systemctl status homevpn@wg0        # 看 Memory 一行
free -m
```

2 GB 内存的 Pi 5 在跑 Home Assistant / Samba / Jellyfin 之类服务的同时开这个隧道，
内存余量完全够用——因为它本质上不占常驻内存。

---

## 实际速度大概是多少

分两段看，别被「1 Gbps」误导：

| 环节 | 实际能力 |
| --- | --- |
| Pi 5 上 WireGuard 加解密 | Cortex-A76 × 4 @2.4 GHz，**约 900 Mbps+**，基本跑满 1 GbE 网卡 |
| 美国本地 1 Gbps 光纤 | 上下行对称，速度不是瓶颈 |
| **中国 ←→ 美国 跨境链路** | **真正的瓶颈**，通常 **20–300 Mbps**，晚高峰（20:00–24:00 北京时间）可能掉到 10 Mbps 以下，延迟 150–250 ms |

也就是说：**隧道本身不会成为瓶颈，瓶颈在国际出口和对方的国际带宽。**
用 CN2 GIA 之类的优质线路会明显更好，但住宅宽带通常是普通 transit，
晚高峰掉速是正常现象，不是配置问题。

想尽量榨干带宽：

- 保持 `MTU = 1420`；如果大文件卡住但网页正常，试 `1380` 或 `1280`
  （改 `HV_MTU` 后 `sudo hvctl restart` 并重新生成客户端配置）；
- 让客户端同时开多个并行连接（下载器的多线程、`iperf3 -P 8`）；
- 避开晚高峰；
- 别在客户端上再套一层代理，多一层加密只会更慢。

---

## 在中国大陆使用的注意事项

这部分是现实经验，决定了「能不能用」而不是「怎么配」。

1. **UDP 可能被 QoS，甚至被针对性干扰。** WireGuard 的握手包特征明显。
   如果连不上/频繁掉线：
   - 换端口：`sudo hvctl set-port 443`（UDP 443 最像 QUIC，通常最稳），记得同步改路由器；
   - 或用 `443`、`53` 这类「看起来正常」的端口；
   - 仍不行时用 UDP 混淆/伪装层（udp2raw、phantun），见
     [docs/03-china-network.md](docs/03-china-network.md)。

2. **DNS 不要下发美国 DNS 也可能更慢。** 客户端 `DNS = 1.1.1.1` 时，从中国解析
   会绕一圈美国。两个选择：
   - 想「完全像在美国」：保持下发美国 DNS（`HV_CLIENT_DNS=1.1.1.1`）；
   - 只想访问被墙的站点、其他走国内：用分流（WireGuard 只接管部分网段），
     或自己配 `AllowedIPs` 只包含需要的网段。

3. **客户端 `PersistentKeepalive = 25`** 已经默认打开，防止 NAT 表项过期导致
   每隔几分钟就重连一次（表现为「过一会儿就卡一下」）。

4. **移动网络（4G/5G）比家宽更容易被干扰**，可以准备两套配置：
   一套 UDP 6066、一套 UDP 443，哪个通用哪个。

5. **别在同一个客户端上同时开两个 VPN**；iOS 只允许一个 VPN 描述生效。

---

## 安全说明

- **只用公钥 + 预共享密钥**：每个客户端有独立的 `PrivateKey` 和 `PresharedKey`（PSK），
  即使将来量子计算破椭圆曲线，PSK 仍然提供一层保护。
- **吊销是即时的**：`remove-client` 会从运行中的接口和 `wg0.conf` 里同时删除该 peer，
  旧配置立即失效，不需要重启服务。
- **只暴露一个 UDP 端口**，WireGuard 对未认证的包**完全不响应**（不回复、不报错），
  从外部扫描看不出这里跑着服务。
- **私钥权限**：`/etc/wireguard/` 是 `0700`，`wg0.conf` 和客户端 `.conf` 是 `0600`，
  `/etc/homevpn/homevpn.env` 是 `0600`。
- **不要提交密钥**：本仓库不含任何密钥；`.gitignore` 会阻止误提交 `*.conf` 和 `*.key`。
- **本服务不转发、不记录你的浏览内容**：日志只有连接元数据（`journalctl -u homevpn@wg0`）。

---

## 故障排查

先跑 `sudo hvctl doctor`，大多数问题它直接告诉你怎么修。常见情况：

| 现象 | 原因 | 解决 |
| --- | --- | --- |
| `hvctl list` 里握手一直是 `never` | 端口转发没生效 / 外部端口写错 / 协议选了 TCP | 检查路由器规则是 **UDP**、外部端口 6066、内部 IP、Pi 防火墙 |
| 手机显示「已连接」但打不开网页 | 客户端 `AllowedIPs` 不是 `0.0.0.0/0`，或服务端 NAT 没起来 | `sudo hvctl doctor` 看 NAT 和转发；确认客户端配置 `AllowedIPs = 0.0.0.0/0` |
| 能 ping 通但网页打不开 / 大文件卡住 | MTU 太大 | `HV_MTU=1380` → `sudo hvctl restart` → 重新生成客户端配置 |
| 用几分钟就断一次 | NAT 表项过期 | 客户端 `PersistentKeepalive = 25`（默认已开） |
| 服务起不来：`wg-quick: command not found` | 没装 wireguard-tools | `sudo apt install wireguard-tools`，或重跑 `./install.sh` |
| 服务起不来：`RTNETLINK answers: Operation not permitted` | 不是 root，或内核无 WireGuard | 用 `sudo`；`sudo apt full-upgrade && sudo reboot` |
| `doctor` 提示公网 IP 是 `100.64.x.x` | 运营商 CGNAT | 端口转发无解，见 [docs/02-tailscale-fallback.md](docs/02-tailscale-fallback.md) |
| 安装时报 `Could not load the wireguard kernel module` | 内核太老 | `sudo apt full-upgrade -y && sudo reboot` 后重跑 |
| 改了端口后连不上 | 路由器 / 客户端配置没同步 | 三处（`hvctl set-port`、路由器、客户端 `.conf`）必须一致 |

更多日志：

```bash
sudo journalctl -u homevpn@wg0 -n 50 --no-pager
sudo wg show
sudo wg show wg0 latest-handshakes
sudo /usr/bin/wg-quick strip wg0 | head -30   # 看 wg-quick 眼中的配置
```

---

## 升级 / 卸载

```bash
# 升级（保留密钥、客户端、配置）
cd ~/homevpn && git pull
sudo ./install.sh            # 或 sudo hvctl update

# 卸载（保留配置，先自动备份到 /root/homevpn-backup-*.tar.gz）
sudo hvctl uninstall

# 彻底清除（含密钥和客户端配置）
sudo hvctl uninstall --purge
```

---

## 仓库结构

```
homevpn/
├── install.sh                     # 一键安装脚本（幂等）
├── scripts/
│   ├── hvctl.sh                   # 管理 CLI：add-client / list / doctor / web / ...
│   ├── lib.sh                     # 共享函数（地址分配、配置渲染、检测）
│   ├── doctor.sh                  # 体检脚本
│   ├── web-helper.sh              # Web 面板的唯一提权入口（sudo 只开放它）
│   ├── tls-tunnel.sh              # TLS 包裹（wstunnel）服务端管理
│   └── install-wstunnel.sh        # 下载/校验/安装 wstunnel 二进制
├── web/
│   ├── homevpn-web.py             # Web 面板服务（纯标准库，无第三方依赖）
│   └── index.html                 # 单页管理界面（无 CDN、无外部资源）
├── systemd/
│   ├── homevpn@.service           # WireGuard 单元（含内存/CPU 限制）
│   └── homevpn-web.service        # 面板单元（低权限用户 + 沙箱）
├── config/homevpn.env.example     # 配置模板 → /etc/homevpn/homevpn.env
├── docs/
│   ├── 01-port-forwarding.md      # 各品牌路由器端口转发 / 双 NAT
│   ├── 02-tailscale-fallback.md   # 没有公网 IP 时的备选方案
│   ├── 03-china-network.md        # 中国大陆网络环境的现实与对策
│   ├── 04-troubleshooting.md      # 更详细的排障
│   ├── 05-web-panel.md            # Web 面板：功能、安全设计、公网访问
│   └── 06-tls-tunnel.md           # TLS 包裹：原理、MTU 计算、BBR、取舍
├── tests/
│   ├── smoke-test.sh              # 无 root、无网络的逻辑测试
│   ├── tls-test.sh                # TLS 模式的配置渲染与安全检查
│   ├── integration-test.sh        # mount namespace 里跑真实安装
│   ├── integration-web.sh         # Web 面板 + 真实 helper 的集成测试
│   └── test_web.py                # Web API 测试（认证/CSRF/越权）
└── .github/workflows/ci.yml       # CI：bash -n + shellcheck + 全部测试
```

---

## English quick start

A self-hosted WireGuard server for a Raspberry Pi 5 (US, 1 Gbps symmetric,
public IPv4), tuned for clients in mainland China. Default listen port is
**UDP 6066**.

```bash
git clone https://github.com/luotao9728/homevpn.git
cd homevpn
sudo ./install.sh                 # idempotent; keeps existing keys on upgrade
sudo hvctl add-client phone       # prints a QR code
```

Then forward **UDP 6066** to the Pi on your router. Verify with
`sudo hvctl doctor`. Full client config lives in `/etc/wireguard/clients/`.

Kernel WireGuard keeps resident memory near zero, and the systemd unit caps it
at 64 MiB, so it will not disturb your other Pi services.

---

## License

MIT — see [LICENSE](LICENSE).
