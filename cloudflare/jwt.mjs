const encoder = new TextEncoder();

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

export async function authorizeJWT(request, env, scope) {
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
    if (typeof claims.scope !== "string" || !claims.scope.split(" ").includes(scope)) {
      return { status: 403 };
    }
    return { status: 200, userId: claims.sub, sipAddress: claims.sip_address };
  } catch {
    return tokenRejected("JWT_FORMAT");
  }
}
