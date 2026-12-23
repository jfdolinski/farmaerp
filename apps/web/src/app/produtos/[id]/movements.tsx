import Link from "next/link";
import { MOVEMENT_LABELS, quantityText } from "../../estoque/format";
import styles from "../../terminais/page.module.css";

export interface ProductMovement {
  id: string;
  branch_name: string;
  batch_number: string | null;
  movement_type: string;
  quantity: number;
  /** Saldo da filial logo depois desta movimentação. */
  balance: number;
  reason: string | null;
  fefo_override: boolean;
  reversal: boolean;
  reversed: boolean;
  occurred_at: string;
  author: string | null;
  /** De onde veio; vazio quando não há documento ou a pessoa não pode vê-lo. */
  document: { kind: string; id: string | null; label: string | null } | null;
}

export interface ProductMovements {
  total: number;
  perPage: number;
  items: ProductMovement[];
}

const DOCUMENTS: Record<string, { text: string; path?: string }> = {
  sale: { text: "Venda", path: "/vendas" },
  sale_cancel: { text: "Cancelamento da venda", path: "/vendas" },
  sale_return: { text: "Devolução", path: "/devolucoes" },
  purchase_invoice: { text: "Nota de compra", path: "/notas" },
  imported_sale: { text: "Venda importada", path: "/vendas-importadas" },
  imported_note: { text: "Nota importada", path: "/notas-importadas" },
  stock_count: { text: "Inventário", path: "/inventario" },
  transfer: { text: "Transferência com" },
};

const moment = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

function Origin({ row }: { row: ProductMovement }) {
  const kind = row.document && DOCUMENTS[row.document.kind];
  if (!row.document || !kind) return "—";
  const text = [kind.text, row.document.label].filter(Boolean).join(" ");
  return kind.path && row.document.id ? <Link href={`${kind.path}/${row.document.id}`}>{text}</Link> : text;
}

/** Todas as movimentações do produto, da mais recente para a mais antiga, por páginas. */
export function MovementList({ data, page, base, branches, branch, type }: {
  data: ProductMovements;
  page: number;
  /** Endereço do produto, sem parâmetros. */
  base: string;
  branches: { id: string; name: string }[];
  branch: string;
  type: string;
}) {
  const pages = Math.max(1, Math.ceil(data.total / data.perPage));
  const href = (target: number) => {
    const query = new URLSearchParams({ aba: "movimentacoes" });
    if (branch) query.set("filial", branch);
    if (type) query.set("tipo", type);
    if (target > 1) query.set("pagina", String(target));
    return `${base}?${query.toString()}`;
  };
  const pager = pages > 1 && (
    <nav className={styles.inline} aria-label="Páginas das movimentações">
      {page > 1 && <Link href={href(page - 1)}>Mais recentes</Link>}
      <span>
        Página {page} de {pages}
      </span>
      {page < pages && <Link href={href(page + 1)}>Mais antigas</Link>}
    </nav>
  );
  return (
    <section className={styles.card}>
      <h2>Movimentações</h2>
      <form action={base} className={styles.inline}>
        <input type="hidden" name="aba" value="movimentacoes" />
        {branches.length > 1 && (
          <label>
            Filial
            <select name="filial" defaultValue={branch}>
              <option value="">Todas</option>
              {branches.map((row) => (
                <option key={row.id} value={row.id}>
                  {row.name}
                </option>
              ))}
            </select>
          </label>
        )}
        <label>
          Tipo
          <select name="tipo" defaultValue={type}>
            <option value="">Todos</option>
            {Object.entries(MOVEMENT_LABELS).map(([id, label]) => (
              <option key={id} value={id}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <button type="submit">Ver</button>
      </form>
      {data.total === 0 ? (
        <p className={styles.hint}>{branch || type ? "Nenhuma movimentação com estes filtros." : "Este produto ainda não teve movimentação."}</p>
      ) : (
        <>
          <p className={styles.hint}>
            {data.total.toLocaleString("pt-BR")} {data.total === 1 ? "movimentação" : "movimentações"}, da mais recente para a mais antiga. O saldo é o da
            filial logo depois de cada uma.
          </p>
          {data.items.length === 0 ? (
            <p>
              Esta página não existe mais. <Link href={href(1)}>Ver as mais recentes</Link>
            </p>
          ) : (
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Quando</th>
                    <th>Tipo</th>
                    <th>Origem</th>
                    <th>Filial</th>
                    <th>Lote</th>
                    <th>Quantidade</th>
                    <th>Saldo</th>
                    <th>Motivo</th>
                    <th>Por</th>
                  </tr>
                </thead>
                <tbody>
                  {data.items.map((row) => (
                    <tr key={row.id}>
                      <td style={{ whiteSpace: "nowrap" }}>{moment(row.occurred_at)}</td>
                      <td>
                        {MOVEMENT_LABELS[row.movement_type] ?? row.movement_type}
                        {row.reversal && <small>Estorno</small>}
                        {row.reversed && <small>Estornada</small>}
                        {row.fefo_override && <small className={styles.warning}>Fora da ordem de vencimento</small>}
                      </td>
                      <td>
                        <Origin row={row} />
                      </td>
                      <td>{row.branch_name}</td>
                      <td>{row.batch_number ?? "—"}</td>
                      <td>
                        <strong className={row.quantity > 0 ? styles.success : undefined}>
                          {row.quantity > 0 ? "+" : "−"}
                          {quantityText(Math.abs(row.quantity))}
                        </strong>
                      </td>
                      <td>{quantityText(row.balance)}</td>
                      <td>{row.reason ?? "—"}</td>
                      <td>{row.author ?? "—"}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
          {pager}
        </>
      )}
    </section>
  );
}
