import path from "node:path";
import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  cacheComponents: true,
  // O XML da nota chega por ação do servidor, com até 5 MB.
  experimental: { serverActions: { bodySizeLimit: "6mb" } },
  partialPrefetching: true,
  // Imagem enxuta para o Docker, incluindo os pacotes do monorepo.
  output: "standalone",
  // Data da construção, mostrada no rodapé do menu: diz qual versão está publicada.
  env: { NEXT_PUBLIC_BUILD_TIME: new Date().toISOString() },
  outputFileTracingRoot: path.join(__dirname, "../../"),
};

export default nextConfig;
