<script lang="ts">
  import { onMount } from 'svelte'
  import ListTodoIcon from '@lucide/svelte/icons/list-todo'
  import ScrollTextIcon from '@lucide/svelte/icons/scroll-text'
  import SettingsIcon from '@lucide/svelte/icons/settings'
  import ShieldIcon from '@lucide/svelte/icons/shield'
  import ThemeToggle from '../ui/custom/ThemeToggle.svelte'
  import { session } from '../../lib/auth/session.svelte'
  import { isAdminRole, isSuperAdminRole } from '../../lib/types'

  // `pathname` is injectable for tests; in the app it tracks the real location,
  // updated on Astro client-side navigations (astro:page-load).
  let { pathname: pathnameProp }: { pathname?: string } = $props()

  // The Admin link is shown only once the account is known to be an admin or
  // super-admin, never guessed (design D5): an unknown role means no link, so
  // a Member never sees it flash. The backend enforces access regardless.
  const isAdmin = $derived(isAdminRole(session.user?.role))
  // The Audit log link likewise waits for a known super-admin (OT-008 D5).
  const isSuperAdmin = $derived(isSuperAdminRole(session.user?.role))

  let currentPath = $state('')

  // Test-injected path wins and stays in sync; the app path is tracked below.
  $effect(() => {
    if (pathnameProp !== undefined) currentPath = pathnameProp
  })

  onMount(() => {
    if (pathnameProp !== undefined) return
    const sync = () => (currentPath = window.location.pathname)
    sync()
    document.addEventListener('astro:page-load', sync)
    return () => document.removeEventListener('astro:page-load', sync)
  })

  // The lists overview is the dashboard home page, so there is no Home entry
  // (OT-013 D14).
  const baseLinks = [
    { href: '/dashboard', label: 'Lists', icon: ListTodoIcon },
    { href: '/dashboard/settings', label: 'Settings', icon: SettingsIcon },
  ]
  const links = $derived([
    ...baseLinks,
    ...(isAdmin ? [{ href: '/dashboard/admin', label: 'Admin', icon: ShieldIcon }] : []),
    ...(isSuperAdmin
      ? [{ href: '/dashboard/audit', label: 'Audit log', icon: ScrollTextIcon }]
      : []),
  ])

  // Lists owns the home page and every list address (every route starts with
  // /dashboard, so a prefix match won't do); the others own their subtree so
  // nested pages keep their tab lit.
  const isActive = (href: string) => {
    const path = currentPath.replace(/\/+$/, '')
    return href === '/dashboard'
      ? path === '/dashboard' || path.startsWith('/dashboard/lists/')
      : path === href || path.startsWith(`${href}/`)
  }
</script>

<nav aria-label="Dashboard" class="flex flex-1 items-center justify-end gap-2">
  <!-- Segmented pill: active = filled pill (aria-current), inactive = ghost.
       Icon-only below sm keeps it thumb-friendly; the label stays as the
       accessible name via sr-only. -->
  <ul class="flex items-center gap-1 rounded-full bg-muted/60 p-1">
    {#each links as link (link.href)}
      {@const active = isActive(link.href)}
      <li>
        <a
          href={link.href}
          aria-current={active ? 'page' : undefined}
          class="inline-flex h-9 items-center gap-2 rounded-full px-2.5 sm:px-3 text-sm font-medium no-underline transition-all duration-[var(--motion-fast)] ease-out hover:no-underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-1 focus-visible:ring-offset-background {active
            ? 'bg-primary text-primary-foreground shadow-xs'
            : 'text-muted-foreground hover:bg-accent hover:text-accent-foreground'}"
        >
          <link.icon class="size-4" aria-hidden="true" />
          <span class="sr-only sm:not-sr-only">{link.label}</span>
        </a>
      </li>
    {/each}
  </ul>

  <ThemeToggle />
</nav>
