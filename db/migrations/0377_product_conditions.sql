-- Up Migration

-- Aba "Condições" do cadastro do produto: tudo o que vale (ou já valeu) para ele num lugar só.
-- Junta os descontos automáticos, os cupons de desconto e as regras (desconto máximo, comissão,
-- cashback, tolerância de custo) que alcançam o produto por ele mesmo ou pelo fabricante, pela
-- categoria, pelo grupo ou pelo padrão da loja. O alcance é o da classificação de hoje.
-- Só consulta. Ficam de fora o DVA (verba da loja, não do produto) e o PBM (quem responde é o programa).

CREATE FUNCTION app.product_conditions(p_product_id uuid, p_status text DEFAULT 'active', p_page integer DEFAULT 1) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c_size constant integer := 50;
  v_group uuid := app.current_user_group();
  v_branches uuid[];
  v_network boolean;
  v_subject jsonb;
  v_winning uuid[];
  v_page integer := LEAST(GREATEST(COALESCE(p_page, 1), 1), 100000);
  v_result jsonb;
BEGIN
  SELECT COALESCE(pg_catalog.array_agg(DISTINCT x.id), '{}'::uuid[]) INTO v_branches
    FROM pg_catalog.unnest(app.permitted_branch_ids('rules.view') || app.permitted_branch_ids('rules.manage')) x(id);
  v_network := app.has_permission('rules.view', NULL) OR app.has_permission('rules.manage', NULL);
  IF v_group IS NULL OR (pg_catalog.cardinality(v_branches) = 0 AND NOT v_network) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Condições do produto sem rules.view.';
  END IF;
  IF p_status IS NULL OR p_status NOT IN ('active', 'scheduled', 'paused', 'expired', 'ended', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Situação do filtro de condições inválida.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.product p WHERE p.id = p_product_id AND p.economic_group_id = v_group AND p.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  v_subject := app.product_discount_subject(p_product_id);

  -- De cada tipo de regra só uma vale em cada filial: a mais específica.
  SELECT COALESCE(pg_catalog.array_agg(DISTINCT w.rule_id), '{}'::uuid[]) INTO v_winning
    FROM pg_catalog.unnest(v_branches) b(id)
    CROSS JOIN public.rule_type t
    CROSS JOIN LATERAL app.resolve_product_rule(t.code, p_product_id, b.id) w
   WHERE t.deleted_at IS NULL;

  WITH discounts AS (
    SELECT 'discount' AS source, r.id, r.name, r.level,
           COALESCE(g.name, m.name, pc.name) AS target_name,
           CASE WHEN r.branch_id IS NULL THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array(b.name) END AS branches,
           r.valid_from AS starts_at, r.valid_to AS ends_at, r.deleted_at AS ended_at,
           CASE WHEN r.deleted_at IS NOT NULL THEN u.name END AS ended_by, r.reason,
           CASE
             WHEN r.deleted_at IS NOT NULL THEN 'ended'
             WHEN r.valid_to <= pg_catalog.now() THEN 'expired'
             WHEN r.valid_from > pg_catalog.now() THEN 'scheduled'
             ELSE 'active'
           END AS status,
           -- Por peso não há unidades para contar: o caixa não dá estes dois.
           CASE WHEN r.kind IN ('buy_x_pay_y', 'quantity') AND v_subject ? 'sold_by_weight' THEN 'weight' END AS note,
           pg_catalog.jsonb_build_object(
             'kind', r.kind, 'percent', r.percent, 'promo_price', r.promo_price, 'buy_quantity', r.buy_quantity,
             'pay_quantity', r.pay_quantity, 'min_quantity', r.min_quantity, 'payment_method', r.payment_method,
             'customer_group_name', cg.name, 'agreement_name', a.name, 'min_total', r.min_total, 'coupon', r.coupon,
             'stacking', r.stacking) AS data
      FROM public.discount_rule r
      LEFT JOIN public.branch b ON b.id = r.branch_id
      LEFT JOIN public.product_group g ON g.id = r.product_group_id
      LEFT JOIN public.catalog_manufacturer m ON m.id = r.manufacturer_id
      LEFT JOIN public.product_category pc ON pc.id = r.category_id
      LEFT JOIN public.customer_group cg ON cg.id = r.customer_group_id
      LEFT JOIN public.agreement a ON a.id = r.agreement_id
      LEFT JOIN public.user_account u ON u.id = r.updated_by
     WHERE r.economic_group_id = v_group
       AND CASE WHEN r.branch_id IS NULL THEN v_network ELSE r.branch_id = ANY (v_branches) END
       AND (r.level = 'store_default'
            OR COALESCE(r.product_id, r.product_group_id, r.manufacturer_id, r.category_id)::text
               = v_subject ->> CASE r.level WHEN 'product' THEN 'id' ELSE r.level || '_id' END)
  ), rules AS (
    SELECT 'rule' AS source, r.id, t.name, r.level,
           COALESCE(g.name, m.name, pc.name) AS target_name,
           CASE WHEN r.branch_id IS NULL THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array(b.name) END AS branches,
           r.valid_from AS starts_at, r.valid_to AS ends_at, r.deleted_at AS ended_at,
           CASE WHEN r.deleted_at IS NOT NULL THEN u.name END AS ended_by, r.reason,
           CASE
             WHEN r.deleted_at IS NOT NULL THEN 'ended'
             WHEN r.valid_to <= pg_catalog.now() THEN 'expired'
             WHEN r.valid_from > pg_catalog.now() THEN 'scheduled'
             ELSE 'active'
           END AS status,
           NULL::text AS note,
           pg_catalog.jsonb_build_object('kind', t.code, 'unit', t.unit, 'value', r.value) AS data
      FROM public.product_rule r
      JOIN public.rule_type t ON t.id = r.rule_type_id
      LEFT JOIN public.branch b ON b.id = r.branch_id
      LEFT JOIN public.product_group g ON g.id = r.product_group_id
      LEFT JOIN public.catalog_manufacturer m ON m.id = r.manufacturer_id
      LEFT JOIN public.product_category pc ON pc.id = r.category_id
      LEFT JOIN public.user_account u ON u.id = r.updated_by
     WHERE r.economic_group_id = v_group
       AND (r.branch_id IS NULL OR r.branch_id = ANY (v_branches))
       AND (r.level = 'store_default'
            OR COALESCE(r.product_id, r.product_group_id, r.manufacturer_id, r.category_id)::text
               = v_subject ->> CASE r.level WHEN 'product' THEN 'id' ELSE r.level || '_id' END)
  ), coupons AS (
    SELECT 'coupon' AS source, c.id, c.name,
           CASE WHEN dep.names IS NULL THEN 'store_default' ELSE 'department' END AS level,
           dep.names AS target_name,
           (SELECT COALESCE(pg_catalog.jsonb_agg(b.name ORDER BY b.name), '[]'::jsonb)
              FROM public.coupon_campaign_branch cb JOIN public.branch b ON b.id = cb.branch_id
             WHERE cb.campaign_id = c.id AND cb.deleted_at IS NULL) AS branches,
           c.valid_from::timestamp AT TIME ZONE 'America/Sao_Paulo' AS starts_at,
           (c.valid_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo' AS ends_at,
           c.ended_at, CASE WHEN c.ended_at IS NOT NULL THEN u.name END AS ended_by, NULL::text AS reason,
           CASE
             WHEN c.ended_at IS NOT NULL THEN 'ended'
             WHEN c.valid_to < app.local_today() THEN 'expired'
             WHEN NOT c.active THEN 'paused'
             WHEN c.valid_from > app.local_today() THEN 'scheduled'
             ELSE 'active'
           END AS status,
           NULL::text AS note,
           pg_catalog.jsonb_build_object(
             'origin', c.origin, 'discount_kind', c.discount_kind, 'discount_value', c.discount_value, 'min_total', c.min_total,
             'code', c.code, 'partner_name', c.partner_name, 'period_total', c.period_total, 'period_days', c.period_days,
             'validity_days', c.validity_days, 'once_per_customer', c.once_per_customer) AS data
      FROM public.coupon_campaign c
      LEFT JOIN public.user_account u ON u.id = c.updated_by
      LEFT JOIN LATERAL (
        SELECT pg_catalog.string_agg(pc.name, ', ' ORDER BY pc.name) AS names
          FROM public.coupon_campaign_department cd JOIN public.product_category pc ON pc.id = cd.category_id
         WHERE cd.campaign_id = c.id AND cd.deleted_at IS NULL
      ) dep ON true
     WHERE c.economic_group_id = v_group AND c.deleted_at IS NULL
       AND app.coupon_product_allowed(c.id, p_product_id)
       AND EXISTS (SELECT 1 FROM pg_catalog.unnest(v_branches) x(id) WHERE app.coupon_branch_allowed(c.id, x.id))
  ), found AS MATERIALIZED (
    SELECT * FROM discounts UNION ALL SELECT * FROM rules UNION ALL SELECT * FROM coupons
  ), filtered AS (
    SELECT f.source, f.id, f.name, f.level, f.target_name, f.branches, f.starts_at, f.ends_at, f.ended_at, f.ended_by,
           f.reason, f.status, f.data,
           CASE WHEN f.source = 'rule' AND f.status = 'active' AND f.id <> ALL (v_winning) THEN 'overridden' ELSE f.note END AS note,
           pg_catalog.row_number() OVER (
             ORDER BY pg_catalog.array_position(ARRAY['active', 'scheduled', 'paused', 'expired', 'ended'], f.status),
                      CASE WHEN f.status = 'active' THEN pg_catalog.array_position(ARRAY['discount', 'coupon', 'rule'], f.source) END,
                      COALESCE(f.ended_at, f.ends_at, f.starts_at) DESC, f.id) AS place
      FROM found f
     WHERE p_status = 'all' OR f.status = p_status
  )
  SELECT pg_catalog.jsonb_build_object(
           'page', v_page, 'page_size', c_size,
           'total', (SELECT pg_catalog.count(*) FROM filtered),
           'counts', (SELECT COALESCE(pg_catalog.jsonb_object_agg(s.status, s.quantity), '{}'::jsonb)
                        FROM (SELECT f.status, pg_catalog.count(*) AS quantity FROM found f GROUP BY f.status) s),
           -- Falso: a pessoa só vê as filiais dela, e os descontos da rede inteira ficam de fora.
           'network', v_network,
           'rows', COALESCE((
             SELECT pg_catalog.jsonb_agg((pg_catalog.to_jsonb(x) - 'place') ORDER BY x.place)
               FROM filtered x
              WHERE x.place > (v_page - 1) * c_size AND x.place <= v_page * c_size), '[]'::jsonb))
    INTO v_result;
  RETURN v_result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.product_conditions(uuid, text, integer) TO farmaerp_app;
