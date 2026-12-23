#!/usr/bin/env bash
# dsh-wrapper.test.sh — 生成的 dsh 命令 wrapper 的契约测试
#
# 为什么：wrapper 是用户 SSH 里敲 `dsh` 时真正执行的东西，它要
#   ① 注入 DSH_HOME（否则 dsh 落到 $HOME/.dsh，与服务 home 不一致）
#   ② root 调用时降到套件身份（否则数据目录写出 root 所有文件，HOME=/root 还会把
#      ~/.config、~/.cache 写进 root 家目录）
# 这里从 start.sh.example 实时抽 install_dsh_wrapper，在沙箱生成一份 wrapper 做断言。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/build/pkgsrc/start.sh.example"
[ -f "$SRC" ] || { echo "✗ 未找到 $SRC" >&2; exit 1; }

WORK="$(TMPDIR=/tmp mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

sed -n '/^install_dsh_wrapper() {/,/^}/p' "$SRC" > "$WORK/fn.sh"
[ -s "$WORK/fn.sh" ] || { echo "✗ 未抽到 install_dsh_wrapper（函数不在顶层？）" >&2; exit 1; }

PASS=0
FAIL=0
chk() { if [ "$2" = "1" ]; then echo "  ✓ $1"; PASS=$((PASS + 1)); else echo "  ✗ $1" >&2; FAIL=$((FAIL + 1)); fi; }

bash -c '
DSH_HOME_DIR="'"$WORK"'/data/.dsh"; DSH_HOME_PARENT="'"$WORK"'/data"; DSH_DIR="'"$WORK"'/dshdir"
resolve_service_user() { echo DeepSeekHarness-NAS; }
. "'"$WORK"'/fn.sh"
install_dsh_wrapper "'"$WORK"'/out/dsh" "'"$WORK"'/dshdir/bin/dsh" || true
' 2>/dev/null || true

W="$WORK/out/dsh"
[ -f "$W" ] && chk "生成了 wrapper" 1 || chk "生成了 wrapper" 0
grep -q 'DSH_HOME="'"$WORK"'/data/.dsh"' "$W" 2>/dev/null && chk "wrapper 注入 DSH_HOME" 1 || chk "wrapper 注入 DSH_HOME" 0
grep -q 'exec su -s /bin/sh "DeepSeekHarness-NAS" -c' "$W" 2>/dev/null && chk "root 调用时 su 降到套件用户" 1 || chk "root 调用时 su 降到套件用户" 0
grep -q 'id -u "$svc_user"' "$SRC" && chk "su 前校验套件用户存在" 1 || chk "su 前校验套件用户存在" 0
grep -q 'HOME=\$home; export HOME' "$W" 2>/dev/null && chk "su 后把 HOME 设回数据版本目录" 1 || chk "su 后把 HOME 设回数据版本目录" 0
sh -n "$W" 2>/dev/null && chk "生成的 wrapper 语法合法（sh -n）" 1 || chk "生成的 wrapper 语法合法（sh -n）" 0

echo "──────────────────────────────"
if [ "$FAIL" = "0" ]; then
  echo "✅ 全部通过（$PASS 条）"
  exit 0
else
  echo "❌ 失败 $FAIL 条" >&2
  exit 1
fi
