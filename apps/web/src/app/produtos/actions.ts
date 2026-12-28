"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";
import { formatDecimalText, SIGNED_MONEY } from "../shell/decimal-field";

export interface ProductFormState {
  error?: ApiError;
  done?: boolean;
  /** O que falta arrumar no que foi digitado, conferido antes de enviar. */
  problem?: string;
}

const text = (form: FormData, field: string) =>
  String(form.get(field) ?? "").trim();
const optional = (form: FormData, field: string) => text(form, field) || null;
const checked = (form: FormData, field: string) => form.get(field) === "on";

/** Aceita vírgula. O que não for número segue como texto para a API recusar, em vez de virar o padrão. */
function fraction(form: FormData, field: string): number | string | null {
  const value = text(form, field).replace(",", ".");
  if (value === "") return null;
  const parsed = Number(value);
  return Number.isNaN(parsed) ? value : parsed;
}

function handleFailure(error: ApiError, next: string): ProductFormState {
  if (error.code === "FA402") {
    redirect(`/login?next=${encodeURIComponent(next)}&expired=1`);
  }
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

const productBody = (form: FormData) => ({
  catalogProductId: optional(form, "catalogProductId"),
  displayName: text(form, "displayName"),
  ownManufacturer: optional(form, "ownManufacturer"),
  categoryId: optional(form, "categoryId"),
  commissionGroupId: optional(form, "commissionGroupId"),
  pricingGroupId: optional(form, "pricingGroupId"),
  priceFamilyId: optional(form, "priceFamilyId"),
  purchaseGroupId: optional(form, "purchaseGroupId"),
  usesPmc: checked(form, "usesPmc"),
  onlineSaleBlocked: checked(form, "onlineSaleBlocked"),
  fractionQuantity: fraction(form, "fractionQuantity"),
  unit: optional(form, "unit"),
  soldByWeight: checked(form, "soldByWeight"),
  // Travado (já movimentou): o campo vem vazio e o tipo fica como está.
  kind: optional(form, "kind"),
  // Se o item do Catálogo veio da busca automática pelo código de barras (auditoria do produto).
  catalogSource: optional(form, "catalogSource"),
});

/** A busca que levou ao item do Catálogo no cadastro novo, para a auditoria do produto. */
function catalogLookup(form: FormData) {
  const query = text(form, "lookupQuery");
  const count = Number(text(form, "lookupCount"));
  if (!query || !Number.isInteger(count)) return null;
  return { kind: text(form, "lookupKind") === "lookup" ? "lookup" : "search", query, resultCount: count };
}

export async function createProduct(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const result = await apiFetch<{ id: string }>("/admin/products", {
    method: "POST",
    body: {
      ...productBody(form),
      barcode: text(form, "barcode"),
      barcodeIsInternal: checked(form, "barcodeIsInternal"),
      catalogLookup: catalogLookup(form),
    },
  });
  if (!result.ok) return handleFailure(result.error, "/produtos/novo");
  redirect(`/produtos/${result.data.id}`);
}

interface CloneResult {
  id: string;
  barcodeInternal: boolean;
  pricesSkipped: boolean;
  rulesSkipped: boolean;
}

/** Clona o cadastro e abre o produto novo, com o aviso do que falta (código de barras, preços, regras). */
export async function cloneProduct(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "id"));
  const barcode = optional(form, "barcode");
  const result = await apiFetch<CloneResult>(`/admin/products/${id}/clone`, {
    method: "POST",
    body: {
      displayName: text(form, "displayName"),
      barcode,
      barcodeIsInternal: barcode ? checked(form, "barcodeIsInternal") : null,
    },
  });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}`);
  const notice = new URLSearchParams({ clonado: result.data.barcodeInternal ? "interno" : "1" });
  if (result.data.pricesSkipped) notice.set("semPrecos", "1");
  if (result.data.rulesSkipped) notice.set("semRegras", "1");
  redirect(`/produtos/${encodeURIComponent(result.data.id)}?${notice.toString()}`);
}

export async function updateProduct(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "id"));
  const result = await apiFetch(`/admin/products/${id}`, {
    method: "PATCH",
    body: productBody(form),
  });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}`);
  // Um vínculo com o Catálogo acabou de ser confirmado: tira a escolha do endereço.
  if (text(form, "linking")) redirect(`/produtos/${id}`);
  refresh();
  return { done: true };
}

const barcodeOptions = (form: FormData) => ({
  sendsToSupplier: checked(form, "sendsToSupplier"),
  scanEnabled: checked(form, "scanEnabled"),
  fractionQuantity: fraction(form, "fractionQuantity"),
  channels: form.getAll("channels").map(String),
});

export async function addBarcode(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "productId"));
  const result = await apiFetch(`/admin/products/${id}/barcodes`, {
    method: "POST",
    body: {
      ...barcodeOptions(form),
      code: text(form, "code"),
      isInternal: checked(form, "isInternal"),
    },
  });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}`);
  refresh();
  return { done: true };
}

/** Salvar, tornar principal e remover ficam no mesmo formulário: o botão clicado decide. */
export async function changeBarcode(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "id"));
  const product = text(form, "productId");
  const intent = text(form, "intent");
  const result =
    intent === "primary"
      ? await apiFetch(`/admin/barcodes/${id}/primary`, { method: "POST" })
      : intent === "remove"
        ? await apiFetch(`/admin/barcodes/${id}/remove`, { method: "POST" })
        : await apiFetch(`/admin/barcodes/${id}`, {
            method: "PATCH",
            body: barcodeOptions(form),
          });
  if (!result.ok) return handleFailure(result.error, `/produtos/${product}`);
  refresh();
  return { done: true };
}

/** Aceita 1.234,56 e 12,5. O que não for número segue como texto para a API recusar. */
function moneyValue(raw: string): number | string {
  const value = raw.includes(",") ? raw.replaceAll(".", "").replace(",", ".") : raw;
  const parsed = Number(value);
  return value === "" || Number.isNaN(parsed) ? raw : parsed;
}

export async function addPmc(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "productId"));
  const result = await apiFetch(`/admin/products/${id}/pmc`, {
    method: "POST",
    body: {
      state: text(form, "state"),
      region: optional(form, "region"),
      value: moneyValue(text(form, "value")),
    },
  });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}`);
  refresh();
  return { done: true };
}

export async function setStatus(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "productId"));
  const result = await apiFetch(`/admin/products/${id}/status`, {
    method: "POST",
    body: {
      // Linha da rede marcada: muda o status padrão (e as filiais que seguem a rede).
      network: form.get("network") === "true",
      branchIds: form.getAll("branchIds").map(String),
      status: text(form, "status"),
      reason: optional(form, "reason"),
    },
  });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}`);
  refresh();
  return { done: true };
}

export async function reactivateProduct(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "productId"));
  const result = await apiFetch(`/admin/products/${id}/reactivate`, {
    method: "POST",
    body: {
      network: form.get("network") === "true",
      branchIds: form.getAll("branchIds").map(String),
      status: text(form, "status"),
      reason: optional(form, "reason"),
      // A senha não recebe trim: espaço pode fazer parte dela.
      password: String(form.get("password") ?? ""),
    },
  });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}`);
  refresh();
  return { done: true };
}

const ENTITY_PATHS: Record<string, string> = {
  category: "product-categories",
  group: "product-groups",
  channel: "sales-channels",
};

/** O responsável, só nos grupos de compra. */
const responsible = (form: FormData) => (form.has("responsibleUserId") ? { responsibleUserId: optional(form, "responsibleUserId") } : {});

const entityPath = (form: FormData) => ENTITY_PATHS[text(form, "entity")];

export async function createEntry(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const path = entityPath(form);
  if (!path) return {};
  const result = await apiFetch(`/admin/${path}`, {
    method: "POST",
    body: {
      name: text(form, "name"),
      parentId: optional(form, "parentId"),
      kind: optional(form, "kind"),
      ...responsible(form),
    },
  });
  if (!result.ok) return handleFailure(result.error, "/produtos/estrutura");
  refresh();
  return { done: true };
}

export async function changeEntry(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const path = entityPath(form);
  if (!path) return {};
  const id = encodeURIComponent(text(form, "id"));
  const result =
    text(form, "intent") === "delete"
      ? await apiFetch(`/admin/${path}/${id}/delete`, { method: "POST" })
      : await apiFetch(`/admin/${path}/${id}`, {
          method: "PATCH",
          body: { name: text(form, "name"), ...responsible(form) },
        });
  if (!result.ok) return handleFailure(result.error, "/produtos/estrutura");
  refresh();
  return { done: true };
}

/** Grava o intervalo de alteração de preço de um nível da estrutura; os dois campos vazios tiram o intervalo. */
export async function saveCategoryPriceRange(_previous: ProductFormState, form: FormData): Promise<ProductFormState> {
  const number = (field: string) => {
    const raw = formatDecimalText(text(form, field), SIGNED_MONEY);
    return raw === "" ? null : Number(raw.replace(",", "."));
  };
  const [min, max] = [number("min"), number("max")];
  if (Number.isNaN(min) || Number.isNaN(max)) return { problem: "Digite valores em reais, como -2,50 e 0,10." };
  const result = await apiFetch(`/admin/product-categories/${encodeURIComponent(text(form, "id"))}/price-range`, { method: "PATCH", body: { min, max } });
  if (!result.ok) return handleFailure(result.error, "/produtos/estrutura");
  refresh();
  return { done: true };
}

/**
 * Uma linha da planilha de preços: a rede (sem filial) ou uma loja. Grava só o que mudou, na ordem
 * PMC, preço, margem e custo, porque o preço é conferido contra o PMC. Na loja, "follow" encerra
 * o preço específico e ela volta a seguir a rede.
 */
export async function savePriceRow(_previous: ProductFormState, form: FormData): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "productId"));
  const branchId = optional(form, "branchId");
  const back = `/produtos/${id}`;
  const reason = optional(form, "reason");
  // Compara como número: "33,5" e "33,50" são o mesmo valor e não geram outro registro no histórico.
  const changed = (field: string) => moneyValue(text(form, field)) !== moneyValue(text(form, `was-${field}`));
  const send = async (path: string, body: Record<string, unknown>) => {
    const result = await apiFetch(`/admin/products/${id}/${path}`, { method: "POST", body });
    return result.ok ? null : result.error;
  };
  // O que já foi gravado antes de um erro precisa aparecer na tela.
  const fail = (error: Parameters<typeof handleFailure>[0], saved: boolean) => {
    if (saved) refresh();
    return handleFailure(error, back);
  };

  if (text(form, "intent") === "follow") {
    const error = await send("prices", { branchId, price: null, reason });
    if (error) return fail(error, false);
    refresh();
    return { done: true };
  }

  let saved = false;
  for (const key of [...form.keys()]) {
    if (!key.startsWith("pmc-") || !changed(key) || text(form, key) === "") continue;
    const [state, region] = key.slice(4).split("|");
    const error = await send("pmc", { state, region: region || undefined, value: moneyValue(text(form, key)) });
    if (error) return fail(error, saved);
    saved = true;
  }
  if (changed("price")) {
    // Preço da rede não fica vazio; na loja, vazio é voltar a seguir a rede.
    const price = text(form, "price") === "" ? null : moneyValue(text(form, "price"));
    if (price !== null || branchId) {
      const error = await send("prices", { branchId, price, reason });
      if (error) return fail(error, saved);
      saved = true;
    }
  }
  if (changed("margin") || changed("cost")) {
    const value = (field: string) => (text(form, field) === "" ? null : moneyValue(text(form, field)));
    const error = await send("pricing", { branchId, margin: value("margin"), cost: value("cost"), reason });
    if (error) return fail(error, saved);
    saved = true;
  }
  if (saved) refresh();
  return { done: true };
}

const CATALOG_ACTIONS = new Set(["refresh", "block", "unblock", "detach"]);

/** Atualizar, bloquear, voltar a seguir ou desvincular o produto do Catálogo. */
export async function catalogControl(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "productId"));
  const action = text(form, "catalogAction");
  if (!CATALOG_ACTIONS.has(action)) return {};
  const result = await apiFetch(`/admin/products/${id}/catalog/${action}`, { method: "POST" });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}`);
  refresh();
  return { done: true };
}

export interface RefreshLinkedState extends ProductFormState {
  products?: number;
}

/** Atualizar pelo Catálogo todos os produtos vinculados (a API faz em segundo plano). */
export async function refreshLinked(): Promise<RefreshLinkedState> {
  const result = await apiFetch<{ products: number }>("/admin/catalog/refresh-linked", { method: "POST" });
  if (!result.ok) return handleFailure(result.error, "/produtos");
  return { done: true, products: result.data.products };
}

/** Origem, NCM e NBS do cadastro (aba Tributação). Campo que não está na tela não vai e não muda. */
export async function updateTaxInfo(_previous: ProductFormState, form: FormData): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "id"));
  const body: Record<string, string> = {};
  for (const field of ["taxOrigin", "ownNcm", "ownNbs"]) {
    if (form.has(field)) body[field] = text(form, field);
  }
  const result = await apiFetch(`/admin/products/${id}/tax-info`, { method: "PATCH", body });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}?aba=tributacao`);
  refresh();
  return { done: true };
}

/** "Respeita PMC" do produto, pelas telas de preço (o banco confere a permissão). */
export async function setUsesPmc(productId: string, usesPmc: boolean, back: string): Promise<ProductFormState> {
  const result = await apiFetch(`/admin/products/${encodeURIComponent(productId)}/uses-pmc`, {
    method: "POST",
    body: { usesPmc },
  });
  if (!result.ok) return handleFailure(result.error, back);
  refresh();
  return { done: true };
}
