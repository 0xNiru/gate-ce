const SHELL_CACHE = 'gate-ce-shell-v2';
const RUNTIME_CACHE = 'gate-ce-runtime-v1';
const SHELL_FILES = [
  './index.html',
  './manifest.webmanifest',
  './styles.css?v=62',
  './app.js?v=62',
  './scientific-calculator.js?v=2',
  './supabase-config.js?v=1',
  './supabase-auth.js?v=8',
  './vendor/katex/katex.min.js?v=1',
  './vendor/katex/katex.min.css?v=1',
  './assets/gate-ce-mark.png?v=1',
  './assets/anime-study-loading.gif?v=1',
  './assets/pwa-180.png',
  './assets/pwa-192.png',
  './assets/pwa-512.png',
  './data/questions-manifest.json',
  './data/made-easy/manifest.json'
];
const MAX_RUNTIME_RESPONSE_BYTES = 20 * 1024 * 1024;

self.addEventListener('install', event => {
  event.waitUntil(caches.open(SHELL_CACHE).then(cache => cache.addAll(SHELL_FILES)).then(() => self.skipWaiting()));
});

self.addEventListener('activate', event => {
  event.waitUntil(caches.keys().then(keys => Promise.all(
    keys.filter(key => key.startsWith('gate-ce-') && ![SHELL_CACHE, RUNTIME_CACHE].includes(key)).map(key => caches.delete(key))
  )).then(() => self.clients.claim()));
});

self.addEventListener('fetch', event => {
  const request = event.request;
  const url = new URL(request.url);
  if (request.method !== 'GET' || url.origin !== self.location.origin) return;

  if (request.mode === 'navigate') {
    event.respondWith(fetch(request).catch(async () => (await caches.match('./index.html')) || Response.error()));
    return;
  }

  const isData = url.pathname.includes('/data/');
  const isAppAsset = ['script', 'style', 'image', 'font', 'manifest'].includes(request.destination);
  if (!isData && !isAppAsset) return;

  event.respondWith((async () => {
    const cached = await caches.match(request);
    try {
      const response = await fetch(request);
      const contentLength = Number(response.headers.get('content-length'));
      if (response.ok && (Number.isNaN(contentLength) || contentLength <= MAX_RUNTIME_RESPONSE_BYTES)) {
        const cache = isData ? await caches.open(RUNTIME_CACHE) : await caches.open(SHELL_CACHE);
        await cache.put(request, response.clone()).catch(() => {});
      }
      return response;
    } catch (error) {
      if (cached) return cached;
      throw error;
    }
  })());
});
