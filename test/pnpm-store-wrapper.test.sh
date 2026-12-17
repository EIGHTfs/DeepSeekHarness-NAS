#!/usr/bin/env bash
# pnpm-store-wrapper.test.sh —— pnpm 包装器的 storeDir 前置修复 + 报错重试一次
#
# 为什么要有：升级后插件安装报 ERR_PNPM_UNEXPECTED_STORE，修复靠「pnpm 命令入口
#   前置调用 fix-store，并在该错误时修复后重试一次」。这里用假 pnpm 验证：
#   正常成功不重试、UNEXPECTED_STORE 修复后重试成功、重试仍失败报错、其它错误不重试。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WRAPPER="$ROOT/scripts/pnpm"
WORK="$(TMPDIR=/tmp mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
chk_ok()  { echo "    ✓ $1"; PASS=$((PASS + 1)); }
chk_bad() { echo "    ✗ $1"; FAIL=$((FAIL + 1)); }

REAL_NODE="$(command -v node)"
[ -n "$REAL_NODE" ] || { echo "  ✗ 需要 node 来跑测试"; exit 1; }

# 造一个假 DSH 实例：bin/pnpm（被测包装器）、pnpm/dist/pnpm.mjs（假 pnpm）、start.sh（假 fix-store）
make_dsh() {
  local name="$1" mode="$2"
  local d="$WORK/$name"
  mkdir -p "$d/bin" "$d/pnpm/dist"
  ln -s "$REAL_NODE" "$d/bin/node"
  cp "$WRAPPER" "$d/bin/pnpm"
  chmod +x "$d/bin/pnpm"
  cat > "$d/start.sh" <<'EOS'
#!/bin/bash
if [ "$1" = "fix-store" ]; then
  echo fix >> "$FAKE_LOG"
  echo "── pnpm storeDir 记录修复（无需重装、不下载）──"
  echo "  ✓ storeDir 已一致: $PWD"
fi
EOS
  chmod +x "$d/start.sh"
  cat > "$d/pnpm/dist/pnpm.mjs" <<'EOS'
// 假 pnpm：第一次（按 mode）失败，第二次成功
import fs from 'node:fs';
const mode = process.env.FAKE_MODE || 'ok';
const log = process.env.FAKE_LOG;
const cntFile = process.env.FAKE_COUNT;
let n = 0;
try { n = Number(fs.readFileSync(cntFile, 'utf8')); } catch {}
n += 1;
fs.writeFileSync(cntFile, String(n));
if (n === 1 && mode === 'unexpected-store') {
  console.error('ERR_PNPM_UNEXPECTED_STORE Unexpected store location');
  console.error('The dependencies are currently linked from the store at /old/store');
  process.exit(1);
}
if (mode === 'always-fail') {
  console.error('ERR_PNPM_UNEXPECTED_STORE Unexpected store location');
  process.exit(1);
}
if (mode === 'other-fail') {
  console.error('ERR_PNPM_FETCH_404 Not Found');
  process.exit(1);
}
console.log('pnpm ok');
EOS
  echo "$d"
}

run_case() {  # $1=name $2=mode
  local d; d="$(make_dsh "$1" "$2")"
  export FAKE_MODE="$2"
  export FAKE_LOG="$WORK/$1.fixlog"
  export FAKE_COUNT="$WORK/$1.count"
  : > "$FAKE_LOG"; echo 0 > "$FAKE_COUNT"
  bash "$d/bin/pnpm" install some-pkg >"$WORK/$1.out" 2>"$WORK/$1.err"
  RC=$?
}

echo "═══ 场景一：正常成功 → 只跑一次 pnpm，且先调用过 fix-store ═══"
run_case ok ok
[ "$RC" = 0 ] && chk_ok "exit 0" || chk_bad "exit=$RC"
[ "$(cat "$WORK/ok.count")" = "1" ] && chk_ok "pnpm 只跑 1 次" || chk_bad "pnpm 跑了 $(cat "$WORK/ok.count") 次"
[ -s "$WORK/ok.fixlog" ] && chk_ok "运行前调用了 fix-store" || chk_bad "运行前没调用 fix-store"
grep -q 'storeDir 已一致' "$WORK/ok.err" && chk_bad "把「已一致」噪声打到 stderr 了" || chk_ok "已一致时不刷屏"

echo "═══ 场景二：ERR_PNPM_UNEXPECTED_STORE → 修复后重试一次，成功 ═══"
run_case unexpected-store unexpected-store
[ "$RC" = 0 ] && chk_ok "重试后 exit 0" || chk_bad "exit=$RC"
[ "$(cat "$WORK/unexpected-store.count")" = "2" ] && chk_ok "pnpm 跑了 2 次（含重试）" || chk_bad "pnpm 跑了 $(cat "$WORK/unexpected-store.count") 次"
[ "$(grep -c fix "$WORK/unexpected-store.fixlog")" = "2" ] && chk_ok "fix-store 调了 2 次（前置 + 报错后）" || chk_bad "fix-store 次数=$(grep -c fix "$WORK/unexpected-store.fixlog")"
grep -q 'pnpm ok' "$WORK/unexpected-store.out" && chk_ok "重试成功输出了 pnpm ok" || chk_bad "重试成功但没输出"

echo "═══ 场景三：重试仍失败 → 最多重试一次，原始错误给用户 ═══"
run_case always-fail always-fail
[ "$RC" != 0 ] && chk_ok "exit 非 0" || chk_bad "exit=0（应失败）"
[ "$(cat "$WORK/always-fail.count")" = "2" ] && chk_ok "只重试一次（共 2 次），不无限循环" || chk_bad "pnpm 跑了 $(cat "$WORK/always-fail.count") 次"
grep -q 'ERR_PNPM_UNEXPECTED_STORE' "$WORK/always-fail.err" && chk_ok "原始错误展示给用户" || chk_bad "没把原始错误给用户"

echo "═══ 场景四：其它错误 → 不重试 ═══"
run_case other-fail other-fail
[ "$RC" != 0 ] && chk_ok "exit 非 0" || chk_bad "exit=0"
[ "$(cat "$WORK/other-fail.count")" = "1" ] && chk_ok "其它错误不重试（1 次）" || chk_bad "重试了（$(cat "$WORK/other-fail.count") 次）"
grep -q 'ERR_PNPM_FETCH_404' "$WORK/other-fail.err" && chk_ok "错误照常输出" || chk_bad "错误没输出"

echo "═══ 结果: $PASS 通过 / $FAIL 失败 ═══"
[ "$FAIL" = "0" ] || exit 1
