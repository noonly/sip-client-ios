import assert from "node:assert/strict";
import worker from "./worker.mjs";
import { documents, revision } from "./documents.mjs";
import { readFileSync } from "node:fs";

const base = "https://crocodile-call-policy.amazonberry.win";
const get = (path, options) => worker.fetch(new Request(base+path, options));
assert(readFileSync("../../SIPClient/ShareInbox.swift","utf8").includes('static let version = "' + revision + '"'));
for (const [lang, page] of Object.entries(documents)) {
  for (const [id, path] of ["/terms","/privacy"].entries()) {
    const response = get(path+"?lang="+lang);
    assert.equal(response.status,200);
    assert.equal(response.headers.get("content-language"),lang);
    const html = await response.text();
    for (const text of [page.titles[id],revision,"mailto:support@amazonberry.win",id ? "/terms?" : "/privacy?",id ? "30" : "24"]) assert(html.includes(text));
    assert(!html.includes("undefined"));
  }
}
assert.equal(get("/",{headers:{"Accept-Language":"zh-TW, en"}}).headers.get("content-language"),"zh-Hant");
assert.equal(get("/terms?lang=zh_CN").headers.get("content-language"),"zh-Hans");
assert.equal(get("/terms?lang=constructor").headers.get("content-language"),"en");
assert.equal(get("/privacy",{method:"POST"}).status,405);
assert.equal(get("/terms",{method:"HEAD"}).body,null);
assert.equal(get("/other").status,404);
console.log("Policy tests passed");
