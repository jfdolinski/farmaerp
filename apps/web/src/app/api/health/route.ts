// Verificação de saúde do contêiner: confere só se a retaguarda está no ar, e com qual versão.
export function GET() {
  return Response.json({ status: "ok", version: process.env.SOURCE_ID || null });
}
