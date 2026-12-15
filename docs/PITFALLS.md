# SIMOps 踩坑总表（持续更新）

> 每踩一次坑就往这里加一条；部署/改配置/交付前对照自查。
> 详细排查过程见 `DEPLOY.md` 对应小节。

## 一、编译与依赖（中心）

| # | 症状 | 原因 | 防错 / 修法 |
|---|---|---|---|
| 1 | `apt` 装不上 asterisk | Debian 13 (trixie) 源里已删除 Asterisk | 源码编 22.12.0，版本与旧中心对齐 |
| 2 | 外呼全 503、日志 `分机 X 未绑定模块` | 编译时缺 `libcurl4-openssl-dev` → `libcurl_cv_lib_curl_usable=no` → **`func_curl.so` / `res_curl.so` 未生成**，拨号计划 `${CURL()}` 全返回空 | apt 装 `libcurl4-openssl-dev` 重编；`res_curl` 与 `func_curl` 两个 `.so` 都要装（后者依赖前者）；自检 `core show function CURL` |
| 3 | 分机开 SRTP 直接 488 | 缺 `libsrtp2-dev` → 无 `res_srtp.so` | 编译前把 `libsrtp2-dev` 一起装；自检 `module show like srtp` |
| 4 | 编译时卡住不动 | `make install` 会去下 15MB 提示音 | kill 掉 `wget`，手动 `make samples` |
| 5 | 子目录 `make -C funcs` 报 `Makefile.moddir_rules: No such file` | Asterisk 的模块构建依赖顶层 Makefile | 只在顶层 `make -j4`，再拷 `.so` |
| 6 | `asterisk -rx` 全部 `Unable to connect` | unit 缺 `RuntimeDirectory=asterisk`，`/run/asterisk` 属主不对，`asterisk.ctl` 建不出来 | systemd unit 写 `RuntimeDirectory=asterisk` + `User/Group=asterisk` |
| 7 | apt 报 `dpkg frontend lock held by unattended-upgr` | 后台自动升级占锁 | `systemctl stop unattended-upgrades`，kill 进程，删 `/var/lib/dpkg/lock*` |
| 8 | 接口全 500、`permission denied for table modems` | `schema.sql` 以 postgres 身份导入，表属主是 postgres | `schema.sql` 末尾统一 `GRANT ALL ... TO simops` + `ALTER DEFAULT PRIVILEGES`（已进仓库） |
| 9 | `ufw` 刷屏 `uid is 0 but '/' is owned by 197608` | `tar czf .` 打包后解到 `/`，把 `.` 的属主（Windows uid）带进 `/` | 解包加 `--no-same-owner`，或事后 `chown root:root / /etc` |
| 10 | 离线包缺库（libasound2t64 / libcrypt1 等） | 预编译带 chan_alsa；最小系统没这些库 | 打包脚本用 `objdump` 对照 deb 清单做库自校验 |

## 二、分机与 SRTP（最容易反复踩）

| # | 症状 | 原因 | 防错 / 修法 |
|---|---|---|---|
| 11 | 软电话一开 SRTP 就 `488 Not Acceptable Here`，中心日志 `Couldn't negotiate stream (nothing)` | **端点选错**：主端点 `[1002]` 写了 `transport=transport-udp` 且无加密策略，`media_encryption=sdes` 只写在 `[1002-tls]` 上；Asterisk 按"用户名=端点名"匹配，软电话用 `1002` 注册永远命中主端点 | 主端点**不写 `transport=`**（UDP/TCP/TLS 全收），三套端点统一写 `media_encryption=sdes` + `optimistic=no`（已改 `central/app_ext.py`） |
| 12 | Linphone 选了"超强加密"后打不通 | 那是 **后量子 Post Quantum ZRTP**，Linphone 自家端到端协议，Asterisk 没有 ZRTP 模块 | 客户必须选 **SRTP**（下拉四项：None / SRTP / 后量子 ZRTP / DTLS） |
| 13 | 以为开了 SRTP 其实没加密 | SDES 的密钥放在 SDP 里，必须配 TLS；明文 UDP 上开 SRTP 等于白搭 | 信令强制 TLS + SRTP，`optimistic=no` 不许静默降级 |
| 14 | 手机提示证书不可信 / 抓包 7 字节 TLS Alert | Linphone APK 自带 rootca.pem，**不信任用户装的 CA** | 用公网信任证书（Let's Encrypt），不要给客户装自签 CA |
| 15 | 证书签好，外部连 5061 一直被 RST，抓包 `read 0 bytes` | `*.duckdns.org` 的 **SNI 被中间设备拦截**（dynv6 / dedyn.io / afraid.org / no-ip 正常） | 用 dynv6 之类；验收必须从**外网**实测握手，别只看本机 |
| 16 | 证书改了不生效 | pjsip 传输 `cert_file` 没指向新证书，或文件属主不是 asterisk | 脚本会改 pjsip.conf 并 `pjsip reload`；`chown asterisk:asterisk keys/*` |
| 17 | 找不到「媒体加密」开关 | 不在账号页，是全局设置 | Linphone 6.x：抽屉 → 设置 → 通话 → **高级通话设置** → 媒体加密 + 强制媒体加密 |

## 三、边缘（B85）与中继

| # | 症状 | 原因 | 防错 / 修法 |
|---|---|---|---|
| 18 | 换中心后隧道通、站点一直离线 | `/etc/simops/agent.json` 里的 `central`/`token` 仍是老中心（`site.env` 不会同步） | 直接改 `agent.json`；`token` 是中心全局 `SIMOS_TOKEN` |
| 19 | 边缘回 `401` 多次、`No matching endpoint found` / `Failed to authenticate` | `[center]` 端点只有 `outbound_auth=`（自己注册用），**没有 `auth=`**；且按 From 用户名找不到端点 | 边缘加 `auth=center-cred`；再加 `[center-identify] type=identify / endpoint=center / match=10.8.0.1` |
| 20 | 边缘日志 `edge out 12580 via {"detail":"bad token"}`，`Dial(Quectel/{"detail":"bad token"}/12580)` | 换中心只换了 token，**没换 `extensions.conf` 里两处 `http://192.168.1.40:8443`**；边缘能连上老中心，拿到 bad token JSON 当模块名 | `sed -i 's\|192.168.1.40:8443\|10.8.0.1:8443\|g' /etc/asterisk/*.conf`；自检 `grep -oE 'http://[0-9.]+:8443' extensions.conf \| sort -u` |
| 21 | 公网能摸到 56060 / 5038 | 防火墙放太宽 | 56060、5038 只放 `10.8.0.0/24`；公网只开 5061/56061/8443/51820/10000-20000 |
| 22 | 换中心后旧中心的口令还能注册 | 老中心 `pjsip.conf` 里还留着 `[edge-WYSE1]` 之类段落 | 删掉不用的中继三段（endpoint/aor/auth） |

## 四、模块（chan_quectel）

| # | 症状 | 原因 | 防错 / 修法 |
|---|---|---|---|
| 23 | 插上新模块没声音 / 603 | 只写 `quec_uac=1` 或只写 `uac=1` | 两个必须同写，且配 `audio=` / `alsadev=` |
| 24 | 偶发 timeout / 串口冲突 | `data=` 误写成 if03，与 agent 抢同一个 AT 口 | `data=` 固定用 by-path 的 **if02**，if03 留给 agent |
| 25 | 2 块模块显示 3 个端口 | `AT+GSN` 返回的是 IMSI 被当 IMEI；agent 的 workers 只增不减 | 用 `AT+CGSN`，`imei==imsi` 判无效；热插拔时删掉不在发现列表的 worker；清历史幽灵端口 `DELETE /v1/ui/modems/<旧id>` |
| 26 | 模块卡在 `Dialing`，之后所有呼叫 `cause 44 - Requested channel not available` | 上一通未正常释放，`AT+CHUP` 排队也解不开 | `quectel restart now <id>`（语法 `restart <now\|gracefully\|when convenient> <device>`） |
| 27 | 日志每 15 秒刷 `unable to open ... No such file` | `quectel.conf` 里残留已拔掉的幽灵设备段落 | 删掉对应 `[端口ID]` 段，`module reload chan_quectel.so` |
| 28 | 拨短号偶发回 `NO CARRIER` | 被叫侧/卡种限制，**不是平台问题**；同一张 CMHK（454-12）卡手动拨 12580 实测能通（183 早期媒体播 IVR） | 用 11 位号码验收；短号是否接通看运营商，客户热线常播早期媒体，CDR 记 NO ANSWER/billsec 0 正常 |
| 29 | 关机后网页端口仍显示在线/有信号 | 端口状态靠 15s 心跳，站点不在线没人改状态 | `site_offline_watcher` 90s 阈值 + 接口按站点心跳判 offline、csq 置空 |
| 30 | 卡池里的卡都拔了，SIM 卡库还一直显示"卡池 B-PVE1:1" | 卡被拔走时只给 `card_positions.gone_at` 打了时间，**`sims.bank_id/slot` 没清**；前端又直接显示 `sims.bank_id`（更严重：派单 SQL 只挑 `bank_id is not null`，会把不在池里的卡派出去） | `post_positions` 的 absent 分支同步清 `sims.bank_id/slot`；`/v1/ui/sims` 以 `card_positions.gone_at` 为准把 bank/slot 置空；存量数据一条 SQL 修（`update sims s set bank_id=null, slot=null from card_positions cp where cp.iccid=s.iccid and cp.gone_at is not null`） |
| 31 | 插了 hub + 4 个模块，网页上看不到 | 后端其实已识别（`/v1/ui/modems` 返回 5 条），但**前端根本没有轮询**，只在操作后刷新；插拔后必须手动点"刷新"或 F5 | `app.js` 加 15s 静默 `setInterval`（输入框聚焦 / 弹窗打开 / 标签页隐藏时跳过）；版本号 `?v=` 一并升，防浏览器缓存旧 js |
| 32 | 新端口被起名成 `B85-9982`、`B85-9630` 这种怪名字 | `_next_label` 的正则 `^B85-(\d+)$` 把 **IMEI 后四位的 id**（`B85-9981`）也当成序号，最大值跳到 9981 | 正则改成 `\d{1,3}`（只认 1~3 位序号）；已存在的乱名用 `PUT /v1/ui/modems/{id}` 重命名为 `B85-01..05` |
| 36 | 模块收到短信但网页永远看不到（短信接收全静默） | **四重叠加**：① `agent.py` 的 `+CMGL` 正则被补丁脚本写坏，`\s`/`\d` 变成 `/s`/`/d`，永远匹配不上（还合法不报错）；② `sms_poll` 没先 `AT+CMGF=1`，模块重启后默认 PDU 模式；③ 模块把收到的短信存 **ME**，`AT+CPMS?` 默认是 SM（0 条），只读 SM 永远为空；④ 只查 `REC UNREAD`，模块/工具列一次就可能标成 `REC READ` 而漏掉 | `sms_poll` 固定顺序：`AT+CMGF=1` → `AT+CPMS="ME"` → `AT+CSCS="GSM"` → `AT+CMGL="ALL"`（读完 `CMGD` 删除防重）；正则改无转义写法 `[+]CMGL:[ ]*([0-9]+),[ ]*"[^"]*",[ ]*"([^"]*)"`；排障先直接 AT：`AT+CPMS?`、`AT+CMGL="ALL"` 看模块里到底有没有 |
| 37 | 本机号码突然变成 `85222117777`（其实是客服热线） | `_extract_msisdn` 只要是 `+852 xxxx xxxx` 就捡，把 CMHK 服务短信里的"企業客戶熱線"当成号码，还覆盖了 `modems.msisdn` | 号码前必须带 `號碼/号码/本机号码/number` 字样；已误写的用 `update modems set msisdn='' where id='...'` 清掉 |
| 38 | 打开 `/ui/` 不弹账号密码框，直接进去了 | 旧版把**全局 API 令牌**存在浏览器 `localStorage.simops_token`，`boot()` 见有 token 就直接 `/v1/auth/me`（令牌算 `from_token=true` 管理员），绕过登录框 | `boot()` 拿到 `/v1/auth/me` 后若 `from_token` 为真，清掉本地 token 并弹 `askLogin()`；"用中心访问令牌进入"入口只在内存用、不再写 localStorage；`?v=` 升版本防旧 JS 缓存 |
| 39 | 4 个 hub 上的模块同时从网页下线 | 不是软件问题：B85 内核日志 `usb 4-1: USB disconnect` + `3-10.x device disconnected`，整个 VIA hub 掉了，只剩板载那 1 个 EC25 | 查 hub 供电/接触；重插后 agent 10s 内自动重新接管，不用重启服务 |
| 40 | 设置页点「保存并应用」报错 `missing query modem_id/peer/body` | `@app.post("/v1/ui/op")` 装饰器被错放到后面的 Pydantic 类 `SmsSendIn` 上（类被当成了接口，签名变成短信发送的三个查询参数），真正的 `ui_op` 没挂路由 | 装饰器移回 `def ui_op(...)` 上方；改完 `ast` 扫一遍有没有带装饰器的 class；另：系统设置→本地网络目前仍是演示页，保存只写 events 并不会改终端网络，终端真实网络在 Debian `/etc/network/interfaces`（B85 已 `inet dhcp`） |
| 41 | 模块/卡拔了网页还一直显示（历史缓存） | 心跳只把拔掉的口标 `offline`、不删行；卡库把没挂在端口上的孤立卡也照样列出；统计把 offline 也算进总数 | 后端 `ui_modems` 给每行算 `present`（站点在线且 status 非 offline/dead），`ui_sims` 给每张卡算 `present`（在在线模块上 **或** 在卡池在位）；统计只算 present；前端只显示 present，拔掉的模块/卡收进「清理已拔除端口 / 清理无实物卡」，并提供 `DELETE /v1/ui/sims/{id}`（在位/有进行中分配/在卡池的卡拒绝，历史分配随卡删、记录保留） |
| 42 | 换新浏览器打开 `/ui/` 一直白屏，登录弹窗也不出，右上角还写着 `admin` | 没登录时 `boot()` 先 `render()`，此时 `DATA.stats = {}`，`pageInfo()` 直接取 `st8.modems.total` 抛 `TypeError`，后面的 `askLogin()` 根本没执行；`index.html` 里 `.who` 还写死了 `admin` | `pageInfo()` 对统计逐项兜底（`sims/modems/sms24h/calls24h` 缺省空对象）；`index.html` `.who` 留空、`renderMenu()` 未登录时置空、退出也清空；改完务必用**全新无缓存的浏览器/无头 Chrome**验证 `/ui/` 能弹登录框 |
| 43 | 新建只有「通话记录只读」的账号登录失败：`登录失败：/v1/ui/modems -> 403` | `loadData()` 用 `Promise.all` 一次拉所有页面接口（modems/sims/sms/stats…），只给 `view:calls` 的账号调 `/v1/ui/modems` 403，整个 Promise 被拒绝，登录流程随之失败 | `loadData()` 每个接口单独兜底（`safe(path, 默认值)` 捕获 403 返回空数组/空对象），没权限的页面自然空着但能登录；权限测试必须用**只勾部分权限的账号**，不要只用 admin 测 |
| 44 | 点「清理已拔除端口/无实物卡」弹窗，再点「确定」没任何变化、提示还在 | 弹窗只把行列出来，`openDialog(..., null)` 的「确定」只关弹窗不执行删除；用户以为确定=清理，结果残余还在 | 清理弹窗的「确定」改成**批量删除列表里全部项**（逐条调 `DELETE`，汇总成功/失败 toast 并 `reloadData(); render()`），行内「删除」保留单删；UI 改完要实际点一遍确定验证数据库和提示都变化 |
| 45 | 发版脚本中心包漏文件，客户机升级后中心起不来 | `make-release.sh` 手写中心包文件清单，新增 `rbac.py` 后清单没同步；只拷贝了 app.py/app_ext.py/mcc.py/cdr_ingest.py | `make-release.sh` 补 `rbac.py`；发布前把打好的 center 包解到临时目录 `python -c "import app"` 或至少 `python -m py_compile` 全量检查一遍，别只测本机源码 |
| 46 | 版本矩阵显示中心还是旧版 / 边缘「需更新」`drift=true` | 手工改了 `/opt/simops/VERSION` 后**没重启服务**：中心 app 与边缘 agent 都在启动 import 时把版本号读进内存（`AGENT_VERSION`），文件改了进程不知道，两边各自报旧版本 | 同步版本号后重启 `simops-api`（中心）与 `simops-agent`（边缘），再看 `/v1/ui/versions` 确认 `app=agent_version` 且 `drift=false`；正式发版走 `simops-update` 会自动重启 |
| 47 | 新建分机点保存只看到「保存失败…」，不知道错在哪 | 表单里「分机号」只有 placeholder `1001` 看起来像已填，用户以为是默认值没填/填错 → 后端 400；同时弹窗在提交前就关闭，错误只以 1.9s toast 一闪而过，输入也丢了 | 新建分机自动填入下一个空闲分机号（1001 起）；保存前前端先校验 3~8 位数字且不以 0 开头；失败时把错误显示在重新打开的弹窗顶部并保留已填内容；后端仍保留同样的校验作最后防线 |

## 五、发布与更新（GitHub）

| # | 坑 | 防错 |
|---|---|---|
| 33 | 给客户端发了私钥 | 客户端只放**公钥**验签；私钥永不出本机 `~/.ssh/secrets/` |
| 34 | GitHub 报 `Key already in use` | 用独立部署密钥 + `Host github-simops` 别名，别复用别的仓库 key |
| 35 | 签名校验在 Windows 上失效 | 仓库加 `.gitattributes` → `* -text`，防换行符转换 |

## 六、测试与自查

| 手段 | 用法 |
|---|---|
| 回音线 | 拨 `9999`（中心 `[from-agent]`，`Answer(); Echo()`），验通道和双向音频，不花钱 |
| SRTP 验收 | `asterisk -rx 'pjsip show channelstats'` 看 alaw Rx/Tx 与丢包 0；200 OK 里应有 `a=crypto:2 AES_CM_128_HMAC_SHA1_80` |
| 外呼验收 | 中心日志出现 `Dial(PJSIP/<号码>@edge-<站点>)`，边缘出现 `Dial(Quectel/<端口>/<号码>)`；只看到 REGISTER 200 不算通 |
| 必备自检 | `core show function CURL`、`module show like curl`、`pjsip show endpoint <ext> \| grep media_encryption`、`pjsip show identifies`、`quectel show devices` |

## 七、工程习惯（血泪）

1. **改线上文件前先备份**，改完立刻自检（`bash -n` / `asterisk -rx 'dialplan show ...'`）。
2. **`python - <<'PY'` / heredoc 写线上文件极易被截断或吞引号**：要写文件就写成独立 `.py`/`.sh`，`scp` 上去再执行（本项目已两次因此吃亏）。
3. **`tar` 解到 `/` 一定加 `--no-same-owner`**。
4. **嵌套 ssh 引号灾难**：一律"本地写脚本 → scp → 远端 bash 执行"。
5. **Asterisk 日志默认只有 notice**：排障先在 `logger.conf` 加 `full => notice,warning,error,debug,verbose` 再 `logger reload`，否则等于盲猜。
6. **别用 `tail` 截断日志后下结论**（曾误判 pjsip.conf 被清空，其实只是 `tail | grep` 输出被截）。

## 八、每次部署/升级前后必跑的自检清单（2026-12-15 补）

改中心代码：
1. `python -c "import ast; ast.parse(open('simops/central/app.py',encoding='utf-8').read())"`，发布前再检查所有 import 的模块都已进包（尤其 `rbac.py`）。
2. 改完前端 `app.js` 用 `node -e "new Function(fs.readFileSync(...))"` 语法自检，同时把 `index.html` 的 `?v=` 版本号升一位，避免浏览器吃旧缓存。
3. 上传后 `systemctl restart simops-api`，确认 `active`，再依次冒烟：
   - `curl http://127.0.0.1:8443/v1/healthz`
   - 管理员登录 `/v1/auth/login` → 拿 session token 调 `/v1/ui/stats`、`/v1/ui/modems`、`/v1/ui/sims`
   - 只读账号（如 guest 只勾 `view:calls`）登录并确认只看到通话记录，控制台无 403 报错
4. 用**全新无缓存 profile** 的无头 Chrome 打开 `http://<中心>:8443/ui/` 确认弹出「登录 SIMOps」；这能抓住 `pageInfo` 空数据崩溃、旧 localStorage 令牌绕过登录等问题。
5. 改打包/发版脚本后，把生成的包解到 `/tmp` 检查核心文件齐全：`app.py app_ext.py rbac.py mcc.py cdr_ingest.py ui/app.js ui/index.html schema.sql`；边缘包 `agent.py voice_auto.py VERSION simops-quectel-watchdog.sh simops-quectel-watchdog.service`；验证签名再 `--publish`。
6. 新增数据库列时同步加 `simops/update/migrations/NNNN_xxx.sql` 并确认云端列已存在（老库属主是 postgres，应用进程自己 ALTER 会失败）；部署后 curl 对应接口确认字段有值。

改边缘/模块：
1. 改 `agent.py` 先 `python -m py_compile`，上传到 B85 **先备份**再替换、`systemctl restart simops-agent`，`tail /var/log/simops-agent.log` 确认 `已启动 N/N 个口`。
2. 短信问题先在模块上直接查：`AT+CPIN?`、`AT+CPMS?`、`AT+CMGF=1`、`AT+CPMS="ME"`、`AT+CMGL="ALL"`，确认消息在 SM 还是 ME，再对照 `sms_poll` 是否设了 `CMGF=1` / `CPMS="ME"`。
3. 模块下线先看 B85 `dmesg | tail`：`USB disconnect` 是 Hub 供电/接触问题，不是软件；重插后等 10s 让 agent 自动接管。
4. 实物对应自查：拔掉模块/卡后刷新页面应自动消失；删端口/删卡前确认无进行中分配（在位会 409）。
5. 通话类故障先看边缘：`simops-quectel-watchdog.sh --check`（State 与通道数）、`systemctl is-active simops-quectel-watchdog`、`asterisk -rx "quectel show devices"`；拨号 403 且日志有 cause 44 多半是模块卡在 Dialing，等看门狗自动 CHUP/重启（约 9~15 秒）即可，不用手工重启。

交付/发版：
- 文档（`PITFALLS.md`/`DEPLOY.md`/`ACCESS.md`/`CLIENT-SETUP.md`）改动后同步拷到 `simops-release/docs/` 一并 commit/push，GitHub 上可查。
- 版本号改 `simops/VERSION` → `simops-release/tools/make-release.sh --src ../simops --notes "..." --publish`，推完在 GitHub 看 `stable/manifest.json` 的 version 与 notes 是否更新。
- 部署到机器时若手工改 `/opt/simops/VERSION`，改完必须重启中心 `simops-api` 和边缘 `simops-agent`，再用 `/v1/ui/versions` 确认 `drift=false`。
| 48 | 主叫在拨号/早期媒体阶段先挂断，下一通 12580 提示 403（日志 `Request to call on device which can not make call at this moment` / cause 44） | chan_quectel 状态机缺陷：Quectel 通道已随主叫挂断被销毁，但模块没收到 `AT+CHUP`，`quectel show devices` 停在 `Dialing/Active`，驱动自己不会自愈，后续每通 Dial 都 cause 44 → 中心转 403 | 边缘启用 `simops-quectel-watchdog.service`：对每个模块独立判断「状态 Dialing/Active 且 `core show channels` 无 `Quectel/<id>-` 通道」，连续 3 次（≈9s）先 `quectel cmd <id> AT+CHUP`，仍非 Free 再 `quectel restart now <id>`，冷却 45s；排查用 `simops-quectel-watchdog.sh --check`；注意 `Not connec` 中间有空格，解析不能只取 `$3`；agent 心跳上报 `qstate`，网页端口页显示「模块通道」 |
| 49 | 中心启动日志打印「modem qstate/label 列创建失败 must be owner of table modems」，接口 500 `UndefinedColumn` | 老库表属主是 `postgres`，应用角色 `simops` 只有 DML 权限没有 ALTER；startup 里 `alter table` 失败只 print 不退出 | 新增列写进 `simops/update/migrations/NNNN_xxx.sql`，由 `simops-update` 以 postgres 身份执行（已加 `0001_qstate.sql`）；手工补列用 `sudo -u postgres psql -d simops -c "alter table ..."`；部署后 curl 接口确认字段真的存在，不要只看 startup 没报错 |
| 50 | 客户机升级中心后 `rbac.py` 没更新 / 老边缘升级后仍没有看门狗服务 | `simops-update` 的 center 备份/回滚/安装三处文件清单也漏了 `rbac.py`；edge 只装 `agent.py/voice_auto.py/VERSION`，辅助脚本从不下发 | `simops-update` 三处清单补 `rbac.py`；edge 装完主程序后若包内有 `simops-quectel-watchdog.sh/.service` 就安装到 `/usr/local/bin`、`/etc/systemd/system` 并 `daemon-reload && enable --now`；`make-release.sh` 边缘包同步打进这两个文件 |
| 51 | 拨号后一直转圈圈、不通不响铃，要等满 120 秒才结束 | ①运营商侧返回失败：日志 12580 约 37~39 秒后 `Receive NO CARRIER`、10086 约 17 秒后 `Receive NO CARRIER`（呼叫已拨出但没接通）；②chan_quectel 收到 NO CARRIER 只打 WARNING 日志，不挂断已建立的 Quectel 通道，Dial 只能干等 120s 超时，之后模块状态还停在 Dialing | watchdog 新增增量读 `/var/log/asterisk/full`：捕获 `at_response.c: [<模块>] Receive NO CARRIER/BUSY/ERROR/NO ANSWER` 且存在 `Quectel/<模块>-` 通道时，立刻 `channel request hangup`（1~3 秒内让主叫得到失败，不再转圈）；模块残留状态由原有 CHUP/restart 逻辑复位。NO CARRIER 属于运营商侧未接通，要查卡/号码本身（语音权限、余额、短号是否可达），不是软件能接通的 |
| 52 | 大部分时间 403（`Request to call on device which can not make call`），偶尔才能打通，人工 `quectel restart now` 后恢复 | 根因在 **chan_quectel 1.1 rev43 驱动**，不是看门狗不够快：①`RES_NO_CARRIER/RES_BUSY` 只打日志 `return 0` 不释放 cpvt；②本地挂断 `AT+CHUP` 成功只回 `OK` 时不清 `CALL_STATE_DIALING`（单通时后续 `AT+CLCC` 只回裸 OK，`at_response_clcc()` 根本不执行）。两者都让 `pvt->dialing=1`、`Calls/Channels: 1 Dialing: 1` 永久残留，下一通直接 cause 44→403，直到重载模块 | 已修补并重新编译 `chan_quectel.so`（补丁/产物/步骤见 `simops/edge/chan_quectel-fix/`）：NO CARRIER/BUSY 走 `at_response_call_failed()` 释放 cpvt；AT+CHUP 成功/失败响应把 `task->cpvt` 置 `CALL_STATE_RELEASED`；顺带修 gcc14 编译错误。部署到 `/usr/lib/asterisk/modules/chan_quectel.so` 后连续「拨出→挂断→再拨」实测第二通正常；看门狗保留兜底，正常不再触发。另外驱动返回 NO CARRIER 表示运营商侧未接通（12580 偶发如此），重拨即可，不再被 403 卡死 |
| 53 | （结论已被 #54 纠正）曾把「12580 能听到 IVR/能按键但话单全 NO ANSWER」误判成网络侧未接通 | 用户实测 12580 运营商侧其实已接通、按拨号键查询有效；Asterisk 记 NO ANSWER 是驱动没识别到应答（见 #54）。本条的中间观察仍有效：部分呼叫确实约 30~50 秒后 `Receive NO CARRIER`（网络侧失败，重拨即可）；把 `AT+QCFG="ims"` 设 1 会让 EC20F 直接 `No Service`，必须回退 0 并 `quectel restart now` | 判断是否接通要看「是否听到 IVR/能否 DTMF 交互 + 边缘通道是否 Active」，不要只看 CDR 的 disposition；NO CARRIER 的网络侧失败与「接通但没记上」是两件事 |
| 54 | 打 12580 能听到语音、按拨号键查询有效，但网页话单一直是 `NO ANSWER / billsec=0`，中心 Asterisk 一直显示 making progress | chan_quectel 的初始化列表把 `AT^DSCI=1` 伪装成 `CMD_AT_Z`，quectel.conf 里 `resetquectel=no` 时整条被跳过；而且 EC20F 在这个网络下接通后不会主动发 `^DSCI` URC。驱动只有收到 `^DSCI` 事件才 `change_channel_state(ACTIVE)` → 呼出分支发 `AST_CONTROL_ANSWER`；收不到就永远停在 Dialing/Progress，中心看到的一直是早期媒体→CDR 记 NO ANSWER。通话中手动 `asterisk -rx "quectel cmd B85-3083 AT+CLCC"` 后驱动立刻变 `Active 1`，证实可用 CLCC 判断接通 | 给 `chan_quectel.c` 加补丁：存在 `CALL_STATE_DIALING/ALERTING` 通道时把监控线程 poll 超时缩到 2s，超时后发 `AT+CLCC`（代替 AT ping），`+CLCC` state=0(active) 走既有 `at_response_clcc` → ACTIVE → `AST_CONTROL_ANSWER`；编译新 `.so`（md5 `f587cda5b03e4406e0c33b3f4f6b48c6`，存档 `simops/edge/chan_quectel-fix/` 含 `chan_quectel.c.patch` + `at_response.c.patch`）部署重启。实测拨 12580 约 18s 自动变 `Active 1`，不再依赖人工 CLCC |
| 55 | 手机拨普通手机号显示「未找到用户」（Linphone User not found），日志 `to extension '+8615816368234' rejected because extension not found in context 'from-agent'`；误以为网页号码处理里残留 +86 规则 | `num_rules` 表已是空的、`/v1/num` 返回原号码；真正来源是 **Linphone 账号设置里的 Prefix（前缀/国家码）填了 86**，拨号时软电话自己把 `158...` 变成 `+86158...`。中心 `[from-agent]` 只有 `_X.`（纯数字），`+` 开头不匹配任何 extension → 直接 404；这一步根本没走到号码处理 | ①手机端：Linphone → 设置 → 该 SIP 账号 → 编辑 → 把 **Prefix / 前缀** 清空并保存（顺手关掉 Replace + by 00）；②服务端兜底：中心 `[from-agent]` 增 `_+X.`，`+86` 开头去掉 `+86` 后必须 `Goto(from-agent,${NUM},1)` 回到 `_X.` 入口（不能直接跳 `originate`——那样会漏掉 `BIND` 查询，MODEM/SITE 为空，Dial 变成 `PJSIP/158...@edge-` 仍然 404/未找到用户），其他 `+XX` 先 Congestion；模板 `simops/asterisk/center-extensions.conf` 同步并 `dialplan reload`；排查用 `grep "extension not found" /var/log/asterisk/full` |
| 56 | 端口页"模块通道"想显示通话中/时长，若只判断 `Active` 会漏掉真实通话 | `quectel show devices` 的 State 列在接通后返回的是 `Outgoing/Incoming/Both`（`pvt_call_dir()`），拨号中是 `Dialing/Ring`，并非字面 `Active`（`Active 1` 只在 `quectel show device state` 的另一个字段里） | 后端 `modems` 加 `qstate_since`（migration `0002`），心跳 upsert 在 qstate 变为通话态/拨号态时置 now()、切到 Free 时清空；`/v1/ui/modems` 返回 `qstate_sec`；端口页把 `Outgoing/Incoming/Both/Active` 都映射为通话中并实时显示"已通话 mm:ss"、`Dialing/Ring` 显示"已等待 mm:ss"，前端每秒走字，15s 心跳兜底校正 |
| 57 | 4 位分机互拨（1008 打 1002）不通，或被当外呼拨到手机 | 中心 `[from-agent]` 的分机互拨规则是 `_1XX`（只有 3 位），而分机号都是 4 位（1002/1008），匹配不到就会落到 `_X.` 外呼分支 | 规则改成 `_1XXX`（`[from-agent]` 和 `[internal]` 都改，模板 `simops/asterisk/center-extensions.conf` 同步），`dialplan reload`；分机互拨不查 BIND，所以 1008 不必绑定模块也能打；需要外呼才绑 modem |
| 58 | 通话记录呼入那一行显示「主叫空 / 被叫 本机」，看不出是哪个分机接的；呼出一律显示「坐席」 | 前端 `DATA.cdr` 写死 `caller: in ? peer : "坐席"`、`callee: in ? "本机" : peer`，calls 表根本没保存本地分机号（CDR 的 src/dst 只有 direction/peer） | `calls` 加列 `ext`（migration `0003_calls_ext.sql`）：`cdr_ingest` 入库时把本地分机号写入（呼出=src / 呼入=dst），已有记录用 Master.csv 按 cdr_uid 回填；`/v1/ui/calls` 返回 ext；前端呼入显示 `主叫=peer(空则未知号码) / 被叫=ext`，呼出 `主叫=ext / 被叫=peer` |
| 59 | 手机 PortSIP UC 登录一直「登录中…」最后报 503，中心日志完全没有 REGISTER | PortSIP UC 登录页没有端口字段且默认 5060（选 TLS 也一样）：日志 `Opening new connection to V4 177.5.70.91:5060 TLS` 握手超时 → 本地生成 `503 Transport failure: no transports left to try`；另外其通话加密 SRTP 默认「从不」，中心 `media_encryption=sdes, optimistic=no` 会 488/无媒体 | 域名栏填 `zhaocai.dynv6.net:5061`（带端口）、出站代理留空、传输 TLS、证书校验开；设置→高级→通话加密 SRTP→始终；有 Clash 等 fake-IP 代理时带端口后也能注册，不行就临时关代理排除 |
| 60 | 1002 拨香港号码（手机自动加 `+852`，如 `+85262659271`）立刻提示 "Service Unavailable"，日志 `SIP/2.0 503 Service Unavailable`，但同一号码不带 `+852` 直接拨 8 位能拨出去 | 中心 `[from-agent]` 的 `_+X.` 只放行 `+86`，其他 `+` 号（含 `+852`）走 `other → Congestion()` 被转成 503；`+86` 能通是因为先去掉 `+86` 再用 `Goto(from-agent,${NUM},1)` 回落 `_X.`，而边缘 `[from-central]` 只有 `_X.` 也匹配不了 `+` 号 | `_+X.` 增加 `+852` 分支：`EXTEN:0:4 = "+852"` → `Set(NUM=${EXTEN:4})` → `Goto(from-agent,${NUM},1)`，把香港号按 8 位本地号从绑定模块呼出；模板 `simops/asterisk/center-extensions.conf` 同步，`/etc/asterisk/extensions.conf` 替换备份后 `asterisk -rx "dialplan reload"`，`dialplan show from-agent` 确认出现 `[hk]` 分支；手机端不用改设置 |
| 61 | 给云端加拨号规则后，所有外呼（含不带 `+` 的号码）一拨就"拨打失败"，日志 `out MODEM={"detail":"bad token"} SITE= -> 号码`、`Dial(PJSIP/号码@edge-,120)` 后 404 | 把仓库模板 `simops/asterisk/center-extensions.conf` **整文件覆盖**到云中心 `/etc/asterisk/extensions.conf`：模板里的 `t=` 是实验室令牌（`b35d…`），云端服务 `SIMOS_TOKEN` 是另一个（`dd5f…`），`/v1/agent/<分机>` 返回 401 JSON → MODEM/SITE 为空；云端文件还比模板多 9999 回音、`[from-edge]` 的 expect 地址也不同 | 云端文件先 `cp` 备份，只改需要的那几行（或用 python 做定点替换后 `dialplan reload`），改完 `diff` 备份确认只差预期行；验证 `curl "http://127.0.0.1:8443/v1/agent/1002?t=<云端令牌>"` 返回 `B85-3083@B85`，再用手机拨 `9999` 和一个外呼号码各试一次；模板顶部已加警示并补上 9999 |
| 62 | EC20F（固件 EC20CEFAGR08A03M4G）"支持 VoLTE"但打不进电话：`AT+QCFG="ims"` 返回 `0,1`，下午设 `ims=1` 后模块 No Service，于是回退 | ① `AT+QCFG="ims",1` **重启后才生效**，设完立刻查注册状态拿到的还是旧值（会把"尚未生效"误判成"已注册"或"无服务"）；② EC20F 不支持 `AT+QIMSREGSTATUS?`/`AT+CIREG?`/`AT+QSPN?`，IMS 注册状态要看 `AT+QCFG="ims"` 的**第二个值**（`1,1`=VoLTE 已启用并注册，`1,0`=启用未注册）；③ 模块重启后 USB 串口号会重排（`/dev/ttyUSB3` 变成 `ttyUSB8`），脚本写死 ttyUSB 号会连不上 | 通过 B85 辅助串口 `/dev/serial/by-path/pci-0000:00:14.0-usb-0:6:1.3-port0`（用 by-path，不用 ttyUSB 号）用 `agent.AT` 发 `AT+QCFG="ims",1` → `AT+CFUN=1,1` → 等 AT 口回来后每 5 秒查 `QCFG="ims"`/`CREG?`/`CEREG?` 约 1 分钟；2026-12-15 17:27 实测重启后 `+QCFG: "ims",1,1`、`CGACT: 5,1`（`ims` APN 通道已激活并拿到 10.x 地址）、CREG 仍为 2,5，通话驱动正常重连。MBN 配置档保持默认 `Volte_OpenMkt-Commercial-CMCC`（`AutoSel=1`，手动 `Select` 其他在重启后会被改回，无需改）。排查类 AT 走辅助串口，不要连续 `quectel cmd`（见 #59 前后的教训） |
