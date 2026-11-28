-- Up Migration

-- PIN vencido trocado no próprio PDV (PN-2). O caixa manda à central o PIN atual e o novo da pessoa
-- (o PIN aberto só passa pela API, que confere e faz o hash). Aqui ficam o que a API precisa para
-- conferir (o hash atual, a regra e os 3 últimos) e a gravação do PIN novo, só para quem tem perfil
-- na filial do terminal.

CREATE FUNCTION app.terminal_pin_context(p_user_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_policy record;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.user_account u
     WHERE u.id = p_user_id AND u.deleted_at IS NULL AND u.is_active
       AND EXISTS (SELECT 1 FROM app.user_roles_at(u.id, v_terminal.branch_id))
  ) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('Usuário %s fora da filial do terminal.', p_user_id);
  END IF;
  SELECT * INTO v_policy FROM app.user_pin_policy(p_user_id);
  RETURN pg_catalog.jsonb_build_object(
    'pin_hash', (SELECT up.pin_hash FROM public.user_pin up WHERE up.user_id = p_user_id AND up.deleted_at IS NULL),
    'complexity', v_policy.complexity, 'max_age_days', v_policy.max_age_days,
    'recent', COALESCE((SELECT pg_catalog.jsonb_agg(h.pin_hash ORDER BY h.created_at DESC)
                          FROM (SELECT x.pin_hash, x.created_at FROM public.user_pin_history x
                                 WHERE x.user_id = p_user_id AND x.deleted_at IS NULL
                                 ORDER BY x.created_at DESC, x.id DESC LIMIT 3) h), '[]'::jsonb));
END;
$$;

-- Grava o PIN novo (hash feito pela API) e devolve a data, para o PDV guardar.
CREATE FUNCTION app.terminal_set_user_pin(p_user_id uuid, p_pin_hash text) RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_at timestamptz;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.user_account u
     WHERE u.id = p_user_id AND u.deleted_at IS NULL AND u.is_active
       AND EXISTS (SELECT 1 FROM app.user_roles_at(u.id, v_terminal.branch_id))
  ) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('Usuário %s fora da filial do terminal.', p_user_id);
  END IF;
  INSERT INTO public.user_pin (user_id, pin_hash) VALUES (p_user_id, p_pin_hash)
  ON CONFLICT (user_id) WHERE deleted_at IS NULL DO UPDATE SET pin_hash = EXCLUDED.pin_hash
  RETURNING updated_at INTO v_at;
  PERFORM app.record_auth_event(p_user_id, 'pin_set', '');
  RETURN v_at;
END;
$$;

REVOKE ALL ON FUNCTION app.terminal_pin_context(uuid), app.terminal_set_user_pin(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.terminal_pin_context(uuid), app.terminal_set_user_pin(uuid, text) TO farmaerp_app;

-- Formato novo: os caixas recarregam tudo uma vez e recebem a regra e a data do PIN de cada pessoa
-- (o código de vendas escolhido também chega assim).
CREATE OR REPLACE FUNCTION app.pdv_sync_format() RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT 9 $$;
