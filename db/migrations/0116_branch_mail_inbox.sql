-- Up Migration

-- E-mail da filial (parte 3c): a rotina de e-mail lê a caixa de entrada da conta da filial (quando
-- "baixar XML das notas" está ligado) e importa os XML de NF-e anexados, soltos ou dentro de
-- arquivos compactados. Só entra nota destinada à própria filial; a de outra filial fica registrada
-- como ignorada. A mensagem de onde saiu uma nota é marcada como lida; as outras ficam como estão.
--
-- O ponto da leitura é o UID da mensagem na caixa (com o UIDVALIDITY dela): a rotina não depende de
-- "não lida". Na primeira leitura, ou quando a caixa muda, olha só os últimos 30 dias.
--
-- Senha recusada pelo servidor: a conta para (leitura e envio) por 6 horas ou até a senha ser
-- trocada ou o teste de conexão funcionar. Assim uma senha errada não gasta as tentativas de cada
-- pedido de carta de correção.

ALTER TABLE branch_mail_account
  ADD COLUMN inbox_uid_validity text CONSTRAINT branch_mail_account_inbox_uid_validity_check CHECK (inbox_uid_validity ~ '^[0-9]{1,20}$'),
  ADD COLUMN inbox_last_uid bigint NOT NULL DEFAULT 0 CONSTRAINT branch_mail_account_inbox_last_uid_check CHECK (inbox_last_uid >= 0),
  ADD COLUMN inbox_next_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN inbox_locked_until timestamptz,
  ADD COLUMN inbox_last_run_at timestamptz,
  ADD COLUMN inbox_last_code text CONSTRAINT branch_mail_account_inbox_last_code_check CHECK (inbox_last_code ~ '^FA[0-9]{3}$'),
  ADD COLUMN auth_failed_at timestamptz;

-- Mudou a caixa (endereço ou servidor de leitura): a leitura recomeça. Nova senha ou teste que
-- funcionou: a pausa por senha recusada acaba. Ligou a leitura: lê na próxima rodada.
CREATE FUNCTION app.branch_mail_account_inbox_reset() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.address IS DISTINCT FROM OLD.address OR NEW.imap_host IS DISTINCT FROM OLD.imap_host
     OR NEW.imap_port IS DISTINCT FROM OLD.imap_port THEN
    NEW.inbox_uid_validity := NULL;
    NEW.inbox_last_uid := 0;
    NEW.auth_failed_at := NULL;
    NEW.inbox_last_code := NULL;
    NEW.inbox_next_at := pg_catalog.now();
  END IF;
  IF NEW.encrypted_password IS DISTINCT FROM OLD.encrypted_password
     OR (NEW.last_test_ok AND NEW.last_test_at IS DISTINCT FROM OLD.last_test_at) THEN
    NEW.auth_failed_at := NULL;
    NEW.inbox_last_code := NULL;
    NEW.inbox_next_at := pg_catalog.now();
  END IF;
  IF NEW.fetch_invoices AND NOT OLD.fetch_invoices THEN
    NEW.inbox_next_at := pg_catalog.now();
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER branch_mail_account_inbox_reset BEFORE UPDATE ON branch_mail_account
  FOR EACH ROW EXECUTE FUNCTION app.branch_mail_account_inbox_reset();

-- Uma linha por mensagem com XML (ou com problema) lida da caixa da filial.
CREATE TABLE branch_mail_message (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  account_id uuid NOT NULL REFERENCES branch_mail_account (id),
  uid_validity text NOT NULL CONSTRAINT branch_mail_message_uid_validity_check CHECK (uid_validity ~ '^[0-9]{1,20}$'),
  uid bigint NOT NULL CONSTRAINT branch_mail_message_uid_check CHECK (uid > 0),
  received_at timestamptz,
  -- imported: entrou nota nova; duplicate: as notas já estavam no sistema; ignored: o XML não é
  -- nota de compra desta filial; problem: não deu para ler.
  outcome text NOT NULL CONSTRAINT branch_mail_message_outcome_check CHECK (outcome IN ('imported', 'duplicate', 'ignored', 'problem')),
  xml_count smallint NOT NULL DEFAULT 0 CONSTRAINT branch_mail_message_xml_count_check CHECK (xml_count BETWEEN 0 AND 1000),
  imported_count smallint NOT NULL DEFAULT 0 CONSTRAINT branch_mail_message_imported_count_check CHECK (imported_count BETWEEN 0 AND xml_count),
  invoice_ids uuid[] NOT NULL DEFAULT '{}' CONSTRAINT branch_mail_message_invoice_ids_check CHECK (pg_catalog.cardinality(invoice_ids) <= 1000),
  -- Motivo (código do catálogo) da nota ignorada ou do problema.
  reason_code text CONSTRAINT branch_mail_message_reason_code_check CHECK (reason_code ~ '^FA[0-9]{3}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT branch_mail_message_outcome_count_check CHECK ((outcome = 'imported') = (imported_count > 0))
);
CREATE UNIQUE INDEX branch_mail_message_uid_key ON branch_mail_message (account_id, uid_validity, uid) WHERE deleted_at IS NULL;
CREATE INDEX branch_mail_message_economic_group_id_idx ON branch_mail_message (economic_group_id);
CREATE INDEX branch_mail_message_branch_id_idx ON branch_mail_message (branch_id, created_at DESC);
CALL app.apply_table_standard('public.branch_mail_message');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON branch_mail_message
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'account_id', 'uid_validity', 'uid', 'received_at', 'outcome', 'xml_count',
    'imported_count', 'invoice_ids', 'reason_code');
CREATE POLICY branch_mail_message_select ON branch_mail_message FOR SELECT TO farmaerp_app
  USING (branch_id = ANY (app.allowed_branch_ids()) AND app.has_permission('mail.manage', branch_id));
CREATE VIEW v_branch_mail_message WITH (security_invoker = true) AS SELECT * FROM branch_mail_message WHERE deleted_at IS NULL;
GRANT SELECT ON branch_mail_message, v_branch_mail_message TO farmaerp_app;

-- Contas com a leitura ligada e na hora de ler. Reserva cada uma por 10 minutos.
CREATE FUNCTION app.mail_claim_inboxes(p_limit integer DEFAULT 5)
RETURNS TABLE (
  account_id uuid, branch_id uuid, address text, imap_host text, imap_port integer, encrypted_password bytea,
  uid_validity text, last_uid bigint
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  RETURN QUERY
    WITH due AS (
      SELECT a.id FROM public.branch_mail_account a
        JOIN public.branch b ON b.id = a.branch_id AND b.deleted_at IS NULL
       WHERE a.deleted_at IS NULL AND a.fetch_invoices AND a.encrypted_password IS NOT NULL
         AND a.inbox_next_at <= pg_catalog.now()
         AND (a.inbox_locked_until IS NULL OR a.inbox_locked_until < pg_catalog.now())
       ORDER BY a.inbox_next_at, a.id
       LIMIT LEAST(GREATEST(COALESCE(p_limit, 5), 1), 20)
       FOR UPDATE OF a SKIP LOCKED
    ), claimed AS (
      UPDATE public.branch_mail_account a SET inbox_locked_until = pg_catalog.now() + interval '10 minutes'
        FROM due WHERE a.id = due.id
      RETURNING a.id, a.branch_id, a.address, a.imap_host, a.imap_port, a.encrypted_password, a.inbox_uid_validity, a.inbox_last_uid
    )
    SELECT * FROM claimed;
END;
$$;

-- Onde a leitura parou: avança a cada mensagem tratada. Caixa nova (outro UIDVALIDITY) recomeça.
CREATE FUNCTION app.mail_inbox_cursor(p_account_id uuid, p_uid_validity text, p_last_uid bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  IF p_uid_validity IS NULL OR p_uid_validity !~ '^[0-9]{1,20}$' OR p_last_uid IS NULL OR p_last_uid < 0 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Posição da caixa de e-mail.';
  END IF;
  UPDATE public.branch_mail_account
     SET inbox_uid_validity = p_uid_validity,
         inbox_last_uid = CASE WHEN inbox_uid_validity IS DISTINCT FROM p_uid_validity THEN p_last_uid
                               ELSE GREATEST(inbox_last_uid, p_last_uid) END
   WHERE id = p_account_id AND deleted_at IS NULL;
END;
$$;

-- Fim da leitura da conta. Senha recusada (FA625): para a conta por 6 horas, também para o envio.
-- Outro erro ou nenhum: lê de novo em 15 minutos.
CREATE FUNCTION app.mail_finish_inbox(p_account_id uuid, p_code text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  IF p_code IS NOT NULL AND p_code !~ '^FA[0-9]{3}$' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Código do fim da leitura.';
  END IF;
  UPDATE public.branch_mail_account
     SET inbox_locked_until = NULL,
         inbox_last_run_at = pg_catalog.now(),
         inbox_last_code = p_code,
         auth_failed_at = CASE WHEN p_code = 'FA625' THEN pg_catalog.now() ELSE NULL END,
         inbox_next_at = pg_catalog.now() + CASE WHEN p_code = 'FA625' THEN interval '6 hours' ELSE interval '15 minutes' END
   WHERE id = p_account_id AND deleted_at IS NULL;
END;
$$;

-- Senha recusada no envio: a conta para como na leitura, e o pedido de carta de correção que
-- estava saindo não perde a tentativa: sai assim que a senha voltar a funcionar.
CREATE FUNCTION app.mail_auth_failed(p_branch_id uuid, p_email_id uuid DEFAULT NULL) RETURNS void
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
END;
$$;

-- Nota que veio no e-mail da filial. Só entra a destinada à própria filial; a regra do ambiente de
-- teste é a da importação do arquivo. Nota que já estava no sistema ganha a chegada pelo e-mail.
CREATE FUNCTION app.mail_import_invoice(
  p_account_id uuid, p_data jsonb, p_xml text, p_sha256 text, p_accepts_test boolean
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  account public.branch_mail_account;
  target_branch public.branch;
  existing_id uuid;
  new_invoice_id uuid;
  summary_id uuid;
BEGIN
  PERFORM app.require_mail_worker();
  SELECT * INTO account FROM public.branch_mail_account a WHERE a.id = p_account_id AND a.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch_mail_account %s.', p_account_id);
  END IF;
  target_branch := app.invoice_branch(account.economic_group_id, p_data ->> 'destCnpj');
  IF target_branch.id <> account.branch_id THEN
    RAISE EXCEPTION 'Esta nota é de outra filial da rede.'
      USING ERRCODE = 'FA649', DETAIL = pg_catalog.format('Nota da filial %s no e-mail da filial %s.', target_branch.id, account.branch_id);
  END IF;
  IF (p_data ->> 'environment')::smallint = 2 AND NOT p_accepts_test THEN
    RAISE EXCEPTION 'Esta nota é do ambiente de teste da Sefaz.'
      USING ERRCODE = 'FA928', DETAIL = pg_catalog.format('Filial %s.', target_branch.id);
  END IF;
  SELECT i.id INTO existing_id FROM public.purchase_invoice i
   WHERE i.economic_group_id = account.economic_group_id AND i.access_key = p_data ->> 'accessKey' AND i.deleted_at IS NULL;
  IF FOUND THEN
    PERFORM app.record_invoice_arrival(existing_id, 'email');
    RETURN pg_catalog.jsonb_build_object('id', existing_id, 'duplicate', true);
  END IF;
  new_invoice_id := app.store_purchase_invoice(
    account.economic_group_id, target_branch, p_data, p_xml, p_sha256, 'email', NOT p_accepts_test);
  SELECT s.id INTO summary_id FROM public.purchase_invoice_summary s
   WHERE s.economic_group_id = account.economic_group_id AND s.access_key = p_data ->> 'accessKey' AND s.deleted_at IS NULL
   ORDER BY s.id DESC LIMIT 1;
  IF FOUND THEN
    PERFORM app.apply_invoice_summary(summary_id);
  END IF;
  RETURN pg_catalog.jsonb_build_object('id', new_invoice_id, 'duplicate', false);
END;
$$;

-- O que saiu de uma mensagem. A mesma mensagem não entra duas vezes.
CREATE FUNCTION app.mail_record_message(
  p_account_id uuid, p_uid_validity text, p_uid bigint, p_received_at timestamptz, p_outcome text,
  p_xml_count integer, p_imported_count integer, p_invoice_ids uuid[], p_reason_code text
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  INSERT INTO public.branch_mail_message (
    economic_group_id, branch_id, account_id, uid_validity, uid, received_at, outcome, xml_count, imported_count,
    invoice_ids, reason_code)
  SELECT a.economic_group_id, a.branch_id, a.id, p_uid_validity, p_uid, p_received_at, p_outcome,
         COALESCE(p_xml_count, 0), COALESCE(p_imported_count, 0), COALESCE(p_invoice_ids, '{}'), p_reason_code
    FROM public.branch_mail_account a WHERE a.id = p_account_id AND a.deleted_at IS NULL
  ON CONFLICT (account_id, uid_validity, uid) WHERE deleted_at IS NULL DO NOTHING;
END;
$$;

REVOKE ALL ON FUNCTION app.mail_claim_inboxes(integer), app.mail_inbox_cursor(uuid, text, bigint), app.mail_finish_inbox(uuid, text),
  app.mail_auth_failed(uuid, uuid), app.mail_import_invoice(uuid, jsonb, text, text, boolean),
  app.mail_record_message(uuid, text, bigint, timestamptz, text, integer, integer, uuid[], text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.mail_claim_inboxes(integer), app.mail_inbox_cursor(uuid, text, bigint), app.mail_finish_inbox(uuid, text),
  app.mail_auth_failed(uuid, uuid), app.mail_import_invoice(uuid, jsonb, text, text, boolean),
  app.mail_record_message(uuid, text, bigint, timestamptz, text, integer, integer, uuid[], text) TO farmaerp_app;

-- Os pedidos de carta de correção não saem pela conta parada por senha recusada.
CREATE OR REPLACE FUNCTION app.correction_email_claim(p_limit integer)
RETURNS TABLE (id uuid, branch_id uuid, to_address text, subject text, body text,
               from_address text, smtp_host text, smtp_port integer, encrypted_password bytea)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  RETURN QUERY
    WITH due AS (
      SELECT e.id FROM public.purchase_correction_email e
        JOIN public.purchase_correction c ON c.id = e.correction_id
        JOIN public.branch_mail_account a ON a.branch_id = c.branch_id AND a.deleted_at IS NULL AND a.send_corrections
                                          AND (a.auth_failed_at IS NULL OR a.auth_failed_at < pg_catalog.now() - interval '6 hours')
       WHERE e.status = 'pending' AND e.next_attempt_at <= pg_catalog.now() AND e.deleted_at IS NULL AND c.status = 'open'
       ORDER BY e.next_attempt_at, e.id
       LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100)
       FOR UPDATE OF e SKIP LOCKED
    ), claimed AS (
      UPDATE public.purchase_correction_email e
         SET attempts = e.attempts + 1,
             next_attempt_at = pg_catalog.now() + pg_catalog.make_interval(mins => LEAST(10 * (e.attempts + 1), 240))
        FROM due WHERE e.id = due.id
      RETURNING e.id, e.to_address, e.correction_id
    )
    SELECT cl.id, c.branch_id, cl.to_address,
           pg_catalog.format('Pedido de carta de correção - NF-e %s série %s', i.number, i.series),
           app.purchase_correction_text(cl.correction_id),
           a.address, a.smtp_host, a.smtp_port, a.encrypted_password
      FROM claimed cl
      JOIN public.purchase_correction c ON c.id = cl.correction_id
      JOIN public.purchase_invoice i ON i.id = c.invoice_id
      JOIN public.branch_mail_account a ON a.branch_id = c.branch_id AND a.deleted_at IS NULL;
END;
$$;

-- A tela do e-mail mostra a leitura da caixa e as últimas mensagens lidas.
CREATE OR REPLACE FUNCTION app.branch_mail_accounts() RETURNS jsonb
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
               'last_test_ok', a.last_test_ok, 'last_test_code', a.last_test_code,
               'auth_failed_at', a.auth_failed_at, 'inbox_last_run_at', a.inbox_last_run_at,
               'inbox_last_code', a.inbox_last_code, 'inbox_next_at', a.inbox_next_at) END,
             -- Sem o download da Sefaz ligado, a nota do e-mail não é confirmada e, em produção, não se lança.
             'dfe_enabled', EXISTS (SELECT 1 FROM public.branch_dfe_sync s WHERE s.branch_id = b.id AND s.enabled AND s.deleted_at IS NULL),
             'messages', COALESCE((
               SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                        'id', m.id, 'received_at', m.received_at, 'read_at', m.created_at, 'outcome', m.outcome,
                        'xml_count', m.xml_count, 'imported_count', m.imported_count, 'invoice_ids', m.invoice_ids,
                        'reason_code', m.reason_code)
                        ORDER BY m.created_at DESC, m.id DESC)
                 FROM (SELECT * FROM public.branch_mail_message m0
                        WHERE m0.account_id = a.id AND m0.deleted_at IS NULL
                        ORDER BY m0.created_at DESC, m0.id DESC LIMIT 30) m
             ), '[]'::jsonb),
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
