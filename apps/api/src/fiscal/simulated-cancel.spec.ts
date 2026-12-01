import { isSimulated, simulatedCancel, type EventContext } from './nfce-actions.service.js';

const context = (overrides: Partial<EventContext> = {}): EventContext => ({
  access_key: '4'.repeat(44), environment: 2, protocol: '999000000000001', cnpj: '11222333000181', model: '65', series: 999,
  company_id: 'c', encrypted_pfx: null, encrypted_password: null, ...overrides,
} as EventContext);

describe('cancelamento da nota simulada', () => {
  const saved = process.env.APP_ENV;
  afterAll(() => {
    process.env.APP_ENV = saved;
  });

  it('só a NFC-e da série 999 é simulada', () => {
    expect(isSimulated(context())).toBe(true);
    expect(isSimulated(context({ series: 1 }))).toBe(false);
    expect(isSimulated(context({ model: '55' }))).toBe(false);
    expect(isSimulated(context({ series: '999' as unknown as number }))).toBe(true);
  });

  it('registra o evento com protocolo fictício, sem Sefaz; na produção, FA708', () => {
    process.env.APP_ENV = 'homologation';
    const at = new Date('2026-12-01T12:00:00Z');
    const result = simulatedCancel(context(), at);
    expect(result.protocol).toMatch(/^999\d{12}$/);
    expect(result.status).toBe('135');
    expect(result.registeredAt).toBe(at.toISOString());
    expect(result.xml).toContain(`<chNFe>${'4'.repeat(44)}</chNFe>`);
    expect(result.xml.length).toBeGreaterThanOrEqual(100);
    process.env.APP_ENV = 'production';
    expect(() => simulatedCancel(context(), at)).toThrow(expect.objectContaining({ code: 'FA708' }));
  });
});
