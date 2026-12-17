-- Up Migration

-- Manutenção de notas: excluir a entrada de uma nota lançada. Desfaz a operação como o estorno
-- (estoque nos mesmos lotes, custo médio pela conta inversa, baixas de pedido de compra, anotações
-- que chegaram) e exclui a nota logicamente, o que libera a chave para importar o mesmo XML de novo.
--   * Preços: o que já foi aplicado continua (a decisão fica como histórico); agendamento que ainda
--     não rodou é cancelado, porque o custo que ele usaria saiu junto com a entrada.
--   * Contas a pagar: título sem nenhuma baixa é excluído (logicamente). Título com baixa, total ou
--     parcial, fica inteiro como está, guardando a chave de acesso da nota. Quando a mesma chave chega
--     de novo na mesma filial, por qualquer caminho, ele volta a ser da nota nova e entra no contas a
--     pagar dela como já lançado: a sugestão e a confirmação consideram só o restante.
--   * Pendências que a entrada criou (carta de correção não recebida, falta da conferência sem
--     devolução) saem com ela; a nota lançada de novo cria as dela.
--   * Nota com devolução ao fornecedor (dos itens ou da falta já emitida) não é excluída.
--   * Quem exclui: permissão purchases.delete na filial (nenhum perfil recebe por padrão; quem recebe
--     é configurado em /perfis). Estoque negativo continua pedindo purchases.negative_stock.

INSERT INTO permission (code, module, name) VALUES ('purchases.delete', 'Compras', 'Excluir entrada de nota');

-- Título mantido de uma entrada excluída, esperando a nota voltar: a chave de acesso dela. Sai quando o
-- título entra no contas a pagar confirmado da nota nova.
ALTER TABLE purchase_payable
  ADD COLUMN kept_access_key text CONSTRAINT purchase_payable_kept_access_key_check CHECK (kept_access_key ~ '^[0-9]{44}$'),
  -- A nota de onde o título veio, quando ele foi recuperado por outra (histórico).
  ADD COLUMN recovered_from_invoice_id uuid REFERENCES purchase_invoice (id);
CREATE INDEX purchase_payable_kept_access_key_idx ON purchase_payable (economic_group_id, kept_access_key)
  WHERE kept_access_key IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX purchase_payable_recovered_from_idx ON purchase_payable (recovered_from_invoice_id) WHERE recovered_from_invoice_id IS NOT NULL;
CREATE OR REPLACE VIEW v_purchase_payable WITH (security_invoker = true) AS SELECT * FROM purchase_payable WHERE deleted_at IS NULL;

-- A nota e a confirmação do título só mudam no título mantido de uma entrada excluída: ele passa para a
-- nota nova com a mesma chave (na mesma filial) e depois para a confirmação dela.
DROP TRIGGER block_immutable_columns ON purchase_payable;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'expense_id', 'supplier_id', 'line', 'number', 'due_date', 'amount');
CREATE FUNCTION app.validate_payable_relink() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF OLD.kept_access_key IS NULL
     OR (NEW.invoice_id IS DISTINCT FROM OLD.invoice_id
         AND NOT EXISTS (SELECT 1 FROM public.purchase_invoice i
                          WHERE i.id = NEW.invoice_id AND i.access_key = OLD.kept_access_key AND i.branch_id = OLD.branch_id))
     OR (NEW.confirmation_id IS DISTINCT FROM OLD.confirmation_id
         AND NOT EXISTS (SELECT 1 FROM public.purchase_payable_confirmation c
                          WHERE c.id = NEW.confirmation_id AND c.invoice_id = NEW.invoice_id)) THEN
    RAISE EXCEPTION 'Este dado não pode ser alterado depois do cadastro.'
      USING ERRCODE = 'FA104', DETAIL = pg_catalog.format('Nota do título %s.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER validate_payable_relink BEFORE UPDATE OF invoice_id, confirmation_id ON purchase_payable
  FOR EACH ROW WHEN (OLD.invoice_id IS DISTINCT FROM NEW.invoice_id OR OLD.confirmation_id IS DISTINCT FROM NEW.confirmation_id)
  EXECUTE FUNCTION app.validate_payable_relink();
REVOKE ALL ON FUNCTION app.validate_payable_relink() FROM PUBLIC;

ALTER TABLE purchase_invoice_audit DROP CONSTRAINT purchase_invoice_audit_kind_check;
ALTER TABLE purchase_invoice_audit ADD CONSTRAINT purchase_invoice_audit_kind_check CHECK (kind IN (
  'linked', 'unlinked', 'batch_added', 'batch_removed', 'cost_released', 'discarded', 'fraction_changed', 'returned',
  'arrived', 'checkin_counted', 'checkin_accepted', 'payable_confirmed', 'prices_updated', 'operation_confirmed',
  'item_operation_changed', 'entry_deleted', 'payables_recovered'));

-- A exclusão da entrada registra a própria auditoria (com os títulos); o descarte continua igual.
CREATE OR REPLACE FUNCTION app.audit_purchase_discard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF OLD.status = 'posted' THEN
    RETURN NULL;
  END IF;
  PERFORM app.record_purchase_audit(NEW.id, 'discarded', pg_catalog.jsonb_build_object('reason', NEW.discard_reason));
  RETURN NULL;
END;
$$;

-- Estorno: a atualização de preços e as decisões caem (a nota lançada de novo começa do zero). Na
-- exclusão da entrada, o preço aplicado fica e a decisão fica como histórico; só o agendamento que
-- ainda não rodou é cancelado.
CREATE OR REPLACE FUNCTION app.reset_purchase_price_update() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    UPDATE public.purchase_price_decision d SET deleted_at = pg_catalog.now()
     WHERE d.invoice_id = NEW.id AND d.deleted_at IS NULL AND d.status = 'scheduled';
    RETURN NULL;
  END IF;
  UPDATE public.purchase_price_update u SET deleted_at = pg_catalog.now() WHERE u.invoice_id = NEW.id AND u.deleted_at IS NULL;
  UPDATE public.purchase_price_decision d SET deleted_at = pg_catalog.now() WHERE d.invoice_id = NEW.id AND d.deleted_at IS NULL;
  RETURN NULL;
END;
$$;

-- Títulos recuperados de uma entrada excluída que ainda não entraram no contas a pagar da nota.
CREATE FUNCTION app.recovered_payables(p_invoice_id uuid) RETURNS SETOF public.purchase_payable
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT * FROM public.purchase_payable p
   WHERE p.invoice_id = p_invoice_id AND p.kept_access_key IS NOT NULL AND p.deleted_at IS NULL
   ORDER BY p.line, p.id
$$;
REVOKE ALL ON FUNCTION app.recovered_payables(uuid) FROM PUBLIC;

-- Nota com devolução ao fornecedor: dos itens (espelho da nota) ou da falta da conferência já emitida.
-- O que voltou ao fornecedor não entra e sai de novo: a entrada não é excluída.
CREATE FUNCTION app.purchase_invoice_has_return(p_invoice_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.purchase_return r WHERE r.invoice_id = p_invoice_id AND r.deleted_at IS NULL)
      OR EXISTS (SELECT 1 FROM public.purchase_shortage s WHERE s.invoice_id = p_invoice_id AND s.deleted_at IS NULL AND s.status = 'issued')
$$;
REVOKE ALL ON FUNCTION app.purchase_invoice_has_return(uuid) FROM PUBLIC;

-- Prévia da exclusão para a tela: o que sai, o que fica e se pode excluir.
CREATE FUNCTION app.purchase_entry_delete_preview(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_has_return boolean;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)
                                  OR app.has_permission('purchases.delete', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  v_has_return := app.purchase_invoice_has_return(v_invoice.id);
  RETURN pg_catalog.jsonb_build_object(
    'status', v_invoice.status,
    'has_return', v_has_return,
    'can_delete', v_invoice.status = 'posted' AND NOT v_has_return AND app.has_permission('purchases.delete', v_invoice.branch_id),
    'items', (SELECT pg_catalog.count(*) FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL),
    'open_titles', (SELECT pg_catalog.count(*) FROM public.purchase_payable p
                     WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL AND p.paid_principal = 0),
    'open_total', (SELECT COALESCE(pg_catalog.sum(p.amount_due), 0) FROM public.purchase_payable p
                    WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL AND p.paid_principal = 0),
    'kept_titles', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount, 'amount_due', p.amount_due,
               'paid', p.paid_principal, 'status', p.status) ORDER BY p.line)
        FROM public.purchase_payable p
       WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL AND p.paid_principal > 0), '[]'::jsonb),
    'scheduled_prices', (SELECT pg_catalog.count(*) FROM public.purchase_price_decision d
                          WHERE d.invoice_id = v_invoice.id AND d.deleted_at IS NULL AND d.status = 'scheduled'),
    'order_receipts', (SELECT pg_catalog.count(DISTINCT r.order_id) FROM public.purchase_order_receipt r
                        WHERE r.invoice_id = v_invoice.id AND r.deleted_at IS NULL));
END;
$$;

-- Exclui a entrada da nota lançada. Devolve quantos títulos foram excluídos e quantos ficaram.
CREATE FUNCTION app.delete_purchase_entry(p_invoice_id uuid, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  clean_reason text := app.require_reason(p_reason);
  v_removed integer;
  v_kept integer;
  v_kept_paid numeric;
BEGIN
  PERFORM app.require_purchase_permission('purchases.delete', target.branch_id);
  IF pg_catalog.length(clean_reason) > 500 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Motivo com mais de 500 caracteres.';
  END IF;
  IF target.status <> 'posted' THEN
    RAISE EXCEPTION 'Esta nota não está lançada.'
      USING ERRCODE = 'FA939', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', target.id, target.status);
  END IF;
  IF app.purchase_invoice_has_return(target.id) THEN
    RAISE EXCEPTION 'Esta nota tem devolução ao fornecedor e a entrada não pode ser excluída.'
      USING ERRCODE = 'FA347', DETAIL = pg_catalog.format('purchase_invoice %s.', target.id);
  END IF;

  -- Estoque, custo médio e liberações de custo, como no estorno.
  PERFORM app.unpost_purchase_invoice(target, pg_catalog.format('Entrada da nota %s excluída: %s', target.number, clean_reason));
  -- Pendências da nota que a entrada criou: carta de correção ainda não recebida e falta da conferência
  -- ainda sem devolução. A nota lançada de novo cria as dela.
  UPDATE public.purchase_correction c SET deleted_at = pg_catalog.now()
   WHERE c.invoice_id = target.id AND c.deleted_at IS NULL AND c.status IN ('open', 'requested');
  UPDATE public.purchase_shortage s SET deleted_at = pg_catalog.now()
   WHERE s.invoice_id = target.id AND s.deleted_at IS NULL AND s.status = 'pending';

  -- Contas a pagar: sem baixa sai; com baixa fica inteiro, guardando a chave para a nota voltar.
  UPDATE public.purchase_payable p SET deleted_at = pg_catalog.now()
   WHERE p.invoice_id = target.id AND p.deleted_at IS NULL AND p.paid_principal = 0;
  GET DIAGNOSTICS v_removed = ROW_COUNT;
  UPDATE public.purchase_payable p SET kept_access_key = target.access_key
   WHERE p.invoice_id = target.id AND p.deleted_at IS NULL AND p.paid_principal > 0;
  GET DIAGNOSTICS v_kept = ROW_COUNT;
  SELECT COALESCE(pg_catalog.sum(p.paid_principal), 0) INTO v_kept_paid FROM public.purchase_payable p
   WHERE p.invoice_id = target.id AND p.deleted_at IS NULL AND p.paid_principal > 0;
  UPDATE public.purchase_payable_confirmation c SET deleted_at = pg_catalog.now()
   WHERE c.invoice_id = target.id AND c.deleted_at IS NULL;

  -- A saída do lançamento desfaz as baixas de pedido e as anotações (gatilhos do status); a exclusão
  -- lógica libera a chave.
  UPDATE public.purchase_invoice
     SET status = 'review', deleted_at = pg_catalog.clock_timestamp(), discard_reason = clean_reason
   WHERE id = target.id;

  PERFORM app.record_purchase_audit(target.id, 'entry_deleted', pg_catalog.jsonb_build_object(
    'reason', clean_reason, 'removed_titles', v_removed, 'kept_titles', v_kept, 'kept_paid', v_kept_paid));
  RETURN pg_catalog.jsonb_build_object('removed_titles', v_removed, 'kept_titles', v_kept);
END;
$$;

-- A nota que chega de novo (qualquer caminho) recupera os títulos mantidos da entrada excluída com a
-- mesma chave, na mesma filial. O resumo do DF-e volta a apontar para a nota nova.
CREATE FUNCTION app.recover_kept_payables() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count integer;
  v_total numeric;
BEGIN
  UPDATE public.purchase_payable p
     SET invoice_id = NEW.id, recovered_from_invoice_id = p.invoice_id
   WHERE p.economic_group_id = NEW.economic_group_id AND p.kept_access_key = NEW.access_key AND p.branch_id = NEW.branch_id
     AND p.deleted_at IS NULL AND p.invoice_id <> NEW.id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  IF v_count > 0 THEN
    SELECT pg_catalog.sum(p.amount) INTO v_total FROM public.purchase_payable p
     WHERE p.invoice_id = NEW.id AND p.kept_access_key IS NOT NULL AND p.deleted_at IS NULL;
    PERFORM app.record_purchase_audit(NEW.id, 'payables_recovered', pg_catalog.jsonb_build_object('titles', v_count, 'amount', v_total));
  END IF;
  UPDATE public.purchase_invoice_summary s SET invoice_id = NEW.id
   WHERE s.economic_group_id = NEW.economic_group_id AND s.access_key = NEW.access_key AND s.deleted_at IS NULL
     AND s.invoice_id IS NOT NULL AND s.invoice_id <> NEW.id
     AND EXISTS (SELECT 1 FROM public.purchase_invoice o WHERE o.id = s.invoice_id AND o.deleted_at IS NOT NULL);
  RETURN NULL;
END;
$$;
CREATE TRIGGER recover_kept_payables AFTER INSERT ON purchase_invoice
  FOR EACH ROW EXECUTE FUNCTION app.recover_kept_payables();
REVOKE ALL ON FUNCTION app.recover_kept_payables() FROM PUBLIC;

-- Sugestão dos títulos: as duplicatas do XML ou, sem elas, um título com o que a nota gera de
-- financeiro. Com títulos recuperados, fica só o restante: as duplicatas que eles já cobrem (pelo
-- número ou pelo vencimento e valor) saem. Sem duplicatas, ou se as que sobram mais os recuperados não
-- fecham o valor (o contas a pagar tinha sido ajustado à mão), o título sugerido é a diferença.
CREATE OR REPLACE FUNCTION app.purchase_payable_suggestion(p_invoice public.purchase_invoice)
RETURNS TABLE (source text, titles jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH recovered AS (
    SELECT r.number, r.due_date, r.amount FROM app.recovered_payables(p_invoice.id) r
  ), marked AS (
    SELECT x.*, EXISTS (
             SELECT 1 FROM recovered r
              WHERE (r.number IS NOT NULL AND x.number IS NOT NULL AND pg_catalog.lower(pg_catalog.btrim(r.number)) = pg_catalog.lower(pg_catalog.btrim(x.number)))
                 OR (r.due_date = COALESCE(x.due_date, (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date) AND r.amount = x.amount)) AS covered
      FROM public.purchase_invoice_installment x
     WHERE x.invoice_id = p_invoice.id AND x.deleted_at IS NULL AND x.amount > 0
  ), xml AS (
    SELECT pg_catalog.count(*) AS total_count,
           COALESCE(pg_catalog.sum(x.amount) FILTER (WHERE NOT x.covered), 0) AS rest_total,
           pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'number', x.number,
             'due_date', COALESCE(x.due_date, (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date),
             'amount', x.amount) ORDER BY x.line) FILTER (WHERE NOT x.covered) AS titles
      FROM marked x
  ), rest AS (
    SELECT app.purchase_payable_base(p_invoice) - COALESCE((SELECT pg_catalog.sum(r.amount) FROM recovered r), 0) AS amount,
           EXISTS (SELECT 1 FROM recovered) AS has_recovered
  ), choice AS (
    -- As duplicatas valem sem recuperados (como sempre) ou quando, com eles, fecham o valor.
    SELECT xml.*, rest.amount AS rest_amount, xml.total_count > 0 AND (NOT rest.has_recovered OR xml.rest_total = rest.amount) AS use_xml
      FROM xml CROSS JOIN rest
  )
  SELECT CASE WHEN c.use_xml THEN 'xml' ELSE 'suggested' END,
         CASE WHEN c.use_xml THEN COALESCE(c.titles, '[]'::jsonb)
              -- Sem duplicatas no XML: um título com o que falta; nada a pagar, lista vazia.
              WHEN c.rest_amount > 0 THEN pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
                'number', NULL, 'due_date', (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date, 'amount', c.rest_amount))
              ELSE '[]'::jsonb END
    FROM choice c
$$;

-- Confirma os títulos e lança a nota. Os títulos recuperados de uma entrada excluída entram nesta
-- confirmação como estão (com as baixas) e somam no total: os títulos informados são o restante.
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
  v_recovered_total numeric;
  v_recovered_count integer;
  v_first_line integer;
BEGIN
  PERFORM app.require_purchase_permission('purchases.post', v_invoice.branch_id);
  IF v_invoice.status <> 'review' THEN
    RAISE EXCEPTION 'Esta nota não pode ser lançada.'
      USING ERRCODE = 'FA938', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', v_invoice.id, v_invoice.status);
  END IF;
  -- O que a nota gera de financeiro: o total menos os itens de operação sem financeiro.
  v_base := app.purchase_payable_base(v_invoice);
  SELECT COALESCE(pg_catalog.sum(r.amount), 0), pg_catalog.count(*), COALESCE(pg_catalog.max(r.line), 0)
    INTO v_recovered_total, v_recovered_count, v_first_line
    FROM app.recovered_payables(v_invoice.id) r;
  SELECT * INTO v_suggestion FROM app.purchase_payable_suggestion(v_invoice);
  v_titles := COALESCE(p_titles, v_suggestion.titles);
  -- Títulos: lista de até 120 (com os recuperados), cada um com vencimento (data) e valor positivo de
  -- até 2 casas. Só a nota que não gera financeiro, ou já coberta pelos recuperados, vai sem título.
  IF pg_catalog.jsonb_typeof(v_titles) <> 'array' OR v_first_line + pg_catalog.jsonb_array_length(v_titles) > 120
     OR (pg_catalog.jsonb_array_length(v_titles) = 0 AND v_base > 0 AND v_recovered_count = 0) THEN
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
  v_total := v_total + v_recovered_total;
  -- Desconto, acréscimo e taxa de boleto de cada título (opcionais): o valor a pagar fica positivo.
  -- Não entram no custo dos itens: o rateio continua pelo valor dos títulos.
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(v_titles) t
     WHERE app.payable_adjustment(t -> 'discount') IS NULL OR app.payable_adjustment(t -> 'surcharge') IS NULL
        OR app.payable_adjustment(t -> 'bank_fee') IS NULL
        OR (t ->> 'amount')::numeric - app.payable_adjustment(t -> 'discount') + app.payable_adjustment(t -> 'surcharge')
           + app.payable_adjustment(t -> 'bank_fee') <= 0)
  THEN
    RAISE EXCEPTION 'Os valores de desconto, acréscimo ou taxa de boleto do título são inválidos.' USING ERRCODE = 'FA343', DETAIL = 'Título da nota.';
  END IF;

  -- Confirmação anterior (nota estornada): sai com os títulos dela. Os recuperados ficam.
  UPDATE public.purchase_payable p SET deleted_at = pg_catalog.now()
   WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL AND p.kept_access_key IS NULL;
  UPDATE public.purchase_payable_confirmation c SET deleted_at = pg_catalog.now()
   WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL;

  INSERT INTO public.purchase_payable_confirmation (
    economic_group_id, branch_id, invoice_id, source, edited, invoice_total, payable_total, confirmed_by
  ) VALUES (
    v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_suggestion.source,
    p_titles IS NOT NULL AND p_titles <> v_suggestion.titles, v_base, v_total, app.current_user_id()
  ) RETURNING id INTO v_confirmation_id;
  -- Os recuperados entram nesta confirmação com o número de linha deles; os novos vêm depois.
  UPDATE public.purchase_payable p SET confirmation_id = v_confirmation_id, kept_access_key = NULL
   WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL AND p.kept_access_key IS NOT NULL;
  INSERT INTO public.purchase_payable (
    economic_group_id, branch_id, invoice_id, confirmation_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee)
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_confirmation_id, v_invoice.supplier_id,
         v_first_line + t.ordinality, NULLIF(pg_catalog.btrim(t.value ->> 'number'), ''), (t.value ->> 'due_date')::date, (t.value ->> 'amount')::numeric,
         app.payable_adjustment(t.value -> 'discount'), app.payable_adjustment(t.value -> 'surcharge'), app.payable_adjustment(t.value -> 'bank_fee')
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
                                        'titles', pg_catalog.jsonb_array_length(v_titles) + v_recovered_count, 'payable_total', v_total,
                                        'invoice_total', v_base, 'difference', v_total - v_base)
          || CASE WHEN v_recovered_count > 0 THEN pg_catalog.jsonb_build_object('recovered', v_recovered_count) ELSE '{}'::jsonb END,
          app.current_user_id());

  PERFORM app.post_purchase_invoice(v_invoice.id);
  RETURN pg_catalog.jsonb_build_object('payable_total', v_total, 'difference', v_total - v_base, 'status', 'posted');
END;
$$;

-- Para a tela: a sugestão (ou o que foi confirmado), a fonte, o rateio e os títulos recuperados de uma
-- entrada excluída (já lançados, com as baixas), que ainda vão entrar na confirmação.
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
    'recovered', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'line', r.line, 'number', r.number, 'due_date', r.due_date, 'amount', r.amount, 'amount_due', r.amount_due,
                   'paid', r.paid_principal, 'status', r.status) ORDER BY r.line)
                  FROM app.recovered_payables(v_invoice.id) r), '[]'::jsonb),
    'recovered_total', (SELECT COALESCE(pg_catalog.sum(r.amount), 0) FROM app.recovered_payables(v_invoice.id) r),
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
                   'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount, 'status', p.status,
                   'discount', p.discount, 'surcharge', p.surcharge, 'bank_fee', p.bank_fee, 'amount_due', p.amount_due,
                   'recovered', p.recovered_from_invoice_id IS NOT NULL) ORDER BY p.line)
                  FROM public.purchase_payable p WHERE p.confirmation_id = v_confirmation.id AND p.deleted_at IS NULL), '[]'::jsonb),
      'apportionment', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'item_number', it.item_number, 'description', it.description, 'value', app.purchase_item_value(it),
                   'adjustment', it.cost_adjustment) ORDER BY it.item_number)
                  FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL), '[]'::jsonb))
    END);
END;
$$;

REVOKE ALL ON FUNCTION app.purchase_entry_delete_preview(uuid), app.delete_purchase_entry(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_entry_delete_preview(uuid), app.delete_purchase_entry(uuid, text) TO farmaerp_app;
