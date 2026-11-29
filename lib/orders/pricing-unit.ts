/**
 * יחידת תמחור של שורת הזמנה: לפי קוב / לפי מ״ר / ליחידה.
 * ראו sql/patch-2026-11-order-items-pricing-unit.sql — ה-DB מחשב את line_subtotal:
 *   m3   = אורך × רוחב × גובה × כמות × מחיר
 *   m2   = אורך × רוחב × כמות × מחיר
 *   unit = כמות × מחיר
 */
import type { OrderPricingUnitDb } from "@/lib/db/types";

export type { OrderPricingUnitDb };

export const ORDER_PRICING_UNIT_OPTIONS: {
  value: OrderPricingUnitDb;
  label: string;
}[] = [
  { value: "m3", label: "לקו״ב" },
  { value: "m2", label: "למ״ר" },
  { value: "unit", label: "ליחידה" },
];

export function orderPriceLabel(unit: OrderPricingUnitDb): string {
  if (unit === "m2") return "מחיר למ״ר";
  if (unit === "unit") return "מחיר ליחידה";
  return "מחיר לקו״ב";
}

/** סיומת יחידה למחיר: "/מ״ר", "/יח׳" או "" לקוב */
export function orderPriceUnitSuffix(unit: OrderPricingUnitDb): string {
  if (unit === "m2") return " /מ״ר";
  if (unit === "unit") return " /יח׳";
  return "";
}

/** מחיר לפי יחידה → שווה-ערך לקוב (לתאימות לאחור ולפריט מלאי חדש) */
export function pricePerM3Equivalent(ln: {
  pricing_unit: OrderPricingUnitDb;
  unit_price: number;
  length_m: number;
  width_m: number;
  height_m: number;
}): number {
  if (ln.pricing_unit === "m2") {
    return ln.height_m > 0 ? ln.unit_price / ln.height_m : 0;
  }
  if (ln.pricing_unit === "unit") {
    const vol = ln.length_m * ln.width_m * ln.height_m;
    return vol > 0 ? ln.unit_price / vol : 0;
  }
  return ln.unit_price;
}

type StoredLine = {
  length_m: number;
  width_m: number;
  height_m: number;
  quantity: number;
  price_per_m3: number;
  pricing_unit?: OrderPricingUnitDb | null;
  price_per_m2?: number | null;
  price_per_unit?: number | null;
  inventory_pricing_unit?: "m3" | "m2" | null;
};

/**
 * איך להציג שורה שמורה: יחידת התמחור של השורה; בשורות ישנות (קוב) שמשלוח
 * המלאי שלהן מתומחר למ״ר — כמו קודם, למ״ר.
 */
export function lineDisplayUnit(ln: StoredLine): OrderPricingUnitDb {
  if (ln.pricing_unit === "m2" || ln.pricing_unit === "unit") {
    return ln.pricing_unit;
  }
  return ln.inventory_pricing_unit === "m2" ? "m2" : "m3";
}

/** המחיר להצגה לפי lineDisplayUnit (לפני מע״מ) */
export function lineDisplayPrice(ln: StoredLine): number {
  const unit = lineDisplayUnit(ln);
  if (unit === "unit") {
    return ln.price_per_unit != null
      ? Number(ln.price_per_unit)
      : Number(ln.price_per_m3) *
          Number(ln.length_m) *
          Number(ln.width_m) *
          Number(ln.height_m);
  }
  if (unit === "m2") {
    return ln.pricing_unit === "m2" && ln.price_per_m2 != null
      ? Number(ln.price_per_m2)
      : Number(ln.price_per_m3) * Number(ln.height_m);
  }
  return Number(ln.price_per_m3);
}

/** שטח השורה במ״ר (אורך × רוחב × כמות) */
export function lineAreaM2(ln: {
  length_m: number;
  width_m: number;
  quantity: number;
}): number {
  return Number(ln.length_m) * Number(ln.width_m) * Number(ln.quantity);
}
