-- Up Migration

-- Suri Impressão no painel de Terminais (pedido de 24/12/2026). O computador das impressoras cria a
-- própria identidade e a própria chave; o caixa pareado com ele leva à central só o resumo da chave
-- (nenhum segredo passa pela rede da loja). Depois, o próprio Suri Impressão manda o sinal de vida,
-- com a chave, mesmo com os caixas fechados.
CREATE TABLE print_server (
  -- Criado pelo Suri Impressão na instalação.
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  -- Filial do caixa que o apresentou.
  branch_id uuid NOT NULL REFERENCES branch (id),
  -- Último caixa que o apresentou.
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  -- SHA-256 da chave que só o Suri Impressão tem.
  token_hash bytea NOT NULL CONSTRAINT print_server_token_hash_check CHECK (pg_catalog.octet_length(token_hash) = 32),
  name text NOT NULL CONSTRAINT print_server_name_check CHECK (pg_catalog.length(name) BETWEEN 1 AND 100),
  app_version text NOT NULL CONSTRAINT print_server_app_version_check CHECK (pg_catalog.length(app_version) BETWEEN 1 AND 50),
  -- Nomes das impressoras compartilhadas, como o caixa as vê.
  printers text[] NOT NULL DEFAULT '{}' CONSTRAINT print_server_printers_check CHECK (pg_catalog.cardinality(printers) <= 50),
  -- Vazio: apresentado, mas ainda sem sinal.
  last_seen_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX print_server_token_hash_key ON print_server (token_hash);
CREATE INDEX print_server_branch_id_idx ON print_server (branch_id);
CREATE INDEX print_server_terminal_id_idx ON print_server (terminal_id);
CALL app.apply_table_standard('public.print_server');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON print_server
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'token_hash');
CREATE POLICY print_server_select ON print_server FOR SELECT TO farmaerp_app
  USING (branch_id = ANY ((SELECT app.permitted_branch_ids('terminals.view'))::uuid[]));
-- O resumo da chave não sai nas consultas.
GRANT SELECT (id, economic_group_id, branch_id, terminal_id, name, app_version, printers, last_seen_at,
              created_at, updated_at, deleted_at, version, updated_by, trace_id) ON print_server TO farmaerp_app;

-- Online no mesmo prazo do terminal: visto nos últimos 3 minutos.
CREATE VIEW v_print_server WITH (security_invoker = true) AS
  SELECT p.id, p.branch_id, b.name AS branch_name, p.name, p.app_version, p.printers, p.last_seen_at,
         CASE WHEN p.last_seen_at >= now() - interval '3 minutes' THEN 'online' ELSE 'offline' END AS connectivity,
         p.created_at
    FROM print_server p
    JOIN branch b ON b.id = p.branch_id
   WHERE p.deleted_at IS NULL;
GRANT SELECT ON v_print_server TO farmaerp_app;

-- O caixa apresenta o Suri Impressão com que está pareado. Repetir só atualiza o nome e a versão; o que
-- foi removido na retaguarda volta se um caixa ainda o usa (na filial desse caixa).
CREATE FUNCTION app.introduce_print_server(p_id uuid, p_token_hash bytea, p_name text, p_app_version text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  v_group uuid := app.branch_group(terminal_row.branch_id);
BEGIN
  INSERT INTO public.print_server AS p (id, economic_group_id, branch_id, terminal_id, token_hash, name, app_version)
  VALUES (p_id, v_group, terminal_row.branch_id, terminal_row.id, p_token_hash, p_name, p_app_version)
  ON CONFLICT (id) DO UPDATE
    SET branch_id = CASE WHEN p.deleted_at IS NULL THEN p.branch_id ELSE EXCLUDED.branch_id END,
        terminal_id = EXCLUDED.terminal_id,
        name = EXCLUDED.name,
        app_version = EXCLUDED.app_version,
        deleted_at = NULL
    -- De outro grupo ou com outra chave não é o mesmo computador.
    WHERE p.economic_group_id = EXCLUDED.economic_group_id AND p.token_hash = EXCLUDED.token_hash;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O Suri Impressão enviou uma informação fora do formato.'
      USING ERRCODE = 'FA417', DETAIL = 'Identidade já usada por outro computador.';
  END IF;
END;
$$;

-- Sinal de vida do Suri Impressão, sem usuário nem terminal: a chave é a identidade. Falso: chave
-- desconhecida ou computador removido.
CREATE FUNCTION app.record_print_server_heartbeat(p_token_hash bytea, p_app_version text, p_printers text[]) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.print_server p
     SET last_seen_at = pg_catalog.clock_timestamp(), app_version = p_app_version, printers = p_printers
   WHERE p.token_hash = p_token_hash AND p.deleted_at IS NULL;
  RETURN FOUND;
END;
$$;

-- Tira do painel o computador que saiu de uso (exclusão lógica).
CREATE FUNCTION app.remove_print_server(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch uuid;
BEGIN
  SELECT p.branch_id INTO v_branch FROM public.print_server p
   WHERE p.id = p_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group()
     AND app.has_permission('terminals.view', p.branch_id)
     FOR UPDATE;
  IF v_branch IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006';
  END IF;
  IF NOT app.has_permission('terminals.revoke', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'terminals.revoke';
  END IF;
  UPDATE public.print_server SET deleted_at = pg_catalog.now() WHERE id = p_id;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.introduce_print_server(uuid, bytea, text, text),
  app.record_print_server_heartbeat(bytea, text, text[]), app.remove_print_server(uuid) TO farmaerp_app;
