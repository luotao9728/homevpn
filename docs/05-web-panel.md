# Web 管理面板

浏览器里管理 HomeVPN：查看在线状态、添加/删除用户、下载每个用户的二维码和配置文件。
**默认端口 6067。**

```
http://10.0.0.105:6067/
```

---

## 安装

安装 WireGuard 服务时一起装（推荐）：

```bash
sudo ./install.sh --with-web
```

已经装过的话，之后再加：

```bash
sudo hvctl web enable
```

安装时会要求你确认；如果走 `--yes` 无人值守，只有显式加 `--with-web` 才会安装面板。

装完会打印用户名和**随机生成的密码**：

```
  Web panel         : http://10.0.0.105:6067/  (user: admin)
     Generated password: k7Qm2xR9tLp4Wn8ZbY3c
```

密码写在 `/etc/homevpn/web.env`（权限 `0640`，属组 `homevpn`），随时可查：

```bash
sudo cat /etc/homevpn/web.env
```

改密码：

```bash
sudo hvctl web reset-password          # 交互输入，或回车生成随机密码
echo 'my-new-password' | sudo hvctl web reset-password   # 脚本化
```

---

## 能做什么

| 功能 | 说明 |
| --- | --- |
| **看服务器状态** | 隧道是否运行、监听端口、公网 IP、服务器公钥、隧道网段、MTU、内存占用 |
| **看在线用户** | 每个用户的隧道 IP、在线/离线、最后握手时间、上下行流量、来源地址 |
| **添加用户** | 填个名字 → 立刻弹出二维码和完整配置，可直接下载 |
| **删除用户** | 立即吊销密钥，同时从运行中的接口和配置文件移除，无需重启 |
| **下载二维码** | 每个用户一行一个按钮，下载 `名字-qr.png` |
| **下载配置文件** | 下载 `名字.conf`，拖进 WireGuard 客户端即可 |
| **自动刷新** | 页面每 5 秒刷新一次状态；切回标签页时立即刷新 |

界面是深色/浅色自适应、手机也能用的单页应用，**没有任何外部依赖**（没有 CDN、没有字体请求、不联网加载任何资源）。

---

## 安全设计

这个面板能创建和吊销 VPN 密钥，属于敏感操作，所以按下面的方式做：

### 1. 面板进程不以 root 运行

`homevpn-web.service` 用专门的 `homevpn` 系统用户（`nologin`、无家目录）跑 Python。
它**不能直接读写** `/etc/wireguard/`。

### 2. 提权只开放一个脚本

需要 root 的操作（生成密钥、改 `wg0.conf`、`wg set`）通过
`/etc/sudoers.d/homevpn-web` 授权，**只允许一个脚本、无密码、别的什么都不行**：

```
homevpn ALL=(root) NOPASSWD: /opt/homevpn/scripts/web-helper.sh
```

这个 helper 只接受 5 个固定操作（`status` / `list` / `add` / `remove` / `conf`），
并且对客户端名字做**两次**校验（Python 一次、shell 一次），正则相同：

```
^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$
```

不允许斜杠、不允许 `..`、不允许空格和分号 —— 名字永远不可能逃出
`/etc/wireguard/clients/`。

### 3. 认证与 CSRF

- HTTP Basic 认证，用户名密码用**常量时间比较**（`hmac.compare_digest`），不会被计时攻击试探；
- 连续 8 次失败锁定该 IP 5 分钟（防暴力破解）；
- 所有修改类请求（创建/删除）必须带 `X-HomeVPN: 1` 请求头。跨站表单无法设置自定义头，
  而浏览器发跨域请求前会先做 CORS 预检 —— 本服务**从不同意**任何跨域请求，所以 CSRF 无从下手。

### 4. 其他

- 响应头带 `X-Content-Type-Options: nosniff`、`Referrer-Policy: no-referrer`、`Cache-Control: no-store`；
- systemd 沙箱：`ProtectSystem=full`、`ProtectHome`、`ProtectKernelTunables`、
  `RestrictAddressFamilies`、`SystemCallFilter=@system-service`、`UMask=0027`；
- 内存限制 `MemoryMax=128M`，实际占用约 25 MiB（这一项是**面板自己**的占用，和隧道无关）；
- 配置文件权限 `0640`（只有 root 和面板用户可读）。

### 5. 关于「服务占用内存」

面板里那一行**显示 `—` 或「无用户态进程」是正常的**，不是故障。

`homevpn@wg0.service` 是 `Type=oneshot`：它执行 `wg-quick up wg0` 把接口配好，
然后**进程立即退出**。隧道真正的状态（密钥、peer 表、队列、加解密）都在**内核**里。
`systemctl show -p MemoryCurrent` 统计的是 cgroup 里活着的进程，没有进程时返回
`[not set]`。

面板把这种情况明确区分为三种状态，不会把它们混成同一个 `0`：

| 显示 | 含义 |
| --- | --- |
| 无用户态进程（内核态） | 正常的 oneshot 情况，隧道在内核中运行 |
| 不可用 | 本机未启用 cgroup 内存统计 |
| `12.00 MiB` 之类的数值 | 单元确实有常驻进程（异常情况，值得关注） |

所以「看不到数字」恰恰说明**没有常驻内存开销**，这正是这个方案占用极小、
不影响 Pi 上其他服务的原因。想验证实际开销，看整机：

```bash
free -h                    # 前后对比 available
sudo slabtop -o | head     # 内核 slab，隧道只占几 KB
```

### 6. 还没做的（自己按需加）

- **没有开 HTTPS**。默认是 HTTP，密码在局域网内明文传输。
  如果要从公网访问，**必须**先配 TLS，见下一节。
- **没有细粒度权限**：只有「全权限管理员」一个角色。

---

## 从公网访问（谨慎）

默认面板监听 `0.0.0.0:6067`，即局域网内可直接访问。**不建议**直接把它暴露到公网。

如果确实需要，按风险从低到高选：

### 方案 A：先连 VPN，再访问面板（推荐）

连上 WireGuard 后，面板在隧道内网里也能访问：

```
http://10.66.66.1:6067/
```

这样面板完全不接触公网，是最安全的用法。

### 方案 B：用 SSH 隧道（不开任何端口）

```bash
ssh -L 6067:localhost:6067 luotao@10.0.0.105
# 然后在自己电脑上打开 http://localhost:6067/
```

### 方案 C：配 TLS 后反向代理（需要公网访问时）

面板支持直接加载证书：

```bash
sudo nano /etc/homevpn/web.env
```

```ini
WEB_TLS_CERT=/etc/ssl/homevpn/fullchain.pem
WEB_TLS_KEY=/etc/ssl/homevpn/privkey.pem
```

```bash
sudo hvctl web disable && sudo hvctl web enable   # 或 systemctl restart homevpn-web
```

证书可以用 Let's Encrypt（需要域名）或自签（浏览器会警告）。
配好之后是 `https://`，端口不变。

> ⚠️ 即使配了 TLS，把管理面板直接暴露在公网仍有风险（零日漏洞、密码泄露）。
> 更稳妥的是放在 Cloudflare Tunnel / Tailscale 后面，或者干脆只用方案 A。

---

## 常用命令

```bash
sudo hvctl web status           # 状态、URL、用户名、内存占用
sudo hvctl web url              # 只打印 URL
sudo hvctl web enable           # 安装并启动（可加 --port 6067）
sudo hvctl web disable          # 停止并移除 unit，配置保留
sudo hvctl web reset-password   # 改密码
```

---

## 端点一览

| 方法 | 路径 | 作用 |
| --- | --- | --- |
| GET | `/` | 管理页面（无需认证即可加载，之后浏览器弹认证框） |
| GET | `/healthz` | 健康检查，返回 `ok` |
| GET | `/api/status` | 服务器状态 |
| GET | `/api/clients` | 客户端列表 |
| POST | `/api/clients` | 创建客户端，body `{"name":"phone","dns":"1.1.1.1"}` |
| DELETE | `/api/clients/<name>` | 删除客户端 |
| GET | `/api/clients/<name>.conf` | 下载配置文件 |
| GET | `/api/clients/<name>.png` | 下载二维码 PNG |

除 `/` 和 `/healthz` 外都需要认证；`POST`/`DELETE` 还需要 `X-HomeVPN: 1` 头。

命令行调试：

```bash
curl -u admin:你的密码 http://10.0.0.105:6067/api/status | python3 -m json.tool

curl -u admin:你的密码 -H 'X-HomeVPN: 1' -H 'Content-Type: application/json' \
     -d '{"name":"test"}' http://10.0.0.105:6067/api/clients
```

---

## 排障

| 现象 | 原因 | 解决 |
| --- | --- | --- |
| 浏览器一直弹认证框 | 密码错 | `sudo cat /etc/homevpn/web.env` 看真实密码 |
| 页面能开，但数据区报错 | helper 提权失败 | `sudo journalctl -u homevpn-web -n 30` 看 `sudo` 报错；确认 `/etc/sudoers.d/homevpn-web` 存在 |
| `web panel failed to start` | 端口被占 / 配置无效 | `sudo journalctl -u homevpn-web -n 30 --no-pager`；`ss -ltnp \| grep 6067` |
| 创建用户报 `invalid name` | 名字含非法字符 | 只用字母数字和 `. _ -`，最长 32 |
| 二维码下载 500 | 缺 qrencode | `sudo apt install -y qrencode` |
| 改了端口连不上 | 只改了配置没重启 | `sudo systemctl restart homevpn-web` |

调试模式（把每个请求打到 stderr）：

```bash
sudo systemctl edit homevpn-web
# [Service]
# ExecStart=
# ExecStart=/usr/bin/python3 /opt/homevpn/web/homevpn-web.py --verbose
```

---

## 与命令行并存

面板和 `hvctl` 操作的是**同一套** `/etc/wireguard/` 数据，可以混用：
在网页里加的客户端，`sudo hvctl list` 立刻能看到；反过来也一样。
两边都通过 `hvctl` 的实现来改配置，不存在两套逻辑。
