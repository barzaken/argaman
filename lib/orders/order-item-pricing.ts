import type { createClient } from "@/lib/supabase/server";
import type { OrderPricingUnitDb } from "@/lib/db/types";

type Supabase = Awaited<ReturnType<typeof createClient>>;

export type OrderItemPricing = {
  pricing_unit: OrderPricingUnitDb;
  price_per_m2: number | null;
  price_per_unit: number | null;
};

/**
 * יחידת התמחור והמחיר שהוזן לכל שורת הזמנה (לשורות תעודת משלוח, שמחזיקות
 * רק price_per_m3). אם העמודות עוד לא קיימות ב-DB (לפני
 * patch-2026-11-order-items-pricing-unit.sql) — מפה ריקה, והכל מוצג לפי קוב כמו קודם.
 */
export async function loadOrderItemPricing(
  supabase: Supabase,
  orderItemIds: string[]
): Promise<Map<string, OrderItemPricing>> {
  const ids = [...new Set(orderItemIds.filter(Boolean))];
  if (ids.length === 0) return new Map();
  const { data, error } = await supabase
    .from("order_items")
    .select("id, pricing_unit, price_per_m2, price_per_unit")
    .in("id", ids);
  if (error || !data) return new Map();
  return new Map(
    (data as Record<string, unknown>[]).map((r) => [
      String(r.id),
      {
        pricing_unit: (r.pricing_unit as OrderPricingUnitDb | null) ?? "m3",
        price_per_m2: r.price_per_m2 == null ? null : Number(r.price_per_m2),
        price_per_unit:
          r.price_per_unit == null ? null : Number(r.price_per_unit),
      },
    ])
  );
}
