import type { IndicatorId } from "../cadastro-de-metas/goal-logic";

// Formato do painel como a API devolve (app.dashboard).

export interface Pair {
  current: number;
  previous: number;
}

export interface Row {
  key: string | null;
  label: string;
  current: number;
  previous: number;
  quantity?: number;
  purchases?: number;
  previous_purchases?: number;
}

export interface SellerRow extends Row {
  sales: number;
  previous_sales: number;
  avg_ticket: number | null;
  previous_avg_ticket: number | null;
  items_per_sale: number | null;
  previous_items_per_sale: number | null;
  single: number;
  previous_single: number;
  single_pct: number | null;
  previous_single_pct: number | null;
  /** Meta do vendedor no período (proporcional aos dias de cada mês) e quanto dela foi atingido. */
  goal: number | null;
  goal_pct: number | null;
}

export interface SingleSale {
  /** Vazio na nota importada (o código é o número da nota). */
  sale_id: string | null;
  code: string;
  sold_at: string;
  branch: string;
  seller: string | null;
  product: string;
  quantity: number;
  total: number;
}

/** Produto vendido abaixo do custo no período (custo médio da filial na hora da venda). */
export interface NegativeMarginRow {
  product_id: string;
  label: string;
  quantity: number;
  revenue: number;
  cost: number;
  margin: number;
  /** Sobre a venda; vazio quando saiu de graça. */
  margin_pct: number | null;
  unit_price: number | null;
  unit_cost: number | null;
}

export interface Dashboard {
  period: { from: string; to: string };
  /** Vazio quando nenhum dia do período tem com o que comparar. */
  previous: { from: string | null; to: string | null };
  /** O que foi pedido, o que valeu e, com o corte "até a mesma hora", a hora e o dia cortado. */
  compare: { requested: string; mode: string; cut: string | null; cut_day: string | null };
  /** Feriados e dias fechados da filial, no período e na comparação. */
  notes: { day: string; label: string; previous: boolean }[];
  refreshed_at: string | null;
  single: boolean;
  /** Origem filtrada: do sistema, das notas importadas ou todas (null). */
  origin: "system" | "import" | null;
  can_sales: boolean;
  can_purchases: boolean;
  can_cost: boolean;
  cards: {
    revenue: Pair;
    sales: Pair;
    single_item: Pair & { current_pct: number | null; previous_pct: number | null };
    avg_ticket: { current: number | null; previous: number | null };
    items_per_sale: { current: number | null; previous: number | null };
    discount_pct: { current: number | null; previous: number | null };
    margin: (Pair & { current_pct: number | null; previous_pct: number | null; coverage_pct: number | null }) | null;
    purchases: Pair;
    invoices: Pair;
    returns: Pair;
    canceled: Pair & { current_value: number; previous_value: number };
  };
  extremes: { current: Extremes; previous: Extremes | null };
  /** Mesmas lojas: ligado, e as filiais novas que ficaram de fora. */
  same_stores: { on: boolean; excluded: string[] };
  /** A diferença de faturamento repartida (vazio sem venda de um dos lados). */
  drivers: { change: number; sales: number; items: number; price: number; discount: number } | null;
  daily: { day: string; previous_day: string | null; revenue: number; previous_revenue: number; purchases: number; previous_purchases: number }[];
  single_sales: SingleSale[] | null;
  /** Quantos produtos, a perda somada e os 100 piores; null para quem não vê o custo. */
  negative_margin?: { count: number; margin: number; rows: NegativeMarginRow[] } | null;
  tables: {
    products: Row[];
    categories: Row[];
    manufacturers: Row[];
    sellers: SellerRow[];
    branches: Row[];
    payments: Row[];
    suppliers: Row[];
  };
}

/** Melhor dia, pior e dia típico (mediana) entre os dias com venda. */
export interface Extremes {
  days: number;
  best: { day: string; revenue: number } | null;
  worst: { day: string; revenue: number } | null;
  typical: number | null;
}

/** Realizado contra o normal e o sinal: bom, atenção ou ruim. */
export interface Signal {
  current: number | null;
  expected: number | null;
  status: "good" | "warn" | "bad" | null;
}

/** Normal esperado e recordes (app.dashboard_insights). */
export interface Insights {
  today: string;
  now: string;
  normal: {
    /** Dias do período que têm normal (mesmo dia da semana com venda nas 8 semanas anteriores). */
    days: number;
    revenue: Signal;
    sales: Signal;
    avg_ticket: Signal;
    daily: { day: string; revenue: number; expected: number | null; status: Signal["status"] }[];
  };
  records: {
    day: { day: string; revenue: number } | null;
    hour: { day: string; hour: number; revenue: number } | null;
    /** `week` é a segunda-feira da semana. */
    week: { week: string; revenue: number } | null;
    today: number;
    this_week: number;
  };
}

/** Ritmo do dia e projeção de fechamento (app.dashboard_pace). */
export interface Pace {
  today: string;
  /** Hora da última atualização dos dados: até onde vai o dia de hoje. */
  now: string;
  /** Quantos dias iguais (mesmo dia da semana, últimas 8 semanas) entraram na conta. */
  samples: number;
  so_far: number;
  expected: number | null;
  ahead: number | null;
  typical_day: number | null;
  hours: { hour: number; today: number | null; low: number | null; median: number | null; high: number | null }[];
  day: { projection: number; low: number; high: number } | null;
  month: {
    month: string;
    so_far: number;
    days_left: number;
    projection: number;
    low: number;
    high: number;
    goal: number | null;
    goal_pct: number | null;
    goal_status: "above" | "near" | "below" | null;
  };
}

/** Filtros do endereço (?vendedor=...) e o nome que a API usa. */
export const FILTERS = [
  ["filial", "branch", "Filial"],
  ["vendedor", "seller", "Vendedor"],
  ["categoria", "category", "Categoria"],
  ["fabricante", "manufacturer", "Fabricante"],
  ["produto", "product", "Produto"],
  ["fornecedor", "supplier", "Fornecedor"],
  ["pagamento", "method", "Pagamento"],
] as const;

export type FilterParam = (typeof FILTERS)[number][0];

/** Linha das tabelas de produtos do estoque (ruptura, parados e lotes vencendo). */
export interface StockProductRow {
  product_id: string;
  product_name: string;
  branch_id: string;
  branch_name: string;
  quantity: number;
  sold_30d?: number;
  last_sale_day?: string | null;
  days?: number | null;
  band?: 30 | 60 | 90 | 180;
  cost_value?: number | null;
  price_value?: number | null;
  batch_number?: string;
  expires_on?: string;
  days_left?: number;
}

/** Aba Estoque: o estoque de agora (ou a foto do fim do período) e a foto do fim do anterior. */
export interface StockDashboard {
  period: { from: string; to: string; stock_day: string };
  previous: { from: string; to: string };
  refreshed_at: string | null;
  can_cost: boolean;
  cards: {
    cost_value: { current: number | null; previous: number | null } | null;
    price_value: { current: number | null; previous: number | null };
    products_with_stock: { current: number | null; previous: number | null };
    rupture: { current: number | null; previous: number | null };
    stopped: { current: number | null; previous: number | null; current_value: number | null; previous_value: number | null };
    coverage_days: { current: number | null; previous: number | null };
    turnover: { current: number | null; previous: number | null } | null;
    expiring: { expired: number; d30: number; d60: number; d90: number; value: number | null };
  };
  tables: {
    rupture: StockProductRow[];
    stopped: StockProductRow[];
    stopped_bands: { d30: number; d60: number; d90: number; d180: number };
    expiring: StockProductRow[];
    categories: Row[];
    manufacturers: Row[];
    branches: Row[];
  };
}

export interface WeekAmount {
  from: string;
  to: string;
  amount: number;
}

/** Aba Financeiro: a pagar (com as baixas), crediário a receber e cashback. Partes sem permissão vêm nulas. */
export interface FinanceDashboard {
  period: { from: string; to: string };
  previous: { from: string; to: string };
  today: string;
  payables: {
    open: number;
    open_count: number;
    overdue: number;
    overdue_count: number;
    due: Pair;
    paid: Pair & { interest: number; discount: number };
    weeks: WeekAmount[];
    suppliers: { key: string | null; label: string; open: number; overdue: number; next_due: string | null; titles: number }[];
  } | null;
  credit: {
    open: number;
    overdue: number;
    overdue_customers: number;
    default_pct: number | null;
    received: Pair & { interest: number };
    due: Pair;
    weeks: WeekAmount[];
    late: { customer_id: string; name: string; document: string | null; overdue: number; installments: number; oldest_due: string; days: number }[];
    cashback: { earned: Pair; used: Pair; expired: Pair; balance: number };
  } | null;
}

export interface CustomerRow {
  customer_id: string;
  name: string;
  code: number;
  document: string | null;
  sales?: number;
  revenue?: number;
  avg_ticket?: number;
  previous?: number;
  last_day: string;
  phone?: string | null;
  before_revenue?: number;
  before_sales?: number;
  days?: number;
}

/** Aba Clientes: identificados, novos, recorrentes, sumidos, curva ABC e os maiores clientes. */
export interface CustomersDashboard {
  period: { from: string; to: string };
  previous: { from: string; to: string };
  refreshed_at: string | null;
  cards: {
    identified_pct: { current: number | null; previous: number | null };
    active: Pair;
    new: Pair;
    returning: Pair;
    lost: Pair;
    identified_ticket: { current: number | null; previous: number | null };
    anonymous_ticket: { current: number | null; previous: number | null };
    purchases_per_customer: { current: number | null; previous: number | null };
  };
  curves: { curve: "A" | "B" | "C"; customers: number; revenue: number }[];
  tables: { top: CustomerRow[]; lost: CustomerRow[] };
}

export interface GoalRow {
  goal: number | null;
  achieved: number;
  pct: number | null;
  projection: number | null;
}

/** Aba Metas e horários: as metas do mês com o atingido, e o mapa de vendas por dia da semana e hora. */
export interface GoalsDashboard {
  month: string;
  days: number;
  elapsed: number;
  today: string;
  refreshed_at: string | null;
  total: GoalRow & { per_day_left: number | null };
  branches: (GoalRow & { branch_id: string; name: string; can_manage: boolean })[];
  sellers: (GoalRow & { branch_id: string; branch_name: string; seller_id: string; name: string | null; sales: number })[];
}

export type GoalStatus = "met" | "near" | "below";

/** Indicador do cadastro de metas no mês (app.dashboard_goal_indicators). */
export interface IndicatorResult {
  goal: number | null;
  achieved: number | null;
  /** Só faturamento e número de vendas, que somam no mês. */
  pct: number | null;
  projection: number | null;
  status: GoalStatus | null;
}

export interface GoalIndicatorRow {
  branch_id: string;
  branch_name: string;
  seller_id: string | null;
  seller_name: string | null;
  indicators: Partial<Record<IndicatorId, IndicatorResult>>;
}

export interface GoalIndicators {
  month: string;
  days: number;
  elapsed: number;
  rows: GoalIndicatorRow[];
}

export interface HoursDashboard {
  period: { from: string; to: string };
  cells: { weekday: number; hour: number; revenue: number; sales: number }[];
  weekdays: Record<string, number> | null;
}

/** Calendário da farmácia (app.dashboard_calendar): índice 1 é um dia comum; 1,3 vende 30% a mais. */
export interface Calendar {
  from: string;
  to: string;
  days: { day: number; index: number | null; samples: number; status: "strong" | "weak" | "normal" | null }[];
  /** Dias com venda, numerados dentro do mês (até o décimo). */
  business_days: { number: number; index: number; samples: number; status: "strong" | "weak" | "normal" | null }[];
  next_strong: { date: string; day: number; index: number } | null;
}

/** Alertas de vendas abaixo do normal para o horário, dos últimos 7 dias (app.my_sales_alerts). */
export interface SalesAlerts {
  today: string;
  alerts: { id: string; branch_id: string; branch: string; day: string; hour: number; so_far: number; expected: number; pct: number; rain_mm?: number | null; temp_max?: number | null }[];
}

/** Clima do período nas filiais do filtro (app.dashboard_weather; dados do INMET). */
export interface WeatherDay {
  day: string;
  rain_mm: number | null;
  temp_min: number | null;
  temp_avg: number | null;
  temp_max: number | null;
  /** Quantas filiais entraram na média do dia. */
  branches: number;
}
export interface Weather {
  from: string;
  to: string;
  days: WeatherDay[];
  /** A estação mais próxima de cada filial com clima. */
  sources: { branch_id: string; branch: string; station: string; state: string | null; distance_km: number }[];
  /** Filiais sem clima: sem localização no cadastro (location) ou sem estação a 150 km (station). */
  missing: { branch_id: string; branch: string; reason: "location" | "station" }[];
}

/** Um grupo de dias do clima: quantos dias, a venda média do dia e o efeito em % sobre um dia igual da semana (null: menos de 5 dias). */
export interface WeatherBand<K extends string> {
  key: K;
  days: number;
  revenue_avg: number;
  pct: number | null;
}
/** Clima e vendas (app.dashboard_weather_sales): histórico com clima, até 400 dias. */
export interface WeatherSales {
  from: string | null;
  to: string | null;
  days: number;
  /** Pelo menos 30 dias de venda com clima. */
  enough: boolean;
  rain: WeatherBand<"dry" | "rain" | "heavy">[];
  temp: WeatherBand<"cold" | "mild" | "hot">[];
  /** Grupos de categoria que mudam com o clima: chuva contra seco, frio e calor contra ameno (em %). */
  categories: { category_id: string; name: string; rain_pct: number | null; cold_pct: number | null; hot_pct: number | null }[];
}

/** O que os celulares com o Suri Contador contaram, e as vendas do mesmo tempo (app.dashboard_counter). */
export interface CounterNumbers {
  arrived: number;
  attended: number;
  walked_out: number;
  unknown: number;
  wait_avg: number | null;
  wait_max: number | null;
  /** Vendas enquanto um celular contava no balcão, e por quantos segundos contou. */
  sales: number;
  revenue: number;
  seconds: number;
  entered: number;
  left: number;
  door_sales: number;
  door_seconds: number;
}
export interface CounterDashboard {
  period: { from: string; to: string };
  total: CounterNumbers;
  days: (CounterNumbers & { day: string })[];
  hours: (CounterNumbers & { hour: number })[];
  branches: (CounterNumbers & { branch_id: string; name: string })[];
  reasons: { none: number; busy: number; free: number };
  walk_outs: { id: string; at: string; waited: number; staff: "none" | "busy" | "free"; branch: string; device: string }[];
  devices: {
    id: string;
    name: string;
    branch: string;
    station: "desk" | "door" | null;
    last_seen_at: string | null;
    state: "offline" | "idle" | "counting";
    waiting: number | null;
    staff: number | null;
  }[];
}
