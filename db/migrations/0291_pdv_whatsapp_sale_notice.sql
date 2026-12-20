-- Up Migration

-- WhatsApp no fechamento da venda: o caixa avisa que a nota vai por WhatsApp, como já avisa do e-mail.
-- O aviso segue a condição da fila (app.queue_sale_whatsapp e app.whatsapp_queue), em duas partes que
-- já descem ao caixa:
--   * dados da filial: "sale_whatsapp", a mensagem "nota da venda" ligada e o número que envia (o dela
--     ou o de outra filial) conectado;
--   * cliente: "whatsapp_phone_end", os 4 últimos dígitos do telefone que recebe, só de quem autorizou,
--     tem telefone válido e não pediu para não receber.
-- Mudou qualquer uma delas, a filial ou o cliente desce de novo. Caixa de versão anterior ignora os campos.

CREATE FUNCTION app.branch_sends_sale_whatsapp(p_branch_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.branch_whatsapp_notice n
      JOIN public.branch_whatsapp w ON w.branch_id = n.branch_id AND w.deleted_at IS NULL
      JOIN public.branch_whatsapp s ON s.branch_id = COALESCE(w.uses_branch_id, w.branch_id) AND s.deleted_at IS NULL
     WHERE n.branch_id = p_branch_id AND n.kind = 'sale_invoice' AND n.enabled AND n.deleted_at IS NULL
       AND s.status = 'connected')
$$;
REVOKE ALL ON FUNCTION app.branch_sends_sale_whatsapp(uuid) FROM PUBLIC;

CREATE FUNCTION app.customer_whatsapp_phone_end(p_customer_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.right(target.phone, 4)
    FROM public.customer c
    CROSS JOIN LATERAL (SELECT app.whatsapp_customer_phone(c.id) AS phone) AS target
   WHERE c.id = p_customer_id AND c.deleted_at IS NULL AND target.phone IS NOT NULL
     AND app.whatsapp_consent(c.id) AND NOT app.whatsapp_is_blocked(c.economic_group_id, target.phone)
$$;
REVOKE ALL ON FUNCTION app.customer_whatsapp_phone_end(uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.pdv_fiscal_data(p_branch_id uuid, p_terminal_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
           'branch', pg_catalog.jsonb_build_object(
             'id', b.id, 'name', b.name, 'cnpj', b.cnpj, 'state_registration', b.state_registration,
             'state', b.state, 'pmc_region', b.pmc_region, 'postal_code', b.postal_code, 'street', b.street,
             'street_number', b.street_number, 'complement', b.complement, 'district', b.district,
             'city', b.city, 'city_code', b.city_code, 'phone', b.phone
           ),
           'company', pg_catalog.jsonb_build_object(
             'id', c.id, 'legal_name', c.legal_name, 'trade_name', c.trade_name, 'tax_regime', c.tax_regime,
             -- Grupo IBS/CBS da reforma tributária na nota (por empresa).
             'ibs_cbs', c.ibs_cbs_enabled
           ),
           'nfce', pg_catalog.jsonb_build_object(
             'enabled', b.nfce_enabled,
             'environment', b.nfce_environment,
             'contingency_hours', b.nfce_contingency_hours,
             'credential_version', CASE WHEN b.nfce_enabled THEN app.nfce_credential_version(b.id) END,
             -- Responsável técnico da nota (infRespTec); o CSRT desce no envelope do certificado.
             'technical_responsible', app.technical_responsible_public()
           ),
           'offline_zero_stock_minutes', COALESCE(
             (SELECT t.offline_zero_stock_minutes FROM public.terminal t WHERE t.id = p_terminal_id),
             b.offline_zero_stock_minutes
           ),
           'terminal_profile', (SELECT t.profile FROM public.terminal t WHERE t.id = p_terminal_id),
           'fixed_seller_id', (SELECT t.fixed_seller_id FROM public.terminal t WHERE t.id = p_terminal_id),
           -- Formas de entrar aceitas neste caixa.
           'auth_methods', (SELECT pg_catalog.to_jsonb(t.auth_methods) FROM public.terminal t WHERE t.id = p_terminal_id),
           'quote_validity_days', b.quote_validity_days,
           'delivery_fee_product_id', app.delivery_fee_product(c.economic_group_id),
           'return_days', b.return_days,
           -- Margem mínima da venda (vazio: desligada) e se a filial aceita a liberação de quem tem a permissão.
           'min_margin_percent', b.min_margin_percent,
           'min_margin_release', b.min_margin_release,
           -- Faixas da lucratividade do item (vazio: indicador desligado na filial).
           'profit_bands', CASE WHEN b.profit_blue_percent IS NOT NULL THEN pg_catalog.jsonb_build_object(
             'blue', b.profit_blue_percent, 'green', b.profit_green_percent, 'yellow', b.profit_yellow_percent) END,
           'last_return_number', (
             SELECT pg_catalog.max(r.number) FROM public.sale_return r WHERE r.terminal_id = p_terminal_id AND r.deleted_at IS NULL
           ),
           'seller_pin_required', b.seller_pin_required,
           'last_quote_number', (
             SELECT pg_catalog.max(q.number) FROM public.quote q WHERE q.terminal_id = p_terminal_id AND q.deleted_at IS NULL
           ),
           'last_sale_number', (
             SELECT pg_catalog.max(s.number) FROM public.sale s WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ),
           -- Pedidos de reenvio da nota que esperam este caixa.
           'nfce_requests', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', r.id, 'sale_id', r.sale_id, 'requested_at', r.requested_at) ORDER BY r.requested_at)
               FROM public.nfce_resend_request r
              WHERE r.terminal_id = p_terminal_id AND r.status = 'pending' AND r.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Plaquinhas cadastradas da filial: com alguma cadastrada, o orçamento só aceita as ativas.
           'quote_cards', pg_catalog.jsonb_build_object(
             'registered', EXISTS (SELECT 1 FROM public.quote_card qc WHERE qc.branch_id = b.id AND qc.deleted_at IS NULL),
             'active', COALESCE((
               SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('number', qc.number, 'label', qc.label) ORDER BY qc.number)
                 FROM public.quote_card qc
                WHERE qc.branch_id = b.id AND qc.deleted_at IS NULL AND qc.active), '[]'::jsonb)),
           -- A nota da venda vai por WhatsApp ao cliente que autorizou (aviso ao concluir a venda).
           'sale_whatsapp', app.branch_sends_sale_whatsapp(b.id),
           'series', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', s.id, 'model', s.model, 'series', s.series, 'initial_number', s.initial_number,
                      'last_used_number', s.last_used_number) ORDER BY s.model)
               FROM public.terminal_fiscal_series s
              WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ), '[]'::jsonb)
         )
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION app.pdv_customer_data(p_terminal_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN c.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
           'code', c.code, 'person_type', c.person_type, 'name', c.name, 'trade_name', c.trade_name,
           'document', c.document, 'birth_date', c.birth_date, 'phone', c.phone, 'email', c.email,
           'postal_code', c.postal_code, 'street', c.street, 'street_number', c.street_number,
           'complement', c.complement, 'district', c.district, 'city', c.city, 'city_code', c.city_code,
           'state', c.state,
           'state_registration', c.state_registration,
           'ie_indicator', app.customer_ie_indicator(c.ie_indicator, c.state_registration),
           'customer_group_id', c.customer_group_id,
           -- Endereços e telefones (o principal primeiro), para a entrega escolher sem internet.
           'addresses', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', a.id, 'label', a.label, 'postal_code', a.postal_code, 'street', a.street, 'street_number', a.street_number,
                      'complement', a.complement, 'district', a.district, 'city', a.city, 'city_code', a.city_code, 'state', a.state,
                      'reference', a.reference, 'is_primary', a.is_primary) ORDER BY a.is_primary DESC, a.created_at, a.id)
               FROM public.customer_address a WHERE a.customer_id = c.id AND a.deleted_at IS NULL), '[]'::jsonb),
           'phones', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', p.id, 'label', p.label, 'number', p.number, 'whatsapp', p.whatsapp, 'is_primary', p.is_primary)
                      ORDER BY p.is_primary DESC, p.created_at, p.id)
               FROM public.customer_phone p WHERE p.customer_id = c.id AND p.deleted_at IS NULL), '[]'::jsonb),
           -- Compra por e-mail: só o endereço mascarado, e só quando a nota vai mesmo (cliente
           -- autorizou e a filial do terminal envia). É o aviso ao concluir a venda.
           'purchase_email_to', CASE WHEN app.purchase_email_consent(c.id) AND EXISTS (
               SELECT 1 FROM public.terminal t
                 JOIN public.branch_mail_account m ON m.branch_id = t.branch_id AND m.deleted_at IS NULL AND m.send_purchases
                WHERE t.id = p_terminal_id)
             THEN app.mask_email(c.email) END,
           -- Nota por WhatsApp: só o final do telefone, e só de quem a central pode avisar (o resto da
           -- condição é da filial e desce em sale_whatsapp, nos dados dela).
           'whatsapp_phone_end', app.customer_whatsapp_phone_end(c.id),
           'abc_curve', (
             SELECT a.curve FROM public.customer_abc a
              WHERE a.customer_id = c.id AND a.deleted_at IS NULL
                AND a.branch_id = (SELECT t.branch_id FROM public.terminal t WHERE t.id = p_terminal_id)
           ),
           'agreements', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'agreement_id', a.id, 'name', a.name, 'registration', ca.registration,
                      'credit_limit', ca.credit_limit, 'used', app.agreement_used(c.id, a.id)) ORDER BY a.name)
               FROM public.customer_agreement ca
               JOIN public.agreement a ON a.id = ca.agreement_id AND a.deleted_at IS NULL
              WHERE ca.customer_id = c.id AND ca.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Prescritores das receitas do cliente (o mais recente primeiro), sugeridos na próxima receita.
           'prescribers', COALESCE((
             SELECT pg_catalog.jsonb_agg(cp.health_professional_id ORDER BY cp.last_prescribed_at DESC, cp.health_professional_id)
               FROM public.customer_professional cp
               JOIN public.health_professional hp ON hp.id = cp.health_professional_id AND hp.deleted_at IS NULL AND hp.active
              WHERE cp.customer_id = c.id AND cp.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Crediário: limite, parâmetros e parcelas em aberto, para vender e receber sem internet;
           -- as vendas das parcelas (com os produtos) e os números do cliente, para a tela de recebimento.
           'credit', (
             SELECT pg_catalog.jsonb_build_object(
                      'account_id', a.id, 'status', a.status, 'credit_limit', a.credit_limit,
                      'terms', app.credit_terms(a), 'policy', app.credit_policy_json(a.home_branch_id),
                      'installments', app.credit_states(a.id),
                      'sales', app.credit_open_sales(a.id),
                      'stats', app.credit_customer_stats(c.id),
                      'dependents', COALESCE((
                        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                 'id', d.id, 'name', d.name, 'relationship', d.relationship) ORDER BY d.name, d.id)
                          FROM public.customer_dependent d
                         WHERE d.customer_id = c.id AND d.credit_allowed AND d.deleted_at IS NULL
                      ), '[]'::jsonb))
               FROM public.credit_account a WHERE a.customer_id = c.id AND a.deleted_at IS NULL
           )
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.pdv_customer_cache cc
      ON cc.customer_id = ids.id AND cc.terminal_id = p_terminal_id AND cc.deleted_at IS NULL
    LEFT JOIN public.customer c ON c.id = ids.id AND c.deleted_at IS NULL
     AND c.economic_group_id = (
       SELECT co.economic_group_id FROM public.terminal t
         JOIN public.branch b ON b.id = t.branch_id JOIN public.company co ON co.id = b.company_id
        WHERE t.id = p_terminal_id)
     AND (cc.id IS NOT NULL OR app.credit_has_debt(ids.id))
$$;

-- ===== O que faz descer de novo =====

-- A filial ligou ou desligou a mensagem da nota da venda.
CREATE FUNCTION app.track_sale_whatsapp_notice() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.kind = 'sale_invoice' AND (TG_OP = 'INSERT' OR NEW.enabled IS DISTINCT FROM OLD.enabled OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at) THEN
    PERFORM app.mark_sync_change('fiscal', NEW.branch_id, NEW.economic_group_id, NEW.branch_id);
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.track_sale_whatsapp_notice() FROM PUBLIC;
CREATE TRIGGER track_sync_change AFTER INSERT OR UPDATE ON branch_whatsapp_notice
  FOR EACH ROW EXECUTE FUNCTION app.track_sale_whatsapp_notice();

-- O número conectou, caiu ou mudou de dono: a filial e as que enviam por ele. A conferência da conexão
-- grava a linha mesmo sem mudar a situação; essas gravações não fazem nada descer.
CREATE FUNCTION app.track_branch_whatsapp() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' OR (NEW.status = 'connected') <> (OLD.status = 'connected')
     OR NEW.uses_branch_id IS DISTINCT FROM OLD.uses_branch_id OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at THEN
    PERFORM app.mark_sync_change('fiscal', target.branch_id, NEW.economic_group_id, target.branch_id)
       FROM (SELECT NEW.branch_id
              UNION
             SELECT w.branch_id FROM public.branch_whatsapp w WHERE w.uses_branch_id = NEW.branch_id AND w.deleted_at IS NULL) AS target;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.track_branch_whatsapp() FROM PUBLIC;
CREATE TRIGGER track_sync_change AFTER INSERT OR UPDATE ON branch_whatsapp
  FOR EACH ROW EXECUTE FUNCTION app.track_branch_whatsapp();

-- Decisão nova do cliente: a do WhatsApp também faz o cliente descer (antes, só a do e-mail).
CREATE OR REPLACE FUNCTION app.track_purchase_email_consent() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.purpose IN ('purchase_email', 'whatsapp') THEN
    PERFORM app.mark_sync_change('customer', NEW.customer_id, NEW.economic_group_id, NULL);
  END IF;
  RETURN NULL;
END;
$$;

-- Número que entrou na lista de quem não recebe, ou saiu dela: os clientes que o usam.
CREATE FUNCTION app.track_whatsapp_blocked_number() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at THEN
    PERFORM app.mark_sync_change('customer', target.customer_id, NEW.economic_group_id, NULL)
       FROM (SELECT DISTINCT e.customer_id FROM public.customer_consent_event e
              WHERE e.economic_group_id = NEW.economic_group_id AND e.purpose = 'whatsapp' AND e.granted AND e.deleted_at IS NULL) AS target
      WHERE app.whatsapp_customer_phone(target.customer_id) = NEW.phone;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.track_whatsapp_blocked_number() FROM PUBLIC;
CREATE TRIGGER track_sync_change AFTER INSERT OR UPDATE ON whatsapp_blocked_number
  FOR EACH ROW EXECUTE FUNCTION app.track_whatsapp_blocked_number();
