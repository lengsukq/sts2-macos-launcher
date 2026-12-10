# 版本管理与 macOS 兼容包（第一阶段）

## 使用方法

打开「版本管理与运行时」，先导入合法持有的游戏目录或 ZIP，再设为当前游戏包。默认共享配置保持原有行为；点击「新建配置」可选择是否隔离数据。配置绑定游戏包 ID 和原始 DLL SHA-256，切换时保存当前图形、预热、Mod 开关、日志等运行选项；Steam 账号、授权模式、Bridge Runtime 与游戏包仓库全局共享。

独立配置从空白目录开始，不自动复制或迁移现有存档。配置移除只删除配置记录，不删除游戏、存档、Mod 或快照；删除游戏包引用前须先解除相关启动配置。运行、合成、导入、下载或认证期间不允许切换。独立配置禁止任意自定义启动参数，避免覆盖 Godot 数据目录。

| 内容 | 默认配置 | 独立配置 |
| --- | --- | --- |
| 游戏数据 / user:// | Application Support/SlayTheSpire2 | Application Support/SlayTheSpire2-STS2-<UUID> |
| 游戏包 / Bridge Runtime / 兼容包 | STS2MacLauncher 下共享仓库 | 同左 |
| Mod 仓库、快照、日志、合成产物 | STS2MacLauncher 对应子目录 | STS2MacLauncher/profiles/<UUID>/ 对应子目录 |

独立配置在合成时通过 Godot `override.cfg` 的 `application/config/use_custom_user_dir` 和 `custom_user_dir_name` 设置数据目录；启动前复核原版 DLL 指纹。可运行 `bash scripts/verify-profile-userdir.sh` 用本机 Godot 4.5.1 和临时测试项目验证 user://，不会打开或修改真实游戏存档。

## 当前兼容范围

仅内置 v0.113.1 目标，原版 DLL SHA-256：

`62ecbe91093e1fa862de4329aac865209dcb297804caf0f0520d92d8c0b4a9c3`

同版本但不同 DLL 指纹也不会被认作精确匹配。未匹配目标时桌面端明确提示并要求确认，通用 Bridge 只是尽力运行，并不代表完成了该游戏版本适配。本阶段不新增其他版本补丁。

## 独立签名兼容包

兼容包是自包含 JSON 文件，包含三个 Base64 字段：`manifest`（UTF-8 清单原始字节）、`signature`（Ed25519 签名原始字节）、`bridge`（仅自研 STS2MacBridge.dll）。不包括游戏 DLL、PCK、Steamworks 或其他商业库，也不安装到原始游戏目录。

清单 schema 1、bridgeABI 1，包含 name、revision（正整数）、target（id、gameVersion、originalDllSHA256）及 bridgeSHA256。签名覆盖 UTF-8 域分隔符 `STS2-MAC-COMPAT-PACK-v1\n` 后拼接原始 manifest 字节；签名包总大小上限 4 MiB。安装目录为 STS2MacLauncher/compatibility-packs，包 ID 是清单 SHA-256，历史版本并存。

从可信发布方独立获取原始 32 字节 Ed25519 公钥，核对指纹后在 UI 明确信任。随后可导入签名 JSON 或手工填写 HTTPS 包地址在线检查。下载、验签及确认安装分离，安装不会自动启用。选择匹配的包后，合成前重新验签、匹配版本及 SHA，复制后再次核对 Bridge DLL 哈希，失败停止启动。恢复内置或选回之前安装的签名包即可回退。仍被任何配置引用的包不可删除。

目前尚无正式发布公钥或官方在线索引，未自动生成或保存发布私钥；在线流程需可信公钥及实际签名包地址。Android 兼容包不能直接导入。合成仍沿用安全的 APFS clone + 重新签名流程，未实现跨会话复用整个已合成应用。

## 验收

- `swift test`：配置迁移、配置切换、存档/Mod路径隔离、签名验证、篡改拒绝、版本匹配、独立合成与指纹变化。
- `bash scripts/verify-profile-userdir.sh`：使用真实 Godot 运行时确认隔离 user://。
- 后续在本机用合法 v0.113.1 新建独立配置验证启动、存档创建、Mod 启停和切回默认配置，再决定是否开放完整合成缓存复用。
