-- Up Migration

-- Pedido de 26/12: forma de pagamento padrão e redes sociais no cadastro do cliente.
--   * A forma padrão já vem marcada no pagamento do caixa. Abrir o crediário (na tela ou pela
--     importação) preenche o campo com a forma de crediário, se ele estiver vazio; a forma escolhida à
--     mão fica. Quem já tinha crediário recebe o mesmo aqui.
--   * As redes sociais seguem o caminho dos telefones: lista própria, gravada na retaguarda e no PDV.

ALTER TABLE customer ADD COLUMN default_payment_form_id uuid REFERENCES payment_form (id);
CREATE INDEX customer_default_payment_form_idx ON customer (default_payment_form_id);
CREATE OR REPLACE VIEW v_customer WITH (security_invoker = true) AS
  SELECT * FROM customer WHERE deleted_at IS NULL;

-- A forma é do mesmo grupo e está ativa na hora da escolha. Desativada depois, o campo fica e o caixa a ignora.
CREATE FUNCTION app.guard_customer_payment_form() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.payment_form f
     WHERE f.id = NEW.default_payment_form_id AND f.economic_group_id = NEW.economic_group_id AND f.active AND f.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('payment_form %s.', NEW.default_payment_form_id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_customer_payment_form_insert BEFORE INSERT ON customer
  FOR EACH ROW WHEN (NEW.default_payment_form_id IS NOT NULL)
  EXECUTE FUNCTION app.guard_customer_payment_form();
CREATE TRIGGER guard_customer_payment_form BEFORE UPDATE OF default_payment_form_id ON customer
  FOR EACH ROW WHEN (NEW.default_payment_form_id IS NOT NULL AND NEW.default_payment_form_id IS DISTINCT FROM OLD.default_payment_form_id)
  EXECUTE FUNCTION app.guard_customer_payment_form();

-- Crediário como forma padrão, só de quem está sem forma. É só uma sugestão para o caixa: qualquer erro
-- (ex.: cadastro antigo que hoje não passaria nas regras do cliente) vira aviso no log e nunca impede
-- abrir ou importar o crediário. Verdadeiro: preencheu.
CREATE FUNCTION app.default_customer_to_credit(p_customer_id uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.customer c
     SET default_payment_form_id = (
       SELECT f.id FROM public.payment_form f
        WHERE f.economic_group_id = c.economic_group_id AND f.kind = 'store_credit' AND f.active AND f.deleted_at IS NULL
        ORDER BY f.position, f.created_at, f.id LIMIT 1)
   WHERE c.id = p_customer_id AND c.default_payment_form_id IS NULL AND c.deleted_at IS NULL
     AND EXISTS (SELECT 1 FROM public.payment_form f
                  WHERE f.economic_group_id = c.economic_group_id AND f.kind = 'store_credit' AND f.active AND f.deleted_at IS NULL);
  RETURN FOUND;
EXCEPTION WHEN OTHERS THEN
  RAISE WARNING 'Cliente % ficou sem a forma de pagamento padrão (%).', p_customer_id, SQLSTATE;
  RETURN false;
END;
$$;

CREATE FUNCTION app.credit_account_opened() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.default_customer_to_credit(NEW.customer_id);
  RETURN NULL;
END;
$$;
CREATE TRIGGER credit_account_opened AFTER INSERT ON credit_account
  FOR EACH ROW EXECUTE FUNCTION app.credit_account_opened();

CREATE TABLE customer_social (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  customer_id uuid NOT NULL REFERENCES customer (id),
  network text NOT NULL CONSTRAINT customer_social_network_check CHECK (
    network IN ('instagram', 'facebook', 'whatsapp', 'telegram', 'tiktok', 'other')),
  -- Número ou nickname, como a pessoa digitou.
  handle text NOT NULL CONSTRAINT customer_social_handle_check CHECK (handle = pg_catalog.btrim(handle) AND pg_catalog.length(handle) BETWEEN 1 AND 100),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX customer_social_handle_key ON customer_social (customer_id, network, pg_catalog.lower(handle)) WHERE deleted_at IS NULL;
CREATE INDEX customer_social_economic_group_id_idx ON customer_social (economic_group_id);
CALL app.apply_table_standard('public.customer_social');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON customer_social
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'customer_id');
CREATE POLICY customer_social_select ON customer_social FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (SELECT app.has_permission_anywhere('customers.view') OR app.has_permission_anywhere('customers.manage')));
CREATE VIEW v_customer_social WITH (security_invoker = true) AS SELECT * FROM customer_social WHERE deleted_at IS NULL;
GRANT SELECT ON customer_social, v_customer_social TO farmaerp_app;
CREATE TRIGGER customer_social_changed AFTER INSERT OR UPDATE ON customer_social
  FOR EACH ROW EXECUTE FUNCTION app.customer_contact_changed();

CREATE FUNCTION app.customer_social_write(p_group_id uuid, p_customer_id uuid, p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  saved uuid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.customer c WHERE c.id = p_customer_id AND c.economic_group_id = p_group_id AND c.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer %s.', p_customer_id);
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR app.clean_text(p_data ->> 'handle') IS NULL
     OR p_data ->> 'network' IS NULL THEN
    RAISE EXCEPTION 'A rede social do cliente é inválida ou já está no cadastro.' USING ERRCODE = 'FA436', DETAIL = 'Rede social fora do formato.';
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.customer_social (economic_group_id, customer_id, network, handle)
    VALUES (p_group_id, p_customer_id, p_data ->> 'network', app.clean_text(p_data ->> 'handle'))
    RETURNING id INTO saved;
  ELSE
    UPDATE public.customer_social s SET network = p_data ->> 'network', handle = app.clean_text(p_data ->> 'handle')
     WHERE s.id = p_id AND s.customer_id = p_customer_id AND s.deleted_at IS NULL
    RETURNING s.id INTO saved;
    IF saved IS NULL THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer_social %s.', p_id);
    END IF;
  END IF;
  RETURN saved;
END;
$$;
CREATE FUNCTION app.save_customer_social(p_customer_id uuid, p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$ SELECT app.customer_social_write(app.require_customers_manage(), p_customer_id, p_id, p_data) $$;

-- Iguais às de antes (0133, 0288 e 0306), com a forma padrão e as redes sociais. A forma só muda quando
-- vem no pedido: o PDV desatualizado não apaga a escolha.
CREATE OR REPLACE FUNCTION app.customer_contacts(p_customer_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'addresses', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', a.id, 'label', a.label, 'postal_code', a.postal_code, 'street', a.street, 'street_number', a.street_number,
               'complement', a.complement, 'district', a.district, 'city', a.city, 'city_code', a.city_code, 'state', a.state,
               'reference', a.reference, 'is_primary', a.is_primary) ORDER BY a.is_primary DESC, a.created_at, a.id)
        FROM public.customer_address a WHERE a.customer_id = c.id AND a.deleted_at IS NULL), '[]'::jsonb),
    'phones', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', p.id, 'label', p.label, 'number', p.number, 'whatsapp', p.whatsapp, 'is_primary', p.is_primary)
               ORDER BY p.is_primary DESC, p.created_at, p.id)
        FROM public.customer_phone p WHERE p.customer_id = c.id AND p.deleted_at IS NULL), '[]'::jsonb),
    'socials', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', s.id, 'network', s.network, 'handle', s.handle)
                                       ORDER BY s.created_at, s.id)
        FROM public.customer_social s WHERE s.customer_id = c.id AND s.deleted_at IS NULL), '[]'::jsonb))
    FROM public.customer c
   WHERE c.id = p_customer_id AND c.deleted_at IS NULL AND c.economic_group_id = app.current_user_group()
     AND (app.has_permission_anywhere('customers.view') OR app.has_permission_anywhere('customers.manage'))
$$;

CREATE OR REPLACE FUNCTION app.customer_contact_remove(p_group_id uuid, p_kind text, p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  owner uuid;
  was_primary boolean;
BEGIN
  IF p_kind = 'address' THEN
    SELECT a.customer_id, a.is_primary INTO owner, was_primary FROM public.customer_address a
     WHERE a.id = p_id AND a.economic_group_id = p_group_id AND a.deleted_at IS NULL FOR UPDATE;
    UPDATE public.customer_address a SET deleted_at = pg_catalog.clock_timestamp(), is_primary = false WHERE a.id = p_id AND owner IS NOT NULL;
    IF owner IS NOT NULL AND was_primary THEN
      UPDATE public.customer_address a SET is_primary = true
       WHERE a.id = (SELECT x.id FROM public.customer_address x WHERE x.customer_id = owner AND x.deleted_at IS NULL ORDER BY x.created_at, x.id LIMIT 1);
    END IF;
  ELSIF p_kind = 'phone' THEN
    SELECT p.customer_id, p.is_primary INTO owner, was_primary FROM public.customer_phone p
     WHERE p.id = p_id AND p.economic_group_id = p_group_id AND p.deleted_at IS NULL FOR UPDATE;
    UPDATE public.customer_phone p SET deleted_at = pg_catalog.clock_timestamp(), is_primary = false WHERE p.id = p_id AND owner IS NOT NULL;
    IF owner IS NOT NULL AND was_primary THEN
      UPDATE public.customer_phone p SET is_primary = true
       WHERE p.id = (SELECT x.id FROM public.customer_phone x WHERE x.customer_id = owner AND x.deleted_at IS NULL ORDER BY x.created_at, x.id LIMIT 1);
    END IF;
  ELSIF p_kind = 'social' THEN
    UPDATE public.customer_social s SET deleted_at = pg_catalog.clock_timestamp()
     WHERE s.id = p_id AND s.economic_group_id = p_group_id AND s.deleted_at IS NULL
    RETURNING s.customer_id INTO owner;
  END IF;
  IF owner IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('%s %s.', p_kind, p_id);
  END IF;
  PERFORM app.customer_mirror_contacts(owner);
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_save_customer_contact(p_operator_id uuid, p_customer_id uuid, p_kind text, p_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.pdv_require_customer_editor(p_operator_id);
  terminal_row public.terminal := app.require_active_terminal();
BEGIN
  IF p_kind = 'address' THEN
    PERFORM app.customer_address_write(group_id, p_customer_id, p_id, p_data);
  ELSIF p_kind = 'phone' THEN
    PERFORM app.customer_phone_write(group_id, p_customer_id, p_id, p_data);
  ELSIF p_kind = 'social' THEN
    PERFORM app.customer_social_write(group_id, p_customer_id, p_id, p_data);
  ELSE
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Tipo de contato do cliente.';
  END IF;
  -- O caixa passa a receber o cliente nas próximas sincronizações.
  INSERT INTO public.pdv_customer_cache (economic_group_id, terminal_id, customer_id)
  VALUES (group_id, terminal_row.id, p_customer_id)
  ON CONFLICT DO NOTHING;
  RETURN (SELECT d.data FROM app.pdv_customer_data(terminal_row.id, ARRAY[p_customer_id]) d);
END;
$$;

CREATE OR REPLACE FUNCTION app.update_customer(p_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_customers_manage();
BEGIN
  UPDATE public.customer c
     SET document = COALESCE(app.clean_document(p_data ->> 'document'), ''),
         name = COALESCE(app.clean_text(p_data ->> 'name'), ''),
         trade_name = app.clean_text(p_data ->> 'tradeName'),
         birth_date = (p_data ->> 'birthDate')::date,
         phone = CASE WHEN p_data ? 'phone' THEN app.clean_digits(p_data ->> 'phone') ELSE c.phone END,
         email = pg_catalog.lower(app.clean_text(p_data ->> 'email')),
         postal_code = CASE WHEN p_data ? 'postalCode' THEN app.clean_digits(p_data ->> 'postalCode') ELSE c.postal_code END,
         street = CASE WHEN p_data ? 'street' THEN app.clean_text(p_data ->> 'street') ELSE c.street END,
         street_number = CASE WHEN p_data ? 'streetNumber' THEN app.clean_text(p_data ->> 'streetNumber') ELSE c.street_number END,
         complement = CASE WHEN p_data ? 'complement' THEN app.clean_text(p_data ->> 'complement') ELSE c.complement END,
         district = CASE WHEN p_data ? 'district' THEN app.clean_text(p_data ->> 'district') ELSE c.district END,
         city = CASE WHEN p_data ? 'city' THEN app.clean_text(p_data ->> 'city') ELSE c.city END,
         city_code = CASE WHEN p_data ? 'cityCode' THEN app.clean_digits(p_data ->> 'cityCode') ELSE c.city_code END,
         state = CASE WHEN p_data ? 'state' THEN pg_catalog.upper(app.clean_text(p_data ->> 'state')) ELSE c.state END,
         state_registration = app.clean_state_registration(p_data ->> 'stateRegistration'),
         ie_indicator = app.clean_ie_indicator(p_data ->> 'ieIndicator'),
         default_payment_form_id = CASE WHEN p_data ? 'defaultPaymentFormId' THEN NULLIF(p_data ->> 'defaultPaymentFormId', '')::uuid
                                        ELSE c.default_payment_form_id END
   WHERE c.id = p_id AND c.economic_group_id = group_id AND c.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer %s.', p_id);
  END IF;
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
                             ELSE c.ie_indicator END,
         default_payment_form_id = CASE WHEN p_data ? 'defaultPaymentFormId' THEN NULLIF(p_data ->> 'defaultPaymentFormId', '')::uuid
                                        ELSE c.default_payment_form_id END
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
           -- Forma que já vem marcada no pagamento.
           'default_payment_form_id', c.default_payment_form_id,
           'socials', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', s.id, 'network', s.network, 'handle', s.handle)
                                              ORDER BY s.created_at, s.id)
               FROM public.customer_social s WHERE s.customer_id = c.id AND s.deleted_at IS NULL), '[]'::jsonb),
           -- Endereços e telefones (o principal primeiro), para a entrega escolher sem internet.
           'addresses', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', a.id, 'label', a.label, 'postal_code', a.postal_code, 'street', a.street, 'street_number', a.street_number,
                      'complement', a.complement, 'district', a.district, 'city', a.city, 'city_code', a.city_code, 'state', a.state,
                      'reference', a.reference, 'is_primary', a.is_primary) ORDER BY a.is_primary DESC, a.created_at, a.id)
               FROM public.customer_address a WHERE a.customer_id = c.id AND a.deleted_at IS NULL), '[]'::jsonb),
           'phones', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', p.id, 'label', p.label, 'number', p.number, 'whatsapp', p.whatsapp, 'is_primary', p.is_primary)
                      ORDER BY p.is_primary DESC, p.created_at, p.id)
               FROM public.customer_phone p WHERE p.customer_id = c.id AND p.deleted_at IS NULL), '[]'::jsonb),
           -- Compra por e-mail: só o endereço mascarado, e só quando a nota vai mesmo (cliente
           -- autorizou e a filial do terminal envia). É o aviso ao concluir a venda.
           'purchase_email_to', CASE WHEN app.purchase_email_consent(c.id) AND EXISTS (
               SELECT 1 FROM public.terminal t
                 JOIN public.branch_mail_account m ON m.branch_id = t.branch_id AND m.deleted_at IS NULL AND m.send_purchases
                WHERE t.id = p_terminal_id)
             THEN app.mask_email(c.email) END,
           -- Nota por WhatsApp: só o final do telefone, e só de quem a central pode avisar (o resto da
           -- condição é da filial e desce em sale_whatsapp, nos dados dela).
           'whatsapp_phone_end', app.customer_whatsapp_phone_end(c.id),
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
           -- Prescritores das receitas do cliente (o mais recente primeiro), sugeridos na próxima receita.
           'prescribers', COALESCE((
             SELECT pg_catalog.jsonb_agg(cp.health_professional_id ORDER BY cp.last_prescribed_at DESC, cp.health_professional_id)
               FROM public.customer_professional cp
               JOIN public.health_professional hp ON hp.id = cp.health_professional_id AND hp.deleted_at IS NULL AND hp.active
              WHERE cp.customer_id = c.id AND cp.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Crediário: limite, parâmetros e parcelas em aberto, para vender e receber sem internet;
           -- as vendas das parcelas (com os produtos) e os números do cliente, para a tela de recebimento.
           'credit', (
             SELECT pg_catalog.jsonb_build_object(
                      'account_id', a.id, 'status', a.status, 'credit_limit', a.credit_limit,
                      'terms', app.credit_terms(a), 'policy', app.credit_policy_json(a.home_branch_id),
                      'installments', app.credit_states_by_line(a.id),
                      'sales', app.credit_open_sales(a.id),
                      'stats', app.credit_customer_stats(c.id),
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

-- Quem já tem crediário e está sem forma padrão.
SELECT pg_catalog.count(*) FILTER (WHERE app.default_customer_to_credit(a.customer_id)) AS customers_filled
  FROM credit_account a WHERE a.deleted_at IS NULL;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.save_customer_social(uuid, uuid, jsonb) TO farmaerp_app;
