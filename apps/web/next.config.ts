import path from "node:path";
import type { NextConfig } from "next";

// Cabeçalhos de segurança de toda resposta da retaguarda. A política de scripts (CSP completa)
// fica para uma etapa própria: precisa de um código por requisição em todas as telas.
const securityHeaders = [
  // O navegador não adivinha o tipo do conteúdo (um anexo não vira página).
  { key: "X-Content-Type-Options", value: "nosniff" },
  // A retaguarda não abre dentro de página de outro site (clique enganado).
  { key: "X-Frame-Options", value: "DENY" },
  { key: "Content-Security-Policy", value: "frame-ancestors 'none'" },
  // O endereço completo da tela não vai para outros sites.
  { key: "Referrer-Policy", value: "strict-origin-when-cross-origin" },
  // Câmera e microfone só para a própria retaguarda (leitor de código e anexos do suporte).
  { key: "Permissions-Policy", value: "camera=(self), microphone=(self), geolocation=(), payment=(), usb=()" },
  // Publicado, sempre por HTTPS. Em desenvolvimento o acesso é por http://localhost.
  ...(process.env.NODE_ENV === "production" && process.env.APP_ENV !== "development"
    ? [{ key: "Strict-Transport-Security", value: "max-age=31536000; includeSubDomains" }]
    : []),
];

const nextConfig: NextConfig = {
  async headers() {
    return [{ source: "/:path*", headers: securityHeaders }];
  },
  // A curva ABC e a calculadora viraram abas de Configurações de estoque: os endereços antigos continuam valendo.
  async redirects() {
    const destination = "/produtos/configuracoes-estoque";
    const calculator = "/produtos/curva-abc/calculadora";
    return [
      { source: calculator, has: [{ type: "query", key: "aba", value: "media" }], destination: `${destination}?aba=demanda`, permanent: false },
      { source: calculator, has: [{ type: "query", key: "aba", value: "minmax" }], destination, permanent: false },
      { source: calculator, destination, permanent: false },
      { source: "/produtos/curva-abc", has: [{ type: "query", key: "ano" }], destination: `${destination}?aba=expediente`, permanent: false },
      { source: "/produtos/curva-abc", destination, permanent: false },
    ];
  },
  cacheComponents: true,
  // O XML da nota chega por ação do servidor, com até 5 MB.
  experimental: { serverActions: { bodySizeLimit: "6mb" } },
  partialPrefetching: true,
  // Imagem enxuta para o Docker, incluindo os pacotes do monorepo.
  output: "standalone",
  env: {
    // Data da construção, mostrada no rodapé do menu: diz qual versão está publicada.
    NEXT_PUBLIC_BUILD_TIME: new Date().toISOString(),
    // Impressão digital do código da imagem, conferida pela publicação em /api/health.
    SOURCE_ID: process.env.SOURCE_ID ?? "",
  },
  outputFileTracingRoot: path.join(__dirname, "../../"),
};

export default nextConfig;
