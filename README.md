<p align="center">
  <img src="Brand/PineLetter.icon/Assets/Pine.png" width="90" alt="栖集的纸飞机图标">
  <img src="Brand/Watch.xcassets/WhaleSongPine.appiconset/WhaleSongPine.png" width="90" alt="腕记的鲸鱼图标">
</p>

# 栖集 · StewardSync

在 iPhone 分享一份资料，在 Apple Watch 记下一段语音，回到 Mac 查看原件、转写和收件回执。三端使用 Swift 和 SwiftUI，源码、扩展、归档工具与合成测试都在这个仓库里。

| 设备 | 可以做什么 | 工程目标 |
| --- | --- | --- |
| Mac | 校验收件、分开保存原件和整理笔记、查看来源状态。腕记负责手表录音，拾音负责本机录音与读书笔记 | `StewardMac` |
| iPhone | 从系统分享菜单接收文字、网址、照片和文件，查看待发队列与回执。按需启用健康、日历、提醒事项和大概位置 | `StewardPhone`、`StewardShare`、`VitaSyncWidget` |
| Apple Watch | 主动录音、暂停、打标记，用快捷指令开录或停止，也能从表盘进入腕记 | `WristWatch`、`WristDial` |

**初次构建使用本地模式。** 仓库不含 Apple 开发团队、可用的 iCloud 容器、接收身份、在线服务密钥、预训练模型或用户档案。跨设备收件、云同步与可选服务需要自己配置。

原「归集」现名「栖集」。工程名、应用标识、容器与归档目录保持不变。升级时先退出旧版，继续使用原有本地配置。

## 运行

在 Mac 上安装完整 Xcode、iOS 和 watchOS 模拟器组件以及 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。在仓库根目录运行下列命令。

```sh
bash Scripts/build.sh
open StewardSync.xcodeproj
```

脚本生成工程，依次编译 Mac、iPhone 模拟器和 Apple Watch 模拟器版本，最后检查扩展、配套关系和配置。产物位于 `.build/App/Build/Products`。在 Xcode 中选择相应的 scheme 和运行目标即可调试。修改工程结构请编辑 [project.yml](project.yml)，重新生成会覆盖手工修改的工程文件。

部署目标为 macOS 26、iOS 18、watchOS 11。开发验证使用 Apple 芯片 Mac、Xcode 27.3、XcodeGen 2.46.0。Swift 包 [WristCore](WristNote/Package.swift) 随仓库提供。

## 使用与配置

- [真机签名、接收密钥、iCloud、快捷录音和局域网直连](docs/Setup.md)
- [数据流、文件位置、原声保留和提交前检查](PRIVACY.md)
- [可选的本机说话人模型与第三方许可](Models/README.md)

先用一段自编文字试投递。手机显示「待回执」时，打开接收 Mac 上的栖集。等它完成校验并返回回执，再到收件箱检查原件。分类为「财务」不会产生交易，分享阅读资料也不会自动发布笔记。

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

[栖笺](https://github.com/RayLiu2015/Dayleaf) · [栖墨](https://github.com/RayLiu2015/Sprout) · [栖匣](https://github.com/RayLiu2015/AppShelf)
