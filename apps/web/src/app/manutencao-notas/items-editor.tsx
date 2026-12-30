"use client";

import Link from "next/link";
import { type KeyboardEvent, type ReactNode, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { costText, moneyText, quantityText } from "../notas/format";
import { saveFractions } from "./actions";
import own from "./delete-entry.module.css";
import { fractionChanges, fractionInput, parseFraction, stockAfter } from "./fraction-edit";
import { formatDecimalText, QUANTITY } from "../shell/decimal-field";
import { ReasonInput } from "../shell/reason-input";

export interface MaintenanceItem {
  id: string;
  item_number: number;
  supplier_code: string;
  barcode: string | null;
  description: string;
  ncm: string | null;
  cfop: string;
  discount_value: string;
  st_value: string;
  ipi_value: string;
  product_kind: string | null;
  unit: string;
  quantity: string;
  unit_price: string;
  products_value: string;
  product_id: string | null;
  product_code: string | null;
  product_name: string | null;
  fraction: string | null;
  stock_quantity: string | null;
  posting: { unit_cost: string | null; average_cost: string | null; new_average_cost: string | null } | null;
}

const localError = (code: string, message: string, action: string): ApiError => ({
  code,
  message,
  action,
  traceId: null,
  retryable: false,
});

/** Enter num campo da edição não envia nada: salvar é só pelo botão. */
const noEnter = (event: KeyboardEvent<HTMLElement>) => {
  if (event.key === "Enter") event.preventDefault();
};

/**
 * Itens da nota só para consulta. Quem pode lançar notas edita, e só o fracionamento: Salvar pede o
 * motivo e manda todos os itens alterados de uma vez.
 */
export function ItemsEditor({
  invoiceId,
  items,
  canEdit,
  canNegative,
  lockedReason,
  details,
  sideAction,
}: {
  invoiceId: string;
  items: MaintenanceItem[];
  /** Lotes, tipo do produto e impostos do XML de cada item, montados no servidor (só consulta). */
  details: Record<string, ReactNode>;
  canEdit: boolean;
  canNegative: boolean;
  /** Por que a nota não pode mais ter o fracionamento alterado (ex.: devolução ao fornecedor). */
  lockedReason: string | null;
  /** Ação ao lado do Editar (ex.: Excluir entrada); some durante a edição. */
  sideAction?: ReactNode;
}) {
  const [editing, setEditing] = useState(false);
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [asking, setAsking] = useState(false);
  const [reason, setReason] = useState("");
  const [error, setError] = useState<ApiError | undefined>();
  const [notice, setNotice] = useState<string | null>(null);
  const [pending, startTransition] = useTransition();

  const editable = (item: MaintenanceItem) => item.product_id !== null && item.fraction !== null;
  const changes = fractionChanges(items.filter(editable), drafts);
  const changedCount = changes.ok ? changes.items.length : 0;

  const start = () => {
    setDrafts(Object.fromEntries(items.filter(editable).map((item) => [item.id, fractionInput(item.fraction)])));
    setEditing(true);
    setAsking(false);
    setReason("");
    setError(undefined);
    setNotice(null);
  };
  const cancel = () => {
    setEditing(false);
    setAsking(false);
    setDrafts({});
    setReason("");
    setError(undefined);
  };
  const askReason = () => {
    if (!changes.ok) {
      setError(
        localError(
          "FA005",
          `Fracionamento inválido no ${changes.invalid.length === 1 ? "item" : "itens"} ${changes.invalid.join(", ")}.`,
          "Informe números maiores que zero, com até 3 casas. Exemplo: 10 ou 2,5.",
        ),
      );
      return;
    }
    if (changes.items.length === 0) {
      setError(localError("FA765", "Nenhum fracionamento foi alterado.", "Mude o fracionamento de algum item ou clique em Cancelar."));
      return;
    }
    setError(undefined);
    setAsking(true);
  };
  const save = () => {
    if (!changes.ok || changes.items.length === 0) return;
    if (reason.trim() === "") {
      setError(localError("FA302", "Informe o motivo desta ação.", "Preencha o motivo e tente novamente."));
      return;
    }
    const sent = changes.items;
    startTransition(async () => {
      const result = await saveFractions(invoiceId, sent, reason);
      if (result.error) {
        // Volta para os campos, com o que foi digitado e o motivo, para corrigir e salvar de novo.
        setError(result.error);
        setAsking(false);
        return;
      }
      setEditing(false);
      setAsking(false);
      setDrafts({});
      setReason("");
      setError(undefined);
      setNotice(result.notice ?? null);
    });
  };

  return (
    <section className={styles.card}>
      <div className={styles.header}>
        <h2>Itens</h2>
        {!editing && (
          <div className={own.buttons}>
            {canEdit && !lockedReason && (
              <button type="button" onClick={start}>
                Editar
              </button>
            )}
            {sideAction}
          </div>
        )}
      </div>
      {lockedReason && <p className={styles.hint}>{lockedReason}</p>}
      {notice && !editing && (
        <p className={styles.success} role="status">
          {notice}
        </p>
      )}
      {editing && (
        <p className={styles.hint}>
          Só o fracionamento pode ser alterado. A diferença entra ou sai do estoque nos mesmos lotes, o custo do item e o custo
          médio são refeitos, e as próximas notas deste fornecedor já vêm com o novo fracionamento. As vendas feitas desde a
          entrada passam a usar o custo certo no Painel, em até 15 minutos.{" "}
          {canNegative
            ? "Se parte do que entrou já foi vendida ou baixada, o estoque fica negativo e o seu nome fica registrado."
            : "Se parte do que entrou já foi vendida ou baixada, só quem pode deixar o estoque negativo consegue fazer isso."}{" "}
          Os itens alterados são salvos juntos: se um deles não puder mudar, nenhum muda.
        </p>
      )}
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Item</th>
              <th>Descrição na nota</th>
              <th>Produto</th>
              <th>Quantidade</th>
              <th>Valor</th>
              <th>Fracionamento</th>
              <th>No estoque</th>
              <th>Custo por unidade</th>
            </tr>
          </thead>
          <tbody>
            {items.map((item) => {
              const draft = drafts[item.id] ?? "";
              const parsed = editing && editable(item) ? parseFraction(draft) : null;
              const after = parsed !== null && parsed !== Number(item.fraction) ? stockAfter(item.quantity, parsed) : null;
              return (
                <tr key={item.id}>
                  <td>{item.item_number}</td>
                  <td>
                    {item.description}
                    <small className={styles.hint}>
                      {[
                        `Código ${item.supplier_code}`,
                        item.barcode && `EAN ${item.barcode}`,
                        item.ncm && `NCM ${item.ncm}`,
                        `CFOP ${item.cfop}`,
                        Number(item.discount_value) !== 0 && `Desconto ${moneyText(item.discount_value)}`,
                        Number(item.ipi_value) !== 0 && `IPI ${moneyText(item.ipi_value)}`,
                        Number(item.st_value) !== 0 && `ICMS ST ${moneyText(item.st_value)}`,
                      ]
                        .filter(Boolean)
                        .join(" · ")}
                    </small>
                    {details[item.id]}
                  </td>
                  <td>
                    {item.product_id ? (
                      <Link href={`/produtos/${item.product_id}`}>
                        {item.product_code} · {item.product_name}
                      </Link>
                    ) : (
                      <span className={styles.warning}>Sem produto ligado</span>
                    )}
                  </td>
                  <td>
                    {quantityText(item.quantity)} {item.unit}
                    <small className={styles.hint}>× {moneyText(item.unit_price)}</small>
                  </td>
                  <td>{moneyText(item.products_value)}</td>
                  <td>
                    {editing && editable(item) ? (
                      <input
                        aria-label={`Fracionamento do item ${item.item_number}`}
                        inputMode="decimal"
                        size={8}
                        value={draft}
                        disabled={asking || pending}
                        onKeyDown={noEnter}
                        onChange={(event) => setDrafts({ ...drafts, [item.id]: event.target.value })}
                        onBlur={() => setDrafts({ ...drafts, [item.id]: formatDecimalText(draft, QUANTITY) })}
                      />
                    ) : (
                      quantityText(item.fraction)
                    )}
                  </td>
                  <td>
                    {after !== null ? (
                      <strong>
                        {quantityText(item.stock_quantity)} → {quantityText(after)}
                      </strong>
                    ) : (
                      quantityText(item.stock_quantity)
                    )}
                  </td>
                  <td>
                    {item.posting?.unit_cost ? costText(item.posting.unit_cost) : ""}
                    {item.posting?.new_average_cost && (
                      <small className={styles.hint}>
                        Custo médio{" "}
                        {item.posting.average_cost === null
                          ? `passou a ${costText(item.posting.new_average_cost)}`
                          : `de ${costText(item.posting.average_cost)} para ${costText(item.posting.new_average_cost)}`}
                      </small>
                    )}
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
      {editing && (
        <div className={styles.stack}>
          {asking && (
            <label>
              Motivo da alteração ({changedCount} {changedCount === 1 ? "item" : "itens"})
              <ReasonInput place="purchase.fraction"
                // Se a gravação falhar, o motivo volta como estava.
                defaultValue={reason}
                autoFocus
                required
                size={50}
                disabled={pending}
                onKeyDown={noEnter}
                onValue={setReason}
              />
            </label>
          )}
          <div className={styles.actions}>
            {asking ? (
              <button type="button" onClick={save} disabled={pending}>
                {pending ? "Salvando..." : "Confirmar e salvar"}
              </button>
            ) : (
              <button type="button" onClick={askReason}>
                Salvar
              </button>
            )}
            <button type="button" onClick={cancel} disabled={pending}>
              Cancelar
            </button>
          </div>
        </div>
      )}
      <ErrorNotice error={error} />
    </section>
  );
}
