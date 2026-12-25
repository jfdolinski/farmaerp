-- Up Migration

-- Fechamento de caixa: formas de pagamento controladas e contagem por cédulas e moedas (25/12/2026).
--  * Cada forma de pagamento diz se faz parte do fechamento (in_cash_closing). O dinheiro sempre faz.
--  * O que fica de fora some do extrato (app.cash_session_lines), que é a conta única: esperado,
--    totais, colunas e detalhes seguem juntos. A venda paga em parte por fora mostra só a parte
--    controlada; a paga toda por fora não aparece no fechamento (continua em Vendas).
--  * Um tipo inteiro fica de fora quando nenhuma forma ativa dele faz parte. É a regra de onde só o
--    tipo é guardado: crediário, baixa de entrega e devolução. O campo do PDV segue a mesma regra.
--  * O caixa aberto segue o cadastro; ao fechar, o que ficou de fora é gravado no caixa e não muda
--    mais. Os caixas fechados antes desta versão continuam com tudo.
--  * O PDV manda só os tipos que o operador contou. Tipo controlado que não veio (cadastro antigo no
--    terminal) fica fora daquele caixa, sem inventar zero; o que veio a mais é ignorado.

ALTER TABLE payment_form
  ADD COLUMN in_cash_closing boolean NOT NULL DEFAULT true,
  ADD CONSTRAINT payment_form_cash_closing_check CHECK (in_cash_closing OR kind <> 'cash');
CREATE OR REPLACE VIEW v_payment_form WITH (security_invoker = true) AS SELECT * FROM payment_form WHERE deleted_at IS NULL;

ALTER TABLE cash_session
  ADD COLUMN outside_form_ids uuid[],
  ADD COLUMN outside_methods text[],
  ADD CONSTRAINT cash_session_outside_check CHECK (outside_methods IS NULL OR NOT 'cash' = ANY (outside_methods));
CREATE OR REPLACE VIEW v_cash_session WITH (security_invoker = true) AS SELECT * FROM cash_session WHERE deleted_at IS NULL;

-- Contagem do dinheiro: quantidade de cada cédula e moeda, pelo valor em centavos ({"25": 8, "5000": 2}).
ALTER TABLE cash_session_count
  ADD COLUMN breakdown jsonb CONSTRAINT cash_session_count_breakdown_check CHECK (
    breakdown IS NULL OR (method = 'cash' AND jsonb_typeof(breakdown) = 'object'));
DROP TRIGGER block_immutable_columns ON cash_session_count;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON cash_session_count
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'cash_session_id', 'method', 'counted', 'breakdown');
CREATE OR REPLACE VIEW v_cash_session_count WITH (security_invoker = true) AS SELECT * FROM cash_session_count WHERE deleted_at IS NULL;

-- ===== Cadastro =====

-- Quem grava sem o campo (tela antiga) mantém o que estava; o dinheiro faz parte sempre.

CREATE OR REPLACE FUNCTION app.save_payment_form(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  before public.payment_form;
  saved public.payment_form;
  event_kind text;
  accounts jsonb;
  account jsonb;
  account_branch uuid;
BEGIN
  IF NOT app.has_permission_anywhere('payment_forms.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Forma de pagamento sem payment_forms.manage.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object'
     OR (p_data ? 'active' AND pg_catalog.jsonb_typeof(p_data -> 'active') IS DISTINCT FROM 'boolean')
     OR (p_data ? 'asks_authorization' AND pg_catalog.jsonb_typeof(p_data -> 'asks_authorization') IS DISTINCT FROM 'boolean')
     OR (p_data ? 'auto_print_check_coupon'
         AND pg_catalog.jsonb_typeof(p_data -> 'auto_print_check_coupon') IS DISTINCT FROM 'boolean')
     OR (p_data ? 'in_cash_closing' AND pg_catalog.jsonb_typeof(p_data -> 'in_cash_closing') IS DISTINCT FROM 'boolean')
     OR (p_data ? 'receipt_print' AND (pg_catalog.jsonb_typeof(p_data -> 'receipt_print') IS DISTINCT FROM 'string'
                                       OR (p_data ->> 'receipt_print') NOT IN ('automatic', 'ask', 'none')))
     OR (p_data ? 'fee_percent' AND pg_catalog.jsonb_typeof(p_data -> 'fee_percent') IS DISTINCT FROM 'number')
     OR (p_data ? 'settlement_days' AND (pg_catalog.jsonb_typeof(p_data -> 'settlement_days') IS DISTINCT FROM 'number'
                                         OR (p_data ->> 'settlement_days') !~ '^[0-9]{1,3}$'))
     OR (p_data ? 'position' AND (pg_catalog.jsonb_typeof(p_data -> 'position') IS DISTINCT FROM 'number'
                                  OR (p_data ->> 'position') !~ '^[0-9]{1,3}$'))
     OR (p_data ? 'pix' AND pg_catalog.jsonb_typeof(p_data -> 'pix') IS DISTINCT FROM 'array') THEN
    RAISE EXCEPTION 'Os dados da forma de pagamento são inválidos.' USING ERRCODE = 'FA017';
  END IF;

  -- Contas limpas (as sem chave saem). Filial fora do formato ou repetida: inválido.
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(COALESCE(p_data -> 'pix', '[]'::jsonb)) e
     WHERE pg_catalog.jsonb_typeof(e) IS DISTINCT FROM 'object'
        OR pg_catalog.jsonb_typeof(COALESCE(e -> 'branch_id', 'null'::jsonb)) NOT IN ('null', 'string')
        OR (pg_catalog.jsonb_typeof(e -> 'branch_id') = 'string'
            AND (e ->> 'branch_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
  ) THEN
    RAISE EXCEPTION 'Os dados da forma de pagamento são inválidos.' USING ERRCODE = 'FA017', DETAIL = 'Conta Pix fora do formato.';
  END IF;
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'branch_id', e ->> 'branch_id', 'pix_key', app.clean_pix_key(e ->> 'pix_key'),
           'pix_name', app.clean_pix_text(e ->> 'pix_name'), 'pix_city', app.clean_pix_text(e ->> 'pix_city'))), '[]'::jsonb)
    INTO accounts
    FROM pg_catalog.jsonb_array_elements(COALESCE(p_data -> 'pix', '[]'::jsonb)) e
   WHERE app.clean_pix_key(e ->> 'pix_key') IS NOT NULL;
  IF (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT COALESCE(a ->> 'branch_id', '-'))
        FROM pg_catalog.jsonb_array_elements(accounts) a)
     OR (pg_catalog.jsonb_array_length(accounts) > 0 AND (p_data ->> 'kind') IS DISTINCT FROM 'pix') THEN
    RAISE EXCEPTION 'Os dados da forma de pagamento são inválidos.'
      USING ERRCODE = 'FA017', DETAIL = 'Conta Pix repetida na filial ou fora de uma forma PIX.';
  END IF;

  BEGIN
    IF p_id IS NULL THEN
      INSERT INTO public.payment_form (
        economic_group_id, name, kind, card_brand, asks_authorization, fee_percent, settlement_days, position, active,
        auto_print_check_coupon, receipt_print, in_cash_closing
      ) VALUES (
        group_id, app.clean_text(p_data ->> 'name'), p_data ->> 'kind', app.clean_text(p_data ->> 'card_brand'),
        COALESCE((p_data ->> 'asks_authorization')::boolean, false), COALESCE((p_data ->> 'fee_percent')::numeric, 0),
        COALESCE((p_data ->> 'settlement_days')::integer, 0), COALESCE((p_data ->> 'position')::integer, 0),
        COALESCE((p_data ->> 'active')::boolean, true), COALESCE((p_data ->> 'auto_print_check_coupon')::boolean, false),
        COALESCE(p_data ->> 'receipt_print', 'automatic'),
        COALESCE((p_data ->> 'kind') = 'cash' OR COALESCE((p_data ->> 'in_cash_closing')::boolean, true), true)
      )
      RETURNING * INTO saved;
      event_kind := 'created';
    ELSE
      SELECT f.* INTO before FROM public.payment_form f
       WHERE f.id = p_id AND f.economic_group_id = group_id AND f.deleted_at IS NULL
       FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
          USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('payment_form %s.', p_id);
      END IF;
      -- Contas que saíram da lista: exclusão lógica (antes de o tipo poder mudar).
      UPDATE public.payment_form_pix x SET deleted_at = pg_catalog.now()
       WHERE x.payment_form_id = p_id AND x.deleted_at IS NULL
         AND NOT EXISTS (
           SELECT 1 FROM pg_catalog.jsonb_array_elements(accounts) a
            WHERE (a ->> 'branch_id')::uuid IS NOT DISTINCT FROM x.branch_id
         );
      UPDATE public.payment_form f
         SET name = app.clean_text(p_data ->> 'name'), kind = p_data ->> 'kind',
             card_brand = app.clean_text(p_data ->> 'card_brand'),
             asks_authorization = COALESCE((p_data ->> 'asks_authorization')::boolean, false),
             fee_percent = COALESCE((p_data ->> 'fee_percent')::numeric, 0),
             settlement_days = COALESCE((p_data ->> 'settlement_days')::integer, 0),
             position = COALESCE((p_data ->> 'position')::integer, 0),
             active = COALESCE((p_data ->> 'active')::boolean, f.active),
             auto_print_check_coupon = COALESCE((p_data ->> 'auto_print_check_coupon')::boolean, false),
             -- Quem não manda o campo (tela antiga) mantém o que estava.
             receipt_print = COALESCE(p_data ->> 'receipt_print', f.receipt_print),
             in_cash_closing = COALESCE((p_data ->> 'kind') = 'cash' OR COALESCE((p_data ->> 'in_cash_closing')::boolean, f.in_cash_closing), true)
       WHERE f.id = p_id
      RETURNING f.* INTO saved;
      event_kind := CASE
        WHEN before.active AND NOT saved.active THEN 'deactivated'
        WHEN NOT before.active AND saved.active THEN 'activated'
        ELSE 'changed'
      END;
    END IF;

    -- Contas novas entram; as que mudaram são atualizadas; iguais ficam como estão.
    FOR account IN SELECT a FROM pg_catalog.jsonb_array_elements(accounts) a LOOP
      account_branch := (account ->> 'branch_id')::uuid;
      UPDATE public.payment_form_pix x
         SET pix_key = account ->> 'pix_key', pix_name = account ->> 'pix_name', pix_city = account ->> 'pix_city'
       WHERE x.payment_form_id = saved.id AND x.deleted_at IS NULL AND x.branch_id IS NOT DISTINCT FROM account_branch
         AND (x.pix_key, x.pix_name, x.pix_city) IS DISTINCT FROM (account ->> 'pix_key', account ->> 'pix_name', account ->> 'pix_city');
      IF NOT EXISTS (
        SELECT 1 FROM public.payment_form_pix x
         WHERE x.payment_form_id = saved.id AND x.deleted_at IS NULL AND x.branch_id IS NOT DISTINCT FROM account_branch
      ) THEN
        INSERT INTO public.payment_form_pix (economic_group_id, payment_form_id, branch_id, pix_key, pix_name, pix_city)
        VALUES (group_id, saved.id, account_branch, account ->> 'pix_key', account ->> 'pix_name', account ->> 'pix_city');
      END IF;
    END LOOP;
  EXCEPTION
    WHEN unique_violation THEN
      RAISE EXCEPTION 'Já existe uma forma de pagamento com este nome.' USING ERRCODE = 'FA016';
    WHEN not_null_violation OR check_violation OR invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION 'Os dados da forma de pagamento são inválidos.' USING ERRCODE = 'FA017', DETAIL = SQLERRM;
  END;
  INSERT INTO public.payment_form_event (economic_group_id, payment_form_id, kind, user_id, data)
  VALUES (group_id, saved.id, event_kind, app.current_user_id(), pg_catalog.jsonb_build_object(
    'name', saved.name, 'kind', saved.kind, 'card_brand', saved.card_brand,
    'asks_authorization', saved.asks_authorization, 'fee_percent', saved.fee_percent,
    'settlement_days', saved.settlement_days, 'position', saved.position, 'active', saved.active,
    'auto_print_check_coupon', saved.auto_print_check_coupon, 'receipt_print', saved.receipt_print,
    'in_cash_closing', saved.in_cash_closing,
    'pix', app.payment_form_pix_list(saved.id)));
  RETURN saved.id;
END;
$$;

DROP FUNCTION app.list_payment_forms(boolean);
CREATE FUNCTION app.list_payment_forms(p_include_inactive boolean)
RETURNS TABLE (
  id uuid, name text, kind text, card_brand text, asks_authorization boolean, fee_percent numeric,
  settlement_days integer, "position" integer, active boolean, used boolean, updated_at timestamptz, can_manage boolean,
  pix jsonb, auto_print_check_coupon boolean, receipt_print text, in_cash_closing boolean
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  allowed boolean := app.has_permission_anywhere('payment_forms.manage');
BEGIN
  IF NOT allowed AND NOT app.has_permission_anywhere('sales.view') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Lista de formas de pagamento sem permissão.';
  END IF;
  RETURN QUERY
  SELECT f.id, f.name, f.kind, f.card_brand, f.asks_authorization, f.fee_percent, f.settlement_days, f.position, f.active,
         EXISTS (SELECT 1 FROM public.sale_payment sp WHERE sp.payment_form_id = f.id AND sp.deleted_at IS NULL),
         f.updated_at, allowed, app.payment_form_pix_list(f.id), f.auto_print_check_coupon, f.receipt_print, f.in_cash_closing
    FROM public.payment_form f
   WHERE f.economic_group_id = app.current_user_group() AND f.deleted_at IS NULL
     AND (f.active OR COALESCE(p_include_inactive, false))
   ORDER BY f.position, f.name;
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_payment_form_data(p_group_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN f.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
           'name', f.name, 'kind', f.kind, 'card_brand', f.card_brand,
           'asks_authorization', f.asks_authorization, 'position', f.position,
           'auto_print_check_coupon', f.auto_print_check_coupon, 'receipt_print', f.receipt_print,
           'in_cash_closing', f.in_cash_closing)
           || CASE WHEN p.pix_key IS NOT NULL THEN pg_catalog.jsonb_build_object(
                'pix_key', p.pix_key, 'pix_name', p.pix_name, 'pix_city', p.pix_city)
              ELSE '{}'::jsonb END
         END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.payment_form f
      ON f.id = ids.id AND f.economic_group_id = p_group_id AND f.deleted_at IS NULL AND f.active
    LEFT JOIN LATERAL (
      SELECT x.pix_key, x.pix_name, x.pix_city
        FROM public.payment_form_pix x
       WHERE x.payment_form_id = f.id AND x.deleted_at IS NULL AND f.kind = 'pix'
         AND (x.branch_id IS NULL OR x.branch_id = (
           SELECT t.branch_id FROM public.terminal t WHERE t.id = app.current_terminal_id()))
       ORDER BY x.branch_id IS NULL
       LIMIT 1
    ) p ON true
$$;

-- ===== Extrato do caixa =====

-- O que fica fora do fechamento deste caixa: as formas e os tipos inteiros. Aberto, vale o cadastro de
-- agora; fechado, o que foi gravado ao fechar (vazio nos caixas de antes desta versão). ROWS 1: sem
-- ele o banco supõe 1.000 linhas e lê as tabelas de venda inteiras em vez de usar os índices.
CREATE FUNCTION app.cash_session_outside(p_session_id uuid) RETURNS TABLE (forms uuid[], methods text[])
LANGUAGE sql STABLE SECURITY DEFINER ROWS 1
SET search_path = ''
AS $$
  SELECT COALESCE(cs.outside_form_ids, CASE WHEN cs.status = 'open' THEN live.forms END, '{}'::uuid[]),
         COALESCE(cs.outside_methods, CASE WHEN cs.status = 'open' THEN live.methods END, '{}'::text[])
    FROM public.cash_session cs
   CROSS JOIN LATERAL (
     SELECT (SELECT pg_catalog.array_agg(f.id) FROM public.payment_form f
              WHERE f.economic_group_id = cs.economic_group_id AND f.deleted_at IS NULL AND NOT f.in_cash_closing) AS forms,
            (SELECT pg_catalog.array_agg(k.kind) FROM (
               SELECT f.kind FROM public.payment_form f
                WHERE f.economic_group_id = cs.economic_group_id AND f.deleted_at IS NULL AND f.active
                GROUP BY f.kind HAVING NOT pg_catalog.bool_or(f.in_cash_closing)) k) AS methods
   ) live
   WHERE cs.id = p_session_id
$$;

-- Como na 0339, sem o que fica fora do fechamento.

CREATE OR REPLACE FUNCTION app.cash_session_lines(p_session_id uuid)
RETURNS TABLE (entry text, kind text, moved_at timestamptz, ref_id uuid, source text, payment_id uuid, method text, amount numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH cs AS (
    SELECT x.id, x.opened_at, x.opening_float, o.forms, o.methods,
           (SELECT pg_catalog.min(c.created_at) FROM public.cash_session_count c
             WHERE c.cash_session_id = x.id AND c.deleted_at IS NULL) AS frozen_at
      FROM public.cash_session x CROSS JOIN app.cash_session_outside(p_session_id) o WHERE x.id = p_session_id
  ), sold AS (
    SELECT s.id, s.sold_at, s.deleted_at, s.canceled_at,
           s.deleted_at IS NULL OR COALESCE(s.canceled_at >= cs.frozen_at, false) AS counts
      FROM cs JOIN public.sale s ON s.cash_session_id = cs.id
     WHERE s.deleted_at IS NULL OR s.canceled_at IS NOT NULL
  ), paid AS (
    SELECT p.id, p.sale_id, p.method, p.amount - p.change_amount AS amount, p.on_delivery,
           NOT (COALESCE(p.payment_form_id = ANY (cs.forms), false) OR p.method = ANY (cs.methods)) AS inside
      FROM cs CROSS JOIN sold s
      JOIN public.sale_payment p ON p.sale_id = s.id AND (p.deleted_at IS NULL OR p.deleted_at = s.canceled_at)
  )
  SELECT 'opening', 'opening', cs.opened_at, cs.id, NULL::text, NULL::uuid, 'cash', cs.opening_float FROM cs
  UNION ALL
  SELECT 'sale:' || s.id, CASE WHEN s.counts THEN 'sale' ELSE 'canceled_sale' END, s.sold_at, s.id,
         CASE WHEN p.id IS NOT NULL THEN 'sale' END, p.id, p.method, p.amount
    FROM sold s
    LEFT JOIN paid p ON p.sale_id = s.id AND s.counts AND NOT p.on_delivery AND p.inside
   -- Venda paga toda por fora do fechamento não aparece.
   WHERE EXISTS (SELECT 1 FROM paid i WHERE i.sale_id = s.id AND i.inside)
      OR NOT EXISTS (SELECT 1 FROM paid i WHERE i.sale_id = s.id)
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
    JOIN public.delivery_receipt r ON r.cash_session_id = cs.id AND r.deleted_at IS NULL AND NOT r.method = ANY (cs.methods)
    JOIN public.sale_delivery d ON d.id = r.sale_delivery_id
  UNION ALL
  SELECT 'credit:' || COALESCE(cp.receipt_id, cp.id), 'credit', cp.received_at, COALESCE(cp.receipt_id, cp.id), 'credit', cp.id, cp.method, cp.amount
    FROM cs JOIN public.credit_payment cp ON cp.cash_session_id = cs.id AND cp.deleted_at IS NULL
     AND cp.method IN ('cash', 'credit_card', 'debit_card', 'pix') AND NOT cp.method = ANY (cs.methods)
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
   WHERE ((v.position = 1 AND pm.id IS NULL) OR (v.position = 2 AND v.amount < 0))
     AND (v.method IS NULL OR NOT v.method = ANY (cs.methods))
$$;

-- Esperado de cada forma contada no fechamento, pelo extrato: só as que fazem parte.
CREATE OR REPLACE FUNCTION app.cash_expected(p_session_id uuid)
RETURNS TABLE (method text, expected numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH l AS MATERIALIZED (SELECT x.method, x.amount FROM app.cash_session_lines(p_session_id) x WHERE x.method IS NOT NULL)
  SELECT m.method, COALESCE((SELECT pg_catalog.sum(l.amount) FROM l WHERE l.method = m.method), 0)
    FROM public.cash_session cs
   CROSS JOIN app.cash_session_outside(p_session_id) o
   CROSS JOIN (VALUES ('cash', 1), ('credit_card', 2), ('debit_card', 3), ('pix', 4)) AS m (method, position)
   WHERE cs.id = p_session_id AND NOT m.method = ANY (o.methods)
   ORDER BY m.position
$$;

-- Contagem por cédulas e moedas: só quantidades inteiras de valores que existem, somando o dinheiro
-- informado. Fora disso, null: a contagem é um detalhe e não impede o caixa de fechar.
CREATE FUNCTION app.clean_cash_breakdown(p_breakdown jsonb, p_total numeric) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  item record;
  v_sum bigint := 0;
BEGIN
  IF pg_catalog.jsonb_typeof(p_breakdown) IS DISTINCT FROM 'object' OR p_breakdown = '{}'::jsonb THEN
    RETURN NULL;
  END IF;
  FOR item IN SELECT b.key, b.value FROM pg_catalog.jsonb_each(p_breakdown) AS b (key, value) LOOP
    IF item.key NOT IN ('1', '5', '10', '25', '50', '100', '200', '500', '1000', '2000', '5000', '10000', '20000')
       OR item.value::text !~ '^[1-9][0-9]{0,4}$' THEN
      RETURN NULL;
    END IF;
    v_sum := v_sum + item.key::bigint * item.value::text::bigint;
  END LOOP;
  RETURN CASE WHEN v_sum = p_total * 100 THEN p_breakdown END;
END;
$$;

-- O fechamento do PDV, com o que o operador contou e o que ficou de fora gravado no caixa.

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
     OR NOT counts ? 'cash'
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_object_keys(counts) AS k WHERE k NOT IN ('cash', 'credit_card', 'debit_card', 'pix'))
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

  UPDATE public.cash_session cs
     SET outside_form_ids = o.forms,
         outside_methods = o.methods || ARRAY(
           SELECT m FROM pg_catalog.unnest(ARRAY['credit_card', 'debit_card', 'pix']) AS m WHERE NOT counts ? m AND NOT m = ANY (o.methods))
    FROM app.cash_session_outside(session_row.id) o
   WHERE cs.id = session_row.id;

  FOR row_expected IN SELECT * FROM app.cash_expected(session_row.id) LOOP
    method_name := row_expected.method;
    INSERT INTO public.cash_session_count (economic_group_id, branch_id, cash_session_id, method, counted, expected, breakdown)
    VALUES (p_group_id, session_row.branch_id, session_row.id, method_name, (counts ->> method_name)::numeric,
            row_expected.expected,
            CASE WHEN method_name = 'cash' THEN app.clean_cash_breakdown(p_payload -> 'cash_breakdown', (counts ->> 'cash')::numeric) END);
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

-- Como na 0339. A troca é só entre formas que fazem parte do fechamento: numa de fora, o pagamento
-- sumiria do caixa sem volta.

CREATE OR REPLACE FUNCTION app.change_cash_payment(p_session_id uuid, p_source text, p_payment_id uuid, p_method text, p_form_id uuid) RETURNS void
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
  v_outside record;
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
  SELECT o.forms, o.methods INTO v_outside FROM app.cash_session_outside(v_session.id) o;
  IF v_from = ANY (v_outside.methods) OR v_to = ANY (v_outside.methods)
     OR COALESCE(v_from_form.id = ANY (v_outside.forms), false) OR COALESCE(v_form.id = ANY (v_outside.forms), false) THEN
    RAISE EXCEPTION 'Esta forma de pagamento não faz parte do fechamento deste caixa.'
      USING ERRCODE = 'FA433', DETAIL = pg_catalog.format('De %s para %s no caixa %s.', v_from, v_to, v_session.id);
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

DROP FUNCTION app.list_cash_sessions(uuid, date, date, text);
CREATE FUNCTION app.list_cash_sessions(
  p_branch_id uuid DEFAULT NULL, p_from date DEFAULT NULL, p_to date DEFAULT NULL, p_status text DEFAULT NULL
)
RETURNS TABLE (
  id uuid, branch_id uuid, branch_name text, terminal_name text, opened_by_name text, opened_at timestamptz,
  closed_by_name text, closed_at timestamptz, status text, reviewed_at timestamptz, reviewed_by_name text, opening_float numeric,
  sale_count integer, sales_total numeric, withdrawals numeric, supplies numeric, counted_total numeric, difference_total numeric,
  alert_count integer, totals jsonb, outside_methods text[]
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
         app.cash_session_totals(cs.id), (SELECT o.methods FROM app.cash_session_outside(cs.id) o)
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

CREATE OR REPLACE FUNCTION app.cash_session_entries(p_session_id uuid) RETURNS jsonb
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
                            WHERE e.kind = 'sale' AND p.sale_id = s.id AND p.on_delivery AND p.deleted_at IS NULL
                              AND NOT COALESCE(p.payment_form_id = ANY (o.forms), false) AND NOT p.method = ANY (o.methods)),
           'return_total', r.total, 'return_destination', r.destination, 'return_paid', r.paid_movement_id IS NOT NULL,
           'reason', COALESCE(m.reason, r.reason, s.cancel_reason),
           'customer_name', c.name, 'person_name', u.name, 'released_by_name', ub.name
         ) ORDER BY e.kind <> 'opening', e.moved_at, e.kind = 'delivery_change', e.entry), '[]'::jsonb)
    FROM e
   CROSS JOIN app.cash_session_outside(p_session_id) o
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
    'outside_forms', pg_catalog.to_jsonb(o.forms), 'outside_methods', pg_catalog.to_jsonb(o.methods),
    'counts', CASE WHEN cs.status = 'closed' THEN (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'method', c.method, 'counted', COALESCE(c.adjusted, c.counted), 'original', c.counted, 'expected', c.expected, 'difference', c.difference, 'breakdown', c.breakdown
      ) ORDER BY pg_catalog.array_position(ARRAY['cash', 'credit_card', 'debit_card', 'pix'], c.method))
        FROM public.cash_session_count c WHERE c.cash_session_id = cs.id AND c.deleted_at IS NULL
    ) ELSE (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'method', x.method, 'counted', NULL, 'original', NULL, 'expected', x.expected, 'difference', NULL, 'breakdown', NULL))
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
   CROSS JOIN LATERAL app.cash_session_outside(cs.id) o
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
  app.save_payment_form(uuid, jsonb), app.list_payment_forms(boolean),
  app.list_cash_sessions(uuid, date, date, text), app.cash_session_detail(uuid),
  app.change_cash_payment(uuid, text, uuid, text, uuid)
  TO farmaerp_app;
