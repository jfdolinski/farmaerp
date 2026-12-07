-- Up Migration

-- Últimas vendas do produto na janela do desconto do PDV (com internet): as 10 mais recentes da filial
-- do caixa, com o desconto manual de cada uma (o que a pessoa lançou, sem os automáticos nem o PBM),
-- para quem está no caixa repetir o mesmo percentual. Sem internet, o caixa mostra as dele.
-- Permissão nova para ver o custo médio no PDV: não vem dada a nenhum perfil (marca-se em /perfis).

INSERT INTO permission (code, module, name) VALUES ('pdv.view_cost', 'Vendas', 'Ver o custo médio no PDV');

-- Quem está no caixa precisa poder vender na filial do terminal.
CREATE FUNCTION app.pdv_product_sales(p_user_id uuid, p_product_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_rows jsonb;
BEGIN
  IF NOT app.user_has_permission(p_user_id, 'sales.sell', v_terminal.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Últimas vendas do produto sem sales.sell.';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'sale_code', r.code,
           'sold_at', r.sold_at,
           'seller_name', r.seller_name,
           'quantity', r.quantity,
           'unit_price', r.unit_price,
           'discount', r.manual,
           'discount_percent', CASE WHEN r.gross > 0 THEN pg_catalog.round(r.manual * 100 / r.gross, 2) ELSE 0 END,
           'total', r.total
         ) ORDER BY r.sold_at DESC, r.item_id DESC), '[]'::jsonb)
    INTO v_rows
    FROM (
      SELECT s.code, s.sold_at, si.id AS item_id, si.quantity, si.unit_price, si.total,
             pg_catalog.round(si.quantity * si.unit_price, 2) AS gross,
             GREATEST(si.discount - si.auto_discount - si.pbm_discount, 0) AS manual,
             (SELECT u.name FROM public.user_account u WHERE u.id = COALESCE(si.seller_id, s.seller_id, s.sold_by)) AS seller_name
        FROM public.sale_item si
        JOIN public.sale s ON s.id = si.sale_id
       WHERE si.product_id = p_product_id AND si.deleted_at IS NULL
         AND s.branch_id = v_terminal.branch_id AND s.deleted_at IS NULL
         AND s.fiscal_status IS DISTINCT FROM 'canceled'
         AND si.pbm_authorization_id IS NULL
       ORDER BY s.sold_at DESC, si.id DESC
       LIMIT 10
    ) r;
  RETURN v_rows;
END;
$$;
REVOKE ALL ON FUNCTION app.pdv_product_sales(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_product_sales(uuid, uuid) TO farmaerp_app;

-- Estoque do produto nas filiais (botão do item no caixa), agora com a curva ABC de cada filial.
CREATE OR REPLACE FUNCTION app.pdv_network_stock(p_product_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  group_id uuid;
BEGIN
  SELECT c.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = terminal_row.branch_id;
  IF NOT EXISTS (SELECT 1 FROM public.product p WHERE p.id = p_product_id AND p.economic_group_id = group_id) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s para o terminal.', p_product_id);
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'branch_id', b.id, 'branch_name', b.name, 'own', b.id = terminal_row.branch_id,
             'quantity', app.branch_stock_quantity(p_product_id, b.id),
             'city', b.city, 'phone', b.phone,
             'abc_curve', (SELECT a.curve FROM public.product_abc a
                            WHERE a.branch_id = b.id AND a.product_id = p_product_id AND a.deleted_at IS NULL)
           ) ORDER BY b.id <> terminal_row.branch_id, app.branch_stock_quantity(p_product_id, b.id) DESC, b.name)
      FROM public.branch b JOIN public.company c ON c.id = b.company_id
     WHERE c.economic_group_id = group_id AND b.deleted_at IS NULL
  ), '[]'::jsonb);
END;
$$;
