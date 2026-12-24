-- Exportação de XML (pedido de 24/12/2026; entrega 1: exportação manual pela retaguarda).
--
-- O Suri guarda XML em dez tabelas: as notas que emite (NFC-e e NF-e do PDV, NF-e da central), os
-- eventos delas (cancelamento, carta de correção, inutilização), o que recebe (notas de compra, o que
-- baixa da Sefaz, cartas de correção de fornecedor) e o que veio do sistema anterior (importação).
-- Aqui fica a regra do que entra no arquivo para o contador:
--
-- 1. xml_export: cada pedido de exportação (empresa, filiais, período, tipos), com o andamento. Quem
--    monta o arquivo ZIP é a rotina da API (app.worker = 'xml_export'), em segundo plano; o banco diz
--    quais documentos entram (app.xml_export_page), página a página.
-- 2. Entram: notas autorizadas, em contingência e canceladas (com o evento de cancelamento). Ficam de
--    fora as rejeitadas, as pendentes, as simuladas e as de homologação de filial que já está em
--    produção, além dos resumos da Sefaz (resNFe, resEvento), que não são documento fiscal.
-- 3. Permissão por filial: fiscal.xml_export (só o Administrador tem de início).
-- 4. O arquivo fica disponível por 7 dias; depois a exportação vence (app.xml_export_expire).

INSERT INTO permission (code, module, name) VALUES
  ('fiscal.xml_export', 'Fiscal', 'Exportar os XML das notas (emitidas, recebidas e importadas)');

INSERT INTO routine (code, kind) VALUES ('xml_export', 'continuous');

CREATE TABLE xml_export (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  company_id uuid NOT NULL REFERENCES company (id),
  -- Filiais da empresa que entram, fixadas no pedido.
  branch_ids uuid[] NOT NULL CONSTRAINT xml_export_branch_ids_check CHECK (pg_catalog.cardinality(branch_ids) BETWEEN 1 AND 2000),
  date_from date NOT NULL,
  date_to date NOT NULL,
  kinds text[] NOT NULL CONSTRAINT xml_export_kinds_check CHECK (
    pg_catalog.cardinality(kinds) BETWEEN 1 AND 6 AND kinds <@ ARRAY['nfce', 'nfe', 'events', 'purchases', 'sefaz', 'imported']),
  -- manual: pedido na retaguarda, um arquivo para baixar. accountant: envio ao contador, em partes que cabem no e-mail.
  origin text NOT NULL DEFAULT 'manual' CONSTRAINT xml_export_origin_check CHECK (origin IN ('manual', 'accountant')),
  status text NOT NULL DEFAULT 'queued' CONSTRAINT xml_export_status_check CHECK (status IN ('queued', 'running', 'done', 'failed', 'expired')),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT xml_export_attempts_check CHECK (attempts BETWEEN 0 AND 10),
  documents integer NOT NULL DEFAULT 0 CONSTRAINT xml_export_documents_check CHECK (documents >= 0),
  bytes bigint NOT NULL DEFAULT 0 CONSTRAINT xml_export_bytes_check CHECK (bytes >= 0),
  parts integer NOT NULL DEFAULT 0 CONSTRAINT xml_export_parts_check CHECK (parts BETWEEN 0 AND 1000),
  error_code text CONSTRAINT xml_export_error_code_check CHECK (error_code ~ '^FA[0-9]{3}$'),
  requested_by uuid REFERENCES user_account (id),
  started_at timestamptz,
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT xml_export_period_check CHECK (date_to >= date_from AND date_to - date_from <= 366),
  CONSTRAINT xml_export_finished_check CHECK ((status IN ('done', 'failed', 'expired')) = (finished_at IS NOT NULL)),
  CONSTRAINT xml_export_requester_check CHECK ((origin = 'manual') = (requested_by IS NOT NULL))
);
CREATE INDEX xml_export_economic_group_id_idx ON xml_export (economic_group_id, created_at DESC);
CREATE INDEX xml_export_company_id_idx ON xml_export (company_id);
CREATE INDEX xml_export_requested_by_idx ON xml_export (requested_by);
CREATE INDEX xml_export_open_idx ON xml_export (created_at) WHERE status IN ('queued', 'running') AND deleted_at IS NULL;
CALL app.apply_table_standard('public.xml_export');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON xml_export
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'company_id', 'branch_ids', 'date_from', 'date_to', 'kinds', 'origin', 'requested_by', 'deleted_at');
CREATE POLICY xml_export_select ON xml_export FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_xml_export WITH (security_invoker = true) AS SELECT * FROM xml_export WHERE deleted_at IS NULL;
GRANT SELECT ON xml_export, v_xml_export TO farmaerp_app;

CREATE FUNCTION app.require_xml_export_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'xml_export' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Exportação de XML fora da rotina.';
  END IF;
END;
$$;

-- Origens de XML de cada tipo escolhido na tela, na ordem em que entram no arquivo.
CREATE FUNCTION app.xml_export_sources(p_kinds text[]) RETURNS text[]
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.array_agg(s.source ORDER BY s.position), ARRAY[]::text[])
    FROM (VALUES
      (1, 'nfce', 'sale_nfce'), (2, 'nfe', 'sale_nfe'), (3, 'nfe', 'central_nfe'),
      (4, 'events', 'sale_cancel'), (5, 'events', 'central_cancel'), (6, 'events', 'correction'), (7, 'events', 'void'),
      (8, 'purchases', 'purchase'), (9, 'sefaz', 'dfe'), (10, 'sefaz', 'supplier_correction'),
      (11, 'imported', 'imported_sale'), (12, 'imported', 'imported_note')
    ) AS s (position, kind, source)
   WHERE s.kind = ANY (p_kinds)
$$;

-- Data do documento baixado da Sefaz, tirada do XML (emissão da nota ou registro do evento).
CREATE FUNCTION app.xml_export_document_time(p_xml text) RETURNS timestamptz
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_text text := pg_catalog.substring(pg_catalog.left(p_xml, 20000), '<(?:dhEmi|dhEvento|dhProc|dhRegEvento)>([0-9T:+-]{19,25})</');
BEGIN
  RETURN v_text::timestamptz;
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$;

-- Uma página de documentos de uma origem, em ordem de id, a partir de p_after. Cada linha traz o
-- caminho dentro do arquivo (CNPJ da filial/pasta/arquivo), os dados do resumo e o XML.
CREATE FUNCTION app.xml_export_rows(p_branch_ids uuid[], p_from date, p_to date, p_source text, p_after uuid, p_limit integer)
RETURNS TABLE (id uuid, cnpj text, folder text, file text, access_key text, at timestamptz, model text, series integer, number bigint,
               total numeric, status text, xml text)
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
  v_from timestamptz := p_from::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_to timestamptz := (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_after uuid := COALESCE(p_after, '00000000-0000-0000-0000-000000000000');
BEGIN
  IF p_source IN ('sale_nfce', 'sale_nfe') THEN
    RETURN QUERY
    SELECT d.id, b.cnpj::text, CASE d.model WHEN '65' THEN 'Emitidas/NFC-e' ELSE 'Emitidas/NF-e' END,
           d.access_key || CASE d.model WHEN '65' THEN '-nfce.xml' ELSE '-nfe.xml' END, d.access_key, d.emitted_at, d.model, d.series, d.number,
           s.total, CASE d.status WHEN 'authorized' THEN 'AUTORIZADA' WHEN 'contingency' THEN 'CONTINGENCIA' ELSE 'CANCELADA' END, d.xml
      FROM public.fiscal_document d
      JOIN public.branch b ON b.id = d.branch_id
      JOIN public.sale s ON s.id = d.sale_id
     WHERE d.branch_id = ANY (p_branch_ids) AND d.deleted_at IS NULL AND d.id > v_after
       AND d.model = CASE p_source WHEN 'sale_nfce' THEN '65' ELSE '55' END
       AND d.status IN ('authorized', 'contingency', 'canceled') AND NOT d.simulated
       AND (d.environment = 1 OR b.nfce_environment IS DISTINCT FROM 1)
       AND d.emitted_at >= v_from AND d.emitted_at < v_to
     ORDER BY d.id LIMIT p_limit;
  ELSIF p_source = 'central_nfe' THEN
    RETURN QUERY
    SELECT n.id, b.cnpj::text, 'Emitidas/NF-e'::text, n.access_key || '-nfe.xml', n.access_key, n.emitted_at, '55'::text, n.series, n.number,
           n.total_value, CASE n.status WHEN 'authorized' THEN 'AUTORIZADA' ELSE 'CANCELADA' END, n.xml
      FROM public.central_nfe n
      JOIN public.branch b ON b.id = n.branch_id
     WHERE n.branch_id = ANY (p_branch_ids) AND n.deleted_at IS NULL AND n.id > v_after
       AND n.status IN ('authorized', 'canceled') AND (n.environment = 1 OR b.nfce_environment IS DISTINCT FROM 1)
       AND n.emitted_at >= v_from AND n.emitted_at < v_to
     ORDER BY n.id LIMIT p_limit;
  ELSIF p_source = 'sale_cancel' THEN
    RETURN QUERY
    SELECT e.id, b.cnpj::text, 'Emitidas/Eventos'::text, d.access_key || '-cancelamento.xml', d.access_key, e.registered_at, d.model, d.series, d.number,
           NULL::numeric, 'CANCELAMENTO'::text, e.xml
      FROM public.fiscal_event e
      JOIN public.fiscal_document d ON d.id = e.fiscal_document_id
      JOIN public.branch b ON b.id = d.branch_id
     WHERE d.branch_id = ANY (p_branch_ids) AND e.deleted_at IS NULL AND e.id > v_after AND e.kind = 'cancellation'
       AND NOT d.simulated AND (d.environment = 1 OR b.nfce_environment IS DISTINCT FROM 1)
       AND e.registered_at >= v_from AND e.registered_at < v_to
     ORDER BY e.id LIMIT p_limit;
  ELSIF p_source = 'central_cancel' THEN
    RETURN QUERY
    SELECT n.id, b.cnpj::text, 'Emitidas/Eventos'::text, n.access_key || '-cancelamento.xml', n.access_key, n.canceled_at, '55'::text, n.series, n.number,
           NULL::numeric, 'CANCELAMENTO'::text, n.cancel_xml
      FROM public.central_nfe n
      JOIN public.branch b ON b.id = n.branch_id
     WHERE n.branch_id = ANY (p_branch_ids) AND n.deleted_at IS NULL AND n.id > v_after
       AND n.status = 'canceled' AND n.cancel_xml IS NOT NULL AND (n.environment = 1 OR b.nfce_environment IS DISTINCT FROM 1)
       AND n.canceled_at >= v_from AND n.canceled_at < v_to
     ORDER BY n.id LIMIT p_limit;
  ELSIF p_source = 'correction' THEN
    RETURN QUERY
    SELECT c.id, b.cnpj::text, 'Emitidas/Eventos'::text,
           COALESCE(d.access_key, n.access_key) || '-carta-correcao-' || pg_catalog.lpad(c.sequence::text, 2, '0') || '.xml',
           COALESCE(d.access_key, n.access_key), c.registered_at, COALESCE(d.model, '55'), COALESCE(d.series, n.series), COALESCE(d.number, n.number),
           NULL::numeric, 'CARTA DE CORRECAO'::text, c.xml
      FROM public.nfe_correction c
      JOIN public.branch b ON b.id = c.branch_id
      LEFT JOIN public.fiscal_document d ON d.id = c.fiscal_document_id
      LEFT JOIN public.central_nfe n ON n.id = c.central_nfe_id
     WHERE c.branch_id = ANY (p_branch_ids) AND c.deleted_at IS NULL AND c.id > v_after
       AND (COALESCE(d.environment, n.environment) = 1 OR b.nfce_environment IS DISTINCT FROM 1)
       AND c.registered_at >= v_from AND c.registered_at < v_to
     ORDER BY c.id LIMIT p_limit;
  ELSIF p_source = 'void' THEN
    RETURN QUERY
    SELECT v.id, b.cnpj::text, 'Emitidas/Eventos'::text,
           'inutilizacao-' || v.model || '-' || v.series || '-' || v.first_number || '-' || v.last_number || '.xml',
           NULL::text, v.voided_at, v.model, v.series, v.first_number, NULL::numeric, 'INUTILIZACAO'::text, v.xml
      FROM public.fiscal_number_void v
      JOIN public.branch b ON b.id = v.branch_id
     WHERE v.branch_id = ANY (p_branch_ids) AND v.deleted_at IS NULL AND v.id > v_after
       AND (v.environment = 1 OR b.nfce_environment IS DISTINCT FROM 1)
       AND v.voided_at >= v_from AND v.voided_at < v_to
     ORDER BY v.id LIMIT p_limit;
  ELSIF p_source = 'purchase' THEN
    RETURN QUERY
    SELECT pd.id, b.cnpj::text, 'Recebidas/Entradas'::text, i.access_key || '-nfe.xml', i.access_key, i.issued_at, '55'::text, i.series, i.number,
           i.invoice_total, CASE i.status WHEN 'posted' THEN 'LANCADA' WHEN 'cancelled' THEN 'CANCELADA' ELSE 'NAO LANCADA' END, pd.xml
      FROM public.purchase_invoice_document pd
      JOIN public.purchase_invoice i ON i.id = pd.invoice_id
      JOIN public.branch b ON b.id = pd.branch_id
     WHERE pd.branch_id = ANY (p_branch_ids) AND pd.deleted_at IS NULL AND i.deleted_at IS NULL AND pd.id > v_after
       AND i.issued_at >= v_from AND i.issued_at < v_to
     ORDER BY pd.id LIMIT p_limit;
  ELSIF p_source = 'dfe' THEN
    -- Notas e eventos completos baixados da Sefaz. A nota que já está em Recebidas/Entradas não repete.
    RETURN QUERY
    SELECT x.id, b.cnpj::text, CASE x.kind WHEN 'nfse' THEN 'Recebidas/Sefaz/NFS-e' ELSE 'Recebidas/Sefaz/NF-e' END,
           COALESCE(x.access_key, 'nsu') || '-' || x.nsu
             || CASE WHEN x.kind = 'nfse' THEN '-' || pg_catalog.lower(x.schema) || '.xml' WHEN x.schema ILIKE 'procEvento%' THEN '-evento.xml' ELSE '-nfe.xml' END,
           x.access_key, x.at, CASE x.kind WHEN 'nfse' THEN 'NFS-e' ELSE '55' END, NULL::integer, NULL::bigint, NULL::numeric,
           CASE WHEN x.schema ILIKE 'procEvento%' OR x.schema = 'EVENTO' THEN 'EVENTO' WHEN x.kind = 'nfse' THEN 'NFS-E' ELSE 'NAO LANCADA' END, x.xml
      FROM (SELECT d.*, COALESCE(app.xml_export_document_time(d.xml), d.created_at) AS at FROM public.dfe_document d
             WHERE d.branch_id = ANY (p_branch_ids) AND d.deleted_at IS NULL AND d.id > v_after
               AND (d.kind = 'nfse' OR d.schema ILIKE 'procNFe%' OR d.schema ILIKE 'procEvento%')
               -- O XML pode ser de meses antes do download: a janela pela data de chegada só poda o grosso.
               AND d.created_at >= v_from) x
      JOIN public.branch b ON b.id = x.branch_id
     WHERE x.at >= v_from AND x.at < v_to
       AND NOT (x.kind = 'nfe' AND x.schema ILIKE 'procNFe%' AND EXISTS (
             SELECT 1 FROM public.purchase_invoice i JOIN public.purchase_invoice_document pd ON pd.invoice_id = i.id AND pd.deleted_at IS NULL
              WHERE i.branch_id = x.branch_id AND i.access_key = x.access_key AND i.deleted_at IS NULL))
     ORDER BY x.id LIMIT p_limit;
  ELSIF p_source = 'supplier_correction' THEN
    RETURN QUERY
    SELECT c.id, b.cnpj::text, 'Recebidas/Sefaz/NF-e'::text, c.access_key || '-carta-correcao-' || pg_catalog.lpad(c.sequence::text, 2, '0') || '.xml',
           c.access_key, COALESCE(c.registered_at, c.created_at), '55'::text, NULL::integer, NULL::bigint, NULL::numeric, 'CARTA DE CORRECAO'::text, c.xml
      FROM public.supplier_correction c
      JOIN public.branch b ON b.id = c.branch_id
     WHERE c.branch_id = ANY (p_branch_ids) AND c.deleted_at IS NULL AND c.id > v_after
       AND COALESCE(c.registered_at, c.created_at) >= v_from AND COALESCE(c.registered_at, c.created_at) < v_to
     ORDER BY c.id LIMIT p_limit;
  ELSIF p_source = 'imported_sale' THEN
    RETURN QUERY
    SELECT s.id, b.cnpj::text, CASE s.model WHEN '65' THEN 'Importadas/NFC-e' ELSE 'Importadas/NF-e' END,
           s.access_key || CASE s.model WHEN '65' THEN '-nfce.xml' ELSE '-nfe.xml' END, s.access_key, s.emitted_at, s.model, s.series, s.number,
           s.total, CASE WHEN s.canceled_at IS NULL THEN 'AUTORIZADA' ELSE 'CANCELADA' END, s.xml
      FROM public.imported_sale s
      JOIN public.branch b ON b.id = s.branch_id
     WHERE s.branch_id = ANY (p_branch_ids) AND s.deleted_at IS NULL AND s.id > v_after
       AND s.emitted_at >= v_from AND s.emitted_at < v_to
     ORDER BY s.id LIMIT p_limit;
  ELSIF p_source = 'imported_note' THEN
    RETURN QUERY
    SELECT n.id, b.cnpj::text, 'Importadas/NF-e'::text, n.access_key || '-nfe.xml', n.access_key, n.emitted_at, n.model, n.series, n.number,
           n.total, CASE WHEN n.canceled_at IS NULL THEN 'AUTORIZADA' ELSE 'CANCELADA' END, n.xml
      FROM public.imported_stock_note n
      JOIN public.branch b ON b.id = n.branch_id
     WHERE n.branch_id = ANY (p_branch_ids) AND n.deleted_at IS NULL AND n.id > v_after
       AND n.emitted_at >= v_from AND n.emitted_at < v_to
     ORDER BY n.id LIMIT p_limit;
  ELSE
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Origem da exportação de XML.';
  END IF;
END;
$$;

-- Empresas e filiais que a pessoa pode exportar e as últimas exportações dela.
CREATE FUNCTION app.xml_export_list() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branches uuid[] := app.permitted_branch_ids('fiscal.xml_export');
BEGIN
  IF COALESCE(pg_catalog.cardinality(v_branches), 0) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Exportação de XML sem fiscal.xml_export.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'companies', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', c.id, 'name', COALESCE(c.trade_name, c.legal_name), 'cnpj_root', c.cnpj_root,
               'branches', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name, 'cnpj', b.cnpj) ORDER BY b.name, b.id)
                              FROM public.branch b WHERE b.company_id = c.id AND b.deleted_at IS NULL AND b.id = ANY (v_branches)))
             ORDER BY COALESCE(c.trade_name, c.legal_name), c.id)
        FROM public.company c
       WHERE c.deleted_at IS NULL
         AND EXISTS (SELECT 1 FROM public.branch b WHERE b.company_id = c.id AND b.deleted_at IS NULL AND b.id = ANY (v_branches))), '[]'::jsonb),
    'exports', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', e.id, 'company_name', COALESCE(c.trade_name, c.legal_name), 'branches', pg_catalog.cardinality(e.branch_ids),
               'branch_name', CASE WHEN pg_catalog.cardinality(e.branch_ids) = 1 THEN (SELECT b.name FROM public.branch b WHERE b.id = e.branch_ids[1]) END,
               'date_from', e.date_from, 'date_to', e.date_to, 'kinds', e.kinds, 'origin', e.origin, 'status', e.status,
               'documents', e.documents, 'bytes', e.bytes, 'parts', e.parts, 'error_code', e.error_code,
               'user_name', u.name, 'mine', e.requested_by IS NOT DISTINCT FROM app.current_user_id(), 'created_at', e.created_at, 'finished_at', e.finished_at,
               'expires_at', CASE WHEN e.status = 'done' THEN e.finished_at + interval '7 days' END)
             ORDER BY e.created_at DESC, e.id DESC)
        FROM (SELECT x.* FROM public.xml_export x
               WHERE x.economic_group_id = app.current_user_group() AND x.deleted_at IS NULL AND x.branch_ids <@ v_branches
               ORDER BY x.created_at DESC, x.id DESC LIMIT 30) e
        JOIN public.company c ON c.id = e.company_id
        LEFT JOIN public.user_account u ON u.id = e.requested_by), '[]'::jsonb));
END;
$$;

-- Pede uma exportação. p_branch_id nulo: todas as filiais da empresa em que a pessoa tem a permissão.
CREATE FUNCTION app.xml_export_request(p_company_id uuid, p_branch_id uuid, p_from date, p_to date, p_kinds text[]) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_allowed uuid[] := app.permitted_branch_ids('fiscal.xml_export');
  v_branches uuid[];
  v_kinds text[];
  v_id uuid;
BEGIN
  SELECT pg_catalog.array_agg(b.id ORDER BY b.id) INTO v_branches
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
   WHERE c.id = p_company_id AND c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL AND b.deleted_at IS NULL
     AND b.id = ANY (v_allowed) AND (p_branch_id IS NULL OR b.id = p_branch_id);
  IF v_branches IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Exportação de XML sem fiscal.xml_export na filial.';
  END IF;
  SELECT pg_catalog.array_agg(DISTINCT k ORDER BY k) INTO v_kinds FROM pg_catalog.unnest(p_kinds) AS k;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 OR p_from > v_today OR p_from < DATE '2000-01-01'
     OR v_kinds IS NULL OR NOT v_kinds <@ ARRAY['nfce', 'nfe', 'events', 'purchases', 'sefaz', 'imported'] THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Período ou tipos da exportação de XML.';
  END IF;
  -- Uma exportação por pessoa de cada vez: o arquivo pode ser grande.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('xml_export:' || app.current_user_id()::text, 0));
  IF EXISTS (SELECT 1 FROM public.xml_export e
              WHERE e.requested_by = app.current_user_id() AND e.status IN ('queued', 'running') AND e.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Você já tem uma exportação de XML em andamento.' USING ERRCODE = 'FA420', DETAIL = 'xml_export em andamento.';
  END IF;
  INSERT INTO public.xml_export (economic_group_id, company_id, branch_ids, date_from, date_to, kinds, origin, requested_by)
  VALUES (app.current_user_group(), p_company_id, v_branches, p_from, p_to, v_kinds, 'manual', app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Confere o download de uma parte e devolve o nome do arquivo para quem baixa.
CREATE FUNCTION app.xml_export_download(p_id uuid, p_part integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_export public.xml_export;
  v_root text;
BEGIN
  SELECT e.* INTO v_export FROM public.xml_export e
   WHERE e.id = p_id AND e.economic_group_id = app.current_user_group() AND e.deleted_at IS NULL
     AND e.branch_ids <@ app.permitted_branch_ids('fiscal.xml_export');
  IF v_export.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'xml_export.';
  END IF;
  IF v_export.status <> 'done' OR p_part IS NULL OR p_part NOT BETWEEN 1 AND v_export.parts THEN
    RAISE EXCEPTION 'O arquivo desta exportação não está mais disponível.' USING ERRCODE = 'FA421', DETAIL = pg_catalog.format('xml_export %s.', v_export.status);
  END IF;
  SELECT c.cnpj_root INTO v_root FROM public.company c WHERE c.id = v_export.company_id;
  RETURN pg_catalog.jsonb_build_object('file_name',
    'xml-' || v_root || '-' || pg_catalog.to_char(v_export.date_from, 'YYYY-MM-DD') || '-a-' || pg_catalog.to_char(v_export.date_to, 'YYYY-MM-DD')
    || CASE WHEN v_export.parts > 1 THEN '-parte-' || p_part || '-de-' || v_export.parts ELSE '' END || '.zip');
END;
$$;

-- Rotina: pega a próxima exportação da fila. A que ficou parada (a API caiu no meio) volta, até 3 vezes.
CREATE FUNCTION app.xml_export_claim() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_export public.xml_export;
BEGIN
  PERFORM app.require_xml_export_worker();
  UPDATE public.xml_export SET status = 'failed', error_code = 'FA422', finished_at = pg_catalog.now()
   WHERE status = 'running' AND attempts >= 3 AND started_at < pg_catalog.now() - interval '30 minutes' AND deleted_at IS NULL;
  SELECT e.* INTO v_export FROM public.xml_export e
   WHERE e.deleted_at IS NULL AND (e.status = 'queued' OR (e.status = 'running' AND e.started_at < pg_catalog.now() - interval '30 minutes'))
   ORDER BY e.created_at, e.id LIMIT 1 FOR UPDATE SKIP LOCKED;
  IF v_export.id IS NULL THEN
    RETURN NULL;
  END IF;
  UPDATE public.xml_export SET status = 'running', attempts = attempts + 1, started_at = pg_catalog.now() WHERE id = v_export.id;
  RETURN pg_catalog.jsonb_build_object(
    'id', v_export.id, 'origin', v_export.origin, 'date_from', v_export.date_from, 'date_to', v_export.date_to,
    'sources', pg_catalog.to_jsonb(app.xml_export_sources(v_export.kinds)),
    -- Manual: um arquivo só enquanto couber. Contador: partes que cabem num e-mail.
    'part_bytes', CASE v_export.origin WHEN 'accountant' THEN 15 * 1024 * 1024 ELSE 1500 * 1024 * 1024 END);
END;
$$;

CREATE FUNCTION app.xml_export_page(p_id uuid, p_source text, p_after uuid, p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_export public.xml_export;
BEGIN
  PERFORM app.require_xml_export_worker();
  SELECT e.* INTO v_export FROM public.xml_export e WHERE e.id = p_id AND e.status = 'running' AND e.deleted_at IS NULL;
  IF v_export.id IS NULL OR NOT p_source = ANY (app.xml_export_sources(v_export.kinds)) OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Página da exportação de XML.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', r.id, 'path', r.cnpj || '/' || r.folder || '/' || r.file, 'cnpj', r.cnpj, 'folder', r.folder, 'file', r.file,
             'access_key', r.access_key, 'day', pg_catalog.to_char(r.at AT TIME ZONE 'America/Sao_Paulo', 'YYYY-MM-DD'),
             'model', r.model, 'series', r.series, 'number', r.number, 'total', r.total, 'status', r.status, 'xml', r.xml) ORDER BY r.id)
      FROM app.xml_export_rows(v_export.branch_ids, v_export.date_from, v_export.date_to, p_source, p_after, p_limit) r), '[]'::jsonb);
END;
$$;

CREATE FUNCTION app.xml_export_finish(p_id uuid, p_documents integer, p_bytes bigint, p_parts integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_xml_export_worker();
  UPDATE public.xml_export SET status = 'done', documents = p_documents, bytes = p_bytes, parts = p_parts, error_code = NULL, finished_at = pg_catalog.now()
   WHERE id = p_id AND status = 'running' AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'xml_export em andamento.';
  END IF;
END;
$$;

CREATE FUNCTION app.xml_export_fail(p_id uuid, p_code text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_xml_export_worker();
  UPDATE public.xml_export SET status = 'failed', error_code = CASE WHEN p_code ~ '^FA[0-9]{3}$' THEN p_code ELSE 'FA422' END, finished_at = pg_catalog.now()
   WHERE id = p_id AND status = 'running' AND deleted_at IS NULL;
END;
$$;

-- Vence as exportações prontas há mais de 7 dias (e as que falharam há mais de 1) e devolve os ids,
-- para a rotina apagar os arquivos do disco. O registro da exportação fica.
CREATE FUNCTION app.xml_export_expire() RETURNS uuid[]
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ids uuid[];
BEGIN
  PERFORM app.require_xml_export_worker();
  WITH gone AS (
    UPDATE public.xml_export SET status = 'expired'
     WHERE status = 'done' AND finished_at < pg_catalog.now() - interval '7 days' AND deleted_at IS NULL
    RETURNING id)
  SELECT pg_catalog.array_agg(id) INTO v_ids FROM gone;
  RETURN COALESCE(v_ids, ARRAY[]::uuid[]) || COALESCE((
    SELECT pg_catalog.array_agg(e.id) FROM public.xml_export e
     WHERE e.status = 'failed' AND e.finished_at BETWEEN pg_catalog.now() - interval '3 days' AND pg_catalog.now() - interval '1 day'), ARRAY[]::uuid[]);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.xml_export_list(), app.xml_export_request(uuid, uuid, date, date, text[]), app.xml_export_download(uuid, integer),
  app.xml_export_claim(), app.xml_export_page(uuid, text, uuid, integer), app.xml_export_finish(uuid, integer, bigint, integer),
  app.xml_export_fail(uuid, text), app.xml_export_expire()
  TO farmaerp_app;
