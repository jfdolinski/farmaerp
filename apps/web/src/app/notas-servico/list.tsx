"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { competenceText, dayText, documentText, ISS_WITHHOLDING_LABELS, moneyText, SERVICE_STATUS_LABELS } from "./format";

export interface ServiceInvoiceRow {
  id: string;
  branch_name: string;
  number: string;
  issued_at: string;
  competence: string;
  provider_document: string | null;
  provider_name: string;
  description: string;
  service_value: string;
  iss_value: string;
  iss_withholding: number | null;
  total_withheld: string;
  net_value: string;
  status: string;
}

const statusText = (row: ServiceInvoiceRow) => SERVICE_STATUS_LABELS[row.status] ?? row.status;
const money = (id: string, label: string, value: (row: ServiceInvoiceRow) => string, hidden = false): DataTableColumn<ServiceInvoiceRow> => ({
  id,
  label,
  numeric: true,
  hidden,
  text: (row) => moneyText(value(row)),
  sort: (row) => Number(value(row)),
});

const COLUMNS: DataTableColumn<ServiceInvoiceRow>[] = [
  {
    id: "number",
    label: "Nota",
    text: (row) => row.number,
    sort: (row) => Number(row.number) || row.number,
    render: (row) => <Link href={`/notas-servico/${row.id}`}>{row.number}</Link>,
  },
  { id: "provider", label: "Prestador", text: (row) => row.provider_name, sort: (row) => row.provider_name },
  { id: "provider_document", label: "CNPJ ou CPF", text: (row) => documentText(row.provider_document), sort: (row) => row.provider_document ?? "" },
  { id: "branch", label: "Filial", text: (row) => row.branch_name, sort: (row) => row.branch_name },
  { id: "competence", label: "Competência", text: (row) => competenceText(row.competence), sort: (row) => row.competence },
  { id: "issued_at", label: "Emissão", hidden: true, text: (row) => dayText(row.issued_at.slice(0, 10)), sort: (row) => row.issued_at },
  { id: "description", label: "Descrição", hidden: true, text: (row) => row.description, sort: (row) => row.description },
  money("service_value", "Serviço", (row) => row.service_value),
  {
    id: "iss_withholding",
    label: "ISS",
    text: (row) => (row.iss_withholding === null ? "" : (ISS_WITHHOLDING_LABELS[row.iss_withholding] ?? "")),
    sort: (row) => row.iss_withholding ?? -1,
  },
  money("iss_value", "Valor do ISS", (row) => row.iss_value, true),
  money("total_withheld", "Retenções", (row) => row.total_withheld, true),
  money("net_value", "Valor líquido", (row) => row.net_value),
  {
    id: "status",
    label: "Situação",
    text: statusText,
    sort: statusText,
    render: (row) => <span className={row.status === "active" ? undefined : styles.warning}>{statusText(row)}</span>,
  },
];

/** As notas de serviço na tabela padrão. */
export function ServiceInvoiceTable({ rows, userId, resetKey }: { rows: ServiceInvoiceRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.notas-servico.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "competence", desc: true }}
      resetKey={resetKey}
      itemLabel={["nota", "notas"]}
      emptyText="Nenhuma nota de serviço neste período."
    />
  );
}
