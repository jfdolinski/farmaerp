"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { numberColumn, textColumn } from "../shell/data-table-columns";
import { kindLabel, kindNfce, percentText, receiptPrintLabel } from "./kinds";
import { type BranchOption, PaymentFormEditor, type PaymentFormRow } from "./ui";

/** As formas de pagamento na tabela padrão; `keep` são os filtros que seguem para o histórico. */
export function PaymentFormTable({
  rows,
  branches,
  canManage,
  keep,
  userId,
}: {
  rows: PaymentFormRow[];
  branches: BranchOption[];
  canManage: boolean;
  keep: string;
  userId: string;
}) {
  const columns: DataTableColumn<PaymentFormRow>[] = [
    numberColumn("position", "Ordem", (row) => row.position),
    textColumn("name", "Nome no caixa", (row) => row.name),
    textColumn("used", "Uso", (row) => (row.used ? "Já usada em vendas" : "Ainda não usada"), { hidden: true }),
    textColumn("kind", "Tipo", (row) => kindLabel(row.kind)),
    textColumn("pix", "QR Code Pix", (row) => (row.pix.length > 0 ? "Sim" : "")),
    textColumn("nfce", "NFC-e", (row) => String(kindNfce(row.kind))),
    textColumn("brand", "Bandeira", (row) => row.card_brand),
    textColumn("authorization", "Autorização", (row) => (row.asks_authorization ? "Pede" : "")),
    textColumn("receipt_print", "Impressão do cupom", (row) => receiptPrintLabel(row.receipt_print)),
    textColumn("check_coupon", "Cupom de conferência", (row) => (row.auto_print_check_coupon ? "Imprime" : "")),
    textColumn("cash_closing", "Fechamento do caixa", (row) => (row.in_cash_closing ? "Faz parte" : "Fora")),
    numberColumn("fee", "Taxa", (row) => row.fee_percent, (value) => `${percentText(value)}%`),
    numberColumn("settlement_days", "Dias para receber", (row) => row.settlement_days),
    textColumn("status", "Situação", (row) => (row.active ? "Ativa" : "Inativa")),
    ...(canManage
      ? [
          {
            id: "actions",
            label: "Ações",
            text: () => "",
            sort: () => 0,
            render: (row: PaymentFormRow) => (
              <>
                <details>
                  <summary>Editar</summary>
                  <PaymentFormEditor row={row} branches={branches} />
                </details>
                <Link href={`/formas-pagamento?${keep}historico=${row.id}`}>Histórico</Link>
              </>
            ),
          },
        ]
      : []),
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.formas-pagamento.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "position", desc: false }}
      resetKey={keep}
      itemLabel={["forma", "formas"]}
      emptyText="Nenhuma forma de pagamento."
    />
  );
}
