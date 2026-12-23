"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import type { GoalChange, GrowthChange } from "./goal-logic";

export interface GoalResult {
  error?: ApiError;
  /** Quantas metas mudaram. */
  changed?: number;
}

function failure(error: ApiError): GoalResult {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/cadastro-de-metas")}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

export async function saveGoals(month: string, goals: GoalChange[]): Promise<GoalResult> {
  const result = await apiFetch<{ changed: number }>("/admin/goals", { method: "PUT", body: { month, goals }, timeoutMs: 30_000 });
  if (!result.ok) return failure(result.error);
  refresh();
  return { changed: result.data.changed };
}

export async function generateGoals(month: string, branchId: string): Promise<GoalResult> {
  const result = await apiFetch<{ changed: number }>("/admin/goals/generate", { method: "POST", body: { month, branchId: branchId || null }, timeoutMs: 30_000 });
  if (!result.ok) return failure(result.error);
  refresh();
  return { changed: result.data.changed };
}

export async function saveGrowth(change: GrowthChange): Promise<GoalResult> {
  const result = await apiFetch("/admin/goals/growth", { method: "PUT", body: change });
  if (!result.ok) return failure(result.error);
  refresh();
  return { changed: 1 };
}
