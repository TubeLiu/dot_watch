# Dot Watch（简体中文版）

在 Apple Watch、iPhone 上与你已有的 ChatGPT 智能伙伴（Dot）进行语音通话。项目使用 Swift、SwiftUI 和原生音频能力，目标是连接同一 ChatGPT 账号中的 Dot、会话和头像，而不是新建一个独立的 AI 助手。另有实验性的 CarPlay 界面。

本仓库由 [Draparla987/dot_watch](https://github.com/Draparla987/dot_watch) 分支发展而来，原始项目为 [stonethunk/dot_watch](https://github.com/stonethunk/dot_watch)（MIT）。[2026 年 12 月 16 日汉化提交](https://github.com/TubeLiu/dot_watch/commit/6031fa98037cce165edfc650229766ec430e5300) 将 iPhone、Apple Watch、Safari 扩展及 CarPlay 的主要界面、权限说明和错误提示改为简体中文，工程默认语言设为 `zh-Hans`。

> **实验性个人开发项目。** 本项目不是 OpenAI 或 Apple 官方应用，也不代表双方认可或合作。它依赖尚未公开支持的 ChatGPT Dot 接入方式，可能因服务变化、账号权限、会话过期、额度或网络条件而失效。每个人只能连接自己的账号和 Dot；请勿分享登录会话、访问令牌或个人资料。当前不承诺长期稳定通话，不代表已具备 TestFlight、App Store 或车载分发条件。

## 个人固定版 0.1.0（25）

使用 Xcode 的 `DotPrivate` 方案和 `Private` 配置构建。手机、手表及扩展共用构建号 25。手表默认自动准备通话，拨号后等系统音频激活再开启 UDP。连续拨打和重启应用都使用同一套策略。详见[固定版说明](docs/BUILD-25.md)。

## 功能与当前验证状态

- **手表独立语音：** 初次借助 iPhone 连接账号后，手表自行完成 HTTPS 信令、CallKit 系统通话及 Opus/SRTP 音频传输，不需要持续的 iPhone 控制心跳。设计上支持 iPhone 锁屏；手机不在身边时需要手表具备可用的 Wi-Fi 或蜂窝网络。
- **通话体验：** CallKit 管理系统音频会话，DTLS 证书在后台生成，音频连接与服务端 attach 并行协商；手表亮屏且应用在前台时可提前核对 Dot，结果在 15 秒内仅能使用一次。iPhone 同步登录时可加密附带近期核对过的会话编号，手表有提示时会同时核对 Dot 和会话。已验证的远端语音可以先播放，接入成功后才按用户的静音设置启用麦克风。手表播放使用音量增强和软限幅。
- **表盘快捷入口：** Dot 表盘复杂功能（Complication）使用绘制的球形图标，支持圆形、角部、矩形和行内样式；个人版就绪时点击可直接发起通话。
- **通话记录：** 手表端展示收到的语音转写文本，区分「我」和「Dot」，可在本地查看、删除；不是录音回放，也不保证服务端每轮都返回完整文本。
- **中文操作与诊断：** iPhone 连接账号、头像同步、手表连接、语音控制及 Safari 授权界面使用中文；诊断报告与通话转写分开保存。

上述为源码中已实现的能力，不能等同于此中文提交已通过真机验收。以下证据来自不同历史版本：

| 项目 | 已有证据 | 尚需验证 |
| --- | --- | --- |
| iPhone 安装与账号 | 10 月个人签名版曾安装，设备钥匙串恢复登录、真实头像加载有记录；用户报告 iPhone 可语音通话 | 中文版本重新签名安装、麦克风/中断、路由、锁屏和生命周期完整验收 |
| 手表头像与语音 | 10 月 build 2/3 有真机短通话和双向 RTP、清理记录；build 3 播放质量有所改善 | 中文提交的首次连接、长通话、抬腕/落腕、手机锁屏或离线、输入质量及耗电 |
| 长通话 | build 4 曾两次在约 38 秒断开；build 5 的 ICE/consent 修正有自动化验证。西班牙语父分支 README 另报告过 Apple Watch Series 7 上超过 12 分钟的无中断通话 | 父分支报告并非本次中文构建的可复现验收；暂无对应中文提交的公开原始诊断或完整长通话验证 |
| 账号连接 | Safari 扩展已实现；历史记录有 8 项模拟浏览器逻辑测试通过 | 该中文提交的 Safari 真机首次授权及续期、独立第二账号、权限撤销 |
| 表盘与通话记录 | 源码实现点击呼叫、转写收集、本地表单与删除 | 真机表盘一键启动、旧记录迁移、转写完整性、换号后的本地隐私隔离 |
| CarPlay | 界面与行动协调路径已实现，历史上 8 项无车载屏幕的原生框架测试通过 | Apple 能力授权、签名配置、实际车机显示、车辆麦克风/扬声器与锁屏 |
| 正式 OpenAI 登录 | 系统认证与 PKCE 基础实现，历史上有 8 项登录测试 | 注册客户端、正式 Dot 访问授权、线上认证；当前不能靠正式登录获得既有 Dot |

详细的历史记录见 [ACCEPTANCE.md](docs/ACCEPTANCE.md)、[短通话及音频改进](docs/fixtures/watch-jitter-fix-validation.json)、[连接超时记录](docs/WATCH-CONNECTION-TIMEOUT.md) 和 [Safari/Watch 验证记录](docs/fixtures/private-browser-watch-validation.json)。文档中仍有 10 月版本的界面文字和设计说明，应以当前源码和本 README 为准。

## 系统要求

- Mac：macOS、**Xcode 27.0 或更新的兼容版本**（原工程使用 Swift 6.4 工具链）、已初始化的 Xcode 命令行工具、Git、Python 3（建议 3.9+）；需要重新生成 Xcode 工程时再安装 XcodeGen。
- iPhone：部署目标 **iOS 26.4 或以上**；Apple Watch：部署目标 **watchOS 26.0 或以上**，且已与 iPhone 配对。历史真机测试使用过 iOS/watchOS 27 和 Apple Watch Series 7；最低部署版本不等于全机型兼容性验证。
- 在 Xcode → Settings → Accounts 登录自己的 Apple 账号，并具备开发签名/描述文件。免费 Personal Team 可尝试安装个人开发版，通常需要约 7 天重新签名安装；能否为所有目标成功签名仍取决于团队和所需能力。
- iPhone 和 Apple Watch 开启开发者模式（在系统「设置」→「隐私与安全性」中查找），按 Xcode 提示信任 Mac、完成设备准备。
- 自己的 ChatGPT 账号具有可访问的既有 Dot（不是仅有 API Key）。Mac 需要能下载项目依赖，手机和手表需要能访问 ChatGPT 服务。

## 安装及首次连接

### 1. 克隆本仓库，准备手表传输依赖

```sh
git clone https://github.com/TubeLiu/dot_watch.git
cd dot_watch
python3 tools/prepare_watch_transport.py
python3 tools/verify_watch_source.py
```

请使用本仓库，而不是父分支的克隆地址。第一个 Python 脚本下载固定版本的外部 Watch WebRTC 源码与许可证说明，并校验 SHA-256；第二个脚本离线复核源码集合及哈希。依赖未直接随仓库分发，下载文件由 Git 忽略。哈希不匹配时停止、检查来源，不要跳过校验；SwiftPM 还需解析其余依赖。详见 [第三方依赖](THIRD_PARTY.md)。

### 2. 配置自己的开发签名

在 Xcode 的 Accounts 或 Apple Developer 账户中找到自己的 Team ID（10 位大写字母或数字）。在仓库根目录执行，替换下方示例的 Team ID 和唯一 bundle ID 前缀：

```sh
python3 tools/configurar_firma.py --equipo ABCDE12345 --prefijo com.example.dot
```

脚本参数仍为西班牙语，勿翻译参数名。它会在本地统一替换相关应用、扩展、授权和工程标识，并将团队写入 Git 忽略的 `Configuration/Local.xcconfig`。如之前已改过前缀，再改需加 `--anterior 之前的前缀`。不要提交修改后的个人签名信息或标识。新 bundle ID 属于不同应用身份，不会自动继承旧应用的钥匙串或容器数据。

### 3. 编译并安装到 iPhone 和 Apple Watch

1. 用 Xcode 打开仓库自带的 `DotWatch.xcodeproj`（无需先执行 XcodeGen）。如修改了 `project.yml` 需要重新生成工程，可运行 `xcodegen generate`。
2. 选择 **DotPrivate** scheme（运行配置 **Private**），选择已连接、解锁的真机 iPhone，检查 Signing & Capabilities 中团队和自动签名，执行 Run（▶）。
3. iPhone 个人版包含 Watch 应用及 Safari 扩展。如果手表未自动出现 Dot，在 iPhone 的 Watch App 中找到 Dot 并安装；也可从 Xcode 选择 **DotWatchPrivate** scheme、以已配对的 Watch 为目的设备直接运行。
4. 若发生签名错误，检查 iPhone、Watch、Safari 扩展、表盘扩展的标识和授权是否一致，以及 Apple Developer 协议、开发者模式、描述文件和设备是否就绪。

**不要使用 `DotPhone` 的 Beta/Release 作为以下私人 Safari 登录流程的替代。** 它们不包含该私密登录扩展和手表私有语音入口。正式 OpenAI 登录尚无既有 Dot 的访问授权，API Key 或身份 ID token 都不能代替它。个人安装无需 CarPlay 授权。

### 4. 在 iPhone 上启用 Safari 登录

1. 打开 iPhone 上的 Dot，轻点 **使用 Safari 登录**，查看「连接 ChatGPT」说明。
2. 打开 iPhone「设置」→「App」→「Safari 浏览器」→「扩展」，启用 **Dot 账号连接**，允许它访问 `chatgpt.com`。
3. 在 iPhone 的 Safari 打开 [chatgpt.com](https://chatgpt.com/)，正常登录自己的 ChatGPT 账号，核对账号及工作区。密码由官方网页处理，Dot 不读取密码。
4. 在 Safari 页面菜单中选择 **Dot 账号连接**，阅读授权提示，确认后轻点 **将此账号连接到 Dot**。
5. 看到验证成功提示后，轻点 **返回 Dot**。应用会核验账号，存入设备钥匙串并清理临时交接数据。若没有跳回应用，手动打开 Dot，轻点 **刷新连接和头像**；等待显示头像及「已就绪」。

这是当前个人开发版的非官方浏览器会话交接方式：扩展经用户主动操作读取当前会话的访问令牌及账号 ID，在确认 Dot 访问权限后交给本机 app。该令牌具有账号访问能力；不要在任何其他页面、聊天、命令行或问题报告中粘贴令牌。没有自动刷新令牌的能力，登录过期需重复本步骤。

### 5. 连接手表

1. 将已配对的 iPhone 与 Apple Watch 放在一起，两端打开 Dot，确保 iPhone 登录并显示头像。
2. 在手表端轻点 **连接手表**，已有连接需要重新授权时使用 **重新连接手表**（空闲且允许同步时显示）。
3. 等待提示「手表已连接，可以锁定 iPhone。」若头像未加载，在 iPhone 点击 **刷新连接和头像**，在手表点击 **刷新 Dot**，并在两端保持应用打开。
4. 手表收到与账号、Dot 配对绑定的加密凭据并保存至本机钥匙串后，**呼叫 Dot** 将在头像与凭据均就绪时出现。首次配对需要 iPhone 可达；之后设计上手表可以自主发起语音，但无手机和各种网络下的稳定性仍须真机验证。

### 6. 开始语音与查看记录

- **Apple Watch：** 轻点 **呼叫 Dot**，首次按系统提示允许麦克风。呼叫时可能先显示「正在呼叫 Dot…」「正在建立安全连接…」「正在连接 Dot…」「正在连接音频…」；显示「正在听」后再说话。通话中可查看「正在思考」「正在说话」状态，点击 **静音／取消静音** 或 **挂断**，也可从系统通话界面结束。连接需要时间，并非点击后立即可说话。
- **iPhone：** 空闲且已设置时轻点 **呼叫 Dot**，按提示允许麦克风。通话中使用 **静音／取消静音**、**挂断**；在 Watch 已取得语音所有权时，需先让 Watch 可达并确认释放其音频、服务端会话及语音凭据，才可在手机上呼叫；若失败不要同时发起多路通话。回到手表通话需重新连接手表。
- **表盘：** 编辑支持复杂功能的表盘，选择 **Dot** 添加至一个可用位置；点球形图标可打开个人版 Dot，并在登录、头像和前台均就绪时尝试呼叫。如果 20 秒内不能就绪，快捷呼叫请求会过期，进入 App 后手动呼叫即可。
- **通话记录：** 手表空闲时点击 **通话记录**，选择某次通话，查看收到的双方文本和已记录的时长；在列表中侧滑删除。它最多保留 100 条已保存会话，未收到转写或保存失败的通话不一定出现在列表中。删除本地记录不会删除 ChatGPT 服务端的历史。
- **麦克风自检（仅调试构建和模拟器）** 手表空闲下滑，轻点 **测试麦克风**，保持抬腕和 Dot 前台，说话约 5 秒并听回放；必要时轻点 **停止测试**。这是本地音频测试，不代表远端 Dot 已成功连通。

> **旧版记录提示：** 汉化提交把手表本地目录由 `Application Support/Conversaciones` 改为 `Application Support/通话记录`，当前源码未见自动迁移。覆盖安装后旧记录可能不显示，但并不表示已被删除。更换 bundle ID 也会造成不同容器。请谨慎处理旧记录，不要将含转写正文的文件作为诊断日志上传。

## 语音故障排查

建议按「账号 → 配对/所有权 → 本地麦克风 → 网络/传输 → 服务端会话释放」顺序排查。

| 现象 | 怎么处理 |
| --- | --- |
| Dot 无法打开或扩展不存在 | 检查设备开发者模式、签名到期、目标是否为 DotPrivate / DotWatchPrivate。重新用 Xcode 签名安装；确认 Safari 扩展随手机个人版安装。 |
| Safari 提示「请在此 Safari 标签页中登录 ChatGPT 后重试。」或「Dot 连接失败，扩展未保存登录信息。」 | 在 Safari 正确的 chatgpt.com 标签页核对本人账号、工作区和扩展网站权限；确认官方 Dot 本身可用。若是服务拒绝或不支持会话格式，不绕过权限，等待服务/项目恢复。 |
| 「登录已过期」或诊断 `http_401` | 先按安装第 4 步通过 Safari 重新连接原账号，再在 Watch 「连接手表」或「重新连接手表」。没有自动续期。更换账号先挂断，再在 iPhone「退出登录」；不要复用其他人的会话。 |
| 手表提示「请在 iPhone 上打开 Dot，再轻点「连接手表」。」或只有缓存头像 | 确认系统配对、iPhone 已登录、两端应用打开且互相可达；刷新头像后重连。手机提示「手表正在使用语音功能，请先在手表上结束通话。」时，即使手表空闲也应打开手表应用等待所有权交接确认，再在手机重试。 |
| 「请在手表的「设置」中允许 Dot 使用麦克风。」或对方听不到 | 检查对应设备麦克风权限、静音、音频设备及其他占用音频的通话。在调试构建中还可以用「测试麦克风」检查本地收音和回放。 |
| 卡在呼叫/安全连接/音频连接，或短时间内掉线 | 确认手表可访问网络，保持手表前台亮屏，退出其他通话；尝试另一可用 Wi-Fi 或手表蜂窝网络。检查服务可用性、`phase`、`failure`、`callkit` 及 `transport`/ `http` 诊断。开通手机网络不等于手表一定具备可用的独立网络。 |
| 回复断续、音量过小或上行质量差 | 先检查本地回放、扬声器/耳机路由，减少网络抖动；查看 RTP 收发、抖动丢包、缓冲和采集丢帧计数。已有增益与软限幅，不保证各种环境音质。 |
| 手表显示「重试挂断」 | 本地音频关闭后手表会返回首页。首次确认使用独立网络会话，期限约 15 秒，收到回复即处理。首次超时后隔约半秒自动补发一次，补发期限约 5 秒。仍未确认时，恢复网络后轻点「重试挂断」。若服务端释放仍未确认或未知 call ID，先调查残留通话，不要强行分配新会话或清除诊断。 |
| 表盘球变为灰圆或点击不呼叫 | 移除表盘组件再添加；打开 Dot 确认账号、头像和前台状态正常，手动呼叫以区分表盘入口和实际连接。单色表盘可能以单色方式显示球形图标。 |
| CarPlay 中找不到 Dot | CarPlay 仍需 Apple 授予语音会话 entitlement 及匹配的签名描述文件；本地编译或 entitlement 文件本身不能启用车机。 |

### 30～40 秒断开与长通话复测

早期真机记录曾出现 build 3 手机控制租约断开、build 4 约 38 秒传输中断。10 月检查发现 ICE 对端地址和周期认证 consent 刷新存在实现缺口，build 5 修正并通过虚拟时钟测试。这不能证明所有类似现象都是同一根因；12 月父分支采用 CallKit 系统语音通话、后台生成证书和并行传输连接，但仍需针对当前中文版本实测。当前手表音频启动路径在收到远端音频之前保持采集静音，不应沿用旧 README 的本地回铃声保证。

建议在记录实际提交、App build、设备系统版本和网络类型后，分别完成：

1. 亮屏前台通话至少 90 秒，确认双向语音，正常「挂断」。
2. iPhone 锁屏，手表间歇落腕，持续通话 10 分钟以上；验证静音、取消静音、挂断和音频释放。
3. 手表具备独立 Wi-Fi/蜂窝网络时，将 iPhone 置于不可达状态，再独立测试通话及释放。
4. 分别验证网络切换、音频中断、连续拨打、重新登录/换号和设备之间的语音所有权交接。不要把模拟器或合成时钟的通过结果当作真机通过。

当前手表传输仍存在单个 IPv4 UDP 候选、未实现 TURN/IPv6 候选回退及透明音频重连等限制；连接断开时未发送的语音可能丢失。手机/CarPlay 协调器会阻止未确认释放时的替换会话。本优化分支的手表实现已改为保留未确认的释放 journal，待本机音频、系统通话和服务端都确认释放后才允许正常重拨；未知 call ID 仍需调查，不能自动忽略。该行为及耗时优化尚待真机验收。见 [Watch 拨号/挂断延迟](docs/WATCH-LATENCY.md)。

详见 [Watch 连接超时](docs/WATCH-CONNECTION-TIMEOUT.md)、[Watch 独立语音](docs/WATCH-STANDALONE.md) 和 [诊断设计](docs/WATCH-VOICE.md)。

### 导出诊断（无需提供密码或令牌）

iPhone 的调试构建支持通过 **分享诊断信息** 导出 `Documents/diagnostics.json`。固定版将诊断留在本地。两端均可在 Mac 的 Xcode → Window → Devices and Simulators（设备与模拟器）选择已连接设备和对应安装的 Dot 应用，如果当前 Xcode/设备支持下载应用容器，则下载后从其 Documents 中取单个 JSON；如不支持，使用本地开发调试环境获取，不要公开完整容器。

| 文件 | 主要用途 |
| --- | --- |
| Watch `Documents/voice-diagnostics.json` | 语音阶段、失败标签、CallKit 状态、HTTP/传输摘要、RTP/音频计数、释放尝试、`audio_released` |
| Watch `Documents/VoiceDiagnostics/history.json` | 此前最多 9 次拨号的诊断，和最新快照合计保留 10 次 |
| Watch `Documents/audio-diagnostics.json` | 本地 5 秒麦克风测试、音频生命周期 |
| Watch `Documents/diagnostics.json` | 头像、独立语音准备状态、凭据是否存在（布尔值） |
| Watch `Documents/enlace-esfera.json` | 最近表盘入口步骤、时间和 build；可定位快捷呼叫为什么没有触发 |
| iPhone `Documents/diagnostics.json` | 设置状态、会话状态、头像、错误及事件计数 |

问题报告可附脱敏后的诊断 JSON、可复现步骤、是否锁屏/落腕、网络和大致掉线时长。设计上诊断不保存访问令牌、声音数据或转写正文，仍应先检查报告和时间信息是否适合公开；无需提供 SDP、真实头像、账号/设备标识、通话记录或整个 App 容器。避免使用真实敏感内容测试语音。更多历史说明见 [DIAGNOSTIC.md](docs/DIAGNOSTIC.md)。

## CarPlay（尚未通过车载验收）

CarPlay 有独立 `CPVoiceControlTemplate` 界面，不镜像 iPhone；连接由 iPhone 管理。设计上仅主动点击 **呼叫 Dot** / **在此通话** 才开始语音，提供 **静音／取消静音** 和 **挂断**，断开 CarPlay 会结束其会话。驾驶界面不显示回复文本或生成图像。

实际使用必须先获得 Apple 的 `com.apple.developer.carplay-voice-based-conversation` entitlement，并在 PrivateCarPlay 配置中使用匹配的 provisioning profile。授权尚未有公开获批记录；亦没有已验证的车机渲染、车辆音频路由和锁屏测试。历史 8 项框架测试使用合成信令/媒体验证原生对象和操作路径，不连接真实车机或打开麦克风。

参考 [CarPlay 授权申请](docs/CARPLAY-REQUEST.md)、[测试说明](docs/CARPLAY-TESTING.md)。请勿在驾驶中进行调试或分心操作。

## 架构与安全边界

```mermaid
flowchart LR
    Watch[Apple Watch] <-->|Opus / SRTP 语音| Dot[既有 ChatGPT Dot]
    Watch <-->|加密配对、头像与所有权交接| Phone[iPhone]
    Phone <-->|账号、会话与信令| Dot
    Car[CarPlay] <-->|操作及状态| Phone
    Phone <-->|iPhone / CarPlay 语音| Dot
```

WatchConnectivity 负责头像、配对与语音所有权交接，不转发麦克风音频。手表初次设置使用设备密钥及 X25519/HKDF-SHA256/AES-GCM 加密，绑定接收端、账号、Dot 配对与所有权代次；手机记录授权后再回复。手表随后自行完成发现、信令及媒体连接。日常通话不需要部署中转服务器或长期运行 Mac。项目不会自行执行 Dot 的工具载荷或替代用户审批；历史上仅有合成连续性标记的用户确认，不代表其他集成均可用。

官方「使用 ChatGPT 继续」目前只有身份认证/PKCE 基础，并未取得既有 Dot 的正式访问授权。身份 token 或普通 API Key 不是既有 Dot 语音/会话权限。请参阅 [认证边界](docs/AUTHENTICATION.md)、[私人 Safari 登录设计](docs/PRIVATE-BROWSER-SETUP.md)、[公开发布条件](docs/BETA-PUBLICATION.md)；这些文档部分描述的是旧版本实现。

## 开发、构建和测试

从上述克隆、下载并校验依赖后的目录，可使用 XcodeGen 生成工程并构建模拟器版本（不需要个人签名）：

```sh
xcodegen generate
xcodebuild -project DotWatch.xcodeproj -scheme DotPrivate \
  -configuration Private -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO build
```

也可直接使用已提交的 Xcode 工程，省略第一行。模拟器可预览界面及测试合成音频路径，但不证明 Apple Watch 真机通话、登录或后台网络正常。

```sh
swift test
swift test --package-path Probes/WatchAudio
swift test --package-path Probes/DirectWatch
swift test --package-path Packages/DotAuth
node --test Tests/PrivateSafariTests/session-reader.test.cjs
```

需要相应 Swift/Node.js 工具链及依赖。10 月历史验证记录包括根测试 46 项、音频测试 20 项、传输测试 10 项（其中 600 秒为虚拟时间）、登录测试 8 项、Safari 模拟测试 8 项、CarPlay 框架测试 8 项。以上是过往版本记录，并非本中文提交的重新执行结果。实际账号连接探针仅在明确授权并使用本人本地登录时运行；通常无需运行探针即可安装。

### 界面截图（历史模拟器截图）

下图是原项目 Xcode 模拟器实际捕获的演示界面，保留截图来源，可能仍显示旧版本英文，而非 12 月汉化版截图。演示模式（`--readme-demo`）使用紫青色示例头像，不访问账号、不启用语音及交互；`--readme-setup` 可显示登录说明。真实设备使用账号头像缓存。

| iPhone | Apple Watch |
| --- | --- |
| <img src="docs/screenshots/iphone.png" width="300" alt="历史 iPhone 模拟器 Dot 演示界面"> | <img src="docs/screenshots/watch.png" width="240" alt="历史 Apple Watch 模拟器 Dot 演示界面"> |

<img src="docs/screenshots/safari-setup.png" width="300" alt="历史 iPhone 模拟器 Safari 登录说明界面">

参见 [截图生成方法与来源](docs/SCREENSHOTS.md)。无实际 CarPlay 车机截图。中文截图如需更新，应重新构建后以模拟器演示模式截取，不要展示真实账号和头像。

## 隐私、许可与发布

- 扩展仅在用户主动点击连接后读取自己的当前会话访问令牌和账号 ID；正式凭据存放于 iPhone 和手表设备专用钥匙串，当前 Safari 临时交接也使用共享访问组的设备钥匙串条目。不会复制密码或刷新令牌；临时凭据交接应清除。离线手表的退出/撤销可能延后至连接恢复，需立即失效时应在官方账号侧撤销相关会话。
- 头像及凭据按配对/账号检查；更换账号前先退出登录并等待同步。请勿提交签名资料、凭据、真实头像、录音、账号或设备标识、私有构建目录。旧版本还保留受控 Mac 诊断导入路径；仅适用于本人授权的调试，不是用于共享会话的安装方式。
- 手表「通话记录」包含真实对话文本，保存为 Application Support 下的本地 JSON，并有首次解锁后的文件保护；本地列表不主动同步至 iPhone。当前记录目录不按账号划分，且未见退出登录时自动清理历史的逻辑。转让设备或换号前请主动删除不应保留的记录；不要将通话记录当成无内容诊断报告。服务端仍会处理语音与会话，且本地删除不等于服务端删除。
- 诊断 JSON 设计为状态标签、计数器和释放标志，而非录音或完整会话文本。公开故障报告前务必脱敏。模拟器演示模式不访问账号。
- 原始项目代码、文档使用 [MIT 许可证](LICENSE)，外部依赖分别遵循其自身许可证；手表某传输依赖的授权信息仍不明确，下载依赖不等于取得再分发权。分发二进制前须单独审查第三方许可、OpenAI 服务及 Apple 分发要求。[第三方声明](THIRD_PARTY.md)、[公开仓库隐私规范](docs/PRIVACY.md)。

本项目面向个人实验与开发验证；不承诺服务可用性、账号权限、录音/转写完整性或任何平台的正式发布。
