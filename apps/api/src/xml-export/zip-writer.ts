import { open, type FileHandle } from 'node:fs/promises';
import { crc32, deflateRawSync } from 'node:zlib';

/** ZIP clássico (sem ZIP64): até 65.535 arquivos e 4 GB. Quem usa divide em partes antes disso. */
export const ZIP_MAX_ENTRIES = 60_000;
export const ZIP_MAX_BYTES = 3_500 * 1024 * 1024;

interface Entry {
  name: Buffer;
  crc: number;
  packed: number;
  size: number;
  offset: number;
}

/** Data e hora no formato do ZIP (MS-DOS), em UTC. */
function dosTime(date: Date): { time: number; day: number } {
  return {
    time: (date.getUTCHours() << 11) | (date.getUTCMinutes() << 5) | (date.getUTCSeconds() >> 1),
    day: ((Math.max(date.getUTCFullYear(), 1980) - 1980) << 9) | ((date.getUTCMonth() + 1) << 5) | date.getUTCDate(),
  };
}

/**
 * Grava um ZIP direto no disco, um arquivo de cada vez (nada fica inteiro na memória). Os nomes vão
 * em UTF-8. Use add() para cada arquivo e close() no fim, que grava o índice.
 */
export class ZipWriter {
  private readonly entries: Entry[] = [];
  private offset = 0;
  private readonly stamp = dosTime(new Date());

  private constructor(private readonly handle: FileHandle) {}

  static async create(path: string): Promise<ZipWriter> {
    return new ZipWriter(await open(path, 'w'));
  }

  get count(): number {
    return this.entries.length;
  }

  /** Tamanho que o arquivo teria se fosse fechado agora. */
  get bytes(): number {
    return this.offset + this.entries.reduce((sum, entry) => sum + 46 + entry.name.length, 0) + 22;
  }

  /** Quanto o arquivo cresce com mais este conteúdo, no pior caso (sem compressão nenhuma). */
  static cost(name: string, size: number): number {
    return 30 + 46 + 2 * Buffer.byteLength(name, 'utf8') + size + 64;
  }

  async add(name: string, content: Buffer): Promise<void> {
    if (this.entries.length >= ZIP_MAX_ENTRIES) throw new Error('ZIP cheio.');
    const file = Buffer.from(name, 'utf8');
    const deflated = deflateRawSync(content, { level: 6 });
    // Conteúdo que não comprime vai como está.
    const stored = deflated.length >= content.length;
    const data = stored ? content : deflated;
    const crc = crc32(content);
    const head = Buffer.alloc(30);
    head.writeUInt32LE(0x04034b50, 0);
    head.writeUInt16LE(20, 4);
    head.writeUInt16LE(0x0800, 6);
    head.writeUInt16LE(stored ? 0 : 8, 8);
    head.writeUInt16LE(this.stamp.time, 10);
    head.writeUInt16LE(this.stamp.day, 12);
    head.writeUInt32LE(crc, 14);
    head.writeUInt32LE(data.length, 18);
    head.writeUInt32LE(content.length, 22);
    head.writeUInt16LE(file.length, 26);
    await this.handle.writev([head, file, data]);
    this.entries.push({ name: file, crc, packed: data.length, size: content.length, offset: this.offset });
    this.offset += 30 + file.length + data.length;
  }

  /** Grava o índice e fecha. Devolve o tamanho final. */
  async close(): Promise<number> {
    const parts: Buffer[] = [];
    let directory = 0;
    for (const entry of this.entries) {
      const head = Buffer.alloc(46);
      head.writeUInt32LE(0x02014b50, 0);
      head.writeUInt16LE(20, 4);
      head.writeUInt16LE(20, 6);
      head.writeUInt16LE(0x0800, 8);
      head.writeUInt16LE(entry.packed === entry.size ? 0 : 8, 10);
      head.writeUInt16LE(this.stamp.time, 12);
      head.writeUInt16LE(this.stamp.day, 14);
      head.writeUInt32LE(entry.crc, 16);
      head.writeUInt32LE(entry.packed, 20);
      head.writeUInt32LE(entry.size, 24);
      head.writeUInt16LE(entry.name.length, 28);
      head.writeUInt32LE(entry.offset, 42);
      parts.push(head, entry.name);
      directory += 46 + entry.name.length;
    }
    const end = Buffer.alloc(22);
    end.writeUInt32LE(0x06054b50, 0);
    end.writeUInt16LE(this.entries.length, 8);
    end.writeUInt16LE(this.entries.length, 10);
    end.writeUInt32LE(directory, 12);
    end.writeUInt32LE(this.offset, 16);
    parts.push(end);
    try {
      // Em blocos: o índice de dezenas de milhares de arquivos passa do limite de uma gravação só.
      for (let i = 0; i < parts.length; i += 512) await this.handle.writev(parts.slice(i, i + 512));
    } finally {
      await this.handle.close();
    }
    return this.offset + directory + 22;
  }

  /** Fecha sem terminar (falha no meio): o arquivo fica inválido e deve ser apagado. */
  async abort(): Promise<void> {
    await this.handle.close().catch(() => undefined);
  }
}
