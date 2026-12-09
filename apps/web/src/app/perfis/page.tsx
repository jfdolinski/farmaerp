import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { CreateRoleForm, LimitRow, PermissionRow, RoleCard, RoleRow } from "./ui";
import styles from "../terminais/page.module.css";
import { NewEntry } from "../shell/new-entry";

export const metadata: Metadata = { title: "Perfis · Suri" };

export default function RolesPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando perfis...</p>}>
        <RolesContent />
      </Suspense>
    </main>
  );
}

async function RolesContent() {
  const user = await requireUser("/perfis");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando perfis...</p>}>
      <RolesData user={user} />
    </Shell>
  );
}

async function RolesData({ user }: { user: CurrentUser }) {
  const canManage = can(user, "roles.manage");

  if (!canManage && !can(user, "roles.assign")) {
    return (
      <>
        <h1>Perfis</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os perfis.</p>
        </section>
      </>
    );
  }

  const [roles, permissions, limits] = await Promise.all([
    apiFetch<RoleRow[]>("/admin/roles"),
    apiFetch<PermissionRow[]>("/admin/permissions"),
    apiFetch<LimitRow[]>("/admin/role-limits"),
  ]);
  if (!roles.ok) redirectIfNeeded(roles.error, "/perfis");
  const catalog = permissions.ok ? permissions.data : [];

  return (
    <>
      <h1>Perfis</h1>
      {canManage && <NewEntry label="Novo perfil"><CreateRoleForm permissions={catalog} own={user.permissions} /></NewEntry>}
      {!roles.ok && <ErrorNotice error={roles.error} />}
      {roles.ok &&
        roles.data.map((role) => (
          <RoleCard
            key={role.id}
            role={role}
            permissions={catalog}
            own={user.permissions}
            canManage={canManage}
            limits={limits.ok ? limits.data.filter((row) => row.role_id === role.id) : []}
          />
        ))}
    </>
  );
}
