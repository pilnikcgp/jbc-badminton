import { resolve } from 'node:path';
import { defineConfig } from 'vite';

// Dvě stránky: veřejný web (index.html) a organizátorská stránka (admin.html,
// na Netlify jako /admin). Admin má vlastní balík s přihlášením, veřejný web
// ho nenačítá.
export default defineConfig({
  build: {
    rollupOptions: {
      input: {
        main: resolve(import.meta.dirname, 'index.html'),
        admin: resolve(import.meta.dirname, 'admin.html'),
      },
    },
  },
});
