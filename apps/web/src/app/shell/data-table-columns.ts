// Atalhos para montar as colunas da tabela padrão. Sem React: servem em qualquer lista.
import type { TableColumn } from "./data-table-logic";

type Extra<Row> = Partial<Pick<TableColumn<Row>, "hidden" | "numeric">>;

/** Coluna de texto: o que aparece é o que ordena e o que a pesquisa encontra. Vazio fica em branco. */
export function textColumn<Row>(id: string, label: string, value: (row: Row) => string | null | undefined, extra: Extra<Row> = {}): TableColumn<Row> {
  return { id, label, text: (row) => value(row) ?? "", sort: (row) => value(row) ?? "", ...extra };
}

/** Coluna de número: ordena pelo valor e mostra o texto formatado. Sem valor fica em branco e ordena como zero. */
export function numberColumn<Row>(
  id: string,
  label: string,
  value: (row: Row) => number | string | null | undefined,
  format: (value: number) => string = (number) => number.toLocaleString("pt-BR"),
  extra: Extra<Row> = {},
): TableColumn<Row> {
  const number = (row: Row) => {
    const raw = value(row);
    return raw === null || raw === undefined || raw === "" ? null : Number(raw);
  };
  return {
    id,
    label,
    numeric: true,
    text: (row) => {
      const amount = number(row);
      return amount === null || Number.isNaN(amount) ? "" : format(amount);
    },
    sort: (row) => number(row) ?? 0,
    ...extra,
  };
}

/** Coluna de data ou momento: ordena pelo valor ISO e mostra o texto formatado. */
export function dateColumn<Row>(id: string, label: string, value: (row: Row) => string | null | undefined, format: (iso: string) => string, extra: Extra<Row> = {}): TableColumn<Row> {
  return { id, label, text: (row) => (value(row) ? format(value(row) as string) : ""), sort: (row) => value(row) ?? "", ...extra };
}
