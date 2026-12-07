-- Up Migration

-- Colunas das tabelas de consulta do PDV escolhidas por cada usuário (pedido de 06/12/2026): as
-- mostradas, na ordem, e as escondidas, por tabela ("sales.list", "customer.recent"...). A escolha é
-- feita no PDV, sobe pela outbox (tipo table_layout) e desce com os dados do usuário para todos os
-- caixas das filiais dele. Vale a escolha mais nova (pela hora em que foi feita no caixa). As duas
-- listas vazias são o padrão do sistema.

CREATE TABLE user_table_layout (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  table_key text NOT NULL CONSTRAINT user_table_layout_key_check CHECK (table_key ~ '^[a-z][a-z0-9_]{0,29}(\.[a-z][a-z0-9_]{0,29})?$'),
  shown text[] NOT NULL CONSTRAINT user_table_layout_shown_check CHECK (cardinality(shown) <= 40),
  hidden text[] NOT NULL CONSTRAINT user_table_layout_hidden_check CHECK (cardinality(hidden) <= 40),
  changed_at timestamptz NOT NULL,
  terminal_id uuid REFERENCES terminal (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX user_table_layout_user_key ON user_table_layout (user_id, table_key) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.user_table_layout');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON user_table_layout
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id', 'table_key');
-- Só pelas funções do PDV.
CREATE POLICY user_table_layout_select ON user_table_layout FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_user_table_layout WITH (security_invoker = true) AS
  SELECT * FROM user_table_layout WHERE deleted_at IS NULL;

-- Escolha nova desce para os PDVs da pessoa, com os dados dela.
CREATE FUNCTION app.track_user_table_layout_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.mark_sync_change('user', NEW.user_id, NEW.economic_group_id, NULL);
  RETURN NULL;
END;
$$;
CREATE TRIGGER track_sync_change AFTER INSERT OR UPDATE ON user_table_layout
  FOR EACH ROW EXECUTE FUNCTION app.track_user_table_layout_change();
REVOKE ALL ON FUNCTION app.track_user_table_layout_change() FROM PUBLIC;

-- Escolha de colunas feita no PDV. A que chega atrasada (feita antes da que já está guardada, em
-- outro caixa) é ignorada sem conflito: é só a visão da tela, e a mais nova já vale.
CREATE FUNCTION app.sync_apply_table_layout(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  stamp constant text := '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$';
  code constant text := '^[a-z0-9_]{1,40}$';
  person uuid;
  chosen_shown text[];
  chosen_hidden text[];
  changed timestamptz;
  current_row public.user_table_layout;
BEGIN
  IF (p_payload ->> 'user_id') !~ uuid_any
     OR (p_payload ->> 'table_key') !~ '^[a-z][a-z0-9_]{0,29}(\.[a-z][a-z0-9_]{0,29})?$'
     OR (p_payload ->> 'changed_at') !~ stamp
     OR pg_catalog.jsonb_typeof(p_payload -> 'shown') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_typeof(p_payload -> 'hidden') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'shown') > 40
     OR pg_catalog.jsonb_array_length(p_payload -> 'hidden') > 40
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements((p_payload -> 'shown') || (p_payload -> 'hidden')) e
        WHERE pg_catalog.jsonb_typeof(e.value) IS DISTINCT FROM 'string' OR (e.value #>> '{}') !~ code
     ) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Escolha de colunas fora do formato.';
  END IF;
  chosen_shown := ARRAY(SELECT e.value FROM pg_catalog.jsonb_array_elements_text(p_payload -> 'shown') WITH ORDINALITY e(value, n) ORDER BY e.n);
  chosen_hidden := ARRAY(SELECT e.value FROM pg_catalog.jsonb_array_elements_text(p_payload -> 'hidden') WITH ORDINALITY e(value, n) ORDER BY e.n);
  -- A mesma coluna duas vezes (mostrada e escondida, ou repetida) não é uma escolha.
  IF (SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT c) FROM pg_catalog.unnest(chosen_shown || chosen_hidden) c) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Coluna repetida na escolha de colunas.';
  END IF;
  BEGIN
    changed := (p_payload ->> 'changed_at')::timestamptz;
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Data da escolha de colunas impossível.';
  END;
  SELECT u.id INTO person FROM public.user_account u
   WHERE u.id = (p_payload ->> 'user_id')::uuid AND u.economic_group_id = p_group_id AND u.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Pessoa da escolha de colunas fora do grupo.';
  END IF;

  SELECT l.* INTO current_row FROM public.user_table_layout l
   WHERE l.user_id = person AND l.table_key = p_payload ->> 'table_key' AND l.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    INSERT INTO public.user_table_layout (economic_group_id, user_id, table_key, shown, hidden, changed_at, terminal_id)
    VALUES (p_group_id, person, p_payload ->> 'table_key', chosen_shown, chosen_hidden, changed, p_terminal.id);
  ELSIF current_row.changed_at <= changed THEN
    UPDATE public.user_table_layout
       SET shown = chosen_shown, hidden = chosen_hidden,
           changed_at = changed, terminal_id = p_terminal.id
     WHERE id = current_row.id;
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION app.sync_apply_table_layout(public.terminal, uuid, jsonb) FROM PUBLIC;

-- O caixa sobe a escolha de colunas como um item próprio.
CREATE OR REPLACE FUNCTION app.pdv_apply_item(
  p_terminal public.terminal, p_group_id uuid, p_kind text, p_item_id uuid, p_payload jsonb
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  CASE p_kind
    WHEN 'log' THEN
      PERFORM app.sync_apply_log(p_terminal, p_group_id, p_item_id, p_payload);
    WHEN 'cash_session_open' THEN
      PERFORM app.sync_apply_cash_open(p_terminal, p_group_id, p_payload);
    WHEN 'sale' THEN
      PERFORM app.sync_apply_sale(p_terminal, p_group_id, p_payload);
    WHEN 'sale_return' THEN
      PERFORM app.sync_apply_return(p_terminal, p_group_id, p_payload);
    WHEN 'quote' THEN
      PERFORM app.sync_apply_quote(p_terminal, p_group_id, p_payload);
    WHEN 'cash_movement' THEN
      PERFORM app.sync_apply_cash_movement(p_terminal, p_group_id, p_payload);
    WHEN 'cash_session_close' THEN
      PERFORM app.sync_apply_cash_close(p_terminal, p_group_id, p_payload);
    WHEN 'auth_event' THEN
      PERFORM app.sync_apply_auth_event(p_terminal, p_group_id, p_payload);
    WHEN 'face_enrollment' THEN
      PERFORM app.sync_apply_face_enrollment(p_terminal, p_group_id, p_payload);
    WHEN 'credit_payment' THEN
      PERFORM app.sync_apply_credit_payment(p_terminal, p_group_id, p_payload);
    WHEN 'health_professional' THEN
      PERFORM app.sync_apply_pdv_prescriber(p_terminal, p_group_id, p_payload);
    WHEN 'nfce' THEN
      PERFORM app.sync_apply_nfce(p_terminal, p_group_id, p_payload);
    WHEN 'cart_discard' THEN
      PERFORM app.sync_apply_cart_discard(p_terminal, p_group_id, p_payload);
    WHEN 'sale_delivery' THEN
      PERFORM app.sync_apply_sale_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'quote_delivery' THEN
      PERFORM app.sync_apply_quote_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'delivery_settlement' THEN
      PERFORM app.sync_apply_delivery_settlement(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_pending' THEN
      PERFORM app.sync_apply_nfce_pending(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_resend_result' THEN
      PERFORM app.sync_apply_nfce_resend_result(p_terminal, p_group_id, p_payload);
    WHEN 'sale_checkout' THEN
      PERFORM app.sync_apply_sale_checkout(p_terminal, p_group_id, p_payload);
    WHEN 'sale_invoice_document' THEN
      PERFORM app.sync_apply_sale_invoice_document(p_terminal, p_group_id, p_payload);
    WHEN 'table_layout' THEN
      PERFORM app.sync_apply_table_layout(p_terminal, p_group_id, p_payload);
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

-- Dados do usuário para o PDV, agora com as escolhas de colunas (tabela → mostradas, escondidas e
-- quando foi feita, para o caixa guardar a mais nova).
CREATE OR REPLACE FUNCTION app.pdv_user_data(p_branch_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN EXISTS (SELECT 1 FROM app.user_roles_at(ids.id, p_branch_id) WHERE u.platform_user_id IS NULL) THEN pg_catalog.jsonb_build_object(
           'code', app.user_display_code(u),
           'name', u.name,
           'auth_mode', u.pdv_auth_mode,
           'face', (
             SELECT pg_catalog.jsonb_build_object('model', f.model, 'template', pg_catalog.translate(pg_catalog.encode(f.template, 'base64'), E'\n', ''))
               FROM public.face_template f
              WHERE f.user_id = ids.id AND f.deleted_at IS NULL
           ),
           'pin_hash', (SELECT up.pin_hash FROM public.user_pin up WHERE up.user_id = ids.id AND up.deleted_at IS NULL),
           'pin_set_at', (SELECT up.updated_at FROM public.user_pin up WHERE up.user_id = ids.id AND up.deleted_at IS NULL),
           'pin_policy', (SELECT pg_catalog.jsonb_build_object('complexity', pp.complexity, 'max_age_days', pp.max_age_days)
                            FROM app.user_pin_policy(ids.id) pp),
           'is_admin', EXISTS (
             SELECT 1 FROM app.user_roles_at(ids.id, p_branch_id) r WHERE r.system_key = 'administrator'
           ),
           'roles', (
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', r.id, 'name', r.name) ORDER BY r.name, r.id)
               FROM app.user_roles_at(ids.id, p_branch_id) r
           ),
           'permissions', COALESCE((
             SELECT pg_catalog.jsonb_agg(p.code ORDER BY p.code)
               FROM public.permission p
              WHERE p.deleted_at IS NULL AND app.user_has_permission(ids.id, p.code, p_branch_id)
           ), '[]'::jsonb),
           'limits', COALESCE((
             SELECT pg_catalog.jsonb_object_agg(t.code, app.user_limit(ids.id, p_branch_id, t.code))
               FROM public.limit_type t
              WHERE t.deleted_at IS NULL
           ), '{}'::jsonb),
           'table_layouts', COALESCE((
             SELECT pg_catalog.jsonb_object_agg(l.table_key, pg_catalog.jsonb_build_object(
                      'shown', pg_catalog.to_jsonb(l.shown),
                      'hidden', pg_catalog.to_jsonb(l.hidden),
                      'changed_at', pg_catalog.to_char(l.changed_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
                    ))
               FROM public.user_table_layout l
              WHERE l.user_id = ids.id AND l.deleted_at IS NULL
           ), '{}'::jsonb)
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.user_account u ON u.id = ids.id
$$;
