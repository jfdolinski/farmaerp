"use client";

import { type KeyboardEvent, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../notas/entrada.module.css";
import own from "./delete-entry.module.css";
import { dayText, moneyText } from "../notas/format";
import { deleteEntry, type DeletePreview, loadDeletePreview } from "./actions";

const STATUS_TEXT: Record<string, string> = { partial: "Baixa parcial", paid: "Pago" };

const plural = (count: number, one: string, many: string) => `${count} ${count === 1 ? one : many}`;

/**
 * Botão "Excluir entrada" da manutenção de notas. Abre a confirmação com a prévia do banco: o que é
 * desfeito, o que fica (títulos com baixa) e o motivo, obrigatório.
 */
export function DeleteEntry({
  invoiceId,
  label,
  blockedReason,
}: {
  invoiceId: string;
  /** "Nota 123 / 1" — vai no aviso da lista depois de excluir. */
  label: string;
  /** Por que a entrada não pode ser excluída (ex.: devolução ao fornecedor); o botão fica desligado. */
  blockedReason: string | null;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [preview, setPreview] = useState<DeletePreview | null>(null);
  const [reason, setReason] = useState("");
  const [error, setError] = useState<ApiError | undefined>();
  const [loading, startLoading] = useTransition();
  const [pending, startDelete] = useTransition();

  const open = () => {
    setPreview(null);
    setReason("");
    setError(undefined);
    dialog.current?.showModal();
    startLoading(async () => {
      const result = await loadDeletePreview(invoiceId);
      if (result.error) setError(result.error);
      else setPreview(result.preview ?? null);
    });
  };
  const confirm = () => {
    if (reason.trim() === "") {
      setError({ code: "FA302", message: "Informe o motivo desta ação.", action: "Preencha o motivo e tente novamente.", traceId: null, retryable: false });
      return;
    }
    setError(undefined);
    startDelete(async () => {
      // Deu certo, a ação leva para a lista; aqui só volta o erro.
      const result = await deleteEntry(invoiceId, reason, label);
      if (result?.error) setError(result.error);
    });
  };
  const noEnter = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "Enter") {
      event.preventDefault();
      confirm();
    }
  };
  const kept = preview?.kept_titles ?? [];

  return (
    <>
      <button
        type="button"
        className={own.deleteButton}
        onClick={open}
        disabled={blockedReason !== null}
        title={blockedReason ?? "Desfaz a entrada desta nota"}
      >
        Excluir entrada
      </button>
      <dialog
        ref={dialog}
        className={styles.dialog}
        aria-labelledby="excluir-entrada-titulo"
        onClick={(event) => {
          // Clique fora da caixa fecha (menos durante a exclusão).
          if (event.target === dialog.current && !pending) dialog.current?.close();
        }}
      >
        <div className={styles.dialogBody}>
          <h2 id="excluir-entrada-titulo">Excluir a entrada da {label}</h2>
          {loading && <p className={styles.dialogHint}>Conferindo o que será desfeito...</p>}
          {preview && (
            <>
              <p>Tudo o que a entrada fez é desfeito:</p>
              <ul className={styles.dialogHint}>
                <li>
                  {plural(preview.items, "item sai", "itens saem")} do estoque, nos mesmos lotes, e o custo médio volta ao de antes.
                </li>
                {preview.order_receipts > 0 && (
                  <li>As baixas no pedido de compra são desfeitas ({plural(preview.order_receipts, "pedido", "pedidos")}).</li>
                )}
                {preview.open_titles > 0 && (
                  <li>
                    {plural(preview.open_titles, "título sem baixa é excluído", "títulos sem baixa são excluídos")} do contas a pagar (
                    {moneyText(preview.open_total)}).
                  </li>
                )}
                <li>
                  Os preços continuam como estão.
                  {preview.scheduled_prices > 0 &&
                    ` ${plural(preview.scheduled_prices, "preço agendado que ainda não entrou é cancelado", "preços agendados que ainda não entraram são cancelados")}.`}
                </li>
                <li>A nota sai das notas lançadas e pode ser importada de novo, pelo mesmo XML.</li>
              </ul>
              {kept.length > 0 && (
                <div className={own.warningBox} role="alert">
                  <strong>
                    {kept.length === 1
                      ? "Um título desta nota já tem baixa e fica como está."
                      : `${kept.length} títulos desta nota já têm baixa e ficam como estão.`}
                  </strong>{" "}
                  Eles continuam no contas a pagar, com as baixas. Se a nota for importada de novo, voltam para ela e o contas a
                  pagar da nota pede só o restante.
                  <ul>
                    {kept.map((title) => (
                      <li key={title.line}>
                        Título {title.number ?? title.line}, vencimento {dayText(title.due_date)}: {moneyText(title.amount)},{" "}
                        {STATUS_TEXT[title.status] ?? title.status} ({moneyText(title.paid)} baixado)
                      </li>
                    ))}
                  </ul>
                </div>
              )}
              {preview.has_return && (
                <p className={own.warningBox} role="alert">
                  Esta nota tem devolução ao fornecedor: a entrada não pode ser excluída.
                </p>
              )}
              {preview.can_delete && (
                <label>
                  Motivo
                  <input
                    autoFocus
                    required
                    maxLength={500}
                    value={reason}
                    disabled={pending}
                    onKeyDown={noEnter}
                    onChange={(event) => setReason(event.target.value)}
                  />
                </label>
              )}
              {!preview.can_delete && !preview.has_return && (
                <p className={styles.dialogHint}>Você não tem permissão para excluir a entrada de notas nesta filial.</p>
              )}
            </>
          )}
          <ErrorNotice error={error} />
          <div className={styles.dialogActions}>
            <button type="button" onClick={() => dialog.current?.close()} disabled={pending}>
              Voltar
            </button>
            {preview?.can_delete && (
              <button type="button" className={styles.discardConfirm} onClick={confirm} disabled={pending}>
                {pending ? "Excluindo…" : "Excluir entrada"}
              </button>
            )}
          </div>
        </div>
      </dialog>
    </>
  );
}
