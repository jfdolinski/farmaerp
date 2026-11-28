-- Up Migration

-- Entrada de mercadoria em fluxo (EN-4): atualização de preços depois do lançamento.
--   * O cadastro do produto ganha a margem (sobre o preço: preço = custo ÷ (1 − margem)) e o custo de
--     referência, os dois digitáveis à mão, da rede com exceção na filial (vale o mais recente).
--   * Depois do lançamento, a nota mostra os produtos cujo custo da entrada ficou diferente do custo
--     que a filial tinha antes dela. Ficam de fora os produtos com PMC na filial.
--   * O preço sugerido usa a margem do cadastro; sem ela, a margem que o preço de hoje dá sobre o
--     custo anterior. A tela pinta de verde o que baixa e de vermelho o que sobe.
--   * O produto com família de preço mostra os relacionados; aplicar leva o mesmo preço a eles
--     (menos os que têm PMC).
--   * Finalizar grava o preço da filial (motivo com a nota), o custo e a margem do cadastro na filial.

-- Margem e custo de referência do produto (histórico; vazio na filial = segue a rede).
CREATE TABLE product_pricing (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  product_id uuid NOT NULL REFERENCES product (id),
  branch_id uuid REFERENCES branch (id),
  margin_percent numeric(5, 2) CONSTRAINT product_pricing_margin_check CHECK (margin_percent >= 0 AND margin_percent < 100),
  reference_cost numeric(19, 6) CONSTRAINT product_pricing_cost_check CHECK (reference_cost >= 0),
  reason text CONSTRAINT product_pricing_reason_check CHECK (btrim(reason) <> '' AND length(reason) <= 200),
  user_id uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX product_pricing_lookup_idx ON product_pricing (product_id, branch_id, created_at DESC, id DESC);
CREATE INDEX product_pricing_economic_group_id_idx ON product_pricing (economic_group_id);
CREATE INDEX product_pricing_branch_id_idx ON product_pricing (branch_id);
CREATE INDEX product_pricing_user_id_idx ON product_pricing (user_id);
CALL app.apply_table_standard('public.product_pricing');
-- O histórico não muda.
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_pricing
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'product_id', 'branch_id', 'margin_percent', 'reference_cost', 'reason', 'user_id', 'deleted_at');
CREATE POLICY product_pricing_select ON product_pricing FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND (branch_id IS NULL OR branch_id = ANY (app.allowed_branch_ids())));
CREATE VIEW v_product_pricing WITH (security_invoker = true) AS SELECT * FROM product_pricing WHERE deleted_at IS NULL;
GRANT SELECT ON product_pricing, v_product_pricing TO farmaerp_app;

-- Atualização de preços de uma nota lançada: feita uma vez (estornada e lançada de novo, refaz).
CREATE TABLE purchase_price_update (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  invoice_id uuid NOT NULL REFERENCES purchase_invoice (id),
  applied integer NOT NULL CONSTRAINT purchase_price_update_applied_check CHECK (applied BETWEEN 0 AND 10000),
  user_id uuid NOT NULL REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX purchase_price_update_invoice_key ON purchase_price_update (invoice_id) WHERE deleted_at IS NULL;
CREATE INDEX purchase_price_update_economic_group_id_idx ON purchase_price_update (economic_group_id);
CREATE INDEX purchase_price_update_branch_id_idx ON purchase_price_update (branch_id);
CREATE INDEX purchase_price_update_user_id_idx ON purchase_price_update (user_id);
CALL app.apply_table_standard('public.purchase_price_update');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_price_update
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'invoice_id', 'applied', 'user_id');
CREATE POLICY purchase_price_update_select ON purchase_price_update FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_purchase_price_update WITH (security_invoker = true) AS SELECT * FROM purchase_price_update WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_price_update, v_purchase_price_update TO farmaerp_app;

-- Estorno do lançamento: a atualização de preços dela pode ser feita de novo no próximo lançamento.
CREATE FUNCTION app.reset_purchase_price_update() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.purchase_price_update u SET deleted_at = pg_catalog.now() WHERE u.invoice_id = NEW.id AND u.deleted_at IS NULL;
  RETURN NULL;
END;
$$;
CREATE TRIGGER reset_purchase_price_update AFTER UPDATE OF status ON purchase_invoice
  FOR EACH ROW WHEN (OLD.status = 'posted' AND NEW.status <> 'posted')
  EXECUTE FUNCTION app.reset_purchase_price_update();
REVOKE ALL ON FUNCTION app.reset_purchase_price_update() FROM PUBLIC;

ALTER TABLE purchase_invoice_audit DROP CONSTRAINT purchase_invoice_audit_kind_check;
ALTER TABLE purchase_invoice_audit ADD CONSTRAINT purchase_invoice_audit_kind_check CHECK (kind IN (
  'linked', 'unlinked', 'batch_added', 'batch_removed', 'cost_released', 'discarded', 'fraction_changed', 'returned', 'arrived',
  'checkin_counted', 'checkin_accepted', 'payable_confirmed', 'prices_updated'
));

-- Margem e custo que valem para o produto na filial (a exceção da filial, senão a da rede).
CREATE FUNCTION app.effective_pricing(p_product_id uuid, p_branch_id uuid, OUT margin_percent numeric, OUT reference_cost numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pp.margin_percent, pp.reference_cost FROM public.product_pricing pp
   WHERE pp.product_id = p_product_id AND (pp.branch_id = p_branch_id OR pp.branch_id IS NULL) AND pp.deleted_at IS NULL
   ORDER BY (pp.branch_id IS NULL), pp.created_at DESC, pp.id DESC
   LIMIT 1
$$;

-- Cadastro: margem e custo da rede (filial vazia) ou da filial. Quem mexe em preço mexe aqui.
CREATE FUNCTION app.set_product_pricing(p_product_id uuid, p_branch_id uuid, p_margin numeric, p_cost numeric, p_reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product public.product := app.lock_product(p_product_id);
  v_id uuid;
BEGIN
  IF NOT app.has_permission('products.price', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'set_product_pricing sem products.price.';
  END IF;
  IF p_branch_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.branch b JOIN public.company c ON c.id = b.company_id
     WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = v_product.economic_group_id
  ) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.' USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  IF p_margin IS NULL AND p_cost IS NULL THEN
    RAISE EXCEPTION 'Informe a margem ou o custo.' USING ERRCODE = 'FA635', DETAIL = 'Margem e custo vazios.';
  END IF;
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  VALUES (v_product.economic_group_id, v_product.id, p_branch_id, p_margin, p_cost, NULLIF(pg_catalog.btrim(p_reason), ''), app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Sugestão de preço: custo ÷ (1 − margem), em centavos.
CREATE FUNCTION app.price_for_margin(p_cost numeric, p_margin numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_cost IS NULL OR p_margin IS NULL OR p_margin >= 100 OR p_margin < 0 OR p_cost <= 0 THEN NULL
              ELSE pg_catalog.round(p_cost / (1 - p_margin / 100), 2) END
$$;

-- Para a tela: os produtos da nota lançada que pedem atualização, com a sugestão e a família.
CREATE FUNCTION app.purchase_price_update(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_branch public.branch;
  v_done public.purchase_price_update;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_branch FROM public.branch b WHERE b.id = v_invoice.branch_id;
  SELECT * INTO v_done FROM public.purchase_price_update u WHERE u.invoice_id = v_invoice.id AND u.deleted_at IS NULL;
  RETURN pg_catalog.jsonb_build_object(
    'posted', v_invoice.status = 'posted',
    'done', CASE WHEN v_done.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'applied', v_done.applied, 'at', v_done.created_at, 'by', (SELECT u.name FROM public.user_account u WHERE u.id = v_done.user_id)) END,
    'can_apply', v_invoice.status = 'posted' AND v_done.id IS NULL AND app.has_permission('products.price', v_invoice.branch_id),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(row_data ORDER BY (row_data ->> 'item_number')::int)
        FROM (
          SELECT pg_catalog.jsonb_build_object(
                   'item_number', it.item_number, 'product_id', p.id, 'product_code', p.code, 'product_name', p.display_name,
                   'entry_cost', pg_catalog.round(pc.entry_cost, 4), 'previous_cost', pg_catalog.round(pc.previous_cost, 4),
                   'current_price', cur.price, 'margin_percent', m.margin_used, 'margin_source', m.source,
                   'suggested_price', app.price_for_margin(pc.entry_cost, m.margin_used),
                   'family', CASE WHEN p.price_family_id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                     'id', g.id, 'name', g.name,
                     'products', COALESCE((
                       SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                'product_id', o.id, 'product_code', o.code, 'product_name', o.display_name,
                                'current_price', app.effective_price_at(o.id, v_branch.id, pg_catalog.now()),
                                'has_pmc', app.effective_pmc(o.id, v_branch.state, v_branch.pmc_region) IS NOT NULL)
                              ORDER BY o.display_name, o.id)
                         FROM public.product o
                        WHERE o.price_family_id = p.price_family_id AND o.id <> p.id AND o.deleted_at IS NULL
                     ), '[]'::jsonb)) END
                 ) AS row_data
            FROM public.purchase_invoice_item it
            JOIN public.product p ON p.id = it.product_id
            JOIN public.product_cost pc ON pc.purchase_invoice_item_id = it.id AND pc.reversal_of IS NULL AND pc.deleted_at IS NULL
                 AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
            LEFT JOIN public.product_group g ON g.id = p.price_family_id
            CROSS JOIN LATERAL (SELECT app.effective_price_at(p.id, v_branch.id, pg_catalog.now()) AS price) cur
            CROSS JOIN LATERAL (
              SELECT COALESCE(ep.margin_percent,
                              CASE WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price
                                   THEN pg_catalog.round((cur.price - pc.previous_cost) * 100 / cur.price, 2) END) AS margin_used,
                     CASE WHEN ep.margin_percent IS NOT NULL THEN 'product'
                          WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price THEN 'current' END AS source
                FROM app.effective_pricing(p.id, v_branch.id) ep
            ) m
           WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL
             -- Só o que mudou de custo; produto com PMC fica de fora.
             AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
             AND app.effective_pmc(p.id, v_branch.state, v_branch.pmc_region) IS NULL
        ) rows
    ), '[]'::jsonb));
END;
$$;

-- Aplica os preços escolhidos ([{product_id, price, family}]): preço da filial com o motivo da nota,
-- a família quando pedido (menos quem tem PMC), e o custo e a margem do cadastro na filial.
CREATE FUNCTION app.apply_purchase_prices(p_invoice_id uuid, p_items jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_branch public.branch;
  v_screen jsonb;
  v_entry jsonb;
  v_row jsonb;
  v_price numeric;
  v_cost numeric;
  v_reason text;
  v_member record;
  v_applied integer := 0;
BEGIN
  IF NOT app.has_permission('products.price', v_invoice.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'apply_purchase_prices sem products.price.';
  END IF;
  IF v_invoice.status <> 'posted' OR EXISTS (
    SELECT 1 FROM public.purchase_price_update u WHERE u.invoice_id = v_invoice.id AND u.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'A atualização de preços desta nota não está disponível.' USING ERRCODE = 'FA636', DETAIL = v_invoice.status;
  END IF;
  IF p_items IS NULL OR pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) > 990 THEN
    RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Lista de preços.';
  END IF;
  SELECT * INTO v_branch FROM public.branch b WHERE b.id = v_invoice.branch_id;
  v_screen := app.purchase_price_update(v_invoice.id) -> 'items';
  v_reason := pg_catalog.format('Entrada NF-e %s série %s', v_invoice.number, v_invoice.series);
  FOR v_entry IN SELECT value FROM pg_catalog.jsonb_array_elements(p_items) LOOP
    -- Só produto que está na tela da nota, com preço positivo de até 2 casas.
    SELECT value INTO v_row FROM pg_catalog.jsonb_array_elements(v_screen) WHERE value ->> 'product_id' = v_entry ->> 'product_id';
    IF v_row IS NULL OR pg_catalog.jsonb_typeof(v_entry -> 'price') <> 'number' THEN
      RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Produto fora da nota ou preço.';
    END IF;
    v_price := (v_entry ->> 'price')::numeric;
    IF v_price <= 0 OR v_price <> pg_catalog.round(v_price, 2) OR v_price > 9999999 THEN
      RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Preço.';
    END IF;
    v_cost := (v_row ->> 'entry_cost')::numeric;
    PERFORM app.set_product_price((v_row ->> 'product_id')::uuid, v_branch.id, v_price, v_reason);
    -- Custo e margem do cadastro na filial: o da entrada e a margem que o preço dá sobre ele.
    INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
    VALUES (v_invoice.economic_group_id, (v_row ->> 'product_id')::uuid, v_branch.id,
            CASE WHEN v_price > v_cost THEN pg_catalog.round((v_price - v_cost) * 100 / v_price, 2) ELSE 0 END,
            v_cost, v_reason, app.current_user_id());
    v_applied := v_applied + 1;
    IF COALESCE((v_entry ->> 'family')::boolean, false) AND v_row -> 'family' IS NOT NULL AND v_row -> 'family' <> 'null'::jsonb THEN
      FOR v_member IN
        SELECT (f ->> 'product_id')::uuid AS product_id FROM pg_catalog.jsonb_array_elements(v_row #> '{family,products}') f
         WHERE NOT (f ->> 'has_pmc')::boolean
           AND app.effective_price_at((f ->> 'product_id')::uuid, v_branch.id, pg_catalog.now()) IS DISTINCT FROM v_price
      LOOP
        PERFORM app.set_product_price(v_member.product_id, v_branch.id, v_price, v_reason || ' (família de preço)');
        v_applied := v_applied + 1;
      END LOOP;
    END IF;
  END LOOP;
  INSERT INTO public.purchase_price_update (economic_group_id, branch_id, invoice_id, applied, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_applied, app.current_user_id());
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'prices_updated',
          pg_catalog.jsonb_build_object('applied', v_applied, 'chosen', pg_catalog.jsonb_array_length(p_items)), app.current_user_id());
  RETURN v_applied;
END;
$$;

-- Cadastro do produto: a margem e o custo da rede, os de cada filial que a pessoa vê e o histórico.
CREATE FUNCTION app.product_pricing(p_product_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product public.product;
BEGIN
  SELECT * INTO v_product FROM public.product p
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group();
  IF v_product.id IS NULL OR NOT (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('products.manage')) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'can_edit', app.has_permission_anywhere('products.price'),
    'network', (SELECT pg_catalog.jsonb_build_object('margin_percent', pp.margin_percent, 'reference_cost', pp.reference_cost)
                  FROM public.product_pricing pp
                 WHERE pp.product_id = v_product.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
                 ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1),
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'branch_id', b.id, 'branch_name', b.name, 'margin_percent', ep.margin_percent, 'reference_cost', ep.reference_cost,
               'own', EXISTS (SELECT 1 FROM public.product_pricing o
                               WHERE o.product_id = v_product.id AND o.branch_id = b.id AND o.deleted_at IS NULL),
               'can_edit', app.has_permission('products.price', b.id))
             ORDER BY b.name, b.id)
        FROM pg_catalog.unnest(app.allowed_branch_ids()) AS allowed(branch_id)
        JOIN public.branch b ON b.id = allowed.branch_id AND b.deleted_at IS NULL
        CROSS JOIN LATERAL app.effective_pricing(v_product.id, b.id) ep
    ), '[]'::jsonb),
    'history', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'created_at', pp.created_at, 'branch_name', b.name, 'margin_percent', pp.margin_percent,
               'reference_cost', pp.reference_cost, 'reason', pp.reason, 'user_name', u.name)
             ORDER BY pp.created_at DESC, pp.id DESC)
        FROM (SELECT * FROM public.product_pricing x
               WHERE x.product_id = v_product.id AND x.deleted_at IS NULL
                 AND (x.branch_id IS NULL OR x.branch_id = ANY (app.allowed_branch_ids()))
               ORDER BY x.created_at DESC, x.id DESC LIMIT 30) pp
        LEFT JOIN public.branch b ON b.id = pp.branch_id
        LEFT JOIN public.user_account u ON u.id = pp.user_id
    ), '[]'::jsonb));
END;
$$;

REVOKE ALL ON FUNCTION
  app.effective_pricing(uuid, uuid),
  app.product_pricing(uuid), app.set_product_pricing(uuid, uuid, numeric, numeric, text), app.price_for_margin(numeric, numeric),
  app.purchase_price_update(uuid), app.apply_purchase_prices(uuid, jsonb)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.product_pricing(uuid),
  app.effective_pricing(uuid, uuid), app.set_product_pricing(uuid, uuid, numeric, numeric, text),
  app.purchase_price_update(uuid), app.apply_purchase_prices(uuid, jsonb)
TO farmaerp_app;
