-- Forma de lançar o desconto: o PDV conta em cada item com desconto manual qual campo a pessoa usou
-- (percentual, valor ou preço final). A rotina diária dos hábitos guarda a mais usada nos últimos 30
-- dias e o PDV abre o desconto nela.

ALTER TABLE sale_item ADD COLUMN discount_mode text
  CONSTRAINT sale_item_discount_mode_check CHECK (discount_mode IN ('percent', 'amount', 'final_price'));
CREATE OR REPLACE VIEW v_sale_item WITH (security_invoker = true) AS
  SELECT * FROM sale_item WHERE deleted_at IS NULL;

-- A forma entra logo depois do item (na mesma subida da venda) e depois não muda: é fato da venda.
CREATE FUNCTION app.lock_sale_item_discount_mode() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.discount_mode IS NOT NULL AND NEW.discount_mode IS DISTINCT FROM OLD.discount_mode THEN
    RAISE EXCEPTION 'Este dado não pode ser alterado depois do cadastro.'
      USING ERRCODE = 'FA104', DETAIL = 'Alteração de discount_mode em public.sale_item.';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER lock_sale_item_discount_mode BEFORE UPDATE OF discount_mode ON sale_item
  FOR EACH ROW EXECUTE FUNCTION app.lock_sale_item_discount_mode();

-- Grava a forma do desconto nos itens da venda que acabou de entrar. Só itens com desconto manual
-- (o que passa dos automáticos e do PBM); forma fora da lista é ignorada (a venda não para por isso).
CREATE FUNCTION app.sync_apply_sale_discount_mode(p_payload jsonb) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  UPDATE public.sale_item si
     SET discount_mode = item ->> 'discount_mode'
    FROM pg_catalog.jsonb_array_elements(CASE WHEN pg_catalog.jsonb_typeof(p_payload -> 'items') = 'array' THEN p_payload -> 'items' ELSE '[]'::jsonb END) item
   WHERE si.id = (item ->> 'id')::uuid
     AND si.sale_id = (p_payload ->> 'id')::uuid
     AND si.discount_mode IS NULL
     AND item ->> 'discount_mode' IN ('percent', 'amount', 'final_price')
     AND si.discount - si.auto_discount - COALESCE((item -> 'pbm' ->> 'discount')::numeric, 0) > 0;
$$;
REVOKE ALL ON FUNCTION app.sync_apply_sale_discount_mode(jsonb) FROM PUBLIC;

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
      PERFORM app.sync_apply_sale_discount_mode(p_payload);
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
    WHEN 'table_layout' THEN
      PERFORM app.sync_apply_table_layout(p_terminal, p_group_id, p_payload);
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

-- Forma de desconto mais usada por pessoa nos últimos 30 dias (vendedor da venda). Empate: percentual,
-- depois valor, depois preço final.
CREATE FUNCTION app.user_discount_mode(p_at timestamptz)
RETURNS TABLE (economic_group_id uuid, user_id uuid, discount_mode text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT DISTINCT ON (u.user_id) u.economic_group_id, u.user_id, u.discount_mode
    FROM (
      SELECT s.economic_group_id, s.sold_by AS user_id, si.discount_mode, pg_catalog.count(*) AS uses
        FROM public.sale s
        JOIN public.sale_item si ON si.sale_id = s.id AND si.deleted_at IS NULL
       WHERE s.deleted_at IS NULL
         AND s.sold_at > p_at - interval '30 days' AND s.sold_at <= p_at
         AND si.discount_mode IS NOT NULL
       GROUP BY 1, 2, 3
    ) u
   ORDER BY u.user_id, u.uses DESC, pg_catalog.array_position(ARRAY['percent', 'amount', 'final_price'], u.discount_mode)
$$;
REVOKE ALL ON FUNCTION app.user_discount_mode(timestamptz) FROM PUBLIC;

-- Hábitos de cada pessoa que usou algo nos 30 dias: ordem das formas de pagamento e forma do desconto.
CREATE FUNCTION app.user_pdv_habits_at(p_at timestamptz)
RETURNS TABLE (economic_group_id uuid, user_id uuid, payment_order uuid[], discount_mode text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(o.economic_group_id, d.economic_group_id), COALESCE(o.user_id, d.user_id),
         COALESCE(o.payment_order, '{}'), d.discount_mode
    FROM app.user_payment_order(p_at) o
    FULL JOIN app.user_discount_mode(p_at) d ON d.user_id = o.user_id
$$;
REVOKE ALL ON FUNCTION app.user_pdv_habits_at(timestamptz) FROM PUBLIC;

-- Grava os hábitos de cada pessoa (só quando mudaram, para não descer à toa): ordem das formas de
-- pagamento e forma do desconto. Quem não usou nada nos 30 dias volta ao padrão.
CREATE OR REPLACE FUNCTION app.compute_user_pdv_habits(p_at timestamptz) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_day date := (p_at AT TIME ZONE 'America/Sao_Paulo')::date;
  v_changed integer := 0;
  v_rows integer;
BEGIN
  INSERT INTO public.user_pdv_habit (economic_group_id, user_id, payment_order, discount_mode, computed_on)
  SELECT n.economic_group_id, n.user_id, n.payment_order, n.discount_mode, v_day
    FROM app.user_pdv_habits_at(p_at) n
   WHERE NOT EXISTS (SELECT 1 FROM public.user_pdv_habit h WHERE h.user_id = n.user_id AND h.deleted_at IS NULL);
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  v_changed := v_changed + v_rows;

  WITH n AS (SELECT * FROM app.user_pdv_habits_at(p_at))
  UPDATE public.user_pdv_habit h
     SET payment_order = COALESCE(n.payment_order, '{}'), discount_mode = n.discount_mode, computed_on = v_day
    FROM public.user_pdv_habit current_habit
    LEFT JOIN n ON n.user_id = current_habit.user_id
   WHERE h.id = current_habit.id AND h.deleted_at IS NULL
     AND (h.payment_order IS DISTINCT FROM COALESCE(n.payment_order, '{}')
          OR h.discount_mode IS DISTINCT FROM n.discount_mode);
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  v_changed := v_changed + v_rows;
  RETURN v_changed;
END;
$$;
REVOKE ALL ON FUNCTION app.compute_user_pdv_habits(timestamptz) FROM PUBLIC;
