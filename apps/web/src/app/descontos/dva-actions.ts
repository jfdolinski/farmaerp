"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";

async function send(path: string, method: "POST" | "DELETE", body?: unknown): Promise<{ error?: ApiError }> {
  const result = await apiFetch(path, { method, body });
  if (result.ok) {
    refresh();
    return {};
  }
  if (result.error.code === "FA402") redirect("/login?next=/descontos&expired=1");
  if (result.error.code === "FA403") redirect("/trocar-senha");
  return { error: result.error };
}

export async function setDvaBudget(payload: { branchIds: string[]; amount: number; maxPerSale: number | null }) {
  return send("/admin/dva/budget", "POST", payload);
}

export async function createDvaCompetitor(payload: { branchIds: string[]; name: string }) {
  return send("/admin/dva/competitors", "POST", payload);
}

export async function removeDvaCompetitor(id: string) {
  return send(`/admin/dva/competitors/${encodeURIComponent(id)}`, "DELETE");
}
