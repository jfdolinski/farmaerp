import { afterEach, describe, expect, it } from 'vitest';
import { imapOptions, mailErrorCode, smtpOptions } from './mail-account.js';

const google = { address: 'loja@gmail.com', smtp_host: 'smtp.gmail.com', smtp_port: 587, imap_host: 'imap.gmail.com', imap_port: 993 };

describe('opções de conexão do e-mail da filial', () => {
  const saved = { plain: process.env.MAIL_TEST_PLAIN, env: process.env.NODE_ENV };
  afterEach(() => {
    process.env.MAIL_TEST_PLAIN = saved.plain;
    process.env.NODE_ENV = saved.env;
    if (saved.plain === undefined) delete process.env.MAIL_TEST_PLAIN;
  });

  it('exige TLS: STARTTLS na 587 e na 143, direto na 465 e na 993', () => {
    delete process.env.MAIL_TEST_PLAIN;
    expect(smtpOptions(google, 'x')).toMatchObject({ secure: false, requireTLS: true, ignoreTLS: false, auth: { user: 'loja@gmail.com', pass: 'x' } });
    expect(smtpOptions({ ...google, smtp_port: 465 }, 'x')).toMatchObject({ secure: true, requireTLS: false });
    expect(imapOptions(google, 'x')).toMatchObject({ secure: true, doSTARTTLS: false, logger: false });
    expect(imapOptions({ ...google, imap_port: 143 }, 'x')).toMatchObject({ secure: false, doSTARTTLS: true });
  });

  it('o modo sem TLS do teste não vale em produção', () => {
    process.env.MAIL_TEST_PLAIN = '1';
    process.env.NODE_ENV = 'production';
    expect(smtpOptions(google, 'x')).toMatchObject({ requireTLS: true, ignoreTLS: false });
    expect(imapOptions({ ...google, imap_port: 143 }, 'x')).toMatchObject({ doSTARTTLS: true });
  });

  it('separa senha recusada (FA625) de falha de conexão (FA626)', () => {
    expect(mailErrorCode({ code: 'EAUTH', responseCode: 535 })).toBe('FA625');
    expect(mailErrorCode({ authenticationFailed: true })).toBe('FA625');
    expect(mailErrorCode({ serverResponseCode: 'AUTHENTICATIONFAILED' })).toBe('FA625');
    expect(mailErrorCode({ code: 'ECONNREFUSED' })).toBe('FA626');
    expect(mailErrorCode(null)).toBe('FA626');
  });
});
