# 更新日志

## 1.1.150 · 2026-12-22

- 聊天和系统分享的文字超过 1000 个 UTF-8 字节时，自动作为 TXT 文件发送，保留原文和换行。若同时选择附件，先发送原附件，再发送文字文件。

## 1.1.149 · 2026-12-22

- 接听后显示“连接中”，ICE 连通或收到首个音频包时切换为“通话中”并开始计时。接听后 10 秒内未连通则自动结束并显示“连接失败”。
- 通话日志与诊断报告增加 ui-state=connecting 和 ui-state=connected，方便对照接听、ICE 和音频时间。

## 1.1.148 · 2026-12-22

- 通话日志记录 WebRTC 实际选中的候选对、直连或 TURN 中继、传输协议、系统网络及两端候选地址族。网络或候选对变化时更新，不记录地址和端口。

## 1.1.147 · 2026-12-22

- 主叫拨号和被叫收到来电时分别预取 TURN 凭据。接听后复用本次通话的请求，预取失败或剩余有效期不足时重新请求，通话结束后取消预取。

## 1.1.146 · 2026-12-22

- 记录呼叫开始和接听操作后的毫秒级耗时，覆盖推送、MQTT 邀请、TURN、WebRTC 协商、ICE、系统音频激活和首个接收音频包。诊断报告仅新增阶段名、通话短标识及耗时。

## 1.1.145 · 2026-12-22

- 上滑查看更早的消息时，直接按当前会话的消息顺序分页并合并重复加载请求，避免加载提示一直停留。删除分页边界消息后保留已浏览的深度。

## 1.1.144 · 2026-12-21

- 登录和设置页面增加用户协议与隐私政策。首次登录或协议更新时按账号确认，已保存账号确认后继续登录。
- 协议网站提供八种语言和邮箱投诉入口，旧隐私政策根地址继续有效。

## 1.1.143 · 2026-12-21

- 主叫和被叫独立生成本地通话记录，停止通过普通聊天消息发送和重试通话记录，避免挂断后触发空消息提醒。
- 保留已存历史和未接来电角标。旧版发来的通话记录不再覆盖本机结果。

## 1.1.142 · 2026-12-21

- 扩大聊天输入框的点击范围，点击文字区上下和左侧留白也能唤起键盘。保留多行输入、光标定位和听写发送行为。

## 1.1.141 · 2026-12-21

- 登录、账号管理、通讯录、聊天和拨号统一使用账号标识，移除旧服务器、传输协议及端口的显示与输入。
- 旧联系人和通话详情不再展示完整通信地址，保留原账号配置和联系人匹配规则。更新相关错误及权限提示。

## 1.1.140 · 2026-12-21

- 通话结束后立即停止语音收发，沿当前听筒、耳机或扬声器播放结束双音，再释放音频通道。通话音频不可用时使用系统提示音。

## 1.1.139 · 2026-12-21

- 锁屏或切换应用时保留通话信令连接，临时音频中断不再主动挂断，音频恢复由 CallKit 协调。
- 已接通的语音在 MQTT 重连期间继续传输，期间主动挂断会在短时间内重连后补发挂断信令。

## 1.1.138 · 2026-12-21

- 真机来电振铃时仅由 iOS 提供接听和拒接操作，接听后显示 App 内通话控制。模拟器保留 App 内接听界面。

## 1.1.137 · 2026-12-21

- 来电和拨出时向 CallKit 提供当前账号通讯录中的备注名，未设置备注时显示号码。系统回拨继续使用原号码。

## 1.1.136 · 2026-12-21

- 对方开始振铃后，主叫听到循环回铃音，接听或结束时停止。
- 主动挂断、对方挂断、取消、拒接、忙线、超时和连接中断等通话结束路径统一播放一次短促的双音提示。

## 1.1.135 · 2026-12-21

- 修复模拟器缺少系统通话界面时，拨出和来电均被 CallKit 自动挂断的问题。模拟器使用 App 内通话，真机继续使用 CallKit、系统最近通话和回拨。

## 1.1.134 · 2026-12-21

- 恢复 iPhone 系统最近通话记录，拨出、前台 MQTT 来电和 VoIP 推送来电统一接入 CallKit，同一通电话复用一个 UUID。
- 支持从系统最近通话回拨，冷启动时等待当前账号连接就绪。保留 App 内通话记录和最小化浮条。

## 1.1.133 · 2026-12-21

- 通话界面左上角可最小化，绿色浮条显示通话状态或时长，支持拖动和点击返回通话。
- 来电、拨号键盘、通话记录、联系人和聊天页共用通话界面，可在 App 内跨页面和弹窗切换。

## 1.1.132 · 2026-12-21

- 聊天列表预加载的消息进入屏幕时核对最新状态，避免图片仍显示旧的发送图标。
- 旧消息缺少远端 ID 时尝试使用有效的消息 UUID，跳过无法回执的记录，避免阻塞后续回执。增加回执匹配及保存结果日志。

## 1.1.131 · 2026-12-21

- 聊天多图保留并发上传，按选图顺序发布消息。单张上传失败时，其余图片仍按原顺序发送。
- 系统分享按选图顺序保存本地记录，同一发送者在同一毫秒内到达的消息按接收顺序排列。

## 1.1.130 · 2026-12-21

- 仅 Cloudflare 系统线路确认出口为中国大陆时启用 IP 优选。其他地区和判断失败时走系统线路，不读优选缓存、不测候选地址。
- 并发验证目标域名的 HTTPS 连接，保留最快的 3 个合格地址。维持原域名 SNI 和系统证书校验，失败时切换可用线路。
- 聊天和系统分享支持每个会话最多同时上传 3 张图片。分享任务记录成功结果，重试可复用已上传图片。

## 1.1.129 · 2026-12-21

- 聊天发送时立即读取当前可见文字，将键盘焦点直接交给下一条消息的输入框，隔离旧输入框的延迟文字和焦点回调。保留多行输入、表情和引用，不等待网络响应再切换焦点。
- 系统听写由 iOS 管理，仍需用真人连续听写验证麦克风停止时机。

## 1.1.128 · 2026-12-20

- 通过系统 HTTP CONNECT 或 SOCKS5 代理进行 Cloudflare IP 测速和业务连接，优先检测附件域名，按系统线路的出口地区筛选结果。
- 隔离直连和代理缓存，网络变化时取消旧测速。未能验证候选线路时保留系统网络设置。新增本地出口地区及匹配数量日志。

## 1.1.127 · 2026-12-20

- 同一会话的图片按入队顺序逐张上传，等待时不占用请求超时，图片请求超时从 45 秒延长至 180 秒。退出账号时取消排队中的图片。文字、通话和其他文件不经过图片队列。
- 系统代理和默认线路的请求失败也会记录网络错误码。附件上传遇到异常 HTTP 状态时显示状态码，诊断日志沿用已上线的 EDGE 字段。

## 1.1.126 · 2026-12-20

- 为认证、附件、诊断三个 HTTPS 域名增加后台测速，按网络类型缓存 3 个候选地址，失败时切换备用线路并回退系统 DNS。保留原域名、TLS 校验和禁止重定向规则。
- 诊断报告新增网络耗时、线路切换错误和 MQTT 建连耗时。部署配套诊断 Worker 后可接收新字段。MQTT、WebRTC 和 APNs 线路保持不变。

## 1.1.125 · 2026-12-20

- 真机启用 PushKit，登录时独立注册 VoIP 设备，切换账号、退出和令牌失效时清理绑定。
- 后台来电上报 CallKit，按 UUID 合并 MQTT 邀请，支持锁屏恢复、接听、拒接、静音、远端取消及 WebRTC 音频会话交接。

## 1.1.124 · 2026-12-20

- Use five-level MQTT call topics with one UUID per call and the action in the last segment. Send only media, expiry, SDP or ICE data as needed. Requires matching Broker and ACL updates.
- Accept unexpired invite replay before chat catch-up and retain distinct ICE candidates on the same topic. Leave chat, receipts, typing and call logs unchanged.

## 1.1.123 · 2026-12-20

- Trace keyboard focus, visibility, marked input, send attempts, local queueing and the first subsequent edit without storing draft text or audio. Correlate send events by message UUID.
- Include MQTT subscription results, connection state, push, badge and selected WebRTC events in sanitized reports. Update the diagnostics Worker allowlist before rollout. Older Workers can still accept a user-selected basic report.

## 1.1.122 · 2026-12-20

- Check the active UIKit editor even when the chat focus binding lags, requiring a matching draft before using that fallback. Clear the sent range in place if the selection does not cover it.
- Log focus and edit paths for keyboard troubleshooting without logging draft content.

## 1.1.121 · 2026-12-20

- Clear sent chat text with a synchronous keyboard edit. Keep the same first responder throughout Send without waiting for keyboard dismissal.

## 1.1.120 · 2026-12-20

- Reset the active editor synchronously on Send to interrupt keyboard dictation. Clear the draft immediately and avoid changing the next input when the message enters local history.
- Restore an unqueued draft if the user has not started another message.

## 1.1.119 · 2026-12-20

- Send the visible chat draft immediately without dismissing the keyboard or waiting for dictation. Clear the unchanged input in place after local queueing.

## 1.1.118 · 2026-12-20

- End keyboard editing on Send so iOS can finish dictation. Wait for the draft to settle and restore focus after keyboard dismissal, with a bounded wait if no dismissal event arrives.

## 1.1.117 · 2026-12-20

- Clear delivered chat alerts for read conversations on foreground entry, conversation opening and unread count decreases. Wait for MQTT catch-up before clearing remote alerts, and keep other accounts, unread conversations and call alerts intact.

## 1.1.116 · 2026-12-20

- Reuse the login MQTT ticket on startup and reconnects while more than 30 seconds remain. Keep tickets in memory and clear them on logout or broker authentication rejection.
- Use remaining validity for renewal scheduling and always exchange a fresh ticket for online renewal.

## 1.1.115 · 2026-12-19

- Move MQTT call signaling from `chat/` to `call/`. Chat messages and call history stay on `chat/`.

## 1.1.114 · 2026-12-19

- Refresh the push badge on foreground entry and when unread counts reach zero, bypassing the device registration cache.
- Retry failed icon writes and push badge updates, and record badge counts and sync outcomes in diagnostics.

## 1.1.113 · 2026-12-18

- Never replace an uploadable original with larger compressed bytes, including high-resolution HEIC photos.
- Use PNG compression only for images with real transparency; ordinary opaque photos use JPEG when re-encoding.

## 1.1.112 · 2026-12-18

- Compress outgoing photos to a maximum 2560-pixel side at JPEG quality 85%, preserving orientation and avoiding unnecessary upscaling or size increases.
- Add original-quality photo sending in the app picker and system share extension.

## 1.1.111 · 2026-12-17

- Allow consecutive chat sends with independent message IDs and delivery states, including while media uploads are in progress.
- Preserve pending messages during history reloads and keep account changes and history deletion protected until active sends finish.

## 1.1.110 · 2026-12-17

- Prevent concurrent outgoing chat messages across the app and share extension. Keep the send button busy until MQTT acknowledges the message or sending fails.

## 1.1.109 · 2026-12-17

- Include orientation-correct image dimensions in MQTT attachments and reserve their display space before download.
- Detect MQTT transport failures and reconnect automatically with bounded backoff and offline catch-up.

## 1.1.108 · 2026-12-17

- Use typed JSON for MQTT text, links, attachments and system sharing.
- Restore message-ID replies, quoted previews and navigation to the original message.
- Show typed voice-call records with duration and result in chat history, deduplicate the caller’s durable record, and retry pending call records on reconnect.

## 1.1.107 · 2026-12-17

- Add a localized Privacy Policy link in Settings.

## 1.1.106 · 2026-12-17

- Keep connected WebRTC calls and MQTT signaling active when the app is locked or backgrounded.
- Release the background connection after the call ends and preserve unread status for messages received while locked.

## 1.1.105 · 2026-12-16

- Send WebRTC offers and answers as soon as the local description is set, then send additional ICE candidates individually.
- Record the time from tapping Answer to the WebRTC connection.

## 1.1.104 · 2026-12-16

- Send WebRTC offer and answer after a bounded ICE gathering wait and deliver late candidates through MQTT.
- Log negotiation stages and ICE state without writing SDP, addresses or credentials.

## 1.1.103 · 2026-12-16

- Add foreground one-to-one WebRTC voice calls using MQTT signaling and temporary TURN credentials.
- Use HTTPS account authentication and remove the Linphone package from the app target.

## 1.1.102 · 2026-12-16

- Use broker timestamps for incoming MQTT messages, including offline catch-up. Show unknown time for unstamped messages and sort them before dated messages.

## 1.1.101 · 2026-12-16

- Show MQTT typing status below the contact name. Send it only to the active peer and expire it when typing stops.

## 1.1.100 · 2026-12-16

- Publish chat text and shared text directly as MQTT payloads. Read existing queued CPIM messages and retain attachment references for file messages.
- Received plain text uses the local receipt time. Existing quoted messages remain readable.

## 1.1.099 · 2026-12-16

- Move chat, message receipts, offline pull and system sharing to the MQTT broker on tt.amazonberry.win:8884 using MQTT 3.1.1 over TLS.
- Keep existing local chat history and SIP calling. MQTT chat uses the broker's four-level topics and a separate cursor per account on each device.
- MQTT background message pushes and live typing indicators require broker support and are unavailable on this branch.
- Verified the App and extension simulator build, plus Swift MQTT connect, subscription, QoS 1, duplicate UUID handling, offline pull and receipts against the C broker in an isolated Linux container. Device TLS and the share sheet still need device verification.

## 1.1.098 · 2026-12-14

- Use the standard navigation bar appearance in the conversation screen.

## 1.1.097 · 2026-12-14

- Use a translucent material for the conversation navigation bar and fade it into the message list.

## 1.1.096 · 2026-12-14

- Restore older-message pagination and append new messages without reloading existing cells.

## 1.1.095 · 2026-12-14

- Place the typing indicator below the contact name and avatar, and draw the translucent gradient behind the navigation bar.

## 1.1.094 · 2026-12-14

- Overlay the typing indicator beneath the conversation header and fade the header into the message list.

## 1.1.093 · 2026-12-14

- Defer chat list updates while a message context menu is open.

## 1.1.092 · 2026-12-14

- Show image files in chat previews even when they were previously sent as generic attachments.

## 1.1.091 · 2026-12-14

- Use the same attachment filename for the local copy and message metadata, preserving spaces and file extensions.

## 1.1.090 · 2026-12-14

- Keep incoming message receipts from blocking outgoing messages and clear the composer only after a message enters local history.

## 1.1.089 · 2026-12-13

- Restore keyboard focus handoff when sending chat messages and retain the shorter dictation wait.

## 1.1.088 · 2026-12-13

- Restore the original chat input as first responder after sending and shorten the wait for final dictation text.

## 1.1.087 · 2026-12-13

- Open the contact editor from the chat header and prefill the SIP address for unsaved contacts.

## 1.1.086 · 2026-12-13

- Include the app version and Git build revision in the SIP User-Agent alongside the device model identifier.

## 1.1.085 · 2026-12-13

- Set the SIP User-Agent to AamzonBerry followed by the device model identifier.

## 1.1.084 · 2026-12-13

- Wait for SIP deregistration before switching saved accounts and keep the current account if deregistration fails.

## 1.1.083 · 2026-12-13

- Send delivery and read receipts as direct message/imdn+xml SIP messages using the original message ID.

## 1.1.082 · 2026-12-13

- Send typing indicators as uncompressed application/im-iscomposing+xml SIP messages without CPIM wrapping.

## 1.1.081 · 2026-12-13

- Start SIP registration for the selected account before waiting for old push routes and token revocations.

## 1.1.080 · 2026-12-13

- Add saved SIP account management with account switching and confirmed deletion of the account directory and saved credentials.

## 1.1.079 · 2026-12-13

- Require a choice before saving passwords on manual sign-in, and limit typing indicators to active SIP sessions.

## 1.1.078 · 2026-12-13

- Allow resending a failed message from its context menu as a new chat entry while retaining the original.

## 1.1.077 · 2026-12-13

- Show outgoing media from a local copy before uploading and preserve its preview when the upload fails.

## 1.1.076 · 2026-12-13

- Start loading thumbnails when an already visible outgoing message receives its uploaded attachment.

## 1.1.075 · 2026-12-13

- Show submitted messages immediately in local chat and retain failed sends with a red envelope and an error alert.

## 1.1.074 · 2026-12-13

- Clear submitted text from the composer immediately and restore it if sending fails, while preserving any newly typed text.

## 1.1.073 · 2026-12-13

- Page earlier conversation rows using a SQLite timestamp and message ID cursor. Insert measured rows in small batches and compensate the scroll offset.

## 1.1.072 · 2026-12-12

- Isolate contacts, chat history, Linphone databases, attachments, thumbnails, logs, and share jobs by SIP extension and domain. Start with fresh account folders and preserve the saved login credentials.

## 1.1.071 · 2026-12-12

- Seed newly initialized contacts with Support, extension 1006, and add long-press deletion to the contacts list.

## 1.1.070 · 2026-12-12

- Mark the target conversation as read when opening it from an avatar or notification shortcut, including before SIP registration completes.

## 1.1.069 · 2026-12-12

- Limit unread sender avatars to the available navigation bar space after reserving room for the title and call controls.

## 1.1.068 · 2026-12-12

- Show up to two unread senders as tappable avatars in the chat toolbar, with a dismiss button that hides existing reminders until new messages arrive.

## 1.1.067 · 2026-12-12

- Request older chat messages sooner and show a loading indicator while their layout is being prepared.

## 1.1.066 · 2026-12-12

- Restore the 1.1.062 SwiftUI keyboard handoff after the native input experiment dismissed the keyboard on iPhone.

## 1.1.065 · 2026-12-12

- Transfer first responder directly to an invisible UIKit text view during a send so the keyboard has a continuous input target.

## 1.1.064 · 2026-12-12

- Restore composer focus immediately after ending editing, before waiting for the dictated text and sending.

## 1.1.063 · 2026-12-12

- Move focus to chat history before sending so system dictation can finish, then restore composer focus.

## 1.1.062 · 2026-12-12

- Keep the same keyboard layout during the send focus handoff to avoid a visible flash.

## 1.1.061 · 2026-12-12

- Use a numeric input during the temporary focus handoff to interrupt keyboard dictation while keeping a keyboard visible.

## 1.1.060 · 2026-12-12

- Restore the 1.1.058 send flow after the keyboard editing confirmation introduced in 1.1.059 prevented sending.

## 1.1.059 · 2026-12-12

- Wait for UIKit to confirm both ends of the keyboard focus handoff and for the transcript to settle before sending. Retry the handoff once without dismissing the keyboard.

## 1.1.058 · 2026-12-12

- Transfer text input focus when sending to give system dictation time to commit without explicitly dismissing the keyboard.

## 1.1.057 · 2026-12-12

- End keyboard editing before sending so iOS can commit dictation, then restore composer focus.

## 1.1.056 · 2026-12-12

- Show the unread count as a separate toolbar button alongside the standard back button.

## 1.1.055 · 2026-12-12

- Stack the conversation back arrow and unread count vertically on iPhone Duo.

## 1.1.054 · 2026-12-12

- Combine the unread count and back arrow into a single conversation button.
- Keep the keyboard focused when sending from the chat composer.

## 1.1.053 · 2026-12-12

- Turn in-app message sounds off by default and show the total unread messages from other chats beside the conversation back button.

## 1.1.052 · 2026-12-12

- Request complete notification authorization for installations that are missing sound support and log the system settings used for lock-screen alerts.

## 1.1.051 · 2026-12-12

- Enable foreground message sound and vibration by default while keeping saved choices.
- Include sound and alert permissions when requesting badge access during initial notification setup.

## 1.1.050 · 2026-12-12

- Use a transparent e mark over a single solid background on both startup screens.

## 1.1.049 · 2026-12-12

- Embed the blue background directly in the launch storyboard so the system can render it without resolving a named color.

## 1.1.048 · 2026-12-12

- Use a dedicated iOS launch storyboard with the same blue background and icon as the in-app loading screen.

## 1.1.047 · 2026-12-12

- Match the startup background to the dark blue used in the app logo.

## 1.1.046 · 2026-12-12

- Show the Crocodile Call icon from the iOS launch screen through login restoration.

## 1.1.045 · 2026-12-12

- Sync the app icon badge with the message push server as local unread counts change.

## 1.1.044 · 2026-12-12

- Leave the extension blank for new sign-ins and move SIP, image, attachment, and diagnostic endpoints to a server configuration sheet.
- Share media endpoint preferences with the system share extension.

## 1.1.043 · 2026-12-12

- Submit diagnostic logs through logs.amazonberry.win.

## 1.1.042 · 2026-12-12

- End keyboard editing before sending a chat draft so system dictation can commit its final text.

## 1.1.041 · 2026-12-12

- Request photo library access when opening the attachment picker and keep the system picker available if access is denied.
- Use SwiftUI paging for the review of photos and videos chosen from the system picker.

## 1.1.040 · 2026-12-12

- Review and adjust which items to send after selection in the system photo picker.

## 1.1.039 · 2026-12-12

- Send after confirming the system photo picker and bound the time spent reading its selected files.

## 1.1.038 · 2026-12-12

- Dismiss the photo preview and picker in order before sending, and time out photo reads that never complete.

## 1.1.037 · 2026-12-12

- Register regular APNs notifications for new messages and open the sender’s conversation when a notification is tapped.

## 1.1.036 · 2026-12-12

- Use attach.amazonberry.win for attachments in the app and share extension, including links saved with the previous domain.

## 1.1.035 · 2026-12-12

- Register VoIP push credentials and let CallKit handle incoming calls while the app reconnects to SIP.

## 1.1.034 · 2026-12-12

- Add Korean for the app and share extension.
- Translate the chat message Copy action in all supported languages.

## 1.1.033 · 2026-12-12

- Show newly received photos after preparing their thumbnail and row dimensions. Show a retry action if preparation fails.
- Revert aspect ratio metadata in the attachment message format.

## 1.1.031 · 2026-12-12

- Resize newly received image rows to the thumbnail’s aspect ratio once it loads.

## 1.1.030 · 2026-12-11

- Move emoji into the chat composer’s add menu and widen the message field.

## 1.1.029 · 2026-12-11

- Measure history pages before inserting them into the reusable chat list and hold the visible message in place.
- Reserve image dimensions before displaying thumbnails, keeping native message actions and navigation chrome.

## 1.1.028 · 2026-12-11

- Render the conversation in one lazy list so older rows appear during scrolling without inserting pages or correcting the scroll position.

## 1.1.027 · 2026-12-11

- Restore the native message context menu and translucent chat navigation bar.
- Keep the chat list upright and preserve the visible message position during history pagination on iOS 18 and later.

## 1.1.026 · 2026-12-11

- Present long-press message actions without animating a preview of the message bubble.

## 1.1.025 · 2026-12-11

- Hide the system scroll edge tint over messages in the inverted chat list on iOS 26.

## 1.1.024 · 2026-12-11

- Load older chat messages beyond the visible rows without repositioning the scroll view after each page.

## 1.1.023 · 2026-12-11

- Wait for scrolling and the top bounce to settle before prepending older messages, then restore the visible row without animation.

## 1.1.022 · 2026-12-10

- Restore Linphone delivery and read listeners for pending outgoing messages, including HTTPS shares, after returning to the app or registering again.
- Read the current SDK message state when restoring a listener to catch up on earlier receipts, and remove the two-second database polling loop.

## 1.1.021 · 2026-12-10

- Linphone 数据目录迁入 App Group。系统分享先写入 SDK 的已发消息记录，再使用现有 HTTPS 接口发送。
- 主 App 在前台读取 SDK 的 IMDN 状态，按账号、收件人和消息 ID 更新系统分享的信封。

## 1.1.020 · 2026-12-10

- 通话和 App 内消息恢复由 Linphone SDK 处理。聊天记录分别保存本地 UUID 和 SDK 的协议消息 ID。
- 引用使用 SDK 的原消息标识。HTTPS 系统分享沿用现有发送接口，其代发消息的回执仍需验证。
- 服务端需要支持向常规 SIP 注册地址投递消息。

## 1.1.019 · 2026-12-10

- 引用以原消息的收发方向识别发送人。显示名随本地通讯录更新，找不到原消息时不再猜测发送人。

## 1.1.018 · 2026-12-10

- 系统分享页先显示加载状态，联系人和最近分享排序在后台读取，避免启动时等待聊天数据库。

## 1.1.017 · 2026-12-10

- 图片引用显示小缩略图，跳转后短暂高亮原消息。
- App 内转发与系统分享共用最近分享排序，成功转发会更新收件人的排序。

## 1.1.016 · 2026-12-10

- 聊天和系统分享统一使用客户端生成的 CPIM/IMDN 消息 UUID。引用使用 GSMA RCS 引用字段，送达和已读回执按同一个消息 UUID 更新，包括应用重启后收到的回执。
- 消息通过独立的 SIP MESSAGE 注册送达，Linphone SDK 继续负责电话。升级需同时部署支持该注册方式的 SIP 服务端及接受完整 CPIM 的 token-api。

## 1.1.015 · 2026-12-10

- 修复备用 CPIM 引用的命名空间，收件端可读取引用并查找原消息。
- 发送引用回复和返回最新消息时，以实际最后一条消息定位，避免跳到空白区域。

## 1.1.014 · 2026-12-10

- 引用时优先用 Linphone 消息 ID 找原文，并检查历史记录。仅在本地聊天记录里有原文时，仍可用标准 CPIM 引用头发送。

## 1.1.013 · 2026-12-10

- 引用回复恢复由 Linphone 跟踪送达和已读回执。
- 返回最新消息按钮与引用回复发送后，按滚动区域实际底部定位，取消旧分页位置恢复。

## 1.1.012 · 2026-12-10

- 新引用回复使用 GSMA RCS 的 CPIM 引用头，发送后返回聊天底部。从引用跳回旧消息后，可点向下箭头返回最新消息。

## 1.1.011 · 2026-12-10

- 引用摘要移到聊天气泡外，用小字显示。点按可定位原消息，并在需要时加载更早的记录。

## 1.1.010 · 2026-12-10

- 长按自己或对方的消息可引用回复，输入框上方显示可取消的引用预览。收件方聊天中显示原发件分机与消息摘要。

## 1.1.009 · 2026-12-10

- 修复上滑加载旧消息时跳到列表顶部的问题。分页后按加载前的屏幕位置恢复原消息。

## 1.1.008 · 2026-12-10

- 上滑加载更早的聊天消息时保留当前可见消息的位置，移除分页插入后的强制回跳。

## 1.1.007 · 2026-12-10

- 附件选择网格在视频右下角显示播放标识和时长。
- 有限照片权限下可从附件选择页授权更多照片，完成后刷新原页面并保留有效的附件选择。

## 1.1.006 · 2026-12-10

- 修复从聊天窗口快捷拨号时，通话页未随拨号号码更新联系人头像和姓名的问题。

## 1.1.005 · 2026-12-10

- 聊天窗口右上角新增直接拨号和聊天设置。
- 聊天设置支持添加或移除好友、按会话静音，以及按日期浏览聊天里的照片和视频。

## 1.1.004 · 2026-12-09

- 进入后台时立即向 SIP 服务器注销本机注册，回到前台后自动重新注册。本地登录和已建立的通话保留。

## 1.1.003 · 2026-12-09

- 离线补收的文字消息使用原始发送时间，并按发送时间插入聊天记录。

## 1.1.002 · 2026-12-09

- 系统分享的好友列表按最近成功分享时间倒序排列，未分享过的好友沿用原有姓名顺序。

## 1.1.001 · 2026-12-09

- 普通聊天默认以 CPIM 封装文字、链接和附件，并通过 IMDN 请求送达与显示回执。收到 SIP 415 时自动尝试兼容格式。
- HTTPS 分享请求标准封装，配套令牌服务更新后按同一标准投递。旧服务仍可读取原消息正文。
- 会话移除手动开启标准回执的选项。旧消息及旧回执仍可读取。
- 设置里的 App 版本显示为 1.1.001，编译版本继续显示 Git 提交号。后续每次 App 更新，第三段加 1，保留至少三位数字。
