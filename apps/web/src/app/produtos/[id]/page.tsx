import type { Metadata } from "next";
import Link from "next/link";
import { catalogLinkReasonText, catalogLookupCodes, type CatalogLinkResult } from "../catalog-lookup";
import { redirect } from "next/navigation";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { CatalogResults, CatalogRow, controlledLabel } from "../catalog-results";
import { moneyText, regionLabel, statusLabel } from "../commercial-format";
import {
  AddPmcForm,
  BranchRow,
  PmcRow,
  PriceEvent,
  ReactivateForm,
  StatusEvent,
} from "../commercial-ui";
import { PriceSheet } from "../price-sheet";
import { BarcodeRow, BarcodeTable, EditProductForm, ProductStructure, ProductValues } from "../ui";
import { BatchTrackingRow, TrackingRow } from "../../estoque/ui";
import { StockLevels, type StockLevelRow } from "../curva-abc/calculadora/stock-level";
import { PriceHistory, type PriceHistoryRow } from "../price-history";
import type { Pricing } from "../pricing-ui";
import { BalanceRow, dayText, quantityText } from "../../estoque/format";
import { ProductTax, ServiceTax, ServiceTaxRow, TaxRow } from "../tax";
import { ProductTaxInfo } from "../tax-info";
import { AddProductSupplierForm, ProductSupplierForm, ProductSupplierRow, SupplierOption } from "../../fornecedores/ui";
import { documentText, fractionText } from "../../fornecedores/format";
import { costText, dateTimeText } from "../../notas/format";
import { decimal } from "../curva-abc/format";
import styles from "../../terminais/page.module.css";
import { ProductGallery, ProductImage } from "../images";
import { activeTab, TabItem, Tabs } from "../../shell/tabs";
import { MOVEMENT_LABELS } from "../../estoque/format";
import { MovementList, type ProductMovements } from "./movements";
import { type ImportedFractionEvent, ImportedFractionAudit } from "./imported-audit";
import { StockAuditList, type StockAudit } from "./stock-audit";
import { ProductConditionList } from "./conditions";
import { conditionFilter, type ProductConditions } from "./conditions-logic";
import { AUDIT_TYPES } from "../curva-abc/calculadora/stock-audit-logic";
import { CatalogSearchButton } from "../catalog-search";
import search from "../catalog-search.module.css";
import { CatalogAudit, CatalogEvent } from "../catalog-audit";
import { CatalogControl, CatalogState } from "../catalog-control";
import { CatalogDetails, CatalogDetailsList } from "../catalog-details";
import { isMedicine, MedicineCard } from "./medicine";
import { CloneProductButton } from "../clone";
import { COMPETITOR_PERMISSION, CompetitorResult, CompetitorTable } from "../competitor-prices";

interface AverageCostRow {
  branch_id: string;
  branch_name: string;
  average_cost: string | null;
  stock_quantity: string;
  updated_at: string;
}

export const metadata: Metadata = { title: "Produto · Suri" };

interface ProductDetail extends ProductValues {
  id: string;
  code: string;
  display_name: string;
  catalog_name: string | null;
  images?: ProductImage[];
  active_ingredient: string | null;
  catalog_manufacturer: string | null;
  catalog_brand: string | null;
  catalog_department: string | null;
  ms_registration: string | null;
  controlled_class: string | null;
  ncm: string | null;
  cest: string | null;
  tax_origin: number | null;
  own_ncm: string | null;
  own_cest: string | null;
  own_nbs: string | null;
  catalog_tax_origin: number | null;
  catalog_state: CatalogState | null;
  catalog_details: CatalogDetails | null;
  catalog_tax_type: "product" | "service" | null;
  cloned_from_id: string | null;
  cloned_from_code: string | null;
  cloned_from_name: string | null;
  barcodes: BarcodeRow[];
  grid: BranchRow[];
  /** Status padrão (vale para as filiais sem status próprio). */
  network_status: string | null;
  pmc: PmcRow[];
  prices: PriceEvent[];
  status_events: StatusEvent[];
}

interface AbcCurveRow {
  branch_id: string;
  branch_name: string;
  curve: string | null;
  quantity: string;
  working_days: string;
  monthly_average: string;
  calculated_at: string;
  history: { from: string | null; to: string | null; monthlyAverage: number; occurredAt: string }[];
}

const dateText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", {
    dateStyle: "short",
    timeStyle: "short",
    timeZone: "America/Sao_Paulo",
  });

type Params = Promise<{ id: string }>;
type SearchParams = Promise<{
  catalogo?: string | string[];
  religar?: string | string[];
  vincular?: string | string[];
  origem?: string | string[];
  aba?: string | string[];
  clonado?: string | string[];
  semPrecos?: string | string[];
  semRegras?: string | string[];
  filial?: string | string[];
  tipo?: string | string[];
  pagina?: string | string[];
  situacao?: string | string[];
}>;

export default function ProductPage({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando produto...</p>}>
        <ProductContent params={params} searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

const MEDICINE_TAB: TabItem = { id: "medicamento", label: "Medicamento" };

const EMPTY_STRUCTURE: ProductStructure = {
  categories: [],
  groups: [],
  channels: [],
  units: [{ code: "UN", name: "Unidade", fractional: false }], responsibles: [], people: [],
};

async function ProductContent({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  const { id } = await params;
  const path = `/produtos/${id}`;
  const user = await requireUser(path);
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando produto...</p>}>
      <ProductData params={params} searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ProductData({ params, searchParams, user }: { params: Params; searchParams: SearchParams; user: CurrentUser }) {
  const { id } = await params;
  const path = `/produtos/${id}`;
  const canManage = can(user, "products.manage");
  const canPrice = can(user, "products.price");
  const canSeeStock = can(user, "stock.view");
  const canTrack = can(user, "stock.batch");
  const canSeeCompetitors = can(user, COMPETITOR_PERMISSION);

  if (!can(user, "products.view") && !canManage) {
    return (
      <>
        <h1>Produto</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os produtos.</p>
        </section>
      </>
    );
  }

  const { catalogo, religar, vincular, origem, aba, clonado, semPrecos, semRegras, filial, tipo, pagina, situacao } = await searchParams;
  const canSeeSuppliers = can(user, "purchases.view") || can(user, "purchases.manage");
  const canSeeRules = can(user, "rules.view") || can(user, "rules.manage");
  const canManageSuppliers = can(user, "purchases.manage");
  const tabs: TabItem[] = [
    { id: "cadastro", label: "Cadastro" },
    { id: "tributacao", label: "Tributação" },
    { id: "precos", label: "Preços e PMC" },
    ...(canSeeRules ? [{ id: "condicoes", label: "Condições" }] : []),
    ...(canSeeStock || canSeeSuppliers ? [{ id: "estoque", label: "Estoque e custo" }] : []),
    ...(canSeeStock ? [{ id: "movimentacoes", label: "Movimentações" }] : []),
    ...(canSeeSuppliers ? [{ id: "fornecedores", label: "Fornecedores" }] : []),
    { id: "codigos", label: "Códigos de barras" },
    ...(canSeeCompetitors ? [{ id: "concorrencia", label: "Concorrência" }] : []),
    { id: "auditoria", label: "Auditoria" },
  ];
  // A aba Medicamento só existe para medicamento, o que só se sabe com o produto carregado.
  let tab = activeTab([...tabs, MEDICINE_TAB], aba);
  const needsStructure = tab === "cadastro" || tab === "codigos" || tab === MEDICINE_TAB.id;

  const [productResult, structureResult, taxResult, serviceTaxResult] = await Promise.all([
    apiFetch<ProductDetail>(`/admin/products/${encodeURIComponent(id)}`),
    needsStructure ? apiFetch<ProductStructure>("/admin/product-structure") : null,
    tab === "tributacao" ? apiFetch<TaxRow[]>(`/admin/products/${encodeURIComponent(id)}/tax`) : null,
    tab === "tributacao" ? apiFetch<ServiceTaxRow[]>(`/admin/products/${encodeURIComponent(id)}/service-tax`) : null,
  ]);
  if (!productResult.ok) {
    redirectIfNeeded(productResult.error, path);
    return (
      <>
        <h1>Produto</h1>
        <ErrorNotice error={productResult.error} />
        <Link href="/produtos">Voltar para produtos</Link>
      </>
    );
  }
  const product = productResult.data;
  if (isMedicine(product)) tabs.splice(1, 0, MEDICINE_TAB);
  else if (tab === MEDICINE_TAB.id) tab = "cadastro";
  const structure = structureResult?.ok ? structureResult.data : EMPTY_STRUCTURE;
  const productPath = encodeURIComponent(id);

  const [productSuppliers, supplierOptions, averageCosts, stock, pricing, abcCurves, stockLevels, priceHistory] = await Promise.all([
    tab === "fornecedores" && canSeeSuppliers
      ? apiFetch<ProductSupplierRow[]>(`/admin/products/${productPath}/suppliers`)
      : null,
    tab === "fornecedores" && canManageSuppliers ? apiFetch<SupplierOption[]>("/admin/suppliers?limit=200") : null,
    (tab === "estoque" || tab === "precos") && canSeeSuppliers
      ? apiFetch<AverageCostRow[]>(`/admin/products/${productPath}/average-costs`)
      : null,
    tab === "estoque" && canSeeStock
      ? apiFetch<{ balances: BalanceRow[]; tracking: TrackingRow[] }>(`/admin/products/${productPath}/stock`)
      : null,
    tab === "precos" ? apiFetch<Pricing>(`/admin/products/${productPath}/pricing`) : null,
    tab === "estoque" ? apiFetch<AbcCurveRow[]>(`/admin/product-abc/products/${productPath}`) : null,
    tab === "estoque" ? apiFetch<StockLevelRow[]>(`/admin/product-abc/stock-levels/${productPath}`) : null,
    tab === "precos" ? apiFetch<PriceHistoryRow[]>(`/admin/products/${productPath}/price-history`) : null,
  ]);

  const query = typeof catalogo === "string" ? catalogo.trim() : "";
  const linkingId = typeof vincular === "string" ? vincular : "";
  const byBarcode = origem === "barcode";
  // O desvinculado tem uma cópia própria dos dados: a busca só abre quando alguém pede para vincular de novo.
  const detached = product.catalog_state?.mode === "detached";
  const relinking = detached && canManage && (religar === "1" || Boolean(query || linkingId));
  const searching = tab === "cadastro" && canManage && (!product.catalog_product_id || relinking);
  // Busca automática só pelo código de barras principal (os outros nem são consultados).
  const codes = searching ? catalogLookupCodes(product.barcodes) : [];
  // Só a busca enviada entra na auditoria; a volta da tela para confirmar o vínculo, não.
  const audited = linkingId ? "" : `&productId=${productPath}&kind=search`;
  const [catalog, lookups, catalogHistory, importedHistory] = await Promise.all([
    searching && query && !byBarcode
      ? apiFetch<CatalogRow[]>(`/admin/catalog?q=${encodeURIComponent(query)}${audited}`)
      : null,
    Promise.all(
      codes.map((code) =>
        apiFetch<CatalogRow[]>(`/admin/catalog?q=${encodeURIComponent(code)}&productId=${productPath}&kind=lookup`),
      ),
    ),
    tab === "auditoria" ? apiFetch<CatalogEvent[]>(`/admin/products/${productPath}/catalog-history`) : null,
    tab === "auditoria" && (can(user, "stock.view") || can(user, "purchases.view"))
      ? apiFetch<ImportedFractionEvent[]>(`/admin/imported-notes/fractions/history?product=${productPath}`)
      : null,
  ]);
  // Depois da busca pelo código principal (que guarda o item achado): vincula agora ou diz por que
  // não. Não roda enquanto alguém escolhe um item à mão; se falhar, a tela segue sem o motivo.
  const linkNow =
    searching && !relinking && !linkingId
      ? await apiFetch<CatalogLinkResult>(`/admin/products/${productPath}/catalog/link-now`, { method: "POST" })
      : null;
  if (linkNow?.ok && linkNow.data.reason === "linked_now") redirect(path);
  const linkReason = linkNow?.ok ? catalogLinkReasonText(linkNow.data) : null;
  const movementBranch = typeof filial === "string" && /^[0-9a-f-]{36}$/i.test(filial) ? filial : "";
  const movementType = typeof tipo === "string" && Object.hasOwn(tab === "estoque" ? AUDIT_TYPES : MOVEMENT_LABELS, tipo) ? tipo : "";
  const movementPage = typeof pagina === "string" && /^[1-9]\d{0,5}$/.test(pagina) ? Number(pagina) : 1;
  const movementQuery = new URLSearchParams({ page: String(movementPage) });
  if (movementBranch) movementQuery.set("branch", movementBranch);
  if (movementType) movementQuery.set("type", movementType);
  const [movements, movementBranches] =
    tab === "movimentacoes"
      ? await Promise.all([
          apiFetch<ProductMovements>(`/admin/products/${productPath}/movements?${movementQuery.toString()}`, { timeoutMs: 30_000 }),
          apiFetch<{ id: string; name: string }[]>("/admin/branches"),
        ])
      : [null, null];
  const stockAudit =
    tab === "estoque" ? await apiFetch<StockAudit>(`/admin/product-abc/stock-audit/${productPath}?${movementQuery.toString()}`, { timeoutMs: 30_000 }) : null;
  const situation = conditionFilter(situacao);
  const conditions =
    tab === "condicoes"
      ? await apiFetch<ProductConditions>(`/admin/products/${productPath}/conditions?status=${situation.status}&page=${movementPage}`)
      : null;
  // Preços da concorrência: sempre na hora, no Catálogo (nada fica guardado).
  const competitors =
    tab === "concorrencia" && canSeeCompetitors
      ? await apiFetch<CompetitorResult>("/catalog/competitor-prices", { method: "POST", body: { productIds: [product.id] }, timeoutMs: 20_000 })
      : null;
  const items = catalog?.ok ? catalog.data : [];
  const suggestions = codes.flatMap((code, index) => {
    const result = lookups[index];
    return result.ok
      ? result.data.filter((row) => row.barcodes.includes(code) && !row.product_id).map((row) => ({ code, row }))
      : [];
  });
  // Item com o código principal que já está em outro produto: não dá para vincular aqui.
  const taken = codes.flatMap((code, index) => {
    const result = lookups[index];
    return result.ok ? result.data.filter((row) => row.barcodes.includes(code) && row.product_id && row.product_id !== product.id) : [];
  });
  const linking = (byBarcode ? suggestions.map((entry) => entry.row) : items).find(
    (item) => item.id === linkingId && !item.product_id,
  );

  for (const item of tabs) {
    if (item.id === "cadastro") item.attention = !product.catalog_product_id;
    if (item.id === "precos") item.attention = product.grid.some((row) => row.above_pmc);
    if (item.id === "codigos") item.count = product.barcodes.length;
  }

  /** Item achado pelo código principal, busca manual e a escolha: sem Catálogo ou vinculando de novo. */
  const catalogPicker = (
    <>
      {suggestions.map(({ code, row }) => (
        <div key={row.id} className={search.found} role="status">
          <span>
            Encontrado no Catálogo pelo código de barras {code}: <strong>{row.name}</strong>
            {row.manufacturer && ` · ${row.manufacturer}`}
          </span>
          {linking?.id !== row.id && (
            <Link href={`${path}?vincular=${row.id}&origem=barcode`}>Vincular a este item</Link>
          )}
        </div>
      ))}
      {codes.length > 0 && suggestions.length === 0 && taken.length === 0 && lookups.every((result) => result.ok) && (
        <p className={styles.hint}>O código de barras principal deste produto não está no Catálogo.</p>
      )}
      {relinking &&
        taken.map((row) => (
          <p key={row.id} className={styles.warning}>
            O item do Catálogo com este código, {row.name}, já está em{" "}
            <Link href={`/produtos/${row.product_id}`}>outro produto</Link>.
          </p>
        ))}
      {lookups.map((result, index) =>
        result.ok ? null : <ErrorNotice key={codes[index]} error={result.error} />,
      )}
      {canManage && <CatalogSearchButton action={path} initial={query} />}
      {catalog && !catalog.ok && <ErrorNotice error={catalog.error} />}
      {catalog?.ok && items.length === 0 && (
        <p className={styles.hint}>Nenhum item encontrado no Catálogo.</p>
      )}
      {items.length > 0 && (
        <CatalogResults
          items={items}
          actionLabel="Vincular"
          hrefFor={(item) => `${path}?catalogo=${encodeURIComponent(query)}&vincular=${item.id}`}
        />
      )}
      {linking && (
        <p role="status">
          Será vinculado a <strong>{linking.name}</strong>. Confira e confirme no Cadastro, acima.
        </p>
      )}
    </>
  );

  return (
    <>
      <div className={styles.header}>
        <h1>
          {product.code} · {product.display_name}
        </h1>
        <div className={styles.inline}>
          {canManage && <CloneProductButton productId={product.id} displayName={product.display_name} />}
          <Link href="/produtos">Voltar para produtos</Link>
        </div>
      </div>
      {clonado && product.cloned_from_id && (
        <div role="status" className={styles.card}>
          <p className={styles.success}>
            Produto clonado de {product.cloned_from_code} · {product.cloned_from_name}.
            {clonado === "interno"
              ? " Cadastre o código de barras na aba Códigos de barras: por enquanto ele tem só um código interno."
              : " Confira o cadastro."}
          </p>
          {semPrecos && (
            <p className={styles.warning}>
              Os preços, o PMC e a margem não foram copiados: você não tem permissão para alterar preços em toda a rede.
            </p>
          )}
          {semRegras && (
            <p className={styles.warning}>
              As regras do produto não foram copiadas: você não tem permissão para alterar regras em toda a rede.
            </p>
          )}
        </div>
      )}
      {!clonado && product.cloned_from_id && (
        <p className={styles.hint}>
          Clonado de{" "}
          <Link href={`/produtos/${encodeURIComponent(product.cloned_from_id)}`}>
            {product.cloned_from_code} · {product.cloned_from_name ?? "produto excluído"}
          </Link>
        </p>
      )}

      <Tabs base={path} items={tabs} active={tab}>
        {tab === "cadastro" && (
          <>
            <section className={styles.card}>
              <h2>Cadastro</h2>
              <EditProductForm
                key={linking?.id ?? "cadastro"}
                values={product}
                catalog={
                  linking ?? {
                    name: product.catalog_name,
                    manufacturer: product.catalog_manufacturer,
                    brand: product.catalog_brand,
                  }
                }
                structure={structure}
                canManage={canManage}
                linkingTo={linking?.id}
                linkSource={byBarcode ? "barcode" : "manual"}
              />
            </section>

            <section className={styles.card}>
              <h2>Dados do Catálogo</h2>
              {product.catalog_product_id ? (
                <div className={styles.catalogCard}>
                  <ProductGallery images={product.images ?? []} name={product.catalog_name ?? product.display_name} />
                  <div>
                    <p>
                      <strong>{product.catalog_name}</strong>
                    </p>
                    <p className={styles.hint}>
                      {[
                        product.active_ingredient,
                        product.catalog_manufacturer && `Fabricante ${product.catalog_manufacturer}`,
                        product.catalog_brand && `Marca ${product.catalog_brand}`,
                        product.catalog_department && `Departamento ${product.catalog_department}`,
                        product.ms_registration && `MS ${product.ms_registration}`,
                        product.ncm && `NCM ${product.ncm}`,
                        product.cest && `CEST ${product.cest}`,
                        product.controlled_class && controlledLabel(product.controlled_class),
                      ]
                        .filter(Boolean)
                        .join(" · ")}
                    </p>
                    <CatalogDetailsList details={product.catalog_details} service={product.catalog_tax_type === "service"} />
                    {!detached && <p className={styles.hint}>Estes dados vêm do Catálogo e não são editados pela loja.</p>}
                    {product.catalog_state && (
                      <CatalogControl productId={product.id} state={product.catalog_state} canManage={canManage} />
                    )}
                    {detached && canManage && !relinking && (
                      <Link href={`${path}?religar=1`} className={search.openLink}>
                        Vincular ao Catálogo de novo
                      </Link>
                    )}
                    {relinking && (
                      <>
                        <p className={styles.hint}>
                          Escolha o item do Catálogo. Ao confirmar, os dados e a tributação próprios dão lugar aos do Catálogo.{" "}
                          <Link href={path}>Desistir</Link>
                        </p>
                        {catalogPicker}
                      </>
                    )}
                  </div>
                </div>
              ) : (
                <>
                  <p className={styles.warning}>
                    Sem Catálogo: fica sem tributação e sem poder ser vendido até ser vinculado.
                  </p>
                  {linkReason && (
                    <p className={styles.hint} role="status">
                      {linkReason.text}
                      {linkReason.product && (
                        <>
                          {" "}
                          <Link href={`/produtos/${encodeURIComponent(linkReason.product.id)}`}>{linkReason.product.label}</Link>.
                        </>
                      )}
                    </p>
                  )}
                  {catalogPicker}
                </>
              )}
            </section>
          </>
        )}

        {tab === "tributacao" && taxResult && (
          <section className={styles.card}>
            <h2>Tributação</h2>
            <ProductTaxInfo
              canManage={canManage}
              info={{
                productId: product.id,
                service: product.catalog_tax_type === "service" || product.kind === "service",
                catalogNcm: product.ncm,
                ownNcm: product.own_ncm,
                cest: product.cest ?? product.own_cest,
                catalogNbs: typeof product.catalog_details?.nbs === "string" ? product.catalog_details.nbs : null,
                ownNbs: product.own_nbs,
                taxOrigin: product.tax_origin,
                catalogTaxOrigin: product.catalog_tax_origin,
              }}
            />
            {product.catalog_tax_type === "service" || product.kind === "service" ? (
              <>
                <p className={styles.hint}>
                  Serviço: a tributação vem do Catálogo pelo município de cada filial e fica fora da NFC-e (até a
                  orientação do contador).
                </p>
                {serviceTaxResult?.ok ? (
                  <ServiceTax rows={serviceTaxResult.data} />
                ) : (
                  serviceTaxResult && <ErrorNotice error={serviceTaxResult.error} />
                )}
              </>
            ) : taxResult.ok ? (
              <ProductTax rows={taxResult.data} />
            ) : (
              <ErrorNotice error={taxResult.error} />
            )}
            <p className={styles.hint}>
              As regras de cada NCM e NBS vêm do Catálogo e não são editadas pela loja; veja em{" "}
              <Link href="/fiscal?aba=ncm">Fiscal, NCM e NBS</Link>.
            </p>
          </section>
        )}

        {tab === "precos" && (
          <>
            <section className={styles.card}>
              <h2>Preços e PMC</h2>
              {product.grid.some((row) => row.above_pmc) && (
                <p className={styles.warning} role="status">
                  Há filial com preço acima do PMC. Revise os preços abaixo.
                </p>
              )}
              {product.uses_pmc && product.grid.some((row) => !row.state) && (
                <p className={styles.warning} role="status">
                  Há filial sem estado informado. Sem ele, o preço não pode ser salvo neste produto.{" "}
                  <Link href="/produtos/estrutura">Informar em Estrutura</Link>.
                </p>
              )}
              {pricing && !pricing.ok && <ErrorNotice error={pricing.error} />}
              <PriceSheet
                productId={product.id}
                grid={product.grid}
                pricing={pricing?.ok ? pricing.data : null}
                canPrice={canPrice}
                canStatus={can(user, "products.status")}
                networkStatus={product.network_status}
                usesPmc={product.uses_pmc ?? false}
                averageCosts={
                  canSeeSuppliers
                    ? Object.fromEntries(
                        (averageCosts?.ok ? averageCosts.data : []).map((row) => [row.branch_id, row.average_cost]),
                      )
                    : null
                }
              />
              {can(user, "products.reactivate") &&
                (product.network_status === "inactive" || product.grid.some((row) => row.status === "inactive")) && (
                  <ReactivateForm productId={product.id} grid={product.grid} networkStatus={product.network_status} />
                )}
              {priceHistory && !priceHistory.ok && <ErrorNotice error={priceHistory.error} />}
              {priceHistory?.ok && (
                <PriceHistory rows={priceHistory.data} />
              )}
              <details className={styles.reason}>
                <summary>Histórico de status</summary>
                <div className={styles.tableWrap}>
                  <table>
                    <thead>
                      <tr>
                        <th>Quando</th>
                        <th>Filial</th>
                        <th>Mudança</th>
                        <th>Motivo</th>
                        <th>Quem</th>
                      </tr>
                    </thead>
                    <tbody>
                      {product.status_events.map((event, index) => (
                        <tr key={index}>
                          <td>{dateText(event.created_at)}</td>
                          <td>{event.network ? <strong>Todas as filiais</strong> : event.branch_name}</td>
                          <td>
                            {statusLabel(event.old_status)} → {statusLabel(event.new_status)}
                            {event.follows_network && <small>Voltou ao status padrão</small>}
                          </td>
                          <td>{event.reason}</td>
                          <td>{event.author}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              </details>
              <details className={styles.reason}>
                <summary>PMC por estado</summary>
                {product.pmc.length === 0 && <p className={styles.hint}>Nenhum PMC informado.</p>}
              {product.pmc.length > 0 && (
                <div className={styles.tableWrap}>
                  <table>
                    <thead>
                      <tr>
                        <th>Estado</th>
                        <th>Região</th>
                        <th>Valor</th>
                        <th>Origem</th>
                        <th>Quando</th>
                      </tr>
                    </thead>
                    <tbody>
                      {product.pmc.map((row, index) => (
                        <tr key={index}>
                          <td>{row.state}</td>
                          <td>{regionLabel(row.pmc_region)}</td>
                          <td>
                            {moneyText(row.value)}
                            {row.full_value && Number(row.factor) !== 1 && (
                              <small className={styles.hint}> ({moneyText(row.full_value)} ÷ {fractionText(row.factor)})</small>
                            )}
                          </td>
                          <td>
                            {row.source === "catalog"
                              ? "Catálogo"
                              : row.source === "invoice"
                                ? "Nota"
                                : row.author
                                  ? `Digitado por ${row.author}`
                                  : "Digitado"}
                          </td>
                          <td>{dateText(row.created_at)}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
              {canPrice && <AddPmcForm productId={product.id} />}
              </details>
            </section>
          </>
        )}

        {conditions &&
          (conditions.ok ? (
            <ProductConditionList data={conditions.data} filter={situation.value} base={path} />
          ) : (
            <ErrorNotice error={conditions.error} />
          ))}

        {tab === "estoque" && (
          <>
            {stock && !stock.ok && <ErrorNotice error={stock.error} />}
            {stock?.ok && (
              <section className={styles.card}>
                <div className={styles.header}>
                  <h2>Estoque</h2>
                  <Link href={`/estoque?q=${encodeURIComponent(product.code)}`}>Ver no estoque</Link>
                </div>
                {stock.data.balances.length === 0 && <p className={styles.hint}>Sem saldo neste produto.</p>}
                {stock.data.balances.length > 0 && (
                  <div className={styles.tableWrap}>
                    <table>
                      <thead>
                        <tr>
                          <th>Filial</th>
                          <th>Lote</th>
                          <th>Validade</th>
                          <th>Saldo</th>
                        </tr>
                      </thead>
                      <tbody>
                        {stock.data.balances.map((row) => (
                          <tr key={row.balance_id}>
                            <td>{row.branch_name}</td>
                            <td>
                              {row.batch_number ?? "Sem lote"}
                              {row.batch_barcode && <small>Código {row.batch_barcode}</small>}
                            </td>
                            <td>
                              {dayText(row.expires_on)}
                              {row.is_expired && <small className={styles.warning}>Vencido</small>}
                            </td>
                            <td>{quantityText(row.quantity)}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                )}
                <h3>Controle de lote</h3>
                {stock.data.tracking.map((row) => (
                  <BatchTrackingRow key={row.branch_id} productId={product.id} row={row} canManage={canTrack} />
                ))}
              </section>
            )}

            {abcCurves && (
              <section className={styles.card}>
                <h2>Curva ABC</h2>
                {!abcCurves.ok && <ErrorNotice error={abcCurves.error} />}
                {abcCurves.ok && abcCurves.data.length === 0 && (
                  <p className={styles.hint}>Ainda sem curva: o produto entra na curva da filial no recálculo depois de vender.</p>
                )}
                {abcCurves.ok && abcCurves.data.length > 0 && (
                  <ul className={styles.bullets}>
                    {abcCurves.data.map((row) => (
                      <li key={row.branch_id}>
                        {row.branch_name}: <strong>{row.curve ? `curva ${row.curve}` : "sem curva"}</strong> (média de{" "}
                        {decimal(row.monthly_average)} por mês: {decimal(row.quantity, 3)} em {decimal(row.working_days, 1)} dias úteis,
                        calculado em {dateText(row.calculated_at)})
                      </li>
                    ))}
                  </ul>
                )}
                <p className={styles.hint}>
                  <Link href="/produtos/configuracoes-estoque">Ver a curva ABC da filial</Link>
                </p>
              </section>
            )}

            {stockLevels && (
              <section className={styles.card}>
                <h2>Mínimo, máximo, faceamento e financiamento</h2>
                {!stockLevels.ok && <ErrorNotice error={stockLevels.error} />}
                {stockLevels.ok && <StockLevels productId={product.id} rows={stockLevels.data} />}
                <p className={styles.hint}>
                  O mínimo e o máximo vêm da conta da filial (média limpa × dias de cobertura da curva) e não são digitados. Faceamento é a quantidade para a prateleira não ficar vazia; financiamento, a que você quer ter pela
                  condição do fornecedor. Na sugestão de compra vale o maior dos quatro. A validade é o último dia em que o valor
                  conta; sem data, não vence, e depois dela conta como zero. <Link href="/produtos/configuracoes-estoque?aba=minmax">Ver a conta nas configurações de estoque</Link>
                </p>
              </section>
            )}

            {averageCosts && (
              <section className={styles.card}>
                <h2>Custo médio por filial</h2>
                {!averageCosts.ok && <ErrorNotice error={averageCosts.error} />}
                {averageCosts.ok && averageCosts.data.length === 0 && (
                  <p className={styles.hint}>Ainda não houve entrada por nota de compra nas filiais que você vê.</p>
                )}
                {averageCosts.ok && averageCosts.data.length > 0 && (
                  <div className={styles.tableWrap}>
                    <table>
                      <thead>
                        <tr>
                          <th>Filial</th>
                          <th>Custo médio</th>
                          <th>Saldo</th>
                          <th>Atualizado em</th>
                        </tr>
                      </thead>
                      <tbody>
                        {averageCosts.data.map((row) => (
                          <tr key={row.branch_id}>
                            <td>{row.branch_name}</td>
                            <td>{row.average_cost === null ? "Sem custo" : costText(row.average_cost)}</td>
                            <td>{quantityText(row.stock_quantity)}</td>
                            <td>{dateTimeText(row.updated_at)}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                )}
                <p className={styles.hint}>
                  Média móvel das entradas por nota de compra, sem descontar créditos de imposto.
                </p>
              </section>
            )}

            {stockAudit &&
              (stockAudit.ok ? (
                <StockAuditList
                  data={stockAudit.data}
                  page={movementPage}
                  base={path}
                  branches={stockLevels?.ok ? stockLevels.data.map((row) => ({ id: row.branch_id, name: row.branch_name })) : []}
                  branch={movementBranch}
                  type={movementType}
                />
              ) : (
                <ErrorNotice error={stockAudit.error} />
              ))}
          </>
        )}

        {tab === MEDICINE_TAB.id && <MedicineCard product={product} />}

        {tab === "fornecedores" && productSuppliers && (
          <section className={styles.card}>
            <h2>Fornecedores</h2>
            {!productSuppliers.ok && <ErrorNotice error={productSuppliers.error} />}
            {productSuppliers.ok && productSuppliers.data.length === 0 && (
              <p className={styles.hint}>Nenhum código de fornecedor ligado a este produto.</p>
            )}
            {productSuppliers.ok &&
              productSuppliers.data.map((row) => (
                <ProductSupplierForm
                  key={row.id}
                  row={row}
                  canManage={canManageSuppliers}
                  next={path}
                  title={
                    <Link href={`/fornecedores/${row.supplier_id}`}>
                      {row.supplier_name} · {documentText(row.supplier_cnpj)}
                    </Link>
                  }
                />
              ))}
            {supplierOptions && !supplierOptions.ok && <ErrorNotice error={supplierOptions.error} />}
            {supplierOptions?.ok && <AddProductSupplierForm productId={product.id} suppliers={supplierOptions.data} />}
          </section>
        )}

        {tab === "codigos" && (
          <section className={styles.card}>
            <h2>Códigos de barras</h2>
            <BarcodeTable
              productId={product.id}
              barcodes={product.barcodes}
              channels={structure.channels}
              canManage={canManage}
            />
          </section>
        )}

        {tab === "concorrencia" && competitors && (
          <section className={styles.card}>
            <h2>Preços da concorrência</h2>
            <p className={styles.hint}>
              Vendas da concorrência guardadas no Catálogo, consultadas agora. As da cidade da filial vêm primeiro.
            </p>
            {competitors.ok ? (
              <CompetitorTable item={competitors.data.items[0]} city={competitors.data.city} />
            ) : (
              <ErrorNotice error={competitors.error} />
            )}
          </section>
        )}

        {movements &&
          (movements.ok ? (
            <MovementList
              data={movements.data}
              page={movementPage}
              base={path}
              branches={movementBranches?.ok ? movementBranches.data : []}
              branch={movementBranch}
              type={movementType}
            />
          ) : (
            <ErrorNotice error={movements.error} />
          ))}

        {tab === "auditoria" && importedHistory && (
          <section className={styles.card}>
            <h2>Notas importadas reprocessadas</h2>
            <p className={styles.hint}>
              Cada nota do outro sistema refeita com o fracionamento corrigido: o que mudou, quem mudou e por quê.
            </p>
            {importedHistory.ok ? <ImportedFractionAudit events={importedHistory.data} /> : <ErrorNotice error={importedHistory.error} />}
          </section>
        )}
        {tab === "auditoria" && catalogHistory && (
          <section className={styles.card}>
            <h2>Catálogo</h2>
            <p className={styles.hint}>
              Cada busca no Catálogo feita na tela do produto, a automática pelo código de barras e cada vínculo feito,
              trocado ou desfeito.
            </p>
            {catalogHistory.ok ? (
              <CatalogAudit
                events={catalogHistory.data}
                clonedFrom={product.cloned_from_id ? `${product.cloned_from_code ?? ""} · ${product.cloned_from_name ?? "produto excluído"}` : null}
              />
            ) : (
              <ErrorNotice error={catalogHistory.error} />
            )}
          </section>
        )}
      </Tabs>
    </>
  );
}
