-- Up Migration

-- Promoção com preço fixo e importação de promoções por planilha.
--   * A promoção (tipo "promotion", nível produto) pode ter um preço promocional no lugar do
--     percentual: o desconto é o preço do item menos o preço da promoção, vezes a quantidade. Se o
--     preço do item já é igual ou menor, não há desconto. O PDV faz a mesma conta
--     (packages/discount-cases).
--   * A planilha traz código de barras, nome do produto, valor da promoção, data de início e data
--     final. O produto é achado pelo código de barras; o nome serve só para conferência.
--   * A promoção começa às 00:00 do dia inicial e vale até o fim do dia final (horário de Brasília).
--   * Entra como exclusiva: não soma com outros descontos; vale o maior.
--   * Importar de novo o mesmo produto, na mesma abrangência (filial ou rede), com período que se
--     cruza, encerra a promoção importada anterior e grava a nova. Igual à que já existe: fica.
--   * Cada linha vale por si: a que tem erro fica de fora, com o motivo, e as outras entram.
--   * Conferir (p_apply falso) faz tudo e desfaz no fim: mostra o que aconteceria, sem gravar.

ALTER TABLE discount_rule ADD COLUMN promo_price numeric(12, 2)
  CONSTRAINT discount_rule_promo_price_check CHECK (promo_price > 0);

-- Cada tipo usa só os campos dele; o preço promocional substitui o percentual, só na promoção de
-- um produto.
ALTER TABLE discount_rule DROP CONSTRAINT discount_rule_fields_check;
ALTER TABLE discount_rule ADD CONSTRAINT discount_rule_fields_check CHECK (
  (percent IS NOT NULL) = (kind <> 'buy_x_pay_y' AND promo_price IS NULL)
  AND (promo_price IS NULL OR (kind = 'promotion' AND level = 'product'))
  AND (buy_quantity IS NOT NULL) = (kind = 'buy_x_pay_y')
  AND (pay_quantity IS NOT NULL) = (kind = 'buy_x_pay_y')
  AND (min_quantity IS NOT NULL) = (kind = 'quantity')
  AND (payment_method IS NOT NULL) = (kind = 'payment_method')
  AND (customer_group_id IS NOT NULL) = (kind = 'customer_group')
  AND (agreement_id IS NOT NULL) = (kind = 'agreement')
  AND (min_total IS NOT NULL) = (kind = 'cart_total')
  AND (coupon IS NOT NULL) = (kind = 'coupon')
);

DROP TRIGGER block_immutable_columns ON discount_rule;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON discount_rule
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'name', 'kind', 'level', 'product_id', 'product_group_id', 'manufacturer_id',
    'category_id', 'percent', 'buy_quantity', 'pay_quantity', 'min_quantity', 'payment_method', 'customer_group_id',
    'agreement_id', 'min_total', 'coupon', 'stacking', 'valid_from', 'valid_to', 'promo_price'
  );

-- A promoção importada é achada pelo produto (substituição e listagem).
CREATE INDEX discount_rule_promo_lookup_idx ON discount_rule (economic_group_id, product_id)
  WHERE deleted_at IS NULL AND promo_price IS NOT NULL;

-- Regra no formato do cálculo (o mesmo que desce para o PDV), agora com o preço promocional.
CREATE OR REPLACE FUNCTION app.discount_rule_json(p_rule public.discount_rule) RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p_rule.id, 'name', p_rule.name, 'kind', p_rule.kind, 'level', p_rule.level,
    'target_id', COALESCE(p_rule.product_id, p_rule.product_group_id, p_rule.manufacturer_id, p_rule.category_id),
    'branch_id', p_rule.branch_id, 'percent', p_rule.percent, 'buy_quantity', p_rule.buy_quantity,
    'pay_quantity', p_rule.pay_quantity, 'min_quantity', p_rule.min_quantity, 'payment_method', p_rule.payment_method,
    'customer_group_id', p_rule.customer_group_id, 'agreement_id', p_rule.agreement_id, 'min_total', p_rule.min_total,
    'coupon', p_rule.coupon, 'stacking', p_rule.stacking, 'valid_from', p_rule.valid_from, 'valid_to', p_rule.valid_to,
    'promo_price', p_rule.promo_price
  )
$$;

-- O cálculo (igual ao da 0043), com a promoção de preço fixo: desconto = (preço − preço da
-- promoção) × quantidade, nunca negativo.
CREATE OR REPLACE FUNCTION app.discount_calculation(p_rules jsonb, p_lines jsonb, p_context jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  line jsonb;
  rule jsonb;
  product jsonb;
  at timestamptz := (p_context ->> 'at')::timestamptz;
  today date := (p_context ->> 'today')::date;
  methods jsonb := COALESCE(p_context -> 'payment_methods', '[]'::jsonb);
  customer jsonb := p_context -> 'customer';
  coupon text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_context ->> 'coupon', '')));
  cart_cents bigint := 0;
  gross_cents bigint;
  price_cents bigint;
  units bigint;
  amount bigint;
  target text;
  applies boolean;
  best jsonb;
  best_amount bigint;
  cumulative jsonb;
  cumulative_sum bigint;
  chosen jsonb;
  remaining bigint;
  applied jsonb;
  total bigint;
  result jsonb := '[]'::jsonb;
BEGIN
  FOR line IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb)) LOOP
    cart_cents := cart_cents + pg_catalog.round((line ->> 'unit_price')::numeric * (line ->> 'quantity')::numeric * 100)::bigint;
  END LOOP;

  FOR line IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb)) LOOP
    product := line -> 'product';
    gross_cents := pg_catalog.round((line ->> 'unit_price')::numeric * (line ->> 'quantity')::numeric * 100)::bigint;
    price_cents := pg_catalog.round((line ->> 'unit_price')::numeric * 100)::bigint;
    units := pg_catalog.floor((line ->> 'quantity')::numeric)::bigint;
    best := NULL;
    best_amount := 0;
    cumulative := '[]'::jsonb;
    cumulative_sum := 0;
    FOR rule IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_rules, '[]'::jsonb)) ORDER BY value ->> 'id' LOOP
      IF (rule ->> 'valid_from')::timestamptz > at
         OR (rule ->> 'valid_to' IS NOT NULL AND (rule ->> 'valid_to')::timestamptz <= at)
         OR (rule ->> 'branch_id' IS NOT NULL AND rule ->> 'branch_id' IS DISTINCT FROM p_context ->> 'branch_id') THEN
        CONTINUE;
      END IF;
      target := rule ->> 'target_id';
      applies := CASE rule ->> 'level'
        WHEN 'product' THEN target = product ->> 'id'
        WHEN 'price_family' THEN target = product ->> 'price_family_id'
        WHEN 'manufacturer' THEN target = product ->> 'manufacturer_id'
        WHEN 'subcategory' THEN target = product ->> 'subcategory_id'
        WHEN 'category' THEN target = product ->> 'category_id'
        WHEN 'department' THEN target = product ->> 'department_id'
        WHEN 'pricing_group' THEN target = product ->> 'pricing_group_id'
        WHEN 'commission_group' THEN target = product ->> 'commission_group_id'
        WHEN 'store_default' THEN true
        ELSE false
      END;
      IF applies IS NOT TRUE THEN
        CONTINUE;
      END IF;
      applies := CASE rule ->> 'kind'
        WHEN 'payment_method' THEN pg_catalog.jsonb_array_length(methods) > 0
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements_text(methods) m WHERE m.value <> rule ->> 'payment_method')
        WHEN 'customer_group' THEN customer IS NOT NULL AND customer ->> 'group_id' = rule ->> 'customer_group_id'
        WHEN 'agreement' THEN COALESCE(p_context -> 'agreement_ids', '[]'::jsonb) ? (rule ->> 'agreement_id')
        WHEN 'birthday' THEN customer IS NOT NULL AND customer ->> 'birth_date' IS NOT NULL
          AND pg_catalog.date_part('month', (customer ->> 'birth_date')::date) = pg_catalog.date_part('month', today)
        WHEN 'cart_total' THEN cart_cents >= pg_catalog.round((rule ->> 'min_total')::numeric * 100)
        WHEN 'coupon' THEN coupon <> '' AND coupon = rule ->> 'coupon'
        ELSE true
      END;
      IF applies IS NOT TRUE THEN
        CONTINUE;
      END IF;
      amount := CASE
        WHEN rule ->> 'promo_price' IS NOT NULL THEN
          GREATEST(0, pg_catalog.round(
            (price_cents - pg_catalog.round((rule ->> 'promo_price')::numeric * 100)) * (line ->> 'quantity')::numeric
          )::bigint)
        WHEN rule ->> 'kind' = 'buy_x_pay_y' THEN
          (units / (rule ->> 'buy_quantity')::bigint) * ((rule ->> 'buy_quantity')::bigint - (rule ->> 'pay_quantity')::bigint) * price_cents
        WHEN rule ->> 'kind' = 'quantity' THEN
          pg_catalog.round(price_cents * GREATEST(0, units - ((rule ->> 'min_quantity')::bigint - 1)) * (rule ->> 'percent')::numeric / 100)::bigint
        ELSE pg_catalog.round(gross_cents * (rule ->> 'percent')::numeric / 100)::bigint
      END;
      amount := LEAST(amount, gross_cents);
      IF amount <= 0 THEN
        CONTINUE;
      END IF;
      IF rule ->> 'stacking' = 'exclusive' THEN
        IF amount > best_amount THEN
          best := rule;
          best_amount := amount;
        END IF;
      ELSE
        cumulative := cumulative || pg_catalog.jsonb_build_array(rule || pg_catalog.jsonb_build_object('amount_cents', amount));
        cumulative_sum := cumulative_sum + amount;
      END IF;
    END LOOP;

    applied := '[]'::jsonb;
    total := 0;
    IF best IS NOT NULL AND best_amount > cumulative_sum THEN
      applied := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
        'rule_id', best ->> 'id', 'name', best ->> 'name', 'kind', best ->> 'kind', 'amount_cents', best_amount));
      total := best_amount;
    ELSE
      remaining := gross_cents;
      FOR chosen IN SELECT value FROM pg_catalog.jsonb_array_elements(cumulative) LOOP
        amount := LEAST((chosen ->> 'amount_cents')::bigint, remaining);
        EXIT WHEN amount <= 0;
        applied := applied || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
          'rule_id', chosen ->> 'id', 'name', chosen ->> 'name', 'kind', chosen ->> 'kind', 'amount_cents', amount));
        remaining := remaining - amount;
        total := total + amount;
      END LOOP;
    END IF;
    result := result || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'line', (line ->> 'line')::integer, 'total_cents', total, 'applied', applied));
  END LOOP;
  RETURN result;
END;
$$;

-- A lista da retaguarda passa a trazer o preço promocional.
DROP FUNCTION app.list_discount_rules(uuid, boolean);
CREATE FUNCTION app.list_discount_rules(p_branch_id uuid DEFAULT NULL, p_include_ended boolean DEFAULT false)
RETURNS TABLE (
  id uuid, name text, kind text, level text, target_name text, branch_id uuid, branch_name text, percent numeric,
  buy_quantity integer, pay_quantity integer, min_quantity integer, payment_method text, customer_group_name text,
  agreement_name text, min_total numeric, coupon text, stacking text, valid_from timestamptz, valid_to timestamptz,
  ended_at timestamptz, reason text, status text, promo_price numeric
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT r.id, r.name, r.kind, r.level,
         COALESCE(
           (SELECT p.display_name FROM public.product p WHERE p.id = r.product_id),
           (SELECT g.name FROM public.product_group g WHERE g.id = r.product_group_id),
           (SELECT m.name FROM public.catalog_manufacturer m WHERE m.id = r.manufacturer_id),
           (SELECT c.name FROM public.product_category c WHERE c.id = r.category_id)
         ),
         r.branch_id, b.name, r.percent, r.buy_quantity, r.pay_quantity, r.min_quantity, r.payment_method,
         cg.name, a.name, r.min_total, r.coupon, r.stacking, r.valid_from, r.valid_to, r.deleted_at, r.reason,
         CASE
           WHEN r.deleted_at IS NOT NULL THEN 'ended'
           WHEN r.valid_to IS NOT NULL AND r.valid_to <= pg_catalog.now() THEN 'expired'
           WHEN r.valid_from > pg_catalog.now() THEN 'scheduled'
           ELSE 'active'
         END,
         r.promo_price
    FROM public.discount_rule r
    LEFT JOIN public.branch b ON b.id = r.branch_id
    LEFT JOIN public.customer_group cg ON cg.id = r.customer_group_id
    LEFT JOIN public.agreement a ON a.id = r.agreement_id
   WHERE r.economic_group_id = app.current_user_group()
     AND (app.has_permission('rules.view', r.branch_id) OR app.has_permission('rules.manage', r.branch_id))
     AND (p_branch_id IS NULL OR r.branch_id IS NULL OR r.branch_id = p_branch_id)
     AND (p_include_ended OR (r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())))
   ORDER BY r.deleted_at IS NOT NULL, r.valid_from DESC, r.id DESC
   LIMIT 500
$$;

-- Data da planilha, já no formato aaaa-mm-dd (a API converte dd/mm/aaaa). Inválida: erro da linha.
CREATE FUNCTION app.import_date(p_text text, p_field text) RETURNS date
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_text text := NULLIF(pg_catalog.btrim(p_text), '');
  v_date date;
BEGIN
  IF v_text IS NULL OR v_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
    RAISE EXCEPTION 'Uma data da planilha não é válida.' USING ERRCODE = 'FA564', DETAIL = p_field;
  END IF;
  BEGIN
    v_date := v_text::date;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Uma data da planilha não é válida.' USING ERRCODE = 'FA564', DETAIL = p_field;
  END;
  IF pg_catalog.to_char(v_date, 'YYYY-MM-DD') <> v_text OR v_date < DATE '2000-01-01' OR v_date > DATE '2099-12-31' THEN
    RAISE EXCEPTION 'Uma data da planilha não é válida.' USING ERRCODE = 'FA564', DETAIL = p_field;
  END IF;
  RETURN v_date;
END;
$$;

-- Uma linha da planilha de promoções: devolve 'created', 'replaced' ou 'unchanged', e se o preço
-- da promoção não é menor que o preço atual (sem desconto hoje).
CREATE FUNCTION app.import_promotion_row(p_group uuid, p_branch uuid, p_row jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_barcode text := pg_catalog.btrim(COALESCE(p_row ->> 'barcode', ''));
  v_product public.product;
  v_price numeric;
  v_start date;
  v_end date;
  v_from timestamptz;
  v_to timestamptz;
  v_current numeric;
  v_same uuid;
  v_others integer;
BEGIN
  IF v_barcode <> '' THEN
    SELECT p.* INTO v_product
      FROM public.product p
     WHERE p.economic_group_id = p_group AND p.deleted_at IS NULL
       AND EXISTS (
         SELECT 1 FROM public.product_barcode b
          WHERE b.product_id = p.id AND b.code = v_barcode AND b.deleted_at IS NULL
       )
     ORDER BY p.code
     LIMIT 1;
  END IF;
  IF v_product.id IS NULL THEN
    RAISE EXCEPTION 'Nenhum produto com este código de barras.' USING ERRCODE = 'FA563';
  END IF;
  v_price := app.import_number(p_row ->> 'price', 'vlr_promocao', 2);
  IF v_price IS NULL OR v_price <= 0 THEN
    RAISE EXCEPTION 'O valor da promoção precisa ser maior que zero.' USING ERRCODE = 'FA567';
  END IF;
  v_start := app.import_date(p_row ->> 'start', 'data_inicio');
  v_end := app.import_date(p_row ->> 'end', 'data_final');
  IF v_end < v_start THEN
    RAISE EXCEPTION 'A data final é anterior à data inicial.' USING ERRCODE = 'FA565';
  END IF;
  -- Começa às 00:00 do dia inicial e vale até o fim do dia final, no horário de Brasília.
  v_from := v_start::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_to := (v_end + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  IF v_to <= pg_catalog.now() THEN
    RAISE EXCEPTION 'A promoção já terminou.' USING ERRCODE = 'FA566';
  END IF;

  v_current := CASE WHEN p_branch IS NULL THEN app.network_price(v_product.id)
                    ELSE app.effective_price_at(v_product.id, p_branch, pg_catalog.now()) END;

  -- Promoções importadas do mesmo produto e da mesma abrangência com período que se cruza.
  SELECT pg_catalog.min(r.id::text) FILTER (WHERE r.promo_price = v_price AND r.valid_from = v_from AND r.valid_to = v_to)::uuid,
         pg_catalog.count(*) FILTER (WHERE NOT (r.promo_price = v_price AND r.valid_from = v_from AND r.valid_to = v_to))
    INTO v_same, v_others
    FROM public.discount_rule r
   WHERE r.economic_group_id = p_group AND r.product_id = v_product.id AND r.branch_id IS NOT DISTINCT FROM p_branch
     AND r.kind = 'promotion' AND r.promo_price IS NOT NULL AND r.deleted_at IS NULL
     AND r.valid_from < v_to AND r.valid_to > v_from;
  IF v_same IS NOT NULL AND v_others = 0 THEN
    RETURN pg_catalog.jsonb_build_object('action', 'unchanged', 'no_discount', v_current IS NOT NULL AND v_price >= v_current);
  END IF;

  UPDATE public.discount_rule r SET deleted_at = pg_catalog.clock_timestamp()
   WHERE r.economic_group_id = p_group AND r.product_id = v_product.id AND r.branch_id IS NOT DISTINCT FROM p_branch
     AND r.kind = 'promotion' AND r.promo_price IS NOT NULL AND r.deleted_at IS NULL
     AND r.valid_from < v_to AND r.valid_to > v_from;

  INSERT INTO public.discount_rule (
    economic_group_id, branch_id, name, kind, level, product_id, promo_price, stacking, valid_from, valid_to, reason
  ) VALUES (
    p_group, p_branch, pg_catalog.left('Promoção ' || v_product.display_name, 80), 'promotion', 'product', v_product.id,
    v_price, 'exclusive', v_from, v_to, 'Importada da planilha de promoções.'
  );
  RETURN pg_catalog.jsonb_build_object(
    'action', CASE WHEN v_others > 0 OR v_same IS NOT NULL THEN 'replaced' ELSE 'created' END,
    'no_discount', v_current IS NOT NULL AND v_price >= v_current
  );
END;
$$;

-- Importação da planilha de promoções. p_branch_id vazio: vale na rede inteira (exige a permissão
-- em todas as filiais). Linhas: [{line, barcode, name, price, start, end}].
CREATE FUNCTION app.import_promotions(p_branch_id uuid, p_rows jsonb, p_apply boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_row jsonb;
  v_result jsonb;
  v_created integer := 0;
  v_replaced integer := 0;
  v_unchanged integer := 0;
  v_failed integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_warnings jsonb := '[]'::jsonb;
  v_state text;
  v_constraint text;
  v_detail text;
BEGIN
  PERFORM app.require_rules_manage(p_branch_id);
  IF pg_catalog.jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_rows) = 0
     OR pg_catalog.jsonb_array_length(p_rows) > 5000 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Planilha vazia ou com mais de 5.000 linhas.';
  END IF;
  IF p_branch_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.branch b JOIN public.company c ON c.id = b.company_id
     WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = v_group
  ) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.' USING ERRCODE = 'FA004', DETAIL = 'Filial da importação fora do grupo.';
  END IF;

  BEGIN
    FOR v_row IN SELECT r FROM pg_catalog.jsonb_array_elements(p_rows) r LOOP
      BEGIN
        v_result := app.import_promotion_row(v_group, p_branch_id, v_row);
        IF v_result ->> 'action' = 'created' THEN v_created := v_created + 1;
        ELSIF v_result ->> 'action' = 'replaced' THEN v_replaced := v_replaced + 1;
        ELSE v_unchanged := v_unchanged + 1;
        END IF;
        IF (v_result ->> 'no_discount')::boolean AND pg_catalog.jsonb_array_length(v_warnings) < 500 THEN
          v_warnings := v_warnings || pg_catalog.jsonb_build_object(
            'line', v_row -> 'line', 'barcode', pg_catalog.left(v_row ->> 'barcode', 60));
        END IF;
      EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_constraint = CONSTRAINT_NAME, v_detail = PG_EXCEPTION_DETAIL;
        -- Erro que não é de dado (falta de conexão, bloqueio, defeito): a importação inteira para.
        IF v_state !~ '^(FA[0-9]{3}|23[0-9A-Z]{3}|22[0-9A-Z]{3})$' THEN
          RAISE;
        END IF;
        v_failed := v_failed + 1;
        IF v_failed <= 500 THEN
          v_errors := v_errors || pg_catalog.jsonb_build_object(
            'line', v_row -> 'line', 'barcode', pg_catalog.left(v_row ->> 'barcode', 60),
            'sqlstate', v_state, 'constraint', NULLIF(v_constraint, ''),
            'detail', CASE WHEN v_state IN ('FA532', 'FA564') THEN v_detail END
          );
        END IF;
      END;
    END LOOP;
    IF NOT p_apply THEN
      -- Só conferência: desfaz tudo o que as linhas gravaram. Sinal interno, capturado logo abaixo.
      RAISE EXCEPTION SQLSTATE 'ZZPRV';
    END IF;
  EXCEPTION WHEN SQLSTATE 'ZZPRV' THEN
    NULL;
  END;

  RETURN pg_catalog.jsonb_build_object(
    'applied', p_apply, 'total', pg_catalog.jsonb_array_length(p_rows), 'created', v_created, 'replaced', v_replaced,
    'unchanged', v_unchanged, 'failed', v_failed, 'errors', v_errors, 'warnings', v_warnings
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.list_discount_rules(uuid, boolean),
  app.import_promotions(uuid, jsonb, boolean)
TO farmaerp_app;
