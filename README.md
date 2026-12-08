# SIP iOS 客户端

用 Xcode 打开 `SIPClient.xcodeproj`。运行在 iOS 17 或更高版本上。用 SIP 分机账号登录后，可发送文字和表情。聊天记录保存在当前设备，按 SIP 账号区分。

## 语音、图片和文件

这是自制客户端之间的功能。发送端通过 HTTPS 上传附件，SIP 消息携带下载地址。收件端打开附件时，才从设定的 HTTPS 服务下载。两端需在「设置 → 附件服务」填写同一个 HTTPS 地址，发送端还需输入上传令牌。上传令牌仅保存在当前登录会话。

可以使用项目自带的 Python 3.9+ 服务。先在运行服务的机器上设置环境变量 `SIP_ATTACHMENT_TOKEN` 为至少 24 字符的随机令牌，例如用 `openssl rand -hex 24` 生成。然后运行：

```sh
python3 attachment_server.py --directory ./private-attachments
```

默认监听 `127.0.0.1:8765`，由你现有的 HTTPS 反向代理提供客户端可访问的地址。也可以用 `--bind 0.0.0.0 --cert fullchain.pem --key privkey.pem` 直接提供 HTTPS。客户端要求证书受设备信任。每个附件最多 10 MB，下载链接 7 天后失效。拿到完整下载链接的人可以读到附件，请按私密链接保存。只有 SIP 已连接且系统允许应用运行时，客户端才能接收消息。

## 部署在 Cloudflare

`cloudflare/` 包含可以替换本机 Python 服务的 Worker 和 Wrangler 配置。保留 R2 桶为私有，只让 Worker 访问。上传使用 Worker Secret `SIP_ATTACHMENT_TOKEN`，下载使用随机私密链接。Worker 在第 7 天停止提供下载，R2 生命周期规则负责清理存储。

在装有 Node.js 的机器上，进入 `cloudflare/`，登录你要使用的 Cloudflare 账号，并确保账号已启用 R2：

```sh
npx wrangler login
npx wrangler r2 bucket create sip-client-attachments
npx wrangler r2 bucket lifecycle add sip-client-attachments expire-attachments attachments/ --expire-days 7
npx wrangler deploy
npx wrangler secret put SIP_ATTACHMENT_TOKEN
```

设置 Secret 时输入一个新生成的附件令牌，例如用 `openssl rand -hex 24` 生成。两台客户端在「设置 → 附件服务」填写部署后输出的 HTTPS 地址，发送端填写该附件令牌。可以先用 `workers.dev` 地址，无需迁移 SIP 域名，也无需修改 SIP 服务。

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
