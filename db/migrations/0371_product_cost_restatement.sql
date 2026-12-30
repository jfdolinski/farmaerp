-- Up Migration

-- Recálculo do custo depois de corrigir o fracionamento (pedido de 30/12/2026).
--
-- A entrada com fracionamento errado deixa o custo médio errado até a correção, e as vendas daquele meio
-- tempo ficavam para sempre com ele na margem do painel. Agora, na correção (e uma vez aqui, para as já
-- feitas), a história do custo do produto na filial é refeita desde a entrada, como se a nota tivesse
-- entrado certa:
--   * product_cost_restatement guarda o custo certo de cada registro que ficou errado. O registro original
--     não muda. O painel usa o certo quando ele existe;
--   * o custo médio de agora também é acertado, num registro próprio de product_cost (recalculated_from):
--     a conta da correção tirava a entrada errada só de forma aproximada quando parte já tinha saído ou
--     outra nota tinha entrado depois.
-- Não mudam: valor das vendas, estoque, notas, a margem gravada na venda (sale_margin, o que o caixa viu na
-- hora), metas gravadas e o valor do estoque dos dias passados.

CREATE TABLE product_cost_restatement (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  product_id uuid NOT NULL REFERENCES product (id),
  -- O registro que ficou errado, e o custo médio que ele teria com a nota certa (vazio: sem custo).
  product_cost_id uuid NOT NULL REFERENCES product_cost (id),
  average_cost numeric(19, 6) CONSTRAINT product_cost_restatement_average_cost_check CHECK (average_cost >= 0),
  -- A última correção de fracionamento que entrou na conta (dela se chega à nota e ao motivo).
  corrected_by uuid NOT NULL REFERENCES product_cost (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX product_cost_restatement_active_key ON product_cost_restatement (product_cost_id) WHERE deleted_at IS NULL;
CREATE INDEX product_cost_restatement_product_idx ON product_cost_restatement (product_id, branch_id);
CREATE INDEX product_cost_restatement_branch_id_idx ON product_cost_restatement (branch_id);
CREATE INDEX product_cost_restatement_economic_group_id_idx ON product_cost_restatement (economic_group_id);
CREATE INDEX product_cost_restatement_corrected_by_idx ON product_cost_restatement (corrected_by);
CALL app.apply_table_standard('public.product_cost_restatement');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_cost_restatement
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'product_id', 'product_cost_id', 'average_cost', 'corrected_by'
  );
CREATE POLICY product_cost_restatement_select ON product_cost_restatement FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[])));
CREATE VIEW v_product_cost_restatement WITH (security_invoker = true) AS
  SELECT * FROM product_cost_restatement WHERE deleted_at IS NULL;
GRANT SELECT ON product_cost_restatement, v_product_cost_restatement TO farmaerp_app;

-- Registro do recálculo: não é entrada nem estorno (quantidade zero); aponta para a correção que o causou.
ALTER TABLE product_cost ADD COLUMN recalculated_from uuid REFERENCES product_cost (id);
CREATE INDEX product_cost_recalculated_from_idx ON product_cost (recalculated_from) WHERE recalculated_from IS NOT NULL;
ALTER TABLE product_cost DROP CONSTRAINT product_cost_source_check;
ALTER TABLE product_cost ADD CONSTRAINT product_cost_source_check
  CHECK (pg_catalog.num_nonnulls(purchase_invoice_item_id, imported_stock_item_id, recalculated_from) = 1);
ALTER TABLE product_cost DROP CONSTRAINT product_cost_entry_quantity_check;
ALTER TABLE product_cost ADD CONSTRAINT product_cost_entry_quantity_check
  CHECK ((entry_quantity = 0) = (recalculated_from IS NOT NULL));
ALTER TABLE product_cost DROP CONSTRAINT product_cost_reversal_check;
ALTER TABLE product_cost ADD CONSTRAINT product_cost_reversal_check CHECK (
  ((reversal_of IS NULL AND purchase_return_item_id IS NULL AND recalculated_from IS NULL) = (entry_quantity > 0))
  AND (average_cost IS NOT NULL OR reversal_of IS NOT NULL)
  AND pg_catalog.num_nonnulls(reversal_of, purchase_return_item_id, recalculated_from) <= 1
);
DROP TRIGGER block_immutable_columns ON product_cost;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_cost
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'product_id', 'average_cost', 'previous_cost', 'stock_before', 'entry_quantity',
    'entry_cost', 'purchase_invoice_item_id', 'reversal_of', 'deleted_at', 'imported_stock_item_id', 'purchase_return_item_id',
    'recalculated_from'
  );
DROP TRIGGER fill_reference_cost ON product_cost;
CREATE TRIGGER fill_reference_cost AFTER INSERT ON product_cost
  FOR EACH ROW WHEN (NEW.reversal_of IS NULL AND NEW.purchase_return_item_id IS NULL AND NEW.recalculated_from IS NULL AND NEW.entry_cost > 0)
  EXECUTE FUNCTION app.fill_reference_cost();
CREATE OR REPLACE VIEW v_product_cost WITH (security_invoker = true) AS
  SELECT * FROM product_cost WHERE deleted_at IS NULL;

-- Refaz a história do custo do produto na filial desde a primeira entrada que teve o fracionamento
-- corrigido, com as mesmas contas do lançamento, do estorno e da devolução. A correção é o par estorno e
-- entrada do mesmo item, na mesma transação (created_at igual). Devolve se algum custo mudou. Quem chama já
-- conferiu a permissão. Diferença de até 0,0001 é arredondamento e não conta.
CREATE FUNCTION app.restate_product_cost(p_product_id uuid, p_branch_id uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  tolerance constant numeric := 0.0001;
  v_rows public.product_cost[];
  v_row public.product_cost;
  v_end public.product_cost;
  v_item public.purchase_invoice_item;
  v_ids uuid[] := '{}';
  v_count integer;
  -- De cada registro: o papel e a posição da entrada de origem (a correção continua a mesma entrada).
  v_role text[] := '{}';
  v_root integer[] := '{}';
  -- De cada entrada de origem: a posição do registro que vale no fim, o custo e a média de antes, refeitos,
  -- e se ela mexeu no estoque.
  v_final integer[] := '{}';
  v_cost numeric[] := '{}';
  v_before numeric[] := '{}';
  v_moves boolean[] := '{}';
  v_first integer;
  v_last_fix integer;
  v_average numeric;
  -- Quanto o saldo registrado naquela hora estava longe do que seria com o fracionamento certo.
  v_delta numeric := 0;
  v_stock numeric;
  v_quantity numeric;
  v_value numeric;
  v_updates boolean;
  v_next numeric;
  v_new_ids uuid[] := '{}';
  v_new_costs numeric[] := '{}';
  v_changed integer;
  v_result boolean;
BEGIN
  PERFORM app.lock_product_cost(p_product_id, p_branch_id);
  SELECT pg_catalog.array_agg(c ORDER BY c.created_at, c.id), pg_catalog.array_agg(c.id ORDER BY c.created_at, c.id)
    INTO v_rows, v_ids
    FROM public.product_cost c
   WHERE c.product_id = p_product_id AND c.branch_id = p_branch_id AND c.deleted_at IS NULL;
  v_count := COALESCE(pg_catalog.cardinality(v_rows), 0);

  FOR i IN 1 .. v_count LOOP
    v_row := v_rows[i];
    v_root[i] := i;
    IF v_row.recalculated_from IS NOT NULL THEN
      v_role[i] := 'recalculation';
    ELSIF v_row.purchase_return_item_id IS NOT NULL THEN
      v_role[i] := 'return';
      FOR j IN REVERSE i - 1 .. 1 LOOP
        IF v_role[j] IN ('entry', 'fix_in') AND v_ids[j] IS NOT NULL
           AND (v_rows[j]).purchase_invoice_item_id = v_row.purchase_invoice_item_id THEN
          v_root[i] := v_root[j];
          EXIT;
        END IF;
      END LOOP;
    ELSIF v_row.reversal_of IS NOT NULL THEN
      v_role[i] := 'reversal';
      IF pg_catalog.array_position(v_ids, v_row.reversal_of) < i THEN
        v_root[i] := v_root[pg_catalog.array_position(v_ids, v_row.reversal_of)];
      END IF;
      IF i < v_count THEN
        v_end := v_rows[i + 1];
        IF v_end.purchase_invoice_item_id = v_row.purchase_invoice_item_id AND v_end.created_at = v_row.created_at
           AND v_end.reversal_of IS NULL AND v_end.purchase_return_item_id IS NULL THEN
          v_role[i] := 'fix_out';
        END IF;
      END IF;
    ELSIF i > 1 AND v_role[i - 1] = 'fix_out' THEN
      v_role[i] := 'fix_in';
      v_root[i] := v_root[i - 1];
      v_final[v_root[i]] := i;
      v_first := LEAST(v_first, v_root[i]);
      v_last_fix := i;
    ELSE
      v_role[i] := 'entry';
      v_final[i] := i;
    END IF;
  END LOOP;
  IF v_first IS NULL THEN
    RETURN false;
  END IF;

  v_average := (v_rows[v_first]).previous_cost;
  FOR i IN v_first .. v_count LOOP
    v_row := v_rows[i];
    v_stock := v_row.stock_before + v_delta;
    IF v_role[i] = 'entry' THEN
      v_end := v_rows[v_final[i]];
      v_quantity := v_end.entry_quantity;
      v_value := v_end.entry_cost;
      v_moves[i] := true;
      v_updates := true;
      IF v_row.purchase_invoice_item_id IS NOT NULL THEN
        SELECT * INTO v_item FROM public.purchase_invoice_item it WHERE it.id = v_row.purchase_invoice_item_id;
        SELECT fl.updates_cost INTO v_updates FROM app.purchase_item_flags(v_item) fl;
        v_moves[i] := EXISTS (SELECT 1 FROM public.stock_movement m WHERE m.purchase_invoice_item_id = v_item.id AND m.deleted_at IS NULL);
      END IF;
      IF NOT v_updates AND v_average IS NOT NULL THEN
        v_value := v_average;
      END IF;
      IF NOT v_moves[i] THEN
        v_stock := v_row.stock_before;
      END IF;
      v_before[i] := v_average;
      v_cost[i] := v_value;
      v_average := CASE
        -- A nota importada põe o custo dela, sem média.
        WHEN v_row.imported_stock_item_id IS NOT NULL OR v_average IS NULL OR v_stock <= 0 THEN v_value
        ELSE pg_catalog.round((v_stock * v_average + v_quantity * v_value) / (v_stock + v_quantity), 6)
      END;
      IF v_moves[i] THEN
        v_delta := v_delta + v_quantity - v_row.entry_quantity;
      END IF;
    ELSIF v_role[i] = 'fix_in' THEN
      -- Daqui em diante o saldo registrado já tem esta correção.
      IF v_moves[v_root[i]] THEN
        v_delta := v_delta - (v_row.entry_quantity + (v_rows[i - 1]).entry_quantity);
      END IF;
    ELSIF v_role[i] = 'reversal' THEN
      v_quantity := -v_row.entry_quantity;
      v_value := v_row.entry_cost;
      v_next := (v_rows[v_root[i]]).previous_cost;
      IF v_root[i] >= v_first AND v_root[i] < i THEN
        v_value := COALESCE(v_cost[v_root[i]], v_value);
        v_next := v_before[v_root[i]];
      END IF;
      IF v_row.imported_stock_item_id IS NULL AND v_average IS NOT NULL AND v_stock - v_quantity > 0 THEN
        v_average := pg_catalog.round((v_stock * v_average - v_quantity * v_value) / (v_stock - v_quantity), 6);
        IF v_average < 0 THEN
          v_average := v_next;
        END IF;
      ELSE
        v_average := v_next;
      END IF;
    ELSIF v_role[i] = 'return' THEN
      v_quantity := -v_row.entry_quantity;
      v_value := v_row.entry_cost;
      IF v_root[i] >= v_first AND v_root[i] < i THEN
        v_value := COALESCE(v_cost[v_root[i]], v_value);
      END IF;
      IF v_average IS NOT NULL AND v_stock - v_quantity > 0 THEN
        v_next := pg_catalog.round((v_stock * v_average - v_quantity * v_value) / (v_stock - v_quantity), 6);
        IF v_next >= 0 THEN
          v_average := v_next;
        END IF;
      END IF;
    END IF;
    -- O estorno da correção não vale sozinho: a entrada nova vem na mesma hora.
    IF v_role[i] <> 'fix_out' AND ((v_average IS NULL) <> (v_row.average_cost IS NULL)
                                   OR pg_catalog.abs(v_average - v_row.average_cost) > tolerance) THEN
      v_new_ids := v_new_ids || v_row.id;
      v_new_costs := v_new_costs || v_average;
    END IF;
  END LOOP;

  UPDATE public.product_cost_restatement r SET deleted_at = pg_catalog.clock_timestamp()
   WHERE r.product_id = p_product_id AND r.branch_id = p_branch_id AND r.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM ROWS FROM (pg_catalog.unnest(v_new_ids), pg_catalog.unnest(v_new_costs)) AS n(row_id, value)
                      WHERE n.row_id = r.product_cost_id AND n.value IS NOT DISTINCT FROM r.average_cost);
  GET DIAGNOSTICS v_changed = ROW_COUNT;
  v_result := v_changed > 0;
  INSERT INTO public.product_cost_restatement (economic_group_id, branch_id, product_id, product_cost_id, average_cost, corrected_by)
  SELECT v_row.economic_group_id, p_branch_id, p_product_id, n.row_id, n.value, v_ids[v_last_fix]
    FROM ROWS FROM (pg_catalog.unnest(v_new_ids), pg_catalog.unnest(v_new_costs)) AS n(row_id, value)
   WHERE NOT EXISTS (SELECT 1 FROM public.product_cost_restatement r WHERE r.product_cost_id = n.row_id AND r.deleted_at IS NULL);
  GET DIAGNOSTICS v_changed = ROW_COUNT;
  v_result := v_result OR v_changed > 0;

  -- O custo médio de agora, se a última conta não chegou no certo. entry_cost leva o custo da última compra:
  -- quem procura "o último custo" do produto continua achando o dela.
  v_row := v_rows[v_count];
  IF v_average IS NOT NULL AND (v_row.average_cost IS NULL OR pg_catalog.abs(v_average - v_row.average_cost) > tolerance) THEN
    INSERT INTO public.product_cost (
      economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost, recalculated_from
    ) VALUES (
      v_row.economic_group_id, p_branch_id, p_product_id, v_average, v_row.average_cost,
      app.branch_stock_quantity(p_product_id, p_branch_id), 0,
      COALESCE((SELECT c.entry_cost FROM public.product_cost c
                 WHERE c.product_id = p_product_id AND c.branch_id = p_branch_id AND c.deleted_at IS NULL
                   AND c.reversal_of IS NULL AND c.purchase_return_item_id IS NULL AND c.recalculated_from IS NULL
                   AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
                 ORDER BY c.created_at DESC, c.id DESC LIMIT 1), v_average),
      v_ids[v_last_fix]
    );
    v_result := true;
  END IF;
  RETURN v_result;
END;
$$;

-- Todos os produtos que já tiveram fracionamento corrigido (rodada uma vez aqui embaixo). Repetir não muda
-- nada. Devolve quantos produtos mudaram.
CREATE FUNCTION app.restate_corrected_product_costs() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target record;
  changed integer := 0;
BEGIN
  FOR target IN
    SELECT DISTINCT o.product_id, o.branch_id
      FROM public.product_cost o
      JOIN public.product_cost n ON n.purchase_invoice_item_id = o.purchase_invoice_item_id AND n.created_at = o.created_at
       AND n.id > o.id AND n.product_id = o.product_id AND n.reversal_of IS NULL AND n.purchase_return_item_id IS NULL AND n.deleted_at IS NULL
     WHERE o.reversal_of IS NOT NULL AND o.deleted_at IS NULL
     ORDER BY o.product_id, o.branch_id
  LOOP
    IF app.restate_product_cost(target.product_id, target.branch_id) THEN
      changed := changed + 1;
    END IF;
  END LOOP;
  RETURN changed;
END;
$$;

-- ===== Correção do fracionamento: a da 0076, agora com o recálculo =====

CREATE OR REPLACE FUNCTION app.change_purchase_item_fraction(p_item_id uuid, p_fraction numeric, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item public.purchase_invoice_item := app.find_purchase_item(p_item_id);
  target public.purchase_invoice := app.lock_purchase_invoice(item.invoice_id);
  clean_reason text := app.require_reason(p_reason);
  entry public.product_cost;
  old_fraction numeric;
  new_quantity numeric;
  new_cost numeric;
  stock_now numeric;
  average_now numeric;
  stock_without numeric;
  average_without numeric;
  new_average numeric;
  group_row record;
  groups_left integer;
  assigned numeric := 0;
  batch_target numeric;
  movement_reason text;
BEGIN
  PERFORM app.require_purchase_permission('purchases.post', target.branch_id);
  IF target.status <> 'posted' THEN
    RAISE EXCEPTION 'Esta nota não está lançada.'
      USING ERRCODE = 'FA939', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', target.id, target.status);
  END IF;
  -- O item travado junto: duas alterações ao mesmo tempo não passam.
  SELECT * INTO item FROM public.purchase_invoice_item it WHERE it.id = item.id FOR UPDATE;
  IF p_fraction IS NULL OR p_fraction <= 0 OR p_fraction >= 10000000 OR p_fraction <> pg_catalog.round(p_fraction, 3) THEN
    RAISE EXCEPTION 'Os dados da nota são inválidos.'
      USING ERRCODE = 'FA931', DETAIL = pg_catalog.format('Fracionamento %s.', p_fraction);
  END IF;
  new_quantity := pg_catalog.round(item.quantity * p_fraction, 3);
  IF new_quantity <= 0 THEN
    RAISE EXCEPTION 'Os dados da nota são inválidos.'
      USING ERRCODE = 'FA931', DETAIL = pg_catalog.format('Item %s sem quantidade no estoque.', item.item_number);
  END IF;

  SELECT * INTO entry FROM public.product_cost c
   WHERE c.purchase_invoice_item_id = item.id AND c.reversal_of IS NULL AND c.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
   ORDER BY c.id DESC
   LIMIT 1;
  IF entry.id IS NULL THEN
    RAISE EXCEPTION 'Esta nota não está lançada.'
      USING ERRCODE = 'FA939', DETAIL = pg_catalog.format('Item %s sem entrada.', item.id);
  END IF;
  old_fraction := COALESCE(item.posted_fraction, pg_catalog.round(entry.entry_quantity / item.quantity, 3));
  IF new_quantity = entry.entry_quantity THEN
    RAISE EXCEPTION 'O fracionamento informado é igual ao que já está na nota.'
      USING ERRCODE = 'FA765', DETAIL = pg_catalog.format('Item %s, fracionamento %s.', item.id, p_fraction);
  END IF;
  PERFORM app.lock_product_cost(item.product_id, target.branch_id);
  stock_now := app.branch_stock_quantity(item.product_id, target.branch_id);
  average_now := app.average_cost(item.product_id, target.branch_id);

  -- Diferença em cada lote que o item recebeu; o último fica com a sobra do arredondamento.
  movement_reason := pg_catalog.format('Nota %s série %s: fracionamento de %s para %s (%s)', target.number, target.series,
                                       old_fraction, p_fraction, clean_reason);
  SELECT pg_catalog.count(*) INTO groups_left FROM (
    SELECT m.batch_id FROM public.stock_movement m
     WHERE m.purchase_invoice_item_id = item.id AND m.deleted_at IS NULL
     GROUP BY m.batch_id HAVING pg_catalog.sum(m.quantity) <> 0
  ) g;
  FOR group_row IN
    SELECT m.batch_id, pg_catalog.sum(m.quantity) AS quantity
      FROM public.stock_movement m
      LEFT JOIN public.product_batch pb ON pb.id = m.batch_id
     WHERE m.purchase_invoice_item_id = item.id AND m.deleted_at IS NULL
     GROUP BY m.batch_id, pb.expires_on, pb.batch_number
    HAVING pg_catalog.sum(m.quantity) <> 0
     ORDER BY pb.expires_on NULLS LAST, pb.batch_number, m.batch_id
  LOOP
    groups_left := groups_left - 1;
    batch_target := CASE WHEN groups_left = 0 THEN new_quantity - assigned
                         ELSE pg_catalog.round(group_row.quantity * new_quantity / entry.entry_quantity, 3) END;
    assigned := assigned + batch_target;
    IF batch_target <> group_row.quantity THEN
      PERFORM app.purchase_item_movement(item, group_row.batch_id, batch_target - group_row.quantity, movement_reason, NULL);
    END IF;
  END LOOP;

  -- Custo da entrada com a nova quantidade (a mesma conta do lançamento).
  new_cost := GREATEST(pg_catalog.round(
    (item.products_value - item.discount_value + item.freight_value + item.insurance_value + item.other_value
     + item.ipi_value + item.st_value + item.fcp_st_value) / new_quantity, 6), 0.000000);

  -- Primeiro sai a entrada antiga (conta inversa), depois entra a nova.
  stock_without := stock_now - entry.entry_quantity;
  average_without := CASE
    WHEN stock_without <= 0 OR average_now IS NULL THEN entry.previous_cost
    ELSE pg_catalog.round((stock_now * average_now - entry.entry_quantity * entry.entry_cost) / stock_without, 6)
  END;
  IF average_without < 0 THEN
    average_without := entry.previous_cost;
  END IF;
  INSERT INTO public.product_cost (
    economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost,
    purchase_invoice_item_id, reversal_of
  ) VALUES (
    target.economic_group_id, target.branch_id, item.product_id, average_without, average_now, stock_now,
    -entry.entry_quantity, entry.entry_cost, item.id, entry.id
  );
  new_average := CASE
    WHEN average_without IS NULL OR stock_without <= 0 THEN new_cost
    ELSE pg_catalog.round((stock_without * average_without + new_quantity * new_cost) / (stock_without + new_quantity), 6)
  END;
  INSERT INTO public.product_cost (
    economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost,
    purchase_invoice_item_id
  ) VALUES (
    target.economic_group_id, target.branch_id, item.product_id, new_average, average_without, stock_without,
    new_quantity, new_cost, item.id
  );

  -- As vendas desde a entrada passam a ter o custo certo no painel, e o custo médio de agora fecha a conta.
  PERFORM app.restate_product_cost(item.product_id, target.branch_id);

  UPDATE public.purchase_invoice_item SET posted_fraction = p_fraction WHERE id = item.id;
  UPDATE public.product_supplier ps SET fraction_quantity = p_fraction
   WHERE ps.id = item.product_supplier_id AND ps.product_id = item.product_id AND ps.deleted_at IS NULL;

  PERFORM app.record_purchase_audit(target.id, 'fraction_changed', pg_catalog.jsonb_build_object(
    'item_number', item.item_number, 'description', item.description, 'from', old_fraction, 'to', p_fraction,
    'stock_from', entry.entry_quantity, 'stock_to', new_quantity, 'cost_from', entry.entry_cost, 'cost_to', new_cost,
    'reason', clean_reason
  ));
END;
$$;

-- ===== Histórico de preços e custos: mostra o recálculo =====

CREATE OR REPLACE FUNCTION app.product_price_history(p_product_id uuid, p_since timestamptz)
RETURNS TABLE (
  occurred_at timestamptz, kind text, place text, before_value numeric, after_value numeric, origin text, author text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product public.product;
  v_allowed uuid[] := app.allowed_branch_ids();
BEGIN
  SELECT * INTO v_product FROM public.product p
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group();
  IF v_product.id IS NULL OR NOT (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('products.manage')) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  RETURN QUERY
  WITH price AS (
    -- Preço de todas as filiais (sem filial) e o próprio da filial. Preço vazio é o fim do próprio: a
    -- filial passa ao de todas daquela hora, e é ele que aparece.
    SELECT pp.created_at, pp.id, pp.branch_id, COALESCE(pp.price, everyone.price) AS price, pp.reason, pp.updated_by,
           COALESCE(pg_catalog.lag(pp.price) OVER (PARTITION BY pp.branch_id ORDER BY pp.created_at, pp.id), everyone.price) AS before
      FROM public.product_price pp
      LEFT JOIN LATERAL (
        SELECT x.price FROM public.product_price x
         WHERE pp.branch_id IS NOT NULL AND x.product_id = pp.product_id AND x.branch_id IS NULL AND x.deleted_at IS NULL
           AND (x.created_at, x.id) < (pp.created_at, pp.id)
         ORDER BY x.created_at DESC, x.id DESC LIMIT 1) everyone ON true
     WHERE pp.product_id = v_product.id AND pp.deleted_at IS NULL
  ),
  pricing AS (
    SELECT pr.created_at, pr.id, pr.branch_id, COALESCE(pr.margin_percent, everyone.margin_percent) AS margin_percent,
           COALESCE(pr.reference_cost, everyone.reference_cost) AS reference_cost, pr.reason, pr.user_id,
           COALESCE(pg_catalog.lag(pr.margin_percent) OVER w, everyone.margin_percent) AS margin_before,
           COALESCE(pg_catalog.lag(pr.reference_cost) OVER w, everyone.reference_cost) AS cost_before
      FROM public.product_pricing pr
      LEFT JOIN LATERAL (
        SELECT x.margin_percent, x.reference_cost FROM public.product_pricing x
         WHERE pr.branch_id IS NOT NULL AND x.product_id = pr.product_id AND x.branch_id IS NULL AND x.deleted_at IS NULL
           AND (x.created_at, x.id) < (pr.created_at, pr.id)
         ORDER BY x.created_at DESC, x.id DESC LIMIT 1) everyone ON true
     WHERE pr.product_id = v_product.id AND pr.deleted_at IS NULL
    WINDOW w AS (PARTITION BY pr.branch_id ORDER BY pr.created_at, pr.id)
  ),
  pmc AS (
    SELECT x.created_at, x.id, x.state, x.pmc_region, x.value, x.source, x.updated_by,
           pg_catalog.lag(x.value) OVER (PARTITION BY x.state, x.pmc_region ORDER BY x.created_at, x.id) AS before
      FROM (
        SELECT pm.created_at, pm.id, pm.state, pm.pmc_region, pm.value, pm.source, pm.updated_by
          FROM public.product_pmc pm
         WHERE pm.product_id = v_product.id AND pm.deleted_at IS NULL
        UNION ALL
        SELECT cm.created_at, cm.id, cm.state, cm.pmc_region, app.catalog_unit_price(v_product.id, cm.value), 'catalog', NULL
          FROM public.catalog_product_pmc cm
         WHERE cm.catalog_product_id = v_product.catalog_product_id AND cm.deleted_at IS NULL
      ) x
  ),
  cost AS (
    -- Só as filiais em que a pessoa vê compras. O custo muda por cinco caminhos: entrada da nota
    -- de compra, nota importada (estoque de outro sistema), estorno de uma delas, devolução ao
    -- fornecedor e recálculo depois de corrigir o fracionamento. Entrada é o que não é nenhum dos três
    -- últimos.
    SELECT pc.created_at, pc.id, pc.branch_id, pc.average_cost, pc.previous_cost, pc.entry_cost,
           pc.reversal_of IS NULL AND pc.purchase_return_item_id IS NULL AND pc.recalculated_from IS NULL AS is_entry,
           pc.recalculated_from IS NOT NULL AS is_recalculation,
           pc.reversal_of IS NOT NULL AS is_reversal,
           pc.purchase_return_item_id IS NOT NULL AS is_return,
           pc.imported_stock_item_id IS NOT NULL AS is_imported,
           COALESCE(i.number::text, n.number::text) AS note_number,
           COALESCE(i.emitter_name, n.party_name) AS note_party
      FROM public.product_cost pc
      LEFT JOIN public.product_cost fix ON fix.id = pc.recalculated_from
      LEFT JOIN public.purchase_invoice_item it ON it.id = COALESCE(pc.purchase_invoice_item_id, fix.purchase_invoice_item_id)
      LEFT JOIN public.purchase_invoice i ON i.id = it.invoice_id
      LEFT JOIN public.imported_stock_note_item ni ON ni.id = pc.imported_stock_item_id
      LEFT JOIN public.imported_stock_note n ON n.id = ni.note_id
     WHERE pc.product_id = v_product.id AND pc.deleted_at IS NULL
       AND pc.branch_id = ANY (v_allowed)
       AND (app.has_permission('purchases.view', pc.branch_id) OR app.has_permission('purchases.manage', pc.branch_id))
  ),
  purchase AS (
    -- Custo da compra: só as entradas, cada uma com o custo da entrada anterior na filial.
    SELECT c.*, pg_catalog.lag(c.entry_cost) OVER (PARTITION BY c.branch_id ORDER BY c.created_at, c.id) AS entry_before
      FROM cost c
     WHERE c.is_entry
  )
  SELECT e.occurred_at, e.kind, e.place, e.before_value, e.after_value, e.origin, e.author
    FROM (
      SELECT p.created_at AS occurred_at, p.id AS row_id, 'price'::text AS kind, COALESCE(b.name, 'Todas as filiais') AS place,
             p.before AS before_value, p.price AS after_value,
             p.reason AS origin,
             u.name AS author
        FROM price p
        LEFT JOIN public.branch b ON b.id = p.branch_id
        LEFT JOIN public.user_account u ON u.id = p.updated_by
       WHERE p.branch_id IS NULL OR (p.branch_id = ANY (v_allowed) AND p.price IS DISTINCT FROM p.before)
      UNION ALL
      SELECT r.created_at, r.id, 'margin', COALESCE(b.name, 'Todas as filiais'), r.margin_before, r.margin_percent, r.reason, u.name
        FROM pricing r
        LEFT JOIN public.branch b ON b.id = r.branch_id
        LEFT JOIN public.user_account u ON u.id = r.user_id
       WHERE (r.branch_id IS NULL OR r.branch_id = ANY (v_allowed))
         AND r.margin_percent IS DISTINCT FROM r.margin_before
      UNION ALL
      SELECT r.created_at, r.id, 'reference_cost', COALESCE(b.name, 'Todas as filiais'), r.cost_before, r.reference_cost, r.reason, u.name
        FROM pricing r
        LEFT JOIN public.branch b ON b.id = r.branch_id
        LEFT JOIN public.user_account u ON u.id = r.user_id
       WHERE (r.branch_id IS NULL OR r.branch_id = ANY (v_allowed))
         AND r.reference_cost IS DISTINCT FROM r.cost_before
      UNION ALL
      SELECT m.created_at, m.id, 'pmc', m.state || CASE WHEN m.pmc_region IS NULL THEN '' ELSE ' (' || m.pmc_region || ')' END,
             m.before, m.value,
             CASE m.source WHEN 'catalog' THEN 'Catálogo' WHEN 'invoice' THEN 'Nota de entrada' ELSE 'Digitado' END, u.name
        FROM pmc m
        LEFT JOIN public.user_account u ON u.id = m.updated_by
      UNION ALL
      SELECT c.created_at, c.id, 'purchase_cost', b.name, c.entry_before, c.entry_cost,
             CASE WHEN c.is_imported THEN 'Nota importada ' ELSE 'Nota ' END || COALESCE(c.note_number, '')
               || COALESCE(' — ' || c.note_party, ''), NULL
        FROM purchase c
        JOIN public.branch b ON b.id = c.branch_id
      UNION ALL
      SELECT c.created_at, c.id, 'average_cost', b.name, c.previous_cost, c.average_cost,
             CASE WHEN c.is_recalculation THEN 'Recálculo pelo fracionamento corrigido da nota '
                  WHEN c.is_return THEN 'Devolução ao fornecedor da nota '
                  WHEN c.is_reversal THEN 'Estorno da nota '
                  WHEN c.is_imported THEN 'Nota importada '
                  ELSE 'Entrada da nota ' END || COALESCE(c.note_number, ''), NULL
        FROM cost c
        JOIN public.branch b ON b.id = c.branch_id
    ) e
   WHERE p_since IS NULL OR e.occurred_at >= p_since
   -- Mesma hora (mesma transação): o id, que cresce com o tempo, desempata.
   ORDER BY e.occurred_at DESC, e.row_id DESC, e.kind
   LIMIT 500;
END;
$$;

-- ===== Correções já feitas =====

SELECT app.restate_corrected_product_costs();

-- ===== Painel: a visão da 0292, com o custo refeito =====

DROP MATERIALIZED VIEW mv_dash_sale_line;
CREATE MATERIALIZED VIEW mv_dash_sale_line AS
  SELECT i.id AS sale_item_id, s.id AS sale_id, s.economic_group_id, s.branch_id,
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::date AS canceled_day,
         -- Hora da venda e do cancelamento, para o corte "até a mesma hora".
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::time AS day_time,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::time AS canceled_time,
         COALESCE(i.seller_id, s.seller_id, s.sold_by) AS seller_id,
         i.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))) AS manufacturer_key,
         COALESCE(cm.name, btrim(p.own_manufacturer)) AS manufacturer_name,
         i.quantity, round(i.quantity * i.unit_price, 2) AS gross, i.discount, i.total,
         -- Quantos produtos diferentes a venda teve (1: venda de um item só).
         (SELECT count(DISTINCT i2.product_id) FROM sale_item i2 WHERE i2.sale_id = s.id AND i2.deleted_at IS NULL) AS sale_products,
         -- Custo médio da filial na hora da venda (vazio quando o produto ainda não tinha custo). Se a entrada
         -- teve o fracionamento corrigido depois, vale o custo refeito.
         round(i.quantity * (
           SELECT CASE WHEN r.id IS NULL THEN pc.average_cost ELSE r.average_cost END
             FROM product_cost pc
             LEFT JOIN product_cost_restatement r ON r.product_cost_id = pc.id AND r.deleted_at IS NULL
            WHERE pc.product_id = i.product_id AND pc.branch_id = s.branch_id AND pc.deleted_at IS NULL AND pc.created_at <= s.sold_at
            ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1
         ), 2) AS cost,
         'system'::text AS origin
    FROM sale s
    JOIN sale_item i ON i.sale_id = s.id AND i.deleted_at IS NULL
    JOIN product p ON p.id = i.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN catalog_manufacturer cm ON cm.id = cp.manufacturer_id
   WHERE s.deleted_at IS NULL OR s.canceled_at IS NOT NULL
  UNION ALL
  SELECT i.id, s.id, s.economic_group_id, s.branch_id,
         (s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::date,
         (s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::time,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::time,
         NULL::uuid,
         i.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))),
         COALESCE(cm.name, btrim(p.own_manufacturer)),
         i.quantity, round(i.quantity * i.unit_price, 2), i.discount, i.total,
         (SELECT count(DISTINCT i2.product_id) FROM imported_sale_item i2 WHERE i2.imported_sale_id = s.id AND i2.deleted_at IS NULL),
         round(i.quantity * (
           SELECT CASE WHEN r.id IS NULL THEN pc.average_cost ELSE r.average_cost END
             FROM product_cost pc
             LEFT JOIN product_cost_restatement r ON r.product_cost_id = pc.id AND r.deleted_at IS NULL
            WHERE pc.product_id = i.product_id AND pc.branch_id = s.branch_id AND pc.deleted_at IS NULL AND pc.created_at <= s.emitted_at
            ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1
         ), 2),
         'import'
    FROM imported_sale s
    JOIN imported_sale_item i ON i.imported_sale_id = s.id AND i.deleted_at IS NULL
    JOIN product p ON p.id = i.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN catalog_manufacturer cm ON cm.id = cp.manufacturer_id
   WHERE s.deleted_at IS NULL AND NOT app.dashboard_known_key(s.access_key)
WITH DATA;
CREATE UNIQUE INDEX mv_dash_sale_line_key ON mv_dash_sale_line (sale_item_id);
CREATE INDEX mv_dash_sale_line_day_idx ON mv_dash_sale_line (economic_group_id, day);
CREATE INDEX mv_dash_sale_line_canceled_idx ON mv_dash_sale_line (economic_group_id, canceled_day) WHERE canceled_day IS NOT NULL;
CREATE INDEX mv_dash_sale_line_sale_idx ON mv_dash_sale_line (sale_id);
REVOKE ALL ON mv_dash_sale_line FROM PUBLIC;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.change_purchase_item_fraction(uuid, numeric, text), app.product_price_history(uuid, timestamptz) TO farmaerp_app;
