-- Up Migration

-- Itens da venda sem tributação para a nota (22/12/2026): o caixa para no primeiro produto com
-- problema e só conta esse; aqui a central confere todos, como estão hoje no cadastro, para a tela
-- da venda marcar em vermelho. Só enquanto a nota não saiu e a venda não foi cancelada.
-- Serviço fica fora da nota; falta de regime ou de estado é da empresa ou da filial, não do item.
CREATE FUNCTION app.sale_tax_problems(p_sale_id uuid) RETURNS TABLE (line integer, message text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT i.line::integer, x.e ->> 'message'
    FROM public.sale s
    JOIN public.sale_item i ON i.sale_id = s.id AND i.deleted_at IS NULL
    JOIN public.product p ON p.id = i.product_id AND p.kind <> 'service'
    CROSS JOIN LATERAL (SELECT app.product_tax_entry(p.id, s.branch_id) AS e) AS x
   WHERE s.id = p_sale_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL AND s.fiscal_status = 'pending'
     AND s.economic_group_id = app.current_user_group()
     AND app.has_permission('sales.view', s.branch_id)
     AND NOT (x.e ? 'entry') AND x.e ->> 'reason' NOT IN ('no_regime', 'no_state')
   ORDER BY i.line
$$;
REVOKE ALL ON FUNCTION app.sale_tax_problems(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sale_tax_problems(uuid) TO farmaerp_app;
