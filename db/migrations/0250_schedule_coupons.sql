-- Escala da equipe, entrega 3: meta de cupons e necessidade de pessoas pela demanda.
--   * Meta de cupons (sales_target.kind = 'coupons'): quantidade de vendas do mês, da filial ou de um vendedor,
--     sem olhar valor. O atingido conta as vendas que valem (não canceladas).
--   * Capacidade (schedule_setting.coupon_capacity): quantos cupons por hora uma pessoa de cada perfil atende.
--     Perfil sem capacidade (o farmacêutico, por exemplo) fica só com o piso.
--   * Na grade, os cupons esperados em cada hora saem da meta do mês da filial repartida pelo movimento das
--     últimas 8 semanas (por dia da semana e hora); sem meta, vale a média do histórico; sem histórico, a meta
--     é repartida por igual nas horas abertas. Pessoas necessárias = cupons esperados ÷ capacidade, para cima,
--     e a conferência cobra o maior entre isso e o piso.

ALTER TABLE sales_target DROP CONSTRAINT sales_target_kind_check;
ALTER TABLE sales_target ADD CONSTRAINT sales_target_kind_check CHECK (kind IN ('quantity', 'product', 'manufacturer', 'coupons'));
ALTER TABLE sales_target DROP CONSTRAINT sales_target_scope_check;
ALTER TABLE sales_target ADD CONSTRAINT sales_target_scope_check CHECK (
  (kind IN ('quantity', 'coupons') AND product_id IS NULL AND manufacturer_key IS NULL AND measure = 'quantity')
  OR (kind = 'product' AND product_id IS NOT NULL AND manufacturer_key IS NULL AND measure = 'quantity')
  OR (kind = 'manufacturer' AND product_id IS NULL AND manufacturer_key IS NOT NULL AND manufacturer_name IS NOT NULL
      AND manufacturer_key = lower(btrim(manufacturer_name)) AND manufacturer_key <> '')
);

ALTER TABLE schedule_setting ADD COLUMN coupon_capacity jsonb NOT NULL DEFAULT '[]'::jsonb
  CONSTRAINT schedule_setting_coupon_capacity_check CHECK (jsonb_typeof(coupon_capacity) = 'array' AND jsonb_array_length(coupon_capacity) <= 50);
DROP VIEW v_schedule_setting;
CREATE VIEW v_schedule_setting WITH (security_invoker = true) AS SELECT * FROM schedule_setting WHERE deleted_at IS NULL;
GRANT SELECT ON v_schedule_setting TO farmaerp_app;

CREATE OR REPLACE FUNCTION app.set_sales_target(
  p_branch_id uuid, p_month date, p_seller_id uuid, p_kind text, p_product text, p_manufacturer text, p_measure text, p_amount numeric
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid;
  v_month date := pg_catalog.date_trunc('month', p_month)::date;
  v_measure text := CASE WHEN p_kind = 'manufacturer' THEN COALESCE(NULLIF(pg_catalog.btrim(p_measure), ''), 'quantity') ELSE 'quantity' END;
  v_product uuid;
  v_name text;
  v_key text;
  v_id uuid;
BEGIN
  SELECT c.economic_group_id INTO v_group FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = app.current_user_group();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  IF NOT app.has_permission('goals.manage', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('goals.manage na filial %s.', p_branch_id);
  END IF;
  IF p_month IS NULL OR p_month < DATE '2020-01-01' OR p_month > (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date + 400 THEN
    RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA533', DETAIL = 'Mês da meta.';
  END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('quantity', 'product', 'manufacturer', 'coupons') OR v_measure NOT IN ('quantity', 'revenue') THEN
    RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA533', DETAIL = 'Tipo ou medida da meta.';
  END IF;
  -- Unidades com até 3 casas (produto fracionado); faturamento com 2.
  IF p_amount IS NULL OR p_amount <= 0 OR p_amount > 999999999.99
     OR p_amount <> pg_catalog.round(p_amount, CASE WHEN v_measure = 'revenue' THEN 2 ELSE 3 END)
     OR (p_kind = 'coupons' AND p_amount <> pg_catalog.trunc(p_amount)) THEN
    RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA533', DETAIL = 'Valor da meta.';
  END IF;
  IF p_seller_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.user_account u WHERE u.id = p_seller_id AND u.economic_group_id = v_group AND u.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('user_account %s.', p_seller_id);
  END IF;

  IF p_kind = 'product' THEN
    v_product := app.stock_count_product(p_product);
    IF v_product IS NULL THEN
      RAISE EXCEPTION 'Produto não encontrado.' USING ERRCODE = 'FA970', DETAIL = 'Produto da meta.';
    END IF;
  ELSIF p_kind = 'manufacturer' THEN
    v_key := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_manufacturer, '')));
    -- O nome como está no cadastro; precisa existir em algum produto da rede.
    SELECT pg_catalog.btrim(COALESCE(cm.name, p.own_manufacturer)) INTO v_name
      FROM public.product p
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer cm ON cm.id = cp.manufacturer_id
     WHERE p.economic_group_id = v_group AND p.deleted_at IS NULL AND v_key <> ''
       AND pg_catalog.lower(pg_catalog.btrim(COALESCE(cm.name, p.own_manufacturer))) = v_key
     LIMIT 1;
    IF v_name IS NULL THEN
      RAISE EXCEPTION 'Fabricante não encontrado.' USING ERRCODE = 'FA534', DETAIL = 'Nenhum produto da rede com este fabricante.';
    END IF;
  END IF;

  SELECT t.id INTO v_id FROM public.sales_target t
   WHERE t.branch_id = p_branch_id AND t.month = v_month AND t.seller_id IS NOT DISTINCT FROM p_seller_id AND t.kind = p_kind
     AND t.product_id IS NOT DISTINCT FROM v_product AND t.manufacturer_key IS NOT DISTINCT FROM v_key AND t.measure = v_measure
     AND t.deleted_at IS NULL
   FOR UPDATE;
  IF v_id IS NOT NULL THEN
    UPDATE public.sales_target SET amount = p_amount WHERE id = v_id AND amount <> p_amount;
    RETURN v_id;
  END IF;
  INSERT INTO public.sales_target (economic_group_id, branch_id, month, seller_id, kind, product_id, manufacturer_name, manufacturer_key, measure, amount, created_by)
  VALUES (v_group, p_branch_id, v_month, p_seller_id, p_kind, v_product, v_name, v_key, v_measure, p_amount, app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION app.sales_targets(p_month date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_me uuid := app.current_user_id();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_month date := pg_catalog.date_trunc('month', p_month)::date;
  v_end date;
  v_from timestamptz;
  v_to timestamptz;
  v_days integer;
  v_elapsed integer;
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_branch uuid;
  f_seller uuid;
  v_allowed uuid[];
  v_full uuid[];
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_seller := NULLIF(f ->> 'seller', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das metas.';
  END;
  IF v_me IS NULL OR v_group IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Metas sem usuário.';
  END IF;
  IF p_month IS NULL THEN
    RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA533', DETAIL = 'Mês das metas.';
  END IF;
  v_end := (v_month + interval '1 month' - interval '1 day')::date;
  v_days := v_end - v_month + 1;
  v_elapsed := GREATEST(0, LEAST(v_days, v_today - v_month + 1));
  v_from := v_month::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_to := (v_end + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';

  SELECT COALESCE(pg_catalog.array_agg(b), '{}'),
         COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b) OR app.has_permission('goals.manage', b)), '{}')
    INTO v_allowed, v_full
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;

  RETURN (
    WITH
    targets AS (
      SELECT t.* FROM public.sales_target t
       WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL AND t.month = v_month AND t.branch_id = ANY (v_allowed)
         -- Sem a permissão na filial, só as próprias metas.
         AND (t.branch_id = ANY (v_full) OR t.seller_id = v_me)
         AND (f_seller IS NULL OR t.seller_id = f_seller)
    ),
    rows AS (
      SELECT t.id, t.branch_id, t.seller_id, t.kind, t.product_id, t.manufacturer_name, t.measure, t.amount,
             -- Cupom é a venda que vale, contada inteira: devolução de item não desfaz o atendimento.
             CASE WHEN t.kind = 'coupons' THEN (
               SELECT pg_catalog.count(*)::numeric
                 FROM public.sale s
                WHERE s.branch_id = t.branch_id AND s.sold_at >= v_from AND s.sold_at < v_to
                  AND s.deleted_at IS NULL AND s.canceled_at IS NULL
                  AND (t.seller_id IS NULL OR COALESCE(s.seller_id, s.sold_by) = t.seller_id)
             ) ELSE COALESCE((
               SELECT pg_catalog.sum(CASE WHEN t.measure = 'revenue' THEN i.total ELSE i.quantity END)
                 FROM public.sale s
                 JOIN public.sale_item i ON i.sale_id = s.id AND i.deleted_at IS NULL
                 JOIN public.product p ON p.id = i.product_id
                 LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
                 LEFT JOIN public.catalog_manufacturer cm ON cm.id = cp.manufacturer_id
                WHERE s.branch_id = t.branch_id AND s.sold_at >= v_from AND s.sold_at < v_to
                  AND s.deleted_at IS NULL AND s.canceled_at IS NULL
                  AND (t.seller_id IS NULL OR COALESCE(i.seller_id, s.seller_id, s.sold_by) = t.seller_id)
                  AND (t.product_id IS NULL OR i.product_id = t.product_id)
                  AND (t.manufacturer_key IS NULL OR pg_catalog.lower(pg_catalog.btrim(COALESCE(cm.name, p.own_manufacturer))) = t.manufacturer_key)
             ), 0)
             - COALESCE((
               SELECT pg_catalog.sum(CASE WHEN t.measure = 'revenue' THEN ri.amount ELSE ri.quantity END)
                 FROM public.sale_return r
                 JOIN public.sale_return_item ri ON ri.sale_return_id = r.id AND ri.deleted_at IS NULL
                 JOIN public.sale_item i ON i.id = ri.sale_item_id
                 JOIN public.sale s ON s.id = i.sale_id
                 JOIN public.product p ON p.id = i.product_id
                 LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
                 LEFT JOIN public.catalog_manufacturer cm ON cm.id = cp.manufacturer_id
                WHERE r.branch_id = t.branch_id AND r.returned_at >= v_from AND r.returned_at < v_to AND r.deleted_at IS NULL
                  -- Devolução de venda depois cancelada não desconta de novo.
                  AND s.deleted_at IS NULL AND s.canceled_at IS NULL
                  AND (t.seller_id IS NULL OR COALESCE(i.seller_id, s.seller_id, s.sold_by) = t.seller_id)
                  AND (t.product_id IS NULL OR i.product_id = t.product_id)
                  AND (t.manufacturer_key IS NULL OR pg_catalog.lower(pg_catalog.btrim(COALESCE(cm.name, p.own_manufacturer))) = t.manufacturer_key)
             ), 0) END AS achieved
        FROM targets t
    )
    SELECT pg_catalog.jsonb_build_object(
      'month', v_month, 'days', v_days, 'elapsed', v_elapsed, 'today', v_today,
      'branches', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'branch_id', b.id, 'name', b.name, 'can_manage', app.has_permission('goals.manage', b.id)) ORDER BY b.name)
          FROM public.branch b WHERE b.id = ANY (v_allowed) AND b.deleted_at IS NULL), '[]'::jsonb),
      -- Quem vende ou orça nas filiais em que o usuário lança metas (para escolher na tela).
      'sellers', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branch_id', b.id, 'seller_id', u.id, 'name', u.name) ORDER BY u.name, b.id)
          FROM public.branch b
          JOIN public.user_account u ON u.economic_group_id = v_group AND u.deleted_at IS NULL AND u.is_active
         WHERE b.id = ANY (v_allowed) AND b.deleted_at IS NULL AND app.has_permission('goals.manage', b.id)
           AND app.can_be_terminal_seller(u.id, b.id)), '[]'::jsonb),
      'targets', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'id', r.id, 'branch_id', r.branch_id, 'branch_name', b.name,
                 'seller_id', r.seller_id, 'seller_name', u.name,
                 'kind', r.kind, 'measure', r.measure,
                 'product_id', r.product_id, 'product_code', p.code, 'product_name', p.display_name,
                 'manufacturer', r.manufacturer_name,
                 'amount', r.amount, 'achieved', r.achieved,
                 'pct', pg_catalog.round(100 * r.achieved / r.amount, 2),
                 'projection', CASE WHEN v_elapsed > 0 THEN pg_catalog.round(r.achieved / v_elapsed * v_days, 2) END,
                 'per_day_left', CASE WHEN v_days > v_elapsed THEN GREATEST(0, pg_catalog.round((r.amount - r.achieved) / (v_days - v_elapsed), 2)) END,
                 'can_manage', app.has_permission('goals.manage', r.branch_id))
                 ORDER BY b.name, u.name NULLS FIRST, r.kind, p.display_name, r.manufacturer_name, r.measure)
          FROM rows r
          JOIN public.branch b ON b.id = r.branch_id
          LEFT JOIN public.user_account u ON u.id = r.seller_id
          LEFT JOIN public.product p ON p.id = r.product_id), '[]'::jsonb)
    ));
END;
$$;

CREATE OR REPLACE FUNCTION app.save_schedule_setting(p_branch_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  target public.branch := app.require_branch_permission('schedule.manage', p_branch_id);
  v_group uuid := app.current_user_group();
  v_week jsonb;
  v_floors jsonb;
  v_overlap integer;
  v_sundays integer;
  v_tolerance integer;
  v_capacity jsonb;
BEGIN
  BEGIN
    IF pg_catalog.jsonb_typeof(d -> 'weekHours') <> 'array'
       OR pg_catalog.jsonb_typeof(COALESCE(NULLIF(d -> 'floors', 'null'::jsonb), '[]'::jsonb)) <> 'array'
       OR pg_catalog.jsonb_typeof(COALESCE(NULLIF(d -> 'couponCapacity', 'null'::jsonb), '[]'::jsonb)) <> 'array' THEN
      RAISE EXCEPTION 'formato';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'weekday', (h ->> 'weekday')::integer, 'closed', COALESCE((h ->> 'closed')::boolean, false),
             'open', CASE WHEN COALESCE((h ->> 'closed')::boolean, false) THEN NULL ELSE h ->> 'open' END,
             'close', CASE WHEN COALESCE((h ->> 'closed')::boolean, false) THEN NULL ELSE h ->> 'close' END) ORDER BY (h ->> 'weekday')::integer)
      INTO v_week FROM pg_catalog.jsonb_array_elements(d -> 'weekHours') h;
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'roleId', (f ->> 'roleId')::uuid, 'from', f ->> 'from', 'to', f ->> 'to', 'people', (f ->> 'people')::integer)
             ORDER BY (f ->> 'roleId'), f ->> 'from'), '[]'::jsonb)
      INTO v_floors FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(d -> 'floors', 'null'::jsonb), '[]'::jsonb)) f;
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('roleId', (c ->> 'roleId')::uuid, 'perHour', (c ->> 'perHour')::integer)
             ORDER BY (c ->> 'roleId')), '[]'::jsonb)
      INTO v_capacity FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(d -> 'couponCapacity', 'null'::jsonb), '[]'::jsonb)) c;
    v_overlap := COALESCE((d ->> 'overlapMinutes')::integer, 5);
    v_sundays := COALESCE((d ->> 'minSundaysOff')::integer, 1);
    v_tolerance := COALESCE((d ->> 'hoursToleranceMinutes')::integer, 60);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'As regras da escala são inválidas.' USING ERRCODE = 'FA312', DETAIL = 'Formato dos campos das regras da escala.';
  END;
  IF v_week IS NULL OR pg_catalog.jsonb_array_length(v_week) <> 7
     OR (SELECT pg_catalog.count(DISTINCT h ->> 'weekday') FROM pg_catalog.jsonb_array_elements(v_week) h
          WHERE (h ->> 'weekday')::integer BETWEEN 0 AND 6) <> 7
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_week) h
                 WHERE NOT (h ->> 'closed')::boolean
                   AND (NOT app.schedule_is_time(h ->> 'open') OR NOT app.schedule_is_time(h ->> 'close') OR (h ->> 'close') <= (h ->> 'open')))
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_week) h WHERE NOT (h ->> 'closed')::boolean)
     OR pg_catalog.jsonb_array_length(v_floors) > 100
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_floors) f
                 WHERE NOT app.schedule_is_time(f ->> 'from') OR NOT app.schedule_is_time(f ->> 'to') OR (f ->> 'to') <= (f ->> 'from')
                    OR (f ->> 'people') IS NULL OR (f ->> 'people')::integer NOT BETWEEN 1 AND 50
                    OR NOT EXISTS (SELECT 1 FROM public.role r
                                    WHERE r.id = (f ->> 'roleId')::uuid AND r.economic_group_id = v_group AND r.deleted_at IS NULL))
     OR pg_catalog.jsonb_array_length(v_capacity) > 50
     OR (SELECT pg_catalog.count(DISTINCT c ->> 'roleId') FROM pg_catalog.jsonb_array_elements(v_capacity) c) <> pg_catalog.jsonb_array_length(v_capacity)
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_capacity) c
                 WHERE (c ->> 'perHour') IS NULL OR (c ->> 'perHour')::integer NOT BETWEEN 1 AND 500
                    OR NOT EXISTS (SELECT 1 FROM public.role r
                                    WHERE r.id = (c ->> 'roleId')::uuid AND r.economic_group_id = v_group AND r.deleted_at IS NULL))
     OR v_overlap NOT BETWEEN 0 AND 60 OR v_sundays NOT BETWEEN 0 AND 5 OR v_tolerance NOT BETWEEN 0 AND 600 THEN
    RAISE EXCEPTION 'As regras da escala são inválidas.' USING ERRCODE = 'FA312', DETAIL = 'Horário da loja, piso por perfil, capacidade de cupons, sobre-escala, domingos ou tolerância.';
  END IF;
  INSERT INTO public.schedule_setting (economic_group_id, branch_id, week_hours, floors, overlap_minutes, min_sundays_off, hours_tolerance_minutes, coupon_capacity)
  VALUES (v_group, target.id, v_week, v_floors, v_overlap, v_sundays, v_tolerance, v_capacity)
  ON CONFLICT (branch_id) WHERE deleted_at IS NULL
  DO UPDATE SET week_hours = EXCLUDED.week_hours, floors = EXCLUDED.floors, overlap_minutes = EXCLUDED.overlap_minutes,
                min_sundays_off = EXCLUDED.min_sundays_off, hours_tolerance_minutes = EXCLUDED.hours_tolerance_minutes,
                coupon_capacity = EXCLUDED.coupon_capacity;
END;
$$;

CREATE OR REPLACE FUNCTION app.schedule_config(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch;
  v_group uuid := app.current_user_group();
  v_setting public.schedule_setting;
BEGIN
  -- Sem filial informada, abre a primeira (pelo nome) em que a pessoa monta a escala.
  target := app.require_branch_permission('schedule.manage', COALESCE(p_branch_id, (
    SELECT b.id FROM public.branch b
     WHERE b.id = ANY (app.permitted_branch_ids('schedule.manage')) AND b.deleted_at IS NULL ORDER BY b.name, b.id LIMIT 1)));
  SELECT * INTO v_setting FROM public.schedule_setting s WHERE s.branch_id = target.id AND s.deleted_at IS NULL;
  RETURN (
    WITH people AS (
      SELECT u.id, u.name,
             (SELECT COALESCE(pg_catalog.array_agg(r.id ORDER BY pg_catalog.lower(r.name)), '{}') FROM app.user_roles_at(u.id, target.id) r) AS role_ids
        FROM public.user_account u
       WHERE u.economic_group_id = v_group AND u.deleted_at IS NULL AND u.is_active
         AND EXISTS (SELECT 1 FROM public.user_branch ub WHERE ub.user_id = u.id AND ub.branch_id = target.id AND ub.deleted_at IS NULL)
    )
    SELECT pg_catalog.jsonb_build_object(
      'branch', pg_catalog.jsonb_build_object('id', target.id, 'name', target.name),
      'branches', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name) ORDER BY b.name), '[]'::jsonb)
                     FROM public.branch b WHERE b.id = ANY (app.permitted_branch_ids('schedule.manage')) AND b.deleted_at IS NULL),
      'configured', v_setting.id IS NOT NULL,
      'setting', pg_catalog.jsonb_build_object(
        'week_hours', COALESCE(v_setting.week_hours, app.schedule_default_week()),
        'floors', COALESCE(v_setting.floors, '[]'::jsonb),
        'coupon_capacity', COALESCE(v_setting.coupon_capacity, '[]'::jsonb),
        'overlap_minutes', COALESCE(v_setting.overlap_minutes, 5),
        'min_sundays_off', COALESCE(v_setting.min_sundays_off, 1),
        'hours_tolerance_minutes', COALESCE(v_setting.hours_tolerance_minutes, 60)),
      'roles', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                         'id', r.id, 'name', r.name,
                         'people', (SELECT pg_catalog.count(*) FROM people p WHERE r.id = ANY (p.role_ids))) ORDER BY pg_catalog.lower(r.name)), '[]'::jsonb)
                  FROM public.role r WHERE r.economic_group_id = v_group AND r.deleted_at IS NULL),
      'shifts', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', s.id, 'role_id', s.role_id, 'role_name', r.name, 'name', s.name, 'period', s.period,
                          'start_time', pg_catalog.to_char(s.start_time, 'HH24:MI'), 'end_time', pg_catalog.to_char(s.end_time, 'HH24:MI'),
                          'break_minutes', s.break_minutes, 'break_start', pg_catalog.to_char(s.break_start, 'HH24:MI'), 'is_active', s.is_active)
                          ORDER BY pg_catalog.lower(r.name), s.start_time, s.name, s.id), '[]'::jsonb)
                   FROM public.schedule_shift s JOIN public.role r ON r.id = s.role_id
                  WHERE s.branch_id = target.id AND s.deleted_at IS NULL),
      'people', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'user_id', p.id, 'name', p.name, 'role_ids', pg_catalog.to_jsonb(p.role_ids),
                          'weekly_minutes', sp.weekly_minutes, 'preferred_period', sp.preferred_period) ORDER BY pg_catalog.lower(p.name), p.id), '[]'::jsonb)
                   FROM people p LEFT JOIN public.schedule_person sp ON sp.user_id = p.id AND sp.deleted_at IS NULL)
    )
  );
END;
$$;

CREATE OR REPLACE FUNCTION app.schedule_grid(p_branch_id uuid, p_from date, p_days integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
-- A consulta é grande e roda sobre poucos dados: compilar com JIT custa segundos e não ganha nada.
SET jit = off
AS $$
DECLARE
  v_config jsonb;
  v_branch uuid;
  v_to date;
  v_week_from date;
  v_week_to date;
  v_overlap integer;
  v_tolerance integer;
  v_sundays integer;
  v_result jsonb;
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_history_from timestamptz;
  v_history_to timestamptz;
  v_has_history boolean;
BEGIN
  IF p_from IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 42 OR p_from NOT BETWEEN CURRENT_DATE - 400 AND CURRENT_DATE + 400 THEN
    RAISE EXCEPTION 'O período da escala é inválido.' USING ERRCODE = 'FA317', DETAIL = 'Início ou quantidade de dias da grade.';
  END IF;
  v_config := app.schedule_config(p_branch_id);
  v_branch := (v_config -> 'branch' ->> 'id')::uuid;
  v_to := p_from + p_days - 1;
  v_week_from := pg_catalog.date_trunc('week', p_from::timestamp)::date;
  v_week_to := pg_catalog.date_trunc('week', v_to::timestamp)::date + 6;
  v_overlap := (v_config -> 'setting' ->> 'overlap_minutes')::integer;
  v_tolerance := (v_config -> 'setting' ->> 'hours_tolerance_minutes')::integer;
  v_sundays := (v_config -> 'setting' ->> 'min_sundays_off')::integer;

  -- A demanda usa as vendas das últimas 8 semanas completas, até ontem.
  v_history_from := (v_today - 56)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_history_to := v_today::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_has_history := EXISTS (SELECT 1 FROM public.sale s
                            WHERE s.branch_id = v_branch AND s.deleted_at IS NULL AND s.canceled_at IS NULL
                              AND s.sold_at >= v_history_from AND s.sold_at < v_history_to);

  WITH people AS (
    SELECT (p ->> 'user_id')::uuid AS user_id, (p ->> 'weekly_minutes')::integer AS weekly_minutes, p ->> 'preferred_period' AS preferred_period
      FROM pg_catalog.jsonb_array_elements(v_config -> 'people') p
  ), week_hours AS (
    SELECT (h ->> 'weekday')::integer AS weekday, (h ->> 'closed')::boolean AS closed, (h ->> 'open')::time AS open_time, (h ->> 'close')::time AS close_time
      FROM pg_catalog.jsonb_array_elements(v_config -> 'setting' -> 'week_hours') h
  ), floors AS (
    SELECT (f ->> 'roleId')::uuid AS role_id, app.schedule_minutes((f ->> 'from')::time) AS from_min,
           app.schedule_minutes((f ->> 'to')::time) AS to_min, (f ->> 'people')::integer AS people, ord
      FROM pg_catalog.jsonb_array_elements(v_config -> 'setting' -> 'floors') WITH ORDINALITY AS t (f, ord)
  ), capacity AS (
    SELECT (c ->> 'roleId')::uuid AS role_id, (c ->> 'perHour')::integer AS per_hour
      FROM pg_catalog.jsonb_array_elements(v_config -> 'setting' -> 'coupon_capacity') c
  ), days AS (
    -- Do começo do primeiro mês ao fim do último: o domingo de folga e a meta de cupons são contados no mês inteiro.
    SELECT g::date AS day, EXTRACT(dow FROM g)::integer AS weekday,
           COALESCE(sd.closed, wh.closed) AS closed,
           CASE WHEN sd.id IS NOT NULL THEN sd.open_time ELSE wh.open_time END AS open_time,
           CASE WHEN sd.id IS NOT NULL THEN sd.close_time ELSE wh.close_time END AS close_time,
           sd.note, sd.id IS NOT NULL AS special
      FROM pg_catalog.generate_series(
             pg_catalog.date_trunc('month', v_week_from::timestamp),
             pg_catalog.date_trunc('month', v_week_to::timestamp) + interval '1 month - 1 day',
             interval '1 day') g
      JOIN week_hours wh ON wh.weekday = EXTRACT(dow FROM g)::integer
      LEFT JOIN public.schedule_day sd ON sd.branch_id = v_branch AND sd.day = g::date AND sd.deleted_at IS NULL
  ), entries AS (
    SELECT e.user_id, e.work_date, e.kind, e.shift_id, e.role_id, e.start_time, e.end_time, e.break_minutes, e.break_start,
           app.schedule_minutes(e.start_time) AS start_min, app.schedule_minutes(e.end_time) AS end_min,
           app.schedule_minutes(e.break_start) AS break_min,
           CASE WHEN e.kind = 'work' THEN app.schedule_minutes(e.end_time) - app.schedule_minutes(e.start_time) - e.break_minutes ELSE 0 END AS worked,
           CASE WHEN e.kind = 'work' THEN COALESCE(s.period, CASE WHEN e.start_time < '12:00' THEN 'morning' WHEN e.start_time < '18:00' THEN 'afternoon' ELSE 'night' END) END AS period
      FROM public.schedule_entry e
      LEFT JOIN public.schedule_shift s ON s.id = e.shift_id
     WHERE e.branch_id = v_branch AND e.deleted_at IS NULL
       AND e.work_date BETWEEN (SELECT pg_catalog.min(day) FROM days) AND (SELECT pg_catalog.max(day) FROM days)
  ), work AS (
    SELECT * FROM entries WHERE kind = 'work'
  ), history AS (
    -- Média de cupons por dia da semana e hora.
    SELECT EXTRACT(dow FROM s.sold_at AT TIME ZONE 'America/Sao_Paulo')::integer AS weekday,
           EXTRACT(hour FROM s.sold_at AT TIME ZONE 'America/Sao_Paulo')::integer AS hour,
           pg_catalog.count(*)::numeric / 8 AS coupons
      FROM public.sale s
     WHERE s.branch_id = v_branch AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND s.sold_at >= v_history_from AND s.sold_at < v_history_to
     GROUP BY 1, 2
  ), day_hours AS (
    -- As horas em que a loja abre em cada dia, com o peso de cada uma; sem histórico, todas pesam igual.
    SELECT d.day, h AS hour, CASE WHEN v_has_history THEN COALESCE(hi.coupons, 0) ELSE 1 END AS weight
      FROM days d
      CROSS JOIN LATERAL pg_catalog.generate_series(app.schedule_minutes(d.open_time) / 60, (app.schedule_minutes(d.close_time) - 1) / 60) h
      LEFT JOIN history hi ON hi.weekday = d.weekday AND hi.hour = h
     WHERE NOT d.closed
  ), goals AS (
    SELECT t.month, t.amount FROM public.sales_target t
     WHERE t.branch_id = v_branch AND t.kind = 'coupons' AND t.seller_id IS NULL AND t.deleted_at IS NULL
  ), demand AS (
    -- Cupons esperados por hora: a meta do mês repartida pelo peso de cada hora; sem meta, a própria média do histórico.
    SELECT dh.day, dh.hour,
           CASE WHEN g.amount IS NOT NULL
                  THEN g.amount * dh.weight / NULLIF(pg_catalog.sum(dh.weight) OVER (PARTITION BY pg_catalog.date_trunc('month', dh.day::timestamp)), 0)
                WHEN v_has_history THEN dh.weight END AS coupons
      FROM day_hours dh
      LEFT JOIN goals g ON g.month = pg_catalog.date_trunc('month', dh.day::timestamp)::date
  ), demand_roles AS (
    SELECT dm.day, dm.hour, c.role_id, pg_catalog.ceil(dm.coupons / c.per_hour)::integer AS people
      FROM demand dm CROSS JOIN capacity c
     WHERE dm.coupons > 0
  ), needs AS (
    -- Pessoas necessárias por perfil em cada faixa de 5 minutos: o maior entre o piso e a demanda de cupons.
    -- Só nos dias que já têm alguém escalado (dia vazio ainda não foi montado).
    SELECT d.day, r.role_id, m,
           COALESCE((SELECT pg_catalog.max(f.people) FROM floors f WHERE f.role_id = r.role_id AND f.from_min <= m AND f.to_min >= m + 5), 0) AS floor_people,
           COALESCE((SELECT dr.people FROM demand_roles dr WHERE dr.day = d.day AND dr.role_id = r.role_id AND dr.hour = m / 60), 0) AS goal_people
      FROM days d
      JOIN (SELECT role_id FROM floors UNION SELECT role_id FROM capacity) r ON true
      CROSS JOIN LATERAL pg_catalog.generate_series(app.schedule_minutes(d.open_time), app.schedule_minutes(d.close_time) - 5, 5) m
     WHERE d.day BETWEEN p_from AND v_to AND NOT d.closed AND EXISTS (SELECT 1 FROM work w WHERE w.work_date = d.day)
  ), slots AS (
    SELECT n.day, n.role_id, GREATEST(n.floor_people, n.goal_people) AS people, n.goal_people > n.floor_people AS by_goal, n.m,
           (SELECT pg_catalog.count(*) FROM work w
             WHERE w.work_date = n.day AND w.role_id = n.role_id AND w.start_min <= n.m AND w.end_min >= n.m + 5) AS present,
           -- Intervalo de mais de 15 minutos (almoço) tira a pessoa do atendimento; o descanso curto não.
           (SELECT pg_catalog.count(*) FROM work w
             WHERE w.work_date = n.day AND w.role_id = n.role_id AND w.start_min <= n.m AND w.end_min >= n.m + 5
               AND NOT (w.break_minutes > 15 AND w.break_min < n.m + 5 AND w.break_min + w.break_minutes > n.m)) AS serving
      FROM needs n
     WHERE GREATEST(n.floor_people, n.goal_people) > 0
  ), gaps AS (
    SELECT day, role_id, people, by_goal, serving, present >= people AS by_break, m,
           m - 5 * pg_catalog.row_number() OVER (PARTITION BY day, role_id, people, by_goal, serving, present >= people ORDER BY m) AS island
      FROM slots WHERE serving < people
  ), coverage AS (
    SELECT pg_catalog.jsonb_build_object(
             'type', CASE WHEN by_break THEN 'break' ELSE 'coverage' END, 'date', day, 'role_id', role_id,
             'from', pg_catalog.to_char(pg_catalog.make_interval(mins => pg_catalog.min(m)), 'HH24:MI'),
             'to', pg_catalog.to_char(pg_catalog.make_interval(mins => pg_catalog.max(m) + 5), 'HH24:MI'),
             'have', serving, 'need', people, 'by_goal', by_goal) AS warning, day AS sort_day, pg_catalog.min(m) AS sort_min
      FROM gaps GROUP BY day, role_id, people, by_goal, serving, by_break, island
  ), handover AS (
    -- Quem sai precisa ter alguém do mesmo perfil que chegou pelo menos a sobre-escala antes.
    SELECT pg_catalog.jsonb_build_object(
             'type', 'overlap', 'date', a.work_date, 'role_id', a.role_id, 'user_id', a.user_id,
             'at', pg_catalog.to_char(a.end_time, 'HH24:MI'), 'have', pg_catalog.max(a.end_min - b.start_min), 'need', v_overlap) AS warning,
           a.work_date AS sort_day, a.end_min AS sort_min
      FROM work a
      JOIN work b ON b.work_date = a.work_date AND b.role_id = a.role_id AND b.user_id <> a.user_id
                 AND b.start_min > a.start_min AND b.end_min > a.end_min AND b.start_min <= a.end_min
     WHERE v_overlap > 0 AND a.work_date BETWEEN p_from AND v_to
     GROUP BY a.work_date, a.role_id, a.user_id, a.end_time, a.end_min
    HAVING pg_catalog.max(a.end_min - b.start_min) < v_overlap
  ), outside AS (
    -- Meia hora antes de abrir e depois de fechar é rotina de loja; além disso, ou em dia fechado, avisa.
    SELECT pg_catalog.jsonb_build_object('type', 'outside', 'date', w.work_date, 'user_id', w.user_id, 'closed', d.closed) AS warning,
           w.work_date AS sort_day, w.start_min AS sort_min
      FROM work w JOIN days d ON d.day = w.work_date
     WHERE w.work_date BETWEEN p_from AND v_to
       AND (d.closed OR w.start_min < app.schedule_minutes(d.open_time) - 30 OR w.end_min > app.schedule_minutes(d.close_time) + 30)
  ), weeks AS (
    SELECT g::date AS week_start FROM pg_catalog.generate_series(v_week_from::timestamp, v_week_to::timestamp, interval '7 days') g
  ), hours AS (
    SELECT wk.week_start, p.user_id, p.weekly_minutes,
           COALESCE(pg_catalog.sum(e.worked), 0)::integer AS minutes,
           COALESCE(pg_catalog.bool_or(e.kind IN ('vacation', 'sick')), false) AS away,
           EXISTS (SELECT 1 FROM work w WHERE w.work_date BETWEEN wk.week_start AND wk.week_start + 6) AS started
      FROM weeks wk
      CROSS JOIN people p
      LEFT JOIN entries e ON e.user_id = p.user_id AND e.work_date BETWEEN wk.week_start AND wk.week_start + 6
     GROUP BY wk.week_start, p.user_id, p.weekly_minutes
  ), hours_warning AS (
    SELECT pg_catalog.jsonb_build_object('type', 'hours', 'week', week_start, 'user_id', user_id, 'minutes', minutes, 'expected', weekly_minutes) AS warning,
           week_start AS sort_day, 0 AS sort_min
      FROM hours
     WHERE weekly_minutes IS NOT NULL AND started AND NOT away AND pg_catalog.abs(minutes - weekly_minutes) > v_tolerance
  ), months AS (
    SELECT DISTINCT pg_catalog.date_trunc('month', day::timestamp)::date AS month_start
      FROM days WHERE day BETWEEN p_from AND v_to AND weekday = 0
  ), sundays AS (
    SELECT m.month_start, p.user_id,
           (SELECT pg_catalog.count(*) FROM days d
             WHERE d.weekday = 0 AND d.day >= m.month_start AND d.day < m.month_start + interval '1 month'
               AND NOT EXISTS (SELECT 1 FROM work w WHERE w.user_id = p.user_id AND w.work_date = d.day))::integer AS off
      FROM months m CROSS JOIN people p
     WHERE EXISTS (SELECT 1 FROM work w WHERE w.user_id = p.user_id AND w.work_date >= m.month_start AND w.work_date < m.month_start + interval '1 month')
  ), sunday_warning AS (
    SELECT pg_catalog.jsonb_build_object('type', 'sunday', 'month', month_start, 'user_id', user_id, 'have', off, 'need', v_sundays) AS warning,
           month_start AS sort_day, 0 AS sort_min
      FROM sundays WHERE off < v_sundays
  ), warnings AS (
    SELECT * FROM coverage UNION ALL SELECT * FROM handover UNION ALL SELECT * FROM outside
    UNION ALL SELECT * FROM hours_warning UNION ALL SELECT * FROM sunday_warning
  )
  SELECT pg_catalog.jsonb_build_object(
    'from', p_from, 'to', v_to,
    'days', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'date', d.day, 'weekday', d.weekday, 'closed', d.closed,
                      'open', pg_catalog.to_char(d.open_time, 'HH24:MI'), 'close', pg_catalog.to_char(d.close_time, 'HH24:MI'),
                      'note', d.note, 'special', d.special) ORDER BY d.day)
               FROM days d WHERE d.day BETWEEN p_from AND v_to),
    'entries', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                         'user_id', e.user_id, 'date', e.work_date, 'kind', e.kind, 'shift_id', e.shift_id, 'role_id', e.role_id,
                         'start_time', pg_catalog.to_char(e.start_time, 'HH24:MI'), 'end_time', pg_catalog.to_char(e.end_time, 'HH24:MI'),
                         'break_minutes', e.break_minutes, 'break_start', pg_catalog.to_char(e.break_start, 'HH24:MI'),
                         'worked_minutes', e.worked, 'period', e.period,
                         'off_preference', COALESCE(e.period <> p.preferred_period, false)) ORDER BY e.work_date, e.user_id), '[]'::jsonb)
                  FROM entries e LEFT JOIN people p ON p.user_id = e.user_id
                 WHERE e.work_date BETWEEN p_from AND v_to),
    'hours', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                       'week', h.week_start, 'user_id', h.user_id, 'minutes', h.minutes, 'away', h.away) ORDER BY h.week_start, h.user_id), '[]'::jsonb)
                FROM hours h),
    'sundays', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                         'month', s.month_start, 'user_id', s.user_id, 'off', s.off) ORDER BY s.month_start, s.user_id), '[]'::jsonb)
                  FROM sundays s),
    'has_history', v_has_history,
    'coupon_goals', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('month', g.month, 'amount', g.amount) ORDER BY g.month), '[]'::jsonb)
                       FROM goals g WHERE g.month IN (SELECT pg_catalog.date_trunc('month', d.day::timestamp)::date FROM days d WHERE d.day BETWEEN p_from AND v_to)),
    'demand', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                        'date', dm.day, 'hour', dm.hour, 'coupons', pg_catalog.round(dm.coupons, 1),
                        'roles', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('role_id', dr.role_id, 'people', dr.people) ORDER BY dr.role_id), '[]'::jsonb)
                                    FROM demand_roles dr WHERE dr.day = dm.day AND dr.hour = dm.hour)) ORDER BY dm.day, dm.hour), '[]'::jsonb)
                 FROM demand dm WHERE dm.day BETWEEN p_from AND v_to AND dm.coupons IS NOT NULL
                  AND EXISTS (SELECT 1 FROM capacity)),
    'warnings', (SELECT COALESCE(pg_catalog.jsonb_agg(w.warning ORDER BY w.sort_day, w.sort_min, w.warning ->> 'type'), '[]'::jsonb) FROM warnings w)
  ) INTO v_result;
  RETURN v_config || v_result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_sales_target(uuid, date, uuid, text, text, text, text, numeric), app.sales_targets(date, jsonb),
  app.save_schedule_setting(uuid, jsonb), app.schedule_config(uuid), app.schedule_grid(uuid, date, integer) TO farmaerp_app;
