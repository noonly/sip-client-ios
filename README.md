# SIP iOS 客户端

用 Xcode 打开 `SIPClient.xcodeproj`。运行在 iOS 17 或更高版本上。用 SIP 分机账号登录后，可发送文字和表情。聊天记录保存在当前设备，按 SIP 账号区分。

## 语音、图片和文件

这是自制客户端之间的功能。用 `tt.amazonberry.win` 的 SIP 账号登录后，在聊天窗口选择图片、录音或文件。App 与诊断日志共用账号令牌，收件人可以在聊天里点开文件。每个附件最多 10 MB，服务端保留七天。

上传端点为 `POST /upload`，请求体是文件，`X-SIP-Recipient` 是收件人的 SIP 用户名。Worker 向账号服务解析收件人的用户 ID，然后将文件和双方用户 ID 存入私有 R2。返回的附件编号为 48 个十六进制字符。SIP 消息以 `SIPCLIENT-ATTACHMENT:` 开头，随后是 Base64 编码的 UTF-8 JSON，字段为 `id`、`kind`（`image`、`voice` 或 `file`）和 `name`。下载端点是 `GET /files/{id}`，只有发送者和指定收件人可以访问。两个端点都使用 HTTPS Bearer JWT。

## 部署附件 Worker

先部署 SIP 账号服务的 `POST /auth/token/recipient`。设置 Worker 的 JWT 验签公钥，并把账号服务的 `TOKEN_DIRECTORY_SECRET` 同步到 Worker 的 `ATTACHMENT_DIRECTORY_SECRET`。

在 `cloudflare/` 中运行：

```sh
npx wrangler login
npx wrangler r2 bucket create sip-client-attachments
npx wrangler r2 bucket lifecycle add sip-client-attachments expire-attachments attachments/ --expire-days 7
npx wrangler deploy
npx wrangler secret put JWT_PUBLIC_KEY < public.pem
npx wrangler secret put ATTACHMENT_DIRECTORY_SECRET
```

## 语音通话

在「电话」打开拨号键盘，输入分机号并点「拨号」。App 在前台且已注册时，来电会显示接听和拒接按钮。首次通话需要允许麦克风访问。接通后可以静音、切换扬声器和挂断。

语音通话使用项目固定版本的 Linphone SDK 5.5.47（无视频版）。首次构建时 Xcode 会下载 SDK。通话和消息共用 Linphone SDK 的 SIP 注册。当前支持前台来电，尚未接入后台推送和系统来电界面。

## 提交 SIP 诊断日志

诊断服务使用独立 Worker 和私有 R2 桶。App 只提交预览中的诊断字段，包括消息编号、SIP 状态、回执与通话事件。最近日志超过 128 KiB 时，预览和上传使用能放进限制的最新记录。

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
