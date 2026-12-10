/** Tipos e textos das telas de tarefas. */

export type ItemKind = "check" | "text" | "number";
export type FileKind = "photo" | "video" | "audio";
export type FrequencyUnit = "minute" | "hour" | "day" | "week" | "month" | "year";
export type Situation = "pending" | "in_progress" | "late" | "done" | "cancelled";

export interface TaskItem {
  id: string;
  label: string;
  kind: ItemKind;
  required: boolean;
}

export interface TaskFile {
  id: string;
  kind: FileKind;
  content_type: string;
  size: number;
  created_at: string;
}

export interface Task {
  id: string;
  branch_id: string;
  branch_name: string;
  title: string;
  description: string | null;
  scheduled_at: string;
  start_limit_at: string;
  items: TaskItem[];
  note_required: boolean;
  photo_required: boolean;
  video_required: boolean;
  audio_required: boolean;
  points: number;
  duration_minutes: number;
  status: "pending" | "in_progress" | "done" | "cancelled";
  situation: Situation;
  percent: number;
  started_at: string | null;
  started_by_name: string | null;
  due_at: string | null;
  finished_at: string | null;
  finished_late: boolean | null;
  answers: Record<string, boolean | string | number | null>;
  note: string | null;
  rating: number | null;
  rating_comment: string | null;
  rated_at: string | null;
  rated_by_name: string | null;
  /** Pontos que a tarefa vale para quem fez (a sem avaliação conta com nota cheia). */
  score: number;
  cancel_reason: string | null;
  cancelled_at: string | null;
  cancelled_by_name: string | null;
  role_names: string[];
  mine: boolean;
  can_review: boolean;
  files: TaskFile[];
}

export interface MyTasks {
  now: string;
  month: { done: number; points: number };
  open: Task[];
  done: Task[];
}

export interface TaskBoard {
  from: string;
  to: string;
  branches: { id: string; name: string }[];
  summary: { total: number; pending: number; in_progress: number; late: number; done: number; done_late: number; cancelled: number };
  rows: Task[];
}

export interface TaskRanking {
  month: string;
  branches: { id: string; name: string }[];
  /** Só quem acompanha as tarefas recebe os atrasos e as notas de cada pessoa. */
  detailed: boolean;
  me: string;
  unrated: number;
  rows: { user_id: string; name: string; done: number; points: number; on_time?: number; late?: number; rated?: number; average_rating?: number | null }[];
}

export interface Routine {
  id: string;
  title: string;
  description: string | null;
  role_ids: string[];
  branch_ids: string[];
  role_names: string[];
  branch_names: string[];
  frequency_unit: FrequencyUnit;
  frequency_interval: number;
  start_time: string;
  end_time: string | null;
  weekdays: number[];
  starts_on: string;
  ends_on: string | null;
  start_tolerance_minutes: number;
  duration_minutes: number;
  items: TaskItem[];
  note_required: boolean;
  photo_required: boolean;
  video_required: boolean;
  audio_required: boolean;
  points: number;
  is_active: boolean;
  next_run_at: string | null;
  can_edit: boolean;
}

export interface RoutineList {
  roles: { id: string; name: string }[];
  branches: { id: string; name: string }[];
  routines: Routine[];
}

export const SITUATION_LABELS: Record<Situation, string> = {
  pending: "Pendente", in_progress: "Em andamento", late: "Atrasada", done: "Finalizada", cancelled: "Cancelada",
};

export const FILE_LABELS: Record<FileKind, string> = { photo: "Foto", video: "Vídeo", audio: "Áudio" };

/** Limite de cada tipo de anexo (o banco confere de novo) e o que o seletor de arquivo aceita. */
export const FILE_RULES: Record<FileKind, { maxBytes: number; maxText: string; accept: string; types: string[] }> = {
  photo: { maxBytes: 10 * 1024 * 1024, maxText: "10 MB", accept: "image/jpeg,image/png,image/webp", types: ["image/jpeg", "image/png", "image/webp"] },
  video: { maxBytes: 100 * 1024 * 1024, maxText: "100 MB", accept: "video/mp4,video/webm,video/quicktime", types: ["video/mp4", "video/webm", "video/quicktime"] },
  audio: {
    maxBytes: 20 * 1024 * 1024, maxText: "20 MB", accept: "audio/mpeg,audio/mp4,audio/aac,audio/ogg,audio/webm,audio/wav,audio/x-m4a,.mp3,.m4a,.aac,.ogg,.wav",
    types: ["audio/mpeg", "audio/mp4", "audio/aac", "audio/ogg", "audio/webm", "audio/wav", "audio/x-m4a"],
  },
};
export const MAX_FILES = 10;

const UNITS: Record<FrequencyUnit, [string, string]> = {
  minute: ["minuto", "minutos"], hour: ["hora", "horas"], day: ["dia", "dias"], week: ["semana", "semanas"], month: ["mês", "meses"], year: ["ano", "anos"],
};
export const UNIT_OPTIONS: { value: FrequencyUnit; label: string }[] = [
  { value: "minute", label: "minuto(s)" }, { value: "hour", label: "hora(s)" }, { value: "day", label: "dia(s)" },
  { value: "week", label: "semana(s)" }, { value: "month", label: "mês(es)" }, { value: "year", label: "ano(s)" },
];
export const WEEKDAYS = ["Dom", "Seg", "Ter", "Qua", "Qui", "Sex", "Sáb"];

const dateTime = new Intl.DateTimeFormat("pt-BR", { timeZone: "America/Sao_Paulo", day: "2-digit", month: "2-digit", hour: "2-digit", minute: "2-digit" });

/** Dia e hora de Brasília, curto: 08/12 14:30. */
export const whenText = (iso: string | null) => (iso ? dateTime.format(new Date(iso)).replace(",", "") : "");

/** Prazo em minutos escrito do jeito que se fala: 90 → 1 h 30 min. */
export function minutesText(minutes: number): string {
  if (minutes < 60) return `${minutes} min`;
  if (minutes < 1440) return minutes % 60 === 0 ? `${minutes / 60} h` : `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
  const days = Math.floor(minutes / 1440);
  const rest = minutes % 1440;
  return `${days} ${days === 1 ? "dia" : "dias"}${rest > 0 ? ` e ${minutesText(rest)}` : ""}`;
}

/** Frequência da rotina por extenso: "A cada 2 horas, das 08:00 às 18:00 (Seg, Ter)". */
export function frequencyText(routine: Routine): string {
  const [one, many] = UNITS[routine.frequency_unit];
  const every = routine.frequency_interval === 1
    ? `${routine.frequency_unit === "minute" || routine.frequency_unit === "day" || routine.frequency_unit === "month" || routine.frequency_unit === "year" ? "Todo" : "Toda"} ${one}`
    : `A cada ${routine.frequency_interval} ${many}`;
  const several = routine.frequency_unit === "minute" || routine.frequency_unit === "hour";
  const time = several ? `, das ${routine.start_time} às ${routine.end_time ?? "23:59"}` : `, às ${routine.start_time}`;
  const days = routine.weekdays.length > 0 && routine.weekdays.length < 7 ? ` (${routine.weekdays.map((day) => WEEKDAYS[day]).join(", ")})` : "";
  return `${every}${time}${days}`;
}

/** Pontos do jeito que se lê aqui: 12,5. */
export const pointsText = (points: number) => String(Number(points)).replace(".", ",");

/** Nota em estrelas: ★★★★☆. */
export const starsText = (rating: number) => "★".repeat(rating) + "☆".repeat(5 - rating);

export function sizeText(bytes: number): string {
  return bytes < 1024 * 1024 ? `${Math.max(1, Math.round(bytes / 1024))} KB` : `${(bytes / 1024 / 1024).toFixed(1).replace(".", ",")} MB`;
}

/** O que falta para poder finalizar (só para avisar na tela: quem barra é o banco). */
export function missingRequired(task: Task, answers: Task["answers"], note: string): string[] {
  const missing: string[] = [];
  for (const item of task.items) {
    if (!item.required) continue;
    const value = answers[item.id];
    const filled = item.kind === "check" ? value === true : value !== undefined && value !== null && String(value).trim() !== "";
    if (!filled) missing.push(item.label);
  }
  if (task.note_required && note.trim() === "") missing.push("Observação");
  for (const kind of ["photo", "video", "audio"] as const) {
    if (task[`${kind}_required`] && !task.files.some((file) => file.kind === kind)) missing.push(FILE_LABELS[kind]);
  }
  return missing;
}
