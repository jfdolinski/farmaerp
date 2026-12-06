// Preços da concorrência (vindos do Catálogo na hora), no cadastro do produto e nos preços depois da
// entrada. Sem hooks: serve às páginas do servidor e aos componentes de cliente.
import { dateTimeText, moneyText } from "../notas/format";
import styles from "../terminais/page.module.css";

export interface CompetitorPrice {
  sold_at: string | null;
  store_name: string;
  company_name: string;
  address: string;
  district: string;
  city: string;
  state: string;
  description: string;
  ncm: string;
  doc_number: string;
  distance_km: number | null;
  list_price: number | null;
  discount: number | null;
  price: number;
  same_city: boolean;
}

export interface CompetitorSummary {
  count: number;
  min: number;
  average: number;
  max: number;
}

export interface CompetitorProduct {
  product_id: string;
  prices: CompetitorPrice[];
  all: CompetitorSummary | null;
  city: CompetitorSummary | null;
}

export interface CompetitorResult {
  city: string | null;
  state: string | null;
  items: CompetitorProduct[];
}

export const COMPETITOR_PERMISSION = "products.competitor_prices";

const summaryText = (summary: CompetitorSummary) =>
  `menor ${moneyText(summary.min)}, média ${moneyText(summary.average)}, maior ${moneyText(summary.max)}`;

/** Uma linha: o resumo da cidade da filial (se houver) e o de todas as cidades. */
export function competitorSummary(item: CompetitorProduct | undefined, city: string | null): string {
  if (!item?.all) return "Sem preços no Catálogo";
  const local = item.city ? `Em ${city ?? "sua cidade"}: ${summaryText(item.city)}. ` : `Nenhum em ${city ?? "sua cidade"}. `;
  return `${local}Todas (${item.all.count}): ${summaryText(item.all)}.`;
}

/** As vendas da concorrência: as da cidade da filial primeiro, como a API manda. */
export function CompetitorTable({ item, city }: { item: CompetitorProduct | undefined; city: string | null }) {
  if (!item || item.prices.length === 0) {
    return <p className={styles.hint}>Nenhum preço da concorrência no Catálogo para este produto.</p>;
  }
  return (
    <>
      <p className={styles.hint}>{competitorSummary(item, city)}</p>
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Data</th>
              <th>Estabelecimento</th>
              <th>Endereço</th>
              <th>Descrição na nota</th>
              <th>NCM</th>
              <th>Nº doc.</th>
              <th>Distância</th>
              <th>Preço tabela</th>
              <th>Desconto</th>
              <th>Preço pago</th>
            </tr>
          </thead>
          <tbody>
            {item.prices.map((price, index) => (
              <tr key={`${price.sold_at ?? ""}-${price.doc_number}-${index}`}>
                <td>{price.sold_at ? dateTimeText(price.sold_at) : "—"}</td>
                <td>
                  {price.store_name || "—"}
                  {price.company_name && price.company_name !== price.store_name && (
                    <>
                      <br />
                      <small>{price.company_name}</small>
                    </>
                  )}
                </td>
                <td>
                  {price.address || "—"}
                  <br />
                  <small>
                    {[price.district, [price.city, price.state].filter(Boolean).join("/")].filter(Boolean).join(" · ")}
                    {price.same_city ? " (sua cidade)" : ""}
                  </small>
                </td>
                <td>{price.description || "—"}</td>
                <td>{price.ncm || "—"}</td>
                <td>{price.doc_number || "—"}</td>
                <td>{price.distance_km === null ? "—" : `${price.distance_km.toLocaleString("pt-BR", { maximumFractionDigits: 2 })} km`}</td>
                <td>{price.list_price === null ? "—" : moneyText(price.list_price)}</td>
                <td>{price.discount === null ? "—" : moneyText(price.discount)}</td>
                <td>
                  <strong>{moneyText(price.price)}</strong>
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </>
  );
}
