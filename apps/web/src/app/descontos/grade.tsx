"use client";

import Link from "next/link";
import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { dayText, levelLabel } from "../regras/format";
import { endDiscounts } from "./actions";
import { DiscountRow, discountText, groupingText, kindLabel, ncmText, STACKING_LABELS, STATUS_LABELS } from "./format";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";

const STATUS_STYLES: Record<string, string> = {
  active: styles.active,
  scheduled: styles.pending,
  expired: styles.offline,
  ended: styles.offline,
};

/** A promoção importada acaba à meia-noite depois do último dia: mostra o último dia, como na planilha. */
const lastDay = (row: DiscountRow) =>
  row.promo_price !== null && row.valid_to ? new Date(Date.parse(row.valid_to) - 1).toISOString() : row.valid_to;

const targetText = (row: DiscountRow) =>
  row.product_id ? (row.product_name ?? "") : row.level === "store_default" ? "Todos os produtos" : [levelLabel(row.level), row.target_name].filter(Boolean).join(" ");
const validityText = (row: DiscountRow) => `${dayText(row.valid_from)} ${row.valid_to ? `até ${dayText(lastDay(row))}` : "· sem data final"}`;
const canEnd = (row: DiscountRow) => row.status !== "ended";

/** Os descontos na tabela padrão: dados do produto, seleção de várias linhas e exclusão em lote. */
export function DiscountGrid({ rows, canManage, userId, resetKey }: { rows: DiscountRow[]; canManage: boolean; userId: string; resetKey: string }) {
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [error, setError] = useState<ApiError | undefined>();
  const [done, setDone] = useState("");
  const [pending, start] = useTransition();

  // Só o que ainda não foi excluído pode ser marcado; a seleção vale para as linhas que estão na tela.
  const marked = rows.filter((row) => canEnd(row) && selected.has(row.id)).map((row) => row.id);
  const markedSet = new Set(marked);

  const remove = (ids: string[], question: string) => {
    if (!window.confirm(`${question} O desconto para de valer no caixa na hora e continua no histórico (situação "Excluídos").`)) return;
    setError(undefined);
    setDone("");
    start(async () => {
      const result = await endDiscounts(ids);
      if (result.error) {
        setError(result.error);
        return;
      }
      setSelected(new Set());
      setDone(result.ended === 1 ? "1 desconto excluído." : `${result.ended} descontos excluídos.`);
    });
  };

  const columns: DataTableColumn<DiscountRow>[] = [
    {
      ...textColumn<DiscountRow>("name", "Desconto", (row) => row.name),
      render: (row) => (
        <>
          <strong>{row.name}</strong>
          <small>
            {kindLabel(row.kind)} · {STACKING_LABELS[row.stacking] ?? row.stacking}
          </small>
        </>
      ),
    },
    textColumn("kind", "Tipo", (row) => kindLabel(row.kind), { hidden: true }),
    textColumn("stacking", "Acúmulo", (row) => STACKING_LABELS[row.stacking] ?? row.stacking, { hidden: true }),
    textColumn("gives", "Dá", discountText),
    numberColumn("product_code", "Código", (row) => row.product_code, (code) => String(code), { numeric: false }),
    {
      ...textColumn<DiscountRow>("product", "Produto", targetText),
      render: (row) =>
        row.product_id ? (
          <Link href={`/produtos/${row.product_id}`}>{row.product_name}</Link>
        ) : row.level === "store_default" ? (
          "Todos os produtos"
        ) : (
          <>
            {levelLabel(row.level)}
            {row.target_name && <small>{row.target_name}</small>}
          </>
        ),
    },
    textColumn("barcode", "Código de barras", (row) => row.barcode),
    textColumn("manufacturer", "Fabricante", (row) => row.manufacturer),
    textColumn("ncm", "NCM", (row) => ncmText(row.ncm)),
    textColumn("grouping", "Agrupamento", groupingText),
    textColumn("branch", "Filial", (row) => (row.branch_id ? row.branch_name : "Rede inteira")),
    {
      ...textColumn<DiscountRow>("status", "Situação", (row) => STATUS_LABELS[row.status] ?? row.status),
      render: (row) => <span className={`${styles.badge} ${STATUS_STYLES[row.status] ?? ""}`}>{STATUS_LABELS[row.status] ?? row.status}</span>,
    },
    {
      ...dateColumn<DiscountRow>("validity", "Validade", (row) => row.valid_from, (iso) => dayText(iso)),
      text: (row) => [validityText(row), row.reason].filter(Boolean).join(" "),
      render: (row) => (
        <>
          {validityText(row)}
          {row.reason && <small>{row.reason}</small>}
        </>
      ),
    },
    ...(canManage
      ? [
          {
            id: "actions",
            label: "Ações",
            text: () => "",
            sort: () => 0,
            render: (row: DiscountRow) =>
              canEnd(row) ? (
                <button type="button" className={styles.danger} disabled={pending} onClick={() => remove([row.id], `Excluir o desconto "${row.name}"?`)}>
                  Excluir
                </button>
              ) : null,
          },
        ]
      : []),
  ];

  return (
    <>
      <ErrorNotice error={error} />
      <DataTable
        rows={rows}
        columns={columns}
        storageKey={`suri.tabela.descontos.${userId}`}
        rowKey={(row) => row.id}
        defaultSort={{ id: "name", desc: false }}
        resetKey={resetKey}
        itemLabel={["desconto", "descontos"]}
        emptyText="Nenhum desconto com estes filtros."
        selection={canManage ? { selected: markedSet, onChange: setSelected, canSelect: canEnd, label: (row) => row.name } : undefined}
        summary={done || undefined}
        actions={
          canManage ? (
            <button
              type="button"
              className={styles.danger}
              disabled={pending || marked.length === 0}
              title={marked.length === 0 ? "Marque as linhas na primeira coluna para excluir várias de uma vez." : undefined}
              onClick={() => remove(marked, marked.length === 1 ? "Excluir o desconto selecionado?" : `Excluir os ${marked.length} descontos selecionados?`)}
            >
              Excluir selecionados{marked.length > 0 && ` (${marked.length})`}
            </button>
          ) : undefined
        }
      />
    </>
  );
}
