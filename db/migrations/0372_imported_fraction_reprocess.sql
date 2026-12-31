-- Up Migration

-- Reprocessar o fracionamento das notas importadas (pedido de 30/12/2026).
--
-- A nota importada do outro sistema entra direto no estoque, com o fracionamento do cadastro naquela hora.
-- Corrigido o fracionamento no vínculo do produto com o fornecedor, as notas que já entraram podem ser
-- refeitas com ele: a quantidade e o custo do item, a diferença no estoque, o custo do produto e o custo das
-- vendas desde a importação (o recálculo da 0371).
--   * Só vale o fracionamento escrito no vínculo. Sem ele, a importação pode ter usado o do código de
--     barras, que a nota importada não guarda: o item fica como está.
--   * Saldo já contado ou ajustado depois da nota não muda: a contagem da prateleira manda. Aí só o custo
--     é acertado.
--   * Ficam de fora: nota cancelada e nota com o código da própria loja (devolução, transferência).

CREATE TABLE imported_fraction_change (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  item_id uuid NOT NULL REFERENCES imported_stock_note_item (id),
  product_supplier_id uuid NOT NULL REFERENCES product_supplier (id),
  fraction numeric(10, 3) NOT NULL CONSTRAINT imported_fraction_change_fraction_check CHECK (fraction > 0),
  quantity_before numeric(14, 3) NOT NULL CONSTRAINT imported_fraction_change_before_check CHECK (quantity_before > 0),
  quantity_after numeric(14, 3) NOT NULL CONSTRAINT imported_fraction_change_after_check CHECK (quantity_after > 0),
  unit_cost_before numeric(19, 6),
  unit_cost_after numeric(19, 6),
  -- Falso: o saldo já tinha sido contado ou ajustado depois da nota, e só o custo mudou.
  stock_changed boolean NOT NULL,
  reason text NOT NULL CONSTRAINT imported_fraction_change_reason_check CHECK (btrim(reason) <> '' AND length(reason) <= 500),
  changed_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX imported_fraction_change_item_idx ON imported_fraction_change (item_id);
CREATE INDEX imported_fraction_change_branch_id_idx ON imported_fraction_change (branch_id);
CREATE INDEX imported_fraction_change_product_supplier_id_idx ON imported_fraction_change (product_supplier_id);
CREATE INDEX imported_fraction_change_economic_group_id_idx ON imported_fraction_change (economic_group_id);
CREATE INDEX imported_fraction_change_changed_by_idx ON imported_fraction_change (changed_by);
CALL app.apply_table_standard('public.imported_fraction_change');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON imported_fraction_change
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON imported_fraction_change
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'item_id', 'product_supplier_id', 'fraction', 'quantity_before', 'quantity_after',
    'unit_cost_before', 'unit_cost_after', 'stock_changed', 'reason', 'changed_by'
  );
CREATE POLICY imported_fraction_change_select ON imported_fraction_change FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('stock.view'))::uuid[])));
CREATE VIEW v_imported_fraction_change WITH (security_invoker = true) AS
  SELECT * FROM imported_fraction_change WHERE deleted_at IS NULL;
GRANT SELECT ON imported_fraction_change, v_imported_fraction_change TO farmaerp_app;

-- Quantidade e custo do item passam a mudar, só pelo reprocessamento (a aplicação não escreve na tabela).
DROP TRIGGER block_immutable_columns ON imported_stock_note_item;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON imported_stock_note_item
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'note_id', 'line', 'product_id', 'supplier_code', 'note_quantity', 'unit', 'total', 'cfop', 'batches'
  );

-- O saldo do produto na filial já foi conferido depois daquela hora: inventário de abertura aplicado,
-- contagem, ajuste à mão ou contagem por amostra que bateu com o sistema.
CREATE FUNCTION app.stock_checked_since(p_product_id uuid, p_branch_id uuid, p_at timestamptz) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
           SELECT 1 FROM public.stock_count c
            WHERE c.branch_id = p_branch_id AND c.status = 'applied' AND c.cutoff_at >= p_at AND c.deleted_at IS NULL)
      OR EXISTS (
           SELECT 1 FROM public.stock_movement m
            WHERE m.product_id = p_product_id AND m.branch_id = p_branch_id AND m.movement_type IN ('inventory', 'adjustment')
              AND m.occurred_at > p_at AND m.reversal_of IS NULL AND m.deleted_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM public.stock_movement r WHERE r.reversal_of = m.id AND r.deleted_at IS NULL))
      OR EXISTS (
           SELECT 1 FROM public.sample_count_item s
            WHERE s.product_id = p_product_id AND s.branch_id = p_branch_id AND s.counted_at > p_at
              AND s.counted_quantity = s.system_quantity AND s.deleted_at IS NULL)
$$;

-- Itens importados cuja quantidade não é a do fracionamento do vínculo. Uso interno: quem chama já escolheu
-- as filiais permitidas. p_links vazio: todos os vínculos.
CREATE FUNCTION app.imported_fraction_pending(p_group_id uuid, p_branches uuid[], p_links uuid[])
RETURNS TABLE (
  item_id uuid, note_id uuid, note_number bigint, note_series integer, link_id uuid, branch_id uuid, product_id uuid, supplier_id uuid,
  supplier_code text, emitted_at timestamptz, line integer, note_quantity numeric, quantity numeric, new_quantity numeric,
  unit_cost numeric, new_cost numeric, fraction numeric, stock_checked boolean
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT i.id, n.id, n.number, n.series, ps.id, n.branch_id, i.product_id, n.supplier_id, i.supplier_code, n.emitted_at, i.line,
         i.note_quantity, i.quantity, pg_catalog.round(i.note_quantity * ps.fraction_quantity, 3),
         -- O valor do item não muda: só se divide por outra quantidade.
         i.unit_cost, pg_catalog.round(i.unit_cost * i.quantity / pg_catalog.round(i.note_quantity * ps.fraction_quantity, 3), 6),
         ps.fraction_quantity, app.stock_checked_since(i.product_id, n.branch_id, n.emitted_at)
    FROM public.imported_stock_note n
    JOIN public.imported_stock_note_item i ON i.note_id = n.id AND i.deleted_at IS NULL
    JOIN public.product_supplier ps ON ps.supplier_id = n.supplier_id AND ps.supplier_code = i.supplier_code
     AND ps.product_id = i.product_id AND ps.deleted_at IS NULL
    JOIN public.product p ON p.id = i.product_id AND p.deleted_at IS NULL
    JOIN public.branch b ON b.id = n.branch_id AND b.deleted_at IS NULL
   WHERE n.economic_group_id = p_group_id AND n.branch_id = ANY (p_branches) AND n.kind IN ('purchase', 'other_entry')
     AND n.canceled_at IS NULL AND n.deleted_at IS NULL
     AND ps.fraction_quantity IS NOT NULL AND (p_links IS NULL OR ps.id = ANY (p_links))
     -- Quantidade que arredonda para zero fica de fora (a conta do custo divide por ela).
     AND CASE WHEN pg_catalog.round(i.note_quantity * ps.fraction_quantity, 3) > 0
              THEN pg_catalog.round(i.note_quantity * ps.fraction_quantity, 3) <> i.quantity ELSE false END
$$;

-- Prévia: uma linha por filial e código do fornecedor, com quantas são ao todo. Vêm por vez até 200 linhas
-- e 1.500 itens de nota (ao menos uma linha): é o que o reprocessamento faz com folga no tempo da tela.
CREATE FUNCTION app.imported_fraction_preview() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH pending AS MATERIALIZED (
    SELECT * FROM app.imported_fraction_pending(app.current_user_group(), app.permitted_branch_ids('purchases.post'), NULL)
  ), grouped AS (
    SELECT x.link_id, x.branch_id, x.product_id, x.supplier_id, x.supplier_code, x.fraction,
           pg_catalog.count(DISTINCT x.note_id) AS notes,
           pg_catalog.count(*) AS items,
           pg_catalog.min(pg_catalog.round(x.quantity / x.note_quantity, 3)) AS fraction_min,
           pg_catalog.max(pg_catalog.round(x.quantity / x.note_quantity, 3)) AS fraction_max,
           pg_catalog.count(*) FILTER (WHERE x.stock_checked) AS checked_items,
           COALESCE(pg_catalog.sum(x.new_quantity - x.quantity) FILTER (WHERE NOT x.stock_checked), 0) AS stock_change,
           -- Custo da nota mais nova que tem custo.
           (pg_catalog.array_agg(x.unit_cost ORDER BY x.emitted_at DESC, x.line DESC) FILTER (WHERE x.unit_cost IS NOT NULL))[1] AS cost_before,
           (pg_catalog.array_agg(x.new_cost ORDER BY x.emitted_at DESC, x.line DESC) FILTER (WHERE x.unit_cost IS NOT NULL))[1] AS cost_after
      FROM pending x
     GROUP BY x.link_id, x.branch_id, x.product_id, x.supplier_id, x.supplier_code, x.fraction
  ), named AS (
    SELECT g.*, p.code AS product_code, p.display_name AS product_name, b.name AS branch_name,
           COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS supplier_name,
           pg_catalog.row_number() OVER listed AS place_number,
           pg_catalog.sum(g.items) OVER listed AS items_so_far
      FROM grouped g
      JOIN public.product p ON p.id = g.product_id
      JOIN public.branch b ON b.id = g.branch_id
      JOIN public.supplier s ON s.id = g.supplier_id
    WINDOW listed AS (ORDER BY p.display_name, p.code, b.name, g.supplier_code, g.link_id, g.branch_id ROWS UNBOUNDED PRECEDING)
  ), page AS (
    SELECT * FROM named n WHERE n.place_number = 1 OR (n.place_number <= 200 AND n.items_so_far <= 1500)
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM grouped),
    'rows', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'link_id', g.link_id, 'branch_id', g.branch_id, 'branch_name', g.branch_name, 'supplier_name', g.supplier_name,
      'supplier_code', g.supplier_code, 'product_id', g.product_id, 'product_code', g.product_code, 'product_name', g.product_name,
      'fraction', g.fraction, 'fraction_min', g.fraction_min, 'fraction_max', g.fraction_max, 'notes', g.notes,
      'checked_items', g.checked_items, 'stock_change', g.stock_change,
      'stock_now', app.branch_stock_quantity(g.product_id, g.branch_id), 'cost_before', g.cost_before, 'cost_after', g.cost_after
    ) ORDER BY g.place_number) FROM page g), '[]'::jsonb))
$$;

-- Refaz as notas dos vínculos escolhidos ([{linkId, branchId, fraction}], como estavam na prévia). Tudo ou
-- nada. Repetir não muda nada: o que já está certo não volta para a lista.
CREATE FUNCTION app.reprocess_imported_fractions(p_targets jsonb, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  clean_reason text := app.require_reason(p_reason);
  v_line jsonb;
  v_links uuid[] := '{}';
  v_branches uuid[] := '{}';
  v_fractions numeric[] := '{}';
  v_done boolean[] := '{}';
  v_position integer;
  v_row record;
  v_entry public.product_cost;
  v_average numeric;
  v_previous numeric;
  v_stock numeric;
  v_in_force boolean;
  v_fix uuid;
  v_pair record;
  v_last numeric;
  v_shown numeric;
  v_items integer := 0;
  v_checked integer := 0;
  v_notes uuid[] := '{}';
  v_fixed_products uuid[] := '{}';
  v_fixed_branches uuid[] := '{}';
  v_fixed_ids uuid[] := '{}';
BEGIN
  IF pg_catalog.jsonb_typeof(p_targets) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_targets) NOT BETWEEN 1 AND 200
     OR pg_catalog.length(clean_reason) > 500 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Vínculos ou motivo fora do formato.';
  END IF;
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_targets) LOOP
    IF pg_catalog.jsonb_typeof(v_line) IS DISTINCT FROM 'object' OR pg_catalog.jsonb_typeof(v_line -> 'fraction') IS DISTINCT FROM 'number'
       OR COALESCE(v_line ->> 'linkId', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR COALESCE(v_line ->> 'branchId', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Vínculo fora do formato.';
    END IF;
    PERFORM app.require_purchase_permission('purchases.post', (v_line ->> 'branchId')::uuid);
    v_links := v_links || (v_line ->> 'linkId')::uuid;
    v_branches := v_branches || (v_line ->> 'branchId')::uuid;
    v_fractions := v_fractions || (v_line ->> 'fraction')::numeric;
    v_done := v_done || false;
  END LOOP;

  FOR v_row IN
    SELECT x.* FROM app.imported_fraction_pending(group_id, v_branches, v_links) x
     WHERE EXISTS (SELECT 1 FROM ROWS FROM (pg_catalog.unnest(v_links), pg_catalog.unnest(v_branches)) AS t(link, branch)
                    WHERE t.link = x.link_id AND t.branch = x.branch_id)
     ORDER BY x.product_id, x.branch_id, x.emitted_at, x.line, x.item_id
  LOOP
    SELECT t.n INTO v_position
      FROM ROWS FROM (pg_catalog.unnest(v_links), pg_catalog.unnest(v_branches)) WITH ORDINALITY AS t(link, branch, n)
     WHERE t.link = v_row.link_id AND t.branch = v_row.branch_id
     LIMIT 1;
    PERFORM app.lock_product_cost(v_row.product_id, v_row.branch_id);
    -- Outra pessoa reprocessou no meio do caminho: a quantidade já não é a lida.
    UPDATE public.imported_stock_note_item i SET quantity = v_row.new_quantity, unit_cost = v_row.new_cost
     WHERE i.id = v_row.item_id AND i.quantity = v_row.quantity;
    IF NOT FOUND OR v_fractions[v_position] <> v_row.fraction THEN
      RAISE EXCEPTION 'O fracionamento ou as notas mudaram depois que a lista foi aberta.'
        USING ERRCODE = 'FA458', DETAIL = pg_catalog.format('product_supplier %s, fracionamento %s.', v_row.link_id, v_row.fraction);
    END IF;
    v_done[v_position] := true;

    -- Custo: sai a entrada antiga e entra a certa, na mesma hora. Item sem registro de custo (bonificação ou
    -- nota mais antiga que a do custo) só muda na nota.
    v_average := app.average_cost(v_row.product_id, v_row.branch_id);
    v_stock := app.branch_stock_quantity(v_row.product_id, v_row.branch_id);
    SELECT * INTO v_entry FROM public.product_cost c
     WHERE c.imported_stock_item_id = v_row.item_id AND c.branch_id = v_row.branch_id AND c.reversal_of IS NULL AND c.deleted_at IS NULL
       AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
     ORDER BY c.created_at DESC, c.id DESC LIMIT 1;
    IF v_entry.id IS NOT NULL AND v_row.new_cost IS NOT NULL THEN
      -- O custo da nota importada mais nova é o que vale, se nenhuma nota foi lançada no próprio sistema.
      v_in_force := NOT EXISTS (
        SELECT 1 FROM public.product_cost c
          LEFT JOIN public.imported_stock_note_item oi ON oi.id = c.imported_stock_item_id
          LEFT JOIN public.imported_stock_note o ON o.id = oi.note_id
         WHERE c.product_id = v_row.product_id AND c.branch_id = v_row.branch_id AND c.deleted_at IS NULL AND c.reversal_of IS NULL
           AND (c.purchase_invoice_item_id IS NOT NULL OR (o.emitted_at, oi.line) > (v_row.emitted_at, v_row.line))
           AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL));
      -- O custo de antes dela: o da nota importada anterior, já corrigida. É para ele que o custo volta se esta
      -- nota for cancelada. A que não está em vigor não muda o custo de agora.
      v_previous := v_average;
      IF v_in_force THEN
        SELECT c.entry_cost INTO v_previous FROM public.product_cost c
          JOIN public.imported_stock_note_item oi ON oi.id = c.imported_stock_item_id
          JOIN public.imported_stock_note o ON o.id = oi.note_id
         WHERE c.product_id = v_row.product_id AND c.branch_id = v_row.branch_id AND c.deleted_at IS NULL AND c.reversal_of IS NULL
           AND c.id <> v_entry.id
           AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
         ORDER BY o.emitted_at DESC, oi.line DESC, c.id DESC LIMIT 1;
      END IF;
      INSERT INTO public.product_cost (
        economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost,
        imported_stock_item_id, reversal_of
      ) VALUES (
        group_id, v_row.branch_id, v_row.product_id, v_previous, v_average, v_stock, -v_entry.entry_quantity, v_entry.entry_cost,
        v_row.item_id, v_entry.id
      );
      INSERT INTO public.product_cost (
        economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost, imported_stock_item_id
      ) VALUES (
        group_id, v_row.branch_id, v_row.product_id, CASE WHEN v_in_force THEN v_row.new_cost ELSE COALESCE(v_average, v_row.new_cost) END,
        v_previous, v_stock, v_row.new_quantity, v_row.new_cost, v_row.item_id
      ) RETURNING id INTO v_fix;
      v_fixed_products := v_fixed_products || v_row.product_id;
      v_fixed_branches := v_fixed_branches || v_row.branch_id;
      v_fixed_ids := v_fixed_ids || v_fix;

      -- O custo do cadastro que nasceu desta entrada errada acompanha. O digitado por alguém não muda.
      INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
      SELECT group_id, v_row.product_id, c.branch_id, c.margin_percent, v_row.new_cost, 'Custo da última entrada', app.current_user_id()
        FROM (SELECT DISTINCT ON (pp.branch_id) pp.branch_id, pp.margin_percent, pp.reference_cost, pp.reason
                FROM public.product_pricing pp
               WHERE pp.product_id = v_row.product_id AND pp.deleted_at IS NULL
                 AND (pp.branch_id IS NULL OR pp.branch_id = v_row.branch_id)
               ORDER BY pp.branch_id, pp.created_at DESC, pp.id DESC) c
       WHERE pg_catalog.upper(c.reason) = pg_catalog.upper('Custo da última entrada') AND c.reference_cost = v_entry.entry_cost;
    END IF;

    -- Estoque: só a diferença, na data da nota. Uma contagem ainda aberta já conta com ela.
    IF NOT v_row.stock_checked THEN
      INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, occurred_at, reason, imported_stock_item_id)
      VALUES (group_id, v_row.branch_id, v_row.product_id, 'import', v_row.new_quantity - v_row.quantity, v_row.emitted_at,
              pg_catalog.left(pg_catalog.format('Nota importada %s série %s: fracionamento corrigido para %s (%s)', v_row.note_number,
                                                v_row.note_series, pg_catalog.trim_scale(v_row.fraction), clean_reason), 500),
              v_row.item_id);
    ELSE
      v_checked := v_checked + 1;
    END IF;
    INSERT INTO public.imported_fraction_change (
      economic_group_id, branch_id, item_id, product_supplier_id, fraction, quantity_before, quantity_after, unit_cost_before,
      unit_cost_after, stock_changed, reason, changed_by
    ) VALUES (
      group_id, v_row.branch_id, v_row.item_id, v_row.link_id, v_row.fraction, v_row.quantity, v_row.new_quantity, v_row.unit_cost,
      v_row.new_cost, NOT v_row.stock_checked, clean_reason, app.current_user_id()
    );
    v_items := v_items + 1;
    IF NOT v_row.note_id = ANY (v_notes) THEN
      v_notes := v_notes || v_row.note_id;
    END IF;
  END LOOP;
  IF false = ANY (v_done) THEN
    RAISE EXCEPTION 'O fracionamento ou as notas mudaram depois que a lista foi aberta.'
      USING ERRCODE = 'FA458', DETAIL = 'Vínculo escolhido sem nota a corrigir.';
  END IF;

  FOR v_pair IN
    SELECT t.product, t.branch, (pg_catalog.array_agg(t.fix ORDER BY t.n DESC))[1] AS fix
      FROM ROWS FROM (pg_catalog.unnest(v_fixed_products), pg_catalog.unnest(v_fixed_branches), pg_catalog.unnest(v_fixed_ids))
           WITH ORDINALITY AS t(product, branch, fix, n)
     GROUP BY t.product, t.branch
     ORDER BY t.product, t.branch
  LOOP
    PERFORM app.restate_product_cost(v_pair.product, v_pair.branch);
    -- Corrigir uma nota antiga não a torna a última compra: quem procura o último custo pela ordem dos
    -- registros precisa continuar achando o da nota mais nova.
    SELECT c.entry_cost INTO v_last FROM public.product_cost c
      LEFT JOIN public.imported_stock_note_item oi ON oi.id = c.imported_stock_item_id
      LEFT JOIN public.imported_stock_note o ON o.id = oi.note_id
     WHERE c.product_id = v_pair.product AND c.branch_id = v_pair.branch AND c.deleted_at IS NULL
       AND c.reversal_of IS NULL AND c.purchase_return_item_id IS NULL AND c.recalculated_from IS NULL
       AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
     ORDER BY c.purchase_invoice_item_id IS NULL, COALESCE(o.emitted_at, c.created_at) DESC, oi.line DESC, c.id DESC
     LIMIT 1;
    SELECT c.entry_cost INTO v_shown FROM public.product_cost c
     WHERE c.product_id = v_pair.product AND c.branch_id = v_pair.branch AND c.deleted_at IS NULL AND c.reversal_of IS NULL
       AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
     ORDER BY c.created_at DESC, c.id DESC
     LIMIT 1;
    v_average := app.average_cost(v_pair.product, v_pair.branch);
    IF v_average IS NOT NULL AND v_last IS DISTINCT FROM v_shown THEN
      INSERT INTO public.product_cost (
        economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost, recalculated_from
      ) VALUES (
        group_id, v_pair.branch, v_pair.product, v_average, v_average, app.branch_stock_quantity(v_pair.product, v_pair.branch), 0, v_last,
        v_pair.fix
      );
    END IF;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object('items', v_items, 'notes', pg_catalog.cardinality(v_notes), 'stock_kept', v_checked);
END;
$$;

-- Auditoria do produto: cada nota importada refeita, da mais recente para a mais antiga (até 200).
CREATE FUNCTION app.product_imported_fraction_history(p_product_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', h.id, 'at', h.created_at, 'author', u.name, 'branch_name', b.name, 'note_id', h.note_id, 'series', h.series, 'number', h.number,
           'supplier_code', h.supplier_code, 'fraction_before', pg_catalog.round(h.quantity_before / h.note_quantity, 3), 'fraction', h.fraction,
           'quantity_before', h.quantity_before, 'quantity_after', h.quantity_after, 'cost_before', h.unit_cost_before,
           'cost_after', h.unit_cost_after, 'stock_changed', h.stock_changed, 'reason', h.reason
         ) ORDER BY h.created_at DESC, h.id DESC), '[]'::jsonb)
    FROM (
      SELECT fc.*, i.note_id, i.supplier_code, i.note_quantity, n.series, n.number
        FROM public.imported_stock_note_item i
        JOIN public.imported_fraction_change fc ON fc.item_id = i.id AND fc.deleted_at IS NULL
        JOIN public.imported_stock_note n ON n.id = i.note_id
       WHERE i.product_id = p_product_id AND fc.economic_group_id = app.current_user_group()
         AND app.can_see_imported_note(n.branch_id, n.counterpart_branch_id)
       ORDER BY fc.created_at DESC, fc.id DESC
       LIMIT 200
    ) h
    JOIN public.branch b ON b.id = h.branch_id
    LEFT JOIN public.user_account u ON u.id = h.changed_by
$$;

-- ===== Recálculo do custo: o da 0371, que agora entende a correção da nota importada =====

CREATE OR REPLACE FUNCTION app.restate_product_cost(p_product_id uuid, p_branch_id uuid) RETURNS boolean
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
  v_moved numeric;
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
        IF (v_end.purchase_invoice_item_id = v_row.purchase_invoice_item_id OR v_end.imported_stock_item_id = v_row.imported_stock_item_id)
           AND v_end.created_at = v_row.created_at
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
      IF v_row.imported_stock_item_id IS NOT NULL THEN
        -- Nota importada: só o que a correção mexeu mesmo no estoque (saldo já contado não muda).
        SELECT COALESCE(pg_catalog.sum(m.quantity), 0) INTO v_moved FROM public.stock_movement m
         WHERE m.imported_stock_item_id = v_row.imported_stock_item_id AND m.branch_id = p_branch_id AND m.reversal_of IS NULL
           AND m.deleted_at IS NULL AND m.created_at > v_row.created_at;
        v_delta := v_delta + v_moved;
      ELSIF v_moves[i] THEN
        v_delta := v_delta + v_quantity - v_row.entry_quantity;
      END IF;
    ELSIF v_role[i] = 'fix_in' THEN
      -- Daqui em diante o saldo registrado já tem esta correção.
      IF v_row.imported_stock_item_id IS NOT NULL THEN
        SELECT COALESCE(pg_catalog.sum(m.quantity), 0) INTO v_moved FROM public.stock_movement m
         WHERE m.imported_stock_item_id = v_row.imported_stock_item_id AND m.branch_id = p_branch_id AND m.reversal_of IS NULL
           AND m.deleted_at IS NULL AND m.created_at = v_row.created_at;
        v_delta := v_delta - v_moved;
      ELSIF v_moves[v_root[i]] THEN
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

-- ===== Histórico de preços: o da 0371, com o número da nota importada no recálculo =====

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
      LEFT JOIN public.imported_stock_note_item ni ON ni.id = COALESCE(pc.imported_stock_item_id, fix.imported_stock_item_id)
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

-- ===== Detalhe da nota importada: o da 0065, com a correção de cada item =====

CREATE OR REPLACE FUNCTION app.imported_note_detail(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', n.id, 'branch_name', b.name, 'counterpart_branch_name', cb.name, 'kind', n.kind, 'access_key', n.access_key,
    'series', n.series, 'number', n.number, 'emitted_at', n.emitted_at, 'protocol', n.protocol, 'cfop', n.cfop,
    'supplier_id', n.supplier_id, 'supplier_name', s.legal_name, 'party_document', n.party_document, 'party_name', n.party_name,
    'total', n.total, 'canceled_at', n.canceled_at, 'imported_at', n.created_at, 'import_id', n.import_id, 'file_name', d.file_name,
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'line', i.line, 'product_id', i.product_id, 'product_code', p.code, 'product_name', p.display_name,
        'supplier_code', i.supplier_code, 'note_quantity', i.note_quantity, 'quantity', i.quantity, 'unit', i.unit,
        'total', i.total, 'unit_cost', i.unit_cost, 'cfop', i.cfop, 'batches', i.batches,
        -- A última correção do fracionamento, se houve.
        'correction', (
          SELECT pg_catalog.jsonb_build_object('at', fc.created_at, 'by', u.name, 'reason', fc.reason, 'quantity_before', fc.quantity_before,
                                               'cost_before', fc.unit_cost_before, 'stock_changed', fc.stock_changed)
            FROM public.imported_fraction_change fc
            LEFT JOIN public.user_account u ON u.id = fc.changed_by
           WHERE fc.item_id = i.id AND fc.deleted_at IS NULL
           ORDER BY fc.id DESC LIMIT 1)
      ) ORDER BY i.line)
        FROM public.imported_stock_note_item i JOIN public.product p ON p.id = i.product_id
       WHERE i.note_id = n.id AND i.deleted_at IS NULL
    ), '[]'::jsonb)
  )
    FROM public.imported_stock_note n
    JOIN public.branch b ON b.id = n.branch_id
    LEFT JOIN public.branch cb ON cb.id = n.counterpart_branch_id
    LEFT JOIN public.supplier s ON s.id = n.supplier_id
    JOIN public.document_import d ON d.id = n.import_id
   WHERE n.id = p_id AND n.deleted_at IS NULL
     AND n.economic_group_id = app.current_user_group()
     AND app.can_see_imported_note(n.branch_id, n.counterpart_branch_id)
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.imported_fraction_preview(), app.reprocess_imported_fractions(jsonb, text),
  app.product_imported_fraction_history(uuid) TO farmaerp_app;
