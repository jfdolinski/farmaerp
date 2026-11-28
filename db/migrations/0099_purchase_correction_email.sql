-- Up Migration

-- Carta de correção do fornecedor, parte 2: pedido automático por e-mail. Fornecedor com a opção
-- "carta de correção automática por e-mail" e e-mail cadastrado: a pendência nova entra na fila e a
-- rotina da central (app.worker = 'mail') manda o pedido (texto e PDF). Enviado, a pendência fica
-- pedida por e-mail. Falha: tenta de novo mais tarde; depois de 10 tentativas, fica para o pedido
-- manual. Pedido manual ou dispensa antes do envio tiram o e-mail da fila.

CREATE TABLE purchase_correction_email (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  correction_id uuid NOT NULL REFERENCES purchase_correction (id),
  to_address text NOT NULL CONSTRAINT purchase_correction_email_to_check CHECK (to_address ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' AND length(to_address) <= 200),
  status text NOT NULL DEFAULT 'pending' CONSTRAINT purchase_correction_email_status_check CHECK (status IN ('pending', 'sent', 'failed', 'skipped')),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT purchase_correction_email_attempts_check CHECK (attempts BETWEEN 0 AND 100),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error text CONSTRAINT purchase_correction_email_error_check CHECK (length(last_error) <= 300),
  sent_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT purchase_correction_email_sent_check CHECK ((status = 'sent') = (sent_at IS NOT NULL))
);
CREATE UNIQUE INDEX purchase_correction_email_correction_key ON purchase_correction_email (correction_id) WHERE deleted_at IS NULL;
CREATE INDEX purchase_correction_email_economic_group_id_idx ON purchase_correction_email (economic_group_id);
CREATE INDEX purchase_correction_email_pending_idx ON purchase_correction_email (next_attempt_at) WHERE status = 'pending';
CALL app.apply_table_standard('public.purchase_correction_email');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_correction_email
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'correction_id', 'to_address');
CREATE POLICY purchase_correction_email_select ON purchase_correction_email FOR SELECT TO farmaerp_app
  USING (EXISTS (SELECT 1 FROM purchase_correction c WHERE c.id = purchase_correction_email.correction_id));
CREATE VIEW v_purchase_correction_email WITH (security_invoker = true) AS
  SELECT * FROM purchase_correction_email WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_correction_email, v_purchase_correction_email TO farmaerp_app;

-- Pendência nova de fornecedor com a opção e e-mail: entra na fila.
CREATE FUNCTION app.purchase_correction_queue_email() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.purchase_correction_email (economic_group_id, correction_id, to_address)
  SELECT NEW.economic_group_id, NEW.id, s.email FROM public.supplier s
   WHERE s.id = NEW.supplier_id AND s.correction_by_email AND s.email IS NOT NULL;
  RETURN NULL;
END;
$$;
CREATE TRIGGER purchase_correction_queue_email AFTER INSERT ON purchase_correction
  FOR EACH ROW EXECUTE FUNCTION app.purchase_correction_queue_email();

-- Pedido manual ou dispensa antes do envio: o e-mail sai da fila.
CREATE FUNCTION app.purchase_correction_skip_email() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.purchase_correction_email e SET status = 'skipped'
   WHERE e.correction_id = NEW.id AND e.status = 'pending' AND e.deleted_at IS NULL;
  RETURN NULL;
END;
$$;
CREATE TRIGGER purchase_correction_skip_email AFTER UPDATE OF status ON purchase_correction
  FOR EACH ROW WHEN (OLD.status = 'open' AND NEW.status <> 'open')
  EXECUTE FUNCTION app.purchase_correction_skip_email();

CREATE FUNCTION app.require_mail_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'mail' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Função da rotina de e-mail chamada fora dela.';
  END IF;
END;
$$;

-- E-mails da vez (até p_limit): o destinatário, o assunto e o texto do pedido. Cada um ganha mais
-- uma tentativa e a próxima hora de tentar, para outra rodada não pegar junto.
CREATE FUNCTION app.correction_email_claim(p_limit integer) RETURNS TABLE (id uuid, to_address text, subject text, body text)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  RETURN QUERY
    WITH due AS (
      SELECT e.id FROM public.purchase_correction_email e
        JOIN public.purchase_correction c ON c.id = e.correction_id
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
    SELECT cl.id, cl.to_address,
           pg_catalog.format('Pedido de carta de correção - NF-e %s série %s', i.number, i.series),
           app.purchase_correction_text(cl.correction_id)
      FROM claimed cl
      JOIN public.purchase_correction c ON c.id = cl.correction_id
      JOIN public.purchase_invoice i ON i.id = c.invoice_id;
END;
$$;

-- Resultado do envio. Enviado: a pendência fica pedida por e-mail (se ainda estava a pedir).
-- Falha: tenta de novo; depois de 10 tentativas, fica falho e a tela pede o envio manual.
CREATE FUNCTION app.correction_email_result(p_id uuid, p_ok boolean, p_error text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.purchase_correction_email;
BEGIN
  PERFORM app.require_mail_worker();
  SELECT * INTO v_row FROM public.purchase_correction_email e WHERE e.id = p_id AND e.deleted_at IS NULL FOR UPDATE;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_correction_email %s.', p_id);
  END IF;
  IF v_row.status <> 'pending' THEN
    RETURN v_row.status;
  END IF;
  IF NOT p_ok THEN
    UPDATE public.purchase_correction_email e
       SET last_error = pg_catalog.left(NULLIF(pg_catalog.btrim(p_error), ''), 300),
           status = CASE WHEN e.attempts >= 10 THEN 'failed' ELSE 'pending' END
     WHERE e.id = v_row.id;
    RETURN CASE WHEN v_row.attempts >= 10 THEN 'failed' ELSE 'pending' END;
  END IF;
  UPDATE public.purchase_correction_email e SET status = 'sent', sent_at = pg_catalog.now(), last_error = NULL WHERE e.id = v_row.id;
  UPDATE public.purchase_correction c
     SET status = 'requested', requested_at = pg_catalog.now(), request_channel = 'email'
   WHERE c.id = v_row.correction_id AND c.status = 'open';
  RETURN 'sent';
END;
$$;

REVOKE ALL ON FUNCTION app.correction_email_claim(integer), app.correction_email_result(uuid, boolean, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.correction_email_claim(integer), app.correction_email_result(uuid, boolean, text) TO farmaerp_app;

-- A tela da pendência mostra o e-mail (na fila, enviado, sem sucesso).
CREATE OR REPLACE FUNCTION app.purchase_correction(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.purchase_correction;
BEGIN
  SELECT * INTO v_row FROM public.purchase_correction c
   WHERE c.invoice_id = p_invoice_id AND c.deleted_at IS NULL AND c.economic_group_id = app.current_user_group();
  IF v_row.id IS NULL THEN
    RETURN NULL;
  END IF;
  v_row := app.purchase_correction_of(p_invoice_id, NULL);
  RETURN (
    SELECT pg_catalog.jsonb_build_object(
      'id', v_row.id, 'status', v_row.status, 'requested_at', v_row.requested_at, 'request_channel', v_row.request_channel,
      'requested_by', ru.name, 'dismissed_at', v_row.dismissed_at, 'dismiss_reason', v_row.dismiss_reason, 'dismissed_by', du.name,
      'received_at', v_row.received_at, 'overdue', app.purchase_correction_overdue(v_row),
      'reminder_days', app.purchase_correction_days(v_row.economic_group_id),
      'due_at', CASE WHEN v_row.requested_at IS NOT NULL
                     THEN v_row.requested_at + pg_catalog.make_interval(days => app.purchase_correction_days(v_row.economic_group_id)) END,
      'supplier_email', s.email, 'correction_by_email', s.correction_by_email,
      'can_manage', app.has_permission('purchases.manage', v_row.branch_id),
      'text', app.purchase_correction_text(v_row.id),
      'email', (SELECT pg_catalog.jsonb_build_object('to', e.to_address, 'status', e.status, 'attempts', e.attempts,
                                                     'last_error', e.last_error, 'sent_at', e.sent_at)
                  FROM public.purchase_correction_email e WHERE e.correction_id = v_row.id AND e.deleted_at IS NULL),
      'lines', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'item_number', it.item_number, 'description', it.description, 'field', l.field,
                 'invoice_value', l.invoice_value, 'correct_value', l.correct_value) ORDER BY it.item_number, l.field)
          FROM public.purchase_correction_line l JOIN public.purchase_invoice_item it ON it.id = l.invoice_item_id
         WHERE l.correction_id = v_row.id AND l.deleted_at IS NULL
      ), '[]'::jsonb))
      FROM public.supplier s
      LEFT JOIN public.user_account ru ON ru.id = v_row.requested_by
      LEFT JOIN public.user_account du ON du.id = v_row.dismissed_by
     WHERE s.id = v_row.supplier_id
  );
END;
$$;
