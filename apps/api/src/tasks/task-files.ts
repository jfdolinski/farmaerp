import { mkdir, rename, rm, stat } from 'node:fs/promises';
import { join } from 'node:path';
import { supportFilesDir } from '../support/support-files.js';

/**
 * Pasta dos anexos das tarefas: TASK_FILES_DIR; sem ela, a subpasta "tasks" do volume dos anexos
 * do suporte (assim não é preciso montar outro volume). Sem nenhum, a tarefa segue sem anexos.
 */
export function taskFilesDir(): string | null {
  const dir = process.env.TASK_FILES_DIR;
  if (dir && dir.trim() !== '') return dir;
  const support = supportFilesDir();
  return support ? join(support, 'tasks') : null;
}

/** Onde fica o arquivo: o nome é só o identificador do anexo, em subpastas que não crescem sem limite. */
export const taskFilePath = (dir: string, fileId: string) => join(dir, fileId.slice(0, 5).toLowerCase(), fileId.toLowerCase());

/** Põe o arquivo recebido no lugar definitivo. */
export async function keepTaskFile(temporary: string, dir: string, fileId: string): Promise<void> {
  const final = taskFilePath(dir, fileId);
  await mkdir(join(final, '..'), { recursive: true });
  await rename(temporary, final);
}

export const taskFileExists = (path: string) => stat(path).then((info) => info.isFile(), () => false);
export const dropTaskFile = (path: string) => rm(path, { force: true });
