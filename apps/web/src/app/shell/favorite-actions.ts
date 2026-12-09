"use server";

import { apiFetch } from "@/lib/api";

/** Põe ou tira a tela dos favoritos. Devolve a lista salva, ou nulo se não deu (o menu volta ao que era). */
export async function saveFavoriteScreen(href: string, favorite: boolean): Promise<string[] | null> {
  const result = await apiFetch<string[]>("/admin/favorite-screens", { method: "PUT", body: { href, favorite } });
  return result.ok ? result.data : null;
}
