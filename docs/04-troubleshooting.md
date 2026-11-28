# 故障排查手册

先跑一遍体检，90% 的问题它会直接指出来：

```bash
sudo hvctl doctor
```

下面的表按「你看到的现象」组织。

---

## A. 安装阶段

### `Run as root: sudo ./install.sh`

```bash
sudo ./install.sh
# 不要用 sh install.sh；也不要 sudo bash -c 'cd ...'
```

### `systemd not found`

在 Docker、WSL、chroot 里跑会这样。本脚本需要**真正的 systemd 主机**
（Raspberry Pi OS / Debian / Ubuntu 都可以）。

### `Could not load the 'wireguard' kernel module`

内核太老（< 5.6）或模块没装。

```bash
uname -r                      # 需要 5.6+，Pi OS Bookworm 是 6.6
sudo apt update && sudo apt full-upgrade -y
sudo reboot
```

Pi OS Bullseye（内核 5.10）其实也可以用，但建议直接上 Bookworm。

### `E: Unable to locate package wireguard-tools`

```bash
sudo apt update
sudo apt install -y wireguard-tools
```

如果还是找不到，检查 `/etc/apt/sources.list` 里的发行版代号是否写错。

### 安装卡在 `apt-get update`

树莓派在国内/网络不好的时候 apt 会慢。可以先手动跑一遍
`sudo apt update` 看报错，或者用 `--skip-apt`：

```bash
sudo apt install -y wireguard-tools qrencode
sudo ./install.sh --skip-apt
```

### 安装提示 `The tunnel failed to start`

安装脚本会把 `journalctl` 最后 30 行打出来，对照下面 B 节。

### 装完想改配置，但重跑 `./install.sh` 没生效

这是**有意的**：配置已存在时不会被覆盖。要么直接编辑
`/etc/homevpn/homevpn.env` 后 `sudo hvctl restart`，要么：

```bash
sudo ./install.sh --reset-config    # 会重新生成密钥，客户端要重新下发
```

---

## B. 服务起不来

### `wg-quick: command not found`

```bash
sudo apt install -y wireguard-tools
sudo systemctl restart homevpn@wg0
```

### `RTNETLINK answers: Operation not permitted`

不是 root，或者内核没有 WireGuard。用 `sudo`；确认 `lsmod | grep wireguard`
或 `sudo modprobe wireguard` 有输出。

### `wg-quick: wg0: cannot find config`

```bash
ls -l /etc/wireguard/wg0.conf
sudo ./install.sh          # 会重建（已存在则不覆盖）
```

### `Address already in use` / 接口已存在

上次没退干净：

```bash
sudo wg-quick down wg0 2>/dev/null || sudo ip link del wg0
sudo systemctl restart homevpn@wg0
```

### 服务反复重启

```bash
sudo journalctl -u homevpn@wg0 -n 100 --no-pager
systemctl status homevpn@wg0
```

常见原因：`wg0.conf` 被手工改坏（缺少 `PrivateKey`、`Address`）、
端口被别的程序占用（`sudo ss -lunp | grep 6066`）。

### 开机不自动启动

```bash
sudo systemctl enable homevpn@wg0
sudo systemctl is-enabled homevpn@wg0     # 应输出 enabled
```

---

## C. 客户端连不上（握手 never）

按这个顺序查，90% 卡在前面两步：

### 1. 路由器转发对不对

- 协议必须是 **UDP**；
- 外部端口 = 内部端口 = `HV_LISTEN_PORT`（默认 6066）；
- 内部 IP 是**树莓派当前的**局域网 IP（`hostname -I` 确认）；
- 规则已启用、已保存、必要的话重启了路由器的防火墙服务。

### 2. 是不是在同一个 Wi-Fi 下测的

在同一个局域网里测，流量走内网直连，**测不出端口转发是否生效**。
换手机移动数据测。

### 3. 包到底有没有到 Pi

```bash
sudo tcpdump -ni any udp port 6066 -c 20
```

- 有包 → 问题在 Pi：`sudo hvctl doctor`，看防火墙、转发、服务；
- 没包 → 问题在路由器/光猫/ISP：回到第 1 步，或看
  [01-port-forwarding.md](01-port-forwarding.md) 的双 NAT / CGNAT 部分。

### 4. 公网 IP 到底是不是公网

```bash
curl -4 -s ifconfig.me; echo
```

拿这个地址和你路由器 **WAN 口**地址比：

- 相同 → 单层 NAT，好办；
- 路由器 WAN 是 `100.64.x.x`–`100.127.x.x` → **CGNAT，端口转发无解**，
  见 [02-tailscale-fallback.md](02-tailscale-fallback.md)。

### 5. 树莓派自己的防火墙

```bash
sudo ufw status
sudo firewall-cmd --list-all 2>/dev/null
sudo nft list ruleset | head -50
```

ufw 要 `sudo ufw allow 6066/udp`（安装脚本会问你要不要放行）。

### 6. 客户端配置里的 Endpoint 是不是过期了

家里 IP 变了、或者填了内网 IP：

```bash
sudo hvctl list                      # 看每个客户端的状态
grep Endpoint /etc/wireguard/clients/phone.conf
curl -4 -s ifconfig.me; echo         # 对比当前公网 IP
```

不一致就：

```bash
sudo hvctl set-endpoint <新IP或域名>
sudo hvctl remove-client phone && sudo hvctl add-client phone
```

---

## D. 连上了但上不了网

### 1. `AllowedIPs` 不对

客户端 `.conf` 里应该是：

```ini
AllowedIPs = 0.0.0.0/0
```

如果只有 `10.66.66.0/24`，那就只能访问隧道的另一头。

### 2. 服务端 NAT 没起来

```bash
sudo iptables -t nat -S | grep MASQUERADE
sudo nft list ruleset | grep -i masquerade
```

没有输出：

```bash
sudo hvctl restart
sudo journalctl -u homevpn@wg0 -n 30 --no-pager
```

### 3. IP 转发关了

```bash
cat /proc/sys/net/ipv4/ip_forward      # 必须是 1
sudo sysctl -w net.ipv4.ip_forward=1
```

永久生效：确认 `/etc/sysctl.d/99-homevpn.conf` 存在且 `sysctl --system` 无报错。

### 4. DNS 不工作

```bash
# 在客户端上
nslookup google.com 1.1.1.1
```

不返回 → 试 `DNS = 8.8.8.8`；或干脆去掉 `DNS =` 那一行，用本地 DNS。

### 5. 只有部分网站打不开

大概率是 MTU，见 E 节。

---

## E. 能连但很慢 / 大文件卡住

### 先分清是「慢」还是「卡」

- **慢**：所有东西都慢，速度稳定 → 跨境带宽/晚高峰问题，见
  [03-china-network.md](03-china-network.md)；
- **卡**：小网页能开，大文件/视频/SSH 卡死 → **MTU 问题**。

### MTU 修复

```bash
# Pi 上
sudo sed -i 's/^HV_MTU=.*/HV_MTU=1380/' /etc/homevpn/homevpn.env
sudo hvctl restart
sudo hvctl remove-client phone && sudo hvctl add-client phone
```

依次试 `1420 → 1380 → 1360 → 1280`。

### 测一下隧道本身的吞吐

在树莓派上装个 iperf3 服务端，手机/电脑上用 iperf3 客户端连隧道 IP：

```bash
sudo apt install -y iperf3
iperf3 -s                       # Pi 上
# 客户端（连着 VPN）：
iperf3 -c 10.66.66.1 -P 4
```

- 结果接近 1 Gbps → 隧道没问题，慢在网络出口；
- 结果只有几十 Mbps → 检查 Pi 的 CPU 是否被别的服务占满（`htop`）。

---

## F. 客户端管理

### 手机重装，配置丢了

```bash
sudo hvctl qr phone            # 二维码还在
sudo hvctl show phone          # 或者直接打印文本
```

### 想加第二个设备

```bash
sudo hvctl add-client tablet
```

每个客户端独立密钥、独立隧道 IP，互不影响。

### 想让某个客户端失效

```bash
sudo hvctl remove-client phone    # 立即生效，无需重启
```

### 客户端太多，IP 用完了

`10.66.66.0/24` 除服务器占 `.1` 外可用 253 个。用完就换网段：

```bash
sudo ./install.sh --reset-config --lan-cidr 10.88.0.0/24
# 所有客户端需要重新生成
```

### 想查谁在用什么速度

```bash
sudo hvctl list                 # 每个客户端的握手时间 + 累计流量
watch -n 2 'sudo wg show'       # 实时速率
```

---

## G. 日志与调试

```bash
# 服务日志
sudo journalctl -u homevpn@wg0 -n 100 --no-pager
sudo journalctl -u homevpn@wg0 -f

# WireGuard 状态
sudo wg show
sudo wg show wg0 dump
sudo wg show wg0 latest-handshakes

# 抓包（看握手是否到达）
sudo tcpdump -ni any udp port 6066 -c 50

# 路由
ip route
ip rule
ip -br addr

# 内核模块
lsmod | grep wireguard
modinfo wireguard | head
```

---

## H. 实在搞不定：收集这些信息求助

```bash
{
  echo "### uname"; uname -a
  echo "### os"; cat /etc/os-release
  echo "### hvctl status"; sudo hvctl status 2>&1
  echo "### doctor"; sudo hvctl doctor 2>&1
  echo "### wg"; sudo wg show 2>&1
  echo "### env"; sudo cat /etc/homevpn/homevpn.env
  echo "### service"; systemctl status homevpn@wg0 --no-pager 2>&1
  echo "### journal"; sudo journalctl -u homevpn@wg0 -n 50 --no-pager 2>&1
  echo "### ip"; ip -br addr; ip route
  echo "### forward"; cat /proc/sys/net/ipv4/ip_forward
  echo "### nat"; sudo iptables -t nat -S 2>/dev/null | head -20
} > /tmp/homevpn-debug.txt 2>&1
```

**注意**：这个文件里包含 `wg0.conf` 的路径和你的公网 IP，
但**不包括**私钥（`cat /etc/homevpn/homevpn.env` 只有配置项）。
分享前自己再看一遍。
