-- Up Migration

-- Cabeçalho de um inventário pelo id. A tela de detalhe lia o cabeçalho da lista (os 100 mais
-- novos): um inventário mais antigo que esses dava "não encontrado", e abrir um detalhe montava a
-- lista inteira para ficar com uma linha. Mesmas colunas e mesma regra de acesso da lista.
CREATE FUNCTION app.stock_count_header(p_count_id uuid)
RETURNS TABLE (
  id uuid, branch_id uuid, branch_name text, kind text, status text, cutoff_at timestamptz, note text, item_count integer,
  totals jsonb, created_at timestamptz, created_by_name text, applied_at timestamptz, applied_by_name text, can_change boolean
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT c.id, c.branch_id, b.name, c.kind, c.status, c.cutoff_at, c.note,
         (SELECT pg_catalog.count(*)::integer FROM public.stock_count_item i WHERE i.count_id = c.id AND i.deleted_at IS NULL),
         c.totals, c.created_at, cu.name, c.applied_at, au.name,
         c.status = 'counting' AND app.has_permission('stock.opening', c.branch_id)
    FROM public.stock_count c
    JOIN public.branch b ON b.id = c.branch_id
    LEFT JOIN public.user_account cu ON cu.id = c.created_by
    LEFT JOIN public.user_account au ON au.id = c.applied_by
   WHERE c.id = p_count_id AND c.deleted_at IS NULL AND c.economic_group_id = app.current_user_group()
     AND (app.has_permission('stock.opening', c.branch_id) OR app.has_permission('stock.view', c.branch_id))
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.stock_count_header(uuid) TO farmaerp_app;
