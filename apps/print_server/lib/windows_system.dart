import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:print_share/print_share.dart';
import 'package:print_share/windows.dart';
import 'package:win32/win32.dart';

/// Tudo o que o app pede ao Windows. Separado para os testes trocarem por uma versão falsa.
abstract class SystemBridge {
  /// Impressoras instaladas (fila de impressão do Windows).
  List<String> installedPrinters();

  /// Comandos da bobina direto na fila da impressora (tipo RAW). Devolve o trabalho para acompanhar.
  Future<QueueJob?> printRaw(String printer, Uint8List data, String documentName);

  /// PDF na impressora escolhida, pelo programa de PDF do Windows.
  Future<void> printPdf(String printer, Uint8List pdf, String documentName);

  /// Protege o texto para só este usuário do Windows ler (DPAPI).
  String protect(String text);

  String unprotect(String text);

  bool get startsWithWindows;

  set startsWithWindows(bool value);
}

const _runKey = r'Software\Microsoft\Windows\CurrentVersion\Run';
const _runValue = 'Suri Impressao';

/// DPAPI sem janela (CRYPTPROTECT_UI_FORBIDDEN).
const _noPrompt = 0x1;

class WindowsSystem implements SystemBridge {
  WindowsSystem(this.spoolDirectory);

  /// Pasta dos PDFs de passagem (apagados depois de um tempo).
  final Directory spoolDirectory;

  @override
  List<String> installedPrinters() {
    if (!Platform.isWindows) return const [];
    return using((arena) {
      final needed = arena<Uint32>();
      final returned = arena<Uint32>();
      const flags = PRINTER_ENUM_LOCAL | PRINTER_ENUM_CONNECTIONS;
      EnumPrinters(flags, null, 4, null, 0, needed, returned);
      if (needed.value == 0) return const <String>[];
      final buffer = arena<Uint8>(needed.value);
      if (!EnumPrinters(flags, null, 4, buffer, needed.value, needed, returned).value) return const <String>[];
      final infos = buffer.cast<PRINTER_INFO_4>();
      return [for (var i = 0; i < returned.value; i += 1) (infos + i).ref.pPrinterName.toDartString()];
    });
  }

  @override
  Future<QueueJob?> printRaw(String printer, Uint8List data, String documentName) async {
    final id = using((arena) {
      final handlePointer = arena<Pointer>();
      if (!OpenPrinter(printer.toPcwstr(allocator: arena), handlePointer, null).value) {
        throw const PrintFailure('Impressora não encontrada no Windows.');
      }
      final handle = PRINTER_HANDLE(handlePointer.value);
      try {
        final info = arena<DOC_INFO_1>();
        info.ref
          ..pDocName = PWSTR(documentName.toNativeUtf16(allocator: arena))
          ..pOutputFile = PWSTR(nullptr)
          ..pDatatype = PWSTR('RAW'.toNativeUtf16(allocator: arena));
        final job = StartDocPrinter(handle, 1, info);
        if (job == 0) throw const PrintFailure('A fila da impressora não aceitou o trabalho.');
        try {
          if (!StartPagePrinter(handle)) throw const PrintFailure('A fila da impressora não aceitou o trabalho.');
          final bytes = arena<Uint8>(data.length);
          bytes.asTypedList(data.length).setAll(0, data);
          final written = arena<Uint32>();
          if (!WritePrinter(handle, bytes, data.length, written) || written.value != data.length) {
            throw const PrintFailure('A impressora não recebeu o trabalho inteiro.');
          }
          EndPagePrinter(handle);
          return job;
        } finally {
          EndDocPrinter(handle);
        }
      } finally {
        ClosePrinter(handle);
      }
    });
    return WindowsQueueJob(printer, id);
  }

  @override
  Future<void> printPdf(String printer, Uint8List pdf, String documentName) async {
    await spoolDirectory.create(recursive: true);
    // PDFs de passagem com mais de um dia saem da pasta.
    final yesterday = DateTime.now().subtract(const Duration(days: 1));
    for (final old in spoolDirectory.listSync().whereType<File>()) {
      if (old.statSync().modified.isBefore(yesterday)) old.deleteSync();
    }
    final safe = documentName.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final file = File('${spoolDirectory.path}${Platform.pathSeparator}$safe-${DateTime.now().millisecondsSinceEpoch}.pdf');
    await file.writeAsBytes(pdf, flush: true);
    // Verbo "printto" do ShellExecute: imprime na impressora indicada com o programa de PDF instalado.
    final ok = using((arena) {
      final result = ShellExecute(
        null,
        'printto'.toPcwstr(allocator: arena),
        file.path.toPcwstr(allocator: arena),
        '"$printer"'.toPcwstr(allocator: arena),
        null,
        SW_HIDE,
      );
      return result.address > 32;
    });
    if (!ok) throw const PrintFailure('Este computador não tem programa para imprimir PDF.');
  }

  @override
  String protect(String text) => base64Encode(_dpapi(utf8.encode(text), protect: true));

  @override
  String unprotect(String text) => utf8.decode(_dpapi(base64Decode(text), protect: false));

  static Uint8List _dpapi(List<int> data, {required bool protect}) => using((arena) {
    final input = arena<CRYPT_INTEGER_BLOB>();
    final buffer = arena<Uint8>(data.isEmpty ? 1 : data.length);
    buffer.asTypedList(data.length).setAll(0, data);
    input.ref
      ..cbData = data.length
      ..pbData = buffer;
    final output = arena<CRYPT_INTEGER_BLOB>();
    final ok = protect
        ? CryptProtectData(input, null, null, null, _noPrompt, output).value
        : CryptUnprotectData(input, null, null, null, _noPrompt, output).value;
    if (!ok) throw StateError('DPAPI');
    try {
      return Uint8List.fromList(output.ref.pbData.asTypedList(output.ref.cbData));
    } finally {
      LocalFree(HLOCAL(output.ref.pbData));
    }
  });

  @override
  bool get startsWithWindows => using((arena) {
    final size = arena<Uint32>()..value = 0;
    final result = RegGetValue(
      HKEY_CURRENT_USER,
      _runKey.toPcwstr(allocator: arena),
      _runValue.toPcwstr(allocator: arena),
      RRF_RT_REG_SZ,
      null,
      null,
      size,
    );
    return result == ERROR_SUCCESS;
  });

  @override
  set startsWithWindows(bool value) => using((arena) {
    if (value) {
      // Abre minimizado na entrada do Windows.
      final command = '"${Platform.resolvedExecutable}" --minimizado';
      final data = command.toNativeUtf16(allocator: arena);
      RegSetKeyValue(
        HKEY_CURRENT_USER,
        _runKey.toPcwstr(allocator: arena),
        _runValue.toPcwstr(allocator: arena),
        REG_SZ,
        data,
        (command.length + 1) * 2,
      );
    } else {
      RegDeleteKeyValue(HKEY_CURRENT_USER, _runKey.toPcwstr(allocator: arena), _runValue.toPcwstr(allocator: arena));
    }
  });
}
