"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../../error-notice";
import { DataTable, type DataTableColumn } from "../../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../../shell/data-table-columns";
import styles from "../../terminais/page.module.css";
import { runRoutine, type RunRoutineState } from "./actions";
import { ROUTINES, routineName, routineOff as off, routineState, RUN_STATUS, type RoutineRow, type RunRow } from "./labels";

const when = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "medium" });

function RunNow({ code, busy }: { code: string; busy: boolean }) {
  const [state, action, pending] = useActionState<RunRoutineState, FormData>(runRoutine, {});
  return (
    <form action={action}>
      <input type="hidden" name="code" value={code} />
      <button type="submit" disabled={pending || busy} aria-label={`Executar agora: ${routineName(code)}`}>
        {busy ? "Em andamento..." : pending ? "Começando..." : "Executar agora"}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}

const ROUTINE_COLUMNS: DataTableColumn<RoutineRow>[] = [
  {
    ...textColumn<RoutineRow>("routine", "Rotina", (row) => `${routineName(row.code)} ${ROUTINES[row.code]?.about ?? ""}`),
    sort: (row) => routineName(row.code),
    render: (row) => (
      <>
        {routineName(row.code)}
        {ROUTINES[row.code] && <small>{ROUTINES[row.code].about}</small>}
      </>
    ),
  },
  {
    ...textColumn<RoutineRow>("schedule", "Quando roda", (row) => (row.kind === "daily" ? `Todo dia às ${row.run_at}` : "O tempo todo")),
    // As diárias primeiro, na ordem da madrugada; depois as filas, pelo nome.
    sort: (row) => (row.kind === "daily" ? `0${row.run_at}` : `1${routineName(row.code)}`),
  },
  {
    ...textColumn<RoutineRow>("state", "Situação", (row) => routineState(row).text),
    render: (row) => {
      const state = routineState(row);
      return <span className={state.attention ? styles.warning : undefined}>{state.text}</span>;
    },
  },
  dateColumn("last_run", "Última execução", (row) => row.last_run?.started_at, when),
  numberColumn("last_changed", "Alterados na última", (row) => row.last_run?.changed ?? null),
  dateColumn("last_ok", "Última que deu certo", (row) => row.last_ok_at, when),
  numberColumn("runs_today", "Execuções hoje", (row) => row.runs_today),
  numberColumn("failed_today", "Falhas hoje", (row) => row.failed_today),
  dateColumn("next", "Próxima execução", (row) => (off(row) ? null : row.next_run_at), when),
  {
    id: "run",
    label: "Executar",
    text: () => "",
    sort: () => 0,
    render: (row) => (row.kind === "daily" && !off(row) ? <RunNow code={row.code} busy={row.last_run?.status === "running"} /> : null),
  },
];

/** Uma linha por rotina: quando roda, como está e a última execução. */
export function RoutineTable({ rows, userId }: { rows: RoutineRow[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={ROUTINE_COLUMNS}
      storageKey={`suri.tabela.rotinas.${userId}`}
      rowKey={(row) => row.code}
      defaultSort={{ id: "schedule", desc: false }}
      itemLabel={["rotina", "rotinas"]}
      emptyText="Nenhuma rotina."
      rowTone={(row) => (routineState(row).attention ? "warning" : undefined)}
    />
  );
}

/** Duração em palavras: "menos de 1 s", "12 s", "3 min 5 s". */
export function durationText(run: Pick<RunRow, "started_at" | "finished_at">): string {
  if (!run.finished_at) return "";
  const seconds = Math.max(0, Math.round((new Date(run.finished_at).getTime() - new Date(run.started_at).getTime()) / 1000));
  if (seconds < 1) return "menos de 1 s";
  if (seconds < 60) return `${seconds} s`;
  const minutes = Math.floor(seconds / 60);
  return minutes < 60 ? `${minutes} min ${seconds % 60} s` : `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
}
const durationSeconds = (run: RunRow) =>
  run.finished_at ? (new Date(run.finished_at).getTime() - new Date(run.started_at).getTime()) / 1000 : null;

const RUN_COLUMNS: DataTableColumn<RunRow>[] = [
  textColumn("routine", "Rotina", (run) => routineName(run.code)),
  dateColumn("started_at", "Início", (run) => run.started_at, when),
  dateColumn("finished_at", "Fim", (run) => run.finished_at, when),
  { ...numberColumn<RunRow>("duration", "Duração", durationSeconds), render: (run) => durationText(run) },
  textColumn("trigger", "Origem", (run) => (run.trigger === "manual" ? "Executar agora" : "Automática")),
  {
    ...textColumn<RunRow>("status", "Situação", (run) => RUN_STATUS[run.status]),
    render: (run) => <span className={run.status === "failed" ? styles.warning : undefined}>{RUN_STATUS[run.status]}</span>,
  },
  numberColumn("read", "Lidos", (run) => run.read_count),
  numberColumn("changed", "Alterados", (run) => run.changed_count),
  numberColumn("failed", "Recusados", (run) => run.failed_count),
  textColumn("detail", "Detalhe", (run) => [run.error_code && `Código ${run.error_code}`, run.message].filter(Boolean).join(" · ")),
];

/** Uma linha por execução do período. */
export function RunTable({ rows, userId, resetKey }: { rows: RunRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={RUN_COLUMNS}
      storageKey={`suri.tabela.rotinas.execucoes.${userId}`}
      rowKey={(run) => run.id}
      defaultSort={{ id: "started_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["execução", "execuções"]}
      emptyText="Nenhuma execução no período."
      rowTone={(run) => (run.status === "failed" ? "warning" : undefined)}
    />
  );
}
