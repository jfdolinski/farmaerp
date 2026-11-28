import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import yauzl from 'yauzl';
import { detectArchive, extractArchive, extractedEntries } from '../imports/archive.js';

/** Limites de um anexo do e-mail: o XML da NF-e tem até 5 MB; o compactado, até 25 MB. */
export const MAX_XML_BYTES = 5 * 1024 * 1024;
export const MAX_ARCHIVE_BYTES = 25 * 1024 * 1024;
/** Um compactado aberto não passa de 100 MB nem de 50 XML. */
const MAX_OPENED_BYTES = 100 * 1024 * 1024;
const MAX_XML_FILES = 50;

export class AttachmentTooBig extends Error {}

/** Os XML de dentro de um .zip, sem gravar em disco. */
function xmlFromZip(content: Buffer): Promise<Buffer[]> {
  return new Promise((resolve, reject) => {
    yauzl.fromBuffer(content, { lazyEntries: true }, (openError, zip) => {
      if (openError || !zip) return reject(openError ?? new Error('zip inválido'));
      const found: Buffer[] = [];
      let total = 0;
      zip.on('error', reject);
      zip.on('end', () => resolve(found));
      zip.on('entry', (entry: yauzl.Entry) => {
        if (entry.fileName.endsWith('/') || !/\.xml$/i.test(entry.fileName)) return zip.readEntry();
        if (found.length >= MAX_XML_FILES) return zip.readEntry();
        if (entry.uncompressedSize > MAX_XML_BYTES || total + entry.uncompressedSize > MAX_OPENED_BYTES) {
          zip.close();
          return reject(new AttachmentTooBig('xml grande demais no zip'));
        }
        zip.openReadStream(entry, (streamError, stream) => {
          if (streamError || !stream) return reject(streamError ?? new Error('entrada do zip'));
          const chunks: Buffer[] = [];
          let size = 0;
          stream.on('data', (chunk: Buffer) => {
            size += chunk.length;
            // O tamanho declarado pode mentir: corta pelo que de fato sai.
            if (size > MAX_XML_BYTES) {
              stream.destroy(new AttachmentTooBig('xml grande demais no zip'));
              return;
            }
            chunks.push(chunk);
          });
          stream.on('error', reject);
          stream.on('end', () => {
            total += size;
            found.push(Buffer.concat(chunks));
            zip.readEntry();
          });
        });
      });
      zip.readEntry();
    });
  });
}

/** Os XML de dentro de um compactado de outro tipo (7z, rar, tar, gz, bz2), numa pasta temporária. */
async function xmlFromOtherArchive(content: Buffer, name: string): Promise<Buffer[]> {
  const dir = await mkdtemp(join(tmpdir(), 'farmaerp-mail-'));
  try {
    const safeName = `anexo${/\.[a-z0-9.]{1,10}$/i.exec(name)?.[0] ?? ''}`;
    const file = join(dir, safeName);
    await writeFile(file, content);
    const kind = await detectArchive(file);
    if (kind === 'unknown') return [];
    if (kind === 'zip') return xmlFromZip(content);
    const out = join(dir, 'aberto');
    await extractArchive(file, kind, out, MAX_OPENED_BYTES).catch((error: unknown) => {
      throw /grande demais/.test(String((error as Error)?.message)) ? new AttachmentTooBig('compactado grande demais') : error;
    });
    const entries = (await extractedEntries(out)).filter((entry) => /\.xml$/i.test(entry.name)).slice(0, MAX_XML_FILES);
    if (entries.some((entry) => entry.size > MAX_XML_BYTES)) throw new AttachmentTooBig('xml grande demais no compactado');
    return Promise.all(entries.map((entry) => readFile(entry.file)));
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

/** Os XML de um anexo: ele mesmo, ou os de dentro do compactado. */
export async function xmlFromAttachment(content: Buffer, kind: 'xml' | 'archive', name: string): Promise<Buffer[]> {
  if (kind === 'xml') return [content];
  if (content.subarray(0, 4).equals(Buffer.from([0x50, 0x4b, 0x03, 0x04]))) return xmlFromZip(content);
  return xmlFromOtherArchive(content, name);
}
