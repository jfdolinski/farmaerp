"use client";

import Link from "next/link";
import { useMemo } from "react";
import { nbsText, ncmText } from "../produtos/tax";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";

export interface NcmRow {
  code: string;
  description: string;
  active: boolean;
  states: string;
  incomplete: string;
  products: string;
}

export interface NbsRow {
  code: string;
  description: string;
  active: boolean;
  lc116_item: string | null;
  iss_rate: string | null;
  municipalities: number;
  products: string;
}

type CodeRow = NcmRow | NbsRow;

// Os números do Catálogo vêm como texto, às vezes com vírgula.
const rate = (value: string | null) => {
  if (value === null || value === "") return null;
  const number = Number(value.replace(",", "."));
  return Number.isNaN(number) ? value : `${number.toLocaleString("pt-BR", { maximumFractionDigits: 4 })}%`;
};

const description = <Row extends CodeRow>(): DataTableColumn<Row> => ({
  ...textColumn<Row>("description", "Descrição", (row) => row.description),
  render: (row) => (
    <>
      {row.description}
      {!row.active && <span className={styles.badge}>Fora da tabela</span>}
    </>
  ),
});

/** Resultado da busca de NCM ou NBS na tabela padrão; [detailHref] é o endereço da busca, que recebe o código. */
export function CodeTable({
  ncm,
  nbs,
  detailHref,
  userId,
  resetKey,
}: {
  ncm: NcmRow[] | null;
  nbs: NbsRow[] | null;
  detailHref: string;
  userId: string;
  resetKey: string;
}) {
  const ncmColumns = useMemo<DataTableColumn<NcmRow>[]>(
    () => [
      {
        ...textColumn<NcmRow>("code", "Código", (row) => `${ncmText(row.code)} ${row.code}`),
        sort: (row) => row.code,
        render: (row) => <Link href={`${detailHref}&codigo=${row.code}`}>{ncmText(row.code)}</Link>,
      },
      description<NcmRow>(),
      {
        ...numberColumn<NcmRow>("states", "Estados com regra", (row) => row.states),
        render: (row) => (
          <>
            {Number(row.states).toLocaleString("pt-BR")}
            {Number(row.incomplete) > 0 && <span className={styles.warning}> · {Number(row.incomplete).toLocaleString("pt-BR")} incompleta(s)</span>}
          </>
        ),
      },
      numberColumn("products", "Produtos", (row) => row.products),
    ],
    [detailHref],
  );
  const nbsColumns = useMemo<DataTableColumn<NbsRow>[]>(
    () => [
      {
        ...textColumn<NbsRow>("code", "Código", (row) => `${nbsText(row.code)} ${row.code}`),
        sort: (row) => row.code,
        render: (row) => <Link href={`${detailHref}&codigo=${row.code}`}>{nbsText(row.code)}</Link>,
      },
      description<NbsRow>(),
      textColumn<NbsRow>("lc116", "Item da LC 116", (row) => row.lc116_item),
      { id: "iss", label: "ISS", numeric: true, text: (row) => rate(row.iss_rate) ?? "", sort: (row) => Number((row.iss_rate ?? "0").replace(",", ".")) || 0 },
      numberColumn<NbsRow>("products", "Produtos", (row) => row.products),
    ],
    [detailHref],
  );
  const shared = {
    defaultSort: { id: "code", desc: false },
    resetKey,
    itemLabel: ["código", "códigos"] as [string, string],
    emptyText: "Nenhum código encontrado.",
  };
  if (ncm) return <DataTable rows={ncm} columns={ncmColumns} storageKey={`suri.tabela.ncm.${userId}`} rowKey={(row) => row.code} {...shared} />;
  return <DataTable rows={nbs ?? []} columns={nbsColumns} storageKey={`suri.tabela.nbs.${userId}`} rowKey={(row) => row.code} {...shared} />;
}
