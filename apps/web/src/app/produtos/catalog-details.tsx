import styles from "../terminais/page.module.css";

/** Campos do Catálogo além dos que o cadastro já mostra (como vieram de lá). */
export type CatalogDetails = Record<string, string | boolean | { code: string | null; name: string | null }>;

const LABELS: [string, string][] = [
  ["description", "Descrição"],
  ["sku", "SKU"],
  ["unit", "Unidade"],
  ["pack_qty", "Quantidade na embalagem"],
  ["gross_weight", "Peso bruto (kg)"],
  ["net_weight", "Peso líquido (kg)"],
  ["height", "Altura (cm)"],
  ["width", "Largura (cm)"],
  ["depth", "Profundidade (cm)"],
  ["is_medicine", "Medicamento"],
  ["med_type", "Tipo de medicamento"],
  ["med_stripe", "Tarja"],
  ["med_form", "Forma farmacêutica"],
  ["med_presentation", "Apresentação"],
  ["med_therapeutic_class", "Classe terapêutica"],
  ["med_notes", "Observações do medicamento"],
  ["tax_class", "Classificação tributária"],
  ["nbs", "NBS"],
  ["cfop", "CFOP"],
  ["cst_icms", "CST/CSOSN do ICMS"],
  ["icms_rate", "Alíquota de ICMS (%)"],
  ["cst_ipi", "CST do IPI"],
  ["ipi_rate", "Alíquota de IPI (%)"],
  ["cst_pis", "CST do PIS"],
  ["pis_rate", "Alíquota de PIS (%)"],
  ["cst_cofins", "CST da COFINS"],
  ["cofins_rate", "Alíquota de COFINS (%)"],
  ["cst_ibs_cbs", "CST do IBS/CBS"],
  ["c_class_trib", "cClassTrib"],
  ["ibs_uf_rate", "IBS estadual (%)"],
  ["ibs_uf_reduction", "Redução do IBS estadual (%)"],
  ["ibs_mun_rate", "IBS municipal (%)"],
  ["ibs_mun_reduction", "Redução do IBS municipal (%)"],
  ["cbs_rate", "CBS (%)"],
  ["cbs_reduction", "Redução da CBS (%)"],
  ["cst_is", "CST do Imposto Seletivo"],
  ["c_class_trib_is", "cClassTrib do Imposto Seletivo"],
  ["is_rate", "Alíquota do Imposto Seletivo (%)"],
  ["is_specific", "Imposto Seletivo por unidade (R$)"],
  ["tax_notes", "Observações fiscais"],
];

function show(value: CatalogDetails[string]): string {
  if (typeof value === "boolean") return value ? "Sim" : "Não";
  if (typeof value === "object") return [value.code, value.name].filter(Boolean).join(" · ");
  return value;
}

/** Todos os outros dados que o Catálogo tem do item (só leitura). */
export function CatalogDetailsList({ details, service }: { details: CatalogDetails | null; service: boolean }) {
  const rows = LABELS.filter(([field]) => details && details[field] !== undefined && show(details[field]) !== "");
  if (rows.length === 0 && !service) return null;
  return (
    <details>
      <summary>Mais dados do Catálogo</summary>
      {service && <p className={styles.hint}>No Catálogo, este item é um serviço: a tributação vem pelo município da filial.</p>}
      <div className={styles.tableWrap}>
        <table>
          <tbody>
            {rows.map(([field, label]) => (
              <tr key={field}>
                <th scope="row">{label}</th>
                <td>{show(details![field])}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </details>
  );
}
