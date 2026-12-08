import { authorizeJWT } from "./jwt.mjs";

const MAX_BYTES = 10 * 1024 * 1024;
const MAX_AGE_MS = 7 * 24 * 60 * 60 * 1000;
const PREFIX = "attachments/";
const FILE = /^\/files\/([a-f0-9]{48})(\/received)?$/;
const USERNAME = /^[A-Za-z0-9_.+~-]{1,64}$/;
const SIP_DOMAIN = "tt.amazonberry.win";
const SIP_ADDRESS = /^[A-Za-z0-9_.+~-]{1,64}@tt\.amazonberry\.win$/;
const headers = {
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
};

function response(status, body = null, extraHeaders = {}) {
  return new Response(body, { status, headers: { ...headers, ...extraHeaders } });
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
      if (typeof auth.sipAddress !== "string" || !SIP_ADDRESS.test(auth.sipAddress)) return response(401);
      const recipient = request.headers.get("X-SIP-Recipient");
      if (!recipient || !USERNAME.test(recipient)) return response(400);
      const recipientAddress = recipient + "@" + SIP_DOMAIN;
      if (recipientAddress === auth.sipAddress) return response(422);
      const bytes = await readAttachment(request);
      if (!bytes) return response(413);
      if (!bytes.byteLength) return response(400);
      const id = Array.from(crypto.getRandomValues(new Uint8Array(24)),
                            value => value.toString(16).padStart(2, "0")).join("");
      await env.ATTACHMENTS.put(PREFIX + id, bytes, {
        httpMetadata: { contentType: "application/octet-stream" },
        customMetadata: { sender: auth.sipAddress, recipient: recipientAddress },
      });
      return response(201, id, { "Content-Type": "text/plain; charset=utf-8" });
    }

    const file = FILE.exec(path);
    if (!file || request.method !== (file[2] ? "POST" : "GET")) return response(404);
    const auth = await authorizeJWT(request, env, "attachments:read");
    if (auth.status !== 200) return response(auth.status);
    if (typeof auth.sipAddress !== "string" || !SIP_ADDRESS.test(auth.sipAddress)) return response(401);
    const key = PREFIX + file[1];
    const canReceive = (object) => auth.sipAddress === object.customMetadata?.recipient &&
                                   auth.sipAddress !== object.customMetadata?.sender;
    if (file[2]) {
      const object = await env.ATTACHMENTS.head(key);
      if (!object) return response(204);
      if (!canReceive(object)) return response(404);
      await env.ATTACHMENTS.delete(key);
      return response(204);
    }
    const object = await env.ATTACHMENTS.get(key);
    if (!object) return response(404);
    if (Date.now() - object.uploaded.getTime() >= MAX_AGE_MS || !canReceive(object)) {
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
