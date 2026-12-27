"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useEffect, useMemo, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { costText, moneyText, percentText, quantityText } from "../notas/format";
import { CompetitorTable, type CompetitorResult } from "../produtos/competitor-prices";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { loadCompetitors, loadSummaries } from "./actions";
import local from "./analysis.module.css";
import {
  type Analysis, type AnalysisRow, analysisRows, BATCH, type Digest, type Filters, filterRows, namesOf, NO_FILTERS, type Scope, type Situation, SITUATIONS,
} from "./logic";

const count = new Intl.NumberFormat("pt-BR");
const signedMoney = (value: number) => `${value > 0 ? "+" : ""}${moneyText(value)}`;
const plainPercent = (value: number) => `${value.toLocaleString("pt-BR", { maximumFractionDigits: 2 })}%`;
const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });

function columnsFor(canSeeCost: boolean, onOpen: (row: AnalysisRow) => void): DataTableColumn<AnalysisRow>[] {
  return [
    {
      ...textColumn<AnalysisRow>("product", "Produto", (row) => `${row.code} · ${row.name} ${row.barcode ?? ""}`),
      sort: (row) => row.name,
      render: (row) => (
        <>
          {/* O botão é o caminho pelo teclado; o clique em qualquer parte da linha faz o mesmo. */}
          <button type="button" className={local.link} onClick={(event) => { event.stopPropagation(); onOpen(row); }}>
            {row.code} · {row.name}
          </button>
          {row.barcode && (
            <>
              <br />
              <small>{row.barcode}</small>
            </>
          )}
        </>
      ),
    },
    textColumn("department", "Departamento", (row) => row.department, { hidden: true }),
    textColumn("category", "Categoria", (row) => row.category, { hidden: true }),
    textColumn("curve", "Curva", (row) => row.curve),
    numberColumn("stock", "Estoque", (row) => row.stock, quantityText),
    ...(canSeeCost
      ? [
          numberColumn<AnalysisRow>("cost", "Custo", (row) => row.cost, costText),
          numberColumn<AnalysisRow>("margin", "Margem", (row) => row.margin, plainPercent),
        ]
      : []),
    numberColumn("price", "Nosso preço", (row) => row.price, moneyText),
    numberColumn("min", "Menor", (row) => row.market.min, moneyText),
    numberColumn("average", "Média", (row) => row.market.average, moneyText),
    numberColumn("max", "Maior", (row) => row.market.max, moneyText),
    numberColumn("difference", "Diferença para a média", (row) => row.difference, signedMoney),
    numberColumn("percent", "Diferença (%)", (row) => row.percent, percentText),
    numberColumn("count", "Preços", (row) => row.market.count),
    dateColumn("latest", "Mais recente", (row) => row.market.latest, day),
  ];
}

/**
 * O nosso preço contra o da concorrência. O Catálogo responde 200 produtos por vez: a tela pede um lote
 * depois do outro e mostra o que já chegou; lote que falha para ali e pode ser retomado.
 */
export function PriceAnalysis({ analysis, userId, canOpenProduct }: { analysis: Analysis; userId: string; canOpenProduct: boolean }) {
  const router = useRouter();
  const { rows: products, branch_id: branchId } = analysis;
  const [changing, startChange] = useTransition();
  const [done, setDone] = useState(0);
  const [attempt, setAttempt] = useState(0);
  const [error, setError] = useState<ApiError | null>(null);
  const [city, setCity] = useState<string | null>(null);
  const [found, setFound] = useState<ReadonlyMap<string, Digest>>(new Map());
  const [scope, setScope] = useState<Scope>("city");
  const [filters, setFilters] = useState<Filters>(NO_FILTERS);
  const [open, setOpen] = useState<AnalysisRow | null>(null);

  useEffect(() => {
    if (done >= products.length) return;
    let alive = true;
    const batch = products.slice(done, done + BATCH).map((product) => product.id);
    void loadSummaries(branchId, batch).then(
      (result) => {
        if (!alive) return;
        if (!result.ok) return setError(result.error);
        setCity(result.data.city);
        setFound((current) => new Map([...current, ...result.data.items.map((item) => [item.product_id, item] as const)]));
        setDone(done + batch.length);
      },
      () => {
        if (alive) setError({ code: "FA583", message: "A consulta ao Catálogo parou no meio.", action: "Confira a internet e continue de onde parou.", retryable: true, traceId: null });
      },
    );
    return () => {
      alive = false;
    };
  }, [branchId, products, done, attempt]);

  const loading = done < products.length && !error;
  const inScope = useMemo(() => analysisRows(products, found, scope), [products, found, scope]);
  const rows = useMemo(() => filterRows(inScope, filters), [inScope, filters]);
  const columns = useMemo(() => columnsFor(analysis.can_see_cost, setOpen), [analysis.can_see_cost]);
  const cityName = city ?? "cidade da filial";
  const elsewhere = scope === "city" ? found.size - inScope.length : 0;
  const filter = (change: Partial<Filters>) => setFilters((current) => ({ ...current, ...change }));

  return (
    <section className={styles.card}>
      <p className={styles.hint}>
        Produtos com estoque na filial e com preço da concorrência no Catálogo, consultado agora. Clique num produto para ver os preços de cada
        loja.
      </p>
      <div className={styles.inline}>
        <label>
          Filial
          <select
            value={branchId}
            disabled={changing}
            onChange={(event) => {
              const next = event.target.value;
              startChange(() => router.replace(`/analise-de-preco?filial=${encodeURIComponent(next)}`));
            }}
          >
            {analysis.branches.map((branch) => (
              <option key={branch.id} value={branch.id}>
                {branch.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Preços de
          <select value={scope} onChange={(event) => setScope(event.target.value as Scope)}>
            <option value="city">{city ?? "Cidade da filial"}</option>
            <option value="all">Todas as cidades</option>
          </select>
        </label>
        <label>
          Departamento
          <select value={filters.department} onChange={(event) => filter({ department: event.target.value, category: "" })}>
            <option value="">Todos</option>
            {namesOf(products, "department").map((name) => (
              <option key={name}>{name}</option>
            ))}
          </select>
        </label>
        <label>
          Categoria
          <select value={filters.category} onChange={(event) => filter({ category: event.target.value })}>
            <option value="">Todas</option>
            {namesOf(products, "category", filters.department).map((name) => (
              <option key={name}>{name}</option>
            ))}
          </select>
        </label>
        <label>
          Curva ABC
          <select value={filters.curve} onChange={(event) => filter({ curve: event.target.value })}>
            <option value="">Todas</option>
            {["A", "B", "C", "D"].map((curve) => (
              <option key={curve}>{curve}</option>
            ))}
            <option value="none">Sem curva</option>
          </select>
        </label>
        <label>
          Situação
          <select value={filters.situation} onChange={(event) => filter({ situation: event.target.value as Situation | "" })}>
            <option value="">Todas</option>
            {Object.entries(SITUATIONS).map(([id, name]) => (
              <option key={id} value={id}>
                {name}
              </option>
            ))}
          </select>
        </label>
      </div>

      {products.length > 0 && (
        <div className={local.progress}>
          {loading && <progress value={done} max={products.length} aria-label="Consulta ao Catálogo" />}
          <p className={styles.hint} role="status">
            {loading ? "Consultando o Catálogo: " : "Consultados "}
            {count.format(done)} de {count.format(products.length)} produtos com estoque; {count.format(found.size)} com preço da concorrência.
          </p>
        </div>
      )}
      {error && (
        <>
          <ErrorNotice error={error} />
          <div>
            <button
              type="button"
              onClick={() => {
                setError(null);
                setAttempt(attempt + 1);
              }}
            >
              Continuar a consulta
            </button>
          </div>
        </>
      )}
      {elsewhere > 0 && (
        <p className={styles.hint}>
          {count.format(elsewhere)} {elsewhere === 1 ? "produto só tem preço" : "produtos só têm preço"} fora de {cityName}.{" "}
          <button type="button" className={local.link} onClick={() => setScope("all")}>
            Ver todas as cidades
          </button>
        </p>
      )}

      {products.length === 0 ? (
        <p>Nenhum produto de revenda com estoque nesta filial.</p>
      ) : (
        <DataTable
          rows={rows}
          columns={columns}
          storageKey={`suri.tabela.analise-de-preco.${userId}`}
          rowKey={(row) => row.id}
          defaultSort={{ id: "percent", desc: true }}
          resetKey={`${scope}|${JSON.stringify(filters)}`}
          itemLabel={["produto", "produtos"]}
          onRowClick={setOpen}
          emptyText={loading ? "Aguardando os preços do Catálogo..." : "Nenhum produto com preço da concorrência nestes filtros."}
        />
      )}
      {open && <ProductDialog key={open.id} row={open} branchId={branchId} canOpenProduct={canOpenProduct} onClose={() => setOpen(null)} />}
    </section>
  );
}

/** Os preços de cada concorrente de um produto, com o caminho para o cadastro. */
function ProductDialog({ row, branchId, canOpenProduct, onClose }: { row: AnalysisRow; branchId: string; canOpenProduct: boolean; onClose: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [result, setResult] = useState<{ ok: true; data: CompetitorResult } | { ok: false; error: ApiError } | null>(null);
  useEffect(() => {
    dialog.current?.showModal();
    let alive = true;
    void loadCompetitors(branchId, row.id).then(
      (loaded) => alive && setResult(loaded),
      () =>
        alive &&
        setResult({ ok: false, error: { code: "FA583", message: "O Catálogo não respondeu.", action: "Feche e abra o produto de novo.", retryable: true, traceId: null } }),
    );
    return () => {
      alive = false;
    };
  }, [branchId, row.id]);
  return (
    <dialog
      ref={dialog}
      className={local.dialog}
      aria-labelledby="concorrentes-titulo"
      onClose={onClose}
      onClick={(event) => {
        if (event.target === dialog.current) dialog.current?.close();
      }}
    >
      <div className={local.body}>
        <h2 id="concorrentes-titulo">
          {row.code} · {row.name}
        </h2>
        <p>
          Nosso preço: <strong>{row.price === null ? "sem preço" : moneyText(row.price)}</strong>. Estoque: {quantityText(row.stock)}.
        </p>
        {result === null && <p className={styles.hint}>Consultando o Catálogo...</p>}
        {result?.ok === false && <ErrorNotice error={result.error} />}
        {result?.ok && <CompetitorTable item={result.data.items[0]} city={result.data.city} />}
        <div className={local.actions}>
          {canOpenProduct && (
            <Link href={`/produtos/${row.id}?aba=precos`} target="_blank">
              Abrir o cadastro para mudar o preço
            </Link>
          )}
          <button type="button" onClick={() => dialog.current?.close()}>
            Fechar
          </button>
        </div>
      </div>
    </dialog>
  );
}
