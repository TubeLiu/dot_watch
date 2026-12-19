# Apple Watch 拨号与挂断延迟优化（候选）

## 为什么会慢

本修改从真实源码确认了以下等待链。没有收到该用户的真机诊断，不能声称已量化实际耗时或确定单一的现场故障根因。

- **拨号：** CPU 证书生成原先已在后台进行，但 CallKit 事务、系统音频激活、麦克风与 Opus/引擎初始化之后，才执行两个 HTTPS 读请求（发现 Dot、验证会话）。之后才能创建会话、并行 attach 与 ICE/DTLS/SCTP 握手。系统激活等待上限原为 10 秒，网络请求配置为 25/30 秒；这不是每次都实际消耗的时间。
- **挂断：** 原先等待所有 startup operation（即使在等激活或只读请求），然后先结束 CallKit、等待音频停用，再向服务器发送 stop。失败固定等待 3 秒后再试，且每次都使用通用 HTTP 超时。网络不稳时等待可叠加。旧实现还允许下次拨号清除未确认的 journal，可能重复创建；这不是可以用来缩短等待的安全优化。
- **诊断：** 音频初始化每执行一步都同步写 JSON，从而增加主线程 I/O；原日志没有完整的单调时钟阶段时间。

## 修改

- Watch 请求仍由用户主动发起。并行执行只读的账号/Dot/会话校验、CPU 证书生成，与 CallKit/静音音频准备；校验和系统音频就绪均成功才分配远端会话，UDP 握手仍在系统通话激活后开始。保持原有账号、Dot、thread 校验及 SRTP/ICE consent 检查。
- 初始化阶段记录里程碑到内存，阶段完成/失败时保存；不为每个引擎子步骤同步写文件。
- 点击挂断首先关闭本地音频，再关闭 transport；立即取消只读/attach/transport 等非分配等待，唤醒 CallKit 激活等待者。无论服务端是否响应，都不会重新开麦。仍在创建、call ID 未知的请求保留原有等待，以便记录返回的 call ID 并清理，不能因界面快而假装远端已经结束。
- CallKit 结束与已经可以清理的远端 stop 并行；系统 start/end transaction watchdog 采用 5 秒、系统 end/deactivation 确认采用 3 秒窗口。未确认时显示待释放状态；晚到的过时 start 回调会被拒绝。
- 仅 Watch 的幂等 stop/stopRecovered 请求采用 5 秒异步 deadline（取消 URLSession 请求），正常创建/attach 保留原超时。无固定 3 秒自动重试；如结束未确认，保留 journal 和待释放状态，显式再次挂断重试。已知 call ID 可重试；未知分配结果须调查，不得自动清空 journal。重新登录后仅使用实际更新的令牌再试一次 401。iPhone/CarPlay 的默认 API deadline 不变。
- UI 区分本地音频已关、系统通话已结束、待服务端释放和全部确认；清理期间禁止重复挂断操作。系统及服务器释放均确认才返回就绪或许可其他设备接管。

## 性能诊断与验收

无 Mac 时，结束通话后可直接查看手表 Dot 首页下方的「呼叫 / 本地音频关闭 / 挂断确认」耗时摘要；若未收到完整释放确认则明确显示「释放待确认」。用于初步反馈，不需要截图账号数据。

Watch Documents/voice-diagnostics.json，schema 5：

- latency_milestones_ms：从用户点击呼叫起的单调时钟毫秒值。credentials_ready、callkit_start/ready、audio_*、certificate_ready、identity_verified、allocate_start/done、attach_start/done、transport_ready、voice_ready。
- tap_end、local_audio_close_returned / local_audio_closed、system_end_start/done、server_stop_start/done、end_confirmed；后两项可能重叠，计算差值时不可相加。重试会更新结束相关里程碑；release_attempts 保留结果。
- http[].elapsed_ms：每个 HTTP 请求的实际经过时间；原有 metrics 可辅助定位连接复用、代理和网络条件。
- transport.latency_milestones_ms：独立从 transport 构造开始计时，包括 certificate_ready、udp_started/ready、ice_ready、dtls_media_ready、data_channel_ready。
- callkit.released、audio_released、release_attempts：区分本地、系统与服务器确认。诊断只增加时间与状态，不需要账号、令牌或转写文本。

建议同一手表/系统/网络分别取旧版、新版各 10 次（冷启动和热启动分开），对比 P50/P95：

| 指标 | 测试目标（不是实测承诺） |
| --- | --- |
| 点击呼叫至 voice_ready | 比旧版缩短，且可归因到具体阶段；参考正常网络 P50 ≤ 5 s，P95 ≤ 10 s |
| 点击挂断至本地音频关闭 | P95 ≤ 300 ms |
| 点击挂断至系统通话结束 | 正常系统回调 P95 ≤ 1 s |
| 点击挂断至全部释放确认 | 正常网络 P95 ≤ 2 s；stop 无响应约 5 s 进入明确的待释放状态，不重复自动拨号 |
| 快速挂断/中断 | 分别在 CallKit 激活、证书生成、账号校验、分配、attach、握手期间结束；不得恢复麦克风、丢失已知 call ID 或重复分配 |
| 故障与重试 | stop 超时/401/服务失败、已不存在的会话、无 call ID、重试及手机所有权接管；不能把未确认清理当作成功 |
| 真实回归 | 至少 90 秒正常交谈、锁屏/落腕长通话、静音/取消静音、连续重复通话和网络断开；保存脱敏的诊断 JSON |

根测试套件新增 stall stop / recovered stop 两项模拟测试，验证 deadline 后保留所有权与显式重试（不访问真实账号）。当前工作环境没有 Swift/Xcode/watchOS SDK，尚未执行编译、Swift 测试或真机比较。候选不应在通过这些验收之前视为已验证的稳定版。
