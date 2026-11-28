-- Up Migration

-- Entrada de mercadoria em fluxo (EN-2): o check-in da nota com a conferência cega.
--   * A conferência só abre para a nota pronta: em conferência, com todos os itens ligados, sem
--     cancelamento do emitente e confirmada pela Sefaz (ou sem a confirmação exigida, fora da produção).
--   * Quem confere vê os itens sem a quantidade da nota e digita o que contou (na unidade da nota).
--   * Tudo bateu: check-in feito. Não bateu: a tela diz só quais itens divergiram, e a pessoa pode
--     contar de novo (cada contagem fica guardada).
--   * Quem tem a permissão aceita a divergência com o motivo: a nota fica como "entrada com erro", o
--     estoque entra pela quantidade contada (o custo por unidade continua o da nota) e a falta vira
--     devolução ao fornecedor pendente (sem movimentar estoque: a mercadoria nunca entrou).
--   * A nota só é lançada depois do check-in feito ou da divergência aceita.

INSERT INTO permission (code, module, name) VALUES
  ('purchases.checkin', 'Compras', 'Fazer a conferência (check-in) das notas de entrada'),
  ('purchases.checkin_accept', 'Compras', 'Aceitar a divergência da conferência da entrada');

CREATE TABLE purchase_checkin (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  invoice_id uuid NOT NULL REFERENCES purchase_invoice (id),
  -- divergent: a última contagem não bateu; done: bateu; accepted: divergência aceita (entrada com erro).
  status text NOT NULL CONSTRAINT purchase_checkin_status_check CHECK (status IN ('divergent', 'done', 'accepted')),
  attempts smallint NOT NULL DEFAULT 1 CONSTRAINT purchase_checkin_attempts_check CHECK (attempts BETWEEN 1 AND 99),
  counted_by uuid NOT NULL REFERENCES user_account (id),
  counted_at timestamptz NOT NULL DEFAULT now(),
  accepted_by uuid REFERENCES user_account (id),
  accepted_at timestamptz,
  accept_reason text CONSTRAINT purchase_checkin_reason_check CHECK (btrim(accept_reason) <> '' AND length(accept_reason) <= 500),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT purchase_checkin_accepted_check CHECK (
    (status = 'accepted') = (accepted_at IS NOT NULL) AND (accepted_at IS NULL) = (accepted_by IS NULL)
    AND (accepted_at IS NULL) = (accept_reason IS NULL))
);
CREATE UNIQUE INDEX purchase_checkin_invoice_key ON purchase_checkin (invoice_id) WHERE deleted_at IS NULL;
CREATE INDEX purchase_checkin_economic_group_id_idx ON purchase_checkin (economic_group_id);
CREATE INDEX purchase_checkin_branch_id_idx ON purchase_checkin (branch_id);
CREATE INDEX purchase_checkin_counted_by_idx ON purchase_checkin (counted_by);
CREATE INDEX purchase_checkin_accepted_by_idx ON purchase_checkin (accepted_by);
CALL app.apply_table_standard('public.purchase_checkin');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_checkin
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'invoice_id');
CREATE POLICY purchase_checkin_select ON purchase_checkin FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_purchase_checkin WITH (security_invoker = true) AS SELECT * FROM purchase_checkin WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_checkin, v_purchase_checkin TO farmaerp_app;

-- Cada contagem de cada item (a última vale). A quantidade da nota fica junto para a comparação.
CREATE TABLE purchase_checkin_count (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  checkin_id uuid NOT NULL REFERENCES purchase_checkin (id),
  item_id uuid NOT NULL REFERENCES purchase_invoice_item (id),
  attempt smallint NOT NULL CONSTRAINT purchase_checkin_count_attempt_check CHECK (attempt BETWEEN 1 AND 99),
  invoice_quantity numeric(15, 4) NOT NULL CONSTRAINT purchase_checkin_count_invoice_check CHECK (invoice_quantity > 0),
  counted_quantity numeric(15, 4) NOT NULL CONSTRAINT purchase_checkin_count_counted_check CHECK (counted_quantity BETWEEN 0 AND 99999999),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX purchase_checkin_count_key ON purchase_checkin_count (checkin_id, item_id, attempt) WHERE deleted_at IS NULL;
CREATE INDEX purchase_checkin_count_economic_group_id_idx ON purchase_checkin_count (economic_group_id);
CREATE INDEX purchase_checkin_count_branch_id_idx ON purchase_checkin_count (branch_id);
CREATE INDEX purchase_checkin_count_item_id_idx ON purchase_checkin_count (item_id);
CALL app.apply_table_standard('public.purchase_checkin_count');
-- A contagem não muda depois de gravada.
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_checkin_count
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'checkin_id', 'item_id', 'attempt', 'invoice_quantity', 'counted_quantity', 'deleted_at');
CREATE POLICY purchase_checkin_count_select ON purchase_checkin_count FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_purchase_checkin_count WITH (security_invoker = true) AS SELECT * FROM purchase_checkin_count WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_checkin_count, v_purchase_checkin_count TO farmaerp_app;

-- Falta da conferência aceita: devolução ao fornecedor pendente, sem estoque (a NF-e de devolução
-- dessa falta é emitida depois).
CREATE TABLE purchase_shortage (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  invoice_id uuid NOT NULL REFERENCES purchase_invoice (id),
  item_id uuid NOT NULL REFERENCES purchase_invoice_item (id),
  quantity numeric(15, 4) NOT NULL CONSTRAINT purchase_shortage_quantity_check CHECK (quantity > 0),
  -- Valor da falta na proporção da quantidade (o que o fornecedor cobrou e não entregou).
  value numeric(15, 2) NOT NULL CONSTRAINT purchase_shortage_value_check CHECK (value >= 0),
  status text NOT NULL DEFAULT 'pending' CONSTRAINT purchase_shortage_status_check CHECK (status IN ('pending', 'issued', 'dismissed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX purchase_shortage_item_key ON purchase_shortage (item_id) WHERE deleted_at IS NULL;
CREATE INDEX purchase_shortage_invoice_idx ON purchase_shortage (invoice_id);
CREATE INDEX purchase_shortage_economic_group_id_idx ON purchase_shortage (economic_group_id);
CREATE INDEX purchase_shortage_branch_id_idx ON purchase_shortage (branch_id, status);
CALL app.apply_table_standard('public.purchase_shortage');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_shortage
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'invoice_id', 'item_id', 'quantity', 'value');
CREATE POLICY purchase_shortage_select ON purchase_shortage FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_purchase_shortage WITH (security_invoker = true) AS SELECT * FROM purchase_shortage WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_shortage, v_purchase_shortage TO farmaerp_app;

ALTER TABLE purchase_invoice_audit DROP CONSTRAINT purchase_invoice_audit_kind_check;
ALTER TABLE purchase_invoice_audit ADD CONSTRAINT purchase_invoice_audit_kind_check CHECK (kind IN (
  'linked', 'unlinked', 'batch_added', 'batch_removed', 'cost_released', 'discarded', 'fraction_changed', 'returned', 'arrived',
  'checkin_counted', 'checkin_accepted'
));

-- Quantidade que entra do item (unidade da nota): a contada, se a divergência foi aceita; senão a da nota.
CREATE FUNCTION app.purchase_item_entered_quantity(p_item_id uuid) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE((
    SELECT c.counted_quantity FROM public.purchase_checkin k
      JOIN public.purchase_checkin_count c ON c.checkin_id = k.id AND c.item_id = it.id AND c.attempt = k.attempts AND c.deleted_at IS NULL
     WHERE k.invoice_id = it.invoice_id AND k.status = 'accepted' AND k.deleted_at IS NULL
  ), it.quantity)
    FROM public.purchase_invoice_item it WHERE it.id = p_item_id
$$;
REVOKE ALL ON FUNCTION app.purchase_item_entered_quantity(uuid) FROM PUBLIC;

-- O que falta para a conferência abrir (null: pronta).
CREATE FUNCTION app.purchase_checkin_blocker(p_invoice public.purchase_invoice) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_invoice.status <> 'review' THEN 'status'
    WHEN p_invoice.cancelled_at IS NOT NULL THEN 'cancelled'
    WHEN EXISTS (SELECT 1 FROM public.purchase_invoice_item it
                  WHERE it.invoice_id = p_invoice.id AND it.deleted_at IS NULL AND it.product_id IS NULL) THEN 'unlinked'
    WHEN p_invoice.confirmation <> 'confirmed' AND (p_invoice.confirmation_required OR p_invoice.confirmation = 'mismatch') THEN 'unconfirmed'
  END
$$;
REVOKE ALL ON FUNCTION app.purchase_checkin_blocker(public.purchase_invoice) FROM PUBLIC;

-- Para a tela: a situação da conferência e os itens a contar, SEM a quantidade da nota (cega). Depois
-- da divergência, diz quais itens não bateram (sem as quantidades); depois de aceita, mostra tudo.
CREATE FUNCTION app.purchase_checkin(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_checkin public.purchase_checkin;
  v_open boolean;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_checkin FROM public.purchase_checkin k WHERE k.invoice_id = v_invoice.id AND k.deleted_at IS NULL;
  -- As quantidades só aparecem depois da conferência terminada (feita ou aceita).
  v_open := v_checkin.status IN ('done', 'accepted');
  RETURN pg_catalog.jsonb_build_object(
    'status', v_checkin.status, 'attempts', v_checkin.attempts, 'blocker', app.purchase_checkin_blocker(v_invoice),
    'counted_by', (SELECT u.name FROM public.user_account u WHERE u.id = v_checkin.counted_by), 'counted_at', v_checkin.counted_at,
    'accepted_by', (SELECT u.name FROM public.user_account u WHERE u.id = v_checkin.accepted_by), 'accepted_at', v_checkin.accepted_at,
    'accept_reason', v_checkin.accept_reason,
    'can_count', app.has_permission('purchases.checkin', v_invoice.branch_id),
    'can_accept', app.has_permission('purchases.checkin_accept', v_invoice.branch_id),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
               'item_id', it.id, 'item_number', it.item_number, 'description', it.description, 'supplier_code', it.supplier_code,
               'barcode', it.barcode, 'unit', it.unit, 'product_name', p.display_name,
               'divergent', CASE WHEN v_checkin.id IS NOT NULL THEN c.counted_quantity IS DISTINCT FROM it.quantity END,
               'invoice_quantity', CASE WHEN v_open THEN it.quantity END,
               'counted_quantity', CASE WHEN v_open THEN c.counted_quantity END))
             ORDER BY it.item_number)
        FROM public.purchase_invoice_item it
        LEFT JOIN public.product p ON p.id = it.product_id
        LEFT JOIN public.purchase_checkin_count c
               ON c.checkin_id = v_checkin.id AND c.item_id = it.id AND c.attempt = v_checkin.attempts AND c.deleted_at IS NULL
       WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL
    ), '[]'::jsonb),
    'shortages', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'description', it.description, 'quantity', s.quantity, 'value', s.value, 'status', s.status)
             ORDER BY it.item_number)
        FROM public.purchase_shortage s JOIN public.purchase_invoice_item it ON it.id = s.item_id
       WHERE s.invoice_id = v_invoice.id AND s.deleted_at IS NULL
    ), '[]'::jsonb));
END;
$$;

-- A contagem: todos os itens, uma vez cada, na unidade da nota. Devolve a situação e os itens que
-- não bateram (sem as quantidades).
CREATE FUNCTION app.submit_purchase_checkin(p_invoice_id uuid, p_counts jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_checkin public.purchase_checkin;
  v_blocker text;
  v_divergent uuid[];
  v_attempt smallint;
  v_status text;
  v_items integer;
BEGIN
  PERFORM app.require_purchase_permission('purchases.checkin', v_invoice.branch_id);
  v_blocker := app.purchase_checkin_blocker(v_invoice);
  IF v_blocker IS NOT NULL THEN
    RAISE EXCEPTION 'Esta nota ainda não está pronta para a conferência.' USING ERRCODE = 'FA628', DETAIL = v_blocker;
  END IF;
  SELECT * INTO v_checkin FROM public.purchase_checkin k WHERE k.invoice_id = v_invoice.id AND k.deleted_at IS NULL FOR UPDATE;
  IF v_checkin.status IN ('done', 'accepted') THEN
    RAISE EXCEPTION 'A conferência desta nota não pode ser alterada.' USING ERRCODE = 'FA630', DETAIL = v_checkin.status;
  END IF;
  -- Formato: [{item_id, quantity}], todos os itens da nota, uma vez cada.
  IF p_counts IS NULL OR pg_catalog.jsonb_typeof(p_counts) <> 'array' THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Lista da contagem.';
  END IF;
  SELECT pg_catalog.count(*) INTO v_items FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL;
  IF pg_catalog.jsonb_array_length(p_counts) <> v_items
     OR (SELECT pg_catalog.count(DISTINCT e ->> 'item_id') FROM pg_catalog.jsonb_array_elements(p_counts) e) <> v_items
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements(p_counts) e
        WHERE NOT EXISTS (SELECT 1 FROM public.purchase_invoice_item it
                           WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL AND it.id::text = e ->> 'item_id')
           OR pg_catalog.jsonb_typeof(e -> 'quantity') <> 'number'
           OR (e ->> 'quantity')::numeric < 0 OR (e ->> 'quantity')::numeric > 99999999
           OR (e ->> 'quantity')::numeric <> pg_catalog.round((e ->> 'quantity')::numeric, 4))
  THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Itens ou quantidades da contagem.';
  END IF;

  IF v_checkin.id IS NULL THEN
    INSERT INTO public.purchase_checkin (economic_group_id, branch_id, invoice_id, status, attempts, counted_by)
    VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'divergent', 1, app.current_user_id())
    RETURNING * INTO v_checkin;
  ELSE
    UPDATE public.purchase_checkin k SET attempts = k.attempts + 1, counted_by = app.current_user_id(), counted_at = pg_catalog.now()
     WHERE k.id = v_checkin.id RETURNING * INTO v_checkin;
  END IF;
  v_attempt := v_checkin.attempts;
  INSERT INTO public.purchase_checkin_count (economic_group_id, branch_id, checkin_id, item_id, attempt, invoice_quantity, counted_quantity)
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_checkin.id, it.id, v_attempt, it.quantity, (e ->> 'quantity')::numeric
    FROM pg_catalog.jsonb_array_elements(p_counts) e
    JOIN public.purchase_invoice_item it ON it.id::text = e ->> 'item_id';
  SELECT pg_catalog.array_agg(c.item_id ORDER BY c.item_id) INTO v_divergent FROM public.purchase_checkin_count c
   WHERE c.checkin_id = v_checkin.id AND c.attempt = v_attempt AND c.counted_quantity <> c.invoice_quantity;
  v_status := CASE WHEN v_divergent IS NULL THEN 'done' ELSE 'divergent' END;
  UPDATE public.purchase_checkin k SET status = v_status WHERE k.id = v_checkin.id;
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'checkin_counted',
          pg_catalog.jsonb_build_object('attempt', v_attempt, 'status', v_status,
                                        'divergent_items', COALESCE(pg_catalog.cardinality(v_divergent), 0)),
          app.current_user_id());
  RETURN pg_catalog.jsonb_build_object('status', v_status, 'attempt', v_attempt, 'divergent', COALESCE(pg_catalog.to_jsonb(v_divergent), '[]'::jsonb));
END;
$$;

-- Aceita a divergência: a nota fica como entrada com erro, o estoque entra pelo contado e a falta
-- vira devolução pendente.
CREATE FUNCTION app.accept_purchase_checkin(p_invoice_id uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_checkin public.purchase_checkin;
  v_shortages integer;
BEGIN
  PERFORM app.require_purchase_permission('purchases.checkin_accept', v_invoice.branch_id);
  SELECT * INTO v_checkin FROM public.purchase_checkin k WHERE k.invoice_id = v_invoice.id AND k.deleted_at IS NULL FOR UPDATE;
  IF v_checkin.status IS DISTINCT FROM 'divergent' OR v_invoice.status <> 'review' THEN
    RAISE EXCEPTION 'A conferência desta nota não pode ser alterada.' USING ERRCODE = 'FA630', DETAIL = COALESCE(v_checkin.status, 'sem conferência');
  END IF;
  IF p_reason IS NULL OR pg_catalog.btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'Informe o motivo para aceitar a divergência.' USING ERRCODE = 'FA632', DETAIL = 'Motivo da divergência aceita.';
  END IF;
  UPDATE public.purchase_checkin k
     SET status = 'accepted', accepted_by = app.current_user_id(), accepted_at = pg_catalog.now(), accept_reason = pg_catalog.btrim(p_reason)
   WHERE k.id = v_checkin.id;
  -- A falta de cada item, com o valor na proporção da quantidade.
  INSERT INTO public.purchase_shortage (economic_group_id, branch_id, invoice_id, item_id, quantity, value)
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, it.id, c.invoice_quantity - c.counted_quantity,
         pg_catalog.round((it.products_value - it.discount_value + it.freight_value + it.insurance_value + it.other_value
                           + it.ipi_value + it.st_value + it.fcp_st_value) * (c.invoice_quantity - c.counted_quantity) / c.invoice_quantity, 2)
    FROM public.purchase_checkin_count c JOIN public.purchase_invoice_item it ON it.id = c.item_id
   WHERE c.checkin_id = v_checkin.id AND c.attempt = v_checkin.attempts AND c.counted_quantity < c.invoice_quantity AND c.deleted_at IS NULL;
  GET DIAGNOSTICS v_shortages = ROW_COUNT;
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'checkin_accepted',
          pg_catalog.jsonb_build_object('reason', pg_catalog.btrim(p_reason), 'shortages', v_shortages), app.current_user_id());
END;
$$;

-- A nota só é lançada depois do check-in feito ou da divergência aceita, por qualquer caminho.
CREATE FUNCTION app.require_purchase_checkin() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.purchase_checkin k
                  WHERE k.invoice_id = NEW.id AND k.status IN ('done', 'accepted') AND k.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Faça a conferência (check-in) da nota antes de lançar.' USING ERRCODE = 'FA631', DETAIL = pg_catalog.format('purchase_invoice %s.', NEW.id);
  END IF;
  RETURN NEW;
END;
$$;
-- O nome vem depois de validate_invoice_confirmation: a confirmação da Sefaz é conferida primeiro.
CREATE TRIGGER validate_purchase_checkin BEFORE UPDATE OF status ON purchase_invoice
  FOR EACH ROW WHEN (NEW.status = 'posted' AND OLD.status = 'review')
  EXECUTE FUNCTION app.require_purchase_checkin();

REVOKE ALL ON FUNCTION
  app.purchase_checkin(uuid), app.submit_purchase_checkin(uuid, jsonb), app.accept_purchase_checkin(uuid, text), app.require_purchase_checkin()
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_checkin(uuid), app.submit_purchase_checkin(uuid, jsonb), app.accept_purchase_checkin(uuid, text) TO farmaerp_app;

-- Custo e lotes do item: a quantidade que entra é a contada (divergência aceita); o custo por unidade
-- continua o da nota.
CREATE OR REPLACE FUNCTION app.purchase_item_check(
  p_item_id uuid,
  OUT out_fraction numeric, OUT out_stock_quantity numeric, OUT out_unit_cost numeric, OUT out_average_cost numeric,
  OUT out_tolerance numeric, OUT out_cost_status text, OUT out_batch_status text, OUT out_batch_required boolean
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item public.purchase_invoice_item;
  batch_count integer;
  batch_total numeric;
  -- Quantidade que entra (na unidade da nota): a contada quando a divergência da conferência foi aceita.
  entered numeric;
BEGIN
  SELECT * INTO item FROM public.purchase_invoice_item it WHERE it.id = p_item_id;
  IF item.product_id IS NULL THEN
    out_cost_status := 'no_product';
    out_batch_status := 'no_product';
    RETURN;
  END IF;
  out_fraction := app.effective_fraction(item.product_id, item.barcode_id, item.product_supplier_id);
  entered := app.purchase_item_entered_quantity(item.id);
  out_stock_quantity := pg_catalog.round(entered * out_fraction, 3);
  -- O custo por unidade é o da nota (valor ÷ quantidade faturada): a falta não encarece o produto.
  IF item.quantity > 0 AND out_fraction > 0 THEN
    out_unit_cost := pg_catalog.round(
      (item.products_value - item.discount_value + item.freight_value + item.insurance_value + item.other_value
       + item.ipi_value + item.st_value + item.fcp_st_value) / pg_catalog.round(item.quantity * out_fraction, 3), 6);
    -- Desconto maior que os valores não vira custo negativo.
    out_unit_cost := GREATEST(out_unit_cost, 0.000000);
  END IF;
  out_average_cost := app.average_cost(item.product_id, item.branch_id);
  SELECT r.value INTO out_tolerance FROM app.resolve_product_rule('cost_tolerance', item.product_id, item.branch_id) AS r;

  out_cost_status := CASE
    WHEN out_unit_cost IS NULL THEN 'invalid'
    WHEN out_average_cost IS NULL THEN 'first_entry'
    WHEN out_tolerance IS NULL THEN 'no_rule'
    WHEN out_unit_cost <= out_average_cost * (1 + out_tolerance / 100) THEN 'ok'
    WHEN EXISTS (
      SELECT 1 FROM public.purchase_invoice_item_cost_release cr
       WHERE cr.item_id = item.id AND cr.product_id = item.product_id AND cr.entry_cost = out_unit_cost
         AND cr.deleted_at IS NULL
    ) THEN 'released'
    ELSE 'locked'
  END;

  out_batch_required := app.batch_required(item.product_id, item.branch_id);
  -- Nada entrou (contado zero): sem lote a informar.
  IF NOT out_batch_required OR entered = 0 THEN
    out_batch_status := 'not_required';
    RETURN;
  END IF;
  SELECT pg_catalog.count(*), pg_catalog.sum(b.quantity) INTO batch_count, batch_total
    FROM public.purchase_invoice_item_batch b
   WHERE b.item_id = item.id AND b.deleted_at IS NULL;
  out_batch_status := CASE
    WHEN batch_count = 0 THEN 'missing'
    WHEN batch_total <> entered THEN 'mismatch'
    WHEN EXISTS (
      SELECT 1 FROM public.purchase_invoice_item_batch b
       WHERE b.item_id = item.id AND b.deleted_at IS NULL AND b.expires_on < app.local_today()
    ) THEN 'expired'
    ELSE 'ok'
  END;
END;
$$;

-- Lançamento: o item que não chegou (contado zero) fica de fora.
CREATE OR REPLACE FUNCTION app.post_purchase_invoice(p_invoice_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  branch_row public.branch;
  item public.purchase_invoice_item;
  checked record;
  batch public.purchase_invoice_item_batch;
  stock_before numeric;
  new_average numeric;
  movement_reason text;
  remaining numeric;
  batches_left integer;
  batch_quantity numeric;
  stock_batch_id uuid;
  batch_ms text;
BEGIN
  PERFORM app.require_purchase_permission('purchases.post', target.branch_id);
  IF target.status <> 'review' THEN
    RAISE EXCEPTION 'Esta nota não pode ser lançada.'
      USING ERRCODE = 'FA938', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', target.id, target.status);
  END IF;
  SELECT * INTO branch_row FROM public.branch b WHERE b.id = target.branch_id;
  movement_reason := pg_catalog.format('Nota %s série %s de %s', target.number, target.series, target.emitter_name);

  FOR item IN
    SELECT * FROM public.purchase_invoice_item it
     WHERE it.invoice_id = target.id AND it.deleted_at IS NULL
     ORDER BY it.item_number
  LOOP
    IF item.product_id IS NULL THEN
      RAISE EXCEPTION 'Há itens da nota sem produto ligado.'
        USING ERRCODE = 'FA934', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    END IF;
    PERFORM app.lock_product_cost(item.product_id, target.branch_id);
    SELECT * INTO checked FROM app.purchase_item_check(item.id);
    IF checked.out_cost_status = 'invalid' THEN
      RAISE EXCEPTION 'Os dados da nota são inválidos.'
        USING ERRCODE = 'FA931', DETAIL = pg_catalog.format('Item %s sem quantidade no estoque.', item.item_number);
    ELSIF checked.out_cost_status = 'locked' THEN
      RAISE EXCEPTION 'O custo de um item passou da tolerância e precisa ser liberado.'
        USING ERRCODE = 'FA935', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    ELSIF checked.out_batch_status IN ('missing', 'mismatch') THEN
      RAISE EXCEPTION 'Os lotes do item estão incompletos ou inválidos.'
        USING ERRCODE = 'FA936', DETAIL = pg_catalog.format('Item %s em %s.', item.item_number, checked.out_batch_status);
    ELSIF checked.out_batch_status = 'expired' THEN
      RAISE EXCEPTION 'Um lote da nota já está vencido.'
        USING ERRCODE = 'FA937', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    END IF;

    -- Item que não chegou (contado zero): não entra no estoque nem no custo.
    CONTINUE WHEN checked.out_stock_quantity = 0;

    -- Custo médio: média móvel sobre o saldo da filial. Sem custo ou sem saldo, vale o da entrada.
    stock_before := app.branch_stock_quantity(item.product_id, target.branch_id);
    new_average := CASE
      WHEN checked.out_average_cost IS NULL OR stock_before <= 0 THEN checked.out_unit_cost
      ELSE pg_catalog.round(
        (stock_before * checked.out_average_cost + checked.out_stock_quantity * checked.out_unit_cost)
        / (stock_before + checked.out_stock_quantity), 6)
    END;
    INSERT INTO public.product_cost (
      economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost,
      purchase_invoice_item_id
    ) VALUES (
      target.economic_group_id, target.branch_id, item.product_id, new_average, checked.out_average_cost, stock_before,
      checked.out_stock_quantity, checked.out_unit_cost, item.id
    );

    IF checked.out_batch_required THEN
      -- Cada lote na unidade do estoque; o último fica com a sobra do arredondamento.
      remaining := checked.out_stock_quantity;
      SELECT pg_catalog.count(*) INTO batches_left FROM public.purchase_invoice_item_batch b
       WHERE b.item_id = item.id AND b.deleted_at IS NULL;
      FOR batch IN
        SELECT * FROM public.purchase_invoice_item_batch b
         WHERE b.item_id = item.id AND b.deleted_at IS NULL
         ORDER BY b.expires_on, b.batch_number, b.id
      LOOP
        batches_left := batches_left - 1;
        batch_quantity := CASE WHEN batches_left = 0 THEN remaining
                               ELSE pg_catalog.round(batch.quantity * checked.out_fraction, 3) END;
        remaining := remaining - batch_quantity;
        -- O MS da nota só vale para lote novo: um lote que já existe fica com o MS que tem.
        batch_ms := CASE WHEN item.anvisa_code ~ '^[0-9]{13}$' THEN item.anvisa_code END;
        IF EXISTS (
          SELECT 1 FROM public.product_batch pb
           WHERE pb.branch_id = target.branch_id AND pb.product_id = item.product_id
             AND pg_catalog.upper(pb.batch_number) = batch.batch_number AND pb.deleted_at IS NULL
        ) THEN
          batch_ms := NULL;
        END IF;
        stock_batch_id := app.batch_for_entry(
          target.economic_group_id, target.branch_id, item.product_id, batch.batch_number, batch.expires_on, batch_ms
        );
        INSERT INTO public.stock_movement (
          economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, reason, purchase_invoice_item_id
        ) VALUES (
          target.economic_group_id, target.branch_id, item.product_id, stock_batch_id, 'invoice', batch_quantity,
          movement_reason, item.id
        );
      END LOOP;
    ELSE
      INSERT INTO public.stock_movement (
        economic_group_id, branch_id, product_id, movement_type, quantity, reason, purchase_invoice_item_id
      ) VALUES (
        target.economic_group_id, target.branch_id, item.product_id, 'invoice', checked.out_stock_quantity,
        movement_reason, item.id
      );
    END IF;

    -- PMC da nota para o estado e a região da filial. Igual ao vigente não gera linha.
    IF item.pmc > 0 AND branch_row.state IS NOT NULL
       AND item.pmc IS DISTINCT FROM app.effective_pmc(item.product_id, branch_row.state, branch_row.pmc_region) THEN
      INSERT INTO public.product_pmc (economic_group_id, product_id, state, pmc_region, value, source)
      VALUES (target.economic_group_id, item.product_id, branch_row.state, branch_row.pmc_region, item.pmc, 'invoice');
    END IF;
  END LOOP;

  UPDATE public.purchase_invoice SET status = 'posted' WHERE id = target.id;
  INSERT INTO public.purchase_invoice_event (economic_group_id, branch_id, invoice_id, kind, user_id)
  VALUES (target.economic_group_id, target.branch_id, target.id, 'posted', app.current_user_id());
END;
$$;

-- Painel da entrada: a situação da conferência de cada nota e dois problemas novos, a conferência
-- que não bateu (checkin_divergent) e a entrada com erro (entry_error, divergência aceita).
CREATE OR REPLACE FUNCTION app.purchase_entry_panel(p_branch_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH visible AS (
    SELECT i.*,
           (SELECT pg_catalog.count(*) FROM public.purchase_invoice_item it WHERE it.invoice_id = i.id AND it.deleted_at IS NULL) AS item_count,
           (SELECT pg_catalog.count(*) FROM public.purchase_invoice_item it
             WHERE it.invoice_id = i.id AND it.deleted_at IS NULL AND it.product_id IS NULL) AS pending_count,
           (SELECT k.status FROM public.purchase_checkin k WHERE k.invoice_id = i.id AND k.deleted_at IS NULL) AS checkin_status
      FROM public.purchase_invoice i
     WHERE i.economic_group_id = app.current_user_group() AND i.deleted_at IS NULL
       AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
       AND (app.has_permission('purchases.view', i.branch_id) OR app.has_permission('purchases.manage', i.branch_id))
       AND (i.status IN ('review', 'not_postable') OR i.created_at > pg_catalog.now() - interval '90 days')
  ), flagged AS (
    SELECT v.*,
           v.status = 'review' AS for_entry,
           pg_catalog.array_remove(ARRAY[
             CASE WHEN v.status = 'review' AND v.pending_count > 0 THEN 'unlinked' END,
             CASE WHEN v.status = 'review' AND v.confirmation IN ('pending', 'unavailable') THEN 'unconfirmed' END,
             CASE WHEN v.status = 'review' AND v.confirmation = 'mismatch' THEN 'mismatch' END,
             CASE WHEN v.cancelled_at IS NOT NULL AND v.status IN ('review', 'posted') THEN 'issuer_cancelled' END,
             CASE WHEN v.status = 'not_postable' THEN 'not_postable' END,
             CASE WHEN v.status = 'review' AND v.checkin_status = 'divergent' THEN 'checkin_divergent' END,
             CASE WHEN v.checkin_status = 'accepted' THEN 'entry_error' END
           ], NULL) AS problems
      FROM visible v
  ), waiting AS (
    SELECT pg_catalog.count(*) AS n FROM public.purchase_invoice_summary s
     WHERE s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL AND s.invoice_id IS NULL
       AND s.operation_type = 1 AND s.situation = 1
       AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
       AND (app.has_permission('purchases.view', s.branch_id) OR app.has_permission('purchases.manage', s.branch_id))
  )
  SELECT pg_catalog.jsonb_build_object(
    'cards', pg_catalog.jsonb_build_object(
      'for_entry', (SELECT pg_catalog.count(*) FROM flagged f WHERE f.for_entry),
      'confirmed', (SELECT pg_catalog.count(*) FROM flagged f WHERE f.for_entry AND f.confirmation = 'confirmed'),
      'authorization', (SELECT pg_catalog.count(*) FROM flagged f WHERE f.for_entry AND f.confirmation <> 'confirmed')
                       + (SELECT w.n FROM waiting w),
      'awaiting_summaries', (SELECT w.n FROM waiting w)),
    'problems', (
      SELECT pg_catalog.jsonb_object_agg(code, total) FROM (
        SELECT c.code, (SELECT pg_catalog.count(*) FROM flagged f WHERE c.code = ANY (f.problems)) AS total
          FROM pg_catalog.unnest(ARRAY['unlinked', 'unconfirmed', 'mismatch', 'issuer_cancelled', 'not_postable',
                                       'checkin_divergent', 'entry_error']) AS c(code)
      ) t),
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', f.id, 'branch_id', f.branch_id, 'branch_name', b.name, 'supplier_id', f.supplier_id,
               'supplier_name', COALESCE(s.trade_name, s.legal_name, f.emitter_name), 'emitter_cnpj', f.emitter_cnpj,
               'emitter_name', f.emitter_name, 'access_key', f.access_key, 'series', f.series, 'number', f.number,
               'issued_at', f.issued_at, 'authorized_at', f.authorized_at, 'protocol_number', f.protocol_number,
               'operation_type', f.operation_type, 'purpose', f.purpose, 'environment', f.environment,
               'products_total', f.products_total, 'discount_total', f.discount_total, 'freight_total', f.freight_total,
               'insurance_total', f.insurance_total, 'other_total', f.other_total, 'ipi_total', f.ipi_total,
               'st_total', f.st_total, 'invoice_total', f.invoice_total, 'status', f.status,
               'not_postable_reason', f.not_postable_reason, 'source', f.source, 'confirmation', f.confirmation,
               'confirmation_required', f.confirmation_required, 'cancelled_at', f.cancelled_at, 'created_at', f.created_at,
               'item_count', f.item_count, 'pending_count', f.pending_count, 'for_entry', f.for_entry, 'checkin_status', f.checkin_status,
               'problems', pg_catalog.to_jsonb(f.problems))
             ORDER BY f.for_entry DESC, f.created_at DESC, f.id DESC)
        FROM flagged f
        JOIN public.branch b ON b.id = f.branch_id
        LEFT JOIN public.supplier s ON s.id = f.supplier_id
    ), '[]'::jsonb)
  )
$$;
