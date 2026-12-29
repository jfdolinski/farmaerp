import Link from "next/link";
import type { NamedOption } from "../regras/ui";
import { NewEntry } from "../shell/new-entry";
import styles from "../terminais/page.module.css";
import { CouponActions, CouponForm } from "./coupon-form";
import { COUPON_STATUS, type CouponList, couponPeriod, couponRule, couponValue, money, redeemedText } from "./coupons";
import { discountText, type DiscountRow, STATUS_LABELS } from "./format";

/** Aba Cupons: cadastro, lista e desempenho. [old]: descontos antigos do tipo cupom, que continuam valendo. */
export function CouponPanel({
  list,
  old,
  period,
  branch,
  branches,
  departments,
  canManage,
  today,
}: {
  list: CouponList;
  old: DiscountRow[];
  period: { from: string; to: string };
  branch: string;
  branches: NamedOption[];
  departments: NamedOption[];
  canManage: boolean;
  today: string;
}) {
  const total = (pick: (row: CouponList["rows"][number]) => number) => list.rows.reduce((sum, row) => sum + pick(row), 0);
  // Encerrado sem movimento no período só ocupa espaço no desempenho.
  const report = list.rows.filter((row) => row.status !== "ended" || row.uses > 0 || row.issued > 0);
  const profitKnown = list.can_cost && list.rows.some((row) => row.profit !== null);
  return (
    <>
      {canManage && (
        <NewEntry label="Novo cupom">
          <section className={styles.card}>
            <h2>Novo cupom</h2>
            <CouponForm branches={branches} departments={departments} today={today} />
          </section>
        </NewEntry>
      )}

      <section className={styles.card}>
        <h2>Cupons cadastrados</h2>
        {list.rows.length === 0 ? (
          <p className={styles.hint}>Nenhum cupom ainda.</p>
        ) : (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Cupom</th>
                  <th>Como recebe</th>
                  <th>Desconto</th>
                  <th>Validade</th>
                  <th>Participam</th>
                  <th>Situação</th>
                  {canManage && <th>Ações</th>}
                </tr>
              </thead>
              <tbody>
                {list.rows.map((row) => (
                  <tr key={row.id}>
                    <td>{row.name}</td>
                    <td>
                      {couponRule(row)}
                      {row.origin === "partner" && <small>Comissão de {couponValue("percent", row.commission_percent ?? 0)}</small>}
                    </td>
                    <td>
                      {couponValue(row.discount_kind, row.discount_value)}
                      {row.min_total > 0 && <small>A partir de {money(row.min_total)}</small>}
                    </td>
                    <td>{couponPeriod(row)}</td>
                    <td>
                      {row.departments.length === 0 ? "Todos os produtos" : row.departments.join(", ")}
                      <small>{row.branches.length === 0 ? "Todas as lojas" : row.branches.join(", ")}</small>
                    </td>
                    <td>{COUPON_STATUS[row.status] ?? row.status}</td>
                    {canManage && (
                      <td>
                        <CouponActions id={row.id} name={row.name} status={row.status} printed={row.origin === "period"} />
                      </td>
                    )}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        {old.length > 0 && (
          <>
            <h3>Cupons antigos, da aba Descontos</h3>
            <p className={styles.hint}>
              Continuam valendo no caixa, com o código fixo e sem apuração. Para encerrar, use a{" "}
              <Link href="/descontos?tipo=coupon">lista de descontos</Link>.
            </p>
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Nome</th>
                    <th>Desconto</th>
                    <th>Situação</th>
                  </tr>
                </thead>
                <tbody>
                  {old.map((row) => (
                    <tr key={row.id}>
                      <td>{row.name}</td>
                      <td>{discountText(row)}</td>
                      <td>{STATUS_LABELS[row.status] ?? row.status}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </>
        )}
      </section>

      <section className={styles.card}>
        <h2>Desempenho</h2>
        <form action="/descontos" className={styles.inline}>
          <input type="hidden" name="aba" value="cupons" />
          <label>
            De
            <input type="date" name="de" defaultValue={period.from} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={period.to} />
          </label>
          <label>
            Loja
            <select name="loja" defaultValue={branch}>
              <option value="">Todas</option>
              {branches.map((item) => (
                <option key={item.id} value={item.id}>
                  {item.name}
                </option>
              ))}
            </select>
          </label>
          <button type="submit">Ver</button>
        </form>
        {report.length === 0 ? (
          <p className={styles.hint}>Nenhum cupom para apurar.</p>
        ) : (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Cupom</th>
                  <th>Entregues</th>
                  <th>Entregues já usados</th>
                  <th>Vendas com cupom</th>
                  <th>Desconto dado</th>
                  <th>Valor das vendas</th>
                  <th>Média por venda</th>
                  {list.can_cost && <th>Lucro</th>}
                  <th>Comissão</th>
                </tr>
              </thead>
              <tbody>
                {report.map((row) => (
                  <tr key={row.id}>
                    <td>
                      {row.name}
                      {row.partner_name && <small>{row.partner_name}</small>}
                    </td>
                    <td>{row.origin === "period" ? row.issued : "—"}</td>
                    <td>{redeemedText(row)}</td>
                    <td>{row.uses}</td>
                    <td>{money(row.discount)}</td>
                    <td>{money(row.revenue)}</td>
                    <td>{row.uses > 0 ? money(row.revenue / row.uses) : "—"}</td>
                    {list.can_cost && <td>{row.profit === null ? "—" : money(row.profit)}</td>}
                    <td>{row.origin === "partner" ? money(row.commission) : "—"}</td>
                  </tr>
                ))}
                <tr>
                  <td>
                    <strong>Total</strong>
                  </td>
                  <td>{total((row) => row.issued)}</td>
                  <td>{total((row) => row.redeemed)}</td>
                  <td>{total((row) => row.uses)}</td>
                  <td>{money(total((row) => row.discount))}</td>
                  <td>{money(total((row) => row.revenue))}</td>
                  <td>{total((row) => row.uses) > 0 ? money(total((row) => row.revenue) / total((row) => row.uses)) : "—"}</td>
                  {list.can_cost && <td>{profitKnown ? money(total((row) => row.profit ?? 0)) : "—"}</td>}
                  <td>{money(total((row) => row.commission))}</td>
                </tr>
              </tbody>
            </table>
          </div>
        )}
        <p className={styles.hint}>
          Venda cancelada não conta. A comissão é sobre o que o cliente pagou pelos produtos participantes, sem o que foi devolvido.
          {list.can_cost && " O lucro é o valor das vendas menos o custo médio de hoje; produto sem custo fica fora."}
        </p>
      </section>
    </>
  );
}
