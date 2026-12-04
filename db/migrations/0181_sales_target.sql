-- Up Migration

-- Etapa 6, entrega 2: metas por quantidade, produto e fabricante.
--   Além da meta de faturamento (sales_goal), cada filial e cada vendedor dela podem ter, por mês:
--     * quantity     — unidades vendidas, de qualquer produto;
--     * product      — unidades de um produto;
--     * manufacturer — unidades ou faturamento dos produtos de um fabricante.
--   O fabricante é o nome (o do Catálogo ou o próprio do produto), sem diferença de maiúsculas: assim
--   vale para o produto do Catálogo e para o importado de planilha.
--   O atingido sai direto das vendas, na hora: vendas que valem (não canceladas) do mês, menos as
--   devoluções feitas no mês. Não depende da atualização do painel.
--   Quem lança: goals.manage na filial. Quem vê: sales.view ou goals.manage na filial vê todas; quem
--   não tem vê só as próprias metas (as em que é o vendedor).

CREATE TABLE sales_target (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  -- Primeiro dia do mês da meta.
  month date NOT NULL CONSTRAINT sales_target_month_check CHECK (EXTRACT(DAY FROM month) = 1),
  -- Vazio: a meta da filial.
  seller_id uuid REFERENCES user_account (id),
  kind text NOT NULL CONSTRAINT sales_target_kind_check CHECK (kind IN ('quantity', 'product', 'manufacturer')),
  product_id uuid REFERENCES product (id),
  -- Nome do fabricante como aparece e a chave de comparação (minúsculas, sem espaços nas pontas).
  manufacturer_name text,
  manufacturer_key text,
  measure text NOT NULL CONSTRAINT sales_target_measure_check CHECK (measure IN ('quantity', 'revenue')),
  amount numeric(14, 3) NOT NULL CONSTRAINT sales_target_amount_check CHECK (amount > 0 AND amount <= 999999999.99),
  created_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  -- Cada tipo com o seu alvo; faturamento só na meta de fabricante.
  CONSTRAINT sales_target_scope_check CHECK (
    (kind = 'quantity' AND product_id IS NULL AND manufacturer_key IS NULL AND measure = 'quantity')
    OR (kind = 'product' AND product_id IS NOT NULL AND manufacturer_key IS NULL AND measure = 'quantity')
    OR (kind = 'manufacturer' AND product_id IS NULL AND manufacturer_key IS NOT NULL AND manufacturer_name IS NOT NULL
        AND manufacturer_key = lower(btrim(manufacturer_name)) AND manufacturer_key <> '')
  )
);
CREATE UNIQUE INDEX sales_target_key ON sales_target (
  branch_id, month, COALESCE(seller_id, '00000000-0000-0000-0000-000000000000'::uuid), kind,
  COALESCE(product_id, '00000000-0000-0000-0000-000000000000'::uuid), COALESCE(manufacturer_key, ''), measure
) WHERE deleted_at IS NULL;
CREATE INDEX sales_target_economic_group_id_idx ON sales_target (economic_group_id, month);
CREATE INDEX sales_target_seller_id_idx ON sales_target (seller_id);
CREATE INDEX sales_target_product_id_idx ON sales_target (product_id);
CALL app.apply_table_standard('public.sales_target');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sales_target
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'month', 'seller_id', 'kind', 'product_id', 'manufacturer_key', 'measure', 'created_by');
CREATE POLICY sales_target_select ON sales_target FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_sales_target WITH (security_invoker = true) AS SELECT * FROM sales_target WHERE deleted_at IS NULL;
GRANT SELECT ON sales_target, v_sales_target TO farmaerp_app;

-- Lança ou muda a meta. p_product: código do produto, código de barras ou código anterior.
CREATE FUNCTION app.set_sales_target(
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
  IF p_kind IS NULL OR p_kind NOT IN ('quantity', 'product', 'manufacturer') OR v_measure NOT IN ('quantity', 'revenue') THEN
    RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA533', DETAIL = 'Tipo ou medida da meta.';
  END IF;
  -- Unidades com até 3 casas (produto fracionado); faturamento com 2.
  IF p_amount IS NULL OR p_amount <= 0 OR p_amount > 999999999.99
     OR p_amount <> pg_catalog.round(p_amount, CASE WHEN v_measure = 'revenue' THEN 2 ELSE 3 END) THEN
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
GRANT EXECUTE ON FUNCTION app.set_sales_target(uuid, date, uuid, text, text, text, text, numeric) TO farmaerp_app;

-- Tira a meta (exclusão lógica).
CREATE FUNCTION app.remove_sales_target(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch uuid;
BEGIN
  SELECT t.branch_id INTO v_branch FROM public.sales_target t
   WHERE t.id = p_id AND t.economic_group_id = app.current_user_group() AND t.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sales_target %s.', p_id);
  END IF;
  IF NOT app.has_permission('goals.manage', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('goals.manage na filial %s.', v_branch);
  END IF;
  UPDATE public.sales_target SET deleted_at = pg_catalog.now() WHERE id = p_id;
END;
$$;
GRANT EXECUTE ON FUNCTION app.remove_sales_target(uuid) TO farmaerp_app;

-- Metas do mês com o atingido na hora. p_filters: branch, seller.
CREATE FUNCTION app.sales_targets(p_month date, p_filters jsonb) RETURNS jsonb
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
             COALESCE((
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
             ), 0) AS achieved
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
GRANT EXECUTE ON FUNCTION app.sales_targets(date, jsonb) TO farmaerp_app;

-- Fabricantes da rede (para escolher na tela da meta), pelo começo ou por um trecho do nome.
CREATE FUNCTION app.list_manufacturers(p_query text) RETURNS TABLE (name text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.min(pg_catalog.btrim(COALESCE(cm.name, p.own_manufacturer))) AS name
    FROM public.product p
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer cm ON cm.id = cp.manufacturer_id
   WHERE p.economic_group_id = app.current_user_group() AND p.deleted_at IS NULL
     AND app.current_user_group() IS NOT NULL
     AND pg_catalog.btrim(COALESCE(cm.name, p.own_manufacturer, '')) <> ''
     AND (COALESCE(pg_catalog.btrim(p_query), '') = ''
          OR pg_catalog.lower(COALESCE(cm.name, p.own_manufacturer)) LIKE '%' || pg_catalog.lower(pg_catalog.btrim(p_query)) || '%')
   GROUP BY pg_catalog.lower(pg_catalog.btrim(COALESCE(cm.name, p.own_manufacturer)))
   ORDER BY 1
   LIMIT 500
$$;
GRANT EXECUTE ON FUNCTION app.list_manufacturers(text) TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
