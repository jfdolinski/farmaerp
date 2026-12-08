"use server";

import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { parseDecimal } from "../format";
import type { AverageDetail, AverageInput, AverageSimulation } from "./average-logic";
import type { CalculatorInput, Simulation } from "./logic";
import type { CoverageDays, CoverageList, MinMaxSimulation, MinMaxStatus } from "./minmax-logic";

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

export type MinMaxResult = { ok: true; data: MinMaxSimulation } | { ok: false; error: ApiError };
export type CoverageResult = { ok: true; data: CoverageList; filled?: number } | { ok: false; error: ApiError };

/** Simula o estoque mínimo e máximo da filial pela média limpa e pelos dias de cobertura. Nada é gravado. */
export async function simulateStockMinMax(branchId: string, input: AverageInput, status: MinMaxStatus | ""): Promise<MinMaxResult> {
  const body = { ...averageBody(input), search: input.search.trim().slice(0, 100), status };
  const result = await apiFetch<MinMaxSimulation>(`/admin/product-abc/minmax/${encodeURIComponent(branchId)}`, { method: "POST", body });
  return result.ok ? { ok: true, data: result.data } : averageFailure(result.error);
}

async function coverageList(branchId: string, filled?: number): Promise<CoverageResult> {
  const list = await apiFetch<CoverageList>(`/admin/product-abc/coverage/${encodeURIComponent(branchId)}`);
  return list.ok ? { ok: true, data: list.data, filled } : averageFailure(list.error);
}

/**
 * Grava os dias de cobertura da subcategoria: da rede (scope "group") ou a exceção da filial. Sem dias,
 * tira o cadastro. Devolve a lista atualizada.
 */
export async function saveStockCoverage(branchId: string, categoryId: string, scope: "group" | "branch", days: CoverageDays | null): Promise<CoverageResult> {
  const body = { branchId: scope === "branch" ? branchId : null, days };
  const result = await apiFetch(`/admin/product-abc/coverage/${encodeURIComponent(categoryId)}`, { method: "PUT", body });
  return result.ok ? coverageList(branchId) : averageFailure(result.error);
}

/** Dá os dias informados a toda subcategoria da rede que ainda não tem dias. Devolve a lista atualizada. */
export async function fillStockCoverage(branchId: string, days: CoverageDays): Promise<CoverageResult> {
  const result = await apiFetch<{ filled: number }>("/admin/product-abc/coverage/fill", { method: "POST", body: { days } });
  return result.ok ? coverageList(branchId, result.data.filled) : averageFailure(result.error);
}
