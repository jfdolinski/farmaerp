-- Up Migration

-- Atalho do PDV para a retaguarda: o terminal pede à central um código de uso único para a pessoa
-- que está no caixa, e o navegador abre a retaguarda já na conta dela, sem digitar e-mail e senha.
--   O código vale 1 minuto e uma vez só; a central guarda apenas o resumo (SHA-256) dele. Pedir um
--   código novo cancela o anterior da mesma pessoa. Usar o código abre uma sessão comum, igual à do
--   login. A central confia no terminal quanto a quem está no caixa (o PIN é conferido no PDV); por
--   isso o código só sai para quem trabalha na filial daquele terminal e tem acesso à retaguarda.

ALTER TABLE auth_event DROP CONSTRAINT auth_event_event_type_check;
ALTER TABLE auth_event ADD CONSTRAINT auth_event_event_type_check CHECK (event_type IN (
  'login_success', 'login_failure', 'login_locked', 'logout', 'password_changed', 'password_reset', 'pin_set',
  'pdv_auth_mode_set', 'face_enrolled', 'face_revoked', 'app_link_created', 'app_link_login',
  'web_link_created', 'web_link_login'
));

CREATE TABLE web_access_link (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  -- Terminal que pediu o acesso: é o que a auditoria mostra como origem.
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  -- Resumo do código; o código em si nunca é guardado.
  code_hash text NOT NULL CONSTRAINT web_access_link_code_hash_check CHECK (code_hash ~ '^[0-9a-f]{64}$'),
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
CREATE UNIQUE INDEX web_access_link_code_hash_key ON web_access_link (code_hash);
CREATE INDEX web_access_link_user_id_idx ON web_access_link (user_id) WHERE used_at IS NULL AND cancelled_at IS NULL AND deleted_at IS NULL;
CREATE INDEX web_access_link_terminal_id_idx ON web_access_link (terminal_id, created_at);
CREATE INDEX web_access_link_economic_group_id_idx ON web_access_link (economic_group_id);
CALL app.apply_table_standard('public.web_access_link');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON web_access_link
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id', 'terminal_id', 'code_hash', 'expires_at');
-- Quem consulta a auditoria de acessos da pessoa enxerga de qual terminal veio cada entrada; o
-- resumo do código não sai pela view.
CREATE POLICY web_access_link_select ON web_access_link FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND app.can_on_user('audit.view', user_id));

CREATE VIEW v_web_access_link WITH (security_invoker = true) AS
  SELECT id, economic_group_id, user_id, terminal_id, expires_at, used_at, cancelled_at, created_at, updated_at, version
    FROM web_access_link
   WHERE deleted_at IS NULL;

GRANT SELECT (id, economic_group_id, user_id, terminal_id, expires_at, used_at, cancelled_at, created_at, updated_at, deleted_at, version)
  ON web_access_link TO farmaerp_app;
GRANT SELECT ON v_web_access_link TO farmaerp_app;

-- Gera o acesso de quem está no caixa. Só o terminal autenticado chama; a API cria o código e manda
-- só o resumo. Pessoa de outra filial, inativa, bloqueada ou sem senha da retaguarda: o mesmo erro.
CREATE FUNCTION app.create_web_access_link(p_user_id uuid, p_code_hash text, p_ip text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  v_group uuid;
  v_expires timestamptz := pg_catalog.now() + interval '1 minute';
BEGIN
  IF p_user_id IS NULL OR p_code_hash IS NULL OR p_code_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Acesso à retaguarda pelo PDV.';
  END IF;
  SELECT u.economic_group_id INTO v_group
    FROM public.user_account u
    JOIN public.user_credential c ON c.user_id = u.id AND c.deleted_at IS NULL
   WHERE u.id = p_user_id AND u.deleted_at IS NULL AND u.is_active
     AND COALESCE(c.locked_until <= pg_catalog.now(), true)
     AND EXISTS (SELECT 1 FROM app.user_roles_at(u.id, terminal_row.branch_id));
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Esta pessoa não tem acesso à retaguarda por este terminal.'
      USING ERRCODE = 'FA260', DETAIL = 'Usuário de outra filial, inativo, bloqueado ou sem senha da retaguarda.';
  END IF;
  -- Um código por vez: o anterior deixa de valer.
  UPDATE public.web_access_link l SET cancelled_at = pg_catalog.now()
   WHERE l.user_id = p_user_id AND l.used_at IS NULL AND l.cancelled_at IS NULL AND l.deleted_at IS NULL;
  INSERT INTO public.web_access_link (economic_group_id, user_id, terminal_id, code_hash, expires_at)
  VALUES (v_group, p_user_id, terminal_row.id, p_code_hash, v_expires);
  PERFORM app.record_auth_event(p_user_id, 'web_link_created', p_ip);
  RETURN pg_catalog.jsonb_build_object('expiresAt', v_expires);
END;
$$;

-- Troca o código por uma sessão. Sem usuário logado, porque é a entrada na retaguarda. Código
-- errado, vencido, já usado, cancelado, de pessoa inativa ou bloqueada, ou de terminal que deixou
-- de estar ativo: o mesmo erro.
CREATE FUNCTION app.redeem_web_access_link(p_code_hash text, p_token_hash text, p_ip text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_link public.web_access_link;
  v_must_change boolean;
BEGIN
  SELECT l.* INTO v_link
    FROM public.web_access_link l
    JOIN public.user_account u ON u.id = l.user_id AND u.deleted_at IS NULL AND u.is_active
    JOIN public.user_credential c ON c.user_id = u.id AND c.deleted_at IS NULL
    JOIN public.terminal t ON t.id = l.terminal_id AND t.deleted_at IS NULL AND t.status = 'active'
   WHERE l.code_hash = p_code_hash AND l.used_at IS NULL AND l.cancelled_at IS NULL AND l.deleted_at IS NULL
     AND l.expires_at > pg_catalog.now()
     AND COALESCE(c.locked_until <= pg_catalog.now(), true)
   FOR UPDATE OF l;
  IF NOT FOUND OR p_token_hash IS NULL OR p_token_hash = '' THEN
    RAISE EXCEPTION 'Este acesso pelo PDV não vale mais.' USING ERRCODE = 'FA261', DETAIL = 'Acesso não encontrado, vencido ou já usado.';
  END IF;
  UPDATE public.web_access_link l SET used_at = pg_catalog.now() WHERE l.id = v_link.id;
  SELECT c.must_change_password INTO v_must_change
    FROM public.user_credential c WHERE c.user_id = v_link.user_id AND c.deleted_at IS NULL;
  INSERT INTO public.user_session (user_id, token_hash) VALUES (v_link.user_id, p_token_hash);
  PERFORM app.record_auth_event(v_link.user_id, 'web_link_login', p_ip);
  RETURN pg_catalog.jsonb_build_object('mustChangePassword', COALESCE(v_must_change, false));
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.create_web_access_link(uuid, text, text), app.redeem_web_access_link(text, text, text) TO farmaerp_app;
