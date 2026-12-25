"use client";

import { useParams, usePathname } from "next/navigation";
import { useEffect } from "react";
import { counts, repeated, screenPattern, tabCode } from "./usage-logic";

let lastScreen: { key: string; at: number } | undefined;
let lastTab: { key: string; at: number } | undefined;

/**
 * Conta a tela aberta (sem `tab`) ou a aba aberta dentro dela, para Plataforma › Uso do sistema.
 * Roda no navegador, então a página carregada antes da hora pelo Next não conta. Vai só o código da
 * tela; falhou, ninguém percebe: contar o uso nunca atrapalha a tela.
 */
export function useScreenUsage(tab = ""): void {
  const pathname = usePathname();
  const screen = screenPattern(pathname, useParams());
  const active = counts(pathname);
  const code = tabCode(tab);
  // O caminho completo na dependência: abrir outra venda conta de novo, mudar um filtro da tela não.
  useEffect(() => {
    if (!active) return;
    const now = Date.now();
    const key = `${pathname}|${tab}`;
    if (repeated(tab ? lastTab : lastScreen, key, now)) return;
    if (tab) lastTab = { key, at: now };
    else lastScreen = { key, at: now };
    void fetch("/uso-de-tela", {
      method: "POST",
      keepalive: true,
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ screen, tab: code }),
    }).catch(() => undefined);
  }, [active, pathname, screen, tab, code]);
}

/** Para a tela que não usa o menu (Consulta de preços). */
export function ScreenUsage() {
  useScreenUsage();
  return null;
}
