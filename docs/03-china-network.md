# 在中国大陆使用：现实与对策

本仓库的默认配置（WireGuard + UDP 6066 + 全隧道）在多数情况下能直接工作，
但跨境链路有它自己的脾气。本文讲清楚**会遇到什么**，以及**每个问题该怎么调**。

---

## 1. 先建立正确预期

| 指标 | 典型值 | 说明 |
| --- | --- | --- |
| 延迟（RTT） | 150–250 ms | 中国 ↔ 美国西海岸物理距离决定的，优化不了 |
| 下行 | 20–300 Mbps | 取决于你家宽带、对端 ISP 的国际带宽、时段 |
| 上行 | 5–100 Mbps | 中国家宽上行普遍偏小（很多是 30–100 Mbps） |
| 晚高峰 20:00–24:00（北京时间） | 明显下降，可能 < 10 Mbps | 国际出口拥塞，不是你的配置问题 |
| 丢包 | 0.5%–5% | 跨境常态，WireGuard 对此不敏感，但 TCP 会受影响 |

**瓶颈几乎永远在国际出口，不在树莓派。** Pi 5 的 WireGuard 吞吐约 900 Mbps+，
你自己那边的 1 Gbps 光纤也不是瓶颈。

---

## 2. UDP 被干扰怎么办

WireGuard 是**无连接 UDP**，握手包有固定特征。某些网络会：

- 对非常用 UDP 端口做 QoS（限速、丢包）；
- 对持续性 UDP 流做识别和阻断；
- 移动网络（4G/5G）比家宽更激进。

### 对策 1：换端口（最简单，先试这个）

```bash
sudo hvctl set-port 443
sudo hvctl restart
# 然后把客户端 .conf 里的 Endpoint 端口改成 443，或重新生成客户端
sudo hvctl remove-client phone && sudo hvctl add-client phone
```

推荐顺序：

| 端口 | 特点 |
| --- | --- |
| **443/UDP** | 最像 QUIC（HTTP/3），通常最不容易被针对性处理，**首选** |
| 53/UDP | 像 DNS，有些网络会放行，但有的网络会劫持/拦截到 53 的流量 |
| 6066（默认） | 不常见，可能被 QoS，但也可能完全没人管 |
| 51820（WireGuard 默认） | 特征最明显，最容易被针对，**不推荐** |

改端口后记得路由器、Pi、客户端**三处一致**。

### 对策 2：用 TLS 包裹（推荐，一条命令）

把 WireGuard 整个封进 **TLS + WebSocket**，网络上看起来就是一条普通 HTTPS 连接：

```bash
sudo hvctl tls enable          # 默认监听 TCP 443
sudo hvctl tls status
```

服务端会自动把 WireGuard 挪到回环、生成证书、启动 wstunnel、并把客户端 MTU 降到 1280。
之后重新生成客户端配置即可（配置里会附带客户端要跑的 wstunnel 命令）。

这是本仓库自带的方案，完整说明见 [06-tls-tunnel.md](06-tls-tunnel.md)。
它同时解决了 **UDP 被 QoS** 和 **流量形状被识别** 两个问题，代价是客户端要多跑一个进程。

> 手机上是这个方案的主要痛点（iOS 基本不可行）。如果主要用手机，
> 用下面的 udp2raw 或在手机能用的客户端里找自带伪装支持的产品。

### 对策 3：其他伪装工具（udp2raw / phantun）

如果不想引入 wstunnel，也可以把 UDP 包伪装成 TCP 或 ICMP：

**udp2raw**（伪装成 TCP，最成熟）：

```bash
# Pi 上：把 UDP 6066 伪装成 TCP 4096
sudo apt install -y git gcc make
git clone https://github.com/wangyu-/udp2raw.git
cd udp2raw && make
sudo ./udp2raw -s -l0.0.0.0:4096 -r 127.0.0.1:6066 -k "yourpassword" --raw-mode faketcp -a
```

客户端侧（中国的电脑/路由器上）反向运行：

```bash
sudo ./udp2raw -c -l0.0.0.0:6066 -r <美国IP>:4096 -k "yourpassword" --raw-mode faketcp
```

然后把 WireGuard 客户端的 `Endpoint` 指向本地 `127.0.0.1:6066`。
路由器上转发的是 **TCP 4096** 而不是 UDP 6066。

> 这套方案能显著提升可用性，但会牺牲一点吞吐、且需要客户端也跑程序
> （手机上不方便）。作为「实在连不上」时的最后手段。

**phantun**（伪装成 TCP，Rust 实现，性能更好）：
<https://github.com/fatedier/phantun>

### 对策 4：换成 Tailscale / Headscale

如果 UDP 怎么都过不去，Tailscale 的 DERP 中继走的是 TCP 443，
但它的控制面在中国大陆访问不稳定。详见 [02-tailscale-fallback.md](02-tailscale-fallback.md)。

---

## 3. DNS：容易被忽略的性能陷阱

默认 `HV_CLIENT_DNS=1.1.1.1`（美国 Cloudflare）。全隧道时：

- **好处**：域名解析也走美国，结果和「真的在美国」一致，
  美区流媒体、分区域内容都不会错；
- **坏处**：每次解析都要多一个跨境 RTT（150–250 ms），网页首屏明显变慢。

三个选择：

| 配置 | 效果 | 适合 |
| --- | --- | --- |
| `HV_CLIENT_DNS=1.1.1.1`（默认） | 完全美国视角，但解析慢 | 需要美区内容、ChatGPT、Netflix |
| `HV_CLIENT_DNS=8.8.8.8` | 同上，Google DNS | 同上 |
| `HV_CLIENT_DNS=`（留空） | 用客户端自带 DNS，快 | 只要访问被墙的站点，不介意区域 |

改完要重新生成客户端配置：

```bash
sudo nano /etc/homevpn/homevpn.env     # 改 HV_CLIENT_DNS
sudo hvctl remove-client phone && sudo hvctl add-client phone
```

---

## 4. MTU：大文件卡住、网页能开的元凶

跨境链路常经过 PPPoE（1492）或多层隧道，实际可用 MTU 可能小于 1500。

**症状**：能 ping 通、网页能开，但下载大文件卡死、SSH 登录后卡住、视频加载不出。

**诊断**（在中国那台设备上，连着 VPN）：

```bash
# Linux/macOS
ping -M do -s 1400 -c 3 <某个美国地址>
ping -M do -s 1372 -c 3 <某个美国地址>    # 1372 + 28 = 1400
# 找到不丢包的最大 size，MTU = size + 28
```

**修复**：

```bash
# Pi 上
sudo sed -i 's/^HV_MTU=.*/HV_MTU=1380/' /etc/homevpn/homevpn.env
sudo hvctl restart
sudo hvctl remove-client phone && sudo hvctl add-client phone
```

依次试 `1420` → `1380` → `1360` → `1280`，`1280` 是 IPv6 最小 MTU，几乎肯定能用。

---

## 5. 掉线 / 每隔几分钟卡一下

原因通常是 NAT 表项过期（运营商侧 NAT、家庭路由器 NAT 都会）。

默认已经打开 `PersistentKeepalive = 25`（客户端每 25 秒发一个空包保活）。
如果仍然掉：

```bash
# 客户端 .conf 里改小
PersistentKeepalive = 15
```

如果是 **iOS**，注意系统会在息屏后挂起 VPN，属于系统行为，不是配置问题。

---

## 6. 「连接成功但打不开任何网页」

按顺序查：

1. **客户端 `AllowedIPs`** 必须是 `0.0.0.0/0`（全隧道）。
   如果你之前为了分流改成了内网网段，那就只有内网能通。
2. **服务端 NAT**：树莓派上执行
   ```bash
   sudo iptables -t nat -S | grep MASQUERADE
   # 或
   sudo nft list ruleset | grep -i masquerade
   ```
   没有输出 → `sudo hvctl restart`（PostUp 会重建）。
3. **IP 转发**：`cat /proc/sys/net/ipv4/ip_forward` 必须是 `1`。
4. **`sudo hvctl doctor`** 会一次性把上面三条都查了。

---

## 7. 分流：只让需要的流量走美国

全隧道意味着**所有**流量都绕美国一圈，包括访问国内网站——这会让国内站点变慢。
如果你只想让被墙的站点走隧道，有两个思路：

### 思路 A：客户端侧分流（推荐，用现成工具）

- **Windows**：[v2rayN](https://github.com/2dust/v2rayN) / Clash Verge 等可以把
  WireGuard 当上游，按规则分流；
- **macOS / iOS**：Shadowrocket、Surge、Quantumult X 支持 WireGuard 出站 + 规则分流；
- **Android**：Clash for Android / sing-box 同样支持。

这些工具里把 WireGuard 配置作为「出站节点」，规则里只把需要的域名走这个节点，
其余直连。**树莓派侧不需要任何改动。**

### 思路 B：服务端侧只下发部分网段

不合适——`AllowedIPs` 是「哪些流量进入隧道」，不能按域名分流。
想按域名分流必须在客户端做。

### 思路 C：家里内网 + 特定网段

只要访问家里 NAS / 打印机，把客户端的 `AllowedIPs` 改成 `192.168.1.0/24`，
就不占国际带宽了：

```bash
# Pi 上
sudo sed -i 's/^HV_ALLOWED_IPS=.*/HV_ALLOWED_IPS=192.168.1.0\/24/' /etc/homevpn/homevpn.env
sudo hvctl remove-client laptop && sudo hvctl add-client laptop
```

---

## 8. 安全提醒

- 在中国大陆，个人使用 VPN 访问境外网站存在法律风险，请自行了解并遵守当地法律法规。
- 不要把配置分享给不信任的人；`remove-client` 是即时生效的。
- 定期 `sudo hvctl list` 看看有没有不认识的客户端。
