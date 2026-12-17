// Avisos de configuração insegura na Plataforma, contra o banco real, com o seed de desenvolvimento.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { randomInt } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const MANAGER = 'gerente@farmaerp.test';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

describe('situação de segurança da plataforma', () => {
  let app: INestApplication<App>;
  const sessions = new Map<string, string>();
  const newIp = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const status = (email?: string) => {
    const call = request(app.getHttpServer()).get('/platform/security-status').set('X-Forwarded-For', newIp());
    return email ? call.set('Authorization', `Bearer ${sessions.get(email)}`) : call;
  };
  const saved = { ...process.env };

  beforeAll(async () => {
    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    for (const email of [ADMIN, MANAGER]) {
      const response = await request(app.getHttpServer())
        .post('/auth/login')
        .set('X-Forwarded-For', newIp())
        .send({ email, password: PASSWORD })
        .expect(200);
      sessions.set(email, (response.body as Json).token as string);
    }
  });

  afterAll(async () => {
    process.env.APP_ENV = saved.APP_ENV;
    process.env.TERMINAL_TOKEN_SECRET = saved.TERMINAL_TOKEN_SECRET;
    await app.close();
  });

  it('só o administrador da plataforma vê; sem sessão, 401', async () => {
    await status().expect(401);
    expect(((await status(MANAGER).expect(403)).body as Json).code).toBe('FA002');
    // Em desenvolvimento os segredos de exemplo são os esperados: nenhum aviso.
    expect((await status(ADMIN).expect(200)).body).toEqual({ exampleSecrets: [] });
  });

  it('fora de desenvolvimento, avisa pelo nome da variável e nunca devolve o valor', async () => {
    // Publicado com o valor do .env.example, o aviso aparece.
    const example = readFileSync(fileURLToPath(new URL('../../../.env.example', import.meta.url)), 'utf8');
    const secret = (/^TERMINAL_TOKEN_SECRET=(.*)$/m.exec(example) as RegExpExecArray)[1].trim();
    process.env.APP_ENV = 'homologation';
    process.env.TERMINAL_TOKEN_SECRET = secret;
    try {
      const response = await status(ADMIN).expect(200);
      expect((response.body as Json).exampleSecrets).toContain('TERMINAL_TOKEN_SECRET');
      expect(JSON.stringify(response.body)).not.toContain(secret);
      process.env.TERMINAL_TOKEN_SECRET = 'x'.repeat(48);
      expect(((await status(ADMIN).expect(200)).body as Json).exampleSecrets).not.toContain('TERMINAL_TOKEN_SECRET');
    } finally {
      process.env.APP_ENV = saved.APP_ENV;
      process.env.TERMINAL_TOKEN_SECRET = saved.TERMINAL_TOKEN_SECRET;
    }
  });
});
