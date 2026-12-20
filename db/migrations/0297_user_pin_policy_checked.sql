-- Up Migration

-- Segurança: app.user_pin_policy(uuid) é SECURITY DEFINER e devolve a complexidade e o prazo do PIN de
-- qualquer usuário pelo UUID, sem checar o grupo de quem chama (o administrador de um grupo lia a
-- política de um usuário de outro). A retaguarda a chamava direto, então ela não podia ganhar a checagem
-- por dentro: as funções de login e do caixa também a usam, antes de existir grupo na sessão.
--
-- Solução: a função original fica só para o banco (as funções do banco rodam como dono e não precisam
-- de EXECUTE do papel da API), e a retaguarda passa a usar esta, que só devolve a regra de quem é do
-- grupo de quem chama. Fora dele, devolve nulos (como se o usuário não existisse).
CREATE FUNCTION app.user_pin_policy_checked(p_user_id uuid, OUT complexity text, OUT max_age_days integer)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.complexity, p.max_age_days
    FROM public.user_account u
    CROSS JOIN LATERAL app.user_pin_policy(u.id) p
   WHERE u.id = p_user_id AND u.deleted_at IS NULL AND u.economic_group_id = app.current_user_group()
$$;

REVOKE ALL ON FUNCTION app.user_pin_policy_checked(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.user_pin_policy_checked(uuid) TO farmaerp_app;
REVOKE EXECUTE ON FUNCTION app.user_pin_policy(uuid) FROM farmaerp_app;

-- Down Migration

-- Não há volta: a função original era a brecha.
