# AirVoice7

面向 iOS 7.x arm64 越狱设备的原生键盘语音听写与 Home 键 Siri 全自动连续对话助手。桌面 `Air Voice` 双态图标控制服务总开关，并将两条语音通道明确分离：**系统键盘麦克风仅走纯 ASR 语音转文字输入**（不调用大模型、不拦截任何口语词汇）；**长按物理 Home 键唤起系统原生 Siri（`SpringBoard` + `com.apple.SiriViewService`）则走 1.3s 静音自动判停 VAD + ASR + DeepSeek 多轮连续对话**（说完停顿自动结束录音并展示回复，回复完成后无缝再进录音动画绝不退回待机界面，按 Home 键退出或锁屏时自动清空上下文）。请勿在敏感输入场景启用。

## 模块与配置

| 路径 | 用途 |
| --- | --- |
| src/main.m、src/AppRuntime.h、src/Info.plist | 无界面应用入口、运行时辅助方法和应用配置（桌面显示名称 `Air Voice`） |
| Resources | 应用图标和开关状态图标 |
| src/Makefile | 由清单生成，编译应用并调度 tls、audio、daemon、tweak 四个子项目 |
| src/tweak | 桌面双态开关、8080 端口角标、键盘纯 ASR 听写接管、`SpringBoard` + `SiriViewService` 原生 Siri 劫持、对话叠加层与 VAD 自动续录 |
| src/daemon | 常驻服务（`127.0.0.1:8080` 控制面 `/start` `/stop` `/cancel` `/siri/start` `/siri/stop` `/siri/reset` `/health`）、提示音、录音会话、识别与 Siri 10 轮有界上下文 DeepSeek 对话 |
| src/audio、src/tls | 纯内存录音、自适应底噪能量 VAD 静音端点检测（`AirVoiceMeter.h`）与 HTTP 客户端 |
| src/shared | 生成的常量（含 `com.local.airvoice7.siri.endpoint`）、通信协议、回环请求及 Plist 备用通道 |
| vendor/mbedtls | 编译配置。构建脚本下载 mbedTLS 3.6.8 到 .theos-cache，临时解压编译 |

名称和端口来自 app.manifest.json。description 按指定文本保留历史字样 JavaScriptCore ES5，实际二进制只运行 ObjC/C。defaultPort 与 proxyPort 均为 8080，airvoice7d 共用一个监听套接字。修改清单后执行 npm run sync:manifest。录音实现文件为 AVAudioRecorder.m，类名使用 AV7AudioRecorder 以避开系统同名类。

### 1. 开发环境

电脑端使用 Node.js 24。Linux 或 Windows 的 WSL2 需具备 bash、make、C 编译器、Python 3、curl、rsync、zip、dpkg-deb 和常用解压工具。

```sh
npm ci
npm run check:manifest
npm run typecheck
npm test
```

设备只运行 Objective-C/C。升级时请重新安装两个包。8080 提供只读网页入口，不支持 CONNECT。若使用旧构建目录，请忽略旧脚本文件。

### 2. 交叉编译 iOS 7 原生安装包 (`.ipa` + `.deb`)

无需手工配置复杂的交叉编译链，`scripts/build-ios7.ts` 会自动按需下载并缓存 Theos、iPhoneOS 11.4 SDK（设定 `MinimumOSVersion = 7.0`, `ARCHS = arm64`）、面向 arm64 目标的 Linux Clang 工具链、`ldid` 签名工具以及 `mbedTLS 3.6.8` 源码（Ubuntu 22.04/24.04 下自动编译 `libtinfo.so.5` 兼容垫片）：

```bash
npm run build:ios7
```

构建完成后，将在扁平的 `dist/` 目录下产出两个核心交付物：
- `dist/com.local.airvoice7_1.0.0_iphoneos-arm.deb`：Cydia 标准越狱安装包（含 `/Applications/AirVoice7.app`、`/usr/local/bin/airvoice7d`、`LaunchDaemons` 自启配置、`MobileSubstrate` 键盘与桌面双态插件，以及自动初始化麦克风 TCC 权限与默认配置的 `postinst` 脚本）。
- `dist/AirVoice7.ipa`：自包含应用包（内置无界面开关壳与守护进程载荷）。

### 3. iOS 7 真机安装与配置

确保已越狱的 iOS 7.x `arm64` 设备已安装 **Cydia Substrate (MobileSubstrate)**、**AppSync Unified**（安装 IPA 所需）及 **OpenSSH**。提供 **Windows USB 一键安装** 与 **局域网 SSH 手动安装** 两种方式：

#### 方式一：Windows PowerShell USB 一键安装（推荐，`dist/install-ipa-deb.ts`）

使用数据线连接一台已信任此电脑的 iPad / iPhone（需在 `%LOCALAPPDATA%\Programs\libimobiledevice.1.2.1-r1122-win-x64` 部署 `idevice_id.exe`、`ideviceinstaller.exe`、`iproxy.exe`），在 PowerShell 中进入 `dist` 目录执行：

```powershell
cd .\dist

# 越狱设备推荐直接安装 DEB（DEB 已内置完整 /Applications/AirVoice7.app、守护进程与插件）
node .\install-ipa-deb.ts deb

# 默认模式 (both)：先尝试安装 AirVoice7.ipa（若遇到 /Applications/AirVoice7.app 系统应用冲突如 PackageExtractionFailed 会自动跳过 IPA 继续装 DEB），再安装 DEB 并校验后台服务
node .\install-ipa-deb.ts
# 等价于：
node .\install-ipa-deb.ts both

# 仅通过 USB 安装 AirVoice7.ipa
node .\install-ipa-deb.ts ipa

# 查看命令行帮助
node .\install-ipa-deb.ts --help
```

> **一步到位免手工配密钥**：越狱设备推荐直接运行 `node dist\install-ipa-deb.ts deb` 或 `both`（遇到系统应用冲突时 `both` 模式会自动跳过 IPA 继续装 DEB）。只要在本地 `dist\config.json` 或仓库根目录 `config.json` 中预先填好非空 `asrApiKey` / `llmApiKey`（这两个路径均已加入 `.gitignore`，绝不会被误提交泄露），安装 DEB 时就会通过同一条 USB SSH 通道自动将配置同步至 iPad 的 `/var/mobile/Library/AirVoice7/config.json` 并修正 `mobile:mobile` (`0600`) 权限（同时自动剥离 UTF-8 BOM 头与常见尾随逗号），装完即可直接开口听写或长按 Home 键对话！

#### 方式二：局域网 Wi-Fi SSH 安装 `.deb`

```bash
# 1. 将编译好的 .deb 上传至 iOS 7 设备
scp dist/com.local.airvoice7_1.0.0_iphoneos-arm.deb root@<设备局域网IP>:/var/root/

# 2. SSH 登录设备（默认 root 密码 alpine，建议自行修改）并安装
ssh root@<设备局域网IP> "dpkg -i /var/root/com.local.airvoice7_1.0.0_iphoneos-arm.deb && killall -9 SpringBoard"
```

> **提示**：`postinst` 脚本会自动创建 `/var/mobile/Library/AirVoice7/` 运行目录、写入默认 6 字段 `config.json`（若尚不存在）、向 `/var/mobile/Library/TCC/TCC.db` 注册 `kTCCServiceMicrophone` 麦克风免弹窗授权、以 `mobile` 最小权限加载 `airvoice7d` (`com.airvoice7.daemon`) LaunchDaemon，并刷新 `uicache` 桌面图标缓存。

### 4. 配置 API 密钥 (`/var/mobile/Library/AirVoice7/config.json`)

可在运行 `install-ipa-deb.ts` 前在本地创建 `config.json`（或 `dist/config.json`）自动同步，或直接编辑设备上的 `/var/mobile/Library/AirVoice7/config.json` 填入你的语音识别（ASR）与大模型（LLM）API Key（精简 6 字段格式，守护进程读取时自动兼容 UTF-8 BOM 与常见尾随逗号）：

```json
{
  "asrUrl": "https://api.siliconflow.cn/v1/audio/transcriptions",
  "asrApiKey": "sk-你的硅基流动API密钥",
  "asrModel": "FunAudioLLM/SenseVoiceSmall",
  "llmUrl": "https://api.deepseek.com",
  "llmApiKey": "sk-你的DeepSeek或OpenAI兼容API密钥",
  "llmModel": "deepseek-flash"
}
```

> **双通道职责划分**：
> - **键盘麦克风 = 纯 ASR 语音转文字输入**：仅调用 `asrUrl` / `asrApiKey` / `asrModel`，清洗标签后直接上屏，绝不调用大模型或做唤醒词分流；
> - **Home 键 Siri = ASR + DeepSeek 多轮连续对话**：先经 ASR 识别语音，再通过 `llmUrl` / `llmApiKey` / `llmModel` 连接 DeepSeek 展开带最近 10 轮（20 条消息）滑动窗口上下文的连续对话。

**字段详解**：

| 字段名 | 类型 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `asrUrl` | `string` | `https://api.siliconflow.cn/v1/audio/transcriptions` | OpenAI `/v1/audio/transcriptions` 兼容的 Multipart 语音转写接口地址（兼容别名 `asr_url`；自建内网无鉴权 Whisper 服务可留空 `asrApiKey`） |
| `asrApiKey` | `string` | `""` | ASR 服务 API Key（兼容别名 `asr_api_key` / `apiKey` / `api_key`；自动剥离 UTF-8 BOM、首尾空白及误填的 `Bearer ` 前缀） |
| `asrModel` | `string` | `FunAudioLLM/SenseVoiceSmall` | 语音识别模型名称（兼容别名 `asr_model`；原生支持自动过滤 SenseVoice `<\|...\|>` 标签） |
| `llmUrl` | `string` | `https://api.deepseek.com` | Home 键 Siri 使用的 OpenAI 兼容对话接口地址（兼容别名 `llm_url`）。**支持直接填写基地址**（如 `https://api.deepseek.com` 或 `https://api.siliconflow.cn/v1`，守护进程自动去除末尾 `/` 并补全 `/chat/completions`，已带 `/chat/completions` 时不重复拼接） |
| `llmApiKey` | `string` | `""` | Home 键 Siri 使用的 LLM 服务 API Key（兼容别名 `llm_api_key`；仅同协议、主机及端口可复用 `asrApiKey`，其他服务请分别配置；缺少密钥或调用失败时优雅回退返回原识别文本） |
| `llmModel` | `string` | `deepseek-flash` | Home 键 Siri 使用的大模型名称（兼容别名 `llm_model`，如 `deepseek-flash`、`deepseek-chat` 等） |
| `systemPrompt` | `string` (可选) | Siri 口语助手提示词 | 可选扩展字段：自定义 Home 键 Siri 对话的系统级提示词（兼容别名 `system_prompt`） |
| `timeoutMs` | `number` (可选) | `15000` | 可选扩展字段：单次 TLS 1.3 请求超时时间，单位毫秒，上限 15000（兼容别名 `timeout_ms`） |

修改 `config.json` 后**无需重启守护进程**，下一次点击键盘麦克风或长按 Home 键唤起 Siri 时即时生效。

### 5. 日常操作：双态图标开关、键盘纯 ASR 听写与 Home 键 Siri 连续对话

1. **桌面点击切换总开关**：
   - **关闭态（OFF 图标）**：移除右上角 `8080` 角标，不接管系统键盘听写与 Home 键 Siri，零后台录音开销。
   - **点击桌面 `Air Voice` 图标切换至开启态（ON 图标）**：伴随提示音，桌面图标沿用苹果原厂 iOS 7 超椭圆圆角遮罩原地热切为发光蓄势的 ON 态并显示 `8080` 数字角标，后台 `airvoice7d` 就绪。再次点击桌面图标即可随时切回 OFF 态。
2. **全局键盘麦克风：纯 ASR 语音转文字输入**：
   - 在备忘录、Safari 地址栏/搜索框、信息或任意第三方 App 点击输入框唤出系统键盘，直接点击 iOS 7 系统键盘自带的**麦克风键**。
   - 原生听写界面出现后，插件按实际连接接管听写，保留原生预热；收到录音确认后，用 AudioQueue 的 RMS 和峰值驱动声波。说完点击 **“完成”** 后仅执行单次云端 ASR 转写（不调用 LLM），成功时恢复键盘并将纯净文本插入光标处，失败与取消分开处理。
3. **Home 键原生 Siri：免按键 VAD 自动判停 + DeepSeek 无缝连续对话**：
   - **长按 Home 键直接进入录音动画**：确保桌面 `Air Voice` 为 **ON 态**（即使系统设置中关闭了 Siri 也可直接唤起）。插件同时在 `SpringBoard` 与 iOS 7 Siri 独立视图进程 `com.apple.SiriViewService` 中接管 `AFPreferences`、`AFUISiriSession` 与 `AFConnection`；长按物理 Home 键呼出原生 Siri 后立即发起 `POST /siri/start`，由 `airvoice7d` 播放开始提示音并驱动底部原版 Siri 声波球进入聆听动画，直接开口提问即可。
   - **1.3 秒静音自动判停（VAD）→ ASR + DeepSeek 回复**：`airvoice7d` 内置纯 C 自适应底噪能量 VAD（等待开口期间自动裁剪保留 1 秒 pre-roll，内存恒定 `< 320KB` 且不超时；检测到连续 `>= 200ms` 有效语音后，一旦说话停顿连续满 **`~1.3 秒`** 静音即自动发送 `com.local.airvoice7.siri.endpoint` 通知结束当轮录音，也可随时手动点击底部声波球提前结束）。随后自动切入思考动画并请求 `POST /siri/stop` 完成 SenseVoice 转写与 DeepSeek（默认 `https://api.deepseek.com` -> `/chat/completions`，`deepseek-flash`）多轮问答，通过原生 `SAUIAddViews`（带 `aceId`）及 `SiriViewService` 半透明对话叠加层清晰展示「你：…」与「DeepSeek：…」。
   - **绝不退回待机界面的无缝自动续录**：当轮回复展示约 **`0.7 秒`** 后（避开结束提示音尾音），只要 Siri 仍处于打开状态，插件自动再次调用 `POST /siri/start` 无缝重进原版声波录音动画与下一轮 VAD 监听，全程不落回待机麦克风界面，无需任何点击即可自然连续多轮对话（后台维护最近 10 轮有界上下文记忆）。
   - **按 Home 键退出或锁屏自动清空上下文**：对话结束时，**按一下 Home 键退出 Siri**（或直接**锁屏**、点击桌面图标切回 OFF 态），插件会立即清理对话叠加层、终止自动续录并发起 `POST /siri/reset`（处理中并发 `POST /cancel`）清空本次对话历史，下次长按 Home 键将开启全新会话。

#### 排查有动画、无声音或无文字

更新 DEB 后重启 SpringBoard 并重新打开测试应用。用 USB 设备日志工具筛选 `[AVT]`，同时查看前台应用和 airvoice7d 的输出。

1. 查看 `runtime` 给出的实际代理、方法和类型编码，结合 `hook`、`skip` 与 `hit` 区分注册和实际调用。高频查询只在第 1、2、4、8… 次打印。预热应调用原实现，检查其后是否命中启动方法。
2. 在 airvoice7d 日志中核对 `[AVT] cue`。正常顺序为开始音播放、`cue finished`、`start ok=1`、录音、结束音播放、识别返回。出现 `cue fallback` 表示切换到系统录音提示音。检查静音开关、媒体音量和蓝牙输出。日志不能证明扬声器实际出声。录音不足 200 ms、峰值低于 32 或 RMS 低于 4（16 位采样）会返回错误。
3. 要绕过键盘独立测试，可把电脑本地 8080 端口转发到 iPad 的 8080，打开 AirVoice7 并退出当前听写。运行 `node scripts/check-dictation.ts --record`，看到 Recording 后说话。它会录制 5 秒并把录音提交给设备已配置的识别服务，请使用无敏感信息的短句。脚本检查 idle → recording → 非空文字 → idle，仅打印字数。端口可通过 IOS_PORT 调整。

### 听写结果与光标旁的等待动画

PR #2 的设备端更新需安装新版 DEB，重启 SpringBoard 并重新打开输入应用。提示音沿用录音会话，优先使用 PlayAndRecord，静音开关打开时也可能发声。查看 airvoice7d 的 outputs、volume、progress 及 timeout 日志。

ASR 成功后，插件先通知系统听写控制器结束等待。若仍在运行或运行状态未知，只有活动控制器和连接均匹配时才调用 cancelDictation。该操作不会向守护进程发送取消命令。插件随后在主线程清理当前输入框剩余的听写占位符，再次核对键盘和输入框后调用一次 `insertText:`。取消、识别失败或输入框变化时不写入文字。系统已移除的占位符不会重复清理。

若文字出现后仍转圈、无法再次启动或点「完成」后退回桌面，按同一个 session 编号检查前台应用的 `[AVT]` 日志。

- `ASR_SUCCESS` 表示插件收到非空文本，只记录字数。
- `NATIVE_WAIT_END` 中 notified 表示已发送系统取消回调，fallback 表示调用了控制器的取消方法。running 为 0 表示系统报告已停止，1 表示仍在运行，-1 表示无法查询。连接已切换时记录 `NATIVE_WAIT_SKIP`。
- `FINISH_BEGIN` 后的 `PLACEHOLDER_REMOVE_BEGIN/END` 标记清理阶段。没有待清理的占位符也会经过此阶段。
- `TEXT_INSERT_BEGIN/END` 标记调用键盘插入方法及返回。若发生 Objective-C 异常，记录 `FINISH_EXCEPTION`，避免重试造成重复输入。
- `SESSION_RELEASE` 表示本次会话已释放。若中途退出，请保留最后一条日志和同一时刻的前台应用崩溃报告。


## Air Web 共用端口

升级时先关闭旧版 Air Web 阅读模式，更新 Air Web DEB，再更新 Air Voice DEB，最后重新打开 Safari。旧版 Air Web 会占用 8080。只使用 Air Voice 时无需安装 Air Web。

- airvoice7d 仅监听 127.0.0.1:8080，旧的 18080 不再监听。键盘、Siri（`SpringBoard` / `SiriViewService`）和诊断工具走 127.0.0.1（控制端点含 `GET /health`、`POST /start`、`POST /stop`、`POST /cancel`、`POST /siri/start`、`POST /siri/stop`、`POST /siri/reset`），控制请求要求 `X-AirVoice-Control: 1` 且不得带 `Origin`。该标记不能认证本机进程。原有 Plist 备用通道保留。
- 本机示例 <http://127.0.0.1:8080/https/example.com/>。Air Web 处理 Safari 导航，Air Voice 负责 DNS、TLS、重定向、gzip 和只读页面生成。不会把上游脚本或登录信息转发给浏览器。最多四个并发阅读任务，HTML 输入上限 1 MiB，单次下载正文和解压上限各 2 MiB。公网 IPv4 地址过滤仅作用于阅读和聊天，不影响自建内网语音服务。
- 开启 Air Voice 时，主屏幕图标右上角显示系统数字角标 8080，关闭后角标消失。角标表示听写与 Siri 接管开关状态。关闭开关后仍保留本机阅读服务，局域网设备无法直接访问。
- 可选聊天使用 Air Web 安装的页面和 /var/mobile/Library/AirWeb7/config.json，密钥与语音配置分开。只允许本机访问。
