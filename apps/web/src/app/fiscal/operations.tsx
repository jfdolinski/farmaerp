"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import { FiscalFormState, saveOperation } from "./actions";

export interface OperationRow {
  id: string;
  name: string;
  direction: "entry" | "exit";
  kind: string;
  moves_stock: boolean;
  generates_finance: boolean;
  updates_cost: boolean;
  purpose: number;
  requires_reference: boolean;
  is_active: boolean;
  cfops: string[];
}

/** Tipos aceitos pelo banco, com o nome para a tela. */
const KINDS: [string, string][] = [
  ["sale", "Venda"],
  ["purchase", "Compra"],
  ["sale_return", "Devolução de venda"],
  ["purchase_return", "Devolução de compra"],
  ["transfer", "Transferência"],
  ["bonus", "Bonificação, brinde ou doação"],
  ["shipment", "Remessa (conserto, demonstração, consignação)"],
  ["shipment_return", "Retorno de remessa"],
  ["loss", "Perda ou baixa de estoque"],
  ["consumption", "Uso e consumo"],
  ["other", "Outras"],
];
const PURPOSES: [number, string][] = [
  [1, "Normal"],
  [2, "Complementar"],
  [3, "Ajuste"],
  [4, "Devolução"],
];
const kindName = (kind: string) => KINDS.find(([code]) => code === kind)?.[1] ?? kind;
const splitCfops = (value: string) => value.split(/[\s,;]+/).filter(Boolean);

/** O que há de errado nos CFOP digitados, em palavras para quem cadastra (o banco confere de novo). */
function cfopProblems(value: string, direction: "entry" | "exit", ownId: string | null, all: OperationRow[]) {
  const problems: string[] = [];
  for (const cfop of new Set(splitCfops(value))) {
    if (!/^[1-35-7][0-9]{3}$/.test(cfop)) {
      problems.push(`${cfop} não é um CFOP (4 dígitos, iniciado em 1, 2, 3, 5, 6 ou 7).`);
      continue;
    }
    if (("123".includes(cfop[0]) ? "entry" : "exit") !== direction) {
      problems.push(`${cfop} é de ${direction === "entry" ? "saída" : "entrada"} e não cabe nesta operação.`);
      continue;
    }
    const owner = all.find((item) => item.id !== ownId && item.cfops.includes(cfop));
    if (owner) problems.push(`${cfop} já pertence à operação ${owner.name}.`);
  }
  return problems;
}

function OperationForm({ row, all, locked }: { row: OperationRow | null; all: OperationRow[]; locked: boolean }) {
  const [state, action, pending] = useActionState<FiscalFormState, FormData>(saveOperation, {});
  const [direction, setDirection] = useState<"entry" | "exit">(row?.direction ?? "entry");
  const [cfops, setCfops] = useState((row?.cfops ?? []).join(", "));
  const problems = cfopProblems(cfops, direction, row?.id ?? null, all);
  return (
    <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
      {row && <input type="hidden" name="id" value={row.id} />}
      <div className={styles.inline}>
        <label>
          Nome (vai na nota como natureza da operação)
          <input name="name" defaultValue={row?.name ?? ""} required maxLength={60} size={36} disabled={locked} />
        </label>
        {!row && (
          <label>
            Sentido
            <select name="direction" value={direction} onChange={(event) => setDirection(event.target.value as "entry" | "exit")}>
              <option value="entry">Entrada</option>
              <option value="exit">Saída</option>
            </select>
          </label>
        )}
        <label>
          Tipo
          <select name="kind" defaultValue={row?.kind ?? (direction === "entry" ? "purchase" : "sale")} disabled={locked}>
            {KINDS.map(([code, label]) => (
              <option key={code} value={code}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <label>
          Finalidade da NF-e
          <select name="purpose" defaultValue={row?.purpose ?? 1} disabled={locked}>
            {PURPOSES.map(([code, label]) => (
              <option key={code} value={code}>
                {label}
              </option>
            ))}
          </select>
        </label>
      </div>
      <fieldset className={styles.fieldset}>
        <legend>Quando a operação for executada</legend>
        <div className={styles.inline}>
          <label className={styles.check}>
            <input type="checkbox" name="movesStock" defaultChecked={row?.moves_stock ?? true} disabled={locked} />
            Movimenta o estoque
          </label>
          <label className={styles.check}>
            <input type="checkbox" name="generatesFinance" defaultChecked={row?.generates_finance ?? false} disabled={locked} />
            Gera financeiro ({direction === "entry" ? "contas a pagar" : "contas a receber"})
          </label>
          {direction === "entry" && (
            <label className={styles.check}>
              <input type="checkbox" name="updatesCost" defaultChecked={row?.updates_cost ?? false} disabled={locked} />
              Atualiza o custo do produto
            </label>
          )}
          <label className={styles.check}>
            <input type="checkbox" name="requiresReference" defaultChecked={row?.requires_reference ?? false} disabled={locked} />
            Exige nota referenciada
          </label>
          <label className={styles.check}>
            <input type="checkbox" name="isActive" defaultChecked={row?.is_active ?? true} disabled={locked} />
            Ativa
          </label>
        </div>
      </fieldset>
      <label>
        CFOP desta operação (separe por vírgula; {direction === "entry" ? "iniciados em 1, 2 ou 3" : "iniciados em 5, 6 ou 7"})
        <input
          name="cfops"
          value={cfops}
          onChange={(event) => setCfops(event.target.value)}
          inputMode="numeric"
          placeholder={direction === "entry" ? "1102, 2102" : "5102, 6102"}
          disabled={locked}
        />
      </label>
      {problems.map((problem) => (
        <p key={problem} className={styles.warning}>
          {problem}
        </p>
      ))}
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && <p className={styles.success}>{row ? "Operação salva." : "Operação criada."}</p>}
      {!locked && (
        <div className={styles.actions}>
          <button type="submit" disabled={pending || problems.length > 0}>
            {pending ? "Salvando..." : row ? "Salvar" : "Criar operação"}
          </button>
        </div>
      )}
    </form>
  );
}

function OperationList({ title, rows, all, locked }: { title: string; rows: OperationRow[]; all: OperationRow[]; locked: boolean }) {
  return (
    <section className={styles.card}>
      <h2>{title}</h2>
      {rows.length === 0 && <p className={styles.hint}>Nenhuma operação cadastrada.</p>}
      {rows.map((row) => (
        <details key={row.id}>
          <summary>
            <strong>{row.name}</strong> · {kindName(row.kind)} ·{" "}
            {row.cfops.length > 0 ? `CFOP ${row.cfops.join(", ")}` : "sem CFOP"}
            {!row.is_active && " · inativa"}
          </summary>
          {/* A chave muda com o que está gravado: depois de salvar, o formulário mostra os valores novos. */}
          <OperationForm key={JSON.stringify(row)} row={row} all={all} locked={locked} />
        </details>
      ))}
    </section>
  );
}

/** Cadastro de operações do grupo: entradas e saídas, com os parâmetros e os CFOP de cada uma. */
export function Operations({ rows, canManage }: { rows: OperationRow[]; canManage: boolean }) {
  return (
    <>
      <OperationList title="Entradas" rows={rows.filter((row) => row.direction === "entry")} all={rows} locked={!canManage} />
      <OperationList title="Saídas" rows={rows.filter((row) => row.direction === "exit")} all={rows} locked={!canManage} />
      {canManage && (
        <section className={styles.card}>
          <h2>Nova operação</h2>
          <OperationForm key={rows.length} row={null} all={rows} locked={false} />
        </section>
      )}
    </>
  );
}
