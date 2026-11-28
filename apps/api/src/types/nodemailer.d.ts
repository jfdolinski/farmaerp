// Tipos mínimos do nodemailer (o pacote não traz os dele): só o que a central usa.
declare module 'nodemailer' {
  export interface MailAttachment {
    filename: string;
    content: Buffer;
    contentType?: string;
  }

  export interface MailOptions {
    from: string;
    to: string;
    subject: string;
    text: string;
    attachments?: MailAttachment[];
  }

  export interface Transporter {
    sendMail(options: MailOptions): Promise<{ messageId: string }>;
    verify(): Promise<true>;
    close(): void;
  }

  export interface TransportOptions {
    host: string;
    port: number;
    secure: boolean;
    auth?: { user: string; pass: string };
    ignoreTLS?: boolean;
    requireTLS?: boolean;
    tls?: { servername?: string };
    connectionTimeout?: number;
    greetingTimeout?: number;
    socketTimeout?: number;
  }

  export function createTransport(options: TransportOptions): Transporter;

  const nodemailer: { createTransport: typeof createTransport };
  export default nodemailer;
}
