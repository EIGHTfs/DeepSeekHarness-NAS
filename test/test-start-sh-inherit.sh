#!/usr/bin/env bash
# test-start-sh-inherit.sh —— 「新版本首次启动继承上一版 .dsh」的行为测试
#
# 为什么要有：这段逻辑决定「升级后数据从哪来」，错了就是数据被覆盖或永远不继承，
#   所以把关键判定（首次启动、跳过、选源、开关、失败不阻塞）全部实测一遍。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/build/pkgsrc/start.sh.example"
WORK="$(TMPDIR=/tmp mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
chk_ok()   { echo "    ✓ $1"; PASS=$((PASS + 1)); }
chk_bad()  { echo "    ✗ $1"; FAIL=$((FAIL + 1)); }

# 从母版里抽出函数的源码（到顶格 } 为止）
python3 - "$SRC" "$WORK/fn.sh" <<'PY'
import io, sys
lines = io.open(sys.argv[1], encoding='utf-8').read().split('\n')
start = next(i for i, l in enumerate(lines) if l.startswith('inherit_previous_dsh_home() {'))
out = []
for l in lines[start:]:
    out.append(l)
    if l == '}':
        break
io.open(sys.argv[2], 'w', encoding='utf-8').write('\n'.join(out) + '\n')
PY
[ -s "$WORK/fn.sh" ] || { echo "  ✗ 无法从母版抽出函数"; exit 1; }

# 造一个沙箱：两个旧版本（0.2.0-rc.2 小、0.3.0-rc.1 大）+ 一个当前版本空目录
setup() {
  local root="$WORK/case-$1"
  mkdir -p "$root/data/0.2.0-rc.2/.dsh/sessions" "$root/data/0.3.0-rc.1/.dsh/sessions" "$root/data/0.4.0-rc.1"
  echo 'old-small'  > "$root/data/0.2.0-rc.2/.dsh/settings.yaml"
  echo 'old-big'    > "$root/data/0.3.0-rc.1/.dsh/settings.yaml"
  echo 'session'    > "$root/data/0.3.0-rc.1/.dsh/sessions/s1.jsonl"
  echo 'secret'     > "$root/data/0.3.0-rc.1/.dsh/.credentials.yaml"
  chmod 644 "$root/data/0.3.0-rc.1/.dsh/.credentials.yaml"
  echo "$root"
}

run_inherit() {
  # $1=root  $2..=额外环境变量赋值
  local root="$1"; shift
  (
    # shellcheck source=/dev/null
    . "$WORK/fn.sh"
    DSH_PKG_VAR_ROOT="$root/data"
    DSH_HOME_PARENT="$root/data/0.4.0-rc.1"
    DSH_HOME_DIR="$root/data/0.4.0-rc.1/.dsh"
    local _e
    for _e in "$@"; do export "${_e?}"; done
    inherit_previous_dsh_home
  )
}

echo "═══ 场景一：首次启动 → 从「版本号最大」的上一版整体复制 ═══"
R="$(setup 1)"
run_inherit "$R" >/dev/null 2>&1
if [ -f "$R/data/0.4.0-rc.1/.dsh/settings.yaml" ] && grep -q old-big "$R/data/0.4.0-rc.1/.dsh/settings.yaml"; then
  chk_ok "选了版本号最大的源（0.3.0-rc.1 而非 0.2.0-rc.2）"
else
  chk_bad "没有从正确的源复制"
fi
[ -f "$R/data/0.4.0-rc.1/.dsh/sessions/s1.jsonl" ] && chk_ok "sessions 一起继承" || chk_bad "sessions 没继承"
[ "$(stat -c '%a' "$R/data/0.4.0-rc.1/.dsh/.credentials.yaml" 2>/dev/null)" = "600" ] && chk_ok "凭据权限 600" || chk_bad "凭据权限不是 600"
[ -f "$R/data/0.4.0-rc.1/.dsh-inherited" ] && chk_ok "写了 .dsh-inherited 标记" || chk_bad "缺 .dsh-inherited 标记"
[ -f "$R/data/0.3.0-rc.1/.dsh/settings.yaml" ] && chk_ok "旧版本数据未被移动（原地保留）" || chk_bad "旧版本数据丢失"

echo "═══ 场景二：已有数据 → 不动 ═══"
echo 'mine' > "$R/data/0.4.0-rc.1/.dsh/settings.yaml"
run_inherit "$R" >/dev/null 2>&1
grep -q mine "$R/data/0.4.0-rc.1/.dsh/settings.yaml" && chk_ok "已有数据不被覆盖" || chk_bad "已有数据被覆盖了"

echo "═══ 场景三：已有标记 → 不再继承 ═══"
R2="$(setup 2)"
run_inherit "$R2" >/dev/null 2>&1           # 第一次：继承
rm -rf "$R2/data/0.4.0-rc.1/.dsh"           # 用户删掉想重置
run_inherit "$R2" >/dev/null 2>&1
[ ! -e "$R2/data/0.4.0-rc.1/.dsh" ] && chk_ok "有标记后不再重继承（尊重用户重置）" || chk_bad "删了 .dsh 又自动继承回来了"

echo "═══ 场景四：开关 DSH_AUTO_INHERIT=0 → 跳过 ═══"
R3="$(setup 3)"
run_inherit "$R3" DSH_AUTO_INHERIT=0 >/dev/null 2>&1
[ ! -e "$R3/data/0.4.0-rc.1/.dsh" ] && chk_ok "开关关闭时完全不动作" || chk_bad "开关没生效"

echo "═══ 场景五：全新安装（没有可继承的源）→ 跳过且不报错 ═══"
R4="$(setup 4)"
rm -rf "$R4/data/0.2.0-rc.2" "$R4/data/0.3.0-rc.1"
if run_inherit "$R4" >/dev/null 2>&1 && [ ! -e "$R4/data/0.4.0-rc.1/.dsh" ]; then
  chk_ok "没有源时安全跳过"
else
  chk_bad "没有源时行为异常"
fi

echo "═══ 场景六：指定源 DSH_AUTO_INHERIT_FROM ═══"
R5="$(setup 5)"
run_inherit "$R5" DSH_AUTO_INHERIT_FROM=0.2.0-rc.2 >/dev/null 2>&1
grep -q old-small "$R5/data/0.4.0-rc.1/.dsh/settings.yaml" 2>/dev/null && chk_ok "显式指定源生效" || chk_bad "显式指定源没生效"

echo "═══ 场景七：按 ports 的 mtime 选源（不是版本号最大）═══"
R6="$(setup 6)"
printf 'PROXY_PORT=30800\n' > "$R6/data/0.3.0-rc.1/ports"
printf 'PROXY_PORT=30800\n' > "$R6/data/0.2.0-rc.2/ports"
touch -t 202612171200 "$R6/data/0.3.0-rc.1/ports"
touch -t 202612181200 "$R6/data/0.2.0-rc.2/ports"
run_inherit "$R6" >/dev/null 2>&1
if grep -q old-small "$R6/data/0.4.0-rc.1/.dsh/settings.yaml" 2>/dev/null; then
  chk_ok "ports mtime 最新的 0.2.0-rc.2 被选为源（不是版本号最大的 0.3.0-rc.1）"
else
  chk_bad "选源没按 ports mtime"
fi

echo "═══ 结果: $PASS 通过 / $FAIL 失败 ═══"
[ "$FAIL" = "0" ] || exit 1
