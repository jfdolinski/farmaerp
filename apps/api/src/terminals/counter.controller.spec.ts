import { AppError } from '../observability/app-error.js';
import { counterCodeHash, counterData } from './counter.controller.js';

const ID = '01a2d760-21be-7189-a311-d4cf06d4c809';
const base = { sentAt: '2027-01-02T18:00:00.123456Z', appVersion: '0.2.0', events: [], slots: [] };
const code = (fn: () => unknown) => {
  try {
    fn();
  } catch (error) {
    return error instanceof AppError ? error.code : error;
  }
  return null;
};

describe('dados do Suri Contador', () => {
  it('passa só os campos conhecidos', () => {
    const data = counterData({
      ...base, station: 'desk', counting: true, battery: 80, charging: false, temperature: 36.4, image: 'AAAA',
      events: [{ id: ID, kind: 'walked_out', at: '2027-01-02T17:59:00Z', waited: 30, staff: 'free', face: 'x' }],
      slots: [{ station: 'desk', at: '2027-01-02T17:50:00Z', seconds: 600, battery: 79 }],
    });
    expect(JSON.stringify(data)).not.toMatch(/image|face/);
    expect(data).toMatchObject({ counting: true, waiting: null, temperature: 36.4, events: [{ waited: 30, staff: 'free' }], slots: [{ temperature: null }] });
  });

  it('recusa o que está fora do formato', () => {
    const event = { id: ID, kind: 'attended', at: '2027-01-02T17:59:00Z', waited: 3 };
    const slot = { station: 'desk', at: '2027-01-02T17:50:00Z', seconds: 60 };
    for (const wrong of [
      { sentAt: 'ontem' }, { appVersion: 'x' }, { station: 'pose' }, { battery: 101 }, { battery: 1.5 }, { charging: 'sim' }, { temperature: '36' },
      { events: undefined }, { events: [{ ...event, id: 'x' }] }, { events: [{ ...event, waited: undefined }] }, { events: [{ ...event, staff: 'free' }] },
      { events: [{ ...event, kind: 'sumiu' }] }, { events: Array.from({ length: 201 }, () => event) },
      { slots: [{ ...slot, seconds: 601 }] }, { slots: [{ ...slot, seconds: undefined }] }, { slots: [{ ...slot, station: null }] }, { slots: [null] },
    ]) {
      expect([wrong, code(() => counterData({ ...base, ...wrong }))]).toEqual([wrong, 'FA476']);
    }
  });

  it('o código aceita minúsculas, espaço e hífen; fora do tamanho ou do alfabeto não vale', () => {
    expect(counterCodeHash(' k7m2-xq9p ')).toBe(counterCodeHash('K7M2XQ9P'));
    for (const wrong of ['K7M2XQ9', 'K7M2XQ90', '', undefined, 12345678]) expect(code(() => counterCodeHash(wrong))).toBe('FA474');
  });
});
