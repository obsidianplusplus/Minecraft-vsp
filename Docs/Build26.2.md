# 从源码构建 Java 版 26.2 运行时

此流程为 Apple Vision Pro 实机与 visionOS 模拟器分别生成 ARM64 原生游戏库。Minecraft 客户端、音效、纹理及模组在开发者自己的 Mac 上下载。桌面 JVM 只参与构建过程。头显加载的是签名时嵌入应用的原生库。

## 构建与导入

需要 Apple Silicon Mac、带有 visionOS 和 visionOS Simulator SDK 的 Xcode 27、用于构建 Vivecraft 的 JDK 25，以及 Python 3.9 或更新版本。此次验证使用 Xcode 27.2、JDK 25.0.4.1 和 16 GiB 内存。保持 Mac 已登录图形桌面，构建期间会打开一次 Minecraft 试玩窗口。首次构建需要网络及可容纳数 GiB 中间文件、Xcode 产物和系统交换空间的磁盘空间。

在 Minecraft-vsp 项目根目录执行以下命令。将构建路径改为自己的无空格目录。脚本在该目录创建独立的源码检出、Gradle 缓存、Python 虚拟环境和临时世界。

```bash
BUILD_DIR="$PWD/../Minecraft-vsp-build26"
Tools/Build26.2/build.sh "$BUILD_DIR"
Tools/import-runtime.sh "$BUILD_DIR/avp-craft" xrsimulator
Tools/import-runtime.sh "$BUILD_DIR/avp-craft" xros
```

`VIVECRAFT_JDK` 可指定已有 JDK 的 `Contents/Home`。可将 `GRAAL_ARCHIVE` 指向已经下载的 Oracle GraalVM 25.0.4 macOS ARM64 归档，脚本会验证 SHA-256。默认 native-image 堆上限为 10 GiB、编译线程数为 1，可用 `NATIVE_IMAGE_HEAP`、`NATIVE_IMAGE_THREADS` 调整。实际编译使用的固定输入如下。

| 输入 | 固定版本或摘要 |
| --- | --- |
| AVPcraft 源码 | `f2e37d355aa472b360bf88f355c8214f40ab5434` |
| Vivecraft | `openxr@13eafae1` 加该检出的六个补丁，Git tree 为 `bc542a09e32f6f9b74f54ddb4a37373d2b32c902` |
| 规范化后的 Vivecraft JAR | SHA-256 `f317964c49f8e1dace17dcc4ea4a8d4f9d29c7e5a2888c61b73259f4355deac4` |
| GraalVM 25.0.4 归档 | SHA-256 `0b79e23c133facbad2f7aa55a3b76d17bd59d2fa15e2735bb63391ace223fd13` |
| Mojang 26.2 版本元数据 | SHA-1 `ea228cdd1379853393fd73ad0a562c3f5eb7fd9d` |
| Mojang 客户端 | SHA-1 `2dc72797acbc1b63fc16a11c4ac393605f453754` |
| Mojang 资源索引 32 | SHA-1 `a35ecceffb8b3443b5d2fb88ca6f93f9b1fbcbf9`，含 5,057 个资源条目 |

Mojang 后续更新了 26.2 的启动元数据。上游原生移植使用 LWJGL 3.4.1 配合 FreeType 2.14.1。脚本固定 2026 年 10 月的官方清单，并在 Gradle 类路径中选取相应的 FreeType JAR。本次依赖修复后，规范化的 Vivecraft JAR 与上游记录逐字节匹配。[Mojang 26.2 清单](https://piston-meta.mojang.com/v1/packages/ea228cdd1379853393fd73ad0a562c3f5eb7fd9d/26.2.json) · [上游构建配方](https://github.com/zschwendi/avp-craft/blob/f2e37d355aa472b360bf88f355c8214f40ab5434/BUILDING.md)

## 试玩窗口与编译检查

构建用 Java 进程携带 Mojang 自带的 `--demo` 参数。`DemoBakeDriver` 在隔离客户端按下 **Play Demo**，在本地玩家和世界载入后启动 Fabric/Knot 类采集。采集结束后，它通过游戏的存盘流程退出。该测试驱动和试玩登录参数只在 Mac 构建目录使用。成品应用的账户和启动流程由 visionOS 客户端管理。

`compile.sh` 对照上游审核记录逐项检查 49 个已分类的类处理例外、固定 JAR 哈希及生成类引用。检查通过后裁剪类路径、运行 GraalVM native-image 并分别链接实机和模拟器库。此次实际采集记录了真实试玩玩家加入、三个维度保存和进程正常退出。[上游 Knot 采集审计](https://github.com/zschwendi/avp-craft/blob/f2e37d355aa472b360bf88f355c8214f40ab5434/docs/KNOT-BAKE.md)

26.2 的 TRansition 模组会在客户端初始化时用 Gson 读取 `config/transition.json`。上游追踪记录遗漏了 `disableRecipeBookCodes` 字段，导致带有默认配置的模拟器在创建游戏窗口前退出。项目在 `Tools/Build26.2/config-metadata/reachability-metadata.json` 中声明本版打包的模组设置类型、相关枚举和 Sodium 设置记录的反射访问权限，同时覆盖首次启动、改过的配置和保存操作。配置元数据的 SHA-256 变化时，脚本将原有镜像保存在构建目录的 `previous-26.2.*` 子目录，然后重新编译。[GraalVM 字段反射元数据](https://www.graalvm.org/jdk25/reference-manual/native-image/metadata/)

中断后可使用同一命令继续，已完成阶段记录在 `receipts/`。如果采集中断，先将本次构建的 `avp-craft/work/native-image/inst-26.2/bake` 和 `fgamedir/saves/Demo_World` 移到备份位置。若 native-image 中途中断，将该检出中的 `work/native-image/out/t8-26.2` 移到新位置后重试，可保留失败日志。应用导入时会排除构建用世界和账号信息。

## 本次原生构建结果

在 16 GiB Apple Silicon Mac 上，GraalVM 以 10 GiB 堆上限、2 个编译线程生成修复后的共享库，耗时 15 分 34 秒，编译器峰值驻留内存为 7,154,450,432 字节。Gson 读写测试覆盖了包内六个 JSON 配置文件，以及玩家更改 TRansition 选项后重新读取的情形。两个目标库均通过入口符号和平台检查。下列摘要标识这一次的本地构建。重新编译时，构建时间和绝对路径可能影响原生二进制摘要。

| 目标 | SDK | 原生库字节数 | SHA-256 |
| --- | --- | ---: | --- |
| visionOS 真机（源码构建） | 27.2 | 201,657,928 | `cee7e2a0753bf979c692915c70ae9b379a3c81285a830dfd1fa0707d7fd98d84` |
| visionOS Simulator | 27.2 | 203,233,552 | `bd67f689cc658a7fa858b173832c9a9200c68789347e96d29f60cb57f0e2ce7d` |

原生库最低系统版本为 26.0，Minecraft-vsp 应用部署目标为 visionOS 27.0。从已有真机归档导入时，工具会校验该版本对应的 SHA-256。两个受支持版本的摘要和上游修订见[导入工具](../Tools/runtime_pack.py)。
