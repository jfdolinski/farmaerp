-- Up Migration

-- Desempenho das regras de acesso (RLS). As políticas chamavam app.has_permission(código, branch_id)
-- para cada linha lida, e cada chamada é uma consulta: 50 mil linhas custavam segundos só na
-- conferência. Uma função que depende da linha não pode ser calculada uma vez só.
--
-- Agora a política pergunta uma vez por consulta "em quais filiais este usuário tem a permissão" e
-- compara a filial da linha com essa lista:
--
--   app.has_permission('x', branch_id)
--     vira
--   branch_id = ANY ((SELECT app.permitted_branch_ids('x'))::uuid[])
--
-- O (SELECT ...) sem relação com a linha é calculado uma única vez por consulta. A lista é montada
-- com a própria app.has_permission, filial por filial, então o resultado é o mesmo por construção
-- (o teste permission-initplan compara as duas formas para todo usuário, permissão e filial).
--
-- Na mesma passada, as políticas que chamavam app.allowed_branch_ids() e app.current_user_group()
-- sem o (SELECT ...) ganham o (SELECT ...), pelo mesmo motivo.
--
-- discount_rule é a única tabela destas com filial opcional (regra da rede inteira): a linha sem
-- filial continua sendo conferida com app.has_permission(código, NULL), também uma vez por consulta.
--
-- As 76 políticas abaixo foram geradas a partir do texto atual de cada uma no catálogo (pg_policies),
-- trocando só as chamadas; por isso aparecem com os parênteses que o Postgres escreve.

-- Filiais em que o usuário da sessão tem a permissão.
CREATE FUNCTION app.permitted_branch_ids(p_code text) RETURNS uuid[]
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.array_agg(allowed.id), '{}'::uuid[])
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS allowed(id)
   WHERE app.has_permission(p_code, allowed.id)
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.permitted_branch_ids(text) TO farmaerp_app;

ALTER POLICY abc_curve_setting_select ON abc_curve_setting
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('customers.view'::text))::uuid[]))));

ALTER POLICY branch_certificate_select ON branch_certificate
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY (( SELECT app.allowed_branch_ids() AS allowed_branch_ids)::uuid[])) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.manage'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.certificate'::text))::uuid[])))));

ALTER POLICY branch_csc_select ON branch_csc
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY (( SELECT app.allowed_branch_ids() AS allowed_branch_ids)::uuid[])) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.manage'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.certificate'::text))::uuid[])))));

ALTER POLICY branch_dfe_sync_select ON branch_dfe_sync
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.certificate'::text))::uuid[])))));

ALTER POLICY branch_mail_account_select ON branch_mail_account
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('mail.manage'::text))::uuid[]))));

ALTER POLICY branch_mail_event_select ON branch_mail_event
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('mail.manage'::text))::uuid[]))));

ALTER POLICY branch_mail_message_select ON branch_mail_message
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('mail.manage'::text))::uuid[]))));

ALTER POLICY cash_alert_select ON cash_alert
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY cash_movement_select ON cash_movement
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY cash_session_select ON cash_session
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY cash_session_count_select ON cash_session_count
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY central_nfe_select ON central_nfe
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[]))));

ALTER POLICY central_nfe_series_select ON central_nfe_series
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[]))));

ALTER POLICY channel_order_notice_select ON channel_order_notice
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY controlled_dispensing_select ON controlled_dispensing
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('controlled.view'::text))::uuid[]))));

ALTER POLICY customer_abc_select ON customer_abc
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('customers.view'::text))::uuid[]))));

ALTER POLICY customer_abc_event_select ON customer_abc_event
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('customers.view'::text))::uuid[]))));

ALTER POLICY delivery_receipt_select ON delivery_receipt
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY dfe_document_select ON dfe_document
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY discount_rule_select ON discount_rule
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (((branch_id IS NULL AND (SELECT app.has_permission('rules.view'::text, NULL::uuid))) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('rules.view'::text))::uuid[]))) OR ((branch_id IS NULL AND (SELECT app.has_permission('rules.manage'::text, NULL::uuid))) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('rules.manage'::text))::uuid[]))))));

ALTER POLICY document_import_select ON document_import
  USING ((economic_group_id = (SELECT app.current_user_group())));

ALTER POLICY document_import_note_select ON document_import_note
  USING ((economic_group_id = (SELECT app.current_user_group())));

ALTER POLICY fiscal_document_select ON fiscal_document
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY fiscal_number_void_select ON fiscal_number_void
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY health_professional_select ON health_professional
  USING ((economic_group_id = (SELECT app.current_user_group())));

ALTER POLICY imported_sale_select ON imported_sale
  USING ((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])));

ALTER POLICY imported_stock_note_select ON imported_stock_note
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) OR (counterpart_branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY payment_form_select ON payment_form
  USING ((economic_group_id = (SELECT app.current_user_group())));

ALTER POLICY payment_form_event_select ON payment_form_event
  USING ((economic_group_id = (SELECT app.current_user_group())));

ALTER POLICY pbm_authorization_select ON pbm_authorization
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY pbm_program_branch_select ON pbm_program_branch
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('pbm.manage'::text))::uuid[]))));

ALTER POLICY pdv_auth_event_select ON pdv_auth_event
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('users.view'::text))::uuid[]))));

ALTER POLICY pdv_cart_discard_select ON pdv_cart_discard
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY product_cost_select ON product_cost
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY product_pricing_select ON product_pricing
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id IS NULL) OR (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])))));

ALTER POLICY product_tax_rule_select ON product_tax_rule
  USING ((economic_group_id = (SELECT app.current_user_group())));

ALTER POLICY purchase_checkin_select ON purchase_checkin
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY purchase_checkin_count_select ON purchase_checkin_count
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY purchase_correction_select ON purchase_correction
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[]))));

ALTER POLICY purchase_invoice_select ON purchase_invoice
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY purchase_invoice_audit_select ON purchase_invoice_audit
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[]))));

ALTER POLICY purchase_invoice_document_select ON purchase_invoice_document
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY purchase_invoice_event_select ON purchase_invoice_event
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY purchase_invoice_installment_select ON purchase_invoice_installment
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[]))));

ALTER POLICY purchase_invoice_item_select ON purchase_invoice_item
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY purchase_invoice_item_batch_select ON purchase_invoice_item_batch
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY purchase_invoice_item_cost_release_select ON purchase_invoice_item_cost_release
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY purchase_invoice_summary_select ON purchase_invoice_summary
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY purchase_key_request_select ON purchase_key_request
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY purchase_payable_select ON purchase_payable
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY purchase_payable_confirmation_select ON purchase_payable_confirmation
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY purchase_payable_payment_select ON purchase_payable_payment
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY purchase_price_update_select ON purchase_price_update
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY purchase_return_select ON purchase_return
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[]))));

ALTER POLICY purchase_return_item_select ON purchase_return_item
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[]))));

ALTER POLICY purchase_return_tax_setting_select ON purchase_return_tax_setting
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[]))));

ALTER POLICY purchase_shortage_select ON purchase_shortage
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY quote_select ON quote
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY quote_separation_select ON quote_separation
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY sale_select ON sale
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY sale_alert_select ON sale_alert
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY sale_checkout_event_select ON sale_checkout_event
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY sale_delivery_select ON sale_delivery
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY sale_email_select ON sale_email
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY sale_return_select ON sale_return
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'::text))::uuid[]))));

ALTER POLICY sales_goal_select ON sales_goal
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))));

ALTER POLICY service_invoice_select ON service_invoice
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'::text))::uuid[])))));

ALTER POLICY stock_count_select ON stock_count
  USING ((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])));

ALTER POLICY supervisor_release_select ON supervisor_release
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('releases.view'::text))::uuid[]))));

ALTER POLICY supplier_correction_select ON supplier_correction
  USING (((branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'::text))::uuid[]))));

ALTER POLICY sync_conflict_select ON sync_conflict
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY ((SELECT app.permitted_branch_ids('sync.view'::text))::uuid[]))));

ALTER POLICY terminal_insert ON terminal
  WITH CHECK ((branch_id = ANY ((SELECT app.permitted_branch_ids('terminals.request'::text))::uuid[])));

ALTER POLICY terminal_select ON terminal
  USING ((branch_id = ANY ((SELECT app.permitted_branch_ids('terminals.view'::text))::uuid[])));

ALTER POLICY terminal_update ON terminal
  USING ((branch_id = ANY ((SELECT app.permitted_branch_ids('terminals.approve'::text))::uuid[])))
  WITH CHECK ((branch_id = ANY ((SELECT app.permitted_branch_ids('terminals.approve'::text))::uuid[])));

ALTER POLICY terminal_fiscal_series_select ON terminal_fiscal_series
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (branch_id = ANY (( SELECT app.allowed_branch_ids() AS allowed_branch_ids)::uuid[])) AND ((branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.view'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.manage'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.certificate'::text))::uuid[])) OR (branch_id = ANY ((SELECT app.permitted_branch_ids('terminals.view'::text))::uuid[])))));

ALTER POLICY terminal_fiscal_series_event_select ON terminal_fiscal_series_event
  USING (((economic_group_id = ( SELECT app.current_user_group() AS current_user_group)) AND (EXISTS ( SELECT 1
   FROM terminal_fiscal_series s
  WHERE ((s.id = terminal_fiscal_series_event.series_id) AND ((s.branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.view'::text))::uuid[])) OR (s.branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.manage'::text))::uuid[]))))))));
