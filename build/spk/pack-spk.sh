#!/bin/bash
#===============================================================================
# DeepSeek Harness NAS — SPK 打包脚本（群晖 DSM；架构由 build-config.yaml defaults.arch 决定：x86_64 | arm64→armv8）
#===============================================================================
# 【三脚本分工】由原 build.sh（spk+fpk 混合 1216 行）拆分而来：
#   build-common.sh  公共：pnpm install + build + 黑白名单裁剪 → target 整树 + build-meta.env
#   pack-spk.sh     【本脚本】消费 target → 群晖 .spk 安装包
#   pack-fpk.sh     消费 target → 飞牛 .fpk 安装包
#
# 用法:
#   ./pack-spk.sh
#   （无参数。所有配置读 build-config.yaml + build-meta.env。
#     前置：先运行 ./build-common.sh 生成 target）
#
# 产物:
#   build/staging/<APP_NAME>_<SPK_ARCH>-<SPK_VERSION>.spk（x86_64 | armv8）
#
# 关键设计（注释按本脚本职责重新整理）:
#   - 端口: proxy/dsh/container 读 build-config.yaml spk: 段（默认 30800/30801/30802）
#   - start.sh: 由本脚本按 SPK 端口段生成（gen_start_sh，母版 scripts/start.sh.example）。
#     端口与 appname 占位符全部注入，无硬编码。
#   - 内层 package.tgz: gzip + --hard-dereference（pnpm 硬链展开，DSM 才能解）。
#     软链保留（旧包含软链可装，软链不是问题）。
#   - 外层 .spk: 未压缩 tar，无 ./ 前缀（DSM 规范）
#   - 门户 ui/config: start.sh gen-portal 生成（键名与 INFO dsmappname 逐字一致）
#   - 数据目录版本隔离: 安装脚本按内嵌 dsh 版本建 <var>/<version>/，覆盖安装不丢旧数据
#===============================================================================
set -euo pipefail

# ── 本脚本引用的脚本/目录路径（常量；改路径只改这里，引用点一律用常量） ──
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # build/spk/
WS="$(cd "$SCRIPT_DIR/../.." && pwd)"                        # 工作区根（脚本在 build/spk/ 下）
BUILD_ROOT="$WS/build"
CONFIG_FILE="$SCRIPT_DIR/../config/build-config.yaml"
BUILD_META_DIR="$BUILD_ROOT/master-build"                    # build-common.sh 产物根（原 spk-build → master-build）
PRUNE_SCRIPT="$BUILD_ROOT/prune-target.sh"                   # 通用裁剪（留 build/ 根）
BUILD_COMMON_SCRIPT="$BUILD_ROOT/build-common.sh"            # 公共预编译（通用留根）
EXCLUDES_FILE="$BUILD_ROOT/config/build-excludes.json"              # tar 排除规则（通用，build/ 根）
BUILD_LIB="$BUILD_ROOT/build-lib.sh"                         # 公共函数库（构建级共用）

# ── 参数：--work-dir 指定 build-common.sh 的产物根 ──
#   缺省仍是 build/master-build（旧行为不变）；命令行优先于 D_WORK_ROOT 环境变量。
_WORK_DIR_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --work-dir|--workdir) _WORK_DIR_ARG="${2:?--work-dir 需要一个目录}"; shift 2 ;;
    --work-dir=*)         _WORK_DIR_ARG="${1#*=}"; shift ;;
    -h|--help)            sed -n '10,16p' "$0"; exit 0 ;;
    *) echo "用法: $0 [--work-dir DIR]" >&2; exit 1 ;;
  esac
done
if [ -n "$_WORK_DIR_ARG" ]; then
  BUILD_META_DIR="$_WORK_DIR_ARG"
elif [ -n "${D_WORK_ROOT:-}" ]; then
  BUILD_META_DIR="$D_WORK_ROOT"
fi

# 公共函数库：gen_start_sh 等（SPK/FPK 共用，改一处生效；库头有完整梳理口径）
[ -f "$BUILD_LIB" ] || { echo "✗ 缺少公共函数库: $BUILD_LIB" >&2; exit 1; }
. "$BUILD_LIB"

# ── 工作区分类目录（环境变量可覆盖，与 build-common.sh 一致） ──
D_ASSETS="${D_ASSETS:-$WS/build}"
D_BUILD="${D_BUILD:-$WS/build}"
D_STAGING="${D_STAGING:-$D_BUILD/staging}"
D_SCRIPTS="${D_SCRIPTS:-$WS/scripts}"

# ----------------------------------------------------------------------------
# build-config.yaml 解析（SPK 段覆盖 defaults：端口 + appname + 品牌元数据）
#   全部字段一律来自配置，脚本内不写死任何可变值（no-hardcode-config）
#   ★ 入参命名空间 = SPKCFG_*（与 FPK 侧的 FPKCFG_* 统一，两平台命令形态一致）：
#     YAML 的值先注入到 SPKCFG_*，再由下面几行落到脚本内部使用的 SPK_*/CFG_*。
#     → 外部（网页「构建参数」面板 / 命令行）预先给同名 SPKCFG_* 环境变量即可覆盖。
#       优先级 = 环境变量 > YAML section > YAML defaults（与本文件头部声明一致）。
# ----------------------------------------------------------------------------
# 公共函数库提前 source：下面的「无 PyYAML 兜底」要用 yaml_section_env。
# 本文件后面还会再 source 一次——该库自身无副作用、可重复 source。
. "$SCRIPT_DIR/../../scripts/lib/common.sh"
eval "$(python3 -c "
import yaml, sys, os
with open('$CONFIG_FILE') as f:
    cfg = yaml.safe_load(f) or {}
defaults = cfg.get('defaults') or {}
spk = cfg.get('spk') or {}
for k, v in {**defaults, **spk}.items():
    if v is None:
        continue
    name = 'SPKCFG_' + k.upper()
    # 环境里已显式指定 → 尊重外部值，不用 YAML 覆盖。
    # （否则网页/命令行的自定义会被静默冲掉：曾如此，属真实隐患）
    if name in os.environ:
        continue
    print(f'{name}=\"{v}\"')
print('SPKCFG_YAML_OK=1')
" 2>/dev/null || true)"
# ── 无 PyYAML 兜底（本机 DSM 与 CI runner 都没装）──
#   上面那段 import yaml 失败时会走 `|| true` 静默落空 → 所有键退回脚本默认值。
#   既有键的默认值恰好与配置相同所以看不出来，但改配置就会「改了不生效且不报错」。
if [ "${SPKCFG_YAML_OK:-0}" != "1" ]; then
  echo "  ⚠ 未检测到 PyYAML：改用内置最小解析器读 build-config.yaml（仅两层映射与标量）" >&2
  eval "$(yaml_section_env "$CONFIG_FILE" defaults SPKCFG_)"
  eval "$(yaml_section_env "$CONFIG_FILE" spk SPKCFG_)"
fi
SPK_PROXY_PORT="${SPKCFG_PROXY_PORT:-30800}"
SPK_DSH_PORT="${SPKCFG_DSH_PORT:-30801}"
SPK_CONTAINER_PORT="${SPKCFG_CONTAINER_PORT:-30802}"

# ── 无 PyYAML 时的标量兜底（只覆盖少量键，不替代完整解析）──
#   为什么需要：本机 DSM 与 CI runner 都没有装 PyYAML（scripts/guards/check-build-config.py 的注释也写明
#   这点），上面的 `import yaml` 会失败并走 `|| true` → 所有 SPKCFG_* 静默落空、退回脚本默认值。
#   对现有键恰好默认值相同所以看不出来，但新增键（如 helpurl/support_url）就会永远拿不到配置值。
#   取值范围限定 defaults 与 spk 两段（后者覆盖前者），不读 fpk 段。
cfg_scalar() {
  awk -v key="$1" '
    /^[A-Za-z_][A-Za-z0-9_]*:/ { section = $0; sub(/:.*/, "", section) }
    (section == "defaults" || section == "spk") {
      line = $0
      if (line ~ "^[[:space:]]+" key ":[[:space:]]*") {
        sub("^[[:space:]]+" key ":[[:space:]]*", "", line)
        sub(/[[:space:]]+#.*$/, "", line)
        sub(/[[:space:]]+$/, "", line)
        value = line
      }
    }
    END { if (value != "") print value }
  ' "$CONFIG_FILE"
}

# ── 品牌 / 元数据（配置驱动；缺省值仅作最后兜底，正常一律命中配置） ──
CFG_APPNAME="${SPKCFG_APPNAME:-DeepSeekHarness-NAS}"
CFG_BRAND_NAME="${SPKCFG_BRAND_NAME:-$CFG_APPNAME}"
CFG_DISPLAY_NAME="${SPKCFG_DISPLAY_NAME:-DeepSeek Harness}"
CFG_TITLE="${SPKCFG_TITLE:-$CFG_DISPLAY_NAME}"
CFG_DESC="${SPKCFG_DESC:-}"
CFG_DESC_SHORT="${SPKCFG_DESC_SHORT:-$CFG_DISPLAY_NAME Web UI}"
CFG_MAINTAINER="${SPKCFG_MAINTAINER:-DeepSeek AI}"
CFG_MAINTAINER_URL="${SPKCFG_MAINTAINER_URL:-}"
CFG_DISTRIBUTOR="${SPKCFG_DISTRIBUTOR:-}"
CFG_DISTRIBUTOR_URL="${SPKCFG_DISTRIBUTOR_URL:-}"
# 套件中心「帮助 / 支持」链接（可空；官方字段见 docs/官方文档/spk/synology_package__INFO_optional_fields.md）
CFG_HELPURL="${SPKCFG_HELPURL:-}"
CFG_SUPPORT_URL="${SPKCFG_SUPPORT_URL:-}"
CFG_OS_MIN_VER="${SPKCFG_OS_MIN_VER:-7.0-40851}"
CFG_BRAND_VERSION_ORDER="${SPKCFG_BRAND_VERSION_ORDER:-dsh,npm}"

# ----------------------------------------------------------------------------
# target 与元数据（build-common.sh 产物）
# ----------------------------------------------------------------------------
# `|| true`：目录不存在时 ls 返回非 0，set -e 会让脚本在下面那条清晰报错之前就静默退出
_META="$(ls -1t "$BUILD_META_DIR"/build*/build-meta.env 2>/dev/null | head -1 || true)"
if [ -z "$_META" ] || [ ! -f "$_META" ]; then
  echo "✗ 未找到 build-meta.env（请先运行 ./build-common.sh 生成 target）" >&2
  exit 1
fi
. "$_META"   # 提供 APP_NAME/APP_ID/PKG_VER/SPK_VERSION/FPK_VERSION/DESC/TARGET/WORK
if [ ! -d "$TARGET" ] || [ ! -f "$TARGET/package.json" ]; then
  echo "✗ target 缺失或不完整: $TARGET（请先运行 ./build-common.sh）" >&2
  exit 1
fi
echo "使用 target : $TARGET（dsh $PKG_VER | SPK $SPK_VERSION | APP_NAME $APP_NAME）"

# 排除规则（build-excludes.json dist 模式）
mapfile -t TAR_EXCLUDES < <(python3 -c "
import json
with open('$EXCLUDES_FILE') as f:
    cfg = json.load(f)
for x in cfg.get('dist', {}).get('excludes', []):
    if not x.startswith('_comment'):
        print(x)
" 2>/dev/null || true)

# ----------------------------------------------------------------------------
# start.sh 生成（SPK 端口段）
#   函数实现已收进公共库 build/build-lib.sh 的 gen_start_sh()（SPK/FPK 共用）。
#   ⚠ 门户描述口径：SPK 直接用 CFG_DESC_SHORT（FPK 侧空值回退口径不同，故显式传参）。
# ----------------------------------------------------------------------------
# 重新生成 start.sh（避免复用 target 时残留旧包名/旧端口）
gen_start_sh "$TARGET/start.sh" "$SPK_PROXY_PORT" "$SPK_DSH_PORT" "$SPK_CONTAINER_PORT" "${CFG_DESC_SHORT}"

#===============================================================================
# 一、组装 SPK 外层（assemble）
#===============================================================================
echo ""
# 架构解析（必须在任何 $SPK_ARCH 使用之前调用；set -u 下用未定义变量会直接中止 ✗）
resolve_arch "${ARCH:-${SPKCFG_ARCH:-x86_64}}"

echo "══════ SPK 打包（群晖 $SPK_ARCH）══════"
ASSEMBLE="$WORK/assemble"
rm -rf "$ASSEMBLE"
mkdir -p "$ASSEMBLE"

# DSM 门户 ui/config（target 内；安装后 webman 软链 → webman/3rdparty/<pkg> 指向 target/ui）。
# 键名必须与 INFO dsmappname 逐字一致，否则桌面图标点不开。
# 由 start.sh 自带 gen-portal 生成（端口/appname 同一份构建配置，无静态模板）
"$TARGET/start.sh" gen-portal --type url --key-prefix "SYNO.SDS." --all-users false > "$TARGET/ui/config"

# INFO（版本 = <官方三段>-<build>：群晖要求纯数字，预发布阶段编码进 build 段；
#   desc/displayname/maintainer 等一律来自 build-config.yaml，仅 DESC 留空时回退 build-meta.env）。
#   beta 字段让套件中心把预发布标成 Beta 版（官方语义见 docs/官方文档/spk/synology_package__INFO_optional_fields.md）。
cat > "$ASSEMBLE/INFO" <<EOF
package="${APP_NAME}"
version="${SPK_VERSION}"
beta="${SPK_BETA:-no}"
description="${CFG_DESC:-$DESC}"
arch="$SPK_ARCH"
maintainer="${CFG_MAINTAINER}${CFG_DISTRIBUTOR:+ / $CFG_DISTRIBUTOR}"
maintainer_url="${CFG_MAINTAINER_URL}"
distributor="${CFG_DISTRIBUTOR}"
distributor_url="${CFG_DISTRIBUTOR_URL}"
os_min_ver="${CFG_OS_MIN_VER}"
reloadui="yes"
displayname="${CFG_DISPLAY_NAME} NAS"
dsmuidir="ui"
dsmappname="SYNO.SDS.${APP_ID}.Application"
checksum=""
changelog="[独立包名 ${APP_NAME}] dsh ${PKG_VER} 全源码编译; 品牌 ${CFG_BRAND_NAME}; 套件版本 ${SPK_VERSION}（预发布阶段编码进 build 段，${PKG_VER} 为原始 tag）"
EOF

# 套件中心「帮助 / 支持」链接：只在配置给了值时才写（留空则整行不出现，避免详情页挂空链接）
#   官方语义（docs/官方文档/spk/synology_package__INFO_optional_fields.md）：
#     helpurl     安装后套件详情页显示的「帮助」网页超链接
#     support_url 套件中心显示的支持链接，便于用户寻求技术支持
#   用 if 而不是 `[ -n ] &&`：本脚本 set -e，测试为假时链式语句返回非 0 会让脚本直接退出
if [ -n "${CFG_HELPURL:-}" ]; then
  printf 'helpurl="%s"\n' "$CFG_HELPURL" >> "$ASSEMBLE/INFO"
fi
if [ -n "${CFG_SUPPORT_URL:-}" ]; then
  printf 'support_url="%s"\n' "$CFG_SUPPORT_URL" >> "$ASSEMBLE/INFO"
fi

# conf: privilege（应用用户名按 APP_NAME 替换）+ resource（脚本管理时必须 {}）。
#   DSM 7 postinst worker 无法为 port-config/data-share 建系统资源 → 276 失败。
mkdir -p "$ASSEMBLE/conf"
sed "s/deepseek-harness-nas/${APP_NAME}/g" "$D_ASSETS/pkgsrc/conf/privilege" > "$ASSEMBLE/conf/privilege"
printf '{}' > "$ASSEMBLE/conf/resource"

# scripts/installer：生命周期钩子（包名取运行期 $SYNOPKG_PKGNAME，零硬编码）
mkdir -p "$ASSEMBLE/scripts"
cat > "$ASSEMBLE/scripts/installer" <<'INSTALLER_EOF'
#!/bin/sh
PACKAGE_NAME="${SYNOPKG_PKGNAME:-__APP_NAME__}"
PACKAGE_BASE="/var/packages/${PACKAGE_NAME}/target"
PACKAGE_SSS="/var/packages/${PACKAGE_NAME}/scripts/start-stop-status"
PKG_VAR_DIR="/var/packages/${PACKAGE_NAME}/var"

# 读取打包内嵌版本号（数据目录按版本隔离：<var>/<version>/）
# 来源优先级与 bin/start.sh 的 resolve_pkg_version 一致（dsh 包 → npm 产物 → 顶层）。
# 顺序来自 build-config.yaml brand_version_order（打包期替换 __BRAND_VERSION_ORDER_COMMA__）。
pkg_version() {
  local src="$1" f v
  case "$src" in
    dsh)
      for f in "${PACKAGE_BASE}/node_modules/@deepseek-ai/dsh/package.json" \
               "${PACKAGE_BASE}/node_modules/node_modules/@deepseek-ai/dsh/package.json" \
               "${PACKAGE_BASE}/apps/cli/package.json"; do
        [ -f "$f" ] || continue
        v="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" 2>/dev/null | head -1)"
        [ -n "$v" ] && { echo "$v"; return 0; }
      done ;;
    npm)
      for f in "${PACKAGE_BASE}/node_modules/@deepseek-ai/dsh-client-ui-sidebar/lib/client.js" \
               "${PACKAGE_BASE}/node_modules/node_modules/@deepseek-ai/dsh-client-ui-sidebar/lib/client.js"; do
        [ -f "$f" ] || continue
        v="$(sed -n 's/.*function localBuildVersion()[^{]*{[[:space:]]*return[[:space:]]*`\([^`]*\)`.*/\1/p' "$f" 2>/dev/null | head -1)"
        [ -n "$v" ] && { echo "$v"; return 0; }
      done ;;
    top)
      f="${PACKAGE_BASE}/package.json"
      [ -f "$f" ] && sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" 2>/dev/null | head -1 ;;
  esac
  return 0
}
pkg_version_resolved() {
  local s v
  for s in __BRAND_VERSION_ORDER_COMMA__ top; do
    v="$(pkg_version "$s")"
    [ -n "$v" ] && { echo "$v"; return 0; }
  done
  echo "__FPK_VERSION__"
}

# 安装后初始化：版本隔离数据目录 + 权限修复 + dsh 命令软链
setup_pkg_env() {
  local VER="$(pkg_version_resolved)"
  mkdir -p "${PKG_VAR_DIR}/${VER}"
  chown -R "${PACKAGE_NAME}:system" "${PKG_VAR_DIR}/${VER}" 2>/dev/null || true
  fix_ownership
  link_dsh_cmd
}

# ── 安装向导端口覆盖（WIZARD_UIFILES/install_uifile → wizard_proxy_port 等）──
# 安装向导填的端口写数据目录 <PKG_VAR>/ports（版本隔离、跨升级保留），start-stop-status 优先读它。
# 未填则回退打包默认（target/var/ports）。
# ui/config 门户端口**无条件同步**（不依赖 wizard 是否填写）——
#   重装时安装向导没填端口 → 旧逻辑 NEED 为空 → 不同步 → DSM 重新部署的
#   ui/config 回到打包默认 30800，而服务端口（ports 文件跨版本保留的 3080）没变
#   结果：服务 3080 / 门户 30800 不一致（实测 10.10.10.64）。
#   现在始终用「向导值 → 历史 ports 文件 → 打包默认」的最终值同步 ui/config，门户与服务恒一致。
apply_wizard_ports() {
  local VER="$(pkg_version_resolved)"
  local PORTS_FILE="${PKG_VAR_DIR}/${VER}/ports"
  local _prev="" _pd _pt _best_t=-1 _pd_list=""
  # 升级到新版本时新版本目录还没有 ports → 先沿用上一版的，避免下面直接写打包默认值把
  #   用户改过的端口重置掉。上一版 = 除当前外 <版本>/ports 的 mtime 最新的版本目录
  #   （= 最近一次安装的那一版；mtime 并列时按 sort -V 取版本号大者）。
  #   用 here-doc 读列表而不是 for ... in $(ls)：路径含空格时 for 的拆词会把路径截断。
  if [ ! -f "$PORTS_FILE" ]; then
    _pd_list="$(ls -1d "${PKG_VAR_DIR}"/*/ 2>/dev/null | sort -V)"
    while IFS= read -r _pd; do
      _pd="${_pd%/}"
      [ -n "$_pd" ] || continue
      [ "$_pd" = "${PKG_VAR_DIR}/${VER}" ] && continue
      [ -f "$_pd/ports" ] || continue
      _pt="$(stat -c %Y "$_pd/ports" 2>/dev/null || echo 0)"
      if [ "${_pt:-0}" -ge "$_best_t" ]; then _best_t="${_pt:-0}"; _prev="$_pd"; fi
    done <<EOF
$_pd_list
EOF
    if [ -n "$_prev" ]; then
      mkdir -p "${PKG_VAR_DIR}/${VER}"
      cp -f "$_prev/ports" "$PORTS_FILE" 2>/dev/null || true
    fi
  fi
  # 最终端口：① 历史 ports 文件（跨升级保留）→ ② 向导值覆盖 → ③ 打包默认兜底
  local _PP="" _DP="" _CP=""
  if [ -f "$PORTS_FILE" ]; then
    _PP="$(awk -F= '/^PROXY_PORT=/{print $2}' "$PORTS_FILE" 2>/dev/null)"
    _DP="$(awk -F= '/^DSH_PORT=/{print $2}' "$PORTS_FILE" 2>/dev/null)"
    _CP="$(awk -F= '/^CONTAINER_PORT=/{print $2}' "$PORTS_FILE" 2>/dev/null)"
  fi
  [ -n "${wizard_proxy_port:-}" ] && _PP="${wizard_proxy_port}"
  [ -n "${wizard_dsh_port:-}" ] && _DP="${wizard_dsh_port}"
  [ -n "${wizard_container_port:-}" ] && _CP="${wizard_container_port}"
  _PP="${_PP:-__SPK_PROXY_PORT__}"
  _DP="${_DP:-__SPK_DSH_PORT__}"
  _CP="${_CP:-__SPK_CONTAINER_PORT__}"

  # 写 ports 文件（总是写，反映最终生效端口；服务 start-stop-status 优先读它）
  mkdir -p "${PKG_VAR_DIR}/${VER}"
  {
    echo "# 生效端口（向导值优先，其次历史保留，缺省打包默认）"
    echo "PROXY_PORT=${_PP}"
    echo "DSH_PORT=${_DP}"
    echo "CONTAINER_PORT=${_CP}"
  } > "$PORTS_FILE"
  chown "${PACKAGE_NAME}:system" "$PORTS_FILE" 2>/dev/null || true

  # ── 无条件同步门户入口端口（ui/config 的 port 字段，打包期静态生成）──────
  # DSM 桌面套件图标的「打开」用它；不同步则门户恒指打包默认端口。
  # INFO 带 reloadui="yes"，DSM 会重载 UI。
  # 套件根可注入（默认就是生产路径，行为不变）：测试要能在沙箱里跑，否则
  #   ① 本地跑测试会真的改到已安装套件的门户端口（副作用打在生产安装上）；
  #   ② 沙箱与生产的存在与否不同，同一段逻辑在本地和 CI 走出不同分支。
  local _spk_root="${SPK_ROOT:-/var/packages}"
  for _ui in "${_spk_root}/${PACKAGE_NAME}/ui/config" "${PACKAGE_BASE}/ui/config"; do
    if [ -f "$_ui" ]; then
      sed -i "s/\"port\"[[:space:]]*:[[:space:]]*\"[0-9]*\"/\"port\": \"${_PP}\"/" "$_ui" 2>/dev/null || true
      # postinst 以 root 跑时 sed -i 会把属主换成 root → 改回套件用户（服务侧要能再写）
      chown "${PACKAGE_NAME}:system" "$_ui" 2>/dev/null || true
      echo "[installer] 门户端口已同步: $_ui → ${_PP}" >&2
    fi
  done
  echo "[installer] 生效端口: 反代 ${_PP} / DSH ${_DP} / 容器 ${_CP}" >&2
}

fix_ownership() {
  chown -R "${PACKAGE_NAME}:system" "${PACKAGE_BASE}" 2>/dev/null || true
  chown -R "${PACKAGE_NAME}:system" "${PACKAGE_BASE}/var" 2>/dev/null || true
  chown -R "${PACKAGE_NAME}:system" "${PKG_VAR_DIR}" 2>/dev/null || true
}

# CLI 入口：交给 start.sh install-cli 安装（dsh wrapper + pnpm 软链）。
#   postinst/postupgrade 在 conf/privilege 的 ctrl-script 里设了 run-as root，才写得了 /usr/bin；
#   其它钩子（package 身份）调用时只会落到 $HOME/.local/bin。
link_dsh_cmd() {
  bash "${PACKAGE_BASE}/start.sh" install-cli >/dev/null 2>&1 || true
}

preinst() { exit 0; }

postinst() {
  setup_pkg_env
  apply_wizard_ports
  exit 0
}

prereplace() {
  setup_pkg_env
  exit 0
}

postreplace() {
  setup_pkg_env
  exit 0
}

# 卸载清理（群晖 CLI 卸载只执行 preuninst；postuninst 双保险）
# 数据删除尊重安装向导 uninstall_uifile 的 wizard_delete_data：
#   卸载时用户选「彻底删除」（true）才清数据；选「保留」（默认 false）则数据目录原样保留。
#   重装直接恢复（卸载给选项，对齐 SynoCommunity 通用范式）。
cleanup_uninstall() {
  local VER="$(pkg_version_resolved)"
  if [ "${wizard_delete_data:-false}" = "true" ]; then
    if [ -n "$VER" ] && [ -d "${PKG_VAR_DIR}/${VER}" ]; then
      rm -rf "${PKG_VAR_DIR}/${VER}" 2>/dev/null
    fi
    if [ -d "${PKG_VAR_DIR}" ] && [ -z "$(ls -A "${PKG_VAR_DIR}" 2>/dev/null)" ]; then
      rm -rf "${PKG_VAR_DIR}" 2>/dev/null
    fi
  else
    echo "[uninstall] 保留数据（wizard_delete_data=${wizard_delete_data:-false}）: ${PKG_VAR_DIR}/${VER}" >&2
  fi
  # 注册软链（/usr/syno/etc/packages/<pkg> → /volumeX/@appconf/<pkg>）及其指向目录
  if [ -e "/usr/syno/etc/packages/${PACKAGE_NAME}" ]; then
    local CONF_TARGET
    CONF_TARGET="$(readlink "/usr/syno/etc/packages/${PACKAGE_NAME}" 2>/dev/null)"
    rm -rf "/usr/syno/etc/packages/${PACKAGE_NAME}" 2>/dev/null
    [ -n "$CONF_TARGET" ] && rm -rf "$CONF_TARGET" 2>/dev/null
  fi
  # 应用用户（群晖卸载不删，需显式删）
  /usr/syno/sbin/synouser --del "${PACKAGE_NAME}" >/dev/null 2>&1 \
    || userdel -r "${PACKAGE_NAME}" 2>/dev/null || true
  # dsh 命令软链（若指向本包则清）
  rm -f /usr/bin/dsh /usr/local/bin/dsh 2>/dev/null || true
}

preuninst() {
  # 升级流程也会依次调 preuninst/postuninst（SYNOPKG_PKG_STATUS=UPGRADE）：那时绝不能跑
  #   卸载清理 —— 会删配置软链、套件用户、dsh 软链，升级后还要靠它们（真卸载才清）。
  [ "${SYNOPKG_PKG_STATUS:-}" != "UPGRADE" ] || exit 0
  # ★ 卸载时置标记 → start.sh stop 输出"已卸载"而不是"DSH 未运行"（避免无谓弹窗 ✗）
  DSH_UNINSTALLING=1 "${PACKAGE_SSS}" stop
  cleanup_uninstall
  exit 0
}

postuninst() {
  [ "${SYNOPKG_PKG_STATUS:-}" != "UPGRADE" ] || exit 0
  cleanup_uninstall
  exit 0
}

preupgrade() {
  "${PACKAGE_SSS}" stop
  exit 0
}

postupgrade() {
  setup_pkg_env
  exit 0
}

# hook 分发：仅当 installer **被直接运行**时执行（synopkg CLI 以 `installer <hook名>` 子命令调用）。
# ⚠ 独立 hook 文件（scripts/postinst 等）是 source 本文件定义函数、由薄壳调用同名函数。
#   此时 basename 是 hook 名，绝不能进 case —— 否则命中 `*)` 的 `exit 0` 会让整个 hook 立即退出。
#   后果：postinst() 等函数永远不被调用（实测铁证）。
if [ "$(basename "$0" 2>/dev/null)" = "installer" ]; then
case "$1" in
  preinst)      preinst ;;
  postinst)     postinst ;;
  prereplace)   prereplace ;;
  postreplace)  postreplace ;;
  preuninst)    preuninst ;;
  postuninst)   postuninst ;;
  preupgrade)   preupgrade ;;
  postupgrade)  postupgrade ;;
  *)            exit 0 ;;
esac
fi
INSTALLER_EOF

# start-stop-status：DSM 启停（端口只认 var/ports，由本脚本生成）
cat > "$ASSEMBLE/scripts/start-stop-status" <<'SSS_EOF'
#!/bin/sh
PACKAGE_NAME="${SYNOPKG_PKGNAME}"
PACKAGE_BASE="/var/packages/${PACKAGE_NAME}/target"
START_SCRIPT="${PACKAGE_BASE}/start.sh"

# 端口读取优先级：
#   ① 数据目录 <var>/<当前安装版本>/ports（安装向导 wizard_*_port 写入，跨升级保留）→ 最高
#   ② 数据目录里【版本号最大】的 <var>/<版本>/ports —— 历史版本残留不能盖过新版。
#      反例：用 "${SYNOPKG_PKGVAR}"/*/ports 通配取第一个 ✗ 会取到旧版目录。
#      实测：旧版本目录里的 PROXY_PORT=3080 盖掉了新版的 30800。
#      后果：门户开在 3080、ui/config 却指向 30800，套件图标点了直接连不上 ✗
#   ③ 打包默认 target/var/ports → 回退
PORT_FILE="${PACKAGE_BASE}/var/ports"
_CUR_VER="$(sed -n 's/^version="\([^"]*\)".*/\1/p' "/var/packages/${PACKAGE_NAME}/INFO" 2>/dev/null | head -1)"
if [ -n "${_CUR_VER}" ]; then
  # INFO 的 version 只取前三位（x.y.z），数据目录名是完整串（含 -rc/-alpha 后缀）→ 用前缀匹配
  for _pf in "${SYNOPKG_PKGVAR}/${_CUR_VER}"*/ports; do
    [ -f "$_pf" ] && { PORT_FILE="$_pf"; break; }
  done
fi
if [ "${PORT_FILE}" = "${PACKAGE_BASE}/var/ports" ]; then
  _NEWEST="$(ls -1d "${SYNOPKG_PKGVAR}"/*/ 2>/dev/null | sort -V | tail -1)"
  [ -n "${_NEWEST}" ] && [ -f "${_NEWEST}ports" ] && PORT_FILE="${_NEWEST}ports"
fi
if [ -f "$PORT_FILE" ]; then
  . "$PORT_FILE"
fi

if [ -z "${PROXY_PORT}" ] || [ -z "${DSH_PORT}" ] || [ -z "${CONTAINER_PORT}" ]; then
  echo "错误：未找到 ${PORT_FILE}（端口应由打包时生成），无法确定服务端口" >&2
  exit 1
fi


stop() {
  # ★ start.sh stop 的 stdout（"DSH 未运行"/"已卸载"/"DSH 已停止"）会被 DSM 套件中心
  #   当成生命周期钩子的状态提示原样弹给用户：升级流程必经 preupgrade/preuninst，
  #   于是「更新」也冒出「更新失败」/「卸载成功」的假提示（退出码其实都是 0，升级已成功）。
  #   这些文字对排障有用，但绝不能进 DSM 的返回通道 →  stdout/stderr 一起留档到日志文件，
  #   不再冒泡到套件中心。手动排障请查 ${PACKAGE_BASE}/var/logs/start-stop-status.log。
  mkdir -p "${PACKAGE_BASE}/var/logs" 2>/dev/null || true
  "${START_SCRIPT}" stop --proxy-port "$PROXY_PORT" --dsh-port "$DSH_PORT" --container-port "$CONTAINER_PORT" \
    >> "${PACKAGE_BASE}/var/logs/start-stop-status.log" 2>&1 || true
  sleep 2
  # 按【端口】清理残留实例：
  #   旧实例父进程是 `node -e '<内联脚本>'`，按名字 pkill "start.sh" 匹配不到 ✗。
  #   于是残留进程继续占 dsh/容器端口 → 下次启动 dsh 报 webserver EADDRINUSE。
  #   连带 web-runtime(required) 失败（对外显示「2 required plugins did not activate」）。
  for _port in "$PROXY_PORT" "$DSH_PORT" "$CONTAINER_PORT"; do
    for _owner in $(netstat -lntp 2>/dev/null | awk -v P=":${_port} " '$4 ~ P {print $7}' | cut -d/ -f1 | sort -u); do
      case "$_owner" in ''|0|1) continue ;; esac
      kill "$_owner" 2>/dev/null || true
      sleep 0.3
      kill -9 "$_owner" 2>/dev/null || true
    done
  done
  sleep 1
  pkill -f "bin.js web" 2>/dev/null || true
  sleep 1
  pkill -9 -f "start.sh" 2>/dev/null || true
  return 0
}


# ★ 必须定义 running_dsh：SPK 生成物里曾【调用它却没有定义】，实现照抄 scripts/lib/common.sh。
#   后果：群晖/系统的服务状态判定失败、应用入口异常。
running_dsh() {
  local port="$1" startsh="$2"
  if [ -n "$port" ]; then
    if command -v netstat >/dev/null 2>&1; then
      netstat -tln 2>/dev/null | grep -q ":${port} " && return 0
    elif command -v ss >/dev/null 2>&1; then
      ss -tln 2>/dev/null | grep -q ":${port} " && return 0
    fi
  fi
  if [ -n "$startsh" ] && command -v pgrep >/dev/null 2>&1; then
    pgrep -f "$(printf %s "$startsh" | sed "s/\./\\./g")" >/dev/null 2>&1 && return 0
  fi
  return 1
}

start() {
  mkdir -p "${PACKAGE_BASE}/var/logs" "${PACKAGE_BASE}/var/data"
  export HOME="${PACKAGE_BASE}"
  export DSH_HOME="${PACKAGE_BASE}/.dsh-home/.dsh"
  "${START_SCRIPT}" start \
    --proxy-port "$PROXY_PORT" \
    --dsh-port "$DSH_PORT" \
    --container-port "$CONTAINER_PORT" \
    > "${PACKAGE_BASE}/var/logs/start.log" 2>&1 &
  # ── 就绪等待（与 FPK 同款）──
  #   真机实证（VirtualDSM 7.4.1，synopkg.log）：install 阶段 start-stop-status start 返回 ret=[1]。
  #   于是 DSM 记 "start version <版本> failed" → 前端报安装失败 ✗。
  #   原因一：端口用了 $SPK_DSH_PORT —— 那是【打包脚本】的变量，本文件是 <<'SSS_EOF' 引号 heredoc，运行时为空。
  #     结果：running_dsh 拿空端口 → 恒判未运行。
  #   原因二：只 sleep 5 就判定，而 DSH 冷启动约 10 秒（启动期自愈要补上千条链接）。
  #   修法一：端口用运行时 $DSH_PORT（上面已 source var/ports）。
  #   修法二：改为有界轮询（≤12s，命中即返回）。
  #   ⚠ 超时也必须返回 0 —— start.sh 已成功 spawn，交给 DSM 自己的 status 轮询判定。
  #   否则会把"还在启动中"误报成"启动失败"（那会让整个安装被标成失败）。
  local _w=0
  while [ "$_w" -lt 12 ]; do
    running_dsh "${DSH_PORT:-$SPK_DSH_PORT}" && break
    _w=$((_w + 1)); sleep 1
  done
  if ! running_dsh "${DSH_PORT:-$SPK_DSH_PORT}" ; then
    echo "启动仍在进行中（端口 ${DSH_PORT} 尚未监听），交由系统 status 判定" >&2
    return 0
  fi
  return 0
}

status() {
  if running_dsh "${DSH_PORT:-$SPK_DSH_PORT}" ; then
    echo "running"
    exit 0
  else
    echo "stopped"
    exit 1
  fi
}

case "$1" in
  start)   start; exit $?;;
  stop)    stop; exit 0;;
  status)  status;;
  log)     echo "${PACKAGE_BASE}/var/logs/start.log"; exit 0;;
esac
SSS_EOF

# ── 独立生命周期 hook 文件（DSM 官方机制，缺失即向导/初始化全失效）──────────
# ⚠ DSM **只执行与 hook 同名的独立脚本**（preinst/postinst/preuninst/postuninst/
#   preupgrade/postupgrade），**不会调用单一的 scripts/installer**——实测 10.10.10.64
#   DSM 7.2 安装日志仅见文件 mv + start-stop-status，无任何 hook 执行记录。
#   同机 aiproxy 套件正是靠这套独立薄壳文件让 wizard 值落地（其 aiproxy_key 已生成）。
#   此前只放 installer → 端口向导/卸载选项/目录初始化全部静默失效。
# 形态（官方 + aiproxy 实测）：source installer 定义函数 → 调用与文件名同名函数。
for _hook in preinst postinst preuninst postuninst preupgrade postupgrade; do
  cat > "$ASSEMBLE/scripts/$_hook" <<'HOOK_EOF'
#!/bin/sh
. $(dirname $0)/installer
$(basename $0) > $SYNOPKG_TEMP_LOGFILE
HOOK_EOF
done

chmod +x "$ASSEMBLE/scripts/"*
# scripts 内占位符统一替换（品牌版本优先级链 / 版本兜底；不替换 → 装完数据目录名会带占位符）
sed -i "s/__BRAND_VERSION_ORDER_COMMA__/${CFG_BRAND_VERSION_ORDER//,/ }/g; s/__FPK_VERSION__/${FPK_VERSION}/g; s/__APP_NAME__/${APP_NAME}/g; s/__SPK_PROXY_PORT__/${SPK_PROXY_PORT}/g; s/__SPK_DSH_PORT__/${SPK_DSH_PORT}/g; s/__SPK_CONTAINER_PORT__/${SPK_CONTAINER_PORT}/g" "$ASSEMBLE/scripts/"* 2>/dev/null || true
if grep -rlE "__BRAND_VERSION_ORDER_COMMA__|__FPK_VERSION__|__APP_NAME__|__SPK_PROXY_PORT__|__SPK_DSH_PORT__|__SPK_CONTAINER_PORT__" "$ASSEMBLE/scripts/" 2>/dev/null | grep -q .; then
  echo "[!] scripts 占位符未全部替换" >&2; exit 1
fi

# 门户图标 + 外层 ui/config（与 target 同源）
mkdir -p "$ASSEMBLE/ui/images"
cp "$D_ASSETS/pkgsrc/ui/images/"*.png "$ASSEMBLE/ui/images/" 2>/dev/null || true
cp "$TARGET/ui/config" "$ASSEMBLE/ui/config"
cp "$D_ASSETS/PACKAGE_ICON.PNG" "$D_ASSETS/PACKAGE_ICON_256.PNG" "$ASSEMBLE/"

# ── WIZARD_UIFILES 安装/卸载向导（安装时填端口 + 卸载保留/删除选项）──────────
# 官方机制一：WIZARD_UIFILES/install_uifile（安装向导）→ wizard_* 环境变量传 postinst。
# 官方机制二：uninstall_uifile（卸载向导）→ wizard_delete_data 传 preuninst/postuninst。
# 详见 syno-spk-package-guide 的 B2 节（aiproxy 实测范式）。
mkdir -p "$ASSEMBLE/WIZARD_UIFILES"
cat > "$ASSEMBLE/WIZARD_UIFILES/install_uifile" <<WIZARD_EOF
[
    {
        "step_title": "DeepSeek Harness 端口设置",
        "items": [
            {
                "type": "textfield",
                "desc": "门户端口（代理端口，默认 ${SPK_PROXY_PORT}）",
                "subitems": [
                    {
                        "key": "wizard_proxy_port",
                        "desc": "",
                        "validator": { "allowBlank": true, "regex": { "expr": "/^\\\\d+$/", "errorText": "请输入数字端口" } }
                    }
                ]
            },
            {
                "type": "textfield",
                "desc": "DSH 服务端口（默认 ${SPK_DSH_PORT}）",
                "subitems": [
                    {
                        "key": "wizard_dsh_port",
                        "desc": "",
                        "validator": { "allowBlank": true, "regex": { "expr": "/^\\\\d+$/", "errorText": "请输入数字端口" } }
                    }
                ]
            },
            {
                "type": "textfield",
                "desc": "容器端口（默认 ${SPK_CONTAINER_PORT}）",
                "subitems": [
                    {
                        "key": "wizard_container_port",
                        "desc": "",
                        "validator": { "allowBlank": true, "regex": { "expr": "/^\\\\d+$/", "errorText": "请输入数字端口" } }
                    }
                ]
            }
        ]
    }
]
WIZARD_EOF
cp "$ASSEMBLE/WIZARD_UIFILES/install_uifile" "$ASSEMBLE/WIZARD_UIFILES/install_uifile_chs"
# 卸载向导：保留/删除单选（wizard_keep_data 默认保留，wizard_delete_data 默认不删）
cat > "$ASSEMBLE/WIZARD_UIFILES/uninstall_uifile" <<WIZARD_EOF
[{
  "step_title": "Uninstall package",
  "items": [{
    "type": "singleselect",
    "desc": "Keep or delete package settings.",
    "subitems": [{
      "key": "wizard_keep_data",
      "desc": "<b>Uninstall only.</b> Keep existing files for future re-installation.",
      "defaultValue": true
    }, {
      "key": "wizard_delete_data",
      "desc": "<b style=\"color: red\">Erase all of the package data files. (Not Recoverable)</b>",
      "defaultValue": false
    }]
  }]
}]
WIZARD_EOF
cat > "$ASSEMBLE/WIZARD_UIFILES/uninstall_uifile_chs" <<WIZARD_EOF
[{
  "step_title": "卸载套件",
  "items": [{
    "type": "singleselect",
    "desc": "保留或删除套件设置。",
    "subitems": [{
      "key": "wizard_keep_data",
      "desc": "<b>仅卸载。</b>保留现有文件以备将来重新安装。",
      "defaultValue": true
    }, {
      "key": "wizard_delete_data",
      "desc": "<b style=\"color: red\">删除套件所有的数据文件。（不可恢复！）</b>",
      "defaultValue": false
    }]
  }]
}]
WIZARD_EOF
echo "  ✓ WIZARD_UIFILES 已生成（install/uninstall × 中英）"

# var/ports 落盘（start-stop-status 读取；端口全部 build-config.yaml 驱动）
echo "▶ SPK 端口: $SPK_PROXY_PORT/$SPK_DSH_PORT/$SPK_CONTAINER_PORT"
grep -q "${SPK_PROXY_PORT}" "$TARGET/start.sh" || echo "⚠ start.sh 未含端口 $SPK_PROXY_PORT"
cat > "$TARGET/var/ports" <<PORTS_EOF
# SPK 端口配置（build-config.yaml spk: 段驱动，start-stop-status 读取）
PROXY_PORT=${SPK_PROXY_PORT}
DSH_PORT=${SPK_DSH_PORT}
CONTAINER_PORT=${SPK_CONTAINER_PORT}
PORTS_EOF
echo "  ✓ var/ports 已生成"

# ----------------------------------------------------------------------------
# 二、修正权限 + 打包
# ----------------------------------------------------------------------------
# DSM 要求标准权限（目录755 文件644 脚本755）；工作区 0707 会带进包 → 313/263 错误
find "$TARGET" -type d -exec chmod 755 {} + 2>/dev/null
find "$TARGET" -type f ! -executable -exec chmod 644 {} + 2>/dev/null
find "$TARGET" -type f -executable -exec chmod 755 {} + 2>/dev/null
find "$ASSEMBLE" -type d -exec chmod 755 {} + 2>/dev/null
find "$ASSEMBLE" -type f ! -path '*/scripts/*' -exec chmod 644 {} + 2>/dev/null
chmod 755 "$ASSEMBLE/scripts/"* 2>/dev/null || true
chmod 644 "$ASSEMBLE/INFO" "$ASSEMBLE/conf/privilege" "$ASSEMBLE/conf/resource" \
        "$ASSEMBLE/PACKAGE_ICON.PNG" "$ASSEMBLE/PACKAGE_ICON_256.PNG" \
        "$ASSEMBLE/ui/config" 2>/dev/null || true
chmod 755 "$ASSEMBLE/scripts/start-stop-status" "$ASSEMBLE/scripts/installer" 2>/dev/null || true

# ── 运行时精准补包（打包流程末端自动执行）──────────────────────────────────
# 裁剪白名单（npm 链路 lock）会漏 pnpm 链路的运行时传递依赖（实测 execa 的 is-plain-obj 等）。
# 后果：装完 DSH 启动时内置插件 failed to import（Cannot find package）。
# 此处探测 boot 入口 import 缺失 → 从构建副本 BUILD_SRC 精准恢复缺包（不搞全量闭包，体积保持精准级）。
# 实测只补 execa 依赖链 ~14 个小包，714M → SPK ~137MB。
_FIX_SCRIPT="$BUILD_ROOT/fix-runtime-deps.sh"
if [ -x "$_FIX_SCRIPT" ] && [ -d "${WORK:-}/source/node_modules/.pnpm" ]; then
  echo "▶ 运行时精准补包（fix-runtime-deps.sh）"
  "$_FIX_SCRIPT" "$TARGET" "$WORK/source" || echo "  ⚠ 补包探测返回非零，继续打包"
else
  echo "▶ 跳过运行时补包（fix-runtime-deps.sh 缺失或其 BUILD_SRC 不完整）"
fi

# 内层 package.tgz（gzip；--hard-dereference 硬链展开；软链保留——旧包含软链可装）
echo "▶ 打包 package.tgz（gzip, 预构建产物包, ${#TAR_EXCLUDES[@]} 条排除规则）"
tar -czf "$ASSEMBLE/package.tgz" --hard-dereference -C "$TARGET" \
  "${TAR_EXCLUDES[@]}" .
if tar -xOf "$ASSEMBLE/package.tgz" 2>/dev/null | tar -tzf - 2>/dev/null | grep -q '^h'; then
  echo "  ⚠ 仍有硬链接未展开"
fi

# 外层 SPK（未压缩 tar，无 ./ 前缀；组包前再修一次 assemble 权限）
find "$ASSEMBLE" -type d -exec chmod 755 {} + 2>/dev/null
find "$ASSEMBLE" -type f -exec chmod 644 {} + 2>/dev/null
chmod 755 "$ASSEMBLE/scripts/"* 2>/dev/null || true
chmod 755 "$ASSEMBLE/scripts/start-stop-status" "$ASSEMBLE/scripts/installer" 2>/dev/null || true

# 文件名用【完整版本】FPK_VERSION，与 FPK 产物同格式（DeepSeekHarness-NAS_x86-<完整版本>.fpk）。
# 而 INFO 里的内部 version（见上文 version= 那行）仍用 SPK_VERSION（前三段）。
# 原因：群晖套件版本号不接受 -alpha.1 这类后缀，但**文件名不受此限**，故两者刻意不同，勿统一。
OUT_SPK="$D_STAGING/${APP_NAME}_${SPK_ARCH}-${FPK_VERSION}.spk"
# ⚠ staging 是 gitignore 的产物目录，CI 全新 checkout 不存在 → tar 因写不进去失败
#   （exit code 2）。本地长期有该目录，掩盖了此问题。
mkdir -p "$D_STAGING"
echo "▶ 组装外层 SPK → $OUT_SPK"
( cd "$ASSEMBLE" && tar -cf "$OUT_SPK" INFO PACKAGE_ICON.PNG PACKAGE_ICON_256.PNG conf scripts ui WIZARD_UIFILES package.tgz )

sync   # CIFS 元数据滞后，不 sync 时 du 读旧大小
_SPK_SIZE=$(du -m --apparent-size "$OUT_SPK" 2>/dev/null | cut -f1)
echo "  ✅ SPK: $OUT_SPK (${_SPK_SIZE}MB | MD5 $(md5sum "$OUT_SPK" | awk '{print $1}'))"
# 大小门禁：超过 600MB 说明平台裁剪失败或有意外大包
if [ "${_SPK_SIZE:-0}" -gt 600 ]; then
  echo "❌ SPK 体积异常: ${_SPK_SIZE}MB > 600MB 门禁。检查平台裁剪是否生效。" >&2
  exit 1
fi

#===============================================================================
# 三、汇总
#===============================================================================
echo ""
echo "════════════════════════════════════════════════"
echo "✅ SPK 构建完成（产物已放入暂存区，尚未验证）"
echo "  SPK   : $OUT_SPK"
echo "  版本  : 官方 $PKG_VER | SPK $SPK_VERSION"
echo "  端口  : $SPK_PROXY_PORT / $SPK_DSH_PORT / $SPK_CONTAINER_PORT"
echo "────────────────────────────────────────────────"
echo "发布目录 $D_STAGING 只放暂存；实装验证后执行:"
echo "  scripts/promote-release.sh <包文件名>"
echo "════════════════════════════════════════════════"
