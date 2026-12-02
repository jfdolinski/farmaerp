-- Up Migration

-- Cadastro na tela de entrada da retaguarda ("Cadastre-se"): a pessoa informa CNPJ, e-mail, nome e
-- WhatsApp, sem estar logada. Se o CNPJ for de uma filial que já é cliente, sai um e-mail pela conta
-- de e-mail dessa filial, com um link para finalizar (confirmar) o cadastro. O cadastro é um contato:
-- não cria usuário nem dá acesso a nada. O administrador da plataforma vê a lista em /plataforma.
--
-- Quem chama é qualquer pessoa na internet, então:
-- - a resposta é sempre a mesma, tenha o CNPJ cadastro ou não (a tela não revela quem é cliente);
-- - o mesmo e-mail para o mesmo CNPJ não repete em 10 minutos, e cada filial envia no máximo 20
--   cadastros por hora (a conta de e-mail da loja não vira ferramenta de envio em massa);
-- - o link vale 48 horas e só o resumo dele fica guardado;
-- - nome, e-mail e WhatsApp são dados pessoais: só o administrador da plataforma lê.

CREATE TABLE signup_request (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  cnpj char(14) NOT NULL CONSTRAINT signup_request_cnpj_check CHECK (app.is_valid_cnpj(cnpj)),
  email text NOT NULL CONSTRAINT signup_request_email_check
    CHECK (length(email) <= 254 AND email ~ '^[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}$'),
  name text NOT NULL CONSTRAINT signup_request_name_check CHECK (length(name) BETWEEN 2 AND 120 AND name = btrim(name)),
  -- Só os números, com DDD (10 ou 11).
  whatsapp text NOT NULL CONSTRAINT signup_request_whatsapp_check CHECK (whatsapp ~ '^[1-9][0-9]{9,10}$'),
  -- A filial cliente com este CNPJ (sem ela, o CNPJ não é cliente).
  economic_group_id uuid REFERENCES economic_group (id),
  branch_id uuid REFERENCES branch (id),
  -- unknown_cnpj: o CNPJ não é cliente; no_mail: a filial não tem conta de e-mail com senha;
  -- limited: passou do limite de envios; pending: na fila; sent: e-mail enviado;
  -- failed: o envio não deu certo depois das tentativas; confirmed: a pessoa finalizou pelo link.
  status text NOT NULL CONSTRAINT signup_request_status_check
    CHECK (status IN ('unknown_cnpj', 'no_mail', 'limited', 'pending', 'sent', 'failed', 'confirmed')),
  -- Resumo (SHA-256) do link enviado; o link em si nunca fica guardado.
  token_hash text CONSTRAINT signup_request_token_hash_check CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  token_expires_at timestamptz,
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT signup_request_attempts_check CHECK (attempts BETWEEN 0 AND 100),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error text CONSTRAINT signup_request_error_check CHECK (length(last_error) <= 300),
  sent_at timestamptz,
  confirmed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT signup_request_branch_check CHECK ((branch_id IS NULL) = (economic_group_id IS NULL)),
  CONSTRAINT signup_request_client_check CHECK ((status = 'unknown_cnpj') = (branch_id IS NULL)),
  CONSTRAINT signup_request_token_check CHECK ((token_hash IS NULL) = (token_expires_at IS NULL)),
  CONSTRAINT signup_request_sent_check CHECK (status NOT IN ('sent', 'confirmed') OR (sent_at IS NOT NULL AND token_hash IS NOT NULL)),
  CONSTRAINT signup_request_confirmed_check CHECK ((status = 'confirmed') = (confirmed_at IS NOT NULL))
);
CREATE INDEX signup_request_created_idx ON signup_request (created_at DESC);
CREATE INDEX signup_request_pending_idx ON signup_request (next_attempt_at) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX signup_request_repeat_idx ON signup_request (cnpj, email, created_at DESC);
CREATE INDEX signup_request_branch_id_idx ON signup_request (branch_id, created_at DESC);
CREATE INDEX signup_request_economic_group_id_idx ON signup_request (economic_group_id);
CREATE UNIQUE INDEX signup_request_token_key ON signup_request (token_hash) WHERE token_hash IS NOT NULL;
CALL app.apply_table_standard('public.signup_request');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON signup_request
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'cnpj', 'email', 'name', 'whatsapp', 'economic_group_id', 'branch_id', 'created_at');
-- A aplicação lê e grava só pelas funções abaixo.
CREATE POLICY signup_request_select ON signup_request FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_signup_request WITH (security_invoker = true) AS SELECT * FROM signup_request WHERE deleted_at IS NULL;
GRANT SELECT ON signup_request, v_signup_request TO farmaerp_app;

-- Registra o cadastro. Não devolve nada: quem chama não fica sabendo se o CNPJ é cliente.
CREATE FUNCTION app.signup_request(p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_cnpj text;
  v_email text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_data ->> 'email', '')));
  v_name text := pg_catalog.regexp_replace(pg_catalog.btrim(COALESCE(p_data ->> 'name', '')), '\s+', ' ', 'g');
  v_whatsapp text := pg_catalog.regexp_replace(COALESCE(p_data ->> 'whatsapp', ''), '[^0-9]', '', 'g');
  v_branch public.branch;
  v_group uuid;
  v_status text;
BEGIN
  v_cnpj := app.require_valid_cnpj(p_data ->> 'cnpj');
  IF pg_catalog.length(v_email) > 254 OR v_email !~ '^[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}$' THEN
    RAISE EXCEPTION 'Informe um e-mail válido.' USING ERRCODE = 'FA240';
  END IF;
  -- Só letras, espaço, ponto, apóstrofo e hífen: o nome vai no e-mail que sai da conta da loja, e
  -- não pode servir para alguém escrever um recado ou um endereço nele.
  IF pg_catalog.length(v_name) NOT BETWEEN 2 AND 120 OR v_name !~ '^[[:alpha:]][[:alpha:] .''-]*$' THEN
    RAISE EXCEPTION 'Informe o seu nome, com 2 a 120 letras.' USING ERRCODE = 'FA241';
  END IF;
  -- Com o código do país (55), fica só o DDD e o número.
  IF pg_catalog.length(v_whatsapp) IN (12, 13) AND pg_catalog.left(v_whatsapp, 2) = '55' THEN
    v_whatsapp := pg_catalog.substr(v_whatsapp, 3);
  END IF;
  IF v_whatsapp !~ '^[1-9][0-9]{9,10}$' THEN
    RAISE EXCEPTION 'Informe o WhatsApp com DDD, só os números.' USING ERRCODE = 'FA242';
  END IF;

  -- O mesmo pedido de novo em seguida (duplo clique, insistência): o primeiro basta.
  IF EXISTS (
    SELECT 1 FROM public.signup_request r
     WHERE r.cnpj = v_cnpj AND r.email = v_email AND r.deleted_at IS NULL
       AND r.created_at > pg_catalog.now() - interval '10 minutes'
  ) THEN
    RETURN;
  END IF;

  SELECT b.* INTO v_branch FROM public.branch b WHERE b.cnpj = v_cnpj AND b.deleted_at IS NULL;
  IF v_branch.id IS NULL THEN
    v_status := 'unknown_cnpj';
  ELSE
    SELECT c.economic_group_id INTO v_group FROM public.company c WHERE c.id = v_branch.company_id;
    IF NOT EXISTS (
      SELECT 1 FROM public.branch_mail_account a
       WHERE a.branch_id = v_branch.id AND a.deleted_at IS NULL AND a.encrypted_password IS NOT NULL
    ) THEN
      v_status := 'no_mail';
    ELSIF (
      SELECT pg_catalog.count(*) FROM public.signup_request r
       WHERE r.branch_id = v_branch.id AND r.deleted_at IS NULL AND r.status IN ('pending', 'sent', 'confirmed', 'failed')
         AND r.created_at > pg_catalog.now() - interval '1 hour'
    ) >= 20 THEN
      v_status := 'limited';
    ELSE
      v_status := 'pending';
    END IF;
  END IF;

  INSERT INTO public.signup_request (cnpj, email, name, whatsapp, economic_group_id, branch_id, status)
  VALUES (v_cnpj, v_email, v_name, v_whatsapp, v_group, v_branch.id, v_status);
END;
$$;

-- Cadastros da vez para a rotina de e-mail (filiais com a conta funcionando). Cada um ganha um link
-- novo: o link vai só na resposta, para o e-mail; aqui fica o resumo e a validade de 48 horas.
CREATE FUNCTION app.signup_email_claim(p_limit integer)
RETURNS TABLE (
  id uuid, branch_id uuid, to_address text, person_name text, company_name text, token text,
  from_address text, smtp_host text, smtp_port integer, encrypted_password bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  RETURN QUERY
    WITH due AS (
      SELECT r.id,
             pg_catalog.replace(pg_catalog.gen_random_uuid()::text || pg_catalog.gen_random_uuid()::text, '-', '') AS token
        FROM public.signup_request r
        JOIN public.branch_mail_account a ON a.branch_id = r.branch_id AND a.deleted_at IS NULL AND a.encrypted_password IS NOT NULL
                                          AND (a.auth_failed_at IS NULL OR a.auth_failed_at < pg_catalog.now() - interval '6 hours')
       WHERE r.status = 'pending' AND r.next_attempt_at <= pg_catalog.now() AND r.deleted_at IS NULL
       ORDER BY r.next_attempt_at, r.id
       LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100)
       FOR UPDATE OF r SKIP LOCKED
    ), claimed AS (
      UPDATE public.signup_request r
         SET attempts = r.attempts + 1,
             next_attempt_at = pg_catalog.now() + pg_catalog.make_interval(mins => LEAST(10 * (r.attempts + 1), 240)),
             token_hash = pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(due.token, 'UTF8')), 'hex'),
             token_expires_at = pg_catalog.now() + interval '48 hours'
        FROM due WHERE r.id = due.id
      RETURNING r.id, r.branch_id, r.email, r.name, due.token
    )
    SELECT cl.id, cl.branch_id, cl.email, cl.name, COALESCE(NULLIF(co.trade_name, ''), NULLIF(co.legal_name, ''), b.name), cl.token,
           a.address, a.smtp_host, a.smtp_port, a.encrypted_password
      FROM claimed cl
      JOIN public.branch b ON b.id = cl.branch_id
      JOIN public.company co ON co.id = b.company_id
      JOIN public.branch_mail_account a ON a.branch_id = cl.branch_id AND a.deleted_at IS NULL;
END;
$$;

-- Resultado do envio. Até 5 tentativas; depois fica como não enviado.
CREATE FUNCTION app.signup_email_result(p_id uuid, p_ok boolean, p_error text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.signup_request;
BEGIN
  PERFORM app.require_mail_worker();
  SELECT * INTO v_row FROM public.signup_request r WHERE r.id = p_id AND r.deleted_at IS NULL FOR UPDATE;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('signup_request %s.', p_id);
  END IF;
  IF v_row.status <> 'pending' THEN
    RETURN v_row.status;
  END IF;
  IF NOT COALESCE(p_ok, false) THEN
    UPDATE public.signup_request r
       SET last_error = pg_catalog.left(NULLIF(pg_catalog.btrim(p_error), ''), 300),
           status = CASE WHEN r.attempts >= 5 THEN 'failed' ELSE 'pending' END
     WHERE r.id = v_row.id;
    RETURN CASE WHEN v_row.attempts >= 5 THEN 'failed' ELSE 'pending' END;
  END IF;
  UPDATE public.signup_request r SET status = 'sent', sent_at = pg_catalog.now(), last_error = NULL WHERE r.id = v_row.id;
  RETURN 'sent';
END;
$$;

-- A pessoa abriu o link e finalizou. Repetir o mesmo link dentro da validade dá o mesmo resultado
-- (o cadastro não dá acesso a nada). Link desconhecido ou vencido: FA243.
CREATE FUNCTION app.signup_confirm(p_token text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.signup_request;
BEGIN
  IF COALESCE(p_token, '') !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Este link de cadastro não vale mais.' USING ERRCODE = 'FA243';
  END IF;
  SELECT * INTO v_row FROM public.signup_request r
   WHERE r.token_hash = pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p_token, 'UTF8')), 'hex')
     AND r.deleted_at IS NULL AND r.status IN ('sent', 'confirmed') AND r.token_expires_at > pg_catalog.now()
   FOR UPDATE;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'Este link de cadastro não vale mais.' USING ERRCODE = 'FA243';
  END IF;
  IF v_row.status = 'sent' THEN
    UPDATE public.signup_request r SET status = 'confirmed', confirmed_at = pg_catalog.now() WHERE r.id = v_row.id;
  END IF;
  RETURN pg_catalog.jsonb_build_object('name', pg_catalog.split_part(v_row.name, ' ', 1));
END;
$$;

-- Lista para o administrador da plataforma, do mais novo para o mais antigo.
CREATE FUNCTION app.list_signup_requests(p_limit integer DEFAULT 200)
RETURNS TABLE (
  id uuid, cnpj text, name text, email text, whatsapp text, status text, client_name text, branch_name text,
  last_error text, created_at timestamptz, sent_at timestamptz, confirmed_at timestamptz
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  RETURN QUERY
    SELECT r.id, r.cnpj::text, r.name, r.email, r.whatsapp, r.status, g.name, b.name,
           r.last_error, r.created_at, r.sent_at, r.confirmed_at
      FROM public.signup_request r
      LEFT JOIN public.economic_group g ON g.id = r.economic_group_id
      LEFT JOIN public.branch b ON b.id = r.branch_id
     WHERE r.deleted_at IS NULL
     ORDER BY r.created_at DESC, r.id DESC
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000);
END;
$$;

-- Senha recusada no envio: a conta para e o envio que estava saindo (carta de correção, compra do
-- cliente ou cadastro) não perde a tentativa; sai assim que a senha voltar a funcionar.
CREATE OR REPLACE FUNCTION app.mail_auth_failed(p_branch_id uuid, p_email_id uuid DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  UPDATE public.branch_mail_account
     SET auth_failed_at = pg_catalog.now(), inbox_last_code = 'FA625',
         inbox_next_at = GREATEST(inbox_next_at, pg_catalog.now() + interval '6 hours')
   WHERE branch_id = p_branch_id AND deleted_at IS NULL;
  UPDATE public.purchase_correction_email
     SET attempts = GREATEST(attempts - 1, 0), next_attempt_at = pg_catalog.now(),
         last_error = 'O servidor de e-mail da filial recusou o usuário ou a senha'
   WHERE id = p_email_id AND status = 'pending';
  UPDATE public.sale_email
     SET attempts = GREATEST(attempts - 1, 0), next_attempt_at = pg_catalog.now(),
         last_error = 'O servidor de e-mail da filial recusou o usuário ou a senha'
   WHERE id = p_email_id AND status = 'pending';
  UPDATE public.signup_request
     SET attempts = GREATEST(attempts - 1, 0), next_attempt_at = pg_catalog.now(),
         last_error = 'O servidor de e-mail da filial recusou o usuário ou a senha'
   WHERE id = p_email_id AND status = 'pending';
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.signup_request(jsonb),
  app.signup_email_claim(integer),
  app.signup_email_result(uuid, boolean, text),
  app.signup_confirm(text),
  app.list_signup_requests(integer)
TO farmaerp_app;
