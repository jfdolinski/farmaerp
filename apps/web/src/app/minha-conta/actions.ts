"use server";

import QRCode from "qrcode";
import { redirect } from "next/navigation";
import { apiFetch, catalogError, type ApiError } from "@/lib/api";
import { siteOrigin } from "./origin";

export interface LinkState {
  error?: ApiError;
  /** Código de vínculo, o QR Code dele e até quando vale. */
  link?: { code: string; qr: string; expiresAt: string };
}

/** Gera o código de vínculo do Suri Equipe para quem está na sessão. O anterior deixa de valer. */
export async function createPhoneLink(): Promise<LinkState> {
  const origin = await siteOrigin();
  if (!origin) return { error: catalogError("FA000") };
  const result = await apiFetch<{ code: string; expiresAt: string }>("/staff-app/link", { method: "POST", body: {} });
  if (!result.ok) {
    if (result.error.code === "FA402") redirect("/login?next=%2Fminha-conta&expired=1");
    if (result.error.code === "FA403") redirect("/trocar-senha");
    return { error: result.error };
  }
  const { code, expiresAt } = result.data;
  // O celular abre esta página, que chama o app com o código (ou mostra o código para digitar).
  const url = `${origin}/app-equipe/vincular?codigo=${encodeURIComponent(code)}`;
  const qr = await QRCode.toDataURL(url, { margin: 1, width: 220, errorCorrectionLevel: "M" });
  return { link: { code, qr, expiresAt } };
}
