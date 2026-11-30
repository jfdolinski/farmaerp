-- Up Migration

-- Reforma tributária na nota: a Sefaz já recusa a NFC-e do regime normal sem o grupo IBS/CBS
-- (cStat 1115 "IBS/CBS nao informado", na homologação do PR). O motor fiscal já monta o grupo com a
-- tributação do Catálogo; agora ele é ligado por empresa: ligado no regime normal (CRT 3) e
-- desligado no Simples, que em 2026 ainda não informa. Muda junto com o regime, na tela Fiscal.
-- Os códigos novos da Sefaz têm 4 dígitos (1115): as notas, os eventos e a NF-e da central passam a
-- aceitar 3 ou 4 (antes a central recusava a nota recusada com FA735).

ALTER TABLE company ADD COLUMN ibs_cbs_enabled boolean NOT NULL DEFAULT false;
UPDATE company SET ibs_cbs_enabled = true WHERE tax_regime = 3;
CREATE OR REPLACE VIEW v_company WITH (security_invoker = true) AS SELECT * FROM company WHERE deleted_at IS NULL;

ALTER TABLE fiscal_document DROP CONSTRAINT fiscal_document_status_code_check;
ALTER TABLE fiscal_document ADD CONSTRAINT fiscal_document_status_code_check CHECK (status_code ~ '^[0-9]{3,4}$');
ALTER TABLE fiscal_event DROP CONSTRAINT fiscal_event_status_code_check;
ALTER TABLE fiscal_event ADD CONSTRAINT fiscal_event_status_code_check CHECK (status_code ~ '^[0-9]{3,4}$');
ALTER TABLE central_nfe DROP CONSTRAINT central_nfe_status_code_check;
ALTER TABLE central_nfe ADD CONSTRAINT central_nfe_status_code_check CHECK (status_code ~ '^[0-9]{3,4}$');

-- O regime e o IBS/CBS mudam juntos (vazio: o IBS/CBS fica como está).
DROP FUNCTION app.set_company_tax_regime(uuid, smallint);
CREATE FUNCTION app.set_company_tax_regime(p_company_id uuid, p_regime smallint, p_ibs_cbs boolean DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.company_has_permission(p_company_id, 'fiscal.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('fiscal.manage na empresa %s.', p_company_id);
  END IF;
  IF p_regime IS NULL THEN
    RAISE EXCEPTION 'O regime tributário informado é inválido.'
      USING ERRCODE = 'FA917', DETAIL = pg_catalog.format('Empresa %s.', p_company_id);
  END IF;
  UPDATE public.company c SET tax_regime = p_regime, ibs_cbs_enabled = COALESCE(p_ibs_cbs, c.ibs_cbs_enabled)
   WHERE c.id = p_company_id AND c.deleted_at IS NULL;
END;
$$;

DROP FUNCTION app.fiscal_overview();
CREATE FUNCTION app.fiscal_overview()
RETURNS TABLE (
  company_id uuid, company_name text, cnpj_root text, tax_regime smallint, branch_id uuid, branch_name text,
  branch_cnpj text, state text, state_registration text, certificate_subject text, certificate_cnpj text,
  certificate_valid_to timestamptz, certificate_days_left integer, certificate_updated_at timestamptz,
  certificate_author text, csc_id text, csc_updated_at timestamptz, can_regime boolean, can_manage boolean, can_certificate boolean,
  ibs_cbs boolean
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT c.id, c.trade_name, c.cnpj_root::text, c.tax_regime, b.id, b.name, b.cnpj::text, b.state::text,
         b.state_registration, bc.subject_name, bc.cnpj, bc.valid_to,
         CASE WHEN bc.valid_to IS NULL THEN NULL
              ELSE (bc.valid_to::date - app.local_today())::integer END,
         bc.created_at, u.name, cs.csc_id, cs.created_at,
         app.company_has_permission(c.id, 'fiscal.manage'), app.has_permission('fiscal.manage', b.id), app.has_permission('fiscal.certificate', b.id),
         c.ibs_cbs_enabled
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.deleted_at IS NULL
    LEFT JOIN public.v_branch_certificate bc ON bc.branch_id = b.id
    LEFT JOIN public.user_account u ON u.id = bc.updated_by
    LEFT JOIN public.v_branch_csc cs ON cs.branch_id = b.id
   WHERE b.deleted_at IS NULL
     AND (app.has_permission('fiscal.view', b.id) OR app.has_permission('fiscal.manage', b.id)
          OR app.has_permission('fiscal.certificate', b.id))
   ORDER BY c.trade_name, b.name
$$;

CREATE OR REPLACE FUNCTION app.pdv_fiscal_data(p_branch_id uuid, p_terminal_id uuid)
RETURNS jsonb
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
             'credential_version', CASE WHEN b.nfce_enabled THEN app.nfce_credential_version(b.id) END
           ),
           'offline_zero_stock_minutes', COALESCE(
             (SELECT t.offline_zero_stock_minutes FROM public.terminal t WHERE t.id = p_terminal_id),
             b.offline_zero_stock_minutes
           ),
           'terminal_profile', (SELECT t.profile FROM public.terminal t WHERE t.id = p_terminal_id),
           'fixed_seller_id', (SELECT t.fixed_seller_id FROM public.terminal t WHERE t.id = p_terminal_id),
           'quote_validity_days', b.quote_validity_days,
           'delivery_fee_product_id', app.delivery_fee_product(c.economic_group_id),
           'return_days', b.return_days,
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

REVOKE ALL ON FUNCTION app.set_company_tax_regime(uuid, smallint, boolean), app.fiscal_overview() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_company_tax_regime(uuid, smallint, boolean), app.fiscal_overview() TO farmaerp_app;
