import { afterEach, describe, expect, it } from 'vitest';
import { dfeEndpoints, dfeEnvironment, sefazEndpoints, sefazEnvironment } from './sefaz-config.js';

describe('ambiente da Sefaz no download das notas', () => {
  const original = process.env.APP_ENV;
  afterEach(() => {
    process.env.APP_ENV = original;
  });

  it('fora da produção busca na homologação, a não ser com DFE_REAL_INVOICES=on', () => {
    process.env.APP_ENV = 'homologation';
    expect(dfeEnvironment({})).toBe(2);
    expect(dfeEnvironment({ DFE_REAL_INVOICES: 'sim' })).toBe(2);
    expect(dfeEndpoints({}).distribution).toContain('hom1.nfe.fazenda.gov.br');

    const real = { DFE_REAL_INVOICES: 'on' };
    expect(dfeEnvironment(real)).toBe(1);
    expect(dfeEndpoints(real)).toMatchObject({
      distribution: 'https://www1.nfe.fazenda.gov.br/NFeDistribuicaoDFe/NFeDistribuicaoDFe.asmx',
      event: 'https://www.nfe.fazenda.gov.br/NFeRecepcaoEvento4/NFeRecepcaoEvento4.asmx',
      // A NFS-e e a emissão continuam no ambiente de teste.
      nfse: 'https://adn.producaorestrita.nfse.gov.br/contribuintes',
    });
    expect(sefazEnvironment()).toBe(2);
    expect(sefazEndpoints(real).distribution).toContain('hom1.nfe.fazenda.gov.br');
  });

  it('a produção ignora a variável e os endereços de teste', () => {
    process.env.APP_ENV = 'production';
    const env = { DFE_REAL_INVOICES: 'off', SEFAZ_DIST_URL: 'https://localhost/dist', SEFAZ_TEST_CA: 'x' };
    expect(dfeEnvironment(env)).toBe(1);
    expect(dfeEndpoints(env)).toEqual(sefazEndpoints(env));
    expect(dfeEndpoints(env).distribution).toContain('www1.nfe.fazenda.gov.br');
    expect(dfeEndpoints(env).ca).toBeUndefined();
  });
});
