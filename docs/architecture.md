# 架构设计：STS2 Mac Launcher（纯自建双层 BridgeRuntime 架构）

## 1. 为什么转向纯自建双层 BridgeRuntime？

《杀戮尖塔2》基于 **Godot 4.5.1 (.NET 9 / C#) + Spine 4.2 + FMOD 2.03.06** 构建：
- **跨平台资产与托管逻辑**：Windows 版 `SlayTheSpire2.pck`（场景、贴图、Spine 骨骼、Shader、本地化文本）与 `sts2.dll`（.NET 9 IL 字节码）完全跨平台；
- **平台绑定层**：差异集中在 Apple Silicon 原生 Godot 宿主、CoreCLR/BCL、Spine/FMOD GDExtension 原生框架，以及 Sentry / Steamworks / Vortice DXGI 等 Windows 专属原生调用。

为了彻底消除对官方 macOS 版 `SlayTheSpire2.app` 的依赖，同时在公开发行时严格遵守第三方商业库许可证边界，启动器采用 **「MIT 核心内置 + 用户侧上游扩展自动下载」** 的双层 BridgeRuntime 架构：

```mermaid
flowchart TD
    MCore["内置 MIT 4 件套核心 (.app/Contents/Resources/bridge-runtime)"] --> Merge["BridgeRuntimeInspector 双层叠加校验"]
    UExt["用户端原生 URLSession 直连上游下载 Spine 4.2 & FMOD 2.03.06"] --> Merge
    W["用户自主导入的 Windows 游戏资产包 (.pck + sts2.dll + 纯托管依赖)"] --> S["RuntimeStager 隔离合成器"]
    Merge --> S
    Mod["启用 Mod 库 (mods-library)"] --> S
    S --> A["Staged SlayTheSpire2.app (ad-hoc 重签沙盒)"]
    A --> R["GameProcessRunner (DOTNET_STARTUP_HOOKS + 渲染驱动 + 可选 libsteam_api.dylib)"]
    R --> D["实时日志采集 + CrashDiagnostics 自动诊断"]
```

---

## 2. 双层 BridgeRuntime 目录布局与 6 大组件

`BridgeRuntimeInspector` 按组件逐一执行**用户层优先、内置层回退**的合并解析（使用纯 Swift Mach-O / Fat 头解析校验 `arm64` 架构，无需终端 `lipo` 或 Xcode CLT）：
- **内置层（只读，随 `scripts/bundle-mit-release.sh` 分发）**：`STS2MacLauncher.app/Contents/Resources/bridge-runtime/`，仅包含 4 个 100% MIT 开源组件；
- **用户层（可写）**：`~/Library/Application Support/STS2MacLauncher/bridge-runtime/`，由应用内 `BridgeExtensionDownloader`（或开发者脚本 `scripts/setup-bridge-runtime.sh`）下载写入 `gdextensions/spine/` 与 `gdextensions/fmod/`。

| # | 组件 | 相对路径 | 来源层 | 架构 | 许可证 |
| --- | --- | --- | --- | --- | --- |
| 1 | **Godot 4.5.1 Mono** | `godot-template/macos_template.app` + `GodotSharp.dll` | 内置 MIT 层 / 开发者脚本 | `arm64` | MIT License |
| 2 | **.NET 9 osx-arm64** | `dotnet-osx-arm64/`（`libhostfxr.dylib`、`libcoreclr.dylib`、`libclrjit.dylib`、BCL、`GodotSharp.dll`、`System.IO.Hashing.dll`） | 内置 MIT 层 / 开发者脚本 | `arm64` | MIT License |
| 3 | **Native Bridges** | `stubs/`（`libhostfxr_bridge.dylib`、`libsentry.macos.release.dylib`、`libSentry.dylib`、`libGodotFmod.stub.dylib`） | 内置 MIT 层（`bridge/native-stubs/*.c` 编译） | `arm64` | MIT License（本项目自研 C 源码） |
| 4 | **STS2MacBridge** | `bridge/STS2MacBridge.dll` | 内置 MIT 层（`bridge/STS2MacBridge/` 纯 MIT 编译，仅引用 NuGet `GodotSharp` + `Lib.Harmony`） | AnyCPU IL | MIT License（本项目自研 C# 源码） |
| 5 | **Spine 4.2** | `gdextensions/spine/libspine_godot.macos.template_release.framework` | 用户层（应用内 `BridgeExtensionDownloader` 直连官方 S3 下载） | `arm64` | Spine Runtimes License |
| 6 | **FMOD 2.03.06** | `gdextensions/fmod/`（`libGodotFmod.macos.template_release.framework`、`libfmod.dylib`、`libfmodstudio.dylib`；缺失时降级 `stubs/libGodotFmod.stub.dylib`） | 用户层（应用内 `BridgeExtensionDownloader` 直连 `utopia-rise/fmod-gdextension` 下载） | `arm64` | 封装层 MIT；FMOD Engine 为 Firelight 商业许可 |

---

## 3. 核心技术链路与关键边界

### 3.1 `RuntimeStager` 沙盒组装管线
每次启动前，`RuntimeStager` 在 `~/Library/Application Support/STS2MacLauncher/staged/` 临时目录内合成全新的 `SlayTheSpire2.app`，绝不修改原始 Windows 目录与 `bridge-runtime/`：
1. **宿主模板重构**：APFS 克隆 `macos_template.app`，将 Godot release 主程序重命名为 `SlayTheSpire2`（清理 debug 二进制），并生成标准 `Info.plist`（`CFBundleExecutable = SlayTheSpire2`、`CFBundleIdentifier = io.github.lengsukq.sts2-mac-bridge`、`NSHighResolutionCapable = true`）。
2. **游戏资产克隆与性能覆写**：APFS 克隆 Windows 主 `.pck` 至 `Contents/Resources/SlayTheSpire2.pck`，写入 `override.cfg`（关闭 `always_track_call_stacks` 并开启 `shader_cache` 与 `pipeline_cache`）。
3. **.NET 运行时组装、过滤与 PE 头修补**：
   - 先拷贝纯净的 `dotnet-osx-arm64/`（含 `GodotSharp.dll` 与 `System.IO.Hashing.dll`）至 `Contents/Resources/data_sts2_macos_arm64/`；
   - `ManagedAssemblyFilter` 仅覆写 `sts2.dll`（及 `.pdb`）与纯托管依赖（`0Harmony.dll`、`MonoMod.*`、`SmartFormat*`、`JetBrains.Annotations.dll`、`Steamworks.NET.dll`、`Sentry*.dll`、`Vortice.*.dll`、`SharpGen.*.dll` 等），**严禁覆盖**任何 `System.*`、`Microsoft.*`、`GodotSharp*`、`coreclr`、`hostfxr`、`clrjit` 或 Windows 原生库；
   - **Hostfxr 启动钩子垫片**：由于 Godot 嵌入式 CoreCLR 通过 `hostfxr_initialize_for_runtime_config` + `hostfxr_get_runtime_delegate` 直接调用托管入口而不触发标准的 `DOTNET_STARTUP_HOOKS`，`RuntimeStager` 将 `data_sts2_macos_arm64/libhostfxr.dylib` 保留为 `libhostfxr_real.dylib`，并将自研 `libhostfxr_bridge.dylib` 部署为 `libhostfxr.dylib`；
   - **PE 机器码自动修补 (`PEAssemblyArchPatcher`)**：Windows 版 `sts2.dll` 与 `Steamworks.NET.dll` 虽为 `ILONLY` 纯 IL 程序集，但 PE COFF `Machine` 字段为 `0x8664 (AMD64)`，在 macOS `arm64` CoreCLR 上会触发 `FileLoadException`。`RuntimeStager` 复制后会自动将所有满足 `PE32+ && ILONLY && Machine == 0x8664` 的托管 DLL 原子修补为 `0xAA64 (ARM64)`；
   - **跨平台元数据净化**：生成适配 `osx-arm64` 的 `sts2.runtimeconfig.json`，并从 Windows `sts2.deps.json` 中清洗剔除 `win-x64` 原生节点写出兼容版 `sts2.deps.json`；若 Windows 包根目录存在 `release_info.json`，同步复制到 `Contents/Resources/` 与 `Contents/MacOS/`。
4. **GDExtension 与 Native Bridges 部署**：
   - 依据真实 `.pck` 中 `.gdextension` 声明的精确 `res://` 路径与 `Contents/Frameworks/` 同步部署：
     * FMOD：`res://addons/fmod/libs/macos/libGodotFmod.macos.template_release.framework`、`libfmod.dylib`、`libfmodstudio.dylib`（`stub` 模式下回退部署 `libGodotFmod.stub.dylib`）；
     * Sentry：`res://addons/sentry/bin/macos/libsentry.macos.release.dylib` 与 `libSentry.dylib`；
     * Spine：`res://addons/spine/macos/libspine_godot.macos.template_release.framework`；
     * Steamworks：若用户在设置或 `bridge-runtime/steam/` 提供本机合法 macOS `libsteam_api.dylib`，同步映射 `libsteam_api.dylib` 与 `libsteam_api64.dylib` 以连接本地 Steam 客户端。
5. **去隔离与全包重签**：按需写入 `steam_appid.txt`（`2868840`）、同步启用 Mod（仅在 `Contents/Resources/sts2_launcher_staging.json` 记录顺序，避免非 manifest JSON 污染游戏 `mods/` 扫描）、写出 `sts2_launcher_staging.json` 清单，清除 `com.apple.quarantine`，逐一签名内嵌动态库/Framework 后对整个 `.app` 执行 `codesign --force --deep --sign -` 以避免 Apple Silicon AMFI `SIGKILL`。

### 3.2 `STS2MacBridge` 早期托管注入 (`libhostfxr_bridge` + `DOTNET_STARTUP_HOOKS`)
`STS2MacBridge` 为纯 MIT `.NET 9` 类库（零商业游戏 DLL 编译依赖），由 `GameProcessRunner` 通过 `DOTNET_STARTUP_HOOKS`、`STS2_BRIDGE_HUD`、`STS2_BRIDGE_STEAM_DYLIB`、`STS2_BRIDGE_STEAM_AUTH_FILE`、`STS2_BRIDGE_SKIP_STEAM_VERIFICATION`、`STS2_BRIDGE_MODS_DIR` 注入：
1. **`libhostfxr_bridge.dylib` 垫片触发**：Godot 调用 `hostfxr_get_runtime_delegate` 获取 CoreCLR 委托时，`hostfxr_bridge` 转发调用至 `libhostfxr_real.dylib` 并读取 `DOTNET_STARTUP_HOOKS`，一次性执行 `StartupHook, STS2MacBridge::InitializeUnmanaged`（`[UnmanagedCallersOnly(EntryPoint = "InitializeUnmanaged")]`），在 Godot 加载 `sts2.dll` 前完成托管钩子初始化。
2. **`StartupHook.Initialize()`**（位于全局命名空间，仅依赖 BCL 以确保在 `sts2.dll` / `0Harmony.dll` 加载前安全 JIT）：
   - 注册 `AssemblyLoadContext.Default.Resolving` 共享 Godot 主上下文中已加载的程序集；
   - 注册 `AssemblyLoadContext.Default.ResolvingUnmanagedDll` 并监听 `Steamworks.NET` 所属加载上下文的 `ResolvingUnmanagedDll`（避免与游戏自身 `SteamInitializer.Initialize` 的 `SetDllImportResolver` 冲突），将 `steam_api64` / `steam_api` 重映射至用户本机合法 macOS `libsteam_api.dylib`；
   - 监听 `AppDomain.CurrentDomain.AssemblyLoad`，在 `sts2` 程序集加载时立即应用 Harmony 补丁。
3. **`PlatformPatches`**（基于 `0Harmony` 宽容反射）：
   - 跳过 `SentryService.Initialize` 并将 `PrefsSave.UploadData` getter 返回 `false`；
   - 拦截 `OsDebugInfo.LogSystemInfo` 与 `OsDebugInfo.GetSystemInfoString`，防止在 macOS 上调用 Windows Vortice/DXGI 导致崩溃；
   - 当 `STS2_BRIDGE_MODS_DIR` 存在时，在原版 ModManager 发现阶段追加扫描 `Contents/Resources/mods` 和用户 Mod 目录，按 ID 去重后交给原版排序、许可与依赖校验；多层 Mod 资源不再放入 `Contents/MacOS`；
   - 默认、本地 Steamworks 与 SteamKit2 正式模式下不包含任何绕过平台所有权验证或 DRM 保护的补丁；唯一例外是测试模式：仅当启动器设置 `STS2_BRIDGE_SKIP_STEAM_VERIFICATION=1`（`SteamAuthMode.testSkipSteamVerification`）时，`TestSteamSkipBridge` 才注册并让 `NGame.InitializePlatform` 直接返回 `true`（玩家名返回测试昵称「测试玩家」），供本地测试已导入游戏副本的桥接与 Mod 加载。此时不部署 `libsteam_api.dylib` / SteamKit2 依赖，Steam 联机、成就与创意工坊不可用；该环境变量在其他模式下由启动器显式清除，不会从父进程继承泄漏。
4. **渲染驱动切换**：通过 `RenderingDriver`（自动 / Metal / Vulkan / OpenGL3）在非自动模式下向 Godot 传递 `--rendering-driver <value>`。

---

## 4. Mod 管理、存档安全隔离与崩溃诊断

### 启动与首次战斗性能诊断

设置中的「启动及首次战斗卡顿诊断」默认开启，可独立于 HUD 关闭。Bridge 在 Godot 主线程上采样前 300 秒的帧间隔，每 5 秒输出一条 `[STS2MacBridge][Perf]` 日志，包括平均及最大帧间隔、超过 25ms / 100ms 的次数、暂停、GC 各代回收次数变化，以及当前 Godot 版本暴露的管线编译计数变化。采样窗口也可能包含场景切换或失焦，不能单凭某次峰值认定攻击卡顿原因。对照冷启动首击、同一特效重复使用及重启后的首击日志再决定资源预热范围。

HUD 隐藏时暂停 CPU / 内存采样；紧凑模式只计算平均帧间隔，展开时才排序计算 1% Low。诊断不改变战斗状态、渲染质量或游戏资源。

### 首次战斗资源与特效预热

`BattleWarmup` 由同一生命周期钩子独立安装，通过 `STS2_BRIDGE_BATTLE_WARMUP=1` 开启（启动器设置默认开启）。启动 14 秒后、窗口聚焦且无按键、连续 24 个帧间隔不超过 22ms 时才启动一个新任务，75 秒后不再发起新任务。每次只发起一个异步加载请求，确认 Loaded 后才取回资源；复用原游戏已缓存资源，不替换原缓存对象。

- 先预热实际运行日志中出现的易伤、力量及其他常用战斗纹理；最多保留八张不超过 1024×1024 像素的纹理引用，减少场景间重新读取。
- 分帧扫描实际游戏的 `res://scenes/vfx/`（最多 12 个目录），按攻击、斩击、命中等文件名选取最多六个候选场景。只读取 PackedScene 的 SceneState，提取兼容的原生 Sprite2D / GPUParticles2D 材质；不实例化游戏场景。
- 64×64 不显示的独立 SubViewport 中提交最多八个渲染任务。粒子任务仅四个粒子，不触发游戏脚本、真实战斗、存档或音效；兼容渲染器跳过 GPU 粒子。该方案仅预热匹配的管线变体，不能保证覆盖所有战斗 Shader、Spine 或 FMOD 冷启动。
- 在 `[Warmup]` 日志查看实际候选、加载时间及渲染请求数，结合 `[Perf]` 的 `peakUtc`、管线编译增量、GC 计数，以及同时间段原始卡牌执行日志验证首击效果。资源存在性、渲染驱动及运行时兼容性均动态检查；异常时停止预热，不阻断正常游戏。

实机基线（v0.113.1，Metal Forward+，2026-12-10）：首次 Bash 动作从开始执行至完成约 5.125s，后续一次约 0.305s；同会话期间粒子 Shader 缓存目录新增或更新 20 个 Metal 缓存文件。动作耗时不等于帧时间，缓存文件修改时间也不能单独证明首次 Bash 的瓶颈。后续使用同一角色与攻击做预热开关 A/B 对照，保持分辨率、画质和存档一致，不清理用户现有缓存。

- **Mod 管理 (`ModRepository`)**：扫描 `mods-library/` 下的 `mod_manifest.json` / `*.dll` / `*.pck`，启动前执行缺失依赖、未启用前置依赖、循环依赖与缺失入口检查；同步 Mod 时仅清理带 `.sts2_launcher_managed` 标记的受管目录，保护用户手动文件。
- **存档隔离 (`SaveManager`)**：自动发现 `~/Library/Application Support/SlayTheSpire2/` 下 `steam/<AccountID>` 与 `default/<AccountID>` 的普通存档与 `modded/` 存档；支持在 `~/Library/Application Support/STS2MacLauncher/snapshots/` 创建不可变时间戳快照，任何互转或恢复覆盖前均强制先备份目标槽位。
- **崩溃自动诊断 (`CrashDiagnostics`)**：结合退出码与流式 stdout/stderr 日志识别签名失效 / `SIGKILL`、`DOTNET_STARTUP_HOOKS` 注入失败、`deps.json` / `hostpolicy` 解析错误、`Vortice` / `DXGI` 泄漏、`libspine_godot` / `libGodotFmod` 缺失、`libsteam_api` 初始化失败、程序集架构不兼容与 Mod 冲突并给出可操作恢复建议。
- **游戏内悬浮窗 (`InGameOverlayManager`)**：由 `OverlayBootstrap` 在 `NGame._Ready` Postfix 延迟挂载至 `SceneTree.Root` 顶层 `CanvasLayer (Layer=128, ProcessMode=Always)`，纯 `GodotSharp` 组合节点（零自定义 Godot 节点派生、零源生成器依赖），共享 Godot 主 `AssemblyLoadContext` 中已初始化的 `GodotSharp.dll`。每帧通过 `Stopwatch` 无 GC 采样帧时间、1% Low FPS、漏帧与重卡（`>=100ms`），每 `0.5s` 采样进程 CPU 与内存，每 `0.25s` 刷新 UI，支持自由拖动持久化位置、`F9`/`Shift+F9` 显隐与展开、重置统计、全屏切换以及两段防误触快速结束游戏/强退。
