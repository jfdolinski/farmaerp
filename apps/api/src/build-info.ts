import { statSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

/**
 * Quando esta API foi construída: a data do próprio arquivo compilado, que a imagem do Docker
 * preserva. Serve para a retaguarda mostrar qual versão está publicada.
 */
function readBuildTime(): string | null {
  try {
    return statSync(fileURLToPath(import.meta.url)).mtime.toISOString();
  } catch {
    return null;
  }
}

export const API_BUILD_TIME = readBuildTime();
