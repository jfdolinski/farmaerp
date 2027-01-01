"use client";

import { useRouter } from "next/navigation";
import { useEffect, useRef, useTransition } from "react";
import styles from "../notas/entrada.module.css";
import { dismissOnboardingNotice, openOnboarding } from "./actions";
import type { PendingBranch } from "./logic";
import own from "./onboarding.module.css";

export function NoticeDialog({ branches }: { branches: PendingBranch[] }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [pending, start] = useTransition();
  const router = useRouter();
  // Com este aviso já dispensado, a tela é refeita para abrir o seguinte, se houver.
  const dismiss = () =>
    start(async () => {
      await dismissOnboardingNotice();
      router.refresh();
    });
  useEffect(() => {
    if (dialog.current && !dialog.current.open) dialog.current.showModal();
  }, []);
  const missing = branches.some((branch) => branch.missing.length > 0);
  return (
    // Fechar pelo botão ou pela tecla Esc passa pelo mesmo lugar: o aviso só volta no próximo login.
    <dialog ref={dialog} className={styles.dialog} aria-labelledby="aviso-implantacao" onClose={dismiss}>
      <div className={styles.dialogBody}>
        <h2 id="aviso-implantacao">{missing ? "Faltam despesas obrigatórias" : "Despesas obrigatórias vencendo"}</h2>
        <p className={styles.dialogHint}>
          {missing
            ? "Estas filiais não têm cadastro vigente das despesas abaixo. Sem ele, a despesa não entra no contas a pagar."
            : "A programação destas despesas termina em breve. Renove para continuarem no contas a pagar."}
        </p>
        <ul className={own.noticeList}>
          {branches.map((branch) => (
            <li key={branch.id}>
              <strong>{branch.name}</strong>
              {branch.missing.length > 0 && <span>Falta cadastrar: {branch.missing.join(", ")}</span>}
              {branch.ending.length > 0 && (
                <span className={own.muted}>
                  Vence em breve: {branch.ending.map((item) => `${item.name} (até ${item.until})`).join(", ")}
                </span>
              )}
            </li>
          ))}
        </ul>
        <form action={openOnboarding} className={styles.dialogActions}>
          <input type="hidden" name="branch" value={branches.length === 1 ? branches[0].id : ""} />
          <button type="button" onClick={() => dialog.current?.close()} disabled={pending}>
            Lembrar depois
          </button>
          <button type="submit" disabled={pending}>
            Cadastrar agora
          </button>
        </form>
      </div>
    </dialog>
  );
}
