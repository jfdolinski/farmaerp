import assert from "node:assert/strict";
import { test } from "node:test";
import { batteryReading, temperatureReading } from "./counter-health.ts";

test("temperatura: normal, morno a partir de 40 e quente demais a partir de 45, com símbolo", () => {
  assert.deepEqual(temperatureReading(39.9), { text: "✓ 39,9 °C, normal", tone: "online" });
  assert.deepEqual(temperatureReading(40), { text: "▲ 40,0 °C, morno", tone: "pending" });
  assert.deepEqual(temperatureReading(45), { text: "▲▲ 45,0 °C, quente demais", tone: "blocked" });
  assert.equal(temperatureReading(null).text, "Sem medida");
});

test("bateria: fora da tomada avisa, e com 20% ou menos avisa mais", () => {
  assert.deepEqual(batteryReading(10, true), { text: "⚡ 10%, na tomada", tone: "online" });
  assert.deepEqual(batteryReading(80, false), { text: "▲ 80%, fora da tomada", tone: "pending" });
  assert.deepEqual(batteryReading(20, false), { text: "▲▲ 20%, fora da tomada", tone: "blocked" });
  assert.equal(batteryReading(null, null).text, "Sem medida");
});
