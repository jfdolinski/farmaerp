import Link from "next/link";
import { regimeLabel } from "../fiscal/regimes";
import { dayText } from "../estoque/format";
import styles from "../terminais/page.module.css";

export interface TaxRow {
  branch_id: string;
  branch_name: string;
  status: "ok" | "no_regime" | "no_state" | "no_rule";
  tax_regime: number | null;
  state: string | null;
  tax_id: string | null;
  valid_from: string | null;
  cfop: string | null;
  origin: number | null;
  benefit_code: string | null;
  icms_cst: string | null;
  icms_csosn: string | null;
  icms_rate: string | null;
  icms_base_reduction: string | null;
  fcp_rate: string | null;
  st_base_mode: number | null;
  st_mva: string | null;
  st_rate: string | null;
  st_base_reduction: string | null;
  st_fcp_rate: string | null;
  pis_cst: string | null;
  pis_rate: string | null;
  cofins_cst: string | null;
  cofins_rate: string | null;
  ibs_cbs_cst: string | null;
  class_trib: string | null;
  ibs_state_rate: string | null;
  ibs_city_rate: string | null;
  cbs_rate: string | null;
  ibs_cbs_reduction: string | null;
  ibs_state_reduction: string | null;
  ibs_city_reduction: string | null;
  cbs_reduction: string | null;
  source: "ncm" | "copy" | "own" | null;
  reason: string | null;
  message: string | null;
  ncm: string | null;
  cest: string | null;
}

export const ncmText = (code: string) => code.replace(/^(\d{4})(\d{2})(\d{2})$/, "$1.$2.$3");

/** Origem da mercadoria (tabela A do ICMS), como vai na nota. */
export const ORIGINS = [
  "Nacional",
  "Estrangeira, importação direta",
  "Estrangeira, adquirida no mercado interno",
  "Nacional, com mais de 40% de conteúdo importado",
  "Nacional, produzida conforme processos produtivos básicos",
  "Nacional, com até 40% de conteúdo importado",
  "Estrangeira, importação direta, sem similar nacional (lista da Camex)",
  "Estrangeira, mercado interno, sem similar nacional (lista da Camex)",
  "Nacional, com mais de 70% de conteúdo importado",
];

const ST_BASE_MODES = [
  "Preço tabelado",
  "Lista negativa",
  "Lista positiva",
  "Lista neutra",
  "MVA",
  "Pauta",
  "Valor da operação",
];

const percent = (label: string, value: string | null) =>
  value === null
    ? null
    : `${label} ${Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 4 })}%`;

const join = (parts: (string | null | false)[]) => parts.filter(Boolean).join(" · ");

function missingText(row: TaxRow) {
  switch (row.status) {
    case "no_regime":
      return "A empresa ainda não tem regime informado.";
    case "no_state":
      return "A filial ainda não tem estado informado.";
    default:
      return row.message ?? `Sem regra do NCM em ${row.state}.`;
  }
}

/** De onde veio a tributação que vale na filial. */
function sourceText(row: TaxRow) {
  const where = `${regimeLabel(row.tax_regime)} em ${row.state}`;
  if (row.source === "ncm") return `Regra do NCM ${row.ncm ? ncmText(row.ncm) : ""} no Catálogo · ${where}.`;
  if (row.source === "copy") return `Tributação guardada da cópia do Catálogo · ${where}.`;
  return `Tributação das notas de compra · ${where}. Vigente desde ${dayText(row.valid_from)}.`;
}

function missingLink(status: TaxRow["status"]) {
  if (status === "no_regime") return <Link href="/fiscal">Informar em Fiscal</Link>;
  if (status === "no_state") return <Link href="/empresas">Informar em Empresas e filiais</Link>;
  return null;
}

/**
 * IBS/CBS como vai na nota: CST, cClassTrib e cada tributo na sua linha (alíquota, redução e a
 * alíquota efetiva do gRed). Com CST 2xx, o tributo sem redução própria usa a dos outros, como o caixa.
 */
function ibsCbsLines(row: TaxRow): [string, string][] {
  if (!row.ibs_cbs_cst) return [["IBS/CBS", "Não informado"]];
  const own = {
    state: row.ibs_state_reduction ?? row.ibs_cbs_reduction,
    city: row.ibs_city_reduction ?? row.ibs_cbs_reduction,
    cbs: row.cbs_reduction ?? row.ibs_cbs_reduction,
  };
  const fallback = row.ibs_cbs_cst.startsWith("2") ? (own.state ?? own.city ?? own.cbs) : null;
  const line = (rate: string | null, reduction: string | null) => {
    const value = Number(rate ?? 0);
    const cut = Number(reduction ?? 0);
    const effective = cut > 0 ? Math.round(value * (100 - cut) * 100) / 10_000 : null;
    return join([
      percent("Alíquota", rate ?? "0"),
      cut > 0 && percent("Redução", reduction),
      effective !== null && percent("Efetiva", String(effective)),
    ]);
  };
  return [
    ["IBS/CBS", `CST ${row.ibs_cbs_cst} · cClassTrib ${row.class_trib}`],
    ["IBS estadual", line(row.ibs_state_rate, own.state ?? fallback)],
    ["IBS municipal", line(row.ibs_city_rate, own.city ?? fallback)],
    ["CBS", line(row.cbs_rate, own.cbs ?? fallback)],
  ];
}

function TaxDetails({ row }: { row: TaxRow }) {
  const icmsCode = row.icms_cst ? `CST ${row.icms_cst}` : `CSOSN ${row.icms_csosn}`;
  const hasSt = row.st_base_mode !== null || row.st_rate !== null;
  const lines: [string, string][] = [
    [
      "Operação",
      join([
        `CFOP ${row.cfop}`,
        `Origem ${row.origin}`,
        row.cest && `CEST ${row.cest}`,
        row.benefit_code && `cBenef ${row.benefit_code}`,
      ]),
    ],
    [
      "ICMS",
      join([
        icmsCode,
        percent("Alíquota", row.icms_rate),
        percent("Redução da base", row.icms_base_reduction),
        percent("FCP", row.fcp_rate),
      ]),
    ],
    [
      "ST",
      hasSt
        ? join([
            row.st_base_mode !== null && ST_BASE_MODES[row.st_base_mode],
            percent("MVA", row.st_mva),
            percent("Alíquota", row.st_rate),
            percent("Redução da base", row.st_base_reduction),
            percent("FCP-ST", row.st_fcp_rate),
          ])
        : row.icms_cst === "60" || row.icms_csosn === "500"
          ? "Já recolhida antes. Os valores retidos vêm da nota de compra"
          : "Sem ST nesta venda",
    ],
    ["PIS", join([`CST ${row.pis_cst}`, percent("Alíquota", row.pis_rate)])],
    ["COFINS", join([`CST ${row.cofins_cst}`, percent("Alíquota", row.cofins_rate)])],
    ...ibsCbsLines(row),
  ];
  return (
    <div className={styles.tableWrap}>
      <table>
        <tbody>
          {lines.map(([label, text]) => (
            <tr key={label}>
              <th scope="row">{label}</th>
              <td>{text}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

// Filiais com o mesmo regime e UF têm a mesma regra: aparecem juntas, para a tela não se repetir.
export function ProductTax({ rows }: { rows: TaxRow[] }) {
  const groups = new Map<string, TaxRow[]>();
  for (const row of rows) {
    const key = [row.status, row.tax_regime, row.state, row.tax_id, row.source, row.message].join("|");
    groups.set(key, [...(groups.get(key) ?? []), row]);
  }
  return (
    <>
      {[...groups.entries()].map(([key, branches]) => {
        const row = branches[0];
        return (
          <div key={key} className={styles.stack}>
            <h3>{branches.map((branch) => branch.branch_name).join(", ")}</h3>
            {row.status === "ok" ? (
              <>
                <p className={styles.hint}>{sourceText(row)}</p>
                {row.message && (
                  <p className={styles.warning} role="status">
                    {row.message}
                  </p>
                )}
                <TaxDetails row={row} />
              </>
            ) : (
              <p className={styles.warning} role="status">
                Sem tributação. {missingText(row)} {missingLink(row.status)}
              </p>
            )}
          </div>
        );
      })}
    </>
  );
}

export interface ServiceTaxRow {
  branch_id: string;
  branch_name: string;
  city_code: string | null;
  status: "ok" | "no_rule" | "not_found" | "failed" | null;
  message: string | null;
  fetched_at: string | null;
  nbs: string | null;
  lc116_item: string | null;
  iss_rate: string | null;
  pis_cst: string | null;
  pis_rate: string | null;
  cofins_cst: string | null;
  cofins_rate: string | null;
  ibs_cbs_cst: string | null;
  class_trib: string | null;
  ibs_state_rate: string | null;
  ibs_city_rate: string | null;
  cbs_rate: string | null;
  ibs_state_reduction: string | null;
  ibs_city_reduction: string | null;
  cbs_reduction: string | null;
}

export const nbsText = (code: string) => code.replace(/^(\d)(\d{4})(\d{2})(\d{2})$/, "$1.$2.$3.$4");

function serviceMissing(row: ServiceTaxRow) {
  if (!row.city_code) return "A filial ainda não tem o município (código IBGE) informado.";
  if (!row.status) return "Ainda não buscada no Catálogo (vem em alguns minutos, com a chave da filial).";
  return row.message ?? "O Catálogo não tem a tributação deste serviço.";
}

/** Serviço: a tributação vem do Catálogo pelo município de cada filial (fica fora da NFC-e). */
export function ServiceTax({ rows }: { rows: ServiceTaxRow[] }) {
  return (
    <>
      {rows.map((row) => (
        <div key={row.branch_id} className={styles.stack}>
          <h3>
            {row.branch_name}
            {row.city_code ? ` · município ${row.city_code}` : ""}
          </h3>
          {row.status === "ok" || (row.status === "failed" && row.lc116_item) ? (
            <>
              {row.status === "failed" && <p className={styles.warning}>Última busca falhou: {row.message}. Valem os dados abaixo.</p>}
              <div className={styles.tableWrap}>
                <table>
                  <tbody>
                    <tr>
                      <th scope="row">Serviço</th>
                      <td>{join([row.nbs && `NBS ${nbsText(row.nbs)}`, row.lc116_item && `Item da LC 116 ${row.lc116_item}`]) || "—"}</td>
                    </tr>
                    <tr>
                      <th scope="row">ISS</th>
                      <td>{percent("Alíquota", row.iss_rate) || "—"}</td>
                    </tr>
                    <tr>
                      <th scope="row">PIS</th>
                      <td>{join([row.pis_cst && `CST ${row.pis_cst}`, percent("Alíquota", row.pis_rate)]) || "—"}</td>
                    </tr>
                    <tr>
                      <th scope="row">COFINS</th>
                      <td>{join([row.cofins_cst && `CST ${row.cofins_cst}`, percent("Alíquota", row.cofins_rate)]) || "—"}</td>
                    </tr>
                    <tr>
                      <th scope="row">IBS/CBS</th>
                      <td>
                        {row.ibs_cbs_cst
                          ? join([
                              `CST ${row.ibs_cbs_cst}`,
                              row.class_trib && `cClassTrib ${row.class_trib}`,
                              percent("IBS UF", row.ibs_state_rate),
                              percent("IBS municipal", row.ibs_city_rate),
                              percent("CBS", row.cbs_rate),
                              percent("Redução IBS UF", row.ibs_state_reduction),
                              percent("Redução IBS municipal", row.ibs_city_reduction),
                              percent("Redução CBS", row.cbs_reduction),
                            ])
                          : "Não informado"}
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </>
          ) : (
            <p className={styles.warning} role="status">
              Sem tributação do serviço. {serviceMissing(row)}
            </p>
          )}
        </div>
      ))}
    </>
  );
}
