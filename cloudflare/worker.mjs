import { authorizeJWT } from "./jwt.mjs";

const MAX_BYTES = 10 * 1024 * 1024;
const MAX_AGE_MS = 7 * 24 * 60 * 60 * 1000;
const PREFIX = "attachments/";
const FILE = /^\/files\/([a-f0-9]{48})$/;
const USERNAME = /^[A-Za-z0-9_.+~-]{1,64}$/;
const USER_ID = /^[1-9][0-9]{0,18}$/;
const headers = {
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
};

function response(status, body = null, extraHeaders = {}) {
  return new Response(body, { status, headers: { ...headers, ...extraHeaders } });
}

async function resolveRecipient(username, env) {
  if (!/^[a-f0-9]{64}$/.test(env.ATTACHMENT_DIRECTORY_SECRET ?? "")) return { status: 503 };
  try {
    const result = await fetch("https://auth.amazonberry.win/auth/token/recipient", {
      method: "POST",
      headers: {
        "Authorization": "Bearer " + env.ATTACHMENT_DIRECTORY_SECRET,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ username }),
      redirect: "error",
      signal: AbortSignal.timeout(5000),
    });
    if (result.status === 404) return { status: 422 };
    if (!result.ok) return { status: 503 };
    const { user_id: userId } = await result.json();
    if (typeof userId !== "string" || !USER_ID.test(userId)) return { status: 503 };
    return { status: 200, userId };
  } catch {
    return { status: 503 };
  }
}

async function readAttachment(request) {
  const sizeHeader = request.headers.get("Content-Length");
  if (sizeHeader !== null && Number(sizeHeader) > MAX_BYTES) {
    await request.body?.cancel();
    return null;
  }
  if (!request.body) return new Uint8Array();
  const reader = request.body.getReader();
  const chunks = [];
  let length = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      length += value.byteLength;
      if (length > MAX_BYTES) {
        await reader.cancel();
        return null;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(length);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return bytes;
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (request.method === "POST" && path === "/upload") {
      const auth = await authorizeJWT(request, env, "attachments:write");
      if (auth.status !== 200) return response(auth.status);
      const recipient = request.headers.get("X-SIP-Recipient");
      if (!recipient || !USERNAME.test(recipient)) return response(400);
      const bytes = await readAttachment(request);
      if (!bytes) return response(413);
      if (!bytes.byteLength) return response(400);
      const resolved = await resolveRecipient(recipient, env);
      if (resolved.status !== 200) return response(resolved.status);
      const id = Array.from(crypto.getRandomValues(new Uint8Array(24)),
                            value => value.toString(16).padStart(2, "0")).join("");
      await env.ATTACHMENTS.put(PREFIX + id, bytes, {
        httpMetadata: { contentType: "application/octet-stream" },
        customMetadata: { senderId: auth.userId, recipientId: resolved.userId },
      });
      return response(201, id, { "Content-Type": "text/plain; charset=utf-8" });
    }

    const file = request.method === "GET" ? FILE.exec(path) : null;
    if (!file) return response(404);
    const auth = await authorizeJWT(request, env, "attachments:read");
    if (auth.status !== 200) return response(auth.status);
    const object = await env.ATTACHMENTS.get(PREFIX + file[1]);
    if (!object) return response(404);
    if (Date.now() - object.uploaded.getTime() >= MAX_AGE_MS ||
        (auth.userId !== object.customMetadata?.senderId && auth.userId !== object.customMetadata?.recipientId)) {
      await object.body.cancel();
      return response(404);
    }
    return response(200, object.body, {
      "Content-Type": "application/octet-stream",
      "Content-Length": String(object.size),
      "Content-Disposition": "attachment",
    });
  },
};
