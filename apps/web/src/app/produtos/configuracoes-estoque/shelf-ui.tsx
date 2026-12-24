"use client";

import Link from "next/link";
import { type Dispatch, type SetStateAction, useMemo, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../../error-notice";
import { DataTable, type DataTableColumn } from "../../shell/data-table";
import { numberColumn, textColumn } from "../../shell/data-table-columns";
import { saveStockShelf } from "../curva-abc/calculadora/actions";
import { fieldProblem, fieldText, setField, type ShelfDrafts, type ShelfField, shelfItems, type ShelfList, type ShelfProduct } from "./shelf-logic";
import table from "../curva-abc/calculadora/calculator.module.css";
import base from "../../terminais/page.module.css";

const FIELD_LABELS: Record<ShelfField, string> = { facing: "Faceamento", financing: "Financiamento" };
const quantity = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 3 });

/** O valor vale ao sair do campo (ou com Enter): se a lista está em ordem por ele, a linha não foge enquanto se digita. */
function AmountInput({ label, value, onCommit }: { label: string; value: string; onCommit: (value: string) => void }) {
  const [text, setText] = useState(value);
  const problem = fieldProblem(text);
  return (
    <span className={table.quantity}>
      <input
        aria-label={label}
        aria-invalid={problem !== null || undefined}
        inputMode="numeric"
        maxLength={7}
        value={text}
        onFocus={(event) => event.currentTarget.select()}
        onChange={(event) => setText(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === "Enter") event.currentTarget.blur();
        }}
        onBlur={() => {
          const next = text.trim() || "0";
          setText(next);
          if (next !== value) onCommit(next);
        }}
      />
      {problem && (
        <small className={base.warning} role="alert">
          {problem}
        </small>
      )}
    </span>
  );
}

function shelfColumns(canManage: boolean, drafts: ShelfDrafts, onDrafts: Dispatch<SetStateAction<ShelfDrafts>>): DataTableColumn<ShelfProduct>[] {
  const editable = (field: ShelfField): DataTableColumn<ShelfProduct> => ({
    ...numberColumn<ShelfProduct>(field, FIELD_LABELS[field], (row) => Number(fieldText(row, drafts, field)) || 0, quantity),
    render: (row) => {
      if (!canManage) return quantity(row[field]);
      const value = fieldText(row, drafts, field);
      return (
        <AmountInput
          // Aplicar aos marcados, desfazer ou gravar recomeça o campo.
          key={value}
          label={`${FIELD_LABELS[field]} de ${row.name}`}
          value={value}
          onCommit={(next) => onDrafts((previous) => setField(previous, [row], field, next))}
        />
      );
    },
  });
  // A validade é trocada no cadastro do produto; aqui só aparece.
  const until = (field: ShelfField): DataTableColumn<ShelfProduct> => ({
    ...textColumn<ShelfProduct>(`${field}Until`, `Validade do ${FIELD_LABELS[field].toLowerCase()}`, (row) => row[`${field}Until`]),
    render: (row) => {
      const date = row[`${field}Until`];
      if (!date) return "";
      return (
        <>
          {date.split("-").reverse().join("/")}
          {row[`${field}Expired`] && <small className={base.warning}>Vencido: conta como zero</small>}
        </>
      );
    },
  });
  return [
    numberColumn("code", "Código", (row) => row.code, String),
    { ...textColumn<ShelfProduct>("name", "Produto", (row) => row.name), render: (row) => <Link href={`/produtos/${row.id}?aba=estoque`}>{row.name}</Link> },
    textColumn("curve", "Curva", (row) => row.curve),
    numberColumn("stock", "Estoque", (row) => row.stock, quantity),
    numberColumn("minimum", "Mínimo", (row) => row.minimum, quantity),
    numberColumn("maximum", "Máximo", (row) => row.maximum, quantity),
    editable("facing"),
    until("facing"),
    editable("financing"),
    until("financing"),
    textColumn("changed", "Alterado", (row) => (drafts[row.id] ? "Sim" : "")),
    textColumn("department", "Departamento", (row) => row.department),
    textColumn("category", "Categoria", (row) => row.category),
    textColumn("subcategory", "Subcategoria", (row) => row.subcategory),
    textColumn("locked", "Mín. e máx. travados", (row) => (row.locked ? "Sim" : ""), { hidden: true }),
  ];
}

/** Lista para alterar o faceamento e o financiamento de vários produtos; grava tudo de uma vez. */
export function ShelfTable({ branchId, userId, list, view }: { branchId: string; userId: string; list: ShelfList; view: string }) {
  const [drafts, setDrafts] = useState<ShelfDrafts>({});
  const [selected, setSelected] = useState<Set<string>>(() => new Set());
  const [bulk, setBulk] = useState({ facing: "", financing: "" });
  const [message, setMessage] = useState<string | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();
  const columns = useMemo(() => shelfColumns(list.canManage, drafts, setDrafts), [list.canManage, drafts]);

  const changed = Object.keys(drafts).length;
  const marked = list.products.filter((row) => selected.has(row.id));
  const begin = () => {
    setProblem(null);
    setMessage(null);
    setError(undefined);
  };
  const apply = () => {
    begin();
    const fields = (["facing", "financing"] as const).filter((field) => bulk[field].trim() !== "");
    const bad = fields.map((field) => fieldProblem(bulk[field])).find((found) => found !== null);
    if (bad) return setProblem(bad);
    setDrafts((previous) => fields.reduce((next, field) => setField(next, marked, field, bulk[field].trim()), previous));
  };
  const save = () => {
    begin();
    const found = shelfItems(drafts);
    if ("problem" in found) return setProblem(found.problem);
    startTransition(async () => {
      const response = await saveStockShelf(branchId, found.items);
      if (!response.ok) return setError(response.error);
      setDrafts({});
      setSelected(new Set());
      setMessage(found.items.length === 1 ? "Gravado em 1 produto." : `Gravado em ${found.items.length} produtos.`);
    });
  };

  return (
    <>
      {list.canManage && (
        <section className={base.card}>
          <div className={base.inline}>
            {(["facing", "financing"] as const).map((field) => (
              <label key={field}>
                {FIELD_LABELS[field]} dos marcados
                <input inputMode="numeric" maxLength={7} size={8} value={bulk[field]} onChange={(event) => setBulk((previous) => ({ ...previous, [field]: event.target.value }))} />
              </label>
            ))}
            <button type="button" disabled={pending || marked.length === 0 || (!bulk.facing.trim() && !bulk.financing.trim())} onClick={apply}>
              Aplicar aos marcados ({marked.length})
            </button>
            <button type="button" disabled={pending || changed === 0} onClick={save}>
              {pending ? "Gravando..." : `Gravar alterações (${changed})`}
            </button>
            {changed > 0 && (
              <button type="button" disabled={pending} onClick={() => setDrafts({})}>
                Desfazer
              </button>
            )}
          </div>
          <p className={base.hint}>Digite na lista ou marque os produtos e aplique um valor. O campo vazio não muda nada nos marcados. Nada é gravado antes do botão Gravar.</p>
          {problem && (
            <p className={base.error} role="alert">
              {problem}
            </p>
          )}
          {message && (
            <p className={base.success} role="status">
              {message}
            </p>
          )}
          <ErrorNotice error={error} />
        </section>
      )}
      {list.total > list.products.length && (
        <p className={base.hint}>
          Mostrando os {quantity(list.products.length)} primeiros de {quantity(list.total)} produtos, por nome. Use a busca ou a categoria para achar os demais.
        </p>
      )}
      <DataTable
        rows={list.products}
        columns={columns}
        storageKey={`suri.tabela.faceamento.${userId}`}
        rowKey={(row) => row.id}
        defaultSort={{ id: "name", desc: false }}
        resetKey={view}
        itemLabel={["produto", "produtos"]}
        emptyText="Nenhum produto com esses filtros."
        selection={list.canManage ? { selected, onChange: setSelected, label: (row) => row.name } : undefined}
      />
    </>
  );
}
