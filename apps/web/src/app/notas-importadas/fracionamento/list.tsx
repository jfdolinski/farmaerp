"use client";

import Link from "next/link";
import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../../error-notice";
import { costText, quantityText } from "../../notas/format";
import { DataTable, type DataTableColumn } from "../../shell/data-table";
import { numberColumn, textColumn } from "../../shell/data-table-columns";
import { ReasonInput } from "../../shell/reason-input";
import styles from "../../terminais/page.module.css";
import { reprocessFractions } from "./actions";

export interface FractionRow {
  link_id: string;
  branch_id: string;
  branch_name: string;
  supplier_name: string;
  supplier_code: string;
  product_id: string;
  product_code: number;
  product_name: string;
  /** O de hoje, no vínculo com o fornecedor. */
  fraction: number;
  /** Os que as notas usaram (podem ser diferentes entre elas). */
  fraction_min: number;
  fraction_max: number;
  notes: number;
  /** Itens cujo saldo já foi contado ou ajustado depois da nota: só o custo muda. */
  checked_items: number;
  stock_change: number;
  stock_now: number;
  cost_before: number | null;
  cost_after: number | null;
}

const keyOf = (row: FractionRow) => `${row.link_id}:${row.branch_id}`;
const usedText = (row: FractionRow) =>
  row.fraction_min === row.fraction_max
    ? quantityText(row.fraction_min)
    : `${quantityText(row.fraction_min)} a ${quantityText(row.fraction_max)}`;
const stockText = (row: FractionRow) =>
  row.stock_change === 0
    ? `${quantityText(row.stock_now)}${row.checked_items > 0 ? " (já contado, não muda)" : ""}`
    : `${quantityText(row.stock_now)} → ${quantityText(row.stock_now + row.stock_change)}${row.checked_items > 0 ? " (parte já contada)" : ""}`;
const costChange = (row: FractionRow) =>
  row.cost_before === null ? "Sem custo na nota" : `${costText(row.cost_before)} → ${costText(row.cost_after)}`;

const COLUMNS: DataTableColumn<FractionRow>[] = [
  {
    ...textColumn<FractionRow>("product", "Produto", (row) => `${row.product_code} · ${row.product_name}`),
    render: (row) => (
      <Link href={`/produtos/${row.product_id}`}>
        {row.product_code} · {row.product_name}
      </Link>
    ),
  },
  textColumn("supplier", "Fornecedor", (row) => row.supplier_name),
  textColumn("supplier_code", "Código do fornecedor", (row) => row.supplier_code),
  textColumn("branch", "Filial", (row) => row.branch_name),
  numberColumn("notes", "Notas", (row) => row.notes),
  { id: "used", label: "Fracionamento usado", numeric: true, text: usedText, sort: (row) => row.fraction_max },
  numberColumn("fraction", "Fracionamento certo", (row) => row.fraction, quantityText),
  { id: "stock", label: "Estoque", numeric: true, text: stockText, sort: (row) => row.stock_change },
  { id: "cost", label: "Custo por unidade", numeric: true, text: costChange, sort: (row) => row.cost_before ?? 0 },
];

/** Prévia do que muda em cada produto; a pessoa marca os que quer, diz o motivo e reprocessa. */
export function FractionTable({ rows, userId }: { rows: FractionRow[]; userId: string }) {
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [reason, setReason] = useState("");
  const [error, setError] = useState<ApiError | undefined>();
  const [notice, setNotice] = useState<string | null>(null);
  const [pending, start] = useTransition();

  const marked = rows.filter((row) => selected.has(keyOf(row)));
  const negative = marked.filter((row) => row.stock_change < 0 && row.stock_now + row.stock_change < 0).length;
  const run = () => {
    setError(undefined);
    setNotice(null);
    start(async () => {
      const answer = await reprocessFractions(
        marked.map((row) => ({ linkId: row.link_id, branchId: row.branch_id, fraction: row.fraction })),
        reason,
      );
      if (answer.error) {
        setError(answer.error);
        return;
      }
      setSelected(new Set());
      setNotice(answer.notice ?? null);
    });
  };

  return (
    <>
      <ErrorNotice error={error} />
      {notice && (
        <p className={styles.success} role="status">
          {notice}
        </p>
      )}
      <DataTable
        rows={rows}
        columns={COLUMNS}
        storageKey={`suri.tabela.notas-importadas-fracionamento.${userId}`}
        rowKey={keyOf}
        defaultSort={{ id: "product", desc: false }}
        itemLabel={["produto", "produtos"]}
        emptyText="Nenhuma nota importada para corrigir: todas batem com o fracionamento do fornecedor."
        selection={{
          selected: new Set(marked.map(keyOf)),
          onChange: setSelected,
          canSelect: () => !pending,
          label: (row) => `${row.product_name} em ${row.branch_name}`,
        }}
      />
      {marked.length > 0 && (
        <form
          className={styles.stack}
          onSubmit={(event) => {
            event.preventDefault();
            run();
          }}
        >
          {negative > 0 && (
            <p className={styles.warning}>
              {negative === 1 ? "1 produto marcado fica" : `${negative} produtos marcados ficam`} com o estoque negativo.
            </p>
          )}
          <label>
            Motivo
            <ReasonInput place="purchase.imported_fraction" required size={50} disabled={pending} onValue={setReason} />
          </label>
          <div className={styles.actions}>
            <button type="submit" disabled={pending}>
              {pending ? "Reprocessando..." : `Reprocessar (${marked.length})`}
            </button>
          </div>
        </form>
      )}
    </>
  );
}
