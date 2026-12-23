"use client";

import Link from "next/link";
import { useEffect, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { formatDecimalText, QUANTITY } from "../shell/decimal-field";
import shell from "../shell/shell.module.css";
import base from "../terminais/page.module.css";
import table from "../produtos/curva-abc/calculadora/calculator.module.css";
import { loadSuggestion, saveSupplierOrders } from "./actions";
import { BasisPick, PickBox } from "./boxes";
import {
  type Adjustments, BASES, filterKey, filterProblem, type Filters, groupBySupplier, groupOrders, hasAdjustments, initialFilters, lineKey, lineTotal,
  money, NO_ADJUSTMENTS, packOf, packText, type PickField, PICKS, quantityOf, quantityProblem, requestTags, requestText, type Suggestion,
  suggestionCsv, type SuggestionLine, type SuggestionOptions, suggestionSteps, type SupplierGroup, supplierOf,
} from "./logic";
import styles from "./suggestion.module.css";

type Tab = "filtros" | "produtos" | "pedidos";
/** Pedidos já gravados nesta lista: de qual fornecedor, em que filial e com quais linhas. */
interface Saved {
  supplier: string;
  orders: { id: string; branchName: string; products: number }[];
}

const TITLES: Record<PickField, string> = {
  categories: "Subcategoria", manufacturers: "Fabricante", commissionGroups: "Grupo de comissão",
  pricingGroups: "Grupo de precificação", priceFamilies: "Grupo de preço (família)", suppliers: "Fornecedor",
};

const number = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 3 });
const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const plainDay = (value: string) => value.split("-").reverse().join("/");
const plural = (value: number, one: string, many: string) => `${number(value)} ${value === 1 ? one : many}`;

function download(name: string | undefined, content: string) {
  const url = URL.createObjectURL(new Blob([content], { type: "text/csv;charset=utf-8" }));
  const link = document.createElement("a");
  link.href = url;
  link.download = `sugestao-de-compra${name ? `-${name.normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^\w-]+/g, "-").toLowerCase()}` : ""}.csv`;
  link.click();
  URL.revokeObjectURL(url);
}

/**
 * A sugestão em três abas: Filtros, Produtos e Pedidos. As abas são da própria tela (não do endereço)
 * porque a lista carregada e as quantidades digitadas valem para as três.
 */
export function PurchaseSuggestion({ options, branchId, today }: { options: SuggestionOptions; branchId?: string; today: string }) {
  const [tab, setTab] = useState<Tab>("filtros");
  const [filters, setFilters] = useState<Filters>(() => initialFilters(options.branches, branchId, today));
  const [loaded, setLoaded] = useState<{ filters: Filters; key: string; data: Suggestion } | null>(null);
  const [adjustments, setAdjustments] = useState<Adjustments>(NO_ADJUSTMENTS);
  const [ordered, setOrdered] = useState<Record<string, true>>({});
  const [saved, setSaved] = useState<Saved[]>([]);
  const [asking, setAsking] = useState<Tab | null>(null);
  const [error, setError] = useState<ApiError>();
  const [loading, start] = useTransition();

  const problem = filterProblem(filters, options.branches);
  const changed = hasAdjustments(adjustments, ordered);
  const fresh = loaded !== null && loaded.key === filterKey(filters);

  useEffect(() => {
    if (!changed) return;
    const warn = (event: BeforeUnloadEvent) => event.preventDefault();
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [changed]);

  const load = (target: Tab) =>
    start(async () => {
      setAsking(null);
      const result = await loadSuggestion(filters);
      if (!result.ok) {
        setError(result.error);
        setTab("filtros");
        return;
      }
      setError(undefined);
      setLoaded({ filters, key: filterKey(filters), data: result.data });
      setAdjustments(NO_ADJUSTMENTS);
      setOrdered({});
      setSaved([]);
      setTab(target);
    });
  /** Abre a aba; com os filtros mudados busca a lista nova, avisando antes se isso desfaz ajustes. */
  const open = (target: Tab) => {
    if (loading) return;
    if (target === "filtros" || fresh) {
      setAsking(null);
      setTab(target);
    } else if (problem) setTab("filtros");
    else if (changed) {
      setTab("filtros");
      setAsking(target);
    } else load(target);
  };

  const set = (change: Partial<Filters>) => {
    setAsking(null);
    setFilters((previous) => ({ ...previous, ...change }));
  };
  const lines = loaded?.data.lines ?? [];
  const waiting = lines.filter((line) => !ordered[lineKey(line)]);
  const groups = groupBySupplier(waiting, adjustments);
  const orders = groups.filter((group) => group.supplierId !== null).reduce((sum, group) => sum + group.orders.length, 0);
  const tabs: { id: Tab; label: string; count?: number }[] = [
    { id: "filtros", label: "Filtros" },
    { id: "produtos", label: "Produtos", count: loaded?.data.products },
    { id: "pedidos", label: "Pedidos", count: loaded ? orders : undefined },
  ];
  const filtered = PICKS.some((pick) => filters[pick].length > 0) || filters.q !== "";

  return (
    <div className={shell.tabs} data-tabs="">
      <div className={shell.tabBar}>
        <div role="tablist" aria-label="Etapas da sugestão de compra" className={shell.tabList}>
          {tabs.map((item) => (
            <button
              key={item.id}
              type="button"
              role="tab"
              id={`aba-${item.id}`}
              aria-selected={tab === item.id}
              aria-controls={`painel-${item.id}`}
              disabled={loading}
              className={`${shell.tab} ${styles.tab}`}
              onClick={() => open(item.id)}
            >
              {item.label}
              {item.count !== undefined && <span className={shell.tabCount}>{number(item.count)}</span>}
            </button>
          ))}
        </div>
      </div>

      <div id="painel-filtros" role="tabpanel" aria-labelledby="aba-filtros" hidden={tab !== "filtros"} className={`${shell.tabPanel} ${styles.panel}`}>
        <section className={base.card}>
          <h2>Base da compra</h2>
          <BasisPick value={filters.basis} onChange={(basis) => set({ basis })} />
          <div className={base.inline}>
            <label>
              Vendas de
              <input type="date" value={filters.from} max={filters.to || undefined} onChange={(event) => set({ from: event.target.value })} />
            </label>
            <label>
              até
              <input type="date" value={filters.to} min={filters.from || undefined} max={today} onChange={(event) => set({ to: event.target.value })} />
            </label>
            <label className={styles.search}>
              Buscar produto
              <input
                type="search"
                maxLength={100}
                placeholder="Nome, código ou código de barras"
                value={filters.q}
                onChange={(event) => set({ q: event.target.value })}
                onKeyDown={(event) => {
                  if (event.key === "Enter") open("produtos");
                }}
              />
            </label>
          </div>
          <p className={base.hint}>
            O período aparece na coluna Vendido e só muda a quantidade na base Vendas no período. As encomendas de clientes somam em qualquer base.
          </p>
        </section>
        <div className={styles.boxes}>
          <PickBox title="Filial" options={options.branches} picked={filters.branches} onChange={(branches) => set({ branches })} />
          {PICKS.map((pick) => (
            <PickBox
              key={pick}
              title={TITLES[pick]}
              options={options[pick]}
              picked={filters[pick]}
              onChange={(picked) => set({ [pick]: picked })}
              empty={pick === "suppliers" ? "Nenhum produto tem código de fornecedor cadastrado." : undefined}
            />
          ))}
        </div>
        <p className={base.hint}>
          Nada marcado em uma caixa não filtra por ela. Fornecedor traz só os produtos com o código dele cadastrado.
        </p>
        <ErrorNotice error={error} />
        <div className={styles.foot}>
          {asking ? (
            <div className={styles.notice} role="alert">
              <p>Os filtros mudaram. A nova lista desfaz as quantidades, os fornecedores e os produtos tirados que você ajustou.</p>
              <button type="button" onClick={() => load(asking)}>
                Ver a nova lista
              </button>
              <button
                type="button"
                onClick={() => {
                  if (loaded) setFilters(loaded.filters);
                  setAsking(null);
                  setTab(asking);
                }}
              >
                Manter a lista atual
              </button>
            </div>
          ) : (
            <>
              <button type="submit" disabled={loading || problem !== null} onClick={() => open("produtos")}>
                {loading ? "Buscando os produtos..." : "Ver produtos"}
              </button>
              {filtered && (
                <button type="button" onClick={() => set({ q: "", categories: [], manufacturers: [], commissionGroups: [], pricingGroups: [], priceFamilies: [], suppliers: [] })}>
                  Limpar filtros
                </button>
              )}
              {problem && (
                <span className={base.warning} role="status">
                  {problem}
                </span>
              )}
            </>
          )}
        </div>
      </div>

      <div id="painel-produtos" role="tabpanel" aria-labelledby="aba-produtos" hidden={tab !== "produtos"} className={`${shell.tabPanel} ${styles.panel}`}>
        {loaded && (
          <Products
            key={`${loaded.key}:${loaded.data.total}`}
            data={loaded.data}
            groups={groups}
            adjustments={adjustments}
            ordered={ordered}
            onAdjust={setAdjustments}
            onFilters={() => setTab("filtros")}
            onOrders={() => setTab("pedidos")}
          />
        )}
      </div>

      <div id="painel-pedidos" role="tabpanel" aria-labelledby="aba-pedidos" hidden={tab !== "pedidos"} className={`${shell.tabPanel} ${styles.panel}`}>
        {loaded && (
          <>
            {saved.map((entry, index) => (
              <section key={index} className={base.card}>
                <h2>{entry.supplier}</h2>
                <p className={base.success} role="status">
                  {entry.orders.length === 1 ? "Pedido gravado" : `${entry.orders.length} pedidos gravados`} como rascunho. Abra para conferir e enviar.
                </p>
                <ul className={styles.items}>
                  {entry.orders.map((order) => (
                    <li key={order.id}>
                      <Link href={`/pedidos-de-compra/${order.id}`} target="_blank">
                        {order.branchName}
                      </Link>
                      : {plural(order.products, "produto", "produtos")}
                    </li>
                  ))}
                </ul>
              </section>
            ))}
            {groups.length === 0 && (
              <section className={base.card}>
                <p>{saved.length > 0 ? "Não há mais nada para gravar desta lista." : "Nenhum produto com quantidade a comprar. Digite as quantidades na aba Produtos."}</p>
              </section>
            )}
            {groups.length > 1 && (
              <div className={base.inline}>
                <button type="button" onClick={() => download(undefined, suggestionCsv(groups, adjustments))}>
                  Exportar planilha de tudo
                </button>
              </div>
            )}
            {groups.map((group) => (
              <SupplierCard
                key={group.key}
                group={group}
                options={options}
                adjustments={adjustments}
                onSaved={(created) => {
                  setOrdered((previous) => ({ ...previous, ...Object.fromEntries(group.lines.map((line) => [lineKey(line), true as const])) }));
                  setSaved((previous) => [...previous, { supplier: group.name, orders: created }]);
                }}
              />
            ))}
          </>
        )}
      </div>
    </div>
  );
}

interface ProductsProps {
  data: Suggestion;
  groups: SupplierGroup[];
  adjustments: Adjustments;
  ordered: Record<string, true>;
  onAdjust: (update: (previous: Adjustments) => Adjustments) => void;
  onFilters: () => void;
  onOrders: () => void;
}

function Products({ data, groups, adjustments, ordered, onAdjust, onFilters, onOrders }: ProductsProps) {
  const [selected, setSelected] = useState<string | null>(null);
  const [onlyAsked, setOnlyAsked] = useState(false);

  const asked = (line: SuggestionLine) => line.customerOrders > 0 || line.notes > 0;
  const flagged = data.lines.filter(asked).length;
  const kept = data.lines.filter((line) => !adjustments.removed[lineKey(line)] && (!onlyAsked || asked(line)));
  const removed = data.lines.filter((line) => adjustments.removed[lineKey(line)]);
  const chosen = data.lines.find((line) => lineKey(line) === selected) ?? null;
  const buying = groups.reduce((sum, group) => sum + group.lines.length, 0);
  const total = groups.reduce((sum, group) => sum + group.total, 0);
  const withoutCost = groups.reduce((sum, group) => sum + group.withoutCost, 0);
  const basis = BASES.find((row) => row.id === data.basis);

  const setQuantity = (key: string, value: string) => onAdjust((previous) => ({ ...previous, quantities: { ...previous.quantities, [key]: value } }));
  const setSupplier = (key: string, value: string) => onAdjust((previous) => ({ ...previous, suppliers: { ...previous.suppliers, [key]: value } }));
  const setRemoved = (key: string, value: boolean) => onAdjust((previous) => ({ ...previous, removed: { ...previous.removed, [key]: value } }));

  if (data.lines.length === 0) {
    return (
      <section className={base.card}>
        <p>
          Nenhum produto encontrado com estes filtros.
          {(data.basis === "minimum" || data.basis === "maximum") &&
            " Se a filial ainda não tem mínimo e máximo gravados, grave na Calculadora de estoque ou use a base Vendas no período."}
        </p>
        <div className={base.inline}>
          <button type="button" onClick={onFilters}>
            Mudar os filtros
          </button>
        </div>
      </section>
    );
  }
  return (
    <>
      <section className={base.card}>
        <div className={table.facts}>
          <div className={table.fact}>
            <strong>{number(buying)}</strong>
            <span>{buying === 1 ? "linha a comprar" : "linhas a comprar"}</span>
          </div>
          <div className={table.fact}>
            <strong>{money(total)}</strong>
            <span>estimado pelo último custo</span>
          </div>
          <div className={table.fact}>
            <strong>{number(withoutCost)}</strong>
            <span>sem custo conhecido</span>
          </div>
        </div>
        <p className={base.hint}>
          {basis?.label}. Vendido de {plainDay(data.from)} a {plainDay(data.to)}. Uma linha por produto e filial. Os ajustes valem só nesta
          conferência até você gravar os pedidos.
        </p>
        {data.total > data.lines.length && (
          <p className={base.warning}>
            Mostrando {number(data.lines.length)} de {number(data.total)} linhas, primeiro as que têm o que comprar. Use mais filtros para ver as demais.
          </p>
        )}
        <div className={base.inline}>
          <button type="submit" disabled={buying === 0} onClick={onOrders}>
            Ver pedidos
          </button>
          {flagged > 0 && (
            <button type="button" aria-pressed={onlyAsked} onClick={() => setOnlyAsked(!onlyAsked)}>
              {onlyAsked ? "Ver todos os produtos" : `Ver só encomendas e anotações (${flagged})`}
            </button>
          )}
          {hasAdjustments(adjustments, ordered) && Object.keys(ordered).length === 0 && (
            <button type="button" onClick={() => onAdjust(() => NO_ADJUSTMENTS)}>
              Desfazer os ajustes
            </button>
          )}
        </div>
      </section>

      {chosen && <Steps line={chosen} data={data} adjustments={adjustments} onClose={() => setSelected(null)} />}

      <section className={base.card}>
        <div className={base.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Código</th>
                <th>Produto</th>
                <th>Filial</th>
                <th>Curva</th>
                <th>Vendido</th>
                <th>Estoque</th>
                <th>A caminho</th>
                <th>Mínimo</th>
                <th>Máximo</th>
                <th>Sugerido</th>
                <th>Comprar (un)</th>
                <th>Fornecedor</th>
                <th>Último custo</th>
                <th>Total</th>
                <th>Sobra em outra filial</th>
                <th />
              </tr>
            </thead>
            <tbody>
              {kept.map((line) => {
                const key = lineKey(line);
                const quantity = quantityOf(line, adjustments);
                const pack = packOf(line, adjustments);
                const typed = adjustments.quantities[key];
                const problem = quantityProblem(typed);
                const supplier = supplierOf(line, adjustments);
                const done = ordered[key] === true;
                const sum = lineTotal(line, quantity);
                return (
                  <tr key={key} className={key === selected ? table.selected : done ? styles.done : undefined}>
                    <td>{line.code}</td>
                    <td className={styles.product}>
                      <button type="button" className={table.pick} aria-pressed={key === selected} onClick={() => setSelected(key)}>
                        {line.name}
                      </button>
                      {requestTags(line).map((tag) => (
                        <span
                          key={tag}
                          style={{ marginLeft: 6 }}
                          className={tag === "Encomenda" ? `${base.badge} ${base.pending}` : table.status}
                          title={line.requests.map((request) => requestText(request)).join("; ")}
                        >
                          {tag === "Encomenda" ? `Encomenda: ${number(line.requested)} un` : tag}
                        </span>
                      ))}
                      {problem && (
                        <small className={base.warning} role="alert">
                          {problem}
                        </small>
                      )}
                    </td>
                    <td>{line.branchName}</td>
                    <td>{line.curve ?? "—"}</td>
                    <td className={table.number}>{line.sold === null ? "—" : number(line.sold)}</td>
                    <td className={table.number}>{number(line.stock)}</td>
                    <td className={table.number}>
                      {line.incoming === 0 ? "—" : number(line.incoming)}
                      {line.drafted > 0 && <small>{number(line.drafted)} em rascunho</small>}
                    </td>
                    <td className={table.number}>
                      {line.minimum === null ? "—" : number(line.minimum)}
                      {line.locked && " (travado)"}
                    </td>
                    <td className={table.number}>{line.maximum === null ? "—" : number(line.maximum)}</td>
                    <td className={styles.suggested}>{pack.suggested === 0 ? "—" : packText(pack.suggested, pack.pack)}</td>
                    <td className={table.quantity}>
                      {done ? (
                        number(quantity)
                      ) : (
                        <input
                          aria-label={`Quantidade a comprar de ${line.name} para ${line.branchName}`}
                          inputMode="decimal"
                          maxLength={11}
                          placeholder={number(pack.suggested)}
                          value={typed ?? ""}
                          onChange={(event) => setQuantity(key, event.target.value)}
                          onBlur={() => {
                            const text = formatDecimalText(typed ?? "", QUANTITY);
                            if (text !== (typed ?? "")) setQuantity(key, text);
                          }}
                        />
                      )}
                    </td>
                    <td className={styles.supplier}>
                      {done || line.suppliers.length === 0 || (line.suppliers.length === 1 && supplier) ? (
                        (supplier?.name ?? "Sem fornecedor")
                      ) : (
                        <select
                          aria-label={`Fornecedor de ${line.name} para ${line.branchName}`}
                          value={supplier?.id ?? ""}
                          onChange={(event) => setSupplier(key, event.target.value)}
                        >
                          {line.supplierId === null && <option value="">Sem fornecedor</option>}
                          {line.suppliers.map((row) => (
                            <option key={row.id} value={row.id}>
                              {row.name}
                            </option>
                          ))}
                        </select>
                      )}
                    </td>
                    <td className={table.number}>{line.lastCost === null ? "—" : money(line.lastCost)}</td>
                    <td className={table.number}>{sum === null || quantity === 0 ? "—" : money(sum)}</td>
                    <td>{line.surplus.length === 0 ? "—" : line.surplus.map((row) => `${row.branchName}: ${number(row.quantity)}`).join("; ")}</td>
                    <td>
                      {done ? (
                        <span className={`${base.badge} ${base.active}`}>Pedido gravado</span>
                      ) : (
                        <button type="button" onClick={() => setRemoved(key, true)}>
                          Tirar
                        </button>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      </section>

      {removed.length > 0 && (
        <section className={base.card}>
          <h2>Tirados da lista</h2>
          <ul className={styles.items}>
            {removed.map((line) => (
              <li key={lineKey(line)}>
                {line.name}, {line.branchName}{" "}
                <button type="button" className={table.pick} onClick={() => setRemoved(lineKey(line), false)}>
                  Voltar para a lista
                </button>
              </li>
            ))}
          </ul>
        </section>
      )}
    </>
  );
}

function Steps({ line, data, adjustments, onClose }: { line: SuggestionLine; data: Suggestion; adjustments: Adjustments; onClose: () => void }) {
  return (
    <section className={base.card} aria-live="polite">
      <h2>
        A conta de {line.name}, {line.branchName}
      </h2>
      {suggestionSteps(line, data.basis, packOf(line, adjustments)).map((step) => (
        <div key={step.label} className={base.stack}>
          <span className={base.hint}>{step.label}</span>
          <p className={table.formula}>{step.formula}</p>
        </div>
      ))}
      <p>
        {line.lastSupplierName
          ? `Última compra: ${line.lastSupplierName}, em ${line.lastPurchaseAt ? day(line.lastPurchaseAt) : "—"}, a ${money(line.lastCost ?? 0)} a unidade.`
          : "Este produto ainda não teve compra lançada nesta filial: sem custo conhecido."}
      </p>
      {line.requests.length > 0 && (
        <div className={base.stack}>
          <strong>O que a loja pediu</strong>
          <ul className={styles.items}>
            {line.requests.map((request) => (
              <li key={request.id}>
                {requestText(request)} ({day(request.createdAt)})
              </li>
            ))}
          </ul>
          <Link href={`/anotacoes-e-encomendas?filial=${line.branchId}`} target="_blank">
            Ver os lançamentos
          </Link>
        </div>
      )}
      {line.surplus.length > 0 && (
        <p>
          Sobra em outra filial: {line.surplus.map((row) => `${row.branchName} tem ${number(row.quantity)} acima do máximo`).join("; ")}. Vale conferir
          uma transferência antes de comprar.
        </p>
      )}
      <div className={base.inline}>
        <button type="button" onClick={onClose}>
          Fechar a conta
        </button>
        <a href={`/produtos/${line.productId}?aba=estoque`} target="_blank" rel="noreferrer">
          Abrir o cadastro do produto
        </a>
      </div>
    </section>
  );
}

interface CardProps {
  group: SupplierGroup;
  options: SuggestionOptions;
  adjustments: Adjustments;
  onSaved: (orders: Saved["orders"]) => void;
}

function SupplierCard({ group, options, adjustments, onSaved }: CardProps) {
  const [error, setError] = useState<ApiError>();
  const [pending, start] = useTransition();
  const invalid = group.lines.some((line) => quantityProblem(adjustments.quantities[lineKey(line)]) !== null);
  const drafted = group.lines.filter((line) => line.drafted > 0).length;
  const allowed = (id: string) => options.branches.some((branch) => branch.id === id && branch.canOrder);
  const blocked = group.orders.filter((order) => !allowed(order.branchId)).map((order) => order.branchName);
  const save = () =>
    start(async () => {
      const result = await saveSupplierOrders(group.supplierId ?? "", groupOrders(group, adjustments));
      setError(result.ok ? undefined : result.error);
      if (!result.ok) return;
      onSaved(
        group.orders.map((order) => ({
          id: result.data.find((row) => row.branchId === order.branchId)?.id ?? "", branchName: order.branchName, products: order.lines.length,
        })),
      );
    });
  return (
    <section className={base.card}>
      <h2>{group.name}</h2>
      <div className={base.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Filial</th>
              <th>Produtos</th>
              <th>Unidades</th>
              <th>Total pelo último custo</th>
            </tr>
          </thead>
          <tbody>
            {group.orders.map((order) => (
              <tr key={order.branchId}>
                <td>{order.branchName}</td>
                <td className={table.number}>{number(order.lines.length)}</td>
                <td className={table.number}>{number(order.units)}</td>
                <td className={table.number}>{money(order.total)}</td>
              </tr>
            ))}
          </tbody>
          {group.orders.length > 1 && (
            <tfoot>
              <tr>
                <th scope="row">Total</th>
                <td className={table.number}>{number(group.lines.length)}</td>
                <td className={table.number}>{number(group.orders.reduce((sum, order) => sum + order.units, 0))}</td>
                <td className={table.number}>{money(group.total)}</td>
              </tr>
            </tfoot>
          )}
        </table>
      </div>
      {group.withoutCost > 0 && <p className={base.hint}>{plural(group.withoutCost, "produto", "produtos")} sem custo conhecido fora do total.</p>}
      <div className={base.inline}>
        {group.supplierId && blocked.length === 0 && (
          <button type="submit" disabled={pending || invalid} onClick={save}>
            {pending ? "Gravando..." : group.orders.length === 1 ? "Gravar pedido" : `Gravar ${group.orders.length} pedidos`}
          </button>
        )}
        <button type="button" onClick={() => download(group.name, suggestionCsv([group], adjustments))}>
          Exportar planilha
        </button>
      </div>
      <ErrorNotice error={error} />
      {invalid && <p className={base.warning}>Há quantidade digitada errada na aba Produtos. Corrija antes de gravar.</p>}
      {group.supplierId && blocked.length > 0 && (
        <p className={base.warning}>
          Você não tem permissão para gravar pedido em {blocked.join(", ")}. Exporte a planilha ou desmarque {blocked.length === 1 ? "esta filial" : "estas filiais"} nos filtros.
        </p>
      )}
      {group.supplierId && blocked.length === 0 && drafted > 0 && (
        <p className={base.hint}>
          {drafted === 1 ? "1 produto já está" : `${drafted} produtos já estão`} em rascunho de pedido, que não conta como mercadoria a caminho. Confira em{" "}
          <Link href="/pedidos-de-compra" target="_blank">
            Pedidos de compra
          </Link>{" "}
          antes de gravar outro.
        </p>
      )}
      {!group.supplierId && (
        <p className={base.hint}>
          Sem fornecedor não dá para gravar o pedido por aqui. Se o produto tiver fornecedor com código cadastrado, escolha-o na aba Produtos.
        </p>
      )}
    </section>
  );
}
