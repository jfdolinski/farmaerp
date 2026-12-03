-- Up Migration

-- Atualização do painel: uma por vez. A rotina roda em cada instância da API; duas ao mesmo tempo
-- faziam o mesmo trabalho pesado duas vezes, a segunda esperando a primeira. A função passa a pegar
-- uma trava e, se outra atualização está em andamento, sai sem fazer nada (devolve NULL).
-- O resto da função não muda.

CREATE OR REPLACE FUNCTION app.refresh_dashboard()
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_start timestamptz := pg_catalog.clock_timestamp();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_at timestamptz;
BEGIN
  PERFORM app.require_dashboard_worker();
  -- Uma atualização por vez. Com mais de uma instância da API (ou uma reiniciando enquanto a outra
  -- atualiza), a segunda esperava a primeira terminar e refazia todo o trabalho logo em seguida.
  -- Agora ela sai na hora, sem atualizar: devolve NULL. A trava vale até o fim da transação.
  IF NOT pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtextextended('app.refresh_dashboard', 0)) THEN
    RETURN NULL;
  END IF;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_sale_line;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_payment;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_purchase_line;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_return_line;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_stock;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_batch;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_customer_sale;
  INSERT INTO public.dashboard_stock_day (
    economic_group_id, branch_id, day, category_id, manufacturer_key, cost_value, price_value, products_with_stock,
    rupture, stopped, stopped_value)
  SELECT s.economic_group_id, s.branch_id, v_today, s.category_id, s.manufacturer_key,
         COALESCE(sum(s.cost_value), 0), COALESCE(sum(s.price_value), 0),
         count(*) FILTER (WHERE s.quantity > 0),
         count(*) FILTER (WHERE s.quantity <= 0 AND s.sold_30d > 0),
         count(*) FILTER (WHERE s.quantity > 0 AND (s.last_sale_day IS NULL OR s.last_sale_day <= v_today - 90)),
         COALESCE(sum(s.cost_value) FILTER (WHERE s.quantity > 0 AND (s.last_sale_day IS NULL OR s.last_sale_day <= v_today - 90)), 0)
    FROM public.mv_dash_stock s
   GROUP BY s.economic_group_id, s.branch_id, s.category_id, s.manufacturer_key
  ON CONFLICT (day, branch_id, (COALESCE(category_id, '00000000-0000-0000-0000-000000000000'::uuid)), (COALESCE(manufacturer_key, '')))
    WHERE deleted_at IS NULL
  DO UPDATE SET cost_value = EXCLUDED.cost_value, price_value = EXCLUDED.price_value,
                products_with_stock = EXCLUDED.products_with_stock, rupture = EXCLUDED.rupture,
                stopped = EXCLUDED.stopped, stopped_value = EXCLUDED.stopped_value;
  INSERT INTO public.dashboard_refresh (refreshed_at, duration_ms)
  VALUES (v_start, GREATEST(0, (EXTRACT(EPOCH FROM pg_catalog.clock_timestamp() - v_start) * 1000)::integer))
  RETURNING refreshed_at INTO v_at;
  RETURN v_at;
END;
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
