import type { ApiError, ApiResult } from "@/lib/api";

/** Erros que a tela mostra sem passar pela API; vêm prontos do servidor (o catálogo só existe lá). */
export type DeskErrors = Record<"FA001" | "FA402" | "FA593" | "FA594" | "FA595" | "FA239" | "FA251" | "FA252", ApiError>;

/** Consulta pela retaguarda; qualquer falha volta como erro do catálogo, pronto para mostrar. */
export async function request<T>(url: string, errors: DeskErrors, init?: RequestInit): Promise<ApiResult<T>> {
  try {
    const response = await fetch(url, { cache: "no-store", ...init });
    // Sem o cookie, a retaguarda manda para a tela de entrada.
    if (response.redirected && new URL(response.url).pathname.startsWith("/login")) return { ok: false, error: errors.FA402 };
    const payload: unknown = await response.json();
    return response.ok ? { ok: true, data: payload as T } : { ok: false, error: payload as ApiError };
  } catch {
    return { ok: false, error: errors.FA001 };
  }
}
