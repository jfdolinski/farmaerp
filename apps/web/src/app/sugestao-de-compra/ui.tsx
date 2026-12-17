"use client";

import Link from "next/link";
import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { createPurchaseOrder } from "../pedidos-de-compra/actions";
import { type Adjustments, groupBySupplier, money, orderItems, packText, quantityOf, quantityProblem, requestTags, requestText, type Suggestion, type SuggestionProduct, suggestionCsv, suggestionSteps, type SupplierGroup } from "./logic";
import base from "../terminais/page.module.css";
import styles from "../produtos/curva-abc/calculadora/calculator.module.css";
import { formatDecimalText, QUANTITY } from "../shell/decimal-field";

const number = (value: number, digits = 3) => value.toLocaleString("pt-BR", { maximumFractionDigits: digits });
const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });

function download(name: string, content: string) {
  const url = URL.createObjectURL(new Blob([content], { type: "text/csv;charset=utf-8" }));
  const link = document.createElement("a");
  link.href = url;
  link.download = name;
  link.click();
  URL.revokeObjectURL(url);
}
const fileName = (branch: string, supplier?: string) =>
  `sugestao-de-compra-${[branch, supplier].filter(Boolean).join("-").normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^\w-]+/g, "-").toLowerCase()}.csv`;

interface ListProps {
  suggestion: Suggestion;
  branchId: string;
  branchName: string;
  canOrder: boolean;
}

export function SuggestionList({ suggestion, branchId, branchName, canOrder }: ListProps) {
  const [adjustments, setAdjustments] = useState<Adjustments>({ quantities: {}, removed: {} });
  const [selected, setSelected] = useState<string | null>(null);

  const [onlyAsked, setOnlyAsked] = useState(false);
  const asked = (product: SuggestionProduct) => product.customerOrders > 0 || product.notes > 0;
  // Os só anotados entram na compra quando o comprador põe quantidade neles.
  const all = [...suggestion.products, ...suggestion.noted];
  const groups = groupBySupplier(onlyAsked ? all.filter(asked) : all, adjustments);
  const waiting = suggestion.noted.filter((product) => adjustments.removed[product.id] || quantityOf(product, adjustments) <= 0);
  const flagged = suggestion.products.filter(asked).length + suggestion.noted.length;
  const kept = groups.reduce((sum, group) => sum + group.products.length, 0);
  const total = groups.reduce((sum, group) => sum + group.total, 0);
  const withoutCost = groups.reduce((sum, group) => sum + group.withoutCost, 0);
  const removed = suggestion.products.filter((product) => adjustments.removed[product.id] || quantityOf(product, adjustments) <= 0);
  const chosen = all.find((product) => product.id === selected) ?? null;
  const changed = Object.keys(adjustments.quantities).length > 0 || Object.keys(adjustments.removed).length > 0;

  const setQuantity = (id: string, value: string) =>
    setAdjustments((previous) => ({ ...previous, quantities: { ...previous.quantities, [id]: value } }));
  const setRemoved = (id: string, value: boolean) =>
    setAdjustments((previous) => ({ ...previous, removed: { ...previous.removed, [id]: value } }));

  if (suggestion.total === 0 && suggestion.noted.length === 0) {
    return (
      <section className={base.card}>
        <p>
          Nenhum produto de {branchName} está no mínimo ou abaixo dele. Se a filial ainda não tem mínimo e máximo gravados, grave
          na Calculadora de estoque, fase 3.
        </p>
      </section>
    );
  }

  return (
    <>
      <section className={base.card}>
        <h2>Resumo</h2>
        <div className={styles.facts}>
          <div className={styles.fact}>
            <strong>{kept}</strong>
            <span>{kept === 1 ? "produto a comprar" : "produtos a comprar"}</span>
          </div>
          <div className={styles.fact}>
            <strong>{groups.filter((group) => group.supplierId !== null).length}</strong>
            <span>fornecedores</span>
          </div>
          <div className={styles.fact}>
            <strong>{money(total)}</strong>
            <span>estimado pelo último custo</span>
          </div>
          <div className={styles.fact}>
            <strong>{withoutCost}</strong>
            <span>sem custo conhecido</span>
          </div>
          <div className={styles.fact}>
            <strong className={suggestion.customerOrders > 0 ? base.warning : undefined}>{suggestion.customerOrders}</strong>
            <span>{suggestion.customerOrders === 1 ? "encomenda de cliente aguardando compra" : "encomendas de clientes aguardando compra"}</span>
          </div>
          <div className={styles.fact}>
            <strong>{suggestion.notes}</strong>
            <span>{suggestion.notes === 1 ? "anotação da loja aguardando compra" : "anotações da loja aguardando compra"}</span>
          </div>
        </div>
        {flagged > 0 && (
          <p>
            <strong>
              {flagged === 1 ? "1 produto tem" : `${flagged} produtos têm`} encomenda de cliente ou anotação da loja.
            </strong>{" "}
            A encomenda já está somada na quantidade a comprar; a anotação só destaca o produto.{" "}
            <Link href={`/anotacoes-e-encomendas?filial=${branchId}`}>Ver os lançamentos</Link>
          </p>
        )}
        <p className={base.hint}>
          {suggestion.listed < suggestion.total && `Filtro ligado: ${suggestion.listed} de ${suggestion.total} produtos da sugestão. `}
          {suggestion.listed > suggestion.products.length && `Mostrando os primeiros ${suggestion.products.length}; filtre por fornecedor para ver os demais. `}
          Os ajustes valem só nesta conferência e somem ao sair da página{canOrder ? ", a não ser que você grave o pedido do fornecedor" : ""}.
        </p>
        <div className={base.inline}>
          <button type="button" disabled={kept === 0} onClick={() => download(fileName(branchName), suggestionCsv(groups, adjustments))}>
            {onlyAsked ? "Exportar planilha do que está na tela" : "Exportar planilha de tudo"}
          </button>
          {flagged > 0 && (
            <button type="button" aria-pressed={onlyAsked} onClick={() => setOnlyAsked((value) => !value)}>
              {onlyAsked ? "Ver todos os produtos" : "Ver só encomendas e anotações"}
            </button>
          )}
          {changed && (
            <button type="button" onClick={() => setAdjustments({ quantities: {}, removed: {} })}>
              Desfazer os ajustes
            </button>
          )}
        </div>
      </section>

      {groups.map((group) => (
        <SupplierCard
          key={group.key}
          group={group}
          adjustments={adjustments}
          branchId={branchId}
          canOrder={canOrder}
          selected={selected}
          onSelect={setSelected}
          onQuantity={setQuantity}
          onRemove={(id) => setRemoved(id, true)}
          onExport={() => download(fileName(branchName, group.name), suggestionCsv([group], adjustments))}
        />
      ))}

      {waiting.length > 0 && (
        <section className={base.card}>
          <h2>Anotados pela loja</h2>
          <p className={base.hint}>
            A loja pediu estes produtos, mas pela conta do mínimo e máximo não há o que comprar. Inclua na compra os que fizerem
            sentido; a quantidade você ajusta na lista do fornecedor.
          </p>
          <div className={base.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Código</th>
                  <th>Produto</th>
                  <th>Recado da loja</th>
                  <th>Estoque</th>
                  <th>A caminho</th>
                  <th>Mínimo</th>
                  <th>Máximo</th>
                  <th>Fornecedor</th>
                  <th />
                </tr>
              </thead>
              <tbody>
                {waiting.map((product) => (
                  <tr key={product.id} className={product.id === selected ? styles.selected : undefined}>
                    <td>{product.code}</td>
                    <td>
                      <button type="button" className={styles.pick} onClick={() => setSelected(product.id)} aria-pressed={product.id === selected}>
                        {product.name}
                      </button>{" "}
                      <span className={styles.status}>Anotado</span>
                    </td>
                    <td>{product.requests.map((request) => requestText(request)).join("; ")}</td>
                    <td className={styles.number}>{number(product.stock)}</td>
                    <td className={styles.number}>{product.incoming === 0 ? "—" : number(product.incoming)}</td>
                    <td className={styles.number}>{product.minimum === null ? "—" : number(product.minimum)}</td>
                    <td className={styles.number}>{product.maximum === null ? "—" : number(product.maximum)}</td>
                    <td>{product.supplierName ?? "Sem fornecedor"}</td>
                    <td>
                      <button
                        type="button"
                        onClick={() => {
                          setRemoved(product.id, false);
                          setQuantity(product.id, String(product.pack).replace(".", ","));
                        }}
                      >
                        Incluir na compra
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>
      )}

      {removed.length > 0 && (
        <section className={base.card}>
          <h2>Tirados da lista</h2>
          <ul>
            {removed.map((product) => (
              <li key={product.id}>
                {product.name}{" "}
                <button
                  type="button"
                  className={styles.pick}
                  onClick={() => {
                    setRemoved(product.id, false);
                    if (quantityOf(product, adjustments) <= 0) setQuantity(product.id, "");
                  }}
                >
                  Voltar para a lista
                </button>
              </li>
            ))}
          </ul>
        </section>
      )}

      {chosen && (
        <section className={base.card} aria-live="polite">
          <h2>A conta de {chosen.name}</h2>
          {suggestionSteps(chosen).map((step) => (
            <div key={step.label} className={base.stack}>
              <span className={base.hint}>{step.label}</span>
              <p className={styles.formula}>{step.formula}</p>
            </div>
          ))}
          <p>
            {chosen.supplierName
              ? `Última compra: ${chosen.supplierName}, em ${chosen.lastPurchaseAt ? day(chosen.lastPurchaseAt) : "—"}, a ${money(chosen.lastCost ?? 0)} a unidade${chosen.supplierCode ? ` (código do fornecedor ${chosen.supplierCode})` : ""}.`
              : "Este produto ainda não teve compra lançada nesta filial: sem fornecedor e sem custo."}
          </p>
          {chosen.requests.length > 0 && (
            <div className={base.stack}>
              <strong>O que a loja pediu</strong>
              <ul>
                {chosen.requests.map((request) => (
                  <li key={request.id}>
                    {requestText(request)} ({day(request.createdAt)})
                  </li>
                ))}
              </ul>
            </div>
          )}
          {chosen.surplus.length > 0 && (
            <p>
              Sobra em outra filial: {chosen.surplus.map((row) => `${row.branchName} tem ${number(row.quantity)} acima do máximo`).join("; ")}.
              Vale conferir uma transferência antes de comprar.
            </p>
          )}
          <p className={base.hint}>
            <a href={`/produtos/${chosen.id}?aba=estoque`}>Abrir o cadastro do produto</a>
          </p>
        </section>
      )}
    </>
  );
}

interface CardProps {
  group: SupplierGroup;
  adjustments: Adjustments;
  branchId: string;
  canOrder: boolean;
  selected: string | null;
  onSelect: (id: string) => void;
  onQuantity: (id: string, value: string) => void;
  onRemove: (id: string) => void;
  onExport: () => void;
}

function SupplierCard({ group, adjustments, branchId, canOrder, selected, onSelect, onQuantity, onRemove, onExport }: CardProps) {
  const [saved, setSaved] = useState<string | null>(null);
  const [error, setError] = useState<ApiError>();
  const [pending, start] = useTransition();
  const invalid = group.products.some((product) => quantityProblem(adjustments.quantities[product.id]) !== null);
  const drafted = group.products.filter((product) => product.drafted > 0).length;
  const saveOrder = () =>
    start(async () => {
      const result = await createPurchaseOrder(branchId, group.supplierId ?? "", orderItems(group, adjustments), "/sugestao-de-compra");
      setError(result.ok ? undefined : result.error);
      if (result.ok) setSaved(result.id);
    });
  return (
    <section className={base.card}>
      <h2>{group.name}</h2>
      <p className={base.hint}>
        {group.products.length} {group.products.length === 1 ? "produto" : "produtos"}, {money(group.total)} pelo último custo
        {group.withoutCost > 0 && ` (${group.withoutCost} sem custo conhecido)`}.
      </p>
      <div className={base.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Código</th>
              <th>Produto</th>
              <th>Curva</th>
              <th>Estoque</th>
              <th>A caminho</th>
              <th>Mínimo</th>
              <th>Máximo</th>
              <th>Sugerido</th>
              <th>Comprar (un)</th>
              <th>Último custo</th>
              <th>Total</th>
              <th>Sobra em outra filial</th>
              <th />
            </tr>
          </thead>
          <tbody>
            {group.products.map((product) => {
              const quantity = quantityOf(product, adjustments);
              const problem = quantityProblem(adjustments.quantities[product.id]);
              return (
                <tr key={product.id} className={product.id === selected ? styles.selected : undefined}>
                  <td>{product.code}</td>
                  <td>
                    <button type="button" className={styles.pick} onClick={() => onSelect(product.id)} aria-pressed={product.id === selected}>
                      {product.name}
                    </button>
                    {requestTags(product).map((tag) => (
                      <span key={tag} style={{ marginLeft: 6 }} className={tag === "Encomenda" ? `${base.badge} ${base.pending}` : styles.status} title={product.requests.map((request) => requestText(request)).join("; ")}>
                        {tag === "Encomenda" ? `Encomenda: ${number(product.requested)} un` : tag}
                      </span>
                    ))}
                    {problem && (
                      <>
                        <br />
                        <small className={base.error} role="alert">
                          {problem}
                        </small>
                      </>
                    )}
                  </td>
                  <td>{product.curve ?? "—"}</td>
                  <td className={styles.number}>{number(product.stock)}</td>
                  <td className={styles.number}>
                    {product.incoming === 0 ? "—" : number(product.incoming)}
                    {product.drafted > 0 && (
                      <>
                        <br />
                        <small>{number(product.drafted)} em rascunho</small>
                      </>
                    )}
                  </td>
                  <td className={styles.number}>
                    {product.minimum === null ? "—" : number(product.minimum)}
                    {product.locked && " (travado)"}
                  </td>
                  <td className={styles.number}>{product.maximum === null ? "—" : number(product.maximum)}</td>
                  <td>{packText(product.suggested, product.pack)}</td>
                  <td className={styles.quantity}>
                    <input
                      aria-label={`Quantidade a comprar de ${product.name}`}
                      inputMode="decimal"
                      maxLength={11}
                      placeholder={number(product.suggested)}
                      value={adjustments.quantities[product.id] ?? ""}
                      onChange={(event) => onQuantity(product.id, event.target.value)}
                      onBlur={() => {
                        const typed = adjustments.quantities[product.id] ?? "";
                        const text = formatDecimalText(typed, QUANTITY);
                        if (text !== typed) onQuantity(product.id, text);
                      }}
                    />
                  </td>
                  <td className={styles.number}>{product.lastCost === null ? "—" : money(product.lastCost)}</td>
                  <td className={styles.number}>{product.lastCost === null ? "—" : money(Math.round(quantity * product.lastCost * 100) / 100)}</td>
                  <td>{product.surplus.length === 0 ? "—" : product.surplus.map((row) => `${row.branchName}: ${number(row.quantity)}`).join("; ")}</td>
                  <td>
                    <button type="button" onClick={() => onRemove(product.id)}>
                      Tirar
                    </button>
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
      <div className={base.inline}>
        <button type="button" onClick={onExport}>
          Exportar planilha {group.supplierId ? "deste fornecedor" : "destes produtos"}
        </button>
        {canOrder && group.supplierId && !saved && (
          <button type="button" disabled={pending || invalid} onClick={saveOrder}>
            Gravar pedido deste fornecedor
          </button>
        )}
      </div>
      <ErrorNotice error={error} />
      {saved && (
        <p className={base.success} role="status">
          Pedido gravado como rascunho com as quantidades acima. <Link href={`/pedidos-de-compra/${saved}`}>Abrir o pedido</Link> para
          conferir e marcar como enviado.
        </p>
      )}
      {canOrder && !saved && drafted > 0 && (
        <p className={base.hint}>
          {drafted === 1 ? "1 produto já está" : `${drafted} produtos já estão`} em rascunho de pedido. Rascunho não conta como mercadoria a
          caminho: confira em <Link href={`/pedidos-de-compra?filial=${branchId}&situacao=draft`}>Pedidos de compra</Link> antes de gravar outro.
        </p>
      )}
      {canOrder && !group.supplierId && (
        <p className={base.hint}>
          Produto sem fornecedor não entra em pedido por aqui: abra um pedido à mão em{" "}
          <Link href={`/pedidos-de-compra?filial=${branchId}`}>Pedidos de compra</Link> e escolha o fornecedor.
        </p>
      )}
    </section>
  );
}
