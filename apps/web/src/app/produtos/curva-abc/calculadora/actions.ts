"use server";

import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { parseDecimal } from "../format";
import type { AverageDetail, AverageInput, AverageSimulation } from "./average-logic";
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

export type AverageResult = { ok: true; data: AverageSimulation } | { ok: false; error: ApiError };
export type AverageDetailResult = { ok: true; data: AverageDetail } | { ok: false; error: ApiError };

const averageBody = (input: AverageInput) => ({
  periodDays: Number(input.periodDays),
  endOn: input.endOn,
  calendar: input.calendar,
  sensitivity: Number(input.sensitivity.trim().replace(",", ".")),
  floor: Number(input.floor),
  minSales: Number(input.minSales),
});

function averageFailure(error: ApiError): { ok: false; error: ApiError } {
  if (error.code === "FA402") redirect("/login?next=/produtos/curva-abc/calculadora&expired=1");
  if (error.code === "FA403") redirect("/trocar-senha");
  return { ok: false, error };
}

/** Simula a média mensal da filial sem as vendas atípicas e sem os dias sem estoque. Nada é gravado. */
export async function simulateProductAverage(branchId: string, input: AverageInput): Promise<AverageResult> {
  const body = { ...averageBody(input), search: input.search.trim().slice(0, 100), onlyAffected: input.onlyAffected };
  const result = await apiFetch<AverageSimulation>(`/admin/product-abc/average/${encodeURIComponent(branchId)}`, { method: "POST", body });
  return result.ok ? { ok: true, data: result.data } : averageFailure(result.error);
}

/** As vendas atípicas e os trechos sem estoque de um produto na simulação. */
export async function productAverageDetail(branchId: string, productId: string, input: AverageInput): Promise<AverageDetailResult> {
  const path = `/admin/product-abc/average/${encodeURIComponent(branchId)}/${encodeURIComponent(productId)}`;
  const result = await apiFetch<AverageDetail>(path, { method: "POST", body: averageBody(input) });
  return result.ok ? { ok: true, data: result.data } : averageFailure(result.error);
}
