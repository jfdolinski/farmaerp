-- Up Migration

-- CPF ou CNPJ na nota (Nota Paraná e programas estaduais parecidos: a loja oferece, o consumidor
-- escolhe). O caixa manda o documento que foi no dest da NFC-e logo depois da venda, como item próprio
-- da outbox; a retaguarda mostra mascarado. Sem documento, nada sobe e a coluna fica vazia.

ALTER TABLE sale
  ADD COLUMN invoice_document text CONSTRAINT sale_invoice_document_check CHECK (invoice_document IS NULL OR
    CASE pg_catalog.length(invoice_document)
      WHEN 11 THEN app.is_valid_cpf(invoice_document)
      WHEN 14 THEN app.is_valid_cnpj(invoice_document)
      ELSE false
    END
  );
CREATE OR REPLACE VIEW v_sale WITH (security_invoker = true) AS SELECT * FROM sale WHERE deleted_at IS NULL;

CREATE FUNCTION app.sync_apply_sale_invoice_document(p_terminal public.terminal, p_group_id uuid, p_payload jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale_id uuid;
  v_document text := pg_catalog.upper(pg_catalog.regexp_replace(COALESCE(p_payload ->> 'document', ''), '[^0-9A-Za-z]', '', 'g'));
BEGIN
  BEGIN
    v_sale_id := (p_payload ->> 'sale_id')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'CPF na nota sem a venda.';
  END;
  IF v_sale_id IS NULL THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'CPF na nota sem a venda.';
  END IF;
  -- Entre parênteses: o THEN do CASE não pode fechar o IF.
  IF NOT (CASE pg_catalog.length(v_document)
            WHEN 11 THEN app.is_valid_cpf(v_document)
            WHEN 14 THEN app.is_valid_cnpj(v_document)
            ELSE false
          END) THEN
    -- O documento nunca vai para o detalhe (dado pessoal).
    RAISE EXCEPTION 'O CPF ou CNPJ é inválido.' USING ERRCODE = 'FA902', DETAIL = 'CPF na nota com os dígitos errados.';
  END IF;
  UPDATE public.sale s
     SET invoice_document = v_document
   WHERE s.id = v_sale_id AND s.terminal_id = p_terminal.id AND s.economic_group_id = p_group_id AND s.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'CPF na nota de venda que não é deste terminal.';
  END IF;
END;
$$;

-- O caixa sobe o CPF na nota como um item próprio.
CREATE OR REPLACE FUNCTION app.pdv_apply_item(
  p_terminal public.terminal, p_group_id uuid, p_kind text, p_item_id uuid, p_payload jsonb
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  CASE p_kind
    WHEN 'log' THEN
      PERFORM app.sync_apply_log(p_terminal, p_group_id, p_item_id, p_payload);
    WHEN 'cash_session_open' THEN
      PERFORM app.sync_apply_cash_open(p_terminal, p_group_id, p_payload);
    WHEN 'sale' THEN
      PERFORM app.sync_apply_sale(p_terminal, p_group_id, p_payload);
    WHEN 'sale_return' THEN
      PERFORM app.sync_apply_return(p_terminal, p_group_id, p_payload);
    WHEN 'quote' THEN
      PERFORM app.sync_apply_quote(p_terminal, p_group_id, p_payload);
    WHEN 'cash_movement' THEN
      PERFORM app.sync_apply_cash_movement(p_terminal, p_group_id, p_payload);
    WHEN 'cash_session_close' THEN
      PERFORM app.sync_apply_cash_close(p_terminal, p_group_id, p_payload);
    WHEN 'auth_event' THEN
      PERFORM app.sync_apply_auth_event(p_terminal, p_group_id, p_payload);
    WHEN 'face_enrollment' THEN
      PERFORM app.sync_apply_face_enrollment(p_terminal, p_group_id, p_payload);
    WHEN 'credit_payment' THEN
      PERFORM app.sync_apply_credit_payment(p_terminal, p_group_id, p_payload);
    WHEN 'health_professional' THEN
      PERFORM app.sync_apply_pdv_prescriber(p_terminal, p_group_id, p_payload);
    WHEN 'nfce' THEN
      PERFORM app.sync_apply_nfce(p_terminal, p_group_id, p_payload);
    WHEN 'cart_discard' THEN
      PERFORM app.sync_apply_cart_discard(p_terminal, p_group_id, p_payload);
    WHEN 'sale_delivery' THEN
      PERFORM app.sync_apply_sale_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'quote_delivery' THEN
      PERFORM app.sync_apply_quote_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'delivery_settlement' THEN
      PERFORM app.sync_apply_delivery_settlement(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_pending' THEN
      PERFORM app.sync_apply_nfce_pending(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_resend_result' THEN
      PERFORM app.sync_apply_nfce_resend_result(p_terminal, p_group_id, p_payload);
    WHEN 'sale_checkout' THEN
      PERFORM app.sync_apply_sale_checkout(p_terminal, p_group_id, p_payload);
    WHEN 'sale_invoice_document' THEN
      PERFORM app.sync_apply_sale_invoice_document(p_terminal, p_group_id, p_payload);
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;


REVOKE ALL ON FUNCTION app.sync_apply_sale_invoice_document(public.terminal, uuid, jsonb) FROM PUBLIC;
