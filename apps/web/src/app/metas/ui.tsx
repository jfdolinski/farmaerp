"use client";

import { useActionState, useEffect, useRef, useState, useTransition } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { removeTarget, saveTarget, type TargetState } from "./actions";
import { formatDecimalOnBlur, MONEY, QUANTITY } from "../shell/decimal-field";

export function NewTargetForm({
  month,
  branches,
  sellers,
  manufacturers,
}: {
  month: string;
  branches: { branch_id: string; name: string }[];
  sellers: { branch_id: string; seller_id: string; name: string }[];
  manufacturers: string[];
}) {
  const [state, action, pending] = useActionState<TargetState, FormData>(saveTarget, {});
  const [branch, setBranch] = useState(branches[0]?.branch_id ?? "");
  const [kind, setKind] = useState("quantity");
  const form = useRef<HTMLFormElement>(null);
  const [, startTransition] = useTransition();
  // Depois de lançar, limpa só os campos digitados: filial, pessoa e tipo ficam para a próxima meta.
  useEffect(() => {
    if (!state.done) return;
    form.current?.querySelectorAll<HTMLInputElement>("input:not([type=hidden])").forEach((input) => {
      input.value = "";
    });
  }, [state]);
  const quantity = kind !== "manufacturer:revenue";

  return (
    <form
      ref={form}
      className={styles.stack}
      // Envio à mão: o envio automático limparia os campos de escolha, que a tela controla.
      onSubmit={(event) => {
        event.preventDefault();
        const data = new FormData(event.currentTarget);
        startTransition(() => action(data));
      }}
    >
      <input type="hidden" name="month" value={month} />
      <div className={styles.inline}>
        <label>
          Filial
          <select name="branchId" value={branch} onChange={(event) => setBranch(event.target.value)} required>
            {branches.map((item) => (
              <option key={item.branch_id} value={item.branch_id}>
                {item.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Para quem
          <select name="sellerId" defaultValue="">
            <option value="">A filial toda</option>
            {sellers
              .filter((item) => item.branch_id === branch)
              .map((item) => (
                <option key={item.seller_id} value={item.seller_id}>
                  {item.name}
                </option>
              ))}
          </select>
        </label>
        <label>
          Meta de
          <select name="kind" value={kind} onChange={(event) => setKind(event.target.value)}>
            <option value="quantity">Quantidade (todas as unidades)</option>
            <option value="coupons">Cupons (quantidade de vendas)</option>
            <option value="product">Unidades de um produto</option>
            <option value="manufacturer:quantity">Unidades de um fabricante</option>
            <option value="manufacturer:revenue">Faturamento de um fabricante</option>
          </select>
        </label>
        {kind === "product" && (
          <label>
            Produto (código ou código de barras)
            <input name="product" maxLength={60} required size={22} />
          </label>
        )}
        {kind.startsWith("manufacturer") && (
          <label>
            Fabricante
            <input name="manufacturer" list="metas-fabricantes" maxLength={120} required size={26} autoComplete="off" />
            <datalist id="metas-fabricantes">
              {manufacturers.map((name) => (
                <option key={name} value={name} />
              ))}
            </datalist>
          </label>
        )}
        <label>
          {kind === "coupons" ? "Cupons no mês" : quantity ? "Unidades no mês" : "Valor no mês (R$)"}
          <input name="amount" inputMode="decimal" onBlur={formatDecimalOnBlur(kind === "coupons" || quantity ? QUANTITY : MONEY)} required size={12} placeholder={quantity ? "100" : "5.000,00"} />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Lançar meta"}
        </button>
      </div>
      <p className={styles.hint}>
        Lançar de novo a mesma meta (mesma filial, pessoa, tipo e alvo) só muda o valor. A meta de faturamento geral da
        filial e dos vendedores continua no Painel, aba Metas.
      </p>
      <ErrorNotice error={state.error} />
      {state.done && (
        <p className={styles.success} role="status">
          Meta lançada.
        </p>
      )}
    </form>
  );
}

export function RemoveTargetButton({ id, label }: { id: string; label: string }) {
  const [state, action, pending] = useActionState<TargetState, FormData>(removeTarget, {});
  return (
    <form
      action={action}
      onSubmit={(event) => {
        if (!window.confirm(`Tirar a meta de ${label}?`)) event.preventDefault();
      }}
    >
      <input type="hidden" name="id" value={id} />
      <button type="submit" disabled={pending} aria-label={`Tirar a meta de ${label}`}>
        Tirar
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}
