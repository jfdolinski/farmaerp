// Tipos e textos da escala da equipe, usados pelas páginas do servidor e pelos formulários.

export type Period = "morning" | "afternoon" | "night";

export const PERIODS: { code: Period; label: string }[] = [
  { code: "morning", label: "Manhã" },
  { code: "afternoon", label: "Tarde" },
  { code: "night", label: "Noite" },
];

export const periodLabel = (code: string | null) => PERIODS.find((period) => period.code === code)?.label ?? "";

/** Dias da semana como o banco numera: 0 é domingo. */
export const WEEKDAYS = ["Domingo", "Segunda", "Terça", "Quarta", "Quinta", "Sexta", "Sábado"];
/** Ordem de leitura na tela: de segunda a domingo. */
export const WEEK_ORDER = [1, 2, 3, 4, 5, 6, 0];

export interface DayHours {
  weekday: number;
  closed: boolean;
  open: string | null;
  close: string | null;
}

export interface Floor {
  roleId: string;
  from: string;
  to: string;
  people: number;
}

export interface Shift {
  id: string;
  role_id: string;
  role_name: string;
  name: string;
  period: Period;
  start_time: string;
  end_time: string;
  break_minutes: number;
  break_start: string | null;
  is_active: boolean;
}

export interface SchedulePerson {
  user_id: string;
  name: string;
  role_ids: string[];
  weekly_minutes: number | null;
  preferred_period: Period | null;
}

export interface ScheduleRole {
  id: string;
  name: string;
  people: number;
}

export interface ScheduleConfig {
  branch: { id: string; name: string };
  branches: { id: string; name: string }[];
  configured: boolean;
  setting: {
    week_hours: DayHours[];
    floors: Floor[];
    /** Cupons por hora que uma pessoa de cada perfil atende; perfil fora da lista fica só com o piso. */
    coupon_capacity: { roleId: string; perHour: number }[];
    overlap_minutes: number;
    min_sundays_off: number;
    hours_tolerance_minutes: number;
  };
  roles: ScheduleRole[];
  shifts: Shift[];
  people: SchedulePerson[];
}

const toMinutes = (time: string) => Number(time.slice(0, 2)) * 60 + Number(time.slice(3, 5));

/** 365 → "6h05"; 360 → "6h". */
export function durationText(minutes: number): string {
  const rest = minutes % 60;
  return `${Math.floor(minutes / 60)}h${rest ? String(rest).padStart(2, "0") : ""}`;
}

/** Horas trabalhadas no turno, sem o intervalo. */
export const shiftWorkedMinutes = (shift: Pick<Shift, "start_time" | "end_time" | "break_minutes">) =>
  toMinutes(shift.end_time) - toMinutes(shift.start_time) - shift.break_minutes;

/** "13:55 às 20:00 · intervalo de 15 min às 16:30 · 5h50 de trabalho". */
export function shiftText(shift: Shift): string {
  const rest = shift.break_minutes > 0 ? ` · intervalo de ${shift.break_minutes} min às ${shift.break_start}` : " · sem intervalo";
  return `${shift.start_time} às ${shift.end_time}${rest} · ${durationText(shiftWorkedMinutes(shift))} de trabalho`;
}

// ---- Grade ----

export type EntryKind = "work" | "off" | "vacation" | "sick";

export const KIND_LABEL: Record<EntryKind, string> = { work: "Trabalho", off: "Folga", vacation: "Férias", sick: "Atestado" };
/** Sigla da célula na vista do mês. */
export const KIND_SHORT: Record<Exclude<EntryKind, "work">, string> = { off: "F", vacation: "Fé", sick: "At" };
export const PERIOD_SHORT: Record<Period, string> = { morning: "M", afternoon: "T", night: "N" };

export interface GridDay {
  date: string;
  weekday: number;
  closed: boolean;
  open: string | null;
  close: string | null;
  note: string | null;
  special: boolean;
}

export interface GridEntry {
  user_id: string;
  date: string;
  kind: EntryKind;
  shift_id: string | null;
  role_id: string | null;
  start_time: string | null;
  end_time: string | null;
  break_minutes: number;
  break_start: string | null;
  worked_minutes: number;
  period: Period | null;
  off_preference: boolean;
}

export type GridWarning =
  | { type: "coverage" | "break"; date: string; role_id: string; from: string; to: string; have: number; need: number; by_goal: boolean }
  | { type: "overlap"; date: string; role_id: string; user_id: string; at: string; have: number; need: number }
  | { type: "outside"; date: string; user_id: string; closed: boolean }
  | { type: "hours"; week: string; user_id: string; minutes: number; expected: number }
  | { type: "sunday"; month: string; user_id: string; have: number; need: number };

export interface ScheduleGrid extends ScheduleConfig {
  from: string;
  to: string;
  days: GridDay[];
  entries: GridEntry[];
  hours: { week: string; user_id: string; minutes: number; away: boolean }[];
  sundays: { month: string; user_id: string; off: number }[];
  warnings: GridWarning[];
  /** Dias de pessoas diferentes do que a equipe vê, e quando foi a última publicação que pega o período. */
  publication: { pending: number; last_at: string | null };
  /** Há vendas nas últimas 8 semanas para repartir a demanda por dia da semana e hora. */
  has_history: boolean;
  coupon_goals: { month: string; amount: number }[];
  /** Cupons esperados por hora e as pessoas que cada perfil com capacidade precisa. */
  demand: { date: string; hour: number; coupons: number; roles: { role_id: string; people: number }[] }[];
}

export const WEEKDAY_SHORT = ["Dom", "Seg", "Ter", "Qua", "Qui", "Sex", "Sáb"];
export const MONTHS = ["Janeiro", "Fevereiro", "Março", "Abril", "Maio", "Junho", "Julho", "Agosto", "Setembro", "Outubro", "Novembro", "Dezembro"];

const asDate = (text: string) => new Date(`${text}T00:00:00Z`);
const asText = (date: Date) => date.toISOString().slice(0, 10);

export const isDateText = (text: unknown): text is string =>
  typeof text === "string" && /^\d{4}-\d{2}-\d{2}$/.test(text) && !Number.isNaN(asDate(text).getTime()) && asText(asDate(text)) === text;

export function addDays(text: string, days: number): string {
  const date = asDate(text);
  date.setUTCDate(date.getUTCDate() + days);
  return asText(date);
}

/** A segunda-feira da semana do dia. */
export const mondayOf = (text: string) => addDays(text, -((asDate(text).getUTCDay() + 6) % 7));
export const monthStart = (text: string) => `${text.slice(0, 7)}-01`;

export function addMonths(text: string, months: number): string {
  const date = asDate(monthStart(text));
  date.setUTCMonth(date.getUTCMonth() + months);
  return asText(date);
}

/** O mês em semanas inteiras: da segunda da semana do dia 1 ao domingo da semana do último dia. */
export function monthRange(text: string): { from: string; days: number } {
  const from = mondayOf(monthStart(text));
  const last = addDays(addMonths(text, 1), -1);
  const end = addDays(mondayOf(last), 6);
  return { from, days: Math.round((asDate(end).getTime() - asDate(from).getTime()) / 86_400_000) + 1 };
}

/** "2026-12-14" → "14/12". */
export const dayMonth = (text: string) => `${text.slice(8, 10)}/${text.slice(5, 7)}`;
export const weekdayOf = (text: string) => asDate(text).getUTCDay();
export const dayLabel = (text: string) => `${WEEKDAY_SHORT[weekdayOf(text)]} ${dayMonth(text)}`;
export const monthLabel = (text: string) => `${MONTHS[Number(text.slice(5, 7)) - 1]} de ${text.slice(0, 4)}`;

export const timeToMinutes = toMinutes;

/** Intervalo a partir de 30 minutos é almoço; menor é descanso. */
export const breakName = (minutes: number) => (minutes >= 30 ? "almoço" : "descanso");

/** O texto de um aviso, com os nomes no lugar dos identificadores. */
export function warningText(warning: GridWarning, personName: (id: string) => string, roleName: (id: string) => string): string {
  switch (warning.type) {
    case "coverage":
      return `${dayLabel(warning.date)} · ${roleName(warning.role_id)}: ${coverageRange(warning)}.`;
    case "break":
      return `${dayLabel(warning.date)} · ${roleName(warning.role_id)}: o almoço deixa ${warning.have} de ${warning.need} das ${warning.from} às ${warning.to}.`;
    case "overlap":
      return `${dayLabel(warning.date)} · ${personName(warning.user_id)} sai às ${warning.at} e quem rende chega ${
        warning.have === 0 ? "na mesma hora" : `${warning.have} min antes`
      } (mínimo ${warning.need} min).`;
    case "outside":
      return `${dayLabel(warning.date)} · ${personName(warning.user_id)} está escalado(a) ${warning.closed ? "em dia de loja fechada" : "fora do horário da loja"}.`;
    case "hours":
      return `Semana de ${dayMonth(warning.week)} · ${personName(warning.user_id)}: ${durationText(warning.minutes)} escaladas para a carga de ${durationText(warning.expected)}.`;
    case "sunday":
      return `${MONTHS[Number(warning.month.slice(5, 7)) - 1]} · ${personName(warning.user_id)}: ${
        warning.have === 0 ? "nenhum domingo" : `${warning.have} domingo(s)`
      } de folga (mínimo ${warning.need}).`;
  }
}

/** "1 de 3 das 08:00 às 12:00 (meta de cupons)". */
export const coverageRange = (warning: Extract<GridWarning, { type: "coverage" | "break" }>) =>
  `${warning.have} de ${warning.need} das ${warning.from} às ${warning.to}${warning.by_goal ? " (meta de cupons)" : ""}`;

export const WARNING_GROUPS: { types: GridWarning["type"][]; title: string }[] = [
  { types: ["coverage"], title: "Falta gente" },
  { types: ["break"], title: "Almoço sem cobertura" },
  { types: ["overlap"], title: "Sobre-escala" },
  { types: ["hours"], title: "Horas da semana" },
  { types: ["sunday"], title: "Domingo de folga" },
  { types: ["outside"], title: "Fora do horário da loja" },
];
