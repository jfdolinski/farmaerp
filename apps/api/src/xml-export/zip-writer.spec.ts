import { mkdtemp, readFile, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomBytes } from 'node:crypto';
import yauzl from 'yauzl';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { ZipWriter } from './zip-writer.js';

/** Lê o ZIP de volta com outra biblioteca: nome → conteúdo. */
function read(path: string): Promise<Map<string, Buffer>> {
  return new Promise((resolve, reject) => {
    yauzl.open(path, { lazyEntries: true }, (error, zip) => {
      if (error || !zip) return reject(error ?? new Error('zip'));
      const files = new Map<string, Buffer>();
      zip.on('error', reject);
      zip.on('end', () => resolve(files));
      zip.on('entry', (entry: yauzl.Entry) => {
        zip.openReadStream(entry, (streamError, stream) => {
          if (streamError || !stream) return reject(streamError ?? new Error('entrada'));
          const chunks: Buffer[] = [];
          stream.on('data', (chunk: Buffer) => chunks.push(chunk));
          stream.on('error', reject);
          stream.on('end', () => {
            files.set(entry.fileName, Buffer.concat(chunks));
            zip.readEntry();
          });
        });
      });
      zip.readEntry();
    });
  });
}

describe('gravador de ZIP', () => {
  let dir: string;
  beforeAll(async () => {
    dir = await mkdtemp(join(tmpdir(), 'zip-writer-'));
  });
  afterAll(() => rm(dir, { recursive: true, force: true }));

  it('grava arquivos com pasta, acento e conteúdo que não comprime, e outro leitor abre', async () => {
    const path = join(dir, 'a.zip');
    const zip = await ZipWriter.create(path);
    const xml = Buffer.from(`<nfeProc>${'<det>item</det>'.repeat(500)}</nfeProc>`);
    const noise = randomBytes(4000);
    await zip.add('12345678000199/Emitidas/NFC-e/nota.xml', xml);
    await zip.add('resumo – situação.csv', Buffer.from('chave;situação\r\n'));
    await zip.add('ruido.bin', noise);
    await zip.add('vazio.txt', Buffer.alloc(0));
    expect(zip.count).toBe(4);
    const expected = zip.bytes;
    const size = await zip.close();
    expect(size).toBe(expected);
    expect((await stat(path)).size).toBe(size);
    // O XML repetitivo comprime bem.
    expect(size).toBeLessThan(xml.length);
    const files = await read(path);
    expect([...files.keys()]).toEqual(['12345678000199/Emitidas/NFC-e/nota.xml', 'resumo – situação.csv', 'ruido.bin', 'vazio.txt']);
    expect(files.get('12345678000199/Emitidas/NFC-e/nota.xml')!.equals(xml)).toBe(true);
    expect(files.get('ruido.bin')!.equals(noise)).toBe(true);
    expect(files.get('vazio.txt')!.length).toBe(0);
  });

  it('milhares de arquivos: o índice é gravado em blocos e o custo previsto cobre o tamanho real', async () => {
    const path = join(dir, 'b.zip');
    const zip = await ZipWriter.create(path);
    let cost = 22;
    for (let i = 0; i < 3000; i += 1) {
      const name = `notas/${String(i).padStart(44, '0')}-nfce.xml`;
      const content = Buffer.from(`<nota n="${i}">${randomBytes(30).toString('hex')}</nota>`);
      cost += ZipWriter.cost(name, content.length);
      await zip.add(name, content);
    }
    const size = await zip.close();
    expect(size).toBeLessThanOrEqual(cost);
    const files = await read(path);
    expect(files.size).toBe(3000);
    expect(files.get(`notas/${String(2999).padStart(44, '0')}-nfce.xml`)!.toString()).toContain('<nota n="2999">');
  });

  it('ZIP vazio é válido', async () => {
    const path = join(dir, 'c.zip');
    const zip = await ZipWriter.create(path);
    expect(await zip.close()).toBe(22);
    expect((await read(path)).size).toBe(0);
    expect((await readFile(path)).readUInt32LE(0)).toBe(0x06054b50);
  });
});
