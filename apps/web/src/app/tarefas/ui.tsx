"use client";

import { useRouter } from "next/navigation";
import { useActionState, useEffect, useRef, useState } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { cancelTask, rateTask, removeTaskFile, saveTaskProgress, saveTaskRoutine, startTask, type TaskState } from "./actions";
import {
  FILE_LABELS, FILE_RULES, MAX_FILES, missingRequired, sizeText, starsText, UNIT_OPTIONS, WEEKDAYS,
  type FileKind, type FrequencyUnit, type ItemKind, type Routine, type RoutineList, type Task,
} from "./format";
import { ReasonInput } from "../shell/reason-input";

/** Busca as tarefas novas de tempos em tempos, sem perder o que está sendo preenchido. */
export function AutoRefresh({ seconds = 60 }: { seconds?: number }) {
  const router = useRouter();
  useEffect(() => {
    const timer = setInterval(() => {
      if (document.visibilityState === "visible") router.refresh();
    }, seconds * 1000);
    return () => clearInterval(timer);
  }, [router, seconds]);
  return null;
}

export function StartTaskForm({ task }: { task: Task }) {
  const [state, action, pending] = useActionState<TaskState, FormData>(startTask, {});
  return (
    <form action={action} className={styles.rowForm}>
      <input type="hidden" name="id" value={task.id} />
      <button type="submit" disabled={pending}>
        {pending ? "Iniciando..." : "Iniciar"}
      </button>
      {state.error && <ErrorNotice error={state.error} />}
    </form>
  );
}

/** Número do jeito que se digita aqui (4,5) vira número; vazio fica sem resposta; outra coisa é erro. */
function numberOf(text: string): number | null | undefined {
  const clean = text.trim().replace(",", ".");
  if (clean === "") return null;
  return /^-?\d{1,12}(\.\d{1,6})?$/.test(clean) ? Number(clean) : undefined;
}

function RemoveFileButton({ fileId, label }: { fileId: string; label: string }) {
  const [state, action, pending] = useActionState<TaskState, FormData>(removeTaskFile, {});
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="id" value={fileId} />
      <a href={`/tarefas/arquivo/${fileId}`} target="_blank" rel="noreferrer">
        {label}
      </a>
      <button type="submit" disabled={pending} aria-label={`Tirar ${label}`}>
        {pending ? "Tirando..." : "Tirar"}
      </button>
      {state.error && <ErrorNotice error={state.error} />}
    </form>
  );
}

/** Envio de foto, vídeo ou áudio já gravado: confere tipo e tamanho antes de mandar. */
function Attachments({ task }: { task: Task }) {
  const router = useRouter();
  const [sending, setSending] = useState<FileKind | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const full = task.files.length >= MAX_FILES;

  async function send(kind: FileKind, input: HTMLInputElement) {
    const file = input.files?.[0];
    input.value = "";
    if (!file) return;
    setProblem(null);
    setError(undefined);
    const rules = FILE_RULES[kind];
    if (!rules.types.includes(file.type)) {
      setProblem(`Este arquivo não é ${kind === "photo" ? "uma foto" : kind === "video" ? "um vídeo" : "um áudio"} em formato aceito. Escolha outro arquivo.`);
      return;
    }
    if (file.size > rules.maxBytes) {
      setProblem(`O arquivo tem ${sizeText(file.size)} e o limite para ${FILE_LABELS[kind].toLowerCase()} é ${rules.maxText}. Escolha um arquivo menor.`);
      return;
    }
    setSending(kind);
    try {
      const response = await fetch(`/tarefas/envio/${task.id}?kind=${kind}`, { method: "PUT", headers: { "Content-Type": file.type }, body: file });
      if (response.ok) router.refresh();
      else {
        const payload = (await response.json().catch(() => null)) as ApiError | null;
        if (payload?.code === "FA402") router.push("/login?next=/tarefas&expired=1");
        else if (payload?.message) setError(payload);
        else setProblem("Não foi possível enviar o anexo agora. Confira a internet e tente de novo.");
      }
    } catch {
      setProblem("Não foi possível enviar o anexo agora. Confira a internet e tente de novo.");
    } finally {
      setSending(null);
    }
  }

  const count: Record<string, number> = {};
  return (
    <fieldset className={styles.fieldset}>
      <legend>Anexos</legend>
      <div className={styles.stack}>
        {task.files.length === 0 && <p className={styles.hint}>Nenhum anexo ainda.</p>}
        {task.files.map((file) => {
          count[file.kind] = (count[file.kind] ?? 0) + 1;
          return <RemoveFileButton key={file.id} fileId={file.id} label={`${FILE_LABELS[file.kind]} ${count[file.kind]} (${sizeText(file.size)})`} />;
        })}
        {full ? (
          <p className={styles.hint}>A tarefa já tem {MAX_FILES} anexos, que é o limite. Tire um para enviar outro.</p>
        ) : (
          <div className={styles.inline}>
            {(["photo", "video", "audio"] as const).map((kind) => (
              <label key={kind}>
                {FILE_LABELS[kind]}
                {task[`${kind}_required`] ? " *" : ""} (até {FILE_RULES[kind].maxText})
                <input type="file" accept={FILE_RULES[kind].accept} disabled={sending !== null} onChange={(event) => void send(kind, event.currentTarget)} />
              </label>
            ))}
          </div>
        )}
        {sending && (
          <p className={styles.hint} role="status">
            Enviando {FILE_LABELS[sending].toLowerCase()}... não feche esta tela.
          </p>
        )}
        {problem && (
          <p className={styles.warning} role="alert">
            {problem}
          </p>
        )}
        {error && <ErrorNotice error={error} />}
      </div>
    </fieldset>
  );
}

/** Preenchimento da tarefa em andamento: checklist, observação, anexos, guardar e finalizar. */
export function TaskForm({ task }: { task: Task }) {
  const [state, action, pending] = useActionState<TaskState, FormData>(saveTaskProgress, {});
  const [checks, setChecks] = useState<Record<string, boolean>>(
    Object.fromEntries(task.items.filter((item) => item.kind === "check").map((item) => [item.id, task.answers[item.id] === true])),
  );
  const [texts, setTexts] = useState<Record<string, string>>(
    Object.fromEntries(
      task.items
        .filter((item) => item.kind !== "check")
        .map((item) => [item.id, task.answers[item.id] == null ? "" : String(task.answers[item.id]).replace(".", item.kind === "number" ? "," : ".")]),
    ),
  );
  const [note, setNote] = useState(task.note ?? "");

  const answers: Task["answers"] = {};
  const invalid: string[] = [];
  for (const item of task.items) {
    if (item.kind === "check") answers[item.id] = checks[item.id] ?? false;
    else if (item.kind === "text") answers[item.id] = (texts[item.id] ?? "").trim() || null;
    else {
      const value = numberOf(texts[item.id] ?? "");
      if (value === undefined) invalid.push(item.label);
      else answers[item.id] = value;
    }
  }
  const missing = missingRequired(task, answers, note);

  return (
    <div className={styles.stack}>
      <form action={action} className={styles.stack}>
        <input type="hidden" name="id" value={task.id} />
        <input type="hidden" name="answers" value={JSON.stringify(answers)} />
        {task.items.map((item) =>
          item.kind === "check" ? (
            <label key={item.id} className={styles.check}>
              <input type="checkbox" checked={checks[item.id] ?? false} onChange={(event) => setChecks({ ...checks, [item.id]: event.target.checked })} />
              {item.label}
              {item.required ? " *" : ""}
            </label>
          ) : (
            <label key={item.id}>
              {item.label}
              {item.required ? " *" : ""}
              <input
                type="text"
                inputMode={item.kind === "number" ? "decimal" : undefined}
                maxLength={item.kind === "number" ? 20 : 1000}
                value={texts[item.id] ?? ""}
                onChange={(event) => setTexts({ ...texts, [item.id]: event.target.value })}
              />
            </label>
          ),
        )}
        <label>
          Observação{task.note_required ? " *" : ""}
          <textarea name="note" rows={3} maxLength={4000} value={note} onChange={(event) => setNote(event.target.value)} />
        </label>
        {invalid.length > 0 && (
          <p className={styles.warning} role="alert">
            Digite só números em: {invalid.join(", ")}.
          </p>
        )}
        {missing.length > 0 && <p className={styles.hint}>Falta para finalizar (campos com *): {missing.join(", ")}.</p>}
        <div className={styles.inline}>
          <button type="submit" name="intent" value="save" disabled={pending || invalid.length > 0}>
            {pending ? "Gravando..." : "Guardar e continuar depois"}
          </button>
          <button type="submit" name="intent" value="finish" disabled={pending || invalid.length > 0 || missing.length > 0}>
            Finalizar tarefa
          </button>
        </div>
        {state.error && <ErrorNotice error={state.error} />}
        {state.done && !pending && <p className={styles.success}>{state.done}</p>}
      </form>
      <Attachments task={task} />
    </div>
  );
}

/** O gerente cancela a tarefa que não vai mais ser feita, dizendo o motivo. */
export function CancelTaskForm({ task }: { task: Task }) {
  const [state, action, pending] = useActionState<TaskState, FormData>(cancelTask, {});
  return (
    <details className={styles.reason}>
      <summary>Cancelar tarefa</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={task.id} />
        <label>
          Motivo
          <ReasonInput place="task.cancel" required />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Cancelando..." : "Confirmar cancelamento"}
        </button>
        {state.error && <ErrorNotice error={state.error} />}
      </form>
    </details>
  );
}

/** O gerente dá de 1 a 5 estrelas à tarefa finalizada; pode corrigir a nota depois. */
export function RateTaskForm({ task }: { task: Task }) {
  const [state, action, pending] = useActionState<TaskState, FormData>(rateTask, {});
  return (
    <details className={styles.reason}>
      <summary>{task.rating ? "Corrigir avaliação" : "Avaliar"}</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={task.id} />
        <label>
          Nota
          <select name="rating" required defaultValue={task.rating ? String(task.rating) : ""}>
            <option value="" disabled>
              Escolha
            </option>
            {[5, 4, 3, 2, 1].map((rating) => (
              <option key={rating} value={rating}>
                {starsText(rating)} ({rating})
              </option>
            ))}
          </select>
        </label>
        <label>
          Comentário (opcional; quem fez a tarefa vê)
          <input name="comment" maxLength={1000} defaultValue={task.rating_comment ?? ""} />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Gravando..." : "Gravar avaliação"}
        </button>
        {state.error && <ErrorNotice error={state.error} />}
        {state.done && !pending && <p className={styles.success}>{state.done}</p>}
      </form>
    </details>
  );
}

type SpanUnit = "1" | "60" | "1440";
const SPAN_UNITS: { value: SpanUnit; label: string }[] = [{ value: "1", label: "minutos" }, { value: "60", label: "horas" }, { value: "1440", label: "dias" }];

/** Prazo guardado em minutos, mostrado na maior unidade que dá número inteiro. */
function spanOf(minutes: number | undefined, fallback: number): { amount: string; unit: SpanUnit } {
  const value = minutes ?? fallback;
  if (value % 1440 === 0) return { amount: String(value / 1440), unit: "1440" };
  if (value % 60 === 0) return { amount: String(value / 60), unit: "60" };
  return { amount: String(value), unit: "1" };
}

interface DraftItem {
  key: string;
  id?: string;
  label: string;
  kind: ItemKind;
  required: boolean;
}

function SpanField({ label, value, onChange }: { label: string; value: { amount: string; unit: SpanUnit }; onChange: (value: { amount: string; unit: SpanUnit }) => void }) {
  return (
    <label>
      {label}
      <span className={styles.inline}>
        <input type="number" min={1} max={10000} required value={value.amount} onChange={(event) => onChange({ ...value, amount: event.target.value })} style={{ width: "6rem" }} />
        <select value={value.unit} aria-label={`${label}: unidade`} onChange={(event) => onChange({ ...value, unit: event.target.value as SpanUnit })}>
          {SPAN_UNITS.map((unit) => (
            <option key={unit.value} value={unit.value}>
              {unit.label}
            </option>
          ))}
        </select>
      </span>
    </label>
  );
}

/** Cria ou altera a rotina: de quem é, quando se repete, prazos, checklist, obrigatórios e pontos. */
export function RoutineForm({ options, routine, today }: { options: RoutineList; routine?: Routine; today: string }) {
  const [state, action, pending] = useActionState<TaskState, FormData>(saveTaskRoutine, {});
  const [title, setTitle] = useState(routine?.title ?? "");
  const [description, setDescription] = useState(routine?.description ?? "");
  const [roles, setRoles] = useState<string[]>(routine?.role_ids ?? []);
  const [branches, setBranches] = useState<string[]>(routine?.branch_ids ?? (options.branches.length === 1 ? [options.branches[0].id] : []));
  const [unit, setUnit] = useState<FrequencyUnit>(routine?.frequency_unit ?? "day");
  const [interval, setInterval] = useState(String(routine?.frequency_interval ?? 1));
  const [startTime, setStartTime] = useState(routine?.start_time ?? "08:00");
  const [endTime, setEndTime] = useState(routine?.end_time ?? "");
  const [weekdays, setWeekdays] = useState<number[]>(routine?.weekdays ?? []);
  const [startsOn, setStartsOn] = useState(routine?.starts_on ?? today);
  const [endsOn, setEndsOn] = useState(routine?.ends_on ?? "");
  const [tolerance, setTolerance] = useState(spanOf(routine?.start_tolerance_minutes, 30));
  const [duration, setDuration] = useState(spanOf(routine?.duration_minutes, 60));
  const [points, setPoints] = useState(String(routine?.points ?? 10));
  const [required, setRequired] = useState({
    note: routine?.note_required ?? false, photo: routine?.photo_required ?? false, video: routine?.video_required ?? false, audio: routine?.audio_required ?? false,
  });
  const [active, setActive] = useState(routine?.is_active ?? true);
  const nextKey = useRef(0);
  const [items, setItems] = useState<DraftItem[]>((routine?.items ?? []).map((item) => ({ ...item, key: item.id })));

  const several = unit === "minute" || unit === "hour";
  const withWeekdays = several || unit === "day" || unit === "week";
  const toggle = <T,>(list: T[], value: T) => (list.includes(value) ? list.filter((other) => other !== value) : [...list, value]);
  const patchItem = (key: string, patch: Partial<DraftItem>) => setItems((list) => list.map((item) => (item.key === key ? { ...item, ...patch } : item)));
  const data = {
    title: title.trim(), description: description.trim() || null, roles, branches,
    frequencyUnit: unit, frequencyInterval: Number(interval), startTime, endTime: several && endTime ? endTime : null,
    weekdays: withWeekdays ? [...weekdays].sort((a, b) => a - b) : [], startsOn, endsOn: endsOn || null,
    startTolerance: Number(tolerance.amount) * Number(tolerance.unit), duration: Number(duration.amount) * Number(duration.unit),
    items: items.filter((item) => item.label.trim() !== "").map((item) => ({ id: item.id, label: item.label.trim(), kind: item.kind, required: item.required })),
    noteRequired: required.note, photoRequired: required.photo, videoRequired: required.video, audioRequired: required.audio,
    points: Number(points), isActive: active,
  };
  const incomplete = roles.length === 0 ? "Marque ao menos um perfil." : branches.length === 0 ? "Marque ao menos uma filial." : null;
  const fast = unit === "minute" && Number(interval) < 60;

  return (
    <form action={action} className={styles.stack}>
      {routine && <input type="hidden" name="id" value={routine.id} />}
      <input type="hidden" name="data" value={JSON.stringify(data)} />
      <label>
        Título da tarefa
        <input required maxLength={120} value={title} onChange={(event) => setTitle(event.target.value)} />
      </label>
      <label>
        Como fazer (aparece para quem executa)
        <textarea rows={2} maxLength={2000} value={description} onChange={(event) => setDescription(event.target.value)} />
      </label>
      <div className={styles.grid}>
        <fieldset className={styles.fieldset}>
          <legend>Perfis que recebem</legend>
          {options.roles.map((role) => (
            <label key={role.id} className={styles.check}>
              <input type="checkbox" checked={roles.includes(role.id)} onChange={() => setRoles(toggle(roles, role.id))} />
              {role.name}
            </label>
          ))}
        </fieldset>
        <fieldset className={styles.fieldset}>
          <legend>Filiais</legend>
          {options.branches.map((branch) => (
            <label key={branch.id} className={styles.check}>
              <input type="checkbox" checked={branches.includes(branch.id)} onChange={() => setBranches(toggle(branches, branch.id))} />
              {branch.name}
            </label>
          ))}
        </fieldset>
      </div>
      <fieldset className={styles.fieldset}>
        <legend>Frequência</legend>
        <div className={styles.inline}>
          <label>
            A cada
            <input type="number" min={1} max={1000} required value={interval} onChange={(event) => setInterval(event.target.value)} style={{ width: "6rem" }} />
          </label>
          <label>
            Unidade
            <select value={unit} onChange={(event) => setUnit(event.target.value as FrequencyUnit)}>
              {UNIT_OPTIONS.map((option) => (
                <option key={option.value} value={option.value}>
                  {option.label}
                </option>
              ))}
            </select>
          </label>
          <label>
            {several ? "Começa às" : "Horário para começar"}
            <input type="time" required value={startTime} onChange={(event) => setStartTime(event.target.value)} />
          </label>
          {several && (
            <label>
              Até às (vazio: fim do dia)
              <input type="time" value={endTime} onChange={(event) => setEndTime(event.target.value)} />
            </label>
          )}
          <label>
            Vale a partir de
            <input type="date" required value={startsOn} onChange={(event) => setStartsOn(event.target.value)} />
          </label>
          <label>
            Até o dia (vazio: sem fim)
            <input type="date" value={endsOn} onChange={(event) => setEndsOn(event.target.value)} />
          </label>
        </div>
        {withWeekdays && (
          <div className={styles.inline}>
            <span>Dias da semana{unit === "week" ? " (nenhum marcado: o dia da semana do início)" : " (nenhum marcado: todos)"}:</span>
            {WEEKDAYS.map((name, day) => (
              <label key={name} className={styles.check}>
                <input type="checkbox" checked={weekdays.includes(day)} onChange={() => setWeekdays(toggle(weekdays, day))} />
                {name}
              </label>
            ))}
          </div>
        )}
        {(unit === "month" || unit === "year") && (
          <p className={styles.hint}>Repete no mesmo dia do mês da data de início; no mês mais curto, cai no último dia.</p>
        )}
        {fast && <p className={styles.hint}>Com menos de 1 hora entre uma e outra, a próxima só nasce depois que a anterior for iniciada: as tarefas não se acumulam.</p>}
      </fieldset>
      <fieldset className={styles.fieldset}>
        <legend>Prazos e pontos</legend>
        <div className={styles.inline}>
          <SpanField label="Tolerância para começar" value={tolerance} onChange={setTolerance} />
          <SpanField label="Prazo para finalizar depois de iniciada" value={duration} onChange={setDuration} />
          <label>
            Pontos
            <input type="number" min={0} max={100000} required value={points} onChange={(event) => setPoints(event.target.value)} style={{ width: "7rem" }} />
          </label>
        </div>
        <p className={styles.hint}>Sem ninguém iniciar dentro da tolerância, ou passado o prazo depois de iniciada, a tarefa fica atrasada até ser feita ou cancelada.</p>
      </fieldset>
      <fieldset className={styles.fieldset}>
        <legend>Checklist</legend>
        <div className={styles.stack}>
          {items.length === 0 && <p className={styles.hint}>Sem itens: a tarefa é só iniciar e finalizar (mais o que for obrigatório abaixo).</p>}
          {items.map((item, index) => (
            <div key={item.key} className={styles.inline}>
              <label>
                Item {index + 1}
                <input maxLength={200} value={item.label} onChange={(event) => patchItem(item.key, { label: event.target.value })} />
              </label>
              <label>
                Resposta
                <select value={item.kind} onChange={(event) => patchItem(item.key, { kind: event.target.value as ItemKind })}>
                  <option value="check">Marcar como feito</option>
                  <option value="text">Texto</option>
                  <option value="number">Número</option>
                </select>
              </label>
              <label className={styles.check}>
                <input type="checkbox" checked={item.required} onChange={(event) => patchItem(item.key, { required: event.target.checked })} />
                Obrigatório
              </label>
              <button type="button" onClick={() => setItems(items.filter((other) => other.key !== item.key))}>
                Tirar item
              </button>
            </div>
          ))}
          {items.length < 50 && (
            <div>
              <button
                type="button"
                onClick={() => {
                  nextKey.current += 1;
                  setItems([...items, { key: `novo-${nextKey.current}`, label: "", kind: "check", required: true }]);
                }}
              >
                Adicionar item
              </button>
            </div>
          )}
        </div>
      </fieldset>
      <fieldset className={styles.fieldset}>
        <legend>Também é obrigatório para finalizar</legend>
        <div className={styles.inline}>
          {(
            [
              ["note", "Observação"],
              ["photo", "Foto"],
              ["video", "Vídeo"],
              ["audio", "Áudio"],
            ] as const
          ).map(([key, label]) => (
            <label key={key} className={styles.check}>
              <input type="checkbox" checked={required[key]} onChange={(event) => setRequired({ ...required, [key]: event.target.checked })} />
              {label}
            </label>
          ))}
        </div>
        <p className={styles.hint}>Observação e anexos sempre podem ser enviados; aqui você marca o que não pode faltar.</p>
      </fieldset>
      <label className={styles.check}>
        <input type="checkbox" checked={active} onChange={(event) => setActive(event.target.checked)} />
        Rotina ativa (desmarcada, para de gerar tarefas)
      </label>
      {incomplete && <p className={styles.hint}>{incomplete}</p>}
      <div>
        <button type="submit" disabled={pending || incomplete !== null}>
          {pending ? "Gravando..." : routine ? "Salvar alterações" : "Criar rotina"}
        </button>
      </div>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}
