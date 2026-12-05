-- Up Migration

-- Correção do cadastro do cliente na tela de vendas (com internet): nome, documento, nascimento,
-- e-mail, dados da pessoa jurídica e os consentimentos. Endereços e telefones seguem pela procedure
-- própria (app.pdv_save_customer_contact). Vale a mesma permissão do cadastro (pdv.customer_create).

-- Decisão mais recente do cliente em cada finalidade que o caixa mostra.
CREATE FUNCTION app.customer_consent_state(p_customer_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_object_agg(p.purpose, COALESCE((
           SELECT e.granted FROM public.customer_consent_event e
            WHERE e.customer_id = p_customer_id AND e.purpose = p.purpose AND e.deleted_at IS NULL
            ORDER BY e.created_at DESC, e.id DESC LIMIT 1), false))
    FROM pg_catalog.unnest(ARRAY['cashback', 'marketing', 'purchase_email']) AS p(purpose)
$$;

-- Consentimentos do cliente para a tela de edição do caixa: só o operador que pode cadastrar.
CREATE FUNCTION app.pdv_customer_consents(p_operator_id uuid, p_customer_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.pdv_require_customer_editor(p_operator_id);
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.customer c
                  WHERE c.id = p_customer_id AND c.economic_group_id = group_id AND c.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer %s.', p_customer_id);
  END IF;
  RETURN app.customer_consent_state(p_customer_id);
END;
$$;

CREATE FUNCTION app.pdv_update_customer(p_operator_id uuid, p_customer_id uuid, p_data jsonb) RETURNS jsonb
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
  FOREACH purpose IN ARRAY ARRAY['cashback', 'marketing', 'purchase_email'] LOOP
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

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_customer_consents(uuid, uuid), app.pdv_update_customer(uuid, uuid, jsonb) TO farmaerp_app;
