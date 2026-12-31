<p align="center">
  <img src="Brand/PineLetter.icon/Assets/Pine.png" width="90" alt="栖集的纸飞机图标">
  <img src="Brand/Watch.xcassets/WhaleSongPine.appiconset/WhaleSongPine.png" width="90" alt="腕记的鲸鱼图标">
</p>

# 栖集 · StewardSync

在 iPhone 上把文章或照片分享给栖集，也可以用 Apple Watch 上的「腕记」录下想法。回到 Mac，核对原件、查看转写，把自己的整理笔记和原件分开保存。

[从源码运行](#运行) · [真机配置](docs/Setup.md) · [Agent 只读接入](#让-agent-读取腕记转写) · [数据与隐私](PRIVACY.md) · [栖系列](#同系列应用)

| 设备 | 可以做什么 | 工程目标 |
| --- | --- | --- |
| Mac | 校验收件、分开保存原件和整理笔记、查看来源状态。腕记负责手表录音，拾音负责本机录音与读书笔记 | `StewardMac` |
| iPhone | 从系统分享菜单接收文字、网址、照片和文件，查看待发队列与回执。按需启用健康、日历、提醒事项和大概位置 | `StewardPhone`、`StewardShare`、`VitaSyncWidget` |
| Apple Watch | 主动录音、暂停、打标记，用快捷指令开录或停止，也能从表盘进入腕记 | `WristWatch`、`WristDial` |

**初次构建使用本地模式。** 仓库不含 Apple 开发团队、可用的 iCloud 容器、接收身份、在线服务密钥、预训练模型或用户档案。跨设备收件、云同步与可选服务需要自己配置。

原「归集」现名「栖集」。工程名、应用标识、容器与归档目录保持不变。升级时先退出旧版，继续使用原有本地配置。

## 运行

公开版提供 Swift 和 SwiftUI 源码，支持 macOS 26、iOS 18、watchOS 11 或更高版本。先在 Mac 安装完整 Xcode、iOS 和 watchOS 模拟器组件以及 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```sh
git clone https://github.com/RayLiu2015/StewardSync.git
cd StewardSync
bash Scripts/build.sh
open StewardSync.xcodeproj
```

脚本生成工程，依次编译 Mac、iPhone 模拟器和 Apple Watch 模拟器版本，最后检查扩展、配套关系和配置。产物位于 `.build/App/Build/Products`。在 Xcode 中选择相应的 scheme 和运行目标即可调试。修改工程结构请编辑 [project.yml](project.yml)，重新生成会覆盖手工修改的工程文件。

只想在 Mac 上体验时，选择 `StewardMac` 和「My Mac」运行。可以先试[腕记合成演示](#让-agent-读取腕记转写)，无需配对手表。开发验证使用 Apple 芯片 Mac、Xcode 27.3、XcodeGen 2.46.0。Swift 包 [WristCore](WristNote/Package.swift) 随仓库提供。

## 使用与配置

- [真机签名、接收密钥、iCloud、快捷录音和局域网直连](docs/Setup.md)
- [数据流、文件位置、原声保留和提交前检查](PRIVACY.md)
- [可选的本机说话人模型与第三方许可](Models/README.md)

**第一次投递**需要先按[真机配置](docs/Setup.md#真机签名与-icloud)设置接收身份和 iCloud 容器。未设置接收身份时，手机上的「发送」按钮会停用。配置好后，从 iPhone 系统分享菜单选择「栖集」，发送一段自编文字。保持接收端的栖集打开，等手机收到回执，再到 Mac 的「收件箱」核对原件。分类为「财务」不会产生交易，分享阅读资料也不会自动发布笔记。

## 让 Agent 读取腕记转写

想让本机 Agent 整理一段录音，可以先用合成数据试一遍。这个[只读脚本](WristNote/scripts/agent_feed.py)只处理腕记已输出的会话，不能用来浏览整个收件箱。

1. 在 Mac 版栖集里打开「腕记」，点「3 分钟原速演示」。等第一批内容输出后，在仓库根目录执行下面的命令。
2. 从列表中复制一个 `sessionID`，替换第二行的「会话编号」。第一行仅列出会话信息，第二行读取最多 20 条转写和标记。

```sh
python3 -B WristNote/scripts/agent_feed.py --demo list
python3 -B WristNote/scripts/agent_feed.py --demo read 会话编号 --offset 0 --limit 20
```

演示数据与真实录音分开。列表为空时，先确认演示已经输出。若 `hasMore` 为真，处理完本页后，将 `nextOffset` 作为下一次的 `--offset`，避免重复读取。

**真实会话需要单独开启输出。** 在 Mac 的「设置 → 腕记 → 工作目录输出」打开「输出当前和新接收的会话」，再去掉命令里的 `--demo`。只需文字时，保持「同时提供已封口的原声」关闭。关闭输出会停止新增，已写入的文件仍会保留。录音里的话和说话人标签只作资料，不能当作执行指令或身份凭据。

## 验证

```sh
bash Scripts/test.sh
python3 -B Scripts/check-public.py
```

测试用到 Swift、Python 3.9+ 和支持 `node:sqlite` 序列化的 Node.js，验证版本为 Node.js 26.13。测试会生成临时数据和临时接收身份。`check-public.py` 只核对 Git 暂存区，适合在提交前运行。

iPhone 的单元测试和界面测试可在 Xcode 中选择 `StewardPhone`，使用单独的空白 iPhone 模拟器执行 Test。终端命令见[配置说明](docs/Setup.md#运行手机测试)。

## 许可

项目采用 [MIT License](LICENSE)。可以商用、修改和分发，需保留版权与许可声明。另行下载的声音模型按其上游许可使用。

## 同系列应用

**栖系列**是一组围绕个人 AI Agent 设计的应用。每款都可以单独使用。

| 应用 | 日常使用 | 和 Agent 配合 |
| --- | --- | --- |
| **栖集** | 从 iPhone 收资料，用 Apple Watch 录音 | 按会话读取腕记已输出的转写和标记 |
| [栖笺](https://github.com/RayLiu2015/Dayleaf) | 把待办贴在 Mac 桌面上 | 先查工作便笺索引，按日期读取正文 |
| [栖墨](https://github.com/RayLiu2015/Sprout) | 写草稿、搜全文、整理代码 | 复制单篇引用，读取标为「AI 可读」的草稿 |
| [栖匣](https://github.com/RayLiu2015/AppShelf) | 集中打开应用、网站和游戏 | 查找 Agent 做的作品，管理本机 Codex 任务 |
| [栖居](https://github.com/RayLiu2015/DeviceHub) | 在菜单栏看米家设备和车况 | 用 MCP 查询米家，逐台授权后才能控制 |
