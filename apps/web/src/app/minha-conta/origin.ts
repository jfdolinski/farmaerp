import { headers } from "next/headers";

/** Endereço pelo qual a pessoa abriu a retaguarda: é por ele que o celular vai baixar o app. */
export async function siteOrigin(): Promise<string | null> {
  const list = await headers();
  const host = (list.get("x-forwarded-host") ?? list.get("host"))?.split(",")[0].trim();
  if (!host || !/^[A-Za-z0-9.-]+(:\d{1,5})?$/.test(host)) return null;
  const forwarded = list.get("x-forwarded-proto")?.split(",")[0].trim();
  const local = /^(localhost|127\.0\.0\.1)(:|$)/.test(host);
  const protocol = forwarded === "http" || forwarded === "https" ? forwarded : local ? "http" : "https";
  return `${protocol}://${host}`;
}
