import { copyFile, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { gzipSync } from 'node:zlib';
import sevenZipImport, { type SevenZipModuleFactory } from '7z-wasm';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { detectArchive, extractArchive, extractedEntries } from './archive.js';

const SevenZip = sevenZipImport as unknown as SevenZipModuleFactory;
const XML = '<nfeProc versao="4.00">nota de teste</nfeProc>';

/** Cria os arquivos de teste com o próprio 7-Zip (o .rar vem pronto, feito com o WinRAR). */
async function build(dir: string) {
  const z = await SevenZip({ print: () => undefined, printErr: () => undefined });
  z.FS.mkdir('/work');
  z.FS.mount(z.NODEFS, { root: dir }, '/work');
  z.FS.chdir('/work');
  z.FS.mkdir('/work/2026');
  z.FS.writeFile('/work/2026/nota.xml', new TextEncoder().encode(XML));
  z.FS.writeFile('/work/leia-me.txt', new TextEncoder().encode('não é nota'));
  z.callMain(['a', '-t7z', '-bd', 'a.7z', '2026', 'leia-me.txt']);
  z.callMain(['a', '-ttar', '-bd', 'a.tar', '2026']);
  z.callMain(['a', '-tgzip', '-bd', 'a.tar.gz', 'a.tar']);
  z.callMain(['a', '-tbzip2', '-bd', 'a.tar.bz2', 'a.tar']);
  z.callMain(['a', '-tgzip', '-bd', 'nota.xml.gz', '2026/nota.xml']);
  z.callMain(['a', '-tbzip2', '-bd', 'nota.xml.bz2', '2026/nota.xml']);
}

/** Comprime o conteúdo em .bz2 com o 7-Zip, numa pasta à parte. */
async function makeBzip2(dir: string, content: Buffer): Promise<Buffer> {
  const work = await mkdtemp(join(dir, 'bz-'));
  await writeFile(join(work, 'zeros.bin'), content);
  const z = await SevenZip({ print: () => undefined, printErr: () => undefined });
  z.FS.mkdir('/work');
  z.FS.mount(z.NODEFS, { root: work }, '/work');
  z.FS.chdir('/work');
  z.callMain(['a', '-tbzip2', '-bd', 'zeros.bz2', 'zeros.bin']);
  const made = await readFile(join(work, 'zeros.bz2'));
  await rm(work, { recursive: true, force: true });
  return made;
}

describe('arquivos compactados da importação', () => {
  let dir = '';
  beforeAll(async () => {
    dir = await mkdtemp(join(tmpdir(), 'farmaerp-compactados-'));
    await build(dir);
    await copyFile(join(import.meta.dirname, '../../test/fixtures/notas-teste.rar'), join(dir, 'a.rar'));
    await writeFile(join(dir, 'texto.txt'), 'qualquer coisa');
  });
  afterAll(async () => {
    await rm(dir, { recursive: true, force: true });
  });

  it('reconhece o formato pelo conteúdo, não pelo nome', async () => {
    const kinds = await Promise.all(['a.7z', 'a.tar', 'a.tar.gz', 'a.tar.bz2', 'a.rar', 'texto.txt'].map((name) => detectArchive(join(dir, name))));
    expect(kinds).toEqual(['7z', 'tar', 'gzip', 'bzip2', 'rar', 'unknown']);
  });

  it('extrai .7z, .tar, .tar.gz e .tar.bz2 com as pastas de dentro', async () => {
    for (const name of ['a.7z', 'a.tar', 'a.tar.gz', 'a.tar.bz2']) {
      // Guardado com outro nome (como a importação guarda): o formato vem do conteúdo.
      const stored = join(dir, `${name}.guardado.zip`);
      await copyFile(join(dir, name), stored);
      const out = join(dir, `${name}.d`);
      await extractArchive(stored, await detectArchive(stored), out);
      const entries = await extractedEntries(out);
      const xml = entries.find((entry) => entry.name.endsWith('nota.xml'));
      expect([name, xml?.name]).toEqual([name, '2026/nota.xml']);
      expect(await readFile(xml!.file, 'utf8')).toBe(XML);
    }
  });

  it('extrai o .rar e o XML solto em .gz ou .bz2', async () => {
    const rarOut = join(dir, 'rar.d');
    await extractArchive(join(dir, 'a.rar'), 'rar', rarOut);
    const rar = await extractedEntries(rarOut);
    expect(rar.map((entry) => entry.name)).toEqual(['pasta/nota-rar.xml']);
    expect(await readFile(rar[0].file, 'utf8')).toContain('nota de teste do rar');
    for (const name of ['nota.xml.gz', 'nota.xml.bz2']) {
      const out = join(dir, `${name}.d`);
      await extractArchive(join(dir, name), await detectArchive(join(dir, name)), out);
      const [entry] = await extractedEntries(out);
      expect(await readFile(entry.file, 'utf8')).toBe(XML);
    }
  });

  it('arquivo-bomba (.gz e .bz2 de poucos bytes que abrem em dezenas de MB) para no limite e não deixa nada no disco', async () => {
    const zeros = Buffer.alloc(40 * 1024 * 1024);
    const bombs: [string, Buffer][] = [['bomba.gz', gzipSync(zeros)]];
    // O .bz2 é feito com o 7-Zip (o Node não comprime bzip2).
    bombs.push(['bomba.bz2', await makeBzip2(dir, zeros)]);
    for (const [name, content] of bombs) {
      expect(content.length).toBeLessThan(100 * 1024);
      await writeFile(join(dir, name), content);
      const out = join(dir, `${name}.d`);
      await expect(extractArchive(join(dir, name), await detectArchive(join(dir, name)), out, 1024 * 1024)).rejects.toThrow(/grande demais/);
      expect(await extractedEntries(out)).toEqual([]);
    }
    // Um .tar.gz cujo .tar de dentro passa do limite também para (o limite soma os níveis).
    await expect(extractArchive(join(dir, 'a.tar.gz'), 'gzip', join(dir, 'limite.d'), 600)).rejects.toThrow(/grande demais/);
    // Dentro do limite, continua abrindo.
    await writeFile(join(dir, 'pequeno.gz'), gzipSync(Buffer.from(XML)));
    await extractArchive(join(dir, 'pequeno.gz'), 'gzip', join(dir, 'pequeno.d'), 1024 * 1024);
    expect((await extractedEntries(join(dir, 'pequeno.d'))).length).toBe(1);
  });

  it('arquivo quebrado falha com erro, sem travar', async () => {
    const broken = join(dir, 'quebrado.7z');
    const original = await readFile(join(dir, 'a.7z'));
    await writeFile(broken, original.subarray(0, 40));
    await expect(extractArchive(broken, '7z', join(dir, 'quebrado.d'))).rejects.toThrow();
  });
});
