// Ícone do Suri Impressão: o mesmo suricato do PDV, com fundo azul para não confundir os dois apps
// na barra de tarefas e na bandeja do Windows.
// Uso: node scripts/print-server/icon.mjs
import fs from 'node:fs';
import sharp from 'sharp';

const root = new URL('../../', import.meta.url);
const read = (path) => fs.readFileSync(new URL(path, root)).toString();
// Fundo do PDV (terracota) trocado pelo azul do Suri Impressão.
const recolor = (svg) => Buffer.from(svg.replaceAll('#C8401F', '#1F5F7A'));
const large = recolor(read('docs/brand/suri-icone.svg'));
// Até 32 px, a figura mais simples, como no ícone do PDV.
const small = recolor(read('docs/brand/suri-icone-pequeno.svg'));

const sizes = [16, 24, 32, 48, 64, 128, 256];
const images = [];
for (const size of sizes) {
  images.push(await sharp(size <= 32 ? small : large, { density: 300 }).resize(size, size).png().toBuffer());
}

// Arquivo .ico com as imagens em PNG (aceito desde o Windows Vista), na ordem dos tamanhos.
const header = Buffer.alloc(6);
header.writeUInt16LE(0, 0);
header.writeUInt16LE(1, 2);
header.writeUInt16LE(images.length, 4);
const entries = [];
let offset = 6 + 16 * images.length;
images.forEach((png, i) => {
  const entry = Buffer.alloc(16);
  entry[0] = sizes[i] === 256 ? 0 : sizes[i];
  entry[1] = sizes[i] === 256 ? 0 : sizes[i];
  entry.writeUInt16LE(1, 4);
  entry.writeUInt16LE(32, 6);
  entry.writeUInt32LE(png.length, 8);
  entry.writeUInt32LE(offset, 12);
  offset += png.length;
  entries.push(entry);
});
const ico = Buffer.concat([header, ...entries, ...images]);

// Janela e instalador (Runner.rc, suri-impressao.iss) e bandeja (tray.dart).
for (const path of ['apps/print_server/windows/runner/resources/app_icon.ico', 'apps/print_server/assets/app_icon.ico']) {
  fs.writeFileSync(new URL(path, root), ico);
}
