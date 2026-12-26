#!/bin/bash
#===============================================================================
# prune-keep-devdep.test.sh — 模式 A（install 前裁剪 devDeps）必须保留 typescript 系列
#
# 背景：上游用 npm 别名并行发多个 TS 主版本（typescript7 = npm:typescript@7.1.2），
#   scripts/typescript-compiler.ts 直接 import 'typescript7'。模式 A 的 _keep_devdep
#   原先只认精确名 'typescript' → 别名被剥掉 → pnpm build 报
#   ERR_MODULE_NOT_FOUND: Cannot find package 'typescript7'（#301/#302/#303 实锤）。
# 本测试在临时沙箱里跑真实脚本 --before-install，断言保留 / 剥离名单。
# 用法: bash test/prune-keep-devdep.test.sh
#===============================================================================
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
ROOT="$PWD"

WORK="$(TMPDIR=/tmp mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/src"

cat > "$WORK/src/package.json" <<'EOF'
{
  "name": "@deepseek-ai/dsh-root",
  "private": true,
  "devDependencies": {
    "typescript": "^6.0.3",
    "typescript7": "npm:typescript@7.1.2",
    "ts7alias": "npm:typescript@7.1.2",
    "@types/node": "^24.0.0",
    "@typescript-eslint/parser": "^8.0.0",
    "playwright": "^1.40.0"
  }
}
EOF

bash "$ROOT/build/prune-target.sh" --before-install "$WORK/src" > "$WORK/prune.log" 2>&1
rc=$?
if [ "$rc" != "0" ]; then
  echo "✗ prune-target.sh --before-install 退出码 $rc" >&2
  tail -20 "$WORK/prune.log" >&2
  exit 1
fi

python3 - "$WORK/src/package.json" <<'PY'
import json, sys

pkg = json.load(open(sys.argv[1], encoding='utf-8'))
dev = pkg.get('devDependencies') or {}
fails = []

# 类型层 + typescript 名（含 npm 别名）必须保留
for keep in ('typescript', 'typescript7', 'ts7alias', '@types/node', '@typescript-eslint/parser'):
    if keep not in dev:
        fails.append('应保留却被剥掉: %s' % keep)

# 非白名单、非类型层的普通 devDep 仍应被剥掉（不能因放宽而误留）
if 'playwright' in dev:
    fails.append('非白名单且非类型层的 playwright 应被剥掉，却还在')

for f in fails:
    print('  ✗ ' + f)
if fails:
    print('❌ 失败 %d 项' % len(fails))
    sys.exit(1)
print('✅ 通过：typescript 家族保留（含 npm 别名），普通 devDeps 照旧剥离')
PY
