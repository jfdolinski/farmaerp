-- Pix por QR Code no caixa: a forma de pagamento do tipo PIX pode ter a chave, o nome e a cidade de
-- quem recebe. Com eles, o PDV monta o "Pix copia e cola" (QR Code estático do Banco Central, o
-- BR Code) com o valor do pagamento, mostra no caixa e na tela do cliente. O dinheiro não é
-- conferido pelo sistema: o operador confere o comprovante e lança.

-- Chave como o banco guarda: e-mail em minúsculas, celular +55 só com números, chave aleatória em
-- minúsculas, CPF/CNPJ sem pontuação (CNPJ pode ter letras).
CREATE FUNCTION app.clean_pix_key(p_value text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN v IS NULL OR v = '' THEN NULL
    WHEN pg_catalog.strpos(v, '@') > 0 THEN pg_catalog.lower(v)
    WHEN v ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN pg_catalog.lower(v)
    WHEN pg_catalog.left(v, 1) = '+' THEN '+' || pg_catalog.regexp_replace(v, '[^0-9]', '', 'g')
    ELSE pg_catalog.upper(pg_catalog.regexp_replace(v, '[^0-9A-Za-z]', '', 'g'))
  END
    FROM (SELECT pg_catalog.btrim(p_value) AS v) AS s
$$;

-- Nome e cidade no Pix: sem acento (o padrão só aceita letras simples), espaços únicos.
CREATE FUNCTION app.clean_pix_text(p_value text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT NULLIF(pg_catalog.btrim(pg_catalog.regexp_replace(pg_catalog.translate(p_value,
    'ÁÀÂÃÄáàâãäÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇçÑñ',
    'AAAAAaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCcNn'), '\s+', ' ', 'g')), '')
$$;

-- Chave válida: e-mail (até 77), CPF ou CNPJ com dígitos certos, celular +55, chave aleatória.
CREATE FUNCTION app.is_valid_pix_key(p_key text) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT p_key IS NOT NULL AND (
    (pg_catalog.length(p_key) <= 77 AND p_key ~ '^[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}$')
    OR app.is_valid_cpf(p_key)
    OR app.is_valid_cnpj(p_key)
    OR p_key ~ '^\+55[0-9]{10,11}$'
    OR p_key ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  )
$$;

ALTER TABLE payment_form
  ADD COLUMN pix_key text,
  ADD COLUMN pix_name text,
  ADD COLUMN pix_city text,
  -- Os três juntos e só no PIX. Nome até 25 e cidade até 15 letras simples (limites do BR Code).
  ADD CONSTRAINT payment_form_pix_check CHECK (
    (pix_key IS NULL AND pix_name IS NULL AND pix_city IS NULL)
    OR (kind = 'pix' AND pix_key IS NOT NULL AND pix_name IS NOT NULL AND pix_city IS NOT NULL
        AND app.is_valid_pix_key(pix_key)
        AND pix_name ~ '^[A-Za-z0-9 .,&''/-]{1,25}$' AND pix_name = pg_catalog.btrim(pix_name)
        AND pix_city ~ '^[A-Za-z0-9 .''-]{1,15}$' AND pix_city = pg_catalog.btrim(pix_city))
  );

-- Inclui (p_id nulo) ou altera. Nome repetido: FA016; dados inválidos (inclusive o Pix): FA017.
-- Sem a chave, o Pix fica sem QR Code (nome e cidade também saem).
CREATE OR REPLACE FUNCTION app.save_payment_form(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  before public.payment_form;
  saved public.payment_form;
  event_kind text;
  key text;
  receiver text;
  city text;
BEGIN
  IF NOT app.has_permission_anywhere('payment_forms.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Forma de pagamento sem payment_forms.manage.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object'
     OR (p_data ? 'active' AND pg_catalog.jsonb_typeof(p_data -> 'active') IS DISTINCT FROM 'boolean')
     OR (p_data ? 'asks_authorization' AND pg_catalog.jsonb_typeof(p_data -> 'asks_authorization') IS DISTINCT FROM 'boolean')
     OR (p_data ? 'fee_percent' AND pg_catalog.jsonb_typeof(p_data -> 'fee_percent') IS DISTINCT FROM 'number')
     OR (p_data ? 'settlement_days' AND (pg_catalog.jsonb_typeof(p_data -> 'settlement_days') IS DISTINCT FROM 'number'
                                         OR (p_data ->> 'settlement_days') !~ '^[0-9]{1,3}$'))
     OR (p_data ? 'position' AND (pg_catalog.jsonb_typeof(p_data -> 'position') IS DISTINCT FROM 'number'
                                  OR (p_data ->> 'position') !~ '^[0-9]{1,3}$')) THEN
    RAISE EXCEPTION 'Os dados da forma de pagamento são inválidos.' USING ERRCODE = 'FA017';
  END IF;
  key := app.clean_pix_key(p_data ->> 'pix_key');
  receiver := CASE WHEN key IS NOT NULL THEN app.clean_pix_text(p_data ->> 'pix_name') END;
  city := CASE WHEN key IS NOT NULL THEN app.clean_pix_text(p_data ->> 'pix_city') END;
  BEGIN
    IF p_id IS NULL THEN
      INSERT INTO public.payment_form (
        economic_group_id, name, kind, card_brand, asks_authorization, fee_percent, settlement_days, position, active,
        pix_key, pix_name, pix_city
      ) VALUES (
        group_id, app.clean_text(p_data ->> 'name'), p_data ->> 'kind', app.clean_text(p_data ->> 'card_brand'),
        COALESCE((p_data ->> 'asks_authorization')::boolean, false), COALESCE((p_data ->> 'fee_percent')::numeric, 0),
        COALESCE((p_data ->> 'settlement_days')::integer, 0), COALESCE((p_data ->> 'position')::integer, 0),
        COALESCE((p_data ->> 'active')::boolean, true), key, receiver, city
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
      UPDATE public.payment_form f
         SET name = app.clean_text(p_data ->> 'name'), kind = p_data ->> 'kind',
             card_brand = app.clean_text(p_data ->> 'card_brand'),
             asks_authorization = COALESCE((p_data ->> 'asks_authorization')::boolean, false),
             fee_percent = COALESCE((p_data ->> 'fee_percent')::numeric, 0),
             settlement_days = COALESCE((p_data ->> 'settlement_days')::integer, 0),
             position = COALESCE((p_data ->> 'position')::integer, 0),
             active = COALESCE((p_data ->> 'active')::boolean, f.active),
             pix_key = key, pix_name = receiver, pix_city = city
       WHERE f.id = p_id
      RETURNING f.* INTO saved;
      event_kind := CASE
        WHEN before.active AND NOT saved.active THEN 'deactivated'
        WHEN NOT before.active AND saved.active THEN 'activated'
        ELSE 'changed'
      END;
    END IF;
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
    'pix_key', saved.pix_key, 'pix_name', saved.pix_name, 'pix_city', saved.pix_city));
  RETURN saved.id;
END;
$$;

-- Lista da retaguarda, agora com o Pix. O tipo de retorno muda: recriada.
DROP FUNCTION app.list_payment_forms(boolean);
CREATE FUNCTION app.list_payment_forms(p_include_inactive boolean)
RETURNS TABLE (
  id uuid, name text, kind text, card_brand text, asks_authorization boolean, fee_percent numeric,
  settlement_days integer, "position" integer, active boolean, used boolean, updated_at timestamptz, can_manage boolean,
  pix_key text, pix_name text, pix_city text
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
         f.updated_at, allowed, f.pix_key, f.pix_name, f.pix_city
    FROM public.payment_form f
   WHERE f.economic_group_id = app.current_user_group() AND f.deleted_at IS NULL
     AND (f.active OR COALESCE(p_include_inactive, false))
   ORDER BY f.position, f.name;
END;
$$;

-- Dados da forma para o PDV, com o Pix (só quando tem a chave). Inativa desce vazia.
CREATE OR REPLACE FUNCTION app.pdv_payment_form_data(p_group_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN f.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
           'name', f.name, 'kind', f.kind, 'card_brand', f.card_brand,
           'asks_authorization', f.asks_authorization, 'position', f.position)
           || CASE WHEN f.pix_key IS NOT NULL THEN pg_catalog.jsonb_build_object(
                'pix_key', f.pix_key, 'pix_name', f.pix_name, 'pix_city', f.pix_city)
              ELSE '{}'::jsonb END
         END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.payment_form f
      ON f.id = ids.id AND f.economic_group_id = p_group_id AND f.deleted_at IS NULL AND f.active
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.save_payment_form(uuid, jsonb),
  app.list_payment_forms(boolean),
  app.payment_form_history(uuid)
TO farmaerp_app;
