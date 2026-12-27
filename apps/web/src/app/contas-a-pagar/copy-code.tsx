"use client";

import { useState } from "react";

/** Copia a linha digitável, para colar no aplicativo do banco. */
export function CopyCode({ line, title }: { line: string; title: string }) {
  const [copied, setCopied] = useState<"yes" | "no" | null>(null);
  return (
    <button
      type="button"
      title={line}
      aria-label={`Copiar o código de barras do ${title}`}
      onClick={async () => {
        try {
          await navigator.clipboard.writeText(line.replace(/\D/g, ""));
          setCopied("yes");
        } catch {
          setCopied("no");
        }
        setTimeout(() => setCopied(null), 2000);
      }}
    >
      {copied === "yes" ? "Copiado" : copied === "no" ? "Não deu para copiar" : "Copiar"}
    </button>
  );
}
