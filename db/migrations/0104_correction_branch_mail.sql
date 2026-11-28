-- Up Migration

-- E-mail da filial (parte 2): o pedido de carta de correção ao fornecedor sai pela conta de e-mail
-- da filial que recebeu a nota (com "Enviar os pedidos de carta de correção" ligado), e não mais por
-- um servidor geral da central. Filial sem conta ou com o envio desligado: o pedido espera na fila
-- e a tela oferece o pedido manual.

DROP FUNCTION app.correction_email_claim(integer);

-- E-mails da vez (até p_limit), só das filiais com o envio ligado: o destinatário, o assunto, o
-- texto e a conta da filial (com a senha cifrada, que a API abre). Cada um ganha mais uma
-- tentativa e a próxima hora de tentar, para outra rodada não pegar junto.
CREATE FUNCTION app.correction_email_claim(p_limit integer)
RETURNS TABLE (id uuid, branch_id uuid, to_address text, subject text, body text,
               from_address text, smtp_host text, smtp_port integer, encrypted_password bytea)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  RETURN QUERY
    WITH due AS (
      SELECT e.id FROM public.purchase_correction_email e
        JOIN public.purchase_correction c ON c.id = e.correction_id
        JOIN public.branch_mail_account a ON a.branch_id = c.branch_id AND a.deleted_at IS NULL AND a.send_corrections
       WHERE e.status = 'pending' AND e.next_attempt_at <= pg_catalog.now() AND e.deleted_at IS NULL AND c.status = 'open'
       ORDER BY e.next_attempt_at, e.id
       LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100)
       FOR UPDATE OF e SKIP LOCKED
    ), claimed AS (
      UPDATE public.purchase_correction_email e
         SET attempts = e.attempts + 1,
             next_attempt_at = pg_catalog.now() + pg_catalog.make_interval(mins => LEAST(10 * (e.attempts + 1), 240))
        FROM due WHERE e.id = due.id
      RETURNING e.id, e.to_address, e.correction_id
    )
    SELECT cl.id, c.branch_id, cl.to_address,
           pg_catalog.format('Pedido de carta de correção - NF-e %s série %s', i.number, i.series),
           app.purchase_correction_text(cl.correction_id),
           a.address, a.smtp_host, a.smtp_port, a.encrypted_password
      FROM claimed cl
      JOIN public.purchase_correction c ON c.id = cl.correction_id
      JOIN public.purchase_invoice i ON i.id = c.invoice_id
      JOIN public.branch_mail_account a ON a.branch_id = c.branch_id AND a.deleted_at IS NULL;
END;
$$;

-- A filial da nota envia os pedidos por e-mail? (a tela da pendência avisa quando não).
CREATE FUNCTION app.purchase_invoice_mail_enabled(p_invoice_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.purchase_invoice i
      JOIN public.branch_mail_account a ON a.branch_id = i.branch_id AND a.deleted_at IS NULL AND a.send_corrections
     WHERE i.id = p_invoice_id AND i.economic_group_id = app.current_user_group()
       AND i.branch_id = ANY (app.allowed_branch_ids()))
$$;

REVOKE ALL ON FUNCTION app.correction_email_claim(integer), app.purchase_invoice_mail_enabled(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.correction_email_claim(integer), app.purchase_invoice_mail_enabled(uuid) TO farmaerp_app;
