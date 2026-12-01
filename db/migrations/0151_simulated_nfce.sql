-- Up Migration

-- Nota simulada da homologação. Com o caixa de homologação e a NFC-e desligada na filial, a venda
-- sai com uma NFC-e montada pelo caixa como a de verdade, sem assinatura e sem ir à Sefaz, guardada
-- como autorizada com protocolo fictício (começa com 999), na série 999. Serve para os testes seguirem
-- (lista de vendas, Flow, e-mail, cancelamento) enquanto a emissão real não está pronta.
-- A central só aceita a simulada fora da produção: a API informa o ambiente (APP_ENV) em cada
-- transação (app.environment). O cancelamento da simulada não vai à Sefaz (a API registra o evento
-- com protocolo fictício).

ALTER TABLE fiscal_document ADD COLUMN simulated boolean NOT NULL DEFAULT false;
-- A série 999 da NFC-e é só da simulada; ela é de homologação, emissão normal e o protocolo é fictício.
ALTER TABLE fiscal_document ADD CONSTRAINT fiscal_document_simulated_check CHECK (
  simulated = (model = '65' AND series = 999)
  AND (NOT simulated OR (environment = 2 AND emission_type = 1 AND (protocol IS NULL OR protocol LIKE '999%')))
);
DROP TRIGGER block_immutable_columns ON fiscal_document;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON fiscal_document
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'terminal_id', 'sale_id', 'model', 'series', 'number', 'access_key', 'environment',
    'emitted_at', 'deleted_at', 'simulated'
  );
CREATE OR REPLACE VIEW v_fiscal_document WITH (security_invoker = true) AS
  SELECT id, economic_group_id, branch_id, terminal_id, sale_id, model, series, number, access_key, environment,
         emission_type, status, protocol, status_code, reason, emitted_at, authorized_at,
         created_at, updated_at, deleted_at, version, updated_by, trace_id, simulated
    FROM fiscal_document WHERE deleted_at IS NULL;

-- A simulada só entra fora da produção (homologação ou desenvolvimento), pelo ambiente que a API informa.
CREATE FUNCTION app.simulation_allowed() RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.current_setting('app.environment', true), '') IN ('homologation', 'development')
$$;

-- Nota simulada fora da homologação nunca é gravada (nem por outro caminho que não o do caixa).
CREATE FUNCTION app.guard_simulated_document() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.simulated AND NOT app.simulation_allowed() THEN
    RAISE EXCEPTION 'A nota simulada só vale na homologação.' USING ERRCODE = 'FA708',
      DETAIL = pg_catalog.format('fiscal_document %s.', NEW.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_simulated_document BEFORE INSERT ON fiscal_document
  FOR EACH ROW EXECUTE FUNCTION app.guard_simulated_document();

-- O caixa manda a simulada como uma nota comum, com "simulated": true.
CREATE OR REPLACE FUNCTION app.sync_apply_nfce(p_terminal public.terminal, p_group_id uuid, p_payload jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  doc_id uuid;
  target_sale public.sale;
  doc_series integer;
  doc_model text := COALESCE(p_payload ->> 'model', '65');
  doc_simulated boolean := COALESCE(p_payload ->> 'simulated', '') = 'true';
BEGIN
  BEGIN
    doc_id := (p_payload ->> 'id')::uuid;
    doc_series := (p_payload ->> 'series')::integer;
  EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Id ou série fora do formato.';
  END;
  IF EXISTS (
    SELECT 1 FROM public.fiscal_document d
     WHERE d.id = doc_id AND d.terminal_id = p_terminal.id AND d.sale_id::text = p_payload ->> 'sale_id'
       AND d.status IN ('authorized', 'canceled') AND d.deleted_at IS NULL
  ) THEN
    RETURN;
  END IF;
  SELECT s.* INTO target_sale FROM public.sale s
   WHERE s.id = (p_payload ->> 'sale_id')::uuid AND s.terminal_id = p_terminal.id AND s.deleted_at IS NULL;
  IF target_sale.id IS NULL THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Venda não encontrada neste terminal.';
  END IF;
  IF COALESCE(target_sale.fiscal_model, '65') <> doc_model THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Modelo diferente do da venda.';
  END IF;
  IF doc_model = '55' AND target_sale.customer_id IS NULL THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'NF-e sem cliente na venda.';
  END IF;
  -- A simulada (série 999) não usa a série do terminal; fora da homologação o gatilho da tabela recusa (FA708).
  IF NOT doc_simulated AND NOT EXISTS (
    SELECT 1 FROM public.terminal_fiscal_series fs
     WHERE fs.terminal_id = p_terminal.id AND fs.model = doc_model AND fs.series = doc_series AND fs.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Série que não é a do terminal.';
  END IF;
  BEGIN
    INSERT INTO public.fiscal_document AS d (
      id, economic_group_id, branch_id, terminal_id, sale_id, model, series, number, access_key, environment,
      emission_type, status, protocol, status_code, reason, xml, emitted_at, authorized_at, simulated
    ) VALUES (
      doc_id, p_group_id, p_terminal.branch_id, p_terminal.id, target_sale.id, doc_model, doc_series,
      (p_payload ->> 'number')::bigint, p_payload ->> 'access_key', (p_payload ->> 'environment')::smallint,
      (p_payload ->> 'emission_type')::smallint, p_payload ->> 'status', NULLIF(p_payload ->> 'protocol', ''),
      NULLIF(p_payload ->> 'status_code', ''), NULLIF(pg_catalog.left(p_payload ->> 'reason', 500), ''), p_payload ->> 'xml',
      (p_payload ->> 'emitted_at')::timestamptz, (p_payload ->> 'authorized_at')::timestamptz, doc_simulated
    )
    ON CONFLICT (id) DO UPDATE
      SET status = EXCLUDED.status, emission_type = EXCLUDED.emission_type, protocol = EXCLUDED.protocol,
          status_code = EXCLUDED.status_code, reason = EXCLUDED.reason, xml = EXCLUDED.xml,
          authorized_at = EXCLUDED.authorized_at
      WHERE d.terminal_id = p_terminal.id AND d.sale_id = EXCLUDED.sale_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Id de outra nota.';
    END IF;
  EXCEPTION
    WHEN check_violation OR not_null_violation OR unique_violation OR invalid_text_representation
         OR invalid_datetime_format OR datetime_field_overflow OR numeric_value_out_of_range THEN
      RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = SQLERRM;
  END;
END;
$$;

REVOKE ALL ON FUNCTION app.simulation_allowed(), app.guard_simulated_document() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.simulation_allowed() TO farmaerp_app;
