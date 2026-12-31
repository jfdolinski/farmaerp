-- Up Migration

-- Nome do produto no fornecedor também pelas notas importadas do outro sistema (pedido de 30/12/2026). O item
-- importado passa a guardar o nome que veio no XML, e o código do fornecedor fica com o da nota mais recente,
-- seja ela importada ou lançada aqui (regra da 0199). As notas já importadas são relidas do XML guardado.

ALTER TABLE imported_stock_note_item ADD COLUMN description text
  CONSTRAINT imported_stock_note_item_description_check CHECK (btrim(description) <> '' AND length(description) <= 120);
CREATE INDEX imported_stock_note_item_supplier_code_idx ON imported_stock_note_item (supplier_code) WHERE supplier_code IS NOT NULL;
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON imported_stock_note_item
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('description');
CREATE OR REPLACE VIEW v_imported_stock_note_item WITH (security_invoker = true) AS
  SELECT * FROM imported_stock_note_item WHERE deleted_at IS NULL;

-- O nome mais recente do código, nas notas de compra e nas importadas do fornecedor.
CREATE OR REPLACE FUNCTION app.latest_supplier_description(p_supplier_id uuid, p_supplier_code text) RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT x.description
    FROM (
      (SELECT i.description, n.issued_at AS at, i.id
         FROM public.purchase_invoice_item i
         JOIN public.purchase_invoice n ON n.id = i.invoice_id
        WHERE n.supplier_id = p_supplier_id AND i.supplier_code = p_supplier_code
          AND i.deleted_at IS NULL AND n.deleted_at IS NULL AND n.status <> 'cancelled'
        ORDER BY n.issued_at DESC, i.id DESC
        LIMIT 1)
      UNION ALL
      (SELECT i.description, n.emitted_at, i.id
         FROM public.imported_stock_note_item i
         JOIN public.imported_stock_note n ON n.id = i.note_id
        WHERE n.supplier_id = p_supplier_id AND i.supplier_code = p_supplier_code AND i.description IS NOT NULL
          AND i.deleted_at IS NULL AND n.deleted_at IS NULL AND n.canceled_at IS NULL
        ORDER BY n.emitted_at DESC, i.id DESC
        LIMIT 1)
    ) x
   ORDER BY x.at DESC, x.id DESC
   LIMIT 1
$$;

-- backfill:start
-- Notas já importadas: o nome de cada item, pelo número dele no XML guardado.
UPDATE imported_stock_note_item i SET description = f.name
  FROM (
    SELECT n.id AS note_id, substring(d.part FROM '^\s*nItem\s*=\s*["''](\d{1,3})["'']')::integer AS line,
           -- As entidades do XML viram o texto delas ("&amp;" por último).
           app.import_text(replace(replace(replace(replace(replace(
             split_part(split_part(d.part, '<xProd>', 2), '</xProd>', 1),
             '&lt;', '<'), '&gt;', '>'), '&quot;', '"'), '&apos;', ''''), '&amp;', '&'), 120) AS name
      FROM imported_stock_note n
     CROSS JOIN LATERAL string_to_table(n.xml, '<det ') AS d(part)
     WHERE n.deleted_at IS NULL AND n.kind IN ('purchase', 'other_entry')
  ) f
 WHERE i.note_id = f.note_id AND i.line = f.line AND f.name IS NOT NULL AND i.description IS NULL;

-- Os códigos dessas notas: o nome da nota mais recente. Relação com produto ou fornecedor encerrado não muda.
UPDATE product_supplier ps SET supplier_description = v.name
  FROM (
    SELECT l.id, app.latest_supplier_description(l.supplier_id, l.supplier_code) AS name
      FROM product_supplier l
     WHERE l.deleted_at IS NULL AND app.product_supplier_active(l)
       AND EXISTS (SELECT 1 FROM imported_stock_note_item i WHERE i.supplier_code = l.supplier_code AND i.description IS NOT NULL)
  ) v
 WHERE ps.id = v.id AND v.name IS NOT NULL AND ps.supplier_description IS DISTINCT FROM upper(v.name);
-- backfill:end

-- Daqui em diante, cada item importado atualiza o nome do código dele, e o nome não muda mais no item.
DROP TRIGGER block_immutable_columns ON imported_stock_note_item;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON imported_stock_note_item
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'note_id', 'line', 'product_id', 'supplier_code', 'note_quantity', 'unit', 'total', 'cfop', 'batches', 'description'
  );
CREATE FUNCTION app.sync_imported_supplier_description() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_supplier uuid;
  v_name text;
BEGIN
  SELECT n.supplier_id INTO v_supplier FROM public.imported_stock_note n WHERE n.id = NEW.note_id;
  v_name := app.latest_supplier_description(v_supplier, NEW.supplier_code);
  UPDATE public.product_supplier ps SET supplier_description = v_name
   WHERE ps.supplier_id = v_supplier AND ps.supplier_code = NEW.supplier_code AND ps.deleted_at IS NULL
     AND v_name IS NOT NULL AND ps.supplier_description IS DISTINCT FROM pg_catalog.upper(v_name)
     AND app.product_supplier_active(ps);
  RETURN NULL;
END;
$$;
CREATE TRIGGER sync_supplier_description AFTER INSERT ON imported_stock_note_item
  FOR EACH ROW WHEN (NEW.supplier_code IS NOT NULL AND NEW.description IS NOT NULL)
  EXECUTE FUNCTION app.sync_imported_supplier_description();

-- ===== Importação da NF-e: a da 0257, que agora guarda o nome do item =====

CREATE OR REPLACE FUNCTION app.import_nfe(p_import_id uuid, p_entry text, p_note jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  job public.document_import;
  v_key text := p_note ->> 'access_key';
  v_emitted timestamptz;
  v_issuer_branch uuid;
  v_dest_branch uuid;
  v_kinds text[];
  v_kind text;
  v_note_kind text;
  v_branch uuid;
  v_supplier uuid;
  v_customer uuid;
  v_party jsonb;
  v_sale uuid;
  v_note uuid;
  v_item jsonb;
  v_payment jsonb;
  v_product uuid;
  v_fraction numeric;
  v_quantity numeric;
  v_cost numeric;
  v_item_id uuid;
  v_sign integer;
  v_own_coded boolean;
  outcome text := 'imported';
  code text;
  message text;
  detail text;
  v_pending uuid;
  v_dest_pending uuid;
  v_skipped jsonb := '[]'::jsonb;
BEGIN
  PERFORM app.require_import_worker();
  SELECT * INTO job FROM public.document_import d
   WHERE d.id = p_import_id AND (d.status = 'processing' OR EXISTS (
     SELECT 1 FROM public.import_waiting_note w
      WHERE w.access_key = p_note ->> 'access_key' AND w.import_id = d.id AND w.status = 'released' AND w.deleted_at IS NULL));
  IF job.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Importação fora do processamento.';
  END IF;
  BEGIN
    IF v_key !~ '^[0-9]{6}[0-9A-Z]{12}[0-9]{26}$' OR p_note ->> 'model' <> '55' THEN
      RAISE EXCEPTION 'A nota não pôde ser importada.' USING ERRCODE = 'FA743', DETAIL = 'Chave ou modelo fora do formato.';
    END IF;
    IF COALESCE(p_note ->> 'environment', '1') <> '1' THEN
      outcome := 'ignored';
      message := 'Nota de homologação, sem valor fiscal.';
    ELSIF COALESCE(p_note ->> 'status_code', '') NOT IN ('100', '150') THEN
      outcome := 'ignored';
      message := 'Nota sem autorização da Sefaz.';
    ELSIF EXISTS (SELECT 1 FROM public.imported_sale s WHERE s.access_key = v_key AND s.deleted_at IS NULL)
       OR EXISTS (SELECT 1 FROM public.imported_stock_note n WHERE n.access_key = v_key AND n.deleted_at IS NULL)
       OR app.import_key_waiting(v_key, job.id) THEN
      outcome := 'duplicate';
    ELSE
      v_emitted := (p_note ->> 'emitted_at')::timestamptz;
      -- Filial do cliente em cada parte. Filial nova de uma empresa do cliente (ou CNPJ que já espera
      -- o destino): a nota espera junto.
      SELECT r.out_branch, r.out_pending INTO v_issuer_branch, v_pending
        FROM app.import_branch_or_wait(job.economic_group_id, p_note -> 'issuer', false) r;
      SELECT r.out_branch, r.out_pending INTO v_dest_branch, v_dest_pending
        FROM app.import_branch_or_wait(job.economic_group_id, COALESCE(p_note -> 'dest', '{}'::jsonb), false) r;
      v_pending := COALESCE(v_pending, v_dest_pending);
      SELECT pg_catalog.array_agg(DISTINCT app.import_cfop_kind(job.economic_group_id, i ->> 'cfop')) INTO v_kinds
        FROM pg_catalog.jsonb_array_elements(p_note -> 'items') AS i;
      -- Natureza da nota: venda se algum item é venda; depois devolução; depois transferência.
      v_kind := CASE WHEN 'sale' = ANY (v_kinds) THEN 'sale' WHEN 'return' = ANY (v_kinds) THEN 'return'
                     WHEN 'transfer' = ANY (v_kinds) THEN 'transfer' ELSE 'other' END;

      IF v_issuer_branch IS NOT NULL AND v_dest_branch IS NOT NULL AND v_issuer_branch <> v_dest_branch THEN
        v_note_kind := 'transfer';
      ELSIF v_issuer_branch IS NOT NULL THEN
        v_note_kind := CASE
          WHEN p_note ->> 'operation' = '0' THEN 'own_entry'
          WHEN v_kind = 'sale' THEN 'sale'
          WHEN v_kind = 'return' THEN 'supplier_return'
          ELSE 'other_output' END;
      ELSIF v_dest_branch IS NOT NULL THEN
        v_note_kind := CASE
          WHEN p_note ->> 'operation' = '0' THEN NULL
          WHEN v_kind = 'sale' THEN 'purchase'
          WHEN v_kind = 'return' THEN 'customer_return'
          ELSE 'other_entry' END;
      END IF;

      IF v_pending IS NOT NULL THEN
        outcome := 'waiting';
        message := app.import_waiting_message(v_pending);
      ELSIF v_note_kind IS NULL THEN
        outcome := 'ignored';
        message := CASE WHEN v_dest_branch IS NOT NULL
          THEN 'Nota de entrada emitida por terceiro: o estoque segue a nota da própria filial.'
          ELSE 'Nenhuma filial do cliente na nota (emitente e destinatário de fora). Cadastre a empresa ou importe as NFC-e antes.' END;
      ELSIF v_note_kind = 'sale' THEN
        -- Venda em NF-e: como a NFC-e, com o cliente do destinatário.
        v_customer := app.import_customer(job.economic_group_id, pg_catalog.jsonb_build_object(
          'document', COALESCE(p_note -> 'dest' ->> 'cnpj', p_note -> 'dest' ->> 'cpf'), 'name', p_note -> 'dest' ->> 'name'));
        INSERT INTO public.imported_sale (
          economic_group_id, branch_id, import_id, access_key, model, series, number, emitted_at, protocol, customer_id,
          subtotal, discount_total, total, change_amount, xml
        ) VALUES (
          job.economic_group_id, v_issuer_branch, job.id, v_key, '55', (p_note ->> 'series')::integer, (p_note ->> 'number')::bigint,
          v_emitted, NULLIF(p_note ->> 'protocol', ''), v_customer, (p_note ->> 'subtotal')::numeric,
          COALESCE((p_note ->> 'discount')::numeric, 0), (p_note ->> 'total')::numeric, COALESCE((p_note ->> 'change')::numeric, 0),
          p_note ->> 'xml'
        ) RETURNING id INTO v_sale;
        FOR v_item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_note -> 'items') LOOP
          v_product := app.import_find_product(job.economic_group_id, v_item);
          IF v_product IS NULL THEN
            v_skipped := v_skipped || app.import_skipped_item(v_item);
            CONTINUE;
          END IF;
          INSERT INTO public.imported_sale_item (economic_group_id, imported_sale_id, line, product_id, quantity, unit_price, discount, total, cfop)
          VALUES (
            job.economic_group_id, v_sale, (v_item ->> 'line')::integer, v_product, (v_item ->> 'quantity')::numeric,
            (v_item ->> 'unit_price')::numeric, COALESCE((v_item ->> 'discount')::numeric, 0), (v_item ->> 'total')::numeric,
            NULLIF(v_item ->> 'cfop', '')
          ) RETURNING id INTO v_item_id;
          INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, occurred_at, reason, imported_sale_item_id)
          VALUES (job.economic_group_id, v_issuer_branch, v_product, 'import', -pg_catalog.round((v_item ->> 'quantity')::numeric, 3),
                  v_emitted, 'Venda importada ' || v_key, v_item_id);
        END LOOP;
        PERFORM app.import_require_items(v_skipped, p_note -> 'items');
        UPDATE public.imported_sale s SET skipped_items = v_skipped WHERE s.id = v_sale;
        FOR v_payment IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_note -> 'payments', '[]'::jsonb)) LOOP
          INSERT INTO public.imported_sale_payment (economic_group_id, imported_sale_id, method, description, amount, card_brand, authorization_code)
          VALUES (
            job.economic_group_id, v_sale, v_payment ->> 'type', app.import_text(v_payment ->> 'description', 60),
            (v_payment ->> 'amount')::numeric, NULLIF(v_payment ->> 'card_brand', ''), app.import_text(v_payment ->> 'authorization', 128)
          );
        END LOOP;
      ELSE
        -- Nota de estoque: a filial do cliente e a outra parte.
        IF v_note_kind IN ('purchase', 'customer_return', 'other_entry') THEN
          v_branch := v_dest_branch;
          v_party := p_note -> 'issuer';
          IF v_note_kind IN ('purchase', 'other_entry') THEN
            v_supplier := app.import_supplier(job.economic_group_id, v_party);
          END IF;
        ELSE
          v_branch := v_issuer_branch;
          v_party := COALESCE(p_note -> 'dest', '{}'::jsonb);
          IF v_note_kind = 'supplier_return' THEN
            v_supplier := app.import_supplier(job.economic_group_id, v_party);
          END IF;
        END IF;
        -- Código do cliente nas notas que ele emitiu; código do fornecedor nas de fora.
        v_own_coded := v_note_kind IN ('own_entry', 'supplier_return', 'transfer', 'other_output');
        INSERT INTO public.imported_stock_note (
          economic_group_id, branch_id, counterpart_branch_id, import_id, access_key, model, series, number, emitted_at, protocol,
          kind, own_issued, cfop, supplier_id, party_document, party_name, total, xml
        ) VALUES (
          job.economic_group_id, v_branch, CASE WHEN v_note_kind = 'transfer' THEN v_dest_branch END, job.id, v_key, '55',
          (p_note ->> 'series')::integer, (p_note ->> 'number')::bigint, v_emitted, NULLIF(p_note ->> 'protocol', ''),
          v_note_kind, v_own_coded, NULLIF(p_note -> 'items' -> 0 ->> 'cfop', ''), v_supplier,
          COALESCE(NULLIF(v_party ->> 'cnpj', ''), NULLIF(v_party ->> 'cpf', '')), app.import_text(v_party ->> 'name', 150),
          (p_note ->> 'total')::numeric, p_note ->> 'xml'
        ) RETURNING id INTO v_note;
        v_sign := CASE WHEN v_note_kind IN ('purchase', 'customer_return', 'other_entry', 'own_entry') THEN 1 ELSE -1 END;
        FOR v_item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_note -> 'items') LOOP
          IF v_own_coded THEN
            v_product := app.import_find_product(job.economic_group_id, v_item);
            v_fraction := 1;
          ELSE
            SELECT r.out_product_id, r.out_fraction INTO v_product, v_fraction
              FROM app.import_purchase_product(job.economic_group_id, v_supplier, v_item) r;
          END IF;
          -- Produtos nascem só das NFC-e: o item sem produto fica de fora (anotado na nota).
          IF v_product IS NULL THEN
            v_skipped := v_skipped || app.import_skipped_item(v_item);
            CONTINUE;
          END IF;
          v_quantity := pg_catalog.round((v_item ->> 'quantity')::numeric * v_fraction, 3);
          v_cost := NULL;
          IF v_note_kind = 'purchase' AND app.import_cfop_kind(job.economic_group_id, v_item ->> 'cfop') = 'sale' AND v_quantity > 0 THEN
            v_cost := GREATEST(pg_catalog.round((
              COALESCE((v_item ->> 'products_value')::numeric, 0) - COALESCE((v_item ->> 'discount')::numeric, 0)
              + COALESCE((v_item ->> 'freight')::numeric, 0) + COALESCE((v_item ->> 'insurance')::numeric, 0)
              + COALESCE((v_item ->> 'other')::numeric, 0) + COALESCE((v_item ->> 'ipi')::numeric, 0)
              + COALESCE((v_item ->> 'st')::numeric, 0) + COALESCE((v_item ->> 'fcp_st')::numeric, 0)
            ) / v_quantity, 6), 0);
          END IF;
          INSERT INTO public.imported_stock_note_item (
            economic_group_id, note_id, line, product_id, supplier_code, note_quantity, quantity, unit, total, unit_cost, cfop, batches, description
          ) VALUES (
            job.economic_group_id, v_note, (v_item ->> 'line')::integer, v_product,
            CASE WHEN NOT v_own_coded THEN app.import_text(v_item ->> 'code', 60) END,
            (v_item ->> 'quantity')::numeric, v_quantity, app.import_text(v_item ->> 'unit', 6), (v_item ->> 'total')::numeric,
            v_cost, NULLIF(v_item ->> 'cfop', ''), COALESCE(v_item -> 'batches', '[]'::jsonb),
            app.import_text(v_item ->> 'name', 120)
          ) RETURNING id INTO v_item_id;
          IF v_cost IS NOT NULL THEN
            PERFORM app.import_product_cost(job.economic_group_id, v_branch, v_product, v_item_id, v_cost, v_quantity, v_emitted);
          END IF;
          INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, occurred_at, reason, imported_stock_item_id)
          VALUES (job.economic_group_id, v_branch, v_product, 'import', v_sign * v_quantity, v_emitted, 'Nota importada ' || v_key, v_item_id);
          IF v_note_kind = 'transfer' THEN
            INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, occurred_at, reason, imported_stock_item_id)
            VALUES (job.economic_group_id, v_dest_branch, v_product, 'import', v_quantity, v_emitted, 'Transferência importada ' || v_key, v_item_id);
          END IF;
        END LOOP;
        PERFORM app.import_require_items(v_skipped, p_note -> 'items');
        UPDATE public.imported_stock_note n SET skipped_items = v_skipped WHERE n.id = v_note;
      END IF;
    END IF;
  EXCEPTION
    WHEN SQLSTATE 'FA759' THEN
      outcome := 'ignored';
      message := 'Nenhum item da nota tem produto cadastrado (os produtos nascem das NFC-e importadas).';
    WHEN SQLSTATE 'FA742' OR SQLSTATE 'FA743' THEN
      GET STACKED DIAGNOSTICS detail = PG_EXCEPTION_DETAIL;
      outcome := 'failed';
      code := SQLSTATE;
      message := pg_catalog.left(SQLERRM || COALESCE(' ' || NULLIF(detail, ''), ''), 500);
    WHEN check_violation OR not_null_violation OR unique_violation OR invalid_text_representation OR numeric_value_out_of_range
         OR invalid_datetime_format OR datetime_field_overflow OR foreign_key_violation OR null_value_not_allowed
         OR division_by_zero THEN
      outcome := 'failed';
      code := 'FA743';
      message := pg_catalog.left(SQLERRM, 500);
  END;
  -- Nota que entrou sem alguns itens: o motivo diz quantos ficaram de fora.
  IF outcome = 'imported' AND pg_catalog.jsonb_array_length(v_skipped) > 0 THEN
    message := pg_catalog.jsonb_array_length(v_skipped) || ' item(ns) sem produto cadastrado ficaram de fora.';
  END IF;
  PERFORM app.import_record_note(job, p_entry, v_key, '55', outcome, code, message, v_pending, p_note);
  RETURN pg_catalog.jsonb_build_object('result', outcome, 'code', code, 'reason', message, 'kind', v_note_kind);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
