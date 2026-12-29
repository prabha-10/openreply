// The public front of OpenReply on Cloudflare Pages. It serves the static files
// itself and passes everything else to the server.
//
// Pages secrets: ORIGIN_URL (the server's gateway) and ORIGIN_SECRET (the same
// value as in the server's .env). .github/workflows/deploy.yml sets both.

const SECURITY_HEADERS = {
  "Strict-Transport-Security": "max-age=31536000; includeSubDomains",
  "X-Content-Type-Options": "nosniff",
  "X-Frame-Options": "DENY",
  "Content-Security-Policy": "frame-ancestors 'none'; base-uri 'self'; object-src 'none'",
  "Referrer-Policy": "strict-origin-when-cross-origin",
  "Permissions-Policy": "camera=(), geolocation=(), microphone=()",
};

function isStaticFile(request, url) {
  return (
    (request.method === "GET" || request.method === "HEAD") &&
    (url.pathname.startsWith("/_next/static/") || /\.[a-z0-9]+$/i.test(url.pathname))
  );
}

function withSecurityHeaders(response) {
  const secured = new Response(response.body, response);
  for (const [name, value] of Object.entries(SECURITY_HEADERS)) {
    secured.headers.set(name, value);
  }
  return secured;
}

async function fetchFromServer(request, url, env) {
  const headers = new Headers(request.headers);
  // Always overwritten, so a visitor cannot choose them.
  headers.set("X-Origin-Secret", env.ORIGIN_SECRET);
  headers.set("X-Public-Host", url.host);
  headers.set("X-Client-IP", request.headers.get("CF-Connecting-IP") ?? "");

  // Set part by part: a path such as "//other.example" must not change the host,
  // or the secret would go there.
  const target = new URL(env.ORIGIN_URL);
  target.pathname = url.pathname;
  target.search = url.search;

  return fetch(target, {
    method: request.method,
    headers,
    body: request.body,
    redirect: "manual",
  });
}

const worker = {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (isStaticFile(request, url)) {
      const asset = await env.ASSETS.fetch(request);
      // During a deploy the server can be a minute ahead of Pages. A file that
      // is not here yet comes from the server.
      if (asset.status !== 404) return withSecurityHeaders(asset);
    }

    try {
      return withSecurityHeaders(await fetchFromServer(request, url, env));
    } catch {
      return withSecurityHeaders(
        new Response("OpenReply is not reachable right now. Try again in a minute.", {
          status: 502,
          headers: { "Content-Type": "text/plain; charset=utf-8", "Retry-After": "60" },
        })
      );
    }
  },
};

export default worker;
