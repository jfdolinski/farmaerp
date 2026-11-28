-- Up Migration

-- Código de vendas e regras do PIN por perfil (PN-1).
--   * O usuário pode ter um código de vendas escolhido (1 a 9 dígitos, único na rede). Ele passa a ser
--     o código que a pessoa digita e vê; o código sequencial continua por dentro, nos registros.
--     O escolhido não pode coincidir com o código de outro usuário (sequencial ou escolhido), e o
--     sequencial dos usuários novos pula os números já escolhidos.
--   * Cada perfil diz a complexidade do PIN (simples, médio ou forte) e o prazo de troca em dias.
--     Quem tem mais de um perfil segue a regra mais forte e o prazo mais curto. A conferência do PIN
--     (que chega aberto só na API, antes do hash) segue a regra; o forte não repete os 3 últimos,
--     por isso o histórico dos PINs fica guardado.

ALTER TABLE user_account
  ADD COLUMN sales_code bigint CONSTRAINT user_account_sales_code_check CHECK (sales_code BETWEEN 1 AND 999999999);
CREATE UNIQUE INDEX user_account_sales_code_key ON user_account (economic_group_id, sales_code)
  WHERE sales_code IS NOT NULL AND deleted_at IS NULL;
CREATE OR REPLACE VIEW v_user_account WITH (security_invoker = true) AS SELECT * FROM user_account WHERE deleted_at IS NULL;

-- O código escolhido não pode ser o código sequencial de outro usuário do grupo; o sequencial novo pula os escolhidos.
CREATE FUNCTION app.validate_sales_code() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    -- O sequencial que acabou de sair não pode ser o código escolhido por alguém.
    WHILE EXISTS (SELECT 1 FROM public.user_account u
                   WHERE u.economic_group_id = NEW.economic_group_id AND u.sales_code = NEW.code AND u.deleted_at IS NULL) LOOP
      NEW.code := app.next_human_code(NEW.economic_group_id, 'user');
    END LOOP;
  END IF;
  IF NEW.sales_code IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.sales_code IS DISTINCT FROM OLD.sales_code) AND EXISTS (
    SELECT 1 FROM public.user_account u
     WHERE u.economic_group_id = NEW.economic_group_id AND u.id <> NEW.id AND u.deleted_at IS NULL
       AND (u.code = NEW.sales_code OR u.sales_code = NEW.sales_code)
  ) THEN
    RAISE EXCEPTION 'Este código já é de outro usuário.' USING ERRCODE = 'FA638', DETAIL = pg_catalog.format('sales_code %s.', NEW.sales_code);
  END IF;
  RETURN NEW;
END;
$$;
-- Depois de assign_human_code (ordem alfabética), que dá o sequencial.
CREATE TRIGGER avoid_sales_code_clash BEFORE INSERT OR UPDATE OF sales_code ON user_account
  FOR EACH ROW EXECUTE FUNCTION app.validate_sales_code();
REVOKE ALL ON FUNCTION app.validate_sales_code() FROM PUBLIC;

-- Código que a pessoa digita e vê: o escolhido, senão o sequencial.
CREATE FUNCTION app.user_display_code(p_user public.user_account) RETURNS bigint
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT COALESCE(p_user.sales_code, p_user.code)
$$;

-- Define ou tira (null) o código de vendas, para quem cadastra usuários.
CREATE FUNCTION app.set_user_sales_code(p_user_id uuid, p_code bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = p_user_id AND u.deleted_at IS NULL)
     OR NOT app.can_on_user('users.manage', p_user_id) OR NOT app.covers_user(p_user_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('Código de vendas de %s.', p_user_id);
  END IF;
  IF p_code IS NOT NULL AND (p_code < 1 OR p_code > 999999999) THEN
    RAISE EXCEPTION 'O código de vendas é inválido.' USING ERRCODE = 'FA639', DETAIL = 'De 1 a 9 dígitos.';
  END IF;
  UPDATE public.user_account u SET sales_code = p_code WHERE u.id = p_user_id;
END;
$$;

-- ===== Regras do PIN por perfil =====

ALTER TABLE role
  ADD COLUMN pin_complexity text NOT NULL DEFAULT 'simple'
    CONSTRAINT role_pin_complexity_check CHECK (pin_complexity IN ('simple', 'medium', 'strong')),
  ADD COLUMN pin_max_age_days smallint CONSTRAINT role_pin_max_age_days_check CHECK (pin_max_age_days BETWEEN 1 AND 3650);
CREATE OR REPLACE VIEW v_role WITH (security_invoker = true) AS SELECT * FROM role WHERE deleted_at IS NULL;

-- Complexidade e prazo do perfil (vale também para o Administrador, que não muda de outro jeito).
CREATE FUNCTION app.set_role_pin_policy(p_role_id uuid, p_complexity text, p_max_age_days integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.has_permission_anywhere('roles.manage') OR NOT EXISTS (
    SELECT 1 FROM public.role r WHERE r.id = p_role_id AND r.deleted_at IS NULL AND r.economic_group_id = app.current_user_group()
  ) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('Regra do PIN do perfil %s.', p_role_id);
  END IF;
  IF p_complexity IS NULL OR p_complexity NOT IN ('simple', 'medium', 'strong')
     OR (p_max_age_days IS NOT NULL AND p_max_age_days NOT BETWEEN 1 AND 3650) THEN
    RAISE EXCEPTION 'A regra do PIN é inválida.' USING ERRCODE = 'FA640', DETAIL = 'Complexidade ou prazo.';
  END IF;
  UPDATE public.role r SET pin_complexity = p_complexity, pin_max_age_days = p_max_age_days WHERE r.id = p_role_id;
END;
$$;

-- Regra que vale para a pessoa: a complexidade mais forte e o prazo mais curto dos perfis dela (em
-- qualquer filial). Sem perfil: simples, sem prazo.
CREATE FUNCTION app.user_pin_policy(p_user_id uuid, OUT complexity text, OUT max_age_days integer)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE((ARRAY['simple', 'medium', 'strong'])[pg_catalog.max(CASE r.pin_complexity WHEN 'simple' THEN 1 WHEN 'medium' THEN 2 ELSE 3 END)], 'simple'),
         pg_catalog.min(r.pin_max_age_days)::integer
    FROM public.user_role ur
    JOIN public.role r ON r.id = ur.role_id AND r.deleted_at IS NULL
   WHERE ur.user_id = p_user_id AND ur.deleted_at IS NULL
$$;

-- Histórico dos PINs (só o hash), para a regra forte não repetir os últimos.
CREATE TABLE user_pin_history (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  user_id uuid NOT NULL REFERENCES user_account (id),
  pin_hash text NOT NULL CONSTRAINT user_pin_history_hash_check CHECK (
    pin_hash ~ '^pbkdf2-sha256\$[0-9]{6,7}\$[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=$'
  ),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX user_pin_history_user_idx ON user_pin_history (user_id, created_at DESC);
CALL app.apply_table_standard('public.user_pin_history');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON user_pin_history
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('user_id', 'pin_hash', 'deleted_at');
-- Ninguém lê o histórico pelo aplicativo: só a função da API.
CREATE POLICY user_pin_history_select ON user_pin_history FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_user_pin_history WITH (security_invoker = true) AS SELECT * FROM user_pin_history WHERE deleted_at IS NULL;

-- O PIN atual também entra no histórico (os que já existem, uma vez).
INSERT INTO user_pin_history (user_id, pin_hash, created_at)
SELECT p.user_id, p.pin_hash, p.updated_at FROM user_pin p WHERE p.deleted_at IS NULL;

CREATE FUNCTION app.record_pin_history() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' OR NEW.pin_hash IS DISTINCT FROM OLD.pin_hash THEN
    INSERT INTO public.user_pin_history (user_id, pin_hash) VALUES (NEW.user_id, NEW.pin_hash);
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER record_pin_history AFTER INSERT OR UPDATE OF pin_hash ON user_pin
  FOR EACH ROW EXECUTE FUNCTION app.record_pin_history();
REVOKE ALL ON FUNCTION app.record_pin_history() FROM PUBLIC;

-- Para a API conferir o PIN novo: a regra da pessoa e os hashes dos 3 últimos PINs. Só para quem
-- pode definir o PIN dela.
CREATE FUNCTION app.user_pin_check_context(p_user_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_policy record;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = p_user_id AND u.deleted_at IS NULL)
     OR NOT app.can_on_user('users.reset_password', p_user_id) OR NOT app.covers_user(p_user_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('PIN de %s.', p_user_id);
  END IF;
  SELECT * INTO v_policy FROM app.user_pin_policy(p_user_id);
  RETURN pg_catalog.jsonb_build_object(
    'complexity', v_policy.complexity, 'max_age_days', v_policy.max_age_days,
    'recent', COALESCE((SELECT pg_catalog.jsonb_agg(h.pin_hash ORDER BY h.created_at DESC)
                          FROM (SELECT x.pin_hash, x.created_at FROM public.user_pin_history x
                                 WHERE x.user_id = p_user_id AND x.deleted_at IS NULL
                                 ORDER BY x.created_at DESC, x.id DESC LIMIT 3) h), '[]'::jsonb));
END;
$$;

-- Quando o PIN da pessoa foi definido (só a data; o hash não sai), para a tela de usuários.
CREATE FUNCTION app.user_pin_set_at(p_user_id uuid) RETURNS timestamptz
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT up.updated_at FROM public.user_pin up
    JOIN public.user_account u ON u.id = up.user_id
   WHERE up.user_id = p_user_id AND up.deleted_at IS NULL AND u.economic_group_id = app.current_user_group()
$$;

-- O PDV recebe o código que a pessoa digita (o escolhido, senão o sequencial), a regra do PIN e a
-- data do PIN (para o vencimento).
CREATE OR REPLACE FUNCTION app.pdv_user_data(p_branch_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN EXISTS (SELECT 1 FROM app.user_roles_at(ids.id, p_branch_id)) THEN pg_catalog.jsonb_build_object(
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

-- Perfil mudou de regra: o PDV recebe a regra nova das pessoas desse perfil.
CREATE FUNCTION app.touch_role_users() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.mark_sync_change('user', ur.user_id, NEW.economic_group_id, NULL)
     FROM (SELECT DISTINCT x.user_id FROM public.user_role x WHERE x.role_id = NEW.id AND x.deleted_at IS NULL) ur;
  RETURN NULL;
END;
$$;
CREATE TRIGGER touch_role_users AFTER UPDATE OF pin_complexity, pin_max_age_days ON role
  FOR EACH ROW WHEN (NEW.pin_complexity IS DISTINCT FROM OLD.pin_complexity OR NEW.pin_max_age_days IS DISTINCT FROM OLD.pin_max_age_days)
  EXECUTE FUNCTION app.touch_role_users();
REVOKE ALL ON FUNCTION app.touch_role_users() FROM PUBLIC;

REVOKE ALL ON FUNCTION
  app.user_display_code(public.user_account), app.set_user_sales_code(uuid, bigint), app.set_role_pin_policy(uuid, text, integer),
  app.user_pin_policy(uuid), app.user_pin_check_context(uuid), app.user_pin_set_at(uuid)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.user_display_code(public.user_account), app.set_user_sales_code(uuid, bigint), app.set_role_pin_policy(uuid, text, integer),
  app.user_pin_policy(uuid), app.user_pin_check_context(uuid), app.user_pin_set_at(uuid)
TO farmaerp_app;
