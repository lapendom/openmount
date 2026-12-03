# OpenMount 本地项目交接

## 项目与交付基线

| 项目 | 当前值 |
| --- | --- |
| VS Code 项目根目录 | `/Users/lapen/Documents/Codex/2026-12-02/new-chat-2/OpenMount` |
| 上游 | [sulthonzh/openmount](https://github.com/sulthonzh/openmount)，导入基线为 v0.2.0 |
| 本地 Git | `main` 分支，交付时未配置远程仓库 |
| 已测试的代码提交 | `2533b09e606e0b8a807f4d52a97106a055518a27` |
| 已交付的应用 | 仓库根目录的 `OpenMount.app`，ZIP 位于上一级的 `outputs/OpenMount.zip` |
| 验证环境 | 2026-12-03，Apple Silicon arm64，macOS 27.2.1，Swift 工具链 6.4.2，rclone v1.76.0 |

Git 历史从 `a3d887a` 导入上游源码，`2a77abe` 纳入本机 SwiftUI 编译兼容、挂载等待和手动刷新改动，`2533b09` 完成五项功能和回归测试。当前 ZIP 对应 `2533b09`，后续文档提交可以在它之后。

`OpenMount.zip` 的 SHA-256 为 `3d0fcc49422dc2faa28453a612ad0f2b33b333e3af5302dc6b4a53e7ee0a8c2d`。应用为本机编译的 arm64 版本，使用临时签名（ad-hoc）。已检查应用签名和 ZIP 完整性。

## 修改内容与源码入口

| 功能 | 已实现行为 | 主要源码 |
| --- | --- | --- |
| 上传队列与安全卸载 | 盘符行显示等待、上传及缓存错误计数。队列窗口列出文件与重试状态，有对应日志时显示失败原因。安全卸载会等待写回队列和补传任务，再检查本地待写回元数据，最后请求 macOS 正常卸载。等待可取消。 | `MountManager.swift`、`RcloneService.swift`、`DriveToolsView.swift` |
| 编辑现有连接 | 可以修改引擎、缓存策略、缓存时间与容量、写回延迟、只读和自动挂载等参数。在线修改走安全卸载、保存、重新挂载流程，保留连接 UUID 和收藏。 | `DriveToolsView.swift`、`MountManager.swift`、`ConfigStore.swift` |
| 收藏与单目录刷新 | 盘符右键提供 `Refresh Folder…` 和 `Favorite Folders`。通过 rclone `vfs/refresh` 重新读取所选目录，再打开访达。NFS 下同时刷新上级目录的元数据，便于 macOS 更新显示。普通浏览沿用该盘的目录缓存时间。 | `MenuBarView.swift`、`MountManager.swift`、`MountConfig.swift` |
| 挂载进度与日志 | 显示连接、恢复写回队列、等待 macOS 挂载等阶段，失败时显示摘要，支持复制和导出日志。将 OpenMount 等待挂载的上限从 30 秒提高到 180 秒。 | `MountManager.swift`、`RcloneService.swift`、`Components.swift` |
| 批量上传核对与补传 | 对比本地原件目录和服务器目录的相对路径及字节数，标出缺失、大小差异或远端重名。补传只处理缺失文件，跳过服务器上已有的文件，完成后重新核对。 | `DriveToolsView.swift`、`RcloneService.swift`、`MountManager.swift` |

SXFEL 曾在上传中断后无法重新挂载。rclone 恢复约 2,500 项待写回队列，约 40 秒后才启动 NFS，超过旧版的 30 秒等待上限。180 秒是应用启动挂载的等待上限，和目录刷新及上传延迟独立。本机 Swift 工具链缺少 `SwiftUIMacros`，项目通过 `Components.swift` 中的 `ViewState` 显式使用 SwiftUI 状态属性包装器。

## 构建、运行与复测

从项目根目录运行以下命令。输出放在 `build/local`，便于与已运行的应用分开。

```bash
cd '/Users/lapen/Documents/Codex/2026-12-02/new-chat-2/OpenMount'
git status --short --branch
git log -4 --oneline

mkdir -p build/local build/module-cache
export CLANG_MODULE_CACHE_PATH="$PWD/build/module-cache"
make test
make app BUNDLE="$PWD/build/local/OpenMount.app"
codesign --verify --strict --verbose=2 build/local/OpenMount.app
```

- 本机优先用 `make app` 和 `make test`。这条路径直接调用 `swiftc`，无需依赖 SwiftPM 构建。
- 完成检查后，用访达打开已构建的 `OpenMount.app`。如要切换当前 SXFEL，先确认写回和补传已结束，正常推出盘符并退出旧版，再启动新版、挂载原连接。仓库原有的 `make install` 会先移除用户应用目录里同名的 App，日常开发使用独立构建路径更便于回退。
- 命令行集成测试使用 `./scripts/e2e.sh --core-only`。可用 `OPENMOUNT_TEST_RCLONE` 指定命令行测试所用的 rclone 二进制。若受限终端无法建立 macOS NFS 卷，用 `./scripts/e2e.sh --gui` 构建并从访达打开 `build/e2e/OpenMountIntegrationTests.app`。等待结果显示后，核对 `build/e2e/native-e2e.log` 最后是否有 `OPENMOUNT_E2E_EXIT=0`。同一日志路径会被下一次桌面测试覆盖，运行前可先保留历史结果。
- 新增 Swift 源文件时，同时检查 `scripts/build.sh`、`scripts/test.sh`、`scripts/e2e.sh` 的直接编译清单。`Package.swift` 是另一构建入口。

## 已完成的验证

| 检查 | 结果与范围 | 本地证据 |
| --- | --- | --- |
| Swift 单元测试 | 6 组、88 项通过。覆盖配置、参数、挂载阶段识别、队列状态、目录刷新结果和批量差异逻辑。 | `build/tests.log` |
| macOS NFS 集成测试 | 桌面测试程序使用真实 rclone 和临时本地后端，73 项通过。覆盖真实写回、取消等待、安全卸载、改参数后重新挂载、只读拒写、单目录刷新、收藏持久化、补传、接管已有挂载及加密挂载回归。 | `build/e2e/native-e2e.log` |
| 批量补传边界 | 验证带空格、Unicode、换行与前导井号的文件名，以及核对后已出现的文件和大小冲突文件保留原样。 | 同一集成测试日志 |
| 包检查 | 构建成功，`codesign --verify --strict` 通过，`unzip -tq` 通过。 | `build/application.log`、交付 ZIP |

单目录刷新在一次隔离 NFS 测试中约 4 秒后在挂载点可见，macOS 的 NFS 属性缓存可能引入短暂延迟。批量核对测的是路径与大小，同大小文件的内容完整性需要额外的哈希或字节核对。本次五项功能的验证未使用生产 SXFEL 实验文件，桌面集成测试也未涵盖各云端提供方的真实账号或 FUSE-T。完整脚本最后的旧机制检查未计入这 73 项。

## 数据与维护注意事项

- 用户状态在 `~/Library/Application Support/OpenMount/`。其中 `config.json` 保存连接、设置及收藏，`rclone.conf` 保存远端及凭据，`cache/<drive UUID>/` 可能还有未写回文件，`logs/` 存放运行日志及用于接管挂载的本地 RC 会话文件。
- Git 项目管理源码、测试和文档，交付 ZIP 只包含应用包。排障时如需取日志，先检查远端地址、文件名和会话凭据，再决定哪些内容可以共享。保持测试目录与生产目录隔离。
- 上传中断时，先查 macOS 挂载表、rclone 进程、队列、日志及待写回缓存。恢复时保留原连接 UUID、远端和缓存。缓存仍有待写回数据时，先保留这些数据并查明状态，再考虑清缓存、删除连接或强制卸载。
- 旧版留下的挂载有时没有可供新版使用的 RC 会话。队列窗口或手动刷新提示不可用时，先安全推出并从新版重新挂载，再检查功能。
- 后续同步上游时，先检查 `git status` 和当前提交，从上游取得更新后在独立分支比较。重点检查 SwiftUI 兼容、180 秒挂载等待、缓存布局和连接 UUID。合并和发布前重新构建并跑回归测试。

给本地 AI 的起始任务可以这样写。

> 在 OpenMount 项目根目录工作，先读 `docs/OpenMount-Handoff.md` 和 Git 历史。根据当前任务修改源码或构建新版本，先用隔离测试卷复测，再报告提交、构建路径、通过的检查及未覆盖的范围。现用 SXFEL 连接和写回缓存按上面的维护流程处理。
