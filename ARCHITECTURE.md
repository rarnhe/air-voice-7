# AirVoice7 原生听写

- 电脑通过 scripts/build-ios7.ts 准备交叉编译环境，scripts/package-ios.sh 打包，dist/install-ipa-deb.ts 负责 USB 部署。
- src/Makefile 同时包含 Theos 的 aggregate.mk 与 application.mk。应用从 src/Info.plist 和根目录 Resources 读取资源，打包时校验两个安装包中的配置和图标。
- src/main.m 与 SpringBoard 插件先写 .state 再发送通知。守护进程收到通知后重读文件，避免无载荷通知把开启误判为关闭。
- Tweak 沿用系统听写界面、预热和动画，以真实录音电平驱动声波。未接管的连接继续调用原方法。
- src/daemon/AVControlServer.m 只接受回环地址上的 GET /health、GET /api/health 和 POST /start、/stop、/cancel。Plist 降级路径与 HTTP 共用 AVDictationSession。控制和阅读共用 127.0.0.1:8080，仅绑定 IPv4 回环。控制头不构成本机身份认证。网页请求由 AWWebServer 分流，使用单独的并发配额。
- AVDictationSession 在串行队列维护唯一活动对象。录音最多 60 秒，120 秒清理无人领取的会话。停止后在工作队列读取配置、发送 WAV，32 秒后放弃等待。取消立即结束控制请求，已经发出的网络请求可运行至超时，其结果按对象身份丢弃。最多两个未退出的网络任务。
- AVSpeechRecognizer 只在识别文本匹配前缀时调用 AI，失败返回原文。音频直接作为 NSData 交给 AVHTTPClient，避免在设备上创建临时录音文件。
