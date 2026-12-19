-- Up Migration

-- WhatsApp, entrega 2 (parte A, o caixa): o cadastro rápido e a correção do cadastro no PDV ganham o
-- consentimento "whatsapp" (receber mensagens pelo WhatsApp), ao lado dos de cashback, marketing e
-- compras por e-mail. Nada mais muda nas três funções: só a lista de finalidades que o caixa mostra.
-- Caixa de versão anterior, que não manda a finalidade nova, continua funcionando (fica como está).
-- E a mensagem automática passa a ir para o telefone que o cadastro marca como WhatsApp.

CREATE OR REPLACE FUNCTION app.customer_consent_state(p_customer_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_object_agg(p.purpose, COALESCE((
           SELECT e.granted FROM public.customer_consent_event e
            WHERE e.customer_id = p_customer_id AND e.purpose = p.purpose AND e.deleted_at IS NULL
            ORDER BY e.created_at DESC, e.id DESC LIMIT 1), false))
    FROM pg_catalog.unnest(ARRAY['cashback', 'marketing', 'purchase_email', 'whatsapp']) AS p(purpose)
$$;

CREATE OR REPLACE FUNCTION app.pdv_create_customer(p_operator_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  group_id uuid;
  new_id uuid;
  purpose text;
  result jsonb;
  kind text;
  uf text;
  city_code text;
BEGIN
  SELECT c.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = terminal_row.branch_id;
  IF p_operator_id IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.user_account u
        WHERE u.id = p_operator_id AND u.economic_group_id = group_id AND u.deleted_at IS NULL AND u.is_active
     ) OR NOT app.user_has_permission(p_operator_id, 'pdv.customer_create', terminal_row.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Cadastro de cliente no PDV sem pdv.customer_create.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object'
     OR app.clean_text(p_data ->> 'name') IS NULL OR pg_catalog.length(app.clean_text(p_data ->> 'name')) < 3 THEN
    RAISE EXCEPTION 'Os dados do cliente são inválidos.' USING ERRCODE = 'FA904', DETAIL = 'Nome do cliente no PDV.';
  END IF;
  kind := COALESCE(app.clean_text(p_data ->> 'personType'), 'individual');
  uf := pg_catalog.upper(app.clean_text(p_data ->> 'state'));
  city_code := app.clean_digits(p_data ->> 'cityCode');
  IF kind = 'company' AND (
       app.clean_digits(p_data ->> 'postalCode') IS NULL OR app.clean_text(p_data ->> 'street') IS NULL
       OR app.clean_text(p_data ->> 'streetNumber') IS NULL OR app.clean_text(p_data ->> 'district') IS NULL
       OR app.clean_text(p_data ->> 'city') IS NULL OR city_code IS NULL OR uf IS NULL
     ) THEN
    RAISE EXCEPTION 'Os dados do cliente são inválidos.' USING ERRCODE = 'FA904', DETAIL = 'Endereço incompleto da pessoa jurídica.';
  END IF;
  -- Receber as compras por e-mail precisa do e-mail.
  IF (p_data -> 'consents' ->> 'purchase_email') = 'true' AND app.clean_text(p_data ->> 'email') IS NULL THEN
    RAISE EXCEPTION 'O cliente não tem e-mail no cadastro.' USING ERRCODE = 'FA655', DETAIL = 'Compra por e-mail sem e-mail no PDV.';
  END IF;
  IF city_code IS NOT NULL AND pg_catalog.left(city_code, 2) IS DISTINCT FROM app.ibge_state_code(uf) THEN
    RAISE EXCEPTION 'Os dados do cliente são inválidos.' USING ERRCODE = 'FA904', DETAIL = 'Município de outro estado.';
  END IF;

  INSERT INTO public.customer (
    economic_group_id, person_type, document, name, trade_name, birth_date, phone, email,
    postal_code, street, street_number, complement, district, city, city_code, state, state_registration, ie_indicator
  ) VALUES (
    group_id, kind, COALESCE(app.clean_document(p_data ->> 'document'), ''), app.clean_text(p_data ->> 'name'),
    CASE WHEN kind = 'company' THEN app.clean_text(p_data ->> 'tradeName') END,
    CASE WHEN kind = 'individual' THEN NULLIF(p_data ->> 'birthDate', '')::date END,
    app.clean_digits(p_data ->> 'phone'), pg_catalog.lower(app.clean_text(p_data ->> 'email')),
    app.clean_digits(p_data ->> 'postalCode'), app.clean_text(p_data ->> 'street'), app.clean_text(p_data ->> 'streetNumber'),
    app.clean_text(p_data ->> 'complement'), app.clean_text(p_data ->> 'district'), app.clean_text(p_data ->> 'city'),
    city_code, uf, app.clean_state_registration(p_data ->> 'stateRegistration'), app.clean_ie_indicator(p_data ->> 'ieIndicator')
  ) RETURNING id INTO new_id;

  FOREACH purpose IN ARRAY ARRAY['cashback', 'marketing', 'purchase_email', 'whatsapp'] LOOP
    IF (p_data -> 'consents' ->> purpose) = 'true' THEN
      INSERT INTO public.customer_consent_event (economic_group_id, customer_id, purpose, granted, channel)
      VALUES (group_id, new_id, purpose, true, 'store');
    END IF;
  END LOOP;

  INSERT INTO public.pdv_customer_cache (economic_group_id, terminal_id, customer_id)
  VALUES (group_id, terminal_row.id, new_id);
  SELECT d.data INTO result FROM app.pdv_customer_data(terminal_row.id, ARRAY[new_id]) d;
  RETURN pg_catalog.jsonb_build_object('id', new_id, 'data', result);
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_update_customer(p_operator_id uuid, p_customer_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.pdv_require_customer_editor(p_operator_id);
  terminal_row public.terminal := app.require_active_terminal();
  customer_row public.customer;
  previous_user text := pg_catalog.current_setting('app.user_id', true);
  current_state jsonb;
  purpose text;
  wanted text;
  new_email text;
BEGIN
  SELECT c.* INTO customer_row FROM public.customer c
   WHERE c.id = p_customer_id AND c.economic_group_id = group_id AND c.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer %s.', p_customer_id);
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object'
     OR app.clean_text(p_data ->> 'name') IS NULL OR pg_catalog.length(app.clean_text(p_data ->> 'name')) < 3 THEN
    RAISE EXCEPTION 'Os dados do cliente são inválidos.' USING ERRCODE = 'FA904', DETAIL = 'Nome do cliente no PDV.';
  END IF;
  new_email := pg_catalog.lower(app.clean_text(p_data ->> 'email'));
  current_state := app.customer_consent_state(p_customer_id);
  -- Receber as compras por e-mail precisa do e-mail: vale para quem marca agora e para quem já
  -- tinha marcado e ficaria sem o endereço.
  IF COALESCE(p_data -> 'consents' ->> 'purchase_email', current_state ->> 'purchase_email') = 'true' AND new_email IS NULL THEN
    RAISE EXCEPTION 'O cliente não tem e-mail no cadastro.' USING ERRCODE = 'FA655', DETAIL = 'Compra por e-mail sem e-mail no PDV.';
  END IF;

  -- A alteração fica no nome do operador do caixa (o terminal não tem usuário na transação).
  PERFORM pg_catalog.set_config('app.user_id', p_operator_id::text, true);
  UPDATE public.customer c
     SET document = COALESCE(app.clean_document(p_data ->> 'document'), ''),
         name = app.clean_text(p_data ->> 'name'),
         trade_name = CASE WHEN c.person_type = 'company' THEN app.clean_text(p_data ->> 'tradeName') END,
         birth_date = CASE WHEN c.person_type = 'individual' THEN NULLIF(p_data ->> 'birthDate', '')::date END,
         email = new_email,
         state_registration = CASE WHEN c.person_type = 'company' THEN app.clean_state_registration(p_data ->> 'stateRegistration')
                                   ELSE c.state_registration END,
         ie_indicator = CASE WHEN c.person_type = 'company' THEN app.clean_ie_indicator(p_data ->> 'ieIndicator')
                             ELSE c.ie_indicator END
   WHERE c.id = p_customer_id;

  -- Só a decisão que mudou vira evento: o histórico de consentimento não ganha repetição.
  FOREACH purpose IN ARRAY ARRAY['cashback', 'marketing', 'purchase_email', 'whatsapp'] LOOP
    wanted := p_data -> 'consents' ->> purpose;
    IF wanted IN ('true', 'false') AND wanted IS DISTINCT FROM (current_state ->> purpose) THEN
      INSERT INTO public.customer_consent_event (economic_group_id, customer_id, purpose, granted, channel)
      VALUES (group_id, p_customer_id, purpose, wanted::boolean, 'store');
    END IF;
  END LOOP;
  PERFORM pg_catalog.set_config('app.user_id', COALESCE(previous_user, ''), true);

  -- O caixa passa a receber o cliente nas próximas sincronizações.
  INSERT INTO public.pdv_customer_cache (economic_group_id, terminal_id, customer_id)
  VALUES (group_id, terminal_row.id, p_customer_id)
  ON CONFLICT DO NOTHING;
  RETURN pg_catalog.jsonb_build_object(
    'data', (SELECT d.data FROM app.pdv_customer_data(terminal_row.id, ARRAY[p_customer_id]) d),
    'consents', app.customer_consent_state(p_customer_id));
END;
$$;

-- Para qual telefone do cliente a mensagem vai: o marcado como WhatsApp no cadastro (o principal
-- primeiro, depois o mais recente); sem nenhum marcado, o telefone principal.
CREATE FUNCTION app.whatsapp_customer_phone(p_customer_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(
    (SELECT app.whatsapp_phone(p.number) FROM public.customer_phone p
      WHERE p.customer_id = p_customer_id AND p.whatsapp AND p.deleted_at IS NULL
      ORDER BY p.is_primary DESC, p.created_at DESC, p.id DESC LIMIT 1),
    (SELECT app.whatsapp_phone(c.phone) FROM public.customer c WHERE c.id = p_customer_id AND c.deleted_at IS NULL))
$$;
REVOKE ALL ON FUNCTION app.whatsapp_customer_phone(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.whatsapp_queue(
  p_branch_id uuid, p_kind text, p_customer_id uuid, p_fields jsonb, p_dedupe_key text, p_source_id uuid, p_reference_date date DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_notice public.branch_whatsapp_notice;
  v_sender public.branch_whatsapp;
  v_customer public.customer;
  v_phone text;
  v_branch_name text;
  v_id uuid;
BEGIN
  SELECT * INTO v_notice FROM public.branch_whatsapp_notice n
   WHERE n.branch_id = p_branch_id AND n.kind = p_kind AND n.enabled AND n.deleted_at IS NULL;
  IF v_notice.id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_sender FROM public.branch_whatsapp w WHERE w.branch_id = p_branch_id AND w.deleted_at IS NULL;
  IF v_sender.id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_customer FROM public.customer c
   WHERE c.id = p_customer_id AND c.economic_group_id = v_notice.economic_group_id AND c.deleted_at IS NULL;
  v_phone := app.whatsapp_customer_phone(v_customer.id);
  IF v_customer.id IS NULL OR v_phone IS NULL OR NOT app.whatsapp_consent(v_customer.id)
     OR app.whatsapp_is_blocked(v_notice.economic_group_id, v_phone) THEN
    RETURN NULL;
  END IF;
  SELECT b.name INTO v_branch_name FROM public.branch b WHERE b.id = p_branch_id;
  INSERT INTO public.whatsapp_message (
    economic_group_id, branch_id, sender_branch_id, kind, to_phone, to_name, body, customer_id, source_id, reference_date, dedupe_key)
  VALUES (
    v_notice.economic_group_id, p_branch_id, COALESCE(v_sender.uses_branch_id, p_branch_id), p_kind, v_phone,
    pg_catalog.left(v_customer.name, 120),
    app.whatsapp_render(COALESCE(v_notice.template, app.whatsapp_notice_default(p_kind)), COALESCE(p_fields, '{}'::jsonb) || pg_catalog.jsonb_build_object(
      'cliente', pg_catalog.initcap(pg_catalog.split_part(pg_catalog.btrim(v_customer.name), ' ', 1)),
      'filial', pg_catalog.initcap(v_branch_name))),
    v_customer.id, p_source_id, p_reference_date, p_dedupe_key)
  ON CONFLICT (branch_id, kind, dedupe_key) WHERE dedupe_key IS NOT NULL AND deleted_at IS NULL DO NOTHING
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;
