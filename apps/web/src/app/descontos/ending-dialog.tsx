"use client";

import { useEffect, useRef, useTransition } from "react";
import notice from "../implantacao-de-filiais/onboarding.module.css";
import dialogs from "../notas/entrada.module.css";
import { levelLabel } from "../regras/format";
import { dismissEndingNotice, openEndingDiscounts } from "./actions";
import { type EndingDiscounts, endingText } from "./format";

const target = (row: EndingDiscounts["rows"][number]) =>
  row.level === "store_default" ? "Todos os produtos" : row.level === "product" ? row.target_name : `${levelLabel(row.level)} ${row.target_name ?? ""}`;

export function EndingDialog({ ending }: { ending: EndingDiscounts }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [pending, start] = useTransition();
  useEffect(() => {
    if (dialog.current && !dialog.current.open) dialog.current.showModal();
  }, []);
  const more = ending.total - ending.rows.length;
  return (
    // Fechar pelo botão ou pela tecla Esc passa pelo mesmo lugar: o aviso só volta no próximo login.
    <dialog ref={dialog} className={dialogs.dialog} aria-labelledby="aviso-descontos" onClose={() => start(dismissEndingNotice)}>
      <div className={dialogs.dialogBody}>
        <h2 id="aviso-descontos">{ending.total === 1 ? "1 desconto está terminando" : `${ending.total} descontos estão terminando`}</h2>
        <p className={dialogs.dialogHint}>Depois do último dia o caixa deixa de dar o desconto. Prorrogue os que devem continuar.</p>
        <ul className={notice.noticeList}>
          {ending.rows.map((row) => (
            <li key={row.id}>
              <span>
                <strong>{row.name}</strong> {endingText(row.last_day, ending.from)}
              </span>
              <span className={notice.muted}>
                {target(row)} · {row.branch_name ?? "Rede inteira"}
              </span>
            </li>
          ))}
          {more > 0 && <li className={notice.muted}>{more === 1 ? "e mais 1 desconto" : `e mais ${more} descontos`}</li>}
        </ul>
        <form action={openEndingDiscounts} className={dialogs.dialogActions}>
          <input type="hidden" name="from" value={ending.from} />
          <input type="hidden" name="to" value={ending.to} />
          <button type="button" onClick={() => dialog.current?.close()} disabled={pending}>
            Lembrar depois
          </button>
          <button type="submit" disabled={pending}>
            Prorrogar
          </button>
        </form>
      </div>
    </dialog>
  );
}
