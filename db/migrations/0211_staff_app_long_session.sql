-- Up Migration

-- Sessão do celular (Suri Equipe): o app pedia o login todo dia, porque a sessão seguia a regra da
-- retaguarda (8 horas sem uso, 12 no total). A sessão criada pelo app (login no app ou código de
-- vínculo de "Minha conta") passa a valer 30 dias sem uso, renovando a cada uso. Continua caindo
-- na hora com o usuário desativado, a troca de senha ou o encerramento da sessão; as liberações
-- continuam pedindo a digital, o rosto ou a senha.

ALTER TABLE user_session ADD COLUMN long_lived boolean NOT NULL DEFAULT false;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON user_session
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('user_id', 'token_hash', 'long_lived');

CREATE OR REPLACE FUNCTION app.validate_session(p_token_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
     -- Celular (Suri Equipe): 30 dias sem uso, renovando a cada uso. Retaguarda: 8 horas sem uso e 12 no total.
     AND CASE WHEN s.long_lived THEN s.last_seen_at > pg_catalog.now() - interval '30 days'
              ELSE s.last_seen_at > pg_catalog.now() - interval '8 hours'
                   AND s.created_at > pg_catalog.now() - interval '12 hours' END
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
$function$;

-- Login com e-mail e senha: p_long_lived diz que veio do app do celular.
DROP FUNCTION app.auth_login_succeeded(uuid, text, text);
CREATE FUNCTION app.auth_login_succeeded(p_user_id uuid, p_token_hash text, p_ip text, p_long_lived boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  must_change boolean;
BEGIN
  UPDATE public.user_credential c
     SET failed_attempts = 0, locked_until = NULL
   WHERE c.user_id = p_user_id AND c.deleted_at IS NULL
  RETURNING c.must_change_password INTO must_change;

  INSERT INTO public.user_session (user_id, token_hash, long_lived) VALUES (p_user_id, p_token_hash, COALESCE(p_long_lived, false));
  PERFORM app.record_auth_event(p_user_id, 'login_success', p_ip);

  -- Retenção do IP: roda aqui para não depender de um agendador.
  UPDATE public.auth_event e
     SET ip_address = NULL
   WHERE e.ip_address IS NOT NULL
     AND e.created_at < pg_catalog.now() - interval '90 days';

  RETURN pg_catalog.jsonb_build_object('mustChangePassword', must_change);
END;
$function$;

-- Vínculo pelo código de "Minha conta": a sessão é sempre a do celular.
CREATE OR REPLACE FUNCTION app.redeem_staff_app_link(p_code_hash text, p_token_hash text, p_ip text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_link public.staff_app_link;
  v_must_change boolean;
BEGIN
  SELECT l.* INTO v_link
    FROM public.staff_app_link l
    JOIN public.user_account u ON u.id = l.user_id AND u.deleted_at IS NULL AND u.is_active
    JOIN public.user_credential c ON c.user_id = u.id AND c.deleted_at IS NULL
   WHERE l.code_hash = p_code_hash AND l.used_at IS NULL AND l.cancelled_at IS NULL AND l.deleted_at IS NULL
     AND l.expires_at > pg_catalog.now()
     AND COALESCE(c.locked_until <= pg_catalog.now(), true)
   FOR UPDATE OF l;
  IF NOT FOUND OR p_token_hash IS NULL OR p_token_hash = '' THEN
    RAISE EXCEPTION 'Este código de vínculo não vale mais.' USING ERRCODE = 'FA561', DETAIL = 'Código de vínculo não encontrado, vencido ou já usado.';
  END IF;
  UPDATE public.staff_app_link l SET used_at = pg_catalog.now() WHERE l.id = v_link.id;
  SELECT c.must_change_password INTO v_must_change
    FROM public.user_credential c WHERE c.user_id = v_link.user_id AND c.deleted_at IS NULL;
  INSERT INTO public.user_session (user_id, token_hash, long_lived) VALUES (v_link.user_id, p_token_hash, true);
  PERFORM app.record_auth_event(v_link.user_id, 'app_link_login', p_ip);
  RETURN pg_catalog.jsonb_build_object('mustChangePassword', COALESCE(v_must_change, false));
END;
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.auth_login_succeeded(uuid, text, text, boolean) TO farmaerp_app;
