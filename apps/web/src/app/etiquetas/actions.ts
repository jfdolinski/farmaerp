"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import type { LabelElement, LabelSheet } from "./label";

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
