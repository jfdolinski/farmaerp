"use client";

import Link from "next/link";
import { useMemo } from "react";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import { ProfessionalForm, type ProfessionalRow } from "./ui";

const registry = (row: ProfessionalRow) => `${row.council} ${row.registration}/${row.state}`;

/** Os profissionais da saúde na tabela padrão; [query] são os filtros da tela, para o link dos pacientes. */
export function ProfessionalTable({
  rows,
  userId,
  query,
  canSeePatients,
  canManage,
}: {
  rows: ProfessionalRow[];
  userId: string;
  query: string;
  canSeePatients: boolean;
  canManage: boolean;
}) {
  const columns = useMemo<DataTableColumn<ProfessionalRow>[]>(
    () => [
      textColumn("name", "Nome", (row) => row.name),
      textColumn("registry", "Registro", registry),
      textColumn("specialty", "Especialidade", (row) => row.specialty),
      textColumn("status", "Situação", (row) => (row.active ? "Ativo" : "Inativo")),
      ...(canSeePatients
        ? [
            {
              id: "patients",
              label: "Pacientes",
              text: () => "",
              sort: () => 0,
              render: (row: ProfessionalRow) => (
                <Link href={`/profissionais?${new URLSearchParams([...new URLSearchParams(query), ["pacientes", row.id]]).toString()}`}>Pacientes</Link>
              ),
            },
          ]
        : []),
      ...(canManage
        ? [
            {
              id: "actions",
              label: "Ações",
              text: () => "",
              sort: () => 0,
              render: (row: ProfessionalRow) => (
                <details>
                  <summary>Editar</summary>
                  <ProfessionalForm row={row} />
                </details>
              ),
            },
          ]
        : []),
    ],
    [query, canSeePatients, canManage],
  );
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.profissionais.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "name", desc: false }}
      resetKey={query}
      itemLabel={["profissional", "profissionais"]}
      emptyText="Nenhum profissional encontrado."
    />
  );
}

/** Cliente das receitas do profissional (Pacientes). */
export interface PatientRow {
  id: string;
  code: number;
  name: string;
  first_prescribed_at: string;
  last_prescribed_at: string;
  prescriptions: number;
}

const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });

const PATIENT_COLUMNS: DataTableColumn<PatientRow>[] = [
  {
    ...textColumn<PatientRow>("customer", "Cliente", (row) => `${row.code} · ${row.name}`),
    sort: (row) => row.name,
    render: (row) => (
      <Link href={`/clientes/${row.id}?aba=medicos`}>
        {row.code} · {row.name}
      </Link>
    ),
  },
  numberColumn("prescriptions", "Receitas", (row) => row.prescriptions),
  dateColumn("first", "Primeira", (row) => row.first_prescribed_at, day),
  dateColumn("last", "Última", (row) => row.last_prescribed_at, day),
];

/** Os pacientes de um profissional na tabela padrão. */
export function PatientTable({ rows, userId, resetKey }: { rows: PatientRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={PATIENT_COLUMNS}
      storageKey={`suri.tabela.pacientes.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "last", desc: true }}
      resetKey={resetKey}
      itemLabel={["paciente", "pacientes"]}
      emptyText="Nenhum paciente ainda."
    />
  );
}
