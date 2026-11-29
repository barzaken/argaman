-- תמחור שורות הזמנה: לפי קוב (m3) / לפי מ״ר (m2) / ליחידה (unit).
--
-- להריץ פעם אחת ב-Supabase → SQL Editor. בטוח להרצה חוזרת.
-- הזמנות קיימות לא משתנות: כולן נשארות "לפי קוב" עם אותו סכום בדיוק.
--
-- איך זה עובד:
--   * pricing_unit בכל שורה (ברירת מחדל m3).
--   * price_per_m2 / price_per_unit — המחיר שהוזן (לפני מע״מ) כשהתמחור לא לפי קוב.
--   * price_per_m3 נשאר חובה: בשורות מ״ר/יחידה הוא שווה-ערך לקוב (לתצוגה ולתאימות לאחור).
--   * line_subtotal מחושב לפי היחידה:
--       m3   = אורך × רוחב × גובה × כמות × מחיר לקוב
--       m2   = אורך × רוחב × כמות × מחיר למ״ר
--       unit = כמות × מחיר ליחידה

BEGIN;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'order_pricing_unit') THEN
    CREATE TYPE public.order_pricing_unit AS ENUM ('m3', 'm2', 'unit');
  END IF;
END $$;

-- ה-view נשען על oi.* ועל line_subtotal — מורידים ובונים מחדש בסוף
DROP VIEW IF EXISTS public.order_items_view;

ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS pricing_unit public.order_pricing_unit NOT NULL DEFAULT 'm3',
  ADD COLUMN IF NOT EXISTS price_per_m2 numeric(12,2),
  ADD COLUMN IF NOT EXISTS price_per_unit numeric(12,2);

ALTER TABLE public.order_items DROP COLUMN IF EXISTS line_subtotal;

ALTER TABLE public.order_items
  ADD COLUMN line_subtotal numeric(12,2) GENERATED ALWAYS AS (
    CASE pricing_unit
      WHEN 'm2'::public.order_pricing_unit THEN
        ROUND((length_m * width_m * quantity * price_per_m2)::numeric, 2)
      WHEN 'unit'::public.order_pricing_unit THEN
        ROUND((quantity * price_per_unit)::numeric, 2)
      ELSE
        ROUND(((length_m * width_m * height_m * quantity) * price_per_m3)::numeric, 2)
    END
  ) STORED;

ALTER TABLE public.order_items
  DROP CONSTRAINT IF EXISTS order_items_pricing_prices_chk;

ALTER TABLE public.order_items
  ADD CONSTRAINT order_items_pricing_prices_chk CHECK (
    (pricing_unit = 'm3'::public.order_pricing_unit)
    OR (pricing_unit = 'm2'::public.order_pricing_unit AND price_per_m2 IS NOT NULL)
    OR (pricing_unit = 'unit'::public.order_pricing_unit AND price_per_unit IS NOT NULL)
  );

COMMENT ON COLUMN public.order_items.pricing_unit IS
  'יחידת תמחור: m3=לפי קוב, m2=לפי מ״ר, unit=ליחידה';
COMMENT ON COLUMN public.order_items.price_per_m2 IS 'מחיר למ״ר לפני מע״מ (כש-pricing_unit=m2)';
COMMENT ON COLUMN public.order_items.price_per_unit IS 'מחיר ליחידה לפני מע״מ (כש-pricing_unit=unit)';
COMMENT ON COLUMN public.order_items.price_per_m3 IS
  'מחיר לקוב לפני מע״מ. בשורות מ״ר/יחידה: שווה-ערך לקוב (לתצוגה בלבד)';

CREATE VIEW public.order_items_view AS
SELECT
  oi.*,
  o.order_number,
  o.customer_id,
  o.priority AS order_priority,
  o.supply_due_date AS order_supply_due_date,
  o.status AS order_status,
  c.name AS customer_name,
  s.name AS stone_name,
  s.color_hex AS stone_color_hex,
  inv.volume_m3 AS inventory_shipment_volume_m3,
  inv.pricing_unit AS inventory_pricing_unit,
  inv.price_per_m2 AS inventory_price_per_m2
FROM public.order_items oi
JOIN public.orders o ON o.id = oi.order_id
JOIN public.customers c ON c.id = o.customer_id
JOIN public.stones s ON s.id = oi.stone_id
JOIN public.inventory_items inv ON inv.id = oi.inventory_item_id;

ALTER VIEW public.order_items_view SET (security_invoker = true);
REVOKE ALL ON public.order_items_view FROM anon, authenticated;
GRANT SELECT ON public.order_items_view TO authenticated;

-- -----------------------------------------------------------------------------
-- יצירת הזמנה: מקבל pricing_unit + unit_price לכל שורה (ברירת מחדל: קוב)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_create_order_with_items(
  p_customer_id uuid,
  p_priority priority,
  p_supply_due_date date,
  p_signature_url text,
  p_vat_rate numeric,
  p_vat_included boolean,
  p_items jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_order_id uuid;
  v_elem jsonb;
  v_stone_id uuid;
  v_inv_id uuid;
  v_len numeric;
  v_wid numeric;
  v_hgt numeric;
  v_qty integer;
  v_unit public.order_pricing_unit;
  v_price numeric;
  v_price_ex numeric;
  v_price_m3 numeric;
  v_avail integer;
  v_subtotal numeric;
  v_factor numeric;
  inv public.inventory_items%ROWTYPE;
BEGIN
  IF p_vat_rate IS NULL OR p_vat_rate < 0 THEN
    RAISE EXCEPTION 'invalid vat_rate';
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'items required';
  END IF;

  v_factor := 1 + p_vat_rate;

  INSERT INTO public.orders (
    customer_id, priority, supply_due_date, signature_url,
    vat_rate, vat_included, subtotal, vat_amount, total
  ) VALUES (
    p_customer_id, p_priority, p_supply_due_date, p_signature_url,
    p_vat_rate, COALESCE(p_vat_included, false), 0, 0, 0
  )
  RETURNING id INTO v_order_id;

  FOR v_elem IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    v_stone_id := (v_elem->>'stone_id')::uuid;
    v_inv_id := (v_elem->>'inventory_item_id')::uuid;
    v_len := (v_elem->>'length_m')::numeric;
    v_wid := (v_elem->>'width_m')::numeric;
    v_hgt := (v_elem->>'height_m')::numeric;
    v_qty := (v_elem->>'quantity')::integer;
    v_unit := COALESCE(
      NULLIF(v_elem->>'pricing_unit', '')::public.order_pricing_unit,
      'm3'::public.order_pricing_unit
    );
    IF v_unit = 'm3'::public.order_pricing_unit THEN
      v_price := COALESCE(v_elem->>'unit_price', v_elem->>'price_per_m3')::numeric;
    ELSE
      v_price := (v_elem->>'unit_price')::numeric;
    END IF;

    IF v_stone_id IS NULL OR v_inv_id IS NULL OR v_qty IS NULL OR v_price IS NULL THEN
      RAISE EXCEPTION 'invalid item payload';
    END IF;

    IF v_len IS NULL OR v_wid IS NULL OR v_hgt IS NULL
       OR v_len <= 0 OR v_wid <= 0 OR v_hgt <= 0 THEN
      RAISE EXCEPTION 'invalid dimensions';
    END IF;

    IF v_qty <= 0 OR v_price < 0 THEN
      RAISE EXCEPTION 'invalid quantity or price';
    END IF;

    IF p_vat_included THEN
      v_price_ex := ROUND((v_price / v_factor)::numeric, 4);
    ELSE
      v_price_ex := v_price;
    END IF;

    -- שווה-ערך לקוב (לתצוגה ולתאימות לאחור)
    v_price_m3 := CASE v_unit
      WHEN 'm2'::public.order_pricing_unit THEN ROUND((v_price_ex / v_hgt)::numeric, 2)
      WHEN 'unit'::public.order_pricing_unit THEN
        ROUND((v_price_ex / (v_len * v_wid * v_hgt))::numeric, 2)
      ELSE v_price_ex
    END;

    SELECT * INTO STRICT inv FROM public.inventory_items WHERE id = v_inv_id FOR UPDATE;

    IF inv.stone_id <> v_stone_id THEN
      RAISE EXCEPTION 'stone does not match inventory shipment';
    END IF;

    v_avail := inv.quantity_total - inv.quantity_reserved - inv.quantity_delivered;
    IF v_avail < v_qty THEN
      RAISE EXCEPTION 'insufficient quantity for inventory %', v_inv_id;
    END IF;

    INSERT INTO public.order_items (
      order_id, stone_id, inventory_item_id,
      length_m, width_m, height_m, quantity,
      pricing_unit, price_per_m3, price_per_m2, price_per_unit
    ) VALUES (
      v_order_id, v_stone_id, v_inv_id,
      v_len, v_wid, v_hgt, v_qty,
      v_unit,
      v_price_m3,
      CASE WHEN v_unit = 'm2'::public.order_pricing_unit THEN v_price_ex END,
      CASE WHEN v_unit = 'unit'::public.order_pricing_unit THEN v_price_ex END
    );

    UPDATE public.inventory_items
    SET quantity_reserved = quantity_reserved + v_qty
    WHERE id = v_inv_id;
  END LOOP;

  SELECT COALESCE(SUM(line_subtotal), 0) INTO v_subtotal
  FROM public.order_items
  WHERE order_id = v_order_id;

  UPDATE public.orders
  SET
    subtotal = v_subtotal,
    vat_amount = ROUND((v_subtotal * p_vat_rate)::numeric, 2),
    total = ROUND((v_subtotal * (1 + p_vat_rate))::numeric, 2)
  WHERE id = v_order_id;

  RETURN v_order_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.crm_create_order_with_items(uuid, public.priority, date, text, numeric, boolean, jsonb) TO authenticated;

-- -----------------------------------------------------------------------------
-- המרת הצעת מחיר להזמנה: שומרת את יחידת התמחור של ההצעה (במקום להמיר לקוב)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_create_order_from_quote(
  p_quote_id uuid,
  p_priority public.priority,
  p_supply_due_date date,
  p_signature_url text,
  p_items jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_quote public.quotes%ROWTYPE;
  v_order_id uuid;
  v_elem jsonb;
  v_quote_item_id uuid;
  v_inv_id uuid;
  v_unit public.order_pricing_unit;
  v_price_m3 numeric;
  v_avail integer;
  v_subtotal numeric;
  v_item_count integer;
  inv public.inventory_items%ROWTYPE;
  qi public.quote_items%ROWTYPE;
BEGIN
  SELECT * INTO STRICT v_quote FROM public.quotes WHERE id = p_quote_id FOR UPDATE;

  IF v_quote.status <> 'open'::public.quote_status THEN
    RAISE EXCEPTION 'quote is not open';
  END IF;

  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'items required';
  END IF;

  SELECT COUNT(*)::integer INTO v_item_count
  FROM public.quote_items
  WHERE quote_id = p_quote_id;

  IF v_item_count <> jsonb_array_length(p_items) THEN
    RAISE EXCEPTION 'item mapping count mismatch';
  END IF;

  INSERT INTO public.orders (
    customer_id, priority, supply_due_date, signature_url,
    vat_rate, vat_included, subtotal, vat_amount, total
  ) VALUES (
    v_quote.customer_id, p_priority, p_supply_due_date, p_signature_url,
    v_quote.vat_rate, v_quote.vat_included, 0, 0, 0
  )
  RETURNING id INTO v_order_id;

  FOR v_elem IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    v_quote_item_id := (v_elem->>'quote_item_id')::uuid;
    v_inv_id := (v_elem->>'inventory_item_id')::uuid;

    IF v_quote_item_id IS NULL OR v_inv_id IS NULL THEN
      RAISE EXCEPTION 'invalid item mapping payload';
    END IF;

    SELECT * INTO STRICT qi
    FROM public.quote_items
    WHERE id = v_quote_item_id AND quote_id = p_quote_id;

    v_unit := COALESCE(qi.pricing_unit::text, 'm3')::public.order_pricing_unit;
    v_price_m3 := ROUND(public.quote_item_price_per_m3_for_order(
      qi.pricing_unit, qi.length_m, qi.width_m, qi.height_m,
      qi.price_per_m3, qi.price_per_m2, qi.price_per_unit
    ), 2);

    IF v_price_m3 IS NULL OR v_price_m3 < 0 THEN
      RAISE EXCEPTION 'invalid derived price for quote item %', v_quote_item_id;
    END IF;

    SELECT * INTO STRICT inv FROM public.inventory_items WHERE id = v_inv_id FOR UPDATE;

    IF inv.stone_id <> qi.stone_id THEN
      RAISE EXCEPTION 'stone does not match inventory shipment';
    END IF;

    v_avail := inv.quantity_total - inv.quantity_reserved - inv.quantity_delivered;
    IF v_avail < qi.quantity THEN
      RAISE EXCEPTION 'insufficient quantity for inventory %', v_inv_id;
    END IF;

    INSERT INTO public.order_items (
      order_id, stone_id, inventory_item_id,
      length_m, width_m, height_m, quantity,
      pricing_unit, price_per_m3, price_per_m2, price_per_unit
    ) VALUES (
      v_order_id, qi.stone_id, v_inv_id,
      qi.length_m, qi.width_m, qi.height_m, qi.quantity,
      v_unit,
      CASE WHEN v_unit = 'm3'::public.order_pricing_unit THEN qi.price_per_m3 ELSE v_price_m3 END,
      CASE WHEN v_unit = 'm2'::public.order_pricing_unit THEN qi.price_per_m2 END,
      CASE WHEN v_unit = 'unit'::public.order_pricing_unit THEN qi.price_per_unit END
    );

    UPDATE public.inventory_items
    SET quantity_reserved = quantity_reserved + qi.quantity
    WHERE id = v_inv_id;
  END LOOP;

  SELECT COALESCE(SUM(line_subtotal), 0) INTO v_subtotal
  FROM public.order_items
  WHERE order_id = v_order_id;

  UPDATE public.orders
  SET
    subtotal = v_subtotal,
    vat_amount = ROUND((v_subtotal * v_quote.vat_rate)::numeric, 2),
    total = ROUND((v_subtotal * (1 + v_quote.vat_rate))::numeric, 2)
  WHERE id = v_order_id;

  UPDATE public.quotes
  SET
    status = 'converted'::public.quote_status,
    converted_order_id = v_order_id
  WHERE id = p_quote_id;

  RETURN v_order_id;
END;
$$;

COMMIT;

-- רענון ה-schema cache של ה-API
NOTIFY pgrst, 'reload schema';
