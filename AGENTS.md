# DisPlayLite

菜单栏小工具：给不支持电脑端调音量的外接显示器调音量，并通过 DDC/CI 调亮度。仅 Apple 芯片，macOS 14.2+。

- 构建并安装：`./build.sh`，然后 `open /Applications/DisPlayLite.app`
- 签名证书写在本地文件 `.signing-identity`（不提交）或环境变量 `SIGN_IDENTITY`，都没有时用临时签名
- 必须用 `open` 启动。直接运行二进制时，系统权限会算到终端头上
- 调试音频：`open --env DISPLAYLITE_DEBUG=1 --stderr /tmp/dl.log /Applications/DisPlayLite.app`，每 2 秒输出调音前后的峰值

## 实现要点

- 音量（`SoftwareVolume.swift`、`gain.c`）：Core Audio process tap 截住发往该设备的声音，乘增益后经私有聚合设备送回。只在默认输出设备没有音量控制时启用，否则交给系统
- tap 全程静掉原声。因此未授权“系统音频录制”时绝不能创建 tap，出错时必须拆掉，否则整台电脑没有声音
- 睡眠唤醒、插拔显示器时启动音频会短暂失败（常见 `'stop'`，即 1937010544），必须重建重试，不能一次失败就停用
- 接多台 DisplayPort 显示器时，某台的声音通道可能卡住：启动音频阻塞 10 秒后报 `'stop'`，任何应用都无法向它播放。插拔其中一台很容易让另一台卡住
- 恢复声音通道有两级：先重启音频链路（`AudioLink.swift`，临时换位深再换回，约 1 秒，不黑屏，播放中也可用）；仍不行再切换刷新率重新协商信号（`DisplayRelink.swift`，会黑屏）。显示器插拔、唤醒和切换输出后会主动做第一级
- 重新协商前必须先把输出移走、停止向该显示器播放（`AudioController.park`）。播放中直接切换刷新率，实测会把正常的声音通道弄坏
- 自动切换刷新率（“自动修复声音”开关）：重启音频链路后仍 `'stop'` 才触发，每次故障只试一次，间隔至少 5 分钟，避免反复黑屏
- 查日志：`log show --last 1h --predicate 'subsystem == "com.fly.displaylite"'`
- 音频循环只在有其他进程播放时运行，常驻会阻止电脑睡眠
- 判断是否有进程在播放：`kAudioProcessPropertyIsRunningOutput` 只能读取，macOS 27 实测从不发通知；要监听进程的 `IsRunning` 和设备的 `DeviceIsRunningSomewhere`，并定时核对。漏掉一次开始播放就是完全没有声音，且不会有任何报错
- `gain.c` 的回调在实时线程上执行，不能加锁、分配内存或调用 Swift
- 亮度（`BrightnessController.swift`、`ddc.c`）：用 IOKit 未公开的 `IOAVService` 接口，因此不能上架 Mac App Store
- 显示器刚接上或唤醒时可能不回应 DDC。已连接的显示器必须始终留在列表里并自动重试，不能因为一次读取失败就移除
- 内置屏幕的亮度走私有框架 DisplayServices（`system_brightness.c`），亮度键仍交给系统
- 显示器列表取自 `CGGetOnlineDisplayList`，不用 `NSScreen`，后者在镜像显示时只有一台
- 切换输出设备（`AudioController.select`）不能放进内部队列，声音通道卡住时队列会堵住约 10 秒
- 配对显示器与 DDC 通道按控制器名字（`dispextN`）精确匹配，通道没就绪时返回空，不能拿别的显示器的通道顶替
- `MenuBarExtra` 窗口样式下，内容的 `onAppear` 只在第一次打开时触发，每次打开要做的事放在 `NSWindow.didBecomeKeyNotification` 里
- 按键（`MediaKeys.swift`）：需要“辅助功能”权限。不需要接管的按键一律放行给系统
