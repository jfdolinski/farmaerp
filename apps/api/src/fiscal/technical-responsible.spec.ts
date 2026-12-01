import { technicalResponsible } from './central-nfe.service.js';
import { seal } from './secret-box.js';
import { csrtContext } from './technical-responsible.controller.js';

const base = { cnpj: '11222333000181', contact: 'Equipe', email: 'a@b.com.br', phone: '4133334444' };
const CSRT = 'CSRTDETESTE0123456789';

describe('responsável técnico na NF-e da central', () => {
  it('sem cadastro não vai; sem CSRT na UF, só a identificação', () => {
    expect(technicalResponsible(null)).toBeNull();
    expect(technicalResponsible(base)).toEqual(base);
  });

  it('abre o CSRT só com o contexto da UF dele', () => {
    const encrypted = seal(Buffer.from(CSRT), csrtContext('pr')).toString('base64');
    expect(technicalResponsible({ ...base, csrt_state: 'PR', csrt_id: 3, encrypted_csrt: encrypted }))
      .toEqual({ ...base, csrtId: 3, csrt: CSRT });
    // Copiado para outra UF, não abre.
    expect(() => technicalResponsible({ ...base, csrt_state: 'SP', csrt_id: 3, encrypted_csrt: encrypted })).toThrow();
  });

});
