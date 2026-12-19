-- WhatsApp (entrega 2, parte B): pedido de compra e pedido de carta de correção ao fornecedor, com o
-- PDF anexado.
--
--   * Pedido de compra: o botão "Enviar por WhatsApp" do pedido põe na fila um resumo (número, filial e
--     os primeiros produtos) e o pedido completo vai em PDF. Pedido em rascunho passa a enviado na
--     mesma operação. O histórico do pedido registra o envio.
--   * Carta de correção: o pedido da carta (o mesmo texto do e-mail e do PDF da tela) vai ao
--     fornecedor pelo WhatsApp. Quando a mensagem sai, a pendência passa a "pedida".
-- A fila guarda só o tipo do anexo (attachment); o PDF é montado pela API na hora de enviar, a partir
-- do texto que app.whatsapp_attachment devolve, e não fica guardado. Vale o telefone do cadastro do
-- fornecedor, a permissão whatsapp.send na filial (além da permissão do pedido ou da nota), o ritmo e
-- o horário da filial, a lista de quem não recebe e o prazo de 48 horas.

ALTER TABLE whatsapp_message DROP CONSTRAINT whatsapp_message_kind_check;
ALTER TABLE whatsapp_message ADD CONSTRAINT whatsapp_message_kind_check
  CHECK (kind IN ('test', 'sale_invoice', 'credit_due', 'credit_overdue', 'manual', 'purchase_order', 'correction_request'));
ALTER TABLE whatsapp_message ADD COLUMN attachment text
  CONSTRAINT whatsapp_message_attachment_check CHECK (attachment IN ('purchase_order', 'correction_request'));
DROP TRIGGER block_immutable_columns ON whatsapp_message;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON whatsapp_message
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'sender_branch_id', 'kind', 'requested_by', 'to_phone', 'to_name', 'body', 'attachment');
CREATE INDEX whatsapp_message_source_idx ON whatsapp_message (source_id) WHERE source_id IS NOT NULL;

ALTER TABLE purchase_order_event DROP CONSTRAINT purchase_order_event_kind_check;
ALTER TABLE purchase_order_event ADD CONSTRAINT purchase_order_event_kind_check CHECK (
  kind IN ('created', 'sent', 'reopened', 'receipt', 'receipt_reversed', 'closed', 'cancelled', 'whatsapp'));
ALTER TABLE purchase_correction DROP CONSTRAINT purchase_correction_channel_check;
ALTER TABLE purchase_correction ADD CONSTRAINT purchase_correction_channel_check CHECK (request_channel IN ('manual', 'email', 'whatsapp'));

-- Quantidade do pedido como o fornecedor lê: em embalagens quando fecha, senão em unidades.
CREATE FUNCTION app.purchase_order_quantity_text(p_quantity numeric, p_pack numeric) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_pack > 1 AND pg_catalog.mod(p_quantity, p_pack) = 0
              THEN pg_catalog.format('%s emb. de %s (%s un.)', pg_catalog.trim_scale(p_quantity / p_pack), pg_catalog.trim_scale(p_pack), pg_catalog.trim_scale(p_quantity))
              ELSE pg_catalog.format('%s un.', pg_catalog.trim_scale(p_quantity)) END
$$;
REVOKE ALL ON FUNCTION app.purchase_order_quantity_text(numeric, numeric) FROM PUBLIC;

-- O pedido por extenso, para o PDF: quem pede, para quem e os produtos (sem custos).
CREATE FUNCTION app.purchase_order_text(p_order_id uuid) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row record;
  v_lines text;
  v_count integer;
BEGIN
  SELECT o.number, o.created_at, b.name AS branch_name, b.cnpj AS branch_cnpj, co.legal_name AS company_name,
         s.legal_name AS supplier_name, s.cnpj AS supplier_cnpj
    INTO v_row
    FROM public.purchase_order o
    JOIN public.branch b ON b.id = o.branch_id
    JOIN public.company co ON co.id = b.company_id
    JOIN public.supplier s ON s.id = o.supplier_id
   WHERE o.id = p_order_id;
  SELECT pg_catalog.count(*), pg_catalog.string_agg(
           pg_catalog.format('%s. %s - %s%s%s', x.line, x.name, app.purchase_order_quantity_text(x.quantity, x.pack),
             CASE WHEN x.supplier_code IS NOT NULL THEN ' - cód. do fornecedor ' || x.supplier_code ELSE '' END,
             CASE WHEN x.barcode IS NOT NULL THEN ' - cód. de barras ' || x.barcode ELSE '' END),
           E'\n' ORDER BY x.line)
    INTO v_count, v_lines
    FROM (SELECT pg_catalog.row_number() OVER (ORDER BY p.display_name, oi.product_id) AS line, p.display_name AS name,
                 oi.quantity, oi.pack, oi.supplier_code,
                 (SELECT bc.code FROM public.product_barcode bc
                   WHERE bc.product_id = oi.product_id AND bc.deleted_at IS NULL
                   ORDER BY bc.is_primary DESC, bc.is_internal, bc.created_at, bc.id LIMIT 1) AS barcode
            FROM public.purchase_order_item oi JOIN public.product p ON p.id = oi.product_id
           WHERE oi.order_id = p_order_id AND oi.deleted_at IS NULL) x;
  RETURN pg_catalog.format(
    E'Pedido nº %s, de %s\nDe: %s - %s (CNPJ %s)\nPara: %s (CNPJ %s)\n\nProdutos (%s):\n%s\n\nPor favor, confirmem o recebimento do pedido e o prazo de entrega.\n\nAtenciosamente,\n%s',
    v_row.number, app.br_date((v_row.created_at AT TIME ZONE 'America/Sao_Paulo')::date), v_row.company_name, v_row.branch_name, v_row.branch_cnpj,
    v_row.supplier_name, v_row.supplier_cnpj, v_count, COALESCE(v_lines, '-'), v_row.branch_name);
END;
$$;
REVOKE ALL ON FUNCTION app.purchase_order_text(uuid) FROM PUBLIC;

-- Põe na fila uma mensagem com anexo para o fornecedor. Quem chama já conferiu a permissão do pedido
-- ou da nota; aqui ficam as regras do WhatsApp. Uma mensagem na fila por origem de cada vez.
CREATE FUNCTION app.whatsapp_supplier_queue(p_branch_id uuid, p_supplier_id uuid, p_kind text, p_source_id uuid, p_body text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('whatsapp.send', p_branch_id);
  v_sender public.branch_whatsapp;
  v_supplier public.supplier;
  v_phone text;
  v_id uuid;
BEGIN
  SELECT * INTO v_sender FROM public.branch_whatsapp w WHERE w.branch_id = v_branch.id AND w.deleted_at IS NULL;
  IF v_sender.id IS NULL THEN
    RAISE EXCEPTION 'Esta filial ainda não tem WhatsApp ligado.' USING ERRCODE = 'FA365', DETAIL = pg_catalog.format('Filial %s.', p_branch_id);
  END IF;
  SELECT * INTO v_supplier FROM public.supplier s WHERE s.id = p_supplier_id AND s.economic_group_id = v_sender.economic_group_id;
  v_phone := app.whatsapp_phone(v_supplier.phone);
  IF v_phone IS NULL THEN
    RAISE EXCEPTION 'O cadastro não tem um telefone válido para o WhatsApp.' USING ERRCODE = 'FA377', DETAIL = pg_catalog.format('supplier %s.', p_supplier_id);
  END IF;
  IF app.whatsapp_is_blocked(v_sender.economic_group_id, v_phone) THEN
    RAISE EXCEPTION 'Este número pediu para não receber mensagens.' USING ERRCODE = 'FA366', DETAIL = 'Número na lista de quem não recebe.';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_send:' || p_source_id::text, 0));
  IF EXISTS (SELECT 1 FROM public.whatsapp_message m
              WHERE m.kind = p_kind AND m.source_id = p_source_id AND m.status = 'pending' AND m.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Já existe uma mensagem na fila para esta pessoa.' USING ERRCODE = 'FA379', DETAIL = pg_catalog.format('%s %s.', p_kind, p_source_id);
  END IF;
  INSERT INTO public.whatsapp_message (
    economic_group_id, branch_id, sender_branch_id, kind, requested_by, to_phone, to_name, body, supplier_id, source_id, attachment)
  VALUES (
    v_sender.economic_group_id, v_branch.id, COALESCE(v_sender.uses_branch_id, v_branch.id), p_kind, app.current_user_id(),
    v_phone, pg_catalog.left(COALESCE(NULLIF(v_supplier.trade_name, ''), v_supplier.legal_name), 120), p_body, v_supplier.id, p_source_id, p_kind)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION app.whatsapp_supplier_queue(uuid, uuid, text, uuid, text) FROM PUBLIC;

-- Pedido de compra por WhatsApp: resumo no texto e o pedido completo no PDF. O rascunho passa a enviado.
CREATE FUNCTION app.whatsapp_send_purchase_order(p_order_id uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_order := app.lock_purchase_order(p_order_id);
  v_branch_name text;
  v_count integer;
  v_lines text;
  v_id uuid;
BEGIN
  IF target.status NOT IN ('draft', 'sent', 'partial') THEN
    PERFORM app.purchase_order_status_error(target, 'whatsapp');
  END IF;
  PERFORM app.require_branch_permission('whatsapp.send', target.branch_id);
  IF target.status = 'draft' THEN
    PERFORM app.purchase_order_action(target.id, 'send');
  END IF;
  SELECT b.name INTO v_branch_name FROM public.branch b WHERE b.id = target.branch_id;
  SELECT pg_catalog.count(*),
         pg_catalog.string_agg(pg_catalog.format('- %s: %s', x.name, app.purchase_order_quantity_text(x.quantity, x.pack)), E'\n' ORDER BY x.line)
           FILTER (WHERE x.line <= 10)
    INTO v_count, v_lines
    FROM (SELECT pg_catalog.row_number() OVER (ORDER BY p.display_name, oi.product_id) AS line, p.display_name AS name, oi.quantity, oi.pack
            FROM public.purchase_order_item oi JOIN public.product p ON p.id = oi.product_id
           WHERE oi.order_id = target.id AND oi.deleted_at IS NULL) x;
  v_id := app.whatsapp_supplier_queue(target.branch_id, target.supplier_id, 'purchase_order', target.id, pg_catalog.format(
    E'Olá! Segue o pedido de compra nº %s da %s, com %s.\n\n%s%s\n\nO pedido completo está no PDF anexo. Por favor, confirme o recebimento.',
    target.number, pg_catalog.initcap(v_branch_name),
    CASE WHEN v_count = 1 THEN '1 produto' ELSE v_count || ' produtos' END, v_lines,
    CASE WHEN v_count > 10 THEN pg_catalog.format(E'\n... e mais %s no PDF.', v_count - 10) ELSE '' END));
  INSERT INTO public.purchase_order_event (economic_group_id, branch_id, order_id, kind, user_id)
  VALUES (target.economic_group_id, target.branch_id, target.id, 'whatsapp', app.current_user_id());
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION app.whatsapp_send_purchase_order(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.whatsapp_send_purchase_order(uuid) TO farmaerp_app;

-- Pedido da carta de correção por WhatsApp. A pendência passa a pedida quando a mensagem sai.
CREATE FUNCTION app.whatsapp_send_correction(p_invoice_id uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.purchase_correction := app.purchase_correction_of(p_invoice_id, 'purchases.manage');
  v_invoice record;
BEGIN
  IF v_row.status NOT IN ('open', 'requested') THEN
    RAISE EXCEPTION 'Esta pendência de carta de correção não está numa situação que permita a operação.'
      USING ERRCODE = 'FA818', DETAIL = v_row.status;
  END IF;
  SELECT i.number, i.series, b.name AS branch_name INTO v_invoice
    FROM public.purchase_invoice i JOIN public.branch b ON b.id = v_row.branch_id WHERE i.id = v_row.invoice_id;
  RETURN app.whatsapp_supplier_queue(v_row.branch_id, v_row.supplier_id, 'correction_request', v_row.invoice_id, pg_catalog.format(
    E'Olá! Aqui é da %s. Precisamos de uma carta de correção eletrônica (CC-e) para a NF-e nº %s, série %s.\n\nO pedido, com o que precisa ser corrigido, está no PDF anexo. Por favor, enviem a carta assim que registrada na Sefaz.',
    pg_catalog.initcap(v_invoice.branch_name), v_invoice.number, v_invoice.series));
END;
$$;
REVOKE ALL ON FUNCTION app.whatsapp_send_correction(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.whatsapp_send_correction(uuid) TO farmaerp_app;

-- O anexo de uma mensagem da fila, para a rotina montar o PDF: título, nome do arquivo e texto.
CREATE FUNCTION app.whatsapp_attachment(p_id uuid, OUT title text, OUT file_name text, OUT content text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.whatsapp_message;
BEGIN
  PERFORM app.require_whatsapp_worker();
  SELECT * INTO v_row FROM public.whatsapp_message m WHERE m.id = p_id AND m.deleted_at IS NULL;
  IF v_row.attachment = 'purchase_order' THEN
    SELECT pg_catalog.format('Pedido de compra nº %s', o.number), pg_catalog.format('Pedido-de-compra-%s.pdf', o.number), app.purchase_order_text(o.id)
      INTO title, file_name, content FROM public.purchase_order o WHERE o.id = v_row.source_id;
  ELSIF v_row.attachment = 'correction_request' THEN
    SELECT 'Pedido de carta de correção (CC-e)', 'Pedido-carta-de-correcao.pdf', app.purchase_correction_text(c.id)
      INTO title, file_name, content FROM public.purchase_correction c WHERE c.invoice_id = v_row.source_id AND c.deleted_at IS NULL;
  END IF;
  IF content IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('Anexo de whatsapp_message %s.', p_id);
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION app.whatsapp_attachment(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.whatsapp_attachment(uuid) TO farmaerp_app;

-- A rotina passa a receber o tipo do anexo e a conferir de novo o pedido e a pendência.
DROP FUNCTION app.whatsapp_claim(timestamptz);
CREATE FUNCTION app.whatsapp_claim(p_now timestamptz DEFAULT now())
RETURNS TABLE (id uuid, instance_name text, to_phone text, body text, attachment text)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sender public.branch_whatsapp;
  v_message public.whatsapp_message;
  v_clock time := (p_now AT TIME ZONE 'America/Sao_Paulo')::time;
  v_today timestamptz := (app.routine_day(p_now)::timestamp AT TIME ZONE 'America/Sao_Paulo');
BEGIN
  PERFORM app.require_whatsapp_worker();
  -- Quem pediu para não receber depois de a mensagem entrar na fila.
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'O número pediu para não receber mensagens'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND app.whatsapp_is_blocked(m.economic_group_id, m.to_phone);
  -- Mensagens automáticas: o que mudou desde que entraram na fila.
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'O cliente retirou a autorização'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.customer_id IS NOT NULL AND NOT app.whatsapp_consent(m.customer_id);
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'A nota foi cancelada'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.kind = 'sale_invoice'
     AND NOT EXISTS (SELECT 1 FROM public.fiscal_document d WHERE d.id = m.source_id AND d.status = 'authorized' AND d.deleted_at IS NULL);
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'O crediário já foi pago'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.kind IN ('credit_due', 'credit_overdue')
     AND app.whatsapp_credit_open(m.source_id, m.reference_date) <= 0;
  -- Mensagens ao fornecedor: o pedido cancelado ou encerrado e a pendência já resolvida não saem.
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'O pedido foi cancelado ou encerrado'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.kind = 'purchase_order'
     AND NOT EXISTS (SELECT 1 FROM public.purchase_order o WHERE o.id = m.source_id AND o.status IN ('sent', 'partial') AND o.deleted_at IS NULL);
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'A pendência da carta de correção já foi resolvida'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.kind = 'correction_request'
     AND NOT EXISTS (SELECT 1 FROM public.purchase_correction c WHERE c.invoice_id = m.source_id AND c.status IN ('open', 'requested') AND c.deleted_at IS NULL);
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'Passou do prazo de envio'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.kind <> 'test' AND m.created_at < p_now - interval '48 hours';
  FOR v_sender IN
    SELECT w.* FROM public.branch_whatsapp w
     WHERE w.deleted_at IS NULL AND w.uses_branch_id IS NULL AND w.status = 'connected'
       AND (w.paused_until IS NULL OR w.paused_until <= p_now)
       AND v_clock >= w.window_start AND v_clock < w.window_end
     ORDER BY w.id
     FOR UPDATE SKIP LOCKED
  LOOP
    CONTINUE WHEN EXISTS (
      SELECT 1 FROM public.whatsapp_message m
       WHERE m.sender_branch_id = v_sender.branch_id AND m.last_attempt_at > p_now - pg_catalog.make_interval(secs => v_sender.interval_seconds));
    CONTINUE WHEN app.whatsapp_sent_since(v_sender.branch_id, p_now - interval '1 hour') >= v_sender.hourly_limit
               OR app.whatsapp_sent_since(v_sender.branch_id, v_today) >= v_sender.daily_limit;
    SELECT * INTO v_message FROM public.whatsapp_message m
     WHERE m.sender_branch_id = v_sender.branch_id AND m.status = 'pending' AND m.deleted_at IS NULL AND m.next_attempt_at <= p_now
     ORDER BY m.next_attempt_at, m.id LIMIT 1
     FOR UPDATE SKIP LOCKED;
    CONTINUE WHEN v_message.id IS NULL;
    UPDATE public.whatsapp_message m
       SET attempts = m.attempts + 1, last_attempt_at = p_now,
           next_attempt_at = p_now + pg_catalog.make_interval(mins => LEAST(5 * (m.attempts + 1), 60))
     WHERE m.id = v_message.id;
    id := v_message.id;
    instance_name := v_sender.instance_name;
    to_phone := v_message.to_phone;
    body := v_message.body;
    attachment := v_message.attachment;
    RETURN NEXT;
  END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION app.whatsapp_claim(timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.whatsapp_claim(timestamptz) TO farmaerp_app;

-- Resultado do envio: quando o pedido da carta de correção sai, a pendência passa a pedida.
CREATE OR REPLACE FUNCTION app.whatsapp_result(p_id uuid, p_outcome text, p_external_id text DEFAULT NULL, p_error text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.whatsapp_message;
  v_error text := pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_error, '')), ''), 300);
  v_status text;
BEGIN
  PERFORM app.require_whatsapp_worker();
  IF p_outcome NOT IN ('sent', 'invalid', 'disconnected', 'retry') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Resultado do envio do WhatsApp.';
  END IF;
  SELECT * INTO v_row FROM public.whatsapp_message m WHERE m.id = p_id AND m.deleted_at IS NULL FOR UPDATE;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('whatsapp_message %s.', p_id);
  END IF;
  IF v_row.status <> 'pending' THEN
    RETURN v_row.status;
  END IF;
  IF p_outcome = 'sent' THEN
    UPDATE public.whatsapp_message SET status = 'sent', sent_at = pg_catalog.now(), last_error = NULL,
           external_id = pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_external_id, '')), ''), 100)
     WHERE id = v_row.id;
    UPDATE public.branch_whatsapp SET consecutive_failures = 0 WHERE branch_id = v_row.sender_branch_id AND deleted_at IS NULL;
    -- O pedido da carta de correção saiu: a pendência passa a pedida, como no e-mail.
    IF v_row.kind = 'correction_request' THEN
      UPDATE public.purchase_correction c
         SET status = 'requested', requested_at = pg_catalog.now(), requested_by = v_row.requested_by, request_channel = 'whatsapp'
       WHERE c.invoice_id = v_row.source_id AND c.status = 'open' AND c.deleted_at IS NULL;
    END IF;
    RETURN 'sent';
  END IF;
  IF p_outcome = 'invalid' THEN
    UPDATE public.whatsapp_message SET status = 'failed', last_error = COALESCE(v_error, 'O número não tem WhatsApp') WHERE id = v_row.id;
    RETURN 'failed';
  END IF;
  IF p_outcome = 'disconnected' THEN
    UPDATE public.whatsapp_message
       SET attempts = GREATEST(attempts - 1, 0), next_attempt_at = pg_catalog.now(), last_attempt_at = NULL,
           last_error = 'O número da filial está desconectado'
     WHERE id = v_row.id;
    UPDATE public.branch_whatsapp SET status = 'disconnected', status_at = pg_catalog.now()
     WHERE branch_id = v_row.sender_branch_id AND deleted_at IS NULL AND status <> 'disconnected';
    RETURN 'pending';
  END IF;
  v_status := CASE WHEN v_row.attempts >= 5 THEN 'failed' ELSE 'pending' END;
  UPDATE public.whatsapp_message SET status = v_status, last_error = COALESCE(v_error, 'O envio falhou') WHERE id = v_row.id;
  UPDATE public.branch_whatsapp
     SET consecutive_failures = consecutive_failures + 1,
         paused_until = CASE WHEN consecutive_failures + 1 >= 5 THEN pg_catalog.now() + interval '1 hour' ELSE paused_until END
   WHERE branch_id = v_row.sender_branch_id AND deleted_at IS NULL;
  RETURN v_status;
END;
$$;
