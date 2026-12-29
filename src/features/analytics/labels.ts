// Page-local strings for the Analytics dashboards, so we don't have to grow the global MessageKey
// union (and keep every dict in lock-step). Falls back to English for any missing translation.
import type { Lang } from '@/lib/i18n'

type Dict = Record<string, string>

const en: Dict = {
  title: 'Business Overview',
  consolidatedNote: 'Consolidated — all {n} stores combined',
  storeNote: 'Single store: {s}',
  tabOverview: 'Overview & margin', tabSales: 'Sales', tabPurchasing: 'Purchasing & cost', tabInventory: 'Inventory & data health',
  net: 'Nettó (ex-VAT)', gross: 'Bruttó (incl. VAT)',
  group: 'Group', byStore: 'By store', allStores: 'All stores', groupTotal: 'Group total',
  core5: 'Core 5', all11: 'All 11',
  r1: 'Yesterday', r7: '7d', r14: '14d', r30: '30d', r90: '90d', r12m: '12m', all: 'All',
  // overview KPIs
  revenue: 'Revenue', vsPrev: 'vs prev', receipts: 'Receipts', avgCheck: 'Avg check', guests: 'Guests',
  stornoRate: 'Storno rate', purchases: 'Purchases (goods in)', foodCost: 'Food cost %',
  foodCostHint: 'Goods purchased ÷ net revenue (operator ratio, group level)',
  foodCostExplain1: 'Numerator is goods purchased (stock-in), not actual consumption.',
  foodCostExplain2: 'Central-kitchen goods-in includes supplies to Time Out, Czakó and Karaván, whose sales are not in the denominator.',
  foodCostIncomplete: 'Data incomplete',
  foodCostSingleDayShort: '1d ref only',
  foodCostSingleDay: 'Single-day reference only / data incomplete',
  foodCostSingleDayHint: 'Goods-in deliveries may not occur every single day, so the traffic light is hidden.',
  lastPurchaseDoc: 'last goods-in doc',
  store: 'Store', externalPos: 'external POS — reference only',
  // sales
  salesTrend: 'Revenue trend', byDay: 'Day', byWeek: 'Week', byMonth: 'Month',
  storeCompare: 'Store comparison', topItems: 'Best sellers', hourly: 'By hour of day', qty: 'Qty',
  // purchasing
  purchTrend: 'Monthly goods-in (net)',
  purchTrendNote: 'By Budapest document date within the selected range; bucketed by month, so the first and last month may be partial.',
  suppliers: 'Top suppliers', priceAlerts: 'Price-rise alerts',
  ingredient: 'Ingredient', lastPrice: 'Last price', prevPrice: 'Prev', chg: 'Δ last', vs90: 'Δ vs 90d avg',
  noAlerts: 'No price spikes over threshold',
  // inventory
  stockValue: 'Stock valuation', asOf: 'as of', byWarehouse: 'By warehouse', byGroup: 'By group',
  movements: 'Stock movements (12m, net value)', negative: 'negative lines',
  problems: 'Problem items', audit: 'Daily audit R1–R4', rule: 'Rule', subject: 'Subject', detail: 'Detail',
  severity: 'Severity', value: 'Value', kind: 'Issue', noProblems: 'No problems flagged',
  // dq kinds
  huge_unit_value: 'Sky-high line value', negative_stock: 'Negative stock',
  unit_price_suspect: 'Suspect unit price', sold_without_recipe: 'On menu, no recipe/cost', receipt_imbalance: 'Receipt does not add up',
  empty: 'No data for this range',
}

const hu: Dict = {
  title: 'Üzleti áttekintés',
  consolidatedNote: 'Összevont — mind a(z) {n} üzlet együtt',
  storeNote: 'Egy üzlet: {s}',
  tabOverview: 'Áttekintés & árrés', tabSales: 'Értékesítés', tabPurchasing: 'Beszerzés & költség', tabInventory: 'Készlet & adatellenőrzés',
  net: 'Nettó', gross: 'Bruttó',
  group: 'Csoport', byStore: 'Üzletenként', allStores: 'Összes üzlet', groupTotal: 'Csoport összesen',
  core5: '5 fő raktár', all11: 'Mind a 11',
  r1: 'Tegnap', r7: '7 nap', r14: '14 nap', r30: '30 nap', r90: '90 nap', r12m: '12 hó', all: 'Teljes',
  revenue: 'Bevétel', vsPrev: 'előzőhöz', receipts: 'Nyugták', avgCheck: 'Átlagkosár', guests: 'Vendégek',
  stornoRate: 'Storno arány', purchases: 'Beszerzés', foodCost: 'Alapanyag-költség %',
  foodCostHint: 'Beszerzés ÷ nettó bevétel (üzleti mutató, csoportszint)',
  foodCostExplain1: 'A számláló a beszerzés (bevételezés), nem a tényleges felhasználás.',
  foodCostExplain2: 'A központi konyha beszerzése tartalmazza a Time Out, Czakó és Karaván ellátását is, de ezek bevétele nincs a nevezőben.',
  foodCostIncomplete: 'Hiányos adat',
  foodCostSingleDayShort: '1n táj.',
  foodCostSingleDay: 'Egynapos tájékoztató / hiányos adat',
  foodCostSingleDayHint: 'Egyetlen napon nem feltétlenül érkezik áru, ezért a jelzőfény ki van kapcsolva.',
  lastPurchaseDoc: 'utolsó bevételezés',
  store: 'Üzlet', externalPos: 'külső POS — csak tájékoztató',
  salesTrend: 'Bevétel trend', byDay: 'Nap', byWeek: 'Hét', byMonth: 'Hónap',
  storeCompare: 'Üzletek összehasonlítása', topItems: 'Legkelendőbb', hourly: 'Óránkénti bontás', qty: 'Db',
  purchTrend: 'Havi beszerzés (nettó)',
  purchTrendNote: 'Budapesti bizonylatdátum szerint, a kiválasztott időszakon belül; havi bontásban, így az első és utolsó hónap részleges lehet.',
  suppliers: 'Top beszállítók', priceAlerts: 'Áremelkedés riasztások',
  ingredient: 'Alapanyag', lastPrice: 'Utolsó ár', prevPrice: 'Előző', chg: 'Δ utolsó', vs90: 'Δ 90n átlag',
  noAlerts: 'Nincs küszöb feletti áremelkedés',
  stockValue: 'Készletérték', asOf: 'eszerint', byWarehouse: 'Raktáranként', byGroup: 'Csoportonként',
  movements: 'Készletmozgások (12h, nettó)', negative: 'negatív sor',
  problems: 'Problémás tételek', audit: 'Napi ellenőrzés R1–R4', rule: 'Szabály', subject: 'Tárgy', detail: 'Részlet',
  severity: 'Súlyosság', value: 'Érték', kind: 'Hiba', noProblems: 'Nincs megjelölt probléma',
  huge_unit_value: 'Irreális soron érték', negative_stock: 'Negatív készlet',
  unit_price_suspect: 'Gyanús egységár', sold_without_recipe: 'Menün, recept/költség nélkül', receipt_imbalance: 'Nyugta nem stimmel',
  empty: 'Nincs adat ebben az időszakban',
}

const zh: Dict = {
  title: '经营总览 Dashboard',
  consolidatedNote: '集团合并视角 · 全部 {n} 家门店汇总',
  storeNote: '单店视角：{s}',
  tabOverview: '总览与门店毛利', tabSales: '营业与销售', tabPurchasing: '采购与成本', tabInventory: '库存对账与数据体检',
  net: '净额 Nettó（不含税）', gross: '总额 Bruttó（含税）',
  group: '集团合并', byStore: '单店', allStores: '全部门店', groupTotal: '集团合计',
  core5: '核心 5 仓', all11: '全部 11 仓',
  r1: '昨天', r7: '7天', r14: '14天', r30: '30天', r90: '90天', r12m: '12个月', all: '全部',
  revenue: '营业额', vsPrev: '较上期', receipts: '小票数', avgCheck: '客单价', guests: '客流',
  stornoRate: 'Storno 退单率', purchases: '采购进货额', foodCost: '食材成本率',
  foodCostHint: '进货额 ÷ 净营收（经营口径，集团层面）',
  foodCostExplain1: '分子是进货额（入库金额），不是实际消耗。',
  foodCostExplain2: '中厨进货含供给 Time Out、Czakó、Karaván 的货，但这三处的营业额不计入分母。',
  foodCostIncomplete: '数据不完整',
  foodCostSingleDayShort: '单日仅供参考',
  foodCostSingleDay: '单日仅供参考 / 数据不完整',
  foodCostSingleDayHint: '单日不一定有进货单，食材成本率仅作参考，不亮红绿灯。',
  lastPurchaseDoc: '最后一张进货单',
  store: '门店', externalPos: '外部 POS · 仅供参考',
  salesTrend: '营收趋势', byDay: '日', byWeek: '周', byMonth: '月',
  storeCompare: '门店对比', topItems: '畅销菜 Top', hourly: '时段分布', qty: '数量',
  purchTrend: '月度进货额（净）',
  purchTrendNote: '按布达佩斯单据日期、落在所选区间内统计；按月汇总，故首末月份可能不足整月。',
  suppliers: '供应商占比 Top', priceAlerts: '涨价预警榜',
  ingredient: '原料', lastPrice: '最新价', prevPrice: '上次', chg: 'Δ 环比', vs90: 'Δ 对比90日均',
  noAlerts: '无超阈值涨价',
  stockValue: '库存估值', asOf: '截至', byWarehouse: '按仓库', byGroup: '按品类',
  movements: '库存变动（12月·净值）', negative: '负库存行',
  problems: '问题物料清单', audit: '每日审计 R1–R4', rule: '规则', subject: '对象', detail: '详情',
  severity: '等级', value: '金额/数量', kind: '问题', noProblems: '未发现问题',
  huge_unit_value: '单行天价估值', negative_stock: '负库存',
  unit_price_suspect: '可疑单价（疑单位错配）', sold_without_recipe: '在售缺配方/成本', receipt_imbalance: '小票金额不平',
  empty: '该区间暂无数据',
}

export const ANALYTICS_DICTS: Record<Lang, Dict> = { en, hu, zh }

export function useL(lang: Lang) {
  const dict = ANALYTICS_DICTS[lang] ?? en
  return (k: string) => dict[k] ?? en[k] ?? k
}
export type L = (k: string) => string
