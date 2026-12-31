// Analytics dashboards read the `analytics` schema RPCs. Those are SECURITY DEFINER and enforce
// the same rule as the rest of the app: admins see every store/warehouse, everyone else only their
// own location. All money is integer HUF (Ft). p_net=true → Nettó (ex-VAT, the default), false → Bruttó.
import { supabase } from './supabase'

// The typed client is bound to `ordering`; analytics RPCs are untyped here, so go through a thin,
// cast wrapper (same trick api.ts uses for rpc()).
async function arpc<T>(fn: string, args?: Record<string, unknown>): Promise<T> {
  const client = (supabase.schema as unknown as (s: string) => {
    rpc: (f: string, a?: unknown) => Promise<{ data: unknown; error: { message: string } | null }>
  })('analytics')
  const { data, error } = await client.rpc(fn, args)
  if (error) throw new Error(error.message)
  return data as T
}

const d = (v?: string | null) => (v && v.length ? v : null)

// ---- shapes (mirror the jsonb the RPCs return) ---------------------------------------------------
export interface ScopeWarehouse {
  fruitsys_warehouse_id: number; warehouse_name: string
  include_in_analytics: boolean; is_external_pos: boolean; is_central_kitchen: boolean
}
export interface ScopeRestaurant { fruitsys_restaurant_id: number; restaurant_name: string }
export interface ScopeInfo {
  is_admin: boolean; min_date: string; max_date: string; latest_complete_date?: string
  warehouses: ScopeWarehouse[]; restaurants: ScopeRestaurant[]
}

export interface FoodCostDqStore {
  warehouse_id: number; warehouse_name: string | null; last_doc: string | null
  missing_days: number; open_days: number; reason: 'recent' | 'share'
}
export interface FoodCostDq {
  incomplete: boolean; stale_days: number; missing_share_threshold: number
  window_days: number; regular_warehouses?: number; stores: FoodCostDqStore[]
}
export type FoodCostNaReason = 'central_kitchen' | 'no_regular_purchases'
export interface OverviewKpis {
  revenue: number; revenue_net?: number; revenue_prev: number; revenue_delta_pct: number | null
  receipts: number; avg_check: number | null; guests: number
  storno_rate: number | null; purchases: number
  food_cost_pct: number | null; food_cost_light: 'green' | 'amber' | 'red' | 'na' | 'incomplete'
  food_cost_complete?: boolean; food_cost_single_day?: boolean
  food_cost_na_reason?: FoodCostNaReason | null; food_cost_dq?: FoodCostDq
}
export interface OverviewStore {
  store: string; restaurant_id: number; revenue: number; revenue_net?: number; receipts: number
  storno: number; guests: number; avg_check: number | null
  revenue_prev?: number; revenue_delta_pct?: number | null
  purchases?: number
  food_cost_pct?: number | null
  food_cost_light?: 'green' | 'amber' | 'red' | 'na' | 'incomplete'
  food_cost_complete?: boolean
  food_cost_single_day?: boolean
  food_cost_na_reason?: FoodCostNaReason | null
  food_cost_dq?: FoodCostDq
}
export interface Overview {
  from: string; to: string; prev_from?: string; prev_to?: string; window_days?: number
  net: boolean; kpis: OverviewKpis; stores: OverviewStore[]
}

export interface TrendPoint { bucket: string; revenue: number; receipts: number; guests: number }
export interface SalesTrend { from: string; to: string; bucket: string; series: TrendPoint[] }

export interface TopItem { item: string; qty: number; gross: number; lines: number }
export interface HourPoint { hour: number; receipts: number; gross: number }

// ---- weekday × hour heatmap & peak diagnosis (028) -----------------------------------------------
export interface HeatmapCell {
  dow: number // ISO 1=Mon .. 7=Sun
  hour: number
  open_days: number
  has_data: boolean
  revenue_total: number | null
  revenue_avg: number | null
  receipts_total: number | null
  receipts_avg: number | null
  guests_total: number | null
  guests_avg: number | null
  avg_check: number | null
  rev_per_guest: number | null
  missing_guest_receipts: number
}
export interface HeatmapOtherCell {
  dow: number
  open_days: number
  has_data: boolean
  revenue_total: number | null
  revenue_avg: number | null
  receipts_total: number | null
  receipts_avg: number | null
  guests_total: number | null
  guests_avg: number | null
  avg_check: number | null
  rev_per_guest: number | null
  missing_guest_receipts: number
}
export interface HeatmapWeekday {
  dow: number
  open_days: number
  has_data: boolean
  low_sample: boolean
  revenue_total: number | null
  revenue_avg: number | null
  receipts_total: number | null
  receipts_avg: number | null
  guests_total: number | null
  guests_avg: number | null
  avg_check: number | null
  rev_per_guest: number | null
  missing_guest_receipts: number
}
export interface HeatmapPeriodAvg {
  open_days: number
  revenue_avg: number | null
  receipts_avg: number | null
  guests_avg: number | null
}
export type MealPeriodKey = 'lunch' | 'afternoon' | 'dinner' | 'other'
export interface HeatmapMealPeriod {
  period: MealPeriodKey
  revenue: number
  revenue_share_pct: number
  receipts: number
  receipts_share_pct: number
  guests: number
  guests_share_pct: number
  avg_check: number | null
  rev_per_guest: number | null
  missing_guest_receipts: number
}
export interface HeatmapTotals {
  revenue: number
  revenue_net: number
  revenue_gross: number
  receipts: number
  guests: number
  avg_check: number | null
  rev_per_guest: number | null
  receipts_with_guests: number
  missing_guest_receipts: number
  missing_guest_pct: number
  open_days: number
  calendar_days: number
}
export interface HeatmapMeta {
  start_hour: number | null
  end_hour: number | null
  folded_hours: number[]
  folded_receipts: number
  folded_revenue: number
  cross_day_receipts: number
  cross_day_revenue: number
  cross_day_share_pct: number
  min_weekday_open_days: number
  has_low_sample_weekdays: boolean
  has_empty_weekdays: boolean
  restaurant_id: number | null
  restaurant_name: string | null
  store_count: number
}
export interface WeekdayHourHeatmap {
  from: string
  to: string
  net: boolean
  latest_complete_date: string | null
  hours: number[]
  cells: HeatmapCell[]
  other_cells: HeatmapOtherCell[]
  weekdays: HeatmapWeekday[]
  workday_avg: HeatmapPeriodAvg
  weekend_avg: HeatmapPeriodAvg
  meal_periods: HeatmapMealPeriod[]
  totals: HeatmapTotals
  meta: HeatmapMeta
}

// ---- daily sales detail table (034) --------------------------------------------------------------
export type DailySalesDayStatus = 'open' | 'closed' | 'unclosed' | 'no_data'

export interface DailySalesStoreRow {
  restaurant_id: number
  restaurant_name: string
  status: DailySalesDayStatus
  revenue: number | null
  wow_pct: number | null
  wow_prev_revenue: number | null
  wow_prev_status: DailySalesDayStatus | null
  receipts: number | null
  guests: number | null
  rev_per_guest: number | null
  discount: number | null
  storno_receipts: number | null
  storno_rate: number | null
  missing_guest_receipts: number
}

export interface DailySalesRow {
  business_date: string
  dow: number // ISO 1=Mon .. 7=Sun
  status: DailySalesDayStatus
  open_store_count: number
  unclosed_store_count: number
  closed_store_count: number
  no_data_store_count: number
  revenue: number | null
  wow_pct: number | null
  wow_prev_revenue: number | null
  wow_prev_status: DailySalesDayStatus | null
  wow_store_mismatch: boolean
  wow_prev_open_store_count: number
  receipts: number | null
  guests: number | null
  rev_per_guest: number | null
  discount: number | null
  storno_receipts: number | null
  storno_rate: number | null
  missing_guest_receipts: number
  stores: DailySalesStoreRow[]
}

export interface DailySalesTotals {
  revenue: number
  revenue_net: number
  revenue_gross: number
  receipts: number
  guests: number
  guests_exact: number
  rev_per_guest: number | null
  discount: number
  storno_receipts: number
  storno_rate: number | null
  receipts_with_guests: number
  missing_guest_receipts: number
  missing_guest_pct: number
}

export interface DailySalesAvg {
  open_days: number
  revenue: number | null
  receipts: number | null
  guests: number | null
  rev_per_guest: number | null
  discount: number | null
  storno_receipts: number | null
  storno_rate: number | null
}

export interface DailySalesMeta {
  calendar_days: number
  open_days: number
  closed_days: number
  unclosed_days: number
  no_data_days: number
  is_group: boolean
  store_count: number
  restaurant_id: number | null
  restaurant_name: string | null
  discount_basis: 'gross'
  discount_includes_internal: boolean
  per_guest_basis: string
}

export interface DailySalesTableResponse {
  from: string
  to: string
  net: boolean
  latest_complete_date: string | null
  rows: DailySalesRow[]
  totals: DailySalesTotals
  daily_avg: DailySalesAvg
  meta: DailySalesMeta
}

// ---- menu 4-quadrant matrix & attach rate (031) --------------------------------------------------
export type MenuMajorGroup = 'mains' | 'sides_desserts' | 'drinks'
export type MenuQuadrant = 'star' | 'plowhorse' | 'puzzle' | 'dog' | 'insufficient_data'
export type UnverifiedReason =
  | 'zero_cost'
  | 'set_menu'
  | 'cost_too_low'
  | 'cost_gte_price'
  | 'channel_cost_mismatch'
  | 'missing_cost'
export type MenuChannel = 'dine_in' | 'delivery' | 'takeaway'

export interface MenuVariant {
  channel: MenuChannel
  raw_item: string
  qty: number
  revenue: number
  revenue_net: number
  revenue_gross: number
  list_net_price: number
  unit_cost_net: number | null
  unit_margin_net: number | null
  cost_ratio_list_pct: number | null
  cost_status: 'ok' | UnverifiedReason
}

export interface MenuStoreMedian {
  restaurant_id: number
  store_name: string
  verified_count: number
  comparable_count: number
  low_sample: boolean
  median_qty: number | null
  median_unit_margin: number | null
}

export interface MenuMatrixItem {
  item_key: string
  restaurant_id: number
  store_name: string
  display_name: string
  major_group: MenuMajorGroup
  category: string | null
  ntak_category: string | null
  qty: number
  sold_days: number
  first_sold_date: string
  last_sold_date: string
  is_insufficient: boolean
  quadrant: MenuQuadrant
  store_median_qty?: number | null
  store_median_unit_margin?: number | null
  store_comparable_count?: number
  store_low_sample?: boolean
  rel_qty?: number | null
  rel_unit_margin?: number | null
  revenue: number
  revenue_net: number
  revenue_gross: number
  avg_net_price: number
  avg_gross_price: number
  list_net_price: number
  unit_cost_net: number
  unit_margin_net: number
  margin_pct: number
  total_margin_net: number
  cost_ratio_list_pct: number
  variant_count: number
  has_channel_cost_spread: boolean
  variants: MenuVariant[]
}

export interface MenuUnverifiedItem {
  item_key: string
  restaurant_id: number
  store_name: string
  display_name: string
  major_group: MenuMajorGroup
  category: string | null
  ntak_category: string | null
  reason: UnverifiedReason
  qty: number
  sold_days: number
  revenue: number
  revenue_net: number
  revenue_gross: number
  revenue_share_pct: number
  list_net_price: number
  unit_cost_net: number | null
  cost_ratio_list_pct: number | null
  unit_margin_net: null
  margin_pct: null
  variant_count: number
  variants: MenuVariant[]
}

export interface MenuGroupSummary {
  major_group: MenuMajorGroup
  verified_count: number
  star_count: number
  plowhorse_count: number
  puzzle_count: number
  dog_count: number
  insufficient_count: number
  median_qty: number | null
  median_unit_margin: number | null
  store_medians?: MenuStoreMedian[]
  has_low_sample_store?: boolean
  revenue: number
  revenue_net: number
  total_margin_net: number
}

export interface MenuReasonSummary {
  reason: UnverifiedReason
  item_count: number
  revenue: number
  revenue_net: number
  revenue_gross: number
  share_pct: number
}

export interface MenuUnverifiedSummary {
  total_dish_revenue: number
  verified_revenue: number
  verified_share_pct: number
  verified_count: number
  total_unverified_revenue: number
  total_unverified_share_pct: number
  total_unverified_count: number
  set_menu_revenue: number
  set_menu_share_pct: number
  set_menu_count: number
  other_unverified_revenue: number
  other_unverified_share_pct: number
  other_unverified_count: number
  over_30_pct_warning: boolean
  by_reason: MenuReasonSummary[]
}

export interface MenuReconciliation {
  overview_total: number
  internal_tabs: number
  regular_total: number
  verified_dishes: number
  unverified_dishes: number
  service_fee: number
  pos_tips: number
  packaging_deposit: number
  merch_voucher_other: number
  unallocated_discount: number
  rounding_and_unparsed: number
  raw_dish_gross_before_discount: number
  allocated_dish_discount: number
  overview_receipts: number
  internal_receipts: number
  regular_receipts: number
}

export interface MenuMatrixThresholds {
  low_cost_pct: number
  high_cost_pct: number
  min_sold_days: number
  min_qty: number
  median_method: string
  min_store_comparable?: number
  unverified_warn_pct: number
}

export interface MenuMatrixResponse {
  from: string
  to: string
  net: boolean
  latest_complete_date: string | null
  restaurant_id: number | null
  restaurant_name: string | null
  store_count: number
  merge_channels: boolean
  window_open_days: number
  calendar_days: number
  thresholds: MenuMatrixThresholds
  reconciliation: MenuReconciliation
  unverified_summary: MenuUnverifiedSummary
  groups: MenuGroupSummary[]
  matrix_items: MenuMatrixItem[]
  unverified_items: MenuUnverifiedItem[]
}

export interface AttachBucketStat {
  attach_receipts: number
  attach_rate_pct: number | null
  avg_check_with: number | null
  avg_check_without: number | null
  avg_check_diff: number | null
  avg_guests_with: number | null
  avg_guests_without: number | null
  per_guest_with: number | null
  per_guest_without: number | null
  per_guest_diff: number | null
}

export interface AttachStoreRow {
  restaurant_id: number | null
  store_name: string | null
  is_group: boolean
  channel: 'dine_in' | 'delivery'
  total_receipts: number
  main_receipts: number
  low_sample: boolean
  guest_coverage_pct: number
  drink: AttachBucketStat
  side: AttachBucketStat
  addon: AttachBucketStat
}

export interface CoPairRow {
  item_a: string
  item_b: string
  group_a: MenuMajorGroup | null
  group_b: MenuMajorGroup | null
  co_receipts: number
  cnt_a: number
  cnt_b: number
  eligible_receipts: number
  support_pct: number
  conf_a_to_b_pct: number
  conf_b_to_a_pct: number
  lift: number
  stores: string[]
}

export interface MenuAttachAndPairsResponse {
  from: string
  to: string
  net: boolean
  latest_complete_date: string | null
  restaurant_id: number | null
  restaurant_name: string | null
  store_count: number
  bucket_definitions: {
    mains: string[]
    drinks: string[]
    sides: string[]
    addons: string[]
  }
  attach_rows: AttachStoreRow[]
  top_pairs: CoPairRow[]
  pairs_meta: {
    min_co_receipts: number
    min_lift: number
    total_regular_receipts: number
    total_qualifying_pairs: number
  }
}

export interface PriceAlertSupplier {
  supplier_name: string | null
  is_blank_supplier: boolean
  last_at: string | null
  baseline_price: number | null
  last_price: number | null
  pct_change: number | null
  qty90: number
  spend90: number
  prior_days: number
  baseline_supplier: string | null
  supplier_changed: boolean
  is_hike: boolean
  est_cost_impact: number
}
export interface PriceAlert {
  ingredient_name: string
  std_unit: string
  baseline_price: number
  last_price: number
  pct_change: number | null
  est_cost_impact: number
  spend90: number
  qty90: number
  last_at: string
  prior_days: number
  last_supplier: string | null
  baseline_supplier: string | null
  supplier_changed: boolean
  severity: 'P1' | 'P2'
  hiking_supplier_count?: number
  supplier_breakdown?: PriceAlertSupplier[]
}
export interface PriceOutlier {
  doc_id: number
  ingredient_name: string
  std_unit: string
  raw_unit_name: string
  purchase_date: string
  warehouse_id: number | null
  warehouse_name: string | null
  supplier_name: string | null
  qty: number
  norm_qty: number
  unit_price_net: number
  norm_price: number
  median_price: number
  ratio: number | null
  line_total_net: number
}
export interface PriceAlertMeta {
  anchor_date: string | null
  recency_days: number
  baseline_days: number
  spend_window_days: number
  min_spend_ft: number
  min_pct_change: number
  outlier_factor: number
  alert_count: number
  same_supplier_count: number
  supplier_switch_count: number
  outlier_count: number
}
export interface SupplierRow { supplier_name: string; net: number; docs: number }
export interface Purchasing {
  from: string; to: string; anchor_date?: string | null
  purchase_scope_note?: FoodCostNaReason | null
  trend: { business_month: string; net: number; docs: number }[]
  suppliers: SupplierRow[]
  alerts: PriceAlert[]
  outliers?: PriceOutlier[]
  alert_meta?: PriceAlertMeta
}

export interface WarehouseVal { warehouse_id: number; warehouse_name: string | null; value: number; lines: number; negative_lines: number }
export interface GroupVal { group_name: string; value: number; lines: number }
export interface MovementRow { type: string; value_net: number; docs: number }
export interface InventoryInactiveSummary {
  inactive_value: number; inactive_lines: number; inactive_negative_lines: number
  active_lines: number; unknown_lines: number; negative_lines: number
}
export interface InventoryOverview {
  snapshot_date: string; total_value: number
  by_warehouse: WarehouseVal[]; by_group: GroupVal[]; movements: MovementRow[]
  // 018 inactive accounting (kept separate so total_value / by_warehouse / by_group still reconcile)
  threshold_days: number; snapshot_from: string; snapshot_days: number
  inactive: InventoryInactiveSummary
}

export interface InactiveRow {
  warehouse_id: number; warehouse_name: string | null; ingredient_name: string
  group_name: string | null; unit: string | null; qty: number; value: number
  days_inactive: number; negative: boolean
}
export interface InventoryInactive { total: number; total_value: number; limit: number; offset: number; rows: InactiveRow[] }

export interface DqRow {
  severity: 'P0' | 'P1' | 'P2'; kind: string; entity_type: string; label: string
  warehouse_id: number | null; restaurant_id: number | null; value: number | null
  detail: Record<string, unknown>; business_date: string | null
}
export interface DqList { counts: Partial<Record<'P0' | 'P1' | 'P2', number>>; rows: DqRow[] }

// ---- problem items board (de-duplicated + enriched; analytics.dq_items) --------------------------
// One issue line per material-problem, with structured params so the UI writes the sentence in
// zh/hu/en (no raw codes / English log strings ever reach the screen — see features/analytics/dqText).
export interface DqIssue {
  code: string                 // canonical issue key (stock_value_high | unit_price_abnormal | …)
  severity: 'P0' | 'P1' | 'P2'
  params: {
    value?: number; qty?: number; unit?: string | null
    unit_price?: number; price_unit?: string | null
    price_source?: 'valuation' | 'last_only' | 'qty_nonpositive' | 'flag'
    category?: string | null; pct?: number; raw_code?: string
  }
}
export interface DqItem {
  severity: 'P0' | 'P1' | 'P2'
  subject_type: 'material' | 'product' | 'receipt'
  warehouse_id: number | null
  warehouse_name: string | null
  subject: string | null       // material / product name (null → unidentified; use `ref`)
  identified: boolean
  ref: string | null           // traceable key when the material could not be resolved
  unit: string | null
  qty: number | null
  unit_price: number | null
  book_value: number | null    // 账面金额 (face value, NOT an estimated loss)
  sort_impact: number | null
  issues: DqIssue[]
}
export interface DqItems {
  snapshot_date: string | null
  raw_count: number            // flags before de-duplication
  dedup_count: number          // rows after de-duplication
  unidentified_count: number
  counts: Partial<Record<'P0' | 'P1' | 'P2', number>>
  rows: DqItem[]
}

export interface AuditCheck { rule: string; title: string; subject: string; severity: string; detail: string }
export interface Audit { date: string; checks: AuditCheck[] }

// ---- inventory valuation guardrails (023; Item 46) -----------------------------------------------
export interface ValuationLayer1AB {
  rule_a_lines: number
  rule_a_positive_lines: number
  rule_a_value: number
  rule_b_lines: number
  rule_b_positive_lines: number
  rule_b_value: number
  isolated_lines: number
  isolated_positive_lines: number
  isolated_value: number
  estimated_value: number
}
export interface ValuationLayer2C {
  rule_c_total_lines: number
  rule_c_total_value: number
  additional_lines: number
  additional_value: number
  total_abc_isolated_lines: number
  total_abc_isolated_value: number
  estimated_after_abc: number
}
export interface ValuationDqDedup {
  raw_flags: number
  dedup_items: number
  extreme_value_raw: number
  extreme_value_dedup: number
  unit_price_raw: number
  unit_price_dedup: number
  counts: Partial<Record<'P0' | 'P1' | 'P2', number>>
}
export interface ValuationWarehouseRow {
  warehouse_id: number
  warehouse_name: string | null
  is_external_pos: boolean
  is_central_kitchen: boolean
  lines: number
  negative_lines: number
  book_value: number
  rule_a_lines: number
  rule_b_lines: number
  ab_lines: number
  ab_value: number
  est_excl_ab: number
  c_only_lines: number
  c_only_value: number
  est_excl_abc: number
}
export interface ValuationGuardrails {
  snapshot_date: string | null
  unverified: boolean
  daily_deduction: {
    last_fogyas_date: string | null
    active: boolean
    planned_replacement: string
  }
  book_total: number
  total_lines: number
  positive_lines: number
  layer1_ab: ValuationLayer1AB
  layer2_c: ValuationLayer2C
  dq_dedup: ValuationDqDedup
  by_warehouse: ValuationWarehouseRow[]
}
export type ValuationAnomalyLayer = 'ab' | 'a' | 'b' | 'c' | 'all'
export interface ValuationAnomalyRow {
  warehouse_id: number
  warehouse_name: string | null
  ingredient_name: string
  group_name: string | null
  unit: string | null
  qty: number
  valuation_unit_price: number
  book_value: number
  rules: ('A' | 'B' | 'C')[]
  batch_max_ratio: number | null
  incoming_90d: number
}
export interface ValuationAnomalies {
  layer: ValuationAnomalyLayer
  total: number
  total_value: number
  limit: number
  offset: number
  rows: ValuationAnomalyRow[]
}

// ---- stornos, discounts, complimentary/internal tabs & staff ranking (029) -----------------------
export type InternalTabCategory =
  | 'comp_repi'
  | 'points_pont'
  | 'staff_meal'
  | 'waste_selejt'
  | 'personal_tab'

export interface StaffRiskMeta {
  min_discount_ft: number
  min_sample_receipts: number
  all_shared_accounts: boolean
  individual_staff_count: number
  shared_account_count: number
  tip_recorded_receipts: number
  tip_recorded_pct: number
  tip_low_coverage: boolean
  service_fee_receipts: number
  service_fee_amount: number
  overview_storno_raw_rows: number
  unpaired_storno_count: number
  negative_discount_rows: number
  missing_guest_receipts: number
}

export interface StaffRiskTotals {
  receipts: number
  revenue: number
  revenue_gross: number
  regular_receipts: number
  regular_revenue: number
  regular_gross: number
  internal_receipts: number
  internal_revenue: number
  internal_gross: number
  internal_discount: number
  guests: number
  avg_per_guest: number | null
  storno_pairs: number
  storno_unpaired: number
  storno_events: number
  regular_storno_events: number
  internal_storno_events: number
  storno_amount: number
  storno_amount_all: number
  storno_rate: number | null
  discount_receipts: number
  discount_amount: number
  discount_rate: number | null
  large_discount_count: number
  full_comp_regular_count: number
  full_comp_regular_amount: number
  tip_amount: number
  tip_rate: number | null
  service_fee_amount: number
}

export interface StaffRiskRow {
  restaurant_id: number
  restaurant_name: string
  staff_name: string
  is_shared_account: boolean
  low_sample: boolean
  receipts: number
  revenue: number
  revenue_gross: number
  guests: number
  receipts_with_guests: number
  avg_per_guest: number | null
  storno_count: number
  storno_paired: number
  storno_unpaired: number
  storno_amount: number
  storno_rate: number | null
  discount_count: number
  discount_amount: number
  discount_rate: number | null
  large_discount_count: number
  comp_count: number
  comp_amount: number
  points_count: number
  points_amount: number
  staff_meal_count: number
  staff_meal_amount: number
  other_internal_count: number
  other_internal_amount: number
  tip_count: number
  tip_amount: number
  tip_rate: number | null
  service_fee_amount: number
}

export interface StaffRiskInternalBucket {
  category: InternalTabCategory
  receipts: number
  revenue: number
  revenue_gross: number
  discount_amount: number
  face_value: number
  storno_count: number
}

export interface StaffRiskHourRow {
  hour: number
  receipts: number
  storno_count: number
  storno_amount: number
  storno_rate: number | null
  discount_count: number
  large_discount_count: number
  discount_amount: number
  discount_rate: number | null
  discount_value_rate: number | null
  low_sample: boolean
}

export interface StaffRiskSummary {
  from: string
  to: string
  net: boolean
  latest_complete_date: string | null
  restaurant_id: number | null
  restaurant_name: string | null
  meta: StaffRiskMeta
  totals: StaffRiskTotals
  staff_rows: StaffRiskRow[]
  internal_buckets: StaffRiskInternalBucket[]
  hourly: StaffRiskHourRow[]
}

export type StaffRiskDetailKind = 'all' | 'storno' | 'large_discount' | 'internal'

export interface StaffRiskDetailRow {
  event_type: 'storno' | 'large_discount' | 'full_discount' | 'internal'
  sub_type: string
  receipt_id: number
  restaurant_id: number
  restaurant_name: string
  business_date: string
  opened_at: string
  event_at: string
  table_name: string | null
  area: string | null
  staff_name: string
  is_shared_account: boolean
  storno_staff: string | null
  rung_by: string | null
  original_amount: number
  event_amount: number
  final_gross: number
  discount_pct: number | null
  is_paired: boolean | null
  internal_category: InternalTabCategory | null
  vip_label: string | null
}

export interface StaffRiskDetails {
  from: string
  to: string
  net: boolean
  amount_basis?: 'gross'
  kind: StaffRiskDetailKind
  min_discount_ft: number
  total: number
  limit: number
  offset: number
  has_more: boolean
  rows: StaffRiskDetailRow[]
}

// ---- calls ---------------------------------------------------------------------------------------
export const getScopeInfo = () => arpc<ScopeInfo>('scope_info')
export const getOverview = (p: { from?: string; to?: string; net: boolean; days?: number | null }) =>
  arpc<Overview>('overview', { p_from: d(p.from), p_to: d(p.to), p_net: p.net, p_days: p.days ?? null })
export const getSalesTrend = (p: { from?: string; to?: string; bucket: string; net: boolean; days?: number | null }) =>
  arpc<SalesTrend>('sales_trend', { p_from: d(p.from), p_to: d(p.to), p_bucket: p.bucket, p_net: p.net, p_days: p.days ?? null })
export const getTopItems = (p: { from?: string; to?: string; limit?: number; days?: number | null }) =>
  arpc<{ from: string; to: string; items: TopItem[] }>('top_items', { p_from: d(p.from), p_to: d(p.to), p_limit: p.limit ?? 20, p_days: p.days ?? null })
export const getHourly = (p: { from?: string; to?: string; days?: number | null }) =>
  arpc<{ from: string; to: string; hours: HourPoint[] }>('hourly', { p_from: d(p.from), p_to: d(p.to), p_days: p.days ?? null })
export const getWeekdayHourHeatmap = (p: {
  from?: string; to?: string; net: boolean; days?: number | null; restaurantId?: number | null
}) =>
  arpc<WeekdayHourHeatmap>('weekday_hour_heatmap', {
    p_from: d(p.from),
    p_to: d(p.to),
    p_net: p.net,
    p_days: p.days ?? null,
    p_restaurant_id: p.restaurantId ?? null,
  })
export const getDailySalesTable = (p: {
  from?: string
  to?: string
  net: boolean
  days?: number | null
  restaurantId?: number | null
  includeStores?: boolean
}) =>
  arpc<DailySalesTableResponse>('daily_sales_table', {
    p_from: d(p.from),
    p_to: d(p.to),
    p_net: p.net,
    p_days: p.days ?? null,
    p_restaurant_id: p.restaurantId ?? null,
    p_include_stores: p.includeStores ?? true,
  })
export const getMenuMatrix = (p: {
  from?: string; to?: string; net: boolean; days?: number | null; restaurantId?: number | null; mergeChannels?: boolean
}) =>
  arpc<MenuMatrixResponse>('menu_matrix', {
    p_from: d(p.from),
    p_to: d(p.to),
    p_net: p.net,
    p_days: p.days ?? null,
    p_restaurant_id: p.restaurantId ?? null,
    p_merge_channels: p.mergeChannels ?? true,
  })
export const getMenuAttachAndPairs = (p: {
  from?: string; to?: string; net: boolean; days?: number | null; restaurantId?: number | null; minPair?: number | null
}) =>
  arpc<MenuAttachAndPairsResponse>('menu_attach_and_pairs', {
    p_from: d(p.from),
    p_to: d(p.to),
    p_net: p.net,
    p_days: p.days ?? null,
    p_restaurant_id: p.restaurantId ?? null,
    p_min_pair: p.minPair ?? null,
  })
export const getPurchasing = (p: { from?: string; to?: string; days?: number | null }) =>
  arpc<Purchasing>('purchasing', { p_from: d(p.from), p_to: d(p.to), p_days: p.days ?? null })
export const getInventory = (p: { all?: boolean }) =>
  arpc<InventoryOverview>('inventory_overview', { p_all: !!p.all })
export const getInventoryInactive = (p: { all?: boolean; limit?: number; offset?: number }) =>
  arpc<InventoryInactive>('inventory_inactive', { p_all: !!p.all, p_limit: p.limit ?? 100, p_offset: p.offset ?? 0 })
export const getDqList = (p: { severity?: string | null }) =>
  arpc<DqList>('dq_list', { p_severity: d(p.severity) })
export const getDqItems = (p: { severity?: string | null }) =>
  arpc<DqItems>('dq_items', { p_severity: d(p.severity) })
export const getAudit = (p: { date?: string }) =>
  arpc<Audit>('audit', { p_date: d(p.date) })
export const getValuationGuardrails = (p: { all?: boolean }) =>
  arpc<ValuationGuardrails>('inventory_valuation_guardrails', { p_all: !!p.all })
export const getValuationAnomalies = (p: { all?: boolean; layer?: ValuationAnomalyLayer; limit?: number; offset?: number }) =>
  arpc<ValuationAnomalies>('inventory_valuation_anomalies', {
    p_all: !!p.all,
    p_layer: p.layer ?? 'ab',
    p_limit: p.limit ?? 100,
    p_offset: p.offset ?? 0,
  })
export const getStaffRiskSummary = (p: {
  from?: string
  to?: string
  net: boolean
  days?: number | null
  restaurantId?: number | null
  minDiscount?: number
  minSample?: number
}) =>
  arpc<StaffRiskSummary>('staff_risk_summary', {
    p_from: d(p.from),
    p_to: d(p.to),
    p_net: p.net,
    p_days: p.days ?? null,
    p_restaurant_id: p.restaurantId ?? null,
    p_min_discount: p.minDiscount ?? 5000,
    p_min_sample: p.minSample ?? 30,
  })
export const getStaffRiskDetails = (p: {
  from?: string
  to?: string
  net: boolean
  days?: number | null
  restaurantId?: number | null
  kind?: StaffRiskDetailKind
  minDiscount?: number
  includeInternal?: boolean
  limit?: number
  offset?: number
}) =>
  arpc<StaffRiskDetails>('staff_risk_details', {
    p_from: d(p.from),
    p_to: d(p.to),
    p_net: p.net,
    p_days: p.days ?? null,
    p_restaurant_id: p.restaurantId ?? null,
    p_kind: p.kind ?? 'all',
    p_min_discount: p.minDiscount ?? 5000,
    p_include_internal: !!p.includeInternal,
    p_limit: p.limit ?? 50,
    p_offset: p.offset ?? 0,
  })
