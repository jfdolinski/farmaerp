import Link from "next/link";
import { couponRule, type CouponRow, couponValue, money } from "../../descontos/coupons";
import { type DiscountRow, discountText, kindLabel, STACKING_LABELS } from "../../descontos/format";
import { levelLabel } from "../../regras/format";
import styles from "../../terminais/page.module.css";
import {
  CONDITION_FILTERS, CONDITION_STATUS, conditionCount, conditionFilter, type ConditionRow, endedText, NOTES, periodText,
  type ProductConditions, ruleText, SOURCE_LABELS,
} from "./conditions-logic";
import own from "./conditions.module.css";

const STATUS_STYLES: Record<string, string> = { active: styles.active, scheduled: styles.pending, paused: styles.pending };

/** O que o produto ganha e quando: a condição sempre por extenso. */
function given(row: ConditionRow): { text: string; detail: string | null } {
  if (row.source === "rule") return { text: ruleText(String(row.data.kind), Number(row.data.value)), detail: null };
  if (row.source === "coupon") {
    const coupon = row.data as unknown as CouponRow;
    const minimum = coupon.min_total > 0 ? `, em compras a partir de ${money(coupon.min_total)}` : "";
    return { text: `${couponValue(coupon.discount_kind, coupon.discount_value)} de desconto${minimum}`, detail: couponRule(coupon) };
  }
  const discount = row.data as unknown as DiscountRow;
  return { text: discountText(discount), detail: `${kindLabel(discount.kind)} · ${STACKING_LABELS[discount.stacking] ?? discount.stacking}` };
}

const origin = (row: ConditionRow) => {
  if (row.level === "product") return "Só este produto";
  if (row.level === "store_default") return "Todos os produtos";
  return [levelLabel(row.level), row.target_name].filter(Boolean).join(" ");
};

const sourceHref = (row: ConditionRow) => {
  if (row.source === "rule") return "/regras";
  if (row.source === "coupon") return "/descontos?aba=cupons";
  return `/descontos?${new URLSearchParams({ busca: row.name, situacao: "all" }).toString()}`;
};

/** Descontos, cupons e regras que alcançam o produto, por situação. Só consulta. */
export function ProductConditionList({ data, filter, base }: { data: ProductConditions; filter: string; base: string }) {
  const current = conditionFilter(filter);
  const pages = Math.max(1, Math.ceil(data.total / data.page_size));
  const href = (situation: string, page = 1) => {
    const query = new URLSearchParams({ aba: "condicoes" });
    if (situation) query.set("situacao", situation);
    if (page > 1) query.set("pagina", String(page));
    return `${base}?${query.toString()}`;
  };
  return (
    <section className={styles.card}>
      <h2>Condições deste produto</h2>
      <p className={styles.hint}>
        Descontos, promoções, cupons e regras que alcançam este produto, por ele mesmo ou pelo fabricante, pela categoria, pelo grupo ou
        por valerem para a loja toda. O alcance segue o cadastro de hoje, também nas vencidas e canceladas.
      </p>
      {!data.network && (
        <p className={styles.hint}>Os descontos da rede inteira não aparecem aqui: seu acesso é só às suas filiais.</p>
      )}
      <nav className={own.filters} aria-label="Situação das condições">
        {CONDITION_FILTERS.map((item) => (
          <Link key={item.status} href={href(item.value)} aria-current={item.status === current.status ? "page" : undefined}>
            {item.label} ({conditionCount(data.counts, item.status)})
          </Link>
        ))}
      </nav>
      {data.total === 0 && (
        <p className={styles.hint}>
          {current.status === "active" ? "Nenhuma condição em vigor para este produto." : "Nenhuma condição nesta situação."}
        </p>
      )}
      {data.total > 0 && data.rows.length === 0 && (
        <p>
          Esta página não existe mais. <Link href={href(current.value)}>Ver a primeira</Link>
        </p>
      )}
      {data.rows.length > 0 && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Condição</th>
                <th>O que dá</th>
                <th>Por que alcança</th>
                <th>Filial</th>
                <th>Período</th>
                <th>Situação</th>
              </tr>
            </thead>
            <tbody>
              {data.rows.map((row) => {
                const { text, detail } = given(row);
                const ended = endedText(row);
                return (
                  <tr key={`${row.source}-${row.id}`}>
                    <td>
                      <Link href={sourceHref(row)}>{row.name}</Link>
                      <small className={own.detail}>{SOURCE_LABELS[row.source]}</small>
                    </td>
                    <td>
                      <strong>{text}</strong>
                      {detail && <small className={own.detail}>{detail}</small>}
                      {row.note && <small className={own.note}>⚠ {NOTES[row.note]}</small>}
                    </td>
                    <td>{origin(row)}</td>
                    <td>{row.branches.length > 0 ? row.branches.join(", ") : "Todas"}</td>
                    <td>
                      {periodText(row)}
                      {ended && <small className={own.detail}>{ended}</small>}
                      {row.reason && <small className={own.detail}>{row.reason}</small>}
                    </td>
                    <td>
                      {row.status === "active" && row.note ? (
                        <span className={`${styles.badge} ${styles.offline}`}>⚠ Sem efeito</span>
                      ) : (
                        <span className={`${styles.badge} ${STATUS_STYLES[row.status] ?? styles.offline}`}>
                          {CONDITION_STATUS[row.status] ?? row.status}
                        </span>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
      {current.status === "active" && data.rows.some((row) => row.source === "discount") && (
        <p className={styles.hint}>
          Quando mais de um desconto vale na mesma venda, o caixa soma os acumuláveis e compara com o maior exclusivo: fica o que der o
          maior desconto.
        </p>
      )}
      {pages > 1 && (
        <nav className={styles.inline} aria-label="Páginas das condições">
          {data.page > 1 && <Link href={href(current.value, data.page - 1)}>Anterior</Link>}
          <span>
            Página {data.page} de {pages}
          </span>
          {data.page < pages && <Link href={href(current.value, data.page + 1)}>Próxima</Link>}
        </nav>
      )}
    </section>
  );
}
