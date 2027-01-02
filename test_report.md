# AirVoice7 模块化原生工程测试报告

2027-01-01，Linux x86_64，Node 24.24，Theos，iPhoneOS 11.4 SDK，arm64，部署目标 iOS 7.0。

| 本地检查 | 结果 |
| --- | --- |
| npm run check:manifest、npm run typecheck | 通过 |
| npm test | 通过。覆盖应用入口、五个模块目录、图标及编译清单、控制路由、PCM 电平、录音时长、WAV 校验、诊断脚本成功和空文本路径 |
| npm run build:ios7 | 补齐 rsync 和 libpopt 后通过，生成 AirVoice7.ipa 和 com.local.airvoice7_1.0.0_iphoneos-arm.deb |
| 运行 CI 的安装包验收脚本 | 通过。对比 IPA 与 DEB 中的守护进程和插件，分别逐字节一致。两个包均无 JS，Tweak 57392 字节，守护进程无 UIKit、JavaScriptCore 及被禁符号，内嵌 Info.plist 与麦克风签名检查通过 |

GitHub Actions 独立运行三平台检查、macOS 原生模拟测试与 Linux 交叉编译。以当前提交的 Actions 状态为准。原生模拟测试替换录音与网络，覆盖识别清洗、AI 回退、重复启动、取消、关闭及重新录音。

未连接真实 iPad。未验证实际系统动画、提示音、麦克风权限、云端识别、跨应用上屏或长期内存表现。真机步骤见 README 和 task.md。

## 开始和结束提示音

本地重新运行清单同步检查、类型检查、npm test、npm run build:ios7 和 CI 解包验收，全部通过。已在打包后的 airvoice7d 中确认 jbl_begin、jbl_confirm、begin_record 和 end_record 的引用。

macOS 模拟测试通过替身控制播放完成的时刻，检查开始音结束前不采集、取消及过期回调不误启动、重复完成只启动一次、正常及过短录音均在停止后触发结束音。该测试不播放真实音频。

真机验收时关闭静音并调高音量，检查开始音后说话、点完成后及时出声、断网时结束音仍然播放。使用 USB 设备日志筛选 [AVT] cue，检查播放路径、输出音量、超时及降级信息。

## 光标占位符与共用音频会话

- 本地通过原生交叉编译及包检查。录音停止路径先销毁输入队列，结束音完成或超时后才释放空闲会话。开始音和结束音共用录音器管理的 PlayAndRecord 会话，系统不支持时保留录音优先的降级路径。

## 点击完成后退回桌面的回归检查

本次恢复插件全模块 ARC 和标准链接布局，插件尺寸限制从小于 50 KiB 调整为不超过 64 KiB。保留禁用符号检查。npm test 增加源码检查，防止再次构造私有语音短语、调用原生短语成功代理或关闭 ARC。

macOS 的 tests/result.m 使用模拟键盘和编辑器，运行实际的 FinishVoice 和 AVResult.m。覆盖连续 30 次交付、清理期间停止与取消重入、重复结果、系统先移除及迟到的重复移除、取消、识别失败、清理前和清理中切换输入框、写入后抛出异常及下一次听写。执行结果见同一提交的 GitHub Actions。

尚无设备崩溃栈。请在备忘录和 Safari 中检查点完成后结束音及时播放、光标转圈消失、短句只插入一次、应用保持前台且可继续听写。断网、取消和切换输入框时应无误写。对照 README 的 ASR_SUCCESS 至 SESSION_RELEASE 日志定位中断阶段。

## 文字出现后仍转圈、无法连续听写

真机反馈确认上一版已消除闪退，文字能写入，但系统仍显示等待动画。原成功分支只清理编辑器占位符并写入普通文本，未向系统听写代理发送终止通知。尚无证据表明主线程被阻塞。

本次在写入前结束系统等待，清理剩余占位符时传入 willInsertResult=NO，因为后续交付普通文本。保留提示音、识别服务和直接插入路径。

macOS 的 tests/result.m 新增连续三轮启动和完成。测试运行插件的启动、停止、主队列回调和结果交付代码，用替身模拟系统控制器和本地网络。检查没有编辑器占位符时也能结束等待、仅在绑定同一连接时调用备用方法、启动确认前点击完成、每轮只写一次、插件不发送额外 /cancel、连接切换后不关闭新会话。执行结果见本提交的 Actions。

真机待验收。请在备忘录和 Safari 的同一输入框连续听写三次，文字出现后立即再次按键，不切换输入框。每轮应看到光标转圈消失，下一轮应重新出现系统动画和开始音。若仍无法启动，核对 NATIVE_WAIT_END、SESSION_RELEASE 和下一轮启动方法的 hit 记录。

## 应用目录扁平化及功能回归

- 以 5914aa5 的本地构建产物为基线。应用源文件、配置和 10 张图标均原样移动。删除的两张重复图标分别与 Icon-76@2x.png 和 Icon-On-76@2x.png 逐字节一致。
- 本地通过 npm run check:manifest、npm run typecheck、npm test、npm run build:ios7 和 CI 解包检查。清单同步后只生成一个 src/Makefile，应用与四个子项目均完成构建。
- 用 unzip 和 dpkg-deb -R 分别展开新旧 IPA 与 DEB，比较 57 个路径条目及权限，再用 diff -qr 比较全部解包文件。两次比较均无差异，覆盖主程序、插件、守护进程、图标、配置和安装脚本。未比较压缩容器的时间戳。
- CI 新增逐个比对两个包内的 Info.plist 和全部 PNG。此次没有改动设备运行逻辑，也没有重新进行 iPad 实机测试。

## 桌面显示名回归

本地通过 npm run typecheck 和 npm test。检查 CFBundleDisplayName 为 Air Voice，可执行文件仍为 AirVoice7，Bundle ID、守护进程名和运行目录保持原值。CI 解包比对 IPA、DEB 中的 Info.plist，结果见本提交 Actions。未连接真机验证图标缓存。

## 8080 网关和 mbedTLS 3.6.8

本地通过清单校验、类型检查、npm test、C 地址过滤、npm run build:ios7 和 CI 解包检查。此前安装包一致性对比仅针对历史目录迁移，本次守护进程和键盘通信均有变化。

macOS 新增 socketpair 测试。模拟设备本机与局域网来源，检查带专用头的本机命令、局域网伪造控制请求、拒绝未允许目标、相对链接、脚本过滤和跨域重定向限制。结果见本提交 Actions。

未连接真机。待验证 Wi-Fi en0 地址与掩码、真实握手、同子网访问、两端同时听写和阅读、连续听写及关闭阅读开关后的直连。

## 2027-01-02 回环监听与原生端口角标

本轮取代前述局域网阅读方案。Linux、Node 24.24.0 下 check:manifest、typecheck、npm test、git diff --check 均通过。cc -Wall -Werror 编译并运行 tests/address.c 通过，使用生产绑定函数和临时端口，通过 getsockname 确认仅绑定 127.0.0.1。清单与调用点检查覆盖 8080。

角标静态检查覆盖 Air Voice 图标限定、原生 getter、模型更新、刷新通知和 IPA 直接启动路径。macOS 网关测试检查非本机 Host 和外部 Origin 拒绝、阅读与重定向。跨平台及安装包结果见本次提交的 Actions。

未连接 iPad。真机验收步骤为开启后确认右上角显示 8080，重启 SpringBoard 后状态保持，关闭后角标消失，再次开启恢复。检查其他图标角标不变，关闭听写后本机阅读仍可用。
