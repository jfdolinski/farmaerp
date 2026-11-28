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
}

export interface SingleSale {
  sale_id: string;
  code: string;
  sold_at: string;
  branch: string;
  seller: string | null;
  product: string;
  quantity: number;
  total: number;
}

export interface Dashboard {
  period: { from: string; to: string };
  previous: { from: string; to: string };
  refreshed_at: string | null;
  single: boolean;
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
  daily: { day: string; previous_day: string; revenue: number; previous_revenue: number; purchases: number; previous_purchases: number }[];
  single_sales: SingleSale[] | null;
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
