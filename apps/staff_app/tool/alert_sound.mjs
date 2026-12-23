// Gera o som de alerta do Suri Equipe (res/raw/suri_alert.wav). Som próprio, feito por conta: três
// notas que sobem, repetidas uma vez, com timbre de sino.
//   node apps/staff_app/tool/alert_sound.mjs
// Trocou o som? Mude também o id do canal (StaffApplication.kt e fcm.ts): o Android não troca o som
// de um canal que já existe no celular.
import { writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const RATE = 22050;
const SECONDS = 2.2;
// [início em segundos, frequência]: lá, dó sustenido e mi; na repetição, a última sobe para lá.
const NOTES = [[0, 880], [0.16, 1108.73], [0.32, 1318.51], [0.95, 880], [1.11, 1108.73], [1.27, 1760]];
// Harmônicos do sino: [múltiplo, força, queda].
const PARTIALS = [[1, 1, 5], [2, 0.45, 8], [3.01, 0.22, 12], [4.2, 0.1, 18]];

const samples = new Float64Array(Math.round(RATE * SECONDS));
for (const [start, frequency] of NOTES) {
  const first = Math.round(start * RATE);
  for (let i = first; i < samples.length; i++) {
    const t = (i - first) / RATE;
    const attack = Math.min(1, t / 0.004);
    for (const [multiple, gain, decay] of PARTIALS) {
      samples[i] += attack * gain * Math.exp(-decay * t) * Math.sin(2 * Math.PI * frequency * multiple * t);
    }
  }
}
const fade = Math.round(RATE * 0.08);
for (let i = 0; i < fade; i++) samples[samples.length - 1 - i] *= i / fade;
const peak = samples.reduce((max, value) => Math.max(max, Math.abs(value)), 0);

const wav = Buffer.alloc(44 + samples.length * 2);
wav.write('RIFF', 0);
wav.writeUInt32LE(36 + samples.length * 2, 4);
wav.write('WAVEfmt ', 8);
wav.writeUInt32LE(16, 16);
wav.writeUInt16LE(1, 20);
wav.writeUInt16LE(1, 22);
wav.writeUInt32LE(RATE, 24);
wav.writeUInt32LE(RATE * 2, 28);
wav.writeUInt16LE(2, 32);
wav.writeUInt16LE(16, 34);
wav.write('data', 36);
wav.writeUInt32LE(samples.length * 2, 40);
samples.forEach((value, i) => wav.writeInt16LE(Math.round((value / peak) * 0.92 * 32767), 44 + i * 2));
writeFileSync(fileURLToPath(new URL('../android/app/src/main/res/raw/suri_alert.wav', import.meta.url)), wav);
