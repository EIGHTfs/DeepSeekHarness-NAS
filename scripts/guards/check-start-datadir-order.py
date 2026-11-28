#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check-start-datadir-order.py — 盯死 start.sh 的数据根优先级顺序。

为什么需要（实测事故）：
  数据根解析顺序曾被改成 `PKG_VAR ＞ DSH_HOME ＞ 平台注入变量`，理由是「让隔离测试能覆盖」。
  但平台注入变量（TRIM_PKGVAR / SYNOPKG_PKGVAR）是套件/平台生命周期注入的**权威来源**；
  一旦被降级，环境里任何残留的 DSH_HOME（start.sh 自己 export 给子进程的、调试时设的、
  从父进程继承的）都会压过平台注入 —— 套件重启后数据目录落到 <target>/.dsh-home，
  原有会话/配置全部看不到。

判据（顺序必须严格如下，违反即失败）：
  TRIM_PKGVAR → SYNOPKG_PKGVAR → PKG_VAR → DSH_HOME → 探测兜底
  需要覆盖数据目录时，用 `env -u SYNOPKG_PKGVAR -u TRIM_PKGVAR` 清掉平台变量，
  而不是调整这里的优先级。

用法：
  python3 scripts/guards/check-start-datadir-order.py [--verbose]
退出码：0 通过；1 顺序不对/结构缺失
"""
from __future__ import print_function

import io
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TARGET = os.path.join(ROOT, "build", "pkgsrc", "start.sh.example")

# 期望顺序（严格从高到低）
EXPECTED = ("TRIM_PKGVAR", "SYNOPKG_PKGVAR", "PKG_VAR", "DSH_HOME")

# 匹配数据根分支：if/elif [ -n "${X:-}" ]
BRANCH = re.compile(r"^\s*(?:if|elif)\s+\[\s+-n\s+\"\$\{([A-Z_]+):-\}\"\s+\]\s*;?\s*then")


def main():
    verbose = "--verbose" in sys.argv[1:]
    if not os.path.isfile(TARGET):
        print("✗ 找不到模板：%s" % os.path.relpath(TARGET, ROOT))
        return 1

    found = []  # [(变量名, 行号)]
    with io.open(TARGET, encoding="utf-8") as handle:
        for number, line in enumerate(handle, 1):
            match = BRANCH.match(line)
            if not match:
                continue
            name = match.group(1)
            if name in EXPECTED:
                found.append((name, number))

    if verbose:
        for name, number in found:
            print("  · %-16s 第 %d 行" % (name, number))

    problems = []
    present = [name for name, _ in found]
    # ① 四个分支必须都在（结构不能被删/改名）
    for name in EXPECTED:
        if name not in present:
            problems.append("缺少数据根分支 %s（模板结构被改动了？）" % name)
    # ② 顺序必须与 EXPECTED 一致
    if not problems:
        # 只取首次出现，避免重复分支干扰
        first_seen = []
        for name in present:
            if name not in first_seen:
                first_seen.append(name)
        if tuple(first_seen) != EXPECTED:
            problems.append(
                "数据根优先级顺序被改动：实际 %s，要求 %s。"
                "平台注入变量（TRIM_PKGVAR / SYNOPKG_PKGVAR）必须最优先 —— "
                "它们降级会让残留的 DSH_HOME 压过平台注入，套件重启后数据目录落到 "
                "<target>/.dsh-home，原有会话/配置全部看不到。"
                "需要覆盖数据目录时用 `env -u SYNOPKG_PKGVAR -u TRIM_PKGVAR`，不要改优先级。"
                % (" ＞ ".join(first_seen), " ＞ ".join(EXPECTED)))

    if problems:
        print("✗ 数据根优先级守卫失败（%d 项）：" % len(problems))
        for item in problems:
            print("   %s" % item)
        return 1

    print("✓ 数据根优先级正确：%s" % " ＞ ".join(EXPECTED))
    return 0


if __name__ == "__main__":
    sys.exit(main())
