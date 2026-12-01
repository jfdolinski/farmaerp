"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, ApiError } from "@/lib/api";

export interface ProductFormState {
  error?: ApiError;
  done?: boolean;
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
  usesPmc: checked(form, "usesPmc"),
  onlineSaleBlocked: checked(form, "onlineSaleBlocked"),
  fractionQuantity: fraction(form, "fractionQuantity"),
  unit: optional(form, "unit"),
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

export async function setPrice(
  _previous: ProductFormState,
  form: FormData,
): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "productId"));
  const removing = text(form, "intent") === "remove";
  const result = await apiFetch(`/admin/products/${id}/prices`, {
    method: "POST",
    body: {
      branchId: optional(form, "branchId"),
      price: removing ? null : moneyValue(text(form, "price")),
      reason: optional(form, "reason"),
    },
  });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}`);
  refresh();
  return { done: true };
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
          body: { name: text(form, "name") },
        });
  if (!result.ok) return handleFailure(result.error, "/produtos/estrutura");
  refresh();
  return { done: true };
}

/** Margem (sobre o preço) e custo de referência da rede ou da filial; um dos dois pode ficar vazio. */
export async function setPricing(_previous: ProductFormState, form: FormData): Promise<ProductFormState> {
  const id = encodeURIComponent(text(form, "productId"));
  const value = (field: string) => (text(form, field) === "" ? null : moneyValue(text(form, field)));
  const result = await apiFetch(`/admin/products/${id}/pricing`, {
    method: "POST",
    body: { branchId: optional(form, "branchId"), margin: value("margin"), cost: value("cost"), reason: optional(form, "reason") },
  });
  if (!result.ok) return handleFailure(result.error, `/produtos/${id}`);
  refresh();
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
