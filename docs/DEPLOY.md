# SIMOps 部署手册（照抄版）

> 目标：把这套东西搬到**任意一台新服务器**上，全程照抄命令即可。
> 部署日期基准：2026-12-10（数据/网页/切卡）；2026-12-13 补入语音（SIP 通话），实测打通；
> **2026-12-14 升级为"插上模块就全自动"（§3.7）并补齐离线包刷新（§10.7）**
> 验证环境：Debian 13 (trixie) / PostgreSQL 17 / Python 3.13 / Asterisk 22 + chan_quectel

---

## 0. 先搞清楚有几台机器、各自装什么

| 角色 | 干什么 | 必装？ | 本次环境 |
|---|---|---|---|
| **中心** | 跑 API + 网页 + 数据库 | ✅ 必装 | 192.168.1.40 (ast-center) |
| **边缘** | 插 EC20/EC25 模块的机器，自动发现模块、切卡、收发短信 | ✅ 必装 | 192.168.31.74 (Wyse) |
| **卡库** | 接 SIMtrace2 + CCID 读卡器，做远端换卡 | 🔶 可选（不接卡池就不装） | 192.168.1.10 (PVE) |

三者的关系：

```
        ┌─────────────────────────────┐
        │  中心 192.168.1.40:8443     │
        │  API + 网页 + PostgreSQL     │
        └───────▲───────────────▲──────┘
                │ 上报心跳/切卡  │ 下发任务
        ┌───────┴──────┐  ┌─────┴────────┐
        │ 边缘 Wyse      │  │ 边缘(其它站点) │
        │ agent.py      │  │  agent.py     │
        └───────┬──────┘  └──────────────┘
                │ 卡池换卡时（可选）走 remsim
        ┌───────┴─────────────────────────┐
        │ 卡库 192.168.1.10               │
        │ osmo-remsim server(9997/9998)   │
        │ osmo-remsim bankd + 读卡器      │
        └─────────────────────────────────┘
```

---

## 1. 文件清单：要从仓库拷哪些

### 1.1 中心服务器（7 类，缺一不可）

| 仓库里的文件 | 拷到目标机的位置 | 作用 |
|---|---|---|
| `simops/central/app.py` | `/opt/simops/app.py` | 主 API（切卡、短信、分配、网页接口） |
| `simops/central/app_ext.py` | `/opt/simops/app_ext.py` | SIP 分机 / 短信外推扩展 |
| `simops/central/rbac.py` | `/opt/simops/rbac.py` | **账号/角色/权限/站点隔离**（2026-12-15 新增，缺了 app.py 直接起不来） |
| `simops/central/mcc.py` | `/opt/simops/mcc.py` | ICCID→国家识别（读本地映射表） |
| `simops/central/cdr_ingest.py` | `/opt/simops/cdr_ingest.py` | **通话记录采集**：把 Asterisk 的 CDR 灌进 `calls` 表（缺了界面"通话记录"永远是空的） |
| `simops/central/requirements.txt` | `/opt/simops/requirements.txt` | pip 依赖清单 |
| `simops/central/cert-letsencrypt.sh` | `/opt/simops/cert-letsencrypt.sh` | **免费域名签真证书**：让客户端不装 CA 也能连 TLS（交付必做，见 §4.8 步骤 0） |
| `simops/PITFALLS.md` | — | **历次踩坑总表**（部署/改动前对照自查，持续追加） |
| `simops/CLIENT-SETUP.md` | — | **客户手机设置指南**（可直接转发客户，见 §14.9） |
| `simops/ACCESS.md` | — | **账号/角色/权限/站点隔离/客户下发说明**（RBAC，2026-12-15 上线） |
| `simops/ui/index.html`<br>`simops/ui/app.js`<br>`simops/ui/style.css` | `/opt/simops/ui/` | 网页三个文件（一个都不能少） |
| `simops/db/schema.sql` | 任意位置，执行一次即可 | 建库建表（19 张表 + 2 视图，**幂等可重复执行**） |
| **数据文件** `mcc_map.json` | `/opt/simops/data/mcc_map.json` | **ICCID 国家映射表，缺了国家分类就不工作** |

> ⚠️ `mcc_map.json` 不在 git 里（是下载生成的数据文件）。
> 两种拿法：
> 1. 从老服务器直接拷：`scp 老服务器:/opt/simops/data/mcc_map.json /opt/simops/data/`
> 2. 重新生成（见 §2.5），需要 `simops/db/build_mcc_map.py` 和原始包 `mcc-mnc-list.raw.json`

### 1.2 边缘服务器（必装 3 个 + 要打电话再加 5 个）

| 仓库里的文件 | 拷到目标机的位置 | 作用 |
|---|---|---|
| `simops/edge/agent.py` | `/opt/simops/agent.py` | 边缘代理（发现模块、切卡、短信） |
| `simops/edge/voice_auto.py` | `/opt/simops/voice_auto.py` | **插上就自动开 UAC + 补 quectel.conf 段**（缺了就只能收短信，见 §3.7） |
| `simops/edge/config.example.json` | `/etc/simops/agent.json` | 配置（**拷完必须改**，见 §3.2） |
| `simops/edge/simops-agent.service` | `/etc/systemd/system/simops-agent.service` | systemd 单元 |

**要用这张卡打电话，还要这 5 个（详见 §4）**：

| 仓库里的文件 | 拷到目标机的位置 | 作用 |
|---|---|---|
| `simops/asterisk/edge-pjsip.conf` | `/etc/asterisk/pjsip.conf` | 站点 Asterisk：向中心注册 + 分机端点 |
| `simops/asterisk/edge-extensions.conf` | `/etc/asterisk/extensions.conf` | 站点拨号计划（互拨 / 外呼 / 来电） |
| `simops/edge/quectel.conf.example` | `/etc/asterisk/quectel.conf` | chan_quectel（EC20 语音通道）配置 |
| `simops/edge/simops-quectel-port.sh` | `/usr/local/bin/` | 端口漂移自愈（配合 `.timer` 每分钟跑） |
| `simops/edge/simops-quectel-watchdog.sh` | `/usr/local/bin/` | 挂断后状态卡 `Dialing` 的自动复位（配合 `.service`） |

> ⚠️ 边缘机**必须装 `curl`**：Asterisk 的 `CURL()` 函数靠外部 curl 二进制，
> 缺了它 → 查不到"分机绑了哪个模块" → 所有外呼秒挂（日志 `Congestion` / `603`）。

### 1.3 可选：卡库（接 SIMtrace2 换卡才需要）

| 内容 | 说明 |
|---|---|
| `osmo-remsim-server` / `osmo-remsim-bankd` | 二进制，**源码编译**安装（不在本仓库），参考 `simops/bankd/DEPLOY-POOL.md` |
| `simops/bankd/mkslots.py` | 生成 `bankd_pcsc_slots.csv`（读卡器↔卡位映射） |
| `simops/bankd/cardscan.py` + `simops-cardscan.service` | 周期扫描卡库里有哪些卡 |
| `simops/edge/osmo-remsim-client@.service` | 边缘侧 client 单元模板（本次新增，仓库里在 `simops/edge/`） |

### 1.4 Asterisk 配置（要打电话才需要，见 §4）

| 仓库里的文件 | 用途 |
|---|---|
| `simops/asterisk/center-pjsip.conf` | 中心 transport（UDP+TCP 56060）、站点中继、兜底坐席 |
| `simops/asterisk/center-extensions.conf` | 中心拨号计划（外呼下发 / 来话分流） |
| `simops/asterisk/edge-pjsip.conf` | 站点 Asterisk（注册中心 + 分机端点） |
| `simops/asterisk/edge-extensions.conf` | 站点拨号计划 |
| `simops/edge/quectel.conf.example` | chan_quectel 配置模板 |
| `simops/edge/simops-quectel-port.sh`<br>`simops/edge/simops-quectel-watchdog.sh` | 端口/状态自愈脚本 |
| `simops/asterisk/edge-cdr.conf`、`edge-logger.conf` | 站点通话记录（可选） |
| `simops/edge/install-edge-asterisk.sh`、`simops/pve/install-center-asterisk.sh` | 一键安装脚本（仅装软件，配置文件仍按 §4 放） |

> `pjsip_accounts.conf`（真人分机）**不用从仓库拷**——由中心 API 生成：
> 网页上「SIP 配置」页点「下发到 Asterisk」，或 `POST /v1/ui/sip/accounts/apply`。

---

## 2. 中心服务器部署（10 步）

> 下面命令**全在中心机上执行**（用 root 或 sudo）。
> 本次环境是 192.168.1.40，换机器时把 IP、token 换掉即可。

### 2.1 装系统依赖

```bash
apt-get update
apt-get install -y python3 python3-venv python3-pip postgresql postgresql-client curl
```

### 2.2 建库建用户

```bash
sudo -u postgres psql <<'SQL'
create role simops login password 'simops';
create database simops owner simops;
SQL
```

### 2.3 建表（把 schema.sql 拷过来执行）

```bash
# 把仓库里的 simops/db/schema.sql 拷到本机，例如 /tmp/schema.sql
sudo -u postgres psql -d simops -f /tmp/schema.sql
```

验证（应输出 19）：

```bash
sudo -u postgres psql -d simops -tAc "select count(*) from pg_tables where schemaname='public'"
```

> 这份 schema.sql 是**幂等**的：执行一次、两次、三次都不会报错，
> 以后加表了重新导一次覆盖即可，不会把已有数据搞坏。

> ⚠️ **以 `postgres` 身份导入时必须授权**（2026-12-14 云上踩过：接口全 500，
> journalctl 里是 `InsufficientPrivilege: permission denied for table modems`）。
> 新版 `schema.sql` 末尾已自带这段，老版本手工补一次：
>
> ```bash
> sudo -u postgres psql -d simops -c "grant all on schema public to simops;
>   grant all on all tables in schema public to simops;
>   grant all on all sequences in schema public to simops;
>   alter default privileges in schema public grant all on tables to simops;
>   alter default privileges in schema public grant all on sequences to simops;"
> ```

### 2.4 建 venv 装依赖

```bash
mkdir -p /opt/simops
cp simops/central/requirements.txt /opt/simops/
python3 -m venv /opt/simops/venv
/opt/simops/venv/bin/pip install -U pip
/opt/simops/venv/bin/pip install -r /opt/simops/requirements.txt
```

### 2.5 放代码和数据文件

```bash
# 代码
cp simops/central/app.py simops/central/app_ext.py simops/central/rbac.py simops/central/mcc.py simops/central/cdr_ingest.py /opt/simops/
# 网页
mkdir -p /opt/simops/ui
cp simops/ui/index.html simops/ui/app.js simops/ui/style.css /opt/simops/ui/
# 国家映射表（关键！）
mkdir -p /opt/simops/data
scp 老服务器:/opt/simops/data/mcc_map.json /opt/simops/data/
```

如果要从零重建映射表（需要能上 unpkg）：

```bash
cd /opt/simops/data
curl -L -o mcc-mnc-list.raw.json https://unpkg.com/mcc-mnc-list/mcc-mnc-list.json
# 从仓库拷 simops/db/build_mcc_map.py 过来
/opt/simops/venv/bin/python build_mcc_map.py
# 自检输出里应该有：89852122407184815510 -> 8985212 HK / CMHK
```

### 2.6 生成 token（网页登录用）

```bash
openssl rand -hex 16
```

记下来，形如 `b35d55ff18dac23023393a1b606325d2714b5a847a105756`。

### 2.7 写 systemd 单元

```bash
cat >/etc/systemd/system/simops-api.service <<'UNIT'
[Unit]
Description=SIMOps control plane (FastAPI)
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/simops
Environment=DATABASE_URL=postgresql://simops:simops@127.0.0.1:5432/simops
Environment=SIMOS_TOKEN=把第二步生成的 token 粘这里
Environment=UI_DIR=/opt/simops/ui
Environment=OTP_SPOOL=/var/spool/simops-otp
ExecStart=/opt/simops/venv/bin/uvicorn app:app --host 0.0.0.0 --port 8443
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT

mkdir -p /var/spool/simops-otp
systemctl daemon-reload
```

### 2.8 启动

```bash
systemctl enable --now simops-api
systemctl status simops-api
```

### 2.9 验证（三条都要过）

```bash
# 1) 服务活着
systemctl is-active simops-api           # 期望：active

# 2) 接口能通（token 用自己的）
curl -s -H "Authorization: Bearer 你的token" http://127.0.0.1:8443/v1/ui/modems
# 期望：JSON 数组

# 3) 网页能打开
curl -s -o /dev/null -w "%{http_code}\n" http://127.0.0.1:8443/ui/    # 期望：200
```

### 2.10 浏览器访问

```
http://<中心IP>:8443/ui/?t=<token>
```

例如 `http://192.168.1.40:8443/ui/?t=b35d55ff...`

---

## 3. 边缘服务器部署（6 步）

> 在插模块的机器上执行（本次是 Wyse 192.168.31.74）。

### 3.1 装依赖

```bash
apt-get update
apt-get install -y python3 python3-pip curl
pip3 install requests          # agent 需要；其余只用标准库
```

> `curl` 现在也建议装上：只在"要打电话"时才必需（Asterisk 的 `CURL()` 靠它），
> 但装了不影响什么，省得后面拨号全挂再回头查。

### 3.2 放 agent 和配置

```bash
mkdir -p /opt/simops /etc/simops
cp simops/edge/agent.py /opt/simops/
chmod +x /opt/simops/agent.py
cp simops/edge/config.example.json /etc/simops/agent.json
chmod 600 /etc/simops/agent.json
```

**改 `/etc/simops/agent.json`（必须改这几处）**：

```json
{
  "site": "WYSE1",                              // 站点名，边缘机之间不能重名
  "country": "ZZ",                              // 站点国家（卡国家由 ICCID 自动识别）
  "central": "http://192.168.1.40:8443",        // ← 改成你的中心地址
  "token": "<粘第二步的 token>",                 // ← 改成你的 token
  "remsim": {
    "server_host": "192.168.1.10",              // 不接卡池就整段删掉
    "server_port": 9998,
    "rest_port": 9997,
    "client_bin": "/usr/local/bin/osmo-remsim-client-shell",
    "event_script": "/usr/local/libexec/remsim-cardem.sh",
    "bank_map": { "B-PVE1": 1 }                 // simops 的 bank_id → remsim 的 bankId
  },
  "modems": [
    { "imei": "860588043469629", "id": "WYSE1-01", "client_id": 101, "client_slot": 0 },
    { "imei": "867383055593083", "id": "WYSE1-02", "client_id": 102, "client_slot": 0 }
  ]
}
```

> `imei` 填模块背面/AT 查询到的 IMEI。**只填 imei 也行**，其余字段 agent 会自己探测。
> 不接卡池（remsim）的话，把 `remsim` 整段和 `client_id/client_slot` 删掉。

**`/etc/simops/site.env`（装 Asterisk 时安装脚本读它，务必先写好）**

| 变量 | 作用 | 换机器时必须改 |
|---|---|---|
| `SITE` | 站点名，必须等于中心 `pjsip.conf` 里的 `edge-<SITE>` 和网页上的站点 ID | 是 |
| `CENTER_HOST` / `CENTER_PORT` | 中继注册到哪（中心 Asterisk） | 是 |
| `CENTER_API` | 拨号计划里 `CURL()` 查"这个分机绑了哪块模块"用，形如 `http://中心IP:8443` | 是 |
| `CENTER_TOKEN` | 中心 API token（`/root/.simops-token`） | 是 |
| `SIP_PASS` | 站点中继口令（中心 `/root/.center-info` 里那条 `SIP_PASS`） | 是 |
| `MODEMS` | 首次安装时写进 `quectel.conf` 的模块段；之后由 `voice_auto.py` 自动补 | 否 |

> `CENTER_API` / `CENTER_TOKEN` 会被安装脚本替换进 `asterisk/edge-extensions.conf`，
> 写错的表现是：**客户端注册在中心时来电正常，但客户端注册在本站点直拨时**
> 查不到绑定 → `Congestion`（直达场景不工作）。

### 3.3 写 systemd 单元

```bash
cp simops/edge/simops-agent.service /etc/systemd/system/
systemctl daemon-reload
```

单元内容（可直接用仓库那份）：

```ini
[Service]
Type=simple
User=root                       # 需要访问 /dev/ttyUSB*，必须 root
ExecStart=/usr/bin/python3 /opt/simops/agent.py /etc/simops/agent.json
Restart=always
RestartSec=5
StartLimitIntervalSec=0          # 插拔模块时 tty 短暂消失，进程不能因此退出
StandardOutput=append:/var/log/simops-agent.log
StandardError=append:/var/log/simops-agent.log
```

### 3.4 启动

```bash
systemctl enable --now simops-agent
```

### 3.5 验证

```bash
systemctl is-active simops-agent                    # active
tail -n 20 /var/log/simops-agent.log                # 应看到 "已启动 2/2 个口"
curl -s -H "Authorization: Bearer token" http://中心IP:8443/v1/ui/modems   # 应能看到这两个模块
```

### 3.6 调试小抄

```bash
# 只探测模块、不联网（改完配置先跑这个）
sudo python3 /opt/simops/agent.py /etc/simops/agent.json --once

# 直接跟模块说话
sudo python3 - <<'PY'
import os, termios, time
fd = os.open("/dev/ttyUSB3", os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
a = termios.tcgetattr(fd)
a[0]=0; a[1]=0; a[2]=termios.CS8|termios.CREAD|termios.CLOCAL; a[3]=0
a[4]=a[5]=termios.B115200; a[6][termios.VMIN]=0; a[6][termios.VTIME]=0
termios.tcsetattr(fd, termios.TCSANOW, a)
os.write(fd, b"AT+CNUM\r"); time.sleep(2)
print(os.read(fd, 4096))
PY
```

---

### 3.7 插上模块就自动可用（2026-12-14 全自动实测）

**结论：插上去就不用管了。** 从"插 USB"到"能打电话"全链路自动，插卡后通道还会自己重新初始化。

| 环节 | 谁做 | 自动程度 |
|---|---|---|
| 认模块（IMEI/型号/AT口/声卡） | `agent.py discover()` 每 60 秒扫一次 `/dev/serial/by-path` | 全自动 |
| 平台建档 | 心跳 upsert，顺带给一个顺眼的名字 `站点-01/02/03`（`_next_label`） | 全自动 |
| **开 USB 声卡（UAC）** | `voice_auto.ensure_uac()`：读 `AT+QCFG="usbcfg"`，末位是 0 就写 1 + `AT+CFUN=1,1` 重启模块 | 全自动（约 25 秒） |
| **补 chan_quectel 配置段** | `voice_auto.add_section()`：自动写 `[端口ID]` + `uac=1`/`quec_uac=1`/`alsadev`/`audio`/`data` | 全自动 |
| **让新段生效** | `voice_auto.apply()`：`module reload chan_quectel.so` + `quectel restart now <端口ID>` | 全自动（有通话时自动延后） |
| 短信收发 | agent 走自己那一路 AT | 全自动 |
| **插卡后重新初始化** | SIM 从"无"变 `READY` 时，agent 自动 `quectel restart now` | 全自动 |
| 分机绑定（哪个号走哪块模块） | 网页「SIP 配置」拖一下 | 人工，一次 |

关键实现细节（踩过的坑，改代码时别动）：

- **串口分工**：agent 占 `if03`（1.3-port0），chan_quectel 占 `if02`（1.2-port0）。
  两个进程开同一个 tty 会互吃 AT 回显，表现为随机 timeout / 603。
  所以 `discover()` 会给两个字段：`at_link`（agent 用）和 `voice_link`（chan_quectel 用）。
- **`data=` 一定写 by-path 软链**，不写 `/dev/ttyUSBN`：模块重启/换口后 tty 号会漂。
- **UAC 写完必须 `AT+CFUN=1,1` 重启模块**，声卡才会出现；只写配置不重启没用。
- **模块重启后 tty 会重新枚举**，所以 agent 那一轮"跳过接管"，等下一轮扫描再建 worker。
- 同一块模块开 UAC 最多试 3 次（`_TRIED`），避免对着写不进去的固件反复写 flash。
- 有通话时 `apply()` / `restart_device()` 都直接让路，不掐断正在进行的通话。

人工只剩两件（一次性的）：

1. **插卡**（模块没插卡时 `quectel show devices` 是 `Not connec`，插上后 1 分钟内自动变 `Free`）；
2. **把分机绑到模块**：网页「SIP 配置」把分机拖到模块上，拨号才会用它。

想改显示名：端口管理页 → 选中 → **改名**（只改显示，内部 ID 不动）。

> 需要排查时手动跑一次：
> ```bash
> python3 /opt/simops/agent.py /etc/simops/agent.json --selftest   # 看发现结果（含声卡）
> asterisk -rx 'quectel show devices'                              # 看通道状态
> grep -A6 '^\[端口ID\]' /etc/asterisk/quectel.conf                 # 看自动生成的段
> ```

## 4. 语音（SIP 通话）部署（2026-12-13 实测打通）

### 4.0 两条链路，先想清楚走哪条

```
① 客户端注册中心（能远程，但要求中心→站点可回呼）
   Linphone → 中心:56060 → 中继 edge-<站点> → 站点 Asterisk → Quectel 通道 → SIM 拨号

② 客户端注册站点（绕开网络限制，推荐内网使用）
   Linphone → 站点:5060 → 问 API"这分机绑了哪个模块" → Quectel 通道 → SIM 拨号
```

> 站点→中心若是**单向可达**（能注册、回不来），只有 ② 能真正拨出去。判断见 §4.5。

### 4.1 中心 Asterisk（5 步）

**1) 装软件**

```bash
apt-get install -y asterisk curl
systemctl enable --now asterisk
asterisk -rx 'module show like curl' | grep func_curl      # 要有 Running
```

**2) 放 pjsip.conf（改站点名和密码）**

```bash
cp simops/asterisk/center-pjsip.conf /etc/asterisk/pjsip.conf
sed -i 's/edge-SITEA/edge-WYSE1/g' /etc/asterisk/pjsip.conf        # ← 你的站点名
sed -i 's/^password=换成强密码$/password=<强密码>/' /etc/asterisk/pjsip.conf
```

四处关键（全是实测踩过的）：

| 配置 | 少了会怎样 |
|---|---|
| `transport-tcp` 也绑 56060 | Linphone 默认走 TCP → 报"SIP 地址无效" |
| 站点 endpoint 同时有 `auth=` 和 `outbound_auth=` | 只有后者 ⇒ 中心不认对端 REGISTER，一直 401 |
| aor `remove_existing=yes` | `max_contacts=1` 时旧 contact 占着，新注册进不来 |
| aor `qualify_frequency=0` | 探测不到站点就把 contact 标 Unavail → 拨号跳过 → 404 |

**3) 放拨号计划（把 token 换成你的）**

```bash
cp simops/asterisk/center-extensions.conf /etc/asterisk/extensions.conf
TOKEN=<你的 token>
sed -i "s/b35d55ff18dac23023393a1b606325d2714b5a847a105756/$TOKEN/g" /etc/asterisk/extensions.conf
```

> ⚠️ **别用 `sed 's/t=/t=$TOKEN/g'` 这种批量塞法**：`t=` 会命中 `writeprotect=`、
> `agent=` 这些普通配置项，把文件写坏（2026-12-13 的事故就是它）。

**4) 建分机（交给 API 生成，不要手写）**

```bash
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
     http://127.0.0.1:8443/v1/ui/sip/accounts/apply
grep -A3 'type=auth' /etc/asterisk/pjsip_accounts.conf     # 确认没有 realm=* 这行
```

> `realm=*` 会让 Asterisk 用字面量 `*` 算 HA1，而标准客户端用挑战里的 `asterisk` 算
> → 永远对不上 → **所有客户端一律 401**。`app_ext.py` 已修，旧库重新下发一次即可。

**5) 启动 + 验证**

```bash
systemctl restart asterisk
asterisk -rx 'pjsip show transports' | grep -E 'udp|tcp'        # 56060 两个都有
asterisk -rx 'pjsip show endpoints'  | grep -E 'Endpoint:  100' # 能看到 1001/1002
```

### 4.2 站点 Asterisk（7 步）

**1) 装软件（curl 必须有）**

```bash
apt-get install -y asterisk curl
systemctl enable --now asterisk
```

**2) pjsip.conf：三处和中心对齐**

```bash
cp simops/asterisk/edge-pjsip.conf /etc/asterisk/pjsip.conf
sed -i 's/edge-SITEA/edge-<你的站点名>/g'      /etc/asterisk/pjsip.conf
sed -i 's/center\.internal/<中心IP>/g'         /etc/asterisk/pjsip.conf
sed -i 's/^password=换成强密码$/password=<与中心 auth 一致的密码>/' /etc/asterisk/pjsip.conf
```

模板里已经带好 UDP+TCP 两个 transport 和结尾的 `#tryinclude "pjsip_accounts.conf"`（少它分机不加载）。
`from_user` / `contact_user` 必须等于中心 auth 的 username，否则中心看到的联系人名不对。

**3) 分机端点：从中心拷，但要改 context**

```bash
scp 中心IP:/etc/asterisk/pjsip_accounts.conf /tmp/
sed -i 's/^context=from-agent$/context=from-central/' /tmp/pjsip_accounts.conf
install -m 640 -o asterisk -g asterisk /tmp/pjsip_accounts.conf /etc/asterisk/pjsip_accounts.conf
```

> 站点没有 `from-agent` 这个 context，不改的话分机拨号直接 404。
> 同时确认 `pjsip.conf` 结尾有 `#tryinclude "pjsip_accounts.conf"`（只写一次）。

**4) 拨号计划**

```bash
cp simops/asterisk/edge-extensions.conf /etc/asterisk/extensions.conf
```

该文件头注释写了两个坑：判空必须 `Set(CHK=${VAR:0:1})` 再 `GotoIf(${CHK}?a:b)`
（模块 ID 带连字符会被当减号）；同一 exten 里 label 只能出现一次。

**5) chan_quectel 配置**

```bash
cp simops/edge/quectel.conf.example /etc/asterisk/quectel.conf
aplay -l | grep -i android        # 查到 card id，填 alsadev/audio
```

改三处：段名 = **有语音能力**那块模块的 ID；`alsadev` / `audio`；`data=`（先随便填，第 6 步会自动纠正）。

必须 `uac=1` 和 `quec_uac=1` **同时写**：

| 写法 | 结果 |
|---|---|
| 只写 `quec_uac` | 能拨号但**没声音** |
| 只写 `uac` | 设备不就绪，**呼叫 603** |
| 两个都写 | ALSA 正常打开，**200 OK** |

> ⚠️ 一个 Asterisk 实例只能挂**一个**模块；写两个 section 会
> `Skipping device ...: No such file or directory`（路径为空），电话全废。

**6) 端口漂移自愈 + 状态看门狗**

```bash
install -m 755 simops/edge/simops-quectel-port.sh     /usr/local/bin/
install -m 755 simops/edge/simops-quectel-watchdog.sh /usr/local/bin/
install -m 644 simops/edge/simops-quectel-port.service \
              simops/edge/simops-quectel-port.timer \
              simops/edge/simops-quectel-watchdog.service /etc/systemd/system/
sed -i 's/867383055593083/<语音模块的 IMEI>/' /etc/systemd/system/simops-quectel-port.service
systemctl daemon-reload
systemctl enable --now simops-quectel-port.timer simops-quectel-watchdog.service
```

为什么需要这两个：

- EC20 的 `/dev/ttyUSB*` 会随模块重启漂移，`data=` 写死就会失效 → **port** 脚本按 IMEI 找口，改了自动重启设备
- 挂断后 chan_quectel 有时停在 `Dialing` 不回 `Free`（主叫在拨号/早期媒体阶段先挂断时最易触发），下一通 Dial 直接 cause 44 → 中心回 403 → **watchdog** 对**每个模块**独立判断：`quectel show devices` 为 `Dialing/Active` 且 `core show channels` 无 `Quectel/<id>-` 通道，连续 3 次（≈9s）才先发 `AT+CHUP`，仍不回 `Free` 再 `quectel restart now`，恢复后冷却 45s；手动排查用 `simops-quectel-watchdog.sh --check`（打印各模块状态与通道数）
- agent 心跳会把 chan_quectel 状态作为 `qstate` 上报，网页「端口管理 → 模块通道」可看；Installer（`install-edge-asterisk.sh`）和 `simops-update` 都会自动装好并启用该服务，老机器升级后也会补上

**7) 验证**

```bash
asterisk -rx 'pjsip show registrations' | grep reg-center      # Registered
asterisk -rx 'quectel show devices'                            # 状态 Free
asterisk -rx 'pjsip show contacts' | grep -E 'Contact:  100'   # 手机连上后为 NonQual
```

### 4.3 客户端填法（Linphone / Zoiper）

- 注册**站点**（推荐）：服务器 `站点IP:5060`
- 注册**中心**（要远程）：服务器 `中心IP:56060`

| 字段 | 值 |
|---|---|
| 用户名 | `1002` |
| 密码 | 网页「SIP 配置」页该分机显示的那个 |
| 传输 | UDP（TCP 也支持） |
| 编解码 | G.711 A-law |
| ICE / SRTP | 都关掉 |

三个最常见的填错：

1. SIP 地址里填了完整 URI（`sip:1002@ip:port`）→ 只填 `host:port`
2. 端口写成 `56060/UDP` → 协议是单独一项
3. 没关 ICE → 会去 STUN，拿不到候选就报"SIP 地址无效"

### 4.4 通话排障对照表

| 现象 | 含义 | 先查什么 |
|---|---|---|
| "SIP 地址无效" | 端口/协议/格式不对 | 中心是否开了 TCP；地址只写 host:port |
| 注册 401 | 密码或 realm 不对 | `pjsip_accounts.conf` 里不能有 `realm=*` |
| 拨号 404 | 中心找不到可用 contact | aor 的 `qualify_frequency` 是否 0；contact 是否 Unavail |
| 拨号 503 | 被叫分机没有可用 contact | 手机是否掉线 / contact 是否 Unavail |
| 拨号 603 | quectel 设备不就绪 | `quectel show devices` 是否 Free；`uac`+`quec_uac` 是否都写 |
| 秒挂 / 直接回界面 | 拨号计划表达式报错，或没装 curl | 日志搜 `ast_expr2`、`Congestion`；`which curl` |
| 接通没声音 | ALSA 没打开 | `lsof /dev/snd/pcmC*D*p` 有没有 asterisk |
| 第二通必 603 | 设备卡在 Dialing | `systemctl status simops-quectel-watchdog` |

### 4.5 网络前提（很重要）

站点到中心经过 NAT / 策略路由时，常常**只能出、不能进**：站点能注册上来，中心打不回去。

判断：

```bash
# 中心上执行，ping 不通就是单向
ping -c2 站点IP
```

或者是中心一直显示 contact `Unavail`。此时不要硬修中继，直接让**客户端注册站点**（§4.3 第一条后面的说明），
外呼路径变成 `客户端 → 站点 → 模块`，完全不经过中心。

---

### 4.6 广域网部署（客户端连主机，不连终端机）

实验室里让客户端注册终端机，是因为中心**呼不回**终端机。广域网里这套不能照搬：

- 终端机在 NAT 后面，没有公网入口，客户端直连不了
- 就算信令能穿过去，**RTP 媒体必须双向流动**，只通一边照样没声音
- 中心要调终端机，就必须有一条"中心能主动发起"的路径

**实测结论（2026-12-13）**：把边缘→中心的中继从 UDP 改成 TCP 后，注册确实更稳
（NAT 上是一条长连接），但中心拨号仍然失败——日志里它去**新建** `TCP:站点IP:5060`，
而不是复用那条连接。原因是 Asterisk 的 `line` 参数只用于"入站呼叫匹配"，
不是 RFC 5626 的连接复用。**所以光改 TCP 不够。**

三种可行方案：

| 方案 | 做法 | 代价 | 适用 |
|---|---|---|---|
| **A. 隧道（推荐）** | 边缘↔中心 建 WireGuard，边缘拿到 `10.8.0.2` 这类固定地址 | 中心多一个 wg 接口；边缘不需要公网 | 绝大多数场景，配置最少 |
| B. 中心换 SBC | 中心用 Kamailio/OpenSIPS 做边界，支持 RFC 5626 outbound flow 复用 | 要换/加一套软件，学习成本 | 有专业运维、站点很多 |
| C. 终端机开公网 | 端口映射 + DDNS 到边缘 | 等于"连终端机"，且暴露风险大 | 不推荐 |

**A 的具体做法**：

```bash
# 中心（10.8.0.1）与边缘（10.8.0.2）各装 wireguard，互相 AllowedIPs
# 中心 /etc/wireguard/wg0.conf
[Interface]
Address = 10.8.0.1/24
ListenPort = 51820
PrivateKey = <中心私钥>

[Peer]                      # 边缘
PublicKey = <边缘公钥>
AllowedIPs = 10.8.0.2/32

# 边缘 /etc/wireguard/wg0.conf
[Interface]
Address = 10.8.0.2/24
PrivateKey = <边缘私钥>

[Peer]                      # 中心
PublicKey = <中心公钥>
Endpoint = <中心公网IP或DDNS>:51820
AllowedIPs = 10.8.0.1/32
PersistentKeepalive = 25
```

隧道起来之后：

1. 边缘的 SIP 传输绑到 `10.8.0.2`（`bind=10.8.0.2:5060`），这样注册上去的 Contact 就是 `10.8.0.2`，**中心可路由**
2. 中心的 aor 会自动学到 `sip:edge-WYSE1@10.8.0.2:5060`，`Dial(PJSIP/edge-WYSE1)` 就能通
3. 客户端的服务器地址填**中心的公网地址**：`你的域名:56060`，与终端机无关

**本次在实验室已按这套落地（2026-12-13），实测 `100 → 183` 通**。除了隧道，还踩到两处必须改：

| 改动 | 不改会怎样 |
|---|---|
| 中心 `[originate]` 的 `dflt` 用 `Dial(PJSIP/${TARGET}@edge-${SITE},120)` | 请求行是 `sip:edge-XXX@站点IP`，站点拨号计划 `_X.` 匹配不上 → **404** |
| 站点 `[from-quectel]` 先 `Dial(PJSIP/${AGT},60)`，`DIALSTATUS=CHANUNAVAIL` 时转 `tocenter` | 客户端注册在中心时，来电只在本站点找分机 → 找不到就挂断 |

**精简系统（Wyse 类瘦客户端）注意**：这类机器常把 `/lib/modules` 删空，`modprobe wireguard`
会报 `Module not found`。模块文件其实在 `/usr/lib/modules/`，补一个软链接即可，**不用换内核**：

```bash
sudo ln -sfn /usr/lib/modules/$(uname -r) /lib/modules/$(uname -r)
sudo depmod -a
sudo modprobe wireguard && echo OK
echo wireguard > /etc/modules-load.d/wireguard.conf     # 开机自动加载
```

**公网入口与安全（必做）**：

- 路由器把 `56060/UDP` + `56060/TCP` 映射到中心；有域名就用 DDNS
- 上公网**必须**加 TLS + SRTP，否则密码和语音都是明文：
  中心加 `[transport-tls] protocol=tls bind=0.0.0.0:5061 cert_file=...`，
  客户端改填 `5061` 并勾选 TLS / SRTP
- 只放 5061/56060，别把 5060、5038(AMI)、8443 一起暴露；建议加 fail2ban

> 一句话：**中心是唯一入口，终端机只出不进**。要做到"只出不进还能被呼叫"，就必须有隧道
> ——这就是 A 方案的本质。

### 4.7 通话记录从哪来（2026-12-13 补）

界面的「通话记录」读的是数据库 `calls` 表。这张表有**两个**写入源，缺一个就会出现
"我明明打通了，列表里却没有"：

| 来源 | 触发方式 | 落库时机 |
|---|---|---|
| 平台发起 | 界面/API 点「呼叫」（`POST /v1/assignments/{id}/call`） | 呼叫一发起就写一行 |
| **Asterisk CDR** | `cdr_ingest.py` 每 10 秒扫一次中心 `/var/log/asterisk/cdr-csv/Master.csv` | 通话结束后（含未接通） |

所以中心必须满足三件事：

1. `cdr_ingest.py` 在 `/opt/simops/` 下（`app.py` 启动时会拉起采集线程，加载失败只在
   journal 里留一行 `cdr_ingest 未加载`，接口照常跑）
2. 中心 Asterisk 的 `cdr_csv` 开着，文件在默认位置：
   ```bash
   grep -E "usegmtime|loguniqueid" /etc/asterisk/cdr.conf   # 本机是 usegmtime=yes loguniqueid=yes
   ls -l /var/log/asterisk/cdr-csv/Master.csv
   ```
   **`usegmtime=yes` 意味着文件里是 UTC**，`cdr_ingest.py` 按 UTC 解析，界面才显示本地时间。
3. 呼叫**必须经过中心**。客户端注册在站点 Asterisk（直连终端机）时，中心完全不知道这通
   电话，CDR 里也就没有它 —— 这是"打通了但没记录"最常见的原因。
   **这条路径按设计不记录**（2026-12-13 确认）：直连只用于现场排障，正式使用一律注册中心；
   如果哪天要给直连也留记录，才需要开站点 CDR 到 tmpfs + 上报中心，现在不做。

验证 / 补历史：

```bash
# 手工补一次（幂等，按 CDR 的 uniqueid 去重，重复跑不会多出记录）
cd /opt/simops && DATABASE_URL=postgresql://simops:simops@127.0.0.1:5432/simops ./venv/bin/python cdr_ingest.py
# 期望：{'new': 12, 'merged': 0, 'dup': 0, 'skip': 0}

# 接口侧再催一次
curl -s -X POST "http://192.168.1.40:8443/v1/ui/calls/sync?t=<TOKEN>"

# 看结果分布：NO ANSWER=未接听，ANSWERED=已接通
sudo -u postgres psql -d simops -c "select disposition,count(*),sum(billsec) from calls group by 1;"
```

三个坑：

- **去重靠 `calls.cdr_uid` 唯一索引**（`alter table` 由代码自动补，老库不用手工加）。
- 平台发起的呼叫已经在表里有一行了，采集时会按"同方向 + 同号码 + 开始时间 ±2 分钟"认领
  并补全（`merged`），不会再插一条。
- 采集状态（读到哪个字节）存在 `/var/lib/simops/cdr.state`；删了它只会重扫一遍，靠唯一
  索引兜住，不会重复。
- 站点侧**不要**开 CDR（`edge-cdr.conf` 默认 `enable=no`）：eMMC 写不住，而且中心已经记了。

---

### 4.8 TLS 信令 + SRTP 加密（2026-12-14 加，家宽/公网必开）

**为什么必须开**：运营商 DPI 对"明文 SIP + 标准 RTP"有明确指纹（5060 附近端口的
REGISTER/INVITE、20ms/160 字节的 G.711 RTP），在家宽上跑会被限速、封端口甚至停宽带。
边缘到中心那段已经在 WireGuard 里（密），**唯一暴露的是"软电话 ↔ 中心"**。

| 链路 | 加密方式 | 备注 |
|---|---|---|
| 软电话 ↔ 中心 | **TLS(56061) + SRTP** | 本节要配的 |
| 中心 ↔ 边缘中继 | 明文 SIP，但在 **WireGuard** 里 | `10.8.0.1`，公网只看到 UDP 51820 |
| 边缘 ↔ 模块 | 本机 ALSA，不出网 | — |

#### 步骤 0（交付必做，内网测试可跳）：把自签证书换成"公网信任"的免费证书

自签证书（步骤 1）真正麻烦的不是服务端，是**客户端**：安卓 7+ 起应用默认不信任用户安装的 CA，
而 Linphone / Chrome / WebView 干脆只认自己包里的根证书库 —— 让客户去"设置→安全→安装 CA"
这条路，客户越多越走不通（换手机重来一次）。

换成公网信任的证书后：**客户端填地址就能连，零警告、零 CA 安装**，任何软电话都通用。
不需要买域名，也不需要公网 IP 或开放 80/443 —— 用 DuckDNS 免费二级域名 + DNS-01 验证。

**① 申请免费域名（2 分钟，浏览器里做）**

首选 **dynv6**（国内 SNI 不拦，可写 TXT，acme.sh 原生支持）：

1. 打开 <https://dynv6.com>，用邮箱注册（免费）；
2. 登录后 **Create Zone** → 前缀填 `sip` → 得到 `sip.dynv6.net`；
3. 进入该 Zone → **Instructions / API** 页复制 **HTTP Token**。

备选 **deSEC**（`xxx.dedyn.io`，同样免费）：注册后在域名详情页拿 Token，`DNS_PROVIDER=desec`。

> DuckDNS 也支持（`DNS_PROVIDER=duckdns`，账号 5 个子域名），但 2026-12 实测国内直连
> `*.duckdns.org` 会被 SNI 阻塞，只能给境外客户用，见下面的红框。

**② 在中心一条命令签发**

```bash
DNS_TOKEN=你的token SITE_DOMAIN=sip.你的域名 \
    bash /opt/simops/cert-letsencrypt.sh
```

脚本依次做：装 acme.sh（无 cron 时用 `--nocron`）→ DNS-01 签发 → 把 `pjsip.conf` 两个 TLS
传输的 `cert_file / priv_key_file` 指到 `/etc/asterisk/keys/letsencrypt.crt|.key`
（自签的留在 `pjsip.conf.bak-selfsigned`）→ `pjsip reload` → 打印自检结果。
只动这两行，其它配置一律不碰。

**③ 续期（不用管）**

系统有 cron 就用 acme.sh 自带条目；没有（本环境就是没有）脚本自建 `simops-acme.timer`，
每天 03:37 跑一次检查，到期前 30 天自动换证并 reload Asterisk。

```bash
systemctl list-timers simops-acme          # 看下次执行时间
bash /opt/simops/cert-letsencrypt.sh renew # 手工强制续期
bash /opt/simops/cert-letsencrypt.sh check # 只自检（A 记录 / 5061 证书链 / 传输）
```

**④ 域名指向哪（同一个域名两种用法）**

| 场景 | DuckDNS 的 A 记录 | 说明 |
|---|---|---|
| 只在局域网测 | 中心内网 IP，如 `192.168.1.40` | 手机连 Wi-Fi 直接解析到内网，不依赖路由器 NAT 回环（DuckDNS 允许指向私网地址） |
| 要从 4G / 外网连 | 公网 IP | 顺手在路由器做内网 DNS 覆盖，否则内网客户端也绕公网一圈 |

```bash
# 改指向（随时可切）
curl "https://www.duckdns.org/update?domains=simops-sip&token=TOKEN&ip=新IP"

# 内网覆盖（iStoreOS / OpenWrt，让内网客户端直接解析到中心）
uci add dhcp domain
uci set dhcp.@domain[-1].name='simops-sip.duckdns.org'
uci set dhcp.@domain[-1].ip='192.168.1.40'
uci commit dhcp && /etc/init.d/dnsmasq restart
```

**⑤ 客户端填法**：SIP 域/服务器 = `simops-sip.duckdns.org`，端口 `5061`，传输 `TLS`，
媒体加密 `SRTP`。**不需要装任何 CA。**（步骤 4 那张 CA 安装表在真证书下整张作废。）

> 步骤 1–4 的自签路线保留给"完全离线、现场没有 DNS"的部署；只要这台中心能出网一次，
> 就走真证书，客户侧少 90% 的支持工单。

> 🔴 **2026-12-14 实测踩到的坑：域名选错，证书签出来了照样连不上。**
> 国内家宽直连时，TLS 的 ClientHello 里带 SNI，某些域名会被直接 RST —— 现象是
> **握手报文服务器都发出去了，客户端一个字节都收不到**（`openssl s_client` 里
> `read 0 bytes`，抓包能看到服务器 Out 了 4.5KB 证书链，随后对方 RST）。
> 这不是防火墙、不是 ASCII、不是证书问题，换域名就好：
>
> | SNI | 国内直连 |
> |---|---|
> | `*.duckdns.org` | ❌ RST |
> | `*.nip.io` | ❌ RST |
> | `*.dynv6.net` / `*.dedyn.io` / `*.afraid.org` / `*.no-ip.org` / `*.synology.me` / `*.myddns.me` | ✅ 正常 |
>
> **结论：国内部署优先 dynv6（`xxx.dynv6.net`，免费、可写 TXT、acme.sh 有 `dns_dynv6`）。
> 已经在 DuckDNS 建了域名也没关系，脚本支持 `DNS_PROVIDER=dynv6|desec|duckdns` 切换，
> 换域名后重跑一次即可（`pjsip.conf` 里证书路径不变，客户端改填新域名）。**

#### 步骤 1：生成证书（自签 CA + 服务器证书）

```bash
bash simops/pve/gen-center-cert.sh "IP:192.168.1.40,IP:10.8.0.1,DNS:ast-center"
# 产物 /etc/asterisk/keys/：simops-ca.crt/.key、simops.crt/.key
# 已有证书要重签（换 IP、加 SAN）：FORCE=1 bash simops/pve/gen-center-cert.sh "..."
```

**SAN 必须包含客户端实际连接的那个地址**（IP 或域名），否则 Linphone 报"证书与服务器不符"直接握手失败。

#### 步骤 2：加 TLS 传输

`asterisk/center-pjsip.conf` 模板里已经带了 `[transport-tls]`（新装直接生效）。老机器手工追加：

```ini
[transport-tls]
type=transport
protocol=tls
bind=0.0.0.0:56061
cert_file=/etc/asterisk/keys/simops.crt
priv_key_file=/etc/asterisk/keys/simops.key
method=tlsv1_2
verify_client=no
require_client_cert=no
allow_reload=yes
```

```bash
asterisk -rx 'pjsip reload'
asterisk -rx 'pjsip show transports'          # 期望多一行 transport-tls tls 0.0.0.0:56061
```

#### 步骤 3：分机自动多出 TLS 端点（不用手工加）

`/v1/ui/sip/accounts/apply` 给每个分机渲染三套：`1002`（**不绑 transport，UDP/TCP/TLS 都收**）、
`1002-tcp`、`1002-tls`。三套都带强制 SRTP：

```ini
media_encryption=sdes
media_encryption_optimistic=no      ; 客户端不支持 SRTP 就拒绝通话，别"以为加密了"
```

> ⚠️ 主端点 `[1002]` **不能写 `transport=transport-udp`**。Asterisk 按"用户名 = endpoint 名"
> 认端点，软电话用 `1002` 注册命中的永远是主端点；绑死 UDP 之后，从 TLS 进来的客户端
> 拿到的加密策略是 none，拨号必 `488 Not Acceptable Here`
> （2026-12-15 踩过，详见 §14.9）。
>
> ⚠️ **SDES 的密钥在 SDP 里**，所以 SRTP 必须配 TLS；用明文 UDP 开 SRTP 等于没加密。
> `optimistic=no` 是故意的：宁可打不通，也不要静默降级成明文。

验证：

```bash
asterisk -rx 'pjsip show endpoint 1002-tls' | grep -E 'transport|media_encryption|allow'
# 期望：transport-tls / media_encryption: sdes / optimistic: false
```

#### 步骤 4：Linphone 设置（两个地方，别在账号里找）

**A. 账号（Account）**

| 项 | 值 |
|---|---|
| SIP 地址 / 域 | `192.168.1.40`（或域名） |
| 端口 | **56061** |
| 传输 | **TLS**（不要 Auto/UDP/TCP） |
| 用户名 / 密码 | `1002` / 该分机口令 |

**B. 媒体加密在「设置 → 通话」，不在账号里**（不同版本位置不同，都是全局设置）：

| 平台 | 路径 |
|---|---|
| **桌面（Windows/macOS/Linux，5.x/6.x）** | 设置（左下齿轮）→ **通话与聊天 / Calls and Chat** → **加密 / Encryption** 选 **SRTP**，勾 **强制加密 / mandatory** |
| **桌面（4.x 老版）** | 设置 → 高级设置 → 通话 → 媒体加密 |
| **Android（6.x）** | 左上头像/抽屉 → **设置** → **高级设置 / Advanced settings** → **通话 / Calls** → **媒体加密 / Media encryption** 选 SRTP，开 **强制 / mandatory** |
| **iOS** | 设置 → 通话 → 加密 → SRTP + 强制 |

> 找不到"媒体加密"多半是版本太老或停在账号页。**账号页里没有这一项**，它是全局设置。
> 中心侧是 `optimistic=no`：客户端不开 SRTP 会直接不通（不是没声音，是呼叫被拒），
> 所以"能注册但打不通"先回来看这里。

**C. 安装 CA（不装会卡在"证书无效/注册失败"）**

手机浏览器直接下（中心自己发，不用传文件）：

```
http://192.168.1.40:8443/ui/simops-ca.crt
```

| 平台 | 安装路径 |
|---|---|
| **Android** | 设置 → 安全 → 更多安全设置 → **加密与凭据** → **安装证书** → **CA 证书** → "仍然安装" → 选下载的 `simops-ca.crt`（弹出"CA 证书"警告是正常的，这是自签测试 CA） |
| **iOS** | 用 Safari 下载 → 设置 → **已下载描述文件** → 安装 → 再进 **设置 → 通用 → 关于本机 → 证书信任设置** → 打开该 CA 的完全信任 |
| **Windows 桌面** | 双击 `simops-ca.crt` → 安装证书 → 本地计算机 → **受信任的根证书颁发机构**；或管理员执行 `certutil -addstore -f Root simops-ca.crt`，然后重启 Linphone |
| **macOS 桌面** | 双击 → 钥匙串"系统" → 始终信任 |
| **Linux 桌面** | 拷到 `/usr/local/share/ca-certificates/simops-ca.crt` 后 `update-ca-certificates` |

> ⚠️ Android 7+ 起，应用**默认不信任用户安装的 CA**。若装完仍报证书错误，
> 说明这版 Linphone 没走系统信任库 —— 两条路：换用域名 + Let's Encrypt 正式证书（推荐，交付前必做），
> 或在测试机上把 Linphone 的"验证服务器证书"关掉（仅测试）。
> 自签 CA 只适合内网/实验，公网交付一律用域名证书。

#### 步骤 5：路由器只映射加密端口

| 端口 | 协议 | 是否映射公网 |
|---|---|---|
| **56061** | TCP（TLS） | **是** |
| 10000–20000 | UDP（SRTP 媒体） | **是** |
| 56060 | UDP/TCP（明文 SIP） | **否**（只留 LAN 与 WireGuard 侧） |
| 51820 | UDP（WireGuard） | 是（边缘用） |

只映射 56061 不映射 56060，明文端点就天然只有内网能用——这比在 Asterisk 里做访问控制可靠。

#### 验证与回滚

```bash
# 握手（本机或同网段）
echo | openssl s_client -connect 192.168.1.40:56061 -servername ast-center 2>/dev/null \
  | grep -E "subject=|issuer=|Protocol|Cipher"
# 期望：issuer=CN=SIMOps Test CA / TLSv1.2 / ECDHE-RSA-AES256-GCM-SHA384
```

回滚：删掉 `[transport-tls]` 段 + `asterisk -rx 'pjsip reload'`，分机仍可走 UDP/TCP（**仅限内网**）。

#### 四个坑

1. **SAN 漏了客户端连的地址** → 握手失败，Linphone 只报"注册失败"，没有细节。
2. **只开 SRTP 不开 TLS** → 密钥明文传输，等于没加密。
3. **`media_encryption_optimistic=yes`** → 客户端不支持 SRTP 时会静默退回明文。
4. **证书过期**：服务器证书 825 天；到期前重跑脚本（`FORCE=1`），客户端 CA 不用换。

## 5. 卡库部署（可选，2026-12-10 实测）

只有要用 **SIMtrace2 远端换卡** 才需要这一步。

### 5.1 编译安装 osmo-remsim（PVE 192.168.1.10 上已完成）

```bash
apt-get install -y libtool pkg-config libpcsclite-dev python3-pip git
git clone https://git.osmocom.org/osmo-remsim.git
cd osmo-remsim && ./configure && make -j4 && make install
ldconfig
```

装完有这几个命令：`osmo-remsim-server`、`osmo-remsim-bankd`、`osmo-remsim-client-shell`、
`osmo-remsim-client-socket`、`osmo-remsim-apitool`。

### 5.2 server + bankd

```bash
# slots.csv：把「读卡器」映射成「卡位」，放 /etc/osmo-remsim/
mkdir -p /etc/osmo-remsim
echo '1,1,^Alcor\ Link\ AK9563\ 00\ 00$' > /etc/osmo-remsim/bankd_pcsc_slots.csv
```

server 单元（9997 = REST，9998 = 控制口）：

```ini
[Service]
ExecStart=/usr/local/bin/osmo-remsim-server -i 0.0.0.0 -p 9998
```

bankd 单元（`-b` 是 bankId，`-n` 是槽位数，`WorkingDirectory` 决定去哪找 slots.csv）：

```ini
[Service]
WorkingDirectory=/etc/osmo-remsim
ExecStart=/usr/local/bin/osmo-remsim-bankd -i 127.0.0.1 -p 9998 -b 1 -n 1 -s -T
```

### 5.3 边缘侧 client（等 SIMtrace2 到货才启用）

把 `osmo-remsim-client-shell` + `libosmo-rspro` 拷到边缘机 `/usr/local/`，装依赖库：

```bash
apt-get install -y libosmocore libosmo-netif libosmo-isdn libosmogsm libtalloc2 libsctp1
```

单元模板（每块 SIMtrace2 一个实例）：

```ini
# /etc/systemd/system/osmo-remsim-client@.service
[Service]
EnvironmentFile=/etc/simops/remsim-client-%i.env
ExecStart=/usr/local/bin/osmo-remsim-client-shell $CLIENT_OPTS
Restart=always
```

```bash
# /etc/simops/remsim-client-0.env
CLIENT_OPTS=-i 192.168.1.10 -p 9998 -c 101 -n 0 -e /usr/local/libexec/remsim-cardem.sh
```

### 5.4 remsim REST 接口速记（改代码时用）

| 动作 | 请求 |
|---|---|
| 建映射（切卡） | `POST /api/backend/v1/slotmaps` body `{"bank":{"bankId":N,"slotNr":S},"client":{"clientId":C,"slotNr":0}}` → 201 |
| 删映射（还卡） | `DELETE /api/backend/v1/slotmaps/{bankId*65536+bankSlot}` → 200 |
| 看映射 | `GET /api/backend/v1/slotmaps` |
| 看客户端/卡池 | `GET /api/backend/v1/clients`、`/banks` |

> 注意字段是 **`clientId`**，不是 `groupId`；DELETE 的 id 是 `bankId*65536+bankSlot` 复合值。

---

## 6. 参数速查（换机器时改这几处）

| 参数 | 在哪 | 本次值 | 说明 |
|---|---|---|---|
| 中心 IP | agent.json `central` | `http://192.168.1.40:8443` | 边缘机填 |
| token | 中心的 systemd `SIMOS_TOKEN` + agent.json `token` | 32 位 hex | 两边必须一致 |
| 网页地址 | 浏览器 | `http://192.168.1.40:8443/ui/?t=<token>` | |
| 数据库 | 中心的 systemd `DATABASE_URL` | `postgresql://simops:simops@127.0.0.1:5432/simops` | |
| 网页目录 | 中心的 systemd `UI_DIR` | `/opt/simops/ui` | |
| 站点名 | agent.json `site` | `WYSE1` | 每个边缘机唯一 |
| 卡的 bank 映射 | agent.json `remsim.bank_map` | `{"B-PVE1": 1}` | simops 的 bank_id → remsim 的 bankId |
| **中心 SIP 端口** | 中心 `pjsip.conf` 三个 transport | 明文 `56060`（UDP+TCP，仅内网）；加密 `56061`（TLS） | 公网/Linphone 填 `56061` + TLS + SRTP（§4.8） |
| **站点 SIP 端口** | 站点 `pjsip.conf` 两个 transport | `5060`（UDP+TCP） | 客户端注册站点时填这个 |
| **边缘中继名** | 中心 `pjsip.conf` 的 `edge-<站点名>` | `edge-WYSE1` | **必须等于 modems.site_id** |
| **中继密码** | 中心 auth + 站点 `center-cred` | 32 位 hex | 两边必须一致 |
| **分机账号** | DB `sip_accounts`（网页可改） | 1001/1002 | 密码在网页「SIP 配置」里看 |
| **语音模块 IMEI** | `simops-quectel-port.service` 的 ExecStart | `867383055593083` | 必须是**能通话**那块模块 |
| **quectel data 口** | 站点 `quectel.conf` | 自动同步 | 别手改，交给 port 脚本 |

---

## 7. 数据迁移（把老库搬到新服务器）

想连现有数据一起搬：

```bash
# 在老服务器
sudo -u postgres pg_dump -d simops --no-owner --no-privileges -Fc > /tmp/simops.dump

# 传到新服务器
scp 老服务器:/tmp/simops.dump /tmp/

# 在新服务器（先按 §2.3 建好空库）
sudo -u postgres dropdb simops && sudo -u postgres createdb simops -O simops
sudo -u postgres pg_restore -d simops /tmp/simops.dump
```

只想导结构不要数据：直接执行 §2.3 的 `schema.sql` 就行。

---

## 8. 常见坑

| 现象 | 原因 / 解法 |
|---|---|
| 网页国家分类全是"未识别" | `/opt/simops/data/mcc_map.json` 没放或路径不对。检查 `mcc.py` 里的 `MCC_MAP_FILE` |
| `import mcc` 报错 | `mcc.py` 必须和 `app.py` 同目录（`/opt/simops/`），uvicorn 的工作目录就是那儿 |
| 边缘 agent 收不到任务 | token 两边不一致 / 中心地址填错 / 中心防火墙没放 8443 |
| agent 起来了但 0 个口 | `/dev/ttyUSB*` 权限或 tty 号漂移；用 `--once` 先探测；AT 口可能从 if02 漂到 if03 |
| 网页打不开 | `UI_DIR` 指错，或 `ui/` 目录里三个文件没拷全 |
| 卡池切卡报 `remsim_map_failed` | 中心到 remsim server 的 9997 端口不通，或 `bank_map` 里没有这个 bank_id |
| 切卡后卡不上（CPIN 超时） | client 没跑（`osmo-remsim-client@N` 没启）或 SIMtrace2 没刷 cardem 固件 |
| schema.sql 报 already exists | 现在这份是幂等的，不该出现；确认用的是 2026-12-10 之后那版 |
| psql 报 `\restrict` 语法错 | 用的是旧版 pg_dump 导出的；已清理，新文件不会有 |
| 客户端报"SIP 地址无效" | 中心没开 TCP transport；或地址填了完整 URI（见 §4.4） |
| 客户端注册 401 | `pjsip_accounts.conf` 里残留 `realm=*` → 重新下发分机 |
| 拨号 404 / 503 | contact 被标 Unavail；aor 的 `qualify_frequency` 要设 0 |
| 拨号 603 | quectel 设备没就绪（不是 Free），或 `uac`/`quec_uac` 没同时写 |
| 一拨就回主界面 | 站点没装 `curl`（Asterisk `CURL()` 依赖），或拨号计划表达式报错 |
| 通话没声音 | `uac=1` 没写，ALSA 没打开；查 `lsof /dev/snd/pcmC*D*p` |
| 第二通电话必失败 | 设备卡在 `Dialing`；确认 watchdog 服务在跑 |
| 改了 quectel.conf 后 603 | 不能只 `core reload`，要 `quectel restart now <模块>` |
| 拨号计划被改坏（`writeprotect=xxxno`） | 有人用 `sed 's/t=/.../'` 批量塞 token；从 `.bak` 恢复，改用整文件替换 |
| 边缘安装脚本报"私有库仍解析到旧路径 /lib/..." | usrmerge 系统（Debian 12+ 默认）`/lib` 只是 `/usr/lib` 的软链，是同一个文件；2026-12-13 已改成只在 `/lib` 是真目录时才报错 |
| agent 起来了但 0 个口，日志"所有接口都没 AT 响应" | 没插 SIM 时 `AT+CPIN?` 回裸 `ERROR`（不是 `+CME ERROR`），旧版 `at_alive` 只认后两种 → 已修（2026-12-13） |
| 想删掉一个幽灵端口 / 已退役的模块，网页上没有入口 | 2026-12-14 加「端口管理 → 删除端口」。三条保护：① 端口还在线时拒绝（模块插着，删了 15 秒后心跳又建回来，先拔模块等它变"已下线"）；② 有进行中的分配拒绝（先释放）；③ 已结束的历史分配随端口一起删（`assignments.modem_id` 非空且有外键），删前写一条 `events(scope='modem', kind='deleted')` 留档；通话/短信记录用文本 `modem_id`，不受影响；分机是 `ON DELETE SET NULL`，分机不丢 |
| 站点已经关机，网页上端口还是"已注册 + 信号 28 dBm" | 端口状态只在收到心跳时更新，整站失联后没有任何事件去改它，库里就永远停在最后一次心跳的样子。2026-12-14 加了两层：① 中心 `site_offline_watcher` 每 20 秒把"站点心跳超过 90 秒"的端口标 `offline`；② `/v1/ui/modems` 按站点心跳重新判定在线，离线时不回 `csq`（信号显示"—"），并给 `site_online` / `last_seen_age`。界面：端口条变灰虚线+红点、状态"已下线"、信号"—"、多一行"最后在线 14 小时前"、呼叫状态"—"、设备页多一列"离线端口" |
| 只插了 2 块模块，网页上却有 3 个端口 | 同一块模块被登记两次：`AT+GSN` 把 **IMSI** 当 IMEI 回了一次，就多出一个 `站点-IMSI后四位` 的幽灵口（ICCID/信号和真身一模一样）。2026-12-13 已修三处：agent 优先 `AT+CGSN` 且 `imei==imsi` 时判无效、拔掉的模块不再留在心跳里、中心把本次没上报的口标 `offline`（网页显示"已下线"）。历史幽灵行可直接 `delete from modems where id='...'` |
| 新机器插模块后 `quectel show devices` 显示 `Not connec` / `Getting IMSI number failed` | **没插 SIM**。插卡后 `AT+CPIN?` 应回 `+CPIN: READY`，`quectel restart now <模块>` 即恢复 |
| 插上模块后随机 timeout / 603 / 拨号直接失败 | 两个进程抢同一个 AT 口。`voice_auto` 早期版本把 `data=` 写成 `if03`（1.3-port0），而 agent 自己也占 `if03`；**chan_quectel 必须用 `if02`（1.2-port0）**。查：`grep '^data=' /etc/asterisk/quectel.conf` |
| 新装的边缘拨 1001/1002 不通、直连时查不到绑定 | 安装脚本以前内嵌一份旧拨号计划，改 `asterisk/edge-extensions.conf` 对它无效（2026-12-14 改成读仓库文件）；且 `CENTER_API`/`CENTER_TOKEN` 没写对 |

---

## 9. 装完一条龙自检

```bash
# 中心
systemctl is-active simops-api
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8443/v1/ui/modems | head -c 200

# 边缘
systemctl is-active simops-agent
tail -n 5 /var/log/simops-agent.log

# 卡库（装了才有）
curl -s http://127.0.0.1:9997/api/backend/v1/banks
```

**要打电话再加上这 6 条**（全在对应机器上跑）：

```bash
# ── 中心 ──
asterisk -rx 'pjsip show transports' | grep -E 'udp|tcp'          # 56060 两条
asterisk -rx 'pjsip show endpoints'  | grep -E 'Endpoint:  100'   # 分机已加载
asterisk -rx 'dialplan show from-edge' | head -3                  # 拨号计划无报错

# ── 站点 ──
asterisk -rx 'pjsip show registrations' | grep reg-center         # Registered
asterisk -rx 'quectel show devices'                               # State = Free
lsof /dev/snd/pcmC*D*p 2>/dev/null | grep -q asterisk && echo "音频通道已打开"
systemctl is-active simops-quectel-port.timer simops-quectel-watchdog
/usr/local/bin/simops-quectel-watchdog.sh --check                  # 各模块状态 + 通道数（卡住时 State=Dialing/Active 且通道=0）
```

**最终验收**：手机客户端注册站点 `站点IP:5060`，拨一个确定能通的号码，
状态码走 `100 → 183/180 → 200`；挂断后 10 秒内 `quectel show devices` 应回到 `Free`，
再拨第二通仍能正常，就是全通了。

浏览器打开 `http://中心IP:8443/ui/?t=token`，看到模块列表、卡库里有卡（带国家）就说明装好了。

---

## 10. 完全离线安装（内网 / 无外网，2026-12-13 验证）

原则一句话：**在一台和目的一样（Debian 13 / amd64）的联网机器上把所有东西下成文件，
离线机上只做“解包 + dpkg -i + pip --no-index”**。离线机全程不碰网络。

### 10.1 在联网机器上打包（5–10 分钟，产出约 300MB）

```bash
# 在中心（Debian 13 amd64，已装好 Asterisk）上执行
cd /root && tar xzf simops-src.tgz && cd simops-src
bash simops/pve/build-offline-bundle.sh /root/simops-offline
```

产物结构：

```
/root/simops-offline/
├── center/debs/                 145 个 .deb（postgresql + python + curl + Asterisk 运行库，含依赖闭包）
├── center/wheels/               fastapi/uvicorn/psycopg/httpx/pyyaml 及其依赖
├── center/asterisk22-center.tar.gz   已编译的 Asterisk，解包到 / 即用
├── edge/debs/                   66 个 .deb（Asterisk 运行库 + curl）
├── edge/wheels/                 pyserial/pyyaml/requests
├── edge/asterisk22-edge.tar.gz  Asterisk + chan_quectel（76MB）
├── code/                        仓库代码（central / ui / db / asterisk / edge / pve / net / bankd）
├── data/mcc_map.json            ICCID 国家映射表
├── MANIFEST.txt                 清单
└── md5sum.txt                   校验
```

脚本自带两道保险，别跳过它的输出：

- **库依赖自校验**：用 `objdump -p` 读每个二进制的 `DT_NEEDED`，再和 deb 里的文件清单对照，
  少一个就红字报出来。期望看到两行 `校验通过：所有 DT_NEEDED 都能在 deb 集合里找到`。
  （这一条专门抓“少下了一个库”——离线机上才发现就晚了。踩过的坑：`--download-only --reinstall`
  只下指定包不下依赖；`dpkg -c` 的符号链接行 `$NF` 是链接目标不是文件名。）
- **md5sum.txt**：拷完在离线机上 `md5sum -c md5sum.txt` 验一遍，U 盘传坏能立刻发现。

只改了代码（没动 deb / 轮子 / Asterisk）时，**不要整包重打**，用刷新模式，十秒完成：

```bash
REFRESH_ONLY=1 bash simops/pve/build-offline-bundle.sh /root/simops-offline
```

它会刷新 `code/`、把两个 Asterisk 包里的站点专属配置清掉并注入仓库模板、重跑库校验、
重写 `MANIFEST.txt` + `md5sum.txt`（详见 §10.7）。

想让离线机自己编译 Asterisk 而不是用预编译包：`WITH_SRC=1 bash ...`，会额外带编译依赖和源码 tar。
一般不需要——预编译包已关掉 `BUILD_NATIVE`，Atom（Wyse 3040）也能跑。

### 10.2 拷到离线机

```bash
scp -r simops-offline root@离线机:/root/     # U 盘同理
```

### 10.3 中心离线安装（4 步）

```bash
cd /root/simops-offline

# 1) 系统包：一次把所有 .deb 传进去，dpkg 自己排依赖顺序
dpkg -i center/debs/*.deb

# 2) 代码 + 数据
mkdir -p /opt/simops/ui /opt/simops/data
cp code/central/*.py /opt/simops/
cp code/ui/*         /opt/simops/ui/
cp code/db/schema.sql /opt/simops/schema.sql
cp code/pve/deploy-central-api.sh /opt/simops/
cp data/mcc_map.json /opt/simops/data/

# 3) Asterisk（预编译包，直接铺到 /）
tar xzf center/asterisk22-center.tar.gz -C / && ldconfig

# 4) 建库 + venv（只从本地轮子装）
sudo -u postgres psql -c "create role simops login password 'simops'" || true
sudo -u postgres createdb -O simops simops || true
sudo -u postgres psql -d simops -f /opt/simops/schema.sql
sudo -u postgres psql -d simops -c \
  "grant all on all tables in schema public to simops; grant all on all sequences in schema public to simops;"
python3 -m venv /opt/simops/venv
/opt/simops/venv/bin/pip install --no-index --find-links /root/simops-offline/center/wheels \
  "fastapi==0.115.6" "uvicorn[standard]==0.34.0" "psycopg[binary,pool]==3.2.3" \
  "httpx==0.28.1" "pyyaml==6.0.2"
```

也可以让现有脚本自己走离线分支（它会跳过所有联网动作）：

```bash
OFFLINE_DEBS=/root/simops-offline/center/debs \
OFFLINE_WHEELS=/root/simops-offline/center/wheels \
AST_PKG=/root/simops-offline/center/asterisk22-center.tar.gz \
bash /root/simops-offline/code/pve/deploy-central-api.sh /root/simops-offline/code
```

之后照 §2.6–2.10 写 systemd、生成 token、验证。`schema.sql` 是幂等的，重复执行没关系。

> 中心唯一省不掉的是**改配置**。包里的 `etc/asterisk/` 现在分两类：
> - `pjsip.conf` / `extensions.conf` 是**仓库模板**（站点名是 `edge-SITEA`、口令是"换成强密码"、
>   token 是占位串），装完必须按 §4.1 / §6 改成本机的站点名、口令、IP 和 token；
> - `asterisk.conf` / `modules.conf` / `logger.conf` / `cdr.conf` 等是与站点无关的运行参数，可直接用。
>
> **不再打包** `pjsip_trunks.conf` / `pjsip_accounts.conf`（这两个是 API 从库里生成的，
> 带过去等于把旧中心的分机搬到新机器上）。
> 改完 `systemctl restart asterisk`。

### 10.4 边缘离线安装（3 步）

```bash
cd /root/simops-offline

# 1) 运行库
dpkg -i edge/debs/*.deb

# 2) Asterisk + chan_quectel
#    包里**不含** pjsip.conf / extensions.conf / quectel.conf（站点专属），
#    必须用下面的安装脚本按 site.env 生成，或手工照 §3.2 / §4 写
tar xzf edge/asterisk22-edge.tar.gz -C /

# 3) agent 的 Python 依赖（离线机没 pip 时，python3-pip 的 deb 在 center/debs 里）
python3 -m venv /opt/simops/venv
/opt/simops/venv/bin/pip install --no-index --find-links /root/simops-offline/edge/wheels \
  -r /root/simops-offline/code/edge/requirements.txt
```

或者走原脚本（离线开关会替掉里面的 `apt-get install`）：

```bash
OFFLINE_DEBS=/root/simops-offline/edge/debs \
bash /root/simops-offline/code/edge/install-edge-asterisk.sh \
     /root/simops-offline/edge/asterisk22-edge.tar.gz
```

> `site.env` 里的 `MODEMS` 可以留空：模块插上后 `voice_auto.py` 会自己补 `quectel.conf` 段（§3.7），
> 所以新机器只要有 `SITE` / `CENTER_HOST` / `CENTER_API` / `CENTER_TOKEN` / `SIP_PASS` 就能装。

然后照 §3.2–3.5 放 `agent.json`、写 systemd、验证。

### 10.5 装完必查（离线环境没有网，出问题只能自己看）

```bash
cd /root/simops-offline && md5sum -c md5sum.txt | grep -v 'OK$' || echo "文件全部 OK"

# 缺库的表现是“进程起来就没了，日志里什么都没有”，先查这个
ldd /usr/sbin/asterisk | grep -i "not found" && echo "缺库，回去补 deb"
ldd /usr/lib/asterisk/modules/chan_quectel.so | grep -i "not found"

systemctl is-active asterisk postgresql simops-api
curl -s http://127.0.0.1:8443/healthz
```

### 10.6 离线安装的坑

| 现象 | 原因 | 处理 |
|---|---|---|
| `dpkg: 依赖问题` | deb 集不完整（打包时用了 `--reinstall` 那种只下单个包的写法） | 用本手册的打包脚本重打；或在 `center/debs` 里按报错包名补齐 |
| `pip` 找不到包 | 轮子和离线机 Python 版本不一致 | 打包机与离线机必须同为 Debian 13（Python 3.13） |
| Asterisk 起来就退出、日志空白 | 缺运行库，或指令集不符（AVX） | `ldd` 查缺库；确认包来自 `build-edge-pkg.sh`（已关 BUILD_NATIVE） |
| `psql: 角色 "simops" 不存在` | 漏了 create role | 照 §10.3 第 4 步补 |
| 网页全 500 | 表建了但没授权 | `grant all on all tables / sequences` |
| 国家显示 `ZZ` 或未知 | 没拷 `mcc_map.json` | 从离线包 `data/` 拷到 `/opt/simops/data/` |

### 10.7 代码改了，离线包怎么跟着更新（2026-12-14）

离线包里 300MB 大部分是 deb 和 Asterisk 二进制，改几行 Python/JS 不值得整包重打。
在打包机（中心）上：

```bash
cd /root/simops-src
REFRESH_ONLY=1 bash simops/pve/build-offline-bundle.sh /root/simops-offline
```

它只做四件事，约十秒，输出里能逐条看到：

```
==> 复制代码
==>   清理 asterisk22-center.tar.gz 内打包机的站点配置
     移除 pjsip.conf / pjsip_trunks.conf / pjsip_accounts.conf / extensions.conf
==>      注入仓库模板：extensions.conf pjsip.conf
==>   清理 asterisk22-edge.tar.gz 内打包机的站点配置
     移除 pjsip.conf / extensions.conf
==>   校验通过：所有 DT_NEEDED 都能在 deb 集合里找到
```

什么时候**必须整包重打**（去掉 `REFRESH_ONLY`）：

- 改了 `central/requirements.txt` 或 `edge/requirements.txt`（wheel 集变了）；
- 改了 `build-offline-bundle.sh` 里的 deb 清单；
- 重新编译过 Asterisk（`build-edge-pkg.sh` / 中心 `make install`）；
- 目标机换了发行版或架构（本来就不支持，要重打）。

> 这一步正是为了堵"包里的代码是几小时前的旧版"——2026-12-13 首次打包后代码又修了
> 七八处（agent 的 IMEI 误读、自动 UAC、`voice_auto.py`、拨号计划…），
> 而 `code/` 还是旧的，照包装出来的新机器会把踩过的坑再踩一遍。

### 10.8 装新机器前先看：这一版改掉了什么（2026-12-13/14）

按"症状 → 现在怎么做"列，装完对一遍就不会再重复踩：

| 症状 / 风险 | 以前 | 现在 |
|---|---|---|
| 新边缘"能拨通但没声音" | 安装脚本生成的 `quectel.conf` 漏 `uac=1` / `audio=` | 脚本补全；`voice_auto.py` 插上还自动补（§3.7） |
| 插上新模块要人工开 UAC、写 quectel 段、重启设备 | 全靠手 | `ensure_uac` / `add_section` / `apply` 全自动，插卡后还会自动 `restart now` |
| 新边缘拨 1001/1002 不通、直连时 `Congestion` | 安装脚本内嵌旧拨号计划，改仓库对它无效；`CENTER_API` 写死 | 脚本改读 `asterisk/edge-extensions.conf`，只替换 `CENTER_API` / `CENTER_TOKEN` |
| 新中心一上来就带着旧站点的中继和分机 | 打包把 `/etc/asterisk/*.conf` 全拷，含 `pjsip_trunks.conf` / `pjsip_accounts.conf` | 打包排除站点专属 5 个文件，只注入模板（§10.3） |
| 离线包里的代码是旧的 | 只能整包重打 | `REFRESH_ONLY=1`（§10.7） |
| 装完 `agent` 起来但 0 个模块 | 没插卡时 `AT+CPIN?` 回裸 `ERROR`，旧 `at_alive` 不认 | 三种回话都算活（`READY` / `+CME ERROR` / `ERROR`） |
| 只插 2 块模块，网页 3 个端口 | `AT+GSN` 把 IMSI 当 IMEI，同一块模块登记两次 | 优先 `AT+CGSN`、`imei==imsi` 判无效、拔掉的模块从心跳里摘除、中心标 `offline` |
| 新模块名字是"站点-IMEI后四位" | 起名靠 IMEI 后四位 | 中心自动按 `站点-01/02/03` 编号，可网页改名（只改显示） |
| 界面「通话记录」永远空 | 只有 API 发起呼叫会写库 | `cdr_ingest.py` 每 10 秒把 CDR 灌进 `calls`（§4.7） |
| 边缘安装到一半报"私有库仍解析到 /lib/..." | usrmerge 系统上 `/lib` 是软链，误判 | 只在 `/lib` 是真目录时才报错 |

---

## 11. 上线到公网还要做什么（检查清单）

内网跑通 ≠ 能上公网。下面四件是必须补的，缺哪件都表现为"打不通/没声音"：

1. **端口映射**：公网只开 **56061/TCP（TLS）** + `10000-20000/UDP`（SRTP）；`56060` 明文**不要映射**；
   WireGuard `51820/udp`。客户端用 TLS + SRTP（§4.8）。
2. **隧道**：站点在网络另一侧时，中心到站点必须能主动连（本环境是单向的），靠 WireGuard
   `10.8.0.0/24` 兜住；站点 `aor` 的 `qualify_frequency` 保持 `0`。
3. **加密**：公网上必须 TLS（`5061`）+ SRTP，别拿明文 UDP 直接暴露。
   **证书用域名签的公网信任证书**（§4.8 步骤 0），别把自签 CA 发给客户；
   客户端一律填域名而不是 IP —— 证书里没有那个 IP，用 IP 连必然握手失败。
4. **账号**：换掉所有默认口令，token 重新生成，SSH 改密钥登录、关密码认证。

---

## 12. 手册维护约定

- 改动代码后，**同一次提交里**更新本手册对应章节与 §10.8 那张表；
- 出了新坑，先补 §8，再在 §10.8 里写清"以前怎样 / 现在怎样"；
- 打包产物（`/root/simops-offline`）不随代码自动更新，记得跑 §10.7 的 `REFRESH_ONLY`。

---

## 13. 交付之后的更新：签名发布 + 客户端自动拉取（2026-12-14 实测）

交付给客户后你进不去机器，所以更新是**客户机器主动拉**，你只签发。整套东西在
`simops/update/`（客户端更新器）与独立仓库 `simops-releases`（发布源）。

### 13.1 信任模型（先记住这条，别搞反）

| 东西 | 放哪 | 谁能看 |
|---|---|---|
| **私钥** `simops-release.key` | 只在你自己机器（离线备份） | 只有你 |
| **公钥** `simops-update.pub` | 每台客户机 `/etc/simops/update.pub` | 公开无所谓 |
| 清单 + 代码包 | GitHub 公开仓库 | 公开无所谓 |

**私钥绝不能给客户**：拿到私钥的人可以签任意代码推给所有客户，这套机制立刻变后门。
客户机只认钉住的那把公钥，改它需要客户 root（root 在客户手里，这是边界）。
签名覆盖 `manifest.json` 全文，包只靠清单里的 `sha256` 兜传输损坏。

### 13.2 建发布仓库（一次性）

```bash
cd simops-release          # 仓库已在本地备好（含公钥、打包工具、README）
git init -b main && git add -A && git commit -m "init: 发布仓库与长期公钥"
git remote add origin https://github.com/<你的账号>/simops-releases.git
git push -u origin main
```

必须是**公开仓库**：私有仓库要凭据，而凭据不能发给客户。

### 13.3 发一版（改完代码后）

```bash
# 1) 把 simops/VERSION 改成新版本（日期.序号，如 2026.12.20.1）
# 2) 在存私钥的机器上：
simops-release/tools/make-release.sh \
  --src /path/to/simops --notes "修了什么" --publish
```

它产出 `stable/manifest.json`（含两角色包的 sha256/size/迁移编号）+ `.sig`，
逐个自检签名后提交推送。代码包很小（中心 ~75KB / 边缘 ~15KB）。

### 13.4 客户机器装一次，之后全自动

```bash
install -m 755 simops/update/simops-update /usr/local/bin/
install -m 644 simops-release/keys/simops-update.pub /etc/simops/update.pub
install -m 644 simops/update/update.example.json /etc/simops/update.json
#   改 update.json：manifest 换成你的仓库 raw 地址；token 填中心 API token
install -m 644 simops/update/simops-update.{service,timer} /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now simops-update.timer
```

定时器每天 4 次（03/09/15/21:30）带 45 分钟随机延迟，避免所有站点同时重启。
`auto` 写 `on` 才自动升；写 `off` 只记录"有新版"，由人执行 `simops-update apply --yes`。

命令：`check`（0 最新 / 10 有新版 / 20 跨度太大需整包）、`apply --yes`、`rollback`、`status`。

**打开/关闭自动升级**（改一个字，立即生效，不用重启定时器）：

```bash
sudo sed -i 's/"auto": "off"/"auto": "on"/' /etc/simops/update.json   # 打开
sudo sed -i 's/"auto": "on"/"auto": "off"/' /etc/simops/update.json   # 关闭
sudo systemctl start simops-update.service    # 立刻跑一次（不用等下一个窗口）
```

三点要知道：

- 定时器是 `Persistent=true`：**关机期间错过的检查，开机会补跑**。所以"夜里关机、早上开机"的场景，
  开机后一两分钟就会检查一次（`auto=on` 时顺手装掉）。
- 边缘升级只 `systemctl restart simops-agent`，**不动 Asterisk**，正在通话不会被掐；
  中心升级会重启 `simops-api`（网页会闪断几秒）。
- `auto=on` 适合边缘站点；**中心建议保持 `off`** 手动点，因为它一停全站都停，宁可你选时间。

### 13.5 升级做了什么（失败自动回滚）

1. 下载清单 → **验签**（不通过直接拒，伪造的"更新"进不来）；
2. 比版本、比 `min_from`（跨度过大要求先用完整离线包）；
3. 下载包 → 校验 sha256 → 解包；
4. 备份当前文件到 `/opt/simops/.backup/<旧版本>-<时间>/`；
5. 按角色覆盖文件（中心：app/ui/schema；边缘：agent/voice_auto/VERSION）；
6. 有 `migrations/*.sql` 就先 `pg_dump` 再按编号执行，写入 `schema_migrations`；
7. 重启服务 → 自检（中心比对 `/v1/version` 的版本号，边缘看 agent 与 asterisk）；
8. 失败 → 自动恢复备份并重启，状态写 `failed:` / `rolledback:`。

回执写在 `/var/lib/simops/update-state`，agent 心跳带回中心，
网页「系统信息 → 版本与更新」能看到每台站的版本、是否漂移、上次结果。

### 13.6 完全离线的客户走同一条路

```bash
# U 盘里放 stable/（manifest.json + .sig + pkg/）
simops-update apply --from /media/usb/stable --yes
```

校验、备份、回滚逻辑与在线完全一致 —— 这也是为什么离线包和在线包共用一份更新器。

### 13.7 不归它管的事

Asterisk 升级、内核、deb 依赖、`quectel.conf` 结构变更 → 走完整离线包（§10），
因为那些要停机、要维护窗口、回滚也更重。这个更新器只发"秒级重启就能生效"的代码。


---

## 14. 云上部署实录（2026-12-15，177.5.70.91 / Debian 13）

整条链路真跑过一遍的清单，换下一台云主机照抄即可。

### 14.1 机器与域名

| 项 | 值 |
|---|---|
| 公网 IP | `177.5.70.91`（华纳云，Debian 13 trixie，4C/8G/50G，纯净系统） |
| 域名 | `zhaocai.dynv6.net`（dynv6 免费，国内 SNI 不被拦，见 §4.8 红框） |
| 时区 | `Asia/Shanghai` |

```bash
# 改 A 记录（dynv6 API，zoneid 用 GET /api/v2/zones 查）
curl -X PATCH -H "Authorization: Bearer <dynv6_token>" -H "Content-Type: application/json" \
  -d '{"ipv4address":"177.5.70.91"}' https://dynv6.com/api/v2/zones/<zoneid>
```

### 14.2 装什么

**Debian 13 源里已经没有 asterisk 包**（只剩 sounds），必须源码编，版本跟老中心对齐 22.12.0：

```bash
apt-get install -y build-essential autoconf automake libtool wget libssl-dev libncurses-dev \
  uuid-dev libjansson-dev libxml2-dev libsqlite3-dev pkg-config libedit-dev libsrtp2-dev \
  libspandsp-dev libcurl4-openssl-dev postgresql python3-venv curl rsync wireguard-tools ufw tcpdump

cd /usr/src && wget -q https://github.com/asterisk/asterisk/archive/refs/tags/22.12.0.tar.gz -O a.tgz
tar xzf a.tgz && cd asterisk-22.12.0 && ./bootstrap.sh
./configure --with-pjproject-bundled --with-jansson-bundled
make -j4 && make install && make samples && ldconfig
groupadd -r asterisk; useradd -r -g asterisk -d /var/lib/asterisk -s /sbin/nologin asterisk
```

| 要点 | 说明 |
|---|---|
| 下载源 | GitHub tag 约 900KB/s，`downloads.asterisk.org` 只有 90KB/s |
| 提示音 | `make install` 会去下 15MB 的 moh 包；用不到就 kill 掉 wget，再手动 `make samples` |
| 运行目录 | unit 必须带 `RuntimeDirectory=asterisk`，否则 `/run/asterisk` 属主是 root，`asterisk.ctl` 建不出来 → 所有 `asterisk -rx` 报 Unable to connect |
| 数据库 | Debian 13 是 PostgreSQL 17；schema 以 postgres 导入后必须 GRANT（§2.3） |

### 14.3 端口（ufw）

| 端口 | 协议 | 用途 |
|---|---|---|
| 22 | tcp | SSH |
| 8443 | tcp | 网页 + API |
| 5061 | tcp | 软电话 TLS（标准口，Linphone 只认这个） |
| 56061 | tcp | 软电话 TLS（能填自定义端口的客户端） |
| 10000–20000 | udp | SRTP 媒体 |
| 51820 | udp | WireGuard |
| 56060 / 5038 | tcp+udp / tcp | **只放 `10.8.0.0/24`**，边缘走隧道进来，公网摸不到 |

### 14.4 顺序（一次过）

公钥/时区 → apt 依赖 → 编 Asterisk → PG 建库建角色 + schema → `/opt/simops` 代码 + venv →
`simops-api.service`（新 token）→ `/etc/asterisk` 配置（从老中心拷，替换 token 与旧 IP）→
`cert-letsencrypt.sh` 签真证书 → `wg-quick@wg0` → ufw → 数据 `pg_dump/pg_restore`。

### 14.5 这次踩的四个坑

| 现象 | 原因 | 处理 |
|---|---|---|
| 接口全 500，日志 `permission denied for table modems` | schema 以 postgres 导入，表属主是 postgres | `schema.sql` 末尾 GRANT（已进仓库） |
| ufw 刷屏 `WARN: uid is 0 but '/' is owned by 197608` | `tar czf .` 打包，解包 `-C /` 把 `.` 的属主带上去了 | `chown root:root / /etc`；以后解包加 `--no-same-owner` |
| apt 报 `dpkg frontend lock held by unattended-upgr` | 后台自动升级在跑 | `systemctl stop unattended-upgrades` + kill 后删 lock |
| 证书签好，外部连 5061 仍 RST | `*.duckdns.org` 的 SNI 被拦（§4.8 红框） | 换 `zhaocai.dynv6.net` 重签 |

### 14.6 客户端填法（真证书，不装 CA）

```
服务器/域名 : zhaocai.dynv6.net
端口        : 5061
传输        : TLS
媒体加密    : SRTP（强制 / Mandatory）
```

Linphone 安卓：抽屉菜单 → **设置** → **高级设置** → **Calls（通话）** 区域改媒体加密；
账号页里没有这一项。注册成功验证：`asterisk -rx 'pjsip show contacts'` 能看到该分机。

### 14.7 这台云中心的边界（客户测试用，只服务 B85）

云中心是**给客户测试**的，只挂 B85 一个站点，其余一律清掉，避免客户界面看到内部设备、
也避免多余中继口令暴露在公网：

| 项目 | 处理 |
|---|---|
| 站点 / 端口 | 只留 `B85`、`B85-9981`(B85-01)、`B85-6058`(B85-02)；WYSE1 及两个端口已从库中删除 |
| Asterisk 中继 | `pjsip.conf` 里 `[edge-WYSE1]` 三段落（endpoint/aor/auth）已删除，只留 `[edge-B85]` |
| WireGuard peer | 只留 B85（`10.8.0.3/32`），Wyse 的 `10.8.0.2` peer 已移除（备份 `wg0.conf.bak-full`） |
| 分机 | `1001` → B85-01，`1002` → B85-02（客户测试用 1002） |

> 反过来，家里那台中心（192.168.1.40）仍保留 Wyse 站点，两边互不影响：
> 谁的 WireGuard `Endpoint` 指向谁，就只会在那台中心上线。

### 14.8 把一台边缘从旧中心切到新中心（2026-12-15 实操）

只改 WireGuard 的 `Endpoint` **不够**。边缘上有三处指向"中心"，缺一处就是"隧道通了但站点不上线"：

| 位置 | 内容 | 怎么改 |
|---|---|---|
| `/etc/wireguard/wg0.conf` | `Endpoint = 旧中心:51820` | 改成新中心 IP/域名 + `systemctl restart wg-quick@wg0` |
| **`/etc/simops/agent.json`** | `central` 与 `token` | ⚠️ **`site.env` 只是安装时用来生成它的，改 env 不会同步**。必须直接改 json 里的 `central`（如 `http://10.8.0.1:8443`）和 `token` |
| `/etc/asterisk/pjsip.conf` / `extensions.conf` | 中继 `server_uri`、拨号计划里的 `CURL(...t=token)` | 中继地址是隧道地址 `10.8.0.1:56060` 就不用改；**token 和 URL 里的 IP 都要换**（`sed -i 's\|旧中心IP:8443\|10.8.0.1:8443\|g' *.conf`），只换 token 会拿到 `bad token` 的 JSON 当号码去拨 |
| 边缘 `[center]` 端点 | **入站认证** | 必须有 `auth=center-cred`（只有 `outbound_auth` 时，中心打进来一律 401） |
| 边缘 `[center-identify]` | **端点识别** | `type=identify` + `endpoint=center` + `match=10.8.0.1`；缺了会报 `No matching endpoint found`（中心 INVITE 的 From 是分机号，边缘没有同名端点） |

> 逐条验证与三个坑的完整现象见 §14.10。切完必须实测一通外呼：只看到 REGISTER 200 不算通，
> 要看到边缘 `Dial(Quectel/<端口>/<号码>)` 且网络回 `NO CARRIER` 之前的振铃。

**token 的真相**：边缘 `agent.json` 里的 `token` 不是"每站点独立口令"，就是中心那个
`SIMOS_TOKEN`（全局）。所以换中心 = 换 token，否则心跳全 401，界面表现为"站点一直离线"，
而日志里只有一行 `GET /v1/version 401`。

切换顺序（一次做完，别中途断）：

```bash
# 在边缘上
sudo sed -i 's|^Endpoint = .*|Endpoint = <新中心>:51820|' /etc/wireguard/wg0.conf
sudo systemctl restart wg-quick@wg0                 # 断的是旧隧道，SSH 若走旧隧道会掉，正常
sudo python3 - <<'PY'
import json; p='/etc/simops/agent.json'
d=json.load(open(p)); d['central']='http://10.8.0.1:8443'; d['token']='<新中心 SIMOS_TOKEN>'
json.dump(d, open(p,'w'), ensure_ascii=False, indent=2)
PY
sudo sed -i 's/<旧token>/<新token>/g' /etc/asterisk/extensions.conf /etc/simops/site.env
sudo systemctl restart simops-agent && sudo systemctl restart asterisk
```

验证（在新中心上）：`sites.last_seen` 变新、`asterisk -rx 'pjsip show contacts'` 出现
`edge-<站点>`、端口 `status` 从 `offline` 变 `idle`。

> 端口 id 由 **IMEI 末四位**生成（`B85-3083`），跟插在哪台机器无关。同一块模块换机器，
> id 会变（`WYSE1-02` → `B85-3083`），旧行就成了"幽灵端口"。插拔/换机后清理一次：
> 先确认 `python3 /opt/simops/agent.py /etc/simops/agent.json --once` 里只有真实模块，
> 再用 `DELETE /v1/ui/modems/<旧id>` 删掉历史行。

### 14.9 手机（Linphone 6.x）自动化设置 + SRTP 488 的真实根因（2026-12-15 实测）

工具：`platform-tools`（adb）+ `uiautomator dump` 读控件文本再 `input tap`，比按坐标瞎点稳。
本次装到 `C:/Users/biany/tools/platform-tools`，设备 `MI 9 / 2e7e4e36`。

**设置路径**（中文界面，6.2.12 实测）：

| 项 | 位置 | 值 |
|---|---|---|
| 账号 | 登录页 → **使用第三方SIP账户** → 我明白 | 1002 / 密码 / SIP域名 `zhaocai.dynv6.net` |
| 传输 | 同页，默认已是 **TLS** | 端口按 TLS 默认 **5061**，不用填 |
| 媒体加密 | 抽屉 → **设置** → **通话** → **高级通话设置** → 媒体加密 | **SRTP** |
| 强制媒体加密 | 同一页，开关 | 打开 |

> 媒体加密下拉只有四项：**None / SRTP / 后量子 Post Quantum ZRTP / DTLS**。
> **ZRTP 是 Linphone 自家的端到端协议**（后量子那项就是它），需要两端都支持 ZRTP 才能通；
> Asterisk 没有 ZRTP 模块，选它只会 488。交付给客户时必须选 **SRTP**（标准 SDES）。

#### 踩过的坑：开 SRTP 就 488，其实跟 Linphone 无关

现象：REGISTER 正常（TLS），一拨号就 `488 Not Acceptable Here`，日志
`res_pjsip_session.c: Couldn't negotiate stream 0:audio-0:audio:sendrecv (nothing)`，
但手机明明报了 `m=audio ... RTP/SAVP` 和四条 `a=crypto`（含 `AES_CM_128_HMAC_SHA1_80`）。

真实原因：**端点选错了**，不是套件不支持。`render_accounts()` 原来给每个分机渲染三套端点
（`1002` = UDP、`1002-tcp`、`1002-tls`），而 `media_encryption=sdes` 只写在 `-tls` 那套上。
Asterisk 判定入站请求的 endpoint 是**按用户名 = endpoint 名**匹配的，软电话用 `1002` 注册，
命中的永远是主端点 `[1002]`（绑 `transport=transport-udp`、无加密策略）→ 收到 SAVP 邀请直接拒。

修法（已进 `central/app_ext.py`）：**主端点不写 `transport=`**（UDP/TCP/TLS 都收），
并把 `media_encryption=sdes` + `optimistic=no` 写在**所有三套端点**上。

验证通过（2026-12-15 01:27）：

```
INVITE 手机 → m=audio 43662 RTP/SAVP 96 97 98 0 8 18 101 99 100
              a=crypto:1 AEAD_AES_128_GCM …
              a=crypto:2 AES_CM_128_HMAC_SHA1_80 …   ← 中心选中这条
200 OK 中心 → m=audio 13842 RTP/SAVP 8 0 100
              a=crypto:2 AES_CM_128_HMAC_SHA1_80 …
通道 PJSIP/1002-00000001 → 9999 Echo Up
pjsip show channelstats: alaw Rx 1043 / Tx 1043，丢包 0
```

> 副作用（有意为之）：现在**不支持 SRTP 的客户端一律 488**。要用明文软电话调试，
> 把某个分机的 `media_encryption` 两行去掉再 `pjsip reload` 即可，别改全局。

#### 想用别的客户端交叉验证（Zoiper / MicroSIP）

不是必须，Linphone 已通；但要证明"中心对任何标准 SDES 客户端都能通"，用 Zoiper 最快：

1. 手机装 **Zoiper**（Play 商店 `com.zoiper.android.app`；无 GMS 就下官网 APK），
   **先关掉 Linphone 的账号**（同一分机 `max_contacts=2`，但两条注册会互相顶掉）。
2. 新建账号 → 填 `1002` / `12345678` / 域名 `zhaocai.dynv6.net`。
3. **Domain / Outbound proxy** 写域名，**端口填 5061**，勾 **TLS**（Zoiper 里叫
   *Use TLS* / *Transport: TLS*）。
4. 媒体加密：Zoiper 免费版账号设置里是 **SRTP** 开关（有的版本在
   *Settings → Advanced → Media encryption*），打开；它默认套件就是
   `AES_CM_128_HMAC_SHA1_80`，正好是中心选中的那条。
5. 拨 `9999` 听回音；中心侧 `asterisk -rx 'pjsip show channelstats'` 应能看到
   alaw 收发、丢包 0。

> 注意：Zoiper 免费版若把 SRTP 归到付费项，会看到开关灰掉——那种情况说明它不支持，
> 不代表中心有问题；用 `asterisk -rx 'pjsip show endpoint 1002'` 确认
> `media_encryption: sdes` 就是中心侧配置正确。

**回音测试线**：中心 `[from-agent]` 有 `9999 → Answer(); Echo()`，拨 9999 就能自检
通道与双向音频，不花话费。

### 14.10 外呼打不通的三层坑（2026-12-15 凌晨，客户测试号 12580）

现象：手机拨 12580 → Linphone 提示"服务不可用或网络错误"。逐层剥开是**三个独立故障**叠在一起，
任何一个没修都表现为同一句提示：

| # | 层 | 现象 | 原因 | 修法 |
|---|---|---|---|---|
| 1 | 中心拨号计划 | 503 Service Unavailable，日志 `分机 1002 未绑定模块` | 编译 Asterisk 时没装 `libcurl4-openssl-dev`，configure 判定 `libcurl_cv_lib_curl_usable=no`，**`func_curl.so` / `res_curl.so` 根本没生成** → 拨号计划里所有 `${CURL(...)}` 返回空 | 装包后重编，拷 `res/res_curl.so` + `funcs/func_curl.so` 到 `/usr/lib/asterisk/modules/`，`module load res_curl.so` 再 `module load func_curl.so` |
| 2 | 中心→边缘中继 | 中心发 INVITE，边缘回 `401` 两三次后 `503`；边缘日志 `No matching endpoint found` / `Failed to authenticate` | 边缘 `[center]` 端点只有 `outbound_auth=`（自己注册用），**没有 `auth=`**；且边缘按"From 用户名"找不到端点（用户名是 `1002`，边缘没有这个端点） | 边缘 `[center]` 加 `auth=center-cred`，再加 `[center-identify] type=identify / endpoint=center / match=10.8.0.1` |
| 3 | 边缘拨号计划 | 边缘日志 `edge out 12580 via {"detail":"bad token"}`，`Dial(Quectel/{"detail":"bad token"}/12580)` | 换中心时**只换了 token，没换 IP**：`extensions.conf` 里两处 `${CURL(http://192.168.1.40:8443/...)}` 还指着老中心。边缘就在家里网段，能连上老中心，于是拿到 `bad token` 的 JSON 当成模块名 | `sed -i 's|192\.168\.1\.40:8443|10.8.0.1:8443|g' /etc/asterisk/*.conf` |

修完后的正确轨迹（中心）：

```
INVITE → 100 Trying → 183 Session Progress        ← 边缘已拨出
边缘: Executing [12580@from-central:10] Set(MODEM=B85-3083)
      Executing [12580@from-central:14] Dial(Quectel/B85-3083/12580,120)
```

#### 自检命令（部署完必看）

```bash
asterisk -rx 'core show function CURL' | head -3      # 有输出=func_curl 正常；报 No function=缺模块
asterisk -rx 'module show like curl'                  # 期望 res_curl.so + func_curl.so 两行 Running
asterisk -rx 'pjsip show endpoint center' | grep -i auth   # 边缘侧：InAuth 必须有值
asterisk -rx 'pjsip show identifies'                  # 边缘侧：center-identify → center / 10.8.0.1
grep -oE 'http://[0-9.]+:8443' /etc/asterisk/extensions.conf | sort -u   # 必须只剩 10.8.0.1
```

#### 模块卡在 Dialing 不会自己恢复

一通呼叫没被接听/没正常挂断，`chan_quectel` 会一直停在 `Dialing`，后续所有呼叫报
`Unable to create channel of type 'Quectel' (cause 44 - Requested channel not available)`。
`AT+CHUP` 排队也解不开，必须：

```bash
asterisk -rx 'quectel restart now B85-3083'      # 语法是 restart <now|gracefully|when convenient> <device>
asterisk -rx 'quectel show devices' | grep B85-3083   # 期望 Free
```

> 顺手清掉了 `quectel.conf` 里 `[B85-9981]`、`[B85-6058]` 两条早已拔掉的幽灵设备段落，
> 否则它们每 15 秒重连一次、日志刷 `unable to open ... No such file or directory`。

#### 关于短号与 NO CARRIER（后续实测更正）

修完上面三层，用户用手机手动拨 12580 **确实接通了**（中心 `183 Session Progress` 持续 21 秒，
对方是客服热线，走早期媒体播 IVR，之后手机挂断；CDR 记 `NO ANSWER / billsec 0` **属正常**，
不是没打通）。此前一次自动化拨测收到的 `NO CARRIER` 是被叫侧/网络瞬态，**不是平台问题**。

口径：平台侧只要看到中心 `Dial(PJSIP/<号码>@edge-<站点>)` + 边缘 `Dial(Quectel/<端口>/<号码>)`
且随后有 `183/180` 或 `200`，就说明链路已通；`NO CARRIER`/未接听属于被叫侧与运营商。
验收建议用 11 位号码；模块长时间停在 `Dialing` 无任何 URC 才用 `quectel restart now` 复位。
