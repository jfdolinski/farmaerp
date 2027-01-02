import { afterAll, describe, expect, it } from 'vitest';
import { runMigrations } from '../scripts/lib.mjs';
import { asOwner, closePools, connectionConfig, ownerPool } from './helpers.mjs';

afterAll(closePools);

const EXPECTED_TABLES = [
  'abc_curve_setting', 'accountant', 'accountant_dispatch', 'agreement', 'agreement_invoice', 'agreement_invoice_item', 'app_release', 'attendance', 'auth_event', 'biometric_consent', 'branch', 'branch_calendar', 'branch_catalog_key', 'branch_certificate', 'branch_company_event', 'branch_csc', 'branch_dfe_sync', 'branch_flow_key',
  'branch_group', 'branch_mail_account', 'branch_mail_event', 'branch_mail_message', 'branch_whatsapp', 'branch_whatsapp_notice', 'cash_alert', 'cash_movement', 'cash_session', 'cash_session_count', 'cash_session_event', 'cashback_allocation', 'cashback_entry', 'cashback_policy', 'catalog_manufacturer', 'catalog_product', 'catalog_product_barcode',
  'catalog_product_image', 'catalog_product_pmc', 'catalog_product_tax', 'catalog_refresh_request', 'catalog_relink_run', 'catalog_service_tax', 'catalog_sync_run', 'catalog_tax_fetch', 'central_nfe', 'central_nfe_series', 'channel_order_notice', 'code_counter', 'commission_entry', 'company', 'controlled_dispensing', 'counter_device', 'counter_event', 'counter_slot', 'coupon_campaign', 'coupon_campaign_branch', 'coupon_campaign_department', 'coupon_issue', 'coupon_use',
  'credit_account', 'credit_account_event', 'credit_allocation', 'credit_installment', 'credit_operation', 'credit_payment', 'credit_policy', 'credit_receipt', 'customer', 'customer_abc', 'customer_abc_event', 'customer_address', 'customer_agreement', 'customer_consent_event', 'customer_dependent', 'customer_group', 'customer_legacy_link', 'customer_phone',
  'customer_pin', 'customer_pin_event', 'customer_professional', 'customer_social', 'dashboard_refresh', 'dashboard_stock_day', 'delivery_receipt', 'delivery_setting', 'dfe_document', 'discount_extension', 'discount_rule', 'document_import', 'document_import_note', 'dva_budget', 'dva_competitor', 'dva_use', 'economic_group', 'expense', 'expense_allocation', 'expense_event', 'expense_exemption', 'expense_mail', 'expense_mail_file', 'expense_schedule', 'expense_tax', 'expense_type', 'face_template', 'fiscal_cfop_entry_map', 'fiscal_document', 'fiscal_event', 'fiscal_nbs', 'fiscal_ncm', 'fiscal_ncm_rule', 'fiscal_number_void', 'fiscal_operation', 'fiscal_operation_cfop', 'fiscal_resend_attempt', 'fiscal_table_download',
  'flow_order_receipt', 'goal_growth', 'goal_growth_setting', 'goods_receipt', 'goods_receipt_invoice', 'health_professional', 'holiday', 'import_pending_issuer', 'import_waiting_note', 'imported_fraction_change', 'imported_sale', 'imported_sale_item', 'imported_sale_payment', 'imported_stock_note', 'imported_stock_note_item', 'label_image', 'label_print', 'label_template', 'legacy_credit_sale', 'legacy_credit_sale_item', 'limit_type', 'login_image',
  'nfce_resend_request', 'nfe_correction', 'payment_form', 'payment_form_event', 'payment_form_pix', 'pbm_authorization', 'pbm_authorization_item', 'pbm_program', 'pbm_program_branch', 'pbm_reversal', 'pbm_reversal_item', 'pbm_test_rule', 'pdv_auth_event', 'pdv_cart_discard', 'pdv_customer_cache', 'pdv_item_change', 'permission',
  'platform_access', 'platform_admin', 'postal_code', 'print_server', 'product', 'product_abc', 'product_abc_category_rule', 'product_abc_event', 'product_abc_setting', 'product_barcode', 'product_barcode_channel', 'product_batch', 'product_batch_event', 'product_branch_status', 'product_catalog_event',
  'product_category', 'product_cost', 'product_cost_restatement', 'product_group', 'product_import_price_mark', 'product_label_event', 'product_network_status', 'product_pmc', 'product_price', 'product_pricing', 'product_rule', 'product_status_event', 'product_stock_level', 'product_stock_level_event', 'product_supplier', 'product_tax_rule', 'purchase_checkin', 'purchase_checkin_count',
  'purchase_correction', 'purchase_correction_email', 'purchase_correction_line', 'purchase_correction_setting', 'purchase_invoice', 'purchase_invoice_audit', 'purchase_invoice_document', 'purchase_invoice_event', 'purchase_invoice_installment', 'purchase_invoice_item',
  'purchase_invoice_item_batch', 'purchase_invoice_item_cost_release', 'purchase_invoice_summary', 'purchase_key_request', 'purchase_operation_confirmation', 'purchase_order', 'purchase_order_event', 'purchase_order_item', 'purchase_order_receipt', 'purchase_payable', 'purchase_payable_adjustment', 'purchase_payable_confirmation', 'purchase_payable_edit', 'purchase_payable_payment', 'purchase_price_decision', 'purchase_price_update', 'purchase_request', 'purchase_request_event', 'purchase_return', 'purchase_return_item',
  'purchase_return_tax_setting', 'purchase_shortage', 'push_device', 'push_notification', 'quote', 'quote_card', 'quote_card_event', 'quote_item', 'quote_separation', 'quote_separation_event', 'quote_separation_item', 'region', 'registry_merge', 'release_request', 'role', 'role_limit', 'role_permission', 'routine', 'routine_run', 'rule_type', 'sale', 'sale_alert', 'sale_checkout_event', 'sale_delivery',
  'sale_delivery_address_change', 'sale_email', 'sale_item', 'sale_item_discount', 'sale_margin', 'sale_payment', 'sale_print', 'sale_return', 'sale_return_item', 'sales_alert', 'sales_channel', 'sales_goal', 'sales_ratio_goal', 'sales_target', 'sample_count', 'sample_count_item', 'sample_count_schedule', 'schedule_day', 'schedule_entry', 'schedule_person', 'schedule_publication', 'schedule_published', 'schedule_setting', 'schedule_shift', 'screen_usage', 'service_invoice', 'signup_request',
  'slow_request', 'sngpc_branch', 'sngpc_credential', 'sngpc_dispensing_complement', 'sngpc_movement', 'sngpc_submission', 'staff_app_link', 'staff_device', 'standard_reason', 'stock_balance', 'stock_count', 'stock_count_item', 'stock_coverage_default', 'stock_coverage_rule', 'stock_minmax_setting', 'stock_movement', 'supervisor_release', 'supplier', 'supplier_correction', 'supplier_finance', 'support_call', 'support_call_signal', 'support_conversation', 'support_event', 'support_message', 'sync_change', 'sync_conflict',
  'sync_receipt', 'task', 'task_file', 'task_routine', 'technical_responsible', 'technical_responsible_csrt', 'terminal', 'terminal_credential_delivery', 'terminal_event', 'terminal_fiscal_series', 'terminal_fiscal_series_event', 'terminal_log', 'terminal_pairing_request', 'terminal_status', 'terminal_update_event', 'user_account',
  'user_branch', 'user_credential', 'user_favorite_screen', 'user_pdv_habit', 'user_pdv_habit_run', 'user_pin', 'user_pin_history', 'user_role', 'user_session', 'user_table_layout', 'weather_archive_load', 'weather_day', 'weather_station', 'web_access_link', 'whatsapp_blocked_number', 'whatsapp_message', 'xml_export'
];

async function publicTables() {
  const { rows } = await ownerPool.query(`
    SELECT c.oid, c.relname, c.relrowsecurity
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p')
     ORDER BY c.relname`);
  return rows;
}

describe('migrations', () => {
  it('não aplicam nada na segunda execução', async () => {
    const applied = await runMigrations(
      connectionConfig('farmaerp_migrator', process.env.FARMAERP_MIGRATOR_PASSWORD),
    );
    expect(applied).toEqual([]);

    const { rows } = await ownerPool.query(
      'SELECT name FROM db_migrations.applied_migrations ORDER BY name',
    );
    expect(rows.map((row) => row.name)).toEqual([
      '0001_table_standard',
      '0002_multibranch_structure',
      '0003_row_level_security',
      '0004_active_views',
      '0005_error_codes_and_trace',
      '0006_terminal_pairing',
      '0007_human_codes',
      '0008_authentication',
      '0009_roles_and_permissions',
      '0010_products',
      '0011_product_prices_and_status',
      '0012_product_rules',
      '0013_stock',
      '0014_stock_operations',
      '0015_customers',
      '0016_agreements',
      '0017_fiscal_setup',
      '0018_branch_cnpj_root',
      '0019_company_branch_admin',
      '0020_terminal_fiscal_series',
      '0021_catalog_product_tax',
      '0022_suppliers',
      '0023_purchase_invoices',
      '0024_purchase_invoice_posting',
      '0025_purchase_invoice_download',
      '0026_service_invoices',
      '0027_value_limits',
      '0028_catalog_images',
      '0029_pdv_sync_download',
      '0030_pdv_sync_upload',
      '0031_pdv_sync_monitor',
      '0032_sales',
      '0033_pdv_pin',
      '0034_pdv_sale_rules',
      '0035_controlled',
      '0036_cash_close',
      '0037_quotes',
      '0038_quote_checkout',
      '0039_sale_returns',
      '0040_return_credit', '0041_pdv_auth', '0042_face', '0043_discounts', '0044_sale_discounts', '0045_sync_retry', '0046_store_credit', '0047_store_credit_pdv', '0048_platform', '0049_cashback', '0050_cashback_pdv', '0051_agreement_invoice', '0052_sngpc_maintenance', '0053_app_release', '0054_sngpc_submission', '0055_nfce_terminal_credentials', '0056_controlled_antimicrobial_buyer', '0057_health_professional', '0058_pdv_customer_create', '0059_customer_purchase_history', '0060_nfce_document', '0061_document_import', '0062_imported_sale_queries', '0063_pdv_own_tax', '0064_nfe_import', '0065_imported_note_queries', '0066_opening_inventory', '0067_nfce_cancel_void', '0068_nfce_resend_fixes', '0069_terminal_nfce_cancel', '0070_pdv_cart_discard', '0071_import_issuer_destination', '0072_quote_merge_negative_stock', '0073_customer_abc_curve', '0074_purchase_invoice_content', '0075_terminal_fixed_seller', '0076_purchase_invoice_cancel_fraction', '0077_product_measure_unit', '0078_purchase_return', '0079_central_nfe', '0080_product_catalog_audit', '0081_login_image', '0082_platform_import', '0083_return_tax_settings', '0084_transfer_nfe', '0085_customer_company_nfe_sale', '0086_external_catalog', '0087_catalog_tax_sync', '0088_catalog_brand_department', '0089_nfe55_contingency', '0090_nfe55_sale_cancel', '0091_nfe55_cancel_terminal_central', '0092_voiding_disabled_states', '0093_alphanumeric_cnpj', '0094_nfe_correction', '0095_pbm', '0096_pbm_sale', '0097_pbm_reversal', '0098_purchase_correction', '0099_purchase_correction_email', '0100_supplier_correction_received', '0101_dashboard', '0102_dashboard_single_item', '0103_branch_mail', '0104_correction_branch_mail', '0105_import_price_by_note', '0106_import_network_price', '0107_purchase_invoice_origin', '0108_purchase_entry_panel', '0109_purchase_checkin', '0110_import_archive_formats', '0111_purchase_payable', '0112_purchase_price_update', '0113_sales_code_pin_policy', '0114_terminal_pin_change', '0115_purchase_key_request', '0116_branch_mail_inbox', '0117_sale_email', '0118_pdv_purchase_email', '0119_dashboard_stock', '0120_payable_payment', '0121_dashboard_finance', '0122_dashboard_customers', '0123_dashboard_goals', '0124_dashboard_seller_goal', '0125_pdv_product_cost', '0126_flow_quote', '0127_sale_delivery', '0128_purchase_checkin_scanner', '0129_purchase_checkin_compare', '0130_flow_delivery_send', '0131_flow_orders', '0132_dashboard_imported', '0133_customer_addresses', '0134_pdv_postal_codes', '0135_delivery_payment', '0136_pdv_flow_key', '0137_delivery_settlement', '0138_flow_contract_v2', '0139_flow_products', '0140_product_kind', '0141_pdv_product_kind', '0142_nfce_pending_reason', '0143_sale_audit_situation', '0144_ibs_cbs_status_code', '0145_nfce_resend_request', '0146_catalog_ibs_cbs', '0147_catalog_direct', '0148_product_catalog_control', '0149_catalog_details_service_tax', '0150_technical_responsible', '0151_simulated_nfce', '0152_pdv_sales_search', '0153_flow_products_changed', '0154_sale_checkout', '0155_quote_separation', '0156_flow_contract_v3', '0157_channel_order_delivery', '0158_separation_flow_v2', '0159_flow_customer', '0160_delivery_problem', '0161_payment_form', '0162_signup_request', '0163_signup_retention_notice', '0164_stock_count_header',
 '0165_terminal_auth_methods', '0166_permission_initplan', '0167_list_permission_initplan', '0168_pdv_pull_targets', '0169_dashboard_refresh_single', '0170_customer_display_release', '0171_customer_pin', '0172_catalog_stock_refresh', '0173_import_catalog_pending', '0174_customer_display_update', '0175_commission', '0176_platform_access', '0177_platform_change', '0178_product_import', '0179_pdv_installer',
      '0180_product_import_legacy_data',
      '0181_sales_target',
      '0182_remote_release',
      '0183_staff_device',
      '0184_attendance', '0185_min_margin', '0186_sale_invoice_document', '0187_network_price', '0188_staff_app_release', '0189_staff_app_link', '0190_pdv_customer_update', '0191_profit_indicator', '0192_dfe_auto_awareness', '0193_dfe_nsu_restart', '0194_dfe_sefaz_wait', '0195_promotion_import', '0196_goods_receipt', '0197_sample_count', '0198_sample_adjust', '0199_product_search_supplier_name', '0200_batch_barcode', '0201_dfe_schema_restart', '0202_competitor_prices', '0203_product_abc_curve', '0204_product_search_curve', '0205_pdv_product_curve', '0206_user_table_layout', '0207_user_pdv_habit', '0208_sale_item_discount_mode', '0209_checkin_group_volumes', '0210_pdv_product_sales', '0211_staff_app_long_session', '0212_support_chat', '0213_payment_form_pix', '0214_push_notifications', '0215_payment_form_pix_branch', '0216_support_calls', '0217_product_abc_simulation', '0218_product_average_simulation', '0219_stock_minmax_simulation', '0220_product_stock_level', '0221_purchase_suggestion', '0222_purchase_order', '0223_purchase_request', '0224_web_access_link', '0225_pdv_purchase_request', '0226_expenses', '0227_expense_schedule', '0228_expense_tax', '0229_pdv_update_permission', '0230_expense_mail', '0231_quote_controlled', '0232_controlled_seller_release', '0233_customer_professional', '0234_sngpc_complement_link', '0235_tasks', '0236_task_rating', '0237_task_push', '0238_ncm_tax', '0239_ncm_tax_screens', '0240_credit_receipt_selection', '0241_credit_score', '0242_checkin_suggestion', '0243_customer_history_products', '0244_quote_cards', '0245_user_favorite_screen', '0246_registry_merge', '0247_task_ranking_team', '0248_schedule_settings', '0249_schedule_grid', '0250_schedule_coupons', '0251_schedule_publish', '0252_discount_rule_page', '0253_operation_confirmation', '0254_fiscal_operation', '0255_purchase_item_operation', '0256_central_nfe_operation', '0257_import_cfop_operation', '0258_discount_product_batch', '0259_print_server_release', '0260_product_price_history', '0261_credit_import', '0262_dfe_visibility', '0263_credit_block_days_free', '0264_catalog_factory_price', '0265_payable_adjustments', '0266_purchase_price_pending', '0267_pdv_sale_print', '0268_purchase_fraction_maintenance', '0269_purchase_entry_delete', '0270_purchase_price_details', '0271_credit_account_edits', '0272_payment_form_check_coupon', '0273_label_template', '0274_label_emission', '0275_product_clone', '0276_barcode_13_uppercase', '0277_product_network_status', '0278_posted_invoice_columns', '0279_price_lookup', '0280_payment_form_receipt_print', '0281_margin_recalc', '0282_clone_without_discounts', '0283_catalog_auto_link', '0284_payable_sheet', '0285_routine_monitor', '0286_whatsapp', '0287_whatsapp_notices', '0288_pdv_whatsapp_consent', '0289_whatsapp_manual', '0290_whatsapp_supplier', '0291_pdv_whatsapp_sale_notice', '0292_dashboard_compare', '0293_dashboard_pace', '0294_dashboard_insights', '0295_dashboard_calendar', '0296_payable_delete', '0297_payable_merge_split', '0299_drop_fiscal_document_context', '0300_payable_import', '0301_user_pin_policy_checked', '0302_product_search_dates', '0303_fiscal_resend_batch', '0304_product_sheet', '0305_product_sheet_filters', '0306_credit_receipt', '0307_catalog_link_now', '0308_catalog_link_reason', '0309_catalog_relink', '0310_catalog_barcode_index', '0311_catalog_link_manufacturer', '0312_sale_tax_problems', '0313_goal_growth', '0314_dashboard_goal_indicators', '0315_branch_onboarding', '0316_expense_schedule_launch', '0317_pdv_android_release', '0318_quote_card_control', '0319_purchase_suggestion_filters', '0320_product_stock_movements', '0321_purchase_suggestion_sales_basis', '0322_purchase_suggestion_facets', '0323_stock_facing_financing', '0324_stock_shelf_list', '0325_stock_minmax_gaps', '0326_suggestion_curve_negative', '0327_purchase_group', '0328_stock_shelf_validity', '0329_stock_audit', '0330_category_price_range', '0331_sale_print', '0332_print_server', '0333_supplier_finance', '0334_weather', '0335_weather_sales', '0336_weather_archive', '0337_xml_export', '0338_accountant', '0339_cash_review', '0340_cash_closing_forms', '0341_screen_usage', '0342_pdv_screen_usage', '0343_staff_print_usage', '0344_purchase_price_family', '0345_entry_pending_prices', '0346_slow_request', '0347_customer_payment_social', '0348_standard_reason', '0349_pdv_standard_reason', '0350_pdv_item_change', '0351_expense_due_month', '0352_payable_barcode', '0353_payable_barcode_everywhere', '0354_price_analysis', '0355_price_without_change', '0356_purchase_summary_dismiss', '0357_discount_rule_batch', '0358_sell_by_weight', '0359_price_per_branch', '0360_price_exceptions_scope', '0361_supplier_cpf', '0362_discount_coupons', '0363_label_element_style', '0364_label_fields_qr', '0365_pmc_by_barcode_factor', '0366_label_shapes_layers', '0367_label_previous_price_30_days', '0368_trusted_entry', '0369_xml_text_entities', '0370_dashboard_negative_margin', '0371_product_cost_restatement', '0372_imported_fraction_reprocess', '0373_imported_supplier_name', '0374_label_products_once', '0375_dva_discount', '0376_discount_extension', '0377_product_conditions', '0378_door_counter_release', '0379_counter_link',
    ]);
  });
});

describe('padrão de todas as tabelas', () => {
  it('contém as tabelas esperadas', async () => {
    const tables = await publicTables();
    expect(tables.map((table) => table.relname)).toEqual(EXPECTED_TABLES);
  });

  it('toda tabela tem as colunas obrigatórias com os tipos corretos', async () => {
    const expected = {
      id: 'uuid',
      created_at: 'timestamp with time zone',
      updated_at: 'timestamp with time zone',
      deleted_at: 'timestamp with time zone',
      version: 'bigint',
      updated_by: 'uuid',
      trace_id: 'uuid',
    };
    for (const table of await publicTables()) {
      const { rows } = await ownerPool.query(
        `SELECT column_name, data_type FROM information_schema.columns
          WHERE table_schema = 'public' AND table_name = $1`,
        [table.relname],
      );
      const types = Object.fromEntries(rows.map((row) => [row.column_name, row.data_type]));
      expect(types, table.relname).toMatchObject(expected);
    }
  });

  it('toda tabela tem chave primária em id, com padrão uuidv7 e CHECK de versão', async () => {
    for (const table of await publicTables()) {
      const { rows: primaryKey } = await ownerPool.query(
        `SELECT a.attname
           FROM pg_index i
           JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey)
          WHERE i.indrelid = $1 AND i.indisprimary`,
        [table.oid],
      );
      expect(primaryKey.map((row) => row.attname), table.relname).toEqual(['id']);

      const { rows: columns } = await ownerPool.query(
        `SELECT column_default FROM information_schema.columns
          WHERE table_schema = 'public' AND table_name = $1 AND column_name = 'id'`,
        [table.relname],
      );
      expect(columns[0].column_default, table.relname).toBe('uuidv7()');

      const { rows: checks } = await ownerPool.query(
        `SELECT 1 FROM pg_constraint WHERE conrelid = $1 AND conname = $2`,
        [table.oid, `${table.relname}_id_uuid_v7_check`],
      );
      expect(checks, table.relname).toHaveLength(1);
    }
  });

  it('toda tabela tem triggers de auditoria e de bloqueio de exclusão, e RLS ativa', async () => {
    for (const table of await publicTables()) {
      expect(table.relrowsecurity, table.relname).toBe(true);
      const { rows } = await ownerPool.query(
        `SELECT tgname FROM pg_trigger WHERE tgrelid = $1 AND NOT tgisinternal AND tgenabled = 'O'`,
        [table.oid],
      );
      expect(rows.map((row) => row.tgname), table.relname).toEqual(
        expect.arrayContaining(['audit_row', 'block_physical_delete']),
      );
    }
  });

  it('toda tabela tem política de leitura para a API', async () => {
    for (const table of await publicTables()) {
      const { rows } = await ownerPool.query(
        `SELECT 1 FROM pg_policies
          WHERE schemaname = 'public' AND tablename = $1 AND cmd = 'SELECT'
            AND 'farmaerp_app' = ANY (roles)`,
        [table.relname],
      );
      expect(rows, table.relname).toHaveLength(1);
    }
  });

  it('apply_table_standard recusa tabela sem as colunas obrigatórias', async () => {
    await asOwner(async (client) => {
      await client.query('CREATE TABLE incomplete_table (id uuid PRIMARY KEY)');
      await expect(
        client.query(`CALL app.apply_table_standard('public.incomplete_table')`),
      ).rejects.toThrow(/colunas obrigatórias: created_at, updated_at, deleted_at, version, updated_by, trace_id/);
    });
  });
});

describe('papel da API', () => {
  it('não é superusuário, não ignora RLS e não cria objetos', async () => {
    const { rows } = await ownerPool.query(
      `SELECT rolsuper, rolbypassrls, rolcreatedb, rolcreaterole
         FROM pg_roles WHERE rolname = 'farmaerp_app'`,
    );
    expect(rows[0]).toEqual({
      rolsuper: false,
      rolbypassrls: false,
      rolcreatedb: false,
      rolcreaterole: false,
    });
  });

  it('não é dono de nenhuma tabela ou view', async () => {
    const { rows } = await ownerPool.query(`
      SELECT c.relname
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE n.nspname = 'public'
         AND pg_get_userbyid(c.relowner) = 'farmaerp_app'`);
    expect(rows).toEqual([]);
  });

  it('não tem permissão de DELETE nem de TRUNCATE em nenhuma tabela', async () => {
    for (const table of await publicTables()) {
      const { rows } = await ownerPool.query(
        `SELECT has_table_privilege('farmaerp_app', $1::oid, 'DELETE') AS can_delete,
                has_table_privilege('farmaerp_app', $1::oid, 'TRUNCATE') AS can_truncate`,
        [table.oid],
      );
      expect(rows[0], table.relname).toEqual({ can_delete: false, can_truncate: false });
    }
  });

  it('não acessa a tabela de controle das migrations', async () => {
    const { rows } = await ownerPool.query(
      `SELECT has_schema_privilege('farmaerp_app', 'db_migrations', 'USAGE') AS allowed`,
    );
    expect(rows[0].allowed).toBe(false);
  });

  it('toda view pública usa security_invoker', async () => {
    const { rows } = await ownerPool.query(`
      SELECT c.relname, c.reloptions
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE n.nspname = 'public' AND c.relkind = 'v'`);
    expect(rows.map((view) => view.relname)).toEqual(
      expect.arrayContaining(EXPECTED_TABLES.map((table) => `v_${table}`)),
    );
    for (const view of rows) {
      expect(view.reloptions, view.relname).toContain('security_invoker=true');
    }
  });
});
