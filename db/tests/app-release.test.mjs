import { randomBytes, randomInt } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { appPool, closePools, createFixtures, hasCode, ownerPool, setTerminal, setUser } from './helpers.mjs';

// Versões do PDV: envio pelo CI, liberação gradual pelo administrador da plataforma, anel de cada
// terminal e o que o terminal fez com a versão.

let a;
let b;
let platform;
const signature = () => `${randomBytes(64).toString('base64').slice(0, 86)}==`;
const sha = () => randomBytes(32).toString('hex');
// Versões únicas por execução (o banco de teste não é zerado entre execuções).
const major = randomInt(100, 9000);
const v = (patch) => `${major}.0.${patch}`;

async function run(setup, sql, params = []) {
  const client = await appPool.connect();
  try {
    await client.query('BEGIN');
    await setup(client);
    const { rows } = await client.query(sql, params);
    await client.query('COMMIT');
    return rows;
  } catch (error) {
    await client.query('ROLLBACK');
    throw error;
  } finally {
    client.release();
  }
}
const asUser = (user, sql, params) => run((c) => setUser(c, user.id), sql, params);
const asWorker = (sql, params) => run((c) => c.query("SELECT set_config('app.user_id', '', true), set_config('app.worker', 'release', true)"), sql, params);
const asTerminal = (terminal, sql, params) => run((c) => setTerminal(c, terminal.id), sql, params);
const publish = (version, extra = {}) => asWorker('SELECT app.register_release($1::jsonb) AS id', [JSON.stringify({
  app: 'pdv', platform: 'windows', version, fileName: `Suri-PDV-Setup-${version}.exe`, size: 1234, sha256: sha(), signature: signature(),
  notes: 'Teste', ...extra,
})]).then((r) => r[0].id);
const check = (terminal, current = v(0)) => asTerminal(terminal, 'SELECT app.terminal_update_check($1, $2) AS r', ['windows', current]).then((r) => r[0].r);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  platform = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Plataforma ${randomBytes(3).toString('hex')}`])).rows[0];
  await ownerPool.query('INSERT INTO platform_admin (user_id) VALUES ($1)', [platform.id]);
});
afterAll(closePools);

describe('versões do PDV', () => {
  it('só o envio do CI registra; versão repetida ou fora do formato é recusada', async () => {
    await expect(asUser(a.admin, 'SELECT app.register_release($1::jsonb)', [JSON.stringify({ app: 'pdv' })])).rejects.toSatisfy(hasCode('FA002'));
    await expect(run(async () => {}, 'SELECT app.register_release($1::jsonb)', [JSON.stringify({ app: 'pdv' })])).rejects.toSatisfy(hasCode('FA002'));
    await publish(v(1));
    await expect(publish(v(1))).rejects.toSatisfy(hasCode('FA874'));
    await expect(publish(v(2), { sha256: 'abc' })).rejects.toSatisfy(hasCode('FA869'));
    await expect(publish('1.2', {})).rejects.toSatisfy(hasCode('FA869'));
    expect((await ownerPool.query("SELECT app.version_rank('1.2.10') > app.version_rank('1.2.9') AND app.version_rank('2.0.0') > app.version_rank('1.10.0') AND app.version_rank('1.0.0') > app.version_rank('0.99.99') AS ok")).rows[0].ok).toBe(true);
  });

  it('teste primeiro, depois a rede; retirada some; o terminal não recebe de novo a que desfez', async () => {
    const id = await publish(v(5));
    // Terminal da rede não vê a versão de teste.
    expect(await check(a.terminal1)).toBeNull();
    await expect(asUser(a.oneBranchUser, 'SELECT app.set_terminal_update_ring($1, $2)', [a.terminal1.id, 'test'])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(b.admin, 'SELECT app.set_terminal_update_ring($1, $2)', [a.terminal1.id, 'test'])).rejects.toSatisfy(hasCode('FA002'));
    await expect(asUser(a.admin, 'SELECT app.set_terminal_update_ring($1, $2)', [a.terminal1.id, 'beta'])).rejects.toSatisfy(hasCode('FA878'));
    await asUser(a.admin, 'SELECT app.set_terminal_update_ring($1, $2)', [a.terminal1.id, 'test']);
    const offered = await check(a.terminal1);
    expect(offered).toMatchObject({ id, version: v(5), fileName: `Suri-PDV-Setup-${v(5)}.exe`, size: 1234 });
    expect(await check(a.terminal1, v(5))).toBeNull();
    expect(await check(a.terminal1, v(6))).toBeNull();
    await expect(asTerminal(a.terminal2, 'SELECT app.terminal_release_file($1)', [id])).rejects.toSatisfy(hasCode('FA875'));
    expect((await asTerminal(a.terminal1, 'SELECT app.terminal_release_file($1) AS r', [id]))[0].r).toMatchObject({ version: v(5), size: 1234 });

    // Liberação: só o administrador da plataforma, e só para a frente.
    await expect(asUser(a.admin, 'SELECT app.set_release_status($1, $2)', [id, 'general'])).rejects.toSatisfy(hasCode('FA002'));
    await asUser(platform, 'SELECT app.set_release_status($1, $2)', [id, 'general']);
    await expect(asUser(platform, 'SELECT app.set_release_status($1, $2)', [id, 'test'])).rejects.toSatisfy(hasCode('FA877'));
    expect(await check(a.terminal2)).toMatchObject({ id });

    // O terminal 2 aplicou e precisou voltar: não recebe mais esta versão.
    await asTerminal(a.terminal2, 'SELECT app.record_terminal_update($1, $2, $3)', [id, 'downloaded', null]);
    await asTerminal(a.terminal2, 'SELECT app.record_terminal_update($1, $2, $3)', [id, 'rolled_back', 'Migração do banco local falhou']);
    expect(await check(a.terminal2)).toBeNull();
    await expect(asTerminal(a.terminal2, 'SELECT app.record_terminal_update($1, $2, $3)', [id, 'whatever', null])).rejects.toSatisfy(hasCode('FA869'));
    const monitor = await asUser(a.admin, 'SELECT * FROM v_terminal_monitor WHERE id = $1', [a.terminal2.id]);
    expect(monitor[0]).toMatchObject({ update_ring: 'general', last_update_status: 'rolled_back', last_update_version: v(5), last_update_detail: 'Migração do banco local falhou' });
    expect(await asUser(b.admin, 'SELECT * FROM v_terminal_update_event WHERE terminal_id = $1', [a.terminal2.id])).toEqual([]);

    const list = await asUser(platform, 'SELECT * FROM app.list_releases()');
    expect(list.find((r) => r.id === id)).toMatchObject({ status: 'general', rolled_back: 1, applied: 0 });
    await expect(asUser(a.admin, 'SELECT * FROM app.list_releases()')).rejects.toSatisfy(hasCode('FA002'));

    // A versão mais nova de teste aparece para o terminal de teste; retirada some.
    const newer = await publish(v(7));
    expect(await check(a.terminal1)).toMatchObject({ id: newer });
    expect(await check(a.terminal2)).toBeNull();
    await asUser(platform, 'SELECT app.set_release_status($1, $2)', [newer, 'withdrawn']);
    await expect(asUser(platform, 'SELECT app.set_release_status($1, $2)', [newer, 'general'])).rejects.toSatisfy(hasCode('FA877'));
    expect(await check(a.terminal1)).toMatchObject({ id });
    await expect(asTerminal(a.terminal1, 'SELECT app.terminal_release_file($1)', [newer])).rejects.toSatisfy(hasCode('FA875'));
    await expect(ownerPool.query('UPDATE app_release SET sha256 = $1 WHERE id = $2', [sha(), id])).rejects.toSatisfy(hasCode('FA104'));
  });

  it('instalador para computador novo: a liberada mais nova, do PDV no Windows, para quem cadastra terminal', async () => {
    const installer = (user) => asUser(user, 'SELECT app.pdv_installer_file() AS r').then((r) => r[0].r);
    const w = (patch) => `9998.${major}.${patch}`;
    const ids = [];
    const general = async (version, extra) => {
      const id = await publish(version, extra);
      ids.push(id);
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [id, 'general']);
      return id;
    };
    try {
      await general(w(9));
      await general(w(10));
      await general(w(11), { platform: 'linux' });
      await general(w(12), { app: 'customer_display', platform: 'android', fileName: 'suri-cliente.apk' });
      ids.push(await publish(w(13)));
      expect(await installer(a.admin)).toEqual({ app: 'pdv', platform: 'windows', version: w(10), fileName: `Suri-PDV-Setup-${w(10)}.exe`, size: 1234 });
      await expect(installer(a.oneBranchUser)).rejects.toSatisfy(hasCode('FA002'));
      await expect(run(async () => {}, 'SELECT app.pdv_installer_file()')).rejects.toSatisfy(hasCode('FA002'));
    } finally {
      for (const id of ids) await asUser(platform, 'SELECT app.set_release_status($1, $2)', [id, 'withdrawn']);
    }
    expect((await installer(a.admin))?.version).not.toBe(w(10));
  });

  it('PDV no Android: o tablet recebe o APK, o computador não; o número igual ao do Windows não mistura a contagem', async () => {
    const file = () => run(async () => {}, 'SELECT app.public_pdv_android_file() AS r').then((r) => r[0].r);
    const checkOn = (system) => asTerminal(a.terminal1, 'SELECT app.terminal_update_check($1, $2) AS r', [system, `9995.${major}.0`]).then((r) => r[0].r);
    const version = `9995.${major}.1`;
    const windows = await publish(version);
    const android = await publish(version, { platform: 'android', fileName: `Suri-PDV-${version}.apk` });
    try {
      expect((await file())?.version).not.toBe(version);
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [android, 'general']);
      expect(await file()).toMatchObject({ app: 'pdv', platform: 'android', version, fileName: `Suri-PDV-${version}.apk` });
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [windows, 'general']);
      expect(await checkOn('android')).toMatchObject({ id: android, platform: 'android' });
      expect(await checkOn('windows')).toMatchObject({ id: windows, platform: 'windows' });
      // Terminal sem o sistema conhecido conta como Windows.
      await ownerPool.query(
        `INSERT INTO terminal_status (terminal_id, app_version, last_seen_at) VALUES ($1, $2, now())
         ON CONFLICT (terminal_id) WHERE deleted_at IS NULL DO UPDATE SET app_version = EXCLUDED.app_version`, [a.terminal1.id, version]);
      const list = await asUser(platform, 'SELECT * FROM app.list_releases()');
      expect(list.find((r) => r.id === windows).terminals_on).toBe(1);
      expect(list.find((r) => r.id === android).terminals_on).toBe(0);
    } finally {
      for (const id of [windows, android]) await asUser(platform, 'SELECT app.set_release_status($1, $2)', [id, 'withdrawn']);
    }
    expect((await file())?.version).not.toBe(version);
  });

  it('Suri Equipe: só no Android; o arquivo público é a liberada mais nova do app do funcionário', async () => {
    const file = () => run(async () => {}, 'SELECT app.public_staff_app_file() AS r').then((r) => r[0].r);
    const w = (patch) => `9997.${major}.${patch}`;
    const staff = (version) => ({ app: 'staff', platform: 'android', fileName: `suri-equipe-${version}.apk` });
    await expect(publish(w(1), { app: 'staff', platform: 'windows' })).rejects.toThrow();
    const older = await publish(w(1), staff(w(1)));
    const newer = await publish(w(2), staff(w(2)));
    const tablet = await publish(w(3), { app: 'customer_display', platform: 'android', fileName: 'suri-cliente.apk' });
    try {
      // Publicada e ainda não liberada: não sai.
      expect((await file())?.version).not.toBe(w(2));
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [older, 'general']);
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [newer, 'general']);
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [tablet, 'general']);
      expect(await file()).toMatchObject({ app: 'staff', platform: 'android', version: w(2), fileName: `suri-equipe-${w(2)}.apk`, size: 1234 });
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [newer, 'withdrawn']);
      expect((await file()).version).toBe(w(1));
    } finally {
      for (const id of [older, tablet]) await asUser(platform, 'SELECT app.set_release_status($1, $2)', [id, 'withdrawn']);
    }
    expect((await file())?.version).not.toBe(w(1));
  });

  it('Suri Contador: só no Android; o arquivo público é a liberada mais nova do contador', async () => {
    const file = () => run(async () => {}, 'SELECT app.public_door_counter_file() AS r').then((r) => r[0].r);
    const w = (patch) => `9994.${major}.${patch}`;
    const counter = (version) => ({ app: 'door_counter', platform: 'android', fileName: `suri-contador-${version}.apk` });
    await expect(publish(w(1), { app: 'door_counter', platform: 'windows' })).rejects.toThrow();
    const older = await publish(w(1), counter(w(1)));
    const newer = await publish(w(2), counter(w(2)));
    try {
      expect((await file())?.version).not.toBe(w(2));
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [older, 'general']);
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [newer, 'general']);
      expect(await file()).toMatchObject({ app: 'door_counter', platform: 'android', version: w(2), fileName: `suri-contador-${w(2)}.apk`, size: 1234 });
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [newer, 'withdrawn']);
      expect((await file()).version).toBe(w(1));
    } finally {
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [older, 'withdrawn']);
    }
  });

  it('Suri Impressão: só Windows; o app instalado vê a versão liberada mais nova, com a assinatura', async () => {
    const file = () => run(async () => {}, 'SELECT app.public_print_server_file() AS r').then((r) => r[0].r);
    const w = (patch) => `9996.${major}.${patch}`;
    const server = (version) => ({ app: 'print_server', platform: 'windows', fileName: `Suri-Impressao-Setup-${version}.exe` });
    await expect(publish(w(1), { app: 'print_server', platform: 'android' })).rejects.toThrow();
    const older = await publish(w(1), server(w(1)));
    const newer = await publish(w(2), server(w(2)));
    try {
      expect((await file())?.version).not.toBe(w(2));
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [older, 'general']);
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [newer, 'general']);
      const found = await file();
      expect(found).toMatchObject({ app: 'print_server', platform: 'windows', version: w(2), fileName: `Suri-Impressao-Setup-${w(2)}.exe`, size: 1234 });
      expect(found.signature).toMatch(/^[A-Za-z0-9+/]{86}==$/);
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [newer, 'withdrawn']);
      expect((await file()).version).toBe(w(1));
    } finally {
      await asUser(platform, 'SELECT app.set_release_status($1, $2)', [older, 'withdrawn']);
    }
  });

  it('terminal bloqueado não consulta', async () => {
    await ownerPool.query("UPDATE terminal SET status = 'blocked' WHERE id = $1", [b.terminal1.id]);
    await expect(check(b.terminal1)).rejects.toThrow();
  });
});
