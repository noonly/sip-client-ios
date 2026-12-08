const MAX_BYTES = 128 * 1024;
const MAX_AGE_MS = 3 * 24 * 60 * 60 * 1000;
const ID = /^[a-f0-9]{32}$/;
const PREFIX = "reports/";
const encoder = new TextEncoder();
const TIME = "\\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\]";
const ID_FIELD = "[A-Za-z0-9_.+~@%-]{1,128}";
const USER = "[A-Za-z0-9_.+~-]{1,64}";
const reportLine = new RegExp([
  `^${TIME} MESSAGE Outgoing id=${ID_FIELD} type=(?:text|voice|image|file) from=${USER} to=${USER}$`,
  `^${TIME} MESSAGE Sent id=${ID_FIELD} status=[1-6][0-9]{2} from=${USER} to=${USER}$`,
  `^${TIME} MESSAGE Incoming id=${ID_FIELD} type=(?:text|voice|image|file) from=${USER} to=${USER} state=(?:Read|Delivered)$`,
  `^${TIME} MESSAGE Read id=${ID_FIELD} from=${USER} to=${USER}$`,
  `^${TIME} RECEIPT (?:Incoming|Outgoing) id=${ID_FIELD} from=${USER} to=${USER} state=(?:Read|Delivered)(?: status=(?:[1-6][0-9]{2}|failed))?$`,
  `^${TIME} CALL state=[A-Za-z]{1,32} id=${ID_FIELD} from=${USER} to=${USER} reason=[A-Za-z]{1,32}$`,
  `^${TIME} REGISTER state=[A-Za-z]{1,32} code=[0-9]{1,3} reason=[A-Za-z]{1,32}$`,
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

function decodeBase64url(value) {
  if (!/^[A-Za-z0-9_-]+$/.test(value)) throw new Error("Invalid base64url");
  return Uint8Array.from(atob(value.replaceAll("-", "+").replaceAll("_", "/")), (char) => char.charCodeAt(0));
}

let cachedKey;
function verificationKey(pem) {
  if (cachedKey?.pem !== pem) {
    const match = /^-----BEGIN PUBLIC KEY-----\s+([A-Za-z0-9+/=\s]+)-----END PUBLIC KEY-----\s*$/.exec(pem);
    if (!match) throw new Error("Expected an SPKI public key");
    const der = Uint8Array.from(atob(match[1].replace(/\s/g, "")), (char) => char.charCodeAt(0));
    const promise = crypto.subtle.importKey("spki", der,
      { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["verify"]);
    cachedKey = { pem, promise };
  }
  return cachedKey.promise;
}

function tokenRejected(code) {
  return { status: 401, code };
}

async function authorizeUpload(request, env) {
  if (!env.JWT_PUBLIC_KEY || !env.JWT_ISSUER || !env.JWT_KEY_ID) return { status: 503 };
  const header = request.headers.get("Authorization");
  if (!header?.startsWith("Bearer ") || header.length > 4096) return tokenRejected("JWT_MISSING");
  const parts = header.slice(7).split(".");
  if (parts.length !== 3) return tokenRejected("JWT_FORMAT");

  let key;
  try { key = await verificationKey(env.JWT_PUBLIC_KEY); }
  catch { return { status: 503 }; }

  try {
    const [protectedHeader, payload, signature] = parts;
    const decoder = new TextDecoder("utf-8", { fatal: true });
    const jwtHeader = JSON.parse(decoder.decode(decodeBase64url(protectedHeader)));
    if (jwtHeader?.alg !== "RS256" || jwtHeader.typ !== "at+jwt" ||
        jwtHeader.crit !== undefined) return tokenRejected("JWT_HEADER");
    if (jwtHeader.kid !== env.JWT_KEY_ID) return tokenRejected("JWT_KEY_ID");
    if (!await crypto.subtle.verify("RSASSA-PKCS1-v1_5", key,
        decodeBase64url(signature), encoder.encode(protectedHeader + "." + payload))) return tokenRejected("JWT_SIGNATURE");

    const claims = JSON.parse(decoder.decode(decodeBase64url(payload)));
    const now = Math.floor(Date.now() / 1000);
    if (claims?.iss !== env.JWT_ISSUER) return tokenRejected("JWT_ISSUER");
    if (claims.aud !== "sipclient-api") return tokenRejected("JWT_AUDIENCE");
    if (!Number.isSafeInteger(claims.iat) || !Number.isSafeInteger(claims.exp) ||
        claims.iat > now + 30 || claims.exp <= now || claims.exp <= claims.iat ||
        claims.exp - claims.iat > 900 ||
        (claims.nbf !== undefined && (!Number.isSafeInteger(claims.nbf) || claims.nbf > now))) {
      return tokenRejected("JWT_TIME");
    }
    if (typeof claims.sub !== "string" || !/^[1-9][0-9]{0,18}$/.test(claims.sub)) {
      return tokenRejected("JWT_SUBJECT");
    }
    if (typeof claims.scope !== "string" || !claims.scope.split(" ").includes("diagnostics:submit")) {
      return { status: 403 };
    }
    return { status: 200, userId: claims.sub };
  } catch {
    return tokenRejected("JWT_FORMAT");
  }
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
      const { status, userId, code } = await authorizeUpload(request, env);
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
