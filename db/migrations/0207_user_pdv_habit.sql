-- Up Migration

-- Hábitos de cada usuário no PDV (pedido de 07/12/2026), calculados uma vez por dia pela rotina da
-- API sobre os últimos 30 dias de vendas dele, em todos os caixas:
-- - payment_order: as formas de pagamento que ele usou, da mais usada para a menos usada (o caixa
--   mostra nesta ordem e já marca a primeira; as que ele não usou vêm depois, na ordem da retaguarda);
-- - discount_mode: a forma de lançar o desconto que ele mais usou (preenchida pela etapa do desconto).
-- O resultado desce para o PDV com os dados do usuário; só muda (e desce de novo) quando a ordem muda.

CREATE TABLE user_pdv_habit (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  payment_order uuid[] NOT NULL DEFAULT '{}',
  discount_mode text CONSTRAINT user_pdv_habit_discount_mode_check CHECK (discount_mode IN ('percent', 'amount', 'final_price')),
  computed_on date NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX user_pdv_habit_user_key ON user_pdv_habit (user_id) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.user_pdv_habit');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON user_pdv_habit
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id');
CREATE POLICY user_pdv_habit_select ON user_pdv_habit FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_user_pdv_habit WITH (security_invoker = true) AS
  SELECT * FROM user_pdv_habit WHERE deleted_at IS NULL;

-- Hábito novo desce para os PDVs da pessoa, com os dados dela.
CREATE FUNCTION app.track_user_pdv_habit_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.mark_sync_change('user', NEW.user_id, NEW.economic_group_id, NULL);
  RETURN NULL;
END;
$$;
CREATE TRIGGER track_sync_change AFTER INSERT OR UPDATE ON user_pdv_habit
  FOR EACH ROW EXECUTE FUNCTION app.track_user_pdv_habit_change();
REVOKE ALL ON FUNCTION app.track_user_pdv_habit_change() FROM PUBLIC;

-- Dias em que a rotina já calculou (uma vez por dia, mesmo com várias instâncias da API).
CREATE TABLE user_pdv_habit_run (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  day date NOT NULL,
  changed_users integer NOT NULL CONSTRAINT user_pdv_habit_run_changed_check CHECK (changed_users >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX user_pdv_habit_run_day_key ON user_pdv_habit_run (day) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.user_pdv_habit_run');
CREATE POLICY user_pdv_habit_run_select ON user_pdv_habit_run FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_user_pdv_habit_run WITH (security_invoker = true) AS
  SELECT * FROM user_pdv_habit_run WHERE deleted_at IS NULL;

-- Só a rotina dos hábitos (contexto 'habits', sem usuário) chama o cálculo.
CREATE FUNCTION app.require_habits_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'habits' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Função da rotina dos hábitos chamada fora dela.';
  END IF;
END;
$$;

-- Ordem das formas de pagamento de cada usuário pelos últimos 30 dias, até p_at. Mais usada primeiro;
-- empate pela ordem da retaguarda e pelo nome. Só formas ativas; conta cada pagamento lançado.
CREATE FUNCTION app.user_payment_order(p_at timestamptz)
RETURNS TABLE (economic_group_id uuid, user_id uuid, payment_order uuid[])
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT u.economic_group_id, u.user_id,
         pg_catalog.array_agg(u.payment_form_id ORDER BY u.uses DESC, f.position, f.name, f.id)
    FROM (
      SELECT s.economic_group_id, s.sold_by AS user_id, sp.payment_form_id, pg_catalog.count(*) AS uses
        FROM public.sale s
        JOIN public.sale_payment sp ON sp.sale_id = s.id AND sp.deleted_at IS NULL
       WHERE s.deleted_at IS NULL
         AND s.sold_at > p_at - interval '30 days' AND s.sold_at <= p_at
         AND sp.payment_form_id IS NOT NULL
       GROUP BY 1, 2, 3
    ) u
    JOIN public.payment_form f ON f.id = u.payment_form_id AND f.deleted_at IS NULL AND f.active
   GROUP BY 1, 2
$$;
REVOKE ALL ON FUNCTION app.user_payment_order(timestamptz) FROM PUBLIC;

-- Grava a ordem de cada pessoa (só quando mudou, para não descer à toa); quem não usou nada nos 30
-- dias volta à ordem da retaguarda. Devolve as pessoas cuja ordem mudou.
CREATE FUNCTION app.compute_user_pdv_habits(p_at timestamptz) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_day date := (p_at AT TIME ZONE 'America/Sao_Paulo')::date;
  v_changed integer := 0;
  v_rows integer;
BEGIN
  INSERT INTO public.user_pdv_habit (economic_group_id, user_id, payment_order, computed_on)
  SELECT o.economic_group_id, o.user_id, o.payment_order, v_day
    FROM app.user_payment_order(p_at) o
   WHERE NOT EXISTS (SELECT 1 FROM public.user_pdv_habit h WHERE h.user_id = o.user_id AND h.deleted_at IS NULL);
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  v_changed := v_changed + v_rows;

  WITH o AS (SELECT * FROM app.user_payment_order(p_at))
  UPDATE public.user_pdv_habit h
     SET payment_order = COALESCE(o.payment_order, '{}'), computed_on = v_day
    FROM public.user_pdv_habit current_habit
    LEFT JOIN o ON o.user_id = current_habit.user_id
   WHERE h.id = current_habit.id AND h.deleted_at IS NULL
     AND h.payment_order IS DISTINCT FROM COALESCE(o.payment_order, '{}');
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  v_changed := v_changed + v_rows;
  RETURN v_changed;
END;
$$;
REVOKE ALL ON FUNCTION app.compute_user_pdv_habits(timestamptz) FROM PUBLIC;

-- Cálculo do dia, chamado de hora em hora pela rotina da API: roda uma vez por dia (fuso de São
-- Paulo) e uma instância por vez. Devolve as pessoas que mudaram, ou NULL quando não precisou rodar.
CREATE FUNCTION app.refresh_user_pdv_habits() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now timestamptz := pg_catalog.now();
  v_day date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_changed integer;
BEGIN
  PERFORM app.require_habits_worker();
  IF NOT pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtextextended('app.refresh_user_pdv_habits', 0)) THEN
    RETURN NULL;
  END IF;
  IF EXISTS (SELECT 1 FROM public.user_pdv_habit_run r WHERE r.day = v_day AND r.deleted_at IS NULL) THEN
    RETURN NULL;
  END IF;
  v_changed := app.compute_user_pdv_habits(v_now);
  INSERT INTO public.user_pdv_habit_run (day, changed_users) VALUES (v_day, v_changed);
  RETURN v_changed;
END;
$$;
REVOKE ALL ON FUNCTION app.refresh_user_pdv_habits() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.refresh_user_pdv_habits() TO farmaerp_app;

-- Dados do usuário para o PDV, agora com os hábitos (ordem das formas de pagamento e forma do desconto).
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
           ), '{}'::jsonb),
           'habits', COALESCE((
             SELECT pg_catalog.jsonb_build_object('payment_order', pg_catalog.to_jsonb(h.payment_order), 'discount_mode', h.discount_mode)
               FROM public.user_pdv_habit h
              WHERE h.user_id = ids.id AND h.deleted_at IS NULL
           ), '{"payment_order": [], "discount_mode": null}'::jsonb)
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.user_account u ON u.id = ids.id
$$;
