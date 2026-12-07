import { createHash, randomUUID } from 'node:crypto';
import { createWriteStream, existsSync } from 'node:fs';
import { mkdir, rename, rm, stat } from 'node:fs/promises';
import { join } from 'node:path';
import { finished } from 'node:stream/promises';
import type { Readable } from 'node:stream';

/** Volume padrão no servidor (EasyPanel): basta montar o volume, sem variável. */
export const DEFAULT_SUPPORT_FILES_DIR = '/data/support';

/**
 * Pasta dos anexos do suporte: SUPPORT_FILES_DIR, ou o volume padrão quando ele existe. Sem nenhum
 * dos dois, o chat segue só com texto.
 */
export function supportFilesDir(defaultDir = DEFAULT_SUPPORT_FILES_DIR): string | null {
  const dir = process.env.SUPPORT_FILES_DIR;
  if (dir && dir.trim() !== '') return dir;
  return existsSync(defaultDir) ? defaultDir : null;
}

/**
 * Onde fica o arquivo de uma mensagem. O nome é só o identificador (nunca o nome original do
 * arquivo); a subpasta junta os de poucos dias, para nenhuma pasta crescer sem limite.
 */
export const supportFilePath = (dir: string, messageId: string) => join(dir, messageId.slice(0, 5).toLowerCase(), messageId.toLowerCase());

export class UploadTooLarge extends Error {}

/**
 * Grava o envio num arquivo temporário, contando os bytes e calculando o resumo. Passou do
 * tamanho declarado, para e apaga.
 */
export async function receiveUpload(source: Readable, dir: string, limit: number): Promise<{ path: string; size: number; sha256: string }> {
  const folder = join(dir, 'tmp');
  await mkdir(folder, { recursive: true });
  const path = join(folder, randomUUID());
  const hash = createHash('sha256');
  const target = createWriteStream(path, { flags: 'wx' });
  let size = 0;
  try {
    for await (const chunk of source as AsyncIterable<Buffer>) {
      size += chunk.length;
      if (size > limit) throw new UploadTooLarge();
      hash.update(chunk);
      if (!target.write(chunk)) await new Promise<void>((resolve) => target.once('drain', resolve));
    }
    target.end();
    await finished(target);
    return { path, size, sha256: hash.digest('hex') };
  } catch (error) {
    target.destroy();
    await rm(path, { force: true });
    throw error;
  }
}

/** Põe o arquivo recebido no lugar da mensagem; se ela já tem arquivo (envio repetido), descarta o novo. */
export async function keepUpload(temporary: string, dir: string, messageId: string): Promise<void> {
  const final = supportFilePath(dir, messageId);
  if (await stat(final).then(() => true, () => false)) {
    await rm(temporary, { force: true });
    return;
  }
  await mkdir(join(final, '..'), { recursive: true });
  await rename(temporary, final);
}
