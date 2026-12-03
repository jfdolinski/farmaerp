-- Up Migration

-- Comissões (Etapa 6, entrega 1): extrato venda a venda de cada vendedor.
--   Quanto: o percentual do tipo "Comissão" do motor de regras que valia para o produto na filial,
--   na hora da venda (pelo grupo de comissão do produto ou por qualquer outro nível do motor).
--   Sobre o quê: o valor pago do item, depois dos descontos (sale_item.total).
--   Quando: na venda, seja qual for a forma de pagamento (crediário também).
--   De quem: o vendedor do item (quem atendeu); item sem vendedor ou sem regra não gera comissão.
--   Devolução: desconta na proporção do valor devolvido. Venda cancelada: desconta o que restava.
-- O extrato é um razão: cada linha é imutável, e o que muda a comissão é sempre uma linha nova.

INSERT INTO permission (code, module, name) VALUES
  ('commissions.view', 'Vendas', 'Ver as comissões dos vendedores');

CREATE TABLE commission_entry (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  seller_id uuid NOT NULL REFERENCES user_account (id),
  kind text NOT NULL CONSTRAINT commission_entry_kind_check CHECK (kind IN ('sale', 'return', 'cancel')),
  sale_id uuid NOT NULL REFERENCES sale (id),
  sale_item_id uuid NOT NULL REFERENCES sale_item (id),
  sale_return_item_id uuid REFERENCES sale_return_item (id),
  product_id uuid NOT NULL REFERENCES product (id),
  -- Hora da venda, da devolução ou do cancelamento (não a hora em que chegou à central).
  occurred_at timestamptz NOT NULL,
  -- Valor pago do item; negativo na devolução e no cancelamento.
  base_amount numeric(12, 2) NOT NULL,
  rate numeric(12, 4) NOT NULL CONSTRAINT commission_entry_rate_check CHECK (rate BETWEEN 0 AND 100),
  -- A regra do motor que deu o percentual, para explicar o valor.
  rule_id uuid REFERENCES product_rule (id),
  amount numeric(12, 2) NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT commission_entry_sign_check CHECK (
    CASE WHEN kind = 'sale' THEN base_amount >= 0 AND amount >= 0 ELSE base_amount <= 0 AND amount <= 0 END
  ),
  CONSTRAINT commission_entry_return_check CHECK ((kind = 'return') = (sale_return_item_id IS NOT NULL))
);
-- Uma linha por item vendido, uma por item devolvido e um cancelamento por item.
CREATE UNIQUE INDEX commission_entry_sale_key ON commission_entry (sale_item_id) WHERE kind = 'sale' AND deleted_at IS NULL;
CREATE UNIQUE INDEX commission_entry_return_key ON commission_entry (sale_return_item_id) WHERE kind = 'return' AND deleted_at IS NULL;
CREATE UNIQUE INDEX commission_entry_cancel_key ON commission_entry (sale_item_id) WHERE kind = 'cancel' AND deleted_at IS NULL;
CREATE INDEX commission_entry_group_idx ON commission_entry (economic_group_id, occurred_at);
CREATE INDEX commission_entry_seller_idx ON commission_entry (seller_id, occurred_at);
CREATE INDEX commission_entry_branch_idx ON commission_entry (branch_id, occurred_at);
CREATE INDEX commission_entry_sale_idx ON commission_entry (sale_id);
CREATE INDEX commission_entry_sale_item_idx ON commission_entry (sale_item_id);
CREATE INDEX commission_entry_product_idx ON commission_entry (product_id);
CREATE INDEX commission_entry_rule_idx ON commission_entry (rule_id);
CALL app.apply_table_standard('public.commission_entry');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON commission_entry
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'seller_id', 'kind', 'sale_id', 'sale_item_id', 'sale_return_item_id',
    'product_id', 'occurred_at', 'base_amount', 'rate', 'rule_id', 'amount'
  );
-- Pela tabela, cada um vê as filiais permitidas; as telas usam as funções abaixo, que conferem a permissão.
CREATE POLICY commission_entry_select ON commission_entry FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.permitted_branch_ids('commissions.view'))::uuid[]));
CREATE VIEW v_commission_entry WITH (security_invoker = true) AS SELECT * FROM commission_entry WHERE deleted_at IS NULL;
GRANT SELECT ON commission_entry, v_commission_entry TO farmaerp_app;

-- Item vendido: grava a comissão do vendedor, com o percentual que valia na hora da venda.
CREATE FUNCTION app.commission_on_sale_item() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale public.sale;
  v_seller uuid;
  v_rule record;
BEGIN
  SELECT * INTO v_sale FROM public.sale s WHERE s.id = NEW.sale_id;
  v_seller := COALESCE(NEW.seller_id, v_sale.seller_id);
  IF v_seller IS NULL OR v_sale.canceled_at IS NOT NULL OR NEW.deleted_at IS NOT NULL THEN
    RETURN NULL;
  END IF;
  SELECT r.rule_id, r.value INTO v_rule
    FROM app.resolve_product_rule('commission', NEW.product_id, v_sale.branch_id, v_sale.sold_at) r;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.commission_entry (
    economic_group_id, branch_id, seller_id, kind, sale_id, sale_item_id, product_id, occurred_at,
    base_amount, rate, rule_id, amount
  ) VALUES (
    NEW.economic_group_id, v_sale.branch_id, v_seller, 'sale', NEW.sale_id, NEW.id, NEW.product_id, v_sale.sold_at,
    NEW.total, v_rule.value, v_rule.rule_id, pg_catalog.round(NEW.total * v_rule.value / 100, 2)
  );
  RETURN NULL;
END;
$$;
CREATE TRIGGER commission_on_sale_item AFTER INSERT ON sale_item
  FOR EACH ROW EXECUTE FUNCTION app.commission_on_sale_item();

-- Item devolvido: desconta a comissão na proporção do valor devolvido, nunca além do que restava.
CREATE FUNCTION app.commission_record_return(p_item public.sale_return_item) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_earned public.commission_entry;
  v_left_base numeric;
  v_left_amount numeric;
  v_base numeric;
  v_amount numeric;
  v_at timestamptz;
BEGIN
  SELECT * INTO v_earned FROM public.commission_entry e
   WHERE e.sale_item_id = p_item.sale_item_id AND e.kind = 'sale' AND e.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND OR p_item.deleted_at IS NOT NULL THEN
    RETURN;
  END IF;
  SELECT COALESCE(pg_catalog.sum(e.base_amount), 0), COALESCE(pg_catalog.sum(e.amount), 0)
    INTO v_left_base, v_left_amount
    FROM public.commission_entry e WHERE e.sale_item_id = p_item.sale_item_id AND e.deleted_at IS NULL;
  v_base := LEAST(p_item.amount, v_left_base);
  IF v_base <= 0 THEN
    RETURN;
  END IF;
  -- Devolveu tudo o que restava: zera, sem sobra de arredondamento.
  v_amount := CASE WHEN v_base = v_left_base THEN v_left_amount
                   ELSE LEAST(pg_catalog.round(v_base * v_earned.rate / 100, 2), v_left_amount) END;
  SELECT r.returned_at INTO v_at FROM public.sale_return r WHERE r.id = p_item.sale_return_id;
  INSERT INTO public.commission_entry (
    economic_group_id, branch_id, seller_id, kind, sale_id, sale_item_id, sale_return_item_id, product_id,
    occurred_at, base_amount, rate, rule_id, amount
  ) VALUES (
    v_earned.economic_group_id, v_earned.branch_id, v_earned.seller_id, 'return', v_earned.sale_id, v_earned.sale_item_id,
    p_item.id, v_earned.product_id, v_at, -v_base, v_earned.rate, v_earned.rule_id, -v_amount
  );
END;
$$;

CREATE FUNCTION app.commission_on_return_item() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.commission_record_return(NEW);
  RETURN NULL;
END;
$$;
CREATE TRIGGER commission_on_return_item AFTER INSERT ON sale_return_item
  FOR EACH ROW EXECUTE FUNCTION app.commission_on_return_item();

-- Venda cancelada: desconta, item a item, o que ainda restava de comissão.
CREATE FUNCTION app.commission_on_sale_cancel() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.commission_entry (
    economic_group_id, branch_id, seller_id, kind, sale_id, sale_item_id, product_id, occurred_at,
    base_amount, rate, rule_id, amount
  )
  SELECT earned.economic_group_id, earned.branch_id, earned.seller_id, 'cancel', earned.sale_id, earned.sale_item_id,
         earned.product_id, NEW.canceled_at, -rest.base_amount, earned.rate, earned.rule_id, -rest.amount
    FROM public.commission_entry earned
    CROSS JOIN LATERAL (
      SELECT pg_catalog.sum(e.base_amount) AS base_amount, pg_catalog.sum(e.amount) AS amount
        FROM public.commission_entry e WHERE e.sale_item_id = earned.sale_item_id AND e.deleted_at IS NULL
    ) rest
   WHERE earned.sale_id = NEW.id AND earned.kind = 'sale' AND earned.deleted_at IS NULL
     AND (rest.base_amount > 0 OR rest.amount > 0);
  RETURN NULL;
END;
$$;
CREATE TRIGGER commission_on_sale_cancel AFTER UPDATE OF canceled_at ON sale
  FOR EACH ROW WHEN (OLD.canceled_at IS NULL AND NEW.canceled_at IS NOT NULL)
  EXECUTE FUNCTION app.commission_on_sale_cancel();

-- Vendas que já existem: a comissão delas com a regra que valia na hora de cada uma, e depois as
-- devoluções, na ordem em que aconteceram. Venda cancelada não entra.
INSERT INTO commission_entry (
  economic_group_id, branch_id, seller_id, kind, sale_id, sale_item_id, product_id, occurred_at,
  base_amount, rate, rule_id, amount
)
SELECT i.economic_group_id, s.branch_id, COALESCE(i.seller_id, s.seller_id), 'sale', s.id, i.id, i.product_id, s.sold_at,
       i.total, r.value, r.rule_id, round(i.total * r.value / 100, 2)
  FROM sale_item i
  JOIN sale s ON s.id = i.sale_id
  CROSS JOIN LATERAL app.resolve_product_rule('commission', i.product_id, s.branch_id, s.sold_at) r
 WHERE s.canceled_at IS NULL AND s.deleted_at IS NULL AND i.deleted_at IS NULL
   AND COALESCE(i.seller_id, s.seller_id) IS NOT NULL;

DO $$
DECLARE
  v_item public.sale_return_item;
BEGIN
  FOR v_item IN
    SELECT ri.* FROM public.sale_return_item ri JOIN public.sale_return r ON r.id = ri.sale_return_id
     WHERE ri.deleted_at IS NULL AND r.deleted_at IS NULL
     ORDER BY r.returned_at, ri.id
  LOOP
    PERFORM app.commission_record_return(v_item);
  END LOOP;
END;
$$;

-- Período das telas: datas de Brasília, no máximo 366 dias.
CREATE FUNCTION app.commission_period(p_from date, p_to date, OUT starts timestamptz, OUT ends timestamptz)
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
BEGIN
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Período das comissões.';
  END IF;
  starts := p_from::timestamp AT TIME ZONE 'America/Sao_Paulo';
  ends := (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
END;
$$;

-- Filiais em que quem chama vê a comissão de todos (commissions.view).
CREATE FUNCTION app.commission_branches() RETURNS uuid[]
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('commissions.view', b)), '{}')
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
$$;

-- Resumo do período, por vendedor. Quem tem commissions.view vê todos os vendedores das filiais
-- em que tem a permissão; quem não tem vê só a própria comissão. p_filters: branch, seller.
CREATE FUNCTION app.commission_summary(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_me uuid := app.current_user_id();
  v_branches uuid[] := app.commission_branches();
  v_period record;
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_branch uuid;
  f_seller uuid;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_seller := NULLIF(f ->> 'seller', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das comissões.';
  END;
  SELECT * INTO v_period FROM app.commission_period(p_from, p_to);

  RETURN (
    WITH rows AS (
      SELECT e.seller_id,
             pg_catalog.sum(e.base_amount) FILTER (WHERE e.kind = 'sale') AS sold,
             pg_catalog.sum(e.base_amount) FILTER (WHERE e.kind <> 'sale') AS returned,
             pg_catalog.sum(e.amount) AS commission,
             pg_catalog.count(DISTINCT e.sale_id) FILTER (WHERE e.kind = 'sale') AS sales
        FROM public.commission_entry e
       WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL
         AND e.occurred_at >= v_period.starts AND e.occurred_at < v_period.ends
         AND (e.branch_id = ANY (v_branches) OR e.seller_id = v_me)
         AND (f_branch IS NULL OR e.branch_id = f_branch)
         AND (f_seller IS NULL OR e.seller_id = f_seller)
       GROUP BY e.seller_id
    )
    SELECT pg_catalog.jsonb_build_object(
      'from', p_from, 'to', p_to,
      'view_all', pg_catalog.cardinality(v_branches) > 0,
      'sellers', COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'seller_id', r.seller_id, 'code', u.code, 'name', u.name,
        'sold', COALESCE(r.sold, 0), 'returned', -COALESCE(r.returned, 0),
        'commission', r.commission, 'sales', r.sales
      ) ORDER BY r.commission DESC, u.name, r.seller_id), '[]'::jsonb),
      'total', pg_catalog.jsonb_build_object(
        'sold', COALESCE(pg_catalog.sum(r.sold), 0), 'returned', -COALESCE(pg_catalog.sum(r.returned), 0),
        'commission', COALESCE(pg_catalog.sum(r.commission), 0)
      )
    )
    FROM rows r JOIN public.user_account u ON u.id = r.seller_id
  );
END;
$$;
GRANT EXECUTE ON FUNCTION app.commission_summary(date, date, jsonb) TO farmaerp_app;

-- Extrato de um vendedor no período, linha a linha (as 2.000 mais recentes; o total é do período
-- inteiro). Mesma regra de quem vê do resumo. p_filters: branch.
CREATE FUNCTION app.commission_statement(p_seller_id uuid, p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_me uuid := app.current_user_id();
  v_branches uuid[] := app.commission_branches();
  v_period record;
  v_seller public.user_account;
  f_branch uuid;
  v_limit CONSTANT integer := 2000;
BEGIN
  BEGIN
    f_branch := NULLIF(COALESCE(p_filters, '{}'::jsonb) ->> 'branch', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das comissões.';
  END;
  SELECT * INTO v_period FROM app.commission_period(p_from, p_to);
  SELECT * INTO v_seller FROM public.user_account u
   WHERE u.id = p_seller_id AND u.economic_group_id = v_group AND u.deleted_at IS NULL;
  -- Sem a permissão em filial nenhuma, só o próprio extrato existe.
  IF NOT FOUND OR (pg_catalog.cardinality(v_branches) = 0 AND p_seller_id IS DISTINCT FROM v_me) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('user_account %s.', p_seller_id);
  END IF;

  RETURN (
    WITH visible AS (
      SELECT e.* FROM public.commission_entry e
       WHERE e.seller_id = p_seller_id AND e.economic_group_id = v_group AND e.deleted_at IS NULL
         AND e.occurred_at >= v_period.starts AND e.occurred_at < v_period.ends
         AND (e.branch_id = ANY (v_branches) OR e.seller_id = v_me)
         AND (f_branch IS NULL OR e.branch_id = f_branch)
    ), page AS (
      SELECT * FROM visible ORDER BY occurred_at DESC, id DESC LIMIT v_limit
    )
    SELECT pg_catalog.jsonb_build_object(
      'from', p_from, 'to', p_to,
      'seller', pg_catalog.jsonb_build_object('id', v_seller.id, 'code', v_seller.code, 'name', v_seller.name),
      'total', (SELECT pg_catalog.jsonb_build_object(
        'sold', COALESCE(pg_catalog.sum(v.base_amount) FILTER (WHERE v.kind = 'sale'), 0),
        'returned', -COALESCE(pg_catalog.sum(v.base_amount) FILTER (WHERE v.kind <> 'sale'), 0),
        'commission', COALESCE(pg_catalog.sum(v.amount), 0),
        'entries', pg_catalog.count(*)) FROM visible v),
      'truncated', (SELECT pg_catalog.count(*) > v_limit FROM visible),
      'entries', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', e.id, 'kind', e.kind, 'occurred_at', e.occurred_at,
        'sale_id', e.sale_id, 'sale_code', s.code, 'branch_id', e.branch_id, 'branch_name', b.name,
        'product_code', p.code, 'product_name', p.display_name,
        'base_amount', e.base_amount, 'rate', e.rate, 'amount', e.amount,
        'rule_level', r.level, 'rule_target', CASE WHEN r.id IS NOT NULL THEN app.rule_target_name(r) END
      ) ORDER BY e.occurred_at DESC, e.id DESC)
        FROM page e
        JOIN public.sale s ON s.id = e.sale_id
        JOIN public.branch b ON b.id = e.branch_id
        JOIN public.product p ON p.id = e.product_id
        LEFT JOIN public.product_rule r ON r.id = e.rule_id), '[]'::jsonb)
    )
  );
END;
$$;
GRANT EXECUTE ON FUNCTION app.commission_statement(uuid, date, date, jsonb) TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
