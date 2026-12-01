-- Up Migration

-- Responsável técnico na nota (grupo infRespTec, NT 2018.005 v1.52, Portal da NF-e, 10/07/2025).
-- O responsável técnico é a empresa do sistema emissor (a do FarmaERP): CNPJ, contato, e-mail e
-- telefone, iguais para todos os clientes, cadastrados pelo administrador da plataforma.
-- Em algumas UFs vai também o CSRT (código de segurança que a Sefaz da UF fornece ao responsável
-- técnico; na nota vai só o id e o hash). No PR ele é obrigatório desde 19/01/2026 em homologação e
-- 23/02/2026 em produção: sem ele a nota é recusada (972 sem o grupo, 975 sem o CSRT).
-- O CSRT é segredo: fica cifrado com a chave do servidor (como o CSC) e desce ao caixa no mesmo
-- envelope do certificado, cifrado para a chave daquele caixa. Trocar o CSRT muda a versão da
-- credencial e o caixa busca de novo.

CREATE TABLE technical_responsible (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  cnpj text NOT NULL CONSTRAINT technical_responsible_cnpj_check CHECK (cnpj ~ '^[0-9A-Z]{12}[0-9]{2}$'),
  contact text NOT NULL CONSTRAINT technical_responsible_contact_check CHECK (pg_catalog.length(contact) BETWEEN 2 AND 60),
  email text NOT NULL CONSTRAINT technical_responsible_email_check
    CHECK (pg_catalog.length(email) BETWEEN 6 AND 60 AND email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
  phone text NOT NULL CONSTRAINT technical_responsible_phone_check CHECK (phone ~ '^[0-9]{6,14}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
-- Um só responsável técnico em uso.
CREATE UNIQUE INDEX technical_responsible_single_key ON technical_responsible ((true)) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.technical_responsible');
CREATE POLICY technical_responsible_select ON technical_responsible FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_technical_responsible WITH (security_invoker = true) AS
  SELECT * FROM technical_responsible WHERE deleted_at IS NULL;
GRANT SELECT ON technical_responsible, v_technical_responsible TO farmaerp_app;

-- CSRT por UF (a Sefaz permite até 5 por UF; vale um por vez). Troca: a linha velha sai, entra outra.
CREATE TABLE technical_responsible_csrt (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  state text NOT NULL CONSTRAINT technical_responsible_csrt_state_check CHECK (state ~ '^[A-Z]{2}$'),
  csrt_id smallint NOT NULL CONSTRAINT technical_responsible_csrt_id_check CHECK (csrt_id BETWEEN 1 AND 99),
  encrypted_token bytea NOT NULL CONSTRAINT technical_responsible_csrt_token_check CHECK (pg_catalog.octet_length(encrypted_token) BETWEEN 30 AND 1024),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX technical_responsible_csrt_state_key ON technical_responsible_csrt (state) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.technical_responsible_csrt');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON technical_responsible_csrt
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('state', 'csrt_id', 'encrypted_token');
CREATE POLICY technical_responsible_csrt_select ON technical_responsible_csrt FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_technical_responsible_csrt WITH (security_invoker = true) AS
  SELECT * FROM technical_responsible_csrt WHERE deleted_at IS NULL;
GRANT SELECT ON technical_responsible_csrt, v_technical_responsible_csrt TO farmaerp_app;

-- A entrega ao caixa guarda também o CSRT que foi junto (vazio: a UF da filial não tem CSRT).
ALTER TABLE terminal_credential_delivery ADD COLUMN csrt_id uuid REFERENCES technical_responsible_csrt (id);
CREATE INDEX terminal_credential_delivery_csrt_idx ON terminal_credential_delivery (csrt_id);
CREATE OR REPLACE VIEW v_terminal_credential_delivery WITH (security_invoker = true) AS
  SELECT * FROM terminal_credential_delivery WHERE deleted_at IS NULL;
DROP TRIGGER block_immutable_columns ON terminal_credential_delivery;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON terminal_credential_delivery
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'terminal_id', 'branch_id', 'certificate_id', 'csc_id', 'csrt_id', 'fiscal_key', 'deleted_at'
  );

-- Dados públicos do responsável técnico, como vão na nota (vazio: ainda não cadastrado).
CREATE FUNCTION app.technical_responsible_public() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('cnpj', r.cnpj, 'contact', r.contact, 'email', r.email, 'phone', r.phone)
    FROM public.technical_responsible r
   WHERE r.deleted_at IS NULL
$$;

-- CSRT em uso na UF.
CREATE FUNCTION app.state_csrt(p_state text) RETURNS public.technical_responsible_csrt
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT k.* FROM public.technical_responsible_csrt k
   WHERE k.state = pg_catalog.upper(pg_catalog.btrim(p_state)) AND k.deleted_at IS NULL
$$;

-- Tela da plataforma: o cadastro, as UFs com CSRT (nunca o código) e as UFs que emitem nota.
CREATE FUNCTION app.technical_responsible() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  RETURN pg_catalog.jsonb_build_object(
    'responsible', app.technical_responsible_public(),
    'csrt', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('state', k.state, 'csrt_id', k.csrt_id, 'updated_at', k.created_at)
                                  ORDER BY k.state)
        FROM public.technical_responsible_csrt k WHERE k.deleted_at IS NULL
    ), '[]'::jsonb),
    'nfce_states', COALESCE((
      SELECT pg_catalog.jsonb_agg(DISTINCT b.state::text)
        FROM public.branch b WHERE b.deleted_at IS NULL AND b.nfce_enabled AND b.state IS NOT NULL
    ), '[]'::jsonb)
  );
END;
$$;

CREATE FUNCTION app.set_technical_responsible(p_cnpj text, p_contact text, p_email text, p_phone text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  clean_cnpj text;
  clean_contact text := pg_catalog.btrim(COALESCE(p_contact, ''));
  clean_email text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_email, '')));
  clean_phone text := COALESCE(app.only_digits(p_phone), '');
BEGIN
  PERFORM app.require_platform_admin();
  -- Tamanhos e formatos: as constraints da tabela (FA705).
  clean_cnpj := app.require_valid_cnpj(p_cnpj);
  UPDATE public.technical_responsible r
     SET cnpj = clean_cnpj, contact = clean_contact, email = clean_email, phone = clean_phone
   WHERE r.deleted_at IS NULL
     AND (r.cnpj, r.contact, r.email, r.phone) IS DISTINCT FROM (clean_cnpj, clean_contact, clean_email, clean_phone);
  IF NOT EXISTS (SELECT 1 FROM public.technical_responsible r WHERE r.deleted_at IS NULL) THEN
    INSERT INTO public.technical_responsible (cnpj, contact, email, phone) VALUES (clean_cnpj, clean_contact, clean_email, clean_phone);
  END IF;
END;
$$;

-- O código chega cifrado pela API (contexto "csrt:UF"); o anterior da UF sai de uso.
CREATE FUNCTION app.set_technical_responsible_csrt(p_state text, p_csrt_id smallint, p_encrypted bytea) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  clean_state text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_state, '')));
BEGIN
  PERFORM app.require_platform_admin();
  -- UF, faixa do id e tamanho do código: as constraints da tabela (FA706).
  IF p_csrt_id IS NULL OR p_encrypted IS NULL THEN
    RAISE EXCEPTION 'O CSRT informado é inválido.' USING ERRCODE = 'FA706';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.technical_responsible r WHERE r.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Cadastre antes o responsável técnico.' USING ERRCODE = 'FA707';
  END IF;
  UPDATE public.technical_responsible_csrt k SET deleted_at = pg_catalog.now()
   WHERE k.state = clean_state AND k.deleted_at IS NULL;
  INSERT INTO public.technical_responsible_csrt (state, csrt_id, encrypted_token) VALUES (clean_state, p_csrt_id, p_encrypted);
END;
$$;

CREATE FUNCTION app.clear_technical_responsible_csrt(p_state text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  UPDATE public.technical_responsible_csrt k SET deleted_at = pg_catalog.now()
   WHERE k.state = pg_catalog.upper(pg_catalog.btrim(COALESCE(p_state, ''))) AND k.deleted_at IS NULL;
END;
$$;

-- NF-e da central: o responsável técnico e o CSRT da UF ainda cifrado (a API abre só para montar).
CREATE FUNCTION app.technical_responsible_for(p_state text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  responsible jsonb := app.technical_responsible_public();
  csrt public.technical_responsible_csrt := app.state_csrt(p_state);
BEGIN
  IF app.current_user_id() IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Sem usuário.';
  END IF;
  IF responsible IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN responsible || CASE WHEN csrt.id IS NULL THEN '{}'::jsonb ELSE pg_catalog.jsonb_build_object(
    'csrt_state', csrt.state, 'csrt_id', csrt.csrt_id, 'encrypted_csrt', pg_catalog.encode(csrt.encrypted_token, 'base64')
  ) END;
END;
$$;

-- Mudou o responsável ou o CSRT: os caixas das filiais atingidas baixam os dados fiscais de novo.
CREATE FUNCTION app.track_technical_responsible() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target record;
  -- Só a tabela do CSRT tem UF (pelo JSON, para servir às duas tabelas).
  csrt_state text := pg_catalog.to_jsonb(NEW) ->> 'state';
BEGIN
  FOR target IN
    SELECT b.id, c.economic_group_id FROM public.branch b
      JOIN public.company c ON c.id = b.company_id
     WHERE b.deleted_at IS NULL
       AND (csrt_state IS NULL OR b.state::text = csrt_state)
  LOOP
    PERFORM app.mark_sync_change('fiscal', target.id, target.economic_group_id, target.id);
  END LOOP;
  RETURN NULL;
END;
$$;
CREATE TRIGGER track_technical_responsible AFTER INSERT OR UPDATE ON technical_responsible
  FOR EACH ROW EXECUTE FUNCTION app.track_technical_responsible();
CREATE TRIGGER track_technical_responsible AFTER INSERT OR UPDATE ON technical_responsible_csrt
  FOR EACH ROW EXECUTE FUNCTION app.track_technical_responsible();

-- Versão do que o caixa deve ter: certificado, CSC e, se a UF tiver, o CSRT (sem CSRT a versão fica
-- como antes e nada desce de novo).
CREATE OR REPLACE FUNCTION app.nfce_credential_version(p_branch_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT bc.id::text || ':' || cs.id::text || COALESCE(':' || k.id::text, '')
    FROM public.branch_certificate bc
    JOIN public.branch_csc cs ON cs.branch_id = bc.branch_id AND cs.deleted_at IS NULL
    JOIN public.branch b ON b.id = bc.branch_id
    LEFT JOIN public.technical_responsible_csrt k ON k.state = b.state::text AND k.deleted_at IS NULL
   WHERE bc.branch_id = p_branch_id AND bc.deleted_at IS NULL
$$;


-- Caixa: o envelope leva também o CSRT da UF.
CREATE OR REPLACE FUNCTION app.terminal_nfce_credentials() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_terminal public.terminal := app.require_active_terminal();
  target public.branch;
  certificate public.branch_certificate;
  csc public.branch_csc;
  csrt public.technical_responsible_csrt;
BEGIN
  IF current_terminal.profile NOT IN ('cashier', 'self_service') THEN
    RAISE EXCEPTION 'Este terminal não emite NFC-e.' USING ERRCODE = 'FA729';
  END IF;
  SELECT b.* INTO target FROM public.branch b WHERE b.id = current_terminal.branch_id;
  IF NOT target.nfce_enabled THEN
    RAISE EXCEPTION 'A NFC-e não está ligada nesta filial.' USING ERRCODE = 'FA730';
  END IF;
  IF current_terminal.fiscal_key IS NULL THEN
    RAISE EXCEPTION 'Não foi possível confirmar a chave de criptografia do terminal.' USING ERRCODE = 'FA731';
  END IF;
  SELECT bc.* INTO certificate FROM public.branch_certificate bc WHERE bc.branch_id = target.id AND bc.deleted_at IS NULL;
  IF certificate.id IS NULL OR certificate.valid_to <= pg_catalog.now() THEN
    RAISE EXCEPTION 'A filial não tem certificado digital válido.' USING ERRCODE = 'FA943';
  END IF;
  SELECT cs.* INTO csc FROM public.branch_csc cs WHERE cs.branch_id = target.id AND cs.deleted_at IS NULL;
  IF csc.id IS NULL THEN
    RAISE EXCEPTION 'A filial ainda não pode emitir NFC-e.' USING ERRCODE = 'FA727';
  END IF;
  -- CSRT da UF da filial (NT 2018.005), quando houver: vai no mesmo envelope.
  csrt := app.state_csrt(target.state::text);
  INSERT INTO public.terminal_credential_delivery (economic_group_id, terminal_id, branch_id, certificate_id, csc_id, csrt_id, fiscal_key)
  VALUES (certificate.economic_group_id, current_terminal.id, target.id, certificate.id, csc.id, csrt.id, current_terminal.fiscal_key);
  RETURN pg_catalog.jsonb_build_object(
    'terminal_id', current_terminal.id,
    'company_id', target.company_id,
    'branch_id', target.id,
    'credential_version', certificate.id::text || ':' || csc.id::text || COALESCE(':' || csrt.id::text, ''),
    'fiscal_key', current_terminal.fiscal_key,
    'fingerprint', certificate.fingerprint,
    'valid_to', certificate.valid_to,
    'encrypted_pfx', pg_catalog.encode(certificate.encrypted_pfx, 'base64'),
    'encrypted_password', pg_catalog.encode(certificate.encrypted_password, 'base64'),
    'csc_id', csc.csc_id,
    'encrypted_csc', pg_catalog.encode(csc.encrypted_token, 'base64'),
    'csrt_state', csrt.state,
    'csrt_id', csrt.csrt_id,
    'encrypted_csrt', pg_catalog.encode(csrt.encrypted_token, 'base64')
  );
END;
$$;

-- Tela fiscal: o caixa está pronto quando recebeu também o CSRT em uso.
CREATE OR REPLACE FUNCTION app.nfce_settings()
RETURNS TABLE (
  branch_id uuid, enabled boolean, environment smallint, contingency_hours smallint, state_supported boolean,
  has_state_registration boolean, has_regime boolean, has_certificate boolean, has_csc boolean,
  terminals integer, terminals_ready integer, can_manage boolean
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.nfce_enabled, b.nfce_environment, b.nfce_contingency_hours, app.nfce_supported_state(b.state),
         b.state_registration IS NOT NULL AND b.state_registration <> 'ISENTO', c.tax_regime IS NOT NULL,
         EXISTS (SELECT 1 FROM public.branch_certificate bc
                  WHERE bc.branch_id = b.id AND bc.deleted_at IS NULL AND bc.valid_to > pg_catalog.now()),
         EXISTS (SELECT 1 FROM public.branch_csc cs WHERE cs.branch_id = b.id AND cs.deleted_at IS NULL),
         (SELECT pg_catalog.count(*)::integer FROM public.terminal t
           WHERE t.branch_id = b.id AND t.deleted_at IS NULL AND t.status = 'active' AND t.profile IN ('cashier', 'self_service')),
         -- Pronto: a última entrega ao caixa é do certificado e do CSC em uso, para a chave atual dele.
         (SELECT pg_catalog.count(*)::integer FROM public.terminal t
           WHERE t.branch_id = b.id AND t.deleted_at IS NULL AND t.status = 'active' AND t.profile IN ('cashier', 'self_service')
             AND (SELECT d.certificate_id::text || ':' || d.csc_id::text || COALESCE(':' || d.csrt_id::text, '')
                    FROM public.terminal_credential_delivery d
                   WHERE d.terminal_id = t.id AND d.fiscal_key = t.fiscal_key AND d.deleted_at IS NULL
                   ORDER BY d.created_at DESC LIMIT 1) = app.nfce_credential_version(b.id)),
         app.has_permission('fiscal.manage', b.id)
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.deleted_at IS NULL
   WHERE b.deleted_at IS NULL
     AND c.economic_group_id = app.current_user_group()
     AND (app.has_permission('fiscal.view', b.id) OR app.has_permission('fiscal.manage', b.id)
          OR app.has_permission('fiscal.certificate', b.id))
   ORDER BY c.trade_name, b.name
$$;

-- Dados fiscais do PDV: com o responsável técnico.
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
           -- Pedidos de reenvio da nota que esperam este caixa.
           'nfce_requests', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', r.id, 'sale_id', r.sale_id, 'requested_at', r.requested_at) ORDER BY r.requested_at)
               FROM public.nfce_resend_request r
              WHERE r.terminal_id = p_terminal_id AND r.status = 'pending' AND r.deleted_at IS NULL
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

REVOKE ALL ON FUNCTION app.technical_responsible_public(), app.state_csrt(text), app.technical_responsible(),
  app.set_technical_responsible(text, text, text, text), app.set_technical_responsible_csrt(text, smallint, bytea),
  app.clear_technical_responsible_csrt(text), app.technical_responsible_for(text), app.track_technical_responsible() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.technical_responsible(), app.set_technical_responsible(text, text, text, text),
  app.set_technical_responsible_csrt(text, smallint, bytea), app.clear_technical_responsible_csrt(text),
  app.technical_responsible_for(text) TO farmaerp_app;
