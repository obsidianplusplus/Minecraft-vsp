# Apple Vision Pro 本机游戏启动器

**Minecraft-vsp** 是为 visionOS 开发的第三方 Minecraft Java 版启动器。SwiftUI 管理版本、账户、存档与手柄输入，预编译的游戏引擎在头显上运行，通过 Metal 在 visionOS 窗口中显示第一人称画面。完成构建和安装后，单人游戏可以离线运行。

本项目由社区独立维护，与 Mojang 或 Microsoft 无隶属或授权关系。[项目 Wiki](https://github.com/obsidianplusplus/Minecraft-vsp/wiki) · [从源码构建游戏运行包](Docs/Build26.2.md) · [第三方组件与许可](Licenses/)

![Apple Vision Pro 上的 Java 26.3 单人试玩世界，画面中可见地形、准星和物品栏](Docs/Java-26.3-Vision-Pro.png)

## 版本支持

| 环境 | 可启动的 Java 版 | 本地运行包 |
| --- | --- | --- |
| Apple Vision Pro，visionOS 27.0 或更新版本 | 26.2、26.3 | 26.2 使用 `RuntimePacks/xros`。26.3 还需 `RuntimePacks/xros-26.3`。 |
| Apple 芯片 Mac 上的 visionOS 模拟器 | 26.2 | `RuntimePacks/xrsimulator` |

「版本库」可以从 Mojang 获取正式版、快照和历史客户端，支持并存、校验、修复与移除。启动游戏还需要匹配该版本和目标平台的原生运行包。切换已载入的引擎版本时，先保存世界并完全退出应用，再打开所选版本。

## 从源码开始

需要 Apple 芯片 Mac，以及带有 visionOS SDK、模拟器和 Metal 工具链的 Xcode。项目使用 Xcode 27.2、Swift 6 和 visionOS 27.0 部署目标进行验证。

### 1. 构建启动器

以下命令检出项目和固定版本的原生宿主源码，生成 `Vendor/GameHost.xcframework`，再编译模拟器 Debug 目标。此时即可运行启动器、浏览版本库。

```bash
git clone https://github.com/obsidianplusplus/Minecraft-vsp.git
cd Minecraft-vsp
git clone --branch 1.0.3 --depth 1 https://github.com/rebelancap/vivecraft-visionos.git ../vivecraft-visionos-1.0.3
Tools/build-host.sh ../vivecraft-visionos-1.0.3

xcodebuild -project Minecraft-vsp.xcodeproj -scheme Minecraft \
  -configuration Debug -destination 'generic/platform=visionOS Simulator' build
```

### 2. 加入可玩的运行包

公开仓库提供启动器源码、补丁及构建工具。游戏客户端、纹理、声音和预编译游戏库由开发者在本机准备。运行 26.2 源码构建还需要 JDK 25、Python 3.9 或更新版本，以及能打开试玩窗口的 macOS 图形会话。请从项目根目录执行，把构建文件放在无空格路径下。[依赖版本、构建阶段与故障恢复](Docs/Build26.2.md)

```bash
BUILD_DIR="$PWD/../Minecraft-vsp-build26"
Tools/Build26.2/build.sh "$BUILD_DIR"
Tools/import-runtime.sh "$BUILD_DIR/avp-craft" xrsimulator
Tools/import-runtime.sh "$BUILD_DIR/avp-craft" xros
```

如果已有本地 Vivecraft-visionOS 发行归档，可用 `Tools/import-runtime.sh --release <本地 IPA 路径>` 导入。工具按摘要识别 1.0.2（26.2 真机）与 1.0.3（26.3 真机）。安装 26.3 前须同时准备 26.2 基础包。Release 构建会校验、嵌入并签署目标平台的运行库。

### 3. 安装到头显

用 Xcode 打开 `Minecraft-vsp.xcodeproj`，选择 **Minecraft** scheme 和已配对的 Vision Pro。在 **Signing & Capabilities** 选择自己的 Team，并使用该团队可签名的 Bundle Identifier。运行后，在头显的「游玩」页选择已打包的游戏版本。

## 游玩与存档

| 模式 | 进入方式 |
| --- | --- |
| 离线试玩 | 首次启动即可选择「开始离线试玩」。在原版菜单选 **Play Demo World** 建立世界，之后可用「继续离线试玩」读档。适用 Java 版原有的试玩时限。 |
| 离线完整单人 | 本设备已保存由本启动器核验过 Java 版授权的玩家档案时，可用同一玩家身份离线继续单人世界。 |
| Microsoft 在线 | 构建者需配置已获 Minecraft Services 访问资格的公共客户端 ID，并登记回调 `mcvspauth://oauth/callback`。玩家在系统授权页登录，刷新凭据保存在钥匙串中。客户端 ID 可在 `MICROSOFT_CLIENT_ID` 或应用「账户」页设置。 |

世界按玩家和游戏版本分别保存。「存档」页可通过系统“文件”导入含 `level.dat` 的世界文件夹，也可导出备份。首次导入或备份前请先在游戏中保存退出。

在头显蓝牙设置中配对 Xbox 手柄。菜单中用左摇杆或十字键移动焦点，**A** 确认，**B** 返回。进入世界后，左摇杆移动，右摇杆转动视角，**A** 跳跃，**Y** 打开背包，**RT / LT** 挖掘或放置方块。游戏内菜单和背包也支持用右摇杆移动指针、用扳机点选。

## 验证范围

- **真机** · 在 M2 Vision Pro、visionOS 27.2.1 上，构建 5 完成了 26.2 离线建档、进入游戏和保存退出，也用 26.3 恢复了升级前的试玩世界。构建 6 已验证签名和安装。[26.2 真机画面](Docs/Java-26.2-Vision-Pro.png) · [26.3 真机画面](Docs/Java-26.3-Vision-Pro.png)
- **模拟器** · 构建 6 在阻断游戏进程外部 HTTP(S) 连接时完成了 26.2 读档和保存。使用 Apple 扩展手柄的软件输入操作原版菜单、移动、暂停和存档。实体 Xbox 手柄、真实 Microsoft 账户及在线服务器登录仍待端到端验证。

原生宿主、图形及游戏移植工作基于 Klepton、Vivecraft-visionOS 和 AVPcraft。仓库保留上游组件清单及随附许可文本，各组件沿用各自的许可条款。[上游宿主源码](https://github.com/rebelancap/vivecraft-visionos/tree/1.0.3) · [AVPcraft 源码](https://github.com/zschwendi/avp-craft) · [上游组件清单原文](Licenses/Upstream-notices.md) · [许可文本](Licenses/Upstream/) · [Minecraft 使用指南](https://www.minecraft.net/en-us/usage-guidelines)
