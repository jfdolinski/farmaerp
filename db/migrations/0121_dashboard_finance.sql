-- Up Migration

-- Painel, parte 4: financeiro. Lido direto das tabelas (títulos, baixas, parcelas do crediário e
-- lançamentos do cashback), que já são pequenas e indexadas por filial e data.
--   A pagar (purchases.view ou payables.pay): em aberto, vencido, a vencer no período, pago no período
--   (com juros e desconto) e a previsão das próximas 8 semanas; por fornecedor.
--   A receber do crediário (credit.view, pela filial da venda): em aberto, vencido, % de inadimplência,
--   recebido no período (devolução e cancelamento não são recebimento); clientes em atraso.
--   Cashback (credit.view): gerado, usado e vencido no período, pela filial; saldo dos clientes (a rede).
-- O nome do cliente aparece para quem tem customers.view; o documento vai sempre mascarado.

CREATE FUNCTION app.dashboard_finance(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_days integer;
  v_prev_from date;
  v_prev_to date;
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_branch uuid;
  f_supplier uuid;
  v_pay uuid[];
  v_credit uuid[];
  v_names boolean := app.has_permission_anywhere('customers.view');
  v_payables jsonb;
  v_credit_json jsonb;
  v_cashback jsonb;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_supplier := NULLIF(f ->> 'supplier', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = pg_catalog.format('%s a %s.', p_from, p_to);
  END IF;
  v_days := p_to - p_from + 1;
  v_prev_to := p_from - 1;
  v_prev_from := p_from - v_days;

  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('purchases.view', b) OR app.has_permission('payables.pay', b)), '{}'),
         COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('credit.view', b)), '{}')
    INTO v_pay, v_credit
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_pay) = 0 AND pg_catalog.cardinality(v_credit) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem financeiro.';
  END IF;

  IF pg_catalog.cardinality(v_pay) > 0 THEN
    WITH t AS (
      SELECT p.*, p.amount - p.paid_principal AS balance FROM public.purchase_payable p
       WHERE p.economic_group_id = v_group AND p.deleted_at IS NULL AND p.branch_id = ANY (v_pay)
         AND (f_supplier IS NULL OR p.supplier_id = f_supplier)
    ),
    paid AS (
      SELECT x.*, x.paid_on >= p_from AS cur FROM public.purchase_payable_payment x
        JOIN t ON t.id = x.payable_id
       WHERE x.deleted_at IS NULL AND x.reversed_at IS NULL AND x.paid_on BETWEEN v_prev_from AND p_to
    )
    SELECT pg_catalog.jsonb_build_object(
      'open', (SELECT COALESCE(pg_catalog.sum(t.balance), 0) FROM t WHERE t.status <> 'paid'),
      'open_count', (SELECT pg_catalog.count(*) FROM t WHERE t.status <> 'paid'),
      'overdue', (SELECT COALESCE(pg_catalog.sum(t.balance), 0) FROM t WHERE t.status <> 'paid' AND t.due_date < v_today),
      'overdue_count', (SELECT pg_catalog.count(*) FROM t WHERE t.status <> 'paid' AND t.due_date < v_today),
      'due', pg_catalog.jsonb_build_object(
        'current', (SELECT COALESCE(pg_catalog.sum(t.amount), 0) FROM t WHERE t.due_date BETWEEN p_from AND p_to),
        'previous', (SELECT COALESCE(pg_catalog.sum(t.amount), 0) FROM t WHERE t.due_date BETWEEN v_prev_from AND v_prev_to)),
      'paid', pg_catalog.jsonb_build_object(
        'current', (SELECT COALESCE(pg_catalog.sum(paid.paid_amount), 0) FROM paid WHERE paid.cur),
        'previous', (SELECT COALESCE(pg_catalog.sum(paid.paid_amount), 0) FROM paid WHERE NOT paid.cur),
        'interest', (SELECT COALESCE(pg_catalog.sum(paid.interest), 0) FROM paid WHERE paid.cur),
        'discount', (SELECT COALESCE(pg_catalog.sum(paid.discount), 0) FROM paid WHERE paid.cur)),
      -- Saldo a vencer nas próximas 8 semanas (a semana 0 começa hoje; o vencido fica à parte).
      'weeks', (
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'from', v_today + w * 7, 'to', v_today + w * 7 + 6,
                 'amount', (SELECT COALESCE(pg_catalog.sum(t.balance), 0) FROM t
                             WHERE t.status <> 'paid' AND t.due_date BETWEEN v_today + w * 7 AND v_today + w * 7 + 6))
                 ORDER BY w)
          FROM pg_catalog.generate_series(0, 7) AS w),
      'suppliers', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'key', g.supplier_id, 'label', g.name, 'open', g.open, 'overdue', g.overdue, 'next_due', g.next_due, 'titles', g.titles)
                 ORDER BY g.open DESC, g.name)
          FROM (SELECT t.supplier_id, COALESCE(s.trade_name, s.legal_name, 'Sem fornecedor') AS name,
                       pg_catalog.sum(t.balance) AS open,
                       COALESCE(pg_catalog.sum(t.balance) FILTER (WHERE t.due_date < v_today), 0) AS overdue,
                       pg_catalog.min(t.due_date) FILTER (WHERE t.due_date >= v_today) AS next_due,
                       pg_catalog.count(*) AS titles
                  FROM t LEFT JOIN public.supplier s ON s.id = t.supplier_id
                 WHERE t.status <> 'paid'
                 GROUP BY t.supplier_id, s.trade_name, s.legal_name
                 ORDER BY pg_catalog.sum(t.balance) DESC LIMIT 20) g), '[]'::jsonb)
    ) INTO v_payables;
  END IF;

  IF pg_catalog.cardinality(v_credit) > 0 THEN
    WITH inst AS (
      SELECT i.*, a.customer_id,
             i.amount - COALESCE((SELECT pg_catalog.sum(al.principal) FROM public.credit_allocation al
                                   WHERE al.installment_id = i.id AND al.deleted_at IS NULL), 0) AS balance
        FROM public.credit_installment i
        JOIN public.credit_account a ON a.id = i.account_id
       WHERE i.economic_group_id = v_group AND i.deleted_at IS NULL AND i.branch_id = ANY (v_credit)
    ),
    got AS (
      SELECT al.*, al.received_on >= p_from AS cur FROM public.credit_allocation al
        JOIN public.credit_payment cp ON cp.id = al.payment_id AND cp.deleted_at IS NULL AND cp.method NOT IN ('return', 'cancel')
        JOIN public.credit_installment i ON i.id = al.installment_id
       WHERE al.economic_group_id = v_group AND al.deleted_at IS NULL AND i.branch_id = ANY (v_credit)
         AND al.received_on BETWEEN v_prev_from AND p_to
    ),
    cb AS (
      SELECT e.*, (e.created_at AT TIME ZONE 'America/Sao_Paulo')::date AS day FROM public.cashback_entry e
       WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL AND e.branch_id = ANY (v_credit)
         AND e.created_at >= (v_prev_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
         AND e.created_at < ((p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
    )
    SELECT pg_catalog.jsonb_build_object(
      'open', (SELECT COALESCE(pg_catalog.sum(inst.balance), 0) FROM inst WHERE inst.balance > 0),
      'overdue', (SELECT COALESCE(pg_catalog.sum(inst.balance), 0) FROM inst WHERE inst.balance > 0 AND inst.due_date < v_today),
      'overdue_customers', (SELECT pg_catalog.count(DISTINCT inst.customer_id) FROM inst WHERE inst.balance > 0 AND inst.due_date < v_today),
      'default_pct', (SELECT CASE WHEN COALESCE(pg_catalog.sum(inst.balance), 0) > 0
                                  THEN pg_catalog.round(100 * COALESCE(pg_catalog.sum(inst.balance) FILTER (WHERE inst.due_date < v_today), 0)
                                                        / pg_catalog.sum(inst.balance), 2) END
                        FROM inst WHERE inst.balance > 0),
      'received', pg_catalog.jsonb_build_object(
        'current', (SELECT COALESCE(pg_catalog.sum(got.principal + got.interest + got.fee), 0) FROM got WHERE got.cur),
        'previous', (SELECT COALESCE(pg_catalog.sum(got.principal + got.interest + got.fee), 0) FROM got WHERE NOT got.cur),
        'interest', (SELECT COALESCE(pg_catalog.sum(got.interest + got.fee), 0) FROM got WHERE got.cur)),
      'due', pg_catalog.jsonb_build_object(
        'current', (SELECT COALESCE(pg_catalog.sum(inst.amount), 0) FROM inst WHERE inst.due_date BETWEEN p_from AND p_to),
        'previous', (SELECT COALESCE(pg_catalog.sum(inst.amount), 0) FROM inst WHERE inst.due_date BETWEEN v_prev_from AND v_prev_to)),
      'weeks', (
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'from', v_today + w * 7, 'to', v_today + w * 7 + 6,
                 'amount', (SELECT COALESCE(pg_catalog.sum(inst.balance), 0) FROM inst
                             WHERE inst.balance > 0 AND inst.due_date BETWEEN v_today + w * 7 AND v_today + w * 7 + 6))
                 ORDER BY w)
          FROM pg_catalog.generate_series(0, 7) AS w),
      -- Clientes com parcela vencida, dos que devem mais primeiro.
      'late', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'customer_id', g.customer_id,
                 'name', CASE WHEN v_names THEN c.name ELSE pg_catalog.left(c.name, 1) || '***' END,
                 'document', app.mask_document(c.document), 'overdue', g.overdue, 'installments', g.installments,
                 'oldest_due', g.oldest_due, 'days', v_today - g.oldest_due)
                 ORDER BY g.overdue DESC, g.oldest_due)
          FROM (SELECT inst.customer_id, pg_catalog.sum(inst.balance) AS overdue, pg_catalog.count(*) AS installments,
                       pg_catalog.min(inst.due_date) AS oldest_due
                  FROM inst WHERE inst.balance > 0 AND inst.due_date < v_today
                 GROUP BY inst.customer_id
                 ORDER BY pg_catalog.sum(inst.balance) DESC LIMIT 20) g
          JOIN public.customer c ON c.id = g.customer_id), '[]'::jsonb),
      'cashback', pg_catalog.jsonb_build_object(
        'earned', pg_catalog.jsonb_build_object(
          'current', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'earn' AND cb.day >= p_from),
          'previous', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'earn' AND cb.day < p_from)),
        'used', pg_catalog.jsonb_build_object(
          'current', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'use' AND cb.status = 'confirmed' AND cb.day >= p_from),
          'previous', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'use' AND cb.status = 'confirmed' AND cb.day < p_from)),
        'expired', pg_catalog.jsonb_build_object(
          'current', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'expire' AND cb.day >= p_from),
          'previous', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'expire' AND cb.day < p_from)),
        -- Saldo dos clientes que ganharam nas filiais mostradas (o saldo vale na rede toda).
        'balance', (
          SELECT COALESCE(pg_catalog.sum((app.cashback_balance(x.customer_id) ->> 'available')::numeric
                                          + (app.cashback_balance(x.customer_id) ->> 'waiting')::numeric), 0)
            FROM (SELECT DISTINCT e.customer_id FROM public.cashback_entry e
                   WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL AND e.kind = 'earn' AND e.branch_id = ANY (v_credit)) x))
    ) INTO v_credit_json;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'period', pg_catalog.jsonb_build_object('from', p_from, 'to', p_to),
    'previous', pg_catalog.jsonb_build_object('from', v_prev_from, 'to', v_prev_to),
    'today', v_today,
    'payables', v_payables,
    'credit', v_credit_json);
END;
$$;
REVOKE ALL ON FUNCTION app.dashboard_finance(date, date, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_finance(date, date, jsonb) TO farmaerp_app;
