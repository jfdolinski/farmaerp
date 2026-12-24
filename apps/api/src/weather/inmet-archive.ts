/**
 * Pacotes anuais de dados históricos do INMET (portal.inmet.gov.br/dadoshistoricos): um ZIP por ano
 * com um CSV por estação automática, uma linha por hora (UTC). Aqui ficam as funções puras: endereço,
 * código da estação pelo nome do arquivo e o resumo das horas em um valor por dia.
 */
import yauzl from 'yauzl';
import type { InmetDay } from './inmet.js';

/** Horas com medida para o dia valer: com menos, a soma da chuva e a máxima ficariam pela metade. */
const MIN_HOURS = 18;
/** Fuso do Brasil (Brasília) em relação ao UTC do arquivo. */
const OFFSET_HOURS = -3;
/** Um CSV de estação tem menos de 1 MB por ano; acima disso não é lido. */
const MAX_ENTRY_BYTES = 8 * 1024 * 1024;

export function archiveUrl(base: string, year: number): string {
  if (!Number.isInteger(year) || year < 2000 || year > 2100) throw new Error('Ano do pacote do clima inválido.');
  return `${base.replace(/\/+$/, '')}/uploads/dadoshistoricos/${year}.zip`;
}

/** "INMET_S_PR_A807_CURITIBA_01-01-2026_A_30-11-2026.CSV" (com ou sem pasta) → "A807". */
export function stationOfEntry(name: string): string | null {
  const file = name.split(/[\\/]/).pop() ?? '';
  const match = /^INMET_[A-Z]{1,2}_[A-Z]{2}_([A-Z0-9]{3,10})_.*\.csv$/i.exec(file);
  return match ? match[1].toUpperCase() : null;
}

const plain = (text: string) => text.normalize('NFD').replace(/[\u0300-\u036f]/g, '').toUpperCase();

/** Número do arquivo ("12,4", ",7", "-9999" para sem medida). */
function number(raw: string | undefined): number | null {
  const text = (raw ?? '').trim().replace(',', '.');
  if (text === '' || !/^-?\d*(\.\d+)?$/.test(text) || text === '-' || text === '.') return null;
  const value = Number(text);
  return Number.isFinite(value) && value > -9000 ? value : null;
}

/** Dia e hora do Brasil de uma linha: data "2026/01/01" ou "2026-01-01", hora "0100 UTC" ou "01:00". */
function localDay(date: string, hour: string): string | null {
  const d = /^(\d{4})[/-](\d{2})[/-](\d{2})$/.exec(date.trim());
  const h = /^(\d{2}):?(\d{2})/.exec(hour.trim());
  if (!d || !h) return null;
  const at = Date.UTC(Number(d[1]), Number(d[2]) - 1, Number(d[3]), Number(h[1]) + OFFSET_HOURS);
  return Number.isNaN(at) ? null : new Date(at).toISOString().slice(0, 10);
}

interface Sum {
  rain: number;
  rainHours: number;
  temp: number;
  tempHours: number;
  min: number;
  max: number;
}

const fixed = (value: number) => (Math.round(value * 10) / 10).toFixed(1);

/** Resume o CSV horário de uma estação em um valor por dia do Brasil. Dia com poucas horas é pulado. */
export function parseArchiveCsv(content: Buffer): InmetDay[] {
  const lines = content.toString('latin1').split(/\r?\n/);
  const head = lines.findIndex((line) => /^data\s*(\(.*\))?;hora/i.test(plain(line)));
  if (head < 0) throw new Error('Arquivo de estação do INMET em formato inesperado.');
  const columns = lines[head].split(';').map(plain);
  const find = (...needles: string[]) => columns.findIndex((c) => needles.every((n) => c.includes(n)));
  const rainAt = find('PRECIPITACAO');
  const dryAt = find('TEMPERATURA', 'BULBO SECO');
  const maxAt = find('TEMPERATURA MAXIMA');
  const minAt = find('TEMPERATURA MINIMA');
  if (rainAt < 0 || dryAt < 0) throw new Error('Arquivo de estação do INMET sem chuva ou temperatura.');

  const days = new Map<string, Sum>();
  for (const line of lines.slice(head + 1)) {
    if (line.trim() === '') continue;
    const cells = line.split(';');
    const day = localDay(cells[0] ?? '', cells[1] ?? '');
    if (!day) continue;
    let sum = days.get(day);
    if (!sum) days.set(day, (sum = { rain: 0, rainHours: 0, temp: 0, tempHours: 0, min: Infinity, max: -Infinity }));
    const rain = number(cells[rainAt]);
    if (rain !== null && rain >= 0) {
      sum.rain += rain;
      sum.rainHours += 1;
    }
    const dry = number(cells[dryAt]);
    if (dry !== null) {
      sum.temp += dry;
      sum.tempHours += 1;
      // A máxima e a mínima da hora anterior são mais fiéis; na falta, vale a medida da hora.
      sum.max = Math.max(sum.max, (maxAt >= 0 ? number(cells[maxAt]) : null) ?? dry);
      sum.min = Math.min(sum.min, (minAt >= 0 ? number(cells[minAt]) : null) ?? dry);
    }
  }

  const result: InmetDay[] = [];
  for (const [day, sum] of [...days.entries()].sort(([a], [b]) => a.localeCompare(b))) {
    const withRain = sum.rainHours >= MIN_HOURS;
    const withTemp = sum.tempHours >= MIN_HOURS;
    if (!withRain && !withTemp) continue;
    result.push({
      day,
      rain_mm: withRain ? fixed(sum.rain) : null,
      temp_min: withTemp ? fixed(sum.min) : null,
      temp_avg: withTemp ? fixed(sum.temp / sum.tempHours) : null,
      temp_max: withTemp ? fixed(sum.max) : null,
    });
  }
  return result;
}

/**
 * Percorre o ZIP do ano e entrega o CSV de cada estação pedida. Devolve os códigos encontrados.
 * As outras centenas de estações do pacote não são abertas.
 */
export function readArchive(path: string, wanted: Set<string>, onStation: (code: string, content: Buffer) => Promise<void>): Promise<string[]> {
  return new Promise((resolve, reject) => {
    yauzl.open(path, { lazyEntries: true, autoClose: true }, (openError, zip) => {
      if (openError || !zip) {
        reject(new Error('Pacote anual do INMET ilegível.'));
        return;
      }
      const found: string[] = [];
      zip.on('error', () => reject(new Error('Pacote anual do INMET ilegível.')));
      zip.on('end', () => resolve(found));
      zip.on('entry', (entry: yauzl.Entry) => {
        const code = stationOfEntry(entry.fileName);
        if (!code || !wanted.has(code) || found.includes(code) || entry.uncompressedSize > MAX_ENTRY_BYTES) {
          zip.readEntry();
          return;
        }
        zip.openReadStream(entry, (streamError, stream) => {
          if (streamError || !stream) {
            zip.readEntry();
            return;
          }
          const chunks: Buffer[] = [];
          stream.on('data', (chunk: Buffer) => chunks.push(chunk));
          stream.on('error', () => reject(new Error('Pacote anual do INMET ilegível.')));
          stream.on('end', () => {
            found.push(code);
            onStation(code, Buffer.concat(chunks)).then(() => zip.readEntry(), reject);
          });
        });
      });
      zip.readEntry();
    });
  });
}
