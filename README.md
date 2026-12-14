# simops-releases

SIMOps 的**更新发布仓库**。里面只有三样东西：签名清单、代码包、公钥。

客户现场的中心服务器会定时来拉这里（`simops-update.timer`，每天 4 次带随机延迟），
验签通过才升级，失败自动回滚。

- 仓库地址：<https://github.com/long1993win/simops-releases>
- 清单直链：<https://raw.githubusercontent.com/long1993win/simops-releases/main/stable/manifest.json>

> 这个仓库**不存放任何私钥、密钥、数据库、客户数据**。私钥只在你自己的机器上。

## 目录

```
stable/manifest.json        最新版清单（被签名）
stable/manifest.json.sig    清单签名（ed25519）
stable/pkg/center-<ver>.tar.gz   中心代码包（app/ui/schema）
stable/pkg/edge-<ver>.tar.gz     边缘代码包（agent/voice_auto）
keys/simops-update.pub      长期公钥（客户机钉住的这一份）
archive/<ver>/              历史版本留档（方便指定版本回装）
docs/                       部署/权限/客户端/踩坑文档（与产品目录同步的只读副本）
tools/make-release.sh       打版 + 签名 + 可选推送
```

## 一次性准备

1. 建仓库（公开，**必须 public**：私有仓库要凭据，不能把 token 发给客户）：

   ```bash
   # 网页建空仓后
   cd simops-release
   git init -b main
   git add -A && git commit -m "init: 发布仓库与长期公钥"
   git remote add origin git@github.com:long1993win/simops-releases.git
   git push -u origin main
   ```

2. 私钥备份（丢了就再也签不了新版，客户只能靠旧公钥认旧签名）：

   ```bash
   # 现在这把在 ~/.ssh/secrets/simops-release.key
   # 拷到离线 U 盘 / 密码管理器里各存一份，别放服务器、别进 git
   ```

3. 记下公钥指纹，交付时贴在合同附件里，客户可自行核对：

   ```bash
   openssl pkey -pubin -in keys/simops-update.pub -outform DER | sha256sum
   ```

## 发版流程

```bash
# 1) 在产品仓库改代码，把 simops/VERSION 改成新版本号（形如 2026.12.20.1）
# 2) 打版（私有主机上执行，私钥只在这台机器上）
tools/make-release.sh --src /path/to/simops --notes "修了通话记录丢第一通" --publish
```

`--publish` 会 `git commit && git push`。**不要把私钥带进仓库**，`.gitignore` 已经挡住 `*.key`。

版本号规则：`日期.序号`，比较用版本序（`sort -V`），所以 `2026.12.20.10` 大于 `2026.12.20.9`。

## 客户端怎么用

装一次（之后全自动）：

```bash
install -m 755 simops-update /usr/local/bin/
install -m 644 keys/simops-update.pub /etc/simops/update.pub
install -m 644 update.example.json /etc/simops/update.json   # 改 OWNER/仓库名与 token
install -m 644 simops-update.service simops-update.timer /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now simops-update.timer
```

日常：

```bash
simops-update status      # 当前版本、上次结果、可回滚版本
simops-update check       # 只查不升（0 最新 / 10 有新版 / 20 跨度太大需整包）
simops-update apply --yes # 手动升一次
simops-update rollback    # 回到上一版
```

完全离线的客户：把 `stable/` 整个目录拷进 U 盘，执行
`simops-update apply --from /media/usb/stable --yes`——**和在线是同一条校验/回滚路径**。

## 安全边界（别越线）

- **公钥可以公开**：它只能验证，不能签发；
- **私钥绝不能给客户**，也不能放到任何一台客户机器上：拿到私钥的人可以给所有客户推任意代码；
- 客户机只信任 `keys/simops-update.pub` 这一把，换不掉（改它需要客户 root，而 root 在客户手里）；
- 清单里的 `sha256` 只防传输损坏，**真正的信任来自签名**；
- 升级失败会回滚并写 `/var/lib/simops/update-state`，中心网页「系统信息 → 版本与更新」能看到。

## 密钥轮换（两年一次或怀疑泄露时）

1. 生成新钥：`openssl genpkey -algorithm ed25519 -out simops-release-2028.key`
2. 把新公钥**同时**放进 `keys/`（旧公钥保留），先发一个只带新公钥、代码不变的版本，
   让所有客户把两把公钥都装好；
3. 下一个版本开始用新私钥签名，清单 `keyid` 标新钥；
4. 确认全部客户都更新到位后，再移除旧公钥（要再发一版）。

跳步的后果：老客户仍钉着旧公钥，你用新私钥签的包它们一律拒收。

## 系统级更新不走这里

Asterisk 升级、内核、deb 依赖、`quectel.conf` 结构变更 → 用完整离线包（产品仓库 `DEPLOY.md` §10）。
这个仓库只发 Python/JS/配置模板这类秒级重启的代码包。
