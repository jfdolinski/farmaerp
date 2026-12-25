// Uso do sistema: nomes, filtros e contas da tela. Sem React, para os testes.

export type AppCode = "web" | "pdv" | "staff" | "display" | "print";
export const APP_NAMES: Record<AppCode, string> = {
  web: "Retaguarda",
  pdv: "PDV",
  staff: "Suri Equipe",
  display: "Tela do cliente",
  print: "Suri Impressão",
};
/** Aplicativos com telas contadas. O Suri Impressão tem uma tela só: dele, contam os dias ligado. */
export const COUNTED_APPS: AppCode[] = ["web", "pdv", "staff", "display"];

export interface ClientUsage {
  group_id: string;
  name: string;
  last_used_at: string | null;
  days: number;
  people: number;
  opened: number;
  previous_opened: number;
  apps: Partial<Record<AppCode, number>>;
  /** Dias em que o Suri Impressão ficou ligado. A API anterior não manda. */
  print_days?: number;
}
export interface RawScreen {
  app: AppCode;
  screen: string;
  /** Vazio: a própria tela. */
  tab: string;
  opened: number;
  clients: number;
  people: number;
  last_opened_at: string;
}
export interface BranchUsage {
  branch_id: string;
  name: string;
  app: AppCode;
  opened: number;
  people: number;
  days: number;
  last_opened_at: string;
}
export interface UsageBoard {
  from: string;
  to: string;
  previous_from: string;
  previous_to: string;
  since: string | null;
  clients: ClientUsage[];
  screens: RawScreen[];
  days: { day: string; opened: number; people: number }[];
  /** Com o cliente escolhido: PDV e tela do cliente por filial. A API anterior não manda. */
  branches?: BranchUsage[];
}
export interface ScreenRow {
  key: string;
  app: AppCode;
  name: string;
  path: string;
  opened: number;
  clients: number;
  people: number;
  last_opened_at: string | null;
  /** Abas abertas, da mais usada para a menos usada: "Itens 12 · Resumo 5". */
  tabs: string;
}

/** Nome e abas de cada tela, por aplicativo (screens.ts). */
export type Catalog = Partial<Record<AppCode, Record<string, { name: string; tabs?: Record<string, string> }>>>;
const number = (value: number) => value.toLocaleString("pt-BR");

/** Uma linha por tela, com as abas juntas, e também as telas que ninguém abriu (com zero). */
export function screenRows(screens: RawScreen[], app: AppCode | "", catalog: Catalog): ScreenRow[] {
  const rows = new Map<string, ScreenRow>();
  const tabs = new Map<string, { label: string; opened: number }[]>();
  const row = (code: AppCode, screen: string): ScreenRow => {
    const key = `${code}|${screen}`;
    const known = rows.get(key);
    if (known) return known;
    const created = {
      key, app: code, name: catalog[code]?.[screen]?.name ?? screen, path: screen,
      opened: 0, clients: 0, people: 0, last_opened_at: null, tabs: "",
    };
    rows.set(key, created);
    return created;
  };
  for (const code of COUNTED_APPS) if (!app || app === code) for (const screen of Object.keys(catalog[code] ?? {})) row(code, screen);
  for (const item of screens) {
    const target = row(item.app, item.screen);
    if (item.tab === "") {
      Object.assign(target, { opened: item.opened, clients: item.clients, people: item.people, last_opened_at: item.last_opened_at });
    } else {
      const label = catalog[item.app]?.[item.screen]?.tabs?.[item.tab] ?? item.tab;
      tabs.set(target.key, [...(tabs.get(target.key) ?? []), { label, opened: item.opened }]);
    }
  }
  for (const [key, list] of tabs) {
    rows.get(key)!.tabs = list.sort((a, b) => b.opened - a.opened).map(({ label, opened }) => `${label} ${number(opened)}`).join(" · ");
  }
  return [...rows.values()];
}

/** Comparação com o período anterior. A contagem começou no meio dele: não há com o que comparar. */
export function changeText(opened: number, previous: number, board: Pick<UsageBoard, "since" | "previous_from">): string {
  if (!board.since || board.since > board.previous_from) return "Sem período anterior";
  if (previous === 0) return opened === 0 ? "Sem uso" : "Começou a usar";
  const percent = Math.round(((opened - previous) / previous) * 100);
  if (percent === 0) return "Igual";
  return percent > 0 ? `Subiu ${number(percent)}%` : `Caiu ${number(-percent)}%`;
}

/** Todos os dias do período, inclusive os sem uso. */
export function everyDay(board: Pick<UsageBoard, "from" | "to" | "days">): UsageBoard["days"] {
  const known = new Map(board.days.map((item) => [item.day, item]));
  const list: UsageBoard["days"] = [];
  const date = new Date(`${board.from}T12:00:00Z`);
  for (let day = board.from; day <= board.to; ) {
    list.push(known.get(day) ?? { day, opened: 0, people: 0 });
    date.setUTCDate(date.getUTCDate() + 1);
    day = date.toISOString().slice(0, 10);
  }
  return list;
}
