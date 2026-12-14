-- Entrada de notas de compra passa a ler o cadastro de operações (0254).
-- Cada item da nota tem uma operação, achada pelo CFOP: o CFOP do XML é o do fornecedor (saída),
-- então antes ele é convertido para o CFOP de entrada. Os parâmetros da operação decidem, no
-- lançamento, se o item movimenta estoque, gera contas a pagar e atualiza o custo.
-- Item sem operação (CFOP sem conversão ou fora do cadastro) entra como compra, igual a antes.

-- Conversão do CFOP do fornecedor (5, 6 ou 7) para o CFOP de entrada (1, 2 ou 3), por grupo.
CREATE TABLE fiscal_cfop_entry_map (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  supplier_cfop text NOT NULL CONSTRAINT fiscal_cfop_entry_map_supplier_cfop_check CHECK (supplier_cfop ~ '^[5-7][0-9]{3}$'),
  entry_cfop text NOT NULL CONSTRAINT fiscal_cfop_entry_map_entry_cfop_check CHECK (entry_cfop ~ '^[1-3][0-9]{3}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX fiscal_cfop_entry_map_key ON fiscal_cfop_entry_map (economic_group_id, supplier_cfop) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.fiscal_cfop_entry_map');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON fiscal_cfop_entry_map
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'supplier_cfop');
CREATE POLICY fiscal_cfop_entry_map_select ON fiscal_cfop_entry_map FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_fiscal_cfop_entry_map WITH (security_invoker = true) AS
  SELECT * FROM fiscal_cfop_entry_map WHERE deleted_at IS NULL;

-- Conversões mais comuns da compra para revenda e da bonificação. O grupo pode mudar.
CREATE FUNCTION app.create_default_cfop_entry_map(p_group_id uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.fiscal_cfop_entry_map (economic_group_id, supplier_cfop, entry_cfop)
  SELECT p_group_id, t.supplier_cfop, t.entry_cfop
    FROM (VALUES ('5101', '1102'), ('5102', '1102'), ('6101', '2102'), ('6102', '2102'),
                 ('5401', '1403'), ('5403', '1403'), ('5405', '1403'), ('6401', '2403'), ('6403', '2403'), ('6404', '2403'),
                 ('5910', '1910'), ('6910', '2910')) AS t(supplier_cfop, entry_cfop)
   WHERE NOT EXISTS (SELECT 1 FROM public.fiscal_cfop_entry_map m WHERE m.economic_group_id = p_group_id)
$$;
CREATE FUNCTION app.create_default_cfop_entry_map_on_group() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.create_default_cfop_entry_map(NEW.id);
  RETURN NULL;
END;
$$;
CREATE TRIGGER create_default_cfop_entry_map AFTER INSERT ON economic_group
  FOR EACH ROW EXECUTE FUNCTION app.create_default_cfop_entry_map_on_group();
SELECT app.create_default_cfop_entry_map(id) FROM economic_group WHERE deleted_at IS NULL;

-- Bonificação para os grupos que já existem, inativa: enquanto o grupo não ativar, nada muda.
INSERT INTO fiscal_operation (economic_group_id, name, direction, kind, moves_stock, generates_finance, updates_cost, is_active)
SELECT g.id, 'BONIFICACAO', 'entry', 'bonus', true, false, false, false
  FROM economic_group g
 WHERE g.deleted_at IS NULL
   AND NOT EXISTS (SELECT 1 FROM fiscal_operation o
                    WHERE o.economic_group_id = g.id AND o.deleted_at IS NULL AND o.direction = 'entry'
                      AND (o.kind = 'bonus' OR lower(o.name) = 'bonificacao'));
INSERT INTO fiscal_operation_cfop (economic_group_id, operation_id, cfop)
SELECT o.economic_group_id, o.id, c.cfop
  FROM fiscal_operation o CROSS JOIN (VALUES ('1910'), ('2910')) AS c(cfop)
 WHERE o.name = 'BONIFICACAO' AND o.kind = 'bonus' AND o.direction = 'entry' AND o.deleted_at IS NULL AND NOT o.is_active
   AND NOT EXISTS (SELECT 1 FROM fiscal_operation_cfop x WHERE x.operation_id = o.id)
   AND NOT EXISTS (SELECT 1 FROM fiscal_operation_cfop x
                    WHERE x.economic_group_id = o.economic_group_id AND x.cfop = c.cfop AND x.deleted_at IS NULL);

-- Operação do item. Vazia: vale a do cadastro pelo CFOP, até o lançamento, que grava a usada.
-- operation_manual marca a escolha feita à mão, que o lançamento respeita.
ALTER TABLE purchase_invoice_item
  ADD COLUMN operation_id uuid REFERENCES fiscal_operation (id),
  ADD COLUMN operation_manual boolean NOT NULL DEFAULT false,
  ADD CONSTRAINT purchase_invoice_item_operation_manual_check CHECK (NOT operation_manual OR operation_id IS NOT NULL);
CREATE INDEX purchase_invoice_item_operation_idx ON purchase_invoice_item (operation_id) WHERE operation_id IS NOT NULL;

ALTER TABLE purchase_invoice_audit DROP CONSTRAINT purchase_invoice_audit_kind_check;
ALTER TABLE purchase_invoice_audit ADD CONSTRAINT purchase_invoice_audit_kind_check CHECK (kind IN (
  'linked', 'unlinked', 'batch_added', 'batch_removed', 'cost_released', 'discarded', 'fraction_changed', 'returned',
  'arrived', 'checkin_counted', 'checkin_accepted', 'payable_confirmed', 'prices_updated', 'operation_confirmed',
  'item_operation_changed'));

-- Nota em que nenhum item gera financeiro é confirmada sem título.
ALTER TABLE purchase_payable_confirmation DROP CONSTRAINT purchase_payable_confirmation_payable_total_check;
ALTER TABLE purchase_payable_confirmation ADD CONSTRAINT purchase_payable_confirmation_payable_total_check CHECK (payable_total >= 0);

-- CFOP de entrada de um CFOP de nota: o próprio, se já for de entrada; senão, o da conversão do grupo.
CREATE FUNCTION app.entry_cfop(p_group_id uuid, p_cfop text) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN p_cfop ~ '^[1-3][0-9]{3}$' THEN p_cfop
              ELSE (SELECT m.entry_cfop FROM public.fiscal_cfop_entry_map m
                     WHERE m.economic_group_id = p_group_id AND m.supplier_cfop = p_cfop AND m.deleted_at IS NULL) END
$$;

-- Operação que vale para o item e os parâmetros dela. Sem operação, tudo ligado: é a compra de sempre.
CREATE FUNCTION app.purchase_item_flags(p_item public.purchase_invoice_item)
RETURNS TABLE (operation_id uuid, moves_stock boolean, generates_finance boolean, updates_cost boolean)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT o.id, COALESCE(o.moves_stock, true), COALESCE(o.generates_finance, true), COALESCE(o.updates_cost, true)
    FROM (SELECT COALESCE(p_item.operation_id,
                          app.fiscal_operation_for_cfop(p_item.economic_group_id, app.entry_cfop(p_item.economic_group_id, p_item.cfop))) AS id) pick
    LEFT JOIN public.fiscal_operation o ON o.id = pick.id
$$;

-- O que a nota gera de financeiro: o total menos o valor dos itens de operação sem financeiro.
CREATE FUNCTION app.purchase_payable_base(p_invoice public.purchase_invoice) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
           -- Nenhum item gera financeiro: nada a pagar, mesmo com frete ou despesa fora dos itens.
           WHEN pg_catalog.count(*) > 0 AND pg_catalog.count(*) FILTER (WHERE f.generates_finance) = 0 THEN 0
           ELSE GREATEST(p_invoice.invoice_total
                         - COALESCE(pg_catalog.sum(app.purchase_item_value(it)) FILTER (WHERE NOT f.generates_finance), 0), 0)
         END
    FROM public.purchase_invoice_item it
    CROSS JOIN LATERAL app.purchase_item_flags(it) f
   WHERE it.invoice_id = p_invoice.id AND it.deleted_at IS NULL
$$;

-- Carga inicial das operações, agora com a bonificação.
CREATE OR REPLACE FUNCTION app.create_default_fiscal_operations(p_group_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  v_row record;
  v_id uuid;
BEGIN
  IF EXISTS (SELECT 1 FROM public.fiscal_operation o WHERE o.economic_group_id = p_group_id) THEN
    RETURN;
  END IF;
  FOR v_row IN
    SELECT * FROM (VALUES
      ('COMPRA DE MERCADORIA', 'entry', 'purchase', true, true, true, 1, false, ARRAY['1102', '1403', '2102', '2403']),
      ('DEVOLUCAO DE VENDA', 'entry', 'sale_return', true, false, false, 4, true, ARRAY['1202', '1411', '2202', '2411']),
      ('TRANSFERENCIA DE MERCADORIA', 'entry', 'transfer', true, false, false, 1, false, ARRAY['1152', '1409', '2152', '2409']),
      ('BONIFICACAO', 'entry', 'bonus', true, false, false, 1, false, ARRAY['1910', '2910']),
      ('VENDA', 'exit', 'sale', true, true, false, 1, false, ARRAY['5102', '5405', '6102', '6108']),
      ('DEVOLUCAO DE COMPRA', 'exit', 'purchase_return', true, false, false, 4, true, ARRAY['5202', '5411', '6202', '6411']),
      ('TRANSFERENCIA DE MERCADORIA', 'exit', 'transfer', true, false, false, 1, false, ARRAY['5152', '5409', '6152', '6409'])
    ) AS t(name, direction, kind, moves_stock, generates_finance, updates_cost, purpose, requires_reference, cfops)
  LOOP
    INSERT INTO public.fiscal_operation
      (economic_group_id, name, direction, kind, moves_stock, generates_finance, updates_cost, purpose, requires_reference, is_active)
    -- A bonificação nasce inativa: enquanto o grupo não ativar, a nota bonificada entra como compra.
    VALUES (p_group_id, v_row.name, v_row.direction, v_row.kind, v_row.moves_stock, v_row.generates_finance,
            v_row.updates_cost, v_row.purpose, v_row.requires_reference, v_row.kind <> 'bonus')
    RETURNING id INTO v_id;
    INSERT INTO public.fiscal_operation_cfop (economic_group_id, operation_id, cfop)
    SELECT p_group_id, v_id, c FROM pg_catalog.unnest(v_row.cfops) AS c;
  END LOOP;
END;
$$;

-- Lançamento da nota: a operação de cada item decide estoque e custo.
CREATE OR REPLACE FUNCTION app.post_purchase_invoice(p_invoice_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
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
  v_kind text;
  v_op record;
  v_stock boolean;
  v_entry_cost numeric;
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
    SELECT p.kind INTO v_kind FROM public.product p WHERE p.id = item.product_id;
    IF v_kind = 'service' THEN
      RAISE EXCEPTION 'Serviço não entra por nota de compra.'
        USING ERRCODE = 'FA692', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    END IF;
    -- Operação do item (cadastro de operações): decide estoque e custo. Sem operação, vale como compra.
    SELECT * INTO v_op FROM app.purchase_item_flags(item);
    v_stock := app.kind_has_stock(v_kind) AND v_op.moves_stock;
    PERFORM app.lock_product_cost(item.product_id, target.branch_id);
    SELECT * INTO checked FROM app.purchase_item_check(item.id);
    IF checked.out_cost_status = 'invalid' THEN
      RAISE EXCEPTION 'Os dados da nota são inválidos.'
        USING ERRCODE = 'FA931', DETAIL = pg_catalog.format('Item %s sem quantidade no estoque.', item.item_number);
    ELSIF checked.out_cost_status = 'locked' AND v_op.updates_cost THEN
      RAISE EXCEPTION 'O custo de um item passou da tolerância e precisa ser liberado.'
        USING ERRCODE = 'FA935', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    ELSIF checked.out_batch_status IN ('missing', 'mismatch') AND v_stock THEN
      RAISE EXCEPTION 'Os lotes do item estão incompletos ou inválidos.'
        USING ERRCODE = 'FA936', DETAIL = pg_catalog.format('Item %s em %s.', item.item_number, checked.out_batch_status);
    ELSIF checked.out_batch_status = 'expired' AND v_stock THEN
      RAISE EXCEPTION 'Um lote da nota já está vencido.'
        USING ERRCODE = 'FA937', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    END IF;

    -- Item que não chegou (contado zero): não entra no estoque nem no custo.
    CONTINUE WHEN checked.out_stock_quantity = 0;

    -- Operação que não atualiza o custo: a entrada fica registrada pelo custo médio que o produto já tem,
    -- e a média não muda (nem na ida, nem no estorno). Produto sem custo nenhum fica com o da nota.
    v_entry_cost := CASE WHEN v_op.updates_cost OR checked.out_average_cost IS NULL THEN checked.out_unit_cost
                         ELSE checked.out_average_cost END;
    -- Custo médio: média móvel sobre o saldo da filial. Sem custo ou sem saldo, vale o da entrada.
    stock_before := CASE WHEN v_stock THEN app.branch_stock_quantity(item.product_id, target.branch_id) ELSE 0 END;
    new_average := CASE
      WHEN checked.out_average_cost IS NULL OR stock_before <= 0 THEN v_entry_cost
      ELSE pg_catalog.round(
        (stock_before * checked.out_average_cost + checked.out_stock_quantity * v_entry_cost)
        / (stock_before + checked.out_stock_quantity), 6)
    END;
    INSERT INTO public.product_cost (
      economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost,
      purchase_invoice_item_id
    ) VALUES (
      target.economic_group_id, target.branch_id, item.product_id, new_average, checked.out_average_cost, stock_before,
      checked.out_stock_quantity, v_entry_cost, item.id
    );
    -- A operação usada fica gravada no item: mudar o cadastro depois não muda a nota lançada.
    IF v_op.operation_id IS NOT NULL AND item.operation_id IS DISTINCT FROM v_op.operation_id THEN
      UPDATE public.purchase_invoice_item it SET operation_id = v_op.operation_id WHERE it.id = item.id;
    END IF;

    IF NOT v_stock THEN
      NULL; -- Consumo interno, brinde e operação que não movimenta estoque: o estoque não muda.
    ELSIF checked.out_batch_required THEN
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
    IF v_kind = 'resale' AND item.pmc > 0 AND branch_row.state IS NOT NULL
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

-- Contas a pagar da nota: só o que as operações dos itens geram de financeiro.
CREATE OR REPLACE FUNCTION app.purchase_payable_suggestion(p_invoice purchase_invoice)
 RETURNS TABLE(source text, titles jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $$
  WITH xml AS (
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'number', x.number,
             'due_date', COALESCE(x.due_date, (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date),
             'amount', x.amount) ORDER BY x.line) AS titles
      FROM public.purchase_invoice_installment x
     WHERE x.invoice_id = p_invoice.id AND x.deleted_at IS NULL AND x.amount > 0
  )
  SELECT CASE WHEN xml.titles IS NULL THEN 'suggested' ELSE 'xml' END,
         -- Sem duplicatas no XML: um título com o que a nota gera de financeiro; nada a pagar, lista vazia.
         COALESCE(xml.titles, CASE WHEN app.purchase_payable_base(p_invoice) > 0 THEN pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
           'number', NULL, 'due_date', (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date,
           'amount', app.purchase_payable_base(p_invoice))) ELSE '[]'::jsonb END)
    FROM xml
$$;

CREATE OR REPLACE FUNCTION app.purchase_payable_apportionment(p_invoice_id uuid, p_difference numeric)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $$
  WITH items AS (
    SELECT it.id, it.item_number, it.description, app.purchase_item_value(it) AS value
      FROM public.purchase_invoice_item it
     WHERE it.invoice_id = p_invoice_id AND it.deleted_at IS NULL
       -- Item de operação que não gera financeiro fica fora do rateio.
       AND (SELECT f.generates_finance FROM app.purchase_item_flags(it) f)
  ), base AS (
    SELECT pg_catalog.sum(i.value) AS total FROM items i
  ), shared AS (
    SELECT i.*, CASE WHEN b.total > 0 THEN i.value / b.total ELSE 0 END AS share,
           CASE WHEN b.total > 0 THEN pg_catalog.round(p_difference * i.value / b.total, 2) ELSE 0 END AS rounded,
           pg_catalog.row_number() OVER (ORDER BY i.item_number DESC) AS from_last
      FROM items i CROSS JOIN base b
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'item_id', s.id, 'item_number', s.item_number, 'description', s.description, 'value', s.value,
           'share', pg_catalog.round(s.share * 100, 4),
           'adjustment', CASE WHEN s.from_last = 1
                              THEN p_difference - COALESCE((SELECT pg_catalog.sum(o.rounded) FROM shared o WHERE o.from_last > 1), 0)
                              ELSE s.rounded END)
         ORDER BY s.item_number), '[]'::jsonb)
    FROM shared s
$$;

CREATE OR REPLACE FUNCTION app.confirm_purchase_payable(p_invoice_id uuid, p_titles jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_suggestion record;
  v_titles jsonb;
  v_total numeric;
  v_confirmation_id uuid;
  v_apportionment jsonb;
  v_base numeric;
BEGIN
  PERFORM app.require_purchase_permission('purchases.post', v_invoice.branch_id);
  IF v_invoice.status <> 'review' THEN
    RAISE EXCEPTION 'Esta nota não pode ser lançada.'
      USING ERRCODE = 'FA938', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', v_invoice.id, v_invoice.status);
  END IF;
  -- O que a nota gera de financeiro: o total menos os itens de operação sem financeiro.
  v_base := app.purchase_payable_base(v_invoice);
  SELECT * INTO v_suggestion FROM app.purchase_payable_suggestion(v_invoice);
  v_titles := COALESCE(p_titles, v_suggestion.titles);
  -- Títulos: lista de 1 a 120, cada um com vencimento (data) e valor positivo de até 2 casas.
  -- Só a nota que não gera financeiro é confirmada sem título.
  IF pg_catalog.jsonb_typeof(v_titles) <> 'array' OR pg_catalog.jsonb_array_length(v_titles) > 120
     OR (pg_catalog.jsonb_array_length(v_titles) = 0 AND v_base > 0) THEN
    RAISE EXCEPTION 'Os títulos a pagar são inválidos.' USING ERRCODE = 'FA633', DETAIL = 'Lista dos títulos.';
  END IF;
  BEGIN
    SELECT COALESCE(pg_catalog.sum((t ->> 'amount')::numeric), 0) INTO v_total FROM pg_catalog.jsonb_array_elements(v_titles) t;
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(v_titles) t
       WHERE pg_catalog.jsonb_typeof(t) <> 'object' OR pg_catalog.jsonb_typeof(t -> 'amount') <> 'number'
          OR (t ->> 'amount')::numeric <= 0 OR (t ->> 'amount')::numeric <> pg_catalog.round((t ->> 'amount')::numeric, 2)
          OR (t ->> 'due_date') IS NULL OR (t ->> 'due_date') !~ '^\d{4}-\d{2}-\d{2}$' OR (t ->> 'due_date')::date IS NULL
          OR (t ->> 'number' IS NOT NULL AND pg_catalog.length(pg_catalog.btrim(t ->> 'number')) NOT BETWEEN 1 AND 60))
    THEN
      RAISE EXCEPTION 'títulos';
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os títulos a pagar são inválidos.' USING ERRCODE = 'FA633', DETAIL = 'Valor, vencimento ou número de um título.';
  END;

  -- Confirmação anterior (nota estornada): sai com os títulos dela.
  UPDATE public.purchase_payable p SET deleted_at = pg_catalog.now()
   WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL;
  UPDATE public.purchase_payable_confirmation c SET deleted_at = pg_catalog.now()
   WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL;

  INSERT INTO public.purchase_payable_confirmation (
    economic_group_id, branch_id, invoice_id, source, edited, invoice_total, payable_total, confirmed_by
  ) VALUES (
    v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_suggestion.source,
    p_titles IS NOT NULL AND p_titles <> v_suggestion.titles, v_base, v_total, app.current_user_id()
  ) RETURNING id INTO v_confirmation_id;
  INSERT INTO public.purchase_payable (economic_group_id, branch_id, invoice_id, confirmation_id, supplier_id, line, number, due_date, amount)
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_confirmation_id, v_invoice.supplier_id,
         t.ordinality, NULLIF(pg_catalog.btrim(t.value ->> 'number'), ''), (t.value ->> 'due_date')::date, (t.value ->> 'amount')::numeric
    FROM pg_catalog.jsonb_array_elements(v_titles) WITH ORDINALITY AS t(value, ordinality);

  -- Rateio da diferença no custo de entrada de cada item.
  v_apportionment := app.purchase_payable_apportionment(v_invoice.id, v_total - v_base);
  UPDATE public.purchase_invoice_item it SET cost_adjustment = (a ->> 'adjustment')::numeric
    FROM pg_catalog.jsonb_array_elements(v_apportionment) a
   WHERE it.id = (a ->> 'item_id')::uuid AND it.cost_adjustment IS DISTINCT FROM (a ->> 'adjustment')::numeric;
  -- Item fora do rateio não carrega ajuste de uma confirmação anterior.
  UPDATE public.purchase_invoice_item it SET cost_adjustment = 0
   WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL AND it.cost_adjustment <> 0
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_apportionment) a WHERE (a ->> 'item_id')::uuid = it.id);

  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'payable_confirmed',
          pg_catalog.jsonb_build_object('source', v_suggestion.source, 'edited', p_titles IS NOT NULL AND p_titles <> v_suggestion.titles,
                                        'titles', pg_catalog.jsonb_array_length(v_titles), 'payable_total', v_total,
                                        'invoice_total', v_base, 'difference', v_total - v_base),
          app.current_user_id());

  PERFORM app.post_purchase_invoice(v_invoice.id);
  RETURN pg_catalog.jsonb_build_object('payable_total', v_total, 'difference', v_total - v_base, 'status', 'posted');
END;
$$;

CREATE OR REPLACE FUNCTION app.purchase_payable(p_invoice_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_confirmation public.purchase_payable_confirmation;
  v_suggestion record;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_confirmation FROM public.purchase_payable_confirmation c WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL;
  SELECT * INTO v_suggestion FROM app.purchase_payable_suggestion(v_invoice);
  RETURN pg_catalog.jsonb_build_object(
    -- invoice_total é o que a nota gera de financeiro (a base dos títulos); note_total é o total da nota.
    'invoice_total', app.purchase_payable_base(v_invoice),
    'note_total', v_invoice.invoice_total,
    'excluded_total', v_invoice.invoice_total - app.purchase_payable_base(v_invoice),
    'no_finance', app.purchase_payable_base(v_invoice) = 0 AND pg_catalog.jsonb_array_length(v_suggestion.titles) = 0,
    'source', COALESCE(v_confirmation.source, v_suggestion.source),
    -- O XML ainda não foi lido (as duplicatas podem chegar daqui a pouco).
    'content_pending', v_invoice.content_read_at IS NULL AND v_invoice.content_error IS NULL,
    'suggestion', v_suggestion.titles,
    -- Valor de cada item na nota: a base do rateio que a tela mostra antes de confirmar.
    'items', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'description', it.description, 'value', app.purchase_item_value(it)) ORDER BY it.item_number)
              FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL
               AND (SELECT f.generates_finance FROM app.purchase_item_flags(it) f)), '[]'::jsonb),
    'can_confirm', app.has_permission('purchases.post', v_invoice.branch_id)
                   AND v_invoice.status = 'review'
                   AND EXISTS (SELECT 1 FROM public.purchase_checkin k
                                WHERE k.invoice_id = v_invoice.id AND k.status IN ('done', 'accepted') AND k.deleted_at IS NULL),
    'confirmed', CASE WHEN v_confirmation.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'confirmed_at', v_confirmation.confirmed_at, 'confirmed_by', (SELECT u.name FROM public.user_account u WHERE u.id = v_confirmation.confirmed_by),
      'edited', v_confirmation.edited, 'payable_total', v_confirmation.payable_total, 'invoice_total', v_confirmation.invoice_total,
      'difference', v_confirmation.payable_total - v_confirmation.invoice_total,
      'titles', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount, 'status', p.status) ORDER BY p.line)
                  FROM public.purchase_payable p WHERE p.confirmation_id = v_confirmation.id AND p.deleted_at IS NULL), '[]'::jsonb),
      'apportionment', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'item_number', it.item_number, 'description', it.description, 'value', app.purchase_item_value(it),
                   'adjustment', it.cost_adjustment) ORDER BY it.item_number)
                  FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL), '[]'::jsonb))
    END);
END;
$$;

CREATE OR REPLACE FUNCTION app.purchase_payable_preview(p_invoice_id uuid, p_total numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_base numeric;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  IF p_total IS NULL OR p_total <= 0 OR p_total <> pg_catalog.round(p_total, 2) THEN
    RAISE EXCEPTION 'Os títulos a pagar são inválidos.' USING ERRCODE = 'FA633', DETAIL = 'Total da prévia.';
  END IF;
  v_base := app.purchase_payable_base(v_invoice);
  RETURN pg_catalog.jsonb_build_object(
    'invoice_total', v_base, 'payable_total', p_total, 'difference', p_total - v_base,
    'percent', CASE WHEN v_base > 0 THEN pg_catalog.round((p_total - v_base) * 100 / v_base, 4) END,
    'apportionment', app.purchase_payable_apportionment(v_invoice.id, p_total - v_base));
END;
$$;

-- Lista da tela de operações, agora com a conversão de CFOP.
CREATE OR REPLACE FUNCTION app.fiscal_operations()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
BEGIN
  IF v_group IS NULL OR NOT (app.has_permission_anywhere('fiscal.view') OR app.has_permission_anywhere('fiscal.manage')) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Operações fiscais sem fiscal.view.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'can_manage', app.has_permission_anywhere('fiscal.manage'),
    'operations', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', o.id, 'name', o.name, 'direction', o.direction, 'kind', o.kind, 'moves_stock', o.moves_stock,
               'generates_finance', o.generates_finance, 'updates_cost', o.updates_cost, 'purpose', o.purpose,
               'requires_reference', o.requires_reference, 'is_active', o.is_active,
               'cfops', COALESCE((SELECT pg_catalog.jsonb_agg(c.cfop ORDER BY c.cfop) FROM public.fiscal_operation_cfop c
                                   WHERE c.operation_id = o.id AND c.deleted_at IS NULL), '[]'::jsonb))
             ORDER BY o.direction, pg_catalog.lower(o.name))
        FROM public.fiscal_operation o WHERE o.economic_group_id = v_group AND o.deleted_at IS NULL), '[]'::jsonb),
    -- Conversão do CFOP que vem na nota do fornecedor para o CFOP de entrada.
    'entry_map', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('supplier_cfop', m.supplier_cfop, 'entry_cfop', m.entry_cfop)
                                  ORDER BY m.supplier_cfop)
        FROM public.fiscal_cfop_entry_map m WHERE m.economic_group_id = v_group AND m.deleted_at IS NULL), '[]'::jsonb));
END;
$$;

-- Operação de cada item da nota, para a tela: a que vale, de onde veio e o que ela faz no lançamento.
CREATE FUNCTION app.purchase_invoice_operations(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'can_edit', v_invoice.status = 'review' AND app.has_permission('purchases.manage', v_invoice.branch_id),
    'options', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', o.id, 'name', o.name) ORDER BY pg_catalog.lower(o.name))
        FROM public.fiscal_operation o
       WHERE o.economic_group_id = v_invoice.economic_group_id AND o.deleted_at IS NULL AND o.is_active AND o.direction = 'entry'), '[]'::jsonb),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_id', it.id, 'item_number', it.item_number, 'description', it.description, 'cfop', it.cfop,
               'entry_cfop', app.entry_cfop(it.economic_group_id, it.cfop),
               'operation_id', f.operation_id, 'operation_name', o.name, 'manual', it.operation_manual,
               'moves_stock', f.moves_stock, 'generates_finance', f.generates_finance, 'updates_cost', f.updates_cost)
             ORDER BY it.item_number)
        FROM public.purchase_invoice_item it
        CROSS JOIN LATERAL app.purchase_item_flags(it) f
        LEFT JOIN public.fiscal_operation o ON o.id = f.operation_id
       WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL), '[]'::jsonb));
END;
$$;

-- Escolhe à mão a operação de um item (p_operation_id nulo volta para a do cadastro pelo CFOP).
-- Só antes do lançamento.
CREATE FUNCTION app.set_purchase_item_operation(p_item_id uuid, p_operation_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_item public.purchase_invoice_item;
  v_invoice public.purchase_invoice;
  v_name text;
BEGIN
  SELECT * INTO v_item FROM public.purchase_invoice_item it
   WHERE it.id = p_item_id AND it.deleted_at IS NULL AND it.economic_group_id = app.current_user_group();
  IF v_item.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice_item %s.', p_item_id);
  END IF;
  v_invoice := app.lock_purchase_invoice(v_item.invoice_id);
  PERFORM app.require_purchase_permission('purchases.manage', v_invoice.branch_id);
  IF v_invoice.status <> 'review' THEN
    RAISE EXCEPTION 'A operação do item só pode ser alterada antes do lançamento da nota.'
      USING ERRCODE = 'FA327', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', v_invoice.id, v_invoice.status);
  END IF;
  IF p_operation_id IS NOT NULL THEN
    SELECT o.name INTO v_name FROM public.fiscal_operation o
     WHERE o.id = p_operation_id AND o.economic_group_id = v_invoice.economic_group_id AND o.deleted_at IS NULL
       AND o.is_active AND o.direction = 'entry';
    IF v_name IS NULL THEN
      RAISE EXCEPTION 'A operação escolhida não vale para este item.'
        USING ERRCODE = 'FA328', DETAIL = pg_catalog.format('fiscal_operation %s.', p_operation_id);
    END IF;
  END IF;
  IF v_item.operation_id IS NOT DISTINCT FROM p_operation_id AND v_item.operation_manual = (p_operation_id IS NOT NULL) THEN
    RETURN;
  END IF;
  UPDATE public.purchase_invoice_item it SET operation_id = p_operation_id, operation_manual = p_operation_id IS NOT NULL
   WHERE it.id = v_item.id;
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'item_operation_changed',
          pg_catalog.jsonb_build_object('item_id', v_item.id, 'item_number', v_item.item_number, 'operation', v_name),
          app.current_user_id());
END;
$$;

-- Grava (ou tira, com p_entry_cfop nulo) a conversão de um CFOP do fornecedor.
CREATE FUNCTION app.save_cfop_entry_map(p_supplier_cfop text, p_entry_cfop text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
BEGIN
  IF v_group IS NULL OR NOT app.has_permission_anywhere('fiscal.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Conversão de CFOP sem fiscal.manage.';
  END IF;
  IF p_supplier_cfop IS NULL OR p_supplier_cfop !~ '^[5-7][0-9]{3}$'
     OR (p_entry_cfop IS NOT NULL AND p_entry_cfop !~ '^[1-3][0-9]{3}$') THEN
    RAISE EXCEPTION 'Os dados da conversão de CFOP são inválidos.' USING ERRCODE = 'FA329', DETAIL = 'CFOP do fornecedor ou de entrada.';
  END IF;
  UPDATE public.fiscal_cfop_entry_map m SET deleted_at = pg_catalog.now()
   WHERE m.economic_group_id = v_group AND m.supplier_cfop = p_supplier_cfop AND m.deleted_at IS NULL
     AND m.entry_cfop IS DISTINCT FROM p_entry_cfop;
  IF p_entry_cfop IS NOT NULL THEN
    INSERT INTO public.fiscal_cfop_entry_map (economic_group_id, supplier_cfop, entry_cfop)
    SELECT v_group, p_supplier_cfop, p_entry_cfop
     WHERE NOT EXISTS (SELECT 1 FROM public.fiscal_cfop_entry_map m
                        WHERE m.economic_group_id = v_group AND m.supplier_cfop = p_supplier_cfop AND m.deleted_at IS NULL);
  END IF;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT SELECT ON fiscal_cfop_entry_map, v_fiscal_cfop_entry_map TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.purchase_invoice_operations(uuid), app.set_purchase_item_operation(uuid, uuid),
  app.save_cfop_entry_map(text, text) TO farmaerp_app;
