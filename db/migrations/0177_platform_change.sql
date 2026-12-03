-- Up Migration

-- A plataforma pode entrar num cliente também para alterar, com um motivo. Cada pessoa da plataforma tem,
-- em cada cliente onde entra assim, um usuário próprio dela (com o nome dela e sem senha): é com ele que
-- tudo fica gravado, então o histórico do cliente mostra quem alterou de verdade.
ALTER TABLE user_account ADD COLUMN platform_user_id uuid REFERENCES user_account (id);
CREATE UNIQUE INDEX user_account_platform_user_key ON user_account (economic_group_id, platform_user_id) WHERE platform_user_id IS NOT NULL;
CREATE INDEX user_account_platform_user_id_idx ON user_account (platform_user_id) WHERE platform_user_id IS NOT NULL;
CREATE OR REPLACE VIEW v_user_account WITH (security_invoker = true) AS SELECT * FROM user_account WHERE deleted_at IS NULL;

ALTER TABLE platform_access
  ADD COLUMN can_change boolean NOT NULL DEFAULT false,
  ADD COLUMN reason text,
  ADD COLUMN acting_user_id uuid REFERENCES user_account (id);
CREATE INDEX platform_access_acting_user_id_idx ON platform_access (acting_user_id);
DROP TRIGGER block_immutable_columns ON platform_access;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON platform_access
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'session_id', 'user_id', 'user_name', 'started_at', 'can_change', 'reason', 'acting_user_id');
CREATE OR REPLACE VIEW v_platform_access WITH (security_invoker = true) AS SELECT * FROM platform_access WHERE deleted_at IS NULL;

-- Quem está logado é um usuário da plataforma dentro de um cliente?
CREATE FUNCTION app.is_platform_support(p_user_id uuid DEFAULT app.current_user_id()) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = p_user_id AND u.platform_user_id IS NOT NULL)
$$;

-- O usuário da plataforma não conta como administrador do cliente.
CREATE OR REPLACE FUNCTION app.tenant_admin(p_group_id uuid) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT u.id FROM public.user_account u
    JOIN public.user_role ur ON ur.user_id = u.id AND ur.deleted_at IS NULL
    JOIN public.role r ON r.id = ur.role_id AND r.system_key = 'administrator' AND r.deleted_at IS NULL
   WHERE u.economic_group_id = p_group_id AND u.deleted_at IS NULL AND u.is_active AND u.platform_user_id IS NULL
   ORDER BY u.created_at, u.id LIMIT 1
$$;

CREATE OR REPLACE FUNCTION app.assert_other_admin(p_group_id uuid, p_user_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('group_admin:' || p_group_id::text, 0));

  IF NOT EXISTS (
    SELECT 1
      FROM public.user_role ur
      JOIN public.role r ON r.id = ur.role_id AND r.deleted_at IS NULL
      JOIN public.user_account u ON u.id = ur.user_id
     WHERE r.economic_group_id = p_group_id
       AND r.system_key = 'administrator'
       AND ur.deleted_at IS NULL
       AND ur.user_id <> p_user_id
       AND u.is_active
       AND u.platform_user_id IS NULL
       AND u.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'O grupo precisa ter ao menos um administrador ativo.'
      USING ERRCODE = 'FA405', DETAIL = pg_catalog.format('user_account %s.', p_user_id);
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION app.list_tenants()
RETURNS TABLE (
  group_id uuid, name text, created_at timestamptz, companies jsonb, branch_count integer, user_count integer,
  admin_email text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  RETURN QUERY
  SELECT g.id, g.name, g.created_at,
         COALESCE((
           SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                    'legal_name', c.legal_name, 'trade_name', c.trade_name, 'cnpj_root', c.cnpj_root) ORDER BY c.created_at)
             FROM public.company c WHERE c.economic_group_id = g.id AND c.deleted_at IS NULL
         ), '[]'::jsonb),
         (SELECT pg_catalog.count(*)::integer FROM public.branch b JOIN public.company c ON c.id = b.company_id
           WHERE c.economic_group_id = g.id AND b.deleted_at IS NULL),
         (SELECT pg_catalog.count(*)::integer FROM public.user_account u WHERE u.economic_group_id = g.id AND u.deleted_at IS NULL AND u.platform_user_id IS NULL),
         (SELECT u.email FROM public.user_account u WHERE u.id = app.tenant_admin(g.id))
    FROM public.economic_group g
   WHERE g.deleted_at IS NULL
   ORDER BY g.created_at DESC, g.id DESC;
END;
$$;

-- O usuário da plataforma não desce para os PDVs.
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
           ), '{}'::jsonb)
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.user_account u ON u.id = ids.id
$$;

-- Usuário da pessoa no cliente: criado na primeira entrada, sem e-mail e sem senha.
CREATE FUNCTION app.platform_support_user(p_account public.user_account, p_group_id uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  support uuid;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('platform_support:' || p_group_id::text, 0));
  SELECT u.id INTO support FROM public.user_account u
   WHERE u.economic_group_id = p_group_id AND u.platform_user_id = p_account.id AND u.deleted_at IS NULL;
  IF support IS NULL THEN
    INSERT INTO public.user_account (economic_group_id, name, platform_user_id)
    VALUES (p_group_id, p_account.name || ' (Suri)', p_account.id) RETURNING id INTO support;
    INSERT INTO public.user_role (user_id, role_id)
    SELECT support, r.id FROM public.role r
     WHERE r.economic_group_id = p_group_id AND r.system_key = 'administrator' AND r.deleted_at IS NULL;
  END IF;
  RETURN support;
END;
$$;

-- O usuário da plataforma não ganha senha, PIN nem rosto, e ninguém do cliente muda os dados dele. E quem
-- está como ele não mexe na entrada de um administrador do cliente (senha, PIN, e-mail ou desativar).
CREATE FUNCTION app.guard_platform_support() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target uuid;
  -- Ao cadastrar o usuário, quem insere é a própria entrada da plataforma.
  platform boolean := app.current_user_id() IS NULL OR app.is_platform_admin();
BEGIN
  IF TG_TABLE_NAME = 'user_account' THEN
    target := NEW.id;
    IF TG_OP = 'INSERT' THEN
      IF NEW.platform_user_id IS NOT NULL AND NOT platform THEN
        RAISE EXCEPTION 'Este usuário é da plataforma e não pode ser alterado aqui.' USING ERRCODE = 'FA527';
      END IF;
      RETURN NEW;
    END IF;
    IF NEW.platform_user_id IS DISTINCT FROM OLD.platform_user_id THEN
      RAISE EXCEPTION 'Este usuário é da plataforma e não pode ser alterado aqui.' USING ERRCODE = 'FA527';
    END IF;
  ELSE
    target := NEW.user_id;
  END IF;
  IF app.is_platform_support(target) AND (NOT platform OR TG_TABLE_NAME IN ('user_credential', 'user_pin', 'face_template')) THEN
    RAISE EXCEPTION 'Este usuário é da plataforma e não pode ser alterado aqui.' USING ERRCODE = 'FA527';
  END IF;
  IF app.is_platform_support() AND TG_TABLE_NAME IN ('user_account', 'user_credential', 'user_pin') AND EXISTS (
    SELECT 1 FROM public.user_role ur JOIN public.role r ON r.id = ur.role_id AND r.system_key = 'administrator' AND r.deleted_at IS NULL
     WHERE ur.user_id = target AND ur.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'A entrada do administrador do cliente não pode ser alterada pela plataforma.' USING ERRCODE = 'FA528';
  END IF;
  IF TG_TABLE_NAME = 'user_role' THEN
    IF app.is_platform_support() AND TG_OP = 'UPDATE' AND NEW.deleted_at IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.role r WHERE r.id = NEW.role_id AND r.system_key = 'administrator') THEN
      RAISE EXCEPTION 'A entrada do administrador do cliente não pode ser alterada pela plataforma.' USING ERRCODE = 'FA528';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_platform_support BEFORE INSERT OR UPDATE ON user_account FOR EACH ROW EXECUTE FUNCTION app.guard_platform_support();
CREATE TRIGGER guard_platform_support BEFORE INSERT OR UPDATE ON user_credential FOR EACH ROW EXECUTE FUNCTION app.guard_platform_support();
CREATE TRIGGER guard_platform_support BEFORE INSERT OR UPDATE ON user_pin FOR EACH ROW EXECUTE FUNCTION app.guard_platform_support();
CREATE TRIGGER guard_platform_support BEFORE INSERT OR UPDATE ON face_template FOR EACH ROW EXECUTE FUNCTION app.guard_platform_support();
CREATE TRIGGER guard_platform_support BEFORE INSERT OR UPDATE ON user_role FOR EACH ROW EXECUTE FUNCTION app.guard_platform_support();
CREATE TRIGGER guard_platform_support BEFORE INSERT OR UPDATE ON user_branch FOR EACH ROW EXECUTE FUNCTION app.guard_platform_support();

-- Notas fiscais: a plataforma não emite, reenvia, cancela, corrige nem inutiliza em nome do cliente.
CREATE FUNCTION app.block_platform_fiscal() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF app.is_platform_support() THEN
    RAISE EXCEPTION 'A plataforma não emite nem cancela notas fiscais do cliente.' USING ERRCODE = 'FA529';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER block_platform_fiscal BEFORE INSERT OR UPDATE ON central_nfe FOR EACH ROW EXECUTE FUNCTION app.block_platform_fiscal();
CREATE TRIGGER block_platform_fiscal BEFORE INSERT OR UPDATE ON fiscal_document FOR EACH ROW EXECUTE FUNCTION app.block_platform_fiscal();
CREATE TRIGGER block_platform_fiscal BEFORE INSERT OR UPDATE ON fiscal_event FOR EACH ROW EXECUTE FUNCTION app.block_platform_fiscal();
CREATE TRIGGER block_platform_fiscal BEFORE INSERT OR UPDATE ON fiscal_number_void FOR EACH ROW EXECUTE FUNCTION app.block_platform_fiscal();
CREATE TRIGGER block_platform_fiscal BEFORE INSERT OR UPDATE ON nfe_correction FOR EACH ROW EXECUTE FUNCTION app.block_platform_fiscal();
CREATE TRIGGER block_platform_fiscal BEFORE INSERT OR UPDATE ON nfce_resend_request FOR EACH ROW EXECUTE FUNCTION app.block_platform_fiscal();

DROP FUNCTION app.enter_tenant(text, uuid);
CREATE FUNCTION app.enter_tenant(p_token_hash text, p_group_id uuid, p_can_change boolean, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  session public.user_session;
  account public.user_account;
  reason text := NULLIF(pg_catalog.btrim(COALESCE(p_reason, '')), '');
  acting uuid;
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
  IF p_can_change THEN
    IF reason IS NULL OR pg_catalog.length(reason) < 5 OR pg_catalog.length(reason) > 200 THEN
      RAISE EXCEPTION 'Informe o motivo da entrada, com 5 a 200 letras.' USING ERRCODE = 'FA526';
    END IF;
    acting := app.platform_support_user(account, p_group_id);
  ELSE
    reason := NULL;
  END IF;
  UPDATE public.platform_access a SET ended_at = pg_catalog.now()
   WHERE a.session_id = session.id AND a.ended_at IS NULL AND a.deleted_at IS NULL;
  INSERT INTO public.platform_access (economic_group_id, session_id, user_id, user_name, can_change, reason, acting_user_id)
  VALUES (p_group_id, session.id, account.id, account.name, p_can_change, reason, acting);
END;
$$;

DROP FUNCTION app.list_platform_access();
CREATE FUNCTION app.list_platform_access()
RETURNS TABLE (id uuid, user_name text, started_at timestamptz, ended_at timestamptz, can_change boolean, reason text)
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
           WHERE e.at <= pg_catalog.now()),
         a.can_change, a.reason
    FROM public.platform_access a JOIN public.user_session s ON s.id = a.session_id
   WHERE a.economic_group_id = app.current_user_group() AND a.deleted_at IS NULL
   ORDER BY a.started_at DESC, a.id DESC
   LIMIT 200;
END;
$$;

-- Nova senha temporária do administrador do cliente, para o cliente que perdeu a dele.
CREATE FUNCTION app.reset_tenant_admin_password(p_group_id uuid, p_new_hash text, p_ip text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  admin_id uuid;
  admin_email text;
BEGIN
  PERFORM app.require_platform_admin();
  IF pg_catalog.btrim(COALESCE(p_new_hash, '')) = '' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Senha temporária vazia.';
  END IF;
  admin_id := app.tenant_admin(p_group_id);
  IF admin_id IS NULL THEN
    RAISE EXCEPTION 'Este cliente não tem administrador ativo.' USING ERRCODE = 'FA524';
  END IF;
  IF p_group_id = app.current_user_group() THEN
    RAISE EXCEPTION 'Esta é a sua própria empresa.' USING ERRCODE = 'FA525';
  END IF;
  SELECT u.email INTO admin_email FROM public.user_account u WHERE u.id = admin_id;
  IF admin_email IS NULL THEN
    RAISE EXCEPTION 'Informe o e-mail do usuário para liberar o acesso à retaguarda.' USING ERRCODE = 'FA408';
  END IF;
  INSERT INTO public.user_credential (user_id, password_hash, must_change_password)
  VALUES (admin_id, p_new_hash, true)
  ON CONFLICT (user_id) WHERE deleted_at IS NULL DO UPDATE
    SET password_hash = EXCLUDED.password_hash, must_change_password = true, failed_attempts = 0,
        locked_until = NULL, password_changed_at = pg_catalog.now();
  PERFORM app.revoke_sessions_of(admin_id);
  PERFORM app.record_auth_event(admin_id, 'password_reset', p_ip);
  RETURN admin_email;
END;
$$;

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
               'actorId', result -> 'userId', 'groupName', g.name, 'endsAt', a.started_at + interval '2 hours',
               'canChange', a.can_change))
      INTO viewing
      FROM public.platform_access a
      JOIN public.economic_group g ON g.id = a.economic_group_id AND g.deleted_at IS NULL
     CROSS JOIN LATERAL (
       SELECT CASE WHEN a.can_change
                   THEN (SELECT u.id FROM public.user_account u WHERE u.id = a.acting_user_id AND u.is_active AND u.deleted_at IS NULL)
                   ELSE app.tenant_admin(g.id) END AS admin_id) t
     WHERE a.session_id = current_session AND a.ended_at IS NULL AND a.deleted_at IS NULL
       AND a.started_at > pg_catalog.now() - interval '2 hours' AND t.admin_id IS NOT NULL
     ORDER BY a.started_at DESC LIMIT 1;
  END IF;

  RETURN result || COALESCE(viewing, '{}'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION app.is_platform_support(uuid), app.platform_support_user(public.user_account, uuid), app.guard_platform_support(),
  app.block_platform_fiscal(), app.enter_tenant(text, uuid, boolean, text), app.list_platform_access(),
  app.reset_tenant_admin_password(uuid, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.enter_tenant(text, uuid, boolean, text), app.list_platform_access(),
  app.reset_tenant_admin_password(uuid, text, text) TO farmaerp_app;
