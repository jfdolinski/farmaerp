import styles from "../terminais/page.module.css";
import { FILE_LABELS, pointsText, sizeText, starsText, type Task } from "./format";

/** Anexos da tarefa: cada um abre em outra aba, com a sessão de quem está vendo. */
export function TaskFiles({ task }: { task: Task }) {
  if (task.files.length === 0) return null;
  const count: Record<string, number> = {};
  return (
    <p className={styles.inline}>
      {task.files.map((file) => {
        count[file.kind] = (count[file.kind] ?? 0) + 1;
        return (
          <a key={file.id} href={`/tarefas/arquivo/${file.id}`} target="_blank" rel="noreferrer">
            {FILE_LABELS[file.kind]} {count[file.kind]} ({sizeText(file.size)})
          </a>
        );
      })}
    </p>
  );
}

/** Nota do gerente e pontos da tarefa finalizada. */
export function TaskRating({ task }: { task: Task }) {
  if (task.status !== "done") return null;
  return (
    <p>
      {task.rating ? (
        <>
          <span aria-label={`Nota ${task.rating} de 5`}>{starsText(task.rating)}</span>
          {task.rated_by_name ? <span className={styles.hint}> por {task.rated_by_name}</span> : null}
          {task.rating_comment ? <>: {task.rating_comment}</> : null}
        </>
      ) : (
        <span className={styles.hint}>Sem avaliação ainda</span>
      )}{" "}
      · {pointsText(task.score)} de {task.points} {task.points === 1 ? "ponto" : "pontos"}
      {task.finished_late ? <span className={styles.hint}> (com atraso vale a metade)</span> : null}
    </p>
  );
}

/** O que foi preenchido, só para ler: checklist, observação e anexos. */
export function TaskAnswers({ task }: { task: Task }) {
  return (
    <>
      {task.items.length > 0 && (
        <ul className={styles.bullets}>
          {task.items.map((item) => {
            const value = task.answers[item.id];
            const empty = value === undefined || value === null;
            return (
              <li key={item.id}>
                {item.label}
                {item.required ? " *" : ""}:{" "}
                {empty ? <span className={styles.hint}>sem resposta</span> : <strong>{item.kind === "check" ? "feito" : String(value).replace(".", item.kind === "number" ? "," : ".")}</strong>}
              </li>
            );
          })}
        </ul>
      )}
      {task.note && <p>Observação: {task.note}</p>}
      <TaskFiles task={task} />
    </>
  );
}
