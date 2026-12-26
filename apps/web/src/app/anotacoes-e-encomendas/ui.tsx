"use client";

import { useRouter } from "next/navigation";
import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import {
  createPurchaseRequest, deliverPurchaseRequest, dismissPurchaseRequest, type Done, type Option, searchRequestCustomers, searchRequestProducts,
} from "./actions";
import { type PurchaseRequest, requestBody, type RequestKind } from "./logic";
import base from "../terminais/page.module.css";
import { formatDecimalText, QUANTITY } from "../shell/decimal-field";
import { ReasonInput } from "../shell/reason-input";

/** Busca e escolha de um produto ou de um cliente. */
function Picker({ label, placeholder, chosen, onChoose, search, minLength = 1 }: {
  /** Quantos caracteres a busca exige. */
  minLength?: number;
  label: string;
  placeholder: string;
  chosen: Option | null;
  onChoose: (option: Option | null) => void;
  search: (query: string) => Promise<Done<{ rows: Option[] }>>;
}) {
  const [query, setQuery] = useState("");
  const [rows, setRows] = useState<Option[] | null>(null);
  const [error, setError] = useState<ApiError>();
  const [pending, start] = useTransition();
  if (chosen) {
    return (
      <p>
        {label}: <strong>{chosen.label}</strong>{" "}
        <button type="button" onClick={() => onChoose(null)}>
          Trocar
        </button>
      </p>
    );
  }
  const run = () =>
    start(async () => {
      const result = await search(query);
      setError(result.ok ? undefined : result.error);
      setRows(result.ok ? result.rows : null);
    });
  return (
    <div className={base.stack}>
      <div className={base.inline}>
        <label>
          {label}
          <input
            value={query}
            maxLength={100}
            placeholder={placeholder}
            onChange={(event) => setQuery(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") {
                event.preventDefault();
                if (query.trim().length >= minLength) run();
              }
            }}
          />
        </label>
        <button type="button" disabled={pending || query.trim().length < minLength} onClick={run}>
          Buscar
        </button>
      </div>
      <ErrorNotice error={error} />
      {rows && rows.length === 0 && <p>Nada encontrado.</p>}
      {rows && rows.length > 0 && (
        <ul>
          {rows.map((row) => (
            <li key={row.id}>
              {row.label}{" "}
              <button
                type="button"
                onClick={() => {
                  onChoose(row);
                  setRows(null);
                  setQuery("");
                }}
              >
                Escolher
              </button>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

/** Os dois lançamentos: anotar um produto que precisa ter, ou encomendar para um cliente. */
export function NewRequest({ branchId, branchName }: { branchId: string; branchName: string }) {
  const router = useRouter();
  const [kind, setKind] = useState<RequestKind | null>(null);
  const [product, setProduct] = useState<Option | null>(null);
  const [customer, setCustomer] = useState<Option | null>(null);
  const [quantity, setQuantity] = useState("1");
  const [note, setNote] = useState("");
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<ApiError>();
  const [notice, setNotice] = useState<string | null>(null);
  const [pending, start] = useTransition();

  const open = (next: RequestKind) => {
    setKind(next);
    setProduct(null);
    setCustomer(null);
    setQuantity("1");
    setNote("");
    setProblem(null);
    setError(undefined);
    setNotice(null);
  };
  const save = () => {
    if (kind === null) return;
    const parsed = requestBody({ kind, productId: product?.id ?? null, customerId: customer?.id ?? null, quantity, note });
    if ("problem" in parsed) {
      setProblem(parsed.problem);
      return;
    }
    setProblem(null);
    start(async () => {
      const result = await createPurchaseRequest(branchId, parsed.body);
      setError(result.ok ? undefined : result.error);
      if (result.ok) {
        setNotice(kind === "note" ? "Anotação lançada. O comprador já vê o produto em destaque." : "Encomenda lançada. A quantidade já entra na sugestão de compra.");
        setKind(null);
        router.refresh();
      }
    });
  };

  return (
    <section className={base.card}>
      <h2>Lançar em {branchName}</h2>
      <div className={base.inline}>
        <button type="button" aria-pressed={kind === "note"} onClick={() => open("note")}>
          Anotar produto
        </button>
        <button type="button" aria-pressed={kind === "customer_order"} onClick={() => open("customer_order")}>
          Nova encomenda
        </button>
      </div>
      <p className={base.hint}>
        Anotação: você percebeu que o produto precisa estar no estoque. Encomenda: um cliente quer o produto e a venda já é dele.
      </p>
      {notice && (
        <p className={base.success} role="status">
          {notice}
        </p>
      )}
      {kind && (
        <div className={base.stack}>
          <h3>{kind === "note" ? "Anotar produto" : "Nova encomenda"}</h3>
          <Picker label="Produto" placeholder="Nome, código ou código de barras" chosen={product} onChoose={setProduct} search={searchRequestProducts} />
          {kind === "customer_order" && (
            <>
              <Picker
                label="Cliente"
                placeholder="Nome ou CPF/CNPJ (ao menos 3 letras)"
                minLength={3}
                chosen={customer}
                onChoose={setCustomer}
                search={(query) => searchRequestCustomers(branchId, query)}
              />
              <div className={base.inline}>
                <label>
                  Quantidade (un)
                  <input inputMode="decimal" maxLength={11} value={quantity} onChange={(event) => setQuantity(event.target.value)} onBlur={() => setQuantity(formatDecimalText(quantity, QUANTITY))} />
                </label>
              </div>
            </>
          )}
          <label>
            Recado para o comprador (opcional)
            <input
              value={note}
              maxLength={300}
              placeholder={kind === "note" ? "Ex.: três clientes pediram esta semana" : "Ex.: retira na sexta"}
              onChange={(event) => setNote(event.target.value)}
            />
          </label>
          {problem && (
            <p className={base.error} role="alert">
              {problem}
            </p>
          )}
          <ErrorNotice error={error} />
          <div className={base.inline}>
            <button type="button" disabled={pending} onClick={save}>
              {kind === "note" ? "Lançar anotação" : "Lançar encomenda"}
            </button>
            <button type="button" disabled={pending} onClick={() => setKind(null)}>
              Desistir
            </button>
          </div>
        </div>
      )}
    </section>
  );
}

/** Entregar a encomenda ao cliente ou dispensar o lançamento, com motivo. */
export function RequestActions({ request }: { request: PurchaseRequest }) {
  const router = useRouter();
  const [dismissing, setDismissing] = useState(false);
  const [reason, setReason] = useState("");
  const [error, setError] = useState<ApiError>();
  const [pending, start] = useTransition();
  const run = (work: () => Promise<Done>) =>
    start(async () => {
      const result = await work();
      setError(result.ok ? undefined : result.error);
      if (result.ok) {
        setDismissing(false);
        router.refresh();
      }
    });
  if (!request.canDeliver && !request.canDismiss) return null;
  return (
    <div className={base.stack}>
      <div className={base.inline}>
        {request.canDeliver && (
          <button type="button" disabled={pending} onClick={() => run(() => deliverPurchaseRequest(request.id))}>
            Entregue ao cliente
          </button>
        )}
        {request.canDismiss && !dismissing && (
          <button type="button" disabled={pending} onClick={() => setDismissing(true)}>
            Dispensar
          </button>
        )}
      </div>
      {dismissing && (
        <div className={base.inline}>
          <label>
            Motivo
            <ReasonInput place="request.dismiss" onValue={setReason} ariaLabel={`Motivo para dispensar ${request.name}`} />
          </label>
          <button type="button" disabled={pending || reason.trim() === ""} onClick={() => run(() => dismissPurchaseRequest(request.id, reason))}>
            Confirmar
          </button>
          <button type="button" disabled={pending} onClick={() => setDismissing(false)}>
            Desistir
          </button>
        </div>
      )}
      <ErrorNotice error={error} />
    </div>
  );
}
