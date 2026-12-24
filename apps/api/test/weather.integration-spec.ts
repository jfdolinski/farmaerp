// Clima por filial contra o banco real e um INMET falso: a rotina busca estações e dias, grava pelo
// banco e o painel devolve o clima do período. Nada sai para o INMET de verdade.
import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { createServer, Server } from 'node:http';
import { AddressInfo } from 'node:net';
import { randomInt } from 'node:crypto';
import { crc32 } from 'node:zlib';
import pg from 'pg';
import request from 'supertest';
import { App } from 'supertest/types.js';
import { AppModule } from './../src/app.module.js';
import { WeatherService } from './../src/weather/weather.service.js';

const PASSWORD = 'farmaerp-dev-123';
const ADMIN = 'admin@farmaerp.test';
const CENTRO = '019a0000-0000-7000-8000-000000000005';
const TOKEN = 'token-de-teste';

type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

/** ZIP sem compressão, só para o teste: cabeçalho local de cada arquivo, diretório central e fim. */
function zipOf(files: Record<string, string>): Buffer {
  const locals: Buffer[] = [];
  const central: Buffer[] = [];
  let offset = 0;
  for (const [name, text] of Object.entries(files)) {
    const data = Buffer.from(text, 'latin1');
    const file = Buffer.from(name, 'utf8');
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt32LE(crc32(data), 14);
    local.writeUInt32LE(data.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(file.length, 26);
    const head = Buffer.alloc(46);
    head.writeUInt32LE(0x02014b50, 0);
    head.writeUInt16LE(20, 4);
    head.writeUInt16LE(20, 6);
    head.writeUInt32LE(crc32(data), 16);
    head.writeUInt32LE(data.length, 20);
    head.writeUInt32LE(data.length, 24);
    head.writeUInt16LE(file.length, 28);
    head.writeUInt32LE(offset, 42);
    locals.push(local, file, data);
    central.push(head, file);
    offset += 30 + file.length + data.length;
  }
  const directory = Buffer.concat(central);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(Object.keys(files).length, 8);
  end.writeUInt16LE(Object.keys(files).length, 10);
  end.writeUInt32LE(directory.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, directory, end]);
}

describe('clima por filial contra o banco real', () => {
  let app: INestApplication<App>;
  let inmet: Server;
  let pool: pg.Pool;
  let session: string;
  let service: WeatherService;
  let before: Json;
  let today: string;
  const asked: string[] = [];
  let refuse = false;
  /** Pacote anual servido pelo portal falso: null responde 404. */
  let archive: { year: number; etag: string; zip: Buffer } | null = null;
  const ip = () => `10.${randomInt(255)}.${randomInt(255)}.${randomInt(255)}`;
  const get = (path: string) => request(app.getHttpServer()).get(path).set('X-Forwarded-For', ip()).set('Authorization', `Bearer ${session}`);
  const day = (back: number) => {
    const d = new Date(`${today}T12:00:00Z`);
    d.setUTCDate(d.getUTCDate() - back);
    return d.toISOString().slice(0, 10);
  };
  // Estações no meio do Atlântico: perto só da filial do teste.
  const station = (code: string, latitude: number, status = 'Operante') => ({
    CD_ESTACAO: code, DC_NOME: `Teste ${code}`, SG_ESTADO: 'PR', CD_SITUACAO: status, VL_LATITUDE: String(latitude), VL_LONGITUDE: '-21.0', DT_FIM_OPERACAO: null,
  });
  const stations = [
    station('W001', -41.045), // 5 km
    station('W002', -41.18), // 20 km
    station('W003', -41.54), // 60 km
    station('W004', -41.01, 'Pane'),
    ...Array.from({ length: 56 }, (_, i) => station(`W1${String(i).padStart(2, '0')}`, 20 + i * 0.5)),
  ];

  beforeAll(async () => {
    inmet = createServer((req, res) => {
      const path = req.url ?? '';
      asked.push(path);
      const json = (status: number, body: unknown) => {
        res.writeHead(status, { 'Content-Type': 'application/json' });
        res.end(body === null ? '' : JSON.stringify(body));
      };
      if (path === '/estacoes/T') return json(200, stations);
      const pack = /^\/uploads\/dadoshistoricos\/(\d{4})\.zip$/.exec(path);
      if (pack) {
        asked[asked.length - 1] = `${req.method} ${path}`;
        if (!archive || Number(pack[1]) !== archive.year) return json(404, { message: 'não encontrado' });
        res.writeHead(200, { 'Content-Type': 'application/zip', 'Content-Length': archive.zip.length, ETag: archive.etag });
        return res.end(req.method === 'HEAD' ? undefined : archive.zip);
      }
      if (refuse) return json(403, { message: 'Token inválido' });
      const match = /^\/token\/estacao\/diaria\/(\d{4}-\d{2}-\d{2})\/(\d{4}-\d{2}-\d{2})\/(W\d{3})\/token-de-teste$/.exec(path);
      if (!match) return json(404, { message: 'não encontrado' });
      if (match[3] === 'W001') {
        return json(200, [
          { CD_ESTACAO: 'W001', DT_MEDICAO: day(2), CHUVA: '22.4', TEMP_MIN: '16.2', TEMP_MED: '20.1', TEMP_MAX: '25.9' },
          { CD_ESTACAO: 'W001', DT_MEDICAO: day(1), CHUVA: null, TEMP_MIN: null, TEMP_MED: null, TEMP_MAX: null },
        ]);
      }
      // A segunda estação está fora do ar; a terceira não tem dado no período.
      if (match[3] === 'W002') return json(500, { message: 'erro' });
      return json(204, null);
    });
    await new Promise<void>((resolve) => inmet.listen(0, '127.0.0.1', resolve));

    pool = new pg.Pool({
      host: process.env.DB_HOST ?? '127.0.0.1', port: Number(process.env.DB_PORT ?? 5432), user: 'farmaerp_migrator',
      password: process.env.FARMAERP_MIGRATOR_PASSWORD, database: process.env.DB_NAME, max: 1,
    });
    today = (await pool.query<{ d: string }>("SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date::text AS d")).rows[0].d;
    before = (await pool.query('SELECT latitude, longitude, attendance_radius_m FROM branch WHERE id = $1', [CENTRO])).rows[0] as Json;
    await pool.query('UPDATE branch SET latitude = -41, longitude = -21, attendance_radius_m = 100 WHERE id = $1', [CENTRO]);

    const moduleFixture = await Test.createTestingModule({ imports: [AppModule] }).compile();
    moduleFixture.useLogger(false);
    app = moduleFixture.createNestApplication();
    app.getHttpAdapter().getInstance().set('trust proxy', 1);
    await app.init();
    session = ((await request(app.getHttpServer()).post('/auth/login').set('X-Forwarded-For', ip())
      .send({ email: ADMIN, password: PASSWORD }).expect(200)).body as Json).token as string;
    service = app.get(WeatherService);
    service.baseUrl = `http://127.0.0.1:${(inmet.address() as AddressInfo).port}`;
    service.archiveBaseUrl = service.baseUrl;
    service.token = TOKEN;
    service.pauseMs = 0;
  });

  afterAll(async () => {
    await pool.query('UPDATE branch SET latitude = $2, longitude = $3, attendance_radius_m = $4 WHERE id = $1',
      [CENTRO, before.latitude, before.longitude, before.attendance_radius_m]);
    await pool.end();
    await app.close();
    await new Promise((resolve) => inmet.close(resolve));
  });

  it('sem sessão, responde 401; período inválido, 422', async () => {
    await request(app.getHttpServer()).get(`/admin/dashboard/weather?from=${day(5)}&to=${today}`).set('X-Forwarded-For', ip()).expect(401);
    expect(((await get('/admin/dashboard/weather?from=ontem&to=hoje').expect(422)).body as Json).code).toBe('FA005');
    expect(((await get(`/admin/dashboard/weather?from=${today}&to=${day(5)}`).expect(422)).body as Json).code).toBe('FA005');
    expect(((await get(`/admin/dashboard/weather?from=${day(5)}&to=${today}&branch=x`).expect(422)).body as Json).code).toBe('FA005');
  });

  it('a rotina busca as estações e os dias que faltam, com o token, e segue quando uma estação falha', async () => {
    const result = await service.tick();
    // 60 estações novas e 1 dia com medida; a estação fora do ar conta como recusada.
    expect(result).toMatchObject({ read: 1, failed: 1 });
    expect(result!.changed).toBeGreaterThanOrEqual(1);
    const daily = asked.filter((p) => p.startsWith('/token/estacao/diaria/'));
    // 90 dias até ontem; a estação que falha é tentada 3 vezes; a que está em pane não é pedida.
    expect(daily.filter((p) => p.includes('/W001/'))).toEqual([`/token/estacao/diaria/${day(90)}/${day(1)}/W001/${TOKEN}`]);
    expect(daily.filter((p) => p.includes('/W002/'))).toHaveLength(3);
    expect(daily.filter((p) => p.includes('/W003/'))).toHaveLength(1);
    expect(daily.some((p) => p.includes('/W004/'))).toBe(false);

    const body = (await get(`/admin/dashboard/weather?from=${day(5)}&to=${today}&branch=${CENTRO}`).expect(200)).body as Json;
    expect(body.days).toEqual([{ day: day(2), rain_mm: 22.4, temp_min: 16.2, temp_avg: 20.1, temp_max: 25.9, branches: 1 }]);
    expect(body.sources).toEqual([expect.objectContaining({ branch_id: CENTRO, station: 'TESTE W001', state: 'PR', distance_km: 5 })]);
    expect(body.missing).toEqual([]);
  });

  it('clima e vendas: sem histórico bastante, responde vazio; filtro inválido, 422', async () => {
    await request(app.getHttpServer()).get('/admin/dashboard/weather-sales').set('X-Forwarded-For', ip()).expect(401);
    const body = (await get(`/admin/dashboard/weather-sales?branch=${CENTRO}`).expect(200)).body as Json;
    expect(body).toMatchObject({ enough: false, rain: [], temp: [], categories: [] });
    expect(((await get('/admin/dashboard/weather-sales?origin=outra').expect(422)).body as Json).code).toBe('FA005');
  });

  it('na segunda rodada pede só do último dia gravado menos 2', async () => {
    asked.length = 0;
    await service.tick();
    expect(asked.filter((p) => p.includes('/W001/'))).toEqual([`/token/estacao/diaria/${day(4)}/${day(1)}/W001/${TOKEN}`]);
  });

  it('token recusado: para na primeira estação e conta todas como recusadas', async () => {
    asked.length = 0;
    refuse = true;
    const result = await service.tick();
    refuse = false;
    expect(result).toMatchObject({ read: 0, failed: 3 });
    expect(asked.filter((p) => p.startsWith('/token/'))).toHaveLength(1);
  });

  it('sem token, lê o histórico do pacote anual aberto e só baixa de novo quando o pacote muda', async () => {
    const year = Number(day(9).slice(0, 4));
    const hours = (date: string, rain: string) => Array.from({ length: 24 }, (_, h) =>
      // 03h UTC é a meia-noite do Brasil: as 3 primeiras horas da data ainda são do dia anterior.
      `${date.replaceAll('-', '/')};${String(h).padStart(2, '0')}00 UTC;${h === 15 ? rain : '0'};910,7;${h === 18 ? '27,5' : '20'};18;${h === 18 ? '29,3' : '20,5'};${h === 9 ? '13,1' : '19,5'};`);
    const csv = ['REGIAO:;S', 'UF:;PR', 'ESTACAO:;TESTE W003', 'CODIGO (WMO):;W003', 'LATITUDE:;-41,54', 'LONGITUDE:;-21', 'ALTITUDE:;900', 'DATA DE FUNDACAO:;28/01/03',
      'Data;Hora UTC;PRECIPITAÇÃO TOTAL, HORÁRIO (mm);PRESSAO ATMOSFERICA AO NIVEL DA ESTACAO, HORARIA (mB);TEMPERATURA DO AR - BULBO SECO, HORARIA (°C);TEMPERATURA DO PONTO DE ORVALHO (°C);TEMPERATURA MÁXIMA NA HORA ANT. (AUT) (°C);TEMPERATURA MÍNIMA NA HORA ANT. (AUT) (°C);',
      ...hours(day(9), '31,2'), ...hours(day(8), '0'), ''].join('\r\n');
    archive = {
      year, etag: `"v-${randomInt(1_000_000_000)}"`,
      zip: zipOf({ [`INMET_S_PR_W003_TESTE W003_01-01-${year}_A_30-11-${year}.CSV`]: csv, [`INMET_S_PR_ZZ99_OUTRA_01-01-${year}_A_30-11-${year}.CSV`]: 'não é lido' }),
    };
    service.token = null;
    asked.length = 0;
    try {
      const result = await service.tick();
      // Dois dias lidos do pacote (o primeiro com 24 horas, o segundo com 21; a véspera, só com 3, é pulada); a API não é chamada.
      expect(result).toMatchObject({ read: 2, failed: 0 });
      expect(asked.filter((p) => p.startsWith('/token/'))).toEqual([]);
      expect(asked.filter((p) => p.includes(`/${year}.zip`))).toEqual([`HEAD /uploads/dadoshistoricos/${year}.zip`, `GET /uploads/dadoshistoricos/${year}.zip`]);
      const body = (await get(`/admin/dashboard/weather?from=${day(9)}&to=${day(8)}&branch=${CENTRO}`).expect(200)).body as Json;
      expect(body.days).toEqual([
        { day: day(9), rain_mm: 31.2, temp_min: 13.1, temp_avg: 20.3, temp_max: 29.3, branches: 1 },
        { day: day(8), rain_mm: 0, temp_min: 13.1, temp_avg: 20.4, temp_max: 29.3, branches: 1 },
      ]);

      // Mesma versão: só pergunta ao portal, não baixa.
      asked.length = 0;
      expect(await service.tick()).toMatchObject({ read: 0, failed: 0 });
      expect(asked.filter((p) => p.includes(`/${year}.zip`))).toEqual([`HEAD /uploads/dadoshistoricos/${year}.zip`]);

      // Pacote republicado: baixa de novo.
      archive = { ...archive, etag: `"v-${randomInt(1_000_000_000)}"` };
      asked.length = 0;
      expect(await service.tick()).toMatchObject({ read: 2, failed: 0 });
      expect(asked.filter((p) => p.startsWith('GET /uploads/'))).toHaveLength(1);
    } finally {
      archive = null;
      service.token = TOKEN;
    }
  });

  it('token errado respondido como "CHAVE INVÁLIDA!" com status 200 conta como recusa', async () => {
    const wrong = createServer((req, res) => {
      if (req.url === '/estacoes/T') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        return res.end(JSON.stringify(stations));
      }
      if ((req.url ?? '').startsWith('/uploads/')) return res.writeHead(404).end();
      asked.push(req.url ?? '');
      res.writeHead(200, { 'Content-Type': 'text/html' });
      return res.end('CHAVE INVÁLIDA!');
    });
    await new Promise<void>((resolve) => wrong.listen(0, '127.0.0.1', resolve));
    const real = service.baseUrl;
    service.baseUrl = service.archiveBaseUrl = `http://127.0.0.1:${(wrong.address() as AddressInfo).port}`;
    asked.length = 0;
    try {
      expect(await service.tick()).toMatchObject({ read: 0, failed: 3 });
      expect(asked).toHaveLength(1);
    } finally {
      service.baseUrl = service.archiveBaseUrl = real;
      await new Promise((resolve) => wrong.close(resolve));
    }
  });
});
