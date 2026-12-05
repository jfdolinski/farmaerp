import 'dart:io';

import 'package:flutter/material.dart';

import '../face/face_service.dart';
import '../local/local_database.dart';
import '../terminal/terminal_controller.dart';
import '../terminal/terminal_screen.dart';
import '../ui/login_image.dart';
import '../display/customer_bar.dart';
import '../display/display_dialog.dart';
import '../display/display_server.dart';
import 'display_settings.dart';
import 'pos_controller.dart';
import 'pos_screen.dart';
import 'receipt.dart';
import 'windows_printer.dart';

/// Configuração da impressora guardada no banco local: `pdf` ou `escpos:` + o nome da impressora no Windows.
const printerSetting = 'printer';

/// Largura da bobina da térmica guardada no banco local: `48` (padrão) ou `42` colunas.
const printerColumnsSetting = 'printer_columns';

/// Colunas da térmica deste terminal (48 quando nada foi escolhido).
int configuredPrinterColumns(LocalDatabase database) => int.tryParse(database.setting(printerColumnsSetting) ?? '') ?? 48;

/// Deixa o comprovante na largura da impressora deste terminal. O PDF usa sempre 48 colunas.
void applyReceiptWidth(LocalDatabase database) {
  final thermal = database.setting(printerSetting)?.startsWith('escpos:') ?? false;
  setReceiptWidth(thermal ? configuredPrinterColumns(database) : 48);
}

/// Impressora configurada neste terminal. Sem configuração, o comprovante vai para PDF.
ReceiptPrinter configuredPrinter(LocalDatabase database, Directory pdfDirectory) {
  final value = database.setting(printerSetting);
  if (value != null && value.startsWith('escpos:')) return WindowsEscPosPrinter(value.substring('escpos:'.length));
  return PdfReceiptPrinter(pdfDirectory);
}

/// Tela inicial: o caixa abre quando o terminal está aprovado e a carga inicial terminou. Antes
/// disso (ou se o terminal for bloqueado), fica a tela do terminal.
class PdvHome extends StatelessWidget {
  const PdvHome({
    super.key,
    required this.terminal,
    required this.pos,
    required this.database,
    this.listPrinters = windowsPrinters,
    this.display,
    this.appVersion,
    this.face,
    this.loginImage,
    this.customerDisplay,
  });

  final TerminalController terminal;
  final PosController pos;
  final LocalDatabase database;
  final DisplaySettings? display;
  final String? appVersion;
  final List<String> Function() listPrinters;

  /// Rosto (só no Windows por enquanto).
  final FaceService? face;

  /// Imagem da tela de entrada guardada no caixa.
  final LoginImageStore? loginImage;

  /// Tela do cliente (tablet na rede da loja).
  final DisplayServer? customerDisplay;

  @override
  Widget build(BuildContext context) {
    final sync = terminal.sync;
    return ListenableBuilder(
      listenable: Listenable.merge([terminal, ?sync]),
      builder: (context, _) {
        final ready = terminal.phase == TerminalPhase.ready && (sync?.initialLoadDone ?? false);
        if (!ready) return TerminalScreen(controller: terminal);
        final tablet = customerDisplay;
        final screen = PosScreen(
          controller: pos,
          online: terminal.online,
          appVersion: appVersion,
          face: face,
          loginImage: loginImage,
          onDisplaySettings: display == null ? null : () => showDisplaySettings(context, display!),
          onCustomerDisplay: customerDisplay == null ? null : () => showCustomerDisplaySettings(context, pos, customerDisplay!),
          onPrinterSettings: () async {
            final choice = await choosePrinter(
              context,
              printers: listPrinters(),
              current: database.setting(printerSetting),
              columns: configuredPrinterColumns(database),
            );
            if (choice == null) return;
            database.setSetting(printerSetting, choice.printer);
            database.setSetting(printerColumnsSetting, '${choice.columns}');
            applyReceiptWidth(database);
          },
        );
        if (tablet == null) return screen;
        return Column(children: [CustomerBar(controller: pos, server: tablet), Expanded(child: screen)]);
      },
    );
  }
}
