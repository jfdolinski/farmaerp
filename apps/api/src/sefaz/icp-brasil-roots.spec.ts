import { X509Certificate } from 'node:crypto';
import { ICP_BRASIL_ROOTS } from './icp-brasil-roots.js';

describe('raízes da ICP-Brasil', () => {
  it('são as quatro raízes oficiais, com a impressão digital conferida no ITI', () => {
    const roots = ICP_BRASIL_ROOTS.map((pem) => new X509Certificate(pem));
    expect(roots.map((root) => /CN=(.*)/.exec(root.subject)?.[1])).toEqual([
      'Autoridade Certificadora Raiz Brasileira v5',
      'Autoridade Certificadora Raiz Brasileira v10',
      'Autoridade Certificadora Raiz Brasileira v11',
      'Autoridade Certificadora Raiz Brasileira v12',
    ]);
    expect(roots[1].fingerprint256).toBe('6E:0B:FF:06:9A:26:99:4C:15:DE:2C:48:88:CC:54:AF:84:88:2E:54:95:B7:FB:F6:6B:E9:CC:FF:EC:74:89:F6');
    for (const root of roots) expect(root.ca).toBe(true);
  });
});
