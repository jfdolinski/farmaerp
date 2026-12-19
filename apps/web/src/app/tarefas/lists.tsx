"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { TaskAnswers, TaskRating } from "./details";
import { pointsText, SITUATION_LABELS, type Task, type TaskRanking, whenText } from "./format";
import { CancelTaskForm, RateTaskForm } from "./ui";

const percent = (value: number) => `${value}%`;

const DONE_COLUMNS: DataTableColumn<Task>[] = [
  {
    ...dateColumn<Task>("finished_at", "Finalizada em", (task) => task.finished_at, whenText),
    render: (task) => (
      <>
        {whenText(task.finished_at)}
        {task.finished_late && <small className={styles.warning}>com atraso</small>}
      </>
    ),
  },
  {
    ...textColumn<Task>("title", "Tarefa", (task) => task.title),
    render: (task) => (
      <>
        {task.title}
        <TaskRating task={task} />
        <details className={styles.reason}>
          <summary>Ver o que foi preenchido</summary>
          <TaskAnswers task={task} />
        </details>
      </>
    ),
  },
  textColumn("branch", "Filial", (task) => task.branch_name),
  numberColumn("percent", "Preenchimento", (task) => task.percent, percent),
  numberColumn("score", "Pontos", (task) => task.score, pointsText, { hidden: true }),
];

/** As tarefas que a pessoa já finalizou, na tabela padrão. */
export function DoneTaskTable({ rows, userId }: { rows: Task[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={DONE_COLUMNS}
      storageKey={`suri.tabela.tarefas-finalizadas.${userId}`}
      rowKey={(task) => task.id}
      defaultSort={{ id: "finished_at", desc: true }}
      itemLabel={["tarefa", "tarefas"]}
      emptyText="Nenhuma tarefa finalizada."
    />
  );
}

const SITUATION_STYLE: Record<string, string> = {
  late: styles.blocked,
  done: styles.active,
  cancelled: styles.revoked,
};
const lateText = (task: Task) =>
  task.situation === "late" ? (task.status === "pending" ? `era para começar até ${whenText(task.start_limit_at)}` : `prazo ${whenText(task.due_at)}`) : "";

const BOARD_COLUMNS: DataTableColumn<Task>[] = [
  dateColumn("scheduled_at", "Marcada para", (task) => task.scheduled_at, whenText),
  {
    ...textColumn<Task>("title", "Tarefa", (task) => [task.title, task.status === "cancelled" && task.cancel_reason].filter(Boolean).join(" ")),
    sort: (task) => task.title,
    render: (task) => (
      <>
        {task.title}
        {(task.status === "done" || task.status === "in_progress") && (
          <details className={styles.reason}>
            <summary>Ver o que foi preenchido</summary>
            <TaskAnswers task={task} />
          </details>
        )}
        <TaskRating task={task} />
        {task.status === "done" && task.can_review && !task.mine && <RateTaskForm key={`${task.rating}-${task.rating_comment}`} task={task} />}
        {task.status === "cancelled" && (
          <p className={styles.hint}>
            Cancelada por {task.cancelled_by_name ?? "gerente"} em {whenText(task.cancelled_at)}: {task.cancel_reason}
          </p>
        )}
        {(task.status === "pending" || task.status === "in_progress") && task.can_review && <CancelTaskForm task={task} />}
      </>
    ),
  },
  textColumn("branch", "Filial", (task) => task.branch_name),
  textColumn("roles", "Perfis", (task) => task.role_names.join(", ")),
  {
    ...textColumn<Task>("situation", "Situação", (task) =>
      [SITUATION_LABELS[task.situation], task.finished_late && "finalizada com atraso", lateText(task)].filter(Boolean).join(" "),
    ),
    sort: (task) => SITUATION_LABELS[task.situation],
    render: (task) => (
      <>
        <span className={`${styles.badge} ${SITUATION_STYLE[task.situation] ?? styles.pending}`}>{SITUATION_LABELS[task.situation]}</span>
        {task.finished_late && <small className={styles.warning}>finalizada com atraso</small>}
        {task.situation === "late" && <small>{lateText(task)}</small>}
      </>
    ),
  },
  {
    ...textColumn<Task>("started_by", "Quem fez", (task) => task.started_by_name),
    render: (task) => (
      <>
        {task.started_by_name ?? <span className={styles.hint}>ninguém iniciou</span>}
        {task.started_at && <small>início {whenText(task.started_at)}</small>}
        {task.finished_at && <small>fim {whenText(task.finished_at)}</small>}
      </>
    ),
  },
  dateColumn("finished_at", "Finalizada em", (task) => task.finished_at, whenText, { hidden: true }),
  numberColumn("percent", "Preenchimento", (task) => task.percent, percent),
];

/** As tarefas do período no acompanhamento, na tabela padrão; a atrasada fica com a linha em outra cor. */
export function BoardTaskTable({ rows, userId, resetKey }: { rows: Task[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={BOARD_COLUMNS}
      storageKey={`suri.tabela.tarefas-acompanhamento.${userId}`}
      rowKey={(task) => task.id}
      defaultSort={{ id: "scheduled_at", desc: false }}
      resetKey={resetKey}
      itemLabel={["tarefa", "tarefas"]}
      emptyText="Nenhuma tarefa neste período."
      rowTone={(task) => (task.situation === "late" ? "warning" : undefined)}
    />
  );
}

type RankingRow = TaskRanking["rows"][number] & { position: number };

/** O ranking do mês na tabela padrão; a posição vem da ordem do servidor (pontos). */
export function RankingTable({ data, userId, resetKey }: { data: TaskRanking; userId: string; resetKey: string }) {
  const rows: RankingRow[] = data.rows.map((row, index) => ({ ...row, position: index + 1 }));
  const columns: DataTableColumn<RankingRow>[] = [
    numberColumn("position", "Posição", (row) => row.position, (position) => `${position}º`, { numeric: false }),
    {
      ...textColumn<RankingRow>("name", "Pessoa", (row) => row.name),
      render: (row) => (
        <>
          {row.name}
          {row.user_id === data.me && <span className={styles.hint}> (você)</span>}
        </>
      ),
    },
    { ...numberColumn<RankingRow>("points", "Pontos", (row) => row.points, pointsText), render: (row) => <strong>{pointsText(row.points)}</strong> },
    numberColumn("done", "Finalizadas", (row) => row.done),
    ...(data.detailed
      ? [
          numberColumn<RankingRow>("on_time", "No prazo", (row) => row.on_time),
          numberColumn<RankingRow>("late", "Com atraso", (row) => row.late),
          {
            ...numberColumn<RankingRow>("rating", "Nota média", (row) => row.average_rating, pointsText),
            render: (row: RankingRow) => (
              <>
                {row.average_rating == null ? <span className={styles.hint}>sem avaliação</span> : pointsText(row.average_rating)}
                {(row.rated ?? 0) > 0 && (row.rated ?? 0) < row.done && (
                  <small>
                    ({row.rated} de {row.done} avaliadas)
                  </small>
                )}
              </>
            ),
          },
        ]
      : []),
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.tarefas-ranking.${userId}`}
      rowKey={(row) => row.user_id}
      defaultSort={{ id: "position", desc: false }}
      resetKey={resetKey}
      itemLabel={["pessoa", "pessoas"]}
      emptyText="Ninguém finalizou tarefa neste mês."
    />
  );
}
