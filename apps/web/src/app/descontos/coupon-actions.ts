"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";

export interface CouponPayload {
  name: string;
  origin: string;
  discountKind: string;
  discountValue: number;
  minTotal: number | null;
  validFrom: string;
  validTo: string | null;
  periodTotal: number | null;
  periodDays: number | null;
  validityDays: number | null;
  code: string | null;
  partnerName: string | null;
  commissionPercent: number | null;
  oncePerCustomer: boolean;
  branchIds: string[];
  departmentIds: string[];
}

function handleFailure(error: ApiError) {
  if (error.code === "FA402") redirect("/login?next=/descontos&expired=1");
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

export async function createCoupon(payload: CouponPayload): Promise<{ error?: ApiError }> {
  const result = await apiFetch("/admin/coupons", { method: "POST", body: payload });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return {};
}

export async function setCouponStatus(id: string, action: "pause" | "resume" | "end"): Promise<{ error?: ApiError }> {
  const result = await apiFetch(`/admin/coupons/${encodeURIComponent(id)}/status`, { method: "POST", body: { action } });
  if (!result.ok) return handleFailure(result.error);
  refresh();
  return {};
}
