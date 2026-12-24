import { describe, expect, it } from 'vitest';
import { archiveUrl, parseArchiveCsv, stationOfEntry } from './inmet-archive.js';

const HEADER = [
  'REGIAO:;S', 'UF:;PR', 'ESTACAO:;CURITIBA', 'CODIGO (WMO):;A807', 'LATITUDE:;-25,4486111', 'LONGITUDE:;-49,23055554', 'ALTITUDE:;922,91', 'DATA DE FUNDACAO:;28/01/03',
  'Data;Hora UTC;PRECIPITAÇÃO TOTAL, HORÁRIO (mm);PRESSAO ATMOSFERICA AO NIVEL DA ESTACAO, HORARIA (mB);TEMPERATURA DO AR - BULBO SECO, HORARIA (°C);TEMPERATURA DO PONTO DE ORVALHO (°C);TEMPERATURA MÁXIMA NA HORA ANT. (AUT) (°C);TEMPERATURA MÍNIMA NA HORA ANT. (AUT) (°C);',
];
/** Uma linha horária: chuva, temperatura da hora, máxima e mínima da hora anterior. */
const row = (date: string, hour: number, rain: string, dry: string, max: string, min: string) =>
  `${date};${String(hour).padStart(2, '0')}00 UTC;${rain};910,7;${dry};18,8;${max};${min};`;
const csv = (rows: string[]) => Buffer.from([...HEADER, ...rows, ''].join('\r\n'), 'latin1');

describe('pacote anual do INMET', () => {
  it('monta o endereço e acha a estação pelo nome do arquivo', () => {
    expect(archiveUrl('https://portal.inmet.gov.br/', 2026)).toBe('https://portal.inmet.gov.br/uploads/dadoshistoricos/2026.zip');
    expect(() => archiveUrl('https://x', 1990)).toThrow();
    expect(stationOfEntry('INMET_S_PR_A807_CURITIBA_01-01-2026_A_30-11-2026.CSV')).toBe('A807');
    expect(stationOfEntry('2019/INMET_CO_DF_A001_BRASILIA_01-01-2019_A_31-12-2019.CSV')).toBe('A001');
    expect(stationOfEntry('INMET_S_PR_B806_COLOMBO_01-01-2026_A_30-11-2026.csv')).toBe('B806');
    expect(stationOfEntry('leia-me.txt')).toBeNull();
  });

  it('resume as horas em um dia do Brasil (UTC menos 3 horas)', () => {
    const rows: string[] = [];
    // O dia 10/03 do Brasil vai das 03h UTC do dia 10 às 02h UTC do dia 11.
    for (let hour = 3; hour <= 23; hour += 1) rows.push(row('2026/03/10', hour, hour === 20 ? '12,4' : '0', '20', hour === 18 ? '28,6' : '21', hour === 9 ? '14,2' : '19'));
    for (let hour = 0; hour <= 2; hour += 1) rows.push(row('2026/03/11', hour, ',7', '18', '19', '17,5'));
    expect(parseArchiveCsv(csv(rows))).toEqual([{ day: '2026-03-10', rain_mm: '14.5', temp_min: '14.2', temp_avg: '19.8', temp_max: '28.6' }]);
  });

  it('pula o dia com poucas horas e a medida ausente (-9999 ou vazia)', () => {
    const rows: string[] = [];
    // 10/03: 24 horas, mas a temperatura só veio em 10 delas; a chuva veio em todas.
    for (let hour = 3; hour <= 26; hour += 1) {
      const date = hour <= 23 ? '2026/03/10' : '2026/03/11';
      rows.push(row(date, hour % 24, '1', hour < 13 ? '20' : '-9999', hour < 13 ? '21' : '', hour < 13 ? '19' : ''));
    }
    // 11/03: só 5 horas com qualquer medida.
    for (let hour = 3; hour <= 7; hour += 1) rows.push(row('2026/03/11', hour, '2', '20', '21', '19'));
    expect(parseArchiveCsv(csv(rows))).toEqual([{ day: '2026-03-10', rain_mm: '24.0', temp_min: null, temp_avg: null, temp_max: null }]);
  });

  it('aceita o formato antigo de data e hora e recusa arquivo sem cabeçalho', () => {
    const rows: string[] = [];
    for (let hour = 3; hour <= 23; hour += 1) rows.push(`2019-05-02;${String(hour).padStart(2, '0')}:00;0;910;15,5;10;16;15;`);
    expect(parseArchiveCsv(csv(rows))).toEqual([{ day: '2019-05-02', rain_mm: '0.0', temp_min: '15.0', temp_avg: '15.5', temp_max: '16.0' }]);
    expect(() => parseArchiveCsv(Buffer.from('qualquer coisa'))).toThrow();
  });
});
