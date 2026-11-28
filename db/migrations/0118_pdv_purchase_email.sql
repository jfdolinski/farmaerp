-- Up Migration

-- E-mail da filial (parte 4b): o caixa. O cadastro rápido do PDV ganha o e-mail e o consentimento
-- de receber as compras por e-mail; o cliente desce ao caixa com o endereço mascarado quando a compra
-- vai mesmo por e-mail (autorizou e a filial envia), para o aviso ao concluir a venda. O caixa nunca
-- recebe esse endereço por inteiro só por causa disto.
--
-- Mudou a decisão do cliente ou o envio da filial: o cliente desce de novo aos caixas que o guardam.

CREATE OR REPLACE FUNCTION app.pdv_customer_data(p_terminal_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN c.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
           'code', c.code, 'person_type', c.person_type, 'name', c.name, 'trade_name', c.trade_name,
           'document', c.document, 'birth_date', c.birth_date, 'phone', c.phone, 'email', c.email,
           'postal_code', c.postal_code, 'street', c.street, 'street_number', c.street_number,
           'complement', c.complement, 'district', c.district, 'city', c.city, 'city_code', c.city_code,
           'state', c.state,
           'state_registration', c.state_registration,
           'ie_indicator', app.customer_ie_indicator(c.ie_indicator, c.state_registration),
           'customer_group_id', c.customer_group_id,
           -- Compra por e-mail: só o endereço mascarado, e só quando a nota vai mesmo (cliente
           -- autorizou e a filial do terminal envia). É o aviso ao concluir a venda.
           'purchase_email_to', CASE WHEN app.purchase_email_consent(c.id) AND EXISTS (
               SELECT 1 FROM public.terminal t
                 JOIN public.branch_mail_account m ON m.branch_id = t.branch_id AND m.deleted_at IS NULL AND m.send_purchases
                WHERE t.id = p_terminal_id)
             THEN app.mask_email(c.email) END,
           'abc_curve', (
             SELECT a.curve FROM public.customer_abc a
              WHERE a.customer_id = c.id AND a.deleted_at IS NULL
                AND a.branch_id = (SELECT t.branch_id FROM public.terminal t WHERE t.id = p_terminal_id)
           ),
           'agreements', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'agreement_id', a.id, 'name', a.name, 'registration', ca.registration,
                      'credit_limit', ca.credit_limit, 'used', app.agreement_used(c.id, a.id)) ORDER BY a.name)
               FROM public.customer_agreement ca
               JOIN public.agreement a ON a.id = ca.agreement_id AND a.deleted_at IS NULL
              WHERE ca.customer_id = c.id AND ca.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Crediário: limite, parâmetros e parcelas em aberto, para vender e receber sem internet.
           'credit', (
             SELECT pg_catalog.jsonb_build_object(
                      'account_id', a.id, 'status', a.status, 'credit_limit', a.credit_limit,
                      'terms', app.credit_terms(a), 'policy', app.credit_policy_json(a.home_branch_id),
                      'installments', app.credit_states(a.id),
                      'dependents', COALESCE((
                        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                 'id', d.id, 'name', d.name, 'relationship', d.relationship) ORDER BY d.name, d.id)
                          FROM public.customer_dependent d
                         WHERE d.customer_id = c.id AND d.credit_allowed AND d.deleted_at IS NULL
                      ), '[]'::jsonb))
               FROM public.credit_account a WHERE a.customer_id = c.id AND a.deleted_at IS NULL
           )
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.pdv_customer_cache cc
      ON cc.customer_id = ids.id AND cc.terminal_id = p_terminal_id AND cc.deleted_at IS NULL
    LEFT JOIN public.customer c ON c.id = ids.id AND c.deleted_at IS NULL
     AND c.economic_group_id = (
       SELECT co.economic_group_id FROM public.terminal t
         JOIN public.branch b ON b.id = t.branch_id JOIN public.company co ON co.id = b.company_id
        WHERE t.id = p_terminal_id)
     AND (cc.id IS NOT NULL OR app.credit_has_debt(ids.id))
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

  FOREACH purpose IN ARRAY ARRAY['cashback', 'marketing', 'purchase_email'] LOOP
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

-- Decisão nova de receber as compras por e-mail: o cliente desce de novo.
CREATE FUNCTION app.track_purchase_email_consent() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.purpose = 'purchase_email' THEN
    PERFORM app.mark_sync_change('customer', NEW.customer_id, NEW.economic_group_id, NULL);
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.track_purchase_email_consent() FROM PUBLIC;
CREATE TRIGGER track_purchase_email_consent AFTER INSERT ON customer_consent_event
  FOR EACH ROW EXECUTE FUNCTION app.track_purchase_email_consent();

-- A filial ligou ou desligou o envio das compras: os clientes guardados nos caixas dela descem de novo.
CREATE FUNCTION app.track_purchase_email_branch() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' OR NEW.send_purchases IS DISTINCT FROM OLD.send_purchases OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at THEN
    PERFORM app.mark_sync_change('customer', cc.customer_id, NEW.economic_group_id, NULL)
       FROM (SELECT DISTINCT cc0.customer_id FROM public.pdv_customer_cache cc0
               JOIN public.terminal t ON t.id = cc0.terminal_id
              WHERE t.branch_id = NEW.branch_id AND cc0.deleted_at IS NULL) cc;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.track_purchase_email_branch() FROM PUBLIC;
CREATE TRIGGER track_purchase_email_branch AFTER INSERT OR UPDATE ON branch_mail_account
  FOR EACH ROW EXECUTE FUNCTION app.track_purchase_email_branch();
