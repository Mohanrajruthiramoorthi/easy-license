import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { VitePWA } from 'vite-plugin-pwa';

// Installable app (PWA). Online-only: the app's own files are cached so it opens fast, but licence data from
// Supabase is never cached, so what you see is always live. A new version takes over on the next open.
export default defineConfig({
  plugins: [
    react(),
    VitePWA({
      registerType: 'autoUpdate',
      includeAssets: ['favicon.png', 'apple-touch-icon.png', 'icon.svg'],
      manifest: {
        name: 'Licence Desk',
        short_name: 'Licence Desk',
        description: 'Manage businesses, users, licences and payments for the Easy apps.',
        lang: 'en-IN',
        theme_color: '#0f6b57',
        background_color: '#f4f5f3',
        display: 'standalone',
        orientation: 'any',
        start_url: '/',
        scope: '/',
        categories: ['business', 'productivity'],
        icons: [
          { src: 'pwa-192x192.png', sizes: '192x192', type: 'image/png' },
          { src: 'pwa-512x512.png', sizes: '512x512', type: 'image/png' },
          { src: 'maskable-512x512.png', sizes: '512x512', type: 'image/png', purpose: 'maskable' },
        ],
        shortcuts: [
          { name: 'Businesses', short_name: 'Businesses', url: '/#businesses', icons: [{ src: 'pwa-192x192.png', sizes: '192x192' }] },
          { name: 'Users', short_name: 'Users', url: '/#users', icons: [{ src: 'pwa-192x192.png', sizes: '192x192' }] },
          { name: 'Licences', short_name: 'Licences', url: '/#licences', icons: [{ src: 'pwa-192x192.png', sizes: '192x192' }] },
        ],
      },
      workbox: {
        skipWaiting: true,
        clientsClaim: true,
        cleanupOutdatedCaches: true,
        globPatterns: ['**/*.{js,css,html,png,svg,woff2}'],
        navigateFallback: '/index.html',
        // Fonts only (never Supabase data).
        runtimeCaching: [
          { urlPattern: /^https:\/\/fonts\.googleapis\.com\/.*/i, handler: 'StaleWhileRevalidate', options: { cacheName: 'google-fonts-css' } },
          { urlPattern: /^https:\/\/fonts\.gstatic\.com\/.*/i, handler: 'CacheFirst',
            options: { cacheName: 'google-fonts', expiration: { maxEntries: 20, maxAgeSeconds: 60 * 60 * 24 * 365 }, cacheableResponse: { statuses: [0, 200] } } },
        ],
      },
    }),
  ],
  build: { outDir: 'dist', sourcemap: false },
});
