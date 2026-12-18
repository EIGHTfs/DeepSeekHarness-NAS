#!/usr/bin/env bash
# spk-upgrade-guard.test.sh — 升级时（SYNOPKG_PKG_STATUS=UPGRADE）不执行卸载清理
#
# 为什么：DSM 升级流程也会依次调用 preuninst / postuninst（官方文档：升级时这两个钩子的
#   SYNOPKG_PKG_STATUS 都是 UPGRADE）。那时若跑 cleanup_uninstall，会删配置软链、
#   套件用户、dsh 软链——升级后还要用它们。真卸载（UNINSTALL）才应该清。
#
# 【设计】从 pack-spk.sh 实时提取 installer 母版，在子 shell 里覆盖 cleanup_uninstall
#   与 PACKAGE_SSS 的桩，按 UPGRADE / UNINSTALL 各跑一遍，看桩有没有被调到。
# 【用法】./test/spk-upgrade-guard.test.sh   （退出码 0=全过）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_SPK="$SCRIPT_DIR/../build/spk/pack-spk.sh"
[ -f "$BUILD_SPK" ] || { echo "✗ 未找到 pack-spk.sh: $BUILD_SPK" >&2; exit 1; }

WORK="$(TMPDIR=/tmp mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
INST="$WORK/installer.sh"

python3 - "$BUILD_SPK" > "$INST" <<'PYEOF'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
m = re.search(r"cat > \"\$ASSEMBLE/scripts/installer\" <<'INSTALLER_EOF'\n(.*?)\nINSTALLER_EOF", src, re.S)
if not m:
    sys.exit('✗ 未提取到 installer 母版')
inst = m.group(1)
for k, v in [('__SPK_PROXY_PORT__', '30800'), ('__SPK_DSH_PORT__', '30801'),
             ('__SPK_CONTAINER_PORT__', '30802'), ('__BRAND_VERSION_ORDER_COMMA__', 'dsh npm top'),
             ('__FPK_VERSION__', '0.2.0-rc.2'), ('__APP_NAME__', 'DeepSeekHarness-NAS')]:
    inst = inst.replace(k, v)
print(inst, end='')
PYEOF
[ -s "$INST" ] || { echo "✗ installer 提取为空" >&2; exit 1; }

PASS=0
FAIL=0
chk() { if [ "$2" = "$3" ]; then echo "  ✓ $1"; PASS=$((PASS + 1)); else echo "  ✗ $1（得到 [$2]，期望 [$3]）" >&2; FAIL=$((FAIL + 1)); fi; }

# run_hook <hook> <status> → 把钩子的 stdout 打出来（桩被调到时会出现 CLEANED / STOPPED）
# 桩用 shell 函数而不是可执行脚本：/tmp 是 noexec，脚本直接跑会 Permission denied。
run_hook() {
  local hook="$1" status="$2"
  (
    . "$INST"
    cleanup_uninstall() { echo CLEANED; }
    stub_sss() { echo "STOPPED $*"; }
    PACKAGE_SSS=stub_sss
    export SYNOPKG_PKG_STATUS="$status"
    "$hook"
  ) 2>/dev/null || true
}

echo "▶ preuninst / UPGRADE：不该清理、也不该 stop"
out="$(run_hook preuninst UPGRADE)"
chk "UPGRADE 下 preuninst 输出为空" "$out" ""

echo "▶ preuninst / UNINSTALL：照常 stop + 清理"
out="$(run_hook preuninst UNINSTALL)"
case "$out" in
  *STOPPED*CLEANED*|*CLEANED*STOPPED*) echo "  ✓ 真卸载照常 stop + 清理"; PASS=$((PASS + 1)) ;;
  *) echo "  ✗ 真卸载没走到清理（输出 [$out]）" >&2; FAIL=$((FAIL + 1)) ;;
esac

echo "▶ postuninst / UPGRADE：不该清理"
out="$(run_hook postuninst UPGRADE)"
chk "UPGRADE 下 postuninst 输出为空" "$out" ""

echo "▶ postuninst / UNINSTALL：照常清理"
out="$(run_hook postuninst UNINSTALL)"
chk "UNINSTALL 下 postuninst 清理" "$out" "CLEANED"

echo "▶ 结构：两个钩子里都有 UPGRADE 守卫"
if grep -q 'SYNOPKG_PKG_STATUS' "$INST"; then
  echo "  ✓ installer 里有 SYNOPKG_PKG_STATUS 守卫"; PASS=$((PASS + 1))
else
  echo "  ✗ installer 里没有 SYNOPKG_PKG_STATUS 守卫" >&2; FAIL=$((FAIL + 1))
fi

echo "──────────────────────────────"
if [ "$FAIL" = "0" ]; then
  echo "✅ 全部通过（$PASS 条）"
  exit 0
else
  echo "❌ 失败 $FAIL 条" >&2
  exit 1
fi
