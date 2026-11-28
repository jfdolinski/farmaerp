import { attachmentsOf } from './mailbox.js';

describe('anexos que podem trazer XML de nota', () => {
  it('acha o XML e os compactados pelo nome ou pelo tipo, em qualquer nível da mensagem', () => {
    const found = attachmentsOf({
      type: 'multipart/mixed',
      childNodes: [
        { part: '1', type: 'text/plain', size: 100 },
        {
          type: 'multipart/alternative',
          childNodes: [{ part: '2.1', type: 'text/html', size: 300 }],
        },
        // Muitos fornecedores mandam o XML como octet-stream: vale o nome.
        { part: '3', type: 'application/octet-stream', dispositionParameters: { filename: 'NFe3526.XML' }, size: 9000 },
        { part: '4', type: 'application/zip', parameters: { name: 'notas' }, size: 20000 },
        { part: '5', type: 'application/octet-stream', dispositionParameters: { filename: 'lote.7z' }, size: 3000 },
        { part: '6', type: 'text/xml', parameters: { name: 'evento' }, size: 500 },
        // XML sem nome (corpo da mensagem) e PDF do DANFE ficam de fora.
        { part: '7', type: 'text/xml', size: 500 },
        { part: '8', type: 'application/pdf', dispositionParameters: { filename: 'danfe.pdf' }, size: 50000 },
      ],
    });
    expect(found).toEqual([
      { part: '3', name: 'NFe3526.XML', size: 9000, kind: 'xml' },
      { part: '4', name: 'notas', size: 20000, kind: 'archive' },
      { part: '5', name: 'lote.7z', size: 3000, kind: 'archive' },
      { part: '6', name: 'evento', size: 500, kind: 'xml' },
    ]);
  });

  it('mensagem de uma parte só, com o XML anexado', () => {
    expect(attachmentsOf({ type: 'application/xml', dispositionParameters: { filename: 'nota.xml' } })).toEqual([
      { part: '1', name: 'nota.xml', size: 0, kind: 'xml' },
    ]);
    expect(attachmentsOf(undefined)).toEqual([]);
  });
});
