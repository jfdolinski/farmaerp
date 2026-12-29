"use client";

import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { pullProducts } from "./actions";
import look from "./etiquetas.module.css";
import { SAMPLE_DATA, withoutPrice, type LabelElement, type LabelProduct } from "./label";
import { LabelView } from "./label-view";

const PX_PER_MM = 96 / 25.4;

/** Prévia da etiqueta como vai sair, com o exemplo ou com um produto de verdade da filial. */
export function ProductPreview({ width, height, elements, branches }: { width: number; height: number; elements: LabelElement[]; branches: { id: string; name: string }[] }) {
  const [branchId, setBranchId] = useState(branches[0]?.id ?? "");
  const [query, setQuery] = useState("");
  const [found, setFound] = useState<LabelProduct[]>([]);
  const [product, setProduct] = useState<LabelProduct | null>(null);
  const [notice, setNotice] = useState("");
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();
  const data = product?.data ?? SAMPLE_DATA;
  const scale = Math.min(255 / (width * PX_PER_MM), 260 / (height * PX_PER_MM), 2);

  function search(branch = branchId, text = query.trim(), ids?: string[]) {
    if (!branch || (!ids && text === "")) return;
    setError(undefined);
    setNotice("");
    setFound([]);
    startTransition(async () => {
      const result = await pullProducts(branch, ids ? { source: "ids", ids } : { source: "search", query: text });
      if (!result.items) setError(result.error);
      else if (result.items.length === 0) setNotice("Nenhum produto encontrado.");
      else if (result.items.length === 1) setProduct(result.items[0]);
      else setFound(result.items.slice(0, 20));
    });
  }

  return (
    <fieldset className={styles.fieldset} data-own-keys>
      <legend>Como vai sair</legend>
      <span className={look.thumb} style={{ width: width * PX_PER_MM * scale, height: height * PX_PER_MM * scale }}>
        <div style={{ transform: `scale(${scale})` }}>
          <LabelView width={width} height={height} elements={elements} data={data} />
        </div>
      </span>
      <p className={styles.hint}>
        {product ? `${product.name}${product.discount_name ? ` · ${product.discount_name}` : " · sem desconto"}` : "Com dados de exemplo."}
      </p>
      {withoutPrice(elements, data) && <p className={styles.warning}>Neste produto a etiqueta sai sem nenhum preço.</p>}
      {branches.length > 0 && (
        <div className={look.fields}>
          {branches.length > 1 && (
            <label className={look.wide}>
              Filial
              <select
                value={branchId}
                onChange={(event) => {
                  setBranchId(event.target.value);
                  // O preço é o da filial: o mesmo produto é buscado de novo.
                  if (product) search(event.target.value, "", [product.product_id]);
                }}
              >
                {branches.map((branch) => (
                  <option key={branch.id} value={branch.id}>{branch.name}</option>
                ))}
              </select>
            </label>
          )}
          <label className={look.wide}>
            Ver com um produto
            <input
              value={query}
              maxLength={100}
              placeholder="Nome, código ou código de barras"
              onChange={(event) => setQuery(event.target.value)}
              onKeyDown={(event) => {
                if (event.key === "Enter") {
                  event.preventDefault();
                  search();
                }
              }}
            />
          </label>
          <div className={look.checks}>
            <button type="button" className="secondary" disabled={pending || query.trim() === ""} onClick={() => search()}>{pending ? "Buscando…" : "Buscar"}</button>
            {product && <button type="button" className="secondary" onClick={() => setProduct(null)}>Voltar ao exemplo</button>}
          </div>
          {found.length > 0 && (
            <label className={look.wide}>
              Produtos encontrados
              <select
                value=""
                onChange={(event) => {
                  setProduct(found.find((item) => item.product_id === event.target.value) ?? null);
                  setFound([]);
                }}
              >
                <option value="">Escolha um dos {found.length}…</option>
                {found.map((item) => (
                  <option key={item.product_id} value={item.product_id}>{item.code} · {item.name}</option>
                ))}
              </select>
            </label>
          )}
        </div>
      )}
      {notice && <p className={styles.hint}>{notice}</p>}
      <ErrorNotice error={error} />
    </fieldset>
  );
}
