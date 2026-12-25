import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/services.dart';

import '../core/error_display.dart';
import '../local/local_database.dart' show CustomerSummary;
import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import 'pos_controller.dart';
import 'receipt.dart' show formatInvoiceDocument;

/// CPF ou CNPJ na nota (programas estaduais de cidadania fiscal, como o Nota Paraná: a loja oferece
/// e o consumidor escolhe). [asking]: aberta sozinha no pagamento; Enter vazio ou Esc seguem sem.
Future<void> showInvoiceDocumentDialog(BuildContext context, PosController controller, {bool asking = false}) =>
    showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'cpf-na-nota'), builder: (_) => InvoiceDocumentDialog(controller: controller, asking: asking));

/// Botão da venda: mostra o documento que vai na nota e abre a janela (F1).
class InvoiceDocumentButton extends StatelessWidget {
  const InvoiceDocumentButton({super.key, required this.controller, required this.onOpen});

  final PosController controller;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final document = controller.cart.invoiceDocument;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: OutlinedButton.icon(
        key: const Key('invoice-document'),
        onPressed: onOpen,
        icon: const Icon(Icons.receipt_long),
        label: Text(document == null ? 'CPF na nota (F1)' : 'Na nota: ${formatInvoiceDocument(document)} (F1)'),
      ),
    );
  }
}

class InvoiceDocumentDialog extends StatefulWidget {
  const InvoiceDocumentDialog({super.key, required this.controller, this.asking = false});

  final PosController controller;
  final bool asking;

  @override
  State<InvoiceDocumentDialog> createState() => _InvoiceDocumentDialogState();
}

class _InvoiceDocumentDialogState extends State<InvoiceDocumentDialog> {
  late final _document = TextEditingController(text: widget.controller.cart.invoiceDocument ?? '');
  final _focus = FocusNode();
  ErrorDisplay? _error;
  bool _searching = false;

  /// Respondendo por aqui: a mudança na venda é desta janela, não do tablet.
  bool _answering = false;

  /// Cliente cadastrado com o documento digitado: o operador pode identificá-lo na venda.
  CustomerSummary? _found;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChange);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChange);
    _document.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// O cliente respondeu no tablet (ou a venda acabou): a pergunta fecha sozinha.
  void _onChange() {
    if (!mounted || _answering) return;
    final cart = widget.controller.cart;
    if ((widget.asking && cart.invoiceDocumentAsked) || cart.isEmpty) Navigator.of(context).pop();
  }

  Future<void> _save() async {
    final text = _document.text.trim();
    if (text.isEmpty) return _withoutDocument();
    final controller = widget.controller;
    _answering = true;
    final code = controller.setInvoiceDocument(text);
    if (code != null) {
      _answering = false;
      setState(() => _error = ErrorDisplay.fromCode(code));
      _focus.requestFocus();
      return;
    }
    // Com cadastro, oferece identificar o cliente (crediário, convênio, descontos).
    final service = controller.customers;
    final document = controller.cart.invoiceDocument!;
    if (controller.cart.customer == null && service != null && !controller.cart.locked) {
      setState(() => _searching = true);
      try {
        final found = await service.search(document);
        if (!mounted) return;
        if (found.customers.length == 1) {
          setState(() {
            _searching = false;
            _found = found.customers.single;
          });
          return;
        }
      } catch (_) {
        // Sem a busca, fica só a nota.
      }
    }
    if (mounted) Navigator.of(context).pop();
  }

  void _withoutDocument() {
    final controller = widget.controller;
    _answering = true;
    if (widget.asking) {
      controller.skipInvoiceDocument();
    } else {
      controller.setInvoiceDocument(null);
    }
    Navigator.of(context).pop();
  }

  Future<void> _identify(CustomerSummary customer) async {
    await widget.controller.selectCustomer(customer.id);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final found = _found;
    if (found != null) {
      return PdvWindow(
        size: PdvWindowSize.compact,
        title: 'Cliente cadastrado',
        content: Text('${found.name}${found.documentMasked == null ? '' : ' · ${found.documentMasked}'}. Identificar na venda?'),
        actions: [
          TextButton(key: const Key('invoice-document-only'), onPressed: () => Navigator.of(context).pop(), child: const Text('Só na nota')),
          FilledButton(
            key: const Key('invoice-document-identify'),
            autofocus: true,
            onPressed: () => _identify(found),
            child: const Text('Identificar'),
          ),
        ],
      );
    }
    final error = _error;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _withoutDocument},
      child: PdvWindow(
        size: PdvWindowSize.compact,
        title: 'CPF na nota',
        onClose: _withoutDocument,
        content: SizedBox(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(widget.asking ? 'O cliente quer CPF ou CNPJ na nota? Pergunte a ele.' : 'CPF ou CNPJ que o cliente pediu na nota.'),
              // O rótulo do campo sobe para a borda: sem este espaço ele encosta no texto.
              const SizedBox(height: 20),
              TextField(
                key: const Key('invoice-document-field'),
                controller: _document,
                focusNode: _focus,
                autofocus: true,
                enabled: !_searching,
                maxLength: 18,
                decoration: const InputDecoration(labelText: 'CPF ou CNPJ', counterText: ''),
                inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9A-Za-z./-]'))],
                onSubmitted: (_) => _save(),
              ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text('${error.message} ${error.action}', key: const Key('invoice-document-error')),
                ),
              if (_searching) const Padding(padding: EdgeInsets.only(top: 12), child: Text('Procurando o cadastro…')),
            ],
          ),
        ),
        actions: [
          TextButton(key: const Key('invoice-document-none'), onPressed: _searching ? null : _withoutDocument, child: const Text('Sem CPF')),
          FilledButton(key: const Key('invoice-document-save'), onPressed: _searching ? null : _save, child: const Text('Colocar na nota')),
        ],
      ),
    );
  }
}
