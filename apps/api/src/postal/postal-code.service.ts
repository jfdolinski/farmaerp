import { Inject, Injectable } from '@nestjs/common';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';

/** Endereço de um CEP (dado público dos Correios). */
export interface PostalAddress {
  postal_code: string;
  street: string | null;
  district: string | null;
  city: string;
  city_code: string | null;
  state: string;
}

type Fetcher = (url: string, init: RequestInit) => Promise<Response>;
const WORKER = { worker: 'postal' };
const TIMEOUT_MS = 5_000;
// O ViaCEP pede identificação: nome genérico do sistema, sem dado de ninguém.
const HEADERS = { 'User-Agent': 'FarmaERP/1.0', Accept: 'application/json' };
const UF = /^[A-Z]{2}$/;

const text = (value: unknown): string | null => {
  if (typeof value !== 'string') return null;
  const clean = value.trim();
  return clean === '' ? null : clean;
};

/** Resposta do ViaCEP no formato da base (ou null, se não for um endereço). */
function fromViaCep(raw: unknown): PostalAddress | null {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const item = raw as Record<string, unknown>;
  const postal = text(item.cep)?.replace(/\D/g, '') ?? '';
  const city = text(item.localidade);
  const state = text(item.uf)?.toUpperCase() ?? '';
  const code = text(item.ibge);
  if (!/^\d{8}$/.test(postal) || !city || city.length > 100 || !UF.test(state)) return null;
  const street = text(item.logradouro);
  const district = text(item.bairro);
  return {
    postal_code: postal,
    street: street && street.length <= 150 ? street : null,
    district: district && district.length <= 100 ? district : null,
    city,
    city_code: code && /^\d{7}$/.test(code) ? code : null,
    state,
  };
}

/**
 * CEP e rua para todos os formulários de endereço (retaguarda e PDV). Primeiro a base da rede; o que
 * ela não tem vem do ViaCEP e fica guardado. Só o CEP, ou a rua com a cidade, sai do sistema.
 * VIACEP_URL=off desliga a consulta externa (fica só a base).
 */
@Injectable()
export class PostalCodeService {
  private base: string | null = PostalCodeService.baseUrl();
  private fetcher: Fetcher = fetch;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
  ) {}

  static baseUrl(env: NodeJS.ProcessEnv = process.env): string | null {
    const value = env.VIACEP_URL?.trim();
    if (value === 'off') return null;
    return (value || 'https://viacep.com.br/ws').replace(/\/+$/, '');
  }

  /** Para os testes: outro endereço (ou nenhum) e outro cliente HTTP. */
  useViaCep(base: string | null, fetcher: Fetcher = fetch): void {
    this.base = base;
    this.fetcher = fetcher;
  }

  private async call(path: string): Promise<unknown> {
    if (!this.base) return undefined;
    try {
      const response = await this.fetcher(`${this.base}/${path}/json/`, {
        headers: HEADERS,
        redirect: 'error',
        signal: AbortSignal.timeout(TIMEOUT_MS),
      });
      if (response.status === 400 || response.status === 404) return null;
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      return await response.json();
    } catch (error) {
      // Só o tipo da falha: o CEP e a rua não vão para o log.
      this.logger.pino.warn({ context: 'PostalCodeService', err: { name: (error as Error).name } }, 'Consulta ao ViaCEP falhou');
      throw new AppError('FA681', { cause: error });
    }
  }

  private save(addresses: PostalAddress[]): Promise<void> {
    return this.database.withContext(async (db) => {
      for (const address of addresses) await db.query('SELECT app.postal_code_save($1::jsonb)', [JSON.stringify(address)]);
    }, WORKER);
  }

  /** Endereço do CEP: da base, ou do ViaCEP (e guarda). FA680 quando não existe. */
  async find(postalCode: string): Promise<PostalAddress> {
    const cep = postalCode.replace(/\D/g, '');
    if (!/^\d{8}$/.test(cep)) throw new AppError('FA680');
    const known = await this.database.withContext(async (db) =>
      (await db.query<{ p: PostalAddress | null }>('SELECT app.postal_code_find($1) AS p', [cep])).rows[0].p,
    );
    if (known) return known;
    const raw = await this.call(cep);
    if (raw === undefined) throw new AppError('FA680');
    const address = raw && (raw as Record<string, unknown>).erro === undefined ? fromViaCep(raw) : null;
    if (!address) throw new AppError('FA680');
    await this.save([address]);
    return address;
  }

  /**
   * Ruas da cidade pelo nome. Se a base não tem nenhuma, pergunta ao ViaCEP (com a UF e o nome da
   * cidade), guarda e procura de novo.
   */
  async search(input: { state: string; city: string; cityCode: string; query: string }): Promise<PostalAddress[]> {
    const query = input.query.trim();
    if (query.length < 3) return [];
    const local = () =>
      this.database.withContext(async (db) =>
        (await db.query<{ r: PostalAddress[] }>('SELECT app.postal_code_search($1, $2, 20) AS r', [input.cityCode, query])).rows[0].r,
      );
    const found = await local();
    if (found.length > 0 || !this.base) return found;
    const raw = await this.call(`${encodeURIComponent(input.state)}/${encodeURIComponent(input.city)}/${encodeURIComponent(query)}`);
    const list = Array.isArray(raw) ? raw.slice(0, 50).map(fromViaCep).filter((x): x is PostalAddress => x !== null) : [];
    if (list.length === 0) return [];
    await this.save(list);
    return local();
  }
}

/** Confere os parâmetros da busca de rua (UF, cidade, código IBGE e o nome). */
export function searchParams(q: Record<string, unknown>): { state: string; city: string; cityCode: string; query: string } {
  const state = typeof q.state === 'string' ? q.state.toUpperCase() : '';
  const city = typeof q.city === 'string' ? q.city.trim() : '';
  const cityCode = typeof q.cityCode === 'string' ? q.cityCode : '';
  const query = typeof q.q === 'string' ? q.q : '';
  if (!UF.test(state) || city.length < 2 || city.length > 100 || !/^\d{7}$/.test(cityCode) || query.length > 100 || /[/\\?#]/.test(query + city)) {
    throw new AppError('FA005');
  }
  return { state, city, cityCode, query };
}
