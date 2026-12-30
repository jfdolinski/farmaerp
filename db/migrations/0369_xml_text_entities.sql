-- Up Migration
-- Texto que veio do XML com as entidades sem trocar ("F&amp;F" em vez de "F&F"). A API passou a trocar na
-- leitura; aqui acerta o que já está gravado. O XML original guardado e os movimentos de estoque não mudam.

-- "&amp;" por último: "&amp;lt;" volta a ser "&lt;", como foi escrito. Sem diferença de maiúsculas, porque os
-- cadastros gravam em maiúsculas. No JSON as aspas precisam da barra.
CREATE FUNCTION app.tmp_xml_text(p_text text, p_json boolean DEFAULT false) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.regexp_replace(pg_catalog.regexp_replace(pg_catalog.regexp_replace(pg_catalog.regexp_replace(pg_catalog.regexp_replace(
    p_text, '&lt;', '<', 'gi'), '&gt;', '>', 'gi'), '&quot;', CASE WHEN p_json THEN '\\"' ELSE '"' END, 'gi'),
    '&apos;', '''', 'gi'), '&amp;', '&', 'gi')
$$;

-- As colunas do XML são imutáveis para a aplicação; aqui, e só aqui, são reescritas. Os gatilhos ficam
-- desligados para a correção não passar por validações de cadastro (há ligações de produtos já encerrados).
DO $$
DECLARE
  target record;
  assignments text;
  condition text;
  changed bigint;
BEGIN
  FOR target IN
    SELECT * FROM (VALUES
      ('supplier', ARRAY['legal_name', 'trade_name', 'street', 'street_number', 'complement', 'district', 'city']),
      ('product_supplier', ARRAY['supplier_description']),
      ('purchase_invoice', ARRAY['emitter_name']),
      ('purchase_invoice_item', ARRAY['description', 'unit']),
      ('purchase_invoice_summary', ARRAY['emitter_name']),
      ('service_invoice', ARRAY['provider_name', 'provider_location', 'description', 'incidence_location'])
    ) AS t (table_name, columns)
  LOOP
    SELECT pg_catalog.string_agg(pg_catalog.format('%1$I = app.tmp_xml_text(%1$I)', c), ', '),
           pg_catalog.string_agg(pg_catalog.format('%I ~* %L', c, '&(amp|lt|gt|quot|apos);'), ' OR ')
      INTO assignments, condition
      FROM pg_catalog.unnest(target.columns) AS c;
    EXECUTE pg_catalog.format('ALTER TABLE public.%I DISABLE TRIGGER USER', target.table_name);
    EXECUTE pg_catalog.format('UPDATE public.%I SET %s, updated_at = pg_catalog.now(), version = version + 1 WHERE %s',
                              target.table_name, assignments, condition);
    GET DIAGNOSTICS changed = ROW_COUNT;
    RAISE NOTICE 'Texto do XML: % linha(s) de %.', changed, target.table_name;
    EXECUTE pg_catalog.format('ALTER TABLE public.%I ENABLE TRIGGER USER', target.table_name);
  END LOOP;
END;
$$;

-- Conteúdo da nota guardado para as telas.
ALTER TABLE purchase_invoice DISABLE TRIGGER USER;
UPDATE purchase_invoice SET content = app.tmp_xml_text(content::text, true)::jsonb, updated_at = now(), version = version + 1
 WHERE content::text ~* '&(amp|lt|gt|quot|apos);';
ALTER TABLE purchase_invoice ENABLE TRIGGER USER;

-- Código do fornecedor: muda junto na ligação e nos itens, para a próxima nota achar o mesmo produto e o
-- mesmo fracionamento. Se o código certo já tiver ligação ativa, a antiga fica como está.
ALTER TABLE product_supplier DISABLE TRIGGER USER;
UPDATE product_supplier ps SET supplier_code = app.tmp_xml_text(ps.supplier_code), updated_at = now(), version = version + 1
 WHERE ps.supplier_code ~* '&(amp|lt|gt|quot|apos);'
   AND (ps.deleted_at IS NOT NULL OR NOT EXISTS (
     SELECT 1 FROM product_supplier o
      WHERE o.supplier_id = ps.supplier_id AND o.supplier_code = app.tmp_xml_text(ps.supplier_code) AND o.deleted_at IS NULL));
ALTER TABLE product_supplier ENABLE TRIGGER USER;
ALTER TABLE purchase_invoice_item DISABLE TRIGGER USER;
UPDATE purchase_invoice_item SET supplier_code = app.tmp_xml_text(supplier_code), updated_at = now(), version = version + 1
 WHERE supplier_code ~* '&(amp|lt|gt|quot|apos);';
ALTER TABLE purchase_invoice_item ENABLE TRIGGER USER;

-- Produtos cadastrados a partir da descrição da nota. Aqui os gatilhos valem: o nome novo precisa chegar aos
-- caixas. Um por um: o que não puder mudar fica como está e não para a publicação.
DO $$
DECLARE
  row record;
BEGIN
  FOR row IN SELECT p.id, p.display_name FROM public.product p
              WHERE p.display_name ~* '&(amp|lt|gt|quot|apos);' AND p.deleted_at IS NULL LOOP
    BEGIN
      UPDATE public.product SET display_name = app.tmp_xml_text(row.display_name) WHERE id = row.id;
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'Texto do XML: produto % ficou como estava (%).', row.id, SQLSTATE;
    END;
  END LOOP;
END;
$$;

DROP FUNCTION app.tmp_xml_text(text, boolean);
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
