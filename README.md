# DeepSeekHarness-NAS

DeepSeek Harness（dsh）的 NAS 适配包：群晖 DSM `.spk` / 飞牛 fnOS `.fpk`，在 NAS 原生运行，无需容器。

<details>
<summary>目录</summary>

- [功能](#功能)
- [访问地址与端口](#访问地址与端口)
- [安装与卸载](#安装与卸载)
- [常用操作（start.sh）](#常用操作startsh)
- [数据目录与版本隔离](#数据目录与版本隔离)
- [排查](#排查)
- [文档索引](#文档索引)

</details>

## 功能

| 功能 | 做什么 | 入口 |
|---|---|---|
| 套件安装 | 群晖装 spk、飞牛装 fpk，装完即用 | 套件中心 |
| Web UI | 多模型配置、自定义 OpenAI 兼容端点 | `http://<NAS-IP>:30800`（spk）/ `:3080`（fpk） |
| 反向代理 | 反代端口对外，dsh 原生端口仅本机 | `http://<NAS-IP>:<反代端口>` |
| 门户免密 | 套件图标打开带 token，认证后免密 | DSM/fnOS 桌面图标 |
| 局域网限制 | 公网 IP 一律 403 提示页 | 内置，无需配置 |
| 命令行 `dsh` / `pnpm` | 装完 SSH 直接敲，无需进套件目录 | `/usr/bin/dsh`、`/usr/bin/pnpm` |
| 自动构建发布 | 官方更新自动对齐构建，发 Release 双产物 | GitHub Actions |
| 架构参数化 | 同一脚本出 x86_64 / arm64 包 | `build/config/build-config.yaml` 的 `defaults.arch` |

## 访问地址与端口

| 平台 | 反代端口（唯一入口） | dsh 原生端口（仅本机） | 容器页端口 |
|---|---|---|---|
| 群晖 DSM（spk） | 30800 | 30801 | 30802 |
| 飞牛 fnOS（fpk） | 3080 | 3081 | 3082 |

权威值在 `build/config/build-config.yaml` 的 `defaults` / `spk` / `fpk` 三段；改端口只改这里。

### 登录（OAuth）需要回环访问

浏览器登录只接受回环来源（`127.0.0.1` / `localhost` / `[::1]`）。用 SSH 本地转发，端口由脚本从目标机读取；建好后在 `http://127.0.0.1:<反代端口>` 登录。手机 Termux 可指定 DSH 内部端口：`LOCAL_PORT=<反代端口> REMOTE_DSH=<DSH_PORT> scripts/connect-local.sh <NAS-IP>`。不需要登录时用 API Key。

```bash
scripts/connect-local.sh <NAS-IP>        # Linux / macOS；本机端口被占用时加 LOCAL_PORT=31800
scripts/connect-local.bat                # Windows：双击后按提示输入 NAS 地址
```

## 安装与卸载

- 群晖：套件中心 → 手动安装 → 选 `.spk`（DSM 7.0-40851 起，x86_64）；飞牛：应用中心 → 手动安装 → 选 `.fpk`（fnOS 1.1.0 起）。
- 安装向导可留空端口（用打包默认）；卸载向导默认**保留数据**，选「彻底删除」才清数据；卸载走 Web UI（命令行会被平台拒绝）。
- 回退旧版：Web UI 卸载（保持默认「保留数据」）→ 装旧版包 → 直接启动。数据按版本目录隔离，各版本用各自的配置与会话。

<details>
<summary>从套件源安装（可自动更新）</summary>

套件中心里显示已安装版本、最新在线版本与更新日志，可直接点「更新」；把包作为「套件来源」加进去后，套件中心会按版本比较提示更新。

```bash
# 起一个本地套件源（任意能访问 GitHub 的机器），再把地址加进 套件中心 → 设置 → 套件来源
python3 scripts/pkg-source.py --repo EIGHTfs/DeepSeekHarness-NAS --port 8899
# 填这个地址（单文件目录，所有架构混在一起、每条自带 arch 数组）：
#   http://<该机器IP>:8899/api/package
```

离线也可用本地目录当源（自己托管 spk 下载，并现算真实 md5）：

```bash
python3 scripts/pkg-source.py --from-spk-dir /volume1/release --base-url http://<该机器IP>:8899 --port 8899
# 目录里的包由本服务直接提供：/spk/<文件名>；图标由 /icon/<包名>-72.png 提供
```

![套件中心里从本地套件源安装后的效果](https://raw.githubusercontent.com/EIGHTfs/DeepSeekHarness-NAS/main/docs/images/package-source-in-center.jpg)

> 旧版本更新时套件中心可能误报「更新失败」或「卸载成功」（实际已更新成功）。该误报源于生命周期钩子把 `start.sh stop` 的输出冒泡给套件中心，已在打包脚本中修复。
>
> 若仍在旧包上看到这类提示，先看套件当前版本与进程状态，确认已在新版本运行即可，不要重复安装或卸载。版本检查：`/var/packages/DeepSeekHarness-NAS/INFO` 的 `version`，与 `apps/cli/package.json` 的 version。

</details>

<details>
<summary>Docker 版的环境变量</summary>

| 变量 | 作用 |
|---|---|
| `PUID` / `PGID` | 容器内运行用户，与宿主目录属主对齐（否则产出 root 文件） |
| `UMASK` | 新建文件权限掩码，组共享常用 `0002` |
| `PKG_VAR` | 数据根（容器里默认 `/data`）；`PKG_VERSION=current` 让数据目录不随镜像版本漂移 |
| `DSH_ADVERTISE_URL` | 你实际访问的外部地址（如 `http://<NAS-IP>:<容器反代端口>`），容器启动时用它打印认证链接 |
| `DSH_WORKSPACES_MANIFEST` | 挂载清单路径（默认 `/etc/dsh/workspaces.json`），把宿主目录接成 `/workspace/<名>` |

</details>

<details>
<summary>升级后数据自动继承 / 迁移脚本</summary>

数据按版本目录隔离是设计；新版本首次启动时会自动继承上一版 `.dsh`（含设置/凭据/插件/会话），无需手动操作。只在需要指定源版本、只迁配置或归档旧数据时用迁移脚本：

```bash
./scripts/migrate-dsh-home.sh list                                   # 列出可迁的旧版本目录（只读）
./scripts/migrate-dsh-home.sh migrate --from <旧版本> --dry-run       # 演练，不写盘
./scripts/migrate-dsh-home.sh migrate --from <旧版本> --confirm       # 真执行（配置 + 会话）
./scripts/migrate-dsh-home.sh migrate --from <旧版本> --config-only --confirm   # 只迁配置，不带会话
./scripts/migrate-dsh-home.sh prune --version <旧版本> --confirm      # 旧数据改名归档（可恢复）
```

</details>

## 常用操作（start.sh）

```bash
./start.sh start        # 启动（拉起 dsh → 反代 → 容器页 → 校验端口）
./start.sh stop         # 停止；卸载流程下输出「已卸载」
./start.sh restart      # 重启（未启动时相当于 start）
./start.sh status       # 查状态：0=运行中，3=未运行
./start.sh fix-deps     # 启动报缺包时的补齐兜底
./start.sh gen-portal --token   # 重新生成门户入口并写入当次 token
```

```bash
synopkg start DeepSeekHarness-NAS               # 群晖启停（stop/restart/status 同名）
appcenter-cli start DeepSeekHarness-NAS         # 飞牛启停（stop/status/check 同名）
```

## 数据目录与版本隔离

数据按版本隔离：`<平台应用数据目录>/<版本>/`（群晖为 `/volume1/@appdata/<包名>/<版本>/`），内含 `.dsh/`（即 `DSH_HOME`）、`ports`、日志与 PID。升级、回退、并存各用各的目录，互不覆盖；卸载默认保留，`--delete-data` 才删。目录明细见 [打包规范](docs/打包规范.md) 第 13 节。

<details>
<summary>构建与发布</summary>

```bash
./build/build-common.sh              # 全量约 15-20 分钟（不指定源码目录 → 按 --tag 或自探测）
SKIP_BUILD=1 ./build/build-common.sh   # 复用已有 target（秒级）
./build/build-common.sh --tag dsh-v<版本>   # 构建历史版本必须显式给 tag（多版本源码并存时否则会选错）
./build/spk/pack-spk.sh                  # → build/staging/DeepSeekHarness-NAS_x86_64-<版本>.spk
./build/fpk/pack-fpk.sh                  # → build/staging/DeepSeekHarness-NAS_x86-<版本>.fpk
./scripts/promote-release.sh             # 验证通过的产物提升到 release/
```

发版走 GitHub Actions：推 tag、手动 `workflow_dispatch`（有 `arch`、`dsh_tag` 入参）、或由看门狗自动对齐官方 tag。

</details>

<details>
<summary>脚本与环境变量索引</summary>

### 构建与打包

| 名称 | 作用 |
|---|---|
| `build/build-common.sh` | 公共预编译（install + build + 裁剪 → target）；参数 `[SRC] [SKIP_BUILD] [--tag <tag>] [--dry-run]`；`--tag` 对应环境变量 `DSH_TAG`，源码目录由其直接定位并校验版本一致 |
| `build/build-lib.sh` | 打包公共函数库（`gen_start_sh()`、`resolve_arch()`） |
| `build/prune-target.sh` | 白名单裁剪，三模式：`--before-install <SRC>` / `--node-modules <SRC>` / `<TARGET> [WHITELIST]` |
| `build/gen-prune-whitelist.sh` | 从 npm 锁文件生成 `lockfileDeps`；`[锁文件]` / `--dry-run` |
| `build/build-npm-app.sh` | FPK npm 链路应用体构建；`[VERSION]`，可空 = 取当前版本 |
| `build/build-test-fpk.sh` | 测试版 FPK 构建；无参数 |
| `build/fix-runtime-deps.sh` | 打包期运行时依赖补齐；`<TARGET> <BUILD_SRC> <NODE> [--max-rounds N]` |
| `build/tools/fix-node-links.py` | pnpm 三层链接补全与错链纠正；`<应用体或 target> [--quiet]` |
| `build/tools/prune_common.py` | 裁剪公共模块（依赖闭包计算）；由 `PRUNE_COMMON_DIR` 定位 |
| `scripts/learn-prune-whitelist.sh` | 白名单自动学习（`--scan <SRC>` / `--log <FILE>`），写入 `_autoLearned` |
| `scripts/fetch-dsh-latest.sh` | 拉官方源码到 `src/deepseek-ai/<tag>`；`[--token <ghp>]`，`--print-tag` 只出 tag |
| `scripts/fetch-release-mt.sh` | 下载本仓 Release 资产；`[--tag <tag>] [--only spk\|fpk] [--threads N]` |
| `scripts/promote-release.sh` | staging → release 提升；`D_REL=<dir>` 可覆盖输出目录 |
| `scripts/prune-release-assets.py` | 清理 Release 改名残留资产；`--tag <tag> --keep-from <dir> [--dry-run]` |
| `scripts/guards/check-release-assets.py` | 核对某 tag 的四资产是否齐套（缺件告警）；`--repo <owner/name> --tag <tag> [--token] [--strict] [--json]` |
| `scripts/guards/check-node-engines.py` | 校验随包 node 是否满足官方 engines.node；`--engines "<范围>" --node <路径>` 或 `--node-version <版本>` |
| `scripts/pkg-source.py` | 通用套件源：任意 GitHub 仓库的 Release → DSM 套件源（单文件、零耦合）。用 HTTP Range 只读包头解析 `INFO` 取元数据（不整包下载），产出单文件目录 `catalog.json`，对外路由 `/api/package`；`--from-spk-dir` 可离线自托管并现算 md5；`--repo <owner/repo> [--releases N] [--arches] [--arch-expand] [--check]` |
| `scripts/update-release-note.sh` | 单独刷新某个 Release 正文（不重新构建）；`--tag <tag> [--trigger <名>] [--dry-run]`，`--tag` 可空=最新 |
| `scripts/collect-failure-fixtures.py` | 采集历史 CI 失败日志做回归夹具；`[--limit N] [--out <dir>] [--dry-run]` |

### 运行与维护

| 名称 | 作用 |
|---|---|
| `scripts/dsh` / `scripts/pnpm` | dsh、pnpm 命令包装器（打进包 `bin/`） |
| `scripts/fix-login-shell.sh` | 登录 shell 悬空探测修复；`--check` / `--patch [文件]` / `--passwd` / `--shell PATH` / `--dry-run` |
| `scripts/set-dsh-cpu-quota.sh` | 设置 DSH CPU 配额；无参数 |
| `scripts/verify-dsh-cpu-quota.sh` | 验证 CPU 配额生效；无参数 |
| `scripts/clean-dsm-residue.sh` | DSM 卸载残留清理；`<套件名> [主机] [SSH用户]`，`--keep-data`（缺省）/ `--delete-data` |
| `scripts/clean-build-artifacts.sh` | 清理失败/中间构建；`--caches` / `--dry-run` / `--force` |
| `scripts/lib/common.sh` | 全仓唯一公共函数库（日志、安全删除、端口读取、`running_dsh` 等） |

### 守卫与测试

| 名称 | 检查内容 |
|---|---|
| `scripts/guards/check-readme-coverage.py` | 代码里的脚本名/开关名必须在 README 出现；`--list` 只列不失败 |
| `scripts/guards/check-workflow-yaml.py` | `.github/**` YAML 结构、步骤缩进、`needs` 引用悬空 |
| `scripts/guards/check-build-config.py` | `build/config/build-config.yaml` 的 `defaults`/`spk`/`fpk` 必须是映射；`--file <path>` / `--list` |
| `scripts/guards/check-build-naming.py` | 命名规范 + 全部 `.sh`/`.py` 语法与可执行位 |
| `scripts/guards/check-common-functions.py` | 公共函数不得在其它脚本重复定义 |
| `scripts/guards/check-destructive-ops.py` | 敏感路径 `rm -rf` 必须 `--one-file-system` |
| `scripts/guards/check-packaging-invariants.py` | 打包不变量（含生成函数自包含、按声明范围选版本、出货裁剪并入 `_autoLearned`）；`--verbose` 列出每条检查 |
| `scripts/guards/check-platform-boundary.py` | 平台边界守卫：公共构建内核不得出现平台专有词，适配器三钩子齐备；`--verbose` 逐项列出 |
| `scripts/guards/check-path-references.py` | 物料路径守卫：脚本引用的 `config/` `pkgsrc/` `tools/` 等必须真实存在（目录搬家后最容易漏的一类） |
| `scripts/guards/check-start-placeholders.py` | 占位符守卫：模板里的每个 `__X__` 必须能在它流经的注入点找到替换（按平台分组，路由表 `build/config/placeholder-routes.json`，加平台只加一组配置）；`--verbose` 逐项列出，`--group <name>` 只看一组 |
| `scripts/guards/check-native-entity.py` | 原生实体闸：白名单点名的「本架构必需原生包」必须在载荷里有实体（抓「只有悬空软链、没有 .node」这类装完起不来的坏包）；`<包> --arch x86_64\|arm64` |
| `build/docker/build-image.sh` | 容器镜像构建入口：`<target目录> [--arch x86_64\|arm64] [--push]`；内部补 start.sh、预检架构、冒烟（302+healthy）、推 GHCR |
| `scripts/guards/check-package-parity.py` | 两包结构比对（软链/悬空/manifest）；`<基准包> <候选包> [--verbose] [--baseline-self]` |
| `scripts/verify-pkg-arch.py` | 验包架构（spk/fpk 通用）：读 `bin/node` 的 ELF `e_machine` 并核 native 平台目录；`<包路径> [--arch x86_64\|arm64] [--keep]` |
| `scripts/migrate-dsh-home.sh` | 跨版本迁移实例数据（默认含会话）：`list` / `migrate --from <旧版本> --dry-run` / `--confirm` / `prune --version <旧版本> --confirm`；`--config-only` 只迁配置，`--target` 指定目标版本，`--package`/`--group` 指向其它套件；环境变量 `DSH_PACKAGE_NAME` / `DSH_PACKAGE_GROUP` 同义 |
| `scripts/guards/check-fpk-payload.py` | FPK 载荷（`app.tgz` 不含软链、权限）；`<包路径> [--expect-pkg <名>]` |
| `test/learner-dryrun.test.sh` | 白名单学习器 dry-run 回归；`bash test/learner-dryrun.test.sh` |
| `test/prune-release-assets.test.sh` | Release 资产清理回归；`bash test/prune-release-assets.test.sh` |
| `test/safe-rm-rf.test.sh` | 含挂载点目录绝不被删的回归；`bash test/safe-rm-rf.test.sh` |

### 环境变量

| 变量 | 默认 | 含义 |
|---|---|---|
| `PRUNE_BEFORE_INSTALL` / `PRUNE_BEFORE_BUILD` | `1` | install 前剥非白名单 devDeps / build 前裁 `.pnpm`；`0` 关闭 |
| `PRUNE_COMMON_DIR` | 脚本同级 | `prune_common.py` 所在目录 |
| `BUILD_STAGE` / `SKIP_BUILD` | `all` / `0` | 分阶段（`install`/`build`/`prune`/`all`）；`SKIP_BUILD=1` 复用已有 target |
| `NPM_MODE` / `DRY_RUN` | `0` / `0` | FPK 走 npm 链路（产物后缀 `-npm`）/ 只打印计划不执行 |
| `DSH_PROXY_PORT` / `DSH_VERSION` | `30800` / 空 | 反代端口覆盖（等价 `--proxy-port`）/ 指定拉取的官方源码版本 |
| `DSH_NODE_DIST` / `DSH_GIT_BIN` / `DSH_TSC_MEM` | 自探测 / 自探测 / 可用内存 75% | node 发行版目录 / git 可执行路径 / tsc 堆上限（MB） |
| `DSH_NPM_REGISTRY` / `DSH_TOKEN_FILE` / `DSH_GIT_PUSH_CONFIG` | 国内镜像 / 自动探测 / 工作区 `config.json` | 补包 registry / GitHub token 文件 / 取 githubToken 的配置路径 |
| `DSH_KEEP_DATA` / `DSH_UNINSTALLING` / `DSH_DEPS_RETRIED` | `1` / 空 / 空 | 远程卸载 `0`=连数据删 / 卸载语境（`stop` 输出「已卸载」）/ `fix-deps` 防递归标记 |
| `DSH_AUTO_INHERIT` / `DSH_AUTO_INHERIT_FROM` | `1` / 空 | 新版本首次启动自动继承上一版 `.dsh`（`0` 关掉）/ 指定继承的版本目录名 |
| `DSH_HOME` / `DSH_HOME_PARENT` / `DSH_PORT` | 套件数据目录 / 其父目录 / 运行时端口 | dsh 数据与 profile 根（wrapper 尊重已导出值）/ PID 与 `dsh-proxy.log` 落点 / 生成物端口运行时值 |
| `DSH_CLIENT_VERSION` / `DSH_CLIENT_COMMIT_HASH` / `DSH_CLIENT_TITLE` | 打包注入 | 名牌小字版本与标题 |
| `DSH_SLIM_SKIP_NATIVE` / `DSH_REPAIR_DRY_RUN` | `0` / `0` | 跳过 native 构建（留档脚本用）/ 守护只打印将停的 PID 不真停 |
| `DS_FETCH_TOKEN` / `DS_FETCH_GIT_URL` / `DSH_GIT_MIRROR_PREFIX` | 空 / 官方仓库 / 空（关） | 拉源码 token（等价 `--token`）/ git 远端覆盖 / GitHub 镜像前缀（如 `https://gh-proxy.com/`） |
| `NPM_REGISTRY_CANDIDATES` | 内置清单 | npm 源并发探测候选数组 |
| `ARCH` / `BUILD_ARCH` | `x86_64` | 目标架构覆盖（`x86_64` / `arm64`） |
| `APP_NAME` `D_SRC` `D_BUILD` `D_STAGING` `D_REL` `D_SCRIPTS` `D_ASSETS` | 读 config | 名称与工作区目录临时覆盖 |
| `vars.BUILD_SPK` / `vars.BUILD_FPK` / `vars.PRUNE_OLD_ASSETS`（Actions） | 空 | 前两者 `false` 跳过对应产物；后者 `false` 关闭残留清理 |

</details>

## 排查

见 `docs/故障排查指南.md`（症状 → 判据 → 处置）。

## 文档索引

- [使用指南](docs/使用指南.md) — 安装、访问、端口、配置、常用操作
- [构建与发布指南](docs/构建与发布指南.md) — 三脚本流程、CI、看门狗、架构参数
- [打包规范](docs/打包规范.md) — SPK/FPK 结构与打包不变量
- [群晖资源限制](docs/群晖资源限制.md) — DSM 下 taskset 绑核 / MemoryLimit / cgroup 归属
- [可行性-OpenWrt与iStoreOS](docs/可行性-OpenWrt与iStoreOS.md) — 换平台打包的实测事实与路线
- [故障排查指南](docs/故障排查指南.md) — 症状 → 判据 → 处置
- [Docker 版](docs/Docker.md) — 容器化运行、数据/工作区挂载、权限与限制

## 许可证

MIT License - Copyright (c) 2026 DeepSeek AI
