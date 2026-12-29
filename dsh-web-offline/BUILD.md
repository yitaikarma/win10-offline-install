# 构建运行手册（dsh-web 离线包）

> 面向**构建机**（有网）。目标机侧请读 `UPGRADE-BRIEF.md` 与 `docs/OFFLINE-CAPABILITIES.md`。
> 数值标注：**实测** = 构建侧（macOS + Node 26.7.0 + npm 11.19.0，以 `--os=win32 --cpu=x64` 交叉解析）验证过；
> **未实机** = 尚未在 Windows x64 实机上跑过，属推断。

## 0. 一分钟版

| 我要什么 | 在哪台机器 | 命令 |
| --- | --- | --- |
| **app 包**（推荐：整树 + cache + tarball，也是升级失败的救援包） | **联网 Windows x64** | `powershell -ExecutionPolicy Bypass -File .\Make-DshWebOfflineBundle.ps1` |
| **npmcache 包**（只有 cache + tarball，体积小；依赖脚本留给目标机跑） | 任意平台（Windows / macOS / Linux） | `powershell -ExecutionPolicy Bypass -File .\Make-DshWebOfflineBundle.ps1 -Mode npmcache`<br>（macOS/Linux 把 `powershell` 换成 `pwsh`，路径分隔符用 `/`） |

**两条命令都不需要别的参数**：

- 版本省略 = 取 npm `latest`（当前 `0.2.0-rc.2`；`alpha` 渠道领先，见 §7）；要固定版本才加 `-DshVersion`。
- 输出省略 = 落在**本包目录**下的 `dsh-web-offline-bundle\`（跟着脚本走，与当前目录无关），已在 `.gitignore` 中。
- 出包前必做：`Test-DshWebOfflineScripts.ps1` **全绿**（只读，不装任何东西）；出包后按 §4 核对，或直接跑一条
  `Verify-DshWebBundle.ps1`。两条命令都**不需要参数**。

## 1. 前置条件

| 项 | 要求 | 说明 |
| --- | --- | --- |
| 目标平台 | **win32-x64**（脚本钉死 `$TargetPlatform`） | 目标机是气隙 Win10 x64 |
| 构建机（app 模式） | **Windows x64** | 原生依赖架构绑定；非 Windows 或 ARM 会被拒绝 |
| 构建机（npmcache 模式） | 任意平台 | 用 `--os win32 --cpu x64 --force --ignore-scripts` 交叉预热 |
| Node（构建机） | **>= 22.19.0**（依赖树 `engines.node`）；登记的已知良好窗口 `>=24.16 <25` 或 `>=26.1`，实测 `26.7.0` | **最好与目标机同版本**：预编译二进制按「平台+ABI」选择；脚本会在构建时打印这条提醒，并把版本写进 manifest 的 `nodeVersionUsed`，安装时若与目标机不同会再提醒一次 |
| npm | 随 Node 即可；11.x / 12.x 都支持 | 11.x 会执行全部脚本、**不打印**未放行清单；12.x 默认拒绝并打印 blocked 清单。脚本按该清单**自动补跑一次全量 `--allow-scripts`**（构建侧与目标机两侧都做了），两边都不会漏装原生依赖 |
| PowerShell | Windows：**5.1**；macOS/Linux：`pwsh` 7 | 脚本只用 PS 5.1 语法面，两边都能跑 |
| 网络 | `registry.npmjs.org`（必需）；`nodejs.org`（仅 `-IncludeNode`） | 全程只读上游，不写任何 registry |
| 磁盘 | **≥2 GB 空闲**（npmcache 整包实测 **~274 MB**；app 树 ~534 MB + cache + docs） |
| 输出目录 | 默认 = 本包目录下的 `dsh-web-offline-bundle\`（已 git 忽略），无需指定 | 只有想放别处才加 `-OutDir`：**用短路径**（如 `D:\dsh-bundle`）。npm 11 的嵌套 `node_modules` 路径很深，长路径会踩 MAX_PATH；脚本会拒绝盘根 |

## 2. 步骤 A：Windows x64 出 **app 包**（首选）

```powershell
cd <仓库>\dsh-web-offline

# (1) 可选：核对上游契约（换版本时做一次，见 §7）
npm view @deepseek-ai/dsh dist-tags engines bin @deepseek-ai/dsh --json

# (2) 交付前预检（只读；必须全绿）
powershell -ExecutionPolicy Bypass -File .\Test-DshWebOfflineScripts.ps1

# (3) 构建（无参数：版本取 npm latest，输出到本包目录下的 dsh-web-offline-bundle\）
powershell -ExecutionPolicy Bypass -File .\Make-DshWebOfflineBundle.ps1

# (4) 一条命令核对整包（manifest/哈希/树/原生包/docs/冒烟）
powershell -ExecutionPolicy Bypass -File .\Verify-DshWebBundle.ps1
```

构建过程依次做：解析版本 → 建 staging → `npm install -g @deepseek-ai/dsh@<版本>`（**app 模式在构建机上跑完依赖安装脚本**）→ 探测启动器 → `npm pack` 出 tarball → 拷文档 → **递归平台包扫描** → 写 manifest → 规范化文本行尾 → 残留检查。
**exit 0 + 末尾打印 "Bundle ready" 才算成功。**

## 3. 步骤 B：任意平台出 **npmcache 包**

```powershell
# Windows（PowerShell 5.1）
powershell -ExecutionPolicy Bypass -File .\Make-DshWebOfflineBundle.ps1 -Mode npmcache

# macOS / Linux（pwsh 7）
pwsh -File ./Make-DshWebOfflineBundle.ps1 -Mode npmcache
```

与 app 模式的差别：

- 依赖**只下载不执行**（`--ignore-scripts`）：安装脚本会在**构建机平台**上跑，而交叉预热时预编译二进制不匹配，
  koffi 会回退 cmake 源码构建并失败（实测：`fatal error: 'algorithm' file not found`）。脚本留给**目标机**执行。
- **不创建 `app\`**（否则安装侧的模式推断会误判）；临时 `_cachewarm\` 在平台扫描后自动删除。
- 目标机的 `npm install` 由安装脚本显式带 `--os win32 --cpu x64`，与预热时的平台完全一致。

> **npmcache 包能证明什么、不能证明什么**：能证明 cache 完整、能离线解析出全套 win32-x64 树（用
> `.\Verify-DshWebBundle.ps1 -OfflineInstallCheck` 在本机真装一遍验证）；**不能**证明原生模块在目标机 Node 上
> 可加载——那只有目标机跑到才知道。想彻底消除这一层风险就用 app 包。

## 4. 产物核对清单（交付前逐项确认）

| # | 检查 | 期望（`0.2.0-rc.2` 实测值） |
| --- | --- | --- |
| 1 | `bundle-manifest.json` 存在且 `schemaVersion: 1` | 安装/升级脚本会拒绝更新的 schema |
| 2 | `mode` | `app` 或 `npmcache`，与你要的形态一致 |
| 3 | `targetPlatform` | `win32-x64` |
| 4 | `dshVersion` | 你指定的版本（不是 `latest`） |
| 5 | `nodeFloor` / `nodeKnownGood` / `nodeVersionUsed` | `22.19.0` / `>=24.16 <25 or >=26.1` / 构建机 Node（实测 `v26.7.0`） |
| 6 | `nativePackages` | **非空**，且每项都匹配 `*-win32-x64*` / `*-windows-x64*`；0.2.0-rc.2 实测 **6** 个：`@koromix/koffi-win32-x64`、`@img/sharp-win32-x64`、`@vscode/ripgrep-win32-x64`、`sherpa-onnx-win-x64`（**不是** `-win32-x64`）、`@deepseek-ai/libreoffice-kit-win32-x64`、`node-addon-require-builtin-win32-x64-msvc`。这是**清单**不是代码：上游改名/新增由扫描自动覆盖 |
| 7 | `packagedTarball` / `tarballSha256` | 文件名是 `deepseek-ai-dsh-<版本>.tgz`；`Get-FileHash -Algorithm SHA256` 核对一致 |
| 8 | `appFileCount` / `appBytes`（仅 app 模式） | 与磁盘实际一致（目标机复制后也会比对）。**未实机**：交叉解析出的 win32 树是 **26,582 文件 / 534 MB**，可作量级参考，不能当 Windows 实机基线 |
| 9 | `cacheFileCount` / `cacheBytes` | npmcache 实测 **~2.2–2.3k 文件 / ~245–255 MB**（磁盘 ~267 MB，`docs` 另计；数值随 npm 缓存里的 metadata 条目小幅浮动）；`Verify` 会与磁盘实际比对，能抓出被截断的 cache |
| 10 | `docs\` | 有 `OFFLINE-CAPABILITIES.md` + `LLM-ENDPOINT.md` + `WEB-SURFACE.md`；`docs\packages\` 实测 **565** 页官方包 README（共 568 个 md） |
| 11 | 自包含 | 包根有 `install.cmd` / `Install-DshWebOffline.ps1` / `upgrade.cmd` / `Upgrade-DshWebOffline.ps1` / `Verify-DshWebBundle.ps1` / `UPGRADE.md` / `UPGRADE-BRIEF.md` |
| 12 | 没有中间产物 | 没有 `_cachewarm\`；`_download\`（仅 `-IncludeNode` 时存在）与 `.app-complete`（app 模式续跑标记）**不要拷到目标机** |
| 13 | 整包体积 | npmcache 实测 **~274 MB**（cache 267 + docs 6.6 + tarball 0.024 + 脚本 0.2） |
| 14 | **冒烟测试** | 见 §4.1 —— 交付前唯一能证明"整树真的能跑"的检查 |

### 4.1 构建机冒烟测试与基线

`Verify-DshWebBundle.ps1` 会把第 13/14 项变成一条命令（构建机与目标机同一条）：

```powershell
powershell -ExecutionPolicy Bypass -File .\Verify-DshWebBundle.ps1
```

它在 **app 模式 + win32-x64 构建机**上会额外做：

1. `app\dsh.cmd --version` 报出 manifest 里的版本；
2. `dsh --profile web --dump-config` 能把 `dsh-base` + `dsh-web-app` 组合出来（**离线**，不联网、不装 pnpm）；
   检查器把 `DSH_HOME` 指向临时目录，所以不会在构建机留下 `.dsh`；
3. `require('koffi')` 能加载（原生模块 ABI/PE 是否可用）；
4. `*.node` / `*.dll` 计数 > 0（安装脚本真的跑过）。

任何一条抛 `Cannot find module` / `was compiled against a different Node.js version` /
`is not a valid Win32 application` 都**不要交付**。`-SkipSmoke` 可跳过（它会启动包内 CLI）。

**2026-10-16 构建侧实测基线（npmcache 模式，macOS 交叉解析 win32-x64；Node 26.7.0 / npm 11.19.0）**：

```
npm view      : latest -> 0.2.0-rc.2
cache warmed  : no install scripts run (--ignore-scripts); ~2.26k files / ~246 MB (manifest)
platform check: 6 win32-x64 package(s), no foreign platform packages
manifest      : schemaVersion 1 / dshVersion 0.2.0-rc.2 / nodeFloor 22.19.0 / nodeVersionUsed v26.7.0
docs          : 568 markdown pages (565 under docs\packages)
bundle        : ~274 MB on disk; tgz SHA256 verified
Verify        : Bundle verified: safe to copy to USB
Verify -OfflineInstallCheck: offline install from this cache resolved all 6 recorded native
                             package(s), no foreign platform packages (20 s)
```

**npm 12 的默认拒绝行为（实测 `npm@12.2.0`）**：同一条安装命令会打印

```
npm warn install-scripts 4 packages had install scripts blocked because they are not covered by allowScripts:
npm warn install-scripts   @deepseek-ai/dsh-subprocess-local@0.2.0-rc.2 (postinstall: ...)
npm warn install-scripts   koffi@3.1.1 (install: ...)
npm warn install-scripts   node-pty@1.2.0-beta.15 (install: ..., postinstall: ...)
npm warn install-scripts   @google/genai@2.21.0 (preinstall: echo 'preinstall: no-op')
npm warn install-scripts Run `npm install -g --allow-scripts=...` to allow these scripts once, ...
```

安装脚本的解析器对这段真实输出提取出的正是这 4 个包（含 manifest 种子里**没有**的 `@google/genai`），
据其补跑一次全量 `--allow-scripts` 后 blocked 计数为 **0**。`npm 11.19` **不打印**这段清单（11.x 执行全部脚本）。

**Windows x64 / app 模式尚未实机跑过**——第一次在构建机上做完 app 包后，请把上面这块换成实测值（app 树文件数/字节数、`koffi ok`、原生二进制计数），并同步更新本节的数字。

## 5. 拷贝到 U 盘并交付

1. **拷整个 bundle 目录**（不要只拷 `app\` 或 `npm-cache\`）：脚本、文档、manifest 都要在。
2. 拷到 U 盘上的一个文件夹，例如 `E:\dsh-web-offline-bundle\`。
3. **不要拷**构建侧文件：`_cachewarm\`（预热树，正常已删）、`_download\`（Node zip 中间产物）、
   `.app-complete`（app 模式续跑标记）。
4. 目标机插入 U 盘后：

   ```powershell
   cd E:\dsh-web-offline-bundle
   Get-ChildItem -Recurse | Unblock-File      # 解除 MOTW，否则脚本可能拒绝执行
   powershell -ExecutionPolicy Bypass -File .\Verify-DshWebBundle.ps1   # 证明拷贝没坏
   ```

5. 首次安装双击 `install.cmd`；升级双击 `upgrade.cmd`（先 `Upgrade-DshWebOffline.ps1 -DryRun` 看计划，零副作用）。
6. **不要**把 tarball 放在含**逗号**的文件名或父目录下（npm 12 限制）。

## 6. 构建侧常见失败与处置

| 症状 | 原因 | 处置 |
| --- | --- | --- |
| `Mode app must be built on Windows x64` | 在非 Windows/ARM 上跑 app 模式 | 换 Windows x64，或改用 `-Mode npmcache` |
| `Refusing to use a drive root as -OutDir` | `-OutDir` 指到盘根 | 换子目录，如 `D:\dsh-bundle` |
| `... already exists ... and is not a previous bundle` | 输出目录里有别的东西 | 换目录，或确认可删后加 `-Force` |
| `The staged tree resolved packages for the wrong platform` | 解析出了非 win32 的包 | 用 Windows x64 出 app 包；npmcache 用 `--os/--cpu` 钉平台（脚本已带） |
| `No win32-x64 platform package was found under ...` | 交叉预热没拉到可选依赖，或 prefix 布局异常 | **不要交付**；检查网络/缓存后重跑；仍失败就用 Windows x64 出 app 包 |
| npm 12 报 `N packages had install scripts blocked` | 目标机 npm 12 默认拒绝安装脚本，而 manifest 的种子清单可能没有新上游依赖（实测缺 `@google/genai`） | 安装脚本会**自动**按 npm 打印的清单补跑一次全量放行；补跑后仍报 blocked 才会中止并列出包名 |
| `npm install failed with exit code N ... after all retries` | 网络抖动/代理/registry 不可达 | 脚本已自动重试 5 次（退避 5/10/15/20s，cache 断点续传）；仍失败看 npm 原始输出（`DEPTH_ZERO_SELF_SIGNED_CERT` = TLS 中间人，换网络或给 npm 配 CA） |
| `EPERM` 且路径是 `~/.npm` | 构建机 npm 默认 cache 被 root 占过（陷阱 19） | 设 `$env:npm_config_cache = 'D:\npmcache-tmp'` 后重跑；**不要** `sudo chown` 用户目录 |
| `Could not resolve @deepseek-ai/dsh@latest from npm (npm exit 1)` | 同上：解析 `latest` 走的是 npm **默认** cache（此时包内 cache 还不存在） | 同上处置；或 `-DshVersion <版本>` 固定版本（脚本对 `npm view` 输出做了形状校验，不会把报错文本当版本） |
| `Split-Path : 无法将参数绑定到参数"Path"，因为该参数为空字符串` | 某些 Windows PowerShell 宿主里 `$PSScriptRoot` 会绑成**空串**（陷阱 23） | 已修（五个脚本统一在**正文**里三级兜底解析 `$scriptDir`）。若你的副本仍报：重新拷贝这五个脚本 |
| `Cannot bind argument to parameter 'Path' because it is null`（构建侧） | 脚本在 Unix 上直接用了 `$env:USERPROFILE`/`$env:APPDATA`（陷阱 22） | 已修（统一 `$residueHome`/`$residueAppData`）；预检有负向断言 |
| `App tree file count mismatch` / 字节数不符 | 上次中断留下半棵树 | 重跑（可续跑）；仍失败加 `-Force` 清空重建 |
| `dsh --version` 在构建机报错 / `require('koffi')` 失败 | 安装脚本没跑完，或 Node 版本/ABI 不符 | 见 §4.1；确认 app 模式在 Windows x64 上构建、构建机与目标机 Node 同版本 |
| 预检报契约漂移（如 `platform-name pattern declared in ...`） | 有人改了常量却没同步其它脚本 | 按错误信息把 `Make`/`Install`/`Upgrade`/`Verify` 的同一常量改一致；`Test` 里的断言就是这条契约 |

## 7. 换版本时的核对清单（发新版只重打包，不改脚本）

上游发新版**不需要改脚本**：版本号、artifact、原生包清单都是读出来的；只有"跨版本稳定"的契约被钉死，并由预检断言守住。每次换版本用真实包核一遍：

```powershell
npm view @deepseek-ai/dsh dist-tags engines bin @deepseek-ai/dsh --json
```

| 契约 | 期望（0.2.0-rc.2） | 变了怎么办 |
| --- | --- | --- |
| `dist-tags` | `latest` = `0.2.0-rc.2`，`next` 同；`alpha` 领先（`0.2.1-alpha.2`） | 无需改代码；`-Channel` 可切渠道 |
| `engines.node` | 依赖树最大下限 `>=22.19.0`（`@deepseek-ai/libreoffice-kit`、`@earendil-works/pi-ai`） | 改 Make/Install 的 `$NodeFloor` **和**预检里的断言，并同步 `nodeKnownGood` 文案 |
| `bin` | `dsh` → `lib/bin.js` | 改 Make 的启动器探测（`$launcher` 条件）与 Install 的启动器查找 |
| CLI 参数 | `web` 接受 `--host` / `--port` / `--no-open` / `--trusted-host`；`--profile <name>`、`--dump-config`、`--from-default-profile` | 缺哪个就改 Install/Upgrade 与 `docs/WEB-SURFACE.md` |
| Web 面认证 | `GET /` 无 cookie 返回 **401**，启动时打印 `?token=...` 的 activation URL，且**每次启动重铸** | 若改成别的机制，`Install` 的冒烟测试与 `docs/WEB-SURFACE.md` 都要改（**绝不能**拿 `GET /` 是否 200 当健康判据） |
| profile 布局 | 首启自动初始化 `profiles\web`（`dsh-base` + `dsh-web-app` 直接从安装树解析，**不需要 pnpm**） | 若变成"首启要装依赖"，npmcache 模式将不可行，必须改走 app 模式 |
| 平台包命名 | 见 §4 第 6 项（含 `sherpa-onnx-win-x64` 这种不规则写法） | 无需改代码：扫描按正则，不按名单 |
| `docs\packages` 来源 | 各 `@deepseek-ai/*` 包自带 `README.md`/`README.zh.md` | 若不再随包发布，`docs` 收集要换来源 |

## 8. 交付前最后一遍

1. `Test-DshWebOfflineScripts.ps1` → `All checks passed.`
2. `Verify-DshWebBundle.ps1` → `Bundle verified: ...`（npmcache 包再跑一次 `-OfflineInstallCheck`）。
3. §4 核对清单全过（尤其第 6、7、9、11、12 项）。
4. 拷贝到 U 盘后，**在目标机上、安装之前**再跑一次随包交付的 `Verify-DshWebBundle.ps1`：它证明"拷贝没坏"。
5. 记下本次交付的版本与 tarball 哈希，连同 U 盘一起交接。
