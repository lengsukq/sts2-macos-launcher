# v0.113.1 性能与 Mod 兼容诊断

## 性能

最新 Mod 游戏日志记录了 22,468 帧、144 个超过 25ms 的帧间隔、16 个达到 100ms 的帧间隔，最长 1,196.93ms。切房、首次特效、启动及返回菜单均有卡顿；未安装 Mod 的早期日志也有明显长帧，不能只归因于 Mod。

原生 AssetCache 在 UnloadAssets / UnloadMissedCacheAssets 主动淘汰资源。BattleWarmup 原先只持有 Godot 引用，无法防止原生缓存淘汰。本次将固定十个高频资源接入原生缓存，只保留有效小纹理（非 atlas、至多 1024×1024 像素）及明确的恶魔形态场景；其他资源沿用原版淘汰。不会实例化原版场景或执行其脚本。预热只在 RunManager.IsInProgress 为 false、焦点及稳定帧条件满足时启动；正在进行的线程加载安全收尾。

原版 PreloadManager.LoadRoomAssets 的异步状态机有一次 GC.Collect()。仅在精确匹配 v0.113.1 DLL 指纹、启用战斗预热时，允许十秒内延后至多两次重复的显式全堆回收，并要求堆增长小于 64 MiB、已知 GC 内存负载低于高内存阈值的 75%。未知压力或签名不匹配时保留原逻辑。CLR 自动 GC、其他原版或 Mod 的显式 GC 不改变。关闭战斗预热即关闭该优化；开启帧诊断会记录 RoomGC forcedMs、实际 GC 暂停时间以及超过 20ms 的同步资源加载。日志有数量上限。

## Mod 兼容

启动加载前使用 PE 元数据检查 DLL 直接引用的 sts2 类型是否存在，并显示实际缺失类型、前置失败原因；不执行额外 DLL、不修改 Mod 文件，也不伪造不存在的游戏类型。此检查不能证明所有成员签名、Harmony 动态目标及资源均兼容。

本机 RitsuLib 0.5.20 直接引用 SingletonModel 与 GameModeExtension，二者不存在于当前原版程序集。RandomForeseer 因前置失败无法加载。官方对应包为 RitsuLib 0.6.18 的 0.113 compat 资产及 RandomForeseer v0.16.1（最低游戏版本 0.113.1，依赖 RitsuLib >=0.6.11）。已下载至 .build/mod-compat-0.113.1 并核对 GitHub 发布 SHA-256，静态检查根加载器、目标 runtime DLL、兼容 DLL 与预测 DLL 均无缺失游戏类型。未替换本机已安装 Mod；更新时使用导入预览确认。地图增强的初始化消息在原日志中后续自我恢复，缺失 Harmony 目标需要作者的兼容版本，启动器不篡改它。

## 验证

- `swift test` 与真实下载合集 opt-in 测试。
- `dotnet run --project bridge/tests/PerformancePolicySmoke/PerformancePolicySmoke.csproj -c Release` 验证实际 Harmony 异步 GC 调用点及节流边界，可传游戏 DLL、已知不兼容 RitsuLib DLL 和其他待测 DLL 做静态检测。
- `dotnet run --project bridge/tests/NativeCachePolicySmoke/NativeCachePolicySmoke.csproj -c Release` 使用合成接口与真实 Harmony 补丁验证缓存淘汰、无效对象、大小限制与冒险状态保护。
- 真实游戏内的卡顿改善程度、Rewind/SpeedX 等 Mod 的独立性能对比仍需用相同存档副本/同路线实测，不能用编译或静态检测代替。
