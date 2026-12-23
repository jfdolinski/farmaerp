"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import { catalogControl, ProductFormState, refreshLinked, RefreshLinkedState } from "./actions";
import styles from "../terminais/page.module.css";

export interface CatalogState {
  mode: "linked" | "blocked" | "detached" | "own" | "none";
  item_id: string | null;
  external_id: string | null;
}

const MODE_TEXT: Record<CatalogState["mode"], string> = {
  linked: "Segue o Catálogo. Com estoque, é atualizado todo dia. Sem estoque, só quando chega uma nota de compra ou quando você atualiza.",
  blocked:
    "Atualização bloqueada: o produto usa os dados e a tributação de quando foi bloqueado. Só muda quando alguém pedir para atualizar.",
  detached: "Desvinculado do Catálogo: os dados e a tributação são próprios deste produto e não mudam mais pelo Catálogo.",
  own: "Item próprio, fora do Catálogo externo.",
  none: "",
};

const CONFIRM: Record<string, string> = {
  block: "Bloquear a atualização? O produto fica com os dados e a tributação de hoje até alguém pedir para atualizar.",
  detach:
    "Desvincular do Catálogo? Os dados e a tributação de hoje ficam como próprios do produto e param de mudar até alguém vincular de novo.",
  unblock: "Voltar a seguir o Catálogo? Os dados e a tributação passam a vir do Catálogo de novo, já agora.",
};

const DONE: Record<string, string> = {
  refresh: "Atualizado pelo Catálogo.",
  block: "Atualização bloqueada.",
  unblock: "O produto voltou a seguir o Catálogo.",
  detach: "Produto desvinculado do Catálogo.",
};

/** Situação do produto com o Catálogo e as ações (quem cadastra produto). */
export function CatalogControl({ productId, state, canManage }: { productId: string; state: CatalogState; canManage: boolean }) {
  const [result, action, pending] = useActionState<ProductFormState & { last?: string }, FormData>(
    async (previous, form) => ({ ...(await catalogControl(previous, form)), last: String(form.get("catalogAction")) }),
    {},
  );
  if (state.mode === "none") return null;
  const buttons: { value: string; label: string }[] = [];
  if (state.mode === "linked") {
    buttons.push({ value: "refresh", label: "Atualizar pelo Catálogo" }, { value: "block", label: "Bloquear atualização" }, { value: "detach", label: "Desvincular" });
  } else if (state.mode === "blocked") {
    buttons.push({ value: "refresh", label: "Atualizar pelo Catálogo" }, { value: "unblock", label: "Voltar a seguir o Catálogo" }, { value: "detach", label: "Desvincular" });
  }
  return (
    <>
      <p className={state.mode === "linked" ? styles.hint : styles.warning}>{MODE_TEXT[state.mode]}</p>
      {canManage && buttons.length > 0 && (
        <form
          action={action}
          className={styles.inline}
          onSubmit={(event) => {
            const submitter = (event.nativeEvent as SubmitEvent).submitter as HTMLButtonElement | null;
            const message = submitter ? CONFIRM[submitter.value] : undefined;
            if (message && !window.confirm(message)) event.preventDefault();
          }}
        >
          <input type="hidden" name="productId" value={productId} />
          {buttons.map((button) => (
            <button key={button.value} type="submit" name="catalogAction" value={button.value} disabled={pending}>
              {pending ? "Aguarde..." : button.label}
            </button>
          ))}
        </form>
      )}
      {result.done && result.last && <p className={styles.hint}>{DONE[result.last]}</p>}
      <ErrorNotice error={result.error} />
    </>
  );
}

/** Atualizar pelo Catálogo todos os produtos vinculados (na lista de produtos). */
export function RefreshLinkedButton() {
  const [result, action, pending] = useActionState<RefreshLinkedState, FormData>(() => refreshLinked(), {});
  return (
    <form
      action={action}
      onSubmit={(event) => {
        if (!window.confirm("Atualizar pelo Catálogo todos os produtos vinculados? Os bloqueados e desvinculados ficam como estão.")) {
          event.preventDefault();
        }
      }}
    >
      <button type="submit" disabled={pending}>
        {pending ? "Começando..." : "Atualizar vinculados pelo Catálogo"}
      </button>
      {result.done && (
        <small className={styles.hint}>
          {(result.products ?? 0).toLocaleString("pt-BR")} produto(s) sendo atualizados. A tributação chega em alguns minutos.
        </small>
      )}
      <ErrorNotice error={result.error} />
    </form>
  );
}
