# Apple Watch 拨号与挂断延迟

## 当前固定版

[第 25 版](BUILD-25.md) 固定使用系统音频激活后启动 UDP 的流程。下文第 24 版及更早的对照步骤仅用于解读历史记录。

## 拨号

手表亮屏、应用在前台且已取得通话权限时，可以提前查找 Dot 并核对会话。身份预查只读。第 14 版 Edge 模式在核对完成后可以另发一次上下文准备请求。两者都不会申请麦克风、分配通话或连接语音。结果仅存内存，从启动算起 15 秒内可用一次。进入后台、重新同步、交还权限或仍有待释放通话时不复用。点呼叫时会重新检查钥匙串、配对、授权版本和凭据。预查过期或发生临时网络故障时可重新验证一次。创建请求仍须通过服务器鉴权。

第 9 版可以同时核对 Dot 和会话。iPhone 在「刷新连接和头像」中成功验证后，5 分钟内同步登录可额外加密传送会话编号。手表也能使用本机刚核对过的编号。这条提示只在内存中有效 5 分钟，按凭据、授权版本和配对信息隔离。重新同步、撤销授权或移交时清空。使用提示仍须重新查找 Dot 和核对会话，两项都通过才继续。会话变化时按最新编号重新检查。没有提示时先查找 Dot，再核对会话。无需每通都连接 iPhone。

第 10 版在同一前台窗口内还会准备一次性的本机证书和 SDP，尚未联系语音服务器。表盘快捷入口在应用可用后让出一次界面更新，取消固定的 500 毫秒等待，保留 CallKit 对启动时暂时拒绝的重试。iPhone 正在刷新时，「重新连接手表」最多等这次刷新 6 秒再检查是否可用。已有授权时自动刷新头像不会重新同步登录。手表独立拨号不等待手机。

旧模式下，系统通话、静音音频和证书准备可以和身份校验并行。检查通过后才创建服务端通话。手表同时请求接入（attach）并连接音频。传输层验证对端并建立媒体和事件通道后，收到的有效语音即可播放。此时麦克风仍保持静音，不向外发音频包。服务器确认接入且通道健康后，手表才按照用户的静音状态启动发送。接入失败会停止播放并清理通话。

创建和 attach 保持原超时，不自动重发创建请求。常规请求使用临时会话和 `.responsiveData`。系统决定是否复用连接和如何调度请求。

## Edge 为什么点一下就能通

在 Edge 新开已登录 Dot 页面，保持「发起通话」未按下，Network 面板的单次观测如下。起点来自页面加载时间，耗时取网络列表，受界面显示精度影响。

| 页面加载后 | 请求 | 结果 | 耗时 |
| --- | --- | --- | --- |
| 2.58 秒 | POST `aeon/prepare` | 202 | 2.13 秒 |
| 2.72 秒 | POST `/realtime/v1/voice/connections` | 201 | 308 毫秒 |
| 3.05 秒 | POST 上一路径下的连接编号 | 200 | 154 毫秒 |

预连接请求中可见 Dot 标识和 WebRTC 音频 SDP。服务端返回了 SDP、连接编号、通话编号和到期字段。子请求路径使用连接编号，两次返回的连接编号与通话编号分别相同，展现的 SDP 片段一致。约第 3.20 秒已收到第二次响应，`prepare` 则到约第 4.71 秒才完成。这说明网页能在点击前并行准备，不能用这组数字表示点击到双向通话的时间。其他加载也出现过仅观察到 `prepare` 的情况。

[OpenAI 的 Instant Connect 说明](https://developers.openai.com/api/docs/guides/voice-webrtc)介绍了公开的 `/v1/live/connections`。客户端可以先准备 SDP，把服务端应答留到用户开始通话时再启用。连接票据与会话编号分离，带编号的子请求可用于更新票据。Edge 的现象与这一机制相符。网页使用的私有接口与公开接口不同。未使用票据的回收方式和后台服务耗时仍需验证。

### 第 11 版短测

Edge 在另一次页面加载时用 179 毫秒创建连接，再用 147 毫秒更新。点击呼叫时，对同一连接编号的请求用时 235 毫秒，仍返回原来的连接和通话编号。筛选到的语音 HTTP 请求里没有旧的创建或 attach。首次检查时已出现挂断按钮，第二次检查时页面显示通话中。这是一次短测，235 毫秒仅为更新请求的时长，不能代表已经听到声音。

网页挂断时用预连接返回的 `call_id`（`live_` 前缀）访问原 Dot 的 STOP 路径，携带 `client_duration_ms`。一次短通话中请求用时 572 毫秒，等首字节约 571 毫秒，结果 404，表示找不到通话或路由已过期。不能据此推断一次完成对话后的关闭耗时，也无法判断服务端是否完成所有清理。第 10 版两通平均双向就绪 11.847 秒，创建与 attach 合计 9.757 秒，挂断确认 9.830 秒，STOP 两次都返回 200。

### 第 12 版会话激活

第 11 版两次真机通话在点击后 2.606 秒和 2.440 秒完成传输连接，随后各等约 10 秒超时。两次发送的音频包都为零。每次各有一个事件被归入 other，无法还原其类型。两次 STOP 均返回路由不存在的 404。

[WebRTC 指南](https://developers.openai.com/api/docs/guides/voice-webrtc)说明了准备票据与启动 ICE 的区别。[服务端控制指南](https://developers.openai.com/api/docs/guides/voice-server-controls)说明了服务端负责启动时，客户端可能看不到公开协议的启动事件。两篇指南都没有规定 Dot 私有的激活格式。以下细节来自 2026-12-21 查阅的 [ChatGPT 网页客户端](https://chatgpt.com/cdn/assets/startup-v2/optimized/assets/async/414771.7a42c0e8a6.js)，该版本的静态资源可能下线。没有记录用户实际通话的数据通道正文。

- 网页可让已准备和新建的两个 WebRTC 对端并行尝试，选定可用通道后才发送激活消息。普通拨号在通道打开时发送。手表沿用单一对端，保留已有的预连接和更新流程。
- 发送一次 UTF-8 文本帧。外层类型为 application.event，内层 event.type 为 application.call.bootstrap，event.app 和 event.app_prewarm 沿用同一次申请的设置。手表只使用已经核对的 Dot 资料里可用的语音偏好，缺失时省略。普通主动拨号省略 call_reason。无需发送公开协议的 session.start。
- 网页从 session.warmed.session_id 取得通话编号，并与 session.started 中的 session.id 核对。手表额外要求两者与已登记的 HTTP call_id 一致。预热可以早于本机收到通道打开通知。只有传输健康、已发激活、两次编号匹配且授权仍有效，才按用户静音状态启用音频。application.bem.attached 独立计时。用户挂断时先关闭采集，再通过同一通道发送 application.call.user_hangup，保留独立的 HTTP STOP 和限时关闭。
- 在诊断里分别看 edge_bootstrap_sent、session_warmed_received、session_started_received、edge_thread_attached、voice_ready 和 edge_hangup_sent。发送时间只代表本机提交。edge_warm_timeout、edge_start_timeout、edge_invalid_session、edge_preparation_changed 和 edge_session_mismatch 区分未预热、未启动、服务器拒绝和编号不一致。诊断只保存固定名称和计时。

### 第 13 版拨号和关闭

第 12 版实测两次会话均启动，首次 STOP 都返回 200。直接拨号 16.745 秒中，查找 Dot 耗时 9.821 秒。第二次预连接后拨号 5.254 秒，更新请求耗时 2.754 秒。两次挂断确认分别用了 3.808 秒和 12.516 秒。第二次的 TLS 握手用了 9.468 秒，请求发出后等待首字节用了 1.560 秒。这个样本只能定位等待阶段，不能推断具体网络原因。

- 手表在前台没有本地会话提示时，会尝试向可达的 iPhone 请求近期核对过的加密会话提示。只读取已有授权。iPhone 的回复绑定本次请求、凭据和授权代次。预查继续在手表执行。手机先回复时可以并行核对，手表先查到 Dot 时即按本机结果继续。`foreground_hint` 记录请求状态，`identity_mode` 的 `phone_parallel` 表示使用了本次手机提示，`phone_changed` 表示提示与查找结果不同，已按新会话核对。`identity_timing` 中新增 `primary_` 和 `thread_` 开头的网络阶段耗时与复用标记。只记录被本次拨号采用的核对结果。
- 直接拨号取得有效新票据且剩余至少 5 秒时，记录 `edge_fresh_ticket` 并直接建连。手动预连接先生成本地备用对端。点击呼叫后，原对端建连与使用备用 SDP 的刷新请求并行，记录 `edge_overlap_start`。200 要求原连接编号、通话编号、应答全部匹配。201 要求新连接和新通话编号，丢弃原对端和收件箱，使用本次刷新的备用对端，记录 `edge_replacement_start`。剩余不足 5 秒的票据先更新再连接，记录 `edge_refresh_first`。5 秒是本机的保守选择。只有经核对的一个通道能发一次激活，激活前收到的启动通知不能开启麦克风。
- 比较 `edge_refresh_start`、`edge_refresh_done` 和 `transport_ready` 的时间，重叠部分只计一次。首个有信号的输入包与已播放完的输出块分别记录 `first_mic_signal_packet` 和 `first_playback_signal_completed`。以约 -46 dBFS 的均方根阈值区分近静音，只能说明检测到信号，无法确认语音内容。`edge_attachment_observed` 记录是否收到匹配的会话绑定事件。`rtp_before_session` 和 `jitter_overflow_before_session` 单独统计激活等待期缓冲的包和溢出量。诊断不记音频、原始事件、标识符和文字正文。

### 第 14 版首次拨号、上下文和首声

第 13 版的一次直拨在 27.436 秒结束，尚未分配语音通话。第二轮查找在 26.003 秒才开始，iPhone 也报告过查找 Dot 超时。预查被拨号接手后，旧的过期计时器被取消，等待中的请求仍能跑到系统网络超时。旧日志没有保留首轮失败的分段耗时，无法确定首轮具体的网络瓶颈。

第 14 版手表为整轮 Dot 和会话身份核对设置 4 秒预算。拨号接手预查时保留原过期时刻。过期或临时网络故障允许一次独立连接复查。两轮连续超时的身份等待预算约 8 秒，实际时间还受系统调度和取消收尾影响。身份不匹配、授权被拒绝、主动挂断不会触发网络重试。`identity_retry`、`identity_wait_start`、`identity_retry_start` 和 `identity_read_done` 用来核对执行路径。iPhone 查找 Dot 超时可另试一次。收到会话提示请求而没有最近核对记录时，iPhone 可在 2 秒预算内只读核对。手表先完成查询就继续，不等手机。

#### 网页预热

依据 2026-12-21 查阅的 ChatGPT [房间选择](https://chatgpt.com/cdn/assets/startup-v2/optimized/assets/903884.4ddb6bb005.js)和[上下文预热](https://chatgpt.com/cdn/assets/startup-v2/optimized/assets/async/566180.8572e5973c.js)代码，网页通过个人 Dot 的 `messaging_room_id` 定位房间，独立发起无正文的 `POST /backend-api/messaging/rooms/{room_id}/aeon/prepare`。它还可以并行加载消息、订阅房间、按响应中的过期提示更新缓存。网页脚本是实现证据，私有接口可能变化。

手表只在 Edge 模式、已获手表授权且核对了主 Dot 和当前线程后预热。亮屏前台可提前开始，拨号时没准备过则与建连并行。资料缺少房间时只读查询 `/tbo/by-thread/{thread_id}`，核对 Dot 和主线程后才使用已有房间。跳过共享、托管、被暂停或无法确认的房间，不创建房间，不读取聊天记录，不保存准备令牌。相同授权和房间在同一前台周期内 30 秒内去重。预热失败不会阻止拨号。查看 `context_prepare` 中的 `source`、`outcome`、`status`、`elapsed_ms` 和相对点击呼叫的起止时间。负值表示提前发生。202 只证明服务器接受了请求。

#### 接通后约 3 秒的等待

第 13 版两次成功通话的首个播放块分别在接通后 78 和 100 毫秒完成，首次超过有效音量阈值的块在接通后 3.212 和 3.394 秒完成。第二通会话绑定通知在拨号后 9.280 秒才到，晚于首次有效声音的 7.044 秒。手表没有等待该通知。[网页语音代码](https://chatgpt.com/cdn/assets/startup-v2/optimized/assets/async/414771.7a42c0e8a6.js)中的三秒设置分别用于[语音活动检测](https://chatgpt.com/cdn/assets/startup-v2/optimized/assets/async/457421.807f760ec9.js)的启动缓冲和持续连接统计。未发现扬声器固定等待三秒的逻辑。

第 14 版边解码边检查开头积压的近静音块。只有到达至少 180 毫秒且所有采样绝对值都小于 0.0005 的开头块允许跳过，一旦有采样超过或达到阈值就永久停止跳过。以 20 毫秒一包、虚拟时钟、接通后第 1 秒才到达合成音为条件，按两次的 231 包、40 包暖场流量重放。旧版预计第 1.997 秒、1.817 秒播放完首个有效块，新版均为 1.180 秒。这只能估计本地缓冲影响。没有旧版音频内容或逐包时间，不能推断实际服务器用了多久。

| 从哪个事件到哪个事件 | 能判断的阶段 |
| --- | --- |
| `voice_ready` 到 `first_signal_packet_received` | 首个有信号的解码块所对应的包何时到达本机，可能早于接通。包含远端等待和网络传输 |
| `first_signal_packet_received` 到 `first_signal_decoded` | 本机等会话放行、收件箱、重排序和解码 |
| `first_signal_decoded` 到 `first_signal_scheduled` | 音量处理和准备播放 |
| `first_signal_scheduled` 到 `first_playback_signal_completed` | 播放队列和输出回调，结合 `first_signal_queue_frames` 查看 |

`startup_silence_skipped_frames` 除以 48000 是跳过的音频秒数，实际省时还取决于数据到达节奏。音量阈值不判断内容。没有相应事件时保留缺失，不能按零耗时计算。

### 第 15 版首次激活和开场声音

以下均为此前手表测试。从 HTTP 返回新票据到发送激活消息的间隔包含建连和手动预连接时等待点击的时间。

| 版本 | 直拨票据到激活 | 直拨激活到启动 | 预连接票据到激活 | 预连接激活到启动 |
| --- | ---: | ---: | ---: | ---: |
| 12 | 1.331 秒 | 4.343 秒 | 7.834 秒 | 0.582 秒 |
| 13 | 0.940 秒 | 4.383 秒 | 9.281 秒 | 0.459 秒 |
| 14 | 0.890 秒 | 5.032 秒 | 9.201 秒 | 0.471 秒 |

第 12 版直拨也更新过票据。三次直拨从分配结束到收到启动事件分别用了 5.674、5.323、5.922 秒。预连接时新票据在激活前已经存在更久。结果与服务端在分配后需要准备时间相符，未证明有固定倒计时，也不能排除首次通话和后续通话的差异。手表没有为激活增加人为等待，也不会在未点击时分配语音连接。

- 查看 `activation_ms` 中的 `ticket_to_bootstrap`、`ticket_to_started`、`bootstrap_to_started`、`started_to_handled` 和 `handled_to_voice_ready`。HTTP 201 换票后按新票据算。缺少事件则省略对应时间。
- `transport.wire.activation_dtls` 以本机开始发激活为零点，记录前 64 条出站和前 64 条入站 DTLS 应用记录的计数、首次收发、本机发送完成及会话启动时间。传输层控制包也可能在内。首个入站记录无法证明服务端已经处理激活消息。对照 `first_event_after_bootstrap` 和 `session_started_received` 判断等待发生在哪一段。
- 第 14 版第一通在激活前收到 261 包，50 包重排队列丢了 211 包。第 15 版一边等待一边解码。开头近零的音频直接跳过。其余仅在内存中保留最多 10 秒，核对两次会话编号和本机授权后才开始播放。保留开场语音内部的停顿，开场之后若积压了连续近零音频，保留约 120 毫秒尾音。中断和结束时清空。麦克风仍须通过原有校验。
- 用 `pre_enable_decoded_frames`、`pre_enable_signal_frames`、`early_signal_packet_received`、`opening_discarded_signal_frames` 及 `first_playback_signal_completed` 判断声音是提前到达、丢弃、播放还是始终未检出。合成 Opus 测试将测试音放在旧版会丢的 211 包内，检验整段音频未提前播放且信号帧全部保留。没有历史音频，无法断言上次丢包里含有语音。

#### iPhone 主动同步和挂断

iPhone 刷新成功且手表持有匹配授权时，向已配对手表发布加密的短期会话提示，手机同时可预热核对过的个人房间。系统保存最新密文，手表可达时另即时发送一份。签发时间、配对授权和双方已有的凭据共同限制提示。最多有效 5 分钟，重复送达不会续期。不会传送登录凭据、切换通话所有权或自动拨出。两台设备均可独立请求房间预热，HTTP 202 只表示受理。

手机查 `watch_hint_push`、`watch_context_prepare` 及时间。手表待机诊断查 `phone_push_receipt`，通话查 `phone_push`、`identity_hint` 和 `identity_mode`。收到提示和实际使用分开记录。主动提示在拨号前被选用时来源为 `phone_push`，核对期间由手机先提供的提示可显示 `phone_parallel`。手表仍向服务器核对当前身份和会话。

接通后同一 URLSession 向 STOP 所在站点根路径发一次无凭据、无正文的 HEAD，最多等待 3 秒。挂机直接取消未完成的预热，不等待它。对照 `stop_pool_warmup` 与实际 `call_stop` 的 `reused_connection`、`tls_ms` 和 `wait_first_byte_ms`。系统负责复用，HEAD 收到响应不能保证 STOP 复用。

### 第 16 版自动预连接、首声和挂断复用

第 15 版直拨的身份核对来自实时查询。手表收到了 iPhone 的加密提示，但没有可直接接手的前台预查。此前预查到期后需等下一次界面状态变化才能重新启动。旧日志无法区分当时根本没开始、过期还是被取消。第 16 版在持续前台空闲时允许约 15 秒后再准备一次只读查询和本地对端，不循环申请语音连接。查看 `preflight_at_start`、`identity_source`、`identity_hint`、`identity_mode` 和 `identity_retry`。

在手表打开「自动预连接」后，亮屏前台且授权有效才会提前申请一张语音连接票据。默认关闭。已开启时每次符合条件的前台访问最多自动申请一次，取消或过期后不会原地重试。可在准备中直接点呼叫，表盘快捷拨号也能接手同一申请。未点击前不启动系统通话、音频设备或语音传输。收到呼叫操作后才开始准备静音音频，收到匹配的远端启动确认并复核授权后才能发送麦克风声音。授权过期、离开前台、转暗、取消、移交均沿用已有释放机制。正在分配时等待可用编号，结果不明时保留待处理记录。

[网页客户端语音代码](https://chatgpt.com/cdn/assets/startup-v2/optimized/assets/async/414771.7a42c0e8a6.js)在数据通道打开后提交一次 `application.call.bootstrap`，收到远端音轨就尝试 `playOutput`。本次查阅的脚本没有显示用于问候的额外 `response.create`。不同版本和服务端逻辑可能变化。手表继续只发一次激活。播放前连续的近零块即使刚到也跳过，首次有采样绝对值达到 0.0005 后保留后续停顿。对照以下诊断判断首声延迟。

- `first_packet_after_ready` 记录接通后新到的第一个音频包，可能只有静音。`post_enable_leading_silence_frames` 是启用后略过的开头近零采样数。除以 48000 得到音频时长，不能直接视作节约的时间。
- `first_output_audio_event`、`first_output_item_event`、`first_input_activity_event` 和 `first_response_done_event` 是可选事件的固定类别。看不到某个事件不等于没有声音。`first_signal_packet_received` 和 `first_playback_signal_completed` 分别用于定位有声包到达与播放完成。
- `automatic_prepare` 标记自动申请，`explicit_prepare` 标记手动申请，`dial_during_prepare` 表示就绪前已点击。自动预连接沿用 `tap_prepare` 作为准备零点，并标注 `auto_prepare_start`。比较点击后速度始终以 `tap_call` 为零点。

「挂断连接预热」默认打开。第 15 版根路径 HEAD 返回 200 后两通都没有复用。第 16 版接通约 1.5 秒后，用与 STOP 相同的 URLSession、认证和网络服务类型，向已有的 Dot 主资料接口做一次限时三秒的只读 GET。结果仅用于计时，不改身份，不重试，挂断时取消未完成的预热。`stop_pool_primary` 与身份查询分开记录。以 `call_stop.reused_connection`、`tls_ms` 和首字节等待实测为准。关闭开关可做对照。

### 第 17 版预连接的有效期

[OpenAI WebRTC 指南](https://developers.openai.com/api/docs/guides/voice-webrtc)的 Instant Connect 支持先准备本地连接和票据，保存应答，在用户开始通话时再应用应答。ICE 连通性检查会激活票据。[服务端控制指南](https://developers.openai.com/api/docs/guides/voice-server-controls)也将票据准备、刷新和建立连接区分开。公开接口允许按 `expires_at` 临期刷新，须重发 offer 和完整设置。手表遵循这个生命周期。公开说明针对 `/v1/live/connections`，不能据此推定网页私有接口的授权、计费、兼容性或 Dot 的开场行为。

[本次核对的网页脚本](https://chatgpt.com/cdn/assets/startup-v2/optimized/assets/async/414771.7a42c0e8a6.js)中，`cacheTicket` 命中未过期且设置相同的票据时直接返回。设置变化时请求更新，刷新时遇到过期票据会丢掉原连接，重新准备。没有找到固定时间间隔的续期依据，初次加载连续两次请求也无法证明定时续期。点击时，网页可让原连接的激活和备用连接的刷新竞争。手表也会并行执行，但会等刷新响应，确认要激活和最终释放的编号后才发一次启动消息。200 沿用原连接与应答，201 使用提交本次 offer 的对端及新应答。

手表端使用以下试验参数，后续用实测校准。

- 从开始准备算起，亮屏前台最多等待 45 秒。原来的 15 秒是身份核对结果的有效期。过了 15 秒仍可保留服务器票据，使用前要重新核对 Dot、会话、音色和授权。点击后可以边准备静音音频边重新核对。未点击时不开麦、不启动 ICE、不发送激活消息。
- 票据将在本次窗口内到期且剩余超过 1 秒时，最多在临期前约 5 秒刷新一次。刷新前重查过期身份。刷新时点击会保留一次拨号操作，必须等到有效结果。失败或取消走释放流程，不循环申请。窗口到时停止接受点击，已发出的分配请求仍须等结果，以便释放正确的通话。
- `ticket_remaining_ms` 和 `renewed_remaining_ms` 是准备和刷新后观测到的剩余寿命。用 `waiting_renewal` 区分无需刷新、保留、换票和失败。等待中换票后，从 `waiting_refresh_done` 重新计算票龄。点击后的 `edge_refresh_start` 属于拨号验证，和待机续期分开统计。
- `VoiceDiagnostics/preparation.json` 保存最后一次准备，`preparation-history.json` 保存此前最多九次。相同准备的进展、取消、拨号、释放和重试覆盖同一条。看 `reservation_outcome` 和 `stop_outcome` 区分未使用与已拨号。真实通话仍有独立的十条记录，汇总时不要重复计算。
- 第 15、16 版共五通未观察到挂断预热请求带来的连接复用。第 17 版停发该额外请求，移除开关，保留 STOP 确认、超时重试和待释放保护。

### 第 17 版接通后没有声音

第 16 版第二通在接通后等待约 12.5 秒，收到了音频包，但解码后全部落在开头近静音范围，播放器排入零帧。麦克风有采样、编码和发送。旧统计只表明没有达到约 −46 dBFS 的音频块，无法据此断言环境安静、识别了谁或推断远端收到的音量。

[官方 Live 对话指南](https://developers.openai.com/api/docs/guides/live-conversations)建议需要主动问候时在会话创建时给出开场指令，接通后保持输入音轨，包括静音。即使这样也不能保证模型先说话。没有找到普通 Dot 网页呼叫需要额外开场命令的证据。手表不会代发语音、消息或问候指令。接通约 4 秒后，若收到静音或微弱回传、麦克风未静音且已发包、未观察到明显输入活动，手表会提示可以先说一句。

- `opening_audio_checked` 标记首次检查时刻。`opening_audio_levels` 和 `opening_output` 保留当时的累计统计。`quiet_prompt_shown` 记录提示。对比结束时的 `audio_levels`、`output_state`，区分开头安静和全程无声。
- 按 `captured`、`resampled`、`encoder_input`、`sent_opus_check` 逐段比较输入。最后一项用独立解码器本地检查发送成功的前 750 个未静音包，约 15 秒，不能证明服务器已收到或识别。下行按 `received_after_ready`、`scheduled` 和播放完成回调判断，回调不能证明佩戴者听到了声音。原始采样帧数需按设备采样率换算。
- `nonzero_frames` 是非零样本数。`above_quiet_frames`、`above_signal_frames` 分别统计均方根音量达到约 −66 和 −46 dBFS 的整块帧数。另存峰值和最大分块均方根，数字全零时省略分贝。统计无法区分本人、旁人和噪声。音频诊断不保存录音。

### 第 18 版身份复核、静音对照和离开前台时的释放

第 17 版两次预连接在收到应答时，票据剩余寿命均接近 5 小时。第一通就绪后等了 22.542 秒，点击后复核身份花了 2.846 秒，音频就绪后还等了 2.159 秒。第三通就绪后等了 6.424 秒，点击后 2.827 秒接通、4.693 秒播放首声。三通从接通到首声合计 6.275 秒，其中 6.043 秒在等有效声音包到达。这些数据只描述这次实测。

#### 身份和拨号

- 亮屏前台预连接时，在身份核对结果满 15 秒时最多主动复核一次。距下次换票或结束等待不足 4 秒时不抢占该时间。复核仅查询 Dot 和会话，不延长 45 秒的准备上限。复核期间点击会合用这次查询。检查账号、会话、音色和授权，发现不一致即停止。网络暂时失败保留旧到期时间，点击或换票时仍须重新验证。结果再次过期后不循环预查。
- 以 `idle_identity_start`、`idle_identity_done` 和 `idle_identity_check` 区分提前完成、点击后合用和失败。若点击后仍有 `edge_recheck_start`，核对是否旧结果已过期。待机身份复核与 `waiting_renewal` 票据续期独立。
- 已有录音权限时，Edge 直拨并行准备静音音频和申请新票据，用 `direct_audio_overlap` 标记。首次权限提示沿用原流程。收到有效授权、完成系统音频准备之后才激活。原连接和备用连接验证仍按最终服务器结果选择一个，避免重复激活或丢失关闭目标。

#### 接通前发静音包

[网页语音脚本](https://chatgpt.com/cdn/assets/startup-v2/optimized/assets/async/414771.7a42c0e8a6.js)中，音轨接入、放行输入与会话启动是分开的步骤。部分路径将 WebRTC 就绪与会话启动并行等待，另一些还要满足额外条件。仅凭脚本不能断定某次 Edge 呼叫发送了哪些包，也不能证明静音会让服务端提前开场。

手表 Edge 模式的「接通前发静音包」默认开启，可在拨号前关闭作对照。仅在用户已点击、已提交激活、传输健康且预热编号匹配后，等启动确认期间，每 20 毫秒最多发一帧固定的 Opus 静音，最多 500 帧。这个分支不读取麦克风。启动确认、挂断、会话拒绝或连接故障会停止该路径。没有代发问候或用户消息。用户的声音仍须等两次编号匹配并复核授权后才能发送。

- 用 `startup_silence_enabled`、`first_startup_silence_sent`、`startup_silence_packets` 确认试验。启动事件过早时可能发零包。`startup_silence_failed` 表示已停用本通试验。总发送数包含这些包，`sent_after_ready_packets` 单列接通后的包数。
- `lead_in_before_enable`、`lead_in_after_enable` 按解码时的音频放行状态分别统计开头近静音块，首次超出近零门槛就停止各自的统计。区分与固定静音载荷完全相同的包、其他小包、大包及空解码。无法由包长推断服务端是否开始生成语音，诊断不保存音频载荷。

#### 回收未使用票据

准备期间离开前台或取消时，已登记且没有进行中分配或换票的空闲票据可立即发出 STOP，记录 `idle_stop_dispatched`。在途分配要等最终编号登记。使用 watchOS 的 `performExpiringActivity` 为收尾争取短暂执行时间，系统有权拒绝或提前结束。用 `release_activity_requested`、`release_activity_started` 和 `release_activity_expired` 配合 `server_stop_confirmed`、`stop_outcome`、`cleanup_done` 判断。请求发出不能当作关闭确认。分别记录服务器结果与最终收尾，最后一条诊断写入完成后结束后台活动。保留未确认的释放目标和原有重试保护。手表就绪快照中的 `voice_journal_state` 仅反映采样时本机待释放记录的状态，不能代替服务器回执。

重启后，只有在钥匙串中存在已知的 Live 关闭目标、当前账号与 Dot 及手表授权相符，且最近的准备记录比最近通话更新，显示退出时正在关闭、未点呼叫、没有语音包和待确认换票时，才自动尝试回收。没有任何实际通话记录时也可检查独立的准备记录。关闭目标只来自钥匙串。启动时不会恢复麦克风或接续旧通话。恢复结果单独保存到 `VoiceDiagnostics/preparation-recovery.json`，避免覆盖原始通话和预连接记录。无法确认的目标仍按原流程保留。

### 第 24 版 UDP 启动时机对照和短通话挂断

第 23 版两通从启动 UDP 到就绪分别用了 1.413 和 1.847 秒，都曾进入 `waiting`，报 POSIX 50（ENETDOWN），随后恢复。旧日志没有记录在这个状态里停留了多久。[Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos) 说明 watchOS 对低层网络有使用条件，进行中的 CallKit 语音通话符合条件。仅凭错误码无法断定系统在等音频激活。

按第 23 版的 `edge_activate_start` 加上 UDP 建立时长估算，点击后约 1.51 和 1.92 秒 UDP 就绪。系统音频已激活的 `callkit_ready` 分别出现在 0.663 和 0.522 秒。两通在这个标记之后仍有约 0.85 和 1.40 秒才就绪。这段时间可能包含网络路径恢复或过早启动后的重新准备，旧版无法区分。

两组使用相同的预连接、身份复核、换票及挂断流程。已有可复用票据、允许并行建连并收到系统拨号许可时，按 `udp_trial` 自动轮换。

- `A_performed` 沿用第 23 版。系统处理拨号动作后，完成本地检查就启动 UDP。
- `B_activated` 同样提前准备通道，等 [CallKit 的 didActivate 回调](https://developer.apple.com/documentation/callkit/cxproviderdelegate/provider%28_%3Adidactivate%3A%29) 确认音频已激活再启动 UDP。已经激活就立即启动。

实际启动才保存下一组，重开应用后继续轮换。自动准备、普通直拨和未发起 UDP 的取消不消耗轮次。分析时跳过 `unassigned`、换票和未接通的样本。若 A 组实际启动时音频已经激活，这一对也不能用于判断早启动是否有效。

用同一网络，在每通开始前让通话页先准备好，再放下手腕约 30 秒。抬腕后尽快点呼叫，接通约 6 秒后点挂断。第一对先看现象，重复一对观察是否稳定。

先比较 `udp_timings_ms.tap_to_udp_ready` 和从点击到 `voice_ready` 的总时间。延迟启动可能缩短套接字等待，却不缩短用户等待。用 `socket_minus_activation` 的正负确认启动先后。再看 `udp_waiting`、`udp_outside_waiting` 和 `last_wait_exit_minus_activation`。在 `transport.wire.udp_startup.events` 中，`system_path` 反映系统网络路径，`udp_path` 反映该连接的路径。事件相对 UDP 启动计时，负数代表启动前。记录到首次就绪、失败或取消为止，仅保留状态、接口类别、错误码和时间。没有路径回调时保持未知。

如果系统路径已可用，只有 A 组等待且多次在音频激活附近恢复，才支持启动时机影响等待的推测。若两组都要等系统路径恢复，优先检查唤醒后的网络恢复。UDP 就绪之后的 ICE、DTLS 和会话激活另算。

第 23 版两次挂断前，距最近一次成功的 HEAD 分别约 1.204 秒和 0.075 秒，只有后一次复用。样本不足以推算服务器空闲超时。第 24 版从双向就绪起等 2.2 秒再发首次同源匿名 HEAD，成功后间隔 650 毫秒。总计最多 5 次，满 10 秒不再发起新请求，遇到失败、拒绝或挂断即停。挂断无需等待 HEAD。用 `warmup_number`、`previous_voice_gap_ms` 和 STOP 自身的 `reused_connection`、`before_send_ms`、`wait_first_byte_ms` 对照，另看是否重试及服务器确认耗时。

本机 HTTP/1.1 回环对照把空闲超时设为 950 毫秒，HEAD 响应耗时设为 450 毫秒，分别在 3.946 秒、6.369 秒发出模拟 STOP。第 23 版策略复用 0/2，第 24 版策略复用 2/2。两组均由客户端事务指标和测试服务器连接记录交叉核对。真机连接复用和网络耗时需要另测。

### 第 23 版默认预连接、并行复核与挂断连接复用

手表打开通话页以及正常通话挂断确认后自动准备一次。首页和表盘入口都使用 Edge 路径，优先接手已有准备。界面移除预连接、Edge 模式和静音包的实验选项与提示。第 22 版两通均关闭了启动静音包，第 23 版沿用关闭状态。重新绑定和麦克风测试可主动释放未拨出票据。通话记录、正常的通话状态、静音按钮、挂断和必要的失败重试仍可用。

第 22 版第一通点击时唤醒复核还要 1.761 秒，点击到开始建通道用了 1.794 秒。第 23 版在有录音权限且用户确认拨号时，等待本次 CallKit 启动许可，检查当前连接、票据期限、钥匙串归属与授权。通过后允许原通道与联网身份复核并行建立。录音授权未获准或票据临近到期时保留串行保护。只有完成身份复核后才发更新请求。若服务端换票，关闭原通道，使用新应答匹配的备用通道。身份失败和提前挂断会取消建连并关闭本地链路。麦克风发送、播放、会话激活仍受各自原有条件约束。休眠时不启动 UDP。

手表 UDP 使用实时语音服务类别和用户发起任务的队列。连接就绪由 Network 状态回调通知，保留超时、关闭、失败和任务取消处理。对比 `udp_started` 与 `udp_ready` 时还应检查所用网络。参见 [Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos) 和 [交互语音服务类别](https://developer.apple.com/documentation/network/nwparameters/serviceclass-swift.enum/interactivevoice)。

第 22 版两通 STOP 都新建了 HTTP 连接，发送前准备耗时 803、947 毫秒。第 23 版在双向就绪后等待 2.2 秒，用与 STOP 相同的 URLSession 向同源根路径发一次无凭据、无 Cookie 的 HEAD。收到成功响应再等 2.2 秒，最多补一次。失败或拒绝就停止。结束时立即取消维护，不等维护响应，也不提前发送 STOP。长通话不持续轮询。以 `call_stop.reused_connection` 为复用依据，另查 `previous_voice_request`、`previous_voice_gap_ms`、`before_send_ms`、`tls_ms` 及 `wait_first_byte_ms`。参见 [Apple 关于实际连接复用的指标](https://developer.apple.com/documentation/foundation/urlsessiontasktransactionmetrics/isreusedconnection)。

验证时第一通落腕 30 秒以上，亮屏后立即呼叫。第二通落腕后亮屏等待约 4 秒再呼叫。每通接通后通话约 6 至 10 秒再挂断。对照 `prepared_transport_start`、`dial_identity_start`、`dial_identity_done`、`dial_overlap_ms.identity_and_transport`、`transport_ready` 和 `voice_ready`。仅对接手同一原通道的样本统计复核与建通道的实际重叠，不把重叠时长当成净提速。没有拨号后复核的样本将缺少该项。

### 第 22 版按服务器票据到期时间保留预连接

手表收到未激活的票据后，按这次响应的 `expires_at` 计算剩余时间。移除 45 秒准备上限和已就绪后 25 秒非活跃上限。约 5 小时是此前实测的票据期限，每张按实际返回值处理。收到响应时用连续时钟固定最迟使用时间。唤醒时再对照系统时间，调整系统时钟不能延长原票据。身份核对结果仍有效 15 秒。请求还未发出且没有票据时，非活跃等待仍有 12 秒保护。已经发出的分配请求会接收并登记结果。

- 降低亮度、非活跃、进入后台或表盘遮住应用时，保留内存中的票据和未启动的本地连接。取消进行中的维护性身份查询和上下文预热，暂停新查询、续票及因自然到期触发的清理。休眠时不启动通话、麦克风或音频传输。明确取消、撤销授权和更换配对仍会触发清理。
- 每次恢复可交互状态，先检查原票据是否仍未过期、是否属于当前连接和手表持有的释放记录，再复核登录、Dot、会话和音色。连续收到同一亮屏状态只处理一次。唤醒后立即拨号也要通过复核，已在进行的请求可由拨号接手。暂时性网络错误不能沿用休眠前的身份核对结果。
- 票据核对使用当前持有的服务端响应及本地记录。刷新接口可能分配新连接，因此仅在用户点击后向服务器发起激活更新。到期后不自行换票。过期的票据不能拨号，休眠期间到期的记录等亮屏再请求清理。如果系统终止进程，未激活的连接与密钥不跨进程保存，重启沿用未拨出票据的安全清理流程。

真机检查时，等待预连接就绪，落腕至少 60 秒后唤醒并拨号。第二通可以多次落腕，最后一次亮屏立即点击。检查 `ticket_policy`、`ticket_remaining_ms`、`preparation_holds_ms`、`wake_ticket_checks`、`wake_ticket_check`、`wake_ticket_remaining_ms` 和 `resume_identity_check`。对照 HTTP 时间线，休眠期间应没有新的维护请求，唤醒后应没有第二次分配。同一通中区分唤醒复核、点击后复核及实际服务器更新，继续单独统计接通和挂断。

### 第 21 版拨号并行、挂断与预连接

第 20 版实测两通从点击到开始建通道分别用了 0.820、0.702 秒。已有录音权限时，第 21 版等用户点击、系统执行本次 CallKit 启动操作并核对授权，再开始建通道。此时静音音频可以继续准备。依据 [Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)，手表的低层网络必须在允许的通话场景下使用。预连接等待期间只做高层请求及本机准备。无录音权限时保留原有串行流程。

申请或换票结果需要登记，只有最终选中的对端能发激活消息。发激活消息前要等本机静音音频、传输及通道就绪，再核对授权。启用麦克风还要等远端预热和启动通知匹配。挂断操作会取消本次的启动许可，迟到的系统回调不能代替新的一次拨号。

| 时限 | 起点和作用 |
|---|---|
| 服务器票据约 5 小时 | 第 20 版两次收到的剩余时间都约 18,000 秒。按每次返回的期限判断，不保证五小时内任意时刻都能激活。 |
| 身份核对 15 秒 | 自验证成功起算。过期可重新核对，身份通过才可开始连接。 |
| 准备总时间 45 秒 | 本地从开始准备起算，包括最初查询。目的是限制未使用票据占用本机唯一的待释放记录。 |
| 短暂非活跃 25 秒 | 仅用于已经拿到票据的准备，覆盖落腕约 20 秒的测试。尚未就绪时为 12 秒。保留时间受准备总期限和服务器有效期约束。 |

屏幕只转暗时继续保留。非活跃期间不会启动新的维护请求，重复状态通知不能延长宽限。后台、主动取消、退出或授权变化仍释放预连接。系统暂停时，恢复后再按实际经过的时间判断能否使用。首次提前复核成功后，若继续等待至身份结果失效，允许一次到期补查。它与亮屏补查共用一次机会，不会定时循环发起请求。点击可以接手进行中的复核。

如果更新或重启打断了等待，手表会检查未拨出的准备记录、最后一次拨号时间、当前账号和钥匙串中归手表管理的连接。只有记录完整、尚未激活且没有换票或开始拨号的迹象，才会自动请求释放这张闲置票据。收到可确认释放的响应后才能再分配。恢复结果单独写入 `preparation-recovery.json`。

挂断时先阻止收发，停采集、移除输入监听并停播放。稳定通话会在关闭采集时调度 STOP，随后让 CallKit 和引擎清理尽量并行。手表为更新票据和 STOP 请求设置高优先级。服务端等待时间仍由实际响应决定。保留原来的一次限时重试，未确认释放时不能分配下一通。

实测时可先等预连接就绪，落腕约 20 秒后亮屏拨号。挂断后再用自动准备的下一通，看到就绪就拨。两通都以点击到 `voice_ready`、挂断到 `local_io_silenced` 及 `end_confirmed` 为主。按以下记录核对。

- `transport_start_source`、`callkit_performed`、`transport_permitted`、`audio_transport_joined` 以及 `dial_overlap_ms.audio_and_transport` 区分并行与串行。重叠时长只代表两项工作同时运行的时间，不能等同于实际提速。
- `inactive_ticket_held`、`preparation_holds_ms`、`expiry_identity_check` 和 `resume_identity_check` 记录保留和补查结果。还需结合 `edge_recheck_start` 判断拨号后是否又查询。
- `parallel_system_end`、`hangup_timings_ms` 和 HTTP 的 `high_priority`、`before_send_ms`、`wait_first_byte_ms` 分开定位本地停收发、系统结束和服务器响应。只有收到实际回执才能算确认，单独统计未拨出票据的清理。

### 第 20 版亮屏复核、连续预连接与挂断确认

第 19 版在预连接就绪 23.104 秒后仍能复用票据。提前核对开始后 1.475 秒屏幕就转暗，主资料查询最终被取消。点击后补查比本地音频晚 1.043 秒完成。第二通为直拨，无法单独衡量静音包的影响。

- 第 20 版在验证成功后约 7.5 秒安排首次复核，原结果的 15 秒有效期不变。若这次查询暂时失败或结果已过期，重新亮屏且授权匹配时最多补查一次。亮屏通知在查询返回前到达也会保留。若点击时正在复核，则与本地音频准备并行，沿用该次查询。临近续票或到期时为维护预留 4 秒。核对失败不会延长旧结果的有效期。账号或配对不匹配仍会取消。
- 预连接仍最多 45 秒，短暂非活跃最多保留 12 秒。查看 `preparation_holds_ms` 中最近八次从暂停到亮屏的时间对，单位为自开始准备起的毫秒。分别检查 `idle_identity_check`、`resume_identity_check` 以及对应的 `idle_identity_*`、`resume_identity_*` 时间点。超时标记表示程序处理到超时的时刻，系统暂停时可能延后。点击后如需重新核对，仍会出现 `edge_recheck_start`。
- 开启自动预连接时，手表实际接通、由用户从应用或系统挂断、首次清理成功且服务器确认后，允许再准备下一通。只有亮屏前台、无待处理记录且授权有效才会启动。对照上一通的 `next_preparation_eligible` 与下一次准备的 `auto_prepare_after_call`。未使用的票据、释放失败或手动重试不会触发连续申请。准备期间不启动语音传输或麦克风。
- 本地音频释放后单独显示服务器确认状态。等待确认超过约 3 秒会提示无需重复挂断。手表向系统申请有限的收尾时间，无法保证后台持续运行。仍按服务器回执、系统通话结束和音频释放确定清理是否成功。没有提前重发或缩短 STOP 超时。
- `hangup_timings_ms` 按挂断操作计时，`waiting_after_audio` 只统计本地音频关闭后至服务器确认的间隔。若单次 STOP 至少耗时 3 秒，`slow_stop_phase` 记录占比超过一半的 HTTP 阶段，无明显主因时为 `mixed_or_unknown`。首字节等待包含网络及服务端处理，不能推断服务器内部耗时。界面等待较长时另记 `server_confirmation_delayed`。

#### 第 20 版对照试验

1. 保持 Edge 模式及自动预连接开启。第一通关闭「接通前发静音包」，从「预连接就绪」起等约 20 秒，允许屏幕自然转暗。亮屏后点击呼叫。接通后先安静等 5 秒，若未听到声音再说一句。
2. 从应用或系统挂断，等待手表确认并自动准备下一通。在等待期间打开静音包，其他条件保持一致。若没有自动准备，记录当时提示，手动点「Edge 预连接」，等就绪后再按相同方式测第二通。核对两通的实际准备状态、复核耗时、是否换票和 `silence_trial` 后再比较首声。

### 第 19 版转暗保留、提前核对和静音包对照

第 18 版在等待期间拿到的六张未使用票据中，有五张因屏幕转暗被取消，另一张因应用非活跃被取消。最长一次就绪后等待了 15.852 秒。两次触发身份复核又被转暗打断。第 19 版将是否允许用户拨号与保留票据的条件分开。

- 前台仅降低亮度时，保留未激活票据。短暂非活跃时保留最多 12 秒，连续通知不会重置宽限期。从准备开始计算的 45 秒上限和服务器票据实际期限始终生效。手表暂停执行时不能保证定时器准时唤醒，恢复时再次核对单调时钟和当前授权。进入后台、退出界面、账号变化、撤权或主动取消会触发释放。系统只报告非活跃时按宽限期处理。
- 等待恢复期间不能确认呼叫。准备中的申请已发出时会保存返回的关闭目标，后续申请和维护操作等恢复后再继续。亮屏不会代替用户拨号。未拨出时，清理提示明确显示取消预连接，服务器回执和重试仍保留在独立准备历史。
- 身份复核在上一次验证成功约 10 秒后触发一次，结果有效期仍为 15 秒。转暗时若复核尚未发出，等亮屏再安排。点击与复核重叠时合用结果。网络超时不延长身份有效期。无匹配授权不能激活。
- 通过 `preparation_dimmed`、`preparation_inactive`、`preparation_resumed`、`preparation_resume_count` 和 `last_hold_ms` 判断是否在同一次准备中恢复。再核对 `idle_identity_start`、`idle_identity_done`、`edge_recheck_start` 及点击后的票据验证结果。若新申请了一张票据，应在统计中与复用分开。

#### 如何比较提前发送静音包的效果

手表按点击时的界面开关决定当次设置。结束摘要显示接通到首声的时间和实际发包数或关闭状态。诊断 `silence_trial` 的 `sent` 表示成功发出了静音包，`disabled` 表示有发送机会但开关关闭。两者才适合作为对照样本。没有机会发送、发送失败、未拨号、未接通分别记录。用 `opening_timings_ms` 比较接通和首声，缺少首声时不按零计。

1. 两通均开启自动预连接，第一通打开「接通前发静音包」，第二通关闭。第二通如需重新准备，可在空闲时使用相同方式重新进入应用。确认开关后，均从预连接就绪算起等约 20 秒，允许屏幕自然转暗，亮屏后点「呼叫 Dot」。保持应用在前台。接通后先等约 5 秒再说话。记下有没有主动问候。
2. 对照两通的准备时长、是否恢复、身份复核及是否换票，优先比较接通到首声，其次比较点击到首声。多组交替测试能减少网络波动和先后顺序的影响。若有一通重新分配了票据，单独分析。
3. 模拟器只在本地运行同一秒的开关对照，验证固定 Opus 静音包和启用条件。不会连接真实语音服务，无法预测 Dot 何时开口。

### 第 18 版手表对照试验

1. 打开自动预连接、打开「接通前发静音包」。保持亮屏，预连接就绪后等约 20 秒拨打。确认身份复核已经完成，点击后是否免去重复复核。
2. 关闭自动预连接，保持静音包开关打开，直接拨打。随后只关闭静音包开关，再直拨一次。两通均先等约 5 秒，若 Dot 没有开场再说话。比较激活到启动、接通到首个有效包和首声播放时间，记录主观听感。样本有限时不要推断因果。
3. 最后可单独手动预连接，等就绪后落腕或退出，不点呼叫，验证回收。此条只计入准备历史。

### 第 17 版手表对照试验

第 17 版私有手表包默认打开「Edge 模式」。设置存在手表本机。关掉开关后，普通按钮和表盘入口恢复旧流程。手机端通话协议不变。

1. 第一通开启「自动预连接」，保持亮屏，看到「预连接就绪」后等 18 至 20 秒再拨。第二通关闭自动预连接直接拨。两通接通后都先等约 5 秒，未听到问候再说一句，等回答后用相同入口挂断。注明旁边有无说话声。跨过 15 秒能检验身份核对与票据分离，是否发生续期还要看服务器返回的期限。
2. 自动预连接默认关闭，仍可手动点击「Edge 预连接」。如需单独检查回收，保持前台等待窗口结束，不点击呼叫。离开前台、转暗、取消或过期会结束准备并对已知编号请求 STOP。
3. 新流程只用手表已有授权访问固定地址。200 沿用原编号和应答，201 采用刷新请求中 SDP 对应的新票据。房间上下文准备与票据刷新分开计时。事件通道打开后发激活消息，10 秒内未完成会话核对即结束。没有自动退回旧接口再拨。旧模式仍须等 attach。
4. `voice_route`、`automatic_prepare`、`explicit_prepare` 区分呼叫方式。预连接时 `tap_prepare` 为零点，`edge_prepared - tap_prepare` 是提前准备耗时，`tap_call - edge_prepared` 是用户等待时间。两种模式都用 `voice_ready - tap_call` 比较拨号速度。取消准备没有 `tap_call`，统计时排除。`edge_prepare` 和 `edge_refresh` 是两项 HTTP 请求，`edge_activate_start`、`transport_ready`、`session_started_received`、`edge_session_ready` 对应启用连接、传输就绪、会话通知和允许开麦。诊断沿用 schema 6。
5. 新流程记录 `stop_outcome`。200 或 204 计为 `acknowledged`。只有明确表示通话不存在或路由过期的 404 才结束本机持有，记为 `route_missing`，单独报告 `server_route_missing - tap_end`。这类结果没有 `server_stop_confirmed` 或 `end_confirmed`，不能放进关闭成功的平均值。`cleanup_done` 记录客户端可再次拨号的时刻。其他失败保留待处理目标。分配结果不明时禁止再分配。

要验证某一通，需从打开网页前开始记录 Edge 的 Network，保留到挂断响应结束，独立记录点击时刻。可在本机运行以下工具。原始 HAR 可能含有个人内容和凭据，只留在受保护的本机目录，勿上传或提交。

```sh
python3 tools/edge_voice_timing.py .private/edge.har --click-at '2026-01-01T08:00:10.250+08:00' --end-at '2026-01-01T08:00:35+08:00'
```

示例时间需换成实测点击时间。省略 `--click-at` 则用首个匹配请求作为零点。工具按开始时间排序，输出固定标签、方法、状态、相对起止时间、耗时和等待时间。若以点击为零点，成功请求的 `end_ms < 0` 表明响应在点击前完成。还要核对点击后有无新的创建、接入或更新请求。指定挂断时间后，`from_hangup_ms` 和 `reply_from_hangup_ms` 分别标记每次 STOP 的请求和结束时间。若 HAR 有成功响应的 JSON，工具在内存中把不同编号映射为本次文件内的序号。`connection_group` 与 `target_group` 可核对刷新目标，`call_group` 与 `matched_call_group` 可核对预分配与 STOP 的编号。字段缺失表示证据不足。HAR 单独不能证明数据通道内的 Dot 绑定、首个音频包或会话复用。

## 挂断

1. 立即停止收发和采集。稳定通话有已知编号时，当即调度 STOP，和本地音频清理并行。恢复先移除麦克风监听、再停止和重置播放器与引擎的顺序。若分配仍未返回，等取得有效编号。若接入还在进行，先取消并等待它退出。
2. 第 9 至 12 版为首次 STOP 建立独立会话。第 13 版改为优先使用拨号时的网络会话，首次 STOP 期限仍约 15 秒。服务端提前回应时立即处理。无需切换测试开关。系统调度和取消收尾可能使实测时间超出期限。
3. 首次超时、连接丢失或无法连接到主机时，约 500 毫秒后针对同一已知编号用独立临时会话自动补发一次，限时约 5 秒。认证、证书或 HTTP 状态码错误不会触发这次网络重试。实际复用情况以 `reused_connection` 为准。仍未确认时显示「重试挂断」。手动重试只有一轮。401 需要重新登录并连接手表。独立会话无法保证系统使用全新网络连接。
4. 本地音频关闭后可回首页查看通话记录。本地音频、系统通话和服务端目标都处理完毕后，才允许再次拨号或移交给其他设备。重启后先处理待释放记录。分配结果未知且没有通话编号时保留记录，禁止盲目重拨。

第 9 版两次 STOP 在挂断后 3 和 2 毫秒启动。等待首字节分别耗时 8894 和 8987 毫秒，两次首次请求均返回 200。仅凭客户端无法判定其中有多少是服务端内部处理。

第 10 版在稳定连接上并行执行协议关闭。禁止新媒体后，有过发送的语音源通过加密 RTCP 发送 BYE，再启动 SCTP 关闭，给握手和排队的数据报约 650 毫秒收尾。传输结束不能代替 HTTP 确认。未接通、网络故障和重试走原有清理。未向 Dot 发送未经证实的应用层关闭命令。若握手很快完成而首字节仍需数秒，重点检查服务端返回的耗时和网络路径。仅一次变快不足以判定因果。

## 读取诊断

固定版不在首页显示性能计时。可从本地记录读取呼叫、首声、本地音频关闭和挂断确认时长。手表从 schema 6 起保留最近 10 次拨号或主动预连接的诊断。

- `Documents/voice-diagnostics.json` 是当前或最近一次拨号的快照。
- `Documents/VoiceDiagnostics/preparation.json` 保存自动申请阶段的最新快照。未点击呼叫的自动预连接不会挤占真实拨号历史。
- `Documents/VoiceDiagnostics/history.json` 按从新到旧的顺序保留此前最多 9 次。新拨号才归档上一次，同一次通话的更新和重试共用一条。旧格式可能包含错误正文，因此不转存。
- 诊断只保留时间、固定标签、状态及计数，过滤请求路径、响应正文、自定义事件名称、账号和转写内容。

### 计时口径

`latency_milestones_ms` 从点击呼叫或主动预连接开始，用单调时钟记录每个事件第一次发生的毫秒值。重试不会改写首次挂断时间。

| 要看什么 | 计算方式 |
| --- | --- |
| 首个已认证的音频包 | `first_authenticated_rtp` |
| 媒体和事件通道就绪、服务器接入确认 | `transport_ready` 和 `attach_done`，两个事件可按任意顺序到达 |
| 收到会话开始事件 | `session_started_received`，比较它和 `attach_done` 的时间差，继续等待接入确认才开麦 |
| 首次提交播放、首次播完回调 | `first_playback_scheduled` 和 `first_playback_completed`，不代表一定有可听见的内容 |
| 首次发送非静音的麦克风包 | `first_mic_packet` |
| 双向就绪 | `voice_ready - tap_call` |
| 禁止继续采集和播放 | `local_io_silenced - tap_end` |
| 本地音频完整清理 | `local_audio_closed - tap_end` |
| 系统通话结束 | `system_end_confirmed - tap_end` |
| 服务器释放确认 | `server_stop_confirmed - tap_end` |
| 挂断全部完成 | `end_confirmed - tap_end`，包括超时和等待手动重试的时间 |

第 10 版沿用 schema 6，新增的诊断字段均可缺省。

- `complication_entry_ms` 记录收到表盘链接到进入拨号流程的时间，可加在 `voice_ready` 前。`local_offer_source` 和 `local_offer_ms` 记录证书与本地 SDP 准备来源及用时，不包括网络。
- iPhone 的 `diagnostics.json` 用 `watch_verified_at`、`watch_hint_reply`、`watch_hint_reply_at` 和 `watch_sync_joined_refresh` 标记最近一次核对、回复是否含编号、回复时间及是否等过刷新。`included_in_reply` 仅表示手机尝试回复。
- 手表拨号时冻结 `phone_hint_sync`、`phone_hint_sync_at`、`hint_at_dial`。`no_sync_this_launch` 表示本次启动没完成过登录同步，`accepted` 是接收成功，`no_hint_in_reply` 是只获得登录信息。`expired`、`changed` 分别表示过期与授权信息变化。是否实际使用看 `identity_hint`。
- `readiness_window_ms` 只在接通后记录会话事件、以及事件和传输两者都早于 attach 的毫秒数。这是潜在提前量，不能据此提前开麦。
- `transport_end_start`、`rtcp_bye_queued`、`sctp_shutdown_started`、`transport_end_done` 与 `tap_end` 使用同一时钟。`rtcp_bye` 的 `queued` 表示本地已接收发送任务。`transport_shutdown` 的 `drained` 表示协议关闭且本地发送队列清空。`timeout`、`failed`、`unavailable` 与 `immediate` 分别表示到期、失败、不可用和直接关闭。
- HTTP 的 `server_timing` 只保留指定响应头中的有效数字，缺失不能当成 0。`openai_processing_ms`、`envoy_upstream_ms`、`cf_origin_ms` 等可相互包含，不能相加。`response_to_task_end_ms` 表示系统收到响应末尾到网络任务结束的间隔。

`identity_source` 区分预查命中（prefetched）、合并在途查询（joined）、现场验证（live）和重新验证（fallback、expired）。预查请求不写入通话 HTTP 日志。`identity_hint` 区分来自手机、手表和无提示（phone、watch、none）。`identity_mode` 区分依次核对、同时核对和编号改变后重查（serial、parallel、changed）。`identity_timing` 记录最终成功一轮的提前量、查找 Dot、核对最终会话、整轮及点击后到这轮完成的时间（lead_ms、lookup_ms、thread_ms、total_ms、after_tap_ms）。后者包含现场启动前等待时间，与系统音频准备可能重叠。`inbox_drops_at_transport` 与 `inbox_drops_at_attach` 记录两个阶段各自累计的收件箱丢包量。

`end_source` 区分系统、应用内和其他挂断来源。`scene_at_end` 和 `scene_at_stop` 分别记录首次结束和开始释放时的前后台状态。`capture_closed` 是禁止采集时刻。分段观察 `tap_remove_start → tap_removed`、`player_stop_start → local_io_silenced → player_released`、`engine_stop_start → engine_stopped → graph_released`。`callkit_deactivated` 是主线程收到系统停用回调的时刻。后台各段的实际经过时间可能包括系统暂停，无法仅凭这些数值确定某个系统调用的执行时间。稳定通话提前发出 STOP 时，`server_reply` 记录收到认可回复的时间，`server_stop_confirmed` 同时要求本地待释放记录清理成功。

系统与网络可能同时工作，不能把两者耗时相加。缺少确认时间时按未确认处理。`release_attempts` 记录各轮清理结果，`http` 中每条 `call_stop` 记录一次网络尝试，`automatic_retry` 标记自动重试。`budget_ms` 是本次请求的期限，`session_kind` 区分常规和独立会话，`timeout_source` 区分应用到期取消和系统网络超时。409 仍按原有规则视作已处理，无法推断上次请求在哪一刻成功。

`http` 中的 `started_ms` 与拨号使用同一时间起点，`elapsed_ms` 表示整个请求耗时。检查 `call_create` 和 `call_attach` 时，可进一步查看系统提供的最后一次 HTTP 事务指标。

| 字段 | 意义 |
| --- | --- |
| `proxy`、`reused_connection`、`transactions` | 是否经过代理、是否复用了连接、事务总数 |
| `before_send_ms` | 从开始获取到发送请求前，可能包含域名解析和建连 |
| `dns_ms`、`connect_ms`、`tls_ms` | 域名解析、建连以及其中的安全握手。复用连接时省略 |
| `send_ms`、`receive_ms` | 发送请求和接收响应的用时 |
| `wait_first_byte_ms` | 从发送完毕到收到第一个响应字节，包含网络、代理和服务端处理 |
| `wait_unfinished_ms` | 请求结束时仍未收到首字节，记录已经等待的时长 |

系统没有提供的阶段留空。代理标志无法单独证明代理导致延迟。`transport.latency_milestones_ms` 从创建音频传输对象开始计时，和拨号的起点不同。

## 真机验收

同一手表和网络优先固定挂断入口。已有手表授权时，打开 iPhone 客户端待刷新完成，无需手动重连。第 16 版先测自动预连接，再测直拨，后续可交替顺序。核对两通的 `identity_hint` 和 `identity_mode`，并记录点击前已等待多久。然后分别比较系统与应用内挂断、前台与落腕状态。冷启动和热启动分开，每组建议 10 通，记录中位数、P95、首次成功率与手动重试次数。第 7 版为共享会话 5 秒，第 8 版实测组为独立会话 5 秒，第 9、10 版为独立会话 15 秒。分析超时要单独比较 STOP 网络尝试，整体挂断还受本地关闭顺序及发送时刻影响。

| 指标 | 测试目标（不是实测承诺） |
| --- | --- |
| 点击呼叫至 voice_ready | 正常网络争取 P50 ≤ 3 s，单独记录首次播放时间 |
| 点击挂断至本地音频关闭 | P95 ≤ 300 ms |
| 点击挂断至系统通话结束 | 正常系统回调 P95 ≤ 1 s |
| 点击挂断至全部释放确认 | 正常网络争取 P95 ≤ 3 s，连续 10 通无需手动重试 |
| 快速挂断/中断 | 分别在 CallKit 激活、证书生成、账号校验、分配、attach、握手期间结束；不得恢复麦克风、丢失已知 call ID 或重复分配 |
| 故障与重试 | stop 超时/401/服务失败、已不存在的会话、无 call ID、重试及手机所有权接管；不能把未确认清理当作成功 |
| 真实回归 | 至少 90 秒正常交谈、锁屏/落腕长通话、静音/取消静音、连续重复通话和网络断开；保存脱敏的诊断 JSON |

自动化测试覆盖超时重试、重复拨号保护、恢复旧会话、首次挂断时间、HTTP 分段计时和日志轮换。实际拨通和挂断耗时仍需通过真机通话测量。
