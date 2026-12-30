import { randomBytes } from 'node:crypto';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { MODELS } from '../../apps/web/src/app/etiquetas/models.ts';
import { SEALS, sealElements } from '../../apps/web/src/app/etiquetas/seals.ts';
import { asUser, closePools, createFixtures, hasCode, ownerPool } from './helpers.mjs';

// Modelos de etiqueta: folha, elementos conferidos um a um, imagens, permissões e isolamento entre grupos.

let a;
let b;
let viewer;

const tag = () => randomBytes(4).toString('hex');
const expectCode = async (client, call, code) => {
  await client.query('SAVEPOINT s');
  await expect(call()).rejects.toSatisfy(hasCode(code));
  await client.query('ROLLBACK TO s');
};
const list = (client) => client.query('SELECT app.label_templates() AS x').then((r) => r.rows[0].x);
const save = (client, id, data) =>
  client.query('SELECT app.save_label_template($1, $2::jsonb) AS id', [id, JSON.stringify(data)]).then((r) => r.rows[0].id);
const find = (x, id) => x.templates.find((t) => t.id === id);
const sheet = (overrides = {}) => ({
  name: `Gôndola ${tag()}`, pageWidth: 210, pageHeight: 297, marginTop: 8.8, marginLeft: 7.2, columns: 3, rows: 11,
  labelWidth: 63.5, labelHeight: 25.4, gapX: 2.5, gapY: 0, elements: [], ...overrides,
});
// Menor PNG que passa na conferência do banco: assinatura e enchimento até 64 bytes.
const png = (seed = tag()) => Buffer.concat([Buffer.from('89504e470d0a1a0a', 'hex'), Buffer.alloc(60, 1), Buffer.from(seed)]);
const saveImage = (client, name, mime, content) =>
  client.query('SELECT app.save_label_image($1, $2, $3) AS x', [name, mime, content]).then((r) => r.rows[0].x);

beforeAll(async () => {
  ({ a, b } = await createFixtures());
  const user = (await ownerPool.query('INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *', [a.group.id, `Consulta ${tag()}`])).rows[0];
  const role = (await ownerPool.query('INSERT INTO role (economic_group_id, name) VALUES ($1, $2) RETURNING id', [a.group.id, `Consulta ${tag()}`])).rows[0];
  await ownerPool.query("INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'products.view'", [role.id]);
  await ownerPool.query('INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)', [user.id, a.branch1.id]);
  await ownerPool.query('INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)', [user.id, role.id, a.branch1.id]);
  viewer = user;
});
afterAll(closePools);

describe('modelos de etiqueta', () => {
  it('cria com a folha e os elementos, devolve só o que o sistema conhece e altera sem apagar', async () => {
    await asUser(a.admin.id, async (client) => {
      const before = await list(client);
      expect(before.can_manage).toBe(true);
      expect(before.fields).toContain('product.price');
      expect(before.fields).toContain('discount.valid_until');
      const data = sheet({
        name: '  Gôndola   padrão ',
        elements: [
          { type: 'field', field: 'product.name', x: 2, y: 2, w: 59.5, h: 8, fontSize: 8, bold: true, lixo: 'x' },
          { type: 'field', field: 'product.price', x: 30, y: 11, w: 31.5, h: 12, fontSize: 22.04, align: 'right', prefix: 'R$ ', smallCents: true },
          { type: 'text', text: 'OFERTA', x: 0, y: 0, w: 20, h: 5, font: 'condensed', italic: true },
          { type: 'barcode', x: 2, y: 11, w: 27, h: 12 },
          { type: 'line', x: 0, y: 10, w: 63.5, h: 0.5 },
          { type: 'rect', x: 0, y: 0, w: 63.5, h: 25.4, stroke: 0.5 },
        ],
      });
      const id = await save(client, null, data);
      const stored = find(await list(client), id);
      expect(stored).toMatchObject({
        name: 'GÔNDOLA PADRÃO', page_width: 210, page_height: 297, margin_top: 8.8, margin_left: 7.2, columns: 3, rows: 11,
        label_width: 63.5, label_height: 25.4, gap_x: 2.5, gap_y: 0, is_active: true,
      });
      expect(stored.elements).toEqual([
        { type: 'field', field: 'product.name', x: 2, y: 2, w: 59.5, h: 8, fontSize: 8, font: 'sans', align: 'left', bold: true, italic: false, prefix: '', suffix: '', smallCents: false },
        { type: 'field', field: 'product.price', x: 30, y: 11, w: 31.5, h: 12, fontSize: 22, font: 'sans', align: 'right', bold: false, italic: false, prefix: 'R$ ', suffix: '', smallCents: true },
        { type: 'text', text: 'OFERTA', x: 0, y: 0, w: 20, h: 5, fontSize: 10, font: 'condensed', align: 'left', bold: false, italic: true },
        { type: 'barcode', x: 2, y: 11, w: 27, h: 12 },
        { type: 'line', x: 0, y: 10, w: 63.5, h: 0.5, stroke: 0.3 },
        { type: 'rect', x: 0, y: 0, w: 63.5, h: 25.4, stroke: 0.5 },
      ]);
      // Alterar troca a lista inteira de elementos e pode desativar; a linha é a mesma.
      expect(await save(client, id, sheet({ name: 'Gôndola padrão', isActive: false, elements: [{ type: 'barcode', x: 0, y: 0, w: 30, h: 10 }] }))).toBe(id);
      const changed = find(await list(client), id);
      expect(changed).toMatchObject({ is_active: false });
      expect(changed.elements).toHaveLength(1);
      const { rows } = await client.query('SELECT version FROM v_label_template WHERE id = $1', [id]);
      expect(Number(rows[0].version)).toBe(2);
      // Rolo: a folha é a própria etiqueta.
      const roll = await save(client, null, sheet({ pageWidth: 50, pageHeight: 30, marginTop: 0, marginLeft: 0, columns: 1, rows: 1, labelWidth: 50, labelHeight: 30, gapX: 0 }));
      expect(find(await list(client), roll)).toMatchObject({ columns: 1, rows: 1, label_width: 50 });
    });
  });

  it('aparência: guarda cor, fundo, giro, ajuste e riscado, e só o que foi pedido', async () => {
    await asUser(a.admin.id, async (client) => {
      const box = { x: 1, y: 1, w: 20, h: 8 };
      const id = await save(client, null, sheet({
        elements: [
          { type: 'text', text: 'OFERTA', ...box, color: '#ffffff', background: '#000000', radius: 1.5, valign: 'middle', shrink: true, maxLines: 2, turn: 90 },
          { type: 'field', field: 'product.price', ...box, strike: true, smallPrefix: true, tilt: -12.34 },
          { type: 'rect', ...box, stroke: 0, background: '#ffcc00', color: '#cc0000' },
          { type: 'line', x: 1, y: 1, w: 20, h: 0.5, color: '#cc0000', background: '#000000', radius: 1 },
          { type: 'barcode', ...box, turn: 270, color: '#cc0000' },
          // Valores padrão não ocupam lugar.
          { type: 'text', text: 'A', ...box, valign: 'top', shrink: false, strike: false, turn: 0, tilt: 0, radius: 0 },
        ],
      }));
      const { elements } = find(await list(client), id);
      const letter = { fontSize: 10, font: 'sans', align: 'left', bold: false, italic: false };
      expect(elements).toEqual([
        { type: 'text', text: 'OFERTA', ...box, ...letter, color: '#ffffff', background: '#000000', radius: 1.5, valign: 'middle', shrink: true, maxLines: 2, turn: 90 },
        { type: 'field', field: 'product.price', ...box, ...letter, prefix: '', suffix: '', smallCents: false, strike: true, smallPrefix: true, tilt: -12.3 },
        { type: 'rect', ...box, stroke: 0, background: '#ffcc00', color: '#cc0000' },
        { type: 'line', x: 1, y: 1, w: 20, h: 0.5, stroke: 0.3, color: '#cc0000' },
        { type: 'barcode', ...box, turn: 270 },
        { type: 'text', text: 'A', ...box, ...letter },
      ]);
      for (const wrong of [
        { color: 'red' }, { color: '#FFF' }, { background: 'url(x)' }, { radius: -1 }, { valign: 'center' }, { shrink: 'sim' }, { strike: 1 },
        { maxLines: 0 }, { maxLines: 11 }, { maxLines: 1.5 }, { turn: 45 }, { tilt: 46 }, { tilt: '10' }, { color: null },
      ]) {
        await expectCode(client, () => save(client, null, sheet({ elements: [{ type: 'text', text: 'A', ...box, ...wrong }] })), 'FA352');
      }
      await expectCode(client, () => save(client, null, sheet({ elements: [{ type: 'line', ...box, stroke: 0 }] })), 'FA352');
    });
  });

  it('QR Code, números do código de barras e quando mostrar', async () => {
    await asUser(a.admin.id, async (client) => {
      const box = { x: 1, y: 1, w: 20, h: 20 };
      const good = [
        { type: 'qr', ...box, qrKind: 'link', text: 'https://exemplo.com.br/p/{código}' },
        { type: 'qr', ...box, qrKind: 'whatsapp', text: 'Quero {descrição}', phone: '41999990000', showWhen: 'discount' },
        { type: 'qr', ...box, qrKind: 'whatsapp' },
        { type: 'qr', ...box, qrKind: 'field', field: 'product.barcode', turn: 90 },
        { type: 'barcode', ...box, numbers: 'hide' },
        { type: 'barcode', ...box, numbers: 'show', fontSize: 9, showWhen: 'no_discount' },
        { type: 'rect', ...box, stroke: 0.3, showWhen: 'quantity' },
      ];
      const id = await save(client, null, sheet({ elements: [...good, { type: 'barcode', ...box, numbers: 'auto', showWhen: 'always' }] }));
      expect(find(await list(client), id).elements).toEqual([...good, { type: 'barcode', ...box }]);
      for (const wrong of [
        { type: 'qr' }, { type: 'qr', qrKind: 'pix' }, { type: 'qr', qrKind: 'link' }, { type: 'qr', qrKind: 'link', text: 'javascript:alert(1)' },
        { type: 'qr', qrKind: 'link', text: `https://x.com/${'a'.repeat(300)}` }, { type: 'qr', qrKind: 'field', field: 'product.name' },
        { type: 'qr', qrKind: 'whatsapp', phone: '123' }, { type: 'barcode', numbers: 'sim' }, { type: 'barcode', fontSize: 90 },
        { type: 'barcode', showWhen: 'nunca' },
      ]) {
        await expectCode(client, () => save(client, null, sheet({ elements: [{ ...box, ...wrong }] })), 'FA352');
      }
    });
  });

  it('formas, letras, transparência, imagem, grupo e camadas: guarda só o que foi pedido', async () => {
    await asUser(a.admin.id, async (client) => {
      const image = await saveImage(client, 'Logo', 'image/png', png());
      const box = { x: 1, y: 1, w: 20, h: 8 };
      const letter = { fontSize: 10, font: 'sans', align: 'left', bold: false, italic: false };
      const good = [
        { type: 'shape', shape: 'star', ...box, stroke: 0, background: '#ffcc00', opacity: 0.55, group: 2, name: ' Estrela ' },
        { type: 'shape', shape: 'balloon', ...box, color: '#cc0000', dash: 'dotted' },
        { type: 'text', text: 'OFERTA', ...box, ...letter, font: 'poster', underline: true, upper: true, outline: 0.35, outlineColor: '#ffffff', spacing: -0.05, lineHeight: 0.9, locked: true },
        { type: 'line', x: 1, y: 1, w: 20, h: 0.5, stroke: 0.3, dash: 'dashed', hidden: true },
        { type: 'rect', ...box, stroke: 0.3, dash: 'dashed', showWhen: 'take_pay' },
        { type: 'image', ...box, imageId: image.id, fit: 'cover' },
      ];
      const id = await save(client, null, sheet({ elements: good }));
      expect(find(await list(client), id).elements).toEqual([
        { ...good[0], name: 'Estrela' }, { ...good[1], stroke: 0.3 }, ...good.slice(2),
      ]);
      // Valores padrão não ocupam lugar, e código de barras não fica transparente.
      const plain = await save(client, null, sheet({ elements: [
        { type: 'text', text: 'A', ...box, underline: false, upper: false, outline: 0, spacing: 0, lineHeight: 1.1, opacity: 1, locked: false, hidden: false, name: ' ' },
        { type: 'barcode', ...box, opacity: 0.5 },
        { type: 'image', ...box, imageId: image.id, fit: 'contain' },
        { type: 'rect', ...box, dash: 'solid' },
      ] }));
      expect(find(await list(client), plain).elements).toEqual([
        { type: 'text', text: 'A', ...box, ...letter }, { type: 'barcode', ...box }, { type: 'image', ...box, imageId: image.id }, { type: 'rect', ...box, stroke: 0.3 },
      ]);
      for (const wrong of [
        { type: 'shape', ...box }, { type: 'shape', shape: 'nuvem', ...box }, { type: 'shape', shape: 'star', ...box, stroke: 6 },
        { type: 'rect', ...box, dash: 'ondas' }, { type: 'image', ...box, imageId: image.id, fit: 'x' },
        ...[{ font: 'gotica' }, { underline: 'sim' }, { upper: 1 }, { outline: 4 }, { outlineColor: 'red' }, { spacing: 2 }, { lineHeight: 0.1 },
          { opacity: 0 }, { opacity: '1' }, { name: 'x'.repeat(41) }, { locked: 1 }, { hidden: null }, { group: 0 }, { group: 1.5 }, { group: 1000 }]
          .map((bad) => ({ type: 'text', text: 'A', ...box, ...bad })),
      ]) {
        await expectCode(client, () => save(client, null, sheet({ elements: [wrong] })), 'FA352');
      }
    });
  });

  it('os selos prontos da retaguarda gravam sem perder nada', async () => {
    await asUser(a.admin.id, async (client) => {
      const elements = SEALS.flatMap((seal, index) => sealElements(seal, { width: 63.5, height: 25.4 }, index + 1));
      const id = await save(client, null, sheet({ elements }));
      expect(find(await list(client), id).elements).toEqual(elements);
    });
  });

  it('os modelos prontos da retaguarda gravam sem perder nada', async () => {
    await asUser(a.admin.id, async (client) => {
      for (const model of MODELS) {
        const { sheet: s, elements } = model;
        const id = await save(client, null, {
          name: `${model.name} ${tag()}`, pageWidth: s.page_width, pageHeight: s.page_height, marginTop: s.margin_top, marginLeft: s.margin_left,
          columns: s.columns, rows: s.rows, labelWidth: s.label_width, labelHeight: s.label_height, gapX: s.gap_x, gapY: s.gap_y, elements,
        });
        const saved = find(await list(client), id).elements;
        expect(saved).toHaveLength(elements.length);
        saved.forEach((element, index) => {
          // O que é o padrão (em cima, por exemplo) não é gravado.
          for (const [key, value] of Object.entries(elements[index])) expect([model.name, index, key, element[key]]).toEqual([model.name, index, key, value]);
        });
      }
    });
  });

  it('recusa nome repetido, medidas erradas, etiquetas que não cabem e elemento inválido ou fora da etiqueta', async () => {
    await asUser(a.admin.id, async (client) => {
      const name = `Único ${tag()}`;
      const id = await save(client, null, sheet({ name }));
      await expectCode(client, () => save(client, null, sheet({ name: name.toUpperCase() })), 'FA353');
      // O próprio modelo pode ser gravado de novo com o mesmo nome.
      await save(client, id, sheet({ name }));
      await expectCode(client, () => save(client, null, sheet({ name: '' })), 'FA352');
      await expectCode(client, () => save(client, null, sheet({ name: 'x'.repeat(61) })), 'FA352');
      await expectCode(client, () => save(client, null, sheet({ columns: 0 })), 'FA352');
      await expectCode(client, () => save(client, null, sheet({ columns: 2.5 })), 'FA352');
      await expectCode(client, () => save(client, null, sheet({ pageWidth: '210' })), 'FA352');
      await expectCode(client, () => save(client, null, sheet({ labelHeight: 2 })), 'FA352');
      await expectCode(client, () => save(client, null, sheet({ gapX: -1 })), 'FA352');
      await expectCode(client, () => save(client, null, sheet({ isActive: 'sim' })), 'FA352');
      await expectCode(client, () => save(client, null, sheet({ elements: {} })), 'FA352');
      await expectCode(client, () => save(client, null, sheet({ elements: Array.from({ length: 81 }, () => ({ type: 'barcode', x: 0, y: 0, w: 10, h: 5 })) })), 'FA352');
      // 4 colunas de 63,5 mm não cabem em 210 mm; 12 linhas de 25,4 mm não cabem em 297 mm.
      await expectCode(client, () => save(client, null, sheet({ columns: 4 })), 'FA354');
      await expectCode(client, () => save(client, null, sheet({ rows: 12 })), 'FA354');
      const bad = [
        { type: 'foto', x: 0, y: 0, w: 5, h: 5 },
        { type: 'text', x: 0, y: 0, w: 5, h: 5 },
        { type: 'text', text: 'x'.repeat(201), x: 0, y: 0, w: 5, h: 5 },
        { type: 'text', text: 'A', x: '0', y: 0, w: 5, h: 5 },
        { type: 'text', text: 'A', x: -1, y: 0, w: 5, h: 5 },
        { type: 'text', text: 'A', x: 60, y: 0, w: 5, h: 5 },
        { type: 'text', text: 'A', x: 0, y: 21, w: 5, h: 5 },
        { type: 'text', text: 'A', x: 0, y: 0, w: 0, h: 5 },
        { type: 'text', text: 'A', x: 0, y: 0, w: 5, h: 5, fontSize: 1 },
        { type: 'text', text: 'A', x: 0, y: 0, w: 5, h: 5, font: 'comic' },
        { type: 'text', text: 'A', x: 0, y: 0, w: 5, h: 5, align: 'justify' },
        { type: 'text', text: 'A', x: 0, y: 0, w: 5, h: 5, bold: 'sim' },
        { type: 'field', field: 'product.cost', x: 0, y: 0, w: 5, h: 5 },
        { type: 'field', field: 'product.name', prefix: 'x'.repeat(31), x: 0, y: 0, w: 5, h: 5 },
        { type: 'image', x: 0, y: 0, w: 5, h: 5 },
        { type: 'image', imageId: '019a0000-0000-7000-8000-00000000ffff', x: 0, y: 0, w: 5, h: 5 },
        { type: 'rect', stroke: 9, x: 0, y: 0, w: 5, h: 5 },
        'texto',
      ];
      for (const element of bad) {
        await expectCode(client, () => save(client, null, sheet({ elements: [element] })), 'FA352');
      }
      await expectCode(client, () => save(client, '019a0000-0000-7000-8000-00000000ffff', sheet()), 'FA006');
    });
  });

  it('imagem: guarda uma vez só a mesma imagem, confere tipo e tamanho e entra na etiqueta', async () => {
    await asUser(a.admin.id, async (client) => {
      const content = png();
      const first = await saveImage(client, '  Logo   da loja ', 'image/png', content);
      expect(first).toMatchObject({ name: 'LOGO DA LOJA', sha256: expect.stringMatching(/^[0-9a-f]{64}$/) });
      expect((await saveImage(client, 'Outro nome', 'image/png', content)).id).toBe(first.id);
      expect((await saveImage(client, null, 'image/png', png())).name).toBe('IMAGEM');
      await expectCode(client, () => saveImage(client, 'x', 'image/gif', content), 'FA355');
      await expectCode(client, () => saveImage(client, 'x', 'image/png', Buffer.alloc(10, 1)), 'FA355');
      await expectCode(client, () => saveImage(client, 'x', 'image/png', Buffer.alloc(1_048_577, 1)), 'FA355');
      // Conteúdo que não é do tipo declarado é barrado pela tabela.
      await expectCode(client, () => saveImage(client, 'x', 'image/jpeg', png()), 'FA355');
      const stored = (await client.query('SELECT * FROM app.label_image_content($1)', [first.id])).rows[0];
      expect(stored).toMatchObject({ mime: 'image/png', sha256: first.sha256 });
      expect(Buffer.compare(stored.content, content)).toBe(0);
      expect((await list(client)).images.find((image) => image.id === first.id)).toMatchObject({ name: 'LOGO DA LOJA' });
      const id = await save(client, null, sheet({ elements: [{ type: 'image', imageId: first.id, x: 1, y: 1, w: 15, h: 15 }] }));
      expect(find(await list(client), id).elements).toEqual([{ type: 'image', imageId: first.id, x: 1, y: 1, w: 15, h: 15 }]);
    });
  });

  it('quem só vê produtos consulta e não altera; sem permissão nenhuma, nem consulta; um grupo não vê o do outro', async () => {
    let id;
    let image;
    await asUser(a.admin.id, async (client) => {
      image = await saveImage(client, 'Selo', 'image/png', png());
      id = await save(client, null, sheet({ elements: [{ type: 'image', imageId: image.id, x: 0, y: 0, w: 10, h: 10 }] }));
      await asUserInside(client, viewer.id, async () => {
        const x = await list(client);
        expect(x.can_manage).toBe(false);
        expect(find(x, id)).toBeDefined();
        expect((await client.query('SELECT * FROM app.label_image_content($1)', [image.id])).rows).toHaveLength(1);
        await expectCode(client, () => save(client, id, sheet()), 'FA002');
        await expectCode(client, () => save(client, null, sheet()), 'FA002');
        await expectCode(client, () => saveImage(client, 'x', 'image/png', png()), 'FA002');
      });
      await asUserInside(client, a.oneBranchUser.id, async () => {
        await expectCode(client, () => list(client), 'FA002');
        await expectCode(client, () => client.query('SELECT * FROM app.label_image_content($1)', [image.id]), 'FA002');
      });
      // Outro grupo: não vê o modelo nem a imagem, não altera e não usa a imagem alheia.
      await asUserInside(client, b.admin.id, async () => {
        expect(find(await list(client), id)).toBeUndefined();
        expect((await list(client)).images.find((item) => item.id === image.id)).toBeUndefined();
        expect((await client.query('SELECT * FROM app.label_image_content($1)', [image.id])).rows).toEqual([]);
        await expectCode(client, () => save(client, id, sheet()), 'FA006');
        await expectCode(client, () => save(client, null, sheet({ elements: [{ type: 'image', imageId: image.id, x: 0, y: 0, w: 10, h: 10 }] })), 'FA352');
        expect((await client.query('SELECT 1 FROM v_label_template WHERE id = $1', [id])).rows).toEqual([]);
      });
    });
  });
});

/** Troca o usuário dentro da mesma transação (que será desfeita) e volta ao Administrador. */
async function asUserInside(client, userId, fn) {
  await client.query(`SELECT set_config('app.user_id', $1, true)`, [userId]);
  try {
    await fn();
  } finally {
    await client.query(`SELECT set_config('app.user_id', $1, true)`, [a.admin.id]);
  }
}
