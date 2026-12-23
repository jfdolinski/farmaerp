import { cookies } from "next/headers";
import { apiFetch } from "@/lib/api";
import { ONBOARDING_COOKIE } from "@/lib/session-cookie";
import { type Onboarding, pendingBranches } from "./logic";
import { NoticeDialog } from "./notice-dialog";

/**
 * Aviso das despesas obrigatórias, uma vez por login: a entrada deixa um cookie quando há pendência,
 * e fechar o aviso o apaga. Se a consulta falhar, não aparece nada (nunca atrapalha a tela aberta).
 */
export async function OnboardingNotice() {
  if (!(await cookies()).has(ONBOARDING_COOKIE)) return null;
  const result = await apiFetch<Onboarding>("/admin/branch-onboarding");
  const pending = result.ok ? pendingBranches(result.data) : [];
  return pending.length > 0 ? <NoticeDialog branches={pending} /> : null;
}
