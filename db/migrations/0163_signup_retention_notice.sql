-- Up Migration

-- Cadastro da tela de entrada, parte 2:
--
-- 1. Retenção (LGPD): 90 dias depois do cadastro, o nome, o e-mail e o WhatsApp são apagados. A linha
--    continua (o projeto não apaga registros): ficam o CNPJ, as datas e a situação.
-- 2. Aviso de cadastro novo ao administrador da plataforma:
--    - na retaguarda: cada administrador tem a marca de até quando já viu (signups_seen_at); o menu e
--      a aba Cadastros mostram quantos chegaram depois;
--    - por e-mail: pela conta de e-mail da filial do CNPJ (o Suri não tem remetente próprio), então
--      só para cadastros que entram na fila de envio. O aviso junta os cadastros da filial num e-mail
--      só e não leva os dados de quem se cadastrou: a cópia fica na caixa de saída da loja.

ALTER TABLE signup_request
  ALTER COLUMN name DROP NOT NULL,
  ALTER COLUMN email DROP NOT NULL,
  ALTER COLUMN whatsapp DROP NOT NULL,
  ADD COLUMN anonymized_at timestamptz,
  -- none: sem aviso por e-mail; pending: na fila; sent: enviado; failed: não enviado depois das tentativas.
  ADD COLUMN notice_status text NOT NULL DEFAULT 'none'
    CONSTRAINT signup_request_notice_status_check CHECK (notice_status IN ('none', 'pending', 'sent', 'failed')),
  ADD COLUMN notice_attempts integer NOT NULL DEFAULT 0
    CONSTRAINT signup_request_notice_attempts_check CHECK (notice_attempts BETWEEN 0 AND 100),
  ADD COLUMN notice_next_attempt_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN notice_error text CONSTRAINT signup_request_notice_error_check CHECK (length(notice_error) <= 300),
  ADD COLUMN notice_sent_at timestamptz,
  -- Com os dados pessoais ou sem nenhum deles (e sem o resumo do link).
  ADD CONSTRAINT signup_request_anonymized_check CHECK (
    (anonymized_at IS NULL AND name IS NOT NULL AND email IS NOT NULL AND whatsapp IS NOT NULL)
    OR (anonymized_at IS NOT NULL AND name IS NULL AND email IS NULL AND whatsapp IS NULL AND token_hash IS NULL)),
  ADD CONSTRAINT signup_request_notice_sent_check CHECK ((notice_status = 'sent') = (notice_sent_at IS NOT NULL)),
  DROP CONSTRAINT signup_request_sent_check,
  ADD CONSTRAINT signup_request_sent_check CHECK (
    status NOT IN ('sent', 'confirmed') OR (sent_at IS NOT NULL AND (token_hash IS NOT NULL OR anonymized_at IS NOT NULL)));
CREATE INDEX signup_request_notice_idx ON signup_request (notice_next_attempt_at) WHERE notice_status = 'pending' AND deleted_at IS NULL;
CREATE INDEX signup_request_retention_idx ON signup_request (created_at) WHERE anonymized_at IS NULL;

-- O CNPJ, a filial e a data não mudam. O nome, o e-mail e o WhatsApp também não: só podem ser
-- apagados, os três juntos, quando a retenção marca a linha (anonymized_at), e isso não volta.
DROP TRIGGER block_immutable_columns ON signup_request;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON signup_request
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('cnpj', 'economic_group_id', 'branch_id', 'created_at');
CREATE FUNCTION app.block_signup_personal_data() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.anonymized_at IS NOT NULL AND NEW.anonymized_at IS DISTINCT FROM OLD.anonymized_at THEN
    RAISE EXCEPTION 'Este dado não pode ser alterado depois do cadastro.'
      USING ERRCODE = 'FA104', DETAIL = pg_catalog.format('Retenção desfeita em signup_request %s.', OLD.id);
  END IF;
  IF (NEW.name, NEW.email, NEW.whatsapp) IS DISTINCT FROM (OLD.name, OLD.email, OLD.whatsapp)
     AND NOT (OLD.anonymized_at IS NULL AND NEW.anonymized_at IS NOT NULL
              AND NEW.name IS NULL AND NEW.email IS NULL AND NEW.whatsapp IS NULL) THEN
    RAISE EXCEPTION 'Este dado não pode ser alterado depois do cadastro.'
      USING ERRCODE = 'FA104', DETAIL = pg_catalog.format('Dados pessoais de signup_request %s.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER block_signup_personal_data BEFORE UPDATE ON signup_request
  FOR EACH ROW EXECUTE FUNCTION app.block_signup_personal_data();

-- Até quando cada administrador da plataforma já viu os cadastros.
ALTER TABLE platform_admin ADD COLUMN signups_seen_at timestamptz;

-- O pedido de cadastro, agora marcando o aviso por e-mail.
CREATE OR REPLACE FUNCTION app.signup_request(p_data jsonb) RETURNS void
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

  -- O aviso por e-mail ao administrador da plataforma sai pela mesma conta da filial: só quando o
  -- cadastro entra na fila de envio.
  INSERT INTO public.signup_request (cnpj, email, name, whatsapp, economic_group_id, branch_id, status, notice_status)
  VALUES (v_cnpj, v_email, v_name, v_whatsapp, v_group, v_branch.id, v_status,
          CASE WHEN v_status = 'pending' THEN 'pending' ELSE 'none' END);
END;
$$;

-- Retenção: apaga o nome, o e-mail e o WhatsApp (e o resumo do link) dos cadastros com mais de 90
-- dias. O que ainda esperava envio deixa de esperar: sem o endereço, não há para onde mandar.
-- Roda na rotina de e-mail, de hora em hora. Devolve quantos cadastros perderam os dados.
CREATE FUNCTION app.signup_purge() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count integer;
BEGIN
  PERFORM app.require_mail_worker();
  UPDATE public.signup_request r
     SET name = NULL, email = NULL, whatsapp = NULL, token_hash = NULL, token_expires_at = NULL,
         anonymized_at = pg_catalog.now(), last_error = NULL, notice_error = NULL,
         status = CASE WHEN r.status = 'pending' THEN 'failed' ELSE r.status END,
         notice_status = CASE WHEN r.notice_status = 'pending' THEN 'none' ELSE r.notice_status END
   WHERE r.anonymized_at IS NULL AND r.created_at < pg_catalog.now() - interval '90 days';
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- Avisos da vez para a rotina de e-mail: um por filial, com a quantidade de cadastros novos e os
-- endereços dos administradores da plataforma. Sem nenhum administrador com e-mail, não há aviso.
CREATE FUNCTION app.signup_notice_claim(p_limit integer)
RETURNS TABLE (
  ids uuid[], branch_id uuid, total integer, company_name text, branch_name text, cnpj text, recipients text[],
  from_address text, smtp_host text, smtp_port integer, encrypted_password bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_recipients text[];
BEGIN
  PERFORM app.require_mail_worker();
  SELECT pg_catalog.array_agg(DISTINCT u.email ORDER BY u.email) INTO v_recipients
    FROM public.platform_admin p
    JOIN public.user_account u ON u.id = p.user_id AND u.deleted_at IS NULL AND u.is_active AND u.email IS NOT NULL
   WHERE p.deleted_at IS NULL;
  IF v_recipients IS NULL THEN
    UPDATE public.signup_request r SET notice_status = 'none' WHERE r.notice_status = 'pending' AND r.deleted_at IS NULL;
    RETURN;
  END IF;
  RETURN QUERY
    WITH due AS (
      SELECT r.id FROM public.signup_request r
        JOIN public.branch_mail_account a ON a.branch_id = r.branch_id AND a.deleted_at IS NULL AND a.encrypted_password IS NOT NULL
                                          AND (a.auth_failed_at IS NULL OR a.auth_failed_at < pg_catalog.now() - interval '6 hours')
       WHERE r.notice_status = 'pending' AND r.notice_next_attempt_at <= pg_catalog.now() AND r.deleted_at IS NULL
       ORDER BY r.notice_next_attempt_at, r.id
       LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000)
       FOR UPDATE OF r SKIP LOCKED
    ), claimed AS (
      UPDATE public.signup_request r
         SET notice_attempts = r.notice_attempts + 1,
             notice_next_attempt_at = pg_catalog.now() + pg_catalog.make_interval(mins => LEAST(10 * (r.notice_attempts + 1), 240))
        FROM due WHERE r.id = due.id
      RETURNING r.id, r.branch_id
    ), grouped AS (
      SELECT pg_catalog.array_agg(cl.id ORDER BY cl.id) AS ids, cl.branch_id, pg_catalog.count(*)::integer AS total
        FROM claimed cl GROUP BY cl.branch_id
    )
    SELECT g.ids, g.branch_id, g.total, COALESCE(NULLIF(co.trade_name, ''), NULLIF(co.legal_name, ''), b.name), b.name, b.cnpj::text,
           v_recipients, a.address, a.smtp_host, a.smtp_port, a.encrypted_password
      FROM grouped g
      JOIN public.branch b ON b.id = g.branch_id
      JOIN public.company co ON co.id = b.company_id
      JOIN public.branch_mail_account a ON a.branch_id = g.branch_id AND a.deleted_at IS NULL;
END;
$$;

-- Resultado do aviso de um grupo de cadastros. Até 5 tentativas.
CREATE FUNCTION app.signup_notice_result(p_ids uuid[], p_ok boolean, p_error text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  IF COALESCE(p_ok, false) THEN
    UPDATE public.signup_request r
       SET notice_status = 'sent', notice_sent_at = pg_catalog.now(), notice_error = NULL
     WHERE r.id = ANY (p_ids) AND r.notice_status = 'pending' AND r.deleted_at IS NULL;
  ELSE
    UPDATE public.signup_request r
       SET notice_error = pg_catalog.left(NULLIF(pg_catalog.btrim(p_error), ''), 300),
           notice_status = CASE WHEN r.notice_attempts >= 5 THEN 'failed' ELSE 'pending' END
     WHERE r.id = ANY (p_ids) AND r.notice_status = 'pending' AND r.deleted_at IS NULL;
  END IF;
END;
$$;

-- Senha da conta recusada ao mandar o aviso: a conta para e os avisos não perdem a tentativa.
CREATE FUNCTION app.signup_notice_auth_failed(p_branch_id uuid, p_ids uuid[]) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  PERFORM app.mail_auth_failed(p_branch_id, NULL);
  UPDATE public.signup_request r
     SET notice_attempts = GREATEST(r.notice_attempts - 1, 0), notice_next_attempt_at = pg_catalog.now(),
         notice_error = 'O servidor de e-mail da filial recusou o usuário ou a senha'
   WHERE r.id = ANY (p_ids) AND r.branch_id = p_branch_id AND r.notice_status = 'pending';
END;
$$;

-- Quantos cadastros chegaram depois da última vez que este administrador abriu a lista.
CREATE FUNCTION app.signup_unseen_count() RETURNS integer
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  RETURN (
    SELECT pg_catalog.count(*)::integer FROM public.signup_request r
     WHERE r.deleted_at IS NULL
       AND r.created_at > COALESCE((
             SELECT p.signups_seen_at FROM public.platform_admin p
              WHERE p.user_id = app.current_user_id() AND p.deleted_at IS NULL), '-infinity'::timestamptz));
END;
$$;

-- Este administrador abriu a lista: o que existe até agora está visto.
CREATE FUNCTION app.mark_signups_seen() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  UPDATE public.platform_admin p SET signups_seen_at = pg_catalog.now()
   WHERE p.user_id = app.current_user_id() AND p.deleted_at IS NULL;
END;
$$;

-- Lista para o administrador da plataforma: agora diz quais são novos para ele e quais já perderam
-- os dados pessoais pela retenção.
DROP FUNCTION app.list_signup_requests(integer);
CREATE FUNCTION app.list_signup_requests(p_limit integer DEFAULT 200)
RETURNS TABLE (
  id uuid, cnpj text, name text, email text, whatsapp text, status text, client_name text, branch_name text,
  last_error text, created_at timestamptz, sent_at timestamptz, confirmed_at timestamptz,
  anonymized_at timestamptz, is_new boolean
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seen timestamptz;
BEGIN
  PERFORM app.require_platform_admin();
  SELECT COALESCE(p.signups_seen_at, '-infinity'::timestamptz) INTO v_seen
    FROM public.platform_admin p WHERE p.user_id = app.current_user_id() AND p.deleted_at IS NULL;
  RETURN QUERY
    SELECT r.id, r.cnpj::text, r.name, r.email, r.whatsapp, r.status, g.name, b.name,
           r.last_error, r.created_at, r.sent_at, r.confirmed_at, r.anonymized_at, r.created_at > v_seen
      FROM public.signup_request r
      LEFT JOIN public.economic_group g ON g.id = r.economic_group_id
      LEFT JOIN public.branch b ON b.id = r.branch_id
     WHERE r.deleted_at IS NULL
     ORDER BY r.created_at DESC, r.id DESC
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.signup_purge(),
  app.signup_notice_claim(integer),
  app.signup_notice_result(uuid[], boolean, text),
  app.signup_notice_auth_failed(uuid, uuid[]),
  app.signup_unseen_count(),
  app.mark_signups_seen(),
  app.list_signup_requests(integer)
TO farmaerp_app;
