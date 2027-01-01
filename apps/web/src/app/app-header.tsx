import Link from "next/link";
import { cache, type ReactNode, Suspense } from "react";
import { apiFetch, can, CurrentUser } from "@/lib/api";
import { leaveTenant, logout } from "./auth-actions";
import { buildStamp } from "./build-stamp";
import { EndingDiscountsNotice } from "./descontos/ending-notice";
import { OnboardingNotice } from "./implantacao-de-filiais/notice";
import { NavGroup, Sidebar } from "./shell/sidebar";
import shell from "./shell/shell.module.css";
import { ReasonScope } from "./shell/reason-input";

/** Menu da retaguarda. Cada link continua liberado pela permissão do perfil, como antes. */
/**
 * Cadastros da tela de entrada que este administrador da plataforma ainda não viu. Uma consulta por
 * requisição, mesmo com o menu e a tela Plataforma pedindo: o resultado fica guardado só durante a
 * montagem desta página. Se a consulta falhar, vale zero (o menu aparece sem o aviso).
 */
export const unseenSignupCount = cache(async (): Promise<number> => {
  const result = await apiFetch<{ count: number }>("/platform/signups/unseen");
  return result.ok ? result.data.count : 0;
});

/** Quantidade ao lado de Plataforma no menu. Chega depois, sem segurar o resto da tela. */
async function NewSignupsBadge() {
  const count = await unseenSignupCount();
  if (count === 0) return null;
  return (
    <span className={shell.linkBadge} aria-label={count === 1 ? "1 cadastro novo" : `${count} cadastros novos`}>
      {count > 99 ? "99+" : count}
    </span>
  );
}

/** Telas favoritas de quem está usando (uma consulta por página). Se falhar, o menu vem sem favoritas. */
const favoriteScreens = cache(async (): Promise<string[]> => {
  const result = await apiFetch<string[]>("/admin/favorite-screens");
  return result.ok ? result.data : [];
});

/** Ponto no grupo do menu, para quando ele está fechado. */
async function NewSignupsDot() {
  if ((await unseenSignupCount()) === 0) return null;
  return <span className={shell.groupDot} role="img" aria-label="Tem novidade neste grupo" />;
}

function menu(user: CurrentUser): NavGroup[] {
  const any = (...codes: string[]) => codes.some((code) => can(user, code));
  const purchases = any("purchases.view", "purchases.manage");
  const sales = can(user, "sales.view");
  const rules = any("rules.view", "rules.manage");

  const groups: NavGroup[] = [
    {
      label: "Vendas",
      links: [
        any("sales.view", "purchases.view", "stock.view", "credit.view", "payables.pay") && { href: "/", label: "Painel" },
        sales && { href: "/vendas", label: "Vendas" },
        sales && { href: "/orcamentos", label: "Orçamentos" },
        can(user, "sales.quote_cards") && { href: "/placas", label: "Plaquinhas" },
        sales && { href: "/devolucoes", label: "Devoluções" },
        any("prices.lookup", "products.view", "sales.sell") && { href: "/consulta-de-precos", label: "Consulta de preços" },
        any("commissions.view", "sales.sell", "sales.quote") && { href: "/comissoes", label: "Comissões" },
        any("goals.manage", "sales.view", "sales.sell", "sales.quote") && { href: "/metas", label: "Metas" },
        can(user, "goals.manage") && { href: "/cadastro-de-metas", label: "Cadastro de metas" },
        sales && { href: "/vendas-importadas", label: "Vendas importadas" },
        any("pbm.manage", "sales.view") && { href: "/pbm", label: "PBM" },
        any("payment_forms.manage", "sales.view") && { href: "/formas-pagamento", label: "Formas de pagamento" },
      ],
    },
    {
      label: "Produtos e estoque",
      links: [
        any("products.view", "products.manage") && { href: "/produtos", label: "Produtos" },
        any("products.view", "products.manage") && { href: "/manutencao-produtos", label: "Manutenção de produtos" },
        can(user, "products.merge") && { href: "/mesclar", label: "Mesclar cadastros" },
        can(user, "products.competitor_prices") && { href: "/analise-de-preco", label: "Análise de preço" },
        any("products.view", "labels.manage") && { href: "/etiquetas", label: "Etiquetas" },
        can(user, "stock.view") && { href: "/estoque", label: "Estoque" },
        can(user, "products.view") && { href: "/produtos/configuracoes-estoque", label: "Configurações de estoque" },
        can(user, "stock.opening") && { href: "/inventario", label: "Inventário" },
        can(user, "stock.sample_schedule") && { href: "/contagem", label: "Contagem por amostra" },
        can(user, "controlled.view") && { href: "/controlados", label: "Controlados" },
      ],
    },
    {
      label: "Compras",
      links: [
        purchases && { href: "/notas", label: "Entrada de mercadoria" },
        purchases && { href: "/manutencao-notas", label: "Manutenção de notas" },
        purchases && { href: "/precos-pendentes", label: "Preços pendentes" },
        any("stock.view", "purchases.view") && { href: "/notas-importadas", label: "Notas importadas" },
        purchases && { href: "/notas-servico", label: "Notas de serviço" },
        purchases && { href: "/fornecedores", label: "Fornecedores" },
        can(user, "purchases.suggest") && { href: "/sugestao-de-compra", label: "Sugestão de compra" },
        any("purchases.request", "purchases.order", "purchases.suggest") && { href: "/anotacoes-e-encomendas", label: "Anotações e encomendas" },
        any("purchases.order", "purchases.suggest") && { href: "/pedidos-de-compra", label: "Pedidos de compra" },
        can(user, "imports.manage") && { href: "/importacoes", label: "Importação de notas" },
      ],
    },
    {
      label: "Financeiro",
      links: [
        sales && { href: "/caixas", label: "Fechamento de caixa" },
        any("expenses.view", "expenses.manage") && { href: "/despesas", label: "Despesas" },
        any("purchases.view", "payables.pay", "payables.edit", "payables.delete", "expenses.view", "expenses.manage") && { href: "/contas-a-pagar", label: "Contas a pagar" },
        any("expenses.view", "expenses.manage") && { href: "/faturas-por-email", label: "Faturas por e-mail" },
        any("expenses.view", "expenses.manage") && { href: "/creditos-tributarios", label: "Créditos tributários" },
        can(user, "expenses.configure") && { href: "/despesas-programadas", label: "Despesas programadas" },
        can(user, "expenses.configure") && { href: "/tipos-de-despesa", label: "Tipos de despesa" },
      ],
    },
    {
      label: "Clientes",
      links: [
        any("customers.view", "customers.manage") && { href: "/clientes", label: "Clientes" },
        can(user, "credit.view") && { href: "/crediario", label: "Crediário" },
        rules && { href: "/descontos", label: "Descontos" },
        any("health_professionals.manage", "controlled.view") && {
          href: "/profissionais",
          label: "Profissionais da saúde",
        },
      ],
    },
    {
      label: "Tarefas",
      links: [
        // Toda pessoa pode receber tarefa pelo perfil que tem.
        { href: "/tarefas", label: "Minhas tarefas" },
        can(user, "tasks.review") && { href: "/tarefas/acompanhamento", label: "Acompanhamento" },
        { href: "/tarefas/ranking", label: "Ranking" },
        can(user, "tasks.configure") && { href: "/tarefas/rotinas", label: "Rotinas" },
      ],
    },
    {
      label: "Escala",
      links: [
        can(user, "schedule.manage") && { href: "/escala", label: "Grade" },
        can(user, "schedule.manage") && { href: "/escala/cadastros", label: "Turnos e regras" },
      ],
    },
    {
      label: "Fiscal",
      links: [
        any("fiscal.view", "fiscal.manage", "fiscal.certificate") && { href: "/fiscal", label: "Fiscal" },
        sales && { href: "/notas-fiscais", label: "Notas fiscais" },
        can(user, "fiscal.xml_export") && { href: "/exportar-xml", label: "Exportar XML" },
        can(user, "accountant.manage") && { href: "/contador", label: "Contador" },
        can(user, "sngpc.manage") && { href: "/sngpc", label: "SNGPC" },
        rules && { href: "/regras", label: "Regras" },
      ],
    },
    {
      label: "Administração",
      links: [
        // Todo usuário tem a sua conta: dados, senha e o Suri Equipe no celular.
        { href: "/minha-conta", label: "Minha conta" },
        any("structure.manage", "branches.view_all") && { href: "/empresas", label: "Empresas" },
        can(user, "expenses.configure") && { href: "/implantacao-de-filiais", label: "Implantação de filiais" },
        any("terminals.view", "terminals.request") && { href: "/terminais", label: "Terminais" },
        any("users.view", "users.manage") && { href: "/usuarios", label: "Usuários" },
        can(user, "attendance.view") && { href: "/comparecimento", label: "Comparecimento" },
        any("roles.manage", "roles.assign") && { href: "/perfis", label: "Perfis" },
        can(user, "releases.view") && { href: "/liberacoes", label: "Liberações" },
        can(user, "reasons.manage") && { href: "/motivos-padrao", label: "Motivos padrão" },
        any(
          "releases.view",
          "sales.zero_stock_release",
          "sales.discount_override",
          "pdv.checkout_release",
          "sales.return",
          "fiscal.cancel",
        ) && { href: "/liberacoes/pedidos", label: "Pedidos de liberação" },
        can(user, "sync.view") && { href: "/sincronizacao", label: "Sincronização" },
        can(user, "mail.manage") && { href: "/email", label: "E-mail das filiais" },
        can(user, "whatsapp.manage") && { href: "/whatsapp", label: "WhatsApp" },
        can(user, "flow.manage") && { href: "/flow", label: "Flow" },
        can(user, "users.view") && { href: "/entradas-pdv", label: "Entradas no PDV" },
        user.platformAdmin && {
          href: "/plataforma",
          label: "Plataforma",
          badge: (
            <Suspense fallback={null}>
              <NewSignupsBadge />
            </Suspense>
          ),
        },
      ],
    },
  ].map((group) => ({
    label: group.label,
    links: group.links.filter((link) => !!link) as NavGroup["links"],
    // Só o grupo do item Plataforma pode ter novidade (cadastros novos).
    mark:
      group.label === "Administração" && user.platformAdmin ? (
        <Suspense fallback={null}>
          <NewSignupsDot />
        </Suspense>
      ) : undefined,
  }));

  return groups.filter((group) => group.links.length > 0);
}

/**
 * Moldura das telas: menu lateral agrupado e barra de cima com o usuário. O nome ficou AppHeader
 * porque todas as telas já o chamam no começo do conteúdo.
 */
/** Versão publicada: a data em que a retaguarda e a API foram construídas. */
function versionLabel(apiBuild: string | null | undefined): string {
  const web = buildStamp(process.env.NEXT_PUBLIC_BUILD_TIME);
  const api = buildStamp(apiBuild);
  return `Versão da retaguarda: ${web ?? "—"}\nVersão da API: ${api ?? "—"}`;
}

export async function AppHeader({ user }: { user: CurrentUser }) {
  const favorites = await favoriteScreens();
  const endingNotice = can(user, "rules.manage") ? <EndingDiscountsNotice /> : null;
  return (
    <>
      <Sidebar
        groups={menu(user)}
        version={versionLabel(user.apiBuild)}
        homologation={process.env.APP_ENV === "homologation"}
        favorites={favorites}
      />
      {user.viewing && (
        <div className={`${shell.viewing} ${user.viewing.canChange ? shell.changing : ""}`} role="status">
          <span>
            {user.viewing.canChange ? "Você está alterando os dados de: " : "Você está vendo: "}
            <strong>{user.viewing.groupName}</strong>. {user.viewing.canChange ? "Vale de verdade, até" : "Só para ver, até"}{" "}
            {new Date(user.viewing.endsAt).toLocaleTimeString("pt-BR", {
              timeZone: "America/Sao_Paulo",
              hour: "2-digit",
              minute: "2-digit",
            })}
            .
          </span>
          <form action={leaveTenant}>
            <button type="submit">Sair do cliente</button>
          </form>
        </div>
      )}
      <header className={shell.topbar} data-shell="">
        <Link href="/minha-conta" className={shell.userName} title="Minha conta">
          {user.name}
        </Link>
        <form action={logout}>
          <button type="submit" className={shell.logout}>
            Sair
          </button>
        </form>
      </header>
      {/* O administrador da plataforma dentro de um cliente não recebe o aviso do cliente. */}
      {!user.viewing && (
        <Suspense fallback={null}>
          {can(user, "expenses.configure") ? <OnboardingNotice next={endingNotice} /> : endingNotice}
        </Suspense>
      )}
    </>
  );
}

/**
 * Moldura primeiro: o menu e a barra de cima aparecem assim que o usuário é conhecido, e o conteúdo
 * da tela (que ainda vai buscar os dados na API) chega em seguida, com `loading` no lugar enquanto isso.
 * O conteúdo não repete o AppHeader.
 */
export function Shell({ user, loading, children }: { user: CurrentUser; loading: ReactNode; children: ReactNode }) {
  return (
    <>
      <AppHeader user={user} />
      <ReasonScope id={`${user.userId}:${user.viewing?.groupName ?? ""}:${user.viewing?.endsAt ?? ""}`}>
        <Suspense fallback={loading}>{children}</Suspense>
      </ReasonScope>
    </>
  );
}
