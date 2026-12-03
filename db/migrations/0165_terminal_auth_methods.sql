-- Up Migration

-- Formas de entrar por terminal (pedido de 03/12): cada caixa aceita PIN, câmera (facial) e, quando
-- houver leitor, digital. Valem as formas aceitas no caixa E no cadastro da pessoa; sem nenhuma em
-- comum, o gerente libera. Todos os terminais, atuais e novos, começam só com o PIN (escolha do João).
ALTER TABLE terminal ADD COLUMN auth_methods text[] NOT NULL DEFAULT '{pin}'
  CONSTRAINT terminal_auth_methods_check CHECK (
    auth_methods <@ ARRAY['pin', 'face', 'fingerprint'] AND pg_catalog.cardinality(auth_methods) BETWEEN 1 AND 3
  );

CREATE FUNCTION app.set_terminal_auth_methods(p_terminal_id uuid, p_methods text[]) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.terminal := app.lock_terminal(p_terminal_id, 'terminals.approve');
  -- Sempre na mesma ordem e sem repetir.
  chosen text[] := ARRAY(SELECT m FROM pg_catalog.unnest(ARRAY['pin', 'face']) AS m WHERE m = ANY (p_methods));
BEGIN
  IF target.status NOT IN ('active', 'blocked') THEN
    RAISE EXCEPTION 'Esta mudança de situação não é permitida para o terminal.'
      USING ERRCODE = 'FA303', DETAIL = pg_catalog.format('Formas de entrar com situação %s.', target.status);
  END IF;
  -- A digital ainda não tem leitor: só ela marcada, ninguém entraria.
  IF p_methods IS NULL OR pg_catalog.cardinality(chosen) = 0 OR NOT p_methods <@ ARRAY['pin', 'face'] THEN
    RAISE EXCEPTION 'Escolha pelo menos uma forma de entrar: PIN ou facial.'
      USING ERRCODE = 'FA513', DETAIL = pg_catalog.format('Formas %s.', p_methods);
  END IF;
  UPDATE public.terminal t SET auth_methods = chosen WHERE t.id = target.id;
END;
$$;

-- A mudança desce ao PDV com os dados fiscais da filial.
CREATE OR REPLACE FUNCTION app.track_terminal_offline_minutes() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.offline_zero_stock_minutes IS DISTINCT FROM OLD.offline_zero_stock_minutes
     OR NEW.profile IS DISTINCT FROM OLD.profile
     OR NEW.fixed_seller_id IS DISTINCT FROM OLD.fixed_seller_id
     OR NEW.auth_methods IS DISTINCT FROM OLD.auth_methods THEN
    PERFORM app.mark_sync_change('fiscal', NEW.branch_id, c.economic_group_id, NEW.branch_id)
       FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = NEW.branch_id;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_fiscal_data(p_branch_id uuid, p_terminal_id uuid)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
           'branch', pg_catalog.jsonb_build_object(
             'id', b.id, 'name', b.name, 'cnpj', b.cnpj, 'state_registration', b.state_registration,
             'state', b.state, 'pmc_region', b.pmc_region, 'postal_code', b.postal_code, 'street', b.street,
             'street_number', b.street_number, 'complement', b.complement, 'district', b.district,
             'city', b.city, 'city_code', b.city_code, 'phone', b.phone
           ),
           'company', pg_catalog.jsonb_build_object(
             'id', c.id, 'legal_name', c.legal_name, 'trade_name', c.trade_name, 'tax_regime', c.tax_regime,
             -- Grupo IBS/CBS da reforma tributária na nota (por empresa).
             'ibs_cbs', c.ibs_cbs_enabled
           ),
           'nfce', pg_catalog.jsonb_build_object(
             'enabled', b.nfce_enabled,
             'environment', b.nfce_environment,
             'contingency_hours', b.nfce_contingency_hours,
             'credential_version', CASE WHEN b.nfce_enabled THEN app.nfce_credential_version(b.id) END,
             -- Responsável técnico da nota (infRespTec); o CSRT desce no envelope do certificado.
             'technical_responsible', app.technical_responsible_public()
           ),
           'offline_zero_stock_minutes', COALESCE(
             (SELECT t.offline_zero_stock_minutes FROM public.terminal t WHERE t.id = p_terminal_id),
             b.offline_zero_stock_minutes
           ),
           'terminal_profile', (SELECT t.profile FROM public.terminal t WHERE t.id = p_terminal_id),
           'fixed_seller_id', (SELECT t.fixed_seller_id FROM public.terminal t WHERE t.id = p_terminal_id),
           -- Formas de entrar aceitas neste caixa.
           'auth_methods', (SELECT pg_catalog.to_jsonb(t.auth_methods) FROM public.terminal t WHERE t.id = p_terminal_id),
           'quote_validity_days', b.quote_validity_days,
           'delivery_fee_product_id', app.delivery_fee_product(c.economic_group_id),
           'return_days', b.return_days,
           'last_return_number', (
             SELECT pg_catalog.max(r.number) FROM public.sale_return r WHERE r.terminal_id = p_terminal_id AND r.deleted_at IS NULL
           ),
           'seller_pin_required', b.seller_pin_required,
           'last_quote_number', (
             SELECT pg_catalog.max(q.number) FROM public.quote q WHERE q.terminal_id = p_terminal_id AND q.deleted_at IS NULL
           ),
           'last_sale_number', (
             SELECT pg_catalog.max(s.number) FROM public.sale s WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ),
           -- Pedidos de reenvio da nota que esperam este caixa.
           'nfce_requests', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', r.id, 'sale_id', r.sale_id, 'requested_at', r.requested_at) ORDER BY r.requested_at)
               FROM public.nfce_resend_request r
              WHERE r.terminal_id = p_terminal_id AND r.status = 'pending' AND r.deleted_at IS NULL
           ), '[]'::jsonb),
           'series', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', s.id, 'model', s.model, 'series', s.series, 'initial_number', s.initial_number,
                      'last_used_number', s.last_used_number) ORDER BY s.model)
               FROM public.terminal_fiscal_series s
              WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ), '[]'::jsonb)
         )
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL
$$;

-- Entrada ou vendedor por uma forma que o caixa não aceita: vale (já aconteceu) e fica marcada.
ALTER TABLE pdv_auth_event DROP CONSTRAINT pdv_auth_event_alert_check;
ALTER TABLE pdv_auth_event ADD CONSTRAINT pdv_auth_event_alert_check
  CHECK (alert IN ('outside_mode', 'outside_terminal', 'release_permission'));

CREATE OR REPLACE FUNCTION app.sync_apply_auth_event(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  event_id uuid;
  person public.user_account;
  authorizer uuid;
  method text := p_payload ->> 'method';
  found_alert text;
BEGIN
  IF (p_payload ->> 'id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR (p_payload ->> 'user_id') !~ uuid_any
     OR (p_payload ->> 'event') IS NULL OR (p_payload ->> 'event') NOT IN ('success', 'failure', 'locked')
     OR (p_payload ->> 'purpose') IS NULL OR (p_payload ->> 'purpose') NOT IN ('login', 'approval', 'seller')
     OR method IS NULL OR method NOT IN ('pin', 'face', 'fingerprint', 'manager_release')
     OR (p_payload ->> 'authorized_by') !~ uuid_any
     OR (method = 'manager_release') <> (p_payload ->> 'authorized_by' IS NOT NULL)
     OR (method = 'manager_release' AND (p_payload ->> 'event') <> 'success')
     OR p_payload ->> 'authorized_by' = p_payload ->> 'user_id'
     OR (p_payload ->> 'occurred_at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$' THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Autenticação fora do formato.';
  END IF;
  event_id := (p_payload ->> 'id')::uuid;
  authorizer := (p_payload ->> 'authorized_by')::uuid;
  IF EXISTS (SELECT 1 FROM public.pdv_auth_event e WHERE e.id = event_id) THEN
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('pdv_auth_event %s.', event_id);
  END IF;
  SELECT u.* INTO person FROM public.user_account u
   WHERE u.id = (p_payload ->> 'user_id')::uuid AND u.economic_group_id = p_group_id;
  IF NOT FOUND OR (authorizer IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.user_account u WHERE u.id = authorizer AND u.economic_group_id = p_group_id
  )) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Pessoa da autenticação fora do grupo.';
  END IF;
  found_alert := CASE
    WHEN authorizer IS NOT NULL AND NOT app.user_has_permission(authorizer, 'users.release_login', p_terminal.branch_id)
      THEN 'release_permission'
    WHEN (p_payload ->> 'event') = 'success' AND NOT app.auth_mode_allows(person.pdv_auth_mode, method)
      THEN 'outside_mode'
    -- O PIN de quem libera vale em qualquer caixa (câmera quebrada não trava a loja): só entrada e vendedor contam.
    WHEN (p_payload ->> 'event') = 'success' AND (p_payload ->> 'purpose') IN ('login', 'seller')
         AND method <> 'manager_release' AND NOT (method = ANY (p_terminal.auth_methods))
      THEN 'outside_terminal'
  END;
  BEGIN
    INSERT INTO public.pdv_auth_event (
      id, economic_group_id, branch_id, terminal_id, user_id, event, purpose, method, authorized_by, occurred_at, alert
    ) VALUES (
      event_id, p_group_id, p_terminal.branch_id, p_terminal.id, person.id, p_payload ->> 'event',
      p_payload ->> 'purpose', method, authorizer, (p_payload ->> 'occurred_at')::timestamptz, found_alert
    );
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Data da autenticação impossível.';
  END;
END;
$$;

CREATE OR REPLACE VIEW v_terminal_monitor WITH (security_invoker = true) AS
  SELECT
    t.id,
    t.branch_id,
    b.name AS branch_name,
    t.name,
    t.profile,
    t.status,
    t.created_at,
    r.platform,
    r.device_name,
    r.key_storage,
    COALESCE(s.app_version, r.app_version) AS app_version,
    s.last_seen_at,
    CASE
      WHEN s.last_seen_at >= now() - interval '3 minutes' THEN 'online'
      ELSE 'offline'
    END AS connectivity,
    s.last_sync_at,
    s.outbox_pending,
    t.number,
    s.initial_load_at,
    s.last_pull_at,
    s.last_push_at,
    app.terminal_sync_lag(t.id) AS pending_changes,
    -- Só conta para quem pode ver os conflitos (a política da tabela decide).
    (SELECT pg_catalog.count(*)::integer FROM sync_conflict sc
      WHERE sc.terminal_id = t.id AND sc.status = 'open' AND sc.deleted_at IS NULL) AS open_conflicts,
    t.offline_zero_stock_minutes AS offline_minutes,
    b.offline_zero_stock_minutes AS branch_offline_minutes,
    t.update_ring,
    u.status AS last_update_status,
    u.version AS last_update_version,
    u.created_at AS last_update_at,
    u.detail AS last_update_detail,
    t.fixed_seller_id,
    (SELECT fs.code::text || ' · ' || fs.name FROM user_account fs WHERE fs.id = t.fixed_seller_id) AS fixed_seller_name,
    t.auth_methods
  FROM terminal t
  JOIN branch b ON b.id = t.branch_id
  LEFT JOIN terminal_status s ON s.terminal_id = t.id AND s.deleted_at IS NULL
  LEFT JOIN terminal_pairing_request r ON r.terminal_id = t.id AND r.deleted_at IS NULL
  LEFT JOIN LATERAL (
    SELECT e.status, app.release_version(e.release_id) AS version, e.created_at, e.detail
      FROM terminal_update_event e
     WHERE e.terminal_id = t.id AND e.deleted_at IS NULL
     ORDER BY e.created_at DESC, e.id DESC
     LIMIT 1
  ) u ON true
  WHERE t.deleted_at IS NULL;

REVOKE ALL ON FUNCTION app.set_terminal_auth_methods(uuid, text[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_terminal_auth_methods(uuid, text[]) TO farmaerp_app;
