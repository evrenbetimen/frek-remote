import react from '@vitejs/plugin-react';
import { defineConfig, type Plugin } from 'vite';

// The Tauri shell sets the same policy in tauri.conf.json, where it can add the
// nonces its injected scripts need; a meta tag would override that.
const shellOwnsCsp: Plugin = {
  name: 'frek-shell-csp',
  transformIndexHtml(html) {
    if (process.env.FREK_SHELL !== 'tauri') return html;
    return html.replace(/\s*<meta\s+http-equiv="Content-Security-Policy"[\s\S]*?\/>/, '');
  },
};

export default defineConfig({
  root: 'src/renderer',
  base: './',
  plugins: [react(), shellOwnsCsp],
  server: { port: 5173, strictPort: true },
  build: {
    outDir: '../../dist/renderer',
    emptyOutDir: true,
    target: 'chrome140',
    sourcemap: true,
  },
});
