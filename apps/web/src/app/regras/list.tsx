"use client";

import { useMemo } from "react";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { dayText, levelLabel, STATE_LABELS, valueText } from "./format";
import { EditRuleForm, type RuleRow } from "./ui";

const STATE_STYLES: Record<string, string> = {
  active: styles.active,
  scheduled: styles.pending,
  expired: styles.offline,
  ended: styles.offline,
};

/** As regras de produto na tabela padrão. */
export function RuleTable({ rows, userId, resetKey, canManage }: { rows: RuleRow[]; userId: string; resetKey: string; canManage: boolean }) {
  const columns = useMemo<DataTableColumn<RuleRow>[]>(
    () => [
      textColumn("type", "Tipo", (row) => row.type_name),
      {
        ...textColumn<RuleRow>("target", "Vale para", (row) => [levelLabel(row.level), row.target_name].filter(Boolean).join(" ")),
        render: (row) => (
          <>
            {levelLabel(row.level)}
            {row.target_name && <small>{row.target_name}</small>}
          </>
        ),
      },
      textColumn("branch", "Onde", (row) => (row.branch_id ? row.branch_name : "Rede inteira")),
      {
        id: "value",
        label: "Valor",
        text: (row) => valueText(row.value, row.unit),
        sort: (row) => Number(row.value) || 0,
        render: (row) => (
          <>
            {valueText(row.value, row.unit)}
            {row.priority !== null && <small>Prioridade {row.priority}</small>}
          </>
        ),
      },
      {
        ...dateColumn<RuleRow>("validity", "Validade", (row) => row.valid_from, dayText),
        text: (row) => `${dayText(row.valid_from)} ${row.valid_to ? `até ${dayText(row.valid_to)}` : "Sem data final"}`,
        render: (row) => (
          <>
            {dayText(row.valid_from)}
            <small>{row.valid_to ? `até ${dayText(row.valid_to)}` : "Sem data final"}</small>
          </>
        ),
      },
      {
        ...textColumn<RuleRow>("state", "Situação", (row) => [STATE_LABELS[row.state] ?? row.state, row.reason, row.author && `Por ${row.author}`].filter(Boolean).join(" ")),
        sort: (row) => STATE_LABELS[row.state] ?? row.state,
        render: (row) => (
          <>
            <span className={`${styles.badge} ${STATE_STYLES[row.state] ?? ""}`}>{STATE_LABELS[row.state] ?? row.state}</span>
            {row.reason && <small>{row.reason}</small>}
            {row.author && <small>Por {row.author}</small>}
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
              render: (row: RuleRow) => (row.state !== "ended" ? <EditRuleForm key={row.id} rule={row} /> : null),
            },
          ]
        : []),
    ],
    [canManage],
  );
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.regras.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "type", desc: false }}
      resetKey={resetKey}
      itemLabel={["regra", "regras"]}
      emptyText="Nenhuma regra cadastrada ainda."
    />
  );
}
