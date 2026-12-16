-- Up Migration

-- Atualização de preços da entrada em partes. Antes, "Finalizar" fechava a nota inteira; agora cada
-- produto tem a sua decisão: aplicado, descartado ou agendado. O que não foi decidido fica pendente
-- (na própria nota e na tela "Preços pendentes"). Produto com PMC também aparece, com o PMC e o preço
-- fábrica da UF da filial. O agendamento aplica às 0h do dia escolhido, em nome de quem agendou.
-- Notas que já tinham a atualização fechada (purchase_price_update) continuam fechadas.

CREATE TABLE purchase_price_decision (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  invoice_id uuid NOT NULL REFERENCES purchase_invoice (id),
  product_id uuid NOT NULL REFERENCES product (id),
  -- failed: o agendamento não conseguiu aplicar (o produto volta a ficar pendente, com o motivo).
  status text NOT NULL CONSTRAINT purchase_price_decision_status_check CHECK (status IN ('applied', 'discarded', 'scheduled', 'failed')),
  price numeric(12, 2) CONSTRAINT purchase_price_decision_price_check CHECK (price > 0),
  margin_percent numeric(5, 2) CONSTRAINT purchase_price_decision_margin_check CHECK (margin_percent >= 0 AND margin_percent < 100),
  family boolean NOT NULL DEFAULT false,
  close_exceptions boolean NOT NULL DEFAULT false,
  scheduled_for date,
  applied_at timestamptz,
  message text CONSTRAINT purchase_price_decision_message_check CHECK (length(message) <= 300),
  user_id uuid NOT NULL REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT purchase_price_decision_values_check CHECK (status = 'discarded' OR price IS NOT NULL),
  CONSTRAINT purchase_price_decision_schedule_check CHECK (status <> 'scheduled' OR scheduled_for IS NOT NULL)
);
CREATE UNIQUE INDEX purchase_price_decision_item_key ON purchase_price_decision (invoice_id, product_id) WHERE deleted_at IS NULL;
CREATE INDEX purchase_price_decision_due_idx ON purchase_price_decision (scheduled_for) WHERE deleted_at IS NULL AND status = 'scheduled';
CREATE INDEX purchase_price_decision_economic_group_id_idx ON purchase_price_decision (economic_group_id);
CREATE INDEX purchase_price_decision_branch_id_idx ON purchase_price_decision (branch_id);
CREATE INDEX purchase_price_decision_product_id_idx ON purchase_price_decision (product_id);
CREATE INDEX purchase_price_decision_user_id_idx ON purchase_price_decision (user_id);
CALL app.apply_table_standard('public.purchase_price_decision');
-- Os valores escolhidos não mudam; só a situação (agendado → aplicado/falhou) e a exclusão lógica.
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_price_decision
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'invoice_id', 'product_id', 'price', 'margin_percent', 'family', 'close_exceptions',
    'scheduled_for', 'user_id');
CREATE POLICY purchase_price_decision_select ON purchase_price_decision FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_purchase_price_decision WITH (security_invoker = true) AS
  SELECT * FROM purchase_price_decision WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_price_decision, v_purchase_price_decision TO farmaerp_app;

-- Estorno do lançamento: as decisões da nota também caem (a nota lançada de novo começa do zero).
CREATE OR REPLACE FUNCTION app.reset_purchase_price_update() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.purchase_price_update u SET deleted_at = pg_catalog.now() WHERE u.invoice_id = NEW.id AND u.deleted_at IS NULL;
  UPDATE public.purchase_price_decision d SET deleted_at = pg_catalog.now() WHERE d.invoice_id = NEW.id AND d.deleted_at IS NULL;
  RETURN NULL;
END;
$$;

-- Produtos da nota lançada que mudaram de custo, com sugestão, PMC, preço fábrica e família, e a
-- decisão que cada um já tem (ou null). Uso interno: quem chama confere a permissão.
CREATE FUNCTION app.purchase_price_rows(p_invoice_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(row_data ORDER BY (row_data ->> 'item_number')::int), '[]'::jsonb)
    FROM (
      SELECT pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'product_id', p.id, 'product_code', p.code, 'product_name', p.display_name,
               'entry_cost', pg_catalog.round(pc.entry_cost, 4), 'previous_cost', pg_catalog.round(pc.previous_cost, 4),
               'current_price', cur.price, 'network_price', app.network_price(p.id),
               'exceptions', app.price_exceptions(p.id), 'margin_percent', m.margin_used, 'margin_source', m.source,
               'suggested_price', app.price_for_margin(pc.entry_cost, m.margin_used),
               'pmc', app.effective_pmc(p.id, b.state, b.pmc_region),
               'factory_price', app.effective_factory_price(p.id, b.state, b.pmc_region),
               'uses_pmc', p.uses_pmc,
               'decision', (
                 SELECT pg_catalog.jsonb_build_object(
                          'status', d.status, 'price', d.price, 'margin_percent', d.margin_percent, 'scheduled_for', d.scheduled_for,
                          'applied_at', d.applied_at, 'message', d.message, 'at', d.created_at,
                          'by', (SELECT u.name FROM public.user_account u WHERE u.id = d.user_id))
                   FROM public.purchase_price_decision d
                  WHERE d.invoice_id = i.id AND d.product_id = p.id AND d.deleted_at IS NULL),
               'family', CASE WHEN p.price_family_id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'id', g.id, 'name', g.name,
                 'products', COALESCE((
                   SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                            'product_id', o.id, 'product_code', o.code, 'product_name', o.display_name,
                            'current_price', app.effective_price_at(o.id, b.id, pg_catalog.now()),
                            'network_price', app.network_price(o.id), 'exceptions', app.price_exceptions(o.id),
                            'has_pmc', app.effective_pmc(o.id, b.state, b.pmc_region) IS NOT NULL)
                          ORDER BY o.display_name, o.id)
                     FROM public.product o
                    WHERE o.price_family_id = p.price_family_id AND o.id <> p.id AND o.deleted_at IS NULL
                 ), '[]'::jsonb)) END
             ) AS row_data
        FROM public.purchase_invoice i
        JOIN public.branch b ON b.id = i.branch_id
        JOIN public.purchase_invoice_item it ON it.invoice_id = i.id AND it.deleted_at IS NULL
        JOIN public.product p ON p.id = it.product_id
        JOIN public.product_cost pc ON pc.purchase_invoice_item_id = it.id AND pc.reversal_of IS NULL AND pc.deleted_at IS NULL
             AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
        LEFT JOIN public.product_group g ON g.id = p.price_family_id
        CROSS JOIN LATERAL (SELECT app.effective_price_at(p.id, b.id, pg_catalog.now()) AS price) cur
        CROSS JOIN LATERAL (
          SELECT COALESCE(ep.margin_percent,
                          CASE WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price
                               THEN pg_catalog.round((cur.price - pc.previous_cost) * 100 / cur.price, 2) END) AS margin_used,
                 CASE WHEN ep.margin_percent IS NOT NULL THEN 'product'
                      WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price THEN 'current' END AS source
            FROM app.effective_pricing(p.id, b.id) ep
        ) m
       WHERE i.id = p_invoice_id AND i.status = 'posted' AND p.kind = 'resale'
         -- Só o que mudou de custo (produto com PMC também aparece, com o PMC ao lado).
         AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
    ) rows
$$;
REVOKE ALL ON FUNCTION app.purchase_price_rows(uuid) FROM PUBLIC;

-- Tela da nota: os produtos ainda em aberto (sem decisão, agendados ou com falha no agendamento).
CREATE OR REPLACE FUNCTION app.purchase_price_update(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_done public.purchase_price_update;
  v_rows jsonb;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_done FROM public.purchase_price_update u WHERE u.invoice_id = v_invoice.id AND u.deleted_at IS NULL;
  -- Nota fechada no modelo antigo: nada mais em aberto.
  v_rows := CASE WHEN v_done.id IS NULL THEN app.purchase_price_rows(v_invoice.id) ELSE '[]'::jsonb END;
  RETURN pg_catalog.jsonb_build_object(
    'posted', v_invoice.status = 'posted',
    'done', CASE WHEN v_done.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'applied', v_done.applied, 'at', v_done.created_at, 'by', (SELECT u.name FROM public.user_account u WHERE u.id = v_done.user_id)) END,
    -- O preço que a nota atualiza é o da rede: precisa da permissão de preço em todas as filiais.
    'can_apply', v_invoice.status = 'posted' AND v_done.id IS NULL AND app.has_permission('products.price', NULL),
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'applied', (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_array_elements(v_rows) r WHERE r #>> '{decision,status}' = 'applied'),
    'discarded', (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_array_elements(v_rows) r WHERE r #>> '{decision,status}' = 'discarded'),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(r ORDER BY (r ->> 'item_number')::int)
        FROM pg_catalog.jsonb_array_elements(v_rows) r
       WHERE COALESCE(r #>> '{decision,status}', 'failed') IN ('scheduled', 'failed')
    ), '[]'::jsonb));
END;
$$;

-- Aplica um produto (e a família, quando pedida) agora. Uso interno: quem chama confere tudo.
CREATE FUNCTION app.apply_purchase_price_row(p_invoice public.purchase_invoice, p_row jsonb, p_price numeric, p_margin numeric,
                                             p_family boolean, p_close boolean) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_reason text := pg_catalog.format('Entrada NF-e %s série %s', p_invoice.number, p_invoice.series);
  v_cost numeric := (p_row ->> 'entry_cost')::numeric;
  v_target record;
  v_exception record;
  v_applied integer := 0;
BEGIN
  -- O produto da nota e, quando pedido, os da família de preço (menos os que têm PMC).
  FOR v_target IN
    SELECT (p_row ->> 'product_id')::uuid AS product_id, v_reason AS reason, true AS main
    UNION ALL
    SELECT (f ->> 'product_id')::uuid, v_reason || ' (família de preço)', false
      FROM pg_catalog.jsonb_array_elements(p_row #> '{family,products}') f
     WHERE p_family AND p_row -> 'family' IS NOT NULL AND p_row -> 'family' <> 'null'::jsonb
       AND NOT (f ->> 'has_pmc')::boolean
  LOOP
    IF v_target.main OR app.network_price(v_target.product_id) IS DISTINCT FROM p_price THEN
      PERFORM app.set_product_price(v_target.product_id, NULL, p_price, v_target.reason);
      v_applied := v_applied + 1;
    END IF;
    IF p_close THEN
      FOR v_exception IN
        SELECT (e ->> 'branch_id')::uuid AS branch_id FROM pg_catalog.jsonb_array_elements(app.price_exceptions(v_target.product_id)) e
      LOOP
        PERFORM app.set_product_price(v_target.product_id, v_exception.branch_id, NULL, v_target.reason || ': preço específico encerrado');
      END LOOP;
    END IF;
  END LOOP;
  -- Custo e margem do cadastro na filial: o custo da entrada e a margem escolhida (ou a que o preço dá).
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  VALUES (p_invoice.economic_group_id, (p_row ->> 'product_id')::uuid, p_invoice.branch_id,
          COALESCE(p_margin, CASE WHEN p_price > v_cost THEN pg_catalog.round((p_price - v_cost) * 100 / p_price, 2) ELSE 0 END),
          v_cost, v_reason, app.current_user_id());
  RETURN v_applied;
END;
$$;
REVOKE ALL ON FUNCTION app.apply_purchase_price_row(public.purchase_invoice, jsonb, numeric, numeric, boolean, boolean) FROM PUBLIC;

-- Aplica (ou agenda, com p_schedule) só os produtos enviados; os outros continuam pendentes.
-- p_items: [{product_id, price, margin?, family, close_exceptions}]. Devolve {applied, scheduled}.
DROP FUNCTION app.apply_purchase_prices(uuid, jsonb);
CREATE FUNCTION app.apply_purchase_prices(p_invoice_id uuid, p_items jsonb, p_schedule date DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_rows jsonb;
  v_entry jsonb;
  v_row jsonb;
  v_price numeric;
  v_margin numeric;
  v_family boolean;
  v_close boolean;
  v_applied integer := 0;
  v_scheduled integer := 0;
BEGIN
  IF NOT app.has_permission('products.price', NULL) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'apply_purchase_prices sem products.price na rede.';
  END IF;
  IF v_invoice.status <> 'posted' OR EXISTS (
    SELECT 1 FROM public.purchase_price_update u WHERE u.invoice_id = v_invoice.id AND u.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'A atualização de preços desta nota não está disponível.' USING ERRCODE = 'FA636', DETAIL = v_invoice.status;
  END IF;
  IF p_items IS NULL OR pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) NOT BETWEEN 1 AND 990
     OR (p_schedule IS NOT NULL AND (p_schedule <= v_today OR p_schedule > v_today + 366)) THEN
    RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Lista de preços ou data do agendamento.';
  END IF;
  v_rows := app.purchase_price_rows(v_invoice.id);
  FOR v_entry IN SELECT value FROM pg_catalog.jsonb_array_elements(p_items) LOOP
    -- Só produto da nota ainda em aberto, com preço positivo de até 2 casas e margem de 0 a 99,99.
    v_row := NULL;
    SELECT value INTO v_row FROM pg_catalog.jsonb_array_elements(v_rows)
     WHERE value ->> 'product_id' = v_entry ->> 'product_id' AND COALESCE(value #>> '{decision,status}', 'failed') = 'failed';
    IF v_row IS NULL OR pg_catalog.jsonb_typeof(v_entry -> 'price') <> 'number'
       OR pg_catalog.jsonb_typeof(COALESCE(v_entry -> 'margin', 'null'::jsonb)) NOT IN ('number', 'null')
       OR pg_catalog.jsonb_typeof(COALESCE(v_entry -> 'close_exceptions', 'false'::jsonb)) <> 'boolean'
       OR pg_catalog.jsonb_typeof(COALESCE(v_entry -> 'family', 'false'::jsonb)) <> 'boolean' THEN
      RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Produto fora da nota ou já decidido, preço ou escolha.';
    END IF;
    v_price := (v_entry ->> 'price')::numeric;
    v_margin := (v_entry ->> 'margin')::numeric;
    IF v_price <= 0 OR v_price <> pg_catalog.round(v_price, 2) OR v_price > 9999999
       OR (v_margin IS NOT NULL AND (v_margin < 0 OR v_margin >= 100 OR v_margin <> pg_catalog.round(v_margin, 2))) THEN
      RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Preço ou margem.';
    END IF;
    v_family := COALESCE((v_entry ->> 'family')::boolean, false);
    v_close := COALESCE((v_entry ->> 'close_exceptions')::boolean, false);
    -- A falha anterior do agendamento sai (fica no histórico) e entra a decisão nova.
    UPDATE public.purchase_price_decision d SET deleted_at = pg_catalog.now()
     WHERE d.invoice_id = v_invoice.id AND d.product_id = (v_row ->> 'product_id')::uuid AND d.deleted_at IS NULL;
    IF p_schedule IS NULL THEN
      v_applied := v_applied + app.apply_purchase_price_row(v_invoice, v_row, v_price, v_margin, v_family, v_close);
    ELSE
      v_scheduled := v_scheduled + 1;
    END IF;
    INSERT INTO public.purchase_price_decision (
      economic_group_id, branch_id, invoice_id, product_id, status, price, margin_percent, family, close_exceptions,
      scheduled_for, applied_at, user_id)
    VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, (v_row ->> 'product_id')::uuid,
            CASE WHEN p_schedule IS NULL THEN 'applied' ELSE 'scheduled' END, v_price, v_margin, v_family, v_close,
            p_schedule, CASE WHEN p_schedule IS NULL THEN pg_catalog.now() END, app.current_user_id());
  END LOOP;
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'prices_updated',
          pg_catalog.jsonb_build_object('applied', v_applied, 'chosen', pg_catalog.jsonb_array_length(p_items),
                                        'scheduled_for', p_schedule), app.current_user_id());
  RETURN pg_catalog.jsonb_build_object('applied', v_applied, 'scheduled', v_scheduled);
END;
$$;

-- Descarta produtos da atualização: saem das pendências sem mudar preço.
CREATE FUNCTION app.discard_purchase_prices(p_invoice_id uuid, p_product_ids uuid[]) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_rows jsonb;
  v_product uuid;
  v_count integer := 0;
BEGIN
  IF NOT app.has_permission('products.price', NULL) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'discard_purchase_prices sem products.price na rede.';
  END IF;
  IF v_invoice.status <> 'posted' OR EXISTS (
    SELECT 1 FROM public.purchase_price_update u WHERE u.invoice_id = v_invoice.id AND u.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'A atualização de preços desta nota não está disponível.' USING ERRCODE = 'FA636', DETAIL = v_invoice.status;
  END IF;
  IF p_product_ids IS NULL OR pg_catalog.cardinality(p_product_ids) NOT BETWEEN 1 AND 990 THEN
    RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Lista de produtos.';
  END IF;
  v_rows := app.purchase_price_rows(v_invoice.id);
  FOREACH v_product IN ARRAY p_product_ids LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_rows) r
                    WHERE r ->> 'product_id' = v_product::text AND COALESCE(r #>> '{decision,status}', 'failed') = 'failed') THEN
      RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Produto fora da nota ou já decidido.';
    END IF;
    UPDATE public.purchase_price_decision d SET deleted_at = pg_catalog.now()
     WHERE d.invoice_id = v_invoice.id AND d.product_id = v_product AND d.deleted_at IS NULL;
    INSERT INTO public.purchase_price_decision (economic_group_id, branch_id, invoice_id, product_id, status, user_id)
    VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_product, 'discarded', app.current_user_id());
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END;
$$;

-- Cancela o agendamento de um produto: ele volta a ficar pendente.
CREATE FUNCTION app.cancel_purchase_price_schedule(p_invoice_id uuid, p_product_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
BEGIN
  IF NOT app.has_permission('products.price', NULL) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'cancel_purchase_price_schedule sem products.price.';
  END IF;
  UPDATE public.purchase_price_decision d SET deleted_at = pg_catalog.now()
   WHERE d.invoice_id = v_invoice.id AND d.product_id = p_product_id AND d.status = 'scheduled' AND d.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006',
      DETAIL = pg_catalog.format('Agendamento do produto %s na nota %s.', p_product_id, p_invoice_id);
  END IF;
END;
$$;

-- Preços pendentes de todas as notas lançadas que o usuário vê: de cada produto, só a nota mais
-- recente (a pendência antiga do mesmo produto ficou para trás), se ainda estiver em aberto. Últimos 180 dias.
CREATE FUNCTION app.pending_purchase_prices() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'can_apply', app.has_permission('products.price', NULL),
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'items', COALESCE(pg_catalog.jsonb_agg(latest.item ORDER BY latest.issued_at DESC, latest.item ->> 'product_name'), '[]'::jsonb))
    FROM (
      SELECT DISTINCT ON (r ->> 'product_id')
             r || pg_catalog.jsonb_build_object(
               'invoice_id', i.id, 'invoice_number', i.number, 'invoice_series', i.series, 'issued_at', i.issued_at,
               'supplier_name', i.emitter_name, 'branch_id', b.id, 'branch_name', b.name) AS item,
             i.issued_at
        FROM public.purchase_invoice i
        JOIN public.branch b ON b.id = i.branch_id
        CROSS JOIN LATERAL pg_catalog.jsonb_array_elements(app.purchase_price_rows(i.id)) r
       WHERE i.economic_group_id = app.current_user_group() AND i.deleted_at IS NULL AND i.status = 'posted'
         AND i.issued_at >= pg_catalog.now() - interval '180 days'
         AND (app.has_permission('purchases.view', i.branch_id) OR app.has_permission('purchases.manage', i.branch_id))
         AND NOT EXISTS (SELECT 1 FROM public.purchase_price_update u WHERE u.invoice_id = i.id AND u.deleted_at IS NULL)
       ORDER BY r ->> 'product_id', i.issued_at DESC, i.id DESC
    ) latest
   -- A nota mais recente decide: já aplicado ou descartado nela, a pendência antiga não volta.
   WHERE COALESCE(latest.item #>> '{decision,status}', 'failed') IN ('scheduled', 'failed')
$$;

-- Rotina dos agendamentos: aplica, em nome de quem agendou, o que vence até p_today (0h de Brasília).
CREATE FUNCTION app.require_price_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'prices' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Função da rotina de preços agendados chamada fora dela.';
  END IF;
END;
$$;

CREATE FUNCTION app.apply_scheduled_purchase_prices(p_today date) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_decision public.purchase_price_decision;
  v_invoice public.purchase_invoice;
  v_row jsonb;
  v_done integer := 0;
BEGIN
  PERFORM app.require_price_worker();
  FOR v_decision IN
    SELECT * FROM public.purchase_price_decision d
     WHERE d.status = 'scheduled' AND d.deleted_at IS NULL AND d.scheduled_for <= p_today
     ORDER BY d.scheduled_for, d.created_at, d.id
     FOR UPDATE SKIP LOCKED
  LOOP
    -- Cada agendamento roda com o usuário que agendou (as permissões dele valem na hora).
    PERFORM pg_catalog.set_config('app.user_id', v_decision.user_id::text, true);
    BEGIN
      SELECT * INTO v_invoice FROM public.purchase_invoice i WHERE i.id = v_decision.invoice_id AND i.deleted_at IS NULL;
      IF v_invoice.id IS NULL OR v_invoice.status <> 'posted' OR NOT app.has_permission('products.price', NULL) THEN
        RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Agendamento sem nota lançada ou sem permissão.';
      END IF;
      SELECT value INTO v_row FROM pg_catalog.jsonb_array_elements(app.purchase_price_rows(v_invoice.id))
       WHERE value ->> 'product_id' = v_decision.product_id::text;
      IF v_row IS NULL THEN
        RAISE EXCEPTION 'A atualização de preços desta nota não está disponível.' USING ERRCODE = 'FA636', DETAIL = 'Produto fora da nota.';
      END IF;
      PERFORM app.apply_purchase_price_row(v_invoice, v_row, v_decision.price, v_decision.margin_percent,
                                           v_decision.family, v_decision.close_exceptions);
      UPDATE public.purchase_price_decision SET status = 'applied', applied_at = pg_catalog.now() WHERE id = v_decision.id;
      v_done := v_done + 1;
    EXCEPTION WHEN OTHERS THEN
      -- Sem dado pessoal: a mensagem é a do catálogo de erros.
      UPDATE public.purchase_price_decision SET status = 'failed', message = pg_catalog.left(SQLERRM, 300) WHERE id = v_decision.id;
    END;
    PERFORM pg_catalog.set_config('app.user_id', '', true);
  END LOOP;
  RETURN v_done;
END;
$$;

REVOKE ALL ON FUNCTION app.purchase_price_update(uuid), app.apply_purchase_prices(uuid, jsonb, date),
  app.discard_purchase_prices(uuid, uuid[]), app.cancel_purchase_price_schedule(uuid, uuid), app.pending_purchase_prices(),
  app.require_price_worker(), app.apply_scheduled_purchase_prices(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_price_update(uuid), app.apply_purchase_prices(uuid, jsonb, date),
  app.discard_purchase_prices(uuid, uuid[]), app.cancel_purchase_price_schedule(uuid, uuid), app.pending_purchase_prices(),
  app.apply_scheduled_purchase_prices(date) TO farmaerp_app;
