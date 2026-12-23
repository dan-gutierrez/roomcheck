import { defineConfig } from 'vite'

// The demo page: served from web/demo, built to web/site. It needs no server
// and makes no network requests.
export default defineConfig({
  root: 'demo',
  base: './',
  build: {
    outDir: '../site',
    emptyOutDir: true,
    target: 'es2022',
  },
})
