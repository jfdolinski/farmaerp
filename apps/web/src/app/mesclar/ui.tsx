"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { mergeStep, type MergeState } from "./actions";
import { type MergeOption, previewLines } from "./kinds";

/**
 * Escolha de quem fica (um) e de quem sai (os repetidos), prévia do que muda e confirmação. Mudar a
 * escolha apaga a prévia, para ninguém confirmar o que não viu.
 */
export function MergeForm({ kind, options }: { kind: string; options: MergeOption[] }) {
  const [keep, setKeep] = useState<string | null>(null);
  const [remove, setRemove] = useState<string[]>([]);
  const [filter, setFilter] = useState("");
  const [state, action, pending] = useActionState<MergeState, FormData>(mergeStep, {});
  const [seen, setSeen] = useState<MergeState | null>(null);
  const preview = state.preview && state !== seen ? state.preview : null;
  const words = filter.trim().toLowerCase().split(/\s+/).filter(Boolean);
  const shown = options.filter(
    (option) => option.id === keep || remove.includes(option.id) || words.every((w) => option.path.toLowerCase().includes(w)),
  );
  const changed = () => setSeen(state);
  const choose = (id: string) => {
    changed();
    setKeep(id);
    setRemove((list) => list.filter((item) => item !== id));
  };
  const toggle = (id: string) => {
    changed();
    setRemove((list) => (list.includes(id) ? list.filter((item) => item !== id) : [...list, id]));
  };
  const ready = keep !== null && remove.length > 0;

  return (
    <form action={action} style={{ display: "flex", flexDirection: "column", gap: 12 }}>
      <input type="hidden" name="kind" value={kind} />
      <input type="hidden" name="keep" value={keep ?? ""} />
      {remove.map((id) => (
        <input key={id} type="hidden" name="remove" value={id} />
      ))}
      <label>
        Procurar
        <input value={filter} onChange={(event) => setFilter(event.target.value)} placeholder="Parte do nome" size={30} />
      </label>
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Fica</th>
              <th>Juntar</th>
              <th>Cadastro</th>
              <th>Em uso</th>
            </tr>
          </thead>
          <tbody>
            {shown.map((option) => (
              <tr key={option.id}>
                <td>
                  <input
                    type="radio"
                    name="keep-choice"
                    aria-label={`${option.path} fica`}
                    checked={keep === option.id}
                    onChange={() => choose(option.id)}
                  />
                </td>
                <td>
                  <input
                    type="checkbox"
                    aria-label={`Juntar ${option.path}`}
                    checked={remove.includes(option.id)}
                    disabled={keep === option.id}
                    onChange={() => toggle(option.id)}
                  />
                </td>
                <td>{option.path}</td>
                <td>{option.uses}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {state.error && <ErrorNotice error={state.error} />}
      {preview ? (
        <section className={styles.card} aria-live="polite">
          <h2>Antes de confirmar</h2>
          <p>
            {preview.merged?.map((m) => m.name).join(", ")} {preview.merged?.length === 1 ? "sai e fica" : "saem e ficam"} dentro de{" "}
            <strong>{preview.kept}</strong>.
          </p>
          {previewLines(preview).length === 0 ? (
            <p className={styles.hint}>Nada aponta para os que saem; eles só são excluídos.</p>
          ) : (
            <ul>
              {previewLines(preview).map((line) => (
                <li key={line}>{line}</li>
              ))}
            </ul>
          )}
          <p className={styles.hint}>Não dá para desfazer pela tela. Fica registrado no histórico e na auditoria.</p>
          <div className={styles.inline}>
            <button type="submit" name="step" value="merge" disabled={pending}>
              {pending ? "Mesclando..." : "Confirmar a mesclagem"}
            </button>
            <button type="button" onClick={changed}>
              Voltar
            </button>
          </div>
        </section>
      ) : (
        <div className={styles.inline}>
          <button type="submit" name="step" value="preview" disabled={!ready || pending}>
            {pending ? "Calculando..." : "Ver o que muda"}
          </button>
          {!ready && <span className={styles.hint}>Marque o que fica e ao menos um para juntar.</span>}
        </div>
      )}
      {state.done && !pending && (
        <p className={styles.success}>
          Mesclado: {state.done.merged?.map((m) => m.name).join(", ")} em {state.done.kept}.
        </p>
      )}
    </form>
  );
}
