"use client";

import { useEffect } from "react";

/**
 * Texto digitado vai em maiúscula, como o banco grava. Vale para os campos de texto e as áreas de
 * texto de todas as telas; e-mail, senha, busca, número e data ficam como são. Um campo técnico
 * (chave Pix, servidor de e-mail, usuário de outro sistema) fica de fora com `data-keep-case`,
 * nele ou num elemento acima.
 */
export function UppercaseTyping() {
  useEffect(() => {
    const onInput = (event: Event) => {
      const field = event.target;
      if ((event as InputEvent).isComposing) return;
      const isText =
        field instanceof HTMLTextAreaElement ||
        (field instanceof HTMLInputElement && (field.type === "text" || field.type === ""));
      if (!isText || field.closest("[data-keep-case]")) return;
      const upper = field.value.toUpperCase();
      if (upper === field.value) return;
      const { selectionStart, selectionEnd } = field;
      // Pelo setter original: o React também enxerga o valor novo nos campos controlados.
      const prototype = field instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(prototype, "value")?.set?.call(field, upper);
      if (selectionStart !== null && selectionEnd !== null) field.setSelectionRange(selectionStart, selectionEnd);
    };
    // Na captura: roda antes do tratamento do React, que já lê o valor em maiúscula.
    document.addEventListener("input", onInput, true);
    return () => document.removeEventListener("input", onInput, true);
  }, []);
  return null;
}
