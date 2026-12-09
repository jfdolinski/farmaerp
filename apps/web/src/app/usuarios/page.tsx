import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import {
  BranchOption,
  CreateUserForm,
  EditUser,
  RoleOption,
  PdvAuthMode,
  RevokeFace,
  PdvPin,
  SalesCode,
  TemporaryPassword,
  UserBranches,
  UserRoles,
  UserRow,
} from "./ui";
import { userCode } from "./format";
import { AUTH_MODE_LABELS } from "../entradas-pdv/labels";
import { dateTimeText } from "../vendas/labels";
import styles from "../terminais/page.module.css";
import { NewEntry } from "../shell/new-entry";

export const metadata: Metadata = { title: "Usuários · Suri" };

interface PlatformAccessRow {
  id: string;
  user_name: string;
  started_at: string;
  ended_at: string | null;
  can_change: boolean;
  reason: string | null;
}

export default function UsersPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando usuários...</p>}>
        <UsersContent />
      </Suspense>
    </main>
  );
}

async function UsersContent() {
  const user = await requireUser("/usuarios");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando usuários...</p>}>
      <UsersData user={user} />
    </Shell>
  );
}

async function UsersData({ user }: { user: CurrentUser }) {
  const canManage = can(user, "users.manage");
  const canAssign = can(user, "roles.assign");
  const canReset = can(user, "users.reset_password");

  if (!can(user, "users.view") && !canManage) {
    return (
      <>
        <h1>Usuários</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os usuários.</p>
        </section>
      </>
    );
  }

  const [users, branches, roles, access] = await Promise.all([
    apiFetch<UserRow[]>("/admin/users"),
    apiFetch<BranchOption[]>("/admin/branches"),
    apiFetch<RoleOption[]>("/admin/roles"),
    apiFetch<PlatformAccessRow[]>("/admin/platform-access"),
  ]);
  if (!users.ok) redirectIfNeeded(users.error, "/usuarios");

  const branchList = branches.ok ? branches.data : [];
  const roleList = roles.ok ? roles.data : [];
  const branchName = new Map(branchList.map((branch) => [branch.id, branch.name]));

  return (
    <>
      <h1>Usuários</h1>
      {canManage && <NewEntry label="Novo usuário"><CreateUserForm /></NewEntry>}
      <section className={styles.card}>
        <h2>Usuários</h2>
        {!users.ok && <ErrorNotice error={users.error} />}
        {users.ok && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Código</th>
                  <th>Nome</th>
                  <th>Perfis</th>
                  <th>Situação</th>
                  <th>Filiais</th>
                  <th>Ações</th>
                </tr>
              </thead>
              <tbody>
                {users.data.map((row) => (
                  <tr key={row.id}>
                    <td>
                      {userCode(row)}
                      {row.sales_code && <small>Sequencial {row.code}</small>}
                    </td>
                    <td>
                      <strong>{row.name}</strong>
                      <small>{row.email ?? "Sem e-mail"}</small>
                      <small>PDV: {AUTH_MODE_LABELS[row.pdv_auth_mode] ?? row.pdv_auth_mode}</small>
                      <small>
                        {row.face_enrolled_at
                          ? `Rosto cadastrado em ${dateTimeText(row.face_enrolled_at)}${row.face_enrolled_by_name ? ` por ${row.face_enrolled_by_name}` : ""}`
                          : "Sem rosto cadastrado"}
                      </small>
                    </td>
                    <td>
                      {row.roles.length === 0 && "Nenhum"}
                      {row.roles.map((role) => (
                        <small key={role.id}>
                          {role.name}
                          {role.branch_id &&
                            ` · ${branchName.get(role.branch_id) ?? "Filial"}`}
                        </small>
                      ))}
                    </td>
                    <td>
                      <span
                        className={`${styles.badge} ${row.is_active ? styles.active : styles.offline}`}
                      >
                        {row.is_active ? "Ativo" : "Inativo"}
                      </span>
                      <small>
                        {row.has_access ? "Acessa a retaguarda" : "Sem acesso à retaguarda"}
                      </small>
                    </td>
                    <td>
                      {row.branch_ids
                        .map((id) => branchName.get(id) ?? "Filial")
                        .join(", ") || "Nenhuma"}
                    </td>
                    <td className={styles.actions}>
                      {canManage && <EditUser user={row} />}
                      {canManage && <UserBranches user={row} branches={branchList} />}
                      {canAssign && (
                        <UserRoles
                          user={row}
                          roles={roleList}
                          branches={branchList}
                          branchName={Object.fromEntries(branchName)}
                        />
                      )}
                      {canReset && row.is_active && <TemporaryPassword user={row} />}
                      {canManage && row.is_active && <SalesCode user={row} />}
                      {canReset && row.is_active && <PdvPin user={row} />}
                      {canReset && row.is_active && <PdvAuthMode user={row} />}
                      {row.face_enrolled_at && (canReset || row.id === user.userId) && <RevokeFace user={row} />}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
      {access.ok && access.data.length > 0 && (
        <section className={styles.card}>
          <h2>Entradas da plataforma</h2>
          <p className={styles.hint}>
            Cada vez que o administrador do Suri entrou nos dados da sua empresa, só para ver ou para alterar. O que
            ele altera fica no histórico com o nome dele. Notas fiscais e a sua senha ficam fora.
          </p>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Quem</th>
                  <th>Para</th>
                  <th>Entrou</th>
                  <th>Saiu</th>
                </tr>
              </thead>
              <tbody>
                {access.data.map((row) => (
                  <tr key={row.id}>
                    <td>{row.user_name}</td>
                    <td>
                      {row.can_change ? "Alterar" : "Só ver"}
                      {row.reason && <small>{row.reason}</small>}
                    </td>
                    <td>{dateTimeText(row.started_at)}</td>
                    <td>{row.ended_at ? dateTimeText(row.ended_at) : "Vendo agora"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>
      )}
    </>
  );
}
