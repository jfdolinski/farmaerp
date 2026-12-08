import { ImapFlow, ImapFlowOptions, MailboxLockObject, MessageStructureObject } from 'imapflow';

/** Anexo que pode trazer XML de nota: o próprio XML ou um arquivo compactado. */
export interface MailAttachment {
  part: string;
  name: string;
  size: number;
  kind: 'xml' | 'archive';
}

/** Anexo que as faturas de despesa guardam além do XML: PDF (boleto, conta) ou imagem. */
export interface MailDocument {
  part: string;
  name: string;
  size: number;
  kind: 'pdf' | 'image';
  /** Tipo do conteúdo, já conferido contra os aceitos. */
  type: string;
}

export interface MailMessage {
  uid: number;
  receivedAt: Date | null;
  attachments: MailAttachment[];
  /** Endereço de quem mandou (em minúsculas), para as faturas de despesa. Pode ser forjado. */
  from?: string | null;
  documents?: MailDocument[];
}

/**
 * A caixa de entrada como a rotina usa. Fica atrás desta interface para os testes usarem uma caixa
 * em memória; a de verdade é o IMAP (imapflow). Nada aqui marca mensagem como lida, a não ser markSeen.
 */
export interface Mailbox {
  open(): Promise<{ uidValidity: string; uidNext: number }>;
  /** UIDs depois de lastUid; sem lastUid, os recebidos desde a data. Em ordem crescente. */
  uidsAfter(lastUid: number | null, since: Date): Promise<number[]>;
  messages(uids: number[]): Promise<MailMessage[]>;
  /** O anexo já decodificado, ou null se passar de maxBytes ou não existir. */
  download(uid: number, part: string, maxBytes: number): Promise<Buffer | null>;
  markSeen(uid: number): Promise<void>;
  close(): Promise<void>;
}

const ARCHIVE_NAME = /\.(zip|7z|rar|tar|tgz|tbz2?|gz|bz2)$/i;
const ARCHIVE_TYPES = new Set([
  'application/zip', 'application/x-zip-compressed', 'application/x-7z-compressed', 'application/x-rar-compressed',
  'application/vnd.rar', 'application/x-tar', 'application/gzip', 'application/x-gzip', 'application/x-bzip2',
]);
const XML_TYPES = new Set(['application/xml', 'text/xml']);

/** Os anexos de XML ou compactados da estrutura da mensagem (pelo nome ou pelo tipo). */
export function attachmentsOf(structure: MessageStructureObject | undefined): MailAttachment[] {
  const found: MailAttachment[] = [];
  const walk = (node: MessageStructureObject | undefined) => {
    if (!node) return;
    if (node.childNodes?.length) {
      for (const childNode of node.childNodes) walk(childNode);
      return;
    }
    const name = (node.dispositionParameters?.filename ?? node.parameters?.name ?? '').trim();
    const type = (node.type ?? '').toLowerCase();
    const kind = /\.xml$/i.test(name) || (XML_TYPES.has(type) && name !== '')
      ? 'xml'
      : ARCHIVE_NAME.test(name) || ARCHIVE_TYPES.has(type)
        ? 'archive'
        : null;
    if (kind) found.push({ part: node.part ?? '1', name: name || `anexo-${node.part ?? '1'}`, size: node.size ?? 0, kind });
  };
  walk(structure);
  return found;
}

const IMAGE_TYPES: Record<string, string> = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', webp: 'image/webp' };

/** Os anexos em PDF ou imagem da mensagem (pelo nome ou pelo tipo). */
export function documentsOf(structure: MessageStructureObject | undefined): MailDocument[] {
  const found: MailDocument[] = [];
  const walk = (node: MessageStructureObject | undefined) => {
    if (!node) return;
    if (node.childNodes?.length) {
      for (const childNode of node.childNodes) walk(childNode);
      return;
    }
    const name = (node.dispositionParameters?.filename ?? node.parameters?.name ?? '').trim();
    const type = (node.type ?? '').toLowerCase();
    const extension = /\.([a-z0-9]+)$/i.exec(name)?.[1]?.toLowerCase() ?? '';
    const part = node.part ?? '1';
    if (extension === 'pdf' || type === 'application/pdf') {
      found.push({ part, name: name || `anexo-${part}.pdf`, size: node.size ?? 0, kind: 'pdf', type: 'application/pdf' });
    } else if (name !== '' && (IMAGE_TYPES[extension] || Object.values(IMAGE_TYPES).includes(type))) {
      // Imagem sem nome é assinatura ou enfeite do corpo do e-mail: não é anexo.
      found.push({ part, name, size: node.size ?? 0, kind: 'image', type: IMAGE_TYPES[extension] ?? type });
    }
  };
  walk(structure);
  return found;
}

async function readLimited(stream: NodeJS.ReadableStream, maxBytes: number): Promise<Buffer | null> {
  const chunks: Buffer[] = [];
  let total = 0;
  for await (const chunk of stream) {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk as string);
    total += buffer.length;
    if (total > maxBytes) return null;
    chunks.push(buffer);
  }
  return Buffer.concat(chunks);
}

/** A caixa de entrada pelo IMAP. Lê a estrutura de todas e só depois baixa (nada dentro do fetch). */
export async function openImapMailbox(options: ImapFlowOptions): Promise<Mailbox> {
  const client = new ImapFlow(options);
  // Erro da conexão depois de aberta não derruba a API: a chamada em andamento falha sozinha.
  client.on('error', () => undefined);
  let lock: MailboxLockObject | null = null;
  return {
    async open() {
      await client.connect();
      lock = await client.getMailboxLock('INBOX');
      const mailbox = client.mailbox;
      if (!mailbox) throw new Error('caixa de entrada não abriu');
      return { uidValidity: String(mailbox.uidValidity), uidNext: mailbox.uidNext };
    },
    async uidsAfter(lastUid, since) {
      const found = lastUid === null
        ? await client.search({ since }, { uid: true })
        : await client.search({ uid: `${lastUid + 1}:*` }, { uid: true });
      // "n:*" sempre devolve a última mensagem, mesmo com UID menor: filtra aqui.
      return (found || []).filter((uid) => lastUid === null || uid > lastUid).sort((x, y) => x - y);
    },
    async messages(uids) {
      if (uids.length === 0) return [];
      const rows = await client.fetchAll(uids.join(','), { uid: true, internalDate: true, bodyStructure: true, envelope: true }, { uid: true });
      return rows
        .map((row) => ({
          uid: row.uid,
          receivedAt: row.internalDate ? new Date(row.internalDate) : null,
          attachments: attachmentsOf(row.bodyStructure),
          from: row.envelope?.from?.[0]?.address?.trim().toLowerCase() || null,
          documents: documentsOf(row.bodyStructure),
        }))
        .sort((x, y) => x.uid - y.uid);
    },
    async download(uid, part, maxBytes) {
      const result = await client.download(String(uid), part, { uid: true, maxBytes: maxBytes + 1 });
      if (!result.content) return null;
      return readLimited(result.content, maxBytes);
    },
    async markSeen(uid) {
      await client.messageFlagsAdd(String(uid), ['\\Seen'], { uid: true });
    },
    async close() {
      try {
        (lock as MailboxLockObject | null)?.release();
        await client.logout();
      } catch {
        client.close();
      }
    },
  };
}
