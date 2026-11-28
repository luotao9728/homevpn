# TLS 隧道：把 WireGuard 藏进 HTTPS

本文讲为什么裸 WireGuard 容易被识别、如何用 TLS 包裹它，以及代价是什么。

---

## 1. 为什么裸 WireGuard 容易被针对

WireGuard 的设计目标就是「简单、高效」，代价是**特征极其明显**：

| 特征 | 说明 |
| --- | --- |
| **协议** | 纯 UDP。现代网络里，长期稳定的大量 UDP 流量本身就是少数派 |
| **首包形状** | 握手包固定 148 字节，结构固定，DPI 一眼可辨 |
| **端口固定** | 默认 51820，或你选的任何固定端口，长期不变 |
| **流量模式** | 持续向**同一个境外 IP** 的**同一个端口**发送 UDP，且回包大小分布有特征 |
| **无伪装** | 没有任何 TLS/HTTP 外层，就是一个裸二进制协议 |

这些叠加起来，识别不需要破解加密——**只看流量形状就够了**。识别之后可能限速、丢包，或者直接封端口/IP。

---

## 2. 包裹方案：wstunnel

选 [wstunnel](https://github.com/erebe/wstunnel) 的原因：

- 单一静态二进制（Rust），无运行时依赖，树莓派直接跑；
- 把 UDP 流量封进 **TLS + WebSocket**，在网络上看起来就是一条普通 HTTPS 长连接；
- 支持 `--restrict-to`，服务端不会变成开放中继；
- 自带证书热重载。

> 同类还有 udp2raw（伪装成 TCP，但需要自己编译，且模式更粗糙）、phantun。
> wstunnel 的 WebSocket over TLS 最接近真实 HTTPS 行为。

### 架构变化

**之前**（裸 WireGuard）：

```
客户端 ──UDP 6066──────────────► 树莓派：WireGuard
         （特征明显，易被识别）
```

**之后**（TLS 包裹）：

```
客户端                                   树莓派
┌─────────────┐                    ┌──────────────────────────┐
│ WireGuard   │                    │  wstunnel server :443    │
│ Endpoint    │                    │  (TLS + WebSocket)       │
│ 127.0.0.1:  │                    │         │                │
│   1270      │                    │         ▼                │
│      ▲      │   TLS/HTTPS        │  WireGuard               │
│      │      │ ─────────────────► │  127.0.0.1:51820         │
│ wstunnel    │   TCP 443          │  (只监听本地回环)         │
│ client      │                    │                          │
└─────────────┘                    └──────────────────────────┘
```

关键点：

1. **只开一个 TCP 443**，不再需要 UDP 端口转发；
2. WireGuard 的监听改到 `127.0.0.1:51820`，**外面碰不到**；
3. wstunnel 用 `--restrict-to 127.0.0.1:51820` 限定只能转发到这一个目标，即使别人猜中了密钥也不能拿它当跳板；
4. WireGuard 自己的加密和密钥交换**完全不变**，TLS 只是外层运输。

---

## 3. 启用

```bash
sudo hvctl tls enable
```

它会做这些事（每步都有输出）：

1. 下载 wstunnel 二进制（首次），校验 SHA256 后装到 `/usr/local/bin/wstunnel`；
2. 生成自签证书（`/etc/homevpn/tls/`）；
3. 把 `/etc/wireguard/wg0.conf` 的 `ListenPort` 改成 51820（原端口记在 `/etc/homevpn/wg-public-port`）；
4. 加防火墙规则，阻止外部访问 51820/UDP；
5. 写 `homevpn-tunnel.service` 并启动。

常用参数：

```bash
sudo hvctl tls enable --port 443                    # 默认
sudo hvctl tls enable --port 8443                   # 443 被占用时
sudo hvctl tls enable --sni www.example.com         # 指定 SNI
sudo hvctl tls enable --cert /path/cert.pem --key /path/key.pem   # 用真证书
sudo hvctl tls enable --mtu 1280                    # 客户端 MTU
```

> **443 端口很可能被占用**（其他 Web 服务、Home Assistant、反向代理）。
> 脚本会用 `ss -ltnp` 检测并明确告诉你占用者是谁，不会让 systemd 反复重启。

检查状态：

```bash
sudo hvctl tls status
```

```
HomeVPN TLS tunnel
==================
State     : enabled
Public    : TCP 443 (HTTPS/WebSocket via wstunnel)
Inner     : UDP 127.0.0.1:51820 (WireGuard)
Client MTU: 1280
SNI       : www.example.com
Path      : Kx7pQm2nR9tL4wN8ZbY3cVd6
Cert      : /etc/homevpn/tls/cert.pem
Service   : active
Listening : 0.0.0.0:443
```

---

## 4. 客户端配置

启用后，**重新生成客户端配置**：

```bash
sudo hvctl remove-client phone && sudo hvctl add-client phone
```

生成的 `.conf` 会长这样（注意注释里的说明）：

```ini
# This profile runs through the TLS tunnel. WireGuard's traffic is wrapped in
# TLS + WebSocket, so start the wstunnel client on this machine FIRST:
#
#   wstunnel client -L "udp://1270:127.0.0.1:51820?timeout_sec=0" \
#       --tls-sni-override www.example.com \
#       --http-upgrade-path-prefix Kx7pQm2nR9tL4wN8ZbY3cVd6 \
#       wss://203.0.113.7:443
#
# Then import this file as usual.

[Interface]
PrivateKey = ...
Address = 10.66.66.2/32
MTU = 1280            ← 已从 1420 下调
DNS = 1.1.1.1

[Peer]
PublicKey = ...
PresharedKey = ...
Endpoint = 127.0.0.1:1270    ← 指向本机的 wstunnel 客户端
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
```

### 电脑（Windows / macOS / Linux）

```bash
# 1. 下载 wstunnel 对应平台的二进制
#    https://github.com/erebe/wstunnel/releases
# 2. 运行客户端（保持前台）
wstunnel client -L "udp://1270:127.0.0.1:51820?timeout_sec=0" \
    --tls-sni-override www.example.com \
    --http-upgrade-path-prefix Kx7pQm2nR9tL4wN8ZbY3cVd6 \
    wss://203.0.113.7:443
# 3. 导入 WireGuard 配置并连接
```

### 手机

这是 TLS 方案的**主要痛点**：iOS/Android 的 WireGuard App **不能**内嵌 wstunnel 客户端。

选择：

1. **Android**：用 [Termux](https://termux.dev) 跑 wstunnel，再连 WireGuard App。可行但麻烦，且 Termux 后台容易被杀。
2. **Android 更省事**：用支持「WireGuard over WebSocket」的客户端，或把 wstunnel 和 WireGuard 一起跑在路由器上。
3. **iOS**：基本没有舒适方案。可以考虑在**电脑/家里路由器上**跑 wstunnel，手机通过局域网连过去；或者手机继续用裸 WireGuard（UDP）。

> **现实建议**：TLS 包裹最适合**固定设备**（家里路由器、常开的笔记本、树莓派）。
> 手机如果需要用，通常还是保留一套裸 WireGuard 的备份配置——
> 两条路并存，哪个通用哪个。

---

## 5. MTU：为什么必须调低

这是最容易出错的地方，务必理解。

### 层层叠加的头部

```
原始数据                       1500（以太网 MTU）
├─ TCP/IP 头                    -40  → 1460
├─ TLS 记录头                    -5
├─ TLS MAC                       -16~-32
├─ WebSocket 帧头                -2~-14
├─ TCP/IP 头（外层）             -40
│
└─ 留给 WireGuard 的            ≈1360
     ├─ WireGuard 头            -32
     ├─ UDP 头                  -8
     │
     └─ 真正的载荷              ≈1300 以下
```

如果用默认 1420，**每一层都会触发分片**。分片在跨境链路上是灾难：丢一个分片就得重传整个包，表现为「网页能开、大文件卡死、视频转圈」。

### 为什么选 1280

**1280 是 IPv6 的最小 MTU**，任何符合标准的路径都必须能转发 1280 字节的包。选它几乎不可能出错。

代价是有效载荷利用率略低（约 8%），但跨境链路上**稳定性远比那 8% 重要**。

### 调整

```bash
sudo hvctl tls enable --mtu 1300    # 保守一点，可能更快
sudo hvctl tls enable --mtu 1200    # 更保守
```

然后重新生成客户端配置。试验方法：

```bash
# 客户端上，连着 VPN 时
ping -M do -s 1252 -c 3 1.1.1.1     # 1252 + 28 = 1280
```

不丢包就说明 1280 可用；如果 1300 也不丢包，可以往上调。

---

## 6. BBR 拥塞控制

跨境链路丢包率高，**BBR 相比默认的 cubic 通常能提升数倍吞吐**——这是本次改动的另一半。

安装脚本现在会：

1. 检测内核是否支持 bbr（`/proc/sys/net/ipv4/tcp_available_congestion_control`）；
2. 支持才写入，不支持则**明确警告并保持原样**（以前是无条件写入，不支持时会静默失败）；
3. 装完后**报告实际生效的值**。

验证：

```bash
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
# 期望：net.ipv4.tcp_congestion_control = bbr
#       net.core.default_qdisc = fq
```

如果显示 `cubic`：

```bash
sudo modprobe tcp_bbr
echo tcp_bbr | sudo tee -a /etc/modules-load.d/homevpn.conf
sudo sysctl -w net.ipv4.tcp_congestion_control=bbr
```

> 注意：BBR 优化的是**这条 TCP 连接**（TLS 包裹后走的就是 TCP）。
> 在裸 WireGuard 模式（UDP）下，BBR 对隧道本身**没有作用**——
> 这是 TLS 方案的额外收益之一。

---

## 7. 代价与取舍

| 维度 | 裸 WireGuard | TLS 包裹 |
| --- | --- | --- |
| 被识别难度 | 低（形状固定） | **高**（就是 HTTPS） |
| 需要的端口 | UDP 6066 | **TCP 443** |
| 客户端依赖 | 只要 WireGuard | **还要 wstunnel** |
| 手机可用性 | 完美 | 差（需 Termux 或额外设备） |
| 吞吐 | 最高 | 略低（TLS + WS 开销，约 10–20%） |
| 延迟 | 最低 | +1–3 ms |
| 服务端内存 | ≈0（内核态） | **+20–40 MB**（wstunnel 进程） |
| 抗封锁 | 弱 | 明显更强 |

**结论**：

- 如果裸 WireGuard 一直能用 → 别折腾，保持现状；
- 如果被限速/干扰/封锁 → 上 TLS，收益很大；
- 两者可以并存：保留一套裸 WireGuard 配置做备份，给手机用；TLS 配置给固定设备用。

---

## 8. 关闭

```bash
sudo hvctl tls disable
```

会停止 wstunnel、删除防火墙规则、把 WireGuard 的 `ListenPort` 恢复到原来的值。
证书保留在 `/etc/homevpn/tls/`。

**关闭后必须重新生成客户端配置**（Endpoint 要从 `127.0.0.1:1270` 变回公网地址）。

---

## 9. 安全说明

| 问题 | 回答 |
| --- | --- |
| 自签证书安全吗？ | 这里**证书只用于伪装，不用于认证**。真正的认证是 WireGuard 的公钥 + PSK。中间人可以截获流量，但没有密钥依然进不来 |
| 路径前缀有什么用？ | `--http-upgrade-path-prefix` 是个共享密钥。不知道它的扫描器会在 WebSocket 升级阶段被拒，减少暴露面 |
| 会被当成开放代理吗？ | 不会。`--restrict-to 127.0.0.1:51820` 限定只能转发到本地 WireGuard |
| wstunnel 以什么身份运行？ | `DynamicUser=yes` + 只需要 `CAP_NET_BIND_SERVICE`，无法读写文件系统 |
| 内层 WireGuard 端口会暴露吗？ | 不会。监听在 127.0.0.1，且有防火墙规则 `iifname != "lo" drop` |

想要更强的话，可以：

- 用**真证书**（Let's Encrypt）+ `--tls-verify-certificate`，让客户端校验服务端；
- 启用 **mTLS**（`--tls-client-ca-certs`），客户端必须持有证书；
- 定期更换路径前缀（`sudo hvctl tls enable` 会保留旧的，手动改 `HV_TLS_PATH`）。

---

## 10. 排障

| 现象 | 检查 |
| --- | --- |
| `tls enable` 说端口被占用 | `sudo ss -ltnp \| grep 443` 找出占用者，换端口 |
| 服务起不来 | `sudo journalctl -u homevpn-tunnel -n 50 --no-pager` |
| 客户端连不上 | ① 确认 wstunnel 客户端在跑；② 路由器转发了 **TCP** 443；③ SNI 和路径前缀与配置文件一致 |
| 能连但很慢/卡 | **MTU 太大** → `sudo hvctl tls enable --mtu 1200`，重新生成客户端配置 |
| 握手一直失败 | 用 `curl -v https://你的IP:443/` 看 TLS 是否通（应该返回 400/404，不是超时） |
| 想确认流量形状 | 在客户端上抓包，应该只看到 **TCP 443**，看不到 UDP |
