import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

/// Carta simples em A4 (título e texto, com as quebras de linha do texto). Usada no pedido de carta
/// de correção ao fornecedor, montado pela retaguarda.
Future<Uint8List> buildLetterPdf(String title, String text) async {
  final regular = pw.Font.helvetica();
  final bold = pw.Font.helveticaBold();
  final document = pw.Document(title: _safe(title), author: 'FarmaERP');
  document.addPage(pw.MultiPage(
    pageFormat: PdfPageFormat.a4,
    margin: const pw.EdgeInsets.all(20 * PdfPageFormat.mm),
    footer: (context) => pw.Align(
      alignment: pw.Alignment.centerRight,
      child: pw.Text('Folha ${context.pageNumber}/${context.pagesCount}', style: pw.TextStyle(font: regular, fontSize: 7)),
    ),
    build: (context) => [
      pw.Text(_safe(title), style: pw.TextStyle(font: bold, fontSize: 14)),
      pw.SizedBox(height: 14),
      for (final paragraph in text.split('\n'))
        pw.Padding(
          padding: const pw.EdgeInsets.only(bottom: 4),
          child: pw.Text(_safe(paragraph), style: pw.TextStyle(font: regular, fontSize: 10, lineSpacing: 2)),
        ),
    ],
  ));
  return document.save();
}

/// A fonte padrão do PDF (WinAnsi) não tem todos os sinais; troca os que faltam.
String _safe(String text) => text.replaceAll('·', '-').replaceAll('–', '-').replaceAll('—', '-').replaceAll(RegExp(r'[^\u0000-ÿ€]'), '?');
