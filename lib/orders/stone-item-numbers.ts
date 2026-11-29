type ItemLine = {
  stone_id: string | null | undefined;
  /** יחידת תמחור — אותה אבן בתמחור שונה היא פריט נפרד */
  pricing_unit?: string | null;
};

/** מפתח פריט: אבן + יחידת תמחור (ריק כשלא נבחרה אבן) */
export function stoneItemKey(ln: ItemLine): string {
  const sid = ln.stone_id?.trim();
  if (!sid) return "";
  return `${sid}|${ln.pricing_unit ?? "m3"}`;
}

/**
 * Assign sequential "פריט N" numbers by stone type + pricing unit
 * (same stone and same pricing → same number). Look up with stoneItemKey(line).
 */
export function buildStoneItemNumberMap(lines: ItemLine[]): Map<string, number> {
  const map = new Map<string, number>();
  let next = 1;
  for (const ln of lines) {
    const k = stoneItemKey(ln);
    if (!k || map.has(k)) continue;
    map.set(k, next);
    next += 1;
  }
  return map;
}

export function getStoneItemNumber(
  lines: ItemLine[],
  index: number
): number | null {
  const ln = lines[index];
  if (!ln) return null;
  const k = stoneItemKey(ln);
  if (!k) return null;
  return buildStoneItemNumberMap(lines).get(k) ?? null;
}

export type StoneLineGroup<T extends { key: string; stone_id: string }> = {
  /** stone|unit when a stone is assigned, otherwise empty-${line.key} */
  groupKey: string;
  stone_id: string;
  itemNumber: number | null;
  lines: T[];
};

/** Group form lines into one block per stone type + pricing unit. */
export function groupLinesByStone<
  T extends { key: string; stone_id: string; pricing_unit?: string | null },
>(lines: T[]): StoneLineGroup<T>[] {
  const groups: StoneLineGroup<T>[] = [];
  const byKey = new Map<string, StoneLineGroup<T>>();
  const numbers = buildStoneItemNumberMap(lines);

  for (const ln of lines) {
    const k = stoneItemKey(ln);
    if (k) {
      let group = byKey.get(k);
      if (!group) {
        group = {
          groupKey: k,
          stone_id: ln.stone_id.trim(),
          itemNumber: numbers.get(k) ?? null,
          lines: [],
        };
        byKey.set(k, group);
        groups.push(group);
      }
      group.lines.push(ln);
    } else {
      groups.push({
        groupKey: `empty-${ln.key}`,
        stone_id: "",
        itemNumber: null,
        lines: [ln],
      });
    }
  }

  return groups;
}
