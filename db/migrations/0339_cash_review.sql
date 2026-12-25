-- Up Migration

-- Fechamento de caixa na retaguarda (pedido de 25/12/2026).
--  * O caixa fechado no PDV fica EM CONFERÊNCIA (status closed, sem reviewed_at) até alguém concluir;
--    concluído, nada muda nele, a não ser reabrindo com motivo. Os já fechados entram como concluídos.
--  * O extrato do caixa (app.cash_session_ledger) junta tudo o que entrou e saiu, em linhas por tipo de
--    pagamento. É a única conta: o esperado do fechamento e os totais da tela saem dele.
--  * A forma de pagamento pode ser trocada entre dinheiro, crédito, débito e PIX. O valor não muda (o
--    pagamento em dinheiro com troco vira o valor líquido) e o esperado gravado no fechamento acompanha.
--    A NFC-e emitida e o desconto da venda continuam como estavam.
--  * O valor informado pelo operador nunca é apagado: a correção vai em adjusted, com motivo.
--  * Tudo fica em cash_session_event: quem, quando, o que era e o que ficou.

INSERT INTO permission (code, module, name) VALUES
  ('cash.review', 'Financeiro', 'Conferir caixa: trocar a forma de pagamento, alterar o valor informado, concluir e reabrir');

ALTER TABLE cash_session
  ADD COLUMN reviewed_at timestamptz,
  ADD COLUMN reviewed_by uuid REFERENCES user_account (id),
  ADD CONSTRAINT cash_session_review_check CHECK (
    (reviewed_at IS NULL OR status = 'closed') AND (reviewed_by IS NULL OR reviewed_at IS NOT NULL));
CREATE INDEX cash_session_reviewed_by_idx ON cash_session (reviewed_by) WHERE reviewed_by IS NOT NULL;

-- Informado que vale: o corrigido na conferência ou, sem correção, o que o operador digitou.
DROP VIEW v_cash_session_count;
ALTER TABLE cash_session_count
  ADD COLUMN adjusted numeric(12, 2) CONSTRAINT cash_session_count_adjusted_check CHECK (adjusted >= 0);
ALTER TABLE cash_session_count DROP COLUMN difference;
ALTER TABLE cash_session_count
  ADD COLUMN difference numeric(12, 2) GENERATED ALWAYS AS (COALESCE(adjusted, counted) - expected) STORED;
DROP TRIGGER block_immutable_columns ON cash_session_count;
-- O esperado acompanha a troca da forma de pagamento; o que o operador digitou não muda.
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON cash_session_count
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'cash_session_id', 'method', 'counted');
CREATE VIEW v_cash_session_count WITH (security_invoker = true) AS SELECT * FROM cash_session_count WHERE deleted_at IS NULL;
GRANT SELECT ON v_cash_session_count TO farmaerp_app;

CREATE TABLE cash_session_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  cash_session_id uuid NOT NULL REFERENCES cash_session (id),
  kind text NOT NULL CONSTRAINT cash_session_event_kind_check CHECK (kind IN ('payment_changed', 'count_changed', 'reviewed', 'reopened')),
  user_id uuid NOT NULL REFERENCES user_account (id),
  reason text CONSTRAINT cash_session_event_reason_check CHECK (
    CASE WHEN kind IN ('count_changed', 'reopened') THEN COALESCE(length(btrim(reason)) BETWEEN 5 AND 300, false) ELSE reason IS NULL END),
  -- Pagamento trocado: da venda, do crediário ou da baixa da entrega (detail.source diz qual).
  payment_id uuid CONSTRAINT cash_session_event_payment_check CHECK ((kind = 'payment_changed') = (payment_id IS NOT NULL)),
  detail jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX cash_session_event_session_idx ON cash_session_event (cash_session_id, id);
CREATE INDEX cash_session_event_economic_group_id_idx ON cash_session_event (economic_group_id);
CREATE INDEX cash_session_event_branch_id_idx ON cash_session_event (branch_id);
CREATE INDEX cash_session_event_user_id_idx ON cash_session_event (user_id);
CREATE INDEX cash_session_event_payment_idx ON cash_session_event (payment_id) WHERE payment_id IS NOT NULL;
CALL app.apply_table_standard('public.cash_session_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON cash_session_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'cash_session_id', 'kind', 'user_id', 'reason', 'payment_id', 'detail', 'deleted_at');
CREATE POLICY cash_session_event_select ON cash_session_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[]));
CREATE VIEW v_cash_session_event WITH (security_invoker = true) AS SELECT * FROM cash_session_event WHERE deleted_at IS NULL;
GRANT SELECT ON cash_session_event, v_cash_session_event TO farmaerp_app;

UPDATE cash_session SET reviewed_at = closed_at WHERE status = 'closed';
CREATE OR REPLACE VIEW v_cash_session WITH (security_invoker = true) AS SELECT * FROM cash_session WHERE deleted_at IS NULL;

-- ===== Pagamento já gravado: só a troca registrada muda a forma =====

-- Forma, valor, troco, bandeira e autorização só mudam junto com o registro da troca (feito na mesma
-- transação), entre as quatro formas da gaveta e sem mexer no valor líquido. Fora disso, FA104.
CREATE FUNCTION app.guard_cash_payment_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  was jsonb := pg_catalog.to_jsonb(OLD);
  becomes jsonb := pg_catalog.to_jsonb(NEW);
  allowed constant text[] := ARRAY['cash', 'credit_card', 'debit_card', 'pix'];
  watched text;
  changed text;
BEGIN
  FOREACH watched IN ARRAY ARRAY['method', 'amount', 'change_amount', 'card_brand', 'authorization_code'] LOOP
    IF (was -> watched) IS DISTINCT FROM (becomes -> watched) THEN
      changed := watched;
    END IF;
  END LOOP;
  IF changed IS NULL THEN
    RETURN NEW;
  END IF;
  IF (was ->> 'method') = ANY (allowed) AND (becomes ->> 'method') = ANY (allowed)
     AND (was ->> 'amount')::numeric - COALESCE((was ->> 'change_amount')::numeric, 0)
       = (becomes ->> 'amount')::numeric - COALESCE((becomes ->> 'change_amount')::numeric, 0)
     AND EXISTS (SELECT 1 FROM public.cash_session_event e
                  WHERE e.payment_id = OLD.id AND e.kind = 'payment_changed' AND e.created_at = pg_catalog.now() AND e.deleted_at IS NULL) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'Este dado não pode ser alterado depois do cadastro.'
    USING ERRCODE = 'FA104', DETAIL = pg_catalog.format('Alteração de %I em %I.%I.', changed, TG_TABLE_SCHEMA, TG_TABLE_NAME);
END;
$$;

DROP TRIGGER block_immutable_columns ON sale_payment;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sale_payment
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'sale_id', 'agreement_id', 'agreement_registration', 'return_id');
CREATE TRIGGER guard_cash_payment_change BEFORE UPDATE ON sale_payment
  FOR EACH ROW EXECUTE FUNCTION app.guard_cash_payment_change();
DROP TRIGGER block_immutable_columns ON credit_payment;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON credit_payment
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'account_id', 'branch_id', 'terminal_id', 'cash_session_id', 'received_by', 'received_at',
    'excess', 'return_id', 'canceled_sale_id', 'receipt_id', 'installment_ids', 'deleted_at');
CREATE TRIGGER guard_cash_payment_change BEFORE UPDATE ON credit_payment
  FOR EACH ROW EXECUTE FUNCTION app.guard_cash_payment_change();
DROP TRIGGER block_immutable_columns ON delivery_receipt;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON delivery_receipt
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'sale_delivery_id', 'cash_session_id');
CREATE TRIGGER guard_cash_payment_change BEFORE UPDATE ON delivery_receipt
  FOR EACH ROW EXECUTE FUNCTION app.guard_cash_payment_change();

-- ===== Extrato do caixa =====

-- Linhas do caixa: uma por valor e tipo de pagamento, com o sinal (sai é negativo). O mesmo entry
-- junta as formas de uma venda ou de um recebimento. Movimento sem valor no caixa (venda cancelada,
-- a receber na entrega, devolução a pagar) vem uma vez, sem method.
--  * Venda cancelada com o caixa aberto não conta; cancelada depois do fechamento continua contando,
--    porque o dinheiro estava na conferência (o reembolso sai do caixa que pagou).
--  * Devolução em dinheiro conta pela sangria que a pagou, uma vez só.
CREATE FUNCTION app.cash_session_lines(p_session_id uuid)
RETURNS TABLE (entry text, kind text, moved_at timestamptz, ref_id uuid, source text, payment_id uuid, method text, amount numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH cs AS (
    SELECT x.id, x.opened_at, x.opening_float,
           (SELECT pg_catalog.min(c.created_at) FROM public.cash_session_count c
             WHERE c.cash_session_id = x.id AND c.deleted_at IS NULL) AS frozen_at
      FROM public.cash_session x WHERE x.id = p_session_id
  ), sold AS (
    SELECT s.id, s.sold_at, s.deleted_at, s.canceled_at,
           s.deleted_at IS NULL OR COALESCE(s.canceled_at >= cs.frozen_at, false) AS counts
      FROM cs JOIN public.sale s ON s.cash_session_id = cs.id
     WHERE s.deleted_at IS NULL OR s.canceled_at IS NOT NULL
  )
  SELECT 'opening', 'opening', cs.opened_at, cs.id, NULL::text, NULL::uuid, 'cash', cs.opening_float FROM cs
  UNION ALL
  SELECT 'sale:' || s.id, CASE WHEN s.counts THEN 'sale' ELSE 'canceled_sale' END, s.sold_at, s.id,
         CASE WHEN p.id IS NOT NULL THEN 'sale' END, p.id, p.method, p.amount - p.change_amount
    FROM sold s
    LEFT JOIN public.sale_payment p ON p.sale_id = s.id AND s.counts AND NOT p.on_delivery
                                   AND (p.deleted_at IS NULL OR p.deleted_at = s.canceled_at)
  UNION ALL
  SELECT 'change:' || d.id, 'delivery_change', s.sold_at, s.id, NULL, NULL, 'cash', -c.change_out
    FROM sold s
    JOIN public.sale_delivery d ON d.sale_id = s.id AND d.payment_on_delivery AND d.deleted_at IS NULL
   CROSS JOIN LATERAL (SELECT app.delivery_change_out(d.id) AS change_out) c
   WHERE s.deleted_at IS NULL AND c.change_out > 0
  UNION ALL
  SELECT 'delivery:' || d.id, 'delivery', d.settled_at, d.sale_id, NULL, NULL, 'cash', c.change_out
    FROM cs
    JOIN public.sale_delivery d ON d.settle_session_id = cs.id AND d.settled_at IS NOT NULL AND d.deleted_at IS NULL
    JOIN public.sale s ON s.id = d.sale_id AND s.deleted_at IS NULL
   CROSS JOIN LATERAL (SELECT app.delivery_change_out(d.id) AS change_out) c
   WHERE c.change_out > 0
  UNION ALL
  SELECT 'delivery:' || d.id, 'delivery', COALESCE(d.settled_at, r.created_at), d.sale_id, 'delivery', r.id, r.method, r.amount
    FROM cs
    JOIN public.delivery_receipt r ON r.cash_session_id = cs.id AND r.deleted_at IS NULL
    JOIN public.sale_delivery d ON d.id = r.sale_delivery_id
  UNION ALL
  SELECT 'credit:' || COALESCE(cp.receipt_id, cp.id), 'credit', cp.received_at, COALESCE(cp.receipt_id, cp.id), 'credit', cp.id, cp.method, cp.amount
    FROM cs JOIN public.credit_payment cp ON cp.cash_session_id = cs.id AND cp.deleted_at IS NULL
     AND cp.method IN ('cash', 'credit_card', 'debit_card', 'pix')
  UNION ALL
  SELECT 'movement:' || m.id,
         CASE WHEN m.return_id IS NOT NULL THEN 'return' WHEN m.canceled_sale_id IS NOT NULL THEN 'cancel_refund' ELSE m.kind END,
         m.moved_at, m.id, NULL, NULL, 'cash', CASE WHEN m.kind = 'withdrawal' THEN -m.amount ELSE m.amount END
    FROM cs JOIN public.cash_movement m ON m.cash_session_id = cs.id AND m.deleted_at IS NULL
  UNION ALL
  SELECT CASE WHEN pm.id IS NULL THEN 'return:' || r.id ELSE 'movement:' || pm.id END,
         CASE WHEN pm.id IS NULL THEN 'return_document' ELSE 'return' END,
         COALESCE(pm.moved_at, r.returned_at), COALESCE(pm.id, r.id), NULL, NULL, v.method, v.amount
    FROM cs
    JOIN public.sale_return r ON r.cash_session_id = cs.id AND r.deleted_at IS NULL
    LEFT JOIN public.cash_movement pm ON pm.id = r.paid_movement_id AND pm.cash_session_id = cs.id AND pm.deleted_at IS NULL AND pm.return_id = r.id
   CROSS JOIN LATERAL (VALUES
     (1, CASE r.destination WHEN 'credit' THEN 'return_credit' WHEN 'agreement' THEN 'agreement' WHEN 'store_credit' THEN 'store_credit' END,
      CASE WHEN r.destination <> 'cash' THEN -r.refund_amount END),
     (2, 'cashback', -r.cashback_refund)
   ) AS v (position, method, amount)
   WHERE (v.position = 1 AND pm.id IS NULL) OR (v.position = 2 AND v.amount < 0)
$$;

-- O extrato com o que a conferência gravou: no caixa fechado, o que mudou por fora depois do
-- fechamento aparece numa linha própria, para os totais continuarem os do fechamento.
CREATE FUNCTION app.cash_session_ledger(p_session_id uuid)
RETURNS TABLE (entry text, kind text, moved_at timestamptz, ref_id uuid, source text, payment_id uuid, method text, amount numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH l AS MATERIALIZED (SELECT * FROM app.cash_session_lines(p_session_id))
  SELECT l.entry, l.kind, l.moved_at, l.ref_id, l.source, l.payment_id, l.method, l.amount FROM l
  UNION ALL
  SELECT 'adjustment', 'adjustment', cs.closed_at, cs.id, NULL, NULL, c.method, d.amount
    FROM public.cash_session cs
    JOIN public.cash_session_count c ON c.cash_session_id = cs.id AND c.deleted_at IS NULL
   CROSS JOIN LATERAL (
     SELECT c.expected - COALESCE((SELECT pg_catalog.sum(l.amount) FROM l WHERE l.method = c.method), 0) AS amount
   ) d
   WHERE cs.id = p_session_id AND d.amount <> 0
$$;

-- Total de cada tipo de pagamento no caixa ({"cash": 130.00, ...}); só os tipos que apareceram.
CREATE FUNCTION app.cash_session_totals(p_session_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_object_agg(t.method, t.amount), '{}'::jsonb)
    FROM (SELECT l.method, pg_catalog.sum(l.amount) AS amount FROM app.cash_session_ledger(p_session_id) l
           WHERE l.method IS NOT NULL GROUP BY l.method) t
$$;

-- Esperado de cada forma de pagamento na gaveta, pelo extrato.
CREATE OR REPLACE FUNCTION app.cash_expected(p_session_id uuid)
RETURNS TABLE (method text, expected numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH l AS MATERIALIZED (SELECT x.method, x.amount FROM app.cash_session_lines(p_session_id) x WHERE x.method IS NOT NULL)
  SELECT m.method, COALESCE((SELECT pg_catalog.sum(l.amount) FROM l WHERE l.method = m.method), 0)
    FROM public.cash_session cs
   CROSS JOIN (VALUES ('cash', 1), ('credit_card', 2), ('debit_card', 3), ('pix', 4)) AS m (method, position)
   WHERE cs.id = p_session_id
   ORDER BY m.position
$$;

-- O fechamento do PDV, igual ao de antes, com a trava do caixa.
CREATE OR REPLACE FUNCTION app.sync_apply_cash_close(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  session_row public.cash_session;
  closer uuid;
  counts jsonb := p_payload -> 'counts';
  method_name text;
  differences jsonb := '{}'::jsonb;
  row_expected record;
BEGIN
  IF (p_payload ->> 'cash_session_id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     OR (p_payload ->> 'closed_by') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     OR (p_payload ->> 'closed_at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
     OR pg_catalog.jsonb_typeof(counts) IS DISTINCT FROM 'object'
     OR (SELECT pg_catalog.array_agg(k ORDER BY k) FROM pg_catalog.jsonb_object_keys(counts) AS k)
        IS DISTINCT FROM ARRAY['cash', 'credit_card', 'debit_card', 'pix']
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_each(counts) AS c (key, value)
        WHERE pg_catalog.jsonb_typeof(c.value) IS DISTINCT FROM 'number'
           OR c.value::text::numeric NOT BETWEEN 0 AND 9999999999.99
           OR c.value::text::numeric <> round(c.value::text::numeric, 2)
     )
     OR (p_payload ->> 'note' IS NOT NULL AND length(p_payload ->> 'note') > 500) THEN
    RAISE EXCEPTION 'O movimento ou o fechamento de caixa enviado pelo terminal está inconsistente.'
      USING ERRCODE = 'FA995', DETAIL = 'Fechamento de caixa fora do formato.';
  END IF;
  session_row := app.terminal_open_session(p_terminal, (p_payload ->> 'cash_session_id')::uuid);
  -- Espera uma troca de forma de pagamento que esteja gravando: o esperado já sai com ela.
  PERFORM 1 FROM public.cash_session cs WHERE cs.id = session_row.id FOR UPDATE;
  closer := (p_payload ->> 'closed_by')::uuid;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = closer AND u.economic_group_id = p_group_id) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Quem fechou está fora do grupo.';
  END IF;

  FOR row_expected IN SELECT * FROM app.cash_expected(session_row.id) LOOP
    method_name := row_expected.method;
    INSERT INTO public.cash_session_count (economic_group_id, branch_id, cash_session_id, method, counted, expected)
    VALUES (p_group_id, session_row.branch_id, session_row.id, method_name, (counts ->> method_name)::numeric,
            row_expected.expected);
    IF (counts ->> method_name)::numeric <> row_expected.expected THEN
      differences := differences || pg_catalog.jsonb_build_object(method_name,
        (counts ->> method_name)::numeric - row_expected.expected);
    END IF;
  END LOOP;

  BEGIN
    UPDATE public.cash_session
       SET status = 'closed', closed_at = (p_payload ->> 'closed_at')::timestamptz, closed_by = closer,
           closing_note = NULLIF(pg_catalog.btrim(p_payload ->> 'note'), '')
     WHERE id = session_row.id;
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'O movimento ou o fechamento de caixa enviado pelo terminal está inconsistente.'
      USING ERRCODE = 'FA995', DETAIL = 'Data de fechamento impossível.';
  END;

  IF differences <> '{}'::jsonb THEN
    INSERT INTO public.cash_alert (economic_group_id, branch_id, cash_session_id, kind, detail)
    VALUES (p_group_id, session_row.branch_id, session_row.id, 'closing_difference', differences);
  END IF;
END;
$$;

-- ===== Conferência na retaguarda =====

-- Caixa para conferir, travado: existe, a pessoa vê a filial e tem a permissão. O concluído só passa
-- quando é para reabrir.
CREATE FUNCTION app.lock_cash_review(p_session_id uuid, p_reopening boolean DEFAULT false) RETURNS public.cash_session
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.cash_session;
BEGIN
  SELECT cs.* INTO v_session FROM public.cash_session cs
   WHERE cs.id = p_session_id AND cs.deleted_at IS NULL AND cs.economic_group_id = app.current_user_group()
     AND app.has_permission('sales.view', cs.branch_id)
     FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('cash_session %s.', p_session_id);
  END IF;
  IF NOT app.has_permission('cash.review', v_session.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('cash.review na filial %s.', v_session.branch_id);
  END IF;
  IF v_session.reviewed_at IS NOT NULL AND NOT p_reopening THEN
    RAISE EXCEPTION 'A conferência deste caixa já foi concluída.' USING ERRCODE = 'FA429', DETAIL = pg_catalog.format('cash_session %s.', p_session_id);
  END IF;
  RETURN v_session;
END;
$$;

CREATE FUNCTION app.require_cash_reason(p_reason text) RETURNS text
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
BEGIN
  IF p_reason IS NULL OR pg_catalog.length(pg_catalog.btrim(p_reason)) NOT BETWEEN 5 AND 300 THEN
    RAISE EXCEPTION 'Informe o motivo, com 5 a 300 letras.' USING ERRCODE = 'FA431', DETAIL = 'Motivo da conferência do caixa.';
  END IF;
  RETURN pg_catalog.btrim(p_reason);
END;
$$;

CREATE FUNCTION app.require_cash_closed(p_session public.cash_session) RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF p_session.status <> 'closed' THEN
    RAISE EXCEPTION 'Este caixa ainda está aberto no PDV.' USING ERRCODE = 'FA432', DETAIL = pg_catalog.format('cash_session %s.', p_session.id);
  END IF;
END;
$$;

-- O alerta de diferença acompanha a conferência: sai quando a diferença acaba e muda com ela.
CREATE FUNCTION app.refresh_cash_difference_alert(p_session public.cash_session) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_detail jsonb;
BEGIN
  SELECT COALESCE(pg_catalog.jsonb_object_agg(c.method, c.difference), '{}'::jsonb) INTO v_detail
    FROM public.cash_session_count c WHERE c.cash_session_id = p_session.id AND c.deleted_at IS NULL AND c.difference <> 0;
  UPDATE public.cash_alert a SET deleted_at = pg_catalog.now()
   WHERE a.cash_session_id = p_session.id AND a.kind = 'closing_difference' AND a.deleted_at IS NULL;
  IF v_detail <> '{}'::jsonb THEN
    INSERT INTO public.cash_alert (economic_group_id, branch_id, cash_session_id, kind, detail)
    VALUES (p_session.economic_group_id, p_session.branch_id, p_session.id, 'closing_difference', v_detail);
  END IF;
END;
$$;

-- Troca a forma de um pagamento do caixa. Na venda, para uma forma cadastrada (p_form_id); no
-- crediário e na baixa da entrega, para o tipo (p_method), porque lá a forma cadastrada não é guardada.
CREATE FUNCTION app.change_cash_payment(p_session_id uuid, p_source text, p_payment_id uuid, p_method text, p_form_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  drawer constant text[] := ARRAY['cash', 'credit_card', 'debit_card', 'pix'];
  v_session public.cash_session := app.lock_cash_review(p_session_id);
  v_from text;
  v_to text := p_method;
  v_amount numeric;
  v_change numeric := 0;
  v_net numeric;
  v_brand text;
  v_authorization text;
  v_reference text;
  v_from_form public.payment_form;
  v_form public.payment_form;
BEGIN
  IF p_source = 'sale' THEN
    SELECT p.method, p.amount, p.change_amount, p.card_brand, p.authorization_code, s.code
      INTO v_from, v_amount, v_change, v_brand, v_authorization, v_reference
      FROM public.sale_payment p JOIN public.sale s ON s.id = p.sale_id
     WHERE p.id = p_payment_id AND s.cash_session_id = v_session.id AND NOT p.on_delivery AND p.deleted_at IS NULL AND s.deleted_at IS NULL
       FOR UPDATE OF p;
  ELSIF p_source = 'credit' THEN
    SELECT cp.method, cp.amount, cp.card_brand, cp.authorization_code INTO v_from, v_amount, v_brand, v_authorization
      FROM public.credit_payment cp
     WHERE cp.id = p_payment_id AND cp.cash_session_id = v_session.id AND cp.deleted_at IS NULL
       FOR UPDATE;
  ELSIF p_source = 'delivery' THEN
    SELECT r.method, r.amount, s.code INTO v_from, v_amount, v_reference
      FROM public.delivery_receipt r
      JOIN public.sale_delivery d ON d.id = r.sale_delivery_id
      JOIN public.sale s ON s.id = d.sale_id
     WHERE r.id = p_payment_id AND r.cash_session_id = v_session.id AND r.deleted_at IS NULL AND s.deleted_at IS NULL
       FOR UPDATE OF r;
  END IF;
  IF v_from IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('Pagamento %s no caixa %s.', p_payment_id, p_session_id);
  END IF;
  IF p_source = 'sale' THEN
    SELECT f.* INTO v_form FROM public.payment_form f
     WHERE f.id = p_form_id AND f.economic_group_id = v_session.economic_group_id AND f.active AND f.deleted_at IS NULL;
    v_to := v_form.kind;
    SELECT f.* INTO v_from_form FROM public.payment_form f JOIN public.sale_payment p ON p.payment_form_id = f.id WHERE p.id = p_payment_id;
  END IF;
  IF NOT v_from = ANY (drawer) OR v_to IS NULL OR NOT v_to = ANY (drawer) THEN
    RAISE EXCEPTION 'Só dá para trocar entre dinheiro, cartão de crédito, cartão de débito e PIX.'
      USING ERRCODE = 'FA430', DETAIL = pg_catalog.format('De %s para %s.', v_from, COALESCE(v_to, 'forma desconhecida'));
  END IF;
  IF v_from = v_to AND v_from_form.id IS NOT DISTINCT FROM v_form.id THEN
    RETURN;
  END IF;

  v_net := v_amount - v_change;
  INSERT INTO public.cash_session_event (economic_group_id, branch_id, cash_session_id, kind, user_id, payment_id, detail)
  VALUES (v_session.economic_group_id, v_session.branch_id, v_session.id, 'payment_changed', app.current_user_id(), p_payment_id,
          pg_catalog.jsonb_build_object(
            'source', p_source, 'reference', v_reference, 'amount', v_net, 'from', v_from, 'to', v_to,
            'from_form', v_from_form.name, 'to_form', v_form.name,
            'previous', pg_catalog.jsonb_build_object('amount', v_amount, 'change_amount', v_change, 'card_brand', v_brand,
                                                      'authorization_code', v_authorization, 'payment_form_id', v_from_form.id)));
  -- Dinheiro com troco vira o valor líquido. A bandeira só continua de cartão para cartão; a
  -- autorização, enquanto não passar pelo dinheiro.
  IF NOT (v_from = 'cash' AND v_to = 'cash') THEN
    v_amount := v_net;
    v_change := 0;
  END IF;
  v_brand := COALESCE(v_form.card_brand, CASE WHEN v_from LIKE '%\_card' AND v_to LIKE '%\_card' THEN v_brand END);
  IF v_from = 'cash' OR v_to = 'cash' THEN
    v_authorization := NULL;
  END IF;
  IF p_source = 'sale' THEN
    UPDATE public.sale_payment SET method = v_to, amount = v_amount, change_amount = v_change, card_brand = v_brand,
           authorization_code = v_authorization, payment_form_id = v_form.id WHERE id = p_payment_id;
  ELSIF p_source = 'credit' THEN
    UPDATE public.credit_payment SET method = v_to, card_brand = v_brand, authorization_code = v_authorization WHERE id = p_payment_id;
  ELSE
    UPDATE public.delivery_receipt SET method = v_to WHERE id = p_payment_id;
  END IF;

  IF v_session.status = 'closed' AND v_from <> v_to THEN
    UPDATE public.cash_session_count c SET expected = c.expected + CASE WHEN c.method = v_to THEN v_net ELSE -v_net END
     WHERE c.cash_session_id = v_session.id AND c.deleted_at IS NULL AND c.method IN (v_from, v_to);
    PERFORM app.refresh_cash_difference_alert(v_session);
  END IF;
END;
$$;

-- Corrige o valor informado no fechamento, com motivo. O digitado pelo operador continua gravado.
CREATE FUNCTION app.change_cash_counts(p_session_id uuid, p_counts jsonb, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.cash_session := app.lock_cash_review(p_session_id);
  v_reason text;
  v_changes jsonb;
BEGIN
  PERFORM app.require_cash_closed(v_session);
  v_reason := app.require_cash_reason(p_reason);
  IF pg_catalog.jsonb_typeof(p_counts) IS DISTINCT FROM 'object' OR p_counts = '{}'::jsonb THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Valores informados fora do formato.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_each(p_counts) AS c (key, value)
     WHERE c.key NOT IN ('cash', 'credit_card', 'debit_card', 'pix')
        OR CASE WHEN pg_catalog.jsonb_typeof(c.value) = 'number'
             THEN c.value::text::numeric NOT BETWEEN 0 AND 9999999999.99 OR c.value::text::numeric <> round(c.value::text::numeric, 2)
             ELSE true END
  ) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Valores informados fora do formato.';
  END IF;
  SELECT pg_catalog.jsonb_object_agg(c.method, pg_catalog.jsonb_build_object('from', COALESCE(c.adjusted, c.counted), 'to', (p_counts ->> c.method)::numeric))
    INTO v_changes
    FROM public.cash_session_count c
   WHERE c.cash_session_id = v_session.id AND c.deleted_at IS NULL AND p_counts ? c.method
     AND (p_counts ->> c.method)::numeric <> COALESCE(c.adjusted, c.counted);
  IF v_changes IS NULL THEN
    RETURN;
  END IF;
  INSERT INTO public.cash_session_event (economic_group_id, branch_id, cash_session_id, kind, user_id, reason, detail)
  VALUES (v_session.economic_group_id, v_session.branch_id, v_session.id, 'count_changed', app.current_user_id(), v_reason, v_changes);
  UPDATE public.cash_session_count c SET adjusted = NULLIF((v_changes -> c.method ->> 'to')::numeric, c.counted)
   WHERE c.cash_session_id = v_session.id AND c.deleted_at IS NULL AND v_changes ? c.method;
  PERFORM app.refresh_cash_difference_alert(v_session);
END;
$$;

CREATE FUNCTION app.finish_cash_review(p_session_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.cash_session := app.lock_cash_review(p_session_id);
BEGIN
  PERFORM app.require_cash_closed(v_session);
  UPDATE public.cash_session SET reviewed_at = pg_catalog.now(), reviewed_by = app.current_user_id() WHERE id = v_session.id;
  INSERT INTO public.cash_session_event (economic_group_id, branch_id, cash_session_id, kind, user_id)
  VALUES (v_session.economic_group_id, v_session.branch_id, v_session.id, 'reviewed', app.current_user_id());
END;
$$;

-- Reabre a conferência (não o caixa: no PDV ele continua fechado).
CREATE FUNCTION app.reopen_cash_review(p_session_id uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_session public.cash_session := app.lock_cash_review(p_session_id, true);
  v_reason text;
BEGIN
  PERFORM app.require_cash_closed(v_session);
  v_reason := app.require_cash_reason(p_reason);
  IF v_session.reviewed_at IS NULL THEN
    RETURN;
  END IF;
  UPDATE public.cash_session SET reviewed_at = NULL, reviewed_by = NULL WHERE id = v_session.id;
  INSERT INTO public.cash_session_event (economic_group_id, branch_id, cash_session_id, kind, user_id, reason)
  VALUES (v_session.economic_group_id, v_session.branch_id, v_session.id, 'reopened', app.current_user_id(), v_reason);
END;
$$;

-- ===== Consultas =====

-- p_status: open (aberto no PDV), review (em conferência), closed (conferência concluída).
DROP FUNCTION app.list_cash_sessions(uuid, date, date, text);
CREATE FUNCTION app.list_cash_sessions(
  p_branch_id uuid DEFAULT NULL, p_from date DEFAULT NULL, p_to date DEFAULT NULL, p_status text DEFAULT NULL
)
RETURNS TABLE (
  id uuid, branch_id uuid, branch_name text, terminal_name text, opened_by_name text, opened_at timestamptz,
  closed_by_name text, closed_at timestamptz, status text, reviewed_at timestamptz, reviewed_by_name text, opening_float numeric,
  sale_count integer, sales_total numeric, withdrawals numeric, supplies numeric, counted_total numeric, difference_total numeric,
  alert_count integer, totals jsonb
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH page AS MATERIALIZED (
    SELECT cs.* FROM public.cash_session cs
     WHERE cs.deleted_at IS NULL
       AND cs.economic_group_id = (SELECT app.current_user_group())
       AND cs.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[])
       AND (p_branch_id IS NULL OR cs.branch_id = p_branch_id)
       AND (p_status IS NULL OR p_status = CASE WHEN cs.status = 'open' THEN 'open' WHEN cs.reviewed_at IS NULL THEN 'review' ELSE 'closed' END)
       AND (p_from IS NULL OR cs.opened_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
       AND (p_to IS NULL OR cs.opened_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
     ORDER BY cs.opened_at DESC, cs.id DESC
     LIMIT 500
  )
  SELECT cs.id, cs.branch_id, b.name, t.name, uo.name, cs.opened_at, uc.name, cs.closed_at, cs.status, cs.reviewed_at, ur.name, cs.opening_float,
         sold.quantity, sold.total, moved.withdrawals, moved.supplies, counted.total, counted.difference,
         (SELECT pg_catalog.count(*)::integer FROM public.cash_alert a WHERE a.cash_session_id = cs.id AND a.deleted_at IS NULL),
         app.cash_session_totals(cs.id)
    FROM page cs
    JOIN public.branch b ON b.id = cs.branch_id
    JOIN public.terminal t ON t.id = cs.terminal_id
    JOIN public.user_account uo ON uo.id = cs.opened_by
    LEFT JOIN public.user_account uc ON uc.id = cs.closed_by
    LEFT JOIN public.user_account ur ON ur.id = cs.reviewed_by
   CROSS JOIN LATERAL (
     SELECT pg_catalog.count(*)::integer AS quantity, COALESCE(pg_catalog.sum(s.total), 0) AS total
       FROM public.sale s WHERE s.cash_session_id = cs.id AND s.deleted_at IS NULL) sold
   CROSS JOIN LATERAL (
     SELECT COALESCE(pg_catalog.sum(m.amount) FILTER (WHERE m.kind = 'withdrawal'), 0) AS withdrawals,
            COALESCE(pg_catalog.sum(m.amount) FILTER (WHERE m.kind = 'supply'), 0) AS supplies
       FROM public.cash_movement m WHERE m.cash_session_id = cs.id AND m.deleted_at IS NULL) moved
   CROSS JOIN LATERAL (
     SELECT pg_catalog.sum(COALESCE(c.adjusted, c.counted)) AS total, pg_catalog.sum(c.difference) AS difference
       FROM public.cash_session_count c WHERE c.cash_session_id = cs.id AND c.deleted_at IS NULL) counted
   ORDER BY cs.opened_at DESC, cs.id DESC
$$;

-- As linhas do extrato para a tela, em ordem de horário, com quem fez, o cliente e as formas.
CREATE FUNCTION app.cash_session_entries(p_session_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH e AS (
    SELECT l.entry, l.kind, pg_catalog.min(l.moved_at) AS moved_at, (pg_catalog.array_agg(l.ref_id))[1] AS ref_id,
           (pg_catalog.array_agg(l.payment_id) FILTER (WHERE l.source = 'credit'))[1] AS credit_payment_id,
           COALESCE(pg_catalog.sum(l.amount), 0) AS total,
           COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'source', l.source, 'payment_id', l.payment_id, 'method', l.method, 'amount', l.amount,
             'form_id', p.payment_form_id, 'form_name', f.name, 'card_brand', p.card_brand
           ) ORDER BY pg_catalog.array_position(ARRAY['cash', 'credit_card', 'debit_card', 'pix', 'agreement', 'store_credit', 'return_credit', 'cashback'], l.method), l.payment_id)
             FILTER (WHERE l.method IS NOT NULL), '[]'::jsonb) AS lines
      FROM app.cash_session_ledger(p_session_id) l
      LEFT JOIN public.sale_payment p ON l.source = 'sale' AND p.id = l.payment_id
      LEFT JOIN public.payment_form f ON f.id = p.payment_form_id
     GROUP BY l.entry, l.kind
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', e.entry, 'kind', e.kind, 'moved_at', e.moved_at, 'total', e.total, 'lines', e.lines,
           'sale_id', s.id, 'return_id', r.id, 'code', COALESCE(r.code, s.code),
           'sale_total', s.total, 'canceled', s.canceled_at IS NOT NULL,
           'on_delivery', (SELECT pg_catalog.sum(p.amount) FROM public.sale_payment p
                            WHERE e.kind = 'sale' AND p.sale_id = s.id AND p.on_delivery AND p.deleted_at IS NULL),
           'return_total', r.total, 'return_destination', r.destination, 'return_paid', r.paid_movement_id IS NOT NULL,
           'reason', COALESCE(m.reason, r.reason, s.cancel_reason),
           'customer_name', c.name, 'person_name', u.name, 'released_by_name', ub.name
         ) ORDER BY e.kind <> 'opening', e.moved_at, e.kind = 'delivery_change', e.entry), '[]'::jsonb)
    FROM e
    LEFT JOIN public.cash_movement m ON e.kind IN ('withdrawal', 'supply', 'return', 'cancel_refund') AND m.id = e.ref_id
    LEFT JOIN public.sale_return r ON r.id = CASE WHEN e.kind = 'return_document' THEN e.ref_id ELSE m.return_id END
    LEFT JOIN public.sale s ON s.id = CASE WHEN e.kind IN ('sale', 'canceled_sale', 'delivery', 'delivery_change') THEN e.ref_id
                                           ELSE COALESCE(r.sale_id, m.canceled_sale_id) END
    LEFT JOIN public.sale_delivery d ON e.kind = 'delivery' AND d.sale_id = s.id AND d.settle_session_id = p_session_id AND d.deleted_at IS NULL
    LEFT JOIN public.credit_payment cp ON cp.id = e.credit_payment_id
    LEFT JOIN public.credit_account ca ON ca.id = cp.account_id
    LEFT JOIN public.customer c ON c.id = COALESCE(ca.customer_id, r.customer_id, s.customer_id)
    LEFT JOIN public.cash_session cs ON e.kind = 'opening' AND cs.id = e.ref_id
    LEFT JOIN public.user_account u ON u.id = COALESCE(cs.opened_by, m.operator_id, r.operator_id, cp.received_by, d.settled_by,
                                                       CASE WHEN e.kind <> 'delivery' THEN s.sold_by END)
    LEFT JOIN public.user_account ub ON ub.id = m.released_by
$$;

CREATE OR REPLACE FUNCTION app.cash_session_detail(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', cs.id, 'branch_name', b.name, 'terminal_name', t.name, 'status', cs.status,
    'opened_by_name', uo.name, 'opened_at', cs.opened_at, 'opening_float', cs.opening_float,
    'closed_by_name', uc.name, 'closed_at', cs.closed_at, 'closing_note', cs.closing_note,
    'reviewed_at', cs.reviewed_at, 'reviewed_by_name', ur.name, 'can_review', app.has_permission('cash.review', cs.branch_id),
    'sale_count', (SELECT pg_catalog.count(*) FROM public.sale s WHERE s.cash_session_id = cs.id AND s.deleted_at IS NULL),
    'sales_total', COALESCE((SELECT pg_catalog.sum(s.total) FROM public.sale s WHERE s.cash_session_id = cs.id AND s.deleted_at IS NULL), 0),
    'totals', app.cash_session_totals(cs.id),
    'counts', CASE WHEN cs.status = 'closed' THEN (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'method', c.method, 'counted', COALESCE(c.adjusted, c.counted), 'original', c.counted, 'expected', c.expected, 'difference', c.difference
      ) ORDER BY pg_catalog.array_position(ARRAY['cash', 'credit_card', 'debit_card', 'pix'], c.method))
        FROM public.cash_session_count c WHERE c.cash_session_id = cs.id AND c.deleted_at IS NULL
    ) ELSE (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'method', x.method, 'counted', NULL, 'original', NULL, 'expected', x.expected, 'difference', NULL))
        FROM app.cash_expected(cs.id) x
    ) END,
    'entries', app.cash_session_entries(cs.id),
    'movements', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', m.id, 'kind', m.kind, 'amount', m.amount, 'reason', m.reason, 'moved_at', m.moved_at,
        'operator_name', uop.name, 'released_by_name', um.name
      ) ORDER BY m.moved_at, m.id)
        FROM public.cash_movement m
        JOIN public.user_account uop ON uop.id = m.operator_id
        LEFT JOIN public.user_account um ON um.id = m.released_by
       WHERE m.cash_session_id = cs.id AND m.deleted_at IS NULL
    ), '[]'::jsonb),
    'alerts', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind', a.kind, 'movement_id', a.cash_movement_id, 'detail', a.detail
      ) ORDER BY a.created_at, a.id)
        FROM public.cash_alert a WHERE a.cash_session_id = cs.id AND a.deleted_at IS NULL
    ), '[]'::jsonb),
    'history', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', h.id, 'kind', h.kind, 'at', h.created_at, 'user_name', uh.name, 'reason', h.reason, 'detail', h.detail - 'previous'
      ) ORDER BY h.id DESC)
        FROM public.cash_session_event h JOIN public.user_account uh ON uh.id = h.user_id
       WHERE h.cash_session_id = cs.id AND h.deleted_at IS NULL
    ), '[]'::jsonb)
  )
    FROM public.cash_session cs
    JOIN public.branch b ON b.id = cs.branch_id
    JOIN public.terminal t ON t.id = cs.terminal_id
    JOIN public.user_account uo ON uo.id = cs.opened_by
    LEFT JOIN public.user_account uc ON uc.id = cs.closed_by
    LEFT JOIN public.user_account ur ON ur.id = cs.reviewed_by
   WHERE cs.id = p_id AND cs.deleted_at IS NULL
     AND cs.economic_group_id = app.current_user_group()
     AND app.has_permission('sales.view', cs.branch_id)
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.list_cash_sessions(uuid, date, date, text), app.cash_session_detail(uuid),
  app.change_cash_payment(uuid, text, uuid, text, uuid), app.change_cash_counts(uuid, jsonb, text),
  app.finish_cash_review(uuid), app.reopen_cash_review(uuid, text)
  TO farmaerp_app;
