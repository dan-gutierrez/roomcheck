import { defineConfig } from 'vite'

// Library build: one ES module, no runtime dependencies.
export default defineConfig({
  build: {
    lib: {
      entry: 'src/index.ts',
      formats: ['es'],
      fileName: () => 'roomcheck.js',
    },
    outDir: 'dist',
    emptyOutDir: true,
    sourcemap: false,
    target: 'es2022',
  },
})
