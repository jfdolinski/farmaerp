-- Up Migration

-- Cadastro das plaquinhas do orçamento (cartões numerados da loja), por filial.
--   1. A retaguarda cadastra as plaquinhas de cada filial (uma ou uma faixa, "de 1 a 50"), com um
--      nome opcional (ex.: a cor) e ativa ou não. Exclusão é lógica.
--   2. As ativas descem para o PDV com os dados da filial. Com alguma plaquinha cadastrada, o
--      orçamento só aceita as ativas e mostra a lista para escolher; filial sem nenhuma cadastrada
--      continua como antes (número livre de 1 a 9999).
--   3. A regra de uma plaquinha por orçamento aberto e a busca pelo número no caixa não mudam.
--   4. A lista da retaguarda mostra se a plaquinha está num orçamento aberto (e qual).

INSERT INTO permission (code, module, name) VALUES
  ('sales.quote_cards', 'Vendas', 'Cadastrar as plaquinhas do orçamento');

CREATE TABLE quote_card (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  number integer NOT NULL CONSTRAINT quote_card_number_check CHECK (number BETWEEN 1 AND 9999),
  label text CONSTRAINT quote_card_label_check CHECK (label IS NULL OR (btrim(label) <> '' AND pg_catalog.char_length(label) <= 40)),
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX quote_card_branch_number_key ON quote_card (branch_id, number) WHERE deleted_at IS NULL;
CREATE INDEX quote_card_economic_group_id_idx ON quote_card (economic_group_id);
CALL app.apply_table_standard('public.quote_card');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON quote_card
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'number');
CREATE POLICY quote_card_select ON quote_card FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_quote_card WITH (security_invoker = true) AS
  SELECT * FROM quote_card WHERE deleted_at IS NULL;
GRANT SELECT ON quote_card, v_quote_card TO farmaerp_app;

-- Mudou uma plaquinha: os dados da filial descem de novo para os PDVs dela.
CREATE FUNCTION app.track_quote_card() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.mark_sync_change('fiscal', NEW.branch_id, NEW.economic_group_id, NEW.branch_id);
  RETURN NULL;
END;
$$;
CREATE TRIGGER track_sync_change AFTER INSERT OR UPDATE ON quote_card
  FOR EACH ROW EXECUTE FUNCTION app.track_quote_card();

-- Plaquinhas da filial para a retaguarda, com o orçamento aberto que está em cada uma.
CREATE FUNCTION app.quote_cards(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_branch_permission('sales.quote_cards', p_branch_id);
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', qc.id, 'number', qc.number, 'label', qc.label, 'active', qc.active, 'updated_at', qc.updated_at,
             'open_quote', (
               SELECT pg_catalog.jsonb_build_object('code', q.code, 'quoted_at', q.quoted_at, 'seller_name', u.name)
                 FROM public.quote q JOIN public.user_account u ON u.id = q.seller_id
                WHERE q.branch_id = qc.branch_id AND q.card_number = qc.number AND q.status = 'open' AND q.deleted_at IS NULL
                ORDER BY q.quoted_at DESC LIMIT 1)) ORDER BY qc.number)
      FROM public.quote_card qc
     WHERE qc.branch_id = p_branch_id AND qc.deleted_at IS NULL), '[]'::jsonb);
END;
$$;

-- Cadastra as plaquinhas de uma faixa (de p_from a p_to, até 500 de uma vez). As que já existem
-- ficam como estão. Devolve quantas foram criadas.
CREATE FUNCTION app.create_quote_cards(p_branch_id uuid, p_from integer, p_to integer, p_label text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('sales.quote_cards', p_branch_id);
  group_id uuid := app.current_user_group();
  created integer;
BEGIN
  IF p_from IS NULL OR p_to IS NULL OR p_from < 1 OR p_to > 9999 OR p_to < p_from OR p_to - p_from >= 500 THEN
    RAISE EXCEPTION 'A faixa ou o nome da plaquinha é inválido.'
      USING ERRCODE = 'FA298', DETAIL = pg_catalog.format('De %s a %s.', p_from, p_to);
  END IF;
  INSERT INTO public.quote_card (economic_group_id, branch_id, number, label, updated_by)
  SELECT group_id, target.id, n, NULLIF(btrim(COALESCE(p_label, '')), ''), app.current_user_id()
    FROM pg_catalog.generate_series(p_from, p_to) AS n
   WHERE NOT EXISTS (SELECT 1 FROM public.quote_card qc WHERE qc.branch_id = target.id AND qc.number = n AND qc.deleted_at IS NULL);
  GET DIAGNOSTICS created = ROW_COUNT;
  RETURN created;
END;
$$;

-- Muda o nome, liga ou desliga, ou exclui (lógico) uma plaquinha.
CREATE FUNCTION app.update_quote_card(p_id uuid, p_label text, p_active boolean, p_delete boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  card public.quote_card;
BEGIN
  SELECT * INTO card FROM public.quote_card qc
   WHERE qc.id = p_id AND qc.deleted_at IS NULL AND qc.economic_group_id = app.current_user_group() FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('quote_card %s.', p_id);
  END IF;
  PERFORM app.require_branch_permission('sales.quote_cards', card.branch_id);
  UPDATE public.quote_card
     SET label = NULLIF(btrim(COALESCE(p_label, '')), ''),
         active = COALESCE(p_active, active),
         deleted_at = CASE WHEN p_delete THEN pg_catalog.now() END,
         updated_by = app.current_user_id()
   WHERE id = card.id;
END;
$$;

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

REVOKE ALL ON FUNCTION app.track_quote_card() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.quote_cards(uuid), app.create_quote_cards(uuid, integer, integer, text),
  app.update_quote_card(uuid, text, boolean, boolean) TO farmaerp_app;
