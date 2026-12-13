"use client";

import Link from "next/link";
import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { dayText, levelLabel } from "../regras/format";
import { endDiscounts } from "./actions";
import { DiscountRow, discountText, groupingText, kindLabel, ncmText, STACKING_LABELS, STATUS_LABELS } from "./format";
import styles from "../terminais/page.module.css";
import grid from "./grade.module.css";

const STATUS_STYLES: Record<string, string> = {
  active: styles.active,
  scheduled: styles.pending,
  expired: styles.offline,
  ended: styles.offline,
};

/** A promoção importada acaba à meia-noite depois do último dia: mostra o último dia, como na planilha. */
const lastDay = (row: DiscountRow) =>
  row.promo_price !== null && row.valid_to ? new Date(Date.parse(row.valid_to) - 1).toISOString() : row.valid_to;

const dash = (value: string | number | null | undefined) => (value === null || value === undefined || value === "" ? "—" : value);

/** Grade dos descontos: dados do produto, seleção de várias linhas e exclusão em lote. */
export function DiscountGrid({ rows, canManage }: { rows: DiscountRow[]; canManage: boolean }) {
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [error, setError] = useState<ApiError | undefined>();
  const [done, setDone] = useState("");
  const [pending, start] = useTransition();

  // Só o que ainda não foi excluído pode ser marcado; a seleção vale para as linhas que estão na tela.
  const selectable = rows.filter((row) => row.status !== "ended").map((row) => row.id);
  const marked = selectable.filter((id) => selected.has(id));
  const allMarked = selectable.length > 0 && marked.length === selectable.length;

  const toggle = (id: string) =>
    setSelected((current) => {
      const next = new Set(current);
      if (!next.delete(id)) next.add(id);
      return next;
    });

  const remove = (ids: string[], question: string) => {
    if (!window.confirm(`${question} O desconto para de valer no caixa na hora e continua no histórico (situação "Excluídos").`)) return;
    setError(undefined);
    setDone("");
    start(async () => {
      const result = await endDiscounts(ids);
      if (result.error) {
        setError(result.error);
        return;
      }
      setSelected(new Set());
      setDone(result.ended === 1 ? "1 desconto excluído." : `${result.ended} descontos excluídos.`);
    });
  };

  return (
    <>
      {canManage && (
        <div className={styles.nav}>
          <button
            type="button"
            className={styles.danger}
            disabled={pending || marked.length === 0}
            onClick={() =>
              remove(marked, marked.length === 1 ? "Excluir o desconto selecionado?" : `Excluir os ${marked.length} descontos selecionados?`)
            }
          >
            Excluir selecionados ({marked.length})
          </button>
          <span className={styles.hint} role="status">
            {done || (marked.length === 0 ? "Marque as linhas para excluir várias de uma vez." : "")}
          </span>
        </div>
      )}
      <ErrorNotice error={error} />
      <div className={`${styles.tableWrap} ${grid.grid}`}>
        <table>
          <thead>
            <tr>
              {canManage && (
                <th className={grid.pick}>
                  <input
                    type="checkbox"
                    aria-label="Selecionar todos desta página"
                    checked={allMarked}
                    disabled={selectable.length === 0}
                    onChange={() => setSelected(allMarked ? new Set() : new Set(selectable))}
                  />
                </th>
              )}
              <th>Desconto</th>
              <th>Dá</th>
              <th>Código</th>
              <th>Produto</th>
              <th>Código de barras</th>
              <th>Fabricante</th>
              <th>NCM</th>
              <th>Agrupamento</th>
              <th>Filial</th>
              <th>Situação e validade</th>
              {canManage && <th className={grid.act}>Ações</th>}
            </tr>
          </thead>
          <tbody>
            {rows.map((row) => (
              <tr key={row.id}>
                {canManage && (
                  <td>
                    {row.status !== "ended" && (
                      <input
                        type="checkbox"
                        aria-label={`Selecionar ${row.name}`}
                        checked={selected.has(row.id)}
                        onChange={() => toggle(row.id)}
                      />
                    )}
                  </td>
                )}
                <td className={grid.name}>
                  <strong>{row.name}</strong>
                  <small>
                    {kindLabel(row.kind)} · {STACKING_LABELS[row.stacking] ?? row.stacking}
                  </small>
                </td>
                <td>{discountText(row)}</td>
                <td>{dash(row.product_code)}</td>
                <td className={grid.product}>
                  {row.product_id ? (
                    <Link href={`/produtos/${row.product_id}`}>{row.product_name}</Link>
                  ) : row.level === "store_default" ? (
                    "Todos os produtos"
                  ) : (
                    <>
                      {levelLabel(row.level)}
                      {row.target_name && <small>{row.target_name}</small>}
                    </>
                  )}
                </td>
                <td className={grid.nowrap}>{dash(row.barcode)}</td>
                <td>{dash(row.manufacturer)}</td>
                <td className={grid.nowrap}>{dash(ncmText(row.ncm))}</td>
                <td>{dash(groupingText(row))}</td>
                <td>{row.branch_id ? row.branch_name : "Rede inteira"}</td>
                <td className={grid.nowrap}>
                  <span className={`${styles.badge} ${STATUS_STYLES[row.status] ?? ""}`}>{STATUS_LABELS[row.status] ?? row.status}</span>
                  <small>
                    {dayText(row.valid_from)} {row.valid_to ? `até ${dayText(lastDay(row))}` : "· sem data final"}
                  </small>
                  {row.reason && <small>{row.reason}</small>}
                </td>
                {canManage && (
                  <td className={grid.act}>
                    {row.status !== "ended" && (
                      <button
                        type="button"
                        className={styles.danger}
                        disabled={pending}
                        onClick={() => remove([row.id], `Excluir o desconto "${row.name}"?`)}
                      >
                        Excluir
                      </button>
                    )}
                  </td>
                )}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </>
  );
}
