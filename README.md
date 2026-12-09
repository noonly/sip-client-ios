# SIP iOS 客户端

用 Xcode 打开 `SIPClient.xcodeproj`。运行在 iOS 17 或更高版本上。用 SIP 分机账号登录后，可发送文字和表情。聊天记录保存在当前设备，按 SIP 账号区分。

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

语音通话使用项目固定版本的 Linphone SDK 5.5.47（无视频版）。首次构建时 Xcode 会下载 SDK。通话和消息共用 Linphone SDK 的 SIP 注册。当前支持前台来电，尚未接入后台推送和系统来电界面。

## 提交 SIP 诊断日志

诊断服务使用独立 Worker 和私有 R2 桶。App 只提交预览中的诊断字段，包括消息编号、SIP 状态、回执与通话事件。设备按本地日期保留最近 30 天，可多选日期合并上传。报告超过 1 MiB 时按日保留最新记录。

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
