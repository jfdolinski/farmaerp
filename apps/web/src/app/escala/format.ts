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
  setting: { week_hours: DayHours[]; floors: Floor[]; overlap_minutes: number; min_sundays_off: number; hours_tolerance_minutes: number };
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
