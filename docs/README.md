# chan_quectel 1.1 (rev 43) 呼叫状态泄漏修复

## 现象
- 挂断/未接通的下一通 `Dial(Quectel/<端口>/...)` 报
  `Request to call on device which can not make call at this moment`（cause 44 → 中心 403）。
- `quectel show device state <端口>` 里 `State: Dialing`、`Calls/Channels: 1 / Dialing: 1`，
  但 `core show channels` 已经是 0；只有 `quectel restart now` 才能恢复。

## 根因（旧驱动两个缺陷）
1. `at_response()` 里 `RES_NO_CARRIER` / `RES_BUSY` 只打日志 `return 0`，
   不释放 cpvt、不挂断通道，`pvt->dialing` 永远为 1。
2. 本地挂断时 `channel_hangup()` 排了 `AT+CHUP` + `AT+CLCC`，但 `AT+CHUP` 成功（模块只回 `OK`）
   时只清 `CALL_FLAG_NEED_HANGUP`，不把 cpvt 置为 `CALL_STATE_RELEASED`；
   单通场景下后续 `AT+CLCC` 只回裸 `OK`（没有 `+CLCC:` 行），`at_response_clcc()` 不会被调用，
   cpvt 永远停在 `DIALING`。

## 修复（at_response.c.patch，94 行）
- 新增 `at_response_call_failed()`：`NO CARRIER` → 释放 cpvt（cause=`AST_CAUSE_NO_ANSWER`），
  `BUSY` → 释放 cpvt（cause=`AST_CAUSE_BUSY`），主叫立即收到失败。
- `AT+CHUP` / `AT+CHLD=1x` 成功或失败响应里：若 `task->cpvt` 非 `sys_chan`，
  调 `change_channel_state(cpvt, CALL_STATE_RELEASED, ...)` 释放，`pvt->dialing` 归零。
- 附带：USSD UCS-2 分支加 `(const uint16_t*)` 强转（gcc 14 下 `-Wincompatible-pointer-types` 报错）。

## 编译（Debian 13 / Asterisk 22.12.0，在云端）
```bash
apt-get install -y libasound2-dev    # 原来缺 alsa/asoundlib.h
# 源码：gyhmz/asterisk-chan-quectel master（1.1 rev 43）解包并应用 at_response.c.patch
./bootstrap && ./configure --with-asterisk=/usr/src/asterisk-22.12.0/include --with-astversion=22.12.0
make -j4
```
产物校验：`md5sum chan_quectel.so` = `f587cda5b03e4406e0c33b3f4f6b48c6`（含第二版补丁）
（已存档为同目录 `chan_quectel-1.1-r43-patched.so`）。

## 部署（边缘机）
```bash
sudo cp /usr/lib/asterisk/modules/chan_quectel.so /usr/lib/asterisk/modules/chan_quectel.so.bak-orig
sudo install -m 755 chan_quectel.so /usr/lib/asterisk/modules/chan_quectel.so
sudo systemctl restart asterisk
asterisk -rx 'quectel show devices'       # 等 8s，全部 Free
```

## 验证
- 拨出 → `channel request hangup` 挂断后 1~2 秒内：`quectel show devices` 回 `Free`，
  `quectel show device state <端口>` 中 `Calls/Channels: 0 / Dialing: 0`，`core show channels` 0；
- 连续两通（拨出→立即挂断→再拨）第二通正常 `Called ...`，不再 403；
- 运营商返回 `NO CARRIER` 时主叫立刻结束（不再等 120s Dial 超时）。
- 看门狗 `simops-quectel-watchdog` 保留作为兜底，正常时不再触发重启。


## 第二版补丁：呼出接通识别（2026-12-15 晚，chan_quectel.c.patch）

### 现象
拨打 12580 能听到语音/IVR、按拨号键查询也有效，但中心话单一直是 `NO ANSWER / billsec=0`，中心 Asterisk 一直停在 making progress（早期媒体），网页通话记录显示未接听；手动在通话中执行 `asterisk -rx "quectel cmd B85-3083 AT+CLCC"` 后设备状态立刻变 `Active 1`。

### 根因
- 初始化列表里 `AT^DSCI=1` 被伪装成 `CMD_AT_Z`，`quectel.conf` 的 `resetquectel=no` 会把它整条跳过；
- EC20F 固件在当前网络下接通后也不会主动上报 `^DSCI` URC；
- 驱动只有收到 `^DSCI` 事件才会 `change_channel_state(CALL_STATE_ACTIVE)`，并为呼出通道 `queue_control_channel(AST_CONTROL_ANSWER)`；收不到就一直停在 Dialing/Progress，中心 Asterisk 看不到 200 OK，于是 CDR 记 NO ANSWER。

### 修复（chan_quectel.c.patch，35 行）
监控线程 `do_monitor_phone()`：
- 当 `chan_count[CALL_STATE_DIALING]` 或 `[CALL_STATE_ALERTING]` > 0 时，把 `poll` 超时限制为 2 秒；
- `at_wait()` 超时（无待处理 AT 命令）时，如果有拨号/振铃中的呼叫，入队 `AT+CLCC`（不再发普通 `AT` ping）；
- `+CLCC` 的 `state=0(active)` 走既有 `at_response_clcc()` → `change_channel_state(ACTIVE)` → 呼出分支发 `AST_CONTROL_ANSWER`，Asterisk 通道 Up，中心记 ANSWERED 并开始计 billsec。

### 验证
- 重新编译部署后从边缘 `channel originate Quectel/B85-3083/12580 application Wait 45`：约 18s 后 `quectel show device state B85-3083` 自动变成 `State: Active 1 / Active: 1 / Dialing: 0`，期间未手动执行 CLCC；挂断后回到 Free。
- 无需再改 `quectel.conf`；看门狗保留兜底。
