"use server";

import { refresh, revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { parseDecimal } from "../format";
import type { AverageDetail, AverageInput, AverageSimulation } from "./average-logic";
import type { CalculatorInput, Simulation } from "./logic";
import type { CoverageDays, CoverageList, MinMaxChange, MinMaxSettings, MinMaxSimulation, MinMaxStatus } from "./minmax-logic";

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
    if (result.error.code === "FA402") redirect("/login?next=/produtos/configuracoes-estoque&expired=1");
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
  if (error.code === "FA402") redirect("/login?next=/produtos/configuracoes-estoque&expired=1");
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
  if (!result.ok) return averageFailure(result.error);
  // O aviso de quem fica sem mínimo e máximo é refeito com a tela.
  refresh();
  return coverageList(branchId);
}

/** Grava os dias padrão da rede, que as subcategorias novas recebem. Não muda as que já existem. */
export async function saveCoverageDefault(branchId: string, days: CoverageDays): Promise<CoverageResult> {
  const result = await apiFetch("/admin/product-abc/coverage-default", { method: "PUT", body: { days } });
  return result.ok ? coverageList(branchId) : averageFailure(result.error);
}

/** Dá os dias informados a toda subcategoria da rede que ainda não tem dias. Devolve a lista atualizada. */
export async function fillStockCoverage(branchId: string, days: CoverageDays): Promise<CoverageResult> {
  const result = await apiFetch<{ filled: number }>("/admin/product-abc/coverage/fill", { method: "POST", body: { days } });
  if (!result.ok) return averageFailure(result.error);
  refresh();
  return coverageList(branchId, result.data.filled);
}

export type MinMaxChangeResult = { ok: true; data: MinMaxChange; settings?: MinMaxSettings } | { ok: false; error: ApiError };
export type MinMaxSettingsResult = { ok: true; data: MinMaxSettings } | { ok: false; error: ApiError };
export type LockResult = { ok: true } | { ok: false; error: ApiError };

async function minMaxSettings(branchId: string): Promise<MinMaxSettingsResult> {
  const result = await apiFetch<MinMaxSettings>(`/admin/product-abc/minmax-settings/${encodeURIComponent(branchId)}`);
  return result.ok ? { ok: true, data: result.data } : averageFailure(result.error);
}

/** O que a gravação do mínimo e máximo mudaria agora na filial. Nada é gravado. */
export async function previewStockMinMax(branchId: string): Promise<MinMaxChangeResult> {
  const result = await apiFetch<MinMaxChange>(`/admin/product-abc/minmax-preview/${encodeURIComponent(branchId)}`, { method: "POST", body: {} });
  return result.ok ? { ok: true, data: result.data } : averageFailure(result.error);
}

/** Grava o mínimo e o máximo de agora nos produtos da filial. Devolve o que mudou e a situação nova. */
export async function saveStockMinMax(branchId: string): Promise<MinMaxChangeResult> {
  const result = await apiFetch<MinMaxChange>(`/admin/product-abc/minmax-save/${encodeURIComponent(branchId)}`, { method: "POST", body: {} });
  if (!result.ok) return averageFailure(result.error);
  const settings = await minMaxSettings(branchId);
  return { ok: true, data: result.data, settings: settings.ok ? settings.data : undefined };
}

/** Troca o corte das vendas atípicas usado na gravação e liga ou desliga a rotina. */
export async function saveMinMaxSettings(
  branchId: string,
  input: { sensitivity: string; floor: string; minSales: string; autoEnabled: boolean },
): Promise<MinMaxSettingsResult> {
  const body = {
    sensitivity: Number(input.sensitivity.trim().replace(",", ".")),
    floor: Number(input.floor),
    minSales: Number(input.minSales),
    autoEnabled: input.autoEnabled,
  };
  const result = await apiFetch(`/admin/product-abc/minmax-settings/${encodeURIComponent(branchId)}`, { method: "PUT", body });
  return result.ok ? minMaxSettings(branchId) : averageFailure(result.error);
}

/** Destrava o mínimo e o máximo travados à mão no passado: voltam a valer os da conta. */
export async function unlockProductStockLevel(branchId: string, productId: string): Promise<LockResult> {
  const path = `/admin/product-abc/stock-levels/${encodeURIComponent(branchId)}/${encodeURIComponent(productId)}`;
  const result = await apiFetch(path, { method: "PUT", body: { lock: null } });
  if (!result.ok) return averageFailure(result.error);
  revalidatePath(`/produtos/${productId}`);
  return { ok: true };
}

/** Grava o faceamento e o financiamento de um ou mais produtos na filial (tudo ou nada). */
export async function saveStockShelf(
  branchId: string,
  items: { productId: string; financing: number; facing: number; financingUntil?: string | null; facingUntil?: string | null }[],
): Promise<LockResult> {
  const result = await apiFetch(`/admin/product-abc/stock-shelf/${encodeURIComponent(branchId)}`, { method: "PUT", body: { items } });
  if (!result.ok) return averageFailure(result.error);
  refresh();
  return { ok: true };
}
