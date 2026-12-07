const MAX_BYTES = 10 * 1024 * 1024;
const MAX_AGE_MS = 7 * 24 * 60 * 60 * 1000;
const PREFIX = "attachments/";
const FILE = /^\/files\/([a-f0-9]{48})$/;
const encoder = new TextEncoder();
const headers = {
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
};

function response(status, body = null, extraHeaders = {}) {
  return new Response(body, { status, headers: { ...headers, ...extraHeaders } });
}

async function authorized(request, secret) {
  const authorization = request.headers.get("Authorization");
  if (!authorization || authorization.length > 256) return false;
  const [received, expected] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(authorization)),
    crypto.subtle.digest("SHA-256", encoder.encode(`Bearer ${secret}`)),
  ]);
  const bytes = new Uint8Array(received);
  const compare = new Uint8Array(expected);
  let difference = 0;
  for (let index = 0; index < bytes.length; index++) difference |= bytes[index] ^ compare[index];
  return difference === 0;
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
      const secret = env.SIP_ATTACHMENT_TOKEN;
      if (typeof secret !== "string" || secret.length < 24 || secret.length > 200) {
        return response(503);
      }
      if (!await authorized(request, secret)) return response(401);

      const bytes = await readAttachment(request);
      if (!bytes) return response(413);
      if (!bytes.byteLength) return response(400);
      const id = Array.from(crypto.getRandomValues(new Uint8Array(24)),
                            value => value.toString(16).padStart(2, "0")).join("");
      await env.ATTACHMENTS.put(PREFIX + id, bytes, {
        httpMetadata: { contentType: "application/octet-stream" },
      });
      return response(201, id, { "Content-Type": "text/plain; charset=utf-8" });
    }

    const file = request.method === "GET" ? FILE.exec(path) : null;
    if (!file) return response(404);
    const object = await env.ATTACHMENTS.get(PREFIX + file[1]);
    if (!object) return response(404);
    if (Date.now() - object.uploaded.getTime() >= MAX_AGE_MS) {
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
