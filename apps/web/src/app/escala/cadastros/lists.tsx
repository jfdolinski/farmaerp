"use client";

import { useMemo } from "react";
import { DataTable, type DataTableColumn } from "../../shell/data-table";
import { textColumn } from "../../shell/data-table-columns";
import styles from "../../terminais/page.module.css";
import { periodLabel, type ScheduleConfig, type SchedulePerson, type Shift, shiftText } from "../format";
import { PersonForm, ShiftForm } from "../ui";

/** Os turnos da filial na tabela padrão. */
export function ShiftTable({ data, userId }: { data: ScheduleConfig; userId: string }) {
  const columns = useMemo<DataTableColumn<Shift>[]>(
    () => [
      textColumn("role", "Perfil", (shift) => shift.role_name),
      {
        ...textColumn<Shift>("name", "Turno", (shift) => `${shift.name}${shift.is_active ? "" : " Fora de uso"}`),
        sort: (shift) => shift.name,
        render: (shift) => (
          <>
            {shift.name} {!shift.is_active && <span className={`${styles.badge} ${styles.revoked}`}>Fora de uso</span>}
          </>
        ),
      },
      textColumn("period", "Período", (shift) => periodLabel(shift.period)),
      { ...textColumn<Shift>("hours", "Horário", shiftText), sort: (shift) => shift.start_time },
      {
        id: "actions",
        label: "Ações",
        text: () => "",
        sort: () => 0,
        render: (shift) => (
          <details className={styles.reason}>
            <summary>Alterar</summary>
            <ShiftForm branchId={data.branch.id} roles={data.roles} overlap={data.setting.overlap_minutes} shift={shift} />
          </details>
        ),
      },
    ],
    [data],
  );
  return (
    <DataTable
      rows={data.shifts}
      columns={columns}
      storageKey={`suri.tabela.escala-turnos.${userId}`}
      rowKey={(shift) => shift.id}
      defaultSort={{ id: "role", desc: false }}
      resetKey={data.branch.id}
      itemLabel={["turno", "turnos"]}
      emptyText="Nenhum turno cadastrado."
    />
  );
}

/** As pessoas da filial (carga semanal e preferência) na tabela padrão. */
export function PersonTable({ data, userId }: { data: ScheduleConfig; userId: string }) {
  const columns = useMemo<DataTableColumn<SchedulePerson>[]>(() => {
    const roleName = new Map(data.roles.map((role) => [role.id, role.name]));
    const roles = (person: SchedulePerson) => person.role_ids.map((id) => roleName.get(id)).filter(Boolean).join(", ");
    return [
      textColumn("name", "Pessoa", (person) => person.name),
      { ...textColumn<SchedulePerson>("roles", "Perfis na filial", roles), render: (person) => roles(person) || <span className={styles.hint}>sem perfil</span> },
      {
        id: "load",
        label: "Carga e preferência",
        text: (person) => periodLabel(person.preferred_period),
        sort: (person) => person.weekly_minutes ?? 0,
        render: (person) => (
          <PersonForm key={`${person.user_id}-${person.weekly_minutes}-${person.preferred_period}`} branchId={data.branch.id} person={person} />
        ),
      },
    ];
  }, [data]);
  return (
    <DataTable
      rows={data.people}
      columns={columns}
      storageKey={`suri.tabela.escala-pessoas.${userId}`}
      rowKey={(person) => person.user_id}
      defaultSort={{ id: "name", desc: false }}
      resetKey={data.branch.id}
      itemLabel={["pessoa", "pessoas"]}
      emptyText="Nenhuma pessoa nesta filial."
    />
  );
}
