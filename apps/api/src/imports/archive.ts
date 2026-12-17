import { open, mkdir, readdir, rm, stat } from 'node:fs/promises';
import { basename, dirname, join, relative, sep } from 'node:path';
import sevenZipImport, { type SevenZipModuleFactory } from '7z-wasm';

// O pacote é CommonJS: em ESM o padrão já é a função que cria o 7-Zip.
const SevenZip = sevenZipImport as unknown as SevenZipModuleFactory;

/**
 * Arquivos compactados da importação: o .zip é lido direto (yauzl); os outros formatos (.7z, .rar,
 * .tar, .gz, .bz2 e as combinações .tar.gz e .tar.bz2) são extraídos para uma pasta temporária pelo
 * 7-Zip (WebAssembly), lendo e gravando direto no disco. O formato vem do conteúdo, não do nome.
 */
export type ArchiveKind = 'zip' | '7z' | 'rar' | 'tar' | 'gzip' | 'bzip2' | 'unknown';

/** Formato pelos primeiros bytes do arquivo. */
export async function detectArchive(path: string): Promise<ArchiveKind> {
  const handle = await open(path, 'r');
  try {
    const head = Buffer.alloc(512);
    const { bytesRead } = await handle.read(head, 0, 512, 0);
    const bytes = head.subarray(0, bytesRead);
    const starts = (...signature: number[]) => signature.every((value, index) => bytes[index] === value);
    if (starts(0x50, 0x4b, 0x03, 0x04) || starts(0x50, 0x4b, 0x05, 0x06)) return 'zip';
    if (starts(0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c)) return '7z';
    if (starts(0x52, 0x61, 0x72, 0x21, 0x1a, 0x07)) return 'rar';
    if (starts(0x1f, 0x8b)) return 'gzip';
    if (starts(0x42, 0x5a, 0x68)) return 'bzip2';
    if (bytes.length >= 262 && bytes.subarray(257, 262).toString('latin1') === 'ustar') return 'tar';
    return 'unknown';
  } finally {
    await handle.close();
  }
}

/** Limite do que a extração pode gravar (contra arquivo-bomba): 6 GB. */
export const MAX_EXTRACTED_BYTES = 6 * 1024 ** 3;

/** Quanto a extração ainda pode gravar; `exceeded` fica marcado quando o 7-Zip tentou passar disso. */
interface WriteBudget {
  left: number;
  exceeded: boolean;
}

/** O que o 7-Zip (Emscripten) expõe da pasta montada e que usamos para contar o que é gravado. */
interface MountedDisk {
  NODEFS: { stream_ops: { write: (stream: unknown, buffer: unknown, offset: number, length: number, position?: number) => number } };
  FS: { ErrnoError: new (errno: number) => Error };
}
const ENOSPC = 28;

/**
 * Roda o 7-Zip numa instância nova, com a pasta real montada. Devolve o código de saída e a saída.
 * Com `budget`, cada gravação em disco é contada e a que passaria do limite falha como disco cheio:
 * o limite vale pelo que sai de verdade, não pelo tamanho que o arquivo declara (que em .gz e .bz2
 * vem errado ou vazio, e é assim que se monta um arquivo-bomba de poucos bytes).
 */
async function sevenZip(root: string, args: string[], budget?: WriteBudget): Promise<{ code: number; output: string[] }> {
  const output: string[] = [];
  const module = await SevenZip({
    print: (text: string) => output.push(text),
    printErr: (text: string) => output.push(text),
  });
  module.FS.mkdir('/work');
  module.FS.mount(module.NODEFS, { root }, '/work');
  module.FS.chdir('/work');
  if (budget) {
    const disk = module as unknown as MountedDisk;
    const write = disk.NODEFS.stream_ops.write;
    disk.NODEFS.stream_ops.write = function (this: unknown, stream, buffer, offset, length, position) {
      if (length > budget.left) {
        budget.exceeded = true;
        throw new disk.FS.ErrnoError(ENOSPC);
      }
      budget.left -= length;
      return write.call(this, stream, buffer, offset, length, position);
    };
  }
  // O 7-Zip devolve o código de saída: 0 tudo certo, 1 aviso, 2 ou mais erro.
  let code: number;
  try {
    code = Number((module.callMain as (args: string[]) => unknown)(args) ?? 0);
  } catch (error) {
    const status = (error as { status?: number }).status;
    if (typeof status !== 'number') throw error;
    code = status;
  }
  return { code, output };
}

/**
 * Tamanho que a extração diz que vai gravar, pela lista do 7-Zip (linhas "Size = "). Serve só para
 * recusar cedo o que já se declara grande demais; quem garante o limite é a contagem na gravação.
 */
async function listedSize(root: string, archive: string): Promise<number> {
  const { code, output } = await sevenZip(root, ['l', '-slt', '-bd', archive]);
  if (code !== 0) throw new Error('arquivo compactado inválido');
  return output.reduce((total, line) => {
    const match = /^Size = (\d+)$/.exec(line.trim());
    return match ? total + Number(match[1]) : total;
  }, 0);
}

/**
 * Extrai o arquivo para outDir (dentro da mesma pasta). .tar dentro de .gz/.bz2 é extraído de novo.
 * Nomes com caminho para fora da pasta não saem dela (o 7-Zip já limpa; aqui conferimos de novo).
 * maxBytes limita o total aberto (a importação do sistema antigo aceita até 6 GB; o e-mail, bem menos).
 */
export async function extractArchive(path: string, kind: ArchiveKind, outDir: string, maxBytes = MAX_EXTRACTED_BYTES): Promise<void> {
  if (kind === 'zip' || kind === 'unknown') throw new Error('formato não extraído aqui');
  const root = dirname(path);
  await rm(outDir, { recursive: true, force: true });
  await mkdir(outDir, { recursive: true });
  let pending: { file: string; kind: ArchiveKind }[] = [{ file: path, kind }];
  const budget: WriteBudget = { left: maxBytes, exceeded: false };
  const tooBig = async (): Promise<never> => {
    await rm(outDir, { recursive: true, force: true });
    throw new Error('arquivo compactado grande demais depois de aberto');
  };
  for (let level = 0; level < 3 && pending.length > 0; level += 1) {
    const next: { file: string; kind: ArchiveKind }[] = [];
    for (const item of pending) {
      if (item.kind === 'zip' || item.kind === 'unknown') continue;
      // O 7-Zip reconhece o formato sozinho (RAR4 e RAR5 inclusive).
      const archive = relative(root, item.file).split(sep).join('/');
      const size = await listedSize(root, archive);
      if (size > budget.left) await tooBig();
      const target = relative(root, join(outDir, `n${level}`)).split(sep).join('/');
      const { code } = await sevenZip(root, ['x', '-bd', '-y', `-o${target}`, archive], budget);
      if (budget.exceeded) await tooBig();
      if (code !== 0 && code !== 1) throw new Error('arquivo compactado inválido');
      if (item.file !== path) await rm(item.file, { force: true });
      // .gz/.bz2 de um .tar: o .tar que saiu é aberto na próxima volta.
      for (const file of await listFiles(join(outDir, `n${level}`))) {
        if (/\.(tar|tgz|tbz2?|gz|bz2|7z|rar)$/i.test(file) || item.kind === 'gzip' || item.kind === 'bzip2') {
          const inner = await detectArchive(file).catch(() => 'unknown' as const);
          if (inner !== 'unknown' && inner !== 'zip') next.push({ file, kind: inner });
        }
      }
    }
    pending = next;
  }
}

/** Todos os arquivos da pasta (recursivo), em ordem de nome. */
async function listFiles(dir: string): Promise<string[]> {
  const found: string[] = [];
  const walk = async (current: string) => {
    let entries;
    try {
      entries = await readdir(current, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries.sort((x, y) => x.name.localeCompare(y.name))) {
      const full = join(current, entry.name);
      if (entry.isDirectory()) await walk(full);
      else if (entry.isFile()) found.push(full);
    }
  };
  await walk(dir);
  return found;
}

/** Arquivos extraídos com o nome de dentro do compactado (sem a pasta temporária). */
export async function extractedEntries(outDir: string): Promise<{ name: string; file: string; size: number }[]> {
  const files = await listFiles(outDir);
  const result: { name: string; file: string; size: number }[] = [];
  for (const file of files) {
    const inside = relative(outDir, file).split(sep).slice(1).join('/');
    // Arquivo .gz de um XML só: o 7-Zip grava sem a extensão; o nome volta como .xml.
    const name = inside || basename(file);
    result.push({ name, file, size: (await stat(file)).size });
  }
  return result;
}
