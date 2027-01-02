/** Leitura da saúde do celular com o Suri Contador. Cada aviso tem símbolo e texto, nunca só a cor. */
export interface HealthReading {
  text: string;
  tone: "online" | "pending" | "blocked" | "offline";
}

const celsius = new Intl.NumberFormat("pt-BR", { minimumFractionDigits: 1, maximumFractionDigits: 1 });
export const degrees = (value: number) => `${celsius.format(value)} °C`;

/** Temperatura da bateria. Os fabricantes recomendam ficar abaixo de 45 °C: acima disso ela se desgasta. */
export function temperatureReading(value: number | null): HealthReading {
  if (value === null) return { text: "Sem medida", tone: "offline" };
  if (value >= 45) return { text: `▲▲ ${degrees(value)}, quente demais`, tone: "blocked" };
  if (value >= 40) return { text: `▲ ${degrees(value)}, morno`, tone: "pending" };
  return { text: `✓ ${degrees(value)}, normal`, tone: "online" };
}

export function batteryReading(percent: number | null, charging: boolean | null): HealthReading {
  if (percent === null) return { text: "Sem medida", tone: "offline" };
  if (charging) return { text: `⚡ ${percent}%, na tomada`, tone: "online" };
  const place = charging === null ? "" : ", fora da tomada";
  if (percent <= 20) return { text: `▲▲ ${percent}%${place}`, tone: "blocked" };
  // O celular fica ligado o dia todo: fora da tomada já é aviso.
  return { text: `▲ ${percent}%${place}`, tone: "pending" };
}
