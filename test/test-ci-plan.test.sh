#!/usr/bin/env bash
# test-ci-plan.test.sh — ci-plan.py 的输出契约测试
#
# 为什么需要：build.yml 的 pack job 用 `matrix.arch` 决定跑哪个 target 产物
# （artifact 名 / 运行器 / ARCH 环境变量）。一旦计划输出里没有 arch 字段，
# 渲染出来就是 `build-target-`（空）→ 每个 pack job 都倒在下 target 这一步，
# 而 CI 只会显示「失败」，看不出根因是字段缺失。这类契约断裂必须在本地就拦住。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLAN="$ROOT/scripts/ci-plan.py"
PASS=0
FAIL=0

chk_ok()  { echo "    ✓ $1"; PASS=$((PASS + 1)); }
chk_bad() { echo "    ✗ $1"; FAIL=$((FAIL + 1)); }

# 用 python 抽出每项的 name / arch，避免依赖 jq
probe() {
  python3 "$PLAN" --arch "$1" --force-all --format json 2>/dev/null \
    | python3 -c '
import sys, json
plan = json.load(sys.stdin)
items = plan["platforms"]
print("arch_fields:" + ",".join(str(i.get("arch")) for i in items))
print("names:" + ",".join(i["name"] for i in items))
print("nt_x86:" + str(plan.get("need_target_x86_64")))
print("nt_arm:" + str(plan.get("need_target_arm64")))
'
}

echo "═══ ci-plan.py 输出契约 ═══"

for one_arch in x86_64 arm64; do
  out="$(probe "$one_arch")"
  archs="$(printf '%s\n' "$out" | sed -n 's/^arch_fields://p')"
  nt_x86="$(printf '%s\n' "$out" | sed -n 's/^nt_x86://p')"
  nt_arm="$(printf '%s\n' "$out" | sed -n 's/^nt_arm://p')"

  # 每个平台项都必须带 arch，且等于请求的架构
  bad=0
  for a in ${archs//,/ }; do
    [ "$a" = "$one_arch" ] || bad=1
  done
  [ -n "$archs" ] && [ "$bad" = "0" ] \
    && chk_ok "$one_arch：每个平台项都带正确的 arch" \
    || chk_bad "$one_arch：平台项 arch 缺失或错位（实际 [$archs]）"

  # 分架构 need_target：请求的那个架构为 true，另一个必须 false
  if [ "$one_arch" = "x86_64" ]; then
    [ "$nt_x86" = "True" ] && [ "$nt_arm" = "False" ] \
      && chk_ok "$one_arch：need_target 只对自己为真" \
      || chk_bad "$one_arch：分架构 need_target 错（x86=$nt_x86 arm=$nt_arm）"
  else
    [ "$nt_arm" = "True" ] && [ "$nt_x86" = "False" ] \
      && chk_ok "$one_arch：need_target 只对自己为真" \
      || chk_bad "$one_arch：分架构 need_target 错（x86=$nt_x86 arm=$nt_arm）"
  fi
done

# both：平台项 = 平台数 × 2，两架构各一份，且都需 target
out_both="$(probe both)"
archs_both="$(printf '%s\n' "$out_both" | sed -n 's/^arch_fields://p')"
count_both="$(printf '%s\n' "$archs_both" | tr ',' '\n' | grep -c . || true)"
has_x86=0; has_arm=0
for a in ${archs_both//,/ }; do
  [ "$a" = "x86_64" ] && has_x86=1
  [ "$a" = "arm64" ] && has_arm=1
done
[ "$has_x86" = "1" ] && [ "$has_arm" = "1" ] && [ "$count_both" -ge 2 ] \
  && chk_ok "both：同时含 x86_64 与 arm64 两组（$count_both 项）" \
  || chk_bad "both：架构组缺失或数量不足（$count_both 项：$archs_both）"
[ "$(printf '%s\n' "$out_both" | sed -n 's/^nt_x86://p')" = "True" ] \
  && [ "$(printf '%s\n' "$out_both" | sed -n 's/^nt_arm://p')" = "True" ] \
  && chk_ok "both：两个架构都需要 target" \
  || chk_bad "both：分架构 need_target 不是都为真"

# workflow 侧契约：pack job 必须用 matrix.arch（不能退回 outputs.arch，否则双架构撞名）
WF="$ROOT/.github/workflows/build.yml"
grep -q 'artifact-name: build-target-${{ matrix.arch }}' "$WF" \
  && chk_ok "build.yml：target artifact 名按 matrix.arch" \
  || chk_bad "build.yml：target artifact 名没按 matrix.arch"
grep -q 'name: platform-${{ matrix.name }}-${{ matrix.arch }}' "$WF" \
  && chk_ok "build.yml：平台 artifact 名带架构（避免双架构同名冲突）" \
  || chk_bad "build.yml：平台 artifact 名缺架构，双架构会撞名"

# ⑫ manifest 版本解析：取第一行不能用 `| head -1`（多文件时 SIGPIPE + set -e → rc=141）
WF="$ROOT/.github/workflows/build.yml"
grep -q "sed -n '1p' refs/image-ref" "$WF" \
  && chk_ok "manifest 用 sed 取首行（不触发 SIGPIPE）" \
  || chk_bad "manifest 仍用 head -1 或其他会 SIGPIPE 的写法"
if grep -q 'cat refs/image-ref-\*.txt.*| head -1' "$WF"; then
  chk_bad "发现 cat|head -1（多文件+set -e 必挂）"
fi

echo "═══ 结果: $PASS 通过 / $FAIL 失败 ═══"
[ "$FAIL" = "0" ] || exit 1
