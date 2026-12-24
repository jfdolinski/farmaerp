import Link from "next/link";
import { AUDIT_TYPES, auditOrigin, auditValue, FIELD_LABELS, type StockAuditRow } from "../curva-abc/calculadora/stock-audit-logic";
import styles from "../../terminais/page.module.css";

export interface StockAudit {
  total: number;
  perPage: number;
  items: StockAuditRow[];
}

const moment = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

const ANCHOR = "auditoria-estoque";

/** Tudo o que mudou na curva, no mínimo e máximo, na média, no faceamento e no financiamento, por páginas. */
export function StockAuditList({ data, page, base, branches, branch, type }: {
  data: StockAudit;
  page: number;
  /** Endereço do produto, sem parâmetros. */
  base: string;
  branches: { id: string; name: string }[];
  branch: string;
  type: string;
}) {
  const pages = Math.max(1, Math.ceil(data.total / data.perPage));
  const href = (target: number) => {
    const query = new URLSearchParams({ aba: "estoque" });
    if (branch) query.set("filial", branch);
    if (type) query.set("tipo", type);
    if (target > 1) query.set("pagina", String(target));
    return `${base}?${query.toString()}#${ANCHOR}`;
  };
  return (
    <section className={styles.card} id={ANCHOR}>
      <h2>Auditoria do estoque</h2>
      <p className={styles.hint}>
        Cada mudança de curva ABC, mínimo, máximo, média diária, faceamento e financiamento, da mais recente para a mais antiga. As médias
        passaram a ser registradas em 24/12/2026.
      </p>
      <form action={`${base}#${ANCHOR}`} className={styles.inline}>
        <input type="hidden" name="aba" value="estoque" />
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
          O que mudou
          <select name="tipo" defaultValue={type}>
            <option value="">Tudo</option>
            {Object.entries(AUDIT_TYPES).map(([id, label]) => (
              <option key={id} value={id}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <button type="submit">Ver</button>
      </form>
      {data.total === 0 && <p className={styles.hint}>{branch || type ? "Nenhuma mudança com estes filtros." : "Nenhuma mudança registrada neste produto."}</p>}
      {data.total > 0 && data.items.length === 0 && (
        <p>
          Esta página não existe mais. <Link href={href(1)}>Ver as mais recentes</Link>
        </p>
      )}
      {data.items.length > 0 && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Quando</th>
                <th>Filial</th>
                <th>O que mudou</th>
                <th>De</th>
                <th>Para</th>
                <th>Origem</th>
                <th>Por</th>
              </tr>
            </thead>
            <tbody>
              {data.items.map((row) => (
                <tr key={`${row.id}-${row.field}`}>
                  <td style={{ whiteSpace: "nowrap" }}>{moment(row.occurred_at)}</td>
                  <td>{row.branch_name}</td>
                  <td>{FIELD_LABELS[row.field] ?? row.field}</td>
                  <td>{auditValue(row.field, row.from)}</td>
                  <td>
                    <strong>{auditValue(row.field, row.to)}</strong>
                  </td>
                  <td>{auditOrigin(row)}</td>
                  <td>{row.author ?? "—"}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {pages > 1 && (
        <nav className={styles.inline} aria-label="Páginas da auditoria do estoque">
          {page > 1 && <Link href={href(page - 1)}>Mais recentes</Link>}
          <span>
            Página {page} de {pages}
          </span>
          {page < pages && <Link href={href(page + 1)}>Mais antigas</Link>}
        </nav>
      )}
    </section>
  );
}
