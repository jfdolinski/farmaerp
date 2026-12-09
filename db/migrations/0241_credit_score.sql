-- Up Migration

-- Score do crediário, de 0 a 1000 (regra do João, 08/12): pontualidade (até 700) + uso do limite (até 300).
--  * Pontualidade: a fatia das parcelas pagas no caixa até o vencimento nos últimos 12 meses, vezes
--    700. Sem parcela paga (cliente novo), 350. Com parcela vencida hoje, cai 1/60 por dia de atraso
--    da mais antiga (zera com 60 dias).
--  * Uso do limite: 300 vezes a parte livre do limite (o valor das parcelas em aberto sobre o
--    limite). Limite zero ou todo usado: 0.
-- Arredonda metade para cima. O PDV faz a mesma conta (casos em packages/credit-cases), com o que
-- está em aberto na hora; a central manda quantas parcelas foram pagas e quantas em dia.
CREATE FUNCTION app.credit_score(
  p_paid integer, p_on_time integer, p_overdue_days integer, p_principal_open numeric, p_limit numeric
) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT LEAST(1000, GREATEST(0, pg_catalog.round(
           (CASE WHEN COALESCE(p_paid, 0) <= 0 THEN 350::numeric
                 ELSE 700::numeric * LEAST(GREATEST(p_on_time, 0), p_paid) / p_paid END)
           * (60 - LEAST(GREATEST(COALESCE(p_overdue_days, 0), 0), 60)) / 60
         + CASE WHEN COALESCE(p_limit, 0) <= 0 THEN 0::numeric
                ELSE 300::numeric * (p_limit - LEAST(GREATEST(COALESCE(p_principal_open, 0), 0), p_limit)) / p_limit END
         )))::integer
$$;

-- Números do cliente para a tela de recebimento, agora com as parcelas pagas em dia (para o score).
CREATE OR REPLACE FUNCTION app.credit_customer_stats(p_customer_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH since AS (SELECT app.credit_today() - 365 AS day),
  paid AS (
    SELECT i.due_date, pg_catalog.max(al.received_on) AS paid_on
      FROM public.credit_installment i
      JOIN public.credit_account a ON a.id = i.account_id AND a.deleted_at IS NULL AND a.customer_id = p_customer_id
      JOIN public.credit_allocation al ON al.installment_id = i.id AND al.deleted_at IS NULL
      JOIN public.credit_payment cp ON cp.id = al.payment_id AND cp.deleted_at IS NULL
     WHERE i.deleted_at IS NULL
     GROUP BY i.id, i.due_date, i.amount
    HAVING pg_catalog.sum(al.principal) >= i.amount
       AND pg_catalog.bool_and(cp.method NOT IN ('return', 'cancel'))
  ),
  recent AS (SELECT p.* FROM paid p, since WHERE p.paid_on > since.day),
  sales AS (
    SELECT s.total FROM public.sale s, since
     WHERE s.customer_id = p_customer_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date > since.day
    UNION ALL
    SELECT s.total FROM public.imported_sale s, since
     WHERE s.customer_id = p_customer_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND (s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date > since.day
  )
  SELECT pg_catalog.jsonb_build_object(
    'avg_payment_days', (SELECT pg_catalog.round(pg_catalog.avg(r.paid_on - r.due_date), 1) FROM recent r),
    'paid_installments', (SELECT pg_catalog.count(*) FROM recent),
    'on_time_installments', (SELECT pg_catalog.count(*) FROM recent r WHERE r.paid_on <= r.due_date),
    'avg_ticket', (SELECT pg_catalog.round(pg_catalog.avg(s.total), 2) FROM sales s),
    'sales_count', (SELECT pg_catalog.count(*) FROM sales),
    'customer_group_name', (SELECT g.name FROM public.customer c
                              JOIN public.customer_group g ON g.id = c.customer_group_id AND g.deleted_at IS NULL
                             WHERE c.id = p_customer_id)
  )
$$;

REVOKE ALL ON FUNCTION app.credit_score(integer, integer, integer, numeric, numeric) FROM PUBLIC;
