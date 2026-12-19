"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText } from "../vendas/labels";

export interface Authorization {
  id: string;
  branch_name: string;
  terminal_name: string;
  program_name: string;
  beneficiary: string;
  external_id: string;
  status: string;
  list_total: number;
  pbm_total: number;
  benefit: number;
  authorized_at: string;
  confirmed_at: string | null;
  sale_number: number | null;
  missing_sale: boolean;
  undo_reason: string | null;
  reversals: {
    kind: "cancel" | "return";
    status: "pending" | "done" | "failed";
    attempts: number;
    last_error: string | null;
    return_code: string | null;
  }[];
  items: { product_name: string; quantity: number; list_price: number; pbm_price: number }[];
}

const STATUS: Record<string, { label: string; style: string }> = {
  authorized: { label: "Aguardando a venda", style: styles.pending },
  confirmed: { label: "Confirmada", style: styles.active },
  undone: { label: "Desfeita", style: styles.offline },
  expired: { label: "Expirada", style: styles.offline },
};
const statusText = (row: Authorization) => STATUS[row.status]?.label ?? row.status;
type Reversal = Authorization["reversals"][number];
const reversalText = (reversal: Reversal) =>
  `Estorno ${reversal.kind === "cancel" ? "do cancelamento" : `da devolução ${reversal.return_code ?? ""}`}: ${
    reversal.status === "done"
      ? "feito no programa"
      : reversal.status === "failed"
        ? `não aceito pelo programa depois de ${reversal.attempts} tentativas (${reversal.last_error ?? "sem motivo"}); acerte com o programa`
        : `pendente, a central tenta de novo sozinha${reversal.attempts > 0 ? ` (${reversal.attempts} tentativa${reversal.attempts > 1 ? "s" : ""})` : ""}`
  }`;
const reversals = (row: Authorization) => row.reversals ?? [];
const failed = (row: Authorization) => row.missing_sale || reversals(row).some((reversal) => reversal.status === "failed");
const notes = (row: Authorization) => [row.missing_sale && "A venda ainda não chegou à central", row.undo_reason, ...reversals(row).map(reversalText)].filter((line): line is string => Boolean(line));

const COLUMNS: DataTableColumn<Authorization>[] = [
  dateColumn("authorized_at", "Quando", (row) => row.authorized_at, dateTimeText),
  textColumn("branch", "Loja", (row) => row.branch_name),
  textColumn("terminal", "Caixa", (row) => row.terminal_name),
  textColumn("program", "Programa", (row) => row.program_name),
  textColumn("external_id", "Autorização", (row) => row.external_id),
  textColumn("beneficiary", "Beneficiário", (row) => row.beneficiary),
  {
    ...textColumn<Authorization>("items", "Itens", (row) => row.items.map((item) => `${item.quantity} × ${item.product_name}`).join("; ")),
    render: (row) =>
      row.items.map((item) => (
        <div key={item.product_name}>
          {item.quantity} × {item.product_name}
        </div>
      )),
  },
  numberColumn("list_total", "Preço normal", (row) => row.list_total, brl),
  numberColumn("pbm_total", "Cliente pagou", (row) => row.pbm_total, brl),
  numberColumn("benefit", "Benefício", (row) => row.benefit, brl),
  { ...textColumn<Authorization>("status", "Situação", statusText), render: (row) => <span className={`${styles.badge} ${STATUS[row.status]?.style ?? ""}`}>{statusText(row)}</span> },
  numberColumn("sale", "Venda", (row) => row.sale_number, (value) => String(value)),
  {
    ...textColumn<Authorization>("notes", "Observações", (row) => notes(row).join(" ")),
    render: (row) => (
      <>
        {row.missing_sale && <div className={styles.warning}>A venda ainda não chegou à central</div>}
        {row.undo_reason && <div className={styles.hint}>{row.undo_reason}</div>}
        {reversals(row).map((reversal, index) => (
          <div key={index} className={reversal.status === "failed" ? styles.warning : styles.hint}>
            {reversalText(reversal)}
          </div>
        ))}
      </>
    ),
  },
];

/** As autorizações de PBM do período na tabela padrão; a que precisa de acerto fica com a linha em outra cor. */
export function AuthorizationTable({ rows, userId, resetKey }: { rows: Authorization[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.pbm-autorizacoes.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "authorized_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["autorização", "autorizações"]}
      emptyText="Nenhuma autorização no período."
      rowTone={(row) => (failed(row) ? "warning" : undefined)}
    />
  );
}
