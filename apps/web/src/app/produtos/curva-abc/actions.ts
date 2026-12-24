"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { parseDecimal } from "./format";

export interface ProductAbcState {
  error?: ApiError;
  saved?: boolean;
  changed?: number;
}

const text = (form: FormData, field: string) => String(form.get(field) ?? "").trim();
const whole = (form: FormData, field: string) => Number(text(form, field));
const branchPath = (form: FormData) => encodeURIComponent(text(form, "branchId"));

function finish(result: { ok: true } | { ok: false; error: ApiError }): ProductAbcState {
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=/produtos/configuracoes-estoque&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { saved: true };
}

const mins = (form: FormData) => ({
  aMin: parseDecimal(text(form, "aMin")),
  bMin: parseDecimal(text(form, "bMin")),
  cMin: parseDecimal(text(form, "cMin")),
  dMin: parseDecimal(text(form, "dMin")),
});

/** Período, faixas e frequência de recálculo da filial. */
export async function saveProductAbcSettings(_previous: ProductAbcState, form: FormData): Promise<ProductAbcState> {
  const body = {
    periodDays: whole(form, "periodDays"),
    ...mins(form),
    aIntervalDays: whole(form, "aIntervalDays"),
    bIntervalDays: whole(form, "bIntervalDays"),
    cIntervalDays: whole(form, "cIntervalDays"),
    dIntervalDays: whole(form, "dIntervalDays"),
  };
  return finish(await apiFetch(`/admin/product-abc/settings/${branchPath(form)}`, { method: "PUT", body }));
}

/** Recalcula as quatro curvas da filial agora. */
export async function recalculateProductAbc(_previous: ProductAbcState, form: FormData): Promise<ProductAbcState> {
  const result = await apiFetch<{ changed: number }>(`/admin/product-abc/recalculate/${branchPath(form)}`, { method: "POST" });
  const state = finish(result);
  return result.ok ? { changed: result.data.changed } : state;
}

/** Expediente da filial em cada dia da semana e nos feriados. */
export async function saveBranchCalendar(_previous: ProductAbcState, form: FormData): Promise<ProductAbcState> {
  const body = Object.fromEntries(
    ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "holiday"].map((field) => [field, text(form, field)]),
  );
  return finish(await apiFetch(`/admin/product-abc/calendar/${branchPath(form)}`, { method: "PUT", body }));
}

/** Feriado da filial ou, com "todas as filiais", do grupo. */
export async function addHoliday(_previous: ProductAbcState, form: FormData): Promise<ProductAbcState> {
  const body = { branchId: text(form, "scope") === "group" ? null : text(form, "branchId"), day: text(form, "day"), name: text(form, "name") };
  return finish(await apiFetch("/admin/product-abc/holidays", { method: "POST", body }));
}

export async function removeHoliday(_previous: ProductAbcState, form: FormData): Promise<ProductAbcState> {
  return finish(await apiFetch(`/admin/product-abc/holidays/${encodeURIComponent(text(form, "id"))}`, { method: "DELETE" }));
}

/** Faixas próprias da subcategoria na filial. */
export async function saveCategoryRule(_previous: ProductAbcState, form: FormData): Promise<ProductAbcState> {
  const path = `/admin/product-abc/category-rules/${branchPath(form)}/${encodeURIComponent(text(form, "categoryId"))}`;
  return finish(await apiFetch(path, { method: "PUT", body: mins(form) }));
}

/** Tira a exceção: a subcategoria volta a usar as faixas da filial. */
export async function removeCategoryRule(_previous: ProductAbcState, form: FormData): Promise<ProductAbcState> {
  const path = `/admin/product-abc/category-rules/${branchPath(form)}/${encodeURIComponent(text(form, "categoryId"))}`;
  return finish(await apiFetch(path, { method: "DELETE" }));
}
