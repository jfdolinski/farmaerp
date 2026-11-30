"use server";

import { apiFetch, type ApiError } from "@/lib/api";

/** Endereço de um CEP, como a API devolve. */
export interface PostalAddress {
  postal_code: string;
  street: string | null;
  district: string | null;
  city: string;
  city_code: string | null;
  state: string;
}

export type PostalResult = { ok: true; data: PostalAddress } | { ok: false; error: ApiError };

/** CEP -> rua, bairro, cidade e UF (base da rede, ou ViaCEP pela API). */
export async function lookupPostalCode(postalCode: string): Promise<PostalResult> {
  const digits = postalCode.replace(/\D/g, "");
  if (digits.length !== 8) return { ok: false, error: { code: "FA680", message: "CEP não encontrado.", action: "Confira o CEP ou procure a rua pelo nome." } as ApiError };
  const result = await apiFetch<PostalAddress>(`/admin/postal-codes/${digits}`);
  return result.ok ? { ok: true, data: result.data } : { ok: false, error: result.error };
}

/** Ruas da cidade pelo nome (precisa da UF, do nome e do código IBGE da cidade). */
export async function searchStreets(input: { state: string; city: string; cityCode: string; query: string }): Promise<PostalAddress[]> {
  if (input.query.trim().length < 3 || !/^\d{7}$/.test(input.cityCode) || !/^[A-Z]{2}$/.test(input.state) || !input.city.trim()) return [];
  const params = new URLSearchParams({ state: input.state, city: input.city.trim(), cityCode: input.cityCode, q: input.query.trim() });
  const result = await apiFetch<PostalAddress[]>(`/admin/postal-codes?${params.toString()}`);
  return result.ok ? result.data : [];
}
