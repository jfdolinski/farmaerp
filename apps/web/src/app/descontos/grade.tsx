"use client";

import Link from "next/link";
import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { dayText, levelLabel } from "../regras/format";
import { endDiscounts } from "./actions";
import { ExtendDialog } from "./extend-dialog";
import own from "./extension.module.css";
import { DiscountRow, discountText, groupingText, kindLabel, lastValidDay, ncmText, shortDay, STACKING_LABELS, STATUS_LABELS } from "./format";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";

const STATUS_STYLES: Record<string, string> = {
  active: styles.active,
  scheduled: styles.pending,
  expired: styles.offline,
  ended: styles.offline,
};

const targetText = (row: DiscountRow) =>
  row.product_id ? (row.product_name ?? "") : row.level === "store_default" ? "Todos os produtos" : [levelLabel(row.level), row.target_name].filter(Boolean).join(" ");
const validityText = (row: DiscountRow) => `${dayText(row.valid_from)} ${row.valid_to ? `até ${shortDay(lastValidDay(row.valid_to))}` : "· sem data final"}`;
const extensionText = (row: DiscountRow) =>
  row.extension
    ? `Prorrogado em ${dayText(row.extension.at)}${row.extension.user_name ? ` por ${row.extension.user_name}` : ""} (ia até ${shortDay(lastValidDay(row.extension.previous_end))})`
    : null;
const canEnd = (row: DiscountRow) => row.status !== "ended";
/** Sem data final não há o que prorrogar. */
const canExtend = (row: DiscountRow) => canEnd(row) && row.valid_to !== null;

/** Os descontos na tabela padrão: dados do produto, seleção de várias linhas e exclusão em lote. */
export function DiscountGrid({ rows, canManage, userId, resetKey }: { rows: DiscountRow[]; canManage: boolean; userId: string; resetKey: string }) {
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [error, setError] = useState<ApiError | undefined>();
  const [done, setDone] = useState("");
  const [pending, start] = useTransition();
  const [extending, setExtending] = useState<DiscountRow[]>([]);

  // Só o que ainda não foi excluído pode ser marcado; a seleção vale para as linhas que estão na tela.
  const marked = rows.filter((row) => canEnd(row) && selected.has(row.id)).map((row) => row.id);
  const markedSet = new Set(marked);
  const extendable = rows.filter((row) => canExtend(row) && selected.has(row.id));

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

  const openExtension = (list: DiscountRow[]) => {
    setError(undefined);
    setDone("");
    setExtending(list);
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
      text: (row) => [validityText(row), extensionText(row), row.reason].filter(Boolean).join(" "),
      render: (row) => (
        <>
          {validityText(row)}
          {row.extension && <small>{extensionText(row)}</small>}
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
                <span className={own.rowActions}>
                  {canExtend(row) && (
                    <button type="button" disabled={pending} onClick={() => openExtension([row])}>
                      Prorrogar
                    </button>
                  )}
                  <button type="button" className={styles.danger} disabled={pending} onClick={() => remove([row.id], `Excluir o desconto "${row.name}"?`)}>
                    Excluir
                  </button>
                </span>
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
            <>
            <button
              type="button"
              disabled={pending || extendable.length === 0}
              title={extendable.length === 0 ? "Marque na primeira coluna os descontos com data final para prorrogar vários de uma vez." : undefined}
              onClick={() => openExtension(extendable)}
            >
              Prorrogar selecionados{extendable.length > 0 && ` (${extendable.length})`}
            </button>
            <button
              type="button"
              className={styles.danger}
              disabled={pending || marked.length === 0}
              title={marked.length === 0 ? "Marque as linhas na primeira coluna para excluir várias de uma vez." : undefined}
              onClick={() => remove(marked, marked.length === 1 ? "Excluir o desconto selecionado?" : `Excluir os ${marked.length} descontos selecionados?`)}
            >
              Excluir selecionados{marked.length > 0 && ` (${marked.length})`}
            </button>
            </>
          ) : undefined
        }
      />
      {extending.length > 0 && (
        <ExtendDialog
          rows={extending}
          withoutEnd={extending.length > 1 ? marked.length - extendable.length : 0}
          target={targetText}
          onClose={() => setExtending([])}
          onDone={(message) => {
            setSelected(new Set());
            setDone(message);
          }}
        />
      )}
    </>
  );
}
