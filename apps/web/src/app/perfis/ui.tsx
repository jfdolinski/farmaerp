"use client";

import { useActionState, useEffect, useRef } from "react";
import { ErrorNotice } from "../error-notice";
import { createRole, deleteRole, RoleFormState, updateRole, saveRoleLimits, saveRolePinPolicy } from "./actions";
import styles from "../terminais/page.module.css";
import { formatDecimalOnBlur, MONEY, PERCENT } from "../shell/decimal-field";

export interface PermissionRow {
  code: string;
  module: string;
  name: string;
}

export interface RoleRow {
  id: string;
  name: string;
  description: string | null;
  system_key: string | null;
  permissions: string[];
  pin_complexity: "simple" | "medium" | "strong";
  pin_max_age_days: number | null;
}

/**
 * Regra do PIN do PDV para quem tem o perfil. Quem tem mais de um perfil segue a complexidade mais
 * forte e o prazo mais curto. Vale também para o Administrador.
 */
function PinPolicyForm({ role, editable }: { role: RoleRow; editable: boolean }) {
  const [state, action, pending] = useActionState<RoleFormState, FormData>(saveRolePinPolicy, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={role.id} />
      <h3>PIN do PDV</h3>
      <div className={styles.inline}>
        <label>
          Complexidade
          <select name="complexity" defaultValue={role.pin_complexity} disabled={!editable}>
            <option value="simple">Simples: de 1 a 6 números, qualquer combinação</option>
            <option value="medium">Médio: de 4 a 6 números, sem repetir e sem sequência</option>
            <option value="strong">Forte: 6 números sem repetir nem sequência, diferente dos 3 últimos</option>
          </select>
        </label>
        <label>
          Trocar a cada (dias)
          <input name="maxAgeDays" inputMode="numeric" pattern="[0-9]{1,4}" size={6} defaultValue={role.pin_max_age_days ?? ""} placeholder="Não vence" disabled={!editable} />
        </label>
        {editable && (
          <button type="submit" disabled={pending}>
            Salvar regra do PIN
          </button>
        )}
      </div>
      <p className={styles.hint}>
        Quem tem mais de um perfil segue a complexidade mais forte e o prazo mais curto. Vencido, o PIN é trocado no próprio PDV.
      </p>
      <ErrorNotice error={state.error} />
      {state.done && (
        <p className={styles.success} role="status">
          Regra do PIN salva.
        </p>
      )}
    </form>
  );
}

function modulesOf(permissions: PermissionRow[]) {
  const modules = new Map<string, PermissionRow[]>();
  for (const permission of permissions) {
    modules.set(permission.module, [
      ...(modules.get(permission.module) ?? []),
      permission,
    ]);
  }
  return [...modules.entries()];
}

function PermissionGrid({
  permissions,
  checked,
  own,
  disabled,
}: {
  permissions: PermissionRow[];
  checked: (code: string) => boolean;
  own: string[];
  disabled?: boolean;
}) {
  return (
    <div className={styles.grid}>
      {modulesOf(permissions).map(([module, items]) => (
        <fieldset key={module} className={styles.group}>
          <legend>{module}</legend>
          {items.map((permission) => {
            const isChecked = checked(permission.code);
            // Permissão que a pessoa não tem: pode tirar, mas não pode dar.
            const locked = disabled || (!own.includes(permission.code) && !isChecked);
            return (
              <label key={permission.code} className={styles.check}>
                <input
                  type="checkbox"
                  name="permissions"
                  value={permission.code}
                  defaultChecked={isChecked}
                  disabled={locked}
                />
                {permission.name}
              </label>
            );
          })}
        </fieldset>
      ))}
    </div>
  );
}

export function CreateRoleForm({
  permissions,
  own,
}: {
  permissions: PermissionRow[];
  own: string[];
}) {
  const [state, action, pending] = useActionState<RoleFormState, FormData>(
    createRole,
    {},
  );
  const form = useRef<HTMLFormElement>(null);
  useEffect(() => {
    if (state.done) form.current?.reset();
  }, [state]);

  return (
    <section className={styles.card}>
      <h2>Novo perfil</h2>
      <form ref={form} action={action} className={styles.stack}>
        <div className={styles.inline}>
          <label>
            Nome
            <input name="name" required maxLength={100} />
          </label>
          <label>
            Descrição
            <input name="description" maxLength={500} />
          </label>
        </div>
        <PermissionGrid permissions={permissions} checked={() => false} own={own} />
        <div>
          <button type="submit" disabled={pending}>
            Criar perfil
          </button>
        </div>
        <ErrorNotice error={state.error} />
        {state.done && (
          <p className={styles.success} role="status">
            Perfil criado.
          </p>
        )}
      </form>
    </section>
  );
}

export interface LimitRow {
  role_id: string;
  code: string;
  name: string;
  unit: "percent" | "money";
  max_value: string;
  value: string | null;
}

const limitText = (row: LimitRow) =>
  row.value === null
    ? "zero (tudo precisa de liberação)"
    : row.unit === "percent"
      ? `${Number(row.value).toLocaleString("pt-BR")}%`
      : Number(row.value).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

/** Teto de cada tipo de limite. Acima dele, a operação pede a liberação de um supervisor. */
function LimitsForm({ roleId, limits, editable }: { roleId: string; limits: LimitRow[]; editable: boolean }) {
  const [state, action, pending] = useActionState<RoleFormState, FormData>(saveRoleLimits, {});
  if (limits.length === 0) return null;
  return (
    <form action={action} className={styles.stack}>
      <h3>Limites de valor</h3>
      <input type="hidden" name="id" value={roleId} />
      {editable ? (
        <div className={styles.inline}>
          {limits.map((row) => (
            <label key={row.code}>
              {row.name} ({row.unit === "percent" ? "%" : "R$"})
              <input type="hidden" name="code" value={row.code} />
              <input
                name={`limit:${row.code}`}
                inputMode="decimal"
                onBlur={formatDecimalOnBlur(row.unit === "percent" ? PERCENT : MONEY)}
                size={10}
                defaultValue={row.value === null ? "" : Number(row.value).toLocaleString("pt-BR", { useGrouping: false })}
              />
            </label>
          ))}
        </div>
      ) : (
        <ul className={styles.bullets}>
          {limits.map((row) => (
            <li key={row.code}>
              {row.name}: {limitText(row)}
            </li>
          ))}
        </ul>
      )}
      <p className={styles.hint}>
        Acima do limite, a operação pede a liberação de um supervisor presente. Quem tem vários perfis fica com o maior
        limite. Campo vazio vale zero.
      </p>
      {editable && (
        <div>
          <button type="submit" disabled={pending}>
            Salvar limites
          </button>
        </div>
      )}
      <ErrorNotice error={state.error} />
      {state.done && !state.error && (
        <p className={styles.success} role="status">
          Limites salvos.
        </p>
      )}
    </form>
  );
}

export function RoleCard({
  role,
  permissions,
  own,
  canManage,
  limits,
}: {
  role: RoleRow;
  permissions: PermissionRow[];
  own: string[];
  canManage: boolean;
  limits: LimitRow[];
}) {
  const [state, action, pending] = useActionState<RoleFormState, FormData>(
    updateRole,
    {},
  );
  const [removal, removeAction, removing] = useActionState<RoleFormState, FormData>(
    deleteRole,
    {},
  );
  const isSystem = role.system_key !== null;
  const editable = canManage && !isSystem;

  return (
    <section className={styles.card}>
      <h2>{role.name}</h2>
      {isSystem && (
        <p className={styles.hint}>
          Acesso total, inclusive às permissões de novos módulos. Este perfil não pode ser alterado.
        </p>
      )}
      <form action={action} className={styles.stack}>
        <input type="hidden" name="id" value={role.id} />
        {editable ? (
          <div className={styles.inline}>
            <label>
              Nome
              <input name="name" required maxLength={100} defaultValue={role.name} />
            </label>
            <label>
              Descrição
              <input name="description" maxLength={500} defaultValue={role.description ?? ""} />
            </label>
          </div>
        ) : (
          !isSystem && role.description && <p className={styles.hint}>{role.description}</p>
        )}
        <PermissionGrid
          permissions={permissions}
          checked={(code) => isSystem || role.permissions.includes(code)}
          own={own}
          disabled={!editable}
        />
        {editable && (
          <div>
            <button type="submit" disabled={pending}>
              Salvar perfil
            </button>
          </div>
        )}
        <ErrorNotice error={state.error} />
        {state.done && (
          <p className={styles.success} role="status">
            Perfil salvo.
          </p>
        )}
      </form>
      <PinPolicyForm role={role} editable={canManage} />
      {isSystem ? (
        <p className={styles.hint}>Sem limite de valor: não precisa de liberação de supervisor.</p>
      ) : (
        <LimitsForm roleId={role.id} limits={limits} editable={editable} />
      )}
      {editable && (
        <form action={removeAction} className={styles.stack}>
          <input type="hidden" name="id" value={role.id} />
          <div>
            <button type="submit" disabled={removing} className={styles.danger}>
              Excluir perfil
            </button>
          </div>
          <ErrorNotice error={removal.error} />
        </form>
      )}
    </section>
  );
}
