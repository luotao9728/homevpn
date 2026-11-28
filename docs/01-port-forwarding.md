# 端口转发与双 NAT

HomeVPN 只需要**一条 UDP 端口转发规则**。本文按常见家用网络拓扑说明怎么配。

默认规则（假设树莓派 LAN IP 是 `192.168.1.50`）：

| 名称 | 协议 | 外部端口 | 内部 IP | 内部端口 |
| --- | --- | --- | --- | --- |
| HomeVPN | **UDP** | 6066 | 192.168.1.50 | 6066 |

> 协议一定要选 **UDP**。选 TCP 或「TCP+UDP」都不行——WireGuard 完全跑在 UDP 上。

---

## 0. 先确认树莓派的局域网 IP

```bash
hostname -I            # 例如 192.168.1.50
ip -4 route show default   # 看默认网关，`dev` 后面就是网卡名
```

然后在路由器里做 **DHCP 地址保留**（也有的叫「静态 IP 分配」「IP 绑定」），
把树莓派的 MAC 和这个 IP 绑定，避免路由器重启后规则失效。

---

## 1. 只有一层 NAT（光猫桥接，路由器拨号）

这是最简单、也最推荐的情况。

### 通用步骤

1. 浏览器打开路由器管理页（通常是 `192.168.1.1`、`192.168.0.1` 或 `router.asus.com`）；
2. 找到 **端口转发 / Port Forwarding / 虚拟服务器 / NAT 转发 / 端口映射**；
3. 按上表新建规则；
4. 保存并**重启路由器的防火墙/NAT 服务**（有的型号需要重启才生效）。

### 各品牌路径

| 品牌 | 路径 |
| --- | --- |
| **华硕 ASUS** | 外部网络(WAN) → 端口转发 → 添加配置文件，服务名称随便写，外部端口 6066，内部端口 6066，本地 IP `192.168.1.50`，协议 **UDP** |
| **网件 Netgear** | 高级 → 高级设置 → 端口转发/端口触发 → 添加自定义服务，起始/结束端口 6066，内部 IP 填 Pi，服务类型选 **UDP** |
| **TP-Link（家用）** | 转发规则 → 虚拟服务器 → 添加新条目，外部端口 6066，内部端口 6066，IP 地址填 Pi，协议 **UDP** |
| **TP-Link（Deco / 云路由）** | App → 更多 → 高级 → 端口转发 |
| **小米 / Redmi 路由器** | 高级设置 → 端口转发 → 添加规则 |
| **华为路由** | 更多功能 → 安全设置 → NAT 服务 → 端口映射 |
| **Ubiquiti UniFi** | Settings → Firewall & Security → Port Forwarding，或 Network → Port Forwarding |
| **OpenWrt** | 网络 → 防火墙 → 端口转发 → 添加：外部端口 6066、内部 IP `192.168.1.50`、内部端口 6066、协议 **UDP** |
| **pfSense / OPNsense** | Firewall → NAT → Port Forward，Interface = WAN，Protocol = UDP |
| **Google Nest / Eero** | App 内 → Settings → Network → Port forwarding |
| **Starlink** | Starlink App → Settings → Advanced → Port Forwarding（需先关闭 CGNAT 限制） |

---

## 2. 双 NAT（光猫拨号 + 自己路由器）

### 先判断是不是双 NAT

```bash
# 在树莓派上：
curl -4 -s ifconfig.me; echo
ip -4 route show default    # 网关地址
```

然后看你**路由器 WAN 口**的地址（路由器管理页的「外网设置 / 状态」）：

- WAN 口地址 **等于** `curl` 得到的公网 IP → 单层 NAT，按第 1 节做；
- WAN 口地址是 `192.168.x.x` / `10.x.x.x` / `172.16-31.x.x` → **双 NAT**；
- WAN 口地址是 `100.64.x.x` – `100.127.x.x` → **CGNAT**，参见第 4 节。

### 双 NAT 的两种解法

**方案 A（推荐）：把光猫改成桥接，用自己的路由器拨号。**
打运营商客服电话（美国常见 ISP 如 AT&T、Frontier、CenturyLink 都可以），
说 "I need the modem in bridge mode, my own router will do PPPoE/DHCP"。
改完后路由器直接拿到公网 IP，按第 1 节做即可。

**方案 B（不想动光猫）：两层都转发。**

1. 记住自己路由器的 WAN 口 IP，例如 `192.168.100.2`；
2. 在光猫里转发 `UDP 6066 → 192.168.100.2:6066`；
3. 在自己路由器里转发 `UDP 6066 → 192.168.1.50:6066`（Pi 的地址）；
4. 建议在自己路由器上把 WAN 改成**固定 IP**（`192.168.100.2`），
   否则光猫重启后 IP 变了，第一层转发就失效。

方案 B 能用，但多一层 NAT 会增加故障点，能改桥接就改桥接。

---

## 3. 验证端口真的通了

UDP 不像 TCP 那样能用浏览器直接看。三种办法：

### 办法 1：从外面看（最可靠）

用手机**关掉 Wi-Fi、只用移动数据**，在一个支持 UDP 的在线工具上测，
例如 <https://www.yougetsignal.com/tools/open-ports/>（选 UDP）——
不过这类工具对 UDP 的支持参差不齐，最好的办法还是直接连一次。

### 办法 2：直接连一次（最实际）

1. 生成客户端，导入手机；
2. 手机关 Wi-Fi，用 4G/5G 连 VPN；
3. 在树莓派执行：

```bash
sudo hvctl list
```

`HANDSHAKE` 那一列从 `never` 变成 `3s ago` 之类的值 = **端口转发成功**。

### 办法 3：看树莓派有没有收到包

```bash
sudo tcpdump -ni any udp port 6066 -c 20
```

手机连的时候如果这里刷出包，说明包到了 Pi，问题在服务端；
如果一条都没有，说明包没到 Pi，问题在路由器/光猫/ISP。

---

## 4. CGNAT：端口转发无解的情况

如果路由器 WAN 口拿到的是 `100.64.x.x` – `100.127.x.x`（RFC 6598，运营商级 NAT），
**任何端口转发都不会生效**，因为公网 IP 是几百户共用的。

识别方法：

```bash
curl -4 -s ifconfig.me; echo        # 公网看到你的地址
# 对比路由器 WAN 口地址，二者不同 → CGNAT
```

解决办法，按优先级：

1. **向 ISP 申请公网 IP**。美国很多 ISP 免费提供（AT&T Fiber 默认就有公网 IPv4），
   有的收 $5–15/月。打电话说 "I need a public IPv4 address for a home server"。
2. **用 Tailscale 等基于 NAT 穿透的组网**，不需要端口转发，
   见 [02-tailscale-fallback.md](02-tailscale-fallback.md)。
3. 用带公网 IPv4 的 VPS 做中继（成本更高、延迟更大，不推荐）。

---

## 5. 端口被占用 / 想换端口

```bash
# 看 6066 是不是被别的程序占了
sudo ss -lunp | grep 6066

# 换端口（三处要同步改：Pi、路由器、客户端配置）
sudo hvctl set-port 443
```

> 在中国大陆，**UDP 443** 通常比 6066 更不容易被干扰（看起来像 QUIC）。
> 端口选择策略见 [03-china-network.md](03-china-network.md)。

---

## 6. 检查清单

- [ ] 路由器 WAN 口是公网 IP（不是 10/192.168/100.64 开头）
- [ ] 转发规则协议是 **UDP**
- [ ] 外部端口 = `HV_LISTEN_PORT`（默认 6066）
- [ ] 内部 IP = 树莓派当前的局域网 IP，且已做 DHCP 保留
- [ ] 树莓派本机防火墙（ufw/firewalld）放行了该 UDP 端口
- [ ] 手机在**移动数据**下测试通过（不要在同一个 Wi-Fi 下测，会走内网直连，测不出转发是否生效）
- [ ] `sudo hvctl doctor` 全部通过
