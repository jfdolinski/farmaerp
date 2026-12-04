import { Controller, Get } from '@nestjs/common';

const VERSION = /^\d{1,4}\.\d{1,4}\.\d{1,4}$/;

/** Versão mínima do app do funcionário: a da variável STAFF_APP_MIN_VERSION, ou nenhuma exigência. */
export function staffAppMinVersion(env: Record<string, string | undefined> = process.env): string {
  const value = env.STAFF_APP_MIN_VERSION?.trim();
  return value && VERSION.test(value) ? value : '0.0.0';
}

/**
 * O que o app do funcionário (Suri Equipe) precisa saber antes de entrar. Sem sessão: o app
 * consulta ao abrir e, abaixo da versão mínima, pede a atualização em vez de seguir.
 */
@Controller('staff-app')
export class StaffAppController {
  @Get('version')
  version(): { minVersion: string } {
    return { minVersion: staffAppMinVersion() };
  }
}
