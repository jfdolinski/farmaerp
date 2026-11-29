"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";

export interface GoalState {
  error?: ApiError;
  done?: boolean;
}

/** Lança, muda ou tira (valor vazio) a meta do mês da filial ou de um vendedor. */
export async function saveGoal(_previous: GoalState, form: FormData): Promise<GoalState> {
  const raw = String(form.get("amount") ?? "").trim();
  const amount = raw === "" ? null : raw.includes(",") ? raw.replace(/\./g, "").replace(",", ".") : raw;
  const result = await apiFetch("/admin/dashboard/goals", {
    method: "POST",
    body: {
      branchId: String(form.get("branchId") ?? ""),
      month: String(form.get("month") ?? ""),
      sellerId: String(form.get("sellerId") ?? "") || null,
      amount,
    },
  });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/?aba=metas")}&expired=1`);
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  refresh();
  return { done: true };
}
