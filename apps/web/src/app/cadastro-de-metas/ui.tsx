"use client";

import { useEffect, useState, useTransition } from "react";
import { ErrorNotice } from "../error-notice";
import { formatDecimalText } from "../shell/decimal-field";
import base from "../terminais/page.module.css";
import { generateGoals, saveGoals, saveGrowth, type GoalResult } from "./actions";
import {
  cellKey, fieldText, goalChanges, GROWTH, growthChanges, INDICATORS, showGrowth, showValue,
  type Edit, type GoalCell, type GoalSheet, type Indicator,
} from "./goal-logic";
import styles from "./goals.module.css";

/** Avisa antes de fechar a página com alteração não salva. */
function useUnsavedWarning(active: boolean) {
  useEffect(() => {
    if (!active) return;
    const warn = (event: BeforeUnloadEvent) => event.preventDefault();
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [active]);
}

function CellInfo({ indicator, cell, edit }: { indicator: Indicator; cell: GoalCell | undefined; edit: Edit | undefined }) {
  if (!cell) return <small>Sem base</small>;
  const state = edit
    ? "automatic" in edit ? "Volta para a automática ao salvar" : "Não salva"
    : cell.amount !== null ? (cell.automatic ? "Automática" : "Alterada à mão") : cell.removed ? "Tirada à mão" : "Sem meta";
  return (
    <>
      <small>
        {cell.base === null ? "Sem base" : `Base ${showValue(indicator, cell.base)}`}
        {cell.percent !== null && ` · ${showGrowth(cell.percent)}`}
      </small>
      <small>{state}</small>
    </>
  );
}

/** As metas do mês: base, crescimento e meta de cada indicador, por filial e vendedor. */
export function GoalGrid({ sheet, branch }: { sheet: GoalSheet; branch: string }) {
  const [edits, setEdits] = useState<Record<string, Edit>>({});
  const [result, setResult] = useState<GoalResult & { action?: "save" | "generate" }>({});
  const [pending, startTransition] = useTransition();
  const month = sheet.month.slice(0, 7);
  const { changes, invalid } = goalChanges(sheet.rows, edits);
  const dirty = changes.length + invalid.length > 0;
  useUnsavedWarning(dirty);
  const costs = new Set(sheet.branches.filter((item) => item.can_cost).map((item) => item.branch_id));
  const indicators = INDICATORS.filter((item) => item.id !== "margin_pct" || sheet.rows.some((row) => costs.has(row.branch_id)));

  const change = (key: string, edit: Edit) => {
    setResult({});
    setEdits((current) => ({ ...current, [key]: edit }));
  };
  const run = (action: "save" | "generate", job: () => Promise<GoalResult>) =>
    startTransition(async () => {
      const next = await job();
      setResult({ ...next, action });
      if (!next.error) setEdits({});
    });

  return (
    <>
      <div className={base.inline}>
        <button type="button" disabled={pending || changes.length === 0 || invalid.length > 0} onClick={() => run("save", () => saveGoals(month, changes))}>
          {pending ? "Aguarde..." : changes.length > 0 ? `Salvar metas (${changes.length})` : "Salvar metas"}
        </button>
        {dirty && (
          <button type="button" disabled={pending} onClick={() => setEdits({})}>
            Desfazer
          </button>
        )}
        {sheet.can_generate && (
          <button type="button" disabled={pending || dirty} onClick={() => run("generate", () => generateGoals(month, branch))}>
            Gerar agora
          </button>
        )}
      </div>
      <p className={base.hint}>
        {sheet.can_generate
          ? "Gerar agora cria as metas que faltam e refaz as automáticas. As alteradas ou tiradas à mão ficam como estão. "
          : ""}
        Campo vazio tira a meta.
      </p>
      {invalid.length > 0 && <p className={base.warning}>Confira os campos marcados: valor maior que zero, sem casas a mais, e no máximo 100 nos percentuais.</p>}
      <ErrorNotice error={result.error} />
      {result.changed !== undefined && (
        <p className={base.success} role="status">
          {result.action === "save"
            ? "Metas salvas."
            : result.changed === 0
              ? "Nenhuma meta para gerar: confira os percentuais em Crescimento padrão e se houve vendas na base."
              : `${result.changed} metas geradas.`}
        </p>
      )}
      <div className={`${base.tableWrap} ${styles.table}`}>
        <table>
          <thead>
            <tr>
              <th>Filial e vendedor</th>
              {indicators.map((item) => (
                <th key={item.id} title={item.about}>
                  {item.label}
                  {item.suffix ? " (%)" : item.prefix ? " (R$)" : ""}
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {sheet.rows.map((row) => {
              const name = row.seller_name ?? row.branch_name;
              return (
                <tr key={`${row.branch_id}/${row.seller_id ?? ""}`} className={row.seller_id ? undefined : styles.branch}>
                  <td>
                    {name}
                    <small>{row.seller_id ? row.branch_name : "A filial toda"}</small>
                  </td>
                  {indicators.map((item) => {
                    if (item.id === "margin_pct" && !costs.has(row.branch_id)) return <td key={item.id}>—</td>;
                    const key = cellKey(row, item.id);
                    const cell = row.goals[item.id];
                    const edit = edits[key];
                    const saved = fieldText(cell?.amount, item.places);
                    const text = !edit ? saved : "automatic" in edit ? fieldText(cell?.suggested, item.places) : edit.text;
                    const canReturn = cell !== undefined && cell.suggested !== null && !cell.automatic && !(edit && "automatic" in edit);
                    return (
                      <td key={item.id}>
                        <input
                          value={text}
                          inputMode="decimal"
                          aria-label={`${item.label} de ${name}`}
                          aria-invalid={invalid.includes(key)}
                          data-changed={edit !== undefined && ("automatic" in edit || text !== saved)}
                          disabled={pending}
                          onChange={(event) => change(key, { text: event.target.value })}
                          onBlur={() => {
                            if (edit && "text" in edit) change(key, { text: formatDecimalText(edit.text, item.places) });
                          }}
                        />
                        <CellInfo indicator={item} cell={cell} edit={edit && "text" in edit && edit.text === saved ? undefined : edit} />
                        {canReturn && (
                          <button type="button" className={styles.back} disabled={pending} onClick={() => change(key, { automatic: true })}>
                            Usar {showValue(item, cell.suggested as number)}
                          </button>
                        )}
                      </td>
                    );
                  })}
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
    </>
  );
}

const BASES = [
  { id: "previous_month", label: "Mês anterior" },
  { id: "last_year", label: "Mesmo mês do ano passado" },
  { id: "average_3_months", label: "Média dos 3 meses anteriores" },
];

/** A base e o percentual de cada indicador: o da rede e, por cima, o da filial. */
export function GrowthForm({ sheet }: { sheet: GoalSheet }) {
  const [chosen, setChosen] = useState<string>(sheet.base);
  const [fields, setFields] = useState<Record<string, string>>({});
  const [result, setResult] = useState<GoalResult>({});
  const [pending, startTransition] = useTransition();
  const { change, invalid } = growthChanges(sheet, chosen, fields);
  const dirty = Object.keys(change).length + invalid.length > 0;
  useUnsavedWarning(dirty);
  const scopes = [
    { id: "rede", name: "Rede", values: sheet.growth.network, locked: !sheet.can_network },
    ...sheet.branches.map((item) => ({ id: item.branch_id, name: item.name, values: sheet.growth.branches[item.branch_id] ?? {}, locked: false })),
  ];
  const edit = (key: string, text: string) => {
    setResult({});
    setFields((current) => ({ ...current, [key]: text }));
  };

  return (
    <div className={base.stack}>
      <div className={base.inline}>
        <label>
          Base das metas
          <select
            value={chosen}
            disabled={!sheet.can_network || pending}
            onChange={(event) => {
              setResult({});
              setChosen(event.target.value);
            }}
          >
            {BASES.map((item) => (
              <option key={item.id} value={item.id}>
                {item.label}
              </option>
            ))}
          </select>
        </label>
        <button
          type="button"
          disabled={pending || !dirty || invalid.length > 0}
          onClick={() =>
            startTransition(async () => {
              const next = await saveGrowth(change);
              setResult(next);
              if (!next.error) setFields({});
            })
          }
        >
          {pending ? "Salvando..." : "Salvar crescimento"}
        </button>
      </div>
      <p className={base.hint}>
        Percentual sobre a base: 10 é crescer 10%, 0 é manter, -10 é reduzir 10%. Indicador vazio na rede não gera meta. Filial vazia usa o da rede.
        {!sheet.can_network && " A base e os percentuais da rede só mudam com a permissão de metas em todas as filiais."}
      </p>
      {invalid.length > 0 && <p className={base.warning}>Confira os campos marcados: percentual maior que -100 e até 500, com até 2 casas.</p>}
      <ErrorNotice error={result.error} />
      {result.changed !== undefined && (
        <p className={base.success} role="status">
          Crescimento salvo. Vale nas metas do próximo mês. Para usar neste mês, abra Metas do mês e clique em Gerar agora.
        </p>
      )}
      <div className={`${base.tableWrap} ${styles.table}`}>
        <table>
          <thead>
            <tr>
              <th>Indicador</th>
              {scopes.map((scope) => (
                <th key={scope.id}>{scope.name} (%)</th>
              ))}
            </tr>
          </thead>
          <tbody>
            {INDICATORS.map((item) => (
              <tr key={item.id}>
                <td>
                  {item.label}
                  <small>{item.about}</small>
                </td>
                {scopes.map((scope) => {
                  const key = `${scope.id}/${item.id}`;
                  const saved = fieldText(scope.values[item.id], GROWTH);
                  const network = sheet.growth.network[item.id];
                  return (
                    <td key={scope.id}>
                      <input
                        value={fields[key] ?? saved}
                        inputMode="text"
                        aria-label={`Crescimento de ${item.label}, ${scope.name}`}
                        aria-invalid={invalid.includes(key)}
                        data-changed={fields[key] !== undefined && fields[key] !== saved}
                        disabled={scope.locked || pending}
                        placeholder={scope.id !== "rede" && network !== undefined ? fieldText(network, GROWTH) : ""}
                        onChange={(event) => edit(key, event.target.value)}
                        onBlur={(event) => {
                          if (fields[key] !== undefined) edit(key, formatDecimalText(event.target.value, GROWTH));
                        }}
                      />
                    </td>
                  );
                })}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}
