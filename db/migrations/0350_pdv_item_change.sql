-- Up Migration

-- Excluir item e diminuir a quantidade na venda em andamento (pedido de 26/12): uma permissão por ação
-- e por tela (caixa e autoatendimento). O orçamento segue livre. Quem não tem a permissão chama o
-- supervisor; no autoatendimento o PDV pede sempre o código e o PIN.
-- Permissão nova não entra em nenhum perfil: cada rede dá em Perfis.

INSERT INTO permission (code, module, name) VALUES
  ('pdv.sale_item_remove', 'Vendas', 'Excluir item da venda em andamento no caixa'),
  ('pdv.sale_item_reduce', 'Vendas', 'Diminuir a quantidade de um item da venda em andamento no caixa'),
  ('pdv.self_service_item_remove', 'Vendas', 'Excluir item da venda em andamento no autoatendimento'),
  ('pdv.self_service_item_reduce', 'Vendas', 'Diminuir a quantidade de um item da venda em andamento no autoatendimento');

-- Itens excluídos ou diminuídos antes de concluir a venda. Só sobem do terminal; ninguém altera.
CREATE TABLE pdv_item_change (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  screen text NOT NULL CONSTRAINT pdv_item_change_screen_check CHECK (screen IN ('cashier', 'self_service')),
  action text NOT NULL CONSTRAINT pdv_item_change_action_check CHECK (action IN ('remove', 'reduce')),
  product_id uuid NOT NULL REFERENCES product (id),
  previous_quantity numeric(14, 3) NOT NULL,
  -- Quantidade que ficou na venda: zero quando o item foi excluído.
  quantity numeric(14, 3) NOT NULL,
  -- Valor que saiu da venda: preço × quantidade retirada, sem os descontos.
  amount numeric(15, 2) NOT NULL CONSTRAINT pdv_item_change_amount_check CHECK (amount >= 0),
  -- Quem estava no terminal e, quando precisou, quem liberou.
  user_id uuid NOT NULL REFERENCES user_account (id),
  authorized_by uuid REFERENCES user_account (id),
  changed_at timestamptz NOT NULL,
  -- release_permission: quem respondeu não tinha a permissão da tela.
  alert text CONSTRAINT pdv_item_change_alert_check CHECK (alert IN ('release_permission')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT pdv_item_change_quantity_check CHECK (
    previous_quantity > quantity AND ((action = 'remove' AND quantity = 0) OR (action = 'reduce' AND quantity > 0))),
  CONSTRAINT pdv_item_change_self_check CHECK (authorized_by IS NULL OR authorized_by <> user_id)
);
CREATE INDEX pdv_item_change_branch_idx ON pdv_item_change (branch_id, changed_at DESC);
CREATE INDEX pdv_item_change_user_idx ON pdv_item_change (user_id, changed_at DESC);
CREATE INDEX pdv_item_change_terminal_id_idx ON pdv_item_change (terminal_id);
CREATE INDEX pdv_item_change_product_id_idx ON pdv_item_change (product_id);
CREATE INDEX pdv_item_change_authorized_by_idx ON pdv_item_change (authorized_by);
CALL app.apply_table_standard('public.pdv_item_change');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON pdv_item_change
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'terminal_id', 'screen', 'action', 'product_id', 'previous_quantity', 'quantity', 'amount',
    'user_id', 'authorized_by', 'changed_at', 'alert'
  );
CREATE POLICY pdv_item_change_select ON pdv_item_change FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[]));
CREATE VIEW v_pdv_item_change WITH (security_invoker = true) AS
  SELECT * FROM pdv_item_change WHERE deleted_at IS NULL;
GRANT SELECT ON pdv_item_change, v_pdv_item_change TO farmaerp_app;

-- Exclusão ou redução vinda do PDV.
CREATE FUNCTION app.sync_apply_item_change(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_id uuid;
  v_person uuid;
  v_authorizer uuid;
  v_product uuid;
  v_before numeric;
  v_after numeric;
  v_permission text;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR COALESCE(p_payload ->> 'id', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR COALESCE(p_payload ->> 'user_id', '') !~ uuid_any
     OR COALESCE(p_payload ->> 'product_id', '') !~ uuid_any
     OR (p_payload ->> 'authorized_by') !~ uuid_any
     OR p_payload ->> 'authorized_by' = p_payload ->> 'user_id'
     OR COALESCE(p_payload ->> 'screen', '') NOT IN ('cashier', 'self_service')
     OR COALESCE(p_payload ->> 'action', '') NOT IN ('remove', 'reduce')
     OR pg_catalog.jsonb_typeof(p_payload -> 'previous_quantity') IS DISTINCT FROM 'number'
     OR (p_payload ->> 'previous_quantity') !~ '^\d{1,11}(\.\d{1,3})?$'
     OR pg_catalog.jsonb_typeof(p_payload -> 'quantity') IS DISTINCT FROM 'number'
     OR (p_payload ->> 'quantity') !~ '^\d{1,11}(\.\d{1,3})?$'
     OR pg_catalog.jsonb_typeof(p_payload -> 'amount') IS DISTINCT FROM 'number'
     OR (p_payload ->> 'amount') !~ '^\d{1,13}(\.\d{1,2})?$'
     OR COALESCE(p_payload ->> 'changed_at', '') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$' THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Item excluído ou diminuído fora do formato.';
  END IF;
  v_id := (p_payload ->> 'id')::uuid;
  v_person := (p_payload ->> 'user_id')::uuid;
  v_authorizer := (p_payload ->> 'authorized_by')::uuid;
  v_product := (p_payload ->> 'product_id')::uuid;
  v_before := (p_payload ->> 'previous_quantity')::numeric;
  v_after := (p_payload ->> 'quantity')::numeric;
  IF v_after >= v_before OR (p_payload ->> 'action' = 'remove') <> (v_after = 0) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Quantidade do item excluído ou diminuído não confere.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.pdv_item_change c WHERE c.id = v_id) THEN
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('pdv_item_change %s.', v_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = v_person AND u.economic_group_id = p_group_id)
     OR (v_authorizer IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.user_account u WHERE u.id = v_authorizer AND u.economic_group_id = p_group_id))
     OR NOT EXISTS (SELECT 1 FROM public.product p WHERE p.id = v_product AND p.economic_group_id = p_group_id) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Pessoa ou produto do item alterado fora do grupo.';
  END IF;
  v_permission := CASE p_payload ->> 'screen' WHEN 'cashier' THEN 'pdv.sale_item_' ELSE 'pdv.self_service_item_' END || (p_payload ->> 'action');
  INSERT INTO public.pdv_item_change (
    id, economic_group_id, branch_id, terminal_id, screen, action, product_id, previous_quantity, quantity, amount,
    user_id, authorized_by, changed_at, alert
  ) VALUES (
    v_id, p_group_id, p_terminal.branch_id, p_terminal.id, p_payload ->> 'screen', p_payload ->> 'action', v_product, v_before, v_after,
    (p_payload ->> 'amount')::numeric, v_person, v_authorizer, (p_payload ->> 'changed_at')::timestamptz,
    CASE WHEN NOT app.user_has_permission(COALESCE(v_authorizer, v_person), v_permission, p_terminal.branch_id)
      THEN 'release_permission' END
  );
END;
$$;

-- Igual à 0342, com os itens excluídos ou diminuídos.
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
    WHEN 'credit_receipt' THEN
      PERFORM app.sync_apply_credit_receipt(p_terminal, p_group_id, p_payload);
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
    WHEN 'purchase_request' THEN
      PERFORM app.sync_apply_purchase_request(p_terminal, p_group_id, p_payload);
    WHEN 'sale_print' THEN
      PERFORM app.sync_apply_sale_print(p_terminal, p_group_id, p_payload);
    WHEN 'screen_usage' THEN
      PERFORM app.sync_apply_screen_usage(p_terminal, p_group_id, p_payload);
    WHEN 'item_change' THEN
      PERFORM app.sync_apply_item_change(p_terminal, p_group_id, p_payload);
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
