"use client";

import { useMemo } from "react";
import { AUTH_MODE_LABELS } from "../entradas-pdv/labels";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { dateTimeText } from "../vendas/labels";
import { userCode } from "./format";
import {
  type BranchOption,
  EditUser,
  PdvAuthMode,
  PdvPin,
  RevokeFace,
  type RoleOption,
  SalesCode,
  TemporaryPassword,
  UserBranches,
  UserRoles,
  type UserRow,
} from "./ui";

export interface UserPermissions {
  manage: boolean;
  assign: boolean;
  reset: boolean;
}

/** Os usuários na tabela padrão; [currentUserId] é quem está vendo (pode tirar o próprio rosto). */
export function UserTable({
  rows,
  currentUserId,
  branches,
  roles,
  permissions,
}: {
  rows: UserRow[];
  currentUserId: string;
  branches: BranchOption[];
  roles: RoleOption[];
  permissions: UserPermissions;
}) {
  const columns = useMemo<DataTableColumn<UserRow>[]>(() => {
    const branchName = new Map(branches.map((branch) => [branch.id, branch.name]));
    const roleText = (role: UserRow["roles"][number]) => `${role.name}${role.branch_id ? ` · ${branchName.get(role.branch_id) ?? "Filial"}` : ""}`;
    const faceText = (row: UserRow) =>
      row.face_enrolled_at
        ? `Rosto cadastrado em ${dateTimeText(row.face_enrolled_at)}${row.face_enrolled_by_name ? ` por ${row.face_enrolled_by_name}` : ""}`
        : "Sem rosto cadastrado";
    return [
      {
        ...textColumn<UserRow>("code", "Código", (row) => userCode(row)),
        sort: (row) => Number(userCode(row)) || 0,
        render: (row) => (
          <>
            {userCode(row)}
            {row.sales_code && <small>Sequencial {row.code}</small>}
          </>
        ),
      },
      {
        ...textColumn<UserRow>("name", "Nome", (row) => [row.name, row.email].filter(Boolean).join(" ")),
        sort: (row) => row.name,
        render: (row) => (
          <>
            <strong>{row.name}</strong>
            <small>{row.email ?? "Sem e-mail"}</small>
            <small>PDV: {AUTH_MODE_LABELS[row.pdv_auth_mode] ?? row.pdv_auth_mode}</small>
            <small>{faceText(row)}</small>
          </>
        ),
      },
      textColumn("email", "E-mail", (row) => row.email, { hidden: true }),
      {
        ...textColumn<UserRow>("roles", "Perfis", (row) => row.roles.map(roleText).join(", ")),
        render: (row) => (
          <>
            {row.roles.length === 0 && "Nenhum"}
            {row.roles.map((role) => (
              <small key={role.id}>{roleText(role)}</small>
            ))}
          </>
        ),
      },
      {
        ...textColumn<UserRow>("status", "Situação", (row) => `${row.is_active ? "Ativo" : "Inativo"} ${row.has_access ? "Acessa a retaguarda" : "Sem acesso à retaguarda"}`),
        sort: (row) => (row.is_active ? 0 : 1),
        render: (row) => (
          <>
            <span className={`${styles.badge} ${row.is_active ? styles.active : styles.offline}`}>{row.is_active ? "Ativo" : "Inativo"}</span>
            <small>{row.has_access ? "Acessa a retaguarda" : "Sem acesso à retaguarda"}</small>
          </>
        ),
      },
      textColumn("branches", "Filiais", (row) => row.branch_ids.map((id) => branchName.get(id) ?? "Filial").join(", ") || "Nenhuma"),
      {
        id: "actions",
        label: "Ações",
        text: () => "",
        sort: () => 0,
        render: (row) => (
          <div className={styles.actions}>
            {permissions.manage && <EditUser user={row} />}
            {permissions.manage && <UserBranches user={row} branches={branches} />}
            {permissions.assign && <UserRoles user={row} roles={roles} branches={branches} branchName={Object.fromEntries(branchName)} />}
            {permissions.reset && row.is_active && <TemporaryPassword user={row} />}
            {permissions.manage && row.is_active && <SalesCode user={row} />}
            {permissions.reset && row.is_active && <PdvPin user={row} />}
            {permissions.reset && row.is_active && <PdvAuthMode user={row} />}
            {row.face_enrolled_at && (permissions.reset || row.id === currentUserId) && <RevokeFace user={row} />}
          </div>
        ),
      },
    ];
  }, [branches, roles, permissions, currentUserId]);
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.usuarios.${currentUserId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "name", desc: false }}
      itemLabel={["usuário", "usuários"]}
      emptyText="Nenhum usuário."
    />
  );
}

export interface PlatformAccessRow {
  id: string;
  user_name: string;
  started_at: string;
  ended_at: string | null;
  can_change: boolean;
  reason: string | null;
}

const ACCESS_COLUMNS: DataTableColumn<PlatformAccessRow>[] = [
  textColumn("who", "Quem", (row) => row.user_name),
  {
    ...textColumn<PlatformAccessRow>("mode", "Para", (row) => [row.can_change ? "Alterar" : "Só ver", row.reason].filter(Boolean).join(" ")),
    render: (row) => (
      <>
        {row.can_change ? "Alterar" : "Só ver"}
        {row.reason && <small>{row.reason}</small>}
      </>
    ),
  },
  dateColumn("started_at", "Entrou", (row) => row.started_at, dateTimeText),
  { ...dateColumn<PlatformAccessRow>("ended_at", "Saiu", (row) => row.ended_at, dateTimeText), text: (row) => (row.ended_at ? dateTimeText(row.ended_at) : "Vendo agora") },
];

/** Os acessos da plataforma a este cliente na tabela padrão. */
export function AccessTable({ rows, userId }: { rows: PlatformAccessRow[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={ACCESS_COLUMNS}
      storageKey={`suri.tabela.acessos-da-plataforma.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "started_at", desc: true }}
      itemLabel={["acesso", "acessos"]}
      emptyText="Nenhum acesso."
    />
  );
}
