export const englishPrivacy = `<p>This Privacy Policy explains how the developer and operator of Crocodile Call ("we", "us", or "our") handles personal information when you use the Crocodile Call application and its associated communication services. Crocodile Call provides account-based messaging, file sharing and internet voice calls.</p>

  <h2>1. Information we process</h2>
  <ul>
    <li><strong>Account and authentication information.</strong> Your account identifier or extension number, server address, authentication credentials and session tokens are used to sign in and authorize access to communication services. If you save your sign-in information, credentials and tokens are stored using the device's secure credential storage.</li>
    <li><strong>Messages and shared content.</strong> When you send or receive communications, the service processes message text, images, videos, audio recordings, files, links, sender and recipient identifiers, message IDs, timestamps and delivery or read status. Typing indicators are processed to provide real-time conversation features.</li>
    <li><strong>Voice communications.</strong> We process the information required to establish and relay calls, such as account identifiers, call IDs, call status, timestamps, duration and network connection information. Live microphone audio is transmitted to the intended participant and may pass through a media relay when required. The app does not provide automatic recording of live calls.</li>
    <li><strong>Contacts and device data.</strong> Contact entries you create in the app, avatars, chat history, call history and downloaded media are stored on your device. If you enable notifications, we process the device's notification token and account association to deliver notifications. Network addresses and connection or device information may be processed for authentication, delivery, security and troubleshooting.</li>
    <li><strong>Diagnostic reports and support requests.</strong> The app maintains local diagnostic logs. If you choose to submit a report, we receive the selected logs and an account and report identifier. Logs may include communication metadata, protocol events, errors, call or message identifiers, and message contents appearing in diagnostic records. If you email support, we process your contact details and the information you provide.</li>
  </ul>

  <h2>2. How we use information</h2>
  <p>We use information to authenticate users, route calls and messages, deliver and synchronize communications and attachments, provide notifications, operate account and security controls, diagnose technical issues, respond to support requests and maintain the reliability of the service.</p>
  <p>The app does not use personal information for advertising, cross-app tracking or the sale of personal information.</p>

  <h2>3. Device permissions and local storage</h2>
  <p>Microphone access is used for calls and voice messages. Camera access is used when you choose to capture media. Photo library access is used to select or save media according to the permissions you grant. You can manage these permissions and notification settings in iOS Settings. The app uses local storage and an App Group shared with its own share extension to retain account-specific data and send content you choose to share.</p>
  <p>When a link preview is requested, the app may contact the linked website or services that provide its metadata or thumbnail. These services receive standard network request information, such as your IP address, and their own privacy policies apply.</p>

  <h2>4. Sharing and service providers</h2>
  <p>Communications and attachments are shared with the recipients you select. We use communication servers, authentication services, media relays and infrastructure providers to establish connections and deliver data. Cloudflare provides network services and storage for attachments and submitted diagnostic reports. Apple provides operating-system services, including push notifications and system call integration. These providers process information as needed to provide their services.</p>
  <p>We require service providers that process personal information on our behalf to protect that information consistently with this policy and applicable privacy requirements. We may disclose information where required by law or where reasonably necessary to protect the security of the service and the rights or safety of users. If you configure a separate communication or storage server, that server's operator may process data under its own privacy policy.</p>

  <h2>5. Retention and deletion</h2>
  <ul>
    <li>Local messages, call history, contacts, attachments and caches are retained until you delete them, clear the relevant storage or remove the associated local account data. Copies already received by other participants may remain on their devices.</li>
    <li>Attachments hosted on our default Cloudflare service are available to authorized recipients for up to seven days after upload and are subject to automatic storage expiration. Downloaded copies can remain on the recipient's device.</li>
    <li>Local diagnostic logs are configured to retain the most recent 30 days. Submitted reports are available through the diagnostic service for up to three days and are subject to automatic storage expiration.</li>
    <li>Account information is retained while needed to provide the account and service. Server-side message and delivery records may be retained to support offline delivery, synchronization, security, legal compliance and service operation. Server-side retention can depend on the configured service.</li>
  </ul>

  <h2>6. Your privacy choices and rights</h2>
  <p>You can manage or withdraw device permissions in iOS Settings, choose whether to submit diagnostic reports, clear local data using the app's settings and remove saved accounts from the device. Removing local account data does not necessarily delete information held on a server.</p>
  <p>You may contact us to request access to, correction of, or deletion of personal information, closure of an account, or withdrawal of consent where applicable. Use the email address below and identify the account or service concerned. We may verify your identity before acting on a request. Some data may be retained when required by law or necessary for security and legitimate service operations. Rights may vary depending on your jurisdiction.</p>

  <h2>7. Security and international processing</h2>
  <p>We use access controls, authenticated services, secure credential storage, and encrypted transport where supported by the communication configuration. Attachments and diagnostic reports on our default services require authorization. The service may process information in countries other than your country of residence through infrastructure and service providers. We take reasonable steps to safeguard personal information during processing and transmission.</p>

  <h2>8. Children's privacy</h2>
  <p>Crocodile Call is intended for general communication and is not specifically directed to children. We do not knowingly collect personal information from children in violation of applicable law. A parent or guardian who believes that a child has provided personal information without the required consent may contact us.</p>

  <h2>9. Changes to this policy</h2>
  <p>We may update this policy as the service, applicable law or privacy practices change. The current version will be published on this page with its updated effective date.</p>

  <h2>10. Contact</h2>
  <p>For privacy questions, account or data deletion requests, or other concerns, contact Crocodile Call support at <a href="mailto:support@amazonberry.win">support@amazonberry.win</a>.</p>`;
export const styles = `
    :root { color-scheme: light dark; --background: #ffffff; --ink: #172039; --muted: #536078; --line: #e0e5ef; --accent: #1859b5; }
    @media (prefers-color-scheme: dark) { :root { --background: #101421; --ink: #edf0f8; --muted: #b1bdd2; --line: #343d50; --accent: #90b9ff; } }
    * { box-sizing: border-box; }
    body { margin: 0; background: var(--background); color: var(--ink); font: 17px/1.7 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }
    main { max-width: 800px; padding: 56px 24px 72px; margin: 0 auto; }
    header { border-bottom: 1px solid var(--line); margin-bottom: 32px; padding-bottom: 26px; }
    .app { color: var(--accent); font-weight: 650; margin: 0 0 6px; }
    h1 { font-size: clamp(34px, 6vw, 44px); line-height: 1.18; letter-spacing: -0.04em; margin: 0 0 10px; }
    h2 { font-size: 21px; line-height: 1.35; margin: 36px 0 12px; letter-spacing: -0.02em; }
    p, ul { margin: 0 0 16px; }
    ul { padding-left: 24px; } li { margin: 8px 0; }
    .date { color: var(--muted); font-size: 15px; margin: 0; }
    a { color: var(--accent); text-underline-offset: 3px; overflow-wrap: anywhere; }
    footer { border-top: 1px solid var(--line); margin-top: 40px; padding-top: 20px; color: var(--muted); font-size: 15px; }
  `;
