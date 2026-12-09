import { authorizeJWT } from "./jwt.mjs";

const MAX_BYTES = 10 * 1024 * 1024;
const MAX_VIDEO_BYTES = 500 * 1024 * 1024;
const UPLOAD = /^\/upload\/video\/([a-f0-9]{48})(?:\/([1-9][0-9]?))?$/;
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

async function readAttachment(request, limit = MAX_BYTES) {
  const sizeHeader = request.headers.get("Content-Length");
  if (sizeHeader !== null && Number(sizeHeader) > limit) {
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
      if (length > limit) {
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

function attachmentID() {
  return Array.from(crypto.getRandomValues(new Uint8Array(24)),
                    value => value.toString(16).padStart(2, "0")).join("");
}

async function videoUpload(request, env, path) {
  const auth = await authorizeJWT(request, env, "attachments:write");
  if (auth.status !== 200) return response(auth.status);
  if (typeof auth.sipAddress !== "string" || !SIP_ADDRESS.test(auth.sipAddress)) return response(401);
  const bucket = env.ATTACHMENTS;
  if (path === "/upload/video" && request.method === "POST") {
    const recipient = request.headers.get("X-SIP-Recipient");
    if (!recipient || !USERNAME.test(recipient)) return response(400);
    const recipientAddress = recipient + "@" + SIP_DOMAIN;
    if (recipientAddress === auth.sipAddress) return response(422);
    const size = Number(request.headers.get("X-Video-Size"));
    if (!Number.isSafeInteger(size) || size <= MAX_BYTES || size > MAX_VIDEO_BYTES) return response(413);
    const id = attachmentID();
    const sender = auth.sipAddress;
    const upload = await bucket.createMultipartUpload(PREFIX + id, {
      httpMetadata: { contentType: "application/octet-stream" },
      customMetadata: { sender, recipient: recipientAddress },
    });
    try {
      await bucket.put(PREFIX + "upload-state/" + id, JSON.stringify({ sender, size, uploadId: upload.uploadId }));
    } catch (error) {
      await upload.abort();
      throw error;
    }
    return response(201, id);
  }
  const match = UPLOAD.exec(path);
  if (!match) return response(404);
  const [, id, part] = match;
  const stateKey = PREFIX + "upload-state/" + id;
  const pending = await bucket.get(stateKey);
  if (!pending) return response(404);
  const { sender, size, uploadId } = await pending.json();
  if (sender !== auth.sipAddress) return response(404);
  const upload = bucket.resumeMultipartUpload(PREFIX + id, uploadId);
  const count = Math.ceil(size / MAX_BYTES);
  if (part && request.method === "PUT") {
    const partNumber = Number(part);
    if (partNumber > count) return response(400);
    const length = Math.min(MAX_BYTES, size - (partNumber - 1) * MAX_BYTES);
    const bytes = await readAttachment(request, length);
    if (!bytes || bytes.byteLength !== length) return response(413);
    const result = await upload.uploadPart(partNumber, bytes);
    return response(200, result.etag);
  }
  if (!part && request.method === "POST") {
    const body = await readAttachment(request, 16 * 1024);
    if (!body) return response(413);
    let etags;
    try { etags = JSON.parse(new TextDecoder().decode(body)); }
    catch { return response(400); }
    if (!Array.isArray(etags) || etags.length !== count ||
        etags.some(etag => typeof etag !== "string" || !etag.length || etag.length > 128)) {
      return response(400);
    }
    await upload.complete(etags.map((etag, index) => ({ etag, partNumber: index + 1 })));
    await bucket.delete(stateKey);
    return response(201, id);
  }
  if (!part && request.method === "DELETE") {
    await upload.abort();
    await bucket.delete(stateKey);
    return response(204);
  }
  return response(405);
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (path === "/upload/video" || path.startsWith("/upload/video/")) return videoUpload(request, env, path);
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
      const id = attachmentID();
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
