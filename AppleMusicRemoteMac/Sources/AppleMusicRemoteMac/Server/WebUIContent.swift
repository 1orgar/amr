//
//  WebUIContent.swift
//  AppleMusicRemoteMac
//
//  Web UI metadata and diagnostic fallback for AMR — Audio & Music Remote.
//  Primary HTML, CSS, and JS bundles are served directly from disk (Resources/Web or Web/).
//

import Foundation

public enum WebUIContent {
    public static let fallbackDiagnosticHTML: String = #"""
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>AMR — Audio &amp; Music Remote — Diagnostic Mode</title>
  <style>
    body { margin: 0; background: #000; color: #fff; font-family: -apple-system, BlinkMacSystemFont, sans-serif; display: grid; place-items: center; min-height: 100vh; }
    main { max-width: 520px; padding: 28px; border: 1px solid #262628; border-radius: 16px; background: #141416; }
    h1 { font-size: 18px; margin: 0 0 10px; }
    p { font-size: 14px; line-height: 1.5; color: #9e9ea3; margin: 0; }
  </style>
</head>
<body>
  <main>
    <h1>AMR — Audio &amp; Music Remote Server</h1>
    <p>Web UI resources (Resources/Web) were not found in the active bundle path. Rebuild the application bundle with build_app.sh or run Tools/sync_web_ui.py.</p>
  </main>
</body>
</html>
"""#

    public static var indexHTML: String {
        WebSocketServer.shared.loadDiskOnlyWebAsset(filename: "index.html") ?? fallbackDiagnosticHTML
    }

    public static var styleCSS: String {
        WebSocketServer.shared.loadDiskOnlyWebAsset(filename: "style.css") ?? ""
    }

    public static var appJS: String {
        WebSocketServer.shared.loadDiskOnlyWebAsset(filename: "app.js") ?? ""
    }

    public static let manifestJSON: String = #"""
{
  "name": "AMR — Audio & Music Remote",
  "short_name": "AMR",
  "description": "Bit-Perfect CoreAudio, 64-Bit Studio DSP & Pure OLED Remote for macOS",
  "id": "/",
  "start_url": "/?pwa=1",
  "scope": "/",
  "display": "standalone",
  "display_override": [
    "standalone",
    "fullscreen",
    "window-controls-overlay"
  ],
  "orientation": "any",
  "background_color": "#000000",
  "theme_color": "#000000",
  "categories": [
    "music",
    "entertainment",
    "utilities"
  ],
  "icons": [
    {
      "src": "/apple-touch-icon.svg",
      "sizes": "any",
      "type": "image/svg+xml",
      "purpose": "any"
    },
    {
      "src": "/apple-touch-icon-180.png",
      "sizes": "180x180",
      "type": "image/png",
      "purpose": "any"
    },
    {
      "src": "/apple-touch-icon-192.png",
      "sizes": "192x192",
      "type": "image/png",
      "purpose": "any"
    },
    {
      "src": "/apple-touch-icon-192.png",
      "sizes": "192x192",
      "type": "image/png",
      "purpose": "maskable"
    },
    {
      "src": "/apple-touch-icon-512.png",
      "sizes": "512x512",
      "type": "image/png",
      "purpose": "any"
    },
    {
      "src": "/apple-touch-icon-512.png",
      "sizes": "512x512",
      "type": "image/png",
      "purpose": "maskable"
    },
    {
      "src": "/apple-touch-icon.png",
      "sizes": "512x512",
      "type": "image/png",
      "purpose": "any"
    }
  ]
}
"""#

    public static let swJS: String = #"""
// AMR — Audio & Music Remote - Service Worker for PWA
const CACHE_NAME = 'amr-shell-690a6dc4';

const SHELL_PATHS = new Set([
  '/',
  '/index.html',
  '/app.js',
  '/style.css',
  '/manifest.json',
  '/apple-touch-icon.svg'
]);

const STATIC_ASSETS = [
  '/',
  '/index.html',
  '/style.css',
  '/app.js',
  '/manifest.json',
  '/apple-touch-icon.svg',
  '/apple-touch-icon.png',
  '/apple-touch-icon-180.png',
  '/apple-touch-icon-192.png',
  '/apple-touch-icon-512.png',
  '/assets/silence.m4a',
  '/assets/silence.wav',
  '/assets/stations/CoverPersonal.png',
  '/assets/stations/CoverDiscovery.png',
  '/assets/stations/CoverAppleMusic1.png',
  '/assets/stations/CoverHits.png',
  '/assets/stations/CoverCountry.png',
  '/assets/stations/CoverHeavyRotation.svg',
  '/assets/stations/CoverChill.png',
  '/assets/stations/CoverPop.png',
  '/assets/stations/CoverElectronic.png',
  '/assets/stations/CoverDeepHouse.png',
  '/assets/stations/CoverRock.png',
  '/assets/stations/CoverHipHop.png',
  '/assets/stations/CoverJazz.png'
];

function normalizedCacheKey(url) {
  return new URL(url.pathname, url.origin).href;
}

function fetchShellWithTimeout(request, timeoutMs = 3500) {
  const controller = new AbortController();
  const timerId = setTimeout(() => controller.abort(), timeoutMs);
  return fetch(request, {
    cache: 'no-cache',
    signal: controller.signal
  }).finally(() => {
    clearTimeout(timerId);
  });
}

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME)
      .then((cache) =>
        Promise.allSettled(
          STATIC_ASSETS.map((assetPath) => {
            const assetUrl = new URL(assetPath, self.location.origin);
            return fetch(assetUrl.href, { cache: 'no-cache' }).then((res) => {
              if (res && res.status === 200) {
                return cache.put(normalizedCacheKey(assetUrl), res);
              }
            });
          })
        ).catch((err) => {
          console.warn('AMR ServiceWorker pre-cache notice:', err);
        })
      )
      .then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) =>
        Promise.all(
          keys.map((key) => {
            if (key !== CACHE_NAME && key.startsWith('amr-shell-')) {
              return caches.delete(key);
            }
            return undefined;
          })
        )
      )
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (event) => {
  const url = new URL(event.request.url);

  if (url.origin !== self.location.origin) return;
  if (event.request.headers.has('range')) return;
  if (event.request.method !== 'GET') return;

  // Always bypass cache for API endpoints, WebSocket, audio streams, and live artwork
  if (
    url.pathname.startsWith('/api/') ||
    url.pathname.startsWith('/ws') ||
    url.pathname.startsWith('/stream/') ||
    url.pathname === '/artwork.jpg' ||
    url.pathname === '/sw.js'
  ) {
    return;
  }

  const acceptHeader = event.request.headers.get('accept') || '';
  const isHtmlNavigation = event.request.mode === 'navigate' || acceptHeader.includes('text/html');
  const isShellAsset = SHELL_PATHS.has(url.pathname) || isHtmlNavigation;

  // Network-first with 3.5s timeout and normalized cache keys for shell assets
  if (isShellAsset) {
    const targetPathname = SHELL_PATHS.has(url.pathname) ? url.pathname : '/';
    const cacheKey = new URL(targetPathname, url.origin).href;

    event.respondWith(
      fetchShellWithTimeout(event.request, 3500)
        .then((response) => {
          if (response && response.status === 200) {
            const copy = response.clone();
            event.waitUntil(
              caches.open(CACHE_NAME).then((cache) => cache.put(cacheKey, copy))
            );
          }
          return response;
        })
        .catch(() =>
          caches.open(CACHE_NAME).then((cache) =>
            cache.match(cacheKey).then((cached) => {
              if (cached) return cached;
              if (isHtmlNavigation) {
                return cache.match(new URL('/', url.origin).href)
                  .then((rootCached) => rootCached || cache.match(new URL('/index.html', url.origin).href));
              }
              return null;
            })
          ).then((cached) => cached || new Response('Offline', { status: 503, statusText: 'Offline' }))
        )
    );
    return;
  }

  // Cache-first with background revalidation for static assets (icons, silence.wav, station covers)
  const assetCacheKey = normalizedCacheKey(url);
  event.respondWith(
    caches.open(CACHE_NAME).then((cache) =>
      cache.match(assetCacheKey).then((cached) => {
        if (cached) {
          event.waitUntil(
            fetch(event.request)
              .then((networkRes) => {
                if (networkRes && networkRes.status === 200) {
                  return cache.put(assetCacheKey, networkRes.clone());
                }
              })
              .catch(() => {})
          );
          return cached;
        }
        return fetch(event.request)
          .then((networkRes) => {
            if (networkRes && networkRes.status === 200) {
              const copy = networkRes.clone();
              event.waitUntil(cache.put(assetCacheKey, copy));
            }
            return networkRes;
          })
          .catch(() => new Response('Offline', { status: 503, statusText: 'Offline' }));
      })
    )
  );
});
"""#

    public static let appleTouchIconSVG: String = #"""
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="512" height="512">
  <defs>
    <linearGradient id="bgGrad" x1="0%" y1="0%" x2="100%" y2="100%">
      <stop offset="0%" stop-color="#111521"/>
      <stop offset="55%" stop-color="#0a0d14"/>
      <stop offset="100%" stop-color="#06080d"/>
    </linearGradient>
    <linearGradient id="dialGrad" x1="12%" y1="84%" x2="88%" y2="38%">
      <stop offset="0%" stop-color="#10b981"/>
      <stop offset="30%" stop-color="#22d3ee"/>
      <stop offset="58%" stop-color="#60a5fa"/>
      <stop offset="82%" stop-color="#a855f7"/>
      <stop offset="100%" stop-color="#fb7185"/>
    </linearGradient>
    <linearGradient id="medGrad" x1="25%" y1="0%" x2="75%" y2="100%">
      <stop offset="0%" stop-color="#1a2133"/>
      <stop offset="58%" stop-color="#0e121c"/>
      <stop offset="100%" stop-color="#090c13"/>
    </linearGradient>
    <linearGradient id="barGrad" x1="0%" y1="0%" x2="0%" y2="100%">
      <stop offset="0%" stop-color="#ffffff"/>
      <stop offset="100%" stop-color="#cbd5e1"/>
    </linearGradient>
  </defs>
  <rect width="1024" height="1024" rx="224" fill="url(#bgGrad)"/>
  <path d="M 268.8 755.2 A 344 344 0 1 1 755.2 755.2" fill="none" stroke="#ffffff" stroke-opacity="0.09" stroke-width="20" stroke-linecap="round"/>
  <path d="M 268.8 755.2 A 344 344 0 1 1 855.5 494.0" fill="none" stroke="url(#dialGrad)" stroke-width="20" stroke-linecap="round"/>
  <circle cx="855.5" cy="494.0" r="9.5" fill="#ffffff"/>
  <circle cx="512" cy="512" r="292" fill="url(#medGrad)" stroke="#ffffff" stroke-opacity="0.15" stroke-width="2.5"/>
  <path d="M 464.0 299.5 A 128 128 0 0 1 560.0 299.5" fill="none" stroke="#38bdf8" stroke-opacity="0.90" stroke-width="8.5" stroke-linecap="round"/>
  <path d="M 437.5 273.8 A 164 164 0 0 1 586.5 273.8" fill="none" stroke="#38bdf8" stroke-opacity="0.55" stroke-width="7" stroke-linecap="round"/>
  <g fill="url(#barGrad)">
    <rect x="322" y="482" width="32" height="96" rx="16"/>
    <rect x="380" y="439" width="32" height="182" rx="16"/>
    <rect x="438" y="396" width="32" height="268" rx="16"/>
    <rect x="496" y="356" width="32" height="348" rx="16"/>
    <rect x="554" y="396" width="32" height="268" rx="16"/>
    <rect x="612" y="439" width="32" height="182" rx="16"/>
    <rect x="670" y="482" width="32" height="96" rx="16"/>
  </g>
  <circle cx="512" cy="856" r="8.5" fill="#34d399"/>
</svg>
"""#
}
