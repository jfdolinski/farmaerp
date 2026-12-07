-- Up Migration

-- Curva ABC do produto no PDV: a curva do produto na filial do terminal desce junto com os dados do
-- produto, e o recálculo marca para a sincronização só os produtos que mudaram de curva.

CREATE OR REPLACE FUNCTION app.pdv_product_data(p_branch_id uuid, p_ids uuid[])
 RETURNS TABLE(id uuid, data jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT ids.id,
         CASE WHEN app.pdv_product_in_scope(ids.id, p_branch_id) THEN pg_catalog.jsonb_build_object(
           'code', p.code,
           'name', p.display_name,
           'unit', p.unit,
           -- Tipo do produto: o caixa só vende revenda e serviço, e o serviço fica fora da nota.
           'kind', p.kind,
           'manufacturer', COALESCE(m.name, p.own_manufacturer),
           'active_ingredient', cp.active_ingredient,
           'controlled_class', cp.controlled_class,
           'ms_registration', cp.ms_registration,
           -- Sem o Catálogo, vale o NCM/CEST próprio (vindo da importação das notas).
           'ncm', COALESCE(cp.ncm, p.own_ncm),
           'cest', COALESCE(cp.cest, p.own_cest),
           'status', s.status,
           'price', app.effective_price(p.id, p_branch_id),
           'fraction_quantity', p.fraction_quantity,
           'batch_required', app.batch_required(p.id, p_branch_id),
           -- Hierarquia do motor de regras, para o PDV aplicar os descontos automáticos.
           'discount_subject', app.product_discount_subject(p.id),
           -- Desconto máximo em vigor (motor de regras) e até quando vale; vazio é sem regra.
           'max_discount', (SELECT r.value FROM app.resolve_product_rule('max_discount', p.id, p_branch_id) r LIMIT 1),
           'max_discount_until', (SELECT r.valid_to FROM app.resolve_product_rule('max_discount', p.id, p_branch_id) r LIMIT 1),
           'cashback', (SELECT r.value FROM app.resolve_product_rule('cashback', p.id, p_branch_id) r LIMIT 1),
           -- Custo médio da filial (o último do histórico); vazio quando o produto nunca entrou por nota.
           -- O caixa só mostra para quem vê compras.
           'average_cost', (SELECT pc.average_cost FROM public.product_cost pc
                             WHERE pc.product_id = p.id AND pc.branch_id = p_branch_id AND pc.deleted_at IS NULL
                             ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1),
           -- Curva ABC do produto na filial do terminal (A, B, C ou D; vazio é sem curva).
           'abc_curve', (SELECT a.curve FROM public.product_abc a
                          WHERE a.product_id = p.id AND a.branch_id = p_branch_id AND a.deleted_at IS NULL),
           'barcodes', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', pb.id, 'code', pb.code, 'is_primary', pb.is_primary,
                      'fraction_quantity', pb.fraction_quantity) ORDER BY pb.code)
               FROM public.product_barcode pb
              WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.scan_enabled
           ), '[]'::jsonb),
           -- Tributação do Catálogo; sem ela, a própria do cliente (importação), no mesmo formato.
           'taxes', COALESCE((
             SELECT pg_catalog.jsonb_agg(
                      pg_catalog.to_jsonb(t) - ARRAY[
                        'catalog_product_id', 'tax_regime', 'state', 'created_at', 'updated_at', 'deleted_at',
                        'version', 'updated_by', 'trace_id'
                      ] ORDER BY t.valid_from)
               FROM public.catalog_product_tax t
              WHERE t.catalog_product_id = p.catalog_product_id AND t.tax_regime = c.tax_regime
                AND t.state = b.state AND t.deleted_at IS NULL
                AND t.valid_from >= COALESCE((
                  SELECT pg_catalog.max(cur.valid_from) FROM public.catalog_product_tax cur
                   WHERE cur.catalog_product_id = p.catalog_product_id AND cur.tax_regime = c.tax_regime
                     AND cur.state = b.state AND cur.deleted_at IS NULL AND cur.valid_from <= app.local_today()
                ), '-infinity'::date)
           ), (
             SELECT pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
                      'id', r.id,
                      'valid_from', (r.source_emitted_at AT TIME ZONE 'America/Sao_Paulo')::date,
                      'cfop', r.cfop, 'origin', r.origin, 'benefit_code', r.benefit_code,
                      'icms_cst', r.icms_cst, 'icms_csosn', r.icms_csosn, 'icms_rate', r.icms_rate,
                      'pis_cst', r.pis_cst, 'pis_rate', r.pis_rate, 'cofins_cst', r.cofins_cst, 'cofins_rate', r.cofins_rate,
                      'own', true))
               FROM public.product_tax_rule r
              WHERE r.product_id = p.id AND r.tax_regime = c.tax_regime AND r.state = b.state AND r.deleted_at IS NULL
                -- O caixa precisa de PIS e COFINS para montar a nota.
                AND r.pis_cst IS NOT NULL AND r.cofins_cst IS NOT NULL
           ), '[]'::jsonb)
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.product p ON p.id = ids.id
    LEFT JOIN public.branch b ON b.id = p_branch_id
    LEFT JOIN public.company c ON c.id = b.company_id
    LEFT JOIN public.product_branch_status s ON s.product_id = p.id AND s.branch_id = p_branch_id AND s.deleted_at IS NULL
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
$function$;

-- Recalcula uma curva da filial: entram os produtos que agora se encaixam nela e saem (para a curva
-- certa, ou para sem curva) os que estavam nela e não se encaixam mais. Devolve quantos mudaram.
-- Quem mudou é marcado para descer aos caixas da filial.
CREATE OR REPLACE FUNCTION app.product_abc_recalculate(p_branch_id uuid, p_curve text, p_at timestamptz) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  setting public.product_abc_setting := app.product_abc_setting_of(p_branch_id);
  group_id uuid := app.branch_group(p_branch_id);
  last_day date;
  first_day date;
  days numeric;
  changed integer := 0;
BEGIN
  IF p_curve IS NULL OR p_curve NOT IN ('A', 'B', 'C', 'D') OR group_id IS NULL THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Curva ABC de produtos.';
  END IF;
  last_day := (p_at AT TIME ZONE 'America/Sao_Paulo')::date - 1;
  first_day := last_day - (setting.period_days - 1);
  days := app.branch_working_days(p_branch_id, first_day, last_day);

  WITH sold AS (
    SELECT q.product_id, q.quantity FROM app.product_abc_quantities(p_branch_id, first_day, last_day) q
  ), current AS (
    SELECT a.product_id, a.curve FROM public.product_abc a WHERE a.branch_id = p_branch_id AND a.deleted_at IS NULL
  ), measured AS (
    SELECT COALESCE(s.product_id, c.product_id) AS product_id, c.product_id IS NOT NULL AS has_row, c.curve AS old_curve,
           COALESCE(s.quantity, 0) AS quantity,
           CASE WHEN days > 0 THEN pg_catalog.round(COALESCE(s.quantity, 0) / days * 30, 4) ELSE 0 END AS average
      FROM sold s FULL JOIN current c ON c.product_id = s.product_id
  ), decided AS (
    SELECT m.*,
           CASE WHEN m.average >= COALESCE(r.a_min, setting.a_min) THEN 'A'
                WHEN m.average >= COALESCE(r.b_min, setting.b_min) THEN 'B'
                WHEN m.average >= COALESCE(r.c_min, setting.c_min) THEN 'C'
                WHEN m.average >= COALESCE(r.d_min, setting.d_min) THEN 'D' END AS new_curve
      FROM measured m
      JOIN public.product p ON p.id = m.product_id
      LEFT JOIN public.product_abc_category_rule r
        ON r.branch_id = p_branch_id AND r.category_id = p.category_id AND r.deleted_at IS NULL
  ), target AS (
    SELECT * FROM decided d WHERE d.new_curve = p_curve OR (d.has_row AND d.old_curve = p_curve)
  ), saved AS (
    INSERT INTO public.product_abc AS a (economic_group_id, branch_id, product_id, curve, quantity, working_days, monthly_average, calculated_at)
    SELECT group_id, p_branch_id, t.product_id, t.new_curve, t.quantity, days, t.average, p_at FROM target t
    ON CONFLICT (branch_id, product_id) WHERE deleted_at IS NULL
    DO UPDATE SET curve = EXCLUDED.curve, quantity = EXCLUDED.quantity, working_days = EXCLUDED.working_days,
                  monthly_average = EXCLUDED.monthly_average, calculated_at = EXCLUDED.calculated_at
    RETURNING 1
  ), logged AS (
    INSERT INTO public.product_abc_event (
      economic_group_id, branch_id, product_id, from_curve, to_curve, quantity, working_days, monthly_average, period_days, occurred_at
    )
    SELECT group_id, p_branch_id, t.product_id, t.old_curve, t.new_curve, t.quantity, days, t.average, setting.period_days, p_at
      FROM target t WHERE t.old_curve IS DISTINCT FROM t.new_curve
    RETURNING product_id
  )
  -- A curva desce para os caixas da filial junto com os dados do produto.
  SELECT pg_catalog.count(*)::integer INTO changed
    FROM (SELECT app.mark_sync_change('product', l.product_id, group_id, p_branch_id) FROM logged l) marked;

  IF setting.id IS NULL THEN
    INSERT INTO public.product_abc_setting (economic_group_id, branch_id) VALUES (group_id, p_branch_id) RETURNING * INTO setting;
  END IF;
  UPDATE public.product_abc_setting s
     SET a_ran_at = CASE WHEN p_curve = 'A' THEN p_at ELSE s.a_ran_at END,
         b_ran_at = CASE WHEN p_curve = 'B' THEN p_at ELSE s.b_ran_at END,
         c_ran_at = CASE WHEN p_curve = 'C' THEN p_at ELSE s.c_ran_at END,
         d_ran_at = CASE WHEN p_curve = 'D' THEN p_at ELSE s.d_ran_at END
   WHERE s.id = setting.id;
  RETURN changed;
END;
$$;

-- Quem já tem curva desce na próxima sincronização.
SELECT app.mark_sync_change('product', a.product_id, a.economic_group_id, a.branch_id)
  FROM product_abc a WHERE a.deleted_at IS NULL AND a.curve IS NOT NULL;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
