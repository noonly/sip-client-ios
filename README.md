# SIP iOS 客户端

用 Xcode 打开 `SIPClient.xcodeproj`。运行在 iOS 17 或更高版本上。用 SIP 分机账号登录后，可发送文字和表情。聊天记录保存在当前设备，按 SIP 账号区分。

## HTTPS 自动优选

1.1.126 起，主 App 和分享扩展只对 auth、attach、logs 三个 amazonberry.win 域名的 HTTPS 443 请求启用优选。无显式代理时，后台对每个域名的 DNS 返回地址和 4 个已核实的备用地址去重，最多检查 20 个，每批最多 4 个。探测使用无账号信息的 HEAD /，2 秒超时，验证 TLS、HTTP 状态和 CF-Ray。按总耗时选出前 3 个，Wi-Fi、蜂窝及其他网络分别缓存 6 小时。首次启动没有缓存时业务请求可直接使用系统 DNS。切网重新测速。低数据模式沿用系统网络。

1.1.128 起，系统为目标域名配置 HTTP CONNECT 或 SOCKS5 代理时，测速和优选请求都通过该代理连接。先测附件服务，再测认证与日志。每个域名通过系统默认路径和 4 个候选地址分别请求 /cdn-cgi/trace，超时 12 秒，只保留出口地区与系统路径一致的候选地址。代理排名仅在内存中保留，5 分钟后按需更新，切网或从后台返回时重新验证。无法验证、代理不受支持或所有地址失败时交给系统原有网络配置处理。未设置显式代理的全隧道 VPN 由系统路由，沿用无显式代理的检测方式。

本地 EDGE proxy 日志中 region 表示系统线路出口地区，matched 表示出口地区一致的候选数量。后续 EDGE 记录中的 edge 表示使用优选地址，dns 表示使用系统默认路径（含系统代理）。日志不保存出口 IP，地区字段不会上传。

URLSession 通过仅绑定 127.0.0.1 的 CONNECT 转发器连接指定地址，转发器只允许对应域名的 443 端口，TLS 仍由 URLSession 处理。下载可以切换地址重试，写请求只有确认尚未发送时才自动重试。自定义服务器、MQTT 及 WebRTC 保持原线路。

诊断日志中 EDGE 的 dns、best、tcp、tls、first 和 MQTT connectMs 单位均为毫秒。复用连接或系统缺少时间戳时对应值可为 0。每次提交仍由用户预览和确认。需同步部署 cloudflare/diagnostics 下的 Worker 以接收新字段。

## MQTT 聊天协议（feature/mqtt-chat）

App 内发送、转发和 iOS 系统分享统一使用 `chat/<接收者>/<发送者>/<消息UUID>`，QoS 1、`retain=false`，Broker 在下行 Topic 末尾附加 Unix 毫秒时间。消息正文为 UTF-8 JSON，身份和消息 ID 只从已认证的 Topic 取得，不从正文中读取时间、发送者或接收者。

```json
{"type":"text","content":"好的","reply_to":"550e8400-e29b-41d4-a716-446655440000"}
```

- `text` / `link` 使用 `content`。`reply_to` 可选，为原消息小写 UUID。引用只在同一会话内关联原消息，支持已有本地缩略图和定位原文。
- `image` / `video` / `voice` / `file` 使用 `attachment: {"id":"R2 对象 ID","name":"文件名","duration":12.5}`，图片附件可包含实际显示方向的像素 `width`、`height`，接收方据此提前预留显示空间。`duration` 可选，`content` 和 `reply_to` 同样可选。文件 ID 为 48 位十六进制字符；客户端下载地址根据自己的附件服务器配置生成。
- 从 1.1.124 起，实时信令使用 `call/<接收方>/<发送方>/<callId>/<action>`，订阅 `call/<本人>/+/+/+`，QoS 0、retain=false。同一通电话的双向信令使用同一个小写 UUID。邀请携带 `media` 和 Unix 秒数 `expires`，offer 和 answer 携带 `sdp`，candidate 携带 `candidate` 对象，其他控制动作发送 `{}`。
- `call_log` 为主叫发出的持久通话记录，Topic 的消息 UUID 等于 `callId`，例如 `{"type":"call_log","callId":"550e8400-e29b-41d4-a716-446655440000","result":"connected","duration":42}`。结果为 `connected`、`timeout`、`cancel`、`reject`、`busy` 或 `failed`；`duration` 是接通秒数，未接通为 0。双方立即记录本地通话，收到主叫记录后按 callId 合并，主叫未成功提交则在下次连接重试。
- 投递及已读回执继续使用独立 `ack/<接收者>/<发送者>/<原消息UUID>` Topic，正文为 `delivered` 或 `read`。输入状态继续使用独立 `typing` Topic，正文为 `1` 或 `0`。通话记录本身不增加聊天未读数，也不发送消息已读回执。

五层信令需要同时更新 Broker、voip.conf 及通话双方客户端。未获通话订阅权限时聊天仍可使用。邀请可在过期前补发，不依赖聊天历史同步完成。以下 SIP 部署说明保留供旧分支参考。

## 语音、图片和文件

这是自制客户端之间的功能。用 `tt.amazonberry.win` 的 SIP 账号登录后，在聊天窗口选择图片、录音或文件。App 与诊断日志共用账号令牌，收件人可以在聊天里点开文件。每个附件最多 10 MB。收件端保存文件并确认后，服务端删除附件。未收取的附件最多保留七天。

上传端点为 `POST /upload`，请求体是文件，`X-SIP-Recipient` 是收件人的 SIP 用户名。Worker 从 JWT 的 `sip_address` 确认发送者，并把发送者与收件人的完整 SIP 地址随文件存入私有 R2。返回的附件编号为 48 个十六进制字符。SIP 消息以 `SIPCLIENT-ATTACHMENT:` 开头，随后是 Base64 编码的 UTF-8 JSON，字段为 `id`、`kind`（`image`、`voice` 或 `file`）和 `name`。下载端点是 `GET /files/{id}`，只有指定收件人可以下载。收件端下载后保留本机副本。R2 的生命周期规则负责清理附件，Worker 对上传满 7 天的附件停止提供下载。发送者直接使用本机副本。各端点使用 HTTPS Bearer JWT。超过 10 MB 的视频通过 `/upload/video` 分片上传，每片最多 10 MiB。升级时先更新收件端 App，再部署移除下载确认端点的附件 Worker，避免旧版 App 重复请求该端点。

从 iOS「照片」打开系统分享菜单并选择「鳄鱼通话」，可以在弹窗中查看好友头像和姓名、多选收件人，照片和视频合计最多分享 10 个。视频每个最多 500 MB，其他附件每个最多 10 MB。先在主 App 登录一次。点「发送」后，分享扩展会把已确认的媒体和收件人保存到 App Group。打开主 App 后，它在 SIP 注册成功后发送。收到视频后，可在聊天中点开播放。

## 部署附件 Worker

先更新 SIP 账号服务，让它在登录和续期签发的 JWT 中携带 `sip_address`。Worker 只需要 JWT 验签公钥。附件保留七天，期间应避免把同一 SIP 地址重新分配给其他人。

在 `cloudflare/` 中运行：

```sh
npx wrangler login
npx wrangler r2 bucket create sip-client-attachments
npx wrangler r2 bucket lifecycle add sip-client-attachments expire-attachments attachments/ --expire-days 7
npx wrangler deploy
npx wrangler secret put JWT_PUBLIC_KEY < public.pem
```

## 语音通话

在「电话」打开拨号键盘，输入分机号并点「拨号」。App 在前台且已注册时，来电会显示接听和拒接按钮。首次通话需要允许麦克风访问。接通后可以静音、切换扬声器和挂断。

当前分支通过 MQTT 交换通话信令，通过 WebRTC 传输音频。接通后可在后台保留连接。从 1.1.125 起，真机通过 PushKit 注册独立的 VoIP Token（/voip-device）。后台来电用推送中的 id、caller、callee、expires 上报 CallKit，恢复 MQTT 后按同一 UUID 确认邀请，再通过 WebRTC 接听。锁屏冷启动需要保存登录信息、设备重启后至少解锁一次，并提前允许麦克风访问。模拟器仅验证 MQTT 前台通话。

## 提交 SIP 诊断日志

诊断服务使用独立 Worker 和私有 R2 桶。App 只提交预览中的诊断字段，包括消息编号、SIP 状态、回执与通话事件。设备按本地日期保留最近 30 天，可多选日期合并上传。报告超过 1 MiB 时按日保留最新记录。

从 1.1.123 起，`COMPOSER` 记录输入焦点、键盘显示与隐藏、发送时是否有待确认文字、清空方式和入队结果。同一个消息 UUID 可关联 `MESSAGE` 记录。`next` 只记录发送后 10 秒内第一次非空草稿变化的间隔，无法判定内容来自听写还是打字。日志时间为 UTC。扩展报告还包含 MQTT、推送、角标和部分 WebRTC 状态，不含正文、音频或令牌。

部署新版诊断 Worker 后才能上传完整扩展报告。旧 Worker 返回 HTTP 400 时，可在预览中复制完整报告或选择仅提交基础日志。后者不含扩展事件。

在 `cloudflare/diagnostics/` 配置 Worker。上传端点 `POST /diagnostics` 使用账号服务签发的 RS256 JWT，验证签发方、密钥 ID、用途、有效期和 `diagnostics:submit` 权限。报告提交者使用 JWT 的 `sub`，存入 R2 对象元数据。

设置 `wrangler.toml` 中的签发方和密钥 ID，再部署 Worker。已有桶和管理令牌可以继续使用。首次部署时创建私有桶及三天的过期规则，并为管理端生成独立读取令牌（`openssl rand -hex 24`）。

```sh
npx wrangler r2 bucket create sip-client-diagnostics
npx wrangler r2 bucket lifecycle add sip-client-diagnostics expire-reports reports/ --expire-days 3
npx wrangler deploy
npx wrangler secret put JWT_PUBLIC_KEY < public.pem
npx wrangler secret put DIAGNOSTICS_READ_TOKEN
```

管理页使用诊断编号和读取令牌查看提交者 ID 与报告，也可下载 `.txt`。报告超过 72 小时就无法通过 Worker 读取，R2 生命周期规则负责删除对象。iOS 用户用 tt.amazonberry.win 的 SIP 账号正常登录后，在「设置 → 本机记录 → 消息日志」预览并提交。App 按需获取和续期访问令牌，成功后可复制或分享诊断编号。

### iOS 系统分享

分享扩展在用户选择收件人后，使用共享钥匙串里的独立刷新令牌。主 App 登录时为扩展准备这份会话。扩展先上传媒体到附件 Worker，再调用 `https://auth.amazonberry.win/auth/token/message`。文字和链接直接提交消息。收到 `202 Accepted` 后，分享页显示已提交，主 App 可从 App Group 的 SQLite 读取发送记录。SIP 投递与已读回执沿用同一消息 ID。分享上传需要扩展保持运行，未完成的任务保存在共享队列中，可重试。

上线时先部署配套服务端 `feature/shared-chat-sharing` 的 SIP 进程、令牌 CGI 和 Nginx 新路由，再发布此版本。附件 Worker 使用现有上传端点。

系统分享同一张照片给多位好友时，`POST /upload/group` 接收 `X-SIP-Recipients` JSON 数组，最多 50 位。每张照片只创建一个 R2 对象，各条消息共享附件 ID，Worker 按对象的收件人名单授权下载。部署时先更新附件 Worker，再安装新版客户端。
