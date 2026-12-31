# 配置与验证

## 本地运行

1. 从仓库根目录执行 `bash Scripts/build.sh`。只想生成工程时，执行 `xcodegen generate`。
2. 在 Xcode 里打开 `StewardSync.xcodeproj`。Mac 选择 `StewardMac` 和 My Mac，iPhone 选择 `StewardPhone` 和 iPhone 模拟器，手表选择 `WristWatch` 和 Apple Watch 模拟器。
3. 先检查界面、手机本地资料和腕记的合成演示。需要访问麦克风、健康或个人资料的功能，请按需授权。运行 Mac 端时如出现签名提示，先用本机开发签名调试。

没有接收身份时通用分享的「发送」会禁用。未配置云容器时手表默认本地保存，手机不会把资料投递给 Mac。使用本机模式不会把已有的本地手表录音自动改为另一条传输路线。

## 真机签名与 iCloud

以下步骤为自用开发构建准备。云配置示例使用 Development 环境。分发版本还需要自行管理签名、生产容器和 CloudKit 结构。

1. 在终端执行 `cp -n Config/Cloud.example.xcconfig Config/Local.xcconfig`。仅修改本机副本，填入自己的 `DEVELOPMENT_TEAM` 和唯一的 `STEWARD_PREFIX`。下表用 `P` 表示该前缀。
2. 在 Apple 开发团队下配置标识和权限。确保三端及扩展都用同一团队，描述文件包含相应能力。工程会从前缀生成各目标标识。

| 目标 | Bundle ID | 能力和容器 |
| --- | --- | --- |
| Mac | `P.mac` | 麦克风、iCloud Documents、CloudKit，使用下列三个容器 |
| iPhone | `P.phone` | `group.P`、HealthKit 与后台传递、iCloud Documents、腕记 CloudKit |
| 分享扩展 | `P.phone.share` | `group.P`、iCloud Documents |
| 小组件 | `P.phone.syncwidget` | `group.P` |
| 手表 | `P.phone.watchkitapp` | 腕记 CloudKit、后台音频 |
| 表盘组件 | `P.phone.watchkitapp.dial` | 嵌入配套手表应用 |

容器 `iCloud.P.documents` 用于通用收件、大概位置和健康导出。`iCloud.P.wrist` 用于腕记，`iCloud.P.reading` 用于拾音，二者使用各自的 CloudKit 私人数据库。保持每个设备登录同一个测试账户。不要借用现有生产容器试验。

3. **在准备接收资料的 Mac 上**，从仓库根目录执行以下两条命令。

```sh
swift Scripts/receiver.swift --prepare
xcodegen generate
```

工具在 `~/Library/Application Support/StewardSyncOpen/receiver.key` 创建接收私钥，并把配套公钥写入被 Git 忽略的 `Config/LocalReceiver.xcconfig`。已有身份会被复用。公钥和私钥不一致，或仅剩公钥配置时，工具会停止。私钥只留在接收机及其受保护的备份里。跨电脑构建手机端只需传递公钥配置。

4. 在 Xcode 重新构建并运行 Mac、手机和配套手表应用。先在 Mac 打开栖集，再从手机系统分享菜单选择「栖集」，发送一条合成文字。确认手机收到了对应回执，Mac 的「收件箱」能打开原件。资料需要两端在线且 iCloud 可用才会完整到达。

**换机或重装前先备份。** 保留整个 `StewardSyncOpen` 目录、本机配置和独立的私钥备份。若库或接收身份丢失，先恢复并核验原有备份。重新生成的私钥无法打开旧密钥对应的待收包。不要用另一组密钥覆盖现用安装。

## 腕记

- **快捷录音**。在手表的「快捷录音」页开启并授权麦克风，把「腕记快速录音」添加到手表快捷指令。支持操作按钮的手表可以把这条指令绑定到按钮。只在手表执行时生效。
- 屏幕亮起且腕记进入前台后立即尝试录音，没有倒计时。收到首批音频帧且仍在前台时，应用会请求一次启动触感。系统设置可能影响触感，离开前请确认显示「录音中」。误触也可能开始录音。
- 再次执行可停止并保存。开始后 1 秒、保存后 2 秒内忽略重复快捷指令。暂停时通过屏幕继续或停止。
- **局域网直连**。未启用腕记 CloudKit 时，可在可信网络中选择「同步方式 → 指定 Mac 直连」。把下面的 `LAN_IP` 设为 Mac 的私有 IPv4 地址，首次使用先在私密终端显示配对码并输入手表，再启动接收器。不要分享配对码、转发端口或把它写入日志。

```sh
python3 -B WristNote/scripts/receiver.py --listen "$LAN_IP" --pair
python3 -B WristNote/scripts/receiver.py --listen "$LAN_IP"
```

直连使用本机钥匙串、OpenSSL 和 Swift 编译器。配对后重新打开 Mac 上的栖集，接收时保持应用和接收器运行。按 Control-C 停止接收器。仓库不安装登录项。

## Mac 来源和可选服务

- 在 Mac 的来源列表中手动选择需要同步的项目。备忘录、日历和信息依赖系统资料库的读取权限和格式。读取失败时先检查授权及系统版本。微信只处理主动放入工作区的导出资料，配好本地规则后可另核对备份元数据。
- Python 来源脚本通过 `/usr/bin/python3` 运行。Apple 健康导入需要支持 `DatabaseSync.prototype.serialize` 的 Node.js。应用按顺序检查 `/opt/homebrew/bin/node`、`/usr/local/bin/node`、`~/.local/bin/node`。手机先授权并同步，Mac 再核对该容器中的 `VitaHealthInbox`。
- 本地转写依赖系统的语音识别资源。自动说话人标记另见[模型说明](../Models/README.md)。DeepSeek 分类或校对需使用者提供自己的 API 密钥。
- `READING_HOST` 默认留空。只有自备兼容书房服务时才填写不含协议、端口和路径的 HTTPS 主机名。接口见 [SiteConnection.swift](../Mac/Reading/SiteConnection.swift)。书房服务端、个人站点和定时任务不在本仓库内。

## 运行手机测试

用默认配置和独立的空白模拟器测试。请勿在存有个人资料的设备上运行界面测试。测试会进入系统分享面板、编辑合成内容并切换外观，Xcode 可能留存界面截图。

```sh
xcodegen generate
xcrun simctl list devices available
# 将 SIM_ID 设为上述列表中空白 iPhone 模拟器的标识
xcodebuild -project StewardSync.xcodeproj -scheme StewardPhone \
  -destination "platform=iOS Simulator,id=$SIM_ID" \
  -derivedDataPath .build/Tests -parallel-testing-enabled NO test
```

如果刚创建的模拟器无法切换外观，先检查系统「设置」是否会随外观变化。重启这台模拟器后再运行测试。
