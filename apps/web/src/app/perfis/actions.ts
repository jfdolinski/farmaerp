"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";

export interface RoleFormState {
  error?: ApiError;
  done?: boolean;
}

const text = (form: FormData, field: string) =>
  String(form.get(field) ?? "").trim();

function handleFailure(error: ApiError): RoleFormState {
  if (error.code === "FA402") redirect("/login?next=/perfis&expired=1");
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

const roleBody = (form: FormData) => ({
  name: text(form, "name"),
  description: text(form, "description") || null,
  permissions: form.getAll("permissions").map(String),
});

/** Regra do PIN do perfil: complexidade e prazo de troca (vazio: não vence). */
export async function saveRolePinPolicy(_previous: RoleFormState, form: FormData): Promise<RoleFormState> {
  const raw = text(form, "maxAgeDays");
  const maxAgeDays = raw === "" ? null : /^\d{1,4}$/.test(raw) ? Number(raw) : raw;
  const result = await apiFetch(`/admin/roles/${text(form, "id")}/pin-policy`, {
    method: "POST",
    body: { complexity: text(form, "complexity"), maxAgeDays },
  });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return { done: true };
}

/** Limites de valor do perfil. Campo vazio tira o limite (vira zero). */
export async function saveRoleLimits(_previous: RoleFormState, form: FormData): Promise<RoleFormState> {
  const limits = Object.fromEntries(
    form.getAll("code").map((code) => {
      // Com vírgula, é o formato brasileiro (1.000,50); sem vírgula, o ponto é o decimal.
      const raw = text(form, `limit:${String(code)}`);
      const value = raw.includes(",") ? raw.replace(/\./g, "").replace(",", ".") : raw;
      return [String(code), value === "" ? null : value];
    }),
  );
  const result = await apiFetch(`/admin/roles/${text(form, "id")}/limits`, { method: "PUT", body: { limits } });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return { done: true };
}

export async function createRole(
  _previous: RoleFormState,
  form: FormData,
): Promise<RoleFormState> {
  const result = await apiFetch("/admin/roles", {
    method: "POST",
    body: roleBody(form),
  });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return { done: true };
}

export async function updateRole(
  _previous: RoleFormState,
  form: FormData,
): Promise<RoleFormState> {
  const result = await apiFetch(`/admin/roles/${text(form, "id")}`, {
    method: "PATCH",
    body: roleBody(form),
  });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return { done: true };
}

export async function deleteRole(
  _previous: RoleFormState,
  form: FormData,
): Promise<RoleFormState> {
  const result = await apiFetch(`/admin/roles/${text(form, "id")}/delete`, {
    method: "POST",
  });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return { done: true };
}
