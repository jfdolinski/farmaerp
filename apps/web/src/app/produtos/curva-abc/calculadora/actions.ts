"use server";

import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { parseDecimal } from "../format";
import type { CalculatorInput, Simulation } from "./logic";

export type SimulationResult = { ok: true; data: Simulation } | { ok: false; error: ApiError };

/** Simula a curva da filial com os parâmetros de teste. Nada é gravado. */
export async function simulateProductAbc(branchId: string, input: CalculatorInput): Promise<SimulationResult> {
  const body = {
    periodDays: Number(input.periodDays),
    endOn: input.endOn,
    aMin: parseDecimal(input.aMin),
    bMin: parseDecimal(input.bMin),
    cMin: parseDecimal(input.cMin),
    dMin: parseDecimal(input.dMin),
    calendar: input.calendar,
    search: input.search.trim().slice(0, 100),
    onlyChanged: input.onlyChanged,
  };
  const result = await apiFetch<Simulation>(`/admin/product-abc/simulate/${encodeURIComponent(branchId)}`, { method: "POST", body });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=/produtos/curva-abc/calculadora&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { ok: false, error: result.error };
  }
  return { ok: true, data: result.data };
}
