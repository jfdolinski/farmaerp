import { describe, expect, it } from 'vitest';
import { dailyUrl, parseDays, parseStations, stationsUrl } from './inmet.js';

describe('leitura do INMET', () => {
  it('monta os endereços, com e sem token', () => {
    expect(stationsUrl('https://apitempo.inmet.gov.br/')).toBe('https://apitempo.inmet.gov.br/estacoes/T');
    expect(dailyUrl('https://x', 'A807', '2026-12-01', '2026-12-23', null)).toBe('https://x/estacao/diaria/2026-12-01/2026-12-23/A807');
    expect(dailyUrl('https://x/', 'A807', '2026-12-01', '2026-12-23', 'a/b c')).toBe('https://x/token/estacao/diaria/2026-12-01/2026-12-23/A807/a%2Fb%20c');
    expect(() => dailyUrl('https://x', '../x', '2026-12-01', '2026-12-23', null)).toThrow();
    expect(() => dailyUrl('https://x', 'A807', '01/12/2026', '2026-12-23', null)).toThrow();
  });

  it('lê a lista de estações e pula a linha incompleta', () => {
    const stations = parseStations([
      { CD_ESTACAO: 'a807', DC_NOME: ' CURITIBA ', SG_ESTADO: 'PR', CD_SITUACAO: 'Operante', VL_LATITUDE: '-25.44861111', VL_LONGITUDE: '-49.23055555', DT_FIM_OPERACAO: null },
      { CD_ESTACAO: 'A422', DC_NOME: 'ABROLHOS', SG_ESTADO: 'BA', CD_SITUACAO: 'Pane', VL_LATITUDE: '-17.96', VL_LONGITUDE: '-38.70' },
      { CD_ESTACAO: 'A999', DC_NOME: 'DESATIVADA', SG_ESTADO: 'SP', CD_SITUACAO: 'Operante', VL_LATITUDE: -23.5, VL_LONGITUDE: -46.6, DT_FIM_OPERACAO: '2020-01-01T00:00:00.000-03:00' },
      { CD_ESTACAO: 'A000', DC_NOME: 'SEM COORDENADA', VL_LATITUDE: null, VL_LONGITUDE: '-46.6' },
      'lixo',
    ]);
    expect(stations).toEqual([
      { code: 'A807', name: 'CURITIBA', state: 'PR', latitude: '-25.44861111', longitude: '-49.23055555', operating: true },
      { code: 'A422', name: 'ABROLHOS', state: 'BA', latitude: '-17.96', longitude: '-38.70', operating: false },
      { code: 'A999', name: 'DESATIVADA', state: 'SP', latitude: '-23.5', longitude: '-46.6', operating: false },
    ]);
    expect(() => parseStations({ erro: 'x' })).toThrow();
  });

  it('lê os dias e pula o dia sem medida', () => {
    expect(parseDays([
      { DT_MEDICAO: '2026-12-20', CHUVA: '12.4', TEMP_MIN: '17.1', TEMP_MED: '21,3', TEMP_MAX: '28' },
      { DT_MEDICAO: '2026-12-21', CHUVA: null, TEMP_MIN: null, TEMP_MED: null, TEMP_MAX: null },
      { DT_MEDICAO: '2026-12-22', CHUVA: '0', TEMP_MIN: 'null', TEMP_MED: '', TEMP_MAX: '-' },
      { DT_MEDICAO: 'ontem', CHUVA: '1' },
    ])).toEqual([
      { day: '2026-12-20', rain_mm: '12.4', temp_min: '17.1', temp_avg: '21.3', temp_max: '28' },
      { day: '2026-12-22', rain_mm: '0', temp_min: null, temp_avg: null, temp_max: null },
    ]);
    expect(parseDays(null)).toEqual([]);
    expect(parseDays('')).toEqual([]);
    expect(() => parseDays({ message: 'x' })).toThrow();
  });
});
