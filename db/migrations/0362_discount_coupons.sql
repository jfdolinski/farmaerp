-- Up Migration
-- Cupons de desconto (pedido de 29/12/2026): aba própria em Descontos, com três origens:
--   * period: o cliente ganha quando a soma das compras dele no período chega ao valor da campanha;
--   * partner: código de um divulgador, com comissão calculada sobre as vendas que ele trouxe;
--   * code: código livre, sem divulgador.
-- O cupom desconta do valor final da venda (depois das promoções e do desconto do caixa), só nos
-- produtos dos departamentos participantes. O valor é rateado nos itens (sale_item.coupon_discount),
-- porque a nota e a devolução trabalham por item. O cupom ganho é de quem tem o papel e vale uma vez.
-- Uso só com internet: o caixa reserva na central e a venda confirma, como o cashback.
-- O cupom antigo (regra de desconto do tipo coupon) continua como estava.

CREATE TABLE coupon_campaign (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  -- Nome impresso em destaque: cabe numa linha da letra grande da térmica.
  name text NOT NULL CONSTRAINT coupon_campaign_name_check CHECK (length(name) BETWEEN 1 AND 19 AND name = btrim(name)),
  origin text NOT NULL CONSTRAINT coupon_campaign_origin_check CHECK (origin IN ('period', 'partner', 'code')),
  discount_kind text NOT NULL CONSTRAINT coupon_campaign_kind_check CHECK (discount_kind IN ('amount', 'percent')),
  discount_value numeric(12, 2) NOT NULL,
  -- Mínimo em produtos participantes, já com os outros descontos. O cupom em reais exige mínimo maior
  -- que ele: a venda nunca fica zerada.
  min_total numeric(12, 2) NOT NULL DEFAULT 0,
  -- Período da campanha, em dias inteiros.
  valid_from date NOT NULL,
  valid_to date,
  -- Compras por período.
  period_total numeric(12, 2),
  period_days integer,
  validity_days integer,
  -- Código divulgado (partner e code).
  code text,
  partner_name text,
  commission_percent numeric(7, 4),
  once_per_customer boolean NOT NULL DEFAULT false,
  active boolean NOT NULL DEFAULT true,
  ended_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT coupon_campaign_value_check CHECK (discount_value > 0 AND (discount_kind = 'amount' OR discount_value < 100)),
  CONSTRAINT coupon_campaign_min_total_check CHECK (min_total >= 0 AND (discount_kind = 'percent' OR min_total > discount_value)),
  CONSTRAINT coupon_campaign_dates_check CHECK (valid_to IS NULL OR valid_to >= valid_from),
  CONSTRAINT coupon_campaign_code_check CHECK (code ~ '^[A-Z0-9]{3,20}$' AND code !~ '^K[0-9]{10}$'),
  CONSTRAINT coupon_campaign_fields_check CHECK (
    CASE WHEN origin = 'period' THEN
      period_total IS NOT NULL AND period_total > 0 AND period_days IS NOT NULL AND period_days BETWEEN 1 AND 365
      AND validity_days IS NOT NULL AND validity_days BETWEEN 1 AND 365 AND code IS NULL AND NOT once_per_customer
    ELSE period_total IS NULL AND period_days IS NULL AND validity_days IS NULL AND code IS NOT NULL END
    AND CASE WHEN origin = 'partner' THEN
      partner_name IS NOT NULL AND length(btrim(partner_name)) BETWEEN 1 AND 100
      AND commission_percent IS NOT NULL AND commission_percent BETWEEN 0 AND 100
    ELSE partner_name IS NULL AND commission_percent IS NULL END)
);
CREATE UNIQUE INDEX coupon_campaign_code_key ON coupon_campaign (economic_group_id, code)
  WHERE deleted_at IS NULL AND ended_at IS NULL AND code IS NOT NULL;
CREATE INDEX coupon_campaign_group_idx ON coupon_campaign (economic_group_id, created_at DESC);
CALL app.apply_table_standard('public.coupon_campaign');
-- Os textos ficam em maiúsculas, como no resto do banco.
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON coupon_campaign
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name', 'partner_name');
-- As condições não mudam depois de criadas: há cupom impresso com elas na mão do cliente.
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON coupon_campaign
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'name', 'origin', 'discount_kind', 'discount_value', 'min_total', 'valid_from', 'valid_to',
    'period_total', 'period_days', 'validity_days', 'code', 'partner_name', 'commission_percent', 'once_per_customer');

-- Lojas participantes: sem nenhuma, todas.
CREATE TABLE coupon_campaign_branch (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  campaign_id uuid NOT NULL REFERENCES coupon_campaign (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX coupon_campaign_branch_key ON coupon_campaign_branch (campaign_id, branch_id) WHERE deleted_at IS NULL;
CREATE INDEX coupon_campaign_branch_branch_id_idx ON coupon_campaign_branch (branch_id);
CREATE INDEX coupon_campaign_branch_economic_group_id_idx ON coupon_campaign_branch (economic_group_id);
CALL app.apply_table_standard('public.coupon_campaign_branch');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON coupon_campaign_branch
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'campaign_id', 'branch_id');

-- Departamentos participantes: sem nenhum, todos os produtos.
CREATE TABLE coupon_campaign_department (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  campaign_id uuid NOT NULL REFERENCES coupon_campaign (id),
  category_id uuid NOT NULL REFERENCES product_category (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX coupon_campaign_department_key ON coupon_campaign_department (campaign_id, category_id) WHERE deleted_at IS NULL;
CREATE INDEX coupon_campaign_department_category_id_idx ON coupon_campaign_department (category_id);
CREATE INDEX coupon_campaign_department_economic_group_id_idx ON coupon_campaign_department (economic_group_id);
CALL app.apply_table_standard('public.coupon_campaign_department');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON coupon_campaign_department
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'campaign_id', 'category_id');

-- Cupom ganho por um cliente, impresso com a venda. O código é sorteado: quem tem o papel usa.
CREATE TABLE coupon_issue (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  campaign_id uuid NOT NULL REFERENCES coupon_campaign (id),
  customer_id uuid NOT NULL REFERENCES customer (id),
  -- Venda que deu o cupom: sem chave estrangeira, porque o caixa pede o cupom antes de a venda subir.
  origin_sale_id uuid NOT NULL,
  code text NOT NULL CONSTRAINT coupon_issue_code_check CHECK (code ~ '^K[0-9]{10}$'),
  issued_at timestamptz NOT NULL DEFAULT now(),
  expires_on date NOT NULL,
  canceled_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX coupon_issue_code_key ON coupon_issue (economic_group_id, code);
CREATE UNIQUE INDEX coupon_issue_origin_key ON coupon_issue (campaign_id, origin_sale_id) WHERE deleted_at IS NULL;
CREATE INDEX coupon_issue_origin_sale_idx ON coupon_issue (origin_sale_id);
CREATE INDEX coupon_issue_customer_idx ON coupon_issue (customer_id, campaign_id, issued_at DESC);
CREATE INDEX coupon_issue_branch_idx ON coupon_issue (branch_id, issued_at DESC);
CREATE INDEX coupon_issue_terminal_id_idx ON coupon_issue (terminal_id);
CALL app.apply_table_standard('public.coupon_issue');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON coupon_issue
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'terminal_id', 'campaign_id', 'customer_id', 'origin_sale_id', 'code', 'issued_at', 'expires_on');

-- Uso do cupom: reservado pelo caixa, confirmado quando a venda chega, liberado na desistência ou no
-- cancelamento da venda.
CREATE TABLE coupon_use (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  campaign_id uuid NOT NULL REFERENCES coupon_campaign (id),
  issue_id uuid REFERENCES coupon_issue (id),
  customer_id uuid REFERENCES customer (id),
  status text NOT NULL DEFAULT 'reserved' CONSTRAINT coupon_use_status_check CHECK (status IN ('reserved', 'confirmed', 'released')),
  reserved_at timestamptz NOT NULL DEFAULT now(),
  sale_id uuid REFERENCES sale (id),
  used_at timestamptz,
  amount numeric(12, 2),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT coupon_use_confirmed_check CHECK (
    status <> 'confirmed' OR (sale_id IS NOT NULL AND used_at IS NOT NULL AND amount IS NOT NULL AND amount > 0))
);
CREATE UNIQUE INDEX coupon_use_issue_key ON coupon_use (issue_id) WHERE deleted_at IS NULL AND status IN ('reserved', 'confirmed');
CREATE UNIQUE INDEX coupon_use_sale_key ON coupon_use (sale_id) WHERE deleted_at IS NULL AND status = 'confirmed';
CREATE INDEX coupon_use_sale_idx ON coupon_use (sale_id);
CREATE INDEX coupon_use_campaign_idx ON coupon_use (campaign_id, used_at DESC);
CREATE INDEX coupon_use_customer_idx ON coupon_use (customer_id, campaign_id);
CREATE INDEX coupon_use_branch_idx ON coupon_use (branch_id, used_at DESC);
CREATE INDEX coupon_use_terminal_id_idx ON coupon_use (terminal_id);
CALL app.apply_table_standard('public.coupon_use');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON coupon_use
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'terminal_id', 'campaign_id', 'issue_id', 'customer_id', 'reserved_at');

CREATE POLICY coupon_campaign_select ON coupon_campaign FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE POLICY coupon_campaign_branch_select ON coupon_campaign_branch FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE POLICY coupon_campaign_department_select ON coupon_campaign_department FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
-- O código do cupom ganho vale dinheiro na mão de quem tem: a aplicação não lê estas duas direto.
CREATE POLICY coupon_issue_select ON coupon_issue FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('rules.manage'))::uuid[]));
CREATE POLICY coupon_use_select ON coupon_use FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('rules.manage'))::uuid[]));
CREATE VIEW v_coupon_campaign WITH (security_invoker = true) AS SELECT * FROM coupon_campaign WHERE deleted_at IS NULL;
CREATE VIEW v_coupon_campaign_branch WITH (security_invoker = true) AS SELECT * FROM coupon_campaign_branch WHERE deleted_at IS NULL;
CREATE VIEW v_coupon_campaign_department WITH (security_invoker = true) AS SELECT * FROM coupon_campaign_department WHERE deleted_at IS NULL;
CREATE VIEW v_coupon_issue WITH (security_invoker = true) AS SELECT * FROM coupon_issue WHERE deleted_at IS NULL;
CREATE VIEW v_coupon_use WITH (security_invoker = true) AS SELECT * FROM coupon_use WHERE deleted_at IS NULL;
GRANT SELECT ON coupon_campaign, coupon_campaign_branch, coupon_campaign_department, coupon_issue, coupon_use,
  v_coupon_campaign, v_coupon_campaign_branch, v_coupon_campaign_department, v_coupon_issue, v_coupon_use TO farmaerp_app;

-- Parte do cupom em cada item: está dentro de discount e não conta como desconto manual do caixa.
ALTER TABLE sale_item ADD COLUMN coupon_discount numeric(12, 2) NOT NULL DEFAULT 0
  CONSTRAINT sale_item_coupon_discount_check CHECK (coupon_discount >= 0);
CREATE OR REPLACE VIEW v_sale_item WITH (security_invoker = true) AS
  SELECT * FROM sale_item WHERE deleted_at IS NULL;
DROP TRIGGER block_immutable_columns ON sale_item;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sale_item
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'sale_id', 'line', 'product_id', 'barcode_id', 'quantity', 'unit_price', 'central_price',
    'discount', 'total', 'batch_id', 'auto_discount', 'seller_id', 'quote_id', 'pbm_authorization_id', 'pbm_discount',
    'coupon_discount'
  );

ALTER TABLE sale_alert DROP CONSTRAINT sale_alert_kind_check;
ALTER TABLE sale_alert ADD CONSTRAINT sale_alert_kind_check CHECK (kind IN (
  'price_divergence', 'discount_above_rule', 'discount_above_limit', 'operator_permission',
  'negative_stock', 'product_status', 'agreement_link', 'offline_zero_stock',
  'controlled_missing', 'controlled_release', 'controlled_pending', 'prescription_expired', 'prescription_type',
  'seller_permission', 'quote_status', 'return_permission', 'return_credit', 'auto_discount',
  'credit_limit', 'credit_blocked', 'credit_overdue', 'credit_schedule', 'credit_dependent', 'credit_release',
  'cashback_use', 'agreement_limit', 'pbm', 'product_kind', 'margin_below', 'coupon'
));
ALTER TABLE sale_print DROP CONSTRAINT sale_print_piece_check;
ALTER TABLE sale_print ADD CONSTRAINT sale_print_piece_check CHECK (piece IN ('receipt', 'cashback', 'check', 'coupon'));

-- A campanha vale nesta loja?
CREATE FUNCTION app.coupon_branch_allowed(p_campaign_id uuid, p_branch_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT NOT EXISTS (SELECT 1 FROM public.coupon_campaign_branch b WHERE b.campaign_id = p_campaign_id AND b.deleted_at IS NULL)
      OR EXISTS (SELECT 1 FROM public.coupon_campaign_branch b
                  WHERE b.campaign_id = p_campaign_id AND b.branch_id = p_branch_id AND b.deleted_at IS NULL)
$$;

-- O produto participa da campanha? A taxa de entrega nunca participa.
CREATE FUNCTION app.coupon_product_allowed(p_campaign_id uuid, p_product_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT NOT EXISTS (
           SELECT 1 FROM public.coupon_campaign c
            WHERE c.id = p_campaign_id AND app.delivery_fee_product(c.economic_group_id) = p_product_id)
     AND (NOT EXISTS (SELECT 1 FROM public.coupon_campaign_department d WHERE d.campaign_id = p_campaign_id AND d.deleted_at IS NULL)
      OR EXISTS (
        SELECT 1 FROM public.product p
          JOIN public.product_category sub ON sub.id = p.category_id
          JOIN public.product_category cat ON cat.id = sub.parent_id
          JOIN public.coupon_campaign_department d ON d.category_id = cat.parent_id
         WHERE p.id = p_product_id AND d.campaign_id = p_campaign_id AND d.deleted_at IS NULL))
$$;

-- Reserva ainda de pé: a confirmada, ou a feita há menos de duas horas.
CREATE FUNCTION app.coupon_use_active(p_use public.coupon_use) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT p_use.deleted_at IS NULL AND (p_use.status = 'confirmed'
      OR (p_use.status = 'reserved' AND p_use.reserved_at > pg_catalog.now() - interval '2 hours'))
$$;

-- As lojas da campanha recebem a novidade (o caixa só pergunta por cupom ganho se houver campanha).
CREATE FUNCTION app.coupon_mark_branches(p_campaign_id uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.mark_sync_change('branch', b.id, k.economic_group_id, b.id)
    FROM public.coupon_campaign k
    JOIN public.company c ON c.economic_group_id = k.economic_group_id
    JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
   WHERE k.id = p_campaign_id AND k.origin = 'period' AND app.coupon_branch_allowed(k.id, b.id)
$$;

-- Quem mexe na campanha precisa da permissão em todas as lojas dela (sem lojas: na rede).
CREATE FUNCTION app.require_coupon_manage(p_campaign_id uuid) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch uuid;
  v_any boolean := false;
BEGIN
  FOR v_branch IN SELECT b.branch_id FROM public.coupon_campaign_branch b WHERE b.campaign_id = p_campaign_id AND b.deleted_at IS NULL LOOP
    v_any := true;
    PERFORM app.require_rules_manage(v_branch);
  END LOOP;
  IF NOT v_any THEN
    PERFORM app.require_rules_manage(NULL);
  END IF;
END;
$$;

-- Novo cupom: {name, origin, discountKind, discountValue, minTotal, validFrom, validTo, periodTotal,
-- periodDays, validityDays, code, partnerName, commissionPercent, oncePerCustomer, branchIds, departmentIds}.
CREATE FUNCTION app.create_coupon_campaign(p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_id uuid;
  v_code text := NULLIF(pg_catalog.upper(pg_catalog.btrim(p_data ->> 'code')), '');
  v_branches uuid[];
  v_departments uuid[];
  v_to date := (p_data ->> 'validTo')::date;
BEGIN
  SELECT pg_catalog.array_agg(DISTINCT x.value::uuid) INTO v_branches
    FROM pg_catalog.jsonb_array_elements_text(COALESCE(NULLIF(p_data -> 'branchIds', 'null'::jsonb), '[]'::jsonb)) x;
  SELECT pg_catalog.array_agg(DISTINCT x.value::uuid) INTO v_departments
    FROM pg_catalog.jsonb_array_elements_text(COALESCE(NULLIF(p_data -> 'departmentIds', 'null'::jsonb), '[]'::jsonb)) x;
  IF v_group IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Cupom sem grupo.';
  END IF;
  IF v_to < app.local_today() THEN
    RAISE EXCEPTION 'Confira os dados do cupom.' USING ERRCODE = 'FA448', DETAIL = 'A data final já passou.';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.unnest(v_branches) x(id) WHERE NOT EXISTS (
       SELECT 1 FROM public.branch b JOIN public.company c ON c.id = b.company_id
        WHERE b.id = x.id AND c.economic_group_id = v_group AND b.deleted_at IS NULL))
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(v_departments) x(id) WHERE NOT EXISTS (
       SELECT 1 FROM public.product_category pc
        WHERE pc.id = x.id AND pc.economic_group_id = v_group AND pc.level = 1 AND pc.deleted_at IS NULL)) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.' USING ERRCODE = 'FA004', DETAIL = 'Loja ou departamento do cupom.';
  END IF;
  -- O caixa procura primeiro nos cupons antigos: o mesmo código não pode existir nos dois.
  IF v_code IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.discount_rule r
     WHERE r.economic_group_id = v_group AND r.coupon = v_code AND r.deleted_at IS NULL
       AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())) THEN
    RAISE EXCEPTION 'Já existe um cupom ativo com este código.' USING ERRCODE = 'FA447', DETAIL = 'Código de um desconto do tipo cupom.';
  END IF;
  INSERT INTO public.coupon_campaign (
    economic_group_id, name, origin, discount_kind, discount_value, min_total, valid_from, valid_to,
    period_total, period_days, validity_days, code, partner_name, commission_percent, once_per_customer
  ) VALUES (
    v_group, pg_catalog.btrim(COALESCE(p_data ->> 'name', '')), p_data ->> 'origin', p_data ->> 'discountKind',
    (p_data ->> 'discountValue')::numeric, COALESCE((p_data ->> 'minTotal')::numeric, 0),
    COALESCE((p_data ->> 'validFrom')::date, app.local_today()), v_to,
    (p_data ->> 'periodTotal')::numeric, (p_data ->> 'periodDays')::integer, (p_data ->> 'validityDays')::integer,
    v_code, NULLIF(pg_catalog.btrim(p_data ->> 'partnerName'), ''), (p_data ->> 'commissionPercent')::numeric,
    COALESCE((p_data ->> 'oncePerCustomer')::boolean, false)
  ) RETURNING id INTO v_id;
  INSERT INTO public.coupon_campaign_branch (economic_group_id, campaign_id, branch_id)
  SELECT v_group, v_id, x.id FROM pg_catalog.unnest(v_branches) x(id);
  INSERT INTO public.coupon_campaign_department (economic_group_id, campaign_id, category_id)
  SELECT v_group, v_id, x.id FROM pg_catalog.unnest(v_departments) x(id);
  PERFORM app.require_coupon_manage(v_id);
  PERFORM app.coupon_mark_branches(v_id);
  RETURN v_id;
END;
$$;

-- Pausa, volta (pause, resume) ou encerra (end) o cupom. O que já foi impresso continua valendo até a
-- data que está no papel.
CREATE FUNCTION app.set_coupon_campaign_status(p_id uuid, p_action text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_campaign public.coupon_campaign;
BEGIN
  IF p_action IS NULL OR p_action NOT IN ('pause', 'resume', 'end') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Ação do cupom.';
  END IF;
  SELECT * INTO v_campaign FROM public.coupon_campaign c
   WHERE c.id = p_id AND c.economic_group_id = app.current_user_group() AND c.ended_at IS NULL AND c.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('coupon_campaign %s.', p_id);
  END IF;
  PERFORM app.require_coupon_manage(p_id);
  UPDATE public.coupon_campaign c
     SET active = CASE WHEN p_action = 'end' THEN c.active ELSE p_action = 'resume' END,
         ended_at = CASE WHEN p_action = 'end' THEN pg_catalog.clock_timestamp() END
   WHERE c.id = p_id;
  PERFORM app.coupon_mark_branches(p_id);
END;
$$;

-- Cupons da rede com a apuração no período e nas lojas de quem consulta. O lucro usa o custo médio de
-- agora e só aparece para quem vê custos (purchases.view) em todas essas lojas. A comissão é sobre o
-- que os clientes pagaram pelos produtos participantes, sem o que foi devolvido.
CREATE FUNCTION app.coupon_campaigns(p_from date, p_to date, p_branch_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_branches uuid[];
  v_can_cost boolean;
  v_result jsonb;
BEGIN
  SELECT pg_catalog.array_agg(DISTINCT x.id) INTO v_branches
    FROM pg_catalog.unnest(app.permitted_branch_ids('rules.view') || app.permitted_branch_ids('rules.manage')) x(id)
   WHERE p_branch_id IS NULL OR x.id = p_branch_id;
  IF v_group IS NULL OR v_branches IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Cupons sem rules.view.';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Período da apuração.';
  END IF;
  v_can_cost := v_branches <@ app.permitted_branch_ids('purchases.view');
  WITH issued AS (
    SELECT i.campaign_id, pg_catalog.count(*) AS issued,
           pg_catalog.count(*) FILTER (WHERE EXISTS (
             SELECT 1 FROM public.coupon_use u WHERE u.issue_id = i.id AND u.status = 'confirmed' AND u.deleted_at IS NULL)) AS redeemed
      FROM public.coupon_issue i
     WHERE i.economic_group_id = v_group AND i.branch_id = ANY (v_branches) AND i.deleted_at IS NULL AND i.canceled_at IS NULL
       AND i.issued_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo'
       AND i.issued_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo'
     GROUP BY i.campaign_id
  ), uses AS (
    SELECT u.campaign_id, u.amount, s.total,
           (SELECT pg_catalog.sum(si.total) FILTER (WHERE app.average_cost(si.product_id, s.branch_id) IS NOT NULL)
                   - pg_catalog.sum(app.average_cost(si.product_id, s.branch_id) * si.quantity)
              FROM public.sale_item si WHERE v_can_cost AND si.sale_id = s.id AND si.deleted_at IS NULL) AS profit,
           (SELECT COALESCE(pg_catalog.sum(si.total), 0) FROM public.sale_item si
             WHERE si.sale_id = s.id AND si.coupon_discount > 0 AND si.deleted_at IS NULL)
           - (SELECT COALESCE(pg_catalog.sum(ri.amount), 0) FROM public.sale_return_item ri
                JOIN public.sale_item si ON si.id = ri.sale_item_id
               WHERE si.sale_id = s.id AND si.coupon_discount > 0 AND ri.deleted_at IS NULL) AS commission_base
      FROM public.coupon_use u
      JOIN public.sale s ON s.id = u.sale_id AND s.deleted_at IS NULL
     WHERE u.economic_group_id = v_group AND u.branch_id = ANY (v_branches) AND u.status = 'confirmed' AND u.deleted_at IS NULL
       AND u.used_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo'
       AND u.used_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo'
  ), used AS (
    SELECT x.campaign_id, pg_catalog.count(*) AS uses, pg_catalog.sum(x.amount) AS discount, pg_catalog.sum(x.total) AS revenue,
           pg_catalog.sum(x.profit) AS profit,
           pg_catalog.sum(pg_catalog.round(x.commission_base * COALESCE(c.commission_percent, 0) / 100, 2)) AS commission
      FROM uses x JOIN public.coupon_campaign c ON c.id = x.campaign_id
     GROUP BY x.campaign_id
  )
  SELECT pg_catalog.jsonb_build_object('can_cost', v_can_cost, 'rows', COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', c.id, 'name', c.name, 'origin', c.origin, 'discount_kind', c.discount_kind, 'discount_value', c.discount_value,
           'min_total', c.min_total, 'valid_from', c.valid_from, 'valid_to', c.valid_to, 'period_total', c.period_total,
           'period_days', c.period_days, 'validity_days', c.validity_days, 'code', c.code, 'partner_name', c.partner_name,
           'commission_percent', c.commission_percent, 'once_per_customer', c.once_per_customer,
           'status', CASE WHEN c.ended_at IS NOT NULL THEN 'ended' WHEN c.valid_to < app.local_today() THEN 'expired'
                          WHEN NOT c.active THEN 'paused' WHEN c.valid_from > app.local_today() THEN 'scheduled' ELSE 'active' END,
           'branches', (SELECT COALESCE(pg_catalog.jsonb_agg(b.name ORDER BY b.name), '[]'::jsonb)
                          FROM public.coupon_campaign_branch cb JOIN public.branch b ON b.id = cb.branch_id
                         WHERE cb.campaign_id = c.id AND cb.deleted_at IS NULL),
           'departments', (SELECT COALESCE(pg_catalog.jsonb_agg(pc.name ORDER BY pc.name), '[]'::jsonb)
                             FROM public.coupon_campaign_department cd JOIN public.product_category pc ON pc.id = cd.category_id
                            WHERE cd.campaign_id = c.id AND cd.deleted_at IS NULL),
           'issued', COALESCE(i.issued, 0), 'redeemed', COALESCE(i.redeemed, 0), 'uses', COALESCE(u.uses, 0),
           'discount', COALESCE(u.discount, 0), 'revenue', COALESCE(u.revenue, 0),
           'profit', CASE WHEN v_can_cost THEN u.profit END, 'commission', COALESCE(u.commission, 0)
         ) ORDER BY c.ended_at IS NOT NULL, c.created_at DESC, c.id DESC), '[]'::jsonb))
    INTO v_result
    FROM public.coupon_campaign c
    LEFT JOIN issued i ON i.campaign_id = c.id
    LEFT JOIN used u ON u.campaign_id = c.id
   WHERE c.economic_group_id = v_group AND c.deleted_at IS NULL
     AND (EXISTS (SELECT 1 FROM pg_catalog.unnest(v_branches) x(id) WHERE app.coupon_branch_allowed(c.id, x.id)));
  RETURN v_result;
END;
$$;

-- O que o caixa precisa para calcular e explicar o cupom.
CREATE FUNCTION app.coupon_terms(p_campaign public.coupon_campaign) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'campaign_id', p_campaign.id, 'name', p_campaign.name, 'discount_kind', p_campaign.discount_kind,
    'discount_value', p_campaign.discount_value, 'min_total', p_campaign.min_total,
    'once_per_customer', p_campaign.once_per_customer,
    'departments', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', pc.id, 'name', pc.name) ORDER BY pc.name), '[]'::jsonb)
                      FROM public.coupon_campaign_department d JOIN public.product_category pc ON pc.id = d.category_id
                     WHERE d.campaign_id = p_campaign.id AND d.deleted_at IS NULL))
$$;

-- Reserva o cupom para a venda em andamento no caixa. Reserva antiga (duas horas) ou deste mesmo caixa
-- (venda que se perdeu) não segura o cupom.
CREATE FUNCTION app.pdv_coupon_reserve(p_code text, p_customer_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_group uuid;
  v_code text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_code, '')));
  v_campaign public.coupon_campaign;
  v_issue public.coupon_issue;
  v_use public.coupon_use;
  v_id uuid;
BEGIN
  SELECT c.economic_group_id INTO v_group FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = v_terminal.branch_id;
  IF p_customer_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.customer c WHERE c.id = p_customer_id AND c.economic_group_id = v_group AND c.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Cliente do cupom.';
  END IF;
  IF v_code ~ '^K[0-9]{10}$' THEN
    SELECT i.* INTO v_issue FROM public.coupon_issue i
     WHERE i.economic_group_id = v_group AND i.code = v_code AND i.deleted_at IS NULL FOR UPDATE;
    IF FOUND THEN
      SELECT c.* INTO v_campaign FROM public.coupon_campaign c WHERE c.id = v_issue.campaign_id;
    END IF;
  ELSE
    -- Trava a campanha: dois caixas não passam juntos no "um uso por cliente".
    SELECT c.* INTO v_campaign FROM public.coupon_campaign c
     WHERE c.economic_group_id = v_group AND c.code = v_code AND c.ended_at IS NULL AND c.deleted_at IS NULL FOR UPDATE;
  END IF;
  IF v_campaign.id IS NULL THEN
    RAISE EXCEPTION 'Este cupom não vale para esta venda.' USING ERRCODE = 'FA832', DETAIL = 'Código de cupom desconhecido.';
  END IF;
  IF (v_issue.id IS NOT NULL AND (v_issue.canceled_at IS NOT NULL OR v_issue.expires_on < app.local_today()))
     OR (v_issue.id IS NULL AND (NOT v_campaign.active OR v_campaign.valid_from > app.local_today() OR v_campaign.valid_to < app.local_today())) THEN
    RAISE EXCEPTION 'Este cupom está vencido ou encerrado.' USING ERRCODE = 'FA450';
  END IF;
  IF NOT app.coupon_branch_allowed(v_campaign.id, v_terminal.branch_id) THEN
    RAISE EXCEPTION 'Este cupom não vale nesta loja.' USING ERRCODE = 'FA451';
  END IF;
  IF v_campaign.once_per_customer AND p_customer_id IS NULL THEN
    RAISE EXCEPTION 'Este cupom pede o cliente na venda.' USING ERRCODE = 'FA452';
  END IF;

  FOR v_use IN
    SELECT u.* FROM public.coupon_use u
     WHERE u.deleted_at IS NULL AND u.status IN ('reserved', 'confirmed')
       AND ((v_issue.id IS NOT NULL AND u.issue_id = v_issue.id)
            OR (v_campaign.once_per_customer AND u.campaign_id = v_campaign.id AND u.customer_id = p_customer_id))
     FOR UPDATE
  LOOP
    IF v_use.status = 'confirmed' THEN
      IF v_issue.id IS NOT NULL THEN
        RAISE EXCEPTION 'Este cupom já foi usado.' USING ERRCODE = 'FA449';
      END IF;
      RAISE EXCEPTION 'Este cliente já usou este cupom.' USING ERRCODE = 'FA453';
    ELSIF app.coupon_use_active(v_use) AND v_use.terminal_id <> v_terminal.id THEN
      RAISE EXCEPTION 'Este cupom está em uso em outro caixa.' USING ERRCODE = 'FA457';
    END IF;
    UPDATE public.coupon_use SET status = 'released' WHERE id = v_use.id;
  END LOOP;

  INSERT INTO public.coupon_use (economic_group_id, branch_id, terminal_id, campaign_id, issue_id, customer_id)
  VALUES (v_group, v_terminal.branch_id, v_terminal.id, v_campaign.id, v_issue.id, p_customer_id)
  RETURNING id INTO v_id;
  RETURN app.coupon_terms(v_campaign) || pg_catalog.jsonb_build_object('reservation_id', v_id, 'code', v_code);
END;
$$;

-- Desistência no caixa. Sem a reserva (já liberada ou usada), não faz nada.
CREATE FUNCTION app.pdv_coupon_release(p_reservation_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
BEGIN
  UPDATE public.coupon_use SET status = 'released'
   WHERE id = p_reservation_id AND status = 'reserved' AND terminal_id = v_terminal.id AND deleted_at IS NULL;
END;
$$;

-- Cupons que o cliente ganhou com esta venda: {sale_id, customer_id, items: [{product_id, total}]}. O
-- caixa pergunta ao concluir, antes de a venda subir. Soma as vendas do cliente nas lojas da campanha
-- dentro do período, sem as canceladas e sem o devolvido, desde o último cupom que ele ganhou nela.
-- Perguntar de novo pela mesma venda devolve os mesmos cupons.
CREATE FUNCTION app.pdv_coupon_award(p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_terminal public.terminal := app.require_active_terminal();
  v_group uuid;
  v_sale uuid;
  v_customer uuid;
  v_campaign public.coupon_campaign;
  v_issue public.coupon_issue;
  v_since timestamptz;
  v_sum numeric;
  v_result jsonb := '[]'::jsonb;
BEGIN
  IF COALESCE(p_data ->> 'sale_id', '') !~ uuid_any OR COALESCE(p_data ->> 'customer_id', '') !~ uuid_any
     OR pg_catalog.jsonb_typeof(p_data -> 'items') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_data -> 'items') NOT BETWEEN 1 AND 999
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(p_data -> 'items') i
                 WHERE COALESCE(i.value ->> 'product_id', '') !~ uuid_any
                    OR COALESCE(i.value ->> 'total', '') !~ '^\d{1,10}(\.\d{1,2})?$') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Pedido de cupom da venda.';
  END IF;
  v_sale := (p_data ->> 'sale_id')::uuid;
  v_customer := (p_data ->> 'customer_id')::uuid;
  SELECT c.economic_group_id INTO v_group FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = v_terminal.branch_id;
  -- Trava o cliente: duas vendas dele ao mesmo tempo não ganham com a mesma soma.
  PERFORM 1 FROM public.customer c WHERE c.id = v_customer AND c.economic_group_id = v_group AND c.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Cliente do cupom.';
  END IF;

  FOR v_campaign IN
    SELECT c.* FROM public.coupon_campaign c
     WHERE c.economic_group_id = v_group AND c.origin = 'period' AND c.active AND c.ended_at IS NULL AND c.deleted_at IS NULL
       AND c.valid_from <= app.local_today() AND (c.valid_to IS NULL OR c.valid_to >= app.local_today())
       AND app.coupon_branch_allowed(c.id, v_terminal.branch_id)
     ORDER BY c.created_at, c.id
  LOOP
    SELECT i.* INTO v_issue FROM public.coupon_issue i
     WHERE i.campaign_id = v_campaign.id AND i.origin_sale_id = v_sale AND i.deleted_at IS NULL;
    IF NOT FOUND THEN
      v_since := GREATEST(
        (GREATEST(app.local_today() - (v_campaign.period_days - 1), v_campaign.valid_from))::timestamp AT TIME ZONE 'America/Sao_Paulo',
        (SELECT pg_catalog.max(i.issued_at) FROM public.coupon_issue i
          WHERE i.campaign_id = v_campaign.id AND i.customer_id = v_customer AND i.canceled_at IS NULL AND i.deleted_at IS NULL));
      SELECT COALESCE(pg_catalog.sum(si.total - COALESCE((
               SELECT pg_catalog.sum(ri.amount) FROM public.sale_return_item ri WHERE ri.sale_item_id = si.id AND ri.deleted_at IS NULL), 0)), 0)
        INTO v_sum
        FROM public.sale s JOIN public.sale_item si ON si.sale_id = s.id AND si.deleted_at IS NULL
       WHERE s.customer_id = v_customer AND s.economic_group_id = v_group AND s.deleted_at IS NULL AND s.id <> v_sale
         AND s.sold_at >= v_since AND app.coupon_branch_allowed(v_campaign.id, s.branch_id)
         AND app.coupon_product_allowed(v_campaign.id, si.product_id)
         -- A venda que já deu um cupom não conta de novo (o relógio do caixa pode estar adiantado).
         AND NOT EXISTS (SELECT 1 FROM public.coupon_issue i
                          WHERE i.campaign_id = v_campaign.id AND i.origin_sale_id = s.id AND i.canceled_at IS NULL AND i.deleted_at IS NULL);
      v_sum := v_sum + COALESCE((
        SELECT pg_catalog.sum((i.value ->> 'total')::numeric) FROM pg_catalog.jsonb_array_elements(p_data -> 'items') i
         WHERE app.coupon_product_allowed(v_campaign.id, (i.value ->> 'product_id')::uuid)), 0);
      CONTINUE WHEN v_sum < v_campaign.period_total;
      INSERT INTO public.coupon_issue (economic_group_id, branch_id, terminal_id, campaign_id, customer_id, origin_sale_id, code, expires_on)
      VALUES (v_group, v_terminal.branch_id, v_terminal.id, v_campaign.id, v_customer, v_sale,
              'K' || pg_catalog.lpad(((('x' || pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text, '-', ''), 1, 12))::bit(48)::bigint)
                                      % 10000000000)::text, 10, '0'),
              app.local_today() + v_campaign.validity_days)
      RETURNING * INTO v_issue;
    END IF;
    CONTINUE WHEN v_issue.canceled_at IS NOT NULL;
    v_result := v_result || pg_catalog.jsonb_build_array(app.coupon_terms(v_campaign)
      || pg_catalog.jsonb_build_object('code', v_issue.code, 'expires_on', v_issue.expires_on));
  END LOOP;
  RETURN v_result;
END;
$$;

-- Chegada da venda com cupom (coupon_use: {reservation_id}): confirma a reserva e confere o valor. A
-- venda já aconteceu: o que não bate vira alerta.
CREATE FUNCTION app.coupon_record_sale(p_terminal public.terminal, p_group_id uuid, p_sale_id uuid, p_sold_at timestamptz, p_payload jsonb)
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
    SELECT COALESCE(pg_catalog.sum(si.total + si.coupon_discount), 0) INTO v_base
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

-- As funções abaixo são as de antes com o cupom: a venda que chega, o cancelamento, a impressão, as
-- últimas vendas do produto (sem o cupom no desconto manual), o detalhe da venda e os dados do caixa.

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
       OR COALESCE((item ->> 'auto_discount')::numeric, 0) + COALESCE((item ->> 'coupon_discount')::numeric, 0)
          > COALESCE((item ->> 'discount')::numeric, 0)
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
      auto_discount, seller_id, quote_id, pbm_authorization_id, pbm_discount, coupon_discount
    ) VALUES (
      item_id, p_group_id, sale_id, (item ->> 'line')::smallint, product_row.id, (item ->> 'barcode_id')::uuid,
      (item ->> 'quantity')::numeric, (item ->> 'unit_price')::numeric, central, (item ->> 'discount')::numeric,
      (item ->> 'total')::numeric, (item ->> 'batch_id')::uuid, COALESCE((item ->> 'auto_discount')::numeric, 0),
      COALESCE((item ->> 'seller_id')::uuid, seller), (item ->> 'quote_id')::uuid,
      (SELECT a.id FROM public.pbm_authorization a
        WHERE a.id = (item -> 'pbm' ->> 'authorization_id')::uuid AND a.economic_group_id = p_group_id),
      COALESCE((item -> 'pbm' ->> 'discount')::numeric, 0), COALESCE((item ->> 'coupon_discount')::numeric, 0)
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
    -- O desconto do PBM é do programa e o do cupom é da campanha: não contam como desconto manual.
    manual := (item ->> 'discount')::numeric - COALESCE((item ->> 'auto_discount')::numeric, 0)
              - COALESCE((item -> 'pbm' ->> 'discount')::numeric, 0) - COALESCE((item ->> 'coupon_discount')::numeric, 0);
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
  PERFORM app.margin_record_sale(p_group_id, p_terminal.branch_id, sale_id, operator_id, p_payload);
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

CREATE OR REPLACE FUNCTION app.sync_apply_sale_print(p_terminal public.terminal, p_group_id uuid, p_payload jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_sale uuid;
  v_user uuid;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR COALESCE(p_payload ->> 'id', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR COALESCE(p_payload ->> 'sale_id', '') !~ uuid_any
     OR (p_payload ->> 'user_id') !~ uuid_any
     OR COALESCE(p_payload ->> 'piece', '') NOT IN ('receipt', 'cashback', 'check', 'coupon')
     OR COALESCE(p_payload ->> 'outcome', '') NOT IN ('left', 'confirmed', 'sent', 'pdf', 'pdf_fallback', 'stuck', 'removed', 'failed', 'unconfirmed')
     OR (p_payload ->> 'reason') NOT IN ('paper', 'door', 'jam', 'offline', 'paused', 'attention')
     OR pg_catalog.jsonb_typeof(p_payload -> 'reprint') IS DISTINCT FROM 'boolean'
     OR COALESCE(pg_catalog.length(p_payload ->> 'printer'), 0) NOT BETWEEN 1 AND 200
     OR COALESCE(p_payload ->> 'printed_at', '') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$' THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Registro de impressão fora do formato.';
  END IF;
  -- A venda pode ter ficado em conflito e não existir aqui: o registro da impressão não vira outro conflito.
  SELECT s.id INTO v_sale FROM public.sale s WHERE s.id = (p_payload ->> 'sale_id')::uuid AND s.economic_group_id = p_group_id;
  IF v_sale IS NULL THEN
    RETURN;
  END IF;
  SELECT u.id INTO v_user FROM public.user_account u WHERE u.id = (p_payload ->> 'user_id')::uuid AND u.economic_group_id = p_group_id;
  INSERT INTO public.sale_print (
    id, economic_group_id, branch_id, terminal_id, sale_id, user_id, piece, reprint, outcome, reason, printer, printed_at
  ) VALUES (
    (p_payload ->> 'id')::uuid, p_group_id, p_terminal.branch_id, p_terminal.id, v_sale, v_user, p_payload ->> 'piece',
    (p_payload ->> 'reprint')::boolean, p_payload ->> 'outcome', p_payload ->> 'reason', p_payload ->> 'printer',
    (p_payload ->> 'printed_at')::timestamptz
  ) ON CONFLICT (id) DO NOTHING;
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
             GREATEST(si.discount - si.auto_discount - si.pbm_discount - si.coupon_discount, 0) AS manual,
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
        'auto_discount', i.auto_discount, 'coupon_discount', i.coupon_discount, 'total', i.total,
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

CREATE OR REPLACE FUNCTION app.pdv_fiscal_data(p_branch_id uuid, p_terminal_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
           'branch', pg_catalog.jsonb_build_object(
             'id', b.id, 'name', b.name, 'cnpj', b.cnpj, 'state_registration', b.state_registration,
             'state', b.state, 'pmc_region', b.pmc_region, 'postal_code', b.postal_code, 'street', b.street,
             'street_number', b.street_number, 'complement', b.complement, 'district', b.district,
             'city', b.city, 'city_code', b.city_code, 'phone', b.phone
           ),
           'company', pg_catalog.jsonb_build_object(
             'id', c.id, 'legal_name', c.legal_name, 'trade_name', c.trade_name, 'tax_regime', c.tax_regime,
             -- Grupo IBS/CBS da reforma tributária na nota (por empresa).
             'ibs_cbs', c.ibs_cbs_enabled
           ),
           'nfce', pg_catalog.jsonb_build_object(
             'enabled', b.nfce_enabled,
             'environment', b.nfce_environment,
             'contingency_hours', b.nfce_contingency_hours,
             'credential_version', CASE WHEN b.nfce_enabled THEN app.nfce_credential_version(b.id) END,
             -- Responsável técnico da nota (infRespTec); o CSRT desce no envelope do certificado.
             'technical_responsible', app.technical_responsible_public()
           ),
           'offline_zero_stock_minutes', COALESCE(
             (SELECT t.offline_zero_stock_minutes FROM public.terminal t WHERE t.id = p_terminal_id),
             b.offline_zero_stock_minutes
           ),
           'terminal_profile', (SELECT t.profile FROM public.terminal t WHERE t.id = p_terminal_id),
           'fixed_seller_id', (SELECT t.fixed_seller_id FROM public.terminal t WHERE t.id = p_terminal_id),
           -- Formas de entrar aceitas neste caixa.
           'auth_methods', (SELECT pg_catalog.to_jsonb(t.auth_methods) FROM public.terminal t WHERE t.id = p_terminal_id),
           'quote_validity_days', b.quote_validity_days,
           'delivery_fee_product_id', app.delivery_fee_product(c.economic_group_id),
           'return_days', b.return_days,
           -- Margem mínima da venda (vazio: desligada) e se a filial aceita a liberação de quem tem a permissão.
           'min_margin_percent', b.min_margin_percent,
           'min_margin_release', b.min_margin_release,
           -- Faixas da lucratividade do item (vazio: indicador desligado na filial).
           'profit_bands', CASE WHEN b.profit_blue_percent IS NOT NULL THEN pg_catalog.jsonb_build_object(
             'blue', b.profit_blue_percent, 'green', b.profit_green_percent, 'yellow', b.profit_yellow_percent) END,
           'last_return_number', (
             SELECT pg_catalog.max(r.number) FROM public.sale_return r WHERE r.terminal_id = p_terminal_id AND r.deleted_at IS NULL
           ),
           'seller_pin_required', b.seller_pin_required,
           'last_quote_number', (
             SELECT pg_catalog.max(q.number) FROM public.quote q WHERE q.terminal_id = p_terminal_id AND q.deleted_at IS NULL
           ),
           'last_sale_number', (
             SELECT pg_catalog.max(s.number) FROM public.sale s WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ),
           -- Pedidos de reenvio da nota que esperam este caixa.
           'nfce_requests', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', r.id, 'sale_id', r.sale_id, 'requested_at', r.requested_at) ORDER BY r.requested_at)
               FROM public.nfce_resend_request r
              WHERE r.terminal_id = p_terminal_id AND r.status = 'pending' AND r.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Plaquinhas cadastradas da filial: com alguma cadastrada, o orçamento só aceita as ativas.
           'quote_cards', pg_catalog.jsonb_build_object(
             'registered', EXISTS (SELECT 1 FROM public.quote_card qc WHERE qc.branch_id = b.id AND qc.deleted_at IS NULL),
             'active', COALESCE((
               SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('number', qc.number, 'label', qc.label) ORDER BY qc.number)
                 FROM public.quote_card qc
                WHERE qc.branch_id = b.id AND qc.deleted_at IS NULL AND qc.active), '[]'::jsonb)),
           -- A nota da venda vai por WhatsApp ao cliente que autorizou (aviso ao concluir a venda).
           'sale_whatsapp', app.branch_sends_sale_whatsapp(b.id),
           -- Há cupom por compras no período nesta loja: ao concluir, o caixa pergunta se o cliente ganhou.
           'coupon_award', EXISTS (
             SELECT 1 FROM public.coupon_campaign k
              WHERE k.economic_group_id = c.economic_group_id AND k.origin = 'period' AND k.active AND k.ended_at IS NULL
                AND k.deleted_at IS NULL AND app.coupon_branch_allowed(k.id, b.id)),
           -- Motivos padrão das telas do caixa (só os ativos), para o campo de motivo funcionar sem internet.
           'reasons', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'reason', sr.reason, 'places', sr.places, 'default_places', sr.default_places) ORDER BY sr.reason)
               FROM public.standard_reason sr
              WHERE sr.economic_group_id = c.economic_group_id AND sr.active AND sr.deleted_at IS NULL
           ), '[]'::jsonb),
           'series', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', s.id, 'model', s.model, 'series', s.series, 'initial_number', s.initial_number,
                      'last_used_number', s.last_used_number) ORDER BY s.model)
               FROM public.terminal_fiscal_series s
              WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ), '[]'::jsonb)
         )
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL
$$;

-- Juntar departamentos (cópia da 0330): os do cupom também passam para o que fica.
CREATE OR REPLACE FUNCTION app.registry_merge_category(p_source uuid, p_target uuid, p_user uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product_category;
  child public.product_category;
  twin uuid;
BEGIN
  SELECT * INTO target FROM public.product_category WHERE id = p_target;

  FOR child IN
    SELECT * FROM public.product_category c WHERE c.parent_id = p_source AND c.deleted_at IS NULL ORDER BY c.id
  LOOP
    SELECT c.id INTO twin FROM public.product_category c
     WHERE c.parent_id = p_target AND c.deleted_at IS NULL AND pg_catalog.lower(c.name) = pg_catalog.lower(child.name);
    IF twin IS NULL THEN
      INSERT INTO public.product_category (economic_group_id, parent_id, level, name, updated_by)
      VALUES (target.economic_group_id, p_target, child.level, child.name, p_user)
      RETURNING id INTO twin;
      -- A subcategoria nova nasce com os dias padrão; aqui valem os da que sai, copiados logo adiante.
      UPDATE public.stock_coverage_rule SET deleted_at = pg_catalog.now(), updated_by = p_user
       WHERE category_id = twin AND deleted_at IS NULL;
    END IF;
    PERFORM app.registry_merge_category(child.id, twin, p_user);
    twin := NULL;
  END LOOP;

  -- Todos os produtos, também os excluídos, para os relatórios antigos acharem a categoria que ficou.
  UPDATE public.product SET category_id = p_target, updated_by = p_user WHERE category_id = p_source;
  PERFORM app.registry_merge_rules('category_id', p_source, p_target, p_user);

  -- Curva ABC e cobertura de estoque por categoria: a da que fica vale; sem ela, vai a da que sai.
  INSERT INTO public.product_abc_category_rule (economic_group_id, branch_id, category_id, a_min, b_min, c_min, d_min, updated_by)
  SELECT r.economic_group_id, r.branch_id, p_target, r.a_min, r.b_min, r.c_min, r.d_min, p_user
    FROM public.product_abc_category_rule r
   WHERE r.category_id = p_source AND r.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.product_abc_category_rule t
                      WHERE t.category_id = p_target AND t.branch_id = r.branch_id AND t.deleted_at IS NULL);
  UPDATE public.product_abc_category_rule SET deleted_at = pg_catalog.now(), updated_by = p_user
   WHERE category_id = p_source AND deleted_at IS NULL;

  INSERT INTO public.stock_coverage_rule (economic_group_id, branch_id, category_id, a_min_days, a_max_days, b_min_days,
    b_max_days, c_min_days, c_max_days, d_min_days, d_max_days, updated_by)
  SELECT r.economic_group_id, r.branch_id, p_target, r.a_min_days, r.a_max_days, r.b_min_days, r.b_max_days,
         r.c_min_days, r.c_max_days, r.d_min_days, r.d_max_days, p_user
    FROM public.stock_coverage_rule r
   WHERE r.category_id = p_source AND r.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.stock_coverage_rule t
                      WHERE t.category_id = p_target AND t.branch_id IS NOT DISTINCT FROM r.branch_id AND t.deleted_at IS NULL);
  UPDATE public.stock_coverage_rule SET deleted_at = pg_catalog.now(), updated_by = p_user
   WHERE category_id = p_source AND deleted_at IS NULL;

  -- Cupom de desconto: o departamento que fica passa a participar no lugar do que sai.
  INSERT INTO public.coupon_campaign_department (economic_group_id, campaign_id, category_id, updated_by)
  SELECT d.economic_group_id, d.campaign_id, p_target, p_user
    FROM public.coupon_campaign_department d
   WHERE d.category_id = p_source AND d.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.coupon_campaign_department t
                      WHERE t.campaign_id = d.campaign_id AND t.category_id = p_target AND t.deleted_at IS NULL);
  UPDATE public.coupon_campaign_department SET deleted_at = pg_catalog.now(), updated_by = p_user
   WHERE category_id = p_source AND deleted_at IS NULL;

  -- Intervalo de preço: o da que fica vale; sem ele, vai o da que sai.
  UPDATE public.product_category t SET price_change_min = s.price_change_min, price_change_max = s.price_change_max, updated_by = p_user
    FROM public.product_category s
   WHERE t.id = p_target AND s.id = p_source AND t.price_change_min IS NULL AND s.price_change_min IS NOT NULL;

  UPDATE public.product_category SET deleted_at = pg_catalog.now(), updated_by = p_user WHERE id = p_source;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.create_coupon_campaign(jsonb), app.set_coupon_campaign_status(uuid, text),
  app.coupon_campaigns(date, date, uuid), app.pdv_coupon_reserve(text, uuid), app.pdv_coupon_release(uuid),
  app.pdv_coupon_award(jsonb) TO farmaerp_app;
