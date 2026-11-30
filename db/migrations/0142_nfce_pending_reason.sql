-- Up Migration

-- Motivo da nota pendente: quando a NFC-e da venda não sai (NFC-e desligada, sem certificado, sem
-- série, produto sem tributação, venda só de serviço...), o caixa manda o código e o motivo, e a venda
-- na retaguarda mostra. O motivo nunca traz dado pessoal (código do produto, campo que falta).

ALTER TABLE sale
  ADD COLUMN nfce_pending_code text CONSTRAINT sale_nfce_pending_code_check CHECK (nfce_pending_code ~ '^FA[0-9]{3}$'),
  ADD COLUMN nfce_pending_detail text CONSTRAINT sale_nfce_pending_detail_check CHECK (pg_catalog.length(nfce_pending_detail) BETWEEN 1 AND 300),
  ADD COLUMN nfce_pending_at timestamptz;
CREATE OR REPLACE VIEW v_sale WITH (security_invoker = true) AS SELECT * FROM sale WHERE deleted_at IS NULL;

CREATE FUNCTION app.sync_apply_nfce_pending(p_terminal public.terminal, p_group_id uuid, p_payload jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale_id uuid;
  v_code text := p_payload ->> 'code';
  v_detail text := NULLIF(pg_catalog.left(pg_catalog.btrim(COALESCE(p_payload ->> 'detail', '')), 300), '');
BEGIN
  BEGIN
    v_sale_id := (p_payload ->> 'sale_id')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Motivo da nota pendente sem a venda.';
  END;
  IF v_code IS NULL OR v_code !~ '^FA[0-9]{3}$' THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Motivo da nota pendente sem código.';
  END IF;
  UPDATE public.sale s
     SET nfce_pending_code = v_code, nfce_pending_detail = v_detail, nfce_pending_at = pg_catalog.now()
   WHERE s.id = v_sale_id AND s.terminal_id = p_terminal.id AND s.economic_group_id = p_group_id AND s.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Motivo da nota pendente de venda que não é deste terminal.';
  END IF;
END;
$$;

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
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

REVOKE ALL ON FUNCTION app.sync_apply_nfce_pending(public.terminal, uuid, jsonb) FROM PUBLIC;
