-- Up Migration

-- Vínculo com o Catálogo rápido (22/12/2026): toda procura do item pelo código de barras compara o
-- código normalizado (13 dígitos). Sem índice, cada produto percorria o Catálogo inteiro: refazer os
-- vínculos de um cliente grande passava do limite de tempo, e cadastrar um produto ficava mais lento
-- a cada item novo do Catálogo.
CREATE INDEX catalog_product_barcode_normalized_idx
  ON catalog_product_barcode (app.normalize_barcode(code)) WHERE deleted_at IS NULL;
ANALYZE catalog_product_barcode;
