import { documents, revision } from "./documents.mjs";
import { englishPrivacy, styles } from "./original.mjs";

function language(input = "") {
  for (const value of input.split(",")) {
    const tag = value.trim().split(/[;@]/)[0].replaceAll("_", "-").toLowerCase();
    const code = tag.split("-")[0];
    if (code === "zh") return /-(hant|hk|mo|tw)\b/.test(tag) ? "zh-Hant" : "zh-Hans";
    if (Object.hasOwn(documents, code)) return code;
  }
  return "en";
}

export default {
  fetch(request) {
    if (!["GET","HEAD"].includes(request.method)) return new Response(null, {status:405, headers:{Allow:"GET, HEAD"}});
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/$/, "") || "/privacy";
    if (!["/terms","/privacy"].includes(path)) return new Response(null, {status:404});
    const lang = language(url.searchParams.get("lang") || request.headers.get("Accept-Language") || "");
    const terms = path === "/terms";
    const page = documents[lang];
    const title = page.titles[terms ? 0 : 1];
    const menu = Object.entries(documents).map(([id, item]) =>
      `<a lang="${id}" href="${path}?lang=${id}" ${lang===id?'aria-current="page"':""}>${item.name}</a>`).join(" ");
    const content = !terms && lang === "en" ? englishPrivacy :
      (terms ? page.terms : page.privacy).map(([heading, body]) =>
        `<h2>${heading}</h2><p>${body.replace("support@amazonberry.win",'<a href="mailto:support@amazonberry.win">support@amazonberry.win</a>')}</p>`).join("\n");
    const document = `<!doctype html><html lang="${lang}"><head><meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>${title} | Crocodile Call</title><style>${styles}
      nav {display:flex; flex-wrap:wrap; gap:6px 16px; font-size:15px; margin:20px 0}
      [aria-current] {font-weight:700; color:inherit; text-decoration:none}
      </style></head><body><main><header><p class="app">Crocodile Call</p><h1>${title}</h1>
      <p class="date"><time>2026-12-21</time> · v${revision}</p>
      <nav>${menu}</nav><a href="${terms?"/privacy":"/terms"}?lang=${lang}">${page.titles[terms?1:0]}</a>
      </header>${content}<footer>Crocodile Call · <a href="mailto:support@amazonberry.win">support@amazonberry.win</a></footer></main></body></html>`;
    return new Response(request.method === "HEAD" ? null : document, {headers:{
      "Content-Type":"text/html; charset=utf-8", "Content-Language":lang,
      "Cache-Control":"no-store", "Vary":"Accept-Language", "X-Content-Type-Options":"nosniff",
      "Referrer-Policy":"no-referrer","Content-Security-Policy":"default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'"
    }});
  }
};
