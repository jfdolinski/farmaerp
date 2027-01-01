-- Up Migration
-- Desconto DVA (desconto verba adicional, pedido de 01/01/2027): cobre o preço do concorrente no caixa,
-- num item ou na nota toda, com uma verba por loja e por mês.
--   * A verba vale do mês em que foi definida em diante, até ser trocada; a sobra não passa para o mês
--     seguinte. O máximo por venda é opcional.
--   * O caixa reserva na central (só com internet) e a venda confirma, como no cupom. Cancelamento devolve
--     a verba; devolução devolve a parte do que voltou.
--   * Soma com os outros descontos: é calculado por último, sobre o preço já com eles. Fica fora do item
--     do PBM e da taxa de entrega. Não conta como desconto manual do operador.

INSERT INTO permission (code, module, name) VALUES
  ('sales.dva_discount', 'Vendas', 'Lançar desconto DVA (cobrir o preço do concorrente com a verba da loja)');

CREATE TABLE dva_budget (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  -- Primeiro dia do mês em que estes valores começam a valer.
  month date NOT NULL CONSTRAINT dva_budget_month_check CHECK (extract(day FROM month) = 1),
  amount numeric(12, 2) NOT NULL CONSTRAINT dva_budget_amount_check CHECK (amount >= 0),
  max_per_sale numeric(12, 2) CONSTRAINT dva_budget_max_check CHECK (max_per_sale > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX dva_budget_key ON dva_budget (branch_id, month) WHERE deleted_at IS NULL;
CREATE INDEX dva_budget_economic_group_id_idx ON dva_budget (economic_group_id);
CALL app.apply_table_standard('public.dva_budget');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON dva_budget
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'month');

CREATE TABLE dva_competitor (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  name text NOT NULL CONSTRAINT dva_competitor_name_check CHECK (length(name) BETWEEN 2 AND 60 AND name = btrim(name)),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE OF name ON dva_competitor
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE UNIQUE INDEX dva_competitor_name_key ON dva_competitor (branch_id, name) WHERE deleted_at IS NULL;
CREATE INDEX dva_competitor_economic_group_id_idx ON dva_competitor (economic_group_id);
CALL app.apply_table_standard('public.dva_competitor');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON dva_competitor
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id');

-- Cada lançamento: reservado pelo caixa, confirmado quando a venda chega, liberado na desistência ou no
-- cancelamento da venda.
CREATE TABLE dva_use (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  competitor_id uuid NOT NULL REFERENCES dva_competitor (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  -- Venda em andamento no caixa: junta os lançamentos dela para o máximo por venda.
  sale_ref uuid NOT NULL,
  product_id uuid REFERENCES product (id),
  scope text NOT NULL CONSTRAINT dva_use_scope_check CHECK (scope IN ('item', 'sale')),
  quantity numeric(14, 3),
  -- Nosso valor já com os outros descontos (do item ou da nota) e o preço do concorrente (da unidade do
  -- produto ou da nota), como estavam ao lançar.
  our_total numeric(12, 2) NOT NULL,
  competitor_price numeric(12, 2) NOT NULL,
  reserved_amount numeric(12, 2) NOT NULL,
  status text NOT NULL DEFAULT 'reserved' CONSTRAINT dva_use_status_check CHECK (status IN ('reserved', 'confirmed', 'released')),
  reserved_at timestamptz NOT NULL DEFAULT now(),
  -- Mês da verba: o da reserva e, confirmada, o da venda.
  month date NOT NULL CONSTRAINT dva_use_month_check CHECK (extract(day FROM month) = 1),
  sale_id uuid REFERENCES sale (id),
  used_at timestamptz,
  amount numeric(12, 2),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT dva_use_values_check CHECK (our_total > 0 AND competitor_price > 0 AND reserved_amount > 0
    AND (scope = 'item') = (product_id IS NOT NULL) AND (scope = 'item') = (quantity IS NOT NULL) AND (quantity IS NULL OR quantity > 0)),
  CONSTRAINT dva_use_confirmed_check CHECK (
    status <> 'confirmed' OR (sale_id IS NOT NULL AND used_at IS NOT NULL AND amount IS NOT NULL AND amount > 0))
);
CREATE INDEX dva_use_branch_month_idx ON dva_use (branch_id, month, reserved_at DESC);
CREATE INDEX dva_use_sale_ref_idx ON dva_use (sale_ref);
CREATE INDEX dva_use_sale_id_idx ON dva_use (sale_id);
CREATE INDEX dva_use_competitor_id_idx ON dva_use (competitor_id);
CREATE INDEX dva_use_product_id_idx ON dva_use (product_id);
CREATE INDEX dva_use_terminal_id_idx ON dva_use (terminal_id);
CREATE INDEX dva_use_user_id_idx ON dva_use (user_id);
CREATE INDEX dva_use_economic_group_id_idx ON dva_use (economic_group_id);
CALL app.apply_table_standard('public.dva_use');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON dva_use
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'terminal_id', 'competitor_id', 'user_id', 'sale_ref', 'product_id', 'scope', 'quantity',
    'our_total', 'competitor_price', 'reserved_amount', 'reserved_at');

CREATE POLICY dva_budget_select ON dva_budget FOR SELECT TO farmaerp_app
  USING (branch_id = ANY ((SELECT app.permitted_branch_ids('rules.view'))::uuid[])
         OR branch_id = ANY ((SELECT app.permitted_branch_ids('rules.manage'))::uuid[]));
CREATE POLICY dva_competitor_select ON dva_competitor FOR SELECT TO farmaerp_app
  USING (branch_id = ANY ((SELECT app.permitted_branch_ids('rules.view'))::uuid[])
         OR branch_id = ANY ((SELECT app.permitted_branch_ids('rules.manage'))::uuid[]));
CREATE POLICY dva_use_select ON dva_use FOR SELECT TO farmaerp_app
  USING (branch_id = ANY ((SELECT app.permitted_branch_ids('rules.view'))::uuid[])
         OR branch_id = ANY ((SELECT app.permitted_branch_ids('rules.manage'))::uuid[]));
CREATE VIEW v_dva_budget WITH (security_invoker = true) AS SELECT * FROM dva_budget WHERE deleted_at IS NULL;
CREATE VIEW v_dva_competitor WITH (security_invoker = true) AS SELECT * FROM dva_competitor WHERE deleted_at IS NULL;
CREATE VIEW v_dva_use WITH (security_invoker = true) AS SELECT * FROM dva_use WHERE deleted_at IS NULL;
GRANT SELECT ON dva_budget, dva_competitor, dva_use, v_dva_budget, v_dva_competitor, v_dva_use TO farmaerp_app;

-- Parte do DVA em cada item: está dentro de discount e não conta como desconto manual do caixa.
ALTER TABLE sale_item ADD COLUMN dva_discount numeric(12, 2) NOT NULL DEFAULT 0
  CONSTRAINT sale_item_dva_discount_check CHECK (dva_discount >= 0);
CREATE OR REPLACE VIEW v_sale_item WITH (security_invoker = true) AS
  SELECT * FROM sale_item WHERE deleted_at IS NULL;
DROP TRIGGER block_immutable_columns ON sale_item;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sale_item
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'sale_id', 'line', 'product_id', 'barcode_id', 'quantity', 'unit_price', 'central_price',
    'discount', 'total', 'batch_id', 'auto_discount', 'seller_id', 'quote_id', 'pbm_authorization_id', 'pbm_discount',
    'coupon_discount', 'dva_discount'
  );

ALTER TABLE sale_alert DROP CONSTRAINT sale_alert_kind_check;
ALTER TABLE sale_alert ADD CONSTRAINT sale_alert_kind_check CHECK (kind IN (
  'price_divergence', 'discount_above_rule', 'discount_above_limit', 'operator_permission',
  'negative_stock', 'product_status', 'agreement_link', 'offline_zero_stock',
  'controlled_missing', 'controlled_release', 'controlled_pending', 'prescription_expired', 'prescription_type',
  'seller_permission', 'quote_status', 'return_permission', 'return_credit', 'auto_discount',
  'credit_limit', 'credit_blocked', 'credit_overdue', 'credit_schedule', 'credit_dependent', 'credit_release',
  'cashback_use', 'agreement_limit', 'pbm', 'product_kind', 'margin_below', 'coupon', 'dva'
));

-- Verba que vale na loja no mês: a última definida até ele. Sem linha: a loja não usa o DVA.
CREATE FUNCTION app.dva_budget_at(p_branch_id uuid, p_month date) RETURNS public.dva_budget
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.* FROM public.dva_budget b
   WHERE b.branch_id = p_branch_id AND b.month <= p_month AND b.deleted_at IS NULL
   ORDER BY b.month DESC LIMIT 1
$$;

-- Usado e em andamento no mês. A reserva de mais de duas horas não segura a verba; o que foi devolvido
-- sai do usado, na proporção da quantidade.
CREATE FUNCTION app.dva_spent(p_branch_id uuid, p_month date) RETURNS TABLE (used numeric, reserved numeric)
LANGUAGE sql STABLE SECURITY DEFINER ROWS 1
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.sum(u.amount) FILTER (WHERE u.status = 'confirmed'), 0)
         - COALESCE((
             SELECT pg_catalog.round(pg_catalog.sum(si.dva_discount * ri.quantity / si.quantity), 2)
               FROM public.sale_item si
               JOIN public.sale_return_item ri ON ri.sale_item_id = si.id AND ri.deleted_at IS NULL
              WHERE si.dva_discount > 0 AND si.deleted_at IS NULL
                AND si.sale_id IN (SELECT x.sale_id FROM public.dva_use x
                                    WHERE x.branch_id = p_branch_id AND x.month = p_month AND x.status = 'confirmed' AND x.deleted_at IS NULL)), 0),
         COALESCE(pg_catalog.sum(u.reserved_amount) FILTER (
           WHERE u.status = 'reserved' AND u.reserved_at > pg_catalog.now() - interval '2 hours'), 0)
    FROM public.dva_use u
   WHERE u.branch_id = p_branch_id AND u.month = p_month AND u.deleted_at IS NULL
$$;

-- Verba da loja deste mês em diante: {branchIds, amount, maxPerSale}. Zero desliga o DVA na loja.
CREATE FUNCTION app.set_dva_budget(p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_month date := pg_catalog.date_trunc('month', app.local_today())::date;
  v_branch uuid;
BEGIN
  IF pg_catalog.jsonb_array_length(p_data -> 'branchIds') = 0 THEN
    RAISE EXCEPTION 'Confira os dados do desconto DVA.' USING ERRCODE = 'FA459', DETAIL = 'Nenhuma loja escolhida.';
  END IF;
  FOR v_branch IN SELECT DISTINCT x.value::uuid FROM pg_catalog.jsonb_array_elements_text(p_data -> 'branchIds') x ORDER BY 1 LOOP
    PERFORM app.require_rules_manage(v_branch);
    INSERT INTO public.dva_budget (economic_group_id, branch_id, month, amount, max_per_sale)
    VALUES (v_group, v_branch, v_month, (p_data ->> 'amount')::numeric, (p_data ->> 'maxPerSale')::numeric)
    ON CONFLICT (branch_id, month) WHERE deleted_at IS NULL
    DO UPDATE SET amount = EXCLUDED.amount, max_per_sale = EXCLUDED.max_per_sale;
  END LOOP;
END;
$$;

-- Concorrente nas lojas escolhidas: {branchIds, name}. A loja que já tem o nome fica como está.
CREATE FUNCTION app.create_dva_competitor(p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_branch uuid;
  v_new integer := 0;
BEGIN
  IF pg_catalog.jsonb_array_length(p_data -> 'branchIds') = 0 THEN
    RAISE EXCEPTION 'Confira os dados do desconto DVA.' USING ERRCODE = 'FA459', DETAIL = 'Nenhuma loja escolhida.';
  END IF;
  FOR v_branch IN SELECT DISTINCT x.value::uuid FROM pg_catalog.jsonb_array_elements_text(p_data -> 'branchIds') x ORDER BY 1 LOOP
    PERFORM app.require_rules_manage(v_branch);
    INSERT INTO public.dva_competitor (economic_group_id, branch_id, name)
    VALUES (v_group, v_branch, pg_catalog.btrim(COALESCE(p_data ->> 'name', '')))
    ON CONFLICT (branch_id, name) WHERE deleted_at IS NULL DO NOTHING;
    IF FOUND THEN
      v_new := v_new + 1;
    END IF;
  END LOOP;
  IF v_new = 0 THEN
    RAISE EXCEPTION 'Este concorrente já está cadastrado.' USING ERRCODE = 'FA460';
  END IF;
END;
$$;

-- Tira o concorrente da lista do caixa. Os lançamentos feitos com ele continuam.
CREATE FUNCTION app.remove_dva_competitor(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch uuid;
BEGIN
  SELECT c.branch_id INTO v_branch FROM public.dva_competitor c
   WHERE c.id = p_id AND c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL;
  IF v_branch IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('dva_competitor %s.', p_id);
  END IF;
  PERFORM app.require_rules_manage(v_branch);
  UPDATE public.dva_competitor SET deleted_at = pg_catalog.now() WHERE id = p_id;
END;
$$;

-- Aba DVA: a verba de cada loja no mês, os concorrentes e os lançamentos (os 500 mais novos).
CREATE FUNCTION app.dva_panel(p_month date, p_branch_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branches uuid[];
BEGIN
  SELECT pg_catalog.array_agg(DISTINCT x.id) INTO v_branches
    FROM pg_catalog.unnest(app.permitted_branch_ids('rules.view') || app.permitted_branch_ids('rules.manage')) x(id)
   WHERE p_branch_id IS NULL OR x.id = p_branch_id;
  IF v_branches IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Desconto DVA sem rules.view.';
  END IF;
  IF p_month IS NULL OR p_month <> pg_catalog.date_trunc('month', p_month)::date THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Mês do DVA.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'branches', (
      SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'branch_id', b.id, 'branch_name', b.name, 'amount', w.amount, 'max_per_sale', w.max_per_sale,
               'used', s.used, 'reserved', s.reserved, 'remaining', w.amount - s.used - s.reserved,
               'can_manage', app.has_permission('rules.manage', b.id)) ORDER BY b.name, b.id), '[]'::jsonb)
        FROM public.branch b
        CROSS JOIN LATERAL app.dva_spent(b.id, p_month) s
        LEFT JOIN LATERAL (
          SELECT d.amount, d.max_per_sale FROM public.dva_budget d
           WHERE d.branch_id = b.id AND d.month <= p_month AND d.deleted_at IS NULL ORDER BY d.month DESC LIMIT 1) w ON true
       WHERE b.id = ANY (v_branches) AND b.deleted_at IS NULL),
    'competitors', (
      SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', c.id, 'name', c.name, 'branch_id', c.branch_id, 'branch_name', b.name,
               'can_manage', app.has_permission('rules.manage', b.id)) ORDER BY c.name, b.name, c.id), '[]'::jsonb)
        FROM public.dva_competitor c JOIN public.branch b ON b.id = c.branch_id
       WHERE c.branch_id = ANY (v_branches) AND c.deleted_at IS NULL),
    'uses', (
      SELECT COALESCE(pg_catalog.jsonb_agg(x.line ORDER BY x.at DESC, x.id DESC), '[]'::jsonb)
        FROM (
          SELECT u.id, COALESCE(u.used_at, u.reserved_at) AS at, pg_catalog.jsonb_build_object(
                   'id', u.id, 'at', COALESCE(u.used_at, u.reserved_at), 'branch_name', b.name, 'status', u.status,
                   'sale_id', u.sale_id, 'sale_code', s.code, 'user_name', a.name, 'scope', u.scope,
                   'product_code', p.code, 'product_name', p.display_name, 'quantity', u.quantity,
                   'competitor_name', c.name, 'our_total', u.our_total, 'competitor_price', u.competitor_price,
                   'amount', COALESCE(u.amount, u.reserved_amount)) AS line
            FROM public.dva_use u
            JOIN public.branch b ON b.id = u.branch_id
            JOIN public.dva_competitor c ON c.id = u.competitor_id
            JOIN public.user_account a ON a.id = u.user_id
            LEFT JOIN public.product p ON p.id = u.product_id
            LEFT JOIN public.sale s ON s.id = u.sale_id
           WHERE u.branch_id = ANY (v_branches) AND u.month = p_month AND u.deleted_at IS NULL
             AND (u.status = 'confirmed' OR (u.status = 'released' AND u.sale_id IS NOT NULL)
                  OR (u.status = 'reserved' AND u.reserved_at > pg_catalog.now() - interval '2 hours'))
           ORDER BY COALESCE(u.used_at, u.reserved_at) DESC, u.id DESC LIMIT 500) x));
END;
$$;

-- Quem está no caixa pode lançar o DVA nesta loja? Devolve o grupo.
CREATE FUNCTION app.require_dva_user(p_terminal public.terminal, p_user_id uuid) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid;
BEGIN
  SELECT c.economic_group_id INTO v_group FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = p_terminal.branch_id;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = p_user_id AND u.economic_group_id = v_group AND u.deleted_at IS NULL)
     OR NOT app.user_has_permission(p_user_id, 'sales.dva_discount', p_terminal.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'DVA sem sales.dva_discount.';
  END IF;
  RETURN v_group;
END;
$$;

-- O que a janela do caixa precisa: os concorrentes da loja, o saldo do mês, o máximo por venda e quanto
-- ainda cabe nesta venda.
CREATE FUNCTION app.pdv_dva_options(p_user_id uuid, p_sale_ref uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_month date := pg_catalog.date_trunc('month', app.local_today())::date;
  v_budget public.dva_budget;
  v_remaining numeric;
  v_in_sale numeric;
BEGIN
  PERFORM app.require_dva_user(v_terminal, p_user_id);
  v_budget := app.dva_budget_at(v_terminal.branch_id, v_month);
  IF v_budget.id IS NULL OR v_budget.amount = 0 THEN
    RAISE EXCEPTION 'Esta loja não tem verba para o desconto DVA.' USING ERRCODE = 'FA461';
  END IF;
  SELECT GREATEST(v_budget.amount - s.used - s.reserved, 0) INTO v_remaining FROM app.dva_spent(v_terminal.branch_id, v_month) s;
  SELECT COALESCE(pg_catalog.sum(u.reserved_amount), 0) INTO v_in_sale FROM public.dva_use u
   WHERE u.sale_ref = p_sale_ref AND u.branch_id = v_terminal.branch_id AND u.status = 'reserved' AND u.deleted_at IS NULL;
  RETURN pg_catalog.jsonb_build_object(
    'remaining', v_remaining, 'max_per_sale', v_budget.max_per_sale,
    'available', CASE WHEN v_budget.max_per_sale IS NULL THEN v_remaining
                      ELSE LEAST(v_remaining, GREATEST(v_budget.max_per_sale - v_in_sale, 0)) END,
    'competitors', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', c.id, 'name', c.name) ORDER BY c.name), '[]'::jsonb)
                      FROM public.dva_competitor c WHERE c.branch_id = v_terminal.branch_id AND c.deleted_at IS NULL));
END;
$$;

-- Reserva a verba: {user_id, sale_ref, competitor_id, scope, product_id, quantity, our_total,
-- competitor_price, amount, replaces}. replaces é o lançamento que este troca (mesmo item ou a nota).
CREATE FUNCTION app.pdv_dva_reserve(p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_month date := pg_catalog.date_trunc('month', app.local_today())::date;
  v_user uuid := (p_data ->> 'user_id')::uuid;
  v_ref uuid := (p_data ->> 'sale_ref')::uuid;
  v_product uuid := (p_data ->> 'product_id')::uuid;
  v_quantity numeric := (p_data ->> 'quantity')::numeric;
  v_total numeric := (p_data ->> 'our_total')::numeric;
  v_price numeric := (p_data ->> 'competitor_price')::numeric;
  v_amount numeric := (p_data ->> 'amount')::numeric;
  v_group uuid;
  v_budget public.dva_budget;
  v_remaining numeric;
  v_in_sale numeric;
  v_difference numeric;
  v_id uuid;
BEGIN
  v_group := app.require_dva_user(v_terminal, v_user);
  IF NOT EXISTS (SELECT 1 FROM public.dva_competitor c
                  WHERE c.id = (p_data ->> 'competitor_id')::uuid AND c.branch_id = v_terminal.branch_id AND c.deleted_at IS NULL)
     OR (v_product IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.product p WHERE p.id = v_product AND p.economic_group_id = v_group AND p.deleted_at IS NULL)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Concorrente ou produto do DVA.';
  END IF;
  v_difference := v_total - CASE WHEN p_data ->> 'scope' = 'item' THEN pg_catalog.round(v_price * v_quantity, 2) ELSE v_price END;
  IF v_difference IS NULL OR v_difference <= 0 OR v_amount > v_difference THEN
    RAISE EXCEPTION 'O desconto DVA vai só até o preço do concorrente.' USING ERRCODE = 'FA462';
  END IF;

  -- Trava a verba da loja: dois caixas não gastam o mesmo saldo.
  PERFORM 1 FROM public.dva_budget b WHERE b.branch_id = v_terminal.branch_id AND b.deleted_at IS NULL ORDER BY b.month, b.id FOR UPDATE;
  v_budget := app.dva_budget_at(v_terminal.branch_id, v_month);
  IF v_budget.id IS NULL OR v_budget.amount = 0 THEN
    RAISE EXCEPTION 'Esta loja não tem verba para o desconto DVA.' USING ERRCODE = 'FA461';
  END IF;
  UPDATE public.dva_use SET status = 'released'
   WHERE id = (p_data ->> 'replaces')::uuid AND sale_ref = v_ref AND terminal_id = v_terminal.id AND status = 'reserved' AND deleted_at IS NULL;
  SELECT v_budget.amount - s.used - s.reserved INTO v_remaining FROM app.dva_spent(v_terminal.branch_id, v_month) s;
  IF v_amount > v_remaining THEN
    RAISE EXCEPTION 'A verba DVA da loja não cobre este desconto.' USING ERRCODE = 'FA463',
      DETAIL = pg_catalog.format('Saldo %s, pedido %s.', v_remaining, v_amount);
  END IF;
  SELECT COALESCE(pg_catalog.sum(u.reserved_amount), 0) INTO v_in_sale FROM public.dva_use u
   WHERE u.sale_ref = v_ref AND u.branch_id = v_terminal.branch_id AND u.status = 'reserved' AND u.deleted_at IS NULL;
  IF v_in_sale + v_amount > v_budget.max_per_sale THEN
    RAISE EXCEPTION 'O desconto DVA passa do máximo por venda desta loja.' USING ERRCODE = 'FA464',
      DETAIL = pg_catalog.format('Máximo %s, já na venda %s, pedido %s.', v_budget.max_per_sale, v_in_sale, v_amount);
  END IF;
  INSERT INTO public.dva_use (economic_group_id, branch_id, terminal_id, competitor_id, user_id, sale_ref, product_id, scope, quantity,
                              our_total, competitor_price, reserved_amount, month)
  VALUES (v_group, v_terminal.branch_id, v_terminal.id, (p_data ->> 'competitor_id')::uuid, v_user, v_ref, v_product, p_data ->> 'scope',
          v_quantity, v_total, v_price, v_amount, v_month)
  RETURNING id INTO v_id;
  RETURN pg_catalog.jsonb_build_object('reservation_id', v_id, 'amount', v_amount, 'remaining', v_remaining - v_amount);
END;
$$;

-- Desistência no caixa. Sem a reserva (já liberada ou usada), não faz nada.
CREATE FUNCTION app.pdv_dva_release(p_reservation_ids uuid[]) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
BEGIN
  UPDATE public.dva_use SET status = 'released'
   WHERE id = ANY (p_reservation_ids) AND status = 'reserved' AND terminal_id = v_terminal.id AND deleted_at IS NULL;
END;
$$;

-- Os lançamentos da venda que chega (dva_uses: [{reservation_id, amount, product_id}], product_id vazio na
-- nota toda) estão no formato e somam a parte DVA dos itens?
CREATE FUNCTION app.dva_payload_valid(p_payload jsonb) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  money constant text := '^\d{1,10}(\.\d{1,2})?$';
  v_uses jsonb := COALESCE(NULLIF(p_payload -> 'dva_uses', 'null'::jsonb), '[]'::jsonb);
  v_items numeric;
BEGIN
  SELECT COALESCE(pg_catalog.sum((i.value ->> 'dva_discount')::numeric), 0) INTO v_items
    FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') i;
  IF pg_catalog.jsonb_typeof(v_uses) <> 'array' OR pg_catalog.jsonb_array_length(v_uses) > 999
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements(v_uses) u
        WHERE pg_catalog.jsonb_typeof(u.value) <> 'object' OR COALESCE(u.value ->> 'reservation_id', '') !~ uuid_any
           OR COALESCE(u.value ->> 'amount', '') !~ money
           OR (u.value ->> 'product_id' IS NOT NULL AND NOT EXISTS (
             SELECT 1 FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') i WHERE i.value ->> 'product_id' = u.value ->> 'product_id'))) THEN
    RETURN false;
  END IF;
  RETURN v_items = (SELECT COALESCE(pg_catalog.sum((u.value ->> 'amount')::numeric), 0) FROM pg_catalog.jsonb_array_elements(v_uses) u)
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_uses) u WHERE (u.value ->> 'amount')::numeric = 0);
END;
$$;

-- Chegada da venda com DVA: confirma as reservas no mês da venda e confere os valores. A venda já
-- aconteceu: o que não bate vira alerta, e a verba pode ficar negativa.
CREATE FUNCTION app.dva_record_sale(p_terminal public.terminal, p_group_id uuid, p_sale_id uuid, p_sold_at timestamptz, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_entry jsonb;
  v_use public.dva_use;
  v_product uuid;
  v_amount numeric;
  v_base numeric;
  v_expected numeric;
  v_problem text;
  v_item_uses numeric;
  v_month date := pg_catalog.date_trunc('month', (p_sold_at AT TIME ZONE 'America/Sao_Paulo')::date)::date;
BEGIN
  IF COALESCE(NULLIF(p_payload -> 'dva_uses', 'null'::jsonb), '[]'::jsonb) = '[]'::jsonb THEN
    RETURN;
  END IF;
  SELECT COALESCE(pg_catalog.sum((u.value ->> 'amount')::numeric), 0) INTO v_item_uses
    FROM pg_catalog.jsonb_array_elements(p_payload -> 'dva_uses') u WHERE u.value ->> 'product_id' IS NOT NULL;
  FOR v_entry IN SELECT u.value FROM pg_catalog.jsonb_array_elements(p_payload -> 'dva_uses') u LOOP
    v_amount := (v_entry ->> 'amount')::numeric;
    v_product := (v_entry ->> 'product_id')::uuid;
    v_problem := NULL;
    v_expected := NULL;
    SELECT d.* INTO v_use FROM public.dva_use d
     WHERE d.id = (v_entry ->> 'reservation_id')::uuid AND d.economic_group_id = p_group_id AND d.terminal_id = p_terminal.id AND d.deleted_at IS NULL
     FOR UPDATE;
    IF v_use.id IS NULL OR v_use.status = 'confirmed' OR v_use.product_id IS DISTINCT FROM v_product THEN
      v_problem := 'reservation';
    ELSE
      UPDATE public.dva_use SET status = 'confirmed', sale_id = p_sale_id, used_at = p_sold_at, amount = v_amount, month = v_month WHERE id = v_use.id;
      -- Até onde o desconto podia ir: o valor com os outros descontos menos o do concorrente. O produto pode
      -- estar em mais de um item (lotes do controlado): conta a soma deles. Na nota
      -- toda, sem o PBM nem a taxa de entrega e depois dos lançamentos por item.
      IF v_use.scope = 'item' THEN
        SELECT pg_catalog.sum(si.total + si.dva_discount) - pg_catalog.round(v_use.competitor_price * pg_catalog.sum(si.quantity), 2) INTO v_base
          FROM public.sale_item si
         WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL AND si.pbm_discount = 0 AND si.product_id = v_product;
      ELSE
        SELECT pg_catalog.sum(si.total + si.dva_discount) - v_item_uses - v_use.competitor_price INTO v_base
          FROM public.sale_item si
         WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL AND si.pbm_discount = 0
           AND si.product_id IS DISTINCT FROM app.delivery_fee_product(p_group_id);
      END IF;
      v_expected := LEAST(v_use.reserved_amount, GREATEST(COALESCE(v_base, 0), 0));
      IF v_amount > v_expected THEN
        v_problem := 'amount';
      END IF;
    END IF;
    IF v_problem IS NOT NULL THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, p_sale_id,
              (SELECT si.id FROM public.sale_item si WHERE si.sale_id = p_sale_id AND si.product_id = v_product ORDER BY si.line LIMIT 1), 'dva', pg_catalog.jsonb_build_object(
        'problem', v_problem, 'amount', v_amount, 'expected', v_expected));
    END IF;
  END LOOP;
END;
$$;

-- As funções abaixo são as de antes com o DVA: a venda que chega, a conferência do cupom (a base dele não
-- perde o DVA), o cancelamento, as últimas vendas do produto e o detalhe da venda.

CREATE OR REPLACE FUNCTION app.sync_apply_sale(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  fee_product uuid := app.delivery_fee_product(p_group_id);
  uuid_v7 constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$';
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  money constant text := '^\d{1,10}(\.\d{1,2})?$';
  sale_id uuid;
  sale_at timestamptz;
  operator_id uuid;
  buyer_id uuid;
  seller uuid;
  from_quote uuid;
  credit public.sale_return;
  credit_used numeric;
  credit_problem text;
  quote_row public.quote;
  merged uuid;
  item jsonb;
  payment jsonb;
  item_id uuid;
  product_row public.product;
  line_gross numeric;
  sum_gross numeric := 0;
  sum_discount numeric := 0;
  sum_items numeric := 0;
  sum_paid numeric := 0;
  sum_change numeric := 0;
  lines integer[] := '{}';
  central numeric;
  percent numeric;
  rule_max numeric;
  operator_limit numeric;
  releaser uuid;
  releaser_limit numeric;
  allocation record;
  balance numeric;
  status_now text;
  terminal_number smallint;
  auto numeric;
  pbm_problem text;
  manual numeric;
  sale_lines jsonb := '[]'::jsonb;
  expected jsonb;
  expected_cents numeric;
BEGIN
  -- Forma geral.
  IF (p_payload ->> 'id') !~ uuid_v7
     OR (p_payload ->> 'cash_session_id') !~ uuid_any
     OR (p_payload ->> 'operator_id') !~ uuid_any
     OR (p_payload ->> 'customer_id') !~ uuid_any
     OR (p_payload ->> 'seller_id') !~ uuid_any
     OR (p_payload ->> 'quote_id') !~ uuid_any
     OR (p_payload ->> 'number') !~ '^[1-9][0-9]{0,8}$'
     OR p_payload ->> 'sold_at' IS NULL
     OR (p_payload ->> 'sold_at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
     OR (p_payload ->> 'fiscal_model') NOT IN ('65', '55')
     OR pg_catalog.jsonb_typeof(p_payload -> 'items') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'items') NOT BETWEEN 1 AND 999
     OR pg_catalog.jsonb_typeof(p_payload -> 'payments') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'payments') NOT BETWEEN 1 AND 20
     OR (p_payload ->> 'subtotal') !~ money OR (p_payload ->> 'discount_total') !~ money
     OR (p_payload ->> 'total') !~ money
     OR (p_payload ? 'coupon' AND p_payload -> 'coupon' <> 'null'::jsonb
         AND (pg_catalog.jsonb_typeof(p_payload -> 'coupon') <> 'string' OR pg_catalog.length(p_payload ->> 'coupon') > 40)) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Venda fora do formato.';
  END IF;
  sale_id := (p_payload ->> 'id')::uuid;
  operator_id := (p_payload ->> 'operator_id')::uuid;
  buyer_id := (p_payload ->> 'customer_id')::uuid;
  seller := (p_payload ->> 'seller_id')::uuid;
  from_quote := (p_payload ->> 'quote_id')::uuid;
  BEGIN
    sale_at := (p_payload ->> 'sold_at')::timestamptz;
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Data da venda impossível.';
  END;

  IF EXISTS (SELECT 1 FROM public.sale s WHERE s.id = sale_id)
     OR EXISTS (
       SELECT 1 FROM public.sale s
        WHERE s.terminal_id = p_terminal.id AND s.number = (p_payload ->> 'number')::bigint AND s.deleted_at IS NULL
     ) THEN
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('Venda %s, número %s.', sale_id, p_payload ->> 'number');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.cash_session s
     WHERE s.id = (p_payload ->> 'cash_session_id')::uuid AND s.terminal_id = p_terminal.id AND s.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Turno de caixa desconhecido neste terminal.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = operator_id AND u.economic_group_id = p_group_id)
     OR (buyer_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.customer c WHERE c.id = buyer_id AND c.economic_group_id = p_group_id
     ))
     OR (seller IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.user_account u WHERE u.id = seller AND u.economic_group_id = p_group_id
     ))
     OR (from_quote IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.quote q WHERE q.id = from_quote AND q.economic_group_id = p_group_id
     )) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Operador, vendedor, cliente ou orçamento fora do grupo.';
  END IF;

  -- Itens: forma, produto do grupo e contas.
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') LOOP
    IF pg_catalog.jsonb_typeof(item) IS DISTINCT FROM 'object'
       OR (item ->> 'id') !~ uuid_v7 OR (item ->> 'product_id') !~ uuid_any
       OR (item ->> 'barcode_id') !~ uuid_any OR (item ->> 'batch_id') !~ uuid_any
       OR (item ->> 'line') !~ '^[1-9][0-9]{0,2}$'
       OR (item ->> 'quantity') !~ '^\d{1,11}(\.\d{1,3})?$' OR (item ->> 'quantity')::numeric <= 0
       OR (item ->> 'unit_price') !~ money OR (item ->> 'discount') !~ money OR (item ->> 'total') !~ money
       OR (item ->> 'auto_discount') !~ money
       OR (item ? 'discount_rules' AND item -> 'discount_rules' <> 'null'::jsonb AND (
             pg_catalog.jsonb_typeof(item -> 'discount_rules') <> 'array'
             OR pg_catalog.jsonb_array_length(item -> 'discount_rules') > 20
             OR EXISTS (
               SELECT 1 FROM pg_catalog.jsonb_array_elements(item -> 'discount_rules') r
                WHERE pg_catalog.jsonb_typeof(r.value) <> 'object' OR (r.value ->> 'rule_id') !~ uuid_any
                   OR (r.value ->> 'amount') !~ money OR (r.value ->> 'amount')::numeric <= 0)
             OR (SELECT COALESCE(pg_catalog.sum((r.value ->> 'amount')::numeric), 0)
                   FROM pg_catalog.jsonb_array_elements(item -> 'discount_rules') r)
                <> COALESCE((item ->> 'auto_discount')::numeric, 0)))
       OR (COALESCE((item ->> 'auto_discount')::numeric, 0) > 0
           AND (item -> 'discount_rules' IS NULL OR item -> 'discount_rules' = 'null'::jsonb))
       OR (item ->> 'coupon_discount') !~ money
       OR (item ->> 'dva_discount') !~ money
       OR COALESCE((item ->> 'auto_discount')::numeric, 0) + COALESCE((item ->> 'coupon_discount')::numeric, 0)
          + COALESCE((item ->> 'dva_discount')::numeric, 0) > COALESCE((item ->> 'discount')::numeric, 0)
       -- O DVA nunca entra no item do PBM.
       OR (COALESCE((item ->> 'dva_discount')::numeric, 0) > 0 AND item ? 'pbm' AND item -> 'pbm' <> 'null'::jsonb)
       -- Parte do cupom no item: só com a reserva do cupom na venda, e nunca no item do PBM.
       OR (COALESCE((item ->> 'coupon_discount')::numeric, 0) > 0
           AND (COALESCE(p_payload -> 'coupon_use' ->> 'reservation_id', '') !~ uuid_any
                OR (item ? 'pbm' AND item -> 'pbm' <> 'null'::jsonb)))
       -- PBM: a autorização e o desconto do programa, que não passa do desconto do item junto com os automáticos.
       OR (item ? 'pbm' AND item -> 'pbm' <> 'null'::jsonb AND (
             pg_catalog.jsonb_typeof(item -> 'pbm') <> 'object'
             OR (item -> 'pbm' ->> 'authorization_id') IS NULL OR (item -> 'pbm' ->> 'discount') IS NULL
             OR (item -> 'pbm' ->> 'authorization_id') !~ uuid_any
             OR (item -> 'pbm' ->> 'discount') !~ money
             OR (item -> 'pbm' ->> 'discount')::numeric + COALESCE((item ->> 'auto_discount')::numeric, 0)
                > COALESCE((item ->> 'discount')::numeric, 0)))
       OR (item ->> 'line')::integer = ANY (lines) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = 'Item fora do formato.';
    END IF;
    lines := lines || (item ->> 'line')::integer;
    IF NOT EXISTS (
         SELECT 1 FROM public.product p WHERE p.id = (item ->> 'product_id')::uuid AND p.economic_group_id = p_group_id
       )
       OR (item ->> 'barcode_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.product_barcode pb
          WHERE pb.id = (item ->> 'barcode_id')::uuid AND pb.product_id = (item ->> 'product_id')::uuid
       ))
       OR (item ->> 'batch_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.product_batch pb
          WHERE pb.id = (item ->> 'batch_id')::uuid AND pb.product_id = (item ->> 'product_id')::uuid
            AND pb.branch_id = p_terminal.branch_id AND pb.deleted_at IS NULL
       )) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('Item da linha %s.', item ->> 'line');
    END IF;
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(item -> 'discount_rules', 'null'::jsonb), '[]'::jsonb)) r
       WHERE NOT EXISTS (
         SELECT 1 FROM public.discount_rule d WHERE d.id = (r.value ->> 'rule_id')::uuid AND d.economic_group_id = p_group_id
       )
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('Regra de desconto do item da linha %s.', item ->> 'line');
    END IF;
    line_gross := round((item ->> 'quantity')::numeric * (item ->> 'unit_price')::numeric, 2);
    IF (item ->> 'discount')::numeric > line_gross
       OR (item ->> 'total')::numeric <> line_gross - (item ->> 'discount')::numeric THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Conta do item da linha %s.', item ->> 'line');
    END IF;
    IF item ? 'zero_stock_release' AND item -> 'zero_stock_release' <> 'null'::jsonb AND (
         pg_catalog.jsonb_typeof(item -> 'zero_stock_release') <> 'object'
         OR (item -> 'zero_stock_release' ->> 'supervisor_id') !~ uuid_any
         OR (item -> 'zero_stock_release' ->> 'minutes_offline') !~ '^[0-9]{1,7}$'
         OR (item -> 'zero_stock_release' ->> 'stock') !~ '^-?\d{1,9}(\.\d{1,3})?$'
       ) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Venda sem estoque do item da linha %s.', item ->> 'line');
    END IF;
    IF item -> 'zero_stock_release' ->> 'supervisor_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.user_account u
       WHERE u.id = (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid AND u.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Quem autorizou a venda sem estoque está fora do grupo.';
    END IF;
    -- Item de orçamento juntado no caixa: o vendedor e o orçamento de origem.
    IF (item ->> 'seller_id') !~ uuid_any OR (item ->> 'quote_id') !~ uuid_any THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Vendedor ou orçamento do item da linha %s.', item ->> 'line');
    END IF;
    IF (item ->> 'seller_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.user_account u WHERE u.id = (item ->> 'seller_id')::uuid AND u.economic_group_id = p_group_id
       ))
       OR (item ->> 'quote_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.quote q WHERE q.id = (item ->> 'quote_id')::uuid AND q.economic_group_id = p_group_id
       )) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Vendedor ou orçamento do item fora do grupo.';
    END IF;
    -- Controlado: objeto com o identificador, a situação e quem liberou; o resto a tabela confere.
    IF item ? 'controlled' AND item -> 'controlled' <> 'null'::jsonb AND (
         pg_catalog.jsonb_typeof(item -> 'controlled') <> 'object'
         OR (item -> 'controlled' ->> 'id') !~ uuid_v7
         OR (item -> 'controlled' ->> 'pharmacist_id') !~ uuid_any
         OR item -> 'controlled' ->> 'status' IS NULL
         OR (item -> 'controlled' ->> 'status') NOT IN ('complete', 'pending')
       ) THEN
      RAISE EXCEPTION 'Os dados do controlado vendido estão incompletos ou inválidos.'
        USING ERRCODE = 'FA990', DETAIL = pg_catalog.format('Controlado do item da linha %s.', item ->> 'line');
    END IF;
    IF item -> 'controlled' ->> 'pharmacist_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.user_account u
       WHERE u.id = (item -> 'controlled' ->> 'pharmacist_id')::uuid AND u.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Farmacêutico fora do grupo.';
    END IF;
    IF item ? 'release' AND item -> 'release' <> 'null'::jsonb AND (
         pg_catalog.jsonb_typeof(item -> 'release') <> 'object'
         OR (item -> 'release' ->> 'supervisor_id') !~ uuid_any
         OR pg_catalog.length(pg_catalog.btrim(COALESCE(item -> 'release' ->> 'reason', ''))) NOT BETWEEN 1 AND 500
       ) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Liberação do item da linha %s.', item ->> 'line');
    END IF;
    sum_gross := sum_gross + line_gross;
    sum_discount := sum_discount + (item ->> 'discount')::numeric;
    sum_items := sum_items + (item ->> 'total')::numeric;
  END LOOP;

  IF NOT app.dva_payload_valid(p_payload) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Desconto DVA fora do formato.';
  END IF;

  -- Pagamentos.
  FOR payment IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') LOOP
    IF pg_catalog.jsonb_typeof(payment) IS DISTINCT FROM 'object'
       OR (payment ->> 'id') !~ uuid_v7
       OR payment ->> 'method' IS NULL
       OR (payment ->> 'method') NOT IN ('cash', 'credit_card', 'debit_card', 'pix', 'agreement', 'return_credit', 'store_credit', 'cashback')
       OR (payment ->> 'amount') !~ money OR (payment ->> 'amount')::numeric <= 0
       OR (payment ->> 'change') !~ money
       OR COALESCE((payment ->> 'change')::numeric, 0) >= (payment ->> 'amount')::numeric
       OR (COALESCE((payment ->> 'change')::numeric, 0) > 0 AND payment ->> 'method' <> 'cash')
       OR pg_catalog.length(payment ->> 'card_brand') > 30 OR pg_catalog.length(payment ->> 'authorization_code') > 30
       OR (payment ->> 'agreement_id') !~ uuid_any OR pg_catalog.length(payment ->> 'agreement_registration') > 40
       OR ((payment ->> 'method') = 'agreement') <> (payment ->> 'agreement_id' IS NOT NULL)
       OR (payment ->> 'return_id') !~ uuid_any
       OR ((payment ->> 'method') = 'return_credit') <> (payment ->> 'return_id' IS NOT NULL)
       OR (payment ->> 'dependent_id') !~ uuid_any
       OR ((payment ->> 'method') = 'store_credit') <> (payment -> 'installments' IS NOT NULL)
       OR (payment ->> 'dependent_id' IS NOT NULL AND (payment ->> 'method') <> 'store_credit')
       OR (payment ->> 'reservation_id') !~ uuid_any
       OR (payment ->> 'payment_form_id') !~ uuid_any
       OR ((payment ->> 'method') = 'cashback') <> (payment ->> 'reservation_id' IS NOT NULL)
       OR (payment ->> 'method' = 'cashback' AND buyer_id IS NULL)
       OR (payment -> 'release' IS NOT NULL AND payment -> 'release' <> 'null'::jsonb AND (
             (payment ->> 'method') <> 'store_credit' OR pg_catalog.jsonb_typeof(payment -> 'release') <> 'object'
             OR (payment -> 'release' ->> 'supervisor_id') !~ uuid_any
             OR pg_catalog.length(payment -> 'release' ->> 'reason') > 500)) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = 'Pagamento fora do formato.';
    END IF;
    -- Crediário: parcelas no formato e cliente com conta.
    IF payment ->> 'method' = 'store_credit' THEN
      IF NOT app.credit_installments_valid(payment, sale_at) THEN
        RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
          USING ERRCODE = 'FA962', DETAIL = 'Parcelas do crediário fora do formato.';
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM public.credit_account a
         WHERE a.customer_id = buyer_id AND a.economic_group_id = p_group_id AND a.deleted_at IS NULL
      ) THEN
        RAISE EXCEPTION 'Este cliente não tem crediário.'
          USING ERRCODE = 'FA834', DETAIL = 'Venda no crediário sem conta do cliente.';
      END IF;
      IF payment ->> 'dependent_id' IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.customer_dependent d
         WHERE d.id = (payment ->> 'dependent_id')::uuid AND d.economic_group_id = p_group_id
      ) THEN
        RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
          USING ERRCODE = 'FA004', DETAIL = 'Dependente do crediário fora do grupo.';
      END IF;
    END IF;
    IF payment ->> 'agreement_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.agreement a WHERE a.id = (payment ->> 'agreement_id')::uuid AND a.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Convênio fora do grupo.';
    END IF;
    IF payment ->> 'return_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.sale_return r WHERE r.id = (payment ->> 'return_id')::uuid AND r.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Devolução do crédito fora do grupo.';
    END IF;
    sum_paid := sum_paid + (payment ->> 'amount')::numeric;
    sum_change := sum_change + COALESCE((payment ->> 'change')::numeric, 0);
  END LOOP;

  IF (p_payload ->> 'subtotal')::numeric <> sum_gross OR (p_payload ->> 'discount_total')::numeric <> sum_discount
     OR (p_payload ->> 'total')::numeric <> sum_items OR sum_paid - sum_change <> sum_items THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = pg_catalog.format(
        'Totais: bruto %s/%s, desconto %s/%s, total %s/%s, pago %s menos troco %s.',
        p_payload ->> 'subtotal', sum_gross, p_payload ->> 'discount_total', sum_discount,
        p_payload ->> 'total', sum_items, sum_paid, sum_change);
  END IF;

  -- Conferida: grava.
  SELECT t.number INTO terminal_number FROM public.terminal t WHERE t.id = p_terminal.id;
  INSERT INTO public.sale (
    id, economic_group_id, branch_id, terminal_id, cash_session_id, number, code, sold_by, customer_id, sold_at,
    fiscal_model, subtotal, discount_total, total, seller_id, quote_id, coupon
  ) VALUES (
    sale_id, p_group_id, p_terminal.branch_id, p_terminal.id, (p_payload ->> 'cash_session_id')::uuid,
    (p_payload ->> 'number')::bigint,
    terminal_number || '-' || pg_catalog.lpad(p_payload ->> 'number', 6, '0'),
    operator_id, buyer_id, sale_at, p_payload ->> 'fiscal_model', sum_gross, sum_discount, sum_items, seller, from_quote,
    NULLIF(pg_catalog.upper(pg_catalog.btrim(p_payload ->> 'coupon')), '')
  );
  -- Orçamento aberto e válido na hora da venda, da mesma loja: vira venda. Senão, a venda vale e
  -- fica o alerta (outro caixa já fechou, venceu ou a plaquinha foi para outro orçamento).
  -- Orçamentos juntados no caixa: todos (o da venda e os dos itens) viram esta venda.
  FOR merged IN
    SELECT DISTINCT x.quote_id FROM (
      SELECT from_quote AS quote_id
      UNION ALL
      SELECT (value ->> 'quote_id')::uuid FROM pg_catalog.jsonb_array_elements(p_payload -> 'items')
    ) x WHERE x.quote_id IS NOT NULL
  LOOP
    SELECT q.* INTO quote_row FROM public.quote q WHERE q.id = merged FOR UPDATE;
    IF quote_row.status = 'open' AND quote_row.expires_at > sale_at AND quote_row.branch_id = p_terminal.branch_id THEN
      UPDATE public.quote SET status = 'converted', converted_sale_id = sale_id WHERE id = merged;
    ELSE
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, 'quote_status', pg_catalog.jsonb_build_object(
        'quote_code', quote_row.code,
        'status', CASE WHEN quote_row.branch_id <> p_terminal.branch_id THEN 'other_branch'
                       WHEN quote_row.status = 'open' THEN 'expired' ELSE quote_row.status END
      ));
    END IF;
  END LOOP;
  -- Vendedor precisa poder orçar ou vender na filial; sem isso, a venda vale e vira alerta.
  IF seller IS NOT NULL
     AND NOT app.user_has_permission(seller, 'sales.quote', p_terminal.branch_id)
     AND NOT app.user_has_permission(seller, 'sales.sell', p_terminal.branch_id) THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, sale_id, 'seller_permission', pg_catalog.jsonb_build_object('seller_id', seller));
  END IF;

  IF NOT app.user_has_permission(operator_id, 'sales.sell', p_terminal.branch_id) THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, sale_id, 'operator_permission', pg_catalog.jsonb_build_object('operator_id', operator_id));
  END IF;
  operator_limit := app.user_limit(operator_id, p_terminal.branch_id, 'sale_discount');

  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') ORDER BY (value ->> 'line')::integer LOOP
    item_id := (item ->> 'id')::uuid;
    SELECT p.* INTO product_row FROM public.product p WHERE p.id = (item ->> 'product_id')::uuid;
    central := app.effective_price_at(product_row.id, p_terminal.branch_id, sale_at);
    INSERT INTO public.sale_item (
      id, economic_group_id, sale_id, line, product_id, barcode_id, quantity, unit_price, central_price, discount, total, batch_id,
      auto_discount, seller_id, quote_id, pbm_authorization_id, pbm_discount, coupon_discount, dva_discount
    ) VALUES (
      item_id, p_group_id, sale_id, (item ->> 'line')::smallint, product_row.id, (item ->> 'barcode_id')::uuid,
      (item ->> 'quantity')::numeric, (item ->> 'unit_price')::numeric, central, (item ->> 'discount')::numeric,
      (item ->> 'total')::numeric, (item ->> 'batch_id')::uuid, COALESCE((item ->> 'auto_discount')::numeric, 0),
      COALESCE((item ->> 'seller_id')::uuid, seller), (item ->> 'quote_id')::uuid,
      (SELECT a.id FROM public.pbm_authorization a
        WHERE a.id = (item -> 'pbm' ->> 'authorization_id')::uuid AND a.economic_group_id = p_group_id),
      COALESCE((item -> 'pbm' ->> 'discount')::numeric, 0), COALESCE((item ->> 'coupon_discount')::numeric, 0),
      COALESCE((item ->> 'dva_discount')::numeric, 0)
    );
    -- PBM que não confere com a autorização confirmada no programa: a venda vale e fica o alerta.
    IF item -> 'pbm' ->> 'authorization_id' IS NOT NULL THEN
      pbm_problem := app.pbm_sale_item_problem(p_terminal, p_group_id, sale_id, item);
      IF pbm_problem IS NOT NULL THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'pbm', pg_catalog.jsonb_build_object(
          'problem', pbm_problem, 'authorization_id', item -> 'pbm' ->> 'authorization_id', 'discount', (item -> 'pbm' ->> 'discount')::numeric));
      END IF;
    END IF;
    INSERT INTO public.sale_item_discount (economic_group_id, sale_item_id, discount_rule_id, amount)
    SELECT p_group_id, item_id, (r.value ->> 'rule_id')::uuid, (r.value ->> 'amount')::numeric
      FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(item -> 'discount_rules', 'null'::jsonb), '[]'::jsonb)) r;
    sale_lines := sale_lines || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'line', (item ->> 'line')::integer, 'product_id', product_row.id,
      'quantity', (item ->> 'quantity')::numeric, 'unit_price', (item ->> 'unit_price')::numeric));

    IF central IS DISTINCT FROM (item ->> 'unit_price')::numeric AND product_row.id IS DISTINCT FROM fee_product THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'price_divergence',
              pg_catalog.jsonb_build_object('pdv_price', (item ->> 'unit_price')::numeric, 'central_price', central));
    END IF;

    SELECT s.status INTO status_now FROM public.product_branch_status s
     WHERE s.product_id = product_row.id AND s.branch_id = p_terminal.branch_id AND s.deleted_at IS NULL;
    IF product_row.deleted_at IS NOT NULL OR status_now IS DISTINCT FROM 'active' AND status_now IS DISTINCT FROM 'on_order' THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'product_status',
              pg_catalog.jsonb_build_object('status', COALESCE(status_now, 'unknown'), 'deleted', product_row.deleted_at IS NOT NULL));
    END IF;

    -- Desconto manual (o que passa dos automáticos): regra do produto e limite do operador, com a
    -- liberação feita no PDV.
    -- O desconto do PBM é do programa e o do cupom é da campanha e o DVA é da verba da loja: não contam como desconto manual.
    manual := (item ->> 'discount')::numeric - COALESCE((item ->> 'auto_discount')::numeric, 0)
              - COALESCE((item -> 'pbm' ->> 'discount')::numeric, 0) - COALESCE((item ->> 'coupon_discount')::numeric, 0)
              - COALESCE((item ->> 'dva_discount')::numeric, 0);
    IF manual > 0 THEN
      line_gross := round((item ->> 'quantity')::numeric * (item ->> 'unit_price')::numeric, 2);
      percent := round(manual * 100 / line_gross, 4);
      SELECT r.value INTO rule_max FROM app.resolve_product_rule('max_discount', product_row.id, p_terminal.branch_id, sale_at) r;
      releaser := NULLIF(item -> 'release' ->> 'supervisor_id', '')::uuid;
      -- Acima da regra do produto: vale se o operador ou o supervisor que liberou pode passar dela.
      IF rule_max IS NOT NULL AND percent > rule_max
         AND NOT app.user_has_permission(operator_id, 'sales.discount_override', p_terminal.branch_id)
         AND NOT (releaser IS NOT NULL AND releaser <> operator_id
                  AND app.user_has_permission(releaser, 'sales.discount_override', p_terminal.branch_id)) THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'discount_above_rule',
                pg_catalog.jsonb_build_object('percent', percent, 'rule_max', rule_max));
      END IF;
      IF operator_limit IS NOT NULL AND percent > operator_limit THEN
        releaser := NULLIF(item -> 'release' ->> 'supervisor_id', '')::uuid;
        releaser_limit := CASE WHEN releaser IS NOT NULL THEN app.user_limit(releaser, p_terminal.branch_id, 'sale_discount') END;
        IF releaser IS NULL OR releaser = operator_id
           OR NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = releaser AND u.economic_group_id = p_group_id)
           OR (releaser_limit IS NOT NULL AND percent > releaser_limit) THEN
          INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
          VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'discount_above_limit',
                  pg_catalog.jsonb_build_object('percent', percent, 'operator_limit', operator_limit,
                                                'supervisor_id', releaser, 'supervisor_limit', releaser_limit));
        ELSE
          INSERT INTO public.supervisor_release (
            economic_group_id, branch_id, action, limit_type_id, requested_by, released_by, value, requester_limit,
            releaser_limit, reason, reference_id
          )
          SELECT p_group_id, p_terminal.branch_id, 'sales.discount', t.id, operator_id, releaser, percent, operator_limit,
                 releaser_limit, pg_catalog.btrim(item -> 'release' ->> 'reason'), item_id
            FROM public.limit_type t WHERE t.code = 'sale_discount' AND t.deleted_at IS NULL;
        END IF;
      END IF;
    END IF;

    -- Controlado: registro da dispensação (receita, comprador, lote, farmacêutico) ou alerta.
    IF item -> 'controlled' IS NOT NULL AND item -> 'controlled' <> 'null'::jsonb THEN
      PERFORM app.record_controlled_dispensing(p_terminal, p_group_id, sale_id, item_id, product_row, item, sale_at);
    ELSIF (SELECT cp.controlled_class FROM public.catalog_product cp WHERE cp.id = product_row.catalog_product_id) IS NOT NULL THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'controlled_missing', '{}'::jsonb);
    END IF;

    -- Venda com estoque negativo liberada (quem vendeu com a permissão ou o supervisor; com ou sem
    -- internet): fica o registro completo, com o saldo da hora.
    IF item -> 'zero_stock_release' ->> 'supervisor_id' IS NOT NULL THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'offline_zero_stock', pg_catalog.jsonb_build_object(
        'supervisor_id', (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid,
        'supervisor_allowed', app.user_has_permission(
          (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid, 'sales.zero_stock_release', p_terminal.branch_id),
        'minutes_offline', (item -> 'zero_stock_release' ->> 'minutes_offline')::integer,
        'stock', (item -> 'zero_stock_release' ->> 'stock')::numeric
      ));
    END IF;

    -- Taxa de entrega é serviço: não mexe no estoque.
    IF product_row.id IS DISTINCT FROM fee_product THEN
      -- Estoque: o lote do PDV, ou o vencimento mais próximo.
      IF item ->> 'batch_id' IS NOT NULL THEN
        INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, occurred_at, sale_item_id)
        VALUES (p_group_id, p_terminal.branch_id, product_row.id, (item ->> 'batch_id')::uuid, 'sale',
                -(item ->> 'quantity')::numeric, sale_at, item_id);
      ELSIF app.batch_required(product_row.id, p_terminal.branch_id) THEN
        FOR allocation IN SELECT * FROM app.allocate_sale_batches(p_terminal.branch_id, product_row.id, (item ->> 'quantity')::numeric) LOOP
          INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, occurred_at, sale_item_id)
          VALUES (p_group_id, p_terminal.branch_id, product_row.id, allocation.batch_id, 'sale', -allocation.quantity, sale_at, item_id);
        END LOOP;
      ELSE
        INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, occurred_at, sale_item_id)
        VALUES (p_group_id, p_terminal.branch_id, product_row.id, 'sale', -(item ->> 'quantity')::numeric, sale_at, item_id);
      END IF;
      balance := app.branch_stock_quantity(product_row.id, p_terminal.branch_id);
      IF balance < 0 OR EXISTS (
        SELECT 1 FROM public.stock_balance sb
          JOIN public.stock_movement m ON m.sale_item_id = item_id AND m.batch_id IS NOT DISTINCT FROM sb.batch_id
         WHERE sb.branch_id = p_terminal.branch_id AND sb.product_id = product_row.id AND sb.deleted_at IS NULL AND sb.quantity < 0
      ) THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'negative_stock', pg_catalog.jsonb_build_object('balance', balance));
      END IF;
    END IF;
  END LOOP;

  -- Descontos automáticos: a central refaz a conta com as regras da hora da venda. Deu mais que o
  -- esperado: a venda vale e fica o alerta.
  expected := app.auto_discounts(p_terminal.branch_id, sale_lines, pg_catalog.jsonb_build_object(
    'at', sale_at,
    'payment_methods', (SELECT pg_catalog.jsonb_agg(p.value ->> 'method') FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') p),
    'customer_id', buyer_id,
    'agreement_ids', COALESCE((
      SELECT pg_catalog.jsonb_agg(DISTINCT p.value ->> 'agreement_id')
        FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') p WHERE p.value ->> 'agreement_id' IS NOT NULL
    ), '[]'::jsonb),
    'coupon', p_payload ->> 'coupon'
  ));
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') LOOP
    auto := COALESCE((item ->> 'auto_discount')::numeric, 0);
    CONTINUE WHEN auto = 0;
    SELECT (e.value ->> 'total_cents')::numeric INTO expected_cents
      FROM pg_catalog.jsonb_array_elements(expected) e WHERE (e.value ->> 'line')::integer = (item ->> 'line')::integer;
    IF auto * 100 > COALESCE(expected_cents, 0) THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, (item ->> 'id')::uuid, 'auto_discount', pg_catalog.jsonb_build_object(
        'pdv_discount', auto, 'expected_discount', COALESCE(expected_cents, 0) / 100, 'rules', item -> 'discount_rules'));
    END IF;
  END LOOP;

  FOR payment IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') LOOP
    INSERT INTO public.sale_payment (
      id, economic_group_id, sale_id, method, amount, change_amount, card_brand, authorization_code, agreement_id,
      agreement_registration, return_id, payment_form_id
    ) VALUES (
      (payment ->> 'id')::uuid, p_group_id, sale_id, payment ->> 'method', (payment ->> 'amount')::numeric,
      COALESCE((payment ->> 'change')::numeric, 0), NULLIF(pg_catalog.btrim(payment ->> 'card_brand'), ''),
      NULLIF(pg_catalog.btrim(payment ->> 'authorization_code'), ''), (payment ->> 'agreement_id')::uuid,
      NULLIF(pg_catalog.btrim(payment ->> 'agreement_registration'), ''), (payment ->> 'return_id')::uuid,
      -- Forma cadastrada: só vale a do grupo e do mesmo tipo. Outra (caixa desatualizado) fica nula;
      -- a venda já aconteceu e não é recusada por isso.
      (SELECT f.id FROM public.payment_form f
        WHERE f.id = (payment ->> 'payment_form_id')::uuid AND f.economic_group_id = p_group_id
          AND f.kind = payment ->> 'method' AND f.deleted_at IS NULL)
    );
    -- Crédito de devolução: da loja, de crédito e com saldo. Senão, a venda vale (já aconteceu) e fica o alerta.
    IF payment ->> 'return_id' IS NOT NULL THEN
      SELECT r.* INTO credit FROM public.sale_return r WHERE r.id = (payment ->> 'return_id')::uuid FOR UPDATE;
      SELECT COALESCE(pg_catalog.sum(sp.amount), 0) INTO credit_used
        FROM public.sale_payment sp WHERE sp.return_id = credit.id AND sp.deleted_at IS NULL;
      credit_problem := CASE
        WHEN credit.branch_id <> p_terminal.branch_id THEN 'other_branch'
        WHEN credit.destination <> 'credit' THEN 'not_credit'
        WHEN credit_used > credit.refund_amount THEN 'balance'
      END;
      IF credit_problem IS NOT NULL THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, 'return_credit', pg_catalog.jsonb_build_object(
          'return_code', credit.code, 'problem', credit_problem, 'amount', (payment ->> 'amount')::numeric,
          'balance', credit.refund_amount - (credit_used - (payment ->> 'amount')::numeric)
        ));
      END IF;
    END IF;
    IF payment ->> 'method' = 'store_credit' THEN
      PERFORM app.credit_record_sale(p_group_id, p_terminal.branch_id, sale_id, buyer_id, sale_at, payment);
    END IF;
    -- Convênio sem o cliente vinculado a ele (ou sem cliente): a venda vale, a retaguarda confere.
    IF payment ->> 'agreement_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.customer_agreement ca
       WHERE ca.customer_id = buyer_id AND ca.agreement_id = (payment ->> 'agreement_id')::uuid AND ca.deleted_at IS NULL
    ) THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, 'agreement_link',
              pg_catalog.jsonb_build_object('agreement_id', payment ->> 'agreement_id'));
    ELSIF payment ->> 'agreement_id' IS NOT NULL AND app.agreement_used(buyer_id, (payment ->> 'agreement_id')::uuid) > (
      SELECT ca.credit_limit FROM public.customer_agreement ca
       WHERE ca.customer_id = buyer_id AND ca.agreement_id = (payment ->> 'agreement_id')::uuid AND ca.deleted_at IS NULL
       ORDER BY ca.created_at DESC LIMIT 1
    ) THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, 'agreement_limit', pg_catalog.jsonb_build_object(
        'agreement_id', payment ->> 'agreement_id', 'amount', (payment ->> 'amount')::numeric,
        'used', app.agreement_used(buyer_id, (payment ->> 'agreement_id')::uuid)));
    END IF;
  END LOOP;
  PERFORM app.cashback_record_sale(p_group_id, p_terminal.branch_id, sale_id, buyer_id, sale_at, p_payload);
  PERFORM app.coupon_record_sale(p_terminal, p_group_id, sale_id, sale_at, p_payload);
  PERFORM app.dva_record_sale(p_terminal, p_group_id, sale_id, sale_at, p_payload);
  PERFORM app.margin_record_sale(p_group_id, p_terminal.branch_id, sale_id, operator_id, p_payload);
END;
$$;

CREATE OR REPLACE FUNCTION app.coupon_record_sale(p_terminal public.terminal, p_group_id uuid, p_sale_id uuid, p_sold_at timestamptz, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_use public.coupon_use;
  v_campaign public.coupon_campaign;
  v_amount numeric;
  v_base numeric;
  v_expected numeric;
  v_problem text;
BEGIN
  SELECT COALESCE(pg_catalog.sum(si.coupon_discount), 0) INTO v_amount
    FROM public.sale_item si WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL;
  IF v_amount = 0 THEN
    RETURN;
  END IF;
  SELECT u.* INTO v_use FROM public.coupon_use u
   WHERE u.id = (p_payload -> 'coupon_use' ->> 'reservation_id')::uuid AND u.economic_group_id = p_group_id
     AND u.terminal_id = p_terminal.id AND u.deleted_at IS NULL
   FOR UPDATE;
  IF v_use.id IS NULL OR v_use.status = 'confirmed' THEN
    v_problem := 'reservation';
  ELSIF v_use.issue_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.coupon_use o WHERE o.issue_id = v_use.issue_id AND o.id <> v_use.id AND o.status = 'confirmed' AND o.deleted_at IS NULL) THEN
    v_problem := 'used';
  ELSE
    -- Reserva vencida que outro caixa pegou depois: esta venda aconteceu, a outra ainda não.
    UPDATE public.coupon_use o SET status = 'released'
     WHERE o.issue_id = v_use.issue_id AND o.id <> v_use.id AND o.status = 'reserved' AND o.deleted_at IS NULL;
    UPDATE public.coupon_use SET status = 'confirmed', sale_id = p_sale_id, used_at = p_sold_at, amount = v_amount WHERE id = v_use.id;
    SELECT c.* INTO v_campaign FROM public.coupon_campaign c WHERE c.id = v_use.campaign_id;
    -- Valor esperado sobre os itens participantes, já com os outros descontos (o item do PBM fica fora).
    SELECT COALESCE(pg_catalog.sum(si.total + si.coupon_discount + si.dva_discount), 0) INTO v_base
      FROM public.sale_item si
     WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL AND si.pbm_discount = 0
       AND app.coupon_product_allowed(v_campaign.id, si.product_id);
    v_expected := CASE WHEN v_base < v_campaign.min_total THEN 0
                       WHEN v_campaign.discount_kind = 'amount' THEN LEAST(v_campaign.discount_value, v_base)
                       ELSE pg_catalog.round(v_base * v_campaign.discount_value / 100, 2) END;
    IF v_amount > v_expected THEN
      v_problem := 'amount';
    END IF;
  END IF;
  IF v_problem IS NOT NULL THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, p_sale_id, 'coupon', pg_catalog.jsonb_build_object(
      'problem', v_problem, 'amount', v_amount, 'expected', v_expected));
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION app.cancel_sale_effects(p_sale public.sale, p_user uuid, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_movement public.stock_movement;
  v_lot record;
  v_entry uuid;
  v_payment uuid;
  v_account uuid;
  v_open numeric;
  v_cash numeric;
  v_session public.cash_session;
  v_open_session public.cash_session;
  v_cash_note text := 'none';
BEGIN
  -- Estoque: estorno de cada saída da venda (exatamente o que saiu, no mesmo lote).
  FOR v_movement IN
    SELECT m.* FROM public.stock_movement m JOIN public.sale_item i ON i.id = m.sale_item_id
     WHERE i.sale_id = p_sale.id AND m.reversal_of IS NULL AND m.deleted_at IS NULL
       AND NOT EXISTS (SELECT 1 FROM public.stock_movement r WHERE r.reversal_of = m.id AND r.deleted_at IS NULL)
  LOOP
    INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, reason, reversal_of, canceled_sale_id)
    VALUES (v_movement.economic_group_id, v_movement.branch_id, v_movement.product_id, v_movement.batch_id, 'sale', -v_movement.quantity,
            'Venda cancelada', v_movement.id, p_sale.id);
  END LOOP;

  -- SNGPC: as saídas da venda ainda pendentes deixam de valer; a dispensação some.
  UPDATE public.sngpc_movement sm SET status = 'disregarded', status_reason = 'Venda cancelada (NFC-e cancelada).'
    FROM public.stock_movement m JOIN public.sale_item i ON i.id = m.sale_item_id
   WHERE sm.stock_movement_id = m.id AND i.sale_id = p_sale.id AND sm.status = 'pending' AND sm.deleted_at IS NULL;
  UPDATE public.controlled_dispensing d SET deleted_at = pg_catalog.now()
   WHERE d.sale_id = p_sale.id AND d.deleted_at IS NULL;

  -- Cashback ganho: estorna o que sobra do lote. Cashback usado: a utilização é liberada.
  FOR v_lot IN
    SELECT l.lot_id, l.remaining FROM public.cashback_entry e
      JOIN app.cashback_lots(e.customer_id, pg_catalog.now()) l ON l.lot_id = e.id
     WHERE e.sale_id = p_sale.id AND e.kind = 'earn' AND e.deleted_at IS NULL AND l.remaining > 0
  LOOP
    INSERT INTO public.cashback_entry (economic_group_id, customer_id, branch_id, kind, amount, sale_id, detail)
    VALUES (p_sale.economic_group_id, p_sale.customer_id, p_sale.branch_id, 'reverse', v_lot.remaining, p_sale.id,
            pg_catalog.jsonb_build_object('reason', 'canceled_sale'))
    RETURNING id INTO v_entry;
    INSERT INTO public.cashback_allocation (economic_group_id, entry_id, lot_id, amount)
    VALUES (p_sale.economic_group_id, v_entry, v_lot.lot_id, v_lot.remaining);
  END LOOP;
  UPDATE public.cashback_entry e SET status = 'released'
   WHERE e.sale_id = p_sale.id AND e.kind = 'use' AND e.status = 'confirmed' AND e.deleted_at IS NULL;

  -- Cupom usado nesta venda volta a valer; o ganho com ela e ainda não usado deixa de valer.
  UPDATE public.coupon_use u SET status = 'released'
   WHERE u.sale_id = p_sale.id AND u.status = 'confirmed' AND u.deleted_at IS NULL;
  UPDATE public.coupon_issue i SET canceled_at = pg_catalog.now()
   WHERE i.origin_sale_id = p_sale.id AND i.economic_group_id = p_sale.economic_group_id AND i.canceled_at IS NULL AND i.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.coupon_use u WHERE u.issue_id = i.id AND u.status = 'confirmed' AND u.deleted_at IS NULL);

  -- DVA: a verba volta para a loja, no mês da venda.
  UPDATE public.dva_use d SET status = 'released'
   WHERE d.sale_id = p_sale.id AND d.status = 'confirmed' AND d.deleted_at IS NULL;

  -- Crediário: as parcelas da venda são quitadas por um recebimento "cancel" (não passa pelo caixa).
  SELECT ci.account_id, pg_catalog.sum(ci.amount) INTO v_account, v_open FROM public.credit_installment ci
   WHERE ci.sale_id = p_sale.id AND ci.deleted_at IS NULL GROUP BY ci.account_id;
  IF v_open > 0 THEN
    INSERT INTO public.credit_payment (
      economic_group_id, account_id, branch_id, terminal_id, cash_session_id, received_by, received_at, method, amount, canceled_sale_id
    ) VALUES (
      p_sale.economic_group_id, v_account, p_sale.branch_id, p_sale.terminal_id, p_sale.cash_session_id,
      COALESCE(p_user, p_sale.sold_by), pg_catalog.now(), 'cancel', v_open, p_sale.id
    ) RETURNING id INTO v_payment;
    INSERT INTO public.credit_allocation (economic_group_id, payment_id, installment_id, received_on, fee, interest, principal)
    SELECT p_sale.economic_group_id, v_payment, ci.id, app.local_today(), 0, 0, ci.amount
      FROM public.credit_installment ci WHERE ci.sale_id = p_sale.id AND ci.deleted_at IS NULL;
    PERFORM app.mark_sync_change('customer', p_sale.customer_id, p_sale.economic_group_id, NULL);
  END IF;

  -- Dinheiro: com o turno da venda aberto, tirar a venda do esperado basta (entrou e saiu da
  -- mesma gaveta). Com o turno fechado, a devolução sai do turno aberto do terminal.
  SELECT COALESCE(pg_catalog.sum(p.amount - p.change_amount), 0) INTO v_cash FROM public.sale_payment p
   WHERE p.sale_id = p_sale.id AND p.method = 'cash' AND p.deleted_at IS NULL;
  SELECT * INTO v_session FROM public.cash_session cs WHERE cs.id = p_sale.cash_session_id;
  IF v_cash > 0 THEN
    IF v_session.status = 'open' THEN
      v_cash_note := 'same_session';
    ELSE
      SELECT * INTO v_open_session FROM public.cash_session cs
       WHERE cs.terminal_id = p_sale.terminal_id AND cs.status = 'open' AND cs.deleted_at IS NULL
       ORDER BY cs.opened_at DESC LIMIT 1;
      IF v_open_session.id IS NOT NULL THEN
        INSERT INTO public.cash_movement (economic_group_id, branch_id, cash_session_id, kind, amount, reason, operator_id, moved_at, canceled_sale_id)
        VALUES (p_sale.economic_group_id, p_sale.branch_id, v_open_session.id, 'withdrawal', v_cash,
                'Devolução ao cliente: venda ' || p_sale.code || ' cancelada', COALESCE(p_user, p_sale.sold_by), pg_catalog.now(), p_sale.id);
        v_cash_note := 'open_session';
      ELSE
        v_cash_note := 'no_session';
      END IF;
    END IF;
  END IF;

  -- Pagamentos fora do esperado do caixa, do limite do convênio e do saldo do crédito de devolução.
  UPDATE public.sale_payment p SET deleted_at = pg_catalog.now() WHERE p.sale_id = p_sale.id AND p.deleted_at IS NULL;
  -- O orçamento convertido nesta venda volta a ficar aberto.
  UPDATE public.quote q SET status = 'open', converted_sale_id = NULL WHERE q.converted_sale_id = p_sale.id;
  UPDATE public.sale s
     SET canceled_at = pg_catalog.now(), canceled_by = p_user, cancel_reason = pg_catalog.btrim(p_reason), deleted_at = pg_catalog.now()
   WHERE s.id = p_sale.id;
  RETURN pg_catalog.jsonb_build_object('cash', v_cash, 'cash_refund', v_cash_note);
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_product_sales(p_user_id uuid, p_product_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_rows jsonb;
BEGIN
  IF NOT app.user_has_permission(p_user_id, 'sales.sell', v_terminal.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Últimas vendas do produto sem sales.sell.';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'sale_code', r.code,
           'sold_at', r.sold_at,
           'seller_name', r.seller_name,
           'quantity', r.quantity,
           'unit_price', r.unit_price,
           'discount', r.manual,
           'discount_percent', CASE WHEN r.gross > 0 THEN pg_catalog.round(r.manual * 100 / r.gross, 2) ELSE 0 END,
           'total', r.total
         ) ORDER BY r.sold_at DESC, r.item_id DESC), '[]'::jsonb)
    INTO v_rows
    FROM (
      SELECT s.code, s.sold_at, si.id AS item_id, si.quantity, si.unit_price, si.total,
             pg_catalog.round(si.quantity * si.unit_price, 2) AS gross,
             GREATEST(si.discount - si.auto_discount - si.pbm_discount - si.coupon_discount - si.dva_discount, 0) AS manual,
             (SELECT u.name FROM public.user_account u WHERE u.id = COALESCE(si.seller_id, s.seller_id, s.sold_by)) AS seller_name
        FROM public.sale_item si
        JOIN public.sale s ON s.id = si.sale_id
       WHERE si.product_id = p_product_id AND si.deleted_at IS NULL
         AND s.branch_id = v_terminal.branch_id AND s.deleted_at IS NULL
         AND s.fiscal_status IS DISTINCT FROM 'canceled'
         AND si.pbm_authorization_id IS NULL
       ORDER BY s.sold_at DESC, si.id DESC
       LIMIT 10
    ) r;
  RETURN v_rows;
END;
$$;

CREATE OR REPLACE FUNCTION app.sale_detail(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', s.id, 'code', s.code, 'branch_name', b.name, 'terminal_name', t.name, 'sold_at', s.sold_at,
    'quote_id', s.quote_id, 'quote_code', (SELECT q.code FROM public.quote q WHERE q.id = s.quote_id),
    'operator_name', u.name, 'seller_name', (SELECT us.name FROM public.user_account us WHERE us.id = s.seller_id),
    'customer_name', c.name, 'customer_code', c.code, 'fiscal_model', s.fiscal_model,
    'fiscal_status', s.fiscal_status, 'subtotal', s.subtotal, 'discount_total', s.discount_total, 'total', s.total,
    'received_at', s.created_at, 'coupon', s.coupon,
    'situation', app.sale_situation(s), 'canceled_at', s.canceled_at, 'cancel_reason', s.cancel_reason,
    'items', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', i.id, 'line', i.line, 'product_id', i.product_id, 'product_code', p.code, 'product_name', p.display_name,
        'quantity', i.quantity, 'unit_price', i.unit_price, 'central_price', i.central_price, 'discount', i.discount,
        'auto_discount', i.auto_discount, 'coupon_discount', i.coupon_discount, 'dva_discount', i.dva_discount, 'total', i.total,
        'seller_name', (SELECT us.name FROM public.user_account us WHERE us.id = i.seller_id),
        'quote_code', (SELECT q.code FROM public.quote q WHERE q.id = i.quote_id),
        'discount_rules', COALESCE((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('rule_id', d.discount_rule_id, 'name', r.name, 'amount', d.amount) ORDER BY r.name)
            FROM public.sale_item_discount d JOIN public.discount_rule r ON r.id = d.discount_rule_id
           WHERE d.sale_item_id = i.id AND d.deleted_at IS NULL
        ), '[]'::jsonb),
        'batches', COALESCE((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('number', pb.batch_number, 'quantity', -m.quantity) ORDER BY pb.batch_number)
            FROM public.stock_movement m JOIN public.product_batch pb ON pb.id = m.batch_id
           WHERE m.sale_item_id = i.id AND m.deleted_at IS NULL
        ), '[]'::jsonb)
      ) ORDER BY i.line)
        FROM public.sale_item i JOIN public.product p ON p.id = i.product_id
       WHERE i.sale_id = s.id AND i.deleted_at IS NULL
    ),
    'payments', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'method', p.method, 'amount', p.amount, 'change', p.change_amount, 'card_brand', p.card_brand,
        'authorization_code', p.authorization_code, 'agreement_name', a.name, 'agreement_registration', p.agreement_registration,
        'return_id', p.return_id, 'return_code', (SELECT r.code FROM public.sale_return r WHERE r.id = p.return_id)
      ) ORDER BY p.created_at, p.id)
        FROM public.sale_payment p LEFT JOIN public.agreement a ON a.id = p.agreement_id
       WHERE p.sale_id = s.id AND (p.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
    ),
    'returns', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', r.id, 'code', r.code, 'returned_at', r.returned_at, 'total', r.total, 'destination', r.destination,
        'reason', r.reason, 'paid', r.paid_movement_id IS NOT NULL
      ) ORDER BY r.returned_at, r.id)
        FROM public.sale_return r WHERE r.sale_id = s.id AND r.deleted_at IS NULL
    ), '[]'::jsonb),
    'alerts', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind', al.kind, 'line', i.line, 'detail', al.detail
      ) ORDER BY i.line NULLS FIRST, al.created_at)
        FROM public.sale_alert al LEFT JOIN public.sale_item i ON i.id = al.sale_item_id
       WHERE al.sale_id = s.id AND al.deleted_at IS NULL
    ), '[]'::jsonb)
  )
    FROM public.sale s
    JOIN public.branch b ON b.id = s.branch_id
    JOIN public.terminal t ON t.id = s.terminal_id
    JOIN public.user_account u ON u.id = s.sold_by
    LEFT JOIN public.customer c ON c.id = s.customer_id
   WHERE s.id = p_id AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
     AND s.economic_group_id = app.current_user_group()
     AND app.has_permission('sales.view', s.branch_id)
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_dva_budget(jsonb), app.create_dva_competitor(jsonb), app.remove_dva_competitor(uuid),
  app.dva_panel(date, uuid), app.pdv_dva_options(uuid, uuid), app.pdv_dva_reserve(jsonb), app.pdv_dva_release(uuid[]) TO farmaerp_app;
