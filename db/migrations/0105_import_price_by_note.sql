-- Up Migration

-- Importação das vendas do sistema anterior: o preço do produto acompanha as NFC-e (modelo 65).
-- Antes, o preço só era gravado quando a importação criava o produto (a primeira nota lida). Agora
-- cada item de NFC-e importada compara o preço de tabela da nota (vUnCom, antes do desconto) com o
-- preço da filial da nota:
--   * só a nota mais recente vale: nota de data igual ou anterior à última já usada para o produto
--     na filial não muda nada (assim, notas fora de ordem dão o mesmo resultado);
--   * preço diferente vira exceção de preço da filial, com o motivo dizendo de qual nota veio e o
--     preço anterior (é o histórico de preços do produto, a auditoria);
--   * preço igual não grava nada (só marca a data da nota);
--   * preço mudado à mão no FarmaERP depois da data da nota (na filial ou na rede) é preservado.
-- A regra é um gatilho no item da venda importada, para valer em todo caminho da importação.

-- Preço que veio de uma venda importada: a nota de origem.
ALTER TABLE product_price ADD COLUMN imported_sale_id uuid REFERENCES imported_sale (id);
CREATE INDEX product_price_imported_sale_id_idx ON product_price (imported_sale_id);
CREATE OR REPLACE VIEW v_product_price WITH (security_invoker = true) AS SELECT * FROM product_price WHERE deleted_at IS NULL;

-- Data da NFC-e mais recente já usada para o preço do produto em cada filial.
CREATE TABLE product_import_price_mark (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  product_id uuid NOT NULL REFERENCES product (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  last_emitted_at timestamptz NOT NULL,
  last_sale_id uuid NOT NULL REFERENCES imported_sale (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX product_import_price_mark_key ON product_import_price_mark (product_id, branch_id) WHERE deleted_at IS NULL;
CREATE INDEX product_import_price_mark_economic_group_id_idx ON product_import_price_mark (economic_group_id);
CREATE INDEX product_import_price_mark_branch_id_idx ON product_import_price_mark (branch_id);
CREATE INDEX product_import_price_mark_last_sale_id_idx ON product_import_price_mark (last_sale_id);
CALL app.apply_table_standard('public.product_import_price_mark');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_import_price_mark
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'product_id', 'branch_id');
CREATE POLICY product_import_price_mark_select ON product_import_price_mark FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_product_import_price_mark WITH (security_invoker = true) AS
  SELECT * FROM product_import_price_mark WHERE deleted_at IS NULL;
GRANT SELECT ON product_import_price_mark, v_product_import_price_mark TO farmaerp_app;

CREATE FUNCTION app.import_price_from_sale_item() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale public.imported_sale;
  v_mark public.product_import_price_mark;
  v_price numeric := pg_catalog.round(NEW.unit_price, 2);
  v_current numeric;
BEGIN
  SELECT * INTO v_sale FROM public.imported_sale s WHERE s.id = NEW.imported_sale_id;
  IF v_sale.model <> '65' OR v_price IS NULL OR v_price <= 0 THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_mark FROM public.product_import_price_mark m
   WHERE m.product_id = NEW.product_id AND m.branch_id = v_sale.branch_id AND m.deleted_at IS NULL
   FOR UPDATE;
  -- Nota de data igual ou anterior à última usada: não muda nada.
  IF v_mark.id IS NOT NULL AND v_mark.last_emitted_at >= v_sale.emitted_at THEN
    RETURN NULL;
  END IF;
  IF v_mark.id IS NULL THEN
    INSERT INTO public.product_import_price_mark (economic_group_id, product_id, branch_id, last_emitted_at, last_sale_id)
    VALUES (v_sale.economic_group_id, NEW.product_id, v_sale.branch_id, v_sale.emitted_at, v_sale.id);
  ELSE
    UPDATE public.product_import_price_mark m SET last_emitted_at = v_sale.emitted_at, last_sale_id = v_sale.id WHERE m.id = v_mark.id;
  END IF;
  -- Preço mudado à mão (na filial ou na rede) depois da data da nota: fica como está.
  IF EXISTS (
    SELECT 1 FROM public.product_price pp
     WHERE pp.product_id = NEW.product_id AND (pp.branch_id = v_sale.branch_id OR pp.branch_id IS NULL)
       AND pp.deleted_at IS NULL AND pp.imported_sale_id IS NULL
       AND pp.reason IS DISTINCT FROM 'Importado da nota'
       AND pp.created_at > v_sale.emitted_at
  ) THEN
    RETURN NULL;
  END IF;
  -- Preço da filial hoje: a exceção da filial (se não foi encerrada) ou o da rede.
  v_current := COALESCE(
    (SELECT pp.price FROM public.product_price pp
      WHERE pp.product_id = NEW.product_id AND pp.branch_id = v_sale.branch_id AND pp.deleted_at IS NULL
      ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1),
    (SELECT pp.price FROM public.product_price pp
      WHERE pp.product_id = NEW.product_id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
      ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1));
  IF v_current = v_price THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason, imported_sale_id)
  VALUES (
    v_sale.economic_group_id, NEW.product_id, v_sale.branch_id, v_price,
    pg_catalog.format('NFC-e %s série %s de %s (era %s)', v_sale.number, v_sale.series,
      pg_catalog.to_char(v_sale.emitted_at AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI'),
      COALESCE('R$ ' || pg_catalog.replace(pg_catalog.to_char(v_current, 'FM999999990.00'), '.', ','), 'sem preço')),
    v_sale.id
  );
  RETURN NULL;
END;
$$;
CREATE TRIGGER import_price_from_sale_item AFTER INSERT ON imported_sale_item
  FOR EACH ROW EXECUTE FUNCTION app.import_price_from_sale_item();
REVOKE ALL ON FUNCTION app.import_price_from_sale_item() FROM PUBLIC;
