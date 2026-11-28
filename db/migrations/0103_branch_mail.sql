-- Up Migration

-- E-mail da filial (parte 1): a conta de e-mail de cada filial, configurada na retaguarda.
-- A mesma conta envia (pedido de carta de correção ao fornecedor, compras ao cliente) e lê a caixa
-- (XML das notas de entrada). A senha de app vem cifrada pela API e nunca volta para a tela nem
-- para o log. Cada alteração fica no histórico da conta, sem a senha.

INSERT INTO permission (code, module, name) VALUES ('mail.manage', 'Administração', 'Configurar o e-mail das filiais');

CREATE TABLE branch_mail_account (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  address text NOT NULL CONSTRAINT branch_mail_account_address_check
    CHECK (length(address) <= 254 AND address ~ '^[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}$'),
  smtp_host text NOT NULL CONSTRAINT branch_mail_account_smtp_host_check CHECK (smtp_host ~ '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$' AND length(smtp_host) <= 253),
  smtp_port integer NOT NULL CONSTRAINT branch_mail_account_smtp_port_check CHECK (smtp_port BETWEEN 1 AND 65535),
  imap_host text NOT NULL CONSTRAINT branch_mail_account_imap_host_check CHECK (imap_host ~ '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$' AND length(imap_host) <= 253),
  imap_port integer NOT NULL CONSTRAINT branch_mail_account_imap_port_check CHECK (imap_port BETWEEN 1 AND 65535),
  encrypted_password bytea CONSTRAINT branch_mail_account_password_check CHECK (length(encrypted_password) BETWEEN 30 AND 2000),
  password_set_at timestamptz,
  send_corrections boolean NOT NULL DEFAULT false,
  fetch_invoices boolean NOT NULL DEFAULT false,
  send_purchases boolean NOT NULL DEFAULT false,
  -- Último teste de conexão: quando, se deu certo e o código do erro (do catálogo) quando não deu.
  last_test_at timestamptz,
  last_test_ok boolean,
  last_test_code text CONSTRAINT branch_mail_account_test_code_check CHECK (last_test_code ~ '^FA[0-9]{3}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT branch_mail_account_password_at_check CHECK ((encrypted_password IS NULL) = (password_set_at IS NULL)),
  -- Nenhuma função liga sem a senha.
  CONSTRAINT branch_mail_account_features_check CHECK (
    encrypted_password IS NOT NULL OR NOT (send_corrections OR fetch_invoices OR send_purchases)),
  CONSTRAINT branch_mail_account_test_check CHECK (
    (last_test_at IS NULL) = (last_test_ok IS NULL) AND (last_test_code IS NULL OR last_test_ok = false))
);
CREATE UNIQUE INDEX branch_mail_account_branch_key ON branch_mail_account (branch_id) WHERE deleted_at IS NULL;
CREATE INDEX branch_mail_account_economic_group_id_idx ON branch_mail_account (economic_group_id);
CALL app.apply_table_standard('public.branch_mail_account');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON branch_mail_account
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id');
CREATE POLICY branch_mail_account_select ON branch_mail_account FOR SELECT TO farmaerp_app
  USING (branch_id = ANY (app.allowed_branch_ids()) AND app.has_permission('mail.manage', branch_id));
-- A senha cifrada não sai para o aplicativo nem pela view.
CREATE VIEW v_branch_mail_account WITH (security_invoker = true) AS
  SELECT id, economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port, password_set_at,
         send_corrections, fetch_invoices, send_purchases, last_test_at, last_test_ok, last_test_code,
         created_at, updated_at, deleted_at, version, updated_by, trace_id
    FROM branch_mail_account WHERE deleted_at IS NULL;
GRANT SELECT (id, economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port, password_set_at,
              send_corrections, fetch_invoices, send_purchases, last_test_at, last_test_ok, last_test_code,
              created_at, updated_at, deleted_at, version, updated_by, trace_id)
  ON branch_mail_account TO farmaerp_app;
GRANT SELECT ON v_branch_mail_account TO farmaerp_app;

-- Histórico da conta: o que mudou (sem a senha), quando a senha foi trocada e cada teste.
CREATE TABLE branch_mail_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  account_id uuid NOT NULL REFERENCES branch_mail_account (id),
  kind text NOT NULL CONSTRAINT branch_mail_event_kind_check CHECK (kind IN ('created', 'changed', 'password_set', 'tested')),
  detail jsonb NOT NULL CONSTRAINT branch_mail_event_detail_check CHECK (jsonb_typeof(detail) = 'object'),
  user_id uuid REFERENCES user_account (id),
  occurred_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX branch_mail_event_account_idx ON branch_mail_event (account_id, occurred_at DESC, id DESC);
CREATE INDEX branch_mail_event_branch_id_idx ON branch_mail_event (branch_id);
CREATE INDEX branch_mail_event_user_id_idx ON branch_mail_event (user_id);
CREATE INDEX branch_mail_event_economic_group_id_idx ON branch_mail_event (economic_group_id);
CALL app.apply_table_standard('public.branch_mail_event');
-- O histórico não muda.
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON branch_mail_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'account_id', 'kind', 'detail', 'user_id', 'occurred_at', 'deleted_at');
CREATE POLICY branch_mail_event_select ON branch_mail_event FOR SELECT TO farmaerp_app
  USING (branch_id = ANY (app.allowed_branch_ids()) AND app.has_permission('mail.manage', branch_id));
CREATE VIEW v_branch_mail_event WITH (security_invoker = true) AS SELECT * FROM branch_mail_event WHERE deleted_at IS NULL;
GRANT SELECT ON branch_mail_event, v_branch_mail_event TO farmaerp_app;

-- Grava o histórico a cada mudança da conta, por qualquer caminho.
CREATE FUNCTION app.branch_mail_account_history() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_fields text[] := ARRAY['address', 'smtp_host', 'smtp_port', 'imap_host', 'imap_port', 'send_corrections', 'fetch_invoices', 'send_purchases'];
  v_new jsonb := pg_catalog.to_jsonb(NEW);
  v_old jsonb;
  v_changes jsonb := '{}'::jsonb;
  v_field text;
BEGIN
  IF TG_OP = 'INSERT' THEN
    SELECT pg_catalog.jsonb_object_agg(f, v_new -> f) INTO v_changes FROM pg_catalog.unnest(v_fields) AS f;
    INSERT INTO public.branch_mail_event (economic_group_id, branch_id, account_id, kind, detail, user_id)
    VALUES (NEW.economic_group_id, NEW.branch_id, NEW.id, 'created', v_changes, app.current_user_id());
  ELSE
    v_old := pg_catalog.to_jsonb(OLD);
    FOREACH v_field IN ARRAY v_fields LOOP
      IF v_new -> v_field IS DISTINCT FROM v_old -> v_field THEN
        v_changes := v_changes || pg_catalog.jsonb_build_object(v_field, pg_catalog.jsonb_build_object('from', v_old -> v_field, 'to', v_new -> v_field));
      END IF;
    END LOOP;
    IF v_changes <> '{}'::jsonb THEN
      INSERT INTO public.branch_mail_event (economic_group_id, branch_id, account_id, kind, detail, user_id)
      VALUES (NEW.economic_group_id, NEW.branch_id, NEW.id, 'changed', v_changes, app.current_user_id());
    END IF;
  END IF;
  IF NEW.encrypted_password IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.encrypted_password IS DISTINCT FROM OLD.encrypted_password) THEN
    INSERT INTO public.branch_mail_event (economic_group_id, branch_id, account_id, kind, detail, user_id)
    VALUES (NEW.economic_group_id, NEW.branch_id, NEW.id, 'password_set', '{}'::jsonb, app.current_user_id());
  END IF;
  IF NEW.last_test_at IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.last_test_at IS DISTINCT FROM OLD.last_test_at) THEN
    INSERT INTO public.branch_mail_event (economic_group_id, branch_id, account_id, kind, detail, user_id)
    VALUES (NEW.economic_group_id, NEW.branch_id, NEW.id, 'tested',
            pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('ok', NEW.last_test_ok, 'code', NEW.last_test_code)), app.current_user_id());
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER branch_mail_account_history AFTER INSERT OR UPDATE ON branch_mail_account
  FOR EACH ROW EXECUTE FUNCTION app.branch_mail_account_history();
REVOKE ALL ON FUNCTION app.branch_mail_account_history() FROM PUBLIC;

-- ===== Retaguarda =====

-- Filiais em que o usuário configura e-mail, com a conta (sem a senha) e o histórico recente.
CREATE FUNCTION app.branch_mail_accounts() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.has_permission_anywhere('mail.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'mail.manage.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'branch_id', b.id, 'branch_name', b.name,
             'account', CASE WHEN a.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
               'address', a.address, 'smtp_host', a.smtp_host, 'smtp_port', a.smtp_port, 'imap_host', a.imap_host,
               'imap_port', a.imap_port, 'password_set_at', a.password_set_at, 'send_corrections', a.send_corrections,
               'fetch_invoices', a.fetch_invoices, 'send_purchases', a.send_purchases, 'last_test_at', a.last_test_at,
               'last_test_ok', a.last_test_ok, 'last_test_code', a.last_test_code) END,
             'history', COALESCE((
               SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                        'kind', e.kind, 'detail', e.detail, 'occurred_at', e.occurred_at, 'user_name', u.name)
                        ORDER BY e.occurred_at DESC, e.id DESC)
                 FROM (SELECT * FROM public.branch_mail_event e0
                        WHERE e0.account_id = a.id AND e0.deleted_at IS NULL
                        ORDER BY e0.occurred_at DESC, e0.id DESC LIMIT 20) e
                 LEFT JOIN public.user_account u ON u.id = e.user_id
             ), '[]'::jsonb))
             ORDER BY b.name, b.id)
      FROM pg_catalog.unnest(app.allowed_branch_ids()) AS allowed(branch_id)
      JOIN public.branch b ON b.id = allowed.branch_id AND b.deleted_at IS NULL
      LEFT JOIN public.branch_mail_account a ON a.branch_id = b.id AND a.deleted_at IS NULL
     WHERE app.has_permission('mail.manage', b.id)
  ), '[]'::jsonb);
END;
$$;

-- Salva a conta da filial (sem a senha). Trocar o endereço ou os servidores apaga o resultado do último
-- teste. Ligar uma função exige a senha já informada (FA623, regra da tabela).
CREATE FUNCTION app.save_branch_mail_account(p_branch_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('mail.manage', p_branch_id);
  v_current public.branch_mail_account;
  v_address text;
  v_smtp_host text;
  v_imap_host text;
  v_smtp_port integer;
  v_imap_port integer;
  v_corrections boolean;
  v_invoices boolean;
  v_purchases boolean;
BEGIN
  BEGIN
    IF p_data IS NULL OR pg_catalog.jsonb_typeof(p_data) <> 'object' THEN RAISE EXCEPTION 'dados'; END IF;
    v_address := pg_catalog.lower(pg_catalog.btrim(p_data ->> 'address'));
    v_smtp_host := pg_catalog.lower(pg_catalog.btrim(p_data ->> 'smtp_host'));
    v_imap_host := pg_catalog.lower(pg_catalog.btrim(p_data ->> 'imap_host'));
    v_smtp_port := (p_data ->> 'smtp_port')::integer;
    v_imap_port := (p_data ->> 'imap_port')::integer;
    v_corrections := COALESCE((p_data ->> 'send_corrections')::boolean, false);
    v_invoices := COALESCE((p_data ->> 'fetch_invoices')::boolean, false);
    v_purchases := COALESCE((p_data ->> 'send_purchases')::boolean, false);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados do e-mail da filial são inválidos.' USING ERRCODE = 'FA622';
  END;
  IF v_address IS NULL OR v_smtp_host IS NULL OR v_imap_host IS NULL OR v_smtp_port IS NULL OR v_imap_port IS NULL THEN
    RAISE EXCEPTION 'Os dados do e-mail da filial são inválidos.' USING ERRCODE = 'FA622';
  END IF;
  SELECT * INTO v_current FROM public.branch_mail_account a WHERE a.branch_id = v_branch.id AND a.deleted_at IS NULL FOR UPDATE;
  IF v_current.id IS NULL THEN
    INSERT INTO public.branch_mail_account (economic_group_id, branch_id, address, smtp_host, smtp_port, imap_host, imap_port,
                                            send_corrections, fetch_invoices, send_purchases)
    VALUES ((SELECT c.economic_group_id FROM public.company c WHERE c.id = v_branch.company_id), v_branch.id, v_address, v_smtp_host, v_smtp_port, v_imap_host, v_imap_port,
            v_corrections, v_invoices, v_purchases);
  ELSE
    UPDATE public.branch_mail_account a
       SET address = v_address, smtp_host = v_smtp_host, smtp_port = v_smtp_port, imap_host = v_imap_host, imap_port = v_imap_port,
           send_corrections = v_corrections, fetch_invoices = v_invoices, send_purchases = v_purchases,
           last_test_at = CASE WHEN (a.address, a.smtp_host, a.smtp_port, a.imap_host, a.imap_port)
                                     IS DISTINCT FROM (v_address, v_smtp_host, v_smtp_port, v_imap_host, v_imap_port)
                               THEN NULL ELSE a.last_test_at END,
           last_test_ok = CASE WHEN (a.address, a.smtp_host, a.smtp_port, a.imap_host, a.imap_port)
                                     IS DISTINCT FROM (v_address, v_smtp_host, v_smtp_port, v_imap_host, v_imap_port)
                               THEN NULL ELSE a.last_test_ok END,
           last_test_code = CASE WHEN (a.address, a.smtp_host, a.smtp_port, a.imap_host, a.imap_port)
                                       IS DISTINCT FROM (v_address, v_smtp_host, v_smtp_port, v_imap_host, v_imap_port)
                                 THEN NULL ELSE a.last_test_code END
     WHERE a.id = v_current.id;
  END IF;
END;
$$;

-- Grava a senha (já cifrada pela API com o contexto da filial). A conta precisa existir; o teste
-- anterior deixa de valer.
CREATE FUNCTION app.set_branch_mail_password(p_branch_id uuid, p_encrypted bytea) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('mail.manage', p_branch_id);
BEGIN
  UPDATE public.branch_mail_account a
     SET encrypted_password = p_encrypted, password_set_at = pg_catalog.now(),
         last_test_at = NULL, last_test_ok = NULL, last_test_code = NULL
   WHERE a.branch_id = v_branch.id AND a.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'A filial ainda não tem e-mail configurado.' USING ERRCODE = 'FA624';
  END IF;
END;
$$;

-- Dados para a API testar a conexão (com a senha cifrada): só para quem configura a filial.
CREATE FUNCTION app.branch_mail_test_context(p_branch_id uuid)
RETURNS TABLE (address text, smtp_host text, smtp_port integer, imap_host text, imap_port integer, encrypted_password bytea)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('mail.manage', p_branch_id);
BEGIN
  RETURN QUERY
    SELECT a.address, a.smtp_host, a.smtp_port, a.imap_host, a.imap_port, a.encrypted_password
      FROM public.branch_mail_account a
     WHERE a.branch_id = v_branch.id AND a.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'A filial ainda não tem e-mail configurado.' USING ERRCODE = 'FA624';
  END IF;
END;
$$;

-- Resultado do teste de conexão (código do catálogo quando falha).
CREATE FUNCTION app.record_branch_mail_test(p_branch_id uuid, p_ok boolean, p_code text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('mail.manage', p_branch_id);
BEGIN
  IF p_ok IS NULL OR (p_ok AND p_code IS NOT NULL) THEN
    RAISE EXCEPTION 'Os dados do e-mail da filial são inválidos.' USING ERRCODE = 'FA622';
  END IF;
  UPDATE public.branch_mail_account a
     SET last_test_at = pg_catalog.clock_timestamp(), last_test_ok = p_ok, last_test_code = p_code
   WHERE a.branch_id = v_branch.id AND a.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'A filial ainda não tem e-mail configurado.' USING ERRCODE = 'FA624';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION
  app.branch_mail_accounts(), app.save_branch_mail_account(uuid, jsonb), app.set_branch_mail_password(uuid, bytea),
  app.branch_mail_test_context(uuid), app.record_branch_mail_test(uuid, boolean, text)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.branch_mail_accounts(), app.save_branch_mail_account(uuid, jsonb), app.set_branch_mail_password(uuid, bytea),
  app.branch_mail_test_context(uuid), app.record_branch_mail_test(uuid, boolean, text)
TO farmaerp_app;

