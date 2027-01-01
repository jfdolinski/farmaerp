import Link from "next/link";
import type { NamedOption } from "../regras/ui";
import { NewEntry } from "../shell/new-entry";
import styles from "../terminais/page.module.css";
import { dateTimeText } from "../vendas/labels";
import { money } from "./coupons";
import { DVA_STATUS, type DvaPanelData, type DvaUse, monthText, remainingNote } from "./dva";
import { DvaBudgetForm, DvaCompetitorForm, RemoveCompetitor } from "./dva-form";

/** Aba DVA: a verba de cada loja no mês, os concorrentes do caixa e os lançamentos. */
export function DvaPanel({ data, month, branch, branches }: { data: DvaPanelData; month: string; branch: string; branches: NamedOption[] }) {
  // Só as lojas em que a pessoa pode alterar descontos entram nos formulários.
  const managed = new Set([...data.branches, ...data.competitors].filter((row) => row.can_manage).map((row) => row.branch_id));
  const editable = branches.filter((item) => managed.has(item.id));
  const sold = data.uses.filter((use) => use.status === "confirmed");
  return (
    <>
      <section className={styles.card}>
        <p className={styles.hint}>
          Desconto para cobrir o preço do concorrente, lançado no caixa pelo Menu. Soma com os outros descontos e sai da verba do mês da loja. Só
          lança quem tem a permissão &quot;Lançar desconto DVA&quot;, em Perfis.
        </p>
        <form action="/descontos" className={styles.inline}>
          <input type="hidden" name="aba" value="dva" />
          <label>
            Mês
            <input type="month" name="mes" defaultValue={month} />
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
      </section>

      {editable.length > 0 && (
        <NewEntry label="Definir verba">
          <section className={styles.card}>
            <h2>Definir verba</h2>
            <DvaBudgetForm branches={editable} />
          </section>
        </NewEntry>
      )}

      <section className={styles.card}>
        <h2>Verba de {monthText(month)}</h2>
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Loja</th>
                <th>Verba do mês</th>
                <th>Máximo por venda</th>
                <th>Usado</th>
                <th>Em andamento no caixa</th>
                <th>Saldo</th>
              </tr>
            </thead>
            <tbody>
              {data.branches.map((row) => {
                const note = remainingNote(row);
                return (
                  <tr key={row.branch_id}>
                    <td>{row.branch_name}</td>
                    <td>{row.amount === null ? "—" : money(row.amount)}</td>
                    <td>{row.amount === null ? "—" : row.max_per_sale === null ? "Sem máximo" : money(row.max_per_sale)}</td>
                    <td>{money(row.used)}</td>
                    <td>{money(row.reserved)}</td>
                    <td>
                      {row.remaining === null ? "—" : money(row.remaining)}
                      {note && <small>{note}</small>}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
        <p className={styles.hint}>Venda cancelada devolve a verba. Devolução devolve a parte do que voltou, no mês da venda.</p>
      </section>

      <section className={styles.card}>
        <h2>Concorrentes</h2>
        {editable.length > 0 && <DvaCompetitorForm branches={editable} />}
        {data.competitors.length === 0 ? (
          <p className={styles.hint}>Nenhum concorrente ainda. O caixa precisa de ao menos um para lançar o DVA.</p>
        ) : (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Concorrente</th>
                  <th>Loja</th>
                  <th>Ações</th>
                </tr>
              </thead>
              <tbody>
                {data.competitors.map((row) => (
                  <tr key={row.id}>
                    <td>{row.name}</td>
                    <td>{row.branch_name}</td>
                    <td>{row.can_manage && <RemoveCompetitor id={row.id} name={row.name} branch={row.branch_name} />}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>

      <section className={styles.card}>
        <h2>Lançamentos de {monthText(month)}</h2>
        {data.uses.length === 0 ? (
          <p className={styles.hint}>Nenhum DVA lançado neste mês.</p>
        ) : (
          <>
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Data</th>
                    <th>Loja</th>
                    <th>Venda</th>
                    <th>Quem lançou</th>
                    <th>Onde</th>
                    <th>Nosso valor</th>
                    <th>Concorrente</th>
                    <th>Preço dele</th>
                    <th>DVA</th>
                    <th>Situação</th>
                  </tr>
                </thead>
                <tbody>
                  {data.uses.map((use) => (
                    <tr key={use.id}>
                      <td>{dateTimeText(use.at)}</td>
                      <td>{use.branch_name}</td>
                      <td>{use.sale_id ? <Link href={`/vendas/${use.sale_id}`}>{use.sale_code}</Link> : "—"}</td>
                      <td>{use.user_name}</td>
                      <td>
                        <Where use={use} />
                      </td>
                      <td>{money(use.our_total)}</td>
                      <td>{use.competitor_name}</td>
                      <td>
                        {money(use.competitor_price)}
                        <small>{use.scope === "item" ? "por unidade" : "a compra toda"}</small>
                      </td>
                      <td>{money(use.amount)}</td>
                      <td>{DVA_STATUS[use.status]}</td>
                    </tr>
                  ))}
                  <tr>
                    <td colSpan={8}>
                      <strong>Total vendido</strong>
                    </td>
                    <td>{money(sold.reduce((sum, use) => sum + use.amount, 0))}</td>
                    <td />
                  </tr>
                </tbody>
              </table>
            </div>
            {data.uses.length === 500 && <p className={styles.hint}>A lista mostra os 500 lançamentos mais novos. Escolha uma loja para ver menos.</p>}
          </>
        )}
      </section>
    </>
  );
}

function Where({ use }: { use: DvaUse }) {
  if (use.scope === "sale") return <>Nota toda</>;
  return (
    <>
      {use.product_code} · {use.product_name}
      <small>{Number(use.quantity ?? 0).toLocaleString("pt-BR", { maximumFractionDigits: 3 })} un.</small>
    </>
  );
}
