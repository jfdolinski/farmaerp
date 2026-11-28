-- Up Migration

-- Importação das vendas do sistema anterior: o preço da REDE também acompanha a NFC-e mais recente
-- (de qualquer filial), pelas mesmas regras do preço da filial (0105): nota de data igual ou anterior
-- à última usada não muda; preço igual não grava; preço da rede mudado à mão depois da nota fica.
-- A filial continua com a exceção dela. A marca da rede é a linha sem filial.

ALTER TABLE product_import_price_mark ALTER COLUMN branch_id DROP NOT NULL;
CREATE UNIQUE INDEX product_import_price_mark_network_key ON product_import_price_mark (product_id) WHERE branch_id IS NULL AND deleted_at IS NULL;

CREATE OR REPLACE FUNCTION app.import_price_from_sale_item() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale public.imported_sale;
  v_mark public.product_import_price_mark;
  v_price numeric := pg_catalog.round(NEW.unit_price, 2);
  v_current numeric;
  v_scope uuid;
  v_network boolean;
BEGIN
  SELECT * INTO v_sale FROM public.imported_sale s WHERE s.id = NEW.imported_sale_id;
  IF v_sale.model <> '65' OR v_price IS NULL OR v_price <= 0 THEN
    RETURN NULL;
  END IF;
  -- Primeiro a filial da nota, depois a rede (sem filial).
  FOREACH v_network IN ARRAY ARRAY[false, true] LOOP
    v_scope := CASE WHEN v_network THEN NULL ELSE v_sale.branch_id END;
    v_mark := NULL;
    SELECT * INTO v_mark FROM public.product_import_price_mark m
     WHERE m.product_id = NEW.product_id AND m.branch_id IS NOT DISTINCT FROM v_scope AND m.deleted_at IS NULL
     FOR UPDATE;
    -- Nota de data igual ou anterior à última usada: não muda nada.
    CONTINUE WHEN v_mark.id IS NOT NULL AND v_mark.last_emitted_at >= v_sale.emitted_at;
    IF v_mark.id IS NULL THEN
      INSERT INTO public.product_import_price_mark (economic_group_id, product_id, branch_id, last_emitted_at, last_sale_id)
      VALUES (v_sale.economic_group_id, NEW.product_id, v_scope, v_sale.emitted_at, v_sale.id);
    ELSE
      UPDATE public.product_import_price_mark m SET last_emitted_at = v_sale.emitted_at, last_sale_id = v_sale.id WHERE m.id = v_mark.id;
    END IF;
    -- Preço mudado à mão depois da data da nota: fica como está. Na filial vale o da filial e o da
    -- rede; na rede, só o da rede.
    CONTINUE WHEN EXISTS (
      SELECT 1 FROM public.product_price pp
       WHERE pp.product_id = NEW.product_id
         AND (pp.branch_id IS NULL OR (NOT v_network AND pp.branch_id = v_sale.branch_id))
         AND pp.deleted_at IS NULL AND pp.imported_sale_id IS NULL
         AND pp.reason IS DISTINCT FROM 'Importado da nota'
         AND pp.created_at > v_sale.emitted_at
    );
    -- Preço de hoje do escopo: a exceção da filial ou o da rede. A filial que vendeu sempre ganha a
    -- exceção dela (mesmo igual ao da rede), para não passar a seguir a nota de outra filial.
    v_current := (SELECT pp.price FROM public.product_price pp
                   WHERE pp.product_id = NEW.product_id AND pp.branch_id IS NOT DISTINCT FROM v_scope AND pp.deleted_at IS NULL
                   ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1);
    CONTINUE WHEN v_current = v_price;
    INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason, imported_sale_id)
    VALUES (
      v_sale.economic_group_id, NEW.product_id, v_scope, v_price,
      pg_catalog.format('NFC-e %s série %s de %s (%s)', v_sale.number, v_sale.series,
        pg_catalog.to_char(v_sale.emitted_at AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI'),
        COALESCE('era R$ ' || pg_catalog.replace(pg_catalog.to_char(v_current, 'FM999999990.00'), '.', ','),
                 CASE WHEN v_network THEN 'sem preço' ELSE 'primeiro preço da filial' END)),
      v_sale.id
    );
  END LOOP;
  RETURN NULL;
END;
$$;
