-- Up Migration

-- Telas favoritas da retaguarda, por usuário (pedido de 08/12/2026): a estrela ao lado de cada tela
-- do menu põe ou tira a tela do grupo Favoritos, que fica no alto do menu. Guardado no banco para
-- valer em qualquer navegador. Só o caminho da tela é guardado; o menu continua mostrando apenas as
-- telas que o perfil libera.

CREATE TABLE user_favorite_screen (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  href text NOT NULL CONSTRAINT user_favorite_screen_href_check CHECK (href ~ '^/([a-z0-9-]+(/[a-z0-9-]+){0,3})?$' AND pg_catalog.char_length(href) <= 80),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX user_favorite_screen_user_key ON user_favorite_screen (user_id, href) WHERE deleted_at IS NULL;
CREATE INDEX user_favorite_screen_economic_group_id_idx ON user_favorite_screen (economic_group_id);
CALL app.apply_table_standard('public.user_favorite_screen');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON user_favorite_screen
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id', 'href');
-- Cada um vê só as suas.
CREATE POLICY user_favorite_screen_select ON user_favorite_screen FOR SELECT TO farmaerp_app
  USING (user_id = (SELECT app.current_user_id()));
CREATE VIEW v_user_favorite_screen WITH (security_invoker = true) AS
  SELECT * FROM user_favorite_screen WHERE deleted_at IS NULL;
GRANT SELECT ON user_favorite_screen, v_user_favorite_screen TO farmaerp_app;

-- Favoritas de quem está usando, na ordem em que foram marcadas.
CREATE FUNCTION app.my_favorite_screens() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(f.href ORDER BY f.created_at, f.id), '[]'::jsonb)
    FROM public.user_favorite_screen f
   WHERE f.user_id = app.current_user_id() AND f.deleted_at IS NULL
$$;

-- Marca (p_favorite = true) ou desmarca a tela. Repetir não muda nada. Até 30 favoritas por pessoa.
CREATE FUNCTION app.set_favorite_screen(p_href text, p_favorite boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  me uuid := app.current_user_id();
  group_id uuid := app.current_user_group();
BEGIN
  IF me IS NULL OR group_id IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002';
  END IF;
  IF p_href IS NULL OR p_href !~ '^/([a-z0-9-]+(/[a-z0-9-]+){0,3})?$' OR pg_catalog.char_length(p_href) > 80 THEN
    RAISE EXCEPTION 'Esta tela não pode ir para os favoritos.' USING ERRCODE = 'FA299', DETAIL = 'Caminho inválido.';
  END IF;
  IF p_favorite THEN
    IF NOT EXISTS (SELECT 1 FROM public.user_favorite_screen f WHERE f.user_id = me AND f.href = p_href AND f.deleted_at IS NULL) THEN
      IF (SELECT pg_catalog.count(*) FROM public.user_favorite_screen f WHERE f.user_id = me AND f.deleted_at IS NULL) >= 30 THEN
        RAISE EXCEPTION 'Esta tela não pode ir para os favoritos.' USING ERRCODE = 'FA299', DETAIL = 'Limite de 30 favoritas.';
      END IF;
      INSERT INTO public.user_favorite_screen (economic_group_id, user_id, href, updated_by) VALUES (group_id, me, p_href, me);
    END IF;
  ELSE
    UPDATE public.user_favorite_screen
       SET deleted_at = pg_catalog.now(), updated_by = me
     WHERE user_id = me AND href = p_href AND deleted_at IS NULL;
  END IF;
  RETURN app.my_favorite_screens();
END;
$$;

GRANT EXECUTE ON FUNCTION app.my_favorite_screens(), app.set_favorite_screen(text, boolean) TO farmaerp_app;
