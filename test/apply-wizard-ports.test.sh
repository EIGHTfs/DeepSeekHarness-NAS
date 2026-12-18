#!/bin/bash
#===============================================================================
# apply-wizard-ports.test.sh — 验证 SPK installer 的端口逻辑（三场景）
#===============================================================================
# 【被测对象】build/spk/pack-spk.sh 的 installer 母版中 apply_wizard_ports()：
#   最终生效端口 = 向导值 → 历史 ports 文件 → 打包默认；并**无条件**把 ui/config
#   门户端口同步为最终值（重装未填端口时不再跳过同步）。
#
# 【场景】
#   S1 重装未填向导端口，但历史 ports 文件有 3080/3081/3082 → ui/config 应为 3080
#   S2 全新安装填向导端口 3090/3091/3092 → ui/config 应为 3090
#   S3 全新安装未填端口（无历史）→ ui/config 应为打包默认 30800
#
# 【设计】从 pack-spk.sh 实时提取 installer 母版（改源码即测新逻辑，不复制产物）；
#   mktemp 隔离工作目录，结束清理，零污染。
# 【用法】./test/apply-wizard-ports.test.sh   （退出码 0=全过；非 0=失败）
#===============================================================================
set -euo pipefail

# ── 清掉可能继承的套件注入变量 ────────────────────────────────────────────
# 为什么必须有：在套件自己的 shell 里跑测试时会带上 SYNOPKG_*（installer 第一行就读它）、
# DSH_*、PKG_* 等，installer 因此走「已在套件上下文」的分支 —— 结果是本地恒绿、
# CI 恒红（CI 是干净环境，这些变量不存在，set -u 下直接 unbound 退出）。
# 测试必须是确定性的：环境里有什么不该影响结论。
_leaked=""
for _v in SYNOPKG_PKGNAME SYNOPKG_PKGVAR SYNOPKG_PKGDEST SYNOPKG_PKGTMP TRIM_PKGVAR \
          PKG_VAR PKG_VERSION DSH_HOME SPK_ROOT PACKAGE_NAME PACKAGE_BASE PKG_VAR_DIR \
          wizard_proxy_port wizard_dsh_port wizard_container_port; do
  if [ -n "${!_v:-}" ]; then _leaked="$_leaked $_v"; unset "$_v"; fi
done
[ -z "$_leaked" ] || echo "▶ 已清理继承的套件变量:$_leaked"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_SPK="$SCRIPT_DIR/../build/spk/pack-spk.sh"
[ -f "$BUILD_SPK" ] || { echo "✗ 未找到 pack-spk.sh: $BUILD_SPK" >&2; exit 1; }

WORK="$(TMPDIR=/tmp mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
INST="$WORK/installer.sh"

# ── 1. 提取 installer 母版（INSTALLER_EOF heredoc + 占位符替换）──────────────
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

# ── 2. 场景模拟器 ─────────────────────────────────────────────────────────────
# run_scenario <场景名> <期望 ui port> <历史 ports 文件内容(可为空)> <wizard 三个值(可为空)>
run_scenario() {
  local name="$1" expect_ui="$2" hist="$3" wz_proxy="$4" wz_dsh="$5" wz_container="$6"
  local prev_ver="${7:-}" prev_ports="${8:-}"
  local pkgbase="$WORK/$name-pkgbase" spkvar="$WORK/$name-var"
  mkdir -p "$pkgbase/ui" "$spkvar/0.2.0-rc.2"
  echo '{"port": "30800"}' > "$pkgbase/ui/config"
  [ -n "$hist" ] && printf '%s\n' "$hist" > "$spkvar/0.2.0-rc.2/ports"
  # 可选的「上一版」目录：用来验证升级到新版本时 ports 沿用（S4）
  if [ -n "$prev_ver" ] && [ -n "$prev_ports" ]; then
    mkdir -p "$spkvar/$prev_ver"
    printf '%s\n' "$prev_ports" > "$spkvar/$prev_ver/ports"
  fi

  local rc=0
  (
    . "$INST"
    # 断言：函数真的被定义了（否则后面「文件没变」会被误读成「端口取错」）
    declare -F apply_wizard_ports >/dev/null || { echo "✗ installer 未定义 apply_wizard_ports"; exit 90; }
    # 完全沙箱化：SPK_ROOT 指到临时目录，保证测试**绝不**触碰已安装套件
    export SPK_ROOT="$WORK/spkroot"
    export PACKAGE_NAME=DeepSeekHarness-NAS PACKAGE_BASE="$pkgbase" PKG_VAR_DIR="$spkvar"
    pkg_version_resolved() { echo 0.2.0-rc.2; }
    [ -n "$wz_proxy" ] && export wizard_proxy_port="$wz_proxy"
    [ -n "$wz_dsh" ] && export wizard_dsh_port="$wz_dsh"
    [ -n "$wz_container" ] && export wizard_container_port="$wz_container"
    apply_wizard_ports
  ) >"$WORK/$name-installer.log" 2>&1 || rc=$?

  # 执行失败必须单独报出来：以前这里不取 rc，函数没跑也会被当成「端口不对」
  if [ "$rc" != "0" ]; then
    echo "  ✗ $name: installer 执行失败 rc=$rc" >&2
    sed 's/^/      /' "$WORK/$name-installer.log" >&2 2>/dev/null || true
    return 1
  fi

  local got_ui
  got_ui="$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*"\([0-9]*\)".*/\1/p' "$pkgbase/ui/config" 2>/dev/null)"
  if [ "$got_ui" = "$expect_ui" ]; then
    echo "  ✓ $name: ui/config port = $got_ui（期望 $expect_ui）"
  else
    echo "  ✗ $name: ui/config port = ${got_ui:-无}（期望 $expect_ui）" >&2
    # 失败必须能自证：把 installer 的原始输出与关键输入打出来。
    #   这里以前把 installer 输出丢进 /dev/null，CI 红的时候完全看不出
    #   「端口取错」还是「函数根本没执行」，只能靠猜。
    echo "    · installer 输出：" >&2
    sed 's/^/      /' "$WORK/$name-installer.log" >&2 2>/dev/null || true
    echo "    · ui/config 实际内容：$(cat "$pkgbase/ui/config" 2>/dev/null)" >&2
    echo "    · ports 文件（应存在）：$(ls -l "$spkvar/0.2.0-rc.2/ports" 2>/dev/null || echo 不存在)" >&2
    echo "    · 历史 ports 内容：$(printf '%s' "$hist" | tr '\n' ' ')" >&2
    echo "    · 向导值：proxy=[$wz_proxy] dsh=[$wz_dsh] container=[$wz_container]" >&2
    return 1
  fi
  # ports 文件也应写入最终值
  local got_pp
  got_pp="$(awk -F= '/^PROXY_PORT=/{print $2}' "$spkvar/0.2.0-rc.2/ports" 2>/dev/null)"
  [ "$got_pp" = "$expect_ui" ] || { echo "  ✗ $name: ports PROXY_PORT=$got_pp（期望 $expect_ui）" >&2; return 1; }
  return 0
}

echo "▶ 提取 installer: $INST（$(wc -l < "$INST") 行）"
echo "▶ 运行场景："
pass=0
run_scenario "S1 重装未填端口+历史3080" "3080" "PROXY_PORT=3080
DSH_PORT=3081
CONTAINER_PORT=3082" "" "" "" && pass=$((pass+1))
run_scenario "S2 全新安装填向导3090" "3090" "" "3090" "3091" "3092" && pass=$((pass+1))
run_scenario "S3 全新安装未填端口" "30800" "" "" "" "" && pass=$((pass+1))
run_scenario "S4 升级到新版本：新版无 ports，沿用旧版自定义端口" "30999" "" "" "" "" \
  "0.2.0-rc.1" "PROXY_PORT=30999
DSH_PORT=30998
CONTAINER_PORT=30997" && pass=$((pass+1))

echo "──────────────────────────────"
if [ "$pass" -eq 4 ]; then
  echo "✅ 全部 4 个场景通过"
  exit 0
else
  echo "❌ 通过 $pass/4" >&2
  exit 1
fi
