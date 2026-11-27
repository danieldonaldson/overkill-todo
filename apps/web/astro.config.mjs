import { defineConfig } from 'astro/config'
import { fileURLToPath } from 'node:url'
import svelte from '@astrojs/svelte'
import tailwindcss from '@tailwindcss/vite'

// Static SSG app. All auth/dashboard behaviour lives in client-side Svelte islands
// that call the Rust API at the same origin (/api/v1). In `just dev` Vite proxies
// /api to the backend; deployed, the edge (Caddy or an Ingress) routes it.

// Ports default to the main checkout's; `just wt-new` gives each worktree its own
// (WEB_PORT / API_PORT in .worktree.env, which just loads).
const webPort = Number(process.env.WEB_PORT ?? 4321)

// Where the dev server forwards /api. The backend's port.
const apiTarget = process.env.API_PROXY_TARGET ?? `http://localhost:${process.env.API_PORT ?? 4322}`

// Behind a TLS proxy (e.g. the optional k8s dev loop), the HMR websocket must dial
// back on the proxy port (HMR_CLIENT_PORT=443), not Vite's own port.
const hmrClientPort = process.env.HMR_CLIENT_PORT ? Number(process.env.HMR_CLIENT_PORT) : undefined

// One static shell answers every list address. Astro can't build a page per
// list: the [id] page is built once with a placeholder id, and the web server
// rewrites /dashboard/lists/<anything> to it (design D8), and redirects the old
// overview address /dashboard/lists to /dashboard (D14). This plugin does both
// for `astro dev`; `pnpm preview` runs the production Caddyfile.
function listAddressShell() {
  const isListAddress = (url) => {
    const path = url.split('?')[0]
    return /^\/dashboard\/lists\/.+/.test(path)
  }
  const rewrite = (url) => {
    if (!isListAddress(url)) return url
    const query = url.includes('?') ? url.slice(url.indexOf('?')) : ''
    return `/dashboard/lists/placeholder${query}`
  }
  return {
    name: 'list-address-shell',
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        // The lists overview is the dashboard home page (OT-013 D14); the
        // Caddyfile redirects the old address the same way.
        if (req.url && /^\/dashboard\/lists\/?(\?|$)/.test(req.url)) {
          res.statusCode = 302
          res.setHeader('Location', '/dashboard')
          res.end()
          return
        }
        if (req.url) req.url = rewrite(req.url)
        next()
      })
    },
  }
}

// Vite rejects requests whose Host header isn't localhost unless allow-listed. Behind a
// proxy with its own hostname the dev server 403s ("Blocked request") without this.
// Comma-separated, env-driven (DEV_ALLOWED_HOSTS) so no dev hostname is baked into config.
const devAllowedHosts = process.env.DEV_ALLOWED_HOSTS
  ? process.env.DEV_ALLOWED_HOSTS.split(',')
  : undefined

export default defineConfig({
  output: 'static',
  // No landing page: `/` opens the dashboard, which is optimistic. Its head
  // script sends a browser with no session hint on to /login before paint. Put
  // marketing in its own site (shared design tokens only). Under
  // `output: 'static'` this emits a meta-refresh index.html.
  redirects: { '/': '/dashboard' },
  integrations: [svelte()],
  server: { port: webPort },
  // The Astro dev toolbar wedges behind single-origin proxies (its entrypoint.js
  // request 504s). It's a dev-only overlay we don't use, so disable it.
  devToolbar: { enabled: false },
  vite: {
    plugins: [tailwindcss(), listAddressShell()],
    // Source maps for decoding browser error stacks (OT-006), with no
    // `sourceMappingURL` comment. The web image moves them out of the served
    // tree; local builds keep them in dist/ for `just decode-stack dev`.
    build: { sourcemap: 'hidden' },
    resolve: {
      // mode-watcher holds the theme in a module-level store. Astro loads the
      // <ModeWatcher> island from the raw package file while ThemeToggle's bare
      // import resolves to Vite's pre-bundled copy — two instances, two stores,
      // so toggleMode() never reaches the watcher that sets html.dark. Excluding
      // it from pre-bundling (plus dedupe) forces a single shared instance.
      dedupe: ['mode-watcher'],
      alias: {
        // Mirror SvelteKit's $lib so ported shadcn-svelte components resolve.
        $lib: fileURLToPath(new URL('./src/lib', import.meta.url)),
        '@': fileURLToPath(new URL('./src', import.meta.url)),
      },
    },
    optimizeDeps: {
      exclude: ['mode-watcher'],
    },
    server: {
      // A taken port is an error, not a silent hop to the next one: the hopped
      // server would still proxy /api to the backend that owns the taken port
      // (another worktree's), so you'd be testing the wrong code.
      strictPort: true,
      proxy: { '/api': { target: apiTarget, changeOrigin: false } },
      // Vite 8 moved the HMR client-connection options from `server.hmr.*` to `server.ws.*`.
      ...(hmrClientPort ? { ws: { clientPort: hmrClientPort } } : {}),
      ...(devAllowedHosts ? { allowedHosts: devAllowedHosts } : {}),
    },
  },
})
