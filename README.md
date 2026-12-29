# DisPlayLite

[English](README.en.md)

<img src="docs/icon.png" width="88" align="right" />

> 让 Mac 能调外接显示器的音量和亮度，包括那些**不支持电脑端调音量**的显示器。

## 它解决什么问题

Mac 用 HDMI 或 DisplayPort 连接显示器播放声音时，音量键往往失效，滑块变灰。

MonitorControl 这类工具通过 DDC/CI 指令让显示器自己调音量，但有些显示器只支持用 DDC 调亮度，对音量指令直接回复“不支持”。DisPlayLite 改为在 Mac 上先调好声音大小，再送给显示器，不需要显示器配合。

## 特性

- **音量**：滑块、键盘音量键、静音，每台设备分别记住音量
- **亮度**：通过 DDC/CI 调节显示器的真实背光，键盘亮度键调鼠标所在的那台
- **微调**：按住 Option + Shift 每次只调四分之一格
- **修复声音**：显示器突然没声音时，点一下即可重新连接，屏幕会黑一两秒；也会在确认声音卡住时自动修复，可关闭
- **不装驱动**：使用系统自带的 Core Audio process tap，不需要虚拟声卡
- **不多管**：输出设备自带音量控制时，音量键交还给系统

## 要求

- Apple 芯片的 Mac，macOS 14.2 或更高
- 从源码构建需要 Xcode（Swift 6 工具链）

目前只在 M2 Max、macOS 27.2 和 TCL R32U81 显示器上实测过。

## 安装

```bash
git clone https://github.com/AfeiFun/DisPlayLite.git
cd DisPlayLite
./build.sh
open /Applications/DisPlayLite.app
```

没有签名证书也能构建，但重新构建后可能要重新授权。有证书的话，用 `SIGN_IDENTITY="证书名称" ./build.sh`。

## 权限

| 权限 | 用途 |
|---|---|
| 系统音频录制 | 截住发往显示器的声音并调整大小。只在本机内存中处理，不保存、不上传，应用本身没有任何联网代码 |
| 辅助功能 | 接收键盘上的音量键和亮度键 |

## 已知限制

- 显示器自身的音量是上限，建议先用显示器按键调到你需要的最大音量
- 同时接多台显示器时，“修复声音”可能让另一台显示器没有声音
- 只有一档刷新率的显示器无法使用“修复声音”，需要重新插拔视频线
- 不支持 Intel Mac，也不支持对聚合设备做软件调音
- 使用了系统未公开的接口（`IOAVService`、TCC 查询），不能上架 Mac App Store，系统大版本更新后可能需要适配
- 安静一段时间后再次播放时，开头的极短一段声音可能被截掉
- 其他应用如果抢先拦截了音量键，按键会失效，例如接管耳机线控的工具
- 请不要和 MonitorControl、BetterDisplay 同时运行，它们会抢同样的按键

声音异常时，退出 DisPlayLite 就会恢复系统原本的输出。

## 许可证

[MIT](LICENSE)
