# Mod 合集导入

在「Mod 管理 → 导入 Mod」选择单个文件夹、合集文件夹或 ZIP，也可以一次多选。启动器先后台扫描并生成预览，不会在扫描时改动现有 Mod。确认后才复制到当前启动配置的 Mod 库。

## 自动识别

- 支持最多 20 层目录递归扫描。根据有效 Mod JSON 清单的 id 与同名 DLL / PCK 归组；兼容 mod_manifest.json、同名 JSON、中文及带版本号目录、纯 DLL 或纯 PCK Mod。
- 同一目录内有多个清单 ID 时，将同名资产拆分；不猜测无法归属的附属文件。独立 Mod 文件夹内保留附属资源，例如 RitsuLib 的 viewer。
- 过滤 .backup（包括 .wjdl.backup）、.bak、.old、~、隐藏文件、__MACOSX 及符号链接。
- 不执行或加载导入的 DLL，实际游戏兼容性仍需要启动测试。仅导入可信来源的 Mod。

## 预览及冲突

新 Mod 默认勾选。已安装的同版本、可更新、降级或无法比较的版本默认跳过；主动选择后还需确认替换。合集内不同目录出现重复 ID、目录冲突或清单声明的 DLL/PCK 缺失时禁止选中。更新保留原有启用状态，旧文件在批量导入与状态保存完成前保留以供失败回滚。

依赖按清单 ID 自动排列在使用者之前，同时检查 dependencies 中的 min_version；缺少、禁用、版本不足及循环依赖会提示。导入不会自动下载缺失前置库，也不会自行改变既有 Mod 的启用状态。导入成功不代表运行成功。

## 启用与关闭

参考 [手机版 Mod 启用/禁用协议](https://github.com/ModinMobileSTS/Sts2MobileLauncher/blob/main/doc/modding/mod-and-compat-notes.md) 和 ModsPage.java、ExtraSettingsRepository.java。每行开关只控制该 Mod；「批量管理」支持全选、启用选中、关闭选中和自动排序。关闭前置库时提示仍启用的依赖者，不静默改变其他开关。总开关关闭时传原版 --nomods 参数，暂停整个 ModManager，保留独立开关与库文件。

Mac 的 mods-config.json 仍是当前配置的启停权威来源；游戏启动时向 v0.113.1 原版 ModSettings.IsModDisabled 和 SortModList 投影启停及顺序，不改变原版加载同意状态。总开关打开时，受管理的关闭 ID 不加载本地或同 ID Workshop 副本；其他未受管理的 Mod 仍遵循原版设置。合成始终清理两个部署位置中的启动器标记副本，不删除手动安装的文件。游戏运行时不热卸载 DLL/PCK，修改从下一次启动生效。

Bridge 契约测试：`dotnet run --project bridge/tests/ModEnablePolicySmoke/ModEnablePolicySmoke.csproj -c Release`。使用合成 v0.113.1 接口与实际 Harmony 补丁验证启停、排序恢复、许可保护和首开空列表，不运行商业游戏。

## 多层 Mod 与 macOS 签名

RitsuLib 0.6.18 等框架包含 compat/版本号、shared、viewer 等完整资源树。包内部署路径统一为 Contents/Resources/mods；Contents/MacOS/mods 保留原版发现入口，不再存放受管 Mod 文件。Bridge 在原版加载前追加扫描资源目录及用户 Mod 目录，并去重。三种部署方式仍可独立选择。

原生 dylib 和 Framework 先签名，外层应用使用非递归签名，再执行 --verify --deep --strict 校验。主程序相对路径访问的 override.cfg、release_info.json、steam_appid.txt 使用指向 Resources 的相对链接。不会重新签名或修改 Mod DLL/PCK。

真实样本签名测试：`STS2_REAL_RITSU_SIGN_TEST=1 swift test --filter testBridgeRuntimeStagingEndToEnd`，读取 Downloads 中已校验的 RitsuLib 0.6.18 官方 0.113 兼容 ZIP，使用临时合成应用验证三种部署模式和全部 24 个资源文件一致性，不启动游戏或修改个人存档。

## Windows ZIP 与带本地服务的 Mod

兼容 Windows 工具生成的反斜杠路径 ZIP。导入器仅在私有临时 ZIP 副本中规范化目录分隔符，并在修改前检查中央目录、本地文件头、目录穿越、绝对路径、盘符、UNC、规范化重名、文件与父目录冲突、符号链接、条目重叠及展开体积。原始 ZIP 不修改；带歧义编码或 Unicode 路径扩展的反斜杠条目仍拒绝。

包含 server/start_server.sh、server/requirements.txt 和 Python 文件的 Mod 会显示本地服务标识。导入保留 Mod 目录中的附属脚本、词汇表等资源，但不会执行脚本、安装依赖、下载模型或自动管理后台服务。使用者应核对 Mod 来源及作者说明后再启用。

当清单 min_game_version 高于当前游戏版本时，新导入的 Mod 默认禁用；已有 Mod 替换保留原启停状态并显示版本警告或错误。没有游戏版本信息时不猜测兼容性。

真实 SpireAdvisor 测试：`STS2_REAL_SPIREADVISOR_TEST=1 swift test --filter realSpireAdvisor`，读取 Downloads 中的 SpireAdvisor-v1.8.0-STS2-v0.114.0.zip，验证识别一个 Mod、保留 60 个内部文件、原 ZIP 哈希不变，并在 v0.113.1 配置下默认禁用。发行包不含模型权重，实际推理与游戏运行兼容需另行测试。

ZIP 限制：单个压缩包不超过 1 GiB，所选 ZIP 累计展开不超过 2 GiB；最多 10,000 文件及 500 个 Mod，拒绝路径越界、符号链接、加密与 ZIP64 等不支持格式。暂不递归解压 ZIP 内的其他 ZIP，不支持 RAR/7z，也不自动推断没有有效清单的 Mod。

## 验证

常规测试覆盖递归识别、混合目录拆分、备份过滤、附属资源、依赖排序、依赖版本、更新/降级冲突、保持启用状态、重复 ID 和不安全 ZIP。

本地 opt-in 测试：`STS2_REAL_MOD_COLLECTION_TEST=1 swift test --filter ModCollectionImportTests`。从 Downloads/ModConfig (2).zip 读取真实合集，在一次性临时 Mod 库验证全部 10 个 Mod，过滤 9 个备份文件，RitsuLib 0.5.20 排在 RandomForeseer 前，二次导入全部识别为同版本并默认跳过。此测试不修改个人 Mod 库，也不运行游戏。
