"use client";

import { useRouter } from "next/navigation";
import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import {
  createPurchaseOrder, type ProductOption, purchaseOrderAction, savePurchaseOrderItems, sendPurchaseOrderWhatsapp, searchOrderProducts, searchOrderSuppliers,
  type SupplierOption,
} from "./actions";
import {
  ACTION_LABEL, actionsFor, actionWarning, type DraftLine, draftItems, draftTotal, itemRemark, money, type Order, type OrderAction, orderCsv,
  orderFileName, packText, parseQuantity,
} from "./logic";
import { documentLabel, documentText } from "../fornecedores/format";
import base from "../terminais/page.module.css";
import styles from "../produtos/curva-abc/calculadora/calculator.module.css";
import print from "../convenios/print.module.css";
import { formatDecimalText, QUANTITY } from "../shell/decimal-field";

const number = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 3 });

function download(name: string, content: string) {
  const url = URL.createObjectURL(new Blob([content], { type: "text/csv;charset=utf-8" }));
  const link = document.createElement("a");
  link.href = url;
  link.download = name;
  link.click();
  URL.revokeObjectURL(url);
}

/** Pedido feito à mão: escolhe o fornecedor e abre o rascunho para incluir os produtos. */
export function NewOrder({ branchId, branchName }: { branchId: string; branchName: string }) {
  const router = useRouter();
  const [query, setQuery] = useState("");
  const [rows, setRows] = useState<SupplierOption[] | null>(null);
  const [error, setError] = useState<ApiError>();
  const [pending, start] = useTransition();

  const search = () =>
    start(async () => {
      const result = await searchOrderSuppliers(query);
      setError(result.ok ? undefined : result.error);
      setRows(result.ok ? result.rows : null);
    });
  const create = (supplierId: string) =>
    start(async () => {
      const result = await createPurchaseOrder(branchId, supplierId, []);
      if (result.ok) router.push(`/pedidos-de-compra/${result.id}`);
      else setError(result.error);
    });

  return (
    <section className={base.card}>
      <h2>Novo pedido</h2>
      <p className={base.hint}>Escolha o fornecedor; o pedido de {branchName} abre como rascunho para você incluir os produtos.</p>
      <form
        className={base.inline}
        onSubmit={(event) => {
          event.preventDefault();
          search();
        }}
      >
        <label>
          Fornecedor
          <input value={query} maxLength={100} onChange={(event) => setQuery(event.target.value)} placeholder="Nome, CPF ou CNPJ" />
        </label>
        <button type="submit" disabled={pending}>
          Buscar
        </button>
      </form>
      <ErrorNotice error={error} />
      {rows && rows.length === 0 && <p>Nenhum fornecedor encontrado. Cadastre em Compras › Fornecedores.</p>}
      {rows && rows.length > 0 && (
        <ul>
          {rows.map((row) => (
            <li key={row.id}>
              {row.name}
              {row.cnpj && ` (${documentLabel(row.cnpj)} ${documentText(row.cnpj)})`}{" "}
              <button type="button" disabled={pending} onClick={() => create(row.id)}>
                Abrir pedido
              </button>
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}

const toLines = (order: Order): DraftLine[] =>
  order.items.map((item) => ({
    productId: item.productId, code: item.code, name: item.name, quantity: String(item.quantity).replace(".", ","), pack: item.pack,
    unitCost: item.unitCost, remark: itemRemark(item),
  }));

/** Pedidos mandados pelo WhatsApp nesta visita: a tela é remontada quando a situação muda e o aviso precisa continuar. */
const queuedByWhatsapp = new Set<string>();

/** O pedido: rascunho editável, ou os produtos com o que chegou e o que falta; e as ações da situação. */
export function OrderView({ order, canWhatsapp = false }: { order: Order; canWhatsapp?: boolean }) {
  const router = useRouter();
  const editable = order.status === "draft" && order.canManage;
  const [lines, setLines] = useState<DraftLine[]>(() => toLines(order));
  const [dirty, setDirty] = useState(false);
  const [confirming, setConfirming] = useState<OrderAction | null>(null);
  const [whatsapp, setWhatsapp] = useState<"idle" | "confirming" | "queued">(() => (queuedByWhatsapp.has(order.id) ? "queued" : "idle"));
  const [error, setError] = useState<ApiError>();
  const [problem, setProblem] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [pending, start] = useTransition();

  const change = (next: DraftLine[]) => {
    setLines(next);
    setDirty(true);
    setNotice(null);
    setProblem(null);
  };
  const save = () => {
    const parsed = draftItems(lines);
    if ("problem" in parsed) {
      setProblem(parsed.problem);
      return;
    }
    start(async () => {
      const result = await savePurchaseOrderItems(order.id, parsed.items);
      setError(result.ok ? undefined : result.error);
      if (result.ok) {
        setDirty(false);
        setNotice("Alterações gravadas.");
        router.refresh();
      }
    });
  };
  const act = (action: OrderAction) =>
    start(async () => {
      const result = await purchaseOrderAction(order.id, action);
      setError(result.ok ? undefined : result.error);
      setConfirming(null);
      if (result.ok) router.refresh();
    });
  const sendWhatsapp = () =>
    start(async () => {
      const result = await sendPurchaseOrderWhatsapp(order.id);
      setError(result.ok ? undefined : result.error);
      if (result.ok) queuedByWhatsapp.add(order.id);
      else queuedByWhatsapp.delete(order.id);
      setWhatsapp(result.ok ? "queued" : "idle");
      if (result.ok) router.refresh();
    });
  const whatsappAllowed = canWhatsapp && order.canManage && ["draft", "sent", "partial"].includes(order.status);
  const actions = order.canManage ? actionsFor(order.status) : [];

  return (
    <>
      <section className={base.card}>
        <h2>Produtos</h2>
        {editable ? (
          <>
            {lines.length === 0 ? (
              <p>O pedido ainda não tem produtos. Inclua pela busca abaixo.</p>
            ) : (
              <div className={base.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Código</th>
                      <th>Produto</th>
                      <th>Comprar (un)</th>
                      <th>Embalagem</th>
                      <th>Último custo</th>
                      <th>Total</th>
                      <th />
                    </tr>
                  </thead>
                  <tbody>
                    {lines.map((line) => {
                      const quantity = parseQuantity(line.quantity);
                      return (
                        <tr key={line.productId}>
                          <td>{line.code}</td>
                          <td>
                            {line.name}
                            {line.remark && (
                              <>
                                {" "}
                                <span className={`${base.badge} ${base.pending}`}>{line.remark}</span>
                              </>
                            )}
                          </td>
                          <td className={styles.quantity}>
                            <input
                              aria-label={`Quantidade a comprar de ${line.name}`}
                              inputMode="decimal"
                              maxLength={11}
                              value={line.quantity}
                              aria-invalid={quantity === null}
                              onChange={(event) =>
                                change(lines.map((row) => (row.productId === line.productId ? { ...row, quantity: event.target.value } : row)))
                              }
                              onBlur={() => {
                                const text = formatDecimalText(line.quantity, QUANTITY);
                                if (text !== line.quantity) change(lines.map((row) => (row.productId === line.productId ? { ...row, quantity: text } : row)));
                              }}
                            />
                          </td>
                          <td>{line.pack === null ? "ao gravar" : quantity === null ? "—" : packText(quantity, line.pack)}</td>
                          <td className={styles.number}>{line.unitCost === null ? "—" : money(line.unitCost)}</td>
                          <td className={styles.number}>
                            {line.unitCost === null || quantity === null ? "—" : money(Math.round(quantity * line.unitCost * 100) / 100)}
                          </td>
                          <td>
                            <button type="button" onClick={() => change(lines.filter((row) => row.productId !== line.productId))}>
                              Tirar
                            </button>
                          </td>
                        </tr>
                      );
                    })}
                  </tbody>
                </table>
              </div>
            )}
            <p className={base.hint}>Total estimado pelo último custo: {money(draftTotal(lines))}.</p>
            <AddProduct
              orderId={order.id}
              taken={lines.map((line) => line.productId)}
              onAdd={(product) =>
                change([...lines, { productId: product.id, code: product.code, name: product.name, quantity: "1", pack: null, unitCost: null }])
              }
            />
            {problem && (
              <p className={base.error} role="alert">
                {problem}
              </p>
            )}
            {notice && (
              <p className={base.success} role="status">
                {notice}
              </p>
            )}
            <div className={base.inline}>
              <button type="button" disabled={!dirty || pending} onClick={save}>
                Gravar alterações
              </button>
              {dirty && <span className={base.hint}>Há alterações não gravadas.</span>}
            </div>
          </>
        ) : order.items.length === 0 ? (
          <p>Pedido sem produtos.</p>
        ) : (
          <div className={base.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Código</th>
                  <th>Cód. fornecedor</th>
                  <th>Código de barras</th>
                  <th>Produto</th>
                  <th>Pedido</th>
                  <th className={print.noPrint}>Chegou</th>
                  <th className={print.noPrint}>Falta</th>
                  <th>Último custo</th>
                  <th>Total</th>
                </tr>
              </thead>
              <tbody>
                {order.items.map((item) => (
                  <tr key={item.productId}>
                    <td>{item.code}</td>
                    <td>{item.supplierCode ?? "—"}</td>
                    <td>{item.barcode ?? "—"}</td>
                    <td>
                      {item.name}
                      {itemRemark(item) && (
                        <>
                          {" "}
                          <span className={`${base.badge} ${base.pending} ${print.noPrint}`}>{itemRemark(item)}</span>
                        </>
                      )}
                    </td>
                    <td>{packText(item.quantity, item.pack)}</td>
                    <td className={`${styles.number} ${print.noPrint}`}>{item.received === 0 ? "—" : number(item.received)}</td>
                    <td className={`${styles.number} ${print.noPrint}`}>{item.pending === 0 ? "—" : number(item.pending)}</td>
                    <td className={styles.number}>{item.unitCost === null ? "—" : money(item.unitCost)}</td>
                    <td className={styles.number}>{item.total === null ? "—" : money(item.total)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        {!editable && <p className={base.hint}>Total estimado pelo último custo: {money(order.total)}.</p>}
      </section>

      <section className={`${base.card} ${print.noPrint}`}>
        <h2>O que fazer com o pedido</h2>
        <ErrorNotice error={error} />
        {dirty && <p className={base.hint}>Grave as alterações antes de exportar ou enviar.</p>}
        <div className={base.inline}>
          <button type="button" disabled={dirty || order.items.length === 0} onClick={() => download(orderFileName(order), orderCsv(order))}>
            Exportar planilha
          </button>
          <button type="button" disabled={dirty || order.items.length === 0} onClick={() => window.print()}>
            Imprimir
          </button>
          {actions.map((action) => (
            <button
              key={action}
              type="button"
              disabled={pending || dirty || (action === "send" && order.items.length === 0)}
              onClick={() => setConfirming(action)}
            >
              {ACTION_LABEL[action]}
            </button>
          ))}
          {whatsappAllowed && (
            <button type="button" disabled={pending || dirty || order.items.length === 0} onClick={() => setWhatsapp("confirming")}>
              Enviar por WhatsApp
            </button>
          )}
        </div>
        {whatsapp === "confirming" && (
          <div className={base.stack} role="alertdialog" aria-label="Enviar por WhatsApp">
            <p>
              O fornecedor recebe um resumo e o pedido completo em PDF, no telefone do cadastro.
              {order.status === "draft" && " O pedido passa a enviado e conta como mercadoria a caminho."}
            </p>
            <div className={base.inline}>
              <button type="button" disabled={pending} onClick={sendWhatsapp}>
                Confirmar: enviar por WhatsApp
              </button>
              <button type="button" disabled={pending} onClick={() => setWhatsapp("idle")}>
                Desistir
              </button>
            </div>
          </div>
        )}
        {whatsapp === "queued" && (
          <p className={base.success} role="status">
            Pedido na fila do WhatsApp. Ele sai no ritmo e no horário de envio da filial.
          </p>
        )}
        {confirming && (
          <div className={base.stack} role="alertdialog" aria-label={ACTION_LABEL[confirming]}>
            <p>{actionWarning(confirming, order)}</p>
            <div className={base.inline}>
              <button type="button" disabled={pending} onClick={() => act(confirming)}>
                Confirmar: {ACTION_LABEL[confirming].toLowerCase()}
              </button>
              <button type="button" disabled={pending} onClick={() => setConfirming(null)}>
                Desistir
              </button>
            </div>
          </div>
        )}
        {!order.canManage && <p className={base.hint}>Você pode consultar o pedido, mas não alterá-lo.</p>}
        {order.status === "draft" && order.canManage && (
          <p className={base.hint}>
            Mande a planilha ou a impressão ao fornecedor pelo canal de sempre e marque o pedido como enviado. Só o pedido enviado
            conta como mercadoria a caminho e recebe baixa pela nota.
          </p>
        )}
      </section>
    </>
  );
}

function AddProduct({ orderId, taken, onAdd }: { orderId: string; taken: string[]; onAdd: (product: ProductOption) => void }) {
  const [query, setQuery] = useState("");
  const [rows, setRows] = useState<ProductOption[] | null>(null);
  const [error, setError] = useState<ApiError>();
  const [pending, start] = useTransition();
  const search = () =>
    start(async () => {
      const result = await searchOrderProducts(query, orderId);
      setError(result.ok ? undefined : result.error);
      setRows(result.ok ? result.rows : null);
    });
  return (
    <div className={base.stack}>
      <form
        className={base.inline}
        onSubmit={(event) => {
          event.preventDefault();
          if (query.trim() !== "") search();
        }}
      >
        <label>
          Incluir produto
          <input value={query} maxLength={100} onChange={(event) => setQuery(event.target.value)} placeholder="Nome, código ou código de barras" />
        </label>
        <button type="submit" disabled={pending || query.trim() === ""}>
          Buscar
        </button>
      </form>
      <ErrorNotice error={error} />
      {rows && rows.length === 0 && <p>Nenhum produto encontrado.</p>}
      {rows && rows.length > 0 && (
        <ul>
          {rows.map((row) => (
            <li key={row.id}>
              {row.code} · {row.name}{" "}
              {taken.includes(row.id) ? (
                <span className={base.hint}>já está no pedido</span>
              ) : (
                <button type="button" onClick={() => onAdd(row)}>
                  Incluir
                </button>
              )}
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}
