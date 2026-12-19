import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import {
  BranchOption,
  CreateUserForm,
  RoleOption,
  UserRow } from "./ui";
import styles from "../terminais/page.module.css";
import { NewEntry } from "../shell/new-entry";
import { AccessTable, UserTable, type PlatformAccessRow } from "./list";


export const metadata: Metadata = { title: "Usuários · Suri" };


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

  return (
    <>
      <h1>Usuários</h1>
      {canManage && <NewEntry label="Novo usuário"><CreateUserForm /></NewEntry>}
      <section className={styles.card}>
        <h2>Usuários</h2>
        {!users.ok && <ErrorNotice error={users.error} />}
        {users.ok && (
          <UserTable rows={users.data} currentUserId={user.userId} branches={branchList} roles={roleList} permissions={{ manage: canManage, assign: canAssign, reset: canReset }} />
        )}
      </section>
      {access.ok && access.data.length > 0 && (
        <section className={styles.card}>
          <h2>Entradas da plataforma</h2>
          <p className={styles.hint}>
            Cada vez que o administrador do Suri entrou nos dados da sua empresa, só para ver ou para alterar. O que
            ele altera fica no histórico com o nome dele. Notas fiscais e a sua senha ficam fora.
          </p>
          <AccessTable rows={access.data} userId={user.userId} />
        </section>
      )}
    </>
  );
}
