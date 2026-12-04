-- Up Migration

-- Etapa 6, entrega 5: aparelho autorizado a liberar pelo app do funcionário.
--   Para responder um pedido de liberação com a digital ou o rosto do celular, a pessoa autoriza o
--   aparelho uma vez, confirmando a senha. O app gera uma chave e a guarda no cofre do aparelho; a
--   central guarda só o resumo (SHA-256) dela. Ao responder, o celular confere a biometria e manda
--   a chave no lugar da senha.
--   A autorização cai quando a pessoa remove o aparelho ou quando a senha dela muda (troca própria
--   ou senha nova dada por um administrador). As regras de quem pode liberar o quê não mudam.

CREATE TABLE staff_device (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  -- Nome do aparelho como a pessoa reconhece (modelo do celular).
  name text NOT NULL CONSTRAINT staff_device_name_check CHECK (btrim(name) <> '' AND char_length(name) <= 80),
  -- Resumo da chave que fica no cofre do aparelho; a chave em si nunca é guardada.
  key_hash text NOT NULL CONSTRAINT staff_device_key_hash_check CHECK (key_hash ~ '^[0-9a-f]{64}$'),
  last_used_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX staff_device_user_id_idx ON staff_device (user_id) WHERE revoked_at IS NULL AND deleted_at IS NULL;
CREATE INDEX staff_device_economic_group_id_idx ON staff_device (economic_group_id);
CALL app.apply_table_standard('public.staff_device');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON staff_device
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id', 'name', 'key_hash');
-- Cada pessoa enxerga só os próprios aparelhos; o resumo da chave não sai pela view.
CREATE POLICY staff_device_select ON staff_device FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND user_id = (SELECT app.current_user_id()));
CREATE VIEW v_staff_device WITH (security_invoker = true) AS
  SELECT id, economic_group_id, user_id, name, last_used_at, revoked_at, created_at, updated_at, version
    FROM staff_device WHERE deleted_at IS NULL;
GRANT SELECT (id, economic_group_id, user_id, name, last_used_at, revoked_at, created_at, updated_at, deleted_at, version) ON staff_device TO farmaerp_app;
GRANT SELECT ON v_staff_device TO farmaerp_app;

-- Autoriza o aparelho de quem está na sessão. A API confere a senha antes de chamar.
-- Repetir o envio com o mesmo id não duplica.
CREATE FUNCTION app.register_staff_device(p_id uuid, p_name text, p_key_hash text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user uuid := app.current_user_id();
  v_name text := pg_catalog.btrim(COALESCE(p_name, ''));
  v_row public.staff_device;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'staff_device sem usuário na sessão.';
  END IF;
  IF p_id IS NULL OR v_name = '' OR pg_catalog.char_length(v_name) > 80 OR p_key_hash IS NULL OR p_key_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Autorização de aparelho.';
  END IF;
  SELECT d.* INTO v_row FROM public.staff_device d WHERE d.id = p_id;
  IF FOUND THEN
    IF v_row.user_id <> v_user OR v_row.key_hash <> p_key_hash OR v_row.revoked_at IS NOT NULL OR v_row.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = pg_catalog.format('staff_device %s já existe.', p_id);
    END IF;
  ELSE
    INSERT INTO public.staff_device (id, economic_group_id, user_id, name, key_hash)
    VALUES (p_id, app.current_user_group(), v_user, v_name, p_key_hash);
  END IF;
  RETURN pg_catalog.jsonb_build_object('id', p_id, 'name', v_name);
END;
$$;

-- Confere a chave do aparelho de quem está na sessão e marca o uso. Qualquer diferença (outro
-- usuário, aparelho removido, chave errada) dá o mesmo erro.
CREATE FUNCTION app.confirm_staff_device(p_id uuid, p_key_hash text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user uuid := app.current_user_id();
BEGIN
  UPDATE public.staff_device d
     SET last_used_at = pg_catalog.now()
   WHERE d.id = p_id AND d.user_id = v_user AND d.key_hash = p_key_hash
     AND d.revoked_at IS NULL AND d.deleted_at IS NULL;
  IF NOT FOUND OR v_user IS NULL THEN
    RAISE EXCEPTION 'Este aparelho não está autorizado a liberar.'
      USING ERRCODE = 'FA544', DETAIL = pg_catalog.format('staff_device %s, usuário %s.', p_id, v_user);
  END IF;
END;
$$;

-- A pessoa remove o próprio aparelho. Remover de novo não dá erro.
CREATE FUNCTION app.revoke_staff_device(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM 1 FROM public.staff_device d
    WHERE d.id = p_id AND d.user_id = app.current_user_id() AND d.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('staff_device %s.', p_id);
  END IF;
  UPDATE public.staff_device SET revoked_at = pg_catalog.now() WHERE id = p_id AND revoked_at IS NULL;
END;
$$;

-- Senha nova (troca própria ou dada por um administrador): os aparelhos autorizados caem.
CREATE FUNCTION app.revoke_staff_devices_on_password_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.staff_device SET revoked_at = pg_catalog.now()
   WHERE user_id = NEW.user_id AND revoked_at IS NULL AND deleted_at IS NULL;
  RETURN NULL;
END;
$$;
CREATE TRIGGER revoke_staff_devices AFTER UPDATE OF password_hash ON user_credential
  FOR EACH ROW WHEN (OLD.password_hash IS DISTINCT FROM NEW.password_hash)
  EXECUTE FUNCTION app.revoke_staff_devices_on_password_change();

GRANT EXECUTE ON FUNCTION app.register_staff_device(uuid, text, text), app.confirm_staff_device(uuid, text),
  app.revoke_staff_device(uuid) TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
