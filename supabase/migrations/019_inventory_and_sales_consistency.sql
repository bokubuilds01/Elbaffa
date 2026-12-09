-- ============================================================
-- El BAFFA - Migration 019: inventory & sales consistency
--   * Invoice deletion now removes the closed order too, so the
--     dashboard/reports/profit stop counting deleted invoices.
--   * Profit/report helpers ignore closed orders whose sale was
--     deleted (legacy orphans left by earlier delete implementations).
--   * Quick-sale "most used" counts only real sales.
--   * No table/row deletion happens here; this migration only
--     redefines functions.
-- ============================================================

-- ------------------------------------------------------------------
-- 1. Owner profit: only count orders that still have an invoice.
-- ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_owner_profit()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_earned NUMERIC; v_paid NUMERIC; v_balance NUMERIC;
BEGIN
  IF NOT public.is_active_employee() THEN
    RAISE EXCEPTION 'غير مصرح';
  END IF;

  SELECT COALESCE(SUM((oi.unit_price - pr.cost_price) * oi.quantity), 0)
    INTO v_earned
    FROM order_items oi
    JOIN orders o ON o.id = oi.order_id AND o.status = 'closed'
    JOIN products pr ON pr.id = oi.product_id
    WHERE o.closed_at >= date_trunc('month', now())
      AND EXISTS (SELECT 1 FROM public.sales s WHERE s.order_id = o.id);

  SELECT COALESCE(SUM(amount), 0)
    INTO v_paid
    FROM public.owner_payouts
    WHERE created_at >= date_trunc('month', now());

  v_balance := GREATEST(v_earned - v_paid, 0);
  RETURN jsonb_build_object('earned', v_earned, 'paid', v_paid, 'balance', v_balance);
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_owner_profit() TO authenticated;
REVOKE EXECUTE ON FUNCTION public.get_owner_profit() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.get_owner_profit() FROM anon;

-- ------------------------------------------------------------------
-- 2. Closeable months: items/profit count only orders with a sale.
--    "orders" intentionally still counts every closed order so a month
--    containing legacy orphans can still be cleaned up.
-- ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_closeable_months()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_result JSONB;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح';
  END IF;

  WITH base AS (
    SELECT o.id AS order_id, o.closed_at
    FROM orders o
    WHERE o.closed_at IS NOT NULL
      AND o.closed_at < date_trunc('month', now())
  ),
  by_month AS (
    SELECT
      EXTRACT(YEAR FROM closed_at)::INT  AS year,
      EXTRACT(MONTH FROM closed_at)::INT AS month,
      COUNT(*)::INT                      AS orders
    FROM base
    GROUP BY 1, 2
  )
  SELECT COALESCE(jsonb_agg(row_to_json(m) ORDER BY m.year DESC, m.month DESC), '[]'::jsonb)
    INTO v_result
  FROM (
    SELECT
      b.year,
      b.month,
      b.orders,
      (SELECT COUNT(*)::INT FROM order_items oi
         JOIN base bb ON bb.order_id = oi.order_id
         JOIN sales s ON s.order_id = bb.order_id
        WHERE bb.closed_at >= make_date(b.year, b.month, 1)
          AND bb.closed_at <  make_date(b.year, b.month, 1) + interval '1 month') AS items,
      (SELECT COUNT(*)::INT FROM sales s
         JOIN base bb ON bb.order_id = s.order_id
        WHERE bb.closed_at >= make_date(b.year, b.month, 1)
          AND bb.closed_at <  make_date(b.year, b.month, 1) + interval '1 month') AS sales,
      (SELECT COALESCE(SUM((oi.unit_price - pr.cost_price) * oi.quantity), 0)::NUMERIC
         FROM order_items oi
         JOIN base bb ON bb.order_id = oi.order_id
         JOIN sales s ON s.order_id = bb.order_id
         JOIN products pr ON pr.id = oi.product_id
        WHERE bb.closed_at >= make_date(b.year, b.month, 1)
          AND bb.closed_at <  make_date(b.year, b.month, 1) + interval '1 month') AS profit
    FROM by_month b
  ) m;

  RETURN v_result;
END;
$$;

GRANT EXECUTE ON FUNCTION public.list_closeable_months() TO authenticated;
REVOKE EXECUTE ON FUNCTION public.list_closeable_months() FROM PUBLIC;

-- ------------------------------------------------------------------
-- 3. Quick-sale ranking: only count items that belong to a real sale.
-- ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.top_sold_products(p_limit INTEGER DEFAULT 6)
RETURNS TABLE (
  id BIGINT,
  name TEXT,
  barcode TEXT,
  selling_price NUMERIC,
  cost_price NUMERIC,
  stock INTEGER,
  category TEXT,
  low_stock_limit INTEGER
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    p.id, p.name, p.barcode, p.selling_price, p.cost_price, p.stock, p.category, p.low_stock_limit
  FROM products p
  LEFT JOIN (
    SELECT oi.product_id, oi.quantity
      FROM order_items oi
      JOIN sales s ON s.order_id = oi.order_id
  ) oi ON oi.product_id = p.id
  WHERE p.deleted_at IS NULL
  GROUP BY p.id
  ORDER BY COALESCE(SUM(oi.quantity), 0) DESC, p.name
  LIMIT p_limit;
$$;

GRANT EXECUTE ON FUNCTION public.top_sold_products(INTEGER) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.top_sold_products(INTEGER) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.top_sold_products(INTEGER) FROM anon;

-- ------------------------------------------------------------------
-- 4. delete_sale(): refund stock, then remove the invoice AND its
--    closed order (items cascade) so profit/reports drop with it.
-- ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.delete_sale(p_sale_id BIGINT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order_id BIGINT;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح';
  END IF;

  SELECT order_id INTO v_order_id
    FROM public.sales
   WHERE id = p_sale_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'الفاتورة غير موجودة';
  END IF;

  -- Return the sold quantities to the catalog.
  UPDATE public.products pr
     SET stock = pr.stock + x.qty
    FROM (
      SELECT oi.product_id, SUM(oi.quantity)::INTEGER AS qty
        FROM public.order_items oi
       WHERE oi.order_id = v_order_id
       GROUP BY oi.product_id
    ) x
   WHERE pr.id = x.product_id;

  -- Remove the sale's inventory log and the invoice itself.
  DELETE FROM public.inventory_transactions
   WHERE reference_id = v_order_id AND type = 'sale';
  DELETE FROM public.sales WHERE id = p_sale_id;

  -- Remove the closed order only when no other invoice points at it.
  DELETE FROM public.orders o
   WHERE o.id = v_order_id
     AND NOT EXISTS (SELECT 1 FROM public.sales s WHERE s.order_id = o.id);
END;
$$;

GRANT EXECUTE ON FUNCTION public.delete_sale(BIGINT) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.delete_sale(BIGINT) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.delete_sale(BIGINT) FROM anon;

-- ------------------------------------------------------------------
-- 5. admin_delete_sales(): same cleanup for a batch of invoices.
-- ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_delete_sales(p_ids BIGINT[])
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_deleted INTEGER := 0;
  v_orders BIGINT[];
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح';
  END IF;
  IF p_ids IS NULL OR array_length(p_ids, 1) IS NULL THEN
    RETURN 0;
  END IF;

  SELECT array_agg(DISTINCT order_id)
    INTO v_orders
    FROM public.sales
   WHERE id = ANY(p_ids);

  -- Return the sold quantities to the catalog.
  UPDATE public.products pr
     SET stock = pr.stock + x.qty
    FROM (
      SELECT oi.product_id, SUM(oi.quantity)::INTEGER AS qty
        FROM public.order_items oi
        JOIN public.sales s ON s.order_id = oi.order_id
       WHERE s.id = ANY(p_ids)
       GROUP BY oi.product_id
    ) x
   WHERE pr.id = x.product_id;

  IF v_orders IS NOT NULL THEN
    DELETE FROM public.inventory_transactions
     WHERE reference_id = ANY(v_orders) AND type = 'sale';
  END IF;

  DELETE FROM public.sales WHERE id = ANY(p_ids);
  GET DIAGNOSTICS v_deleted = ROW_COUNT;

  IF v_orders IS NOT NULL THEN
    DELETE FROM public.orders o
     WHERE o.id = ANY(v_orders)
       AND NOT EXISTS (SELECT 1 FROM public.sales s WHERE s.order_id = o.id);
  END IF;

  RETURN v_deleted;
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_delete_sales(BIGINT[]) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.admin_delete_sales(BIGINT[]) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.admin_delete_sales(BIGINT[]) FROM anon;
