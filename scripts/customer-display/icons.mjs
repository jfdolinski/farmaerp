// Ícones do app da tela do cliente, a partir da marca em docs/brand.
// Uso: node scripts/customer-display/icons.mjs
import fs from 'node:fs';
import sharp from 'sharp';

const root = new URL('../../', import.meta.url);
const read = (path) => fs.readFileSync(new URL(path, root));
const res = new URL('apps/customer_display_app/android/app/src/main/res/', root);
const cream = read('docs/brand/suri-suricato.svg').toString().replaceAll('#C8401F', '#FFF8F0');
const figure = await sharp(Buffer.from(cream), { density: 600 }).trim().png().toBuffer();

for (const [density, scale] of [['mdpi', 1], ['hdpi', 1.5], ['xhdpi', 2], ['xxhdpi', 3], ['xxxhdpi', 4]]) {
  const dir = new URL(`mipmap-${density}/`, res);
  // Android 7 e anteriores: o ícone pronto.
  const legacy = await sharp(read('docs/brand/suri-icone.svg'), { density: 300 }).resize(48 * scale, 48 * scale).png().toBuffer();
  fs.writeFileSync(new URL('ic_launcher.png', dir), legacy);
  // Android 8 em diante: só a figura; o Android põe o fundo e recorta. Cabe no círculo seguro (66 de 108).
  const size = 108 * scale;
  const inner = await sharp(figure).resize({ height: Math.round(58 * scale) }).png().toBuffer();
  const front = await sharp({ create: { width: size, height: size, channels: 4, background: '#00000000' } })
    .composite([{ input: inner, gravity: 'centre' }]).png().toBuffer();
  fs.writeFileSync(new URL('ic_launcher_foreground.png', dir), front);
}
