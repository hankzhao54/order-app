import type { Role } from './types'

// One place that says who can do what. The database enforces the same rules
// (RLS + role checks inside the RPCs); this only decides what the UI offers.
export type Capability =
  | 'order' | 'order.anyLocation' | 'buy.request' | 'buy.work' | 'kitchen' | 'kitchenops' | 'labels'
  | 'dispatch' | 'dispatch.bulk' | 'inventory' | 'inventory.anyLocation' | 'inventory.overview'
  | 'receiving' | 'reports' | 'history' | 'history.all' | 'catalog' | 'catalog.prices' | 'admin'
  | 'recipes' | 'recipes.edit' | 'recipes.manage' | 'analytics' | 'produce'

const CAPS: Record<Role, Capability[]> = {
  // stores no longer confirm deliveries in the app — the signed delivery note is the record (010)
  restaurant_orderer: ['order', 'buy.request', 'history', 'recipes'],
  // store_manager: own store only. Catalog is hidden (global config), analytics is a single-store brief.
  store_manager: ['order', 'buy.request', 'history', 'inventory', 'receiving', 'recipes', 'analytics'],
  bar_staff: ['inventory', 'receiving', 'recipes'],
  chef: ['recipes', 'recipes.edit'],
  // central-kitchen floor worker: the print-as-production workspace + read-only recipe SOP.
  // Stock/receiving/stocktake live INSIDE /produce (central only, no prices); nothing else.
  kitchen_staff: ['produce', 'recipes'],
  driver: ['buy.work', 'dispatch', 'history', 'history.all'],
  // finance_audit: group-wide READ ONLY. Only the four business/audit dashboards (/analytics).
  finance_audit: ['analytics'],
  // kitchen_manager: central-kitchen operations. 'kitchenops' opens the Kitchen Ops console (/admin)
  // without any admin rights. Capabilities stay broad so no daily workflow breaks; the slimmed nav
  // (NAV_VISIBILITY) is what hides order/buy/reports/history/labels from the sidebar. No store
  // revenue/margin dashboards (analytics removed). The Kitchen Ops page itself carries no money.
  kitchen_manager: [
    'order', 'order.anyLocation', 'buy.request', 'buy.work', 'kitchen', 'kitchenops', 'labels', 'dispatch', 'dispatch.bulk',
    'inventory', 'inventory.anyLocation', 'inventory.overview', 'receiving', 'reports', 'history', 'history.all',
    'recipes', 'recipes.edit', 'recipes.manage',
  ],
  admin: [
    'order', 'order.anyLocation', 'buy.request', 'buy.work', 'kitchen', 'kitchenops', 'labels', 'dispatch', 'dispatch.bulk',
    'inventory', 'inventory.anyLocation', 'inventory.overview', 'receiving', 'reports', 'history', 'history.all',
    'catalog', 'catalog.prices', 'admin', 'recipes', 'recipes.edit', 'recipes.manage', 'analytics',
  ],
}

export function can(role: Role | null | undefined, cap: Capability): boolean {
  return !!role && CAPS[role].includes(cap)
}

export const isStaffRole = (role: Role | null | undefined) => role === 'kitchen_manager' || role === 'admin'
export const isStoreRole = (role: Role | null | undefined) =>
  role === 'restaurant_orderer' || role === 'store_manager' || role === 'bar_staff'

// Three workspace sections. Order here is the order groups render in the sidebar.
export type NavGroup = 'business' | 'ops' | 'system'
export const NAV_GROUPS: { group: NavGroup; key: string }[] = [
  { group: 'business', key: 'navgroup.business' },
  { group: 'ops', key: 'navgroup.ops' },
  { group: 'system', key: 'navgroup.system' },
]

/** Analytics dashboard tabs (also the `?tab=` URL param on /analytics). */
export type AnalyticsTab = 'overview' | 'sales' | 'purchasing' | 'inventory'

export interface NavItem {
  to: string; key: string; cap: Capability; icon: string; primary?: boolean; group: NavGroup
  /** analytics tab this entry opens (drives /analytics?tab= and the active highlight) */
  tab?: AnalyticsTab
  /** only shown to roles that get the full dashboard set (admin, finance_audit) */
  detailOnly?: boolean
}

// Order matters: the first `primary` items a role can see fill the phone's bottom bar.
export const NAV: NavItem[] = [
  // 经营决策 / Business decisions — the four dashboards open as tabs on /analytics.
  { to: '/analytics?tab=overview',   key: 'nav.an.overview',   cap: 'analytics', icon: 'analytics', primary: true, group: 'business', tab: 'overview' },
  { to: '/analytics?tab=sales',      key: 'nav.an.sales',      cap: 'analytics', icon: 'reports',   group: 'business', tab: 'sales',      detailOnly: true },
  { to: '/analytics?tab=purchasing', key: 'nav.an.purchasing', cap: 'analytics', icon: 'buy',       group: 'business', tab: 'purchasing', detailOnly: true },
  { to: '/analytics?tab=inventory',  key: 'nav.an.inventory',  cap: 'analytics', icon: 'audit',     group: 'business', tab: 'inventory',  detailOnly: true },
  { to: '/reports', key: 'nav.reports', cap: 'reports', icon: 'reports', group: 'business' },
  // 运营现场 / Operations floor
  { to: '/admin', key: 'nav.dashboard', cap: 'kitchenops', icon: 'dashboard', primary: true, group: 'ops' },
  { to: '/order', key: 'nav.order', cap: 'order', icon: 'order', primary: true, group: 'ops' },
  { to: '/kitchen', key: 'nav.kitchen', cap: 'kitchen', icon: 'kitchen', primary: true, group: 'ops' },
  { to: '/dispatch', key: 'nav.dispatch', cap: 'dispatch', icon: 'dispatch', primary: true, group: 'ops' },
  { to: '/buy', key: 'nav.buy', cap: 'buy.request', icon: 'buy', primary: true, group: 'ops' },
  { to: '/buy', key: 'nav.buy', cap: 'buy.work', icon: 'buy', primary: true, group: 'ops' },
  { to: '/inventory', key: 'nav.inventory', cap: 'inventory', icon: 'inventory', primary: true, group: 'ops' },
  { to: '/receiving', key: 'nav.receiving', cap: 'receiving', icon: 'receiving', primary: true, group: 'ops' },
  { to: '/recipes', key: 'nav.recipes', cap: 'recipes', icon: 'recipes', primary: true, group: 'ops' },
  { to: '/labels', key: 'nav.labels', cap: 'labels', icon: 'labels', group: 'ops' },
  { to: '/history', key: 'nav.history', cap: 'history', icon: 'history', group: 'ops' },
  // 系统管理 / System administration
  { to: '/admin/catalog', key: 'nav.catalog', cap: 'catalog', icon: 'catalog', group: 'system' },
  { to: '/admin/suppliers', key: 'nav.suppliers', cap: 'admin', icon: 'suppliers', group: 'system' },
  { to: '/admin/locations', key: 'nav.locations', cap: 'admin', icon: 'locations', group: 'system' },
  { to: '/admin/users', key: 'nav.users', cap: 'admin', icon: 'users', group: 'system' },
  { to: '/admin/audit', key: 'nav.audit', cap: 'admin', icon: 'audit', group: 'system' },
  { to: '/admin/settings', key: 'nav.settings', cap: 'admin', icon: 'settings', group: 'system' },
]

// Per-role nav allowlist: trims the SIDEBAR to the role's workspace WITHOUT touching capabilities
// (every route/ability still works by link). Roles not listed here see every cap-permitted item.
export const NAV_VISIBILITY: Partial<Record<Role, string[]>> = {
  // central kitchen: Kitchen Ops, production/delivery notes, central receiving & stocktake, recipes
  // (+ labels, which belong to the production-packing flow). order/buy/reports/history stay reachable
  // by link but are off the sidebar.
  kitchen_manager: ['/admin', '/kitchen', '/dispatch', '/receiving', '/inventory', '/recipes', '/labels'],
  // store orderer: order, order history / sign-off, recipes. Purchase requests live inside /order.
  restaurant_orderer: ['/order', '/history', '/recipes'],
}

/** Roles that see the full four-dashboard analytics set (others see only the Overview entry). */
const FULL_ANALYTICS: Role[] = ['admin', 'finance_audit']

export function navFor(role: Role | null | undefined): NavItem[] {
  const seen = new Set<string>()
  const allow = role ? NAV_VISIBILITY[role] : undefined
  return NAV.filter(n => {
    if (!can(role, n.cap) || seen.has(n.to)) return false
    if (n.detailOnly && !(role && FULL_ANALYTICS.includes(role))) return false
    // allowlist is matched on the pathname (ignore the ?tab= query)
    if (allow && !allow.includes(n.to.split('?')[0])) return false
    seen.add(n.to)
    return true
  })
}

/** Nav items for a role, split into the three workspace groups (empty groups dropped). */
export function navGroupsFor(role: Role | null | undefined): { group: NavGroup; key: string; items: NavItem[] }[] {
  const items = navFor(role)
  return NAV_GROUPS
    .map(g => ({ ...g, items: items.filter(i => i.group === g.group) }))
    .filter(g => g.items.length > 0)
}

export function homeFor(role: Role | null | undefined): string {
  switch (role) {
    case 'admin': return '/analytics'   // owner lands on the company-wide Business Overview
    case 'finance_audit': return '/analytics'   // finance / audit: read-only business + audit dashboards
    case 'kitchen_manager': return '/admin'   // Kitchen Ops console (no admin rights needed)
    case 'driver': return '/dispatch'
    case 'bar_staff': return '/inventory'
    case 'kitchen_staff': return '/produce'   // central-kitchen print-as-production workspace
    case 'chef': return '/recipes'
    case 'restaurant_orderer':
    case 'store_manager': return '/order'
    default: return '/no-role'
  }
}

export const ROLES: Role[] = ['restaurant_orderer', 'store_manager', 'bar_staff', 'kitchen_manager', 'chef', 'kitchen_staff', 'driver', 'finance_audit', 'admin']
export const STORE_BOUND_ROLES: Role[] = ['restaurant_orderer', 'store_manager', 'bar_staff']
