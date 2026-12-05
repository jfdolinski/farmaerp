import { X509Certificate } from 'node:crypto';
import { LETS_ENCRYPT_ROOTS } from './lets-encrypt-roots.js';

describe("raízes novas da Let's Encrypt", () => {
  it('são a Root YR e a Root YE, autoassinadas, com a impressão digital conferida no site oficial', () => {
    const roots = LETS_ENCRYPT_ROOTS.map((pem) => new X509Certificate(pem));
    expect(roots.map((root) => /CN=(.*)/.exec(root.subject)?.[1])).toEqual(['Root YR', 'Root YE']);
    expect(roots[0].fingerprint256).toBe('E5:7B:7E:6F:15:0C:41:91:02:E8:D5:C0:55:72:9F:F9:67:B9:D1:A8:29:BF:00:CE:C8:9C:A6:04:EB:F4:A8:6F');
    expect(roots[1].fingerprint256).toBe('E1:4F:FC:AD:5B:00:25:73:10:06:CA:A4:3A:12:1A:22:D8:E9:70:0F:4F:B9:CF:85:2F:02:A7:08:AA:5D:56:66');
    for (const root of roots) {
      expect(root.ca).toBe(true);
      expect(root.verify(root.publicKey)).toBe(true);
    }
  });
});
