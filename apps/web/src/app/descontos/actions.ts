"use server";

import { refresh } from "next/cache";
import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { ENDING_DISCOUNTS_COOKIE } from "@/lib/session-cookie";

export interface DiscountFormState {
  error?: ApiError;
  done?: boolean;
}

export interface SimulationLine {
  line: number;
  name: string;
  quantity: number;
  unit_price: number;
  total_cents: number;
  applied: { rule_id: string; name: string; kind: string; amount_cents: number }[];
}

export interface SimulationState {
  error?: ApiError;
  lines?: SimulationLine[];
}

const text = (form: FormData, field: string) => String(form.get(field) ?? "").trim();
const optional = (form: FormData, field: string) => text(form, field) || null;

function handleFailure(error: ApiError) {
  if (error.code === "FA402") redirect("/login?next=/descontos&expired=1");
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/** Aceita vírgula. O que não for número segue como texto para a API recusar. */
function numberValue(raw: string): number | string | null {
  if (raw === "") return null;
  const value = raw.includes(",") ? raw.replaceAll(".", "").replace(",", ".") : raw;
  const parsed = Number(value);
  return Number.isNaN(parsed) ? raw : parsed;
}

export interface DiscountProduct {
  id: string;
  code: number;
  name: string;
  barcode: string | null;
  /** Preço da rede (vazio: sem preço cadastrado). */
  price: number | null;
}

/** Produto do novo desconto, pelo código ou pelo código de barras. Vazio: não achou. */
export async function findDiscountProduct(code: string): Promise<{ error?: ApiError; product?: DiscountProduct | null }> {
  const result = await apiFetch<{ product: DiscountProduct | null }>(`/admin/discount-rules/product?codigo=${encodeURIComponent(code)}`);
  if (!result.ok) return handleFailure(result.error);
  return { product: result.data.product };
}

export interface DiscountBatchRow {
  level: string;
  /** Produto, fabricante, categoria ou grupo; vazio na loja inteira. */
  targetId: string | null;
  kind: string;
  percent: number | null;
  promoPrice: number | null;
  buyQuantity: number | null;
  payQuantity: number | null;
  minQuantity: number | null;
  paymentMethod: string | null;
  customerGroupId: string | null;
  agreementId: string | null;
  minTotal: number | null;
  coupon: string | null;
  stacking: string;
  branchId: string | null;
  start: string;
  end: string | null;
  reason: string | null;
}

export interface DiscountBatchResult {
  error?: ApiError;
  created?: number;
  /** Linhas recusadas (contadas a partir de 1, na ordem enviada): nada foi gravado. */
  errors?: { line: number; code: string; message: string }[];
}

/** Novo desconto em tabela: um desconto por linha, tudo ou nada. */
export async function createDiscounts(name: string, rows: DiscountBatchRow[]): Promise<DiscountBatchResult> {
  const result = await apiFetch<{ created: number; errors: { line: number; code: string; message: string }[] }>(
    "/admin/discount-rules/batch",
    { method: "POST", body: { name, rows } },
  );
  if (!result.ok) return handleFailure(result.error);
  if (result.data.created > 0) refresh();
  return { created: result.data.created, errors: result.data.errors };
}

/** Exclui (encerra) os descontos marcados: tudo ou nada. Eles saem do caixa e ficam no histórico. */
export async function endDiscounts(ids: string[]): Promise<{ error?: ApiError; ended?: number }> {
  const result = await apiFetch<{ ended: number }>("/admin/discount-rules/end", { method: "POST", body: { ids } });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return { ended: result.data.ended };
}

export interface ExtensionResult {
  error?: ApiError;
  /** Mudaram de data. */
  extended?: number;
  /** Vencidos refeitos a partir de hoje. */
  renewed?: number;
  /** Recusados: nada foi gravado. */
  errors?: { id: string; code: string; message: string }[];
}

/** Prorroga os descontos, cada um até o dia informado: tudo ou nada. */
export async function extendDiscounts(rows: { id: string; end: string }[]): Promise<ExtensionResult> {
  const result = await apiFetch<Required<Omit<ExtensionResult, "error">>>("/admin/discount-rules/extend", { method: "POST", body: { rows } });
  if (!result.ok) return handleFailure(result.error);
  if (result.data.errors.length === 0) refresh();
  return result.data;
}

/** Fecha o aviso dos descontos que estão terminando: ele só volta no próximo login. */
export async function dismissEndingNotice(): Promise<void> {
  (await cookies()).delete(ENDING_DISCOUNTS_COOKIE);
}

/** "Prorrogar" do aviso: fecha e abre a lista já com esses descontos. */
export async function openEndingDiscounts(form: FormData): Promise<void> {
  await dismissEndingNotice();
  const day = (field: string) => (/^\d{4}-\d{2}-\d{2}$/.test(text(form, field)) ? text(form, field) : "");
  redirect(`/descontos?fimDe=${day("from")}&fimAte=${day("to")}`);
}

export async function simulateDiscounts(_previous: SimulationState, form: FormData): Promise<SimulationState> {
  const lines = [1, 2, 3]
    .map((n) => ({ product: text(form, `product${n}`), quantity: numberValue(text(form, `quantity${n}`)), unitPrice: numberValue(text(form, `price${n}`)) }))
    .filter((line) => line.product !== "");
  const method = optional(form, "paymentMethod");
  const result = await apiFetch<SimulationLine[]>("/admin/discount-rules/simulate", {
    method: "POST",
    body: {
      branchId: text(form, "branchId"),
      lines,
      paymentMethods: method ? [method] : [],
      agreementIds: optional(form, "agreementId") ? [text(form, "agreementId")] : [],
      coupon: optional(form, "coupon"),
    },
  });
  if (!result.ok) return handleFailure(result.error);
  return { lines: result.data };
}

export async function saveCustomerGroup(_previous: DiscountFormState, form: FormData): Promise<DiscountFormState> {
  const id = text(form, "id");
  const intent = text(form, "intent");
  const result =
    intent === "remove"
      ? await apiFetch(`/admin/customer-groups/${encodeURIComponent(id)}/delete`, { method: "POST" })
      : await apiFetch(id ? `/admin/customer-groups/${encodeURIComponent(id)}` : "/admin/customer-groups", {
          method: "POST",
          body: { name: text(form, "name") },
        });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return { done: true };
}

export async function setCustomerGroup(_previous: DiscountFormState, form: FormData): Promise<DiscountFormState> {
  const result = await apiFetch(`/admin/customers/${encodeURIComponent(text(form, "customerId"))}/group`, {
    method: "POST",
    body: { groupId: optional(form, "groupId") },
  });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return { done: true };
}
