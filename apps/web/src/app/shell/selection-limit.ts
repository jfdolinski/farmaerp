/** Seleção com teto: ficam as primeiras marcadas, e `cut` diz quantas não couberam. */
export function limitSelection(next: ReadonlySet<string>, limit: number): { selected: Set<string>; cut: number } {
  return { selected: new Set([...next].slice(0, limit)), cut: Math.max(0, next.size - limit) };
}
