import 'dart:convert';
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

/// Página de teste da térmica: inicia, escreve três linhas (sem acento, para qualquer página de
/// código) e corta o papel.
Uint8List thermalTestPage(String printer, String computer, DateTime at) {
  String two(int value) => value.toString().padLeft(2, '0');
  final when = '${two(at.day)}/${two(at.month)}/${at.year} ${two(at.hour)}:${two(at.minute)}';
  String ascii(String text) => String.fromCharCodes(text.codeUnits.map((c) => c < 0x80 ? c : 0x3F));
  return Uint8List.fromList([
    0x1B, 0x40, // ESC @: reinicia
    0x1B, 0x61, 1, // centraliza
    0x1B, 0x45, 1, // negrito
    ...latin1.encode('SURI IMPRESSAO\n'),
    0x1B, 0x45, 0,
    ...latin1.encode('Teste de impressao\n'),
    ...latin1.encode('${ascii(printer)}\n'),
    ...latin1.encode('${ascii(computer)} - $when\n'),
    0x1B, 0x64, 4, // avança 4 linhas
    0x1D, 0x56, 0x42, 0x00, // corte parcial
  ]);
}

/// Página de teste da A4.
Future<Uint8List> a4TestPage(String printer, String computer, DateTime at) {
  final document = pw.Document(title: 'Teste do Suri Impressão');
  document.addPage(pw.Page(
    pageFormat: PdfPageFormat.a4,
    build: (context) => pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Text('Suri Impressão', style: pw.TextStyle(fontSize: 24, fontWeight: pw.FontWeight.bold)),
        pw.SizedBox(height: 12),
        pw.Text('Teste de impressão'),
        pw.Text('Impressora: $printer'),
        pw.Text('Computador: $computer'),
        pw.Text('Em: $at'),
      ],
    ),
  ));
  return document.save();
}
