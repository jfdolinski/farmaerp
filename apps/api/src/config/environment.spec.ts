import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { appEnvironment, assertEnvironment, EXAMPLE_SECRET_HASHES, exampleSecretsInUse } from './environment.js';

const SECRET = 'a'.repeat(32);

const development = {
  APP_ENV: 'development',
  FARMAERP_APP_PASSWORD: 'senha',
  TERMINAL_TOKEN_SECRET: SECRET,
};
const published = {
  ...development,
  APP_ENV: 'production',
  DB_HOST: 'banco',
  DB_NAME: 'farmaerp',
};

describe('appEnvironment', () => {
  it.each(['development', 'homologation', 'production'])('aceita %s', (value) => {
    expect(appEnvironment({ APP_ENV: value })).toBe(value);
  });

  it.each([undefined, '', 'staging', 'PRODUCTION'])('recusa %j', (value) => {
    expect(() => appEnvironment({ APP_ENV: value })).toThrow(/APP_ENV/);
  });
});

describe('assertEnvironment', () => {
  it('aceita desenvolvimento completo', () => {
    expect(() => assertEnvironment(development)).not.toThrow();
  });

  it.each(['homologation', 'production'])('aceita %s completo', (environment) => {
    expect(() =>
      assertEnvironment({ ...published, APP_ENV: environment }),
    ).not.toThrow();
  });

  it.each([
    ['FARMAERP_APP_PASSWORD', published],
    ['DB_HOST', published],
    ['DB_NAME', published],
    ['TERMINAL_TOKEN_SECRET', published],
    ['FARMAERP_APP_PASSWORD', development],
    ['TERMINAL_TOKEN_SECRET', development],
  ])('informa a falta de %s', (name, base) => {
    const env: Record<string, string | undefined> = { ...base };
    delete env[name];
    expect(() => assertEnvironment(env)).toThrow(new RegExp(name));
  });

  it('desenvolvimento não exige o endereço do banco', () => {
    expect(() => assertEnvironment(development)).not.toThrow();
  });

  it('recusa segredo curto, sem revelar o valor', () => {
    let message = '';
    try {
      assertEnvironment({ ...published, TERMINAL_TOKEN_SECRET: 'vazou' });
    } catch (error) {
      message = (error as Error).message;
    }
    expect(message).toMatch(/TERMINAL_TOKEN_SECRET precisa ter/);
    expect(message).not.toContain('vazou');
  });
});

describe('exampleSecretsInUse', () => {
  // Os valores de exemplo vêm do próprio .env.example, para o resumo no código não ficar para trás.
  const example = Object.fromEntries(
    readFileSync(fileURLToPath(new URL('../../../../.env.example', import.meta.url)), 'utf8')
      .split('\n')
      .map((line) => /^([A-Z_]+)=(.*)$/.exec(line.trim()))
      .filter((match): match is RegExpExecArray => match !== null)
      .map((match) => [match[1], match[2].trim()]),
  ) as Record<string, string>;

  it('o resumo guardado é o dos valores publicados no .env.example', () => {
    for (const [name, hash] of Object.entries(EXAMPLE_SECRET_HASHES)) {
      expect(createHash('sha256').update(example[name]).digest('hex'), name).toBe(hash);
    }
  });

  it('avisa fora de desenvolvimento quando o segredo é o de exemplo, só com o nome da variável', () => {
    const env = { TERMINAL_TOKEN_SECRET: example.TERMINAL_TOKEN_SECRET, FISCAL_ENCRYPTION_KEY: example.FISCAL_ENCRYPTION_KEY };
    expect(exampleSecretsInUse({ ...env, APP_ENV: 'production' })).toEqual(['TERMINAL_TOKEN_SECRET', 'FISCAL_ENCRYPTION_KEY']);
    expect(exampleSecretsInUse({ ...env, APP_ENV: 'homologation', FISCAL_ENCRYPTION_KEY: 'outra' })).toEqual(['TERMINAL_TOKEN_SECRET']);
    expect(exampleSecretsInUse({ ...env, APP_ENV: 'development' })).toEqual([]);
    expect(exampleSecretsInUse({ APP_ENV: 'production', TERMINAL_TOKEN_SECRET: 'x'.repeat(40) })).toEqual([]);
  });
});
