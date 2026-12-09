"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";
import { type ReactNode, useLayoutEffect, useRef, useState } from "react";
import styles from "./shell.module.css";
import { SuriIcon } from "../brand/suri-mark";
import { saveFavoriteScreen } from "./favorite-actions";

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

/** Menu lateral agrupado. Em tela estreita vira gaveta aberta pelo botão Menu. */
export function Sidebar({ groups, version, favorites: saved = [] }: { groups: NavGroup[]; version?: string; favorites?: string[] }) {
  const pathname = usePathname();
  const current = groups.find((group) => group.links.some((link) => isActive(pathname, link.href)))?.label;
  const [choices, setChoices] = useState<Record<string, boolean>>(() => ({ ...remembered.groups }));
  const [shownPath, setShownPath] = useState<string | null>(null);
  const [drawer, setDrawer] = useState(false);
  const nav = useRef<HTMLElement>(null);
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
        <Link href="/terminais" className={styles.brand}>
          <SuriIcon className={styles.brandMark} />
          <span className={styles.brandName}>suri</span>
        </Link>
        <nav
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
          {version && <p className={styles.version}>{version}</p>}
        </div>
      </aside>
    </>
  );
}
