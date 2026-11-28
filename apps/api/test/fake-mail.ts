// Servidores de e-mail falsos (só locais, sem TLS) para os testes: SMTP com AUTH e IMAP com LOGIN.
// Nenhum servidor de verdade (Google ou outro) é chamado nos testes.
import { createServer, Server, Socket } from 'node:net';

export interface FakeAccount {
  user: string;
  pass: string;
}

export interface FakeSmtp {
  server: Server;
  messages: { from: string; to: string[]; data: string }[];
  logins: string[];
}

/** SMTP falso: aceita só o usuário e a senha combinados (AUTH PLAIN ou LOGIN) e guarda as mensagens. */
export function fakeSmtp(account: FakeAccount): FakeSmtp {
  const messages: FakeSmtp['messages'] = [];
  const logins: string[] = [];
  const server = createServer((socket: Socket) => {
    let buffer = '';
    let inData = false;
    let data = '';
    let from = '';
    let to: string[] = [];
    let authed = false;
    let loginStep: 'user' | 'pass' | null = null;
    let loginUser = '';
    socket.write('220 smtp-falso ESMTP\r\n');
    socket.on('data', (chunk: Buffer) => {
      buffer += chunk.toString('utf8');
      let index: number;
      while ((index = buffer.indexOf('\r\n')) >= 0) {
        const line = buffer.slice(0, index);
        buffer = buffer.slice(index + 2);
        if (inData) {
          if (line === '.') {
            inData = false;
            messages.push({ from, to, data });
            socket.write('250 OK\r\n');
          } else {
            data += `${line}\n`;
          }
          continue;
        }
        if (loginStep === 'user') {
          loginUser = Buffer.from(line, 'base64').toString('utf8');
          loginStep = 'pass';
          socket.write('334 UGFzc3dvcmQ6\r\n');
          continue;
        }
        if (loginStep === 'pass') {
          loginStep = null;
          const pass = Buffer.from(line, 'base64').toString('utf8');
          authed = loginUser === account.user && pass === account.pass;
          logins.push(loginUser);
          socket.write(authed ? '235 OK\r\n' : '535 5.7.8 Username and Password not accepted\r\n');
          continue;
        }
        const command = line.toUpperCase();
        if (command.startsWith('EHLO')) socket.write('250-smtp-falso\r\n250 AUTH PLAIN LOGIN\r\n');
        else if (command.startsWith('HELO')) socket.write('250 smtp-falso\r\n');
        else if (command.startsWith('AUTH PLAIN')) {
          const [, user, pass] = Buffer.from(line.slice(11).trim(), 'base64').toString('utf8').split('\0');
          authed = user === account.user && pass === account.pass;
          logins.push(user);
          socket.write(authed ? '235 OK\r\n' : '535 5.7.8 Username and Password not accepted\r\n');
        } else if (command === 'AUTH LOGIN') {
          loginStep = 'user';
          socket.write('334 VXNlcm5hbWU6\r\n');
        } else if (command.startsWith('MAIL FROM')) {
          if (!authed) socket.write('530 Authentication required\r\n');
          else {
            from = line;
            to = [];
            data = '';
            socket.write('250 OK\r\n');
          }
        } else if (command.startsWith('RCPT TO')) {
          to.push(line);
          socket.write('250 OK\r\n');
        } else if (command === 'DATA') {
          inData = true;
          socket.write('354 Go\r\n');
        } else if (command === 'QUIT') {
          socket.end('221 Bye\r\n');
        } else socket.write('250 OK\r\n');
      }
    });
    socket.on('error', () => undefined);
  });
  return { server, messages, logins };
}

/** Mensagem guardada na caixa falsa: texto completo (RFC 822) e se já foi lida. */
export interface FakeMessage {
  uid: number;
  raw: string;
  seen: boolean;
}

export interface FakeImap {
  server: Server;
  logins: string[];
  mailbox: FakeMessage[];
}

/** IMAP falso: greeting, CAPABILITY, LOGIN (só a conta combinada), LOGOUT; os demais comandos respondem OK. */
export function fakeImap(account: FakeAccount): FakeImap {
  const logins: string[] = [];
  const mailbox: FakeMessage[] = [];
  const server = createServer((socket: Socket) => {
    let buffer = '';
    socket.write('* OK [CAPABILITY IMAP4rev1] imap-falso pronto\r\n');
    socket.on('data', (chunk: Buffer) => {
      buffer += chunk.toString('utf8');
      let index: number;
      while ((index = buffer.indexOf('\r\n')) >= 0) {
        const line = buffer.slice(0, index);
        buffer = buffer.slice(index + 2);
        const [tag, rawCommand = ''] = line.split(' ', 2);
        const command = rawCommand.toUpperCase();
        if (command === 'CAPABILITY') {
          socket.write(`* CAPABILITY IMAP4rev1\r\n${tag} OK CAPABILITY completed\r\n`);
        } else if (command === 'LOGIN') {
          const args = [...line.slice(tag.length + 7).matchAll(/"((?:[^"\\]|\\.)*)"|(\S+)/g)].map((m) => (m[1] ?? m[2]).replace(/\\(.)/g, '$1'));
          const [user, pass] = args;
          logins.push(user);
          if (user === account.user && pass === account.pass) socket.write(`${tag} OK [CAPABILITY IMAP4rev1] LOGIN completed\r\n`);
          else socket.write(`${tag} NO [AUTHENTICATIONFAILED] Invalid credentials\r\n`);
        } else if (command === 'LOGOUT') {
          socket.end(`* BYE imap-falso\r\n${tag} OK LOGOUT completed\r\n`);
        } else {
          socket.write(`${tag} OK ${command} completed\r\n`);
        }
      }
    });
    socket.on('error', () => undefined);
  });
  return { server, logins, mailbox };
}

export async function listen(server: Server): Promise<number> {
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  return (server.address() as { port: number }).port;
}

export const close = (server: Server) => new Promise((resolve) => server.close(resolve));
