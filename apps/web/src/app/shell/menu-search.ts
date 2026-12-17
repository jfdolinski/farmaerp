/** Pesquisa das telas do menu lateral (sem React, para o teste rodar no Node). */

export interface MenuScreen {
  href: string;
  label: string;
}

export interface MenuGroup<T extends MenuScreen = MenuScreen> {
  label: string;
  links: T[];
}

/** Texto sem acento e em minúsculas: "notificacao" acha "Notificação". */
export const fold = (text: string) => text.normalize("NFD").replace(/\p{Diacritic}/gu, "").toLowerCase();

/**
 * Telas que têm todas as palavras pesquisadas, no nome da tela ou do grupo. As que começam com a
 * primeira palavra vêm antes; o resto fica na ordem do menu.
 */
export function searchScreens<T extends MenuScreen>(groups: MenuGroup<T>[], query: string): (T & { group: string })[] {
  const words = fold(query).split(/\s+/).filter(Boolean);
  if (words.length === 0) return [];
  const seen = new Set<string>();
  return groups
    .flatMap((group) => group.links.map((link) => ({ ...link, group: group.label })))
    .filter((link) => {
      // A mesma tela nos Favoritos e no grupo dela aparece uma vez só.
      if (seen.has(link.href)) return false;
      const text = fold(`${link.label} ${link.group}`);
      const match = words.every((word) => text.includes(word));
      if (match) seen.add(link.href);
      return match;
    })
    .sort((a, b) => Number(!fold(a.label).startsWith(words[0])) - Number(!fold(b.label).startsWith(words[0])));
}
