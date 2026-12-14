"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import { type ItemOperationState, setItemOperation } from "./item-operation-actions";

export interface ItemOperations {
  can_edit: boolean;
  options: { id: string; name: string }[];
  items: {
    item_id: string;
    item_number: number;
    description: string;
    cfop: string;
    entry_cfop: string | null;
    operation_id: string | null;
    operation_name: string | null;
    manual: boolean;
    moves_stock: boolean;
    generates_finance: boolean;
    updates_cost: boolean;
  }[];
}

type Row = ItemOperations["items"][number];

/** O que a operação faz com o item no lançamento, em palavras. */
function effects(row: Row) {
  return [
    row.moves_stock ? "entra no estoque" : "não entra no estoque",
    row.generates_finance ? "gera contas a pagar" : "não gera contas a pagar",
    row.updates_cost ? "atualiza o custo" : "não atualiza o custo",
  ].join(" · ");
}

function OperationChoice({ invoiceId, row, options }: { invoiceId: string; row: Row; options: ItemOperations["options"] }) {
  const [state, action, pending] = useActionState<ItemOperationState, FormData>(setItemOperation, {});
  // A operação gravada pode ter sido desativada depois: continua aparecendo na lista deste item.
  const list =
    row.manual && row.operation_id && !options.some((option) => option.id === row.operation_id)
      ? [...options, { id: row.operation_id, name: row.operation_name ?? "" }]
      : options;
  return (
    <form action={action} onSubmit={keepValues(action)} className={styles.inline}>
      <input type="hidden" name="invoiceId" value={invoiceId} />
      <input type="hidden" name="itemId" value={row.item_id} />
      <select name="operationId" defaultValue={row.manual ? (row.operation_id ?? "") : ""} aria-label={`Operação do item ${row.item_number}`}>
        <option value="">Automática, pelo CFOP</option>
        {list.map((option) => (
          <option key={option.id} value={option.id}>
            {option.name}
          </option>
        ))}
      </select>
      <button type="submit" disabled={pending}>
        {pending ? "Salvando..." : "Aplicar"}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Operação (cadastro de operações) de cada item da nota e o efeito dela no lançamento. */
export function ItemOperationsSection({ invoiceId, data }: { invoiceId: string; data: ItemOperations }) {
  const missing = data.items.filter((row) => !row.operation_id).length;
  return (
    <section className={styles.card}>
      <h2>Operação dos itens</h2>
      <p className={styles.hint}>
        A operação de cada item vem do CFOP da nota, convertido para o CFOP de entrada (Fiscal › Operações), e decide o que
        acontece no lançamento.
        {data.can_edit ? " Antes de lançar, você pode escolher outra operação para um item." : ""}
      </p>
      {missing > 0 && (
        <p className={styles.warning}>
          {missing === 1 ? "1 item está" : `${missing} itens estão`} sem operação no cadastro e{" "}
          {missing === 1 ? "entra" : "entram"} como compra: estoque, contas a pagar e custo.
        </p>
      )}
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Item</th>
              <th>CFOP da nota</th>
              <th>CFOP de entrada</th>
              <th>Operação</th>
              <th>No lançamento</th>
              {data.can_edit && <th>Escolher</th>}
            </tr>
          </thead>
          <tbody>
            {data.items.map((row) => (
              <tr key={row.item_id}>
                <td>
                  {row.item_number}. {row.description}
                </td>
                <td>{row.cfop}</td>
                <td>{row.entry_cfop ?? "sem conversão"}</td>
                <td>
                  {row.operation_name ?? "Sem operação (compra)"}
                  {row.manual && " · escolhida à mão"}
                </td>
                <td>{effects(row)}</td>
                {data.can_edit && (
                  <td>
                    {/* A chave muda com o que está gravado: depois de salvar, a lista mostra a escolha nova. */}
                    <OperationChoice key={`${row.operation_id}-${row.manual}`} invoiceId={invoiceId} row={row} options={data.options} />
                  </td>
                )}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}
