/**
 * Confere o caminho de uma chamada à API antes de sair da retaguarda. Muitos caminhos levam um id
 * vindo de formulário; um valor como "../../outra/rota?x=" mudaria a rota e os parâmetros da
 * chamada. A API autoriza cada chamada pela sessão de quem pediu, mas o caminho que sai daqui tem
 * de ser o que o código montou: sem voltar pastas, sem barra dupla ou invertida, sem caracteres de
 * controle e com um só "?".
 */
export function isSafeApiPath(path: unknown): path is string {
  if (typeof path !== "string" || !path.startsWith("/")) return false;
  // Caracteres de controle, espaço, barra invertida e "#" nunca fazem parte de um caminho montado aqui.
  if (/[\u0000-\u0020\u007f\\#]/.test(path)) return false;
  const at = path.indexOf("?");
  const route = at < 0 ? path : path.slice(0, at);
  const query = at < 0 ? "" : path.slice(at + 1);
  if (query.includes("?")) return false;
  // Barra, barra invertida ou ponto codificados no caminho são outra forma de trocar a rota.
  if (/%(2f|5c|2e|00)/i.test(route)) return false;
  const segments = route.split("/").slice(1);
  return segments.every((segment, index) => (segment !== "" || index === segments.length - 1) && segment !== "." && segment !== "..");
}
