"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface PricesState {
  error?: ApiError;
  applied?: number;
  scheduled?: number;
  discarded?: number;
}

/** Linha escolhida na tela, já com os valores digitados (o componente monta a lista). */
interface Choice {
  invoiceId: string;
  productId: string;
  price: number | string;
  margin: number | null;
  family: boolean;
  closeExceptions: boolean;
}

const NOTHING_CHOSEN: ApiError = {
  code: "FA637",
  message: "Os preços informados são inválidos.",
  action: "Marque pelo menos um produto e tente de novo.",
  retryable: false,
  traceId: null,
};

function readChoices(raw: FormDataEntryValue | null): Choice[] | null {
  try {
    const parsed: unknown = JSON.parse(String(raw ?? ""));
    return Array.isArray(parsed) ? (parsed as Choice[]) : null;
  } catch {
    return null;
  }
}

function failed(error: ApiError, back: string): PricesState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent(back)}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

/**
 * Aplica, agenda (intent=schedule, com a data em scheduleFor) ou descarta (intent=discard) só as
 * linhas escolhidas; as outras continuam pendentes. As linhas podem ser de notas diferentes (tela de
 * pendências): vai uma chamada por nota.
 */
export async function decidePrices(_previous: PricesState, form: FormData): Promise<PricesState> {
  const back = String(form.get("back") ?? "/notas");
  const intent = String(form.get("intent") ?? "apply");
  const choices = readChoices(form.get("choices"));
  if (!choices || choices.length === 0) return { error: NOTHING_CHOSEN };
  const byInvoice = new Map<string, Choice[]>();
  for (const choice of choices) byInvoice.set(choice.invoiceId, [...(byInvoice.get(choice.invoiceId) ?? []), choice]);
  const state: PricesState = { applied: 0, scheduled: 0, discarded: 0 };
  for (const [invoiceId, items] of byInvoice) {
    const path = `/admin/purchase-invoices/${encodeURIComponent(invoiceId)}/prices`;
    if (intent === "discard") {
      const result = await apiFetch<{ discarded: number }>(`${path}/discard`, {
        method: "POST",
        body: { productIds: items.map((item) => item.productId) },
      });
      if (!result.ok) {
        refresh();
        return { ...state, ...failed(result.error, back) };
      }
      state.discarded = (state.discarded ?? 0) + result.data.discarded;
      continue;
    }
    const result = await apiFetch<{ applied: number; scheduled: number }>(path, {
      method: "POST",
      body: {
        items: items.map(({ productId, price, margin, family, closeExceptions }) => ({ productId, price, margin, family, closeExceptions })),
        scheduleFor: intent === "schedule" ? String(form.get("scheduleFor") ?? "") : null,
      },
    });
    if (!result.ok) {
      refresh();
      return { ...state, ...failed(result.error, back) };
    }
    state.applied = (state.applied ?? 0) + result.data.applied;
    state.scheduled = (state.scheduled ?? 0) + result.data.scheduled;
  }
  refresh();
  return state;
}

/** Cancela o agendamento de um produto: ele volta a ficar pendente. */
export async function cancelPriceSchedule(_previous: PricesState, form: FormData): Promise<PricesState> {
  const back = String(form.get("back") ?? "/notas");
  const invoiceId = encodeURIComponent(String(form.get("invoiceId") ?? ""));
  const productId = encodeURIComponent(String(form.get("productId") ?? ""));
  const result = await apiFetch(`/admin/purchase-invoices/${invoiceId}/prices/${productId}/cancel-schedule`, { method: "POST" });
  if (!result.ok) return failed(result.error, back);
  refresh();
  return {};
}
