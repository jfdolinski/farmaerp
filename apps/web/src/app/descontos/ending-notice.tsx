import { cookies } from "next/headers";
import { apiFetch } from "@/lib/api";
import { ENDING_DISCOUNTS_COOKIE } from "@/lib/session-cookie";
import { EndingDialog } from "./ending-dialog";
import type { EndingDiscounts } from "./format";

/** Aviso dos descontos que terminam em até dois dias, uma vez por login. Se a consulta falhar, não aparece nada. */
export async function EndingDiscountsNotice() {
  if (!(await cookies()).has(ENDING_DISCOUNTS_COOKIE)) return null;
  const result = await apiFetch<EndingDiscounts>("/admin/discount-rules/ending");
  return result.ok && result.data.total > 0 ? <EndingDialog ending={result.data} /> : null;
}
