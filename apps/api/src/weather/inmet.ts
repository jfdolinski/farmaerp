/**
 * Leitura da API do INMET (apitempo.inmet.gov.br): lista de estações automáticas e os dados diários de
 * uma estação. Funções puras de montar endereço e ler resposta; quem chama a rede é o WeatherService.
 *
 * O token (pedido ao INMET por e-mail) vai no caminho do endereço: o endereço nunca é escrito no log
 * nem em mensagem de erro.
 */

export interface InmetStation {
  code: string;
  name: string;
  state: string | null;
  latitude: string;
  longitude: string;
  operating: boolean;
}

export interface InmetDay {
  day: string;
  rain_mm: string | null;
  temp_min: string | null;
  temp_avg: string | null;
  temp_max: string | null;
}

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const NUMBER = /^-?\d{1,4}(\.\d+)?$/;

/** Texto de um campo, sem espaços; vazio vira null. */
function text(value: unknown): string | null {
  if (typeof value === 'number' && Number.isFinite(value)) return String(value);
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  return trimmed === '' ? null : trimmed;
}

/** Número do INMET como texto ("12.4"; às vezes com vírgula). Ilegível vira null. */
function measure(value: unknown): string | null {
  const raw = text(value)?.replace(',', '.');
  return raw && NUMBER.test(raw) ? raw : null;
}

/** Endereço da lista de estações automáticas (não pede token). */
export function stationsUrl(base: string): string {
  return `${base.replace(/\/+$/, '')}/estacoes/T`;
}

/** Endereço dos dados diários de uma estação no intervalo (datas AAAA-MM-DD). */
export function dailyUrl(base: string, station: string, from: string, to: string, token: string | null): string {
  if (!/^[A-Z0-9]{3,10}$/.test(station) || !DAY.test(from) || !DAY.test(to)) throw new Error('Pedido de clima inválido.');
  const root = base.replace(/\/+$/, '');
  return token
    ? `${root}/token/estacao/diaria/${from}/${to}/${station}/${encodeURIComponent(token)}`
    : `${root}/estacao/diaria/${from}/${to}/${station}`;
}

/** Lista de estações: linha sem código, nome ou coordenada é pulada. */
export function parseStations(body: unknown): InmetStation[] {
  if (!Array.isArray(body)) throw new Error('Lista de estações do INMET em formato inesperado.');
  const stations: InmetStation[] = [];
  for (const row of body) {
    if (!row || typeof row !== 'object') continue;
    const r = row as Record<string, unknown>;
    const code = text(r.CD_ESTACAO)?.toUpperCase();
    const name = text(r.DC_NOME);
    const latitude = measure(r.VL_LATITUDE);
    const longitude = measure(r.VL_LONGITUDE);
    if (!code || !name || !latitude || !longitude) continue;
    const state = text(r.SG_ESTADO)?.toUpperCase() ?? null;
    const status = text(r.CD_SITUACAO)?.toLowerCase() ?? '';
    stations.push({
      code, name, latitude, longitude,
      state: state && /^[A-Z]{2}$/.test(state) ? state : null,
      // "Operante" ou "Pane"; estação com data de fim de operação está desativada.
      operating: status.startsWith('operante') && text(r.DT_FIM_OPERACAO) === null,
    });
  }
  return stations;
}

/** Dados diários: um item por dia com alguma medida. Resposta vazia (estação sem dado) é lista vazia. */
export function parseDays(body: unknown): InmetDay[] {
  if (body === null || body === undefined || body === '') return [];
  if (!Array.isArray(body)) throw new Error('Dados diários do INMET em formato inesperado.');
  const days: InmetDay[] = [];
  for (const row of body) {
    if (!row || typeof row !== 'object') continue;
    const r = row as Record<string, unknown>;
    const day = text(r.DT_MEDICAO)?.slice(0, 10);
    if (!day || !DAY.test(day)) continue;
    const item: InmetDay = { day, rain_mm: measure(r.CHUVA), temp_min: measure(r.TEMP_MIN), temp_avg: measure(r.TEMP_MED), temp_max: measure(r.TEMP_MAX) };
    if (item.rain_mm === null && item.temp_min === null && item.temp_avg === null && item.temp_max === null) continue;
    days.push(item);
  }
  return days;
}
