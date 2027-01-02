import { MiddlewareConsumer, Module, NestModule, RequestMethod } from '@nestjs/common';
import express from 'express';
import { APP_FILTER, APP_GUARD } from '@nestjs/core';
import { ThrottlerGuard, ThrottlerModule } from '@nestjs/throttler';
import { AuthController } from './auth/auth.controller.js';
import { PlatformAccessController, PlatformAccessLogController, PlatformController } from './auth/platform.controller.js';
import { LoginImageController } from './auth/login-image.controller.js';
import { LabelsController } from './labels/labels.controller.js';
import { SignupController } from './auth/signup.controller.js';
import { TechnicalResponsibleController } from './fiscal/technical-responsible.controller.js';
import { RolesController } from './auth/roles.controller.js';
import { SessionGuard } from './auth/session.guard.js';
import { UsersController } from './auth/users.controller.js';
import { AgreementInvoicesController, AgreementsController } from './customers/agreements.controller.js';
import { CashbackController } from './customers/cashback.controller.js';
import { CreditController } from './customers/credit.controller.js';
import { CustomersController } from './customers/customers.controller.js';
import { DatabaseService } from './database.service.js';
import { FiscalController } from './fiscal/fiscal.controller.js';
import { HealthController } from './health.controller.js';
import { PurchaseContentService } from './purchases/purchase-content.service.js';
import { PurchaseInvoicesController } from './purchases/purchase-invoices.controller.js';
import { ExpenseScheduleService } from './finance/expense-schedule.service.js';
import { PriceScheduleService } from './purchases/price-schedule.service.js';
import { BranchOnboardingController } from './finance/branch-onboarding.controller.js';
import { ExpenseSchedulesController, ExpensesController, ExpenseTypesController } from './finance/expenses.controller.js';
import { PayablesController } from './purchases/payables.controller.js';
import { ServiceInvoicesController } from './purchases/service-invoices.controller.js';
import { DfeController } from './sefaz/dfe.controller.js';
import { DfeService } from './sefaz/dfe.service.js';
import { SngpcService } from './sngpc/sngpc.service.js';
import { AbcController } from './customers/abc.controller.js';
import { AbcService } from './customers/abc.service.js';
import { RoutineLog } from './routines/routine-log.js';
import { RoutinesController } from './routines/routines.controller.js';
import { WhatsappController, WhatsappWebhookController } from './whatsapp/whatsapp.controller.js';
import { WhatsappService } from './whatsapp/whatsapp.service.js';
import { ProductAbcController } from './catalog/product-abc.controller.js';
import { PurchaseOrdersController } from './purchases/purchase-orders.controller.js';
import { PurchaseRequestsController } from './purchases/purchase-requests.controller.js';
import { PURCHASE_SUGGESTION_CONTENT_TYPE, PurchaseSuggestionController } from './purchases/purchase-suggestion.controller.js';
import { SuppliersController } from './purchases/suppliers.controller.js';
import { AllExceptionsFilter } from './observability/all-exceptions.filter.js';
import { AppLogger, createPinoLogger } from './observability/app-logger.js';
import { CatalogImagesController } from './products/catalog-images.js';
import { ProductImportController } from './products/product-import.controller.js';
import { CREDIT_IMPORT_CONTENT_TYPE, CreditImportController } from './customers/credit-import.controller.js';
import { PAYABLE_IMPORT_CONTENT_TYPE, PayableImportController } from './purchases/payable-import.controller.js';
import { PromotionImportController } from './products/promotion-import.controller.js';
import { PRODUCT_SHEET_CONTENT_TYPE, ProductSheetController } from './products/product-sheet.controller.js';
import { ProductsController } from './products/products.controller.js';
import { RulesController } from './products/rules.controller.js';
import { DiscountsController } from './products/discounts.controller.js';
import { StockController } from './products/stock.controller.js';
import { TraceMiddleware } from './observability/trace.middleware.js';
import { StructureController } from './structure/structure.controller.js';
import { TerminalAdminController } from './terminals/terminal-admin.controller.js';
import { TerminalDeviceController } from './terminals/terminal-device.controller.js';
import { CounterAdminController, CounterSignalController } from './terminals/counter.controller.js';
import { PrintServerAdminController, PrintServerIntroductionController, PrintServerSignalController } from './terminals/print-server.controller.js';
import { SyncConflictsController } from './terminals/sync-conflicts.controller.js';
import { ControlledController } from './sales/controlled.controller.js';
import { SngpcController } from './sales/sngpc.controller.js';
import { CustomerDisplayDownloadController, DoorCounterDownloadController, PdvAndroidDownloadController, PdvInstallerController, PlatformReleasesController, PrintServerDownloadController, ReleasesController, StaffAppDownloadController, TerminalUpdatesController } from './releases/releases.controller.js';
import { CashSessionsController } from './sales/cash-sessions.controller.js';
import { QuotesController } from './sales/quotes.controller.js';
import { TerminalWebAccessController, TerminalWebUrlController, WebAccessController } from './auth/web-access.controller.js';
import { TerminalQuotesController } from './terminals/terminal-quotes.controller.js';
import { TerminalReturnsController } from './terminals/terminal-returns.controller.js';
import { TerminalProductSalesController } from './terminals/terminal-product-sales.controller.js';
import { TerminalPurchaseRequestsController } from './terminals/terminal-purchase-requests.controller.js';
import { TerminalSaleSearchController } from './terminals/terminal-sale-search.controller.js';
import { TerminalSeparationController } from './terminals/terminal-separation.controller.js';
import { ReturnsController } from './sales/returns.controller.js';
import { PdvAuthEventsController } from './auth/pdv-auth-events.controller.js';
import { SalesController } from './sales/sales.controller.js';
import { ImportedSalesController } from './sales/imported-sales.controller.js';
import { ImportedNotesController } from './purchases/imported-notes.controller.js';
import { StockCountsController } from './stock/stock-counts.controller.js';
import { CatalogKeysController, CatalogSyncController } from './catalog/catalog-sync.controller.js';
import { SecurityStatusController } from './config/security-status.controller.js';
import { CatalogSyncService } from './catalog/catalog-sync.service.js';
import { CompetitorPricesController, PriceAnalysisController, TerminalCompetitorPricesController } from './catalog/competitor-prices.controller.js';
import { DeliverySettingsController, FlowKeysController, FlowWebhookController, TerminalFlowController } from './flow/flow.controller.js';
import { FlowDeliveryService } from './flow/flow-delivery.service.js';
import { FlowOrderService } from './flow/flow-order.service.js';
import { CentralNfeController } from './fiscal/central-nfe.controller.js';
import { CentralNfeService } from './fiscal/central-nfe.service.js';
import { FiscalDocumentsController } from './fiscal/fiscal-documents.controller.js';
import { TerminalFiscalController } from './terminals/terminal-fiscal.controller.js';
import { NfceActionsService } from './fiscal/nfce-actions.service.js';
import { NfeCorrectionController } from './fiscal/nfe-correction.controller.js';
import { NfeCorrectionService } from './fiscal/nfe-correction.service.js';
import { PbmAdminController, TerminalPbmController } from './pbm/pbm.controller.js';
import { TerminalPinController } from './terminals/terminal-pin.controller.js';
import { PbmService } from './pbm/pbm.service.js';
import { PurchaseCorrectionController } from './purchases/purchase-correction.controller.js';
import { CorrectionMailService } from './mail/correction-mail.service.js';
import { MailInboxService } from './mail/mail-inbox.service.js';
import { SaleMailService } from './mail/sale-mail.service.js';
import { SignupMailService } from './mail/signup-mail.service.js';
import { MailAccountController } from './mail/mail-account.js';
import { CommissionsController } from './commissions/commissions.controller.js';
import { DashboardController, DashboardRefreshService, SalesAlertsController } from './dashboard/dashboard.js';
import { PdvHabitsRefreshService } from './terminals/pdv-habits.js';
import { GoalGrowthController } from './goals/goal-growth.controller.js';
import { GoalGrowthService } from './goals/goal-growth.service.js';
import { WeatherService } from './weather/weather.service.js';
import { AccountantController } from './accountant/accountant.controller.js';
import { AccountantService } from './accountant/accountant.service.js';
import { XmlExportController } from './xml-export/xml-export.controller.js';
import { XmlExportService } from './xml-export/xml-export.service.js';
import { SalesTargetsController } from './goals/sales-targets.controller.js';
import { AttendanceController, StaffAttendanceController } from './staff/attendance.controller.js';
import { GoodsReceiptController, StaffGoodsReceiptController } from './staff/goods-receipt.controller.js';
import { PushSender, PushService, StaffPushController } from './push/push.controller.js';
import { PlatformSupportCallsController, StaffSupportCallsController } from './support/calls.controller.js';
import { PlatformSupportController, StaffSupportController, SupportFilesService, SupportService } from './support/support.controller.js';
import { MyScheduleController, ScheduleController } from './schedule/schedule.controller.js';
import { TaskBoardController, TaskRoutinesController, TasksController, TasksService } from './tasks/tasks.controller.js';
import { SampleCountController, StaffSampleCountController } from './staff/sample-count.controller.js';
import { StaffAppController, StaffDevicesController, StaffLinkController } from './staff/staff-app.controller.js';
import { ReleaseRequestsController, TerminalReleaseRequestsController } from './releases/release-requests.controller.js';
import { OfflineRulesController, TerminalStockController } from './terminals/offline-rules.controller.js';
import { TerminalProductImageController } from './terminals/product-image.controller.js';
import { TerminalNfceController } from './terminals/terminal-nfce.controller.js';
import { HealthProfessionalsController } from './sales/health-professionals.controller.js';
import { FavoriteScreensController } from './auth/favorite-screens.controller.js';
import { PlatformSlowRequestsController, PlatformUsageController, ScreenUsageController } from './auth/screen-usage.controller.js';
import { PaymentFormsController } from './sales/payment-forms.controller.js';
import { PlatformStandardReasonsController, StandardReasonsController } from './structure/standard-reasons.controller.js';
import { QuoteCardsController } from './sales/quote-cards.controller.js';
import { RegistryMergeController } from './products/registry-merge.controller.js';
import { ImportIssuersController } from './imports/import-issuers.controller.js';
import { ImportsController, PlatformImportsController } from './imports/imports.controller.js';
import { ImportsService } from './imports/imports.service.js';
import { TerminalCashbackController } from './terminals/terminal-cashback.controller.js';
import { TerminalCouponController } from './terminals/terminal-coupon.controller.js';
import { CouponsController } from './products/coupons.controller.js';
import { DvaController } from './products/dva.controller.js';
import { TerminalDvaController } from './terminals/terminal-dva.controller.js';
import { TerminalCustomerPinController } from './terminals/terminal-customer-pin.controller.js';
import { TerminalCustomersController } from './terminals/terminal-customers.controller.js';
import { TerminalDeliveriesController } from './terminals/terminal-deliveries.controller.js';
import { PostalCodesController, TerminalPostalCodesController } from './postal/postal-code.controller.js';
import { PostalCodeService } from './postal/postal-code.service.js';
import { TerminalSyncController } from './terminals/terminal-sync.controller.js';
import { TerminalGuard } from './terminals/terminal.guard.js';

@Module({
  imports: [
    // Limite padrão por IP; as rotas sensíveis definem limites menores.
    ThrottlerModule.forRoot([{ name: 'default', ttl: 60_000, limit: 600 }]),
  ],
  controllers: [
    AbcController,
    ProductAbcController,
    HealthController,
    AuthController,
    UsersController,
    RolesController,
    ProductImportController,
    CreditImportController,
    PayableImportController,
    PromotionImportController,
    ProductsController,
    ProductSheetController,
    CatalogImagesController,
    RulesController,
    DiscountsController,
    StockController,
    CustomersController,
    CreditController,
    CashbackController,
    PlatformController,
    PlatformAccessController,
    PlatformAccessLogController,
    LoginImageController,
    SignupController,
    TechnicalResponsibleController,
    AgreementsController,
    AgreementInvoicesController,
    PurchaseOrdersController,
    PurchaseRequestsController,
    PurchaseSuggestionController,
    SuppliersController,
    PurchaseInvoicesController,
    PayablesController,
    ExpensesController,
    ExpenseTypesController,
    ExpenseSchedulesController,
    BranchOnboardingController,
    ServiceInvoicesController,
    DfeController,
    FiscalController,
    LabelsController,
    StructureController,
    TerminalDeviceController,
    PrintServerIntroductionController,
    PrintServerSignalController,
    PrintServerAdminController,
    CounterSignalController,
    CounterAdminController,
    TerminalSyncController,
    TerminalCustomerPinController,
    TerminalCustomersController,
    TerminalDeliveriesController,
    TerminalCashbackController,
    TerminalCouponController,
    CouponsController,
    DvaController,
    TerminalDvaController,
    SalesController,
    ImportedSalesController,
    ImportedNotesController,
    StockCountsController,
    FiscalDocumentsController,
    CentralNfeController,
    NfeCorrectionController,
    PbmAdminController,
    TerminalPbmController,
    TerminalPinController,
    MailAccountController,
    PurchaseCorrectionController,
    CommissionsController,
    DashboardController,
    SalesAlertsController,
    SalesTargetsController,
    GoalGrowthController,
    AttendanceController,
    StaffAttendanceController,
    StaffGoodsReceiptController,
    GoodsReceiptController,
    StaffSupportController,
    PlatformSupportController,
    StaffSupportCallsController,
    PlatformSupportCallsController,
    TasksController,
    TaskBoardController,
    ScheduleController,
    MyScheduleController,
    TaskRoutinesController,
    StaffPushController,
    StaffSampleCountController,
    SampleCountController,
    StaffAppController,
    StaffDevicesController,
    StaffLinkController,
    ReleaseRequestsController,
    TerminalReleaseRequestsController,
    CatalogSyncController,
    RoutinesController,
    ScreenUsageController,
    PlatformSlowRequestsController,
    PlatformUsageController,
    WhatsappController,
    WhatsappWebhookController,
    SecurityStatusController,
    CatalogKeysController,
    CompetitorPricesController,
    PriceAnalysisController,
    TerminalCompetitorPricesController,
    FlowKeysController,
    FlowWebhookController,
    DeliverySettingsController,
    TerminalFlowController,
    PostalCodesController,
    TerminalPostalCodesController,
    TerminalFiscalController,
    ControlledController,
    SngpcController,
    ReleasesController,
    CustomerDisplayDownloadController,
    StaffAppDownloadController,
    PdvAndroidDownloadController,
    DoorCounterDownloadController,
    PrintServerDownloadController,
    PdvInstallerController,
    PlatformReleasesController,
    TerminalUpdatesController,
    CashSessionsController,
    QuotesController,
    TerminalQuotesController,
    TerminalWebAccessController,
    TerminalWebUrlController,
    WebAccessController,
    TerminalReturnsController,
    TerminalPurchaseRequestsController,
    TerminalSaleSearchController,
    TerminalProductSalesController,
    TerminalSeparationController,
    PdvAuthEventsController,
    ReturnsController,
    OfflineRulesController,
    TerminalStockController,
    TerminalProductImageController,
    TerminalNfceController,
    HealthProfessionalsController,
    FavoriteScreensController,
    PaymentFormsController,
    StandardReasonsController,
    PlatformStandardReasonsController,
    QuoteCardsController,
    RegistryMergeController,
    ImportsController,
    XmlExportController,
    AccountantController,
    PlatformImportsController,
    ImportIssuersController,
    SyncConflictsController,
    TerminalAdminController,
  ],
  providers: [
    DatabaseService,
    DfeService,
    SngpcService,
    RoutineLog,
    WhatsappService,
    AbcService,
    GoalGrowthService,
    WeatherService,
    XmlExportService,
    AccountantService,
    ExpenseScheduleService,
    PriceScheduleService,
    PurchaseContentService,
    ImportsService,
    NfceActionsService,
    CatalogSyncService,
    FlowDeliveryService,
    FlowOrderService,
    PostalCodeService,
    CentralNfeService,
    NfeCorrectionService,
    PbmService,
    CorrectionMailService,
    MailInboxService,
    SaleMailService,
    SignupMailService,
    DashboardRefreshService,
    SupportService,
    SupportFilesService,
    TasksService,
    PushSender,
    PushService,
    PdvHabitsRefreshService,
    SessionGuard,
    TerminalGuard,
    { provide: APP_GUARD, useClass: ThrottlerGuard },
    {
      provide: AppLogger,
      useFactory: () => new AppLogger(createPinoLogger()),
    },
    { provide: APP_FILTER, useClass: AllExceptionsFilter },
  ],
  exports: [DatabaseService, AppLogger],
})
export class AppModule implements NestModule {
  configure(consumer: MiddlewareConsumer): void {
    consumer.apply(TraceMiddleware).forRoutes('{*splat}');
    // O XML da nota chega como texto, só nesta rota e com limite próprio; o resto segue no limite padrão.
    consumer
      .apply(express.text({ type: ['application/xml', 'text/xml'], limit: '5mb' }))
      .forRoutes({ path: 'admin/purchase-invoices', method: RequestMethod.POST });
    // A planilha do inventário chega como texto (CSV), com limite próprio.
    consumer
      .apply(express.text({ type: ['text/csv', 'text/plain'], limit: '5mb' }))
      .forRoutes({ path: 'admin/stock-counts/:id/file', method: RequestMethod.POST });
    // A planilha do cadastro de produtos também.
    consumer
      .apply(express.text({ type: ['text/csv', 'text/plain'], limit: '5mb' }))
      .forRoutes(
        { path: 'admin/products/import', method: RequestMethod.POST },
        { path: 'admin/products/import/preview', method: RequestMethod.POST },
        // A planilha de promoções.
        { path: 'admin/discount-rules/import', method: RequestMethod.POST },
        { path: 'admin/discount-rules/import/preview', method: RequestMethod.POST },
      );
    // O arquivo do crediário segue em JSON junto com as escolhas da prévia: tipo próprio, limite maior.
    consumer
      .apply(express.json({ type: CREDIT_IMPORT_CONTENT_TYPE, limit: '5mb' }))
      .forRoutes(
        { path: 'admin/credit-import', method: RequestMethod.POST },
        { path: 'admin/credit-import/preview', method: RequestMethod.POST },
      );
    // O arquivo de contas a pagar, do mesmo jeito.
    consumer
      .apply(express.json({ type: PAYABLE_IMPORT_CONTENT_TYPE, limit: '2mb' }))
      .forRoutes(
        { path: 'admin/payable-import', method: RequestMethod.POST },
        { path: 'admin/payable-import/preview', method: RequestMethod.POST },
      );
    // Os filtros da sugestão de compra e os pedidos gravados a partir dela.
    consumer
      .apply(express.json({ type: PURCHASE_SUGGESTION_CONTENT_TYPE, limit: '2mb' }))
      .forRoutes(
        { path: 'admin/purchase-suggestion/list', method: RequestMethod.POST },
        { path: 'admin/purchase-orders/batch', method: RequestMethod.POST },
      );
    // As mudanças da planilha de produtos (até 500 de uma vez).
    consumer
      .apply(express.json({ type: PRODUCT_SHEET_CONTENT_TYPE, limit: '2mb' }))
      .forRoutes({ path: 'admin/product-sheet', method: RequestMethod.POST });
  }
}
