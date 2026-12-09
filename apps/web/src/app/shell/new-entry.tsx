"use client";

import { type ReactNode, useState } from "react";
import styles from "./shell.module.css";

/**
 * Cadastro novo atrás de um botão: a tela abre com a lista, e o formulário só aparece ao clicar em
 * Novo. Fechar esconde o formulário de novo (o que foi digitado se perde).
 */
export function NewEntry({ label, children }: { label: string; children: ReactNode }) {
  const [open, setOpen] = useState(false);
  if (!open) {
    return (
      <div className={styles.newEntry}>
        <button type="button" className={styles.newButton} onClick={() => setOpen(true)}>
          + {label}
        </button>
      </div>
    );
  }
  return (
    <div className={styles.newEntryOpen}>
      {children}
      <div className={styles.newEntry}>
        <button type="button" onClick={() => setOpen(false)}>
          Fechar
        </button>
      </div>
    </div>
  );
}
