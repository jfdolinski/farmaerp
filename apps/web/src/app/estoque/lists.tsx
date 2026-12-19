"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { type BalanceRow, dayText, MOVEMENT_LABELS, quantityText, REVERSIBLE } from "./format";
import { type TransferInfo, TransferNfeCell } from "./transfer-nfe";
import { EditBatchForm, ReverseForm } from "./ui";

const EXPIRING_DAYS = 90;

/** Avisos do lote: exige lote, registro MS diferente do Catálogo. */
const batchNotes = (row: BalanceRow) =>
  [row.needs_batch && "Este produto exige lote: regularize este saldo", row.ms_diverges && `MS diferente do Catálogo (${row.base_ms})`].filter(
    (line): line is string => Boolean(line),
  );
const expiryNote = (row: BalanceRow) =>
  row.is_expired
    ? "Vencido: dê saída como perda"
    : row.days_to_expire !== null && row.days_to_expire <= EXPIRING_DAYS
      ? `Vence em ${row.days_to_expire} dia(s)`
      : "";

/** Os saldos por produto, filial e lote na tabela padrão; o vencido fica com a linha em outra cor. */
export function BalanceTable({ rows, canEditBatch, userId, resetKey }: { rows: BalanceRow[]; canEditBatch: boolean; userId: string; resetKey: string }) {
  const columns: DataTableColumn<BalanceRow>[] = [
    { id: "code", label: "Código", numeric: true, text: (row) => row.product_code, sort: (row) => Number(row.product_code) || 0 },
    {
      id: "product",
      label: "Produto",
      text: (row) => row.product_name,
      sort: (row) => row.product_name,
      render: (row) => <Link href={`/produtos/${row.product_id}`}>{row.product_name}</Link>,
    },
    { id: "branch", label: "Filial", text: (row) => row.branch_name, sort: (row) => row.branch_name },
    {
      id: "batch",
      label: "Lote",
      text: (row) => `${row.batch_number ?? "Sem lote"} ${batchNotes(row).join(" ")}`.trim(),
      sort: (row) => row.batch_number ?? "",
      render: (row) => (
        <>
          {row.batch_number ?? "Sem lote"}
          {batchNotes(row).map((line) => (
            <small key={line} className={styles.warning}>
              {" "}
              {line}
            </small>
          ))}
        </>
      ),
    },
    { id: "batch_barcode", label: "Código do lote", hidden: true, text: (row) => row.batch_barcode ?? "", sort: (row) => row.batch_barcode ?? "" },
    { id: "ms", label: "Registro MS", text: (row) => row.ms_registration ?? "", sort: (row) => row.ms_registration ?? "" },
    {
      id: "expires_on",
      label: "Validade",
      text: (row) => `${dayText(row.expires_on)} ${expiryNote(row)}`.trim(),
      sort: (row) => row.expires_on ?? "9999",
      render: (row) => (
        <>
          {dayText(row.expires_on)}
          {expiryNote(row) && <small className={styles.warning}> {expiryNote(row)}</small>}
        </>
      ),
    },
    { id: "quantity", label: "Saldo", numeric: true, text: (row) => quantityText(row.quantity), sort: (row) => Number(row.quantity) },
    ...(canEditBatch
      ? [
          {
            id: "actions",
            label: "Ações",
            text: () => "",
            sort: (row: BalanceRow) => (row.batch_id ? 0 : 1),
            render: (row: BalanceRow) => (row.batch_id ? <EditBatchForm key={row.batch_id} row={row} /> : null),
          },
        ]
      : []),
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.estoque-saldos.${userId}`}
      rowKey={(row) => row.balance_id}
      defaultSort={{ id: "product", desc: false }}
      resetKey={resetKey}
      itemLabel={["saldo", "saldos"]}
      emptyText="Nenhum saldo encontrado."
      rowTone={(row) => (row.is_expired ? "warning" : undefined)}
    />
  );
}

export interface MovementRow {
  id: string;
  branch_name: string;
  product_code: string;
  product_name: string;
  batch_number: string | null;
  movement_type: string;
  quantity: string;
  reason: string | null;
  reversal_of: string | null;
  reversed: boolean;
  fefo_override: boolean;
  occurred_at: string;
  author: string | null;
  /** Saída de transferência: a NF-e que a acompanha. */
  transfer?: TransferInfo;
}

const moment = (value: string) => new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });
const typeText = (row: MovementRow) => MOVEMENT_LABELS[row.movement_type] ?? row.movement_type;
const typeNotes = (row: MovementRow) => [row.reversal_of && "Estorno", row.reversed && "Estornada"].filter((line): line is string => Boolean(line));

/** As últimas movimentações na tabela padrão. */
export function MovementTable({ rows, canAdjust, userId }: { rows: MovementRow[]; canAdjust: boolean; userId: string }) {
  const hasTransfers = rows.some((row) => row.transfer);
  const columns: DataTableColumn<MovementRow>[] = [
    { id: "occurred_at", label: "Quando", text: (row) => moment(row.occurred_at), sort: (row) => row.occurred_at },
    { id: "code", label: "Código", numeric: true, hidden: true, text: (row) => row.product_code, sort: (row) => Number(row.product_code) || 0 },
    { id: "product", label: "Produto", text: (row) => row.product_name, sort: (row) => row.product_name },
    { id: "batch", label: "Lote", text: (row) => row.batch_number ?? "", sort: (row) => row.batch_number ?? "" },
    { id: "branch", label: "Filial", text: (row) => row.branch_name, sort: (row) => row.branch_name },
    {
      id: "type",
      label: "Tipo",
      text: (row) => `${typeText(row)} ${typeNotes(row).join(" ")} ${row.fefo_override ? "Fora da ordem de vencimento" : ""}`.trim(),
      sort: typeText,
      render: (row) => (
        <>
          {typeText(row)}
          {typeNotes(row).map((line) => (
            <small key={line}> {line}</small>
          ))}
          {row.fefo_override && <small className={styles.warning}> Fora da ordem de vencimento</small>}
        </>
      ),
    },
    { id: "quantity", label: "Quantidade", numeric: true, text: (row) => quantityText(row.quantity), sort: (row) => Number(row.quantity) },
    { id: "reason", label: "Motivo", text: (row) => row.reason ?? "", sort: (row) => row.reason ?? "" },
    { id: "author", label: "Por", text: (row) => row.author ?? "", sort: (row) => row.author ?? "" },
    ...(hasTransfers
      ? [
          {
            id: "transfer",
            label: "NF-e de transferência",
            text: () => "",
            sort: (row: MovementRow) => (row.transfer ? 0 : 1),
            render: (row: MovementRow) => (row.transfer ? <TransferNfeCell transfer={row.transfer} reversed={row.reversed} /> : null),
          },
        ]
      : []),
    ...(canAdjust
      ? [
          {
            id: "actions",
            label: "Ações",
            text: () => "",
            sort: () => 0,
            render: (row: MovementRow) => (REVERSIBLE.includes(row.movement_type) && !row.reversed && !row.reversal_of ? <ReverseForm key={row.id} id={row.id} /> : null),
          },
        ]
      : []),
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.estoque-movimentacoes.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "occurred_at", desc: true }}
      itemLabel={["movimentação", "movimentações"]}
      emptyText="Nenhuma movimentação ainda."
    />
  );
}
