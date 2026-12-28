import 'dart:math' as math;

import '../local/local_database.dart';
import 'money.dart';

/// Item da separação: o que o cliente pediu ([orderedMilli]), o que a loja vai mandar
/// ([quantityMilli]; zero tira o item) e quanto já foi conferido pela leitura.
class SeparationLine {
  SeparationLine({
    required this.productId,
    required this.name,
    required this.orderedMilli,
    required this.quantityMilli,
    this.code,
    this.checkedMilli = 0,
    this.byWeight = false,
  });

  /// Vendido por peso: quem separa pesa e digita o peso.
  final bool byWeight;

  final String productId;
  final String name;
  final int? code;
  final int orderedMilli;
  int quantityMilli;
  int checkedMilli;

  /// Entrou na separação (lido fora do pedido).
  bool get added => orderedMilli == 0;
  bool get removed => quantityMilli == 0;
  int get uncheckedMilli => math.max(0, quantityMilli - checkedMilli);
  bool get changed => quantityMilli != orderedMilli;
}

/// O trabalho da separação de um pedido no PDV: a conferência pela leitura (como no caixa), a
/// quantidade digitada, o reinício e a mudança de quantidade. Fica no terminal até concluir: a
/// conclusão leva os itens, o que foi registrado e, sem conferir tudo, quem liberou.
class SeparationWork {
  SeparationWork({required this.prepaid, required this.clock});

  /// Monta a partir do detalhe da central (itens do pedido, somados por produto).
  factory SeparationWork.fromDetail(Map<String, dynamic> detail, {required DateTime Function() clock, bool Function(String productId)? byWeight}) {
    final work = SeparationWork(prepaid: detail['prepaid'] == true, clock: clock);
    for (final item in (detail['items'] as List? ?? const []).cast<Map<String, dynamic>>()) {
      final id = item['product_id'] as String;
      final milli = ((item['quantity'] as num) * 1000).round();
      final same = work.lines.where((line) => line.productId == id).firstOrNull;
      if (same != null) {
        work.lines[work.lines.indexOf(same)] = SeparationLine(
          productId: id, name: same.name, code: same.code, orderedMilli: same.orderedMilli + milli, quantityMilli: same.quantityMilli + milli,
          byWeight: same.byWeight,
        );
        continue;
      }
      work.lines.add(SeparationLine(
        productId: id,
        name: '${item['name'] ?? ''}',
        code: (item['product_code'] as num?)?.toInt(),
        orderedMilli: milli,
        quantityMilli: milli,
        byWeight: byWeight?.call(id) ?? false,
      ));
    }
    return work;
  }

  final bool prepaid;
  final DateTime Function() clock;
  final lines = <SeparationLine>[];
  final events = <Map<String, Object?>>[];

  /// O que aconteceu na última leitura (para mostrar ao operador).
  String? info;

  Map<String, Object?> _event(String kind, {String? productId, int? quantityMilli}) => {
    'kind': kind,
    'product_id': ?productId,
    'quantity': ?(quantityMilli == null ? null : (quantityMilli / 1000).toStringAsFixed(3)),
    'at': clock().toUtc().toIso8601String(),
  };

  /// Leitura do código ([reads] vezes; o código de caixa vale a fração dele). Devolve o código do
  /// erro, ou null. Produto do pedido conta como conferido; a mais só avisa; fora do pedido entra
  /// (menos em pedido já pago).
  String? read(SaleProduct product, int reads, {bool typed = false}) {
    if (reads <= 0) return 'FA975';
    final step = reads * (product.barcodeFractionMilli ?? 1000);
    final line = lines.where((l) => l.productId == product.id).firstOrNull;
    if (line == null) {
      if (prepaid) return 'FA717';
      lines.add(SeparationLine(productId: product.id, name: product.name, code: product.code, orderedMilli: 0, quantityMilli: step, checkedMilli: step));
      events.add(_event('added', productId: product.id, quantityMilli: step));
      info = 'Entrou no pedido: ${product.name} (${formatMilli(step)}).';
      return null;
    }
    if (line.uncheckedMilli == 0) return 'FA712';
    if (step > line.uncheckedMilli) return 'FA713';
    line.checkedMilli += step;
    if (typed) events.add(_event('quantity', productId: product.id, quantityMilli: step));
    info = 'Conferido: ${line.name} (${formatMilli(math.min(line.checkedMilli, line.quantityMilli))} de ${formatMilli(line.quantityMilli)}).';
    return null;
  }

  /// Produto por peso pesado por quem separa: o peso é o que vai do item, e ele já fica conferido.
  String? weigh(SaleProduct product, int milli) {
    final line = lines.where((l) => l.productId == product.id).firstOrNull;
    if (line == null) {
      if (prepaid) return 'FA717';
      lines.add(SeparationLine(productId: product.id, name: product.name, code: product.code, orderedMilli: 0, quantityMilli: milli, checkedMilli: milli, byWeight: true));
      events.add(_event('added', productId: product.id, quantityMilli: milli));
      info = 'Entrou no pedido: ${product.name} (${formatWeight(milli)}).';
      return null;
    }
    final error = setQuantity(line, milli);
    if (error != null) return error;
    line.checkedMilli = milli;
    events.add(_event('quantity', productId: product.id, quantityMilli: milli));
    info = 'Conferido: ${line.name} (${formatWeight(milli)}).';
    return null;
  }

  /// Muda quanto vai do item (zero tira). Pedido já pago: só diminuir. O conferido acompanha.
  String? setQuantity(SeparationLine line, int milli) {
    if (milli < 0 || milli > 100000000) return 'FA975';
    if (prepaid && milli > line.orderedMilli) return 'FA717';
    line.quantityMilli = milli;
    if (line.checkedMilli > milli) line.checkedMilli = milli;
    if (line.added && milli == 0) lines.remove(line);
    return null;
  }

  /// Tudo volta a conferir.
  void reset() {
    for (final line in lines) {
      line.checkedMilli = 0;
    }
    events.add(_event('reset'));
    info = 'Conferência reiniciada: passe de novo os itens.';
  }

  List<SeparationLine> get kept => [for (final line in lines) if (!line.removed) line];
  bool get complete => kept.every((line) => line.uncheckedMilli == 0);
  bool get changed => lines.any((line) => line.changed);
  ({int checked, int expected}) get progress => kept.fold(
    (checked: 0, expected: 0),
    (sum, line) => line.byWeight
        // Por peso, o item conta um.
        ? (checked: sum.checked + (line.uncheckedMilli == 0 ? 1000 : 0), expected: sum.expected + 1000)
        : (checked: sum.checked + math.min(line.checkedMilli, line.quantityMilli), expected: sum.expected + line.quantityMilli),
  );

  /// O corpo da conclusão (a API acrescenta quem está no terminal).
  Map<String, Object?> payload({String? releaseUserId}) => {
    'items': [
      for (final line in kept) {'product_id': line.productId, 'quantity': (line.quantityMilli / 1000).toStringAsFixed(3)},
    ],
    'complete': complete,
    'events': events,
    'releaseUserId': ?releaseUserId,
  };
}
