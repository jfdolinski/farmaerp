-- Up Migration

-- Impressão do cupom pela forma de pagamento: ao finalizar a venda, o caixa imprime o cupom
-- (automatic, o padrão e o que valia até aqui), pergunta ao operador (ask) ou não imprime (none).
-- A nota fiscal é emitida do mesmo jeito nos três casos; a reimpressão continua na consulta de vendas.
-- Com mais de uma forma na venda vale a opção mais forte: automática, depois perguntar, depois não imprimir
-- (a decisão é do caixa, que conhece os pagamentos da venda).

ALTER TABLE payment_form ADD COLUMN receipt_print text NOT NULL DEFAULT 'automatic'
  CONSTRAINT payment_form_receipt_print_check CHECK (receipt_print IN ('automatic', 'ask', 'none'));

-- Inclui (p_id nulo) ou altera, agora com a impressão do cupom (receipt_print). Nome repetido:
-- FA016; dados inválidos (inclusive o Pix e a impressão do cupom): FA017. O resto como na 0272.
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
        auto_print_check_coupon, receipt_print
      ) VALUES (
        group_id, app.clean_text(p_data ->> 'name'), p_data ->> 'kind', app.clean_text(p_data ->> 'card_brand'),
        COALESCE((p_data ->> 'asks_authorization')::boolean, false), COALESCE((p_data ->> 'fee_percent')::numeric, 0),
        COALESCE((p_data ->> 'settlement_days')::integer, 0), COALESCE((p_data ->> 'position')::integer, 0),
        COALESCE((p_data ->> 'active')::boolean, true), COALESCE((p_data ->> 'auto_print_check_coupon')::boolean, false),
        COALESCE(p_data ->> 'receipt_print', 'automatic')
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
             receipt_print = COALESCE(p_data ->> 'receipt_print', f.receipt_print)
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
    'pix', app.payment_form_pix_list(saved.id)));
  RETURN saved.id;
END;
$$;

-- Lista da retaguarda, com a impressão do cupom. O tipo de retorno muda: recriada.
DROP FUNCTION app.list_payment_forms(boolean);
CREATE FUNCTION app.list_payment_forms(p_include_inactive boolean)
RETURNS TABLE (
  id uuid, name text, kind text, card_brand text, asks_authorization boolean, fee_percent numeric,
  settlement_days integer, "position" integer, active boolean, used boolean, updated_at timestamptz, can_manage boolean,
  pix jsonb, auto_print_check_coupon boolean, receipt_print text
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
         f.updated_at, allowed, app.payment_form_pix_list(f.id), f.auto_print_check_coupon, f.receipt_print
    FROM public.payment_form f
   WHERE f.economic_group_id = app.current_user_group() AND f.deleted_at IS NULL
     AND (f.active OR COALESCE(p_include_inactive, false))
   ORDER BY f.position, f.name;
END;
$$;

-- Dados da forma para o PDV, agora com a impressão do cupom. Inativa desce vazia.
CREATE OR REPLACE FUNCTION app.pdv_payment_form_data(p_group_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN f.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
           'name', f.name, 'kind', f.kind, 'card_brand', f.card_brand,
           'asks_authorization', f.asks_authorization, 'position', f.position,
           'auto_print_check_coupon', f.auto_print_check_coupon, 'receipt_print', f.receipt_print)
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

REVOKE ALL ON FUNCTION
  app.save_payment_form(uuid, jsonb),
  app.list_payment_forms(boolean),
  app.pdv_payment_form_data(uuid, uuid[])
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.save_payment_form(uuid, jsonb),
  app.list_payment_forms(boolean),
  app.payment_form_history(uuid)
TO farmaerp_app;
