# 备选方案：没有公网 IPv4 时用 Tailscale 做出口节点

如果你确认自己处在 **CGNAT** 后面（路由器 WAN 口是 `100.64.x.x` – `100.127.x.x`），
或者 ISP 根本不给公网 IP，UDP 端口转发是**不可能成功的**。

这时用 Tailscale 把树莓派变成 **exit node（出口节点）**，效果和 WireGuard 全隧道基本一样，
而且**不需要任何端口转发**。

> 代价：中国大陆访问 Tailscale 的控制面（`login.tailscale.com`）和 DERP 中继
> 时常不稳定；一旦双方都在 NAT 后面且打洞失败，流量会走 Tailscale 的 DERP 中继，
> 速度会明显下降。能用原生 WireGuard 就优先用原生 WireGuard。

---

## 什么时候该用它

| 情况 | 选择 |
| --- | --- |
| 有公网 IPv4，端口转发可行 | **用本仓库的默认方案**（WireGuard + UDP 6066） |
| CGNAT，但 ISP 可以免费/低价给公网 IP | 先申请公网 IP，仍然用默认方案 |
| 确实拿不到公网 IP，或不想在路由器上开端口 | 用本文的 Tailscale 方案 |
| 需要「设备之间互访」而不只是出网 | Tailscale 更省事 |

---

## 方案 A：Tailscale exit node（推荐给 CGNAT 用户）

### 1. 在树莓派上安装

```bash
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up
```

终端会给一个 URL，用浏览器打开并登录（Google/GitHub 账号均可）。

### 2. 开启 IP 转发与出口节点

```bash
echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/99-tailscale.conf
echo 'net.ipv6.conf.all.forwarding = 1' | sudo tee -a /etc/sysctl.d/99-tailscale.conf
sudo sysctl -p /etc/sysctl.d/99-tailscale.conf

sudo tailscale up --advertise-exit-node
```

### 3. 在管理后台批准出口节点

打开 <https://login.tailscale.com/admin/machines> → 找到树莓派 →
`...` → **Edit route settings** → 勾选 **Use as exit node** → Save。

### 4. 客户端连上

- **iOS / Android**：装 Tailscale App，登录同一账号 → 打开 VPN 开关 →
  在 Exit node 里选树莓派；
- **Windows / macOS**：装 Tailscale → 托盘图标 → **Exit node** → 选树莓派 →
  勾选 "Allow local network access" 视需要而定。

验证：手机上打开 <https://ifconfig.me>，结果应该是美国的家宽 IP。

### 5. 内存影响

Tailscale 是用户态进程（`tailscaled`），常驻约 **60–100 MB**。
2 GB 内存的 Pi 5 完全承受得住，但它确实比内核态 WireGuard 重。
如果 Pi 内存吃紧：

```bash
# 限制 tailscaled 的内存
sudo systemctl edit tailscaled
# 加入：
# [Service]
# MemoryMax=150M
```

---

## 方案 B：两台机器都有公网/可打洞时用 Headscale 自建控制面

Tailscale 的控制面在中国大陆访问不稳定。想彻底摆脱官方服务，可以自建
[Headscale](https://github.com/juanfont/headscale) 作为控制服务器。

这需要一台**境外 VPS**（有公网 IP），成本约 $3–5/月。属于进阶玩法，
本仓库不包含具体脚本，只给出思路：

1. VPS 上部署 Headscale + Caddy（自动 HTTPS）；
2. 树莓派和客户端都指向你的 Headscale：
   `sudo tailscale up --login-server https://hs.example.com`；
3. 其余步骤与方案 A 相同（advertise exit node + 后台批准）。

---

## 方案 C：WireGuard over 一个能打洞的隧道（不推荐）

把原生 WireGuard 塞进 Tailscale 里跑，等于是绕远路：
先由 Tailscale 打通网络，再在它上面跑 WireGuard。除非你有特殊需求（比如
需要在 Tailscale 不可用时仍有原生 WireGuard 的加密特性），否则没必要。

---

## 和默认方案的取舍

| 维度 | 原生 WireGuard（本仓库） | Tailscale exit node |
| --- | --- | --- |
| 需要端口转发 | 是（UDP 6066） | 否 |
| 需要公网 IP | 是 | 否 |
| 中国大陆可用性 | 取决于 ISP 是否干扰 UDP（通常可用） | 控制面常被墙，需要额外处理 |
| 常驻内存 | ≈ 0（内核态） | 60–100 MB（用户态） |
| 吞吐 | 高（Pi 5 可跑 900 Mbps+） | 打洞成功时接近直连，走 DERP 时很慢 |
| 多设备互访 | 需要手写 AllowedIPs | 开箱即用 |
| 配置复杂度 | 低（一条命令） | 低（但依赖第三方服务） |

**结论**：有公网 IP 就用本仓库的 WireGuard 方案；没有公网 IP 且 ISP 不给，
再上 Tailscale。两者可以同时存在，互不冲突（WireGuard 用 `wg0`，Tailscale 用 `tailscale0`）。
