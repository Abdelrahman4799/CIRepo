import { defineConfig } from 'vite';

export default defineConfig({
  // IIS serves the web app at /ui/ (the API is the site root), so its files must be requested from there.
  base: '/ui/',
  build: { outDir: 'dist' },
});
