// zpi service worker — offline shell + static cache.
//
// The backend serves every asset with `Cache-Control: no-store` (freshness is
// the server's job), so ALL caching lives here. Three rules:
//   1. /api/*   → never intercepted (SSE + RPC must always hit the live server).
//   2. navigations → network-first, fall back to the cached index.html so the
//      app shell loads offline.
//   3. other static → cache-first (populated at install).
//
// The cache is versioned. When this file's bytes change (a new build embeds a
// different SW), the browser installs the new worker and `activate` deletes the
// old cache — so an upgrade always shows the new UI.

const VERSION = 'zpi-0.2.0';
const CACHE = 'zpi-static-' + VERSION;

// Everything the shell needs to paint offline. Must match the server's static
// asset table (src/gui/server.zig).
const PRECACHE = [
  '/',
  '/app.css',
  '/app.js',
  '/state.js',
  '/render.js',
  '/markdown.js',
  '/manifest.webmanifest',
  '/icons/192.png',
  '/icons/512.png',
];

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE).then((cache) => cache.addAll(PRECACHE)).then(() =>
      // Claim clients immediately so the first load uses this worker.
      self.skipWaiting(),
    ),
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    // Delete every cache that isn't the current version (upgrade cleanup).
    caches.keys().then((keys) =>
      Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))),
    ).then(() => self.clients.claim()),
  );
});

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (req.method !== 'GET') return; // leave POSTs (RPC) and non-GETs alone.

  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return; // cross-origin: passthrough.

  // 1. API: never cache, never intercept. SSE streams + RPC must stay live.
  if (url.pathname.startsWith('/api/')) return;

  // 2. Navigation (top-level document): network-first, offline → cached shell.
  if (req.mode === 'navigate') {
    event.respondWith(
      fetch(req)
        .then((res) => {
          const copy = res.clone();
          caches.open(CACHE).then((c) => c.put('/', copy)).catch(() => {});
          return res;
        })
        .catch(() => caches.match('/').then((hit) => hit || Response.error())),
    );
    return;
  }

  // 3. Static assets: cache-first, then network (and cache the miss).
  event.respondWith(
    caches.match(req).then(
      (hit) =>
        hit ||
        fetch(req).then((res) => {
          if (res.ok) {
            const copy = res.clone();
            caches.open(CACHE).then((c) => c.put(req, copy)).catch(() => {});
          }
          return res;
        }),
    ),
  );
});
