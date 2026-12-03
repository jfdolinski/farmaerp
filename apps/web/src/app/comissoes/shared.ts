/** Formatação e período das telas de comissões. */
export const DAY = /^\d{4}-\d{2}-\d{2}$/;

export const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
export const percent = (value: number) => `${value.toLocaleString("pt-BR", { maximumFractionDigits: 4 })}%`;
export const dayText = (value: string) => {
  const [year, month, day] = value.split("-");
  return `${day}/${month}/${year}`;
};

/** Período pedido na tela ou, sem ele, do primeiro dia deste mês até hoje (Brasília). */
export function periodOf(params: { de?: string; ate?: string }): { from: string; to: string } {
  const today = new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : `${today.slice(0, 8)}01`;
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : today;
  return { from, to };
}
