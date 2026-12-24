"use client";

import { useCallback } from "react";

/**
 * Mede o campo do leitor e guarda a altura em --scan-height no bloco da contagem: o cabeçalho da
 * tabela trava logo abaixo dele, mesmo quando o aviso da leitura ocupa mais de uma linha.
 */
export function useScanBarHeight() {
  return useCallback((bar: HTMLDivElement | null) => {
    const area = bar?.parentElement;
    if (!bar || !area) return;
    const measure = () => area.style.setProperty("--scan-height", `${bar.offsetHeight}px`);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(bar);
    return () => observer.disconnect();
  }, []);
}
