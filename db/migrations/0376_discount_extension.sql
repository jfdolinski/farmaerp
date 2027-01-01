-- Up Migration
-- Prorrogar descontos (retaguarda, Descontos) e o aviso, no login, dos que terminam em até dois dias.
--   * Prorrogar muda só a data final, sempre para depois da atual, e vale até o fim do dia novo (Brasília).
--     O desconto continua o mesmo: as vendas já feitas seguem apontando para ele.
--   * Desconto já vencido não é reaberto: o vencido é encerrado e nasce outro igual, começando hoje. Assim
--     o histórico não diz que ele valeu nos dias em que estava vencido.
--   * Promoção de preço fixo não pode ser prorrogada por cima de outra do mesmo produto e da mesma
--     abrangência (loja ou rede).
--   * Vários de uma vez é tudo ou nada, com o erro em cada desconto.
--   * Cada prorrogação fica registrada com quem fez, o fim antigo e o novo.

CREATE TABLE discount_extension (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  -- Vazio: desconto da rede inteira.
  branch_id uuid REFERENCES branch (id),
  -- O desconto prorrogado e o que ficou valendo: o mesmo, ou o novo quando ele já estava vencido.
  discount_rule_id uuid NOT NULL REFERENCES discount_rule (id),
  result_rule_id uuid NOT NULL REFERENCES discount_rule (id),
  previous_end timestamptz NOT NULL,
  new_end timestamptz NOT NULL,
  extended_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT discount_extension_dates_check CHECK (new_end > previous_end)
);
CREATE INDEX discount_extension_result_rule_id_idx ON discount_extension (result_rule_id);
CREATE INDEX discount_extension_discount_rule_id_idx ON discount_extension (discount_rule_id);
CREATE INDEX discount_extension_economic_group_id_idx ON discount_extension (economic_group_id);
CREATE INDEX discount_extension_branch_id_idx ON discount_extension (branch_id);
CREATE INDEX discount_extension_extended_by_idx ON discount_extension (extended_by);
CALL app.apply_table_standard('public.discount_extension');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON discount_extension
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'discount_rule_id', 'result_rule_id', 'previous_end', 'new_end', 'extended_by'
  );
CREATE POLICY discount_extension_select ON discount_extension FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND ((branch_id IS NULL AND ((SELECT app.has_permission('rules.view', NULL::uuid)) OR (SELECT app.has_permission('rules.manage', NULL::uuid))))
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('rules.view'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('rules.manage'))::uuid[])));
CREATE VIEW v_discount_extension WITH (security_invoker = true) AS
  SELECT * FROM discount_extension WHERE deleted_at IS NULL;
GRANT SELECT ON discount_extension, v_discount_extension TO farmaerp_app;

-- O fim do desconto deixa de ser imutável, mas só anda para a frente e só enquanto o desconto vale ou está
-- agendado. O resto das condições continua travado.
DROP TRIGGER block_immutable_columns ON discount_rule;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON discount_rule
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'name', 'kind', 'level', 'product_id', 'product_group_id', 'manufacturer_id',
    'category_id', 'percent', 'buy_quantity', 'pay_quantity', 'min_quantity', 'payment_method', 'customer_group_id',
    'agreement_id', 'min_total', 'coupon', 'stacking', 'valid_from', 'promo_price'
  );

CREATE FUNCTION app.lock_discount_end() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.deleted_at IS NOT NULL OR OLD.valid_to IS NULL OR NEW.valid_to IS NULL
     OR OLD.valid_to <= pg_catalog.now() OR NEW.valid_to <= OLD.valid_to THEN
    RAISE EXCEPTION 'Este dado não pode ser alterado depois do cadastro.'
      USING ERRCODE = 'FA104', DETAIL = pg_catalog.format('Fim do desconto %s: só pode ser prorrogado.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER lock_discount_end BEFORE UPDATE ON discount_rule
  FOR EACH ROW WHEN (NEW.valid_to IS DISTINCT FROM OLD.valid_to) EXECUTE FUNCTION app.lock_discount_end();

-- Prorroga os descontos: [{id, end: 'aaaa-mm-dd'}], de 1 a 200. Devolve quantos mudaram de data, quantos
-- vencidos foram refeitos e os erros, com o id de cada um. Com algum erro, nada é gravado.
CREATE FUNCTION app.extend_discount_rules(p_rows jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_row record;
  target public.discount_rule;
  v_end timestamptz;
  v_start timestamptz;
  v_result uuid;
  v_extended integer := 0;
  v_renewed integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_state text;
  v_constraint text;
BEGIN
  IF pg_catalog.jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_rows) = 0
     OR pg_catalog.jsonb_array_length(p_rows) > 200 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Prorrogação em lote: de 1 a 200 descontos.';
  END IF;
  IF (SELECT pg_catalog.count(DISTINCT r ->> 'id') FROM pg_catalog.jsonb_array_elements(p_rows) r)
     <> pg_catalog.jsonb_array_length(p_rows) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Desconto repetido ou sem identificador na prorrogação.';
  END IF;

  BEGIN
    -- Ordem fixa, para dois lotes ao mesmo tempo não se esperarem em círculo.
    FOR v_row IN
      SELECT (r ->> 'id')::uuid AS id, r ->> 'end' AS last_day
        FROM pg_catalog.jsonb_array_elements(p_rows) r ORDER BY (r ->> 'id')::uuid
    LOOP
      BEGIN
        SELECT * INTO target FROM public.discount_rule r
         WHERE r.id = v_row.id AND r.economic_group_id = v_group AND r.deleted_at IS NULL
         FOR UPDATE;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
            USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('discount_rule %s.', v_row.id);
        END IF;
        PERFORM app.require_rules_manage(target.branch_id);
        IF target.valid_to IS NULL THEN
          RAISE EXCEPTION 'Este desconto não tem data final.' USING ERRCODE = 'FA466';
        END IF;
        v_end := (app.import_date(v_row.last_day, 'fim') + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
        IF v_end IS NULL OR v_end <= target.valid_to OR v_end <= pg_catalog.now() THEN
          RAISE EXCEPTION 'A nova data final precisa ser depois da atual.' USING ERRCODE = 'FA467';
        END IF;
        -- Onde começa o período novo: no fim atual ou, no vencido, hoje.
        v_start := GREATEST(target.valid_to, CASE WHEN target.valid_to <= pg_catalog.now()
                                                  THEN v_today::timestamp AT TIME ZONE 'America/Sao_Paulo' END);
        IF target.promo_price IS NOT NULL AND EXISTS (
             SELECT 1 FROM public.discount_rule o
              WHERE o.economic_group_id = v_group AND o.product_id = target.product_id AND o.id <> target.id
                AND o.branch_id IS NOT DISTINCT FROM target.branch_id AND o.promo_price IS NOT NULL
                AND o.deleted_at IS NULL AND o.valid_from < v_end AND o.valid_to > v_start) THEN
          RAISE EXCEPTION 'Já existe outra promoção deste produto no novo período.' USING ERRCODE = 'FA468';
        END IF;

        IF target.valid_to > pg_catalog.now() THEN
          UPDATE public.discount_rule r SET valid_to = v_end WHERE r.id = target.id;
          v_result := target.id;
          v_extended := v_extended + 1;
        ELSE
          -- O vencido sai antes: o código do cupom é único entre os descontos não encerrados.
          UPDATE public.discount_rule r SET deleted_at = pg_catalog.clock_timestamp() WHERE r.id = target.id;
          INSERT INTO public.discount_rule (
            economic_group_id, branch_id, name, kind, level, product_id, product_group_id, manufacturer_id, category_id,
            percent, promo_price, buy_quantity, pay_quantity, min_quantity, payment_method, customer_group_id,
            agreement_id, min_total, coupon, stacking, valid_from, valid_to, reason
          ) VALUES (
            target.economic_group_id, target.branch_id, target.name, target.kind, target.level, target.product_id,
            target.product_group_id, target.manufacturer_id, target.category_id, target.percent, target.promo_price,
            target.buy_quantity, target.pay_quantity, target.min_quantity, target.payment_method,
            target.customer_group_id, target.agreement_id, target.min_total, target.coupon, target.stacking,
            v_start, v_end, target.reason
          ) RETURNING id INTO v_result;
          v_renewed := v_renewed + 1;
        END IF;
        INSERT INTO public.discount_extension (
          economic_group_id, branch_id, discount_rule_id, result_rule_id, previous_end, new_end, extended_by
        ) VALUES (v_group, target.branch_id, target.id, v_result, target.valid_to, v_end, app.current_user_id());
      EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_constraint = CONSTRAINT_NAME;
        -- Erro que não é de dado (conexão, bloqueio, defeito): para tudo.
        IF v_state !~ '^(FA[0-9]{3}|23[0-9A-Z]{3}|22[0-9A-Z]{3})$' THEN
          RAISE;
        END IF;
        v_errors := v_errors || pg_catalog.jsonb_build_object(
          'id', v_row.id, 'sqlstate', v_state, 'constraint', NULLIF(v_constraint, ''));
      END;
    END LOOP;
    IF pg_catalog.jsonb_array_length(v_errors) > 0 THEN
      -- Tudo ou nada: desfaz o que foi gravado. Sinal interno, capturado logo abaixo.
      RAISE EXCEPTION SQLSTATE 'ZZPRV';
    END IF;
  EXCEPTION WHEN SQLSTATE 'ZZPRV' THEN
    v_extended := 0;
    v_renewed := 0;
  END;

  RETURN pg_catalog.jsonb_build_object('extended', v_extended, 'renewed', v_renewed, 'errors', v_errors);
END;
$$;

-- Última prorrogação de um desconto, para a grade: quem, quando e o fim antigo. Só para uso interno.
CREATE FUNCTION app.last_discount_extension(p_rule_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('at', e.created_at, 'previous_end', e.previous_end, 'user_name', u.name)
    FROM public.discount_extension e
    LEFT JOIN public.user_account u ON u.id = e.extended_by
   WHERE e.result_rule_id = p_rule_id AND e.deleted_at IS NULL
   ORDER BY e.created_at DESC, e.id DESC
   LIMIT 1
$$;

-- Descontos que terminam hoje, amanhã ou depois de amanhã, para o aviso do login: só os que a pessoa pode
-- prorrogar. Traz o total e os 10 primeiros.
CREATE FUNCTION app.discounts_ending() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH day AS (
    SELECT (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date AS today
  ), ending AS MATERIALIZED (
    SELECT r.* FROM public.discount_rule r, day
     WHERE r.economic_group_id = (SELECT app.current_user_group()) AND r.deleted_at IS NULL
       AND r.valid_to > pg_catalog.now()
       AND r.valid_to <= (day.today + 3)::timestamp AT TIME ZONE 'America/Sao_Paulo'
  ), mine AS (
    -- A permissão é conferida uma vez por consulta, não por desconto: no fim do mês eles são muitos.
    SELECT r.* FROM ending r
     WHERE (r.branch_id IS NULL AND (SELECT app.has_permission('rules.manage', NULL::uuid)))
        OR r.branch_id = ANY ((SELECT app.permitted_branch_ids('rules.manage'))::uuid[])
  )
  SELECT pg_catalog.jsonb_build_object(
    'from', day.today, 'to', day.today + 2,
    'total', (SELECT pg_catalog.count(*) FROM mine),
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.id, 'name', t.name, 'level', t.level, 'target_name', t.target_name, 'branch_name', t.branch_name,
               'last_day', t.last_day) ORDER BY t.last_day, t.name, t.id)
        FROM (SELECT r.id, r.name, r.level, COALESCE(p.display_name, g.name, m.name, c.name) AS target_name,
                     b.name AS branch_name,
                     ((r.valid_to - interval '1 millisecond') AT TIME ZONE 'America/Sao_Paulo')::date AS last_day
                FROM mine r
                LEFT JOIN public.branch b ON b.id = r.branch_id
                LEFT JOIN public.product p ON p.id = r.product_id
                LEFT JOIN public.product_group g ON g.id = r.product_group_id
                LEFT JOIN public.catalog_manufacturer m ON m.id = r.manufacturer_id
                LEFT JOIN public.product_category c ON c.id = r.category_id
               ORDER BY last_day, r.name, r.id
               LIMIT 10) t), '[]'::jsonb))
    FROM day
$$;

-- A grade passa a dizer quando o desconto foi prorrogado (o resto da função não muda).
CREATE OR REPLACE FUNCTION app.discount_rule_page(p_filter jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
 SET jit TO 'off'
AS $function$
DECLARE
  f jsonb := COALESCE(p_filter, '{}'::jsonb);
  v_raw text := pg_catalog.btrim(COALESCE(f ->> 'query', ''));
  v_terms text[] := app.search_patterns(f ->> 'query');
  v_manufacturer text := app.discount_filter_pattern(f ->> 'manufacturer');
  v_grouping text := app.discount_filter_pattern(f ->> 'grouping');
  v_ncm text := pg_catalog.regexp_replace(COALESCE(f ->> 'ncm', ''), '\D', '', 'g');
  v_kind text := NULLIF(f ->> 'kind', '');
  v_stacking text := NULLIF(f ->> 'stacking', '');
  v_level text := NULLIF(f ->> 'level', '');
  v_branch text := NULLIF(f ->> 'branch', '');
  v_branch_id uuid;
  v_status text := COALESCE(NULLIF(f ->> 'status', ''), 'current');
  v_start_from timestamptz;
  v_start_to timestamptz;
  v_end_from timestamptz;
  v_end_to timestamptz;
  v_size integer;
  v_page integer;
  v_result jsonb;
BEGIN
  IF v_status NOT IN ('current', 'active', 'scheduled', 'expired', 'ended', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação do filtro de descontos inválida.';
  END IF;
  BEGIN
    IF v_branch IS NOT NULL AND v_branch <> 'network' THEN v_branch_id := v_branch::uuid; END IF;
    v_start_from := NULLIF(f ->> 'startFrom', '')::timestamptz;
    v_start_to := NULLIF(f ->> 'startTo', '')::timestamptz;
    v_end_from := NULLIF(f ->> 'endFrom', '')::timestamptz;
    v_end_to := NULLIF(f ->> 'endTo', '')::timestamptz;
    v_size := LEAST(GREATEST(COALESCE(NULLIF(f ->> 'pageSize', '')::integer, 50), 1), 200);
    v_page := LEAST(GREATEST(COALESCE(NULLIF(f ->> 'page', '')::integer, 1), 1), 100000);
  EXCEPTION WHEN invalid_text_representation OR datetime_field_overflow OR invalid_datetime_format OR numeric_value_out_of_range THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro de descontos inválido.';
  END;

  WITH base AS (
    SELECT r.id, r.name, r.kind, r.level, r.branch_id, b.name AS branch_name, r.percent, r.buy_quantity, r.pay_quantity,
           r.min_quantity, r.payment_method, cg.name AS customer_group_name, a.name AS agreement_name, r.min_total,
           r.coupon, r.stacking, r.valid_from, r.valid_to, r.deleted_at AS ended_at, r.reason, r.promo_price,
           CASE
             WHEN r.deleted_at IS NOT NULL THEN 'ended'
             WHEN r.valid_to IS NOT NULL AND r.valid_to <= pg_catalog.now() THEN 'expired'
             WHEN r.valid_from > pg_catalog.now() THEN 'scheduled'
             ELSE 'active'
           END AS status,
           COALESCE(p.display_name, g.name, rm.name, rtree.name) AS target_name,
           p.id AS product_id, p.code AS product_code, p.display_name AS product_name,
           p.search_text || ' ' || COALESCE(cp.search_text, '') AS product_search,
           bc.code AS barcode,
           COALESCE(pm.name, p.own_manufacturer, rm.name) AS manufacturer,
           COALESCE(cp.ncm, p.own_ncm) AS ncm,
           COALESCE(ptree.department, rtree.department) AS department,
           COALESCE(ptree.category, rtree.category) AS category,
           COALESCE(ptree.subcategory, rtree.subcategory) AS subcategory
      FROM public.discount_rule r
      LEFT JOIN public.branch b ON b.id = r.branch_id
      LEFT JOIN public.customer_group cg ON cg.id = r.customer_group_id
      LEFT JOIN public.agreement a ON a.id = r.agreement_id
      LEFT JOIN public.product p ON p.id = r.product_id
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer pm ON pm.id = cp.manufacturer_id
      LEFT JOIN public.product_barcode bc ON bc.product_id = p.id AND bc.is_primary AND bc.deleted_at IS NULL
      LEFT JOIN public.product_group g ON g.id = r.product_group_id
      LEFT JOIN public.catalog_manufacturer rm ON rm.id = r.manufacturer_id
      -- A categoria (do produto ou do alvo) pode ser de qualquer nível: sobe até o departamento.
      LEFT JOIN LATERAL (
        SELECT CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
               CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
               CASE c.level WHEN 3 THEN c.name END AS subcategory
          FROM public.product_category c
          LEFT JOIN public.product_category up ON up.id = c.parent_id
          LEFT JOIN public.product_category top ON top.id = up.parent_id
         WHERE c.id = p.category_id
      ) AS ptree ON true
      LEFT JOIN LATERAL (
        SELECT c.name,
               CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
               CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
               CASE c.level WHEN 3 THEN c.name END AS subcategory
          FROM public.product_category c
          LEFT JOIN public.product_category up ON up.id = c.parent_id
          LEFT JOIN public.product_category top ON top.id = up.parent_id
         WHERE c.id = r.category_id
      ) AS rtree ON true
     WHERE r.economic_group_id = app.current_user_group()
       AND (app.has_permission('rules.view', r.branch_id) OR app.has_permission('rules.manage', r.branch_id))
  ), filtered AS (
    SELECT x.* FROM base x
     WHERE (v_status = 'all' OR x.status = v_status OR (v_status = 'current' AND x.status IN ('active', 'scheduled')))
       AND (v_kind IS NULL OR x.kind = v_kind)
       AND (v_stacking IS NULL OR x.stacking = v_stacking)
       AND (v_level IS NULL OR x.level = v_level)
       AND (v_branch IS NULL OR (v_branch = 'network' AND x.branch_id IS NULL) OR x.branch_id = v_branch_id)
       AND (v_start_from IS NULL OR x.valid_from >= v_start_from)
       AND (v_start_to IS NULL OR x.valid_from <= v_start_to)
       AND (v_end_from IS NULL OR x.valid_to >= v_end_from)
       AND (v_end_to IS NULL OR x.valid_to <= v_end_to)
       AND (v_manufacturer IS NULL OR app.normalize_search(x.manufacturer) LIKE v_manufacturer)
       AND (v_grouping IS NULL
            OR app.normalize_search(pg_catalog.concat_ws(' ', x.department, x.category, x.subcategory)) LIKE v_grouping)
       AND (v_ncm = '' OR x.ncm LIKE v_ncm || '%')
       AND (v_raw = ''
            OR app.normalize_search(x.name) LIKE ALL (v_terms)
            OR x.product_search LIKE ALL (v_terms)
            OR x.product_code::text = v_raw
            OR EXISTS (SELECT 1 FROM public.product_barcode e
                        WHERE e.product_id = x.product_id AND e.code = app.normalize_barcode(v_raw) AND e.deleted_at IS NULL))
  )
  SELECT pg_catalog.jsonb_build_object(
           'total', (SELECT pg_catalog.count(*) FROM filtered),
           'page', v_page,
           'page_size', v_size,
           'rows', COALESCE((
             SELECT pg_catalog.jsonb_agg((pg_catalog.to_jsonb(t) - 'product_search')
                      || pg_catalog.jsonb_build_object('extension', app.last_discount_extension(t.id)) ORDER BY t.ended_at IS NOT NULL, t.valid_from DESC, t.id DESC)
               FROM (SELECT * FROM filtered x
                      ORDER BY x.ended_at IS NOT NULL, x.valid_from DESC, x.id DESC
                      LIMIT v_size OFFSET (v_page - 1) * v_size) t), '[]'::jsonb))
    INTO v_result;
  RETURN v_result;
END;
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.extend_discount_rules(jsonb), app.discounts_ending() TO farmaerp_app;
