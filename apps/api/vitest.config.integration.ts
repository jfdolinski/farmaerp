import { defineConfig } from 'vitest/config';

export default defineConfig({
  resolve: { tsconfigPaths: true },
  test: {
    globals: true,
    root: './',
    include: ['test/**/*.integration-spec.ts'],
    globalSetup: ['test/integration-setup.mjs'],
    setupFiles: ['test/integration-reset.mjs'],
    fileParallelism: false,
    testTimeout: 20000,
    hookTimeout: 60000,
    env: {
      APP_ENV: 'development',
      DFE_WORKER: 'off',
      PRICE_WORKER: 'off',
      CATALOG_WORKER: 'off',
      FLOW_WORKER: 'off',
      // Nunca consulta o ViaCEP de verdade: os testes usam um falso.
      VIACEP_URL: 'off',
      DASHBOARD_WORKER: 'off',
      HABITS_WORKER: 'off',
      PBM_WORKER: 'off',
      MAIL_WORKER: 'off',
      TASK_WORKER: 'off',
      // Nunca consulta o INMET de verdade: o teste do clima usa um falso.
      WEATHER_WORKER: 'off',
      XML_EXPORT_WORKER: 'off',
      // A contagem de requisições lentas grava depois da resposta: só o teste dela liga.
      SLOW_REQUEST_MS: '0',
      DB_NAME: 'farmaerp_integration',
      TERMINAL_TOKEN_SECRET: 'segredo-de-teste-com-mais-de-32-caracteres',
      FISCAL_ENCRYPTION_KEY: 'BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=',
    },
  },
});
