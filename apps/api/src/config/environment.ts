import { createHash } from 'node:crypto';

export type AppEnvironment = 'development' | 'homologation' | 'production';

const ENVIRONMENTS: readonly string[] = [
  'development',
  'homologation',
  'production',
];
const MIN_SECRET_LENGTH = 32;

/**
 * Resumo (SHA-256) dos segredos de exemplo publicados no .env.example. O repositório é público:
 * quem usa esses valores fora de desenvolvimento deixa qualquer pessoa forjar tokens de terminal e
 * abrir certificado e CSC guardados. Guardamos só o resumo, para o valor não se repetir no código.
 */
export const EXAMPLE_SECRET_HASHES: Readonly<Record<string, string>> = {
  TERMINAL_TOKEN_SECRET: '875860a730b698e7caa5bdec86acfdfc3808d89a2e693702b7260ee8fd59086d',
  FISCAL_ENCRYPTION_KEY: 'a6a1f3d9aba9581e53b2434b69cabf5c69c8051d018acb2b6e73abff62667f57',
};

type Env = Record<string, string | undefined>;

/** Ambiente da aplicação. Sem valor reconhecido, nada é liberado. */
export function appEnvironment(env: Env = process.env): AppEnvironment {
  const value = env.APP_ENV;
  if (!value || !ENVIRONMENTS.includes(value)) {
    throw new Error(
      `A variável APP_ENV precisa ser development, homologation ou production (recebido: ${value ?? 'nada'}).`,
    );
  }
  return value as AppEnvironment;
}

/**
 * Confere a configuração ao iniciar, para falhar com mensagem clara
 * antes de rodar migrations ou aceitar requisições.
 */
export function assertEnvironment(env: Env = process.env): void {
  const environment = appEnvironment(env);
  const problems: string[] = [];

  const required = ['FARMAERP_APP_PASSWORD'];
  if (environment !== 'development') {
    required.push('DB_HOST', 'DB_NAME');
  }
  for (const name of required) {
    if (!env[name]) problems.push(`${name} não está definida`);
  }

  if ((env.TERMINAL_TOKEN_SECRET?.length ?? 0) < MIN_SECRET_LENGTH) {
    problems.push(
      `TERMINAL_TOKEN_SECRET precisa ter ao menos ${MIN_SECRET_LENGTH} caracteres`,
    );
  }

  if (problems.length > 0) {
    throw new Error(`Configuração inválida: ${problems.join('; ')}.`);
  }
}

/**
 * Nomes das variáveis que estão com o segredo de exemplo do repositório, fora de desenvolvimento.
 * Só os nomes: o valor nunca sai daqui. Por enquanto é um aviso (log ao iniciar e tela da
 * Plataforma); a API continua subindo para a troca poder ser feita sem parada.
 */
export function exampleSecretsInUse(env: Env = process.env): string[] {
  if (env.APP_ENV === 'development') return [];
  return Object.entries(EXAMPLE_SECRET_HASHES)
    .filter(([name, hash]) => {
      const value = env[name]?.trim();
      return !!value && createHash('sha256').update(value).digest('hex') === hash;
    })
    .map(([name]) => name);
}
