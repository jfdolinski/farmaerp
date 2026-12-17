"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import type { LabelElement, LabelProduct, LabelSheet } from "./label";

export interface TemplateInput extends LabelSheet {
  id: string | null;
  name: string;
  elements: LabelElement[];
  is_active: boolean;
}

/** Cria (sem id) ou altera um modelo de etiqueta. As medidas e os elementos são conferidos no banco. */
export async function saveTemplate(input: TemplateInput): Promise<{ id?: string; error?: ApiError }> {
  const result = await apiFetch<{ id: string }>(
    input.id ? `/admin/label-templates/${encodeURIComponent(input.id)}` : "/admin/label-templates",
    {
      method: input.id ? "PUT" : "POST",
      body: {
        name: input.name,
        pageWidth: input.page_width,
        pageHeight: input.page_height,
        marginTop: input.margin_top,
        marginLeft: input.margin_left,
        columns: input.columns,
        rows: input.rows,
        labelWidth: input.label_width,
        labelHeight: input.label_height,
        gapX: input.gap_x,
        gapY: input.gap_y,
        elements: input.elements,
        isActive: input.is_active,
      },
    },
  );
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=%2Fetiquetas&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { id: result.data.id };
}

function leave(error: ApiError): void {
  if (error.code === "FA402") redirect("/login?next=%2Fetiquetas&expired=1");
  if (error.code === "FA403") redirect("/trocar-senha");
}

/** Filtro de produtos da emissão, como app.label_products recebe. */
export interface ProductFilter {
  source: "price_changed" | "discount" | "scheduled" | "invoice" | "search" | "ids";
  since?: string;
  mode?: "current" | "starting";
  from?: string;
  to?: string;
  invoiceId?: string;
  query?: string;
  ids?: string[];
}

/** Puxa os produtos do filtro com os valores dos campos da etiqueta na filial. */
export async function pullProducts(
  branchId: string,
  filter: ProductFilter,
): Promise<{ items?: LabelProduct[]; truncated?: boolean; error?: ApiError }> {
  const result = await apiFetch<{ items: LabelProduct[]; truncated: boolean }>("/admin/label-products", {
    method: "POST",
    body: { branchId, ...filter },
  });
  if (!result.ok) {
    leave(result.error);
    return { error: result.error };
  }
  return result.data;
}

export interface LabelInvoice {
  id: string;
  number: number;
  emitter_name: string;
  issued_at: string;
}

/** Notas de entrada lançadas da filial nos últimos 60 dias. */
export async function listInvoices(branchId: string): Promise<{ invoices?: LabelInvoice[]; error?: ApiError }> {
  const result = await apiFetch<LabelInvoice[]>(`/admin/label-invoices?branchId=${encodeURIComponent(branchId)}`);
  if (!result.ok) {
    leave(result.error);
    return { error: result.error };
  }
  return { invoices: result.data };
}

/** Registra a emissão antes de imprimir: quem, modelo, produtos e quantidades. */
export async function recordPrint(
  branchId: string,
  templateId: string,
  items: { productId: string; quantity: number }[],
): Promise<{ id?: string; error?: ApiError }> {
  const result = await apiFetch<{ id: string }>("/admin/label-prints", { method: "POST", body: { branchId, templateId, items } });
  if (!result.ok) {
    leave(result.error);
    return { error: result.error };
  }
  refresh();
  return { id: result.data.id };
}
