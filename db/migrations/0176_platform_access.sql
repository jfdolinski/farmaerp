-- Up Migration

-- O administrador da plataforma entra num cliente só para ver. A entrada fica presa à sessão dele, vale
-- 2 horas e cada uma fica registrada para o cliente conferir. Durante ela, a API usa o acesso do
-- administrador do cliente em transações só de leitura: nada pode ser alterado.
CREATE TABLE platform_access (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  session_id uuid NOT NULL REFERENCES user_session (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  user_name text NOT NULL,
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX platform_access_open_idx ON platform_access (session_id) WHERE ended_at IS NULL AND deleted_at IS NULL;
CREATE INDEX platform_access_group_idx ON platform_access (economic_group_id, started_at DESC);
CREATE INDEX platform_access_user_id_idx ON platform_access (user_id);
CREATE INDEX platform_access_session_id_idx ON platform_access (session_id);
CALL app.apply_table_standard('public.platform_access');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON platform_access
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'session_id', 'user_id', 'user_name', 'started_at');
CREATE POLICY platform_access_select ON platform_access FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_platform_access WITH (security_invoker = true) AS SELECT * FROM platform_access WHERE deleted_at IS NULL;

-- Administrador ativo mais antigo do cliente: é com o acesso dele que a plataforma vê as telas.
CREATE FUNCTION app.tenant_admin(p_group_id uuid) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT u.id FROM public.user_account u
    JOIN public.user_role ur ON ur.user_id = u.id AND ur.deleted_at IS NULL
    JOIN public.role r ON r.id = ur.role_id AND r.system_key = 'administrator' AND r.deleted_at IS NULL
   WHERE u.economic_group_id = p_group_id AND u.deleted_at IS NULL AND u.is_active
   ORDER BY u.created_at, u.id LIMIT 1
$$;

CREATE FUNCTION app.enter_tenant(p_token_hash text, p_group_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  session public.user_session;
  account public.user_account;
BEGIN
  PERFORM app.require_platform_admin();
  SELECT s.* INTO session FROM public.user_session s
   WHERE s.token_hash = p_token_hash AND s.user_id = app.current_user_id()
     AND s.revoked_at IS NULL AND s.deleted_at IS NULL FOR UPDATE;
  SELECT u.* INTO account FROM public.user_account u WHERE u.id = session.user_id;
  IF session.id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.economic_group g WHERE g.id = p_group_id AND g.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('economic_group %s.', p_group_id);
  END IF;
  IF account.economic_group_id = p_group_id THEN
    RAISE EXCEPTION 'Esta é a sua própria empresa.' USING ERRCODE = 'FA525';
  END IF;
  IF app.tenant_admin(p_group_id) IS NULL THEN
    RAISE EXCEPTION 'Este cliente não tem administrador ativo.' USING ERRCODE = 'FA524';
  END IF;
  UPDATE public.platform_access a SET ended_at = pg_catalog.now()
   WHERE a.session_id = session.id AND a.ended_at IS NULL AND a.deleted_at IS NULL;
  INSERT INTO public.platform_access (economic_group_id, session_id, user_id, user_name)
  VALUES (p_group_id, session.id, account.id, account.name);
END;
$$;

CREATE FUNCTION app.leave_tenant(p_token_hash text) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  UPDATE public.platform_access a SET ended_at = pg_catalog.now()
    FROM public.user_session s
   WHERE s.id = a.session_id AND s.token_hash = p_token_hash AND s.user_id = app.current_user_id()
     AND a.ended_at IS NULL AND a.deleted_at IS NULL
$$;

-- Entradas da plataforma, para o próprio cliente conferir.
CREATE FUNCTION app.list_platform_access()
RETURNS TABLE (id uuid, user_name text, started_at timestamptz, ended_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.has_permission('users.view') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Entradas da plataforma sem users.view.';
  END IF;
  RETURN QUERY
  SELECT a.id, a.user_name, a.started_at,
         -- Terminou ao sair, ao encerrar ou vencer a sessão, ou passadas as 2 horas: o que veio antes.
         (SELECT e.at FROM (SELECT LEAST(a.ended_at, s.revoked_at, a.started_at + interval '2 hours',
                                         s.last_seen_at + interval '8 hours', s.created_at + interval '12 hours') AS at) e
           WHERE e.at <= pg_catalog.now())
    FROM public.platform_access a JOIN public.user_session s ON s.id = a.session_id
   WHERE a.economic_group_id = app.current_user_group() AND a.deleted_at IS NULL
   ORDER BY a.started_at DESC, a.id DESC
   LIMIT 200;
END;
$$;

-- Igual à anterior, mais o cliente que a sessão está vendo. Só vale enquanto quem entrou ainda administra
-- a plataforma, dentro das 2 horas. O nome e o e-mail continuam os de quem entrou.
CREATE OR REPLACE FUNCTION app.validate_session(p_token_hash text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_session uuid;
  session_last_seen timestamptz;
  result jsonb;
  viewing jsonb;
BEGIN
  SELECT s.id, s.last_seen_at,
         pg_catalog.jsonb_build_object(
           'userId', u.id,
           'name', u.name,
           'email', u.email,
           'code', u.code,
           'permissions', app.user_permission_codes(u.id),
           'mustChangePassword', COALESCE(c.must_change_password, false),
           'platformAdmin', EXISTS (
             SELECT 1 FROM public.platform_admin p WHERE p.user_id = u.id AND p.deleted_at IS NULL)
         )
    INTO current_session, session_last_seen, result
    FROM public.user_session s
    JOIN public.user_account u ON u.id = s.user_id
    LEFT JOIN public.user_credential c ON c.user_id = u.id AND c.deleted_at IS NULL
   WHERE s.token_hash = p_token_hash
     AND s.revoked_at IS NULL
     AND s.deleted_at IS NULL
     AND s.last_seen_at > pg_catalog.now() - interval '8 hours'
     AND s.created_at > pg_catalog.now() - interval '12 hours'
     AND u.deleted_at IS NULL
     AND u.is_active;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  -- Atualiza no máximo uma vez por minuto, para não gravar a cada requisição.
  IF session_last_seen < pg_catalog.now() - interval '1 minute' THEN
    UPDATE public.user_session s SET last_seen_at = pg_catalog.now() WHERE s.id = current_session;
  END IF;

  IF (result ->> 'platformAdmin')::boolean THEN
    SELECT pg_catalog.jsonb_build_object(
             'userId', t.admin_id,
             'permissions', app.user_permission_codes(t.admin_id),
             'platformAdmin', false,
             'viewing', pg_catalog.jsonb_build_object(
               'actorId', result -> 'userId', 'groupName', g.name, 'endsAt', a.started_at + interval '2 hours'))
      INTO viewing
      FROM public.platform_access a
      JOIN public.economic_group g ON g.id = a.economic_group_id AND g.deleted_at IS NULL
     CROSS JOIN LATERAL (SELECT app.tenant_admin(g.id) AS admin_id) t
     WHERE a.session_id = current_session AND a.ended_at IS NULL AND a.deleted_at IS NULL
       AND a.started_at > pg_catalog.now() - interval '2 hours' AND t.admin_id IS NOT NULL
     ORDER BY a.started_at DESC LIMIT 1;
  END IF;

  RETURN result || COALESCE(viewing, '{}'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION app.tenant_admin(uuid), app.enter_tenant(text, uuid), app.leave_tenant(text), app.list_platform_access() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.enter_tenant(text, uuid), app.leave_tenant(text), app.list_platform_access() TO farmaerp_app;
