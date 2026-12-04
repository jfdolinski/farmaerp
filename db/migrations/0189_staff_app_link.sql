-- Up Migration

-- Vínculo do Suri Equipe (app do funcionário) por código: em "Minha conta", na retaguarda, a pessoa
-- gera um código de uso único, mostrado como QR Code. O celular lê o código e o app entra na conta
-- dela sem digitar e-mail e senha.
--   O código vale 5 minutos e uma vez só; a central guarda apenas o resumo (SHA-256) dele. Gerar um
--   código novo cancela o anterior. Usar o código abre uma sessão comum, igual à do login: sair do
--   app ou trocar a senha continuam valendo como antes.

ALTER TABLE auth_event DROP CONSTRAINT auth_event_event_type_check;
ALTER TABLE auth_event ADD CONSTRAINT auth_event_event_type_check CHECK (event_type IN (
  'login_success', 'login_failure', 'login_locked', 'logout', 'password_changed', 'password_reset', 'pin_set',
  'pdv_auth_mode_set', 'face_enrolled', 'face_revoked', 'app_link_created', 'app_link_login'
));

CREATE TABLE staff_app_link (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  -- Resumo do código; o código em si nunca é guardado.
  code_hash text NOT NULL CONSTRAINT staff_app_link_code_hash_check CHECK (code_hash ~ '^[0-9a-f]{64}$'),
  expires_at timestamptz NOT NULL,
  used_at timestamptz,
  cancelled_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX staff_app_link_code_hash_key ON staff_app_link (code_hash);
CREATE INDEX staff_app_link_user_id_idx ON staff_app_link (user_id) WHERE used_at IS NULL AND cancelled_at IS NULL AND deleted_at IS NULL;
CREATE INDEX staff_app_link_economic_group_id_idx ON staff_app_link (economic_group_id);
CALL app.apply_table_standard('public.staff_app_link');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON staff_app_link
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id', 'code_hash', 'expires_at');
-- Cada pessoa enxerga só os próprios vínculos; o resumo do código não sai pela view.
CREATE POLICY staff_app_link_select ON staff_app_link FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND user_id = (SELECT app.current_user_id()));
CREATE VIEW v_staff_app_link WITH (security_invoker = true) AS
  SELECT id, economic_group_id, user_id, expires_at, used_at, cancelled_at, created_at, updated_at, version
    FROM staff_app_link WHERE deleted_at IS NULL;
GRANT SELECT (id, economic_group_id, user_id, expires_at, used_at, cancelled_at, created_at, updated_at, deleted_at, version) ON staff_app_link TO farmaerp_app;
GRANT SELECT ON v_staff_app_link TO farmaerp_app;

-- Gera o vínculo de quem está na sessão. A API cria o código e manda só o resumo.
CREATE FUNCTION app.create_staff_app_link(p_code_hash text, p_ip text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user uuid := app.current_user_id();
  v_expires timestamptz := pg_catalog.now() + interval '5 minutes';
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'staff_app_link sem usuário na sessão.';
  END IF;
  IF p_code_hash IS NULL OR p_code_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Vínculo do app.';
  END IF;
  -- Um código por vez: o anterior deixa de valer.
  UPDATE public.staff_app_link l SET cancelled_at = pg_catalog.now()
   WHERE l.user_id = v_user AND l.used_at IS NULL AND l.cancelled_at IS NULL AND l.deleted_at IS NULL;
  INSERT INTO public.staff_app_link (economic_group_id, user_id, code_hash, expires_at)
  VALUES (app.current_user_group(), v_user, p_code_hash, v_expires);
  PERFORM app.record_auth_event(v_user, 'app_link_created', p_ip);
  RETURN pg_catalog.jsonb_build_object('expiresAt', v_expires);
END;
$$;

-- Troca o código por uma sessão. Sem usuário logado, porque é a entrada do app. Código errado,
-- vencido, já usado, cancelado ou de pessoa inativa ou bloqueada: o mesmo erro.
CREATE FUNCTION app.redeem_staff_app_link(p_code_hash text, p_token_hash text, p_ip text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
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
  INSERT INTO public.user_session (user_id, token_hash) VALUES (v_link.user_id, p_token_hash);
  PERFORM app.record_auth_event(v_link.user_id, 'app_link_login', p_ip);
  RETURN pg_catalog.jsonb_build_object('mustChangePassword', COALESCE(v_must_change, false));
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.create_staff_app_link(text, text), app.redeem_staff_app_link(text, text, text) TO farmaerp_app;
