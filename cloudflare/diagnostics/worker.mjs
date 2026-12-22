import { authorizeJWT } from "../jwt.mjs";

const MAX_BYTES = 1024 * 1024;
const MAX_AGE_MS = 3 * 24 * 60 * 60 * 1000;
const ID = /^[a-f0-9]{32}$/;
const PREFIX = "reports/";
const encoder = new TextEncoder();
const TIME = "\\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\]";
const ID_FIELD = "[A-Za-z0-9_.+~@%-]{1,128}";
const USER = "[A-Za-z0-9_.+~-]{1,64}";
const reportLine = new RegExp([
  `^DAY [0-9]{4}-[0-9]{2}-[0-9]{2}$`,
  `^${TIME} MESSAGE Outgoing id=${ID_FIELD} type=(?:text|voice|image|file) from=${USER} to=${USER}$`,
  `^${TIME} MESSAGE Sent id=${ID_FIELD} status=[1-6][0-9]{2} from=${USER} to=${USER}$`,
  `^${TIME} MESSAGE Incoming id=${ID_FIELD} type=(?:text|voice|image|file) from=${USER} to=${USER} state=(?:Read|Delivered)$`,
  `^${TIME} MESSAGE Read id=${ID_FIELD} from=${USER} to=${USER}$`,
  `^${TIME} RECEIPT (?:Incoming|Outgoing) id=${ID_FIELD} from=${USER} to=${USER} state=(?:Read|Delivered)(?: status=(?:[1-6][0-9]{2}|failed))?$`,
  `^${TIME} CALL state=[A-Za-z]{1,32} id=${ID_FIELD} from=${USER} to=${USER} reason=[A-Za-z]{1,32}$`,
  `^${TIME} ATTACHMENT Download id=${ID_FIELD} type=(?:text|voice|image|file) status=(?:[1-5][0-9]{2}|Network|Auth|InvalidFile|LocalFile)$`,
  `^${TIME} REGISTER state=[A-Za-z]{1,32} code=[0-9]{1,3} reason=[A-Za-z]{1,32}$`,
  // Mirror DiagnosticReport.extended. Do not accept free-form event text.
  `^${TIME} APP active=(?:true|false)$`,
  `^${TIME} COMPOSER focus=(?:true|false)$`,
  `^${TIME} COMPOSER keyboard=(?:shown|hidden)$`,
  `^${TIME} COMPOSER tap id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12} focused=(?:true|false) editor=(?:true|false) marked=(?:true|false) media=(?:true|false)$`,
  `^${TIME} COMPOSER send (?:id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12} )?focused=(?:true|false) edit=(?:noEditor|empty|changed|deleted|replaced)$`,
  `^${TIME} COMPOSER (?:queued|notQueued|skipped) id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$`,
  `^${TIME} COMPOSER next id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12} elapsedMs=[0-9]{1,5} focused=(?:true|false)$`,
  `^${TIME} MESSAGE Failed id=[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12} mqtt=(?:true|false)$`,
  `^${TIME} MQTT (?:connecting|caughtUp|connected|disconnected; reconnecting)$`,
  `^${TIME} MQTT connectMs=[0-9]{1,9}$`,
  `^${TIME} EDGE (?:wifi|cell|other) (?:auth|attach|logs) (?:dns=[0-9]{1,6} best=[0-9]{1,6} count=[0-3]|(?:edge|dns) tcp=[0-9]{1,6} tls=[0-9]{1,6} first=[0-9]{1,6}|fail=-?[0-9]{1,6})$`,
  `^${TIME} MQTT connected typing=(?:true|false) calls=(?:true|false)$`,
  `^${TIME} MQTT disconnected retrySeconds=[0-9]{1,2}$`,
  `^${TIME} PUSH message device=(?:registered|removed)$`,
  `^${TIME} PUSH permissions alert=(?:enabled|disabled|notSupported|unknown) sound=(?:enabled|disabled|notSupported|unknown) lockScreen=(?:enabled|disabled|notSupported|unknown)$`,
  `^${TIME} PUSH removed count=[0-9]{1,9} synced=(?:true|false)$`,
  `^${TIME} BADGE local count=[0-9]{1,9} active=(?:true|false)$`,
  `^${TIME} BADGE local failed count=[0-9]{1,9} attempt=[1-3] code=-?[0-9]{1,19}$`,
  `^${TIME} BADGE sync skipped (?:missing account, token or environment|cache count=[0-9]{1,9})$`,
  `^${TIME} BADGE synced count=[0-9]{1,9} forced=(?:true|false) remove=(?:true|false)$`,
  `^${TIME} BADGE sync failed count=[0-9]{1,9} attempt=[1-4] remove=(?:true|false)$`,
  `^${TIME} WEBRTC call=[0-9A-Fa-f]{8} timing=(?:dial|push|mqtt-ready|invite-in|invite-out|reported|report-failed|ringing-in|answer-action|waiting-invite|accept-start|mic-check|turn-start|turn-ready|peer-ready|accept-out|accept-in|offer-in|offer-out|answer-in|answer-out|remote-sdp|local-sdp|local-candidate|remote-candidate|ice-checking|ice-connected|ice-failed|audio-activated|audio-deactivated|audio-packet|answer-timeout|failed-(?:accept|offer|remote-sdp)|end-(?:cancel|reject|busy|failed|hangup|timeout)) elapsedMs=[0-9]{1,12}(?: sinceAnswerMs=[0-9]{1,12})?$`,
  `^${TIME} WEBRTC call=[0-9A-Fa-f]{8} pair=(?:unknown network=(?:wifi|cellular|ethernet|offline|other|unknown)|[1-9][0-9]{0,8} network=(?:wifi|cellular|ethernet|offline|other|unknown) route=(?:direct|turn|unknown) protocol=(?:udp|tcp|unknown) turnProtocol=(?:udp|tcp|tls|dtls|unknown|na) iceNetwork=(?:wifi|cellular|ethernet|vpn|unknown) local=(?:host|srflx|prflx|relay|unknown)/(?:ipv4|ipv6|unknown) remote=(?:host|srflx|prflx|relay|unknown)/(?:ipv4|ipv6|unknown))$`,
  `^${TIME} WEBRTC background call retained$`,
  `^${TIME} WEBRTC call=[0-9A-Fa-f]{8} (?:ui-state=(?:connecting|connected)|direction=(?:incoming|outgoing)|turn-request|turn-ready|ice-state=[0-9]{1,2}|connected(?: answerToConnectMs=[0-9]{1,9})?)$`,
  `^SIP method=(?:MESSAGE|INVITE|ACK|CANCEL|BYE|PRACK|UPDATE|INFO) status=(?:Request|[1-6][0-9]{2}) call-id=${ID_FIELD}(?: message-id=${ID_FIELD})?$`,
].join("|"));

function response(status, body = null, headers = {}) {
  return new Response(body, {
    status,
    headers: {
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer",
      ...headers,
    },
  });
}

async function authorize(request, token) {
  if (typeof token !== "string" || !/^[a-f0-9]{48}$/.test(token)) return 503;
  const header = request.headers.get("Authorization");
  if (!header || header.length !== 55) return 401;
  const [left, right] = await Promise.all([header, `Bearer ${token}`]
    .map((value) => crypto.subtle.digest("SHA-256", encoder.encode(value))));
  const a = new Uint8Array(left);
  const b = new Uint8Array(right);
  let difference = 0;
  for (let i = 0; i < a.length; i++) difference |= a[i] ^ b[i];
  return difference === 0 ? 200 : 401;
}

async function readReport(request) {
  if (Number(request.headers.get("Content-Length")) > MAX_BYTES || !request.body) return null;
  const reader = request.body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  let bytes = 0;
  let text = "";
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return text + decoder.decode();
      bytes += value.byteLength;
      if (bytes > MAX_BYTES) {
        await reader.cancel();
        return null;
      }
      text += decoder.decode(value, { stream: true });
    }
  } finally {
    reader.releaseLock();
  }
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (request.method === "GET" && path === "/") {
      return response(200, adminPage, {
        "Content-Type": "text/html; charset=utf-8",
        "Content-Security-Policy": "default-src 'none'; connect-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'",
      });
    }

    if (request.method === "POST" && path === "/diagnostics") {
      const { status, userId, code } = await authorizeJWT(request, env, "diagnostics:submit");
      if (status !== 200) {
        return response(status, code ? JSON.stringify({ error: code }) : null, {
          ...(code ? { "Content-Type": "application/json" } : {}),
        });
      }
      if (request.headers.get("Content-Type")?.split(";")[0] !== "text/plain") return response(415);
      let report;
      try { report = await readReport(request); }
      catch { return response(400); }
      if (report === null) return response(413);
      const lines = report.split("\n");
      if (lines.at(-1) === "") lines.pop();
      if (!lines.length || lines.some((line) => !reportLine.test(line))) return response(400);

      const id = crypto.randomUUID().replaceAll("-", "");
      await env.DIAGNOSTICS.put(PREFIX + id, report, {
        httpMetadata: { contentType: "text/plain; charset=utf-8" },
        customMetadata: { userId },
      });
      return response(201, id, { "Content-Type": "text/plain; charset=utf-8" });
    }

    const id = path.startsWith("/diagnostics/") ? path.slice("/diagnostics/".length) : "";
    if (request.method !== "GET" || !ID.test(id)) return response(404);
    const permission = await authorize(request, env.DIAGNOSTICS_READ_TOKEN);
    if (permission !== 200) return response(permission);
    const object = await env.DIAGNOSTICS.get(PREFIX + id);
    if (!object) return response(404);
    if (Date.now() - object.uploaded.getTime() >= MAX_AGE_MS) {
      await object.body.cancel();
      return response(404);
    }
    return response(200, object.body, {
      "Content-Type": "text/plain; charset=utf-8",
      ...(object.customMetadata?.userId ? { "X-Diagnostics-User-ID": object.customMetadata.userId } : {}),
    });
  },
};

const adminPage = `<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>SIP diagnostics</title>
<style>
  body { font: 1rem system-ui; max-width: 64rem; padding: 1rem; margin: auto; }
  form { display: grid; gap: .75rem; max-width: 32rem; }
  label { display: grid; gap: .25rem; } input, button { font: inherit; padding: .5rem; }
  pre { white-space: pre-wrap; overflow-wrap: anywhere; } #download { margin-top: .75rem; }
</style>
<h1>SIP diagnostics</h1>
<form id="lookup">
  <label>Report ID <input id="report" required pattern="[a-fA-F0-9]{32}" maxlength="32"></label>
  <label>Read token <input id="token" required type="password" autocomplete="off"></label>
  <button id="read">View report</button>
</form>
<p id="status" role="status"></p>
<button id="download" hidden>Download .txt</button>
<pre id="output"></pre>
<script>
  const form = document.querySelector("#lookup");
  const report = document.querySelector("#report");
  const token = document.querySelector("#token");
  const status = document.querySelector("#status");
  const output = document.querySelector("#output");
  const download = document.querySelector("#download");
  const read = document.querySelector("#read");
  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    const id = report.value.trim().toLowerCase();
    download.hidden = true;
    output.textContent = "";
    status.textContent = "Loading…";
    read.disabled = true;
    try {
      const result = await fetch("/diagnostics/" + id, {
        headers: { Authorization: "Bearer " + token.value.trim() },
      });
      if (!result.ok) {
        status.textContent = result.status === 401 ? "Invalid read token." :
          result.status === 404 ? "Report unavailable or expired." : "Unable to load report.";
        return;
      }
      const text = await result.text();
      output.textContent = text;
      const userId = result.headers.get("X-Diagnostics-User-ID");
      status.textContent = "Report " + id + (userId ? " · User ID " + userId : "");
      download.hidden = false;
      download.onclick = () => {
        const url = URL.createObjectURL(new Blob([text], { type: "text/plain" }));
        const link = document.createElement("a");
        link.href = url;
        link.download = "sip-diagnostics-" + id + ".txt";
        link.click();
        setTimeout(() => URL.revokeObjectURL(url), 1000);
      };
    } catch { status.textContent = "Unable to load report."; }
    finally { read.disabled = false; }
  });
</script></html>`;
