import { NestFactory } from '@nestjs/core';
import { AppModule } from './app.module.js';
import type { NextFunction, Request, Response } from 'express';
import { assertEnvironment, exampleSecretsInUse } from './config/environment.js';
import { AppLogger } from './observability/app-logger.js';

async function bootstrap() {
  try {
    // Só em desenvolvimento: em produção as variáveis vêm do EasyPanel.
    process.loadEnvFile('../../.env');
  } catch {
    // Sem arquivo .env, valem as variáveis do ambiente.
  }

  assertEnvironment();

  const app = await NestFactory.create(AppModule, {
    bufferLogs: true,
    // O aviso do Flow é conferido pela assinatura do corpo exatamente como chegou.
    rawBody: true,
  });
  app.useLogger(app.get(AppLogger));
  const exampleSecrets = exampleSecretsInUse();
  if (exampleSecrets.length > 0) {
    // Só os nomes: o valor é público (está no .env.example do repositório) e precisa ser trocado.
    app.get(AppLogger).pino.warn({ context: 'Bootstrap', variables: exampleSecrets }, 'segredo de exemplo em uso fora de desenvolvimento');
  }
  // Cabeçalhos de segurança em toda resposta: o navegador não adivinha o tipo do conteúdo, nada da
  // API abre dentro de página de outro site e, publicado, o acesso é sempre por HTTPS.
  const hsts = process.env.APP_ENV !== 'development';
  app.use((_request: Request, response: Response, next: NextFunction) => {
    response.setHeader('X-Content-Type-Options', 'nosniff');
    response.setHeader('X-Frame-Options', 'DENY');
    response.setHeader('Referrer-Policy', 'no-referrer');
    if (hsts) response.setHeader('Strict-Transport-Security', 'max-age=31536000; includeSubDomains');
    next();
  });
  if (process.env.TRUST_PROXY === 'true') {
    // Atrás do proxy do EasyPanel, o IP real do limite de tentativas vem do cabeçalho.
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
  }
  await app.listen(process.env.PORT ?? 3001);
}
await bootstrap();
