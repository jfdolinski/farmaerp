import { describe, expect, it } from 'vitest';
import { AppError } from '../observability/app-error.js';
import { failureReason } from './dfe.service.js';

const sefaz = (cause: string) => new AppError('FA944', { cause: new Error(cause) });

describe('motivo da falha da busca, para a tela', () => {
  it('diz o tipo da falha e o código técnico, sem mais nada', () => {
    expect(failureReason(sefaz('HTTP 403'))).toContain('recusou o acesso (HTTP 403)');
    expect(failureReason(sefaz('HTTP 500'))).toBe('A Sefaz respondeu com erro (HTTP 500).');
    expect(failureReason(sefaz('tempo esgotado'))).toContain('não respondeu em 30 segundos');
    expect(failureReason(sefaz('conexão: ETIMEDOUT'))).toContain('não conseguiu conectar à Sefaz (ETIMEDOUT)');
    expect(failureReason(sefaz('conexão: UNABLE_TO_VERIFY_LEAF_SIGNATURE'))).toBe(
      'A conexão segura com a Sefaz falhou (UNABLE_TO_VERIFY_LEAF_SIGNATURE).',
    );
    // Texto livre da causa não vai para a tela.
    expect(failureReason(sefaz('conexão: algo com nome de pessoa'))).toBe('A comunicação com a Sefaz falhou.');
  });

  it('erro do catálogo fica com a mensagem do catálogo; erro inesperado só mostra o código', () => {
    expect(failureReason(new AppError('FA947'))).toBeNull();
    expect(failureReason(Object.assign(new Error('mac verify failure com detalhe'), { code: 'ERR_CRYPTO_UNSUPPORTED_OPERATION' }))).toBe(
      'O sistema não conseguiu preparar ou tratar a busca (ERR_CRYPTO_UNSUPPORTED_OPERATION).',
    );
    expect(failureReason(new Error('qualquer texto'))).toBe('O sistema não conseguiu preparar ou tratar a busca.');
  });
});
