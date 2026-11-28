-- Up Migration

-- E-mail da filial (parte 3a): por onde a nota de entrada chegou. A ordem dos caminhos é:
--   1. download automático da Sefaz ('download');
--   2. e-mail da filial ('email');
--   3. busca manual pela chave de acesso ('key');
--   4. importação do arquivo XML na retaguarda ('manual').
-- A origem da nota é o primeiro caminho por onde ela entrou (não muda). Cada chegada, a primeira e
-- as repetidas por outro caminho, fica na auditoria da nota.
-- A nota da busca pela chave veio da própria Sefaz: já entra confirmada. A do e-mail, como a do
-- arquivo, espera a confirmação pela Sefaz.

ALTER TABLE purchase_invoice DROP CONSTRAINT purchase_invoice_source_check;
ALTER TABLE purchase_invoice ADD CONSTRAINT purchase_invoice_source_check CHECK (source IN ('download', 'email', 'key', 'manual'));

ALTER TABLE purchase_invoice_audit DROP CONSTRAINT purchase_invoice_audit_kind_check;
ALTER TABLE purchase_invoice_audit ADD CONSTRAINT purchase_invoice_audit_kind_check CHECK (kind IN (
  'linked', 'unlinked', 'batch_added', 'batch_removed', 'cost_released', 'discarded', 'fraction_changed', 'returned', 'arrived'
));

-- Nota buscada pela chave: veio da Sefaz, já confirmada.
CREATE FUNCTION app.purchase_invoice_key_confirmed() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.source = 'key' THEN
    NEW.confirmation := 'confirmed';
    NEW.confirmed_at := COALESCE(NEW.confirmed_at, pg_catalog.clock_timestamp());
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER purchase_invoice_key_confirmed BEFORE INSERT ON purchase_invoice
  FOR EACH ROW EXECUTE FUNCTION app.purchase_invoice_key_confirmed();

-- A chegada da nota na auditoria: o caminho e se foi a primeira.
CREATE FUNCTION app.record_invoice_arrival(p_invoice_id uuid, p_source text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_source IS NULL OR p_source NOT IN ('download', 'email', 'key', 'manual') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Caminho de chegada da nota.';
  END IF;
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  SELECT i.economic_group_id, i.branch_id, i.id, 'arrived',
         pg_catalog.jsonb_build_object('source', p_source, 'first', i.source = p_source AND NOT EXISTS (
           SELECT 1 FROM public.purchase_invoice_audit a WHERE a.invoice_id = i.id AND a.kind = 'arrived' AND a.deleted_at IS NULL)),
         app.current_user_id()
    FROM public.purchase_invoice i WHERE i.id = p_invoice_id;
END;
$$;
REVOKE ALL ON FUNCTION app.record_invoice_arrival(uuid, text) FROM PUBLIC;

-- Toda nota nova registra a primeira chegada, por qualquer caminho.
CREATE FUNCTION app.purchase_invoice_first_arrival() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.record_invoice_arrival(NEW.id, NEW.source);
  RETURN NULL;
END;
$$;
CREATE TRIGGER purchase_invoice_first_arrival AFTER INSERT ON purchase_invoice
  FOR EACH ROW EXECUTE FUNCTION app.purchase_invoice_first_arrival();
REVOKE ALL ON FUNCTION app.purchase_invoice_first_arrival() FROM PUBLIC;

-- Notas que já existiam: a chegada pela origem delas, na hora em que entraram.
INSERT INTO purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id, occurred_at)
SELECT i.economic_group_id, i.branch_id, i.id, 'arrived', jsonb_build_object('source', i.source, 'first', true), NULL, i.created_at
  FROM purchase_invoice i
 WHERE NOT EXISTS (SELECT 1 FROM purchase_invoice_audit a WHERE a.invoice_id = i.id AND a.kind = 'arrived');

-- XML completo que veio da Sefaz: a nota já existente ganha a chegada pela Sefaz na auditoria.
CREATE OR REPLACE FUNCTION app.dfe_import_invoice(
  p_branch_id uuid, p_data jsonb, p_xml text, p_sha256 text, p_requires_confirmation boolean
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid;
  target_branch public.branch;
  existing public.purchase_invoice;
  result_id uuid;
BEGIN
  PERFORM app.require_dfe_worker();
  SELECT c.economic_group_id INTO group_id FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = p_branch_id;
  target_branch := app.invoice_branch(group_id, p_data ->> 'destCnpj');
  SELECT * INTO existing FROM public.purchase_invoice i
   WHERE i.economic_group_id = group_id AND i.access_key = p_data ->> 'accessKey' AND i.deleted_at IS NULL;
  IF FOUND THEN
    result_id := existing.id;
    -- A nota já tinha entrado por outro caminho: a chegada pela Sefaz fica na auditoria.
    PERFORM app.record_invoice_arrival(existing.id, 'download');
    IF existing.confirmation <> 'confirmed' THEN
      IF existing.digest = p_data ->> 'digest' THEN
        UPDATE public.purchase_invoice
           SET confirmation = 'confirmed', confirmed_at = pg_catalog.clock_timestamp(), confirmation_message = NULL
         WHERE id = existing.id;
      ELSE
        UPDATE public.purchase_invoice
           SET confirmation = 'mismatch', confirmation_message = 'O XML importado é diferente do que a Sefaz autorizou.'
         WHERE id = existing.id;
      END IF;
    END IF;
  ELSE
    result_id := app.store_purchase_invoice(group_id, target_branch, p_data, p_xml, p_sha256, 'download', p_requires_confirmation);
  END IF;
  UPDATE public.purchase_invoice_summary SET invoice_id = result_id
   WHERE economic_group_id = group_id AND access_key = p_data ->> 'accessKey' AND deleted_at IS NULL
     AND purchase_invoice_summary.invoice_id IS NULL;
  RETURN result_id;
END;
$$;


-- Notas para confirmar pela Sefaz: as que vieram do arquivo e as do e-mail.
CREATE OR REPLACE FUNCTION app.dfe_claim_queries(p_environment smallint, p_limit integer DEFAULT 10)
RETURNS TABLE (
  branch_id uuid, company_id uuid, cnpj text, state text, access_key text, kind text,
  encrypted_pfx bytea, encrypted_password bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  candidate record;
  sync public.branch_dfe_sync;
  taken integer := 0;
BEGIN
  PERFORM app.require_dfe_worker();
  FOR candidate IN
    SELECT q.branch_id, q.access_key, q.kind, q.row_id FROM (
      SELECT i.branch_id, i.access_key, 'confirm'::text AS kind, i.id AS row_id, i.last_query_at
        FROM public.purchase_invoice i
       WHERE i.deleted_at IS NULL AND i.status IN ('review', 'not_postable') AND i.confirmation = 'pending'
         AND i.source IN ('manual', 'email') AND i.environment = p_environment
         AND (i.last_query_at IS NULL OR i.last_query_at < pg_catalog.now() - interval '30 minutes')
      UNION ALL
      SELECT s.branch_id, s.access_key, 'xml'::text, s.id, s.last_query_at
        FROM public.purchase_invoice_summary s
       WHERE s.deleted_at IS NULL AND s.invoice_id IS NULL AND s.awareness_at IS NOT NULL AND s.situation = 1
         AND (s.last_query_at IS NULL OR s.last_query_at < pg_catalog.now() - interval '10 minutes')
    ) q
    ORDER BY q.last_query_at NULLS FIRST, q.row_id
  LOOP
    EXIT WHEN taken >= LEAST(GREATEST(COALESCE(p_limit, 10), 1), 50);
    SELECT * INTO sync FROM public.branch_dfe_sync s
     WHERE s.branch_id = candidate.branch_id AND s.enabled AND s.deleted_at IS NULL
     FOR UPDATE;
    CONTINUE WHEN NOT FOUND;
    IF sync.query_window_start IS NULL OR sync.query_window_start < pg_catalog.now() - interval '1 hour' THEN
      UPDATE public.branch_dfe_sync SET query_window_start = pg_catalog.now(), query_count = 0 WHERE id = sync.id;
      sync.query_count := 0;
    END IF;
    CONTINUE WHEN sync.query_count >= 15;
    CONTINUE WHEN NOT EXISTS (
      SELECT 1 FROM public.branch_certificate bc
       WHERE bc.branch_id = candidate.branch_id AND bc.deleted_at IS NULL AND bc.valid_to > pg_catalog.now()
    );
    UPDATE public.branch_dfe_sync SET query_count = query_count + 1 WHERE id = sync.id;
    IF candidate.kind = 'confirm' THEN
      UPDATE public.purchase_invoice SET last_query_at = pg_catalog.now() WHERE id = candidate.row_id;
    ELSE
      UPDATE public.purchase_invoice_summary SET last_query_at = pg_catalog.now() WHERE id = candidate.row_id;
    END IF;
    taken := taken + 1;
    RETURN QUERY
      SELECT b.id, b.company_id, b.cnpj::text, b.state::text, candidate.access_key, candidate.kind,
             bc.encrypted_pfx, bc.encrypted_password
        FROM public.branch b
        JOIN public.branch_certificate bc ON bc.branch_id = b.id AND bc.deleted_at IS NULL
       WHERE b.id = candidate.branch_id;
  END LOOP;
END;
$$;
