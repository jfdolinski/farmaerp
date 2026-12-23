"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { type OnboardingBranch, progress } from "./logic";

const dayText = (day: string) => day.split("-").reverse().join("/");

function situation(branch: OnboardingBranch): { text: string; order: number; tone: string } {
  const { missing, ending } = progress(branch);
  if (missing > 0) return { text: missing === 1 ? "Falta 1" : `Faltam ${missing}`, order: 0, tone: styles.revoked };
  if (ending > 0) return { text: "Vence em breve", order: 1, tone: styles.pending };
  return { text: "Completa", order: 2, tone: styles.active };
}

const COLUMNS: DataTableColumn<OnboardingBranch>[] = [
  {
    id: "name",
    label: "Filial",
    text: (row) => row.name,
    sort: (row) => row.name,
    render: (row) => <Link href={`/implantacao-de-filiais?filial=${row.id}`}>{row.name}</Link>,
  },
  { id: "company", label: "Empresa", text: (row) => row.company, sort: (row) => row.company },
  { id: "created", label: "Cadastrada em", text: (row) => dayText(row.created_on), sort: (row) => row.created_on },
  {
    id: "expenses",
    label: "Despesas obrigatórias",
    text: (row) => `${progress(row).done} de ${progress(row).total}`,
    sort: (row) => progress(row).done,
  },
  {
    id: "status",
    label: "Situação",
    text: (row) => situation(row).text,
    sort: (row) => situation(row).order,
    render: (row) => <span className={`${styles.badge} ${situation(row).tone}`}>{situation(row).text}</span>,
  },
];

export function BranchTable({ rows, userId }: { rows: OnboardingBranch[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.implantacao-de-filiais.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "status", desc: false }}
      itemLabel={["filial", "filiais"]}
      emptyText="Nenhuma filial."
    />
  );
}
