-- Up Migration

-- E-mail da filial (parte 4a): a compra vai por e-mail ao cliente (o DANFE em PDF e o XML da nota),
-- pela conta de e-mail da filial. Só com o consentimento LGPD novo "purchase_email" (receber as
-- compras por e-mail), que o cliente pode revogar quando quiser.
--
-- A venda entra na fila quando a nota (NFC-e ou NF-e) é autorizada na Sefaz, o cliente tem e-mail
-- e o consentimento, e a filial tem "enviar compras aos clientes" ligado. Na hora de enviar, tudo é
-- conferido de novo: nota cancelada, consentimento revogado ou e-mail apagado não saem. Quem pode
-- reenviar pede um novo envio na tela da venda. O endereço só aparece mascarado.

ALTER TABLE customer_consent_event DROP CONSTRAINT customer_consent_event_purpose_check;
ALTER TABLE customer_consent_event ADD CONSTRAINT customer_consent_event_purpose_check CHECK (purpose IN (
  'marketing', 'facial_recognition', 'cashback', 'purchase_email'
));

CREATE OR REPLACE FUNCTION app.customer_consents(p_customer_id uuid)
RETURNS TABLE (purpose text, granted boolean, channel text, decided_at timestamptz, author text)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT purposes.purpose, latest.granted, latest.channel, latest.created_at, latest.author
    FROM (VALUES ('marketing'), ('facial_recognition'), ('cashback'), ('purchase_email')) AS purposes(purpose)
    LEFT JOIN LATERAL (
      SELECT e.granted, e.channel, e.created_at, u.name AS author
        FROM public.customer_consent_event e
        LEFT JOIN public.user_account u ON u.id = e.updated_by
       WHERE e.customer_id = p_customer_id AND e.purpose = purposes.purpose AND e.deleted_at IS NULL
       ORDER BY e.created_at DESC, e.id DESC LIMIT 1
    ) AS latest ON true
   -- Sem acesso ao cliente, nada aparece.
   WHERE EXISTS (SELECT 1 FROM public.customer c WHERE c.id = p_customer_id)
$$;

-- A decisão mais recente do cliente sobre receber as compras por e-mail.
CREATE FUNCTION app.purchase_email_consent(p_customer_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE((
    SELECT e.granted FROM public.customer_consent_event e
     WHERE e.customer_id = p_customer_id AND e.purpose = 'purchase_email' AND e.deleted_at IS NULL
     ORDER BY e.created_at DESC, e.id DESC LIMIT 1
  ), false)
$$;
REVOKE ALL ON FUNCTION app.purchase_email_consent(uuid) FROM PUBLIC;

-- E-mail para mostrar na tela: a primeira letra e o domínio (j***@gmail.com).
CREATE FUNCTION app.mask_email(p_email text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_email IS NULL OR pg_catalog.strpos(p_email, '@') < 2 THEN NULL
              ELSE pg_catalog.left(p_email, 1) || '***' || pg_catalog.substr(p_email, pg_catalog.strpos(p_email, '@')) END
$$;

INSERT INTO permission (code, module, name) VALUES
  ('sales.email', 'Vendas', 'Reenviar a compra ao cliente por e-mail');

CREATE TABLE sale_email (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  sale_id uuid NOT NULL REFERENCES sale (id),
  fiscal_document_id uuid NOT NULL REFERENCES fiscal_document (id),
  customer_id uuid NOT NULL REFERENCES customer (id),
  -- auto: saiu sozinho com a nota autorizada; manual: reenvio pedido na tela da venda.
  kind text NOT NULL CONSTRAINT sale_email_kind_check CHECK (kind IN ('auto', 'manual')),
  requested_by uuid REFERENCES user_account (id),
  -- skipped: na hora de enviar, a nota estava cancelada, o consentimento revogado ou o e-mail apagado.
  status text NOT NULL DEFAULT 'pending' CONSTRAINT sale_email_status_check CHECK (status IN ('pending', 'sent', 'failed', 'skipped')),
  skip_reason text CONSTRAINT sale_email_skip_reason_check CHECK (skip_reason IN ('canceled', 'no_consent', 'no_email')),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT sale_email_attempts_check CHECK (attempts BETWEEN 0 AND 100),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error text CONSTRAINT sale_email_error_check CHECK (length(last_error) <= 300),
  -- Para onde foi, mascarado (o endereço inteiro fica só no cadastro do cliente).
  sent_to text CONSTRAINT sale_email_sent_to_check CHECK (length(sent_to) <= 254),
  sent_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT sale_email_sent_check CHECK ((status = 'sent') = (sent_at IS NOT NULL AND sent_to IS NOT NULL)),
  CONSTRAINT sale_email_skipped_check CHECK ((status = 'skipped') = (skip_reason IS NOT NULL)),
  CONSTRAINT sale_email_manual_check CHECK ((kind = 'manual') = (requested_by IS NOT NULL))
);
-- Um envio automático por nota.
CREATE UNIQUE INDEX sale_email_auto_key ON sale_email (fiscal_document_id) WHERE kind = 'auto' AND deleted_at IS NULL;
CREATE INDEX sale_email_sale_idx ON sale_email (sale_id, created_at DESC);
CREATE INDEX sale_email_pending_idx ON sale_email (next_attempt_at) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX sale_email_economic_group_id_idx ON sale_email (economic_group_id);
CREATE INDEX sale_email_branch_id_idx ON sale_email (branch_id);
CREATE INDEX sale_email_customer_idx ON sale_email (customer_id);
CALL app.apply_table_standard('public.sale_email');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sale_email
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'sale_id', 'fiscal_document_id', 'customer_id', 'kind', 'requested_by');
CREATE POLICY sale_email_select ON sale_email FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_sale_email WITH (security_invoker = true) AS SELECT * FROM sale_email WHERE deleted_at IS NULL;
GRANT SELECT ON sale_email, v_sale_email TO farmaerp_app;

-- A nota da venda foi autorizada: entra na fila se o cliente quer e a filial envia.
CREATE FUNCTION app.queue_sale_email() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_customer uuid;
BEGIN
  IF NEW.status <> 'authorized' OR NEW.deleted_at IS NOT NULL OR (TG_OP = 'UPDATE' AND OLD.status = 'authorized') THEN
    RETURN NULL;
  END IF;
  SELECT s.customer_id INTO v_customer FROM public.sale s WHERE s.id = NEW.sale_id AND s.deleted_at IS NULL;
  IF v_customer IS NULL
     OR NOT app.purchase_email_consent(v_customer)
     OR NOT EXISTS (SELECT 1 FROM public.customer c WHERE c.id = v_customer AND c.email IS NOT NULL AND c.deleted_at IS NULL)
     OR NOT EXISTS (
       SELECT 1 FROM public.branch_mail_account a
        WHERE a.branch_id = NEW.branch_id AND a.deleted_at IS NULL AND a.send_purchases)
  THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.sale_email (economic_group_id, branch_id, sale_id, fiscal_document_id, customer_id, kind)
  VALUES (NEW.economic_group_id, NEW.branch_id, NEW.sale_id, NEW.id, v_customer, 'auto')
  ON CONFLICT (fiscal_document_id) WHERE kind = 'auto' AND deleted_at IS NULL DO NOTHING;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.queue_sale_email() FROM PUBLIC;
CREATE TRIGGER queue_sale_email AFTER INSERT OR UPDATE OF status ON fiscal_document
  FOR EACH ROW EXECUTE FUNCTION app.queue_sale_email();

-- Reenvio pedido na tela da venda: nota autorizada, cliente com e-mail e consentimento, envio ligado.
CREATE FUNCTION app.resend_sale_email(p_sale_id uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale public.sale;
  v_document public.fiscal_document;
  v_id uuid;
BEGIN
  SELECT * INTO v_sale FROM public.sale s
   WHERE s.id = p_sale_id AND s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sale %s.', p_sale_id);
  END IF;
  IF NOT app.has_permission('sales.email', v_sale.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('sales.email na filial %s.', v_sale.branch_id);
  END IF;
  SELECT * INTO v_document FROM public.fiscal_document d
   WHERE d.sale_id = v_sale.id AND d.deleted_at IS NULL AND d.status = 'authorized';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Esta venda não tem nota autorizada para enviar.'
      USING ERRCODE = 'FA653', DETAIL = pg_catalog.format('sale %s.', v_sale.id);
  END IF;
  IF v_sale.customer_id IS NULL OR NOT app.purchase_email_consent(v_sale.customer_id) THEN
    RAISE EXCEPTION 'O cliente não autorizou receber as compras por e-mail.'
      USING ERRCODE = 'FA654', DETAIL = pg_catalog.format('sale %s.', v_sale.id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customer c WHERE c.id = v_sale.customer_id AND c.email IS NOT NULL AND c.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O cliente não tem e-mail no cadastro.'
      USING ERRCODE = 'FA655', DETAIL = pg_catalog.format('sale %s.', v_sale.id);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.branch_mail_account a WHERE a.branch_id = v_sale.branch_id AND a.deleted_at IS NULL AND a.send_purchases
  ) THEN
    RAISE EXCEPTION 'O envio das compras por e-mail está desligado nesta filial.'
      USING ERRCODE = 'FA656', DETAIL = pg_catalog.format('Filial %s.', v_sale.branch_id);
  END IF;
  -- Um reenvio esperando na fila basta.
  SELECT e.id INTO v_id FROM public.sale_email e
   WHERE e.sale_id = v_sale.id AND e.status = 'pending' AND e.deleted_at IS NULL
   ORDER BY e.created_at DESC LIMIT 1;
  IF FOUND THEN
    UPDATE public.sale_email SET next_attempt_at = LEAST(next_attempt_at, pg_catalog.now()) WHERE id = v_id;
    RETURN v_id;
  END IF;
  INSERT INTO public.sale_email (economic_group_id, branch_id, sale_id, fiscal_document_id, customer_id, kind, requested_by)
  VALUES (v_sale.economic_group_id, v_sale.branch_id, v_sale.id, v_document.id, v_sale.customer_id, 'manual', app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION app.resend_sale_email(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.resend_sale_email(uuid) TO farmaerp_app;

-- Envios da venda, do mais novo para o mais antigo, com o endereço mascarado.
CREATE FUNCTION app.sale_emails(p_sale_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'can_resend', app.has_permission('sales.email', s.branch_id),
    'consent', s.customer_id IS NOT NULL AND app.purchase_email_consent(s.customer_id),
    'address', app.mask_email((SELECT c.email FROM public.customer c WHERE c.id = s.customer_id AND c.deleted_at IS NULL)),
    'enabled', EXISTS (SELECT 1 FROM public.branch_mail_account a WHERE a.branch_id = s.branch_id AND a.deleted_at IS NULL AND a.send_purchases),
    'emails', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', e.id, 'kind', e.kind, 'status', e.status, 'skip_reason', e.skip_reason, 'attempts', e.attempts,
               'last_error', e.last_error, 'sent_to', e.sent_to, 'sent_at', e.sent_at, 'created_at', e.created_at,
               'requested_by_name', u.name)
               ORDER BY e.created_at DESC, e.id DESC)
        FROM public.sale_email e
        LEFT JOIN public.user_account u ON u.id = e.requested_by
       WHERE e.sale_id = s.id AND e.deleted_at IS NULL
    ), '[]'::jsonb))
    FROM public.sale s
   WHERE s.id = p_sale_id AND s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL
     AND (app.has_permission('sales.view', s.branch_id) OR app.has_permission('sales.email', s.branch_id))
$$;
REVOKE ALL ON FUNCTION app.sale_emails(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sale_emails(uuid) TO farmaerp_app;

-- Envios da vez para a rotina de e-mail, das filiais com o envio ligado e sem a pausa por senha
-- recusada. O que não pode mais sair (nota cancelada, consentimento revogado, e-mail apagado) fica
-- marcado como não enviado e não volta.
CREATE FUNCTION app.sale_email_claim(p_limit integer)
RETURNS TABLE (
  id uuid, branch_id uuid, to_address text, subject text, body text, model text, access_key text, xml text,
  from_address text, smtp_host text, smtp_port integer, encrypted_password bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  UPDATE public.sale_email e
     SET status = 'skipped',
         skip_reason = CASE
           WHEN d.status <> 'authorized' OR d.deleted_at IS NOT NULL THEN 'canceled'
           WHEN NOT app.purchase_email_consent(e.customer_id) THEN 'no_consent'
           ELSE 'no_email' END
    FROM public.fiscal_document d, public.customer c
   WHERE d.id = e.fiscal_document_id AND c.id = e.customer_id
     AND e.status = 'pending' AND e.deleted_at IS NULL AND e.next_attempt_at <= pg_catalog.now()
     AND (d.status <> 'authorized' OR d.deleted_at IS NOT NULL OR NOT app.purchase_email_consent(e.customer_id)
          OR c.email IS NULL OR c.deleted_at IS NOT NULL);
  RETURN QUERY
    WITH due AS (
      SELECT e.id FROM public.sale_email e
        JOIN public.branch_mail_account a ON a.branch_id = e.branch_id AND a.deleted_at IS NULL AND a.send_purchases
                                          AND (a.auth_failed_at IS NULL OR a.auth_failed_at < pg_catalog.now() - interval '6 hours')
       WHERE e.status = 'pending' AND e.next_attempt_at <= pg_catalog.now() AND e.deleted_at IS NULL
       ORDER BY e.next_attempt_at, e.id
       LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100)
       FOR UPDATE OF e SKIP LOCKED
    ), claimed AS (
      UPDATE public.sale_email e
         SET attempts = e.attempts + 1,
             next_attempt_at = pg_catalog.now() + pg_catalog.make_interval(mins => LEAST(10 * (e.attempts + 1), 240))
        FROM due WHERE e.id = due.id
      RETURNING e.id, e.branch_id, e.customer_id, e.fiscal_document_id
    )
    SELECT cl.id, cl.branch_id, c.email,
           pg_catalog.format('Sua compra na %s - %s nº %s', COALESCE(NULLIF(co.trade_name, ''), co.legal_name),
                             CASE WHEN d.model = '55' THEN 'NF-e' ELSE 'NFC-e' END, d.number),
           pg_catalog.format(E'Olá, %s.\n\nSegue a nota fiscal da sua compra de %s na %s (%s).\n' || E'Anexos: o DANFE em PDF e o arquivo XML da nota.\n\n' || E'Chave de acesso: %s\n\n' || E'Você recebe este e-mail porque autorizou receber as suas compras por e-mail. ' || E'Para não receber mais, é só pedir na loja.',
                             pg_catalog.split_part(c.name, ' ', 1), pg_catalog.to_char(d.emitted_at AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY'),
                             COALESCE(NULLIF(co.trade_name, ''), co.legal_name), b.name, d.access_key),
           d.model, d.access_key, d.xml,
           a.address, a.smtp_host, a.smtp_port, a.encrypted_password
      FROM claimed cl
      JOIN public.customer c ON c.id = cl.customer_id
      JOIN public.fiscal_document d ON d.id = cl.fiscal_document_id
      JOIN public.branch b ON b.id = cl.branch_id
      JOIN public.company co ON co.id = b.company_id
      JOIN public.branch_mail_account a ON a.branch_id = cl.branch_id AND a.deleted_at IS NULL;
END;
$$;

-- Resultado do envio. Até 10 tentativas; depois fica como não enviado (a tela permite reenviar).
CREATE FUNCTION app.sale_email_result(p_id uuid, p_ok boolean, p_error text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.sale_email;
BEGIN
  PERFORM app.require_mail_worker();
  SELECT * INTO v_row FROM public.sale_email e WHERE e.id = p_id AND e.deleted_at IS NULL FOR UPDATE;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sale_email %s.', p_id);
  END IF;
  IF v_row.status <> 'pending' THEN
    RETURN v_row.status;
  END IF;
  IF NOT COALESCE(p_ok, false) THEN
    UPDATE public.sale_email e
       SET last_error = pg_catalog.left(NULLIF(pg_catalog.btrim(p_error), ''), 300),
           status = CASE WHEN e.attempts >= 10 THEN 'failed' ELSE 'pending' END
     WHERE e.id = v_row.id;
    RETURN CASE WHEN v_row.attempts >= 10 THEN 'failed' ELSE 'pending' END;
  END IF;
  UPDATE public.sale_email e
     SET status = 'sent', sent_at = pg_catalog.now(), last_error = NULL,
         sent_to = COALESCE(app.mask_email((SELECT c.email FROM public.customer c WHERE c.id = e.customer_id)), '***')
   WHERE e.id = v_row.id;
  RETURN 'sent';
END;
$$;
REVOKE ALL ON FUNCTION app.sale_email_claim(integer), app.sale_email_result(uuid, boolean, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sale_email_claim(integer), app.sale_email_result(uuid, boolean, text) TO farmaerp_app;

-- Senha recusada no envio: a conta para e o envio que estava saindo (carta de correção ou compra
-- do cliente) não perde a tentativa; sai assim que a senha voltar a funcionar.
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
END;
$$;
