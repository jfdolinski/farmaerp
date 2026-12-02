import { describe, expect, it } from 'vitest';
import { signupLinkBase, signupMessage } from './signup-mail.service.js';

describe('endereço da retaguarda para o link do cadastro (WEB_URL)', () => {
  it('https vale em qualquer ambiente; fica só a origem', () => {
    expect(signupLinkBase({ WEB_URL: 'https://retaguarda.exemplo.com.br/', APP_ENV: 'production' })).toBe('https://retaguarda.exemplo.com.br');
    expect(signupLinkBase({ WEB_URL: ' https://hom.exemplo.com.br/login?x=1 ', APP_ENV: 'homologation' })).toBe('https://hom.exemplo.com.br');
  });

  it('http só no desenvolvimento', () => {
    expect(signupLinkBase({ WEB_URL: 'http://localhost:3000', APP_ENV: 'development' })).toBe('http://localhost:3000');
    expect(signupLinkBase({ WEB_URL: 'http://retaguarda.exemplo.com.br', APP_ENV: 'production' })).toBeNull();
    expect(signupLinkBase({ WEB_URL: 'http://retaguarda.exemplo.com.br', APP_ENV: 'homologation' })).toBeNull();
  });

  it('sem valor, inválido, com usuário e senha ou outro protocolo: sem link', () => {
    expect(signupLinkBase({ APP_ENV: 'production' })).toBeNull();
    expect(signupLinkBase({ WEB_URL: '   ', APP_ENV: 'production' })).toBeNull();
    expect(signupLinkBase({ WEB_URL: 'retaguarda.exemplo.com.br', APP_ENV: 'production' })).toBeNull();
    expect(signupLinkBase({ WEB_URL: 'https://usuario:senha@exemplo.com.br', APP_ENV: 'production' })).toBeNull();
    expect(signupLinkBase({ WEB_URL: 'javascript:alert(1)', APP_ENV: 'development' })).toBeNull();
  });
});

describe('texto do e-mail de finalizar o cadastro', () => {
  const token = 'a'.repeat(64);
  const message = signupMessage({ person_name: 'Maria de Souza', company_name: 'Farmácia Teste', token }, 'https://retaguarda.exemplo.com.br');

  it('leva o link da tela de confirmação, o primeiro nome e a loja', () => {
    expect(message.subject).toBe('Finalize o seu cadastro - Farmácia Teste');
    expect(message.text).toContain(`https://retaguarda.exemplo.com.br/cadastro/confirmar?t=${token}`);
    expect(message.text).toContain('Olá, Maria.');
    expect(message.text).not.toContain('Souza');
    expect(message.text).toContain('48 horas');
  });
});
