#!/bin/bash
# =====================================================================
# make-release.sh —— 打一个签名更新包，放进发布仓库
#
# 只打"代码包"（几百 KB）：center 与 edge 各一个 tar.gz + 一份签名清单。
# Asterisk / deb / 内核这类系统级变更不走这里，用完整离线包（DEPLOY.md §10）。
#
# 用法（在发布仓库根目录执行）：
#   tools/make-release.sh --src /path/to/simops --notes "修了XX"
#   tools/make-release.sh --src ... --publish      # 打完直接 git push
#
# 签名私钥默认 ~/.ssh/secrets/simops-release.key（永远不要提交进仓库）
# =====================================================================
set -euo pipefail

SRC=""
NOTES=""
PUBLISH=0
KEY="${SIMOS_RELEASE_KEY:-$HOME/.ssh/secrets/simops-release.key}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # 发布仓库根
PY="$(command -v python3 || command -v python)"            # Git Bash 上常常只有 python
MIN_FROM=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --src) SRC="$2"; shift ;;
    --notes) NOTES="$2"; shift ;;
    --key) KEY="$2"; shift ;;
    --min-from) MIN_FROM="$2"; shift ;;
    --publish) PUBLISH=1 ;;
    *) echo "用法: $0 --src <simops 目录> [--notes 文本] [--min-from 版本] [--key 私钥] [--publish]"; exit 2 ;;
  esac
  shift
done

[[ -n "$SRC" && -d "$SRC" ]] || { echo "!! 缺 --src（产品仓库里的 simops/ 目录）" >&2; exit 2; }
[[ -s "$KEY" ]] || { echo "!! 找不到签名私钥 $KEY" >&2; exit 2; }
PUB="$HERE/keys/simops-update.pub"
[[ -s "$PUB" ]] || { echo "!! 找不到公钥 $PUB" >&2; exit 2; }

VER="$(tr -d '[:space:]' < "$SRC/VERSION")"
[[ -n "$VER" ]] || { echo "!! $SRC/VERSION 是空的" >&2; exit 2; }
echo "==> 版本 $VER"

TMP="$(mktemp -d)"
cleanup_tmp() { "$PY" -c 'import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$TMP"; }
trap cleanup_tmp EXIT
mkdir -p "$TMP/center/ui" "$TMP/edge"

cp -a "$SRC"/central/app.py "$SRC"/central/app_ext.py "$SRC"/central/rbac.py "$SRC"/central/mcc.py \
      "$SRC"/central/cdr_ingest.py "$TMP/center/" 2>/dev/null || true
for f in app.py app_ext.py rbac.py mcc.py cdr_ingest.py; do
  [[ -f "$SRC/central/$f" ]] || { echo "!! 中心包缺少 $f（打包清单要同步新增模块）" >&2; exit 1; }
done
[[ -f "$SRC/central/cdr_ingest.py" ]] || echo "   (提示：没有 cdr_ingest.py，通话记录采集会缺)"
cp -a "$SRC"/ui/* "$TMP/center/ui/" 2>/dev/null || true
cp -a "$SRC"/db/schema.sql "$TMP/center/" 2>/dev/null || true
printf '%s\n' "$VER" > "$TMP/center/VERSION"

cp -a "$SRC"/edge/agent.py "$SRC"/edge/voice_auto.py "$TMP/edge/" 2>/dev/null || true
# 边缘辅助脚本（看门狗）：simops-update 会在边缘端自动装到 /usr/local/bin 并启用服务
cp -a "$SRC"/edge/simops-quectel-watchdog.sh "$SRC"/edge/simops-quectel-watchdog.service "$TMP/edge/" 2>/dev/null || true
printf '%s\n' "$VER" > "$TMP/edge/VERSION"

# 迁移脚本（可选）：产品仓库 update/migrations/NNNN_说明.sql
if [[ -d "$SRC/update/migrations" ]]; then
  cp -a "$SRC/update/migrations" "$TMP/"
  echo "==> 附带 $(ls -1 "$TMP/migrations"/*.sql 2>/dev/null | wc -l) 个数据库迁移"
fi

# 打包前对将要发出去的文件做语法检查（避免本机源码能跑、漏文件/语法错进包）
"$PY" -m py_compile "$TMP"/center/*.py "$TMP"/edge/*.py \
  || { echo "!! 发布包内 Python 语法检查失败" >&2; exit 1; }
"$PY" - "$TMP" <<'PY'
import os, shutil, sys
for sub in ("center", "edge"):
    shutil.rmtree(os.path.join(sys.argv[1], sub, "__pycache__"), ignore_errors=True)
PY

mkdir -p "$HERE/stable/pkg"
C_PKG="center-$VER.tar.gz"; E_PKG="edge-$VER.tar.gz"
tar czf "$HERE/stable/pkg/$C_PKG" -C "$TMP" center
tar czf "$HERE/stable/pkg/$E_PKG"   -C "$TMP" edge
echo "==> 包：$(du -h "$HERE/stable/pkg/$C_PKG" | cut -f1) / $(du -h "$HERE/stable/pkg/$E_PKG" | cut -f1)"

"$PY" - "$HERE" "$VER" "$NOTES" "$MIN_FROM" "$C_PKG" "$E_PKG" "$TMP" <<'PY'
import hashlib, json, os, sys, time
here, ver, notes, min_from, cpkg, epkg, tmp = sys.argv[1:8]

def meta(name):
    p = os.path.join(here, "stable", "pkg", name)
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    return {"file": f"pkg/{name}", "sha256": h, "size": os.path.getsize(p)}

migs = []
mdir = os.path.join(tmp, "migrations")
if os.path.isdir(mdir):
    migs = sorted(int(f.split("_")[0]) for f in os.listdir(mdir) if f.endswith(".sql"))

man = {
    "version": ver,
    "channel": "stable",
    "released": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    "notes": notes or "",
    "min_from": min_from or "",
    "pkgs": {"center": dict(meta(cpkg), migrations=migs),
             "edge":   dict(meta(epkg), migrations=[])},
}
with open(os.path.join(here, "stable", "manifest.json"), "w", encoding="utf-8", newline="\n") as f:
    json.dump(man, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("==> 清单已写：stable/manifest.json")
PY

MAN="$HERE/stable/manifest.json"
openssl pkeyutl -sign -inkey "$KEY" -rawin -in "$MAN" -out "$MAN.sig"
openssl pkeyutl -verify -pubin -inkey "$PUB" -rawin -in "$MAN" -sigfile "$MAN.sig" >/dev/null \
  || { echo "!! 签名自检失败" >&2; exit 1; }
echo "==> 已签名并自检通过（$MAN.sig）"

mkdir -p "$HERE/archive/$VER"
cp -a "$MAN" "$MAN.sig" "$HERE/stable/pkg/$C_PKG" "$HERE/stable/pkg/$E_PKG" "$HERE/archive/$VER/"

if [[ $PUBLISH -eq 1 ]]; then
  cd "$HERE"
  git add -A
  git commit -q -m "release $VER${NOTES:+: $NOTES}" || echo "   （没有变更可提交）"
  git push
  echo "==> 已推送。客户端下一次检查就能看到 $VER"
else
  echo
  echo "下一步：cd $HERE && git add -A && git commit -m 'release $VER' && git push"
fi
