"use client";

import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import { type KeyboardEvent, type ReactNode, useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import styles from "./shell.module.css";
import { SuriIcon } from "../brand/suri-mark";
import { saveFavoriteScreen } from "./favorite-actions";
import { searchScreens } from "./menu-search";
import { useScreenUsage } from "./usage";

/** Grupo das telas marcadas com a estrela, no alto do menu. */
const FAVORITES = "Favoritos";

export interface NavLink {
  href: string;
  label: string;
  /** Destaque ao lado do nome (algo novo para ver na tela). Vem pronto do servidor e pode chegar depois. */
  badge?: ReactNode;
}

export interface NavGroup {
  label: string;
  links: NavLink[];
  /** Marca de novidade do grupo, mostrada só quando ele está fechado. */
  mark?: ReactNode;
}

const isActive = (pathname: string, href: string) => pathname === href || pathname.startsWith(`${href}/`);

/*
 * Cada tela monta o menu de novo. O que a pessoa abriu ou fechou, e até onde rolou o menu, fica guardado
 * aqui enquanto a aba do navegador estiver aberta.
 */
const remembered: { groups: Record<string, boolean>; scroll: number } = { groups: {}, scroll: 0 };

function remember(update: Partial<typeof remembered>) {
  Object.assign(remembered, update);
}

/*
 * Menu recolhido (só a faixa com os ícones): fica no <html data-menu="collapsed">, que o layout já
 * aplica antes de a tela aparecer, e é lembrado neste navegador.
 */
const MENU_KEY = "suri-menu";
const MENU_EVENT = "suri-menu";
const readCollapsed = () => document.documentElement.dataset.menu === "collapsed";
function subscribeCollapsed(onChange: () => void) {
  window.addEventListener(MENU_EVENT, onChange);
  return () => window.removeEventListener(MENU_EVENT, onChange);
}
function setCollapsed(collapsed: boolean) {
  if (collapsed) document.documentElement.dataset.menu = "collapsed";
  else delete document.documentElement.dataset.menu;
  try {
    localStorage.setItem(MENU_KEY, collapsed ? "collapsed" : "open");
  } catch {
    // Sem armazenamento (navegação privada): vale só nesta tela.
  }
  window.dispatchEvent(new Event(MENU_EVENT));
}

/** Menu lateral agrupado. Em tela estreita vira gaveta aberta pelo botão Menu. */
export function Sidebar({
  groups,
  version,
  homologation = false,
  favorites: saved = [],
}: {
  groups: NavGroup[];
  version?: string;
  /** Ambiente de testes: a etiqueta "Homologação" fica junto da versão. */
  homologation?: boolean;
  favorites?: string[];
}) {
  const pathname = usePathname();
  useScreenUsage();
  const current = groups.find((group) => group.links.some((link) => isActive(pathname, link.href)))?.label;
  const [choices, setChoices] = useState<Record<string, boolean>>(() => ({ ...remembered.groups }));
  const [shownPath, setShownPath] = useState<string | null>(null);
  const [drawer, setDrawer] = useState(false);
  const nav = useRef<HTMLElement>(null);
  const router = useRouter();
  const collapsed = useSyncExternalStore(subscribeCollapsed, readCollapsed, () => false);
  const [query, setQuery] = useState("");
  const [picked, setPicked] = useState(0);
  const search = useRef<HTMLInputElement>(null);
  const found = searchScreens(groups, query);
  const highlighted = Math.min(picked, Math.max(found.length - 1, 0));
  // Favoritas: a estrela muda na hora; se a gravação falhar, volta ao que estava.
  const [favorites, setFavorites] = useState(saved);
  const byHref = new Map(groups.flatMap((group) => group.links).map((link) => [link.href, link]));
  const favoriteLinks = favorites.flatMap((href) => byHref.get(href) ?? []);
  const shown: NavGroup[] = favoriteLinks.length > 0 ? [{ label: FAVORITES, links: favoriteLinks }, ...groups] : groups;
  const toggleFavorite = async (href: string) => {
    const before = favorites;
    const on = !before.includes(href);
    setFavorites(on ? [...before, href] : before.filter((item) => item !== href));
    setFavorites((await saveFavoriteScreen(href, on)) ?? before);
  };

  // Ao abrir uma tela, o grupo dela aparece aberto, mesmo que tenha sido recolhido antes.
  if (shownPath !== pathname) {
    setShownPath(pathname);
    if (current && choices[current] === false) {
      const next = { ...choices, [current]: true };
      remember({ groups: next });
      setChoices(next);
    }
  }

  // Volta para onde o menu estava e garante que o item da tela aberta fique à vista.
  useLayoutEffect(() => {
    const element = nav.current;
    if (!element) return;
    element.scrollTop = remembered.scroll;
    element.querySelector('[aria-current="page"]')?.scrollIntoView({ block: "nearest" });
  }, [pathname]);

  // Ctrl+K (ou Cmd+K) em qualquer tela: abre o menu, se estiver recolhido, e vai para a pesquisa.
  useEffect(() => {
    const onKey = (event: globalThis.KeyboardEvent) => {
      if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "k") {
        event.preventDefault();
        if (readCollapsed()) setCollapsed(false);
        setDrawer(true);
        search.current?.focus();
        search.current?.select();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  const go = (href: string) => {
    setQuery("");
    setDrawer(false);
    router.push(href);
  };
  const onSearchKey = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      if (found.length > 0) setPicked((highlighted + (event.key === "ArrowDown" ? 1 : found.length - 1)) % found.length);
    } else if (event.key === "Enter") {
      event.preventDefault();
      if (found[highlighted]) go(found[highlighted].href);
    } else if (event.key === "Escape") {
      setQuery("");
    }
  };
  const openSearch = () => {
    setCollapsed(false);
    search.current?.focus();
  };

  const isOpen = (label: string) => choices[label] ?? (label === current || label === FAVORITES);
  const toggle = (label: string) => {
    const next = { ...choices, [label]: !isOpen(label) };
    remember({ groups: next });
    setChoices(next);
  };
  const anyOpen = shown.some((group) => isOpen(group.label));
  const setAll = (open: boolean) => {
    const next = Object.fromEntries(shown.map((group) => [group.label, open]));
    remember({ groups: next, scroll: 0 });
    setChoices(next);
    if (nav.current) nav.current.scrollTop = 0;
  };

  return (
    <>
      <button
        type="button"
        className={styles.menuButton}
        aria-expanded={drawer}
        aria-controls="menu-principal"
        onClick={() => setDrawer((value) => !value)}
      >
        Menu
      </button>
      {drawer && <div className={styles.scrim} onClick={() => setDrawer(false)} aria-hidden="true" />}
      <aside id="menu-principal" className={styles.sidebar} data-open={drawer} data-shell="">
        <div className={styles.brandRow}>
          <Link href="/" className={styles.brand} aria-label="Suri: ir para o painel">
            <SuriIcon className={styles.brandMark} />
            <span className={styles.brandName}>suri</span>
          </Link>
          <button
            type="button"
            className={styles.collapseMenu}
            aria-expanded={!collapsed}
            aria-controls="menu-principal"
            aria-label={collapsed ? "Abrir o menu" : "Recolher o menu"}
            title={collapsed ? "Abrir o menu" : "Recolher o menu"}
            onClick={() => setCollapsed(!collapsed)}
          >
            <span className={styles.collapseIcon} aria-hidden="true" />
          </button>
        </div>
        {/* Menu recolhido: só a pesquisa, que abre o menu de novo. */}
        <div className={styles.rail}>
          <button type="button" className={styles.railButton} aria-label="Pesquisar tela (Ctrl+K)" title="Pesquisar tela (Ctrl+K)" onClick={openSearch}>
            <svg viewBox="0 0 20 20" width="18" height="18" aria-hidden="true">
              <circle cx="8.5" cy="8.5" r="5.5" fill="none" stroke="currentColor" strokeWidth="1.8" />
              <path d="M12.6 12.6 17 17" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" />
            </svg>
          </button>
        </div>
        <div className={styles.search} role="search">
          <input
            ref={search}
            type="search"
            value={query}
            placeholder="Pesquisar tela (Ctrl+K)"
            aria-label="Pesquisar tela"
            aria-controls="menu-pesquisa"
            autoComplete="off"
            onChange={(event) => {
              setQuery(event.target.value);
              setPicked(0);
            }}
            onKeyDown={onSearchKey}
          />
        </div>
        {query.trim() !== "" && (
          <div id="menu-pesquisa" className={styles.groups} role="region" aria-label="Telas encontradas">
            {found.length === 0 ? (
              <p className={styles.noResults}>Nenhuma tela com esse nome.</p>
            ) : (
              <ul className={styles.results}>
                {found.map((link, index) => (
                  <li key={link.href}>
                    <Link
                      href={link.href}
                      className={styles.link}
                      data-picked={index === highlighted}
                      aria-current={isActive(pathname, link.href) ? "page" : undefined}
                      onClick={() => {
                        setQuery("");
                        setDrawer(false);
                      }}
                      onMouseEnter={() => setPicked(index)}
                    >
                      {link.label}
                      <span className={styles.resultGroup}>{link.group}</span>
                    </Link>
                  </li>
                ))}
              </ul>
            )}
          </div>
        )}
        <nav
          hidden={query.trim() !== ""}
          aria-label="Principal"
          className={styles.groups}
          data-shell-nav=""
          ref={nav}
          onScroll={(event) => remember({ scroll: event.currentTarget.scrollTop })}
        >
          {shown.map((group) => {
            const expanded = isOpen(group.label);
            const id = `menu-${group.label.toLowerCase().replace(/\W+/g, "-")}`;
            return (
              <div key={group.label} className={styles.group}>
                <button
                  type="button"
                  className={styles.groupButton}
                  aria-expanded={expanded}
                  aria-controls={id}
                  data-current={group.label === current}
                  onClick={() => toggle(group.label)}
                >
                  <span className={styles.groupLabel}>
                    {group.label}
                    {!expanded && group.mark}
                  </span>
                  <span className={styles.chevron} aria-hidden="true" />
                </button>
                <div id={id} className={styles.groupBody} data-expanded={expanded}>
                  <ul>
                    {group.links.map((link) => {
                      // Um item mais específico do mesmo grupo (/liberacoes/pedidos) ganha do geral (/liberacoes).
                      const active =
                        isActive(pathname, link.href) &&
                        !group.links.some(
                          (other) => other.href.length > link.href.length && isActive(pathname, other.href),
                        );
                      const favorite = favorites.includes(link.href);
                      return (
                        <li key={link.href} className={styles.linkRow}>
                          <Link
                            href={link.href}
                            className={styles.link}
                            aria-current={active ? "page" : undefined}
                            tabIndex={expanded ? undefined : -1}
                            onClick={() => setDrawer(false)}
                          >
                            {link.label}
                            {link.badge}
                          </Link>
                          <button
                            type="button"
                            className={styles.star}
                            data-on={favorite}
                            aria-pressed={favorite}
                            aria-label={favorite ? `Tirar ${link.label} dos favoritos` : `Pôr ${link.label} nos favoritos`}
                            title={favorite ? "Tirar dos favoritos" : "Pôr nos favoritos"}
                            tabIndex={expanded ? undefined : -1}
                            onClick={() => void toggleFavorite(link.href)}
                          >
                            {favorite ? "★" : "☆"}
                          </button>
                        </li>
                      );
                    })}
                  </ul>
                </div>
              </div>
            );
          })}
        </nav>
        <div className={styles.sidebarFoot}>
          <button type="button" className={styles.collapseAll} onClick={() => setAll(!anyOpen)}>
            {anyOpen ? "Recolher todos os menus" : "Expandir todos os menus"}
          </button>
          {(version || homologation) && (
            <div className={styles.versionInfo}>
              {homologation && (
                <span className={styles.envTag} title="Ambiente de testes, sem dados reais">
                  Homologação <span className={styles.envDetail}>· ambiente de testes</span>
                </span>
              )}
              {version && <p className={styles.version}>{version}</p>}
            </div>
          )}
        </div>
        {/* Menu recolhido: a homologação continua à vista, compacta, no pé da faixa. */}
        {homologation && (
          <div className={styles.railFoot}>
            <span className={styles.envTag} title={`Homologação: ambiente de testes, sem dados reais${version ? `\n${version}` : ""}`}>
              HML
            </span>
          </div>
        )}
      </aside>
    </>
  );
}
