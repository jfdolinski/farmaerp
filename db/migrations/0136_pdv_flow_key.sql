-- Up Migration

-- D2b: o caixa pede a taxa de entrega ao Flow pela central. A central usa a chave da filial do
-- terminal (cifrada; só a API abre) para perguntar ao Flow.

CREATE FUNCTION app.pdv_flow_key() RETURNS TABLE (branch_id uuid, encrypted_key bytea)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
BEGIN
  -- A filial do terminal e a chave dela (sem chave, ou recusada pelo Flow, a chave vem vazia).
  RETURN QUERY
    SELECT terminal_row.branch_id,
           (SELECT k.encrypted_key FROM public.branch_flow_key k
             WHERE k.branch_id = terminal_row.branch_id AND k.deleted_at IS NULL
               AND (k.refused_until IS NULL OR k.refused_until <= pg_catalog.now()));
END;
$$;

REVOKE ALL ON FUNCTION app.pdv_flow_key() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_flow_key() TO farmaerp_app;
