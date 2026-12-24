import { createHash } from 'node:crypto';

/**
 * Ligação com o Catálogo externo (catalogo-produtos). O endereço vem do ambiente (CATALOG_URL); a
 * chave é a de cada filial (cadastrada em Fiscal, cifrada no banco). Sem o endereço, a ligação fica
 * desligada. A chave nunca vai para o log nem para a URL.
 */
export interface CatalogConfig {
  url: string;
  key: string;
}

export function catalogUrl(env: NodeJS.ProcessEnv = process.env): string | null {
  const url = env.CATALOG_URL?.trim().replace(/\/+$/, '');
  return url && /^https?:\/\/[^\s/]+$/.test(url) ? url : null;
}

/** Formato da chave da empresa no Catálogo. */
export const CATALOG_KEY = /^cat_[A-Za-z0-9_-]{8,200}$/;

/** Item como sai do Catálogo (só os campos usados aqui). */
export interface ExternalItem {
  id?: unknown;
  name?: unknown;
  brand?: unknown;
  manufacturer?: unknown;
  anvisa_registry?: unknown;
  med_controlled?: unknown;
  ncm?: unknown;
  cest?: unknown;
  actives?: unknown;
  barcodes?: unknown;
  images?: unknown;
  pending?: unknown;
  active?: unknown;
  tax_origin?: unknown;
  category?: unknown;
  tax_type?: unknown;
  /** PMC por estado: [{uf, pmc, factory_price, updated_at}]. */
  pmc?: unknown;
  /** Os outros campos do Catálogo (descrição, medidas, medicamento, IPI, IS...). */
  [field: string]: unknown;
}

/** Item no formato que o banco grava (app.catalog_sync_apply). */
export interface MappedItem {
  sourceKey: string;
  name: string;
  manufacturer: string | null;
  /** Marca do produto (o Catálogo guarda à parte do fabricante). */
  brand: string | null;
  /** Departamento: o Catálogo manda como "category". */
  department: string | null;
  activeIngredient: string | null;
  msRegistration: string | null;
  controlledClass: string | null;
  ncm: string | null;
  cest: string | null;
  barcodes: string[];
  pending: boolean;
  /** PMC e preço fábrica por estado (sem a data, para o hash só mudar quando o valor muda). */
  pmc: { state: string; value: number; factoryPrice: number | null }[];
  images: string[];
  /** Origem do produto para a tributação (0 a 8), como o Catálogo guarda. */
  origin: string | null;
  /** Produto ou serviço (serviço tem a tributação por município). */
  taxType: 'product' | 'service' | null;
  /** Todos os outros campos que o Catálogo manda, para a tela do produto. */
  details: Record<string, string | boolean | { code: string | null; name: string | null }> | null;
  hash: string;
}

const MAX_IMAGES = 5;

/**
 * Campos do Catálogo guardados no item além dos que já têm coluna (nome, marca, fabricante, NCM,
 * CEST, origem, registro e controle): ficam como vieram, para a tela do produto.
 */
export const DETAIL_FIELDS = [
  'sku', 'description', 'unit', 'gross_weight', 'net_weight', 'height', 'width', 'depth', 'pack_qty', 'nbs', 'cfop',
  'cst_icms', 'icms_rate', 'cst_ipi', 'ipi_rate', 'cst_pis', 'pis_rate', 'cst_cofins', 'cofins_rate', 'tax_notes',
  'cst_ibs_cbs', 'c_class_trib', 'ibs_uf_rate', 'ibs_uf_reduction', 'ibs_mun_rate', 'ibs_mun_reduction', 'cbs_rate',
  'cbs_reduction', 'cst_is', 'c_class_trib_is', 'is_rate', 'is_specific', 'med_type', 'med_stripe', 'med_form',
  'med_presentation', 'med_therapeutic_class', 'med_notes',
] as const;
const MAX_DETAIL = 500;
const text = (value: unknown): string | null => {
  if (typeof value !== 'string' && typeof value !== 'number') return null;
  const clean = String(value).trim();
  return clean === '' ? null : clean;
};
const list = (value: unknown): unknown[] => (Array.isArray(value) ? value : []);
const record = (value: unknown): Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {};

/**
 * Converte o item do Catálogo. Fica de fora a imagem padrão (o Suri mostra a dele) e o que não é
 * endereço do próprio Catálogo. Sem id ou sem nome, o item é ignorado (null).
 */
export function mapItem(item: ExternalItem, baseUrl: string): MappedItem | null {
  const id = typeof item.id === 'number' || (typeof item.id === 'string' && /^\d+$/.test(item.id)) ? String(item.id) : null;
  const name = text(item.name);
  if (!id || !name) return null;
  const actives = list(item.actives)
    .map((active) => {
      if (typeof active === 'string') return text(active);
      const entry = record(active);
      return [text(entry.name), text(entry.concentration)].filter(Boolean).join(' ') || null;
    })
    .filter((value): value is string => value !== null);
  const barcodes = list(item.barcodes)
    .map((code) => text(typeof code === 'string' ? code : record(code).code))
    .filter((code): code is string => code !== null);
  const images = list(item.images)
    .map((image) => (typeof image === 'string' ? { url: image, placeholder: false } : record(image)))
    .filter((image) => image.placeholder !== true)
    .map((image) => text(image.url))
    .filter((url): url is string => url !== null && url.startsWith(`${baseUrl}/files/`))
    .slice(0, MAX_IMAGES);
  const mapped = {
    sourceKey: `catalogo:${id}`,
    name,
    manufacturer: text(item.manufacturer),
    brand: text(item.brand),
    department: text(item.category),
    activeIngredient: actives.length ? actives.join(' + ') : null,
    msRegistration: text(item.anvisa_registry),
    controlledClass: text(item.med_controlled),
    ncm: text(item.ncm),
    cest: text(item.cest),
    barcodes: [...new Set(barcodes)],
    pending: item.pending === true,
    pmc: pmcList(item.pmc),
    images,
    origin: text(item.tax_origin),
    taxType: item.tax_type === 'service' ? ('service' as const) : item.tax_type === 'product' ? ('product' as const) : null,
    details: details(item),
  };
  return { ...mapped, hash: createHash('sha256').update(JSON.stringify(mapped)).digest('hex') };
}

const price = (value: unknown): number | null => {
  const parsed = typeof value === 'number' ? value : typeof value === 'string' && value.trim() !== '' ? Number(value) : NaN;
  return Number.isFinite(parsed) && parsed > 0 ? Math.round(parsed * 100) / 100 : null;
};

/** Lista de PMC do Catálogo: um por estado (o primeiro vale), só com PMC válido, em ordem de UF. */
function pmcList(value: unknown): MappedItem['pmc'] {
  const found = new Map<string, MappedItem['pmc'][number]>();
  for (const entry of list(value).map(record)) {
    const state = typeof entry.uf === 'string' ? entry.uf.trim().toUpperCase() : '';
    const pmc = price(entry.pmc);
    if (!/^[A-Z]{2}$/.test(state) || pmc === null || found.has(state)) continue;
    found.set(state, { state, value: pmc, factoryPrice: price(entry.factory_price) });
  }
  return [...found.values()].sort((a, b) => a.state.localeCompare(b.state));
}

function details(item: ExternalItem): MappedItem['details'] {
  const out: NonNullable<MappedItem['details']> = {};
  for (const field of DETAIL_FIELDS) {
    const value = text(item[field]);
    if (value) out[field] = value.slice(0, MAX_DETAIL);
  }
  if (typeof item.is_medicine === 'boolean') out.is_medicine = item.is_medicine;
  // Princípios ativos com o número da DCB, para a aba Medicamento (o nome junto já vai em activeIngredient).
  const dcb = list(item.actives)
    .map(record)
    .filter((active) => text(active.code) && text(active.name))
    .map((active) => `${text(active.code)} · ${text(active.name)}`);
  if (dcb.length) out.med_dcb = dcb.join('; ').slice(0, MAX_DETAIL);
  const taxClass = record(item.tax_class);
  const code = text(taxClass.code);
  const name = text(taxClass.name);
  if (code || name) out.tax_class = { code: code?.slice(0, 20) ?? null, name: name?.slice(0, 200) ?? null };
  return Object.keys(out).length ? out : null;
}

export type Fetcher = (url: string, init: RequestInit) => Promise<Response>;

const ORIGIN = 'Suri';
const MAX_IMAGE_BYTES = 5 * 1024 * 1024;

/**
 * Falha ao falar com o Catálogo. A mensagem é a que aparece na Plataforma (clara, sem a chave); o
 * detalhe técnico vai só para o log, na causa.
 */
export class CatalogUnavailable extends Error {}

/** Um item da consulta de preços da concorrência: o número no Catálogo ou os códigos de barras. */
export interface CompetitorRequest {
  key: string;
  product_id?: number;
  barcodes?: string[];
}

/** Resposta do Catálogo para um item: as vendas da concorrência como ele guarda. */
export interface CompetitorAnswer {
  key: string;
  prices: Record<string, unknown>[];
}

function refused(status: number): CatalogUnavailable {
  if (status === 401) return new CatalogUnavailable('O Catálogo recusou a chave de acesso. Confira a CATALOG_API_KEY da API.');
  if (status === 403) return new CatalogUnavailable('A empresa do Suri está suspensa ou cancelada no Catálogo.');
  return new CatalogUnavailable(`O Catálogo respondeu com erro (${status}).`);
}
const offFormat = () => new CatalogUnavailable('O Catálogo respondeu fora do formato esperado.');

export class CatalogClient {
  constructor(
    private readonly config: CatalogConfig,
    private readonly fetcher: Fetcher = fetch,
  ) {}

  get baseUrl(): string {
    return this.config.url;
  }

  private headers(extra: Record<string, string> = {}): Record<string, string> {
    return { 'X-Api-Key': this.config.key, 'X-Origem': ORIGIN, Accept: 'application/json', ...extra };
  }

  private async call(path: string, init: RequestInit, timeoutMs: number): Promise<Response> {
    try {
      return await this.fetcher(`${this.config.url}${path}`, { ...init, signal: AbortSignal.timeout(timeoutMs) });
    } catch (error) {
      throw new CatalogUnavailable('O Catálogo não respondeu.', { cause: error });
    }
  }

  /** Catálogo completo. Com a ETag da última cópia, o Catálogo responde 304 quando nada mudou. */
  async catalog(etag: string | null): Promise<{ unchanged: true } | { unchanged: false; etag: string | null; items: ExternalItem[] }> {
    const response = await this.call('/api/v1/catalog.json', { headers: this.headers(etag ? { 'If-None-Match': etag } : {}) }, 180_000);
    if (response.status === 304) return { unchanged: true };
    if (!response.ok) throw refused(response.status);
    const body = record(await response.json().catch(() => null));
    if (!Array.isArray(body.items)) throw offFormat();
    return { unchanged: false, etag: response.headers.get('etag'), items: body.items as ExternalItem[] };
  }

  /**
   * Confere a chave numa rota leve do Catálogo (conta uma consulta). Chave recusada: 'refused';
   * empresa suspensa: 'suspended'; sem resposta: lança CatalogUnavailable.
   */
  async verify(): Promise<'ok' | 'refused' | 'suspended'> {
    const response = await this.call('/api/v1/categories', { headers: this.headers() }, 10_000);
    if (response.status === 401) return 'refused';
    if (response.status === 403) return 'suspended';
    if (!response.ok) throw refused(response.status);
    return 'ok';
  }

  /**
   * Tabela de NCM: cada NCM ativo com a regra de cada estado em "states" (os valores como o Catálogo
   * guarda: cest, cfop, cst_icms, icms_rate...). Conta uma consulta.
   */
  async ncmTable(): Promise<Record<string, unknown>[]> {
    return this.table('/api/v1/ncm');
  }

  /** Tabela de NBS: cada NBS ativa com os valores dela e as alíquotas por município. Conta uma consulta. */
  async nbsTable(): Promise<Record<string, unknown>[]> {
    return this.table('/api/v1/nbs');
  }

  private async table(path: string): Promise<Record<string, unknown>[]> {
    const response = await this.call(path, { headers: this.headers() }, 180_000);
    if (!response.ok) throw refused(response.status);
    const body = record(await response.json().catch(() => null));
    if (!Array.isArray(body.items)) throw offFormat();
    return body.items.filter((item): item is Record<string, unknown> => item !== null && typeof item === 'object' && !Array.isArray(item));
  }

  /** Um item pelo número dele no Catálogo (sem cadastrar nada lá). Item que não está mais lá: null. */
  async product(externalId: string): Promise<ExternalItem | null> {
    const response = await this.call(`/api/v1/products/${encodeURIComponent(externalId)}`, { headers: this.headers() }, 15_000);
    if (response.status === 404) return null;
    if (!response.ok) throw refused(response.status);
    const body = await response.json().catch(() => null);
    if (body === null || typeof body !== 'object') throw offFormat();
    return body as ExternalItem;
  }

  /** Busca por texto (nome, marca, princípio ativo...), direto no Catálogo: até 20 itens ativos. */
  async search(query: string): Promise<ExternalItem[]> {
    const response = await this.call(`/api/v1/products?q=${encodeURIComponent(query)}&limit=20`, { headers: this.headers() }, 15_000);
    if (!response.ok) throw refused(response.status);
    const body = record(await response.json().catch(() => null));
    if (!Array.isArray(body.items)) throw offFormat();
    return body.items as ExternalItem[];
  }

  /** Um código de barras. Desconhecido lá vira cadastro pendente; código inválido ou inativo: null. */
  async barcode(code: string): Promise<ExternalItem | null> {
    const response = await this.call(`/api/v1/barcodes/${encodeURIComponent(code)}`, { headers: this.headers() }, 10_000);
    if (response.status === 404) return null;
    if (!response.ok) throw refused(response.status);
    const body = await response.json().catch(() => null);
    if (body === null || typeof body !== 'object') throw offFormat();
    return body as ExternalItem;
  }

  /**
   * Preços da concorrência de até 200 itens numa chamada (conta uma consulta). Cada item vai pelo número
   * no Catálogo ou pelos códigos de barras; código desconhecido não vira cadastro lá. Volta na ordem pedida.
   */
  async competitorPrices(items: CompetitorRequest[]): Promise<CompetitorAnswer[]> {
    const response = await this.call(
      '/api/v1/competitor-prices',
      { method: 'POST', headers: this.headers({ 'Content-Type': 'application/json' }), body: JSON.stringify({ items }) },
      15_000,
    );
    if (!response.ok) throw refused(response.status);
    const body = record(await response.json().catch(() => null));
    if (!Array.isArray(body.items)) throw offFormat();
    return body.items.map((raw) => {
      const item = record(raw);
      return { key: text(item.key) ?? '', prices: Array.isArray(item.prices) ? item.prices.map(record) : [] };
    });
  }

  /** Arquivo de imagem, só do próprio Catálogo e de até 5 MB. */
  async image(url: string): Promise<Buffer> {
    if (!url.startsWith(`${this.config.url}/files/`)) throw new CatalogUnavailable('Imagem fora do endereço do Catálogo.');
    const response = await this.call(url.slice(this.config.url.length), { headers: { 'X-Origem': ORIGIN } }, 30_000);
    if (!response.ok) throw refused(response.status);
    const declared = Number(response.headers.get('content-length'));
    if (Number.isFinite(declared) && declared > MAX_IMAGE_BYTES) throw new CatalogUnavailable('Imagem do Catálogo acima de 5 MB.');
    const buffer = Buffer.from(await response.arrayBuffer());
    if (buffer.length > MAX_IMAGE_BYTES) throw new CatalogUnavailable('Imagem do Catálogo acima de 5 MB.');
    return buffer;
  }
}
