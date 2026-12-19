-- WhatsApp (entrega 2, parte C): mensagem avulsa pelo cadastro do cliente e do fornecedor.
--
-- Uma pessoa com a permissão whatsapp.send escreve um texto livre para UM cliente ou UM fornecedor.
-- Não há envio para várias pessoas: cada chamada põe uma mensagem na fila, para o telefone que está
-- no cadastro (a tela não escolhe o número). A mensagem segue as mesmas regras da fila: ritmo e
-- horário da filial, lista de quem não recebe e prazo de 48 horas.
--   * Cliente: só recebe quem autorizou o WhatsApp no cadastro (consentimento 'whatsapp').
--   * Fornecedor: vai para o telefone do cadastro; é contato comercial, sem consentimento.
--   * Enquanto houver uma mensagem avulsa na fila para a pessoa, outra não entra (evita o envio em
--     dobro por engano).

INSERT INTO permission (code, module, name) VALUES
  ('whatsapp.send', 'Administração', 'Enviar mensagem de WhatsApp pelo cadastro do cliente e do fornecedor');

ALTER TABLE whatsapp_message DROP CONSTRAINT whatsapp_message_kind_check;
ALTER TABLE whatsapp_message ADD CONSTRAINT whatsapp_message_kind_check
  CHECK (kind IN ('test', 'sale_invoice', 'credit_due', 'credit_overdue', 'manual'));
ALTER TABLE whatsapp_message ADD COLUMN supplier_id uuid REFERENCES supplier (id);
ALTER TABLE whatsapp_message ADD CONSTRAINT whatsapp_message_recipient_check CHECK (customer_id IS NULL OR supplier_id IS NULL);
CREATE INDEX whatsapp_message_supplier_idx ON whatsapp_message (supplier_id) WHERE supplier_id IS NOT NULL;

-- A pessoa de destino, conferindo que quem pede pode ver o cadastro. Devolve o nome e o telefone já
-- no formato do WhatsApp (NULL quando o cadastro não tem telefone válido).
CREATE FUNCTION app.whatsapp_recipient_row(p_target text, p_id uuid, OUT name text, OUT phone text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_target = 'customer' THEN
    IF NOT (app.has_permission_anywhere('customers.view') OR app.has_permission_anywhere('customers.manage')) THEN
      RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'customers.view.';
    END IF;
    SELECT c.name, app.whatsapp_customer_phone(c.id) INTO name, phone FROM public.customer c
     WHERE c.id = p_id AND c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL;
  ELSIF p_target = 'supplier' THEN
    IF NOT (app.has_permission_anywhere('purchases.view') OR app.has_permission_anywhere('purchases.manage')) THEN
      RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'purchases.view.';
    END IF;
    SELECT COALESCE(NULLIF(s.trade_name, ''), s.legal_name), app.whatsapp_phone(s.phone) INTO name, phone FROM public.supplier s
     WHERE s.id = p_id AND s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL;
  ELSE
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Destino da mensagem avulsa.';
  END IF;
  IF name IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('%s %s.', p_target, p_id);
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION app.whatsapp_recipient_row(text, uuid) FROM PUBLIC;

-- O que a tela do cadastro precisa para oferecer o envio: se a pessoa pode enviar, o telefone
-- (mascarado), a autorização do cliente, as filiais por onde pode sair e as últimas mensagens
-- avulsas para este destino.
CREATE FUNCTION app.whatsapp_recipient(p_target text, p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row record;
  v_group uuid := app.current_user_group();
BEGIN
  IF NOT app.has_permission_anywhere('whatsapp.send') THEN
    RETURN pg_catalog.jsonb_build_object('can_send', false);
  END IF;
  SELECT * INTO v_row FROM app.whatsapp_recipient_row(p_target, p_id);
  RETURN pg_catalog.jsonb_build_object(
    'can_send', true,
    'phone', app.mask_phone(v_row.phone),
    'consent', CASE WHEN p_target = 'customer' THEN app.whatsapp_consent(p_id) END,
    'blocked', v_row.phone IS NOT NULL AND app.whatsapp_is_blocked(v_group, v_row.phone),
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'branch_id', b.id, 'branch_name', b.name, 'connected', COALESCE(s.status = 'connected', false)) ORDER BY b.name, b.id)
        FROM public.branch b
        JOIN public.branch_whatsapp w ON w.branch_id = b.id AND w.deleted_at IS NULL
        LEFT JOIN public.branch_whatsapp s ON s.branch_id = COALESCE(w.uses_branch_id, w.branch_id) AND s.deleted_at IS NULL
       WHERE b.deleted_at IS NULL AND b.id = ANY (app.permitted_branch_ids('whatsapp.send')::uuid[])), '[]'::jsonb),
    'recent', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(x) ORDER BY x.created_at DESC)
        FROM (
          SELECT m.id, m.body, m.status, m.last_error, m.created_at, u.name AS requested_by, b.name AS branch_name
            FROM public.whatsapp_message m
            JOIN public.branch b ON b.id = m.branch_id
            LEFT JOIN public.user_account u ON u.id = m.requested_by
           WHERE m.economic_group_id = v_group AND m.deleted_at IS NULL AND m.kind = 'manual'
             AND ((p_target = 'customer' AND m.customer_id = p_id) OR (p_target = 'supplier' AND m.supplier_id = p_id))
             AND m.branch_id = ANY (app.permitted_branch_ids('whatsapp.send')::uuid[])
           ORDER BY m.created_at DESC LIMIT 5
        ) x), '[]'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION app.whatsapp_recipient(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.whatsapp_recipient(text, uuid) TO farmaerp_app;

-- Põe a mensagem avulsa na fila da filial. Uma chamada, uma pessoa, uma mensagem.
CREATE FUNCTION app.whatsapp_send(p_branch_id uuid, p_target text, p_id uuid, p_body text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('whatsapp.send', p_branch_id);
  v_sender public.branch_whatsapp;
  v_row record;
  v_id uuid;
BEGIN
  SELECT * INTO v_row FROM app.whatsapp_recipient_row(p_target, p_id);
  SELECT * INTO v_sender FROM public.branch_whatsapp w WHERE w.branch_id = v_branch.id AND w.deleted_at IS NULL;
  IF v_sender.id IS NULL THEN
    RAISE EXCEPTION 'Esta filial ainda não tem WhatsApp ligado.' USING ERRCODE = 'FA365', DETAIL = pg_catalog.format('Filial %s.', p_branch_id);
  END IF;
  IF v_row.phone IS NULL THEN
    RAISE EXCEPTION 'O cadastro não tem um telefone válido para o WhatsApp.' USING ERRCODE = 'FA377', DETAIL = pg_catalog.format('%s %s.', p_target, p_id);
  END IF;
  IF p_target = 'customer' AND NOT app.whatsapp_consent(p_id) THEN
    RAISE EXCEPTION 'O cliente não autorizou receber mensagens pelo WhatsApp.' USING ERRCODE = 'FA378', DETAIL = pg_catalog.format('Cliente %s.', p_id);
  END IF;
  IF p_body IS NULL OR pg_catalog.length(pg_catalog.btrim(p_body)) NOT BETWEEN 1 AND 4096 THEN
    RAISE EXCEPTION 'A mensagem está vazia ou é longa demais.' USING ERRCODE = 'FA368', DETAIL = 'Texto da mensagem.';
  END IF;
  IF app.whatsapp_is_blocked(v_sender.economic_group_id, v_row.phone) THEN
    RAISE EXCEPTION 'Este número pediu para não receber mensagens.' USING ERRCODE = 'FA366', DETAIL = 'Número na lista de quem não recebe.';
  END IF;
  -- Uma de cada vez por pessoa: a trava evita duas chamadas ao mesmo tempo.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_send:' || p_id::text, 0));
  IF EXISTS (SELECT 1 FROM public.whatsapp_message m
              WHERE m.kind = 'manual' AND m.status = 'pending' AND m.deleted_at IS NULL
                AND m.economic_group_id = v_sender.economic_group_id
                AND ((p_target = 'customer' AND m.customer_id = p_id) OR (p_target = 'supplier' AND m.supplier_id = p_id))) THEN
    RAISE EXCEPTION 'Já existe uma mensagem na fila para esta pessoa.' USING ERRCODE = 'FA379', DETAIL = pg_catalog.format('%s %s.', p_target, p_id);
  END IF;
  INSERT INTO public.whatsapp_message (
    economic_group_id, branch_id, sender_branch_id, kind, requested_by, to_phone, to_name, body, customer_id, supplier_id)
  VALUES (
    v_sender.economic_group_id, v_branch.id, COALESCE(v_sender.uses_branch_id, v_branch.id), 'manual', app.current_user_id(),
    v_row.phone, pg_catalog.left(v_row.name, 120), pg_catalog.btrim(p_body),
    CASE WHEN p_target = 'customer' THEN p_id END, CASE WHEN p_target = 'supplier' THEN p_id END)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION app.whatsapp_send(uuid, text, uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.whatsapp_send(uuid, text, uuid, text) TO farmaerp_app;
