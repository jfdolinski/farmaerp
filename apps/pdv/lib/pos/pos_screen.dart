import 'dart:async';

import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../local/local_database.dart' show LocalPaymentForm, LocalUser;
import '../face/face_service.dart';
import '../face/face_widgets.dart';
import '../ui/caps.dart';
import '../ui/cart_watermark.dart';
import '../ui/glow_border.dart';
import '../ui/line_detail.dart';
import '../ui/login_backdrop.dart';
import '../ui/login_image.dart';
import '../ui/pdv_motion.dart';
import '../ui/pdv_theme.dart';
import '../ui/pdv_window.dart';
import '../scan/scan_dialog.dart';
import '../ui/qr_code.dart';
import '../ui/window_chrome.dart';
import '../customers/contacts_dialog.dart';
import '../customers/edit_dialog.dart';
import 'cart.dart';
import 'cart_savings.dart';
import 'checkout_dialogs.dart';
import 'separation_dialog.dart';
import 'cash_dialogs.dart';
import 'deliveries_dialog.dart';
import 'delivery_dialog.dart';
import 'credit.dart';
import 'credit_dialogs.dart';
import 'focus_kit.dart';
import 'invoice_document_dialog.dart';
import 'money.dart';
import 'pbm_dialog.dart';
import 'pix.dart';
import 'pos_controller.dart';
import 'update_dialog.dart';
import 'controlled_dialog.dart';
import 'controlled_mark.dart';
import 'display_settings.dart';
import 'pos_dialogs.dart';
import 'product_info.dart';
import 'product_results.dart';
import 'purchase_request_dialog.dart';
import 'profit_dot.dart';
import 'quote_panels.dart';
import 'receipt.dart';
import 'seller_lock.dart';
import 'return_dialog.dart';
import 'sale_search_dialog.dart';
import 'scan_code.dart';
import 'split_bill.dart';
import 'split_bill_dialog.dart';
import 'status_bar.dart';

/// Caixa: entrada, abertura do turno e venda. Tudo funciona sem internet.
class PosScreen extends StatelessWidget {
  const PosScreen({
    super.key,
    required this.controller,
    this.onPrinterSettings,
    this.onDisplaySettings,
    this.onCustomerDisplay,
    this.online = true,
    this.appVersion,
    this.face,
    this.loginImage,
  });

  final PosController controller;
  final VoidCallback? onPrinterSettings;
  final VoidCallback? onDisplaySettings;

  /// Tela do cliente (tablet): ligar, parear e desligar.
  final VoidCallback? onCustomerDisplay;
  final bool online;
  final String? appVersion;

  /// Rosto: câmera na entrada e cadastro do rosto. Sem ele (outro sistema ou sem modelos), só PIN.
  final FaceService? face;

  /// Imagem da tela de entrada guardada no caixa. Sem ela, fica a cor do terminal.
  final LoginImageStore? loginImage;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        // Caixa que não aceita a facial: nada de câmera na tela, e ela desliga se estava ligada.
        final face = controller.auth.acceptsFace ? this.face : null;
        final idle = this.face;
        if (face == null && idle?.camera != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) => idle!.stop());
        }
        final operator = controller.operator;
        final kind = TerminalKind.of(controller.database.terminalProfile);
        final number = controller.terminalNumber();
        final name = '${kind.label}${number == null ? '' : ' $number'}';
        final tinted = DisplaySettings.tinted(Theme.of(context), DisplaySettings.colorOf(controller.database), kind);
        final tone = tinted.appBarTheme.backgroundColor!;
        final onTone = tinted.appBarTheme.foregroundColor!;
        // A barra de título do Windows acompanha a cor do terminal.
        WindowChrome.paint(tone, onTone);
        // Tela de entrada: só a imagem e o cartão de login. A barra de cima (com aparência, impressora e
        // cadastro de rosto), a faixa e a barra de status aparecem depois que alguém entra.
        final login = !controller.quoteMode && operator == null;
        return Theme(
          data: tinted,
          child: Scaffold(
          appBar: login ? null : AppBar(
            title: Row(
              key: const Key('terminal-kind'),
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(kind.icon),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    controller.quoteMode || operator == null ? name : '$name · ${operator.name}',
                    key: const Key('terminal-title'),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            // Barra de cima em menus (Atendimento, Caixa, Vendas, Sistema), e a Retaguarda e o Sair soltos. Toda tela
            // que abre por tecla também está num menu, com a tecla ao lado; os atalhos continuam
            // valendo sem abrir o menu.
            actions: [
              _BarMenu(
                key: const Key('menu-service'),
                icon: Icons.support_agent,
                label: 'Atendimento',
                items: [
                  if (controller.quoteMode || (operator != null && controller.session != null)) ...[
                    if (controller.customers != null)
                      _MenuEntry(
                        key: const Key('menu-customer'),
                        icon: Icons.person_search,
                        label: 'Identificar cliente',
                        shortcut: 'F4',
                        onPressed: controller.cart.locked ? null : () => showCustomerDialog(context, controller),
                      ),
                    if (!controller.quoteMode && controller.findQuote != null)
                      _MenuEntry(
                        key: const Key('menu-quote'),
                        icon: Icons.assignment,
                        label: 'Puxar orçamento',
                        shortcut: 'F3',
                        onPressed: controller.cart.locked ? null : () => showQuoteLookup(context, controller),
                      ),
                    if (!controller.quoteMode)
                      _MenuEntry(
                        key: const Key('menu-invoice-document'),
                        icon: Icons.badge_outlined,
                        label: 'CPF/CNPJ na nota',
                        shortcut: 'F1',
                        onPressed: controller.cart.isEmpty ? null : () => showInvoiceDocumentDialog(context, controller),
                      ),
                    if (controller.canDeliver || controller.cart.orderNote != null)
                      _MenuEntry(
                        key: const Key('menu-delivery'),
                        icon: Icons.delivery_dining,
                        label: 'Entrega',
                        shortcut: 'F5',
                        onPressed: () => showDeliveryDialog(context, controller),
                      ),
                    if (!controller.quoteMode && controller.session != null)
                      _MenuEntry(
                        key: const Key('menu-credit-receipt'),
                        icon: Icons.account_balance_wallet,
                        label: 'Receber crediário',
                        shortcut: 'F11',
                        onPressed: () => showCreditReceiptDialog(context, controller),
                      ),
                    if (!controller.quoteMode && controller.pbmAuthorize != null)
                      _MenuEntry(
                        key: const Key('menu-pbm'),
                        icon: Icons.health_and_safety_outlined,
                        label: 'PBM',
                        shortcut: 'F12',
                        onPressed: controller.paying || controller.cart.isEmpty || controller.cart.locked
                            ? null
                            : () => showPbmDialog(context, controller),
                      ),
                    if (controller.cart.checkout)
                      _MenuEntry(
                        key: const Key('menu-checkout-quantity'),
                        icon: Icons.pin_outlined,
                        label: 'Quantidade da conferência',
                        shortcut: 'Ctrl+Q',
                        onPressed: controller.paying ? null : () => showCheckoutQuantityDialog(context, controller),
                      ),
                  ],
                ],
              ),
              _BarMenu(
                key: const Key('menu-cash'),
                icon: Icons.point_of_sale_outlined,
                label: 'Caixa',
                items: [
                  if (operator != null && controller.session != null) ...[
                    _MenuEntry(
                      key: const Key('cash-withdrawal'),
                      icon: Icons.outbox_outlined,
                      label: 'Sangria',
                      shortcut: 'F6',
                      onPressed: () => showCashMovementDialog(context, controller, withdrawal: true),
                    ),
                    _MenuEntry(
                      key: const Key('cash-supply'),
                      icon: Icons.move_to_inbox_outlined,
                      label: 'Suprimento',
                      shortcut: 'F7',
                      onPressed: () => showCashMovementDialog(context, controller, withdrawal: false),
                    ),
                    _MenuEntry(
                      key: const Key('close-shift'),
                      icon: Icons.point_of_sale_outlined,
                      label: 'Fechar caixa',
                      shortcut: 'F8',
                      onPressed: () => showCloseShiftDialog(context, controller),
                    ),
                  ],
                ],
              ),
              _BarMenu(
                key: const Key('menu-sales'),
                icon: Icons.receipt_long_outlined,
                label: 'Vendas',
                // Pedidos esperando separação: o selo fica no menu.
                count: controller.canSeparate ? controller.separationPending : null,
                items: [
                  // Consulta de vendas: só com a permissão; sem internet fica apagada.
                  if (controller.canSearchSales)
                    _MenuEntry(
                      key: const Key('sales-open'),
                      icon: Icons.manage_search,
                      label: 'Consulta de vendas',
                      shortcut: 'Ctrl+H',
                      onPressed: online ? () => showSaleSearchDialog(context, controller) : null,
                    ),
                  if (operator != null && controller.session != null) ...[
                    _MenuEntry(
                      key: const Key('return-open'),
                      icon: Icons.assignment_return_outlined,
                      label: 'Devolução',
                      shortcut: 'F9',
                      onPressed: () => showReturnDialog(context, controller),
                    ),
                    if (controller.fetchDeliveries != null)
                      _MenuEntry(
                        key: const Key('deliveries-open'),
                        icon: Icons.local_shipping_outlined,
                        label: 'Entregas',
                        shortcut: 'Ctrl+E',
                        onPressed: () => showDeliveriesDialog(context, controller),
                      ),
                  ],
                  // Separação dos pedidos dos aplicativos: só com a permissão; sem internet fica apagada.
                  if (controller.canSeparate)
                    _MenuEntry(
                      key: const Key('separation-open'),
                      icon: Icons.inventory_2_outlined,
                      label: 'Separação',
                      count: controller.separationPending,
                      shortcut: 'Ctrl+S',
                      onPressed: online ? () => showSeparationDialog(context, controller) : null,
                    ),
                  // Anotação de compra e encomenda de cliente: só com a permissão; funciona sem internet.
                  if (controller.canRequestPurchase)
                    _MenuEntry(
                      key: const Key('purchase-request-open'),
                      icon: Icons.sticky_note_2_outlined,
                      label: 'Anotar',
                      shortcut: 'Ctrl+N',
                      onPressed: () => showPurchaseRequestDialog(context, controller),
                    ),
                ],
              ),
              _BarMenu(
                key: const Key('menu-system'),
                icon: Icons.settings_outlined,
                label: 'Sistema',
                items: [
                  // Atualizar o PDV na hora: só com a permissão; com venda em andamento a janela explica.
                  if (controller.canUpdatePdv)
                    _MenuEntry(
                      key: const Key('update-open'),
                      icon: Icons.system_update_alt,
                      label: 'Atualizar o PDV',
                      onPressed: () => showUpdateDialog(context, controller),
                    ),
                  // A versão instalada, à vista no menu; com a permissão, abre a atualização.
                  if (appVersion != null)
                    _MenuEntry(
                      key: const Key('version-info'),
                      icon: Icons.info_outline,
                      label: 'Versão do PDV v$appVersion',
                      onPressed: controller.canUpdatePdv ? () => showUpdateDialog(context, controller) : null,
                    ),
                  if (onDisplaySettings != null)
                    _MenuEntry(
                      key: const Key('display-settings-open'),
                      icon: Icons.palette_outlined,
                      label: 'Aparência do PDV',
                      onPressed: onDisplaySettings,
                    ),
                  if (onCustomerDisplay != null)
                    _MenuEntry(
                      key: const Key('customer-display-open'),
                      icon: Icons.tablet_android,
                      label: 'Tela do cliente',
                      onPressed: onCustomerDisplay,
                    ),
                  if (onPrinterSettings != null)
                    _MenuEntry(
                      key: const Key('printer-settings'),
                      icon: Icons.print,
                      label: 'Impressora',
                      onPressed: onPrinterSettings,
                    ),
                  if (face != null)
                    _MenuEntry(
                      key: const Key('face-enroll-open'),
                      icon: Icons.face_retouching_natural,
                      label: 'Cadastrar rosto',
                      onPressed: () => showFaceEnrollment(context, controller, face),
                    ),
                ],
              ),
              // Retaguarda fora dos menus: só abre o endereço da web no navegador (Ctrl+W); sem
              // internet fica apagada.
              if (controller.canOpenWeb)
                _BarButton(
                  key: const Key('web-open'),
                  icon: Icons.open_in_browser,
                  label: 'Retaguarda',
                  hint: 'Abrir a retaguarda no navegador (Ctrl+W)',
                  onPressed: online ? controller.openWeb : null,
                ),
              if (operator != null)
                _BarButton(
                  key: const Key('logout'),
                  icon: Icons.logout,
                  label: 'Sair',
                  onPressed: controller.logout,
                ),
              const SizedBox(width: 8),
            ],
          ),
          body: Column(
            children: [
              // Comprovante parado na impressora: em todas as telas do caixa, até na de entrada.
              if (controller.printAlert case final alert?) _PrintAlert(controller: controller, alert: alert),
              Expanded(
                key: const Key('pos-body'),
                child: controller.quoteMode
                    ? _SaleView(controller: controller, online: online)
                    : switch ((operator, controller.session)) {
                        (null, _) => _LoginView(controller: controller, face: face, image: loginImage),
                        (_, null) => _OpenShiftView(controller: controller),
                        _ => _SaleView(controller: controller, online: online),
                      },
              ),
            ],
          ),
          bottomNavigationBar: login ? null : PosStatusBar(controller: controller, online: online, appVersion: appVersion),
          ),
        );
      },
    );
  }
}

/// Opção de um menu da barra de cima. onPressed nulo: aparece apagada (ex.: sem internet).
class _MenuEntry {
  const _MenuEntry({required this.key, required this.icon, required this.label, required this.onPressed, this.shortcut, this.count});

  final Key key;
  final IconData icon;
  final String label;
  final String? shortcut;
  final VoidCallback? onPressed;
  final int? count;
}

/// Menu da barra de cima: o botão no tom do terminal abre a lista das opções. Sem opções, some.
class _BarMenu extends StatelessWidget {
  const _BarMenu({super.key, required this.icon, required this.label, required this.items, this.count});

  final IconData icon;
  final String label;
  final List<_MenuEntry> items;

  /// Quantidade pendente em alguma opção (ex.: pedidos esperando separação), no selo do botão.
  final int? count;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    return MenuAnchor(
      alignmentOffset: const Offset(0, 4),
      menuChildren: [
        for (final item in items)
          MenuItemButton(
            key: item.key,
            leadingIcon: (item.count ?? 0) > 0
                ? Badge(
                    label: Text('${item.count}'),
                    backgroundColor: Colors.red.shade700,
                    textColor: Colors.white,
                    child: Icon(item.icon, size: 20),
                  )
                : Icon(item.icon, size: 20),
            trailingIcon: item.shortcut == null
                ? null
                : Text(item.shortcut!, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: PdvColors.inkSoft)),
            onPressed: item.onPressed,
            child: Padding(
              padding: const EdgeInsets.only(right: 24),
              child: Text(item.label, style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
          ),
      ],
      builder: (context, menu, _) => _BarButton(
        icon: icon,
        label: label,
        count: count,
        trailing: Icons.arrow_drop_down,
        onPressed: () => menu.isOpen ? menu.close() : menu.open(),
      ),
    );
  }
}

/// Botão da barra de cima: ícone, nome e a tecla de atalho, no tom do terminal.
class _BarButton extends StatelessWidget {
  const _BarButton({super.key, required this.icon, required this.label, required this.onPressed, this.count, this.trailing, this.hint});

  // onPressed nulo: o botão aparece apagado (ex.: consulta de vendas sem internet).

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  /// Dica ao parar o mouse (ex.: a tecla de atalho); sem ela, o nome.
  final String? hint;

  /// Quantidade pendente (ex.: pedidos esperando separação): aparece num selo sobre o ícone.
  final int? count;

  /// Ícone depois do nome (a seta do menu).
  final IconData? trailing;

  @override
  Widget build(BuildContext context) {
    final onTone = Theme.of(context).appBarTheme.foregroundColor ?? Colors.white;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Tooltip(
        message: hint ?? label,
        child: TextButton.icon(
          style: TextButton.styleFrom(
            foregroundColor: onTone,
            backgroundColor: onTone.withValues(alpha: 0.12),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(PdvShape.button)),
          ),
          onPressed: onPressed,
          icon: (count ?? 0) > 0
              ? Badge(
                  key: const Key('bar-count'),
                  label: Text('$count'),
                  backgroundColor: Colors.red.shade700,
                  textColor: Colors.white,
                  child: Icon(icon, size: 20),
                )
              : Icon(icon, size: 20),
          label: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
              if (trailing != null) Icon(trailing, size: 20),
            ],
          ),
        ),
      ),
    );
  }
}

/// Regra do PIN em palavras, pela complexidade do perfil.
String _pinRuleText(String complexity) => switch (complexity) {
  'simple' => 'De 1 a 6 números.',
  'strong' => '6 números, sem repetir número, sem sequência e diferente dos 3 últimos.',
  _ => 'De 4 a 6 números, sem repetir o mesmo número e sem sequência.',
};

/// O PIN venceu pelo prazo do perfil: a pessoa digita o novo duas vezes. Sem internet, dentro do dia
/// de tolerância, o caixa abre assim mesmo e avisa.
class _ExpiredPinForm extends StatefulWidget {
  const _ExpiredPinForm({required this.controller, required this.change});

  final PosController controller;
  final ({LocalUser user, String currentPin, bool grace}) change;

  @override
  State<_ExpiredPinForm> createState() => _ExpiredPinFormState();
}

class _ExpiredPinFormState extends State<_ExpiredPinForm> {
  final _newPin = TextEditingController();
  final _confirmation = TextEditingController();
  final _confirmationFocus = FocusNode();

  @override
  void dispose() {
    _newPin.dispose();
    _confirmation.dispose();
    _confirmationFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    await widget.controller.changeExpiredPin(_newPin.text, _confirmation.text);
    if (mounted && widget.controller.pinChange != null) {
      _newPin.clear();
      _confirmation.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final user = widget.change.user;
    final digits = [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Seu PIN venceu', style: Theme.of(context).textTheme.headlineSmall, textAlign: TextAlign.center),
        const SizedBox(height: 8),
        Text(
          '${user.name}, crie um PIN novo para entrar. ${_pinRuleText(user.pinComplexity)}',
          key: const Key('expired-pin-rule'),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 16),
        if (controller.notice != null) _Notice(notice: controller.notice!),
        TextField(
          key: const Key('expired-pin-new'),
          controller: _newPin,
          autofocus: true,
          obscureText: true,
          keyboardType: TextInputType.number,
          inputFormatters: digits,
          decoration: const InputDecoration(labelText: 'PIN novo'),
          onSubmitted: (_) => _confirmationFocus.requestFocus(),
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('expired-pin-confirmation'),
          controller: _confirmation,
          focusNode: _confirmationFocus,
          obscureText: true,
          keyboardType: TextInputType.number,
          inputFormatters: digits,
          decoration: const InputDecoration(labelText: 'Repita o PIN novo'),
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 16),
        FilledButton(
          key: const Key('expired-pin-submit'),
          onPressed: controller.busy ? null : _submit,
          child: Text(controller.busy ? 'Trocando...' : 'Trocar o PIN e entrar'),
        ),
        const SizedBox(height: 8),
        TextButton(onPressed: controller.busy ? null : controller.cancelPinChange, child: const Text('Voltar')),
      ],
    );
  }
}

/// Faixa do comprovante parado na fila. Não pega o foco: o leitor continua no campo do produto.
class _PrintAlert extends StatelessWidget {
  const _PrintAlert({required this.controller, required this.alert});

  final PosController controller;
  final ErrorDisplay alert;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = TextStyle(color: colors.onErrorContainer);
    return TextFieldTapRegion(
      child: ExcludeFocus(
        child: Material(
          key: const Key('print-alert'),
          color: colors.errorContainer,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Icon(Icons.print_disabled_outlined, color: colors.onErrorContainer),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(alert.message, style: text.copyWith(fontWeight: FontWeight.bold)),
                      Text('${alert.action} ${alert.reference}', style: text),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton.icon(
                  key: const Key('print-alert-retry'),
                  onPressed: controller.retryingPrints ? null : controller.retryStuckPrints,
                  icon: const Icon(Icons.print),
                  label: const Text('Reimprimir'),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  key: const Key('print-alert-done'),
                  onPressed: controller.retryingPrints ? null : controller.dismissStuckPrints,
                  child: const Text('Já saiu'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.notice});

  final ErrorDisplay notice;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return PdvAppear(
      key: ValueKey('${notice.reference}|${notice.message}'),
      offset: const Offset(0, -8),
      child: Container(
      key: const Key('pos-notice'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(8),
        boxShadow: PdvShape.shadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            notice.message,
            style: TextStyle(
              color: colors.onErrorContainer,
              fontWeight: FontWeight.bold,
            ),
          ),
          Text(notice.action, style: TextStyle(color: colors.onErrorContainer)),
          Text(notice.reference, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    )
    );
  }
}

class _LoginView extends StatefulWidget {
  const _LoginView({required this.controller, this.face, this.image});

  final PosController controller;
  final FaceService? face;
  final LoginImageStore? image;

  @override
  State<_LoginView> createState() => _LoginViewState();
}

class _LoginViewState extends State<_LoginView> {
  final _code = TextEditingController();
  final _pin = TextEditingController();
  final _managerCode = TextEditingController();
  final _managerPin = TextEditingController();
  final _codeFocus = FocusNode();
  final _pinFocus = FocusNode();
  final _managerCodeFocus = FocusNode();
  final _managerPinFocus = FocusNode();

  /// O código digitado é de quem só entra pela câmera ou pela digital: em vez do PIN, o gerente
  /// libera (câmera com falha, sem cadastro ou no terminal sem câmera).
  bool _release = false;

  /// A pessoa escolheu "Entrar de outra forma" (ou a câmera não está disponível).
  bool _otherWay = false;

  /// Janela do PDV voltando a ficar ativa (abrir o sistema, voltar de outro programa).
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _code.addListener(() {
      final release = widget.controller.loginNeedsRelease(_code.text);
      if (release != _release) setState(() => _release = release);
    });
    _lifecycle = AppLifecycleListener(onResume: _ensureFocus);
    // Ao abrir o sistema o cursor vai para o código, mesmo se a janela ainda não estava ativa.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final state = WidgetsBinding.instance.lifecycleState;
      if (state != null && state != AppLifecycleState.resumed) {
        widget.controller.logger?.info('Tela de entrada aberta com a janela inativa', fields: {'state': state.name});
      }
      _ensureFocus();
    });
  }

  /// Nenhum campo da entrada com o cursor: ele vai para o código (ou para o PIN, se o código já
  /// estiver preenchido). Quem já está digitando num campo não perde o lugar.
  void _ensureFocus() {
    if (!mounted || widget.controller.operator != null) return;
    if (widget.face != null && !_otherWay) return;
    final nodes = [_codeFocus, _pinFocus, _managerCodeFocus, _managerPinFocus];
    if (nodes.any((node) => node.hasFocus)) return;
    final current = FocusManager.instance.primaryFocus;
    // Outra janela do PDV por cima (aviso, liberação): não tira o cursor dela.
    if (current != null && current is! FocusScopeNode && current.context?.findAncestorWidgetOfExactType<_LoginView>() == null) {
      return;
    }
    (_code.text.trim().isEmpty ? _codeFocus : _pinFocus).requestFocus();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _code.dispose();
    _pin.dispose();
    _managerCode.dispose();
    _managerPin.dispose();
    _codeFocus.dispose();
    _pinFocus.dispose();
    _managerCodeFocus.dispose();
    _managerPinFocus.dispose();
    super.dispose();
  }

  Future<void> _submitRelease() async {
    await widget.controller.releaseLogin(_code.text, _managerCode.text, _managerPin.text);
    _managerPin.clear();
    if (mounted && widget.controller.operator == null) {
      (_managerCode.text.trim().isEmpty ? _managerCodeFocus : _managerPinFocus).requestFocus();
    }
  }

  Future<void> _submit() async {
    await widget.controller.login(_code.text, _pin.text);
    _pin.clear();
    // Não entrou: volta para o PIN (ou para o código, se ele estiver vazio).
    if (mounted && widget.controller.operator == null) {
      (_code.text.trim().isEmpty ? _codeFocus : _pinFocus).requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final face = widget.face;
    final useCamera = face != null && !_otherWay;
    // PIN vencido: a pessoa cria o novo antes de abrir o caixa.
    final pinChange = controller.pinChange;
    if (pinChange != null) {
      return LoginBackdrop(image: widget.image, wide: false, child: _ExpiredPinForm(controller: controller, change: pinChange));
    }
    return LoginBackdrop(
      image: widget.image,
      wide: useCamera,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Entrar no caixa',
                style: Theme.of(context).textTheme.headlineSmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              if (controller.notice != null)
                _Notice(notice: controller.notice!),
              if (controller.info != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(controller.info!, key: const Key('login-info'), textAlign: TextAlign.center),
                ),
              if (useCamera)
                FaceLoginPanel(
                  controller: controller,
                  face: face,
                  onOtherWay: () => setState(() => _otherWay = true),
                )
              else ...[
              TextField(
                key: const Key('login-code'),
                controller: _code,
                focusNode: _codeFocus,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Seu código'),
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                onSubmitted: (_) => (_release ? _managerCodeFocus : _pinFocus).requestFocus(),
              ),
              const SizedBox(height: 12),
              if (_release) ...[
                const Text(
                  'Este usuário não entra com PIN neste caixa. Se não der para usar a câmera, o gerente libera '
                  'a entrada com o código e o PIN dele, e fica registrado.',
                  key: Key('login-release-hint'),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('release-manager-code'),
                  controller: _managerCode,
                  focusNode: _managerCodeFocus,
                  decoration: const InputDecoration(labelText: 'Código do gerente'),
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  onSubmitted: (_) => _managerPinFocus.requestFocus(),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('release-manager-pin'),
                  controller: _managerPin,
                  focusNode: _managerPinFocus,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: 'PIN do gerente'),
                  keyboardType: TextInputType.number,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(6),
                  ],
                  onSubmitted: (_) => _submitRelease(),
                ),
                FaceApproveButton(
                  controller: widget.controller,
                  onApproved: (code) {
                    _managerCode.text = code;
                    _managerPin.clear();
                    _submitRelease();
                  },
                ),
                const SizedBox(height: 16),
                FilledButton(
                  key: const Key('release-submit'),
                  onPressed: controller.busy ? null : _submitRelease,
                  child: Text(controller.busy ? 'Conferindo...' : 'Liberar a entrada'),
                ),
              ] else ...[
              TextField(
                key: const Key('login-pin'),
                controller: _pin,
                focusNode: _pinFocus,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'PIN'),
                keyboardType: TextInputType.number,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(6),
                ],
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 16),
              FilledButton(
                key: const Key('login-submit'),
                onPressed: controller.busy ? null : _submit,
                child: Text(controller.busy ? 'Conferindo...' : 'Entrar'),
              ),
              const SizedBox(height: 12),
              const Text(
                'O PIN é definido pelo gerente na retaguarda, em Usuários.',
                textAlign: TextAlign.center,
              ),
              ],
              if (face != null) ...[
                const SizedBox(height: 12),
                TextButton(
                  key: const Key('face-back'),
                  onPressed: () => setState(() => _otherWay = false),
                  child: const Text('Entrar pela câmera'),
                ),
              ],
              ],
            ],
          ),
    );
  }
}

class _OpenShiftView extends StatefulWidget {
  const _OpenShiftView({required this.controller});

  final PosController controller;

  @override
  State<_OpenShiftView> createState() => _OpenShiftViewState();
}

class _OpenShiftViewState extends State<_OpenShiftView> {
  final _amount = TextEditingController(text: '0,00');
  String? _error;

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  void _open() {
    final cents = parseCents(_amount.text);
    if (cents == null) {
      setState(
        () => _error = 'Digite o valor do fundo de troco, por exemplo 150,00.',
      );
      return;
    }
    widget.controller.openShift(cents);
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Abrir o caixa',
                style: Theme.of(context).textTheme.headlineSmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              const Text(
                'Conte o dinheiro da gaveta e informe o fundo de troco.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              NumberField(
                key: const Key('opening-float'),
                controller: _amount,
                autofocus: true,
                decimal: true,
                decoration: InputDecoration(
                  labelText: 'Fundo de troco (R\$)',
                  errorText: _error,
                ),
                onSubmitted: (_) => _open(),
              ),
              const SizedBox(height: 16),
              FilledButton(
                key: const Key('open-shift'),
                onPressed: _open,
                child: const Text('Abrir o caixa'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SaleView extends StatefulWidget {
  const _SaleView({required this.controller, required this.online});

  final bool online;
  final PosController controller;

  @override
  State<_SaleView> createState() => _SaleViewState();
}

class _SaleViewState extends State<_SaleView> {
  final _scan = TextEditingController();
  final _scanFocus = FocusNode();
  final _sellerFocus = FocusNode();
  final _paymentFocus = FocusNode();
  final _zeroStockFocus = FocusNode();
  final _controlledFocus = FocusNode();
  final _shell = FocusNode(skipTraversal: true);
  final _lock = OverlayPortalController();
  Timer? _typing;
  Timer? _separation;
  int _highlight = -1;
  String? _target;

  PosController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    // Tela de venda abrindo: sem vendedor, a tela preta já pede o vendedor (desde o primeiro quadro).
    controller.lockForSellerOnOpen();
    if (controller.sellerLock) _lock.show();
    controller.addListener(_onControllerChange);
    FocusManager.instance.addListener(_onFocusChange);
    _target = _currentTarget();
    _syncLock();
    _focusTarget();
    // Pedidos chegando na separação: confere a cada 30 segundos (só com internet).
    _checkSeparation();
    _separation = Timer.periodic(const Duration(seconds: 30), (_) => _checkSeparation());
  }

  void _checkSeparation() {
    if (widget.online) unawaited(controller.refreshSeparationPending());
  }

  /// Tela preta pedindo o vendedor: aparece e some junto com o estado do controller.
  void _syncLock() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || controller.sellerLock == _lock.isShowing) return;
      controller.sellerLock ? _lock.show() : _lock.hide();
      _focusTarget();
    });
  }

  @override
  void dispose() {
    controller.removeListener(_onControllerChange);
    FocusManager.instance.removeListener(_onFocusChange);
    _typing?.cancel();
    _separation?.cancel();
    for (final node in [_scanFocus, _sellerFocus, _paymentFocus, _zeroStockFocus, _controlledFocus, _shell]) {
      node.dispose();
    }
    _scan.dispose();
    super.dispose();
  }

  /// Campo obrigatório do momento: painel aberto, pagamento, vendedor ou a leitura.
  String _currentTarget() {
    if (controller.paying) return 'payment';
    if (controller.pendingZeroStock != null) return 'zero-stock';
    if (controller.pendingControlled != null) return 'controlled';
    if (controller.seller == null) return 'seller';
    return 'scan';
  }

  FocusNode _nodeFor(String target) => switch (target) {
    'payment' => _paymentFocus,
    'zero-stock' => _zeroStockFocus,
    'controlled' => _controlledFocus,
    'seller' => _sellerFocus,
    _ => _scanFocus,
  };

  /// Põe o cursor no campo da vez (depois do quadro, quando ele já existe na tela).
  void _focusTarget() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;
      final node = _nodeFor(_currentTarget());
      if (node.context != null && node.canRequestFocus) node.requestFocus();
    });
  }

  /// A pergunta "CPF na nota?" está aberta.
  bool _askingDocument = false;

  /// A pergunta "Imprimir o cupom?" está aberta.
  bool _askingReceipt = false;

  void _onControllerChange() {
    if (controller.sellerLock != _lock.isShowing) _syncLock();
    // Indo para o pagamento sem documento na nota: o PDV pergunta uma vez (o tablet também).
    if (controller.asksInvoiceDocument && !_askingDocument) {
      _askingDocument = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !controller.asksInvoiceDocument) {
          _askingDocument = false;
          return;
        }
        _dialog(() => showInvoiceDocumentDialog(context, controller, asking: true).whenComplete(() {
          _askingDocument = false;
          // Fechou sem responder (venda voltou aos itens): não pergunta de novo na mesma ida.
          controller.skipInvoiceDocument();
        }));
      });
    }
    // Forma de pagamento com a impressão "perguntar": a venda já foi concluída, falta a resposta.
    if (controller.asksReceiptPrint && !_askingReceipt) {
      _askingReceipt = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !controller.asksReceiptPrint) {
          _askingReceipt = false;
          return;
        }
        _dialog(() async {
          final code = controller.receiptAskSaleCode;
          final print = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (dialogContext) => PdvWindow(
              key: const Key('receipt-print-ask'),
              size: PdvWindowSize.compact,
              title: 'Imprimir o cupom?',
              content: Text('Venda ${code ?? ''} concluída.'),
              onClose: () => Navigator.of(dialogContext).pop(false),
              actions: [
                TextButton(
                  key: const Key('receipt-print-no'),
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: const Text('Não'),
                ),
                FilledButton(
                  key: const Key('receipt-print-yes'),
                  autofocus: true,
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: const Text('Sim'),
                ),
              ],
            ),
          );
          _askingReceipt = false;
          // Fechou sem responder (Esc): não imprime; a reimpressão fica na última venda.
          await controller.answerReceiptPrint(print ?? false);
        });
      });
    }
    final target = _currentTarget();
    if (target != _target) {
      _target = target;
      _focusTarget();
    }
  }

  /// Ninguém com o cursor (janela fechou, campo sumiu da tela): volta para o campo da vez.
  void _onFocusChange() {
    if (!mounted) return;
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null || focus == _shell || focus is FocusScopeNode || focus.context == null) _focusTarget();
  }

  /// Abre a janela e, ao fechar, volta para o campo da vez.
  void _dialog(Future<void> Function() open) {
    open().whenComplete(_focusTarget);
  }

  void _onTyping(String text) {
    _typing?.cancel();
    final value = text.trim();
    // Código de barras, código do produto, cupom do orçamento ou código do cupom de conferência
    // (V42, C + CPF, 3*código): sem sugestões.
    if (value.isEmpty || RegExp(r'^\d+$').hasMatch(value) || RegExp(r'^[Oo]\d+-').hasMatch(value) || looksLikeScanCode(value)) {
      controller.clearResults();
      return;
    }
    if (value.replaceAll(RegExp(r'\s'), '').length < 3) return;
    _typing = Timer(const Duration(milliseconds: 200), () {
      if (!mounted || _scan.text.trim() != value) return;
      controller.suggest(value);
      setState(() => _highlight = controller.results.isEmpty ? -1 : 0);
    });
  }

  void _moveHighlight(int step) {
    final count = controller.results.length;
    if (count == 0) return;
    setState(() => _highlight = (_highlight + step).clamp(0, count - 1));
  }

  void _closeSuggestions() {
    setState(() => _highlight = -1);
    controller.clearResults();
    controller.clearNotice();
  }

  /// Código lido pela câmera: entra como o do leitor, sem levar em conta o que estava digitado.
  void _cameraScan(String code) {
    _closeSuggestions();
    _scan.text = code;
    _submitScan();
  }

  void _submitScan() {
    _typing?.cancel();
    final results = controller.results;
    final value = _scan.text.trim();
    final typedName = value.isNotEmpty && !RegExp(r'^\d+$').hasMatch(value) && !RegExp(r'^[Oo]\d+-').hasMatch(value) && !looksLikeScanCode(value);
    if (typedName && _highlight >= 0 && _highlight < results.length) {
      controller.add(results[_highlight]);
    } else {
      controller.scan(_scan.text);
    }
    _scan.clear();
    setState(() => _highlight = controller.results.isEmpty ? -1 : 0);
    _focusTarget();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final cart = controller.cart;
    final locked = controller.sellerLock;
    final cashOpen = controller.operator != null && controller.session != null;
    // Com a tela bloqueada, só as operações de caixa: sangria, suprimento e fechar caixa.
    final lockedBindings = <ShortcutActivator, VoidCallback>{
      if (cashOpen) ...{
        const SingleActivator(LogicalKeyboardKey.f6): () =>
            _dialog(() => showCashMovementDialog(context, controller, withdrawal: true)),
        const SingleActivator(LogicalKeyboardKey.f7): () =>
            _dialog(() => showCashMovementDialog(context, controller, withdrawal: false)),
        const SingleActivator(LogicalKeyboardKey.f8): () =>
            _dialog(() => showCloseShiftDialog(context, controller)),
        // Controle de entregas: o entregador pode voltar entre um atendimento e outro.
        const SingleActivator(LogicalKeyboardKey.keyE, control: true): () =>
            _dialog(() => showDeliveriesDialog(context, controller)),
      },
    };
    return CallbackShortcuts(
      bindings: locked ? lockedBindings : {
        // Pedido separado com entrega: finaliza pela tela da entrega.
        const SingleActivator(LogicalKeyboardKey.f10): () => controller.finishesByDelivery
            ? _dialog(() => showDeliveryDialog(context, controller))
            : controller.startPayment(),
        const SingleActivator(LogicalKeyboardKey.escape): controller.paying
            ? controller.backToItems
            : controller.clearNotice,
        const SingleActivator(LogicalKeyboardKey.f2): _scanFocus.requestFocus,
        const SingleActivator(LogicalKeyboardKey.f1): () {
          if (!controller.quoteMode && !controller.cart.isEmpty) _dialog(() => showInvoiceDocumentDialog(context, controller));
        },
        // Pedido separado: o cliente e os itens não mudam; só a entrega (F5).
        const SingleActivator(LogicalKeyboardKey.f4): () {
          if (!controller.cart.locked) _dialog(() => showCustomerDialog(context, controller));
        },
        const SingleActivator(LogicalKeyboardKey.f3): () {
          if (!controller.quoteMode && !controller.cart.locked) _dialog(() => showQuoteLookup(context, controller));
        },
        const SingleActivator(LogicalKeyboardKey.f6): () =>
            _dialog(() => showCashMovementDialog(context, controller, withdrawal: true)),
        const SingleActivator(LogicalKeyboardKey.f7): () =>
            _dialog(() => showCashMovementDialog(context, controller, withdrawal: false)),
        const SingleActivator(LogicalKeyboardKey.f8): () =>
            _dialog(() => showCloseShiftDialog(context, controller)),
        const SingleActivator(LogicalKeyboardKey.f9): () {
          if (!controller.quoteMode) _dialog(() => showReturnDialog(context, controller));
        },
        const SingleActivator(LogicalKeyboardKey.f5): () {
          if (controller.canDeliver || controller.cart.orderNote != null) _dialog(() => showDeliveryDialog(context, controller));
        },
        const SingleActivator(LogicalKeyboardKey.f11): () {
          if (!controller.quoteMode) _dialog(() => showCreditReceiptDialog(context, controller));
        },
        const SingleActivator(LogicalKeyboardKey.keyE, control: true): () {
          if (!controller.quoteMode && controller.fetchDeliveries != null) _dialog(() => showDeliveriesDialog(context, controller));
        },
        const SingleActivator(LogicalKeyboardKey.keyH, control: true): () {
          if (controller.canSearchSales) _dialog(() => showSaleSearchDialog(context, controller));
        },
        // Anotação e encomenda: com um produto destacado na busca, a janela já abre com ele.
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): () {
          if (!controller.canRequestPurchase) return;
          final results = controller.results;
          final chosen = _highlight >= 0 && _highlight < results.length ? results[_highlight] : null;
          _dialog(() => showPurchaseRequestDialog(context, controller, product: chosen));
        },
        // Funciona também com venda em andamento: abre o navegador e a venda continua na tela.
        const SingleActivator(LogicalKeyboardKey.keyW, control: true): () {
          if (controller.canOpenWeb) controller.openWeb();
        },
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): () {
          if (controller.canSeparate) _dialog(() => showSeparationDialog(context, controller));
        },
        // Conferência do orçamento: quantidade grande e reinício.
        const SingleActivator(LogicalKeyboardKey.keyQ, control: true): () {
          if (controller.cart.checkout && !controller.paying) _dialog(() => showCheckoutQuantityDialog(context, controller));
        },
        const SingleActivator(LogicalKeyboardKey.keyR, control: true): controller.resetCheckout,
        // Dividir a conta em partes iguais (no fechamento ou já no pagamento).
        const SingleActivator(LogicalKeyboardKey.keyD, control: true): () {
          if (controller.canSplit && controller.cart.splitCount == null) _dialog(() => showSplitBillDialog(context, controller));
        },
        const SingleActivator(LogicalKeyboardKey.f12): () {
          if (!controller.quoteMode && !controller.paying && !controller.cart.isEmpty && !controller.cart.locked && controller.pbmAuthorize != null) {
            _dialog(() => showPbmDialog(context, controller));
          }
        },
      },
      child: OverlayPortal(
        controller: _lock,
        overlayChildBuilder: (_) => SellerLockScreen(
          controller: controller,
          sellerFocus: _sellerFocus,
          onIdentified: _focusTarget,
        ),
        child: Focus(
        focusNode: _shell,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 900;
              final items = _ItemsPanel(
                controller: controller,
                scan: _scan,
                scanFocus: _scanFocus,
                sellerFocus: _sellerFocus,
                zeroStockFocus: _zeroStockFocus,
                controlledFocus: _controlledFocus,
                highlight: _highlight,
                onScan: _submitScan,
                onCameraScan: _cameraScan,
                onTyping: _onTyping,
                onMove: _moveHighlight,
                onClose: _closeSuggestions,
                dialog: _dialog,
              );
              final panel = controller.paying
                  ? _PaymentPanel(controller: controller, amountFocus: _paymentFocus, dialog: _dialog)
                  : _TotalsPanel(controller: controller, cart: cart, dialog: _dialog, online: widget.online);
              final side = PdvAppear(
                key: ValueKey('side-${controller.quoteMode}-${controller.paying}'),
                offset: const Offset(16, 0),
                child: panel,
              );
              if (wide) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 3, child: items),
                    const SizedBox(width: 16),
                    SizedBox(width: 360, child: side),
                  ],
                );
              }
              return Column(
                children: [
                  Expanded(child: items),
                  const SizedBox(height: 12),
                  side,
                ],
              );
            },
          ),
        ),
        ),
      ),
    );
  }
}

class _ItemsPanel extends StatelessWidget {
  const _ItemsPanel({
    required this.controller,
    required this.scan,
    required this.scanFocus,
    required this.sellerFocus,
    required this.zeroStockFocus,
    required this.controlledFocus,
    required this.highlight,
    required this.onScan,
    required this.onCameraScan,
    required this.onTyping,
    required this.onMove,
    required this.onClose,
    required this.dialog,
  });

  final PosController controller;
  final TextEditingController scan;
  final FocusNode scanFocus;
  final FocusNode sellerFocus;
  final FocusNode zeroStockFocus;
  final FocusNode controlledFocus;
  final int highlight;
  final VoidCallback onScan;
  final ValueChanged<String> onCameraScan;
  final ValueChanged<String> onTyping;
  final ValueChanged<int> onMove;
  final VoidCallback onClose;
  final void Function(Future<void> Function() open) dialog;

  @override
  Widget build(BuildContext context) {
    // A lista da busca mostra 10 linhas; em tela baixa, o que couber em 60% do painel (no mínimo 3).
    return LayoutBuilder(
      builder: (context, constraints) {
        final room = constraints.maxHeight.isFinite ? constraints.maxHeight * 0.6 : double.infinity;
        final rows = room.isFinite ? (room / ProductResults.rowHeight).floor().clamp(3, 10) : 10;
        return _build(context, rows);
      },
    );
  }

  Widget _build(BuildContext context, int visibleRows) {
    final cart = controller.cart;
    // Cor da lucratividade de cada item (uma conta só para a lista inteira).
    final profit = controller.lineProfitBands;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (controller.notice != null) _Notice(notice: controller.notice!),
        if (controller.info != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              controller.info!,
              key: const Key('pos-info'),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        // Com a tela preta, o vendedor é pedido nela.
        if (!controller.sellerLock)
          SellerPanel(controller: controller, focusNode: sellerFocus, onIdentified: scanFocus.requestFocus),
        if (controller.pendingControlled != null)
          ControlledPanel(controller: controller, pending: controller.pendingControlled!, focusNode: controlledFocus),
        // Pagar na entrega fecha sem a tela de pagamento: a liberação da margem aparece aqui.
        if (controller.marginBlocked && !controller.paying) MarginPanel(controller: controller),
        if (controller.pendingZeroStock != null)
          ZeroStockPanel(
            controller: controller,
            pending: controller.pendingZeroStock!,
            focusNode: zeroStockFocus,
          ),
        SuggestionKeys(
          onMove: onMove,
          onClose: onClose,
          child: TextField(
            key: const Key('scan-field'),
            controller: scan,
            focusNode: scanFocus,
            enabled: !controller.paying && !controller.cart.locked && (!controller.quoteMode || controller.seller != null),
            decoration: InputDecoration(
              labelText: 'Código de barras, código do produto ou nome (F2)',
              helperText: 'Digite partes do nome separadas por espaço: "dip 500" acha Dipirona Sódica 500 mg.',
              prefixIcon: ScanIcon(
                onCode: onCameraScan,
                enabled: !controller.paying && !controller.cart.locked && (!controller.quoteMode || controller.seller != null),
              ),
            ),
            onChanged: onTyping,
            onSubmitted: (_) => onScan(),
          ),
        ),
        if (controller.results.isNotEmpty)
          ProductResults(
            results: controller.results,
            highlight: highlight,
            visibleRows: visibleRows,
            onPick: (product) {
              controller.add(product);
              scan.clear();
              scanFocus.requestFocus();
            },
            onInfo: (product) => dialog(() => showProductInfo(context, controller, product)),
            onNetwork: (product) => dialog(() => showNetworkStock(context, controller, product)),
            profitBand: controller.showsProfit ? controller.profitBandFor : null,
          ),
        if (cart.checkout) _CheckoutBar(controller: controller, dialog: dialog),
        const SizedBox(height: 12),
        // Carrinho em marca d'água atrás dos itens: enche com a venda (vazio sem produtos).
        Expanded(
          child: Stack(
            children: [
              // No canto de baixo à direita; em tela estreita, diminui junto (até metade da área).
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.only(right: 12, bottom: 8),
                  child: Align(
                    alignment: Alignment.bottomRight,
                    child: FractionallySizedBox(
                      widthFactor: 0.5,
                      heightFactor: 0.6,
                      alignment: Alignment.bottomRight,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 300, maxHeight: 250),
                        child: CartWatermark(count: cart.lines.length),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned.fill(
          child: cart.isEmpty
              // Sem produtos, fica só o carrinho vazio.
              ? const SizedBox.shrink()
              : ListView.separated(
                  itemCount: cart.lines.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final line = cart.lines[index];
                    return PdvAppear(
                      key: ObjectKey(line),
                      offset: const Offset(-12, 0),
                      child: ListTile(
                      key: Key('line-$index'),
                      leading: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 8,
                        children: [
                          Text('${index + 1}'),
                          if (profit[index] != null) ProfitDot(key: Key('profit-$index'), band: profit[index]),
                        ],
                      ),
                      // Nome com o fabricante; o valor do item no mesmo tamanho e negrito do nome.
                      title: Row(
                        spacing: 6,
                        children: [
                          ?ControlledMark.forLine(line, key: Key('controlled-mark-$index')),
                          Flexible(
                            child: Text(
                              [line.product.name, ?line.product.manufacturer].join(' · '),
                              style: lineTitleStyle(context),
                            ),
                          ),
                        ],
                      ),
                      subtitle: LineDetail(
                        key: Key('line-detail-$index'),
                        parts: [
                          '${formatMilli(line.quantityMilli)} × ${formatCents(line.unitPriceCents)}',
                          if (line.controlled == null && line.batchNumber != null) 'lote ${line.batchNumber}',
                          if (line.manualDiscountCents > 0)
                            'desconto ${formatCents(line.manualDiscountCents)}',
                          if (line.checkedMilli != null)
                            line.uncheckedMilli == 0
                                ? 'conferido'
                                : line.checkedMilli == 0
                                ? 'a conferir'
                                : 'conferido ${formatMilli(line.checkedMilli!)} de ${formatMilli(line.quantityMilli)}',
                          ?line.sellerNote,
                        ],
                        alerts: line.alerts,
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'MENOS UM',
                            icon: const Icon(Icons.remove),
                            onPressed:
                                controller.paying || controller.cart.locked || line.quantityMilli <= 1000
                                ? null
                                : () => controller.setQuantity(
                                    line,
                                    line.quantityMilli - 1000,
                                  ),
                          ),
                          IconButton(
                            key: Key('more-$index'),
                            tooltip: 'MAIS UM',
                            icon: const Icon(Icons.add),
                            onPressed: controller.paying || controller.cart.locked
                                ? null
                                : () => controller.setQuantity(
                                    line,
                                    line.quantityMilli + 1000,
                                  ),
                          ),
                          IconButton(
                            key: Key('discount-$index'),
                            tooltip: 'DESCONTO',
                            icon: const Icon(Icons.percent),
                            onPressed: controller.paying || controller.cart.locked
                                ? null
                                : () => dialog(() => showDiscountDialog(
                                    context,
                                    controller,
                                    line,
                                  )),
                          ),
                          IconButton(
                            key: Key('info-$index'),
                            tooltip: 'DADOS DO PRODUTO',
                            icon: const Icon(Icons.info_outline),
                            onPressed: () => dialog(() => showProductInfo(context, controller, line.product)),
                          ),
                          IconButton(
                            key: Key('stock-$index'),
                            tooltip: 'ESTOQUE NAS FILIAIS',
                            icon: const Icon(Icons.store),
                            onPressed: () => dialog(() => showNetworkStock(
                              context,
                              controller,
                              line.product,
                            )),
                          ),
                          SizedBox(
                            width: 96,
                            child: Text(
                              formatCents(line.totalCents),
                              key: Key('line-total-$index'),
                              textAlign: TextAlign.right,
                              style: lineTitleStyle(context),
                            ),
                          ),
                          IconButton(
                            key: Key('remove-$index'),
                            tooltip: 'TIRAR DA VENDA',
                            icon: const Icon(Icons.delete_outline),
                            onPressed: controller.paying || controller.cart.locked
                                ? null
                                : () => controller.remove(line),
                          ),
                        ],
                      ),
                    )
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Nome do item na venda (e o valor dele): o texto do título da linha, em negrito, com algarismos alinhados.
TextStyle? lineTitleStyle(BuildContext context) =>
    Theme.of(context).textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w700, fontFeatures: tabularFigures);

/// Conferência do orçamento puxado: quanto falta, a quantidade grande (Ctrl+Q) e o reinício (Ctrl+R).
class _CheckoutBar extends StatelessWidget {
  const _CheckoutBar({required this.controller, required this.dialog});

  final PosController controller;
  final void Function(Future<void> Function() open) dialog;

  @override
  Widget build(BuildContext context) {
    final cart = controller.cart;
    final progress = cart.checkoutProgress;
    final done = cart.checkoutPending.isEmpty;
    final release = cart.checkoutRelease;
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const Key('checkout-bar'),
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: done ? scheme.primaryContainer : scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(8),
        boxShadow: PdvShape.shadow,
      ),
      child: Row(
        children: [
          Icon(done ? Icons.fact_check : Icons.qr_code_scanner),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              done
                  ? 'Orçamento conferido.'
                  : release != null
                  ? 'Liberado sem conferência por ${release.supervisorName}.'
                  : 'Conferência do orçamento: ${formatMilli(progress.checked)} de ${formatMilli(progress.expected)}. Passe o código de cada item.',
              key: const Key('checkout-progress'),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          TextButton.icon(
            key: const Key('checkout-quantity-open'),
            onPressed: controller.paying ? null : () => dialog(() => showCheckoutQuantityDialog(context, controller)),
            icon: const Icon(Icons.pin_outlined),
            label: const Text('Quantidade (Ctrl+Q)'),
          ),
          TextButton.icon(
            key: const Key('checkout-reset'),
            onPressed: controller.paying || controller.busy ? null : controller.resetCheckout,
            icon: const Icon(Icons.restart_alt),
            label: const Text('Reiniciar (Ctrl+R)'),
          ),
        ],
      ),
    );
  }
}

/// Card de fechamento, o mesmo no caixa, no autoatendimento e no orçamento: o que muda entre eles é só
/// o que cada terminal faz (o orçamento conclui com a plaquinha, sem pagamento nem nota).
class _TotalsPanel extends StatelessWidget {
  const _TotalsPanel({required this.controller, required this.cart, required this.dialog, required this.online});

  final PosController controller;
  final bool online;
  final Cart cart;
  final void Function(Future<void> Function() open) dialog;

  @override
  Widget build(BuildContext context) {
    final quote = controller.quoteMode;
    final last = quote ? controller.lastQuote : controller.lastSale;
    // Pedido do Flow com o resumo e a entrega, PBM, liberações: em tela baixa o painel rola.
    return Card(
      child: Theme(
        data: _closingButtons(context),
        child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: _spaceButtons([
            SaleHeader(controller: controller),
            if (!quote && !cart.isEmpty)
              InvoiceDocumentButton(controller: controller, onOpen: () => dialog(() => showInvoiceDocumentDialog(context, controller))),
            if (cart.customer == null)
              OutlinedButton.icon(
                key: const Key('identify-customer'),
                onPressed: controller.customers == null || cart.locked
                    ? null
                    : () => dialog(() => showCustomerDialog(context, controller)),
                icon: const Icon(Icons.person_search),
                label: const Text('Identificar cliente (F4)'),
              )
            else
              _CustomerBlock(controller: controller, customer: cart.customer!, dialog: dialog),
            const SizedBox(height: 8),
            Text(
              '${cart.lines.length} ${cart.lines.length == 1 ? 'item' : 'itens'}',
            ),
            CartSavings(cart: cart),
            const SizedBox(height: 8),
            Text('Total', style: Theme.of(context).textTheme.titleMedium),
            PdvAppear(
              key: ValueKey(cart.totalCents),
              offset: const Offset(0, 6),
              duration: PdvMotion.fast,
              child: Text(
              formatCents(cart.totalCents),
              key: const Key('total'),
              style: Theme.of(context).textTheme.displaySmall
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
            ),
            const SizedBox(height: 16),
            if (!quote && cart.isEmpty && controller.findQuote != null)
              OutlinedButton.icon(
                key: const Key('quote-lookup-open'),
                onPressed: () => dialog(() => showQuoteLookup(context, controller)),
                icon: const Icon(Icons.assignment),
                label: const Text('Puxar orçamento (F3)'),
              ),
            if (!quote && cart.isEmpty && controller.session != null)
              OutlinedButton.icon(
                key: const Key('credit-receipt-open'),
                onPressed: () => dialog(() => showCreditReceiptDialog(context, controller)),
                icon: const Icon(Icons.account_balance_wallet),
                label: const Text('Receber crediário (F11)'),
              ),
            if (cart.quoteCode != null)
              Text(
                cart.locked ? 'Pedido ${cart.quoteCode} separado: itens travados' : 'Orçamento ${cart.quoteCode}',
                key: const Key('cart-quote'),
              ),
            if (cart.orderNote != null)
              Container(
                key: const Key('cart-order-note'),
                margin: const EdgeInsets.only(top: 4),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.tertiaryContainer,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(cart.orderNote!, style: const TextStyle(fontWeight: FontWeight.w600)),
              ),
            // Entrega pelo Flow: marcar (F5) ou a marcada, com como mudar.
            if (controller.canDeliver && cart.delivery == null)
              OutlinedButton.icon(
                key: const Key('delivery-open'),
                onPressed: controller.busy ? null : () => dialog(() => showDeliveryDialog(context, controller)),
                icon: const Icon(Icons.local_shipping_outlined),
                label: const Text('Entrega (F5)'),
              ),
            if (cart.delivery != null)
              ListTile(
                key: const Key('cart-delivery'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.local_shipping),
                title: Text(cart.delivery!.summary),
                trailing: IconButton(
                  key: const Key('delivery-edit'),
                  tooltip: 'MUDAR A ENTREGA',
                  icon: const Icon(Icons.edit),
                  onPressed: controller.busy || controller.paying ? null : () => dialog(() => showDeliveryDialog(context, controller)),
                ),
              ),
            // PBM: aplicar (com itens na venda) ou o que está aplicado, com a economia e como tirar.
            if (!quote && controller.pbmAuthorize != null && cart.pbm == null && !cart.isEmpty)
              OutlinedButton.icon(
                key: const Key('pbm-open'),
                onPressed: controller.busy ? null : () => dialog(() => showPbmDialog(context, controller)),
                icon: const Icon(Icons.local_pharmacy_outlined),
                label: const Text('PBM (F12)'),
              ),
            if (cart.pbm != null)
              ListTile(
                key: const Key('pbm-applied'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.local_pharmacy),
                title: Text('PBM ${cart.pbm!.programName}'),
                subtitle: Text('Economia de ${formatCents(cart.pbmBenefitCents)} · beneficiário ${cart.pbm!.beneficiaryMasked}'),
                trailing: IconButton(
                  key: const Key('pbm-remove'),
                  tooltip: 'TIRAR O PBM',
                  icon: const Icon(Icons.close),
                  onPressed: controller.busy || cart.pbm!.confirmedSaleId != null ? null : controller.removePbm,
                ),
              ),
            // Dividir a conta: partes iguais, uma pessoa de cada vez no pagamento (uma venda só).
            if (controller.canSplit && cart.splitCount == null)
              OutlinedButton.icon(
                key: const Key('split-open'),
                onPressed: controller.busy ? null : () => dialog(() => showSplitBillDialog(context, controller)),
                icon: const Icon(Icons.call_split),
                label: const Text('Dividir conta (Ctrl+D)'),
              ),
            if (cart.splitCount != null)
              ListTile(
                key: const Key('split-active'),
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.call_split),
                title: Text('Conta dividida em ${cart.splitCount} pessoas'),
                subtitle: controller.splitTurn == null ? null : Text('Vez da pessoa ${controller.splitTurn!.person} de ${cart.splitCount}'),
                trailing: IconButton(
                  key: const Key('split-cancel-totals'),
                  tooltip: 'CANCELAR A DIVISÃO',
                  icon: const Icon(Icons.close),
                  onPressed: controller.busy ? null : controller.cancelSplit,
                ),
              ),
            const SizedBox(height: 8),
            if (controller.linesNeedingStockRelease.isNotEmpty)
              OutlinedButton.icon(
                key: const Key('stock-release-open'),
                onPressed: controller.busy ? null : () => dialog(() => showStockReleaseDialog(context, controller)),
                icon: const Icon(Icons.inventory_2_outlined),
                label: Text('Liberar estoque negativo (${controller.linesNeedingStockRelease.length})'),
              ),
            if (controller.checkoutBlocks)
              OutlinedButton.icon(
                key: const Key('checkout-release-open'),
                onPressed: controller.busy ? null : () => dialog(() => showCheckoutReleaseDialog(context, controller)),
                icon: const Icon(Icons.fact_check_outlined),
                label: Text('Finalizar sem conferência (${cart.checkoutPending.length})'),
              ),
            // Botão principal: destacado, com o brilho discreto girando na borda enquanto está ligado.
            if (quote)
              Padding(padding: const EdgeInsets.only(bottom: _closingGap), child: QuoteFinish(controller: controller))
            else
              GlowBorder(
              active: !cart.isEmpty,
              child: FilledButton.icon(
                key: const Key('pay'),
                style: mainActionStyle,
                onPressed: cart.isEmpty
                    ? null
                    : controller.finishesByDelivery
                    ? () => dialog(() => showDeliveryDialog(context, controller))
                    : controller.startPayment,
                icon: Icon(controller.finishesByDelivery ? Icons.local_shipping : Icons.payments),
                label: Text(controller.finishesByDelivery
                    ? 'Finalizar entrega (F5)'
                    : (cart.delivery?.onDelivery ?? false) ? 'Finalizar: pagar na entrega (F10)' : 'Pagamento (F10)'),
              ),
            ),
            // Orçamento puxado volta para a lista, aberto como estava.
            if (controller.canReturnQuote)
              OutlinedButton.icon(
                key: const Key('quote-return'),
                onPressed: controller.returnQuote,
                icon: const Icon(Icons.undo),
                label: const Text('Devolver orçamento para a lista'),
              ),
            // Descarta a venda (ou o orçamento) em andamento; quem não tem a permissão chama o supervisor.
            if (!cart.isEmpty)
              OutlinedButton.icon(
                key: const Key('discard-cart'),
                onPressed: controller.busy ? null : () => dialog(() => showDiscardCartDialog(context, controller)),
                icon: Icon(quote ? Icons.cleaning_services : Icons.remove_shopping_cart),
                label: Text(controller.discardLabel),
              ),
            if (last != null) ...[
              const SizedBox(height: 16),
              const Divider(),
              Text(
                '${quote ? 'Último orçamento' : 'Última venda'}: ${last.code} · ${formatCents(last.totalCents)}',
              ),
              // Troco da última venda em destaque: caixa preta com a letra branca.
              if (last.changeCents > 0)
                Container(
                  key: const Key('last-change-box'),
                  margin: const EdgeInsets.only(top: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(color: Colors.black, borderRadius: BorderRadius.circular(PdvShape.panel)),
                  child: Text(
                    'Troco: ${formatCents(last.changeCents)}',
                    key: const Key('last-change'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w700, fontFeatures: tabularFigures),
                  ),
                ),
              // Nota cancelada não se reimprime.
              if (quote || !controller.lastSaleCanceled)
                TextButton.icon(
                  key: const Key('reprint'),
                  onPressed: controller.busy ? null : controller.reprint,
                  icon: const Icon(Icons.print),
                  label: const Text('Reimprimir'),
                ),
              // No prazo (NFC-e 30 minutos, NF-e 24 horas), com internet (quem cancela é a central) e supervisor.
              if (online && controller.cancelableNfce != null)
                TextButton.icon(
                  key: const Key('cancel-sale'),
                  onPressed: controller.busy ? null : () => showCancelSaleDialog(context, controller),
                  icon: const Icon(Icons.undo),
                  label: const Text('Cancelar última venda'),
                ),
            ],
          ]),
        ),
      ),
      ),
    );
  }
}

/// Botões do card de fechamento: sem contorno, só os cantos arredondados, e uma sombra escura; o foco
/// continua com o contorno no tom do terminal. Desligado, o botão fica sem sombra e no fundo da tela.
ThemeData _closingButtons(BuildContext context) {
  final theme = Theme.of(context);
  final base = theme.outlinedButtonTheme.style ?? const ButtonStyle();
  return theme.copyWith(
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: base.copyWith(
        side: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.focused) ? base.side?.resolve(states) : BorderSide.none,
        ),
        backgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled) ? PdvColors.paper : PdvColors.surface,
        ),
        elevation: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? 0
              : states.contains(WidgetState.pressed)
              ? 2
              : states.contains(WidgetState.hovered)
              ? 6
              : 4,
        ),
        shadowColor: const WidgetStatePropertyAll(Colors.black),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
    ),
  );
}

/// Espaço de 10 px embaixo de cada botão do card de fechamento (o do CPF na nota já traz o dele).
List<Widget> _spaceButtons(List<Widget> children) => [
  for (final child in children)
    child is ButtonStyleButton || child is GlowBorder
        ? Padding(padding: const EdgeInsets.only(bottom: _closingGap), child: child)
        : child,
];

const _closingGap = 10.0;

class _PaymentPanel extends StatefulWidget {
  const _PaymentPanel({required this.controller, required this.amountFocus, required this.dialog});

  final PosController controller;
  final FocusNode amountFocus;
  final void Function(Future<void> Function() open) dialog;

  @override
  State<_PaymentPanel> createState() => _PaymentPanelState();
}

class _PaymentPanelState extends State<_PaymentPanel> {
  PaymentMethod _method = PaymentMethod.cash;

  /// Forma cadastrada escolhida (nula sem o cadastro: o caixa usa os tipos de sempre).
  LocalPaymentForm? _form;
  Map<String, dynamic>? _agreement;
  ({String id, String code, int balanceCents})? _credit;
  final _creditCode = TextEditingController();
  final _coupon = TextEditingController();
  final _amount = TextEditingController();
  final _brand = TextEditingController();
  final _authorization = TextEditingController();
  String? _error;

  /// Crediário: número de parcelas e quem comprou (vazio: o titular).
  int _installments = 1;
  CreditDependent? _dependent;

  /// Conta dividida: a vez que está na tela (muda a pessoa, a forma e o valor voltam ao início).
  String? _splitKey;

  String? _currentSplitKey() {
    final turn = widget.controller.splitTurn;
    return turn == null ? null : '${turn.of}-${turn.person}';
  }

  /// Forma padrão do cadastro do cliente, se puder ser usada agora: crediário bloqueado, atrasado ou
  /// sem limite não serve.
  LocalPaymentForm? _customerForm(List<LocalPaymentForm> forms, Cart cart) {
    final id = cart.customer?.defaultPaymentFormId;
    if (id == null) return null;
    final form = forms.where((f) => f.id == id).firstOrNull;
    if (form == null || form.kind != PaymentMethod.storeCredit.code) return form;
    final credit = widget.controller.saleCredit;
    final free = credit == null ? 0 : credit.availableCents - widget.controller.creditInCartCents;
    return cart.customer!.credit!.blocked || credit == null || credit.blockedByOverdue || free <= 0 ? null : form;
  }

  /// Cliente da venda na última escolha automática: identificado com o pagamento já aberto, a forma
  /// padrão dele entra (se nada foi lançado ainda).
  String? _formCustomerId;
  bool _formFromCustomer = false;

  /// A forma padrão do cliente vem primeiro. Sem ela: com o cadastro, começa na forma que a pessoa mais usa (a primeira da ordem de uso). Sem uso nos
  /// últimos 30 dias, na primeira de dinheiro (ou na primeira que vale para esta venda).
  void _pickDefaultForm() {
    final cart = widget.controller.cart;
    _formCustomerId = cart.customer?.id;
    _formFromCustomer = cart.customer?.defaultPaymentFormId != null;
    final forms = [
      for (final form in widget.controller.paymentForms)
        if (_available(PaymentMethod.values.firstWhere((m) => m.code == form.kind), cart)) form,
    ];
    if (forms.isNotEmpty) {
      _pickForm(_customerForm(forms, cart) ??
          (widget.controller.hasPaymentHabit
              ? forms.first
              : forms.firstWhere((f) => f.kind == PaymentMethod.cash.code, orElse: () => forms.first)));
    }
  }

  /// Conta dividida: começou, passou para a próxima pessoa ou foi cancelada. A próxima pessoa começa
  /// na forma de sempre, com o valor da parte dela.
  void _onController() {
    final key = _currentSplitKey();
    if (!mounted) return;
    final cart = widget.controller.cart;
    final identified = cart.customer?.id != _formCustomerId &&
        (_formFromCustomer || cart.customer?.defaultPaymentFormId != null) &&
        cart.payments.isEmpty;
    if (key == _splitKey && !identified) return;
    _splitKey = key;
    setState(() {
      _pickDefaultForm();
      _fillRemaining();
    });
    _refocusAmount();
  }

  @override
  void initState() {
    super.initState();
    _pickDefaultForm();
    _splitKey = _currentSplitKey();
    widget.controller.addListener(_onController);
    _fillRemaining();
    // No crediário, as parcelas mostradas acompanham o valor digitado.
    // No Pix por QR Code, o QR acompanha o valor (no caixa e no tablet).
    _amount.addListener(() {
      if (_method == PaymentMethod.storeCredit && mounted) setState(() {});
      if (_form?.pixQrCode == true || widget.controller.pixCharge != null) {
        if (mounted) setState(() => _copied = false);
        _syncPix();
      }
    });
  }

  /// Pix copiado agora (o aviso some quando o valor muda).
  bool _copied = false;

  /// Pix por QR Code em duas páginas: a 1 tem a forma e o valor; a 2, só o QR Code e o "Recebi".
  bool _pixPage = false;
  final _launchFocus = FocusNode();
  final _authorizationFocus = FocusNode();

  /// O Enter que abriu o QR Code não pode lançar o Pix junto (tecla presa ou batida duas vezes).
  Timer? _launchWait;

  /// A forma escolhida abre a página do QR Code antes de lançar.
  bool get _asksQrCode => _form?.pixQrCode == true;
  bool get _onPixPage => _pixPage && _asksQrCode && _pixCharge() != null;

  void _openPixPage() {
    final cents = parseCents(_amount.text);
    if (cents == null || cents <= 0) {
      setState(() => _error = 'Digite o valor para gerar o QR Code do Pix.');
      return;
    }
    _launchWait?.cancel();
    _launchWait = Timer(const Duration(milliseconds: 500), () => _launchWait = null);
    setState(() {
      _error = null;
      _pixPage = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) (_form?.asksAuthorization == true ? _authorizationFocus : _launchFocus).requestFocus();
    });
  }

  void _closePixPage() {
    setState(() {
      _error = null;
      _pixPage = false;
    });
    _refocusAmount();
  }

  /// Enter no valor, ou o botão principal: no Pix por QR Code, mostra o QR; no resto, lança.
  void _launch() {
    if (_asksQrCode && !_onPixPage) return _openPixPage();
    if (_launchWait != null) return;
    unawaited(_add());
  }

  /// QR Code do Pix indo para a impressora (o botão espera).
  bool _printingPix = false;

  /// Pix por QR Code da forma escolhida, com o valor digitado. Nulo: outra forma ou valor zero.
  PixCharge? _pixCharge() {
    final form = _form;
    if (form == null || !form.pixQrCode) return null;
    final cents = parseCents(_amount.text);
    if (cents == null || cents <= 0) return null;
    return PixCharge(key: form.pixKey!, receiver: form.pixName!, city: form.pixCity!, cents: cents, txid: widget.controller.pixTxid);
  }

  /// Leva o QR Code para o tablet depois do quadro (nunca no meio da montagem da tela).
  void _syncPix() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.controller.showPix(_pixCharge());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Escolhe a forma cadastrada: o tipo dela vale para as regras; a bandeira fixa já vem preenchida.
  void _pickForm(LocalPaymentForm form) {
    _form = form;
    _method = PaymentMethod.values.firstWhere((method) => method.code == form.kind);
    _brand.text = form.cardBrand ?? '';
    _error = null;
    _copied = false;
    _pixPage = false;
    _syncPix();
  }

  /// Forma disponível para esta venda: convênio só com convênio, crediário só com conta, cashback só com cliente.
  bool _available(PaymentMethod method, Cart cart) =>
      (method != PaymentMethod.agreement || (cart.customer?.agreements.isNotEmpty ?? false)) &&
      (method != PaymentMethod.storeCredit || cart.customer?.credit != null) &&
      (method != PaymentMethod.cashback || cart.customer != null);

  /// O que falta, já com o desconto da forma escolhida (por exemplo, PIX com desconto).
  void _fillRemaining() {
    // Conta dividida: só a parte da pessoa da vez (a última paga o que sobrar).
    var remaining = widget.controller.splitTurn != null
        ? widget.controller.splitLeftIfPaidWith(_method)
        : widget.controller.remainingIfPaidWith(_method);
    // No cashback, sugere o que dá para usar (saldo e máximo da rede).
    if (_method == PaymentMethod.cashback && widget.controller.saleCashback != null) {
      final usable = widget.controller.cashbackUsableCents;
      if (usable < remaining) remaining = usable;
    }
    // No crediário, sugere o que cabe no disponível.
    final credit = _method == PaymentMethod.storeCredit ? widget.controller.saleCredit : null;
    if (credit != null) {
      final available = credit.availableCents - widget.controller.creditInCartCents;
      if (available < remaining) remaining = available > 0 ? available : 0;
    }
    _amount.text = formatCents(remaining).replaceFirst('R\$ ', '');
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onController);
    _amount.dispose();
    _creditCode.dispose();
    _coupon.dispose();
    _brand.dispose();
    _authorization.dispose();
    _launchFocus.dispose();
    _authorizationFocus.dispose();
    _launchWait?.cancel();
    // Saiu do pagamento: o tablet deixa de mostrar o QR (sem avisar no meio da troca de tela).
    widget.controller.pixCharge = null;
    super.dispose();
  }

  Future<void> _add() async {
    final cents = parseCents(_amount.text);
    if (cents == null || cents <= 0) {
      setState(() => _error = 'Digite o valor recebido, por exemplo 50,00.');
      return;
    }
    // Forma que pede a autorização (cartão ou PIX da maquininha): sem o código, não lança.
    if (_form?.asksAuthorization == true && _authorization.text.trim().isEmpty) {
      setState(() => _error = 'Digite o código de autorização da maquininha.');
      return;
    }
    if (_method == PaymentMethod.storeCredit) return _addCredit(cents);
    if (_method == PaymentMethod.cashback) {
      if (await widget.controller.addCashback(cents, formId: _form?.id, formName: _form?.name) && mounted) {
        setState(() {
          _error = null;
          _fillRemaining();
        });
        _afterPayment();
      }
      return;
    }
    final card =
        _method == PaymentMethod.creditCard ||
        _method == PaymentMethod.debitCard;
    final authorized = card || (_method == PaymentMethod.pix && _form?.asksAuthorization == true);
    final agreement = _method == PaymentMethod.agreement ? _agreement : null;
    if (_method == PaymentMethod.agreement && agreement == null) {
      setState(() => _error = 'Escolha o convênio do cliente.');
      return;
    }
    final credit = _method == PaymentMethod.returnCredit ? _credit : null;
    if (_method == PaymentMethod.returnCredit && credit == null) {
      setState(() => _error = 'Digite o código do documento de devolução e busque o crédito.');
      return;
    }
    widget.controller.addPayment(
      Payment(
        method: _method,
        amountCents: cents,
        cardBrand: card && _brand.text.trim().isNotEmpty
            ? _brand.text.trim()
            : null,
        authorizationCode: authorized && _authorization.text.trim().isNotEmpty
            ? _authorization.text.trim()
            : null,
        agreementId: agreement?['agreement_id'] as String?,
        agreementName: agreement?['name'] as String?,
        agreementRegistration: agreement?['registration'] as String?,
        returnId: credit?.id,
        returnCode: credit?.code,
        creditBalanceCents: credit?.balanceCents,
        formId: _form?.id,
        formName: _form?.name,
      ),
    );
    setState(() {
      _error = null;
      if (credit != null && widget.controller.cart.creditInCart(credit.id) > 0) {
        _credit = null;
        _creditCode.clear();
      }
      _brand.text = _form?.cardBrand ?? '';
      _authorization.clear();
      _pixPage = false;
      _fillRemaining();
    });
    _afterPayment();
  }

  /// QR Code do Pix com o valor: o cliente lê no app do banco. O sistema não vê o pagamento, então
  /// o operador confere o comprovante antes de lançar. O mesmo QR aparece no tablet.
  Widget _pixPanel(BuildContext context) {
    final charge = _pixCharge()!;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(child: QrCodeView(charge.code, key: const Key('pix-qr'), size: 220)),
          const SizedBox(height: 8),
          Text(
            'Pix de ${formatCents(charge.cents)} para ${charge.receiver}',
            key: const Key('pix-info'),
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const Text(
            'Peça para o cliente ler o QR Code no app do banco. Confira o comprovante antes de lançar.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 4),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            children: [
              TextButton.icon(
                key: const Key('pix-copy'),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: charge.code));
                  if (mounted) setState(() => _copied = true);
                },
                icon: Icon(_copied ? Icons.check : Icons.copy),
                label: Text(_copied ? 'Pix copia e cola copiado' : 'Copiar Pix copia e cola'),
              ),
              // O mesmo QR no papel, para o cliente ler com calma (não lança o pagamento).
              TextButton.icon(
                key: const Key('pix-print'),
                onPressed: _printingPix
                    ? null
                    : () async {
                        setState(() => _printingPix = true);
                        await widget.controller.printPixQr(charge);
                        if (mounted) setState(() => _printingPix = false);
                      },
                icon: const Icon(Icons.print),
                label: const Text('Imprimir QR Code'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Crediário: confere conta, limite e parcelas; acima do limite do operador, pede quem libere.
  Future<void> _addCredit(int cents) async {
    final controller = widget.controller;
    if (!controller.checkCreditPayment(cents, _installments)) return;
    ({String supervisorId, String supervisorName, String reason})? release;
    if (controller.creditNeedsRelease(cents)) {
      release = await showCreditReleaseDialog(context, controller, cents);
      if (release == null || !mounted) return;
    }
    controller.addPayment(
      Payment(
        method: PaymentMethod.storeCredit,
        amountCents: cents,
        installments: controller.creditPlan(cents, _installments),
        dependentId: _dependent?.id,
        dependentName: _dependent?.name,
        creditRelease: release,
        formId: _form?.id,
        formName: _form?.name,
      ),
    );
    setState(() {
      _error = null;
      _fillRemaining();
    });
    _afterPayment();
  }

  void _applyCoupon() {
    if (widget.controller.applyCoupon(_coupon.text)) _coupon.clear();
    setState(_fillRemaining);
  }

  /// Busca o crédito e sugere o menor entre o saldo e o que falta.
  Future<void> _findCredit() async {
    final found = await widget.controller.findReturnCredit(_creditCode.text);
    if (!mounted) return;
    setState(() {
      _credit = found;
      if (found == null) return;
      _error = null;
      final cart = widget.controller.cart;
      final available = found.balanceCents - cart.creditInCart(found.id);
      final suggested = available < cart.remainingCents ? available : cart.remainingCents;
      _amount.text = formatCents(suggested).replaceFirst('R\$ ', '');
    });
    if (found != null) _refocusAmount();
  }

  List<Widget> _creditFields(PosController controller) {
    final customer = controller.cart.customer;
    final account = customer?.credit;
    final summary = controller.saleCredit;
    if (account == null || summary == null) return const [];
    final max = account.policy.maxInstallments;
    if (_installments > max) _installments = max;
    final cents = parseCents(_amount.text) ?? 0;
    final plan = controller.creditPlan(cents, _installments);
    String brDay(String day) => day.split('-').reversed.join('/');
    return [
      Text(
        'Crediário: disponível ${formatCents(summary.availableCents - controller.creditInCartCents)} '
        'de ${formatCents(account.limitCents)}',
        key: const Key('credit-available'),
        style: const TextStyle(fontWeight: FontWeight.bold),
      ),
      if (account.blocked) const Text('Crediário bloqueado na retaguarda.', key: Key('credit-blocked')),
      if (!account.blocked && summary.blockedByOverdue)
        Text('Parcela em atraso há ${summary.overdueDays} dias: receba antes de vender no crediário.', key: const Key('credit-overdue')),
      DropdownButtonFormField<int>(
        key: const Key('credit-installments'),
        isExpanded: true,
        initialValue: _installments,
        decoration: const InputDecoration(labelText: 'Parcelas'),
        items: [for (var n = 1; n <= max; n += 1) DropdownMenuItem(value: n, child: Text('${n}x'))],
        onChanged: (value) => setState(() => _installments = value ?? 1),
      ),
      if (account.dependents.isNotEmpty)
        DropdownButtonFormField<CreditDependent?>(
          key: const Key('credit-dependent'),
          isExpanded: true,
          initialValue: _dependent,
          decoration: const InputDecoration(labelText: 'Quem compra'),
          items: [
            DropdownMenuItem<CreditDependent?>(value: null, child: Text('O titular, ${customer!.name}')),
            for (final dependent in account.dependents) DropdownMenuItem<CreditDependent?>(value: dependent, child: Text(dependent.name)),
          ],
          onChanged: (value) => setState(() => _dependent = value),
        ),
      for (final installment in plan)
        Text(
          '${installment.number}/${plan.length} vence ${brDay(installment.dueDate)}: ${formatCents(installment.amountCents)}',
          key: Key('credit-plan-${installment.number}'),
        ),
    ];
  }

  Widget _cashbackInfo(PosController controller) {
    final info = controller.saleCashback;
    final text = controller.cashbackOffline
        ? 'Sem internet: o cashback não pode ser usado agora.'
        : info == null
        ? 'Buscando o saldo de cashback...'
        : !info.consent
        ? 'O cliente não autorizou o cashback.'
        : 'Cashback: saldo ${formatCents(info.availableCents)} · pode usar até ${formatCents(controller.cashbackUsableCents)} nesta compra';
    return Text(text, key: const Key('cashback-info'), style: const TextStyle(fontWeight: FontWeight.bold));
  }

  /// Volta para o valor, com o que falta selecionado.
  /// Lançado o que quita a venda (no dinheiro, também com troco), finaliza na hora. Com a escolha
  /// entre NFC-e e NF-e, ou cartão/PIX acima do total, fica no botão Finalizar.
  void _afterPayment() {
    final controller = widget.controller;
    final cart = controller.cart;
    final paid = cart.totalCents > 0 && cart.paidCents >= cart.totalCents && !cart.overpaidWithoutCash;
    if (paid && !controller.nfeAvailable && !controller.busy) {
      unawaited(controller.finish());
      return;
    }
    _refocusAmount();
  }

  void _refocusAmount() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.amountFocus.requestFocus();
      selectAllText(_amount);
    });
  }

  /// Conta dividida: de quem é a vez e quanto essa pessoa paga, em destaque, e como cancelar a divisão.
  Widget _splitHeader(BuildContext context, PosController controller, SplitTurn turn) {
    final scheme = Theme.of(context).colorScheme;
    final left = controller.splitLeftIfPaidWith(_method);
    final done = controller.cart.remainingCents == 0;
    return Container(
      key: const Key('split-turn'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      decoration: BoxDecoration(color: scheme.primaryContainer, borderRadius: BorderRadius.circular(PdvShape.panel)),
      child: Row(
        children: [
          const Icon(Icons.call_split),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  done ? 'Todas as ${turn.of} partes pagas' : 'Pessoa ${turn.person} de ${turn.of} — ${formatCents(left)}',
                  key: const Key('split-turn-text'),
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold, color: scheme.onPrimaryContainer),
                ),
                Text('Conta dividida em ${turn.of} partes iguais', style: TextStyle(color: scheme.onPrimaryContainer)),
              ],
            ),
          ),
          IconButton(
            key: const Key('split-cancel'),
            tooltip: 'CANCELAR DIVISÃO',
            onPressed: controller.busy ? null : controller.cancelSplit,
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }

  Widget _authorizationField(bool required) => TextField(
    key: const Key('authorization'),
    controller: _authorization,
    focusNode: _authorizationFocus,
    // A central guarda até 30 caracteres.
    inputFormatters: [LengthLimitingTextInputFormatter(30)],
    decoration: InputDecoration(
      labelText: required ? 'Autorização da maquininha' : 'Autorização da maquininha (opcional)',
    ),
    onSubmitted: _onPixPage ? (_) => _launch() : null,
  );

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final cart = controller.cart;
    final turn = controller.splitTurn;
    // Troco de quem acabou de pagar a parte no dinheiro (conta dividida): sai na hora.
    final splitChange = cart.payments.lastOrNull?.splitChangeCents ?? 0;
    final card =
        _method == PaymentMethod.creditCard ||
        _method == PaymentMethod.debitCard;
    final ready =
        cart.paidCents >= cart.totalCents && !cart.overpaidWithoutCash;
    final forms = controller.paymentForms;
    final asksAuthorization = _form?.asksAuthorization == true;
    final pixPage = _onPixPage;
    // Lançar: destacado e com o brilho na borda enquanto falta pagar; pago tudo, a vez é do Finalizar.
    final launch = GlowBorder(
      active: cart.remainingCents > 0,
      child: FilledButton(
        key: const Key('add-payment'),
        focusNode: _launchFocus,
        onPressed: _launch,
        child: Text(
          pixPage
              ? 'Recebi o Pix, lançar'
              : _asksQrCode
              ? 'Mostrar QR Code'
              : 'Lançar pagamento',
        ),
      ),
    );
    final top = <Widget>[
      SaleHeader(controller: controller, compact: true),
      Row(
        children: [
          Expanded(child: Text('Pagamento', style: Theme.of(context).textTheme.titleLarge)),
          if (_asksQrCode) Text(pixPage ? '2 de 2' : '1 de 2', key: const Key('payment-page')),
        ],
      ),
      Text(
        'Total ${formatCents(cart.totalCents)}',
        style: Theme.of(context).textTheme.titleMedium,
      ),
      if (pixPage && turn != null) Text('Pessoa ${turn.person} de ${turn.of}', key: const Key('pix-split-turn')),
    ];
    final middle = pixPage
        ? <Widget>[
            _pixPanel(context),
            if (asksAuthorization) _authorizationField(true),
            if (_error != null)
              Text(_error!, key: const Key('pix-error'), style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ]
        : <Widget>[
            if (controller.marginBlocked) MarginPanel(controller: controller),
            if (turn != null) _splitHeader(context, controller, turn),
            if (turn == null && controller.canSplit)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('split-open-paying'),
                  onPressed: controller.busy ? null : () => widget.dialog(() => showSplitBillDialog(context, controller)),
                  icon: const Icon(Icons.call_split),
                  label: const Text('Dividir conta (Ctrl+D)'),
                ),
              ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final form in forms)
                  if (_available(PaymentMethod.values.firstWhere((m) => m.code == form.kind), cart))
                    ChoiceChip(
                      key: Key('form-${form.id}'),
                      label: Text(form.name),
                      selected: _form?.id == form.id,
                      onSelected: (_) async {
                        setState(() => _pickForm(form));
                        // O saldo do cashback vem da central na hora (só com internet).
                        if (_method == PaymentMethod.cashback && controller.saleCashback == null) await controller.loadCashback();
                        if (mounted) setState(_fillRemaining);
                      },
                    ),
                if (forms.isEmpty)
                for (final method in PaymentMethod.values)
                  if (_available(method, cart))
                    ChoiceChip(
                      key: Key('method-${method.code}'),
                      label: Text(method.label),
                      selected: _method == method,
                      onSelected: (_) async {
                        setState(() {
                          _method = method;
                          _error = null;
                        });
                        // O saldo do cashback vem da central na hora (só com internet).
                        if (method == PaymentMethod.cashback && controller.saleCashback == null) await controller.loadCashback();
                        if (mounted) setState(_fillRemaining);
                      },
                    ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('coupon'),
                    controller: _coupon,
                    decoration: InputDecoration(labelText: cart.coupon == null ? 'Cupom de desconto' : 'Cupom ${cart.coupon}'),
                    onSubmitted: (_) => _applyCoupon(),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(key: const Key('apply-coupon'), onPressed: _applyCoupon, child: const Text('Aplicar')),
              ],
            ),
            const SizedBox(height: 12),
            if (_method == PaymentMethod.returnCredit) ...[
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('credit-code'),
                      controller: _creditCode,
                      autofocus: true,
                      textCapitalization: TextCapitalization.characters,
                      decoration: const InputDecoration(labelText: 'Documento de devolução (D...)'),
                      onSubmitted: (_) => _findCredit(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    key: const Key('find-credit'),
                    onPressed: controller.busy ? null : _findCredit,
                    child: const Text('Buscar crédito'),
                  ),
                ],
              ),
              if (_credit != null)
                Text(
                  'Crédito ${_credit!.code}: saldo de ${formatCents(_credit!.balanceCents - cart.creditInCart(_credit!.id))}',
                  key: const Key('credit-balance'),
                ),
            ],
            NumberField(
              key: const Key('payment-amount'),
              controller: _amount,
              focusNode: widget.amountFocus,
              decimal: true,
              decoration: InputDecoration(
                labelText: _method == PaymentMethod.cash
                    ? 'Valor recebido (R\$)'
                    : 'Valor (R\$)',
                errorText: _error,
              ),
              onSubmitted: (_) => _launch(),
            ),
            if (_method == PaymentMethod.storeCredit) ..._creditFields(controller),
            if (_method == PaymentMethod.cashback) _cashbackInfo(controller),
            if (_method == PaymentMethod.agreement)
              DropdownButtonFormField<Map<String, dynamic>>(
                key: const Key('agreement'),
                initialValue: _agreement,
                decoration: const InputDecoration(labelText: 'Convênio'),
                items: [
                  for (final agreement
                      in cart.customer?.agreements ??
                          const <Map<String, dynamic>>[])
                    DropdownMenuItem(
                      value: agreement,
                      child: Text(
                        '${agreement['name']} · matrícula ${agreement['registration']}'
                        ' · disponível ${formatCents(controller.agreementAvailableCents(agreement['agreement_id'] as String) ?? 0)}',
                      ),
                    ),
                ],
                onChanged: (value) => setState(() => _agreement = value),
              ),
            if (card)
              TextField(
                key: const Key('card-brand'),
                controller: _brand,
                // Bandeira fixa da forma cadastrada: já vem preenchida e não muda aqui.
                readOnly: _form?.cardBrand != null,
                decoration: const InputDecoration(
                  labelText: 'Bandeira (opcional)',
                ),
              ),
            // No Pix por QR Code a autorização só existe depois de o cliente pagar: fica na página 2.
            if (card || (_method == PaymentMethod.pix && asksAuthorization && !_asksQrCode))
              _authorizationField(asksAuthorization),
            for (final payment in cart.payments)
              ListTile(
                dense: true,
                title: Text(
                  // Conta dividida: de quem é o pagamento.
                  (payment.splitPart == null ? '' : 'Parte ${payment.splitPart} de ${payment.splitOf} · ') +
                  (payment.method == PaymentMethod.storeCredit
                      ? '${payment.label} ${payment.installments?.length ?? 1}x${payment.dependentName == null ? '' : ' · ${payment.dependentName}'}'
                      : payment.returnCode == null
                      ? payment.label
                      : '${payment.label} ${payment.returnCode}'),
                ),
                subtitle:
                    payment.cardBrand == null &&
                        payment.authorizationCode == null &&
                        payment.splitChangeCents == 0
                    ? null
                    : Text(
                        [
                          payment.cardBrand,
                          payment.authorizationCode,
                          if (payment.splitChangeCents > 0)
                            'recebido ${formatCents(payment.receivedCents!)}, troco ${formatCents(payment.splitChangeCents)}',
                        ].whereType<String>().join(' · '),
                      ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(formatCents(payment.amountCents)),
                    IconButton(
                      tooltip: 'TIRAR',
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        controller.removePayment(payment);
                        setState(_fillRemaining);
                      },
                    ),
                  ],
                ),
              ),
          ];
    final bottom = pixPage
        ? <Widget>[
            launch,
            TextButton(
              key: const Key('pix-back'),
              onPressed: _closePixPage,
              child: const Text('Voltar ao pagamento (Esc)'),
            ),
          ]
        : <Widget>[
            Text(
              'Falta: ${formatCents(cart.remainingCents)}',
              key: const Key('remaining'),
            ),
            // Conta dividida: o troco de quem acabou de pagar a parte no dinheiro, em destaque.
            if (splitChange > 0)
              Container(
                key: const Key('split-change-box'),
                margin: const EdgeInsets.only(top: 6),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(color: Colors.black, borderRadius: BorderRadius.circular(PdvShape.panel)),
                child: Text(
                  'Troco da pessoa ${cart.payments.last.splitPart ?? ''}: ${formatCents(splitChange)}',
                  key: const Key('split-change'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w700, fontFeatures: tabularFigures),
                ),
              ),
            if (cart.changeCents > 0)
              Text(
                'Troco: ${formatCents(cart.changeCents)}',
                key: const Key('change'),
                style: Theme.of(context).textTheme.titleLarge
                    ?.copyWith(fontWeight: FontWeight.bold),
              ),
            if (cart.overpaidWithoutCash)
              const Text(
                'Pagamento em cartão ou PIX acima do total. Tire e lance de novo.',
                key: Key('overpaid'),
              ),
            const SizedBox(height: 8),
            launch,
            const SizedBox(height: 8),
            // Cliente PJ com cadastro completo: o operador escolhe entre NFC-e e NF-e (A4).
            if (controller.nfeAvailable) ...[
              SegmentedButton<String>(
                key: const Key('fiscal-model'),
                segments: const [
                  ButtonSegment(value: '65', label: Text('NFC-e (cupom)')),
                  ButtonSegment(value: '55', label: Text('NF-e (A4)')),
                ],
                selected: {cart.fiscalModel},
                onSelectionChanged: controller.busy ? null : (value) => controller.setFiscalModel(value.first),
              ),
              if (cart.fiscalModel == '55')
                const Text(
                  'A NF-e precisa de internet: sem a Sefaz, a venda continua aberta.',
                  key: Key('fiscal-model-hint'),
                ),
              const SizedBox(height: 8),
            ],
            FilledButton(
              key: const Key('finish'),
              onPressed: ready && !controller.busy ? controller.finish : null,
              child: Text(
                controller.busy
                    ? (cart.fiscalModel == '55' ? 'Enviando a NF-e...' : 'Gravando...')
                    : (cart.fiscalModel == '55' ? 'Finalizar com NF-e' : 'Finalizar venda'),
              ),
            ),
            TextButton(
              onPressed: controller.backToItems,
              child: const Text('Voltar aos itens (Esc)'),
            ),
            TextButton.icon(
              key: const Key('discard-cart-paying'),
              onPressed: controller.busy ? null : () => widget.dialog(() => showDiscardCartDialog(context, controller)),
              icon: const Icon(Icons.remove_shopping_cart),
              label: Text(controller.discardLabel),
            ),
          ];
    Widget block(List<Widget> children) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
    final panel = Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        // Os botões ficam sempre à vista: só o meio rola quando os campos passam da altura da tela.
        // Janela baixa demais para isso: rola tudo.
        child: LayoutBuilder(
          builder: (context, constraints) {
            if (!constraints.hasBoundedHeight || constraints.maxHeight < 440) {
              return SingleChildScrollView(child: block([...top, ...middle, const Divider(), const SizedBox(height: 8), ...bottom]));
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ...top,
                Flexible(
                  child: SingleChildScrollView(key: ValueKey('payment-page-$pixPage'), padding: const EdgeInsets.symmetric(vertical: 4), child: block(middle)),
                ),
                const Divider(),
                const SizedBox(height: 8),
                ...bottom,
              ],
            );
          },
        ),
      ),
    );
    // Na página do QR Code, o Esc volta ao valor; na do valor, aos itens.
    return CallbackShortcuts(
      bindings: {if (pixPage) const SingleActivator(LogicalKeyboardKey.escape): _closePixPage},
      child: panel,
    );
  }
}

/// Escolha da impressora do comprovante: térmica (ESC/POS) pela fila do Windows ou PDF, e a largura
/// da bobina da térmica (48 ou 42 colunas).
Future<({String printer, int columns})?> choosePrinter(
  BuildContext context, {
  required List<String> printers,
  required String? current,
  int columns = 48,
  String? shared,
  bool share = false,
}) {
  var chosen = receiptWidthChoices.contains(columns) ? columns : 48;
  return showDialog<({String printer, int columns})>(
    context: context,
    routeSettings: const RouteSettings(name: 'impressora'),
    builder: (context) => PdvWindow(
      size: PdvWindowSize.compact,
      title: 'Impressora do comprovante',
      content: StatefulBuilder(
        builder: (context, setState) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              key: const Key('printer-pdf'),
              autofocus: true,
              onTap: () => Navigator.pop(context, (printer: 'pdf', columns: chosen)),
              title: Text('Salvar em PDF${current == null || current == 'pdf' ? ' (em uso)' : ''}'),
            ),
            for (final name in printers)
              ListTile(
                onTap: () => Navigator.pop(context, (printer: 'escpos:$name', columns: chosen)),
                title: Text('$name (térmica ESC/POS)${current == 'escpos:$name' ? ' (em uso)' : ''}'),
              ),
            if (printers.isEmpty) const Text('Nenhuma impressora instalada no Windows.'),
            if (share)
            ListTile(
              key: const Key('printer-share'),
              onTap: () => Navigator.pop(context, (printer: 'share', columns: chosen)),
              title: Text(
                shared == null
                    ? 'Servidor de impressão da loja (Suri Impressão)'
                    : 'Servidor de impressão da loja: $shared${current == 'share' ? ' (em uso)' : ''}',
              ),
            ),
            ...[
              const Divider(),
              const Text('Largura do papel da térmica'),
              const SizedBox(height: 8),
              SegmentedButton<int>(
                key: const Key('printer-columns'),
                segments: const [
                  ButtonSegment(value: 48, label: Text('48 colunas (padrão)')),
                  ButtonSegment(value: 42, label: Text('42 colunas')),
                ],
                selected: {chosen},
                onSelectionChanged: (value) => setState(() => chosen = value.first),
              ),
              const SizedBox(height: 8),
              const Text('Se o comprovante sair com as linhas quebradas, escolha 42 colunas e depois a impressora.'),
            ],
          ],
        ),
      ),
    ),
  );
}

/// Cliente da venda no fechamento, em bloco: o nome numa linha; embaixo os dados curtos (código,
/// curva e documento), o crediário e o convênio, cada um numa linha só, abreviados quando não
/// cabem (o texto inteiro aparece ao parar o mouse); os atalhos ficam na última linha.
class _CustomerBlock extends StatelessWidget {
  const _CustomerBlock({required this.controller, required this.customer, required this.dialog});

  final PosController controller;
  final SaleCustomer customer;
  final void Function(Future<void> Function() open) dialog;

  /// Uma linha que termina em "…" quando não cabe, com o texto inteiro no tooltip.
  static Widget _line(String text, {Key? key, TextStyle? style}) => Tooltip(
    message: text,
    waitDuration: const Duration(milliseconds: 500),
    child: Text(text, key: key, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
  );

  @override
  Widget build(BuildContext context) {
    const soft = TextStyle(fontSize: 12, color: PdvColors.inkSoft);
    final credit = customer.credit;
    final summary = credit == null ? null : controller.saleCredit;
    final creditText = credit == null
        ? null
        : credit.blocked
            ? 'Crediário bloqueado'
            : [
                'Créd.: disp. ${formatCents(summary?.availableCents ?? credit.limitCents)}',
                if ((summary?.totalOpenCents ?? 0) > 0) 'aberto ${formatCents(summary!.totalOpenCents)}',
                if ((summary?.overdueDays ?? 0) > 0) 'atraso ${summary!.overdueDays} d',
              ].join(' · ');
    final agreements = customer.agreements.map((a) => '${a['name']}').join(', ');
    final busy = controller.customers == null;
    return Container(
      key: const Key('customer-name'),
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 4),
      decoration: BoxDecoration(
        color: PdvColors.surface,
        borderRadius: BorderRadius.circular(PdvShape.field),
        border: Border.all(color: PdvColors.line),
        boxShadow: PdvShape.shadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 2,
        children: [
          Row(
            spacing: 8,
            children: [
              const Icon(Icons.person, size: 20, color: PdvColors.inkSoft),
              Expanded(child: _line(customer.name, style: const TextStyle(fontWeight: FontWeight.w700))),
            ],
          ),
          _line(
            [
              'Cód. ${customer.code}',
              if (customer.abcCurve != null) 'Curva ${customer.abcCurve}',
              ?customer.documentMasked,
            ].join(' · '),
            key: const Key('customer-facts'),
            style: soft,
          ),
          if (creditText != null)
            _line(
              creditText,
              key: const Key('customer-credit'),
              style: soft.copyWith(color: credit!.blocked || (summary?.overdueDays ?? 0) > 0 ? PdvColors.attention : null),
            ),
          if (agreements.isNotEmpty) _line('Conv.: $agreements', key: const Key('customer-agreements'), style: soft),
          IconButtonTheme(
            data: IconButtonThemeData(
              style: IconButton.styleFrom(
                minimumSize: const Size(34, 34),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                IconButton(
                  key: const Key('customer-history-open'),
                  tooltip: 'HISTÓRICO DE COMPRAS',
                  icon: const Icon(Icons.receipt_long, size: 20),
                  onPressed: busy ? null : () => dialog(() => showCustomerHistoryDialog(context, controller)),
                ),
                IconButton(
                  key: const Key('customer-edit-open'),
                  tooltip: 'EDITAR CADASTRO',
                  icon: const Icon(Icons.edit_outlined, size: 20),
                  onPressed: busy ? null : () => dialog(() => showCustomerEditDialog(context, controller, customerId: customer.id)),
                ),
                IconButton(
                  key: const Key('customer-contacts-open'),
                  tooltip: 'ENDEREÇOS E TELEFONES',
                  icon: const Icon(Icons.home_work_outlined, size: 20),
                  onPressed: busy
                      ? null
                      : () => dialog(() => showCustomerContactsDialog(context, controller, customerId: customer.id, name: customer.name)),
                ),
                IconButton(
                  tooltip: 'TIRAR O CLIENTE',
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: controller.clearCustomer,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
