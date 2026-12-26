-- Up Migration

-- Motivos padrão no caixa (entrega 3 do pedido de 26/12). Descem junto com a configuração da filial, que
-- todo terminal já guarda: o campo de motivo funciona sem internet, e o PDV antigo ignora a parte nova.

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
           -- Motivos padrão das telas do caixa (só os ativos), para o campo de motivo funcionar sem internet.
           'reasons', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'reason', sr.reason, 'places', sr.places, 'default_places', sr.default_places) ORDER BY sr.reason)
               FROM public.standard_reason sr
              WHERE sr.economic_group_id = c.economic_group_id AND sr.active AND sr.deleted_at IS NULL
           ), '[]'::jsonb),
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

-- Mudou o cadastro: a configuração desce de novo para todos os caixas do cliente.
CREATE FUNCTION app.track_standard_reason() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.economic_group_id IS NOT NULL THEN
    PERFORM app.mark_sync_change('fiscal', NEW.economic_group_id, NEW.economic_group_id, NULL);
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER track_sync_change AFTER INSERT OR UPDATE ON standard_reason
  FOR EACH ROW EXECUTE FUNCTION app.track_standard_reason();

-- Os que já existem descem na próxima sincronização.
SELECT app.mark_sync_change('fiscal', g.id, g.id, NULL) FROM economic_group g WHERE g.deleted_at IS NULL;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
