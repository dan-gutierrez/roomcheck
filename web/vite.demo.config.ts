import { defineConfig } from 'vite'

// The demo page: served from web/demo, built to web/site. It needs no server
// and makes no network requests.
export default defineConfig({
  root: 'demo',
  // Relative asset base so the built page works at the site root or under a
  // sub path such as /roomcheck/ on GitHub Pages. Worker chunks follow it too.
  base: './',
  // Files here are copied to the build output root unchanged (for example preview.png).
  publicDir: 'public',
  build: {
    outDir: '../site',
    emptyOutDir: true,
    target: 'es2022',
  },
})
