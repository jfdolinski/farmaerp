/// Códigos especiais lidos no campo da venda (os do cupom de conferência), além do produto:
///   * `V42`: o vendedor de código 42;
///   * `C11144477735` (ou `C` + CNPJ de 14 caracteres): o CPF/CNPJ na nota;
///   * `K1234567890`: o cupom de desconto impresso (K e 10 números);
///   * `3*7891234567890`: o produto com a quantidade 3 numa leitura só (vale para o código de barras,
///     o código do lote 29… e o código interno). Quantidade fracionada com vírgula ou ponto: `0,5*123`.
/// Letras maiúsculas ou minúsculas valem (leitor com Caps Lock).
sealed class ScanCode {
  const ScanCode();
}

/// Vendedor pelo código.
final class SellerScan extends ScanCode {
  const SellerScan(this.code);
  final int code;
}

/// CPF (11 dígitos) ou CNPJ (14 caracteres, pode ter letras) na nota, sem pontuação.
final class InvoiceDocumentScan extends ScanCode {
  const InvoiceDocumentScan(this.document);
  final String document;
}

/// Cupom de desconto impresso.
final class CouponScan extends ScanCode {
  const CouponScan(this.code);
  final String code;
}

/// Produto com a quantidade (em milésimos; zero quando a quantidade lida não vale).
final class QuantityScan extends ScanCode {
  const QuantityScan(this.quantityMilli, this.code);
  final int quantityMilli;
  final String code;
}

final _seller = RegExp(r'^[Vv](\d{1,9})$');
final _document = RegExp(r'^[Cc](\d{11}|[0-9A-Za-z]{12}\d{2})$');
final _coupon = RegExp(r'^[Kk]\d{10}$');
final _quantity = RegExp(r'^(\d{1,5})(?:[.,](\d{1,3}))?\*(\d{1,30})$');

/// Reconhece o código especial; null quando é um código de produto comum ou um nome.
ScanCode? parseScanCode(String text) {
  final value = text.trim();
  if (_seller.firstMatch(value) case final match?) return SellerScan(int.parse(match[1]!));
  if (_document.firstMatch(value) case final match?) return InvoiceDocumentScan(match[1]!.toUpperCase());
  if (_coupon.hasMatch(value)) return CouponScan(value.toUpperCase());
  if (_quantity.firstMatch(value) case final match?) {
    final fraction = (match[2] ?? '').padRight(3, '0');
    return QuantityScan(int.parse(match[1]!) * 1000 + int.parse(fraction), match[3]!);
  }
  return null;
}

/// O texto parece um desses códigos (inteiro ou ainda chegando do leitor): a tela não sugere produtos
/// pelo nome enquanto ele é digitado.
bool looksLikeScanCode(String text) {
  final value = text.trim();
  return parseScanCode(value) != null || RegExp(r'^([VvCc]\d[0-9A-Za-z]*|[Kk]\d+)$').hasMatch(value) || RegExp(r'^\d+([.,]\d*)?\*\d*$').hasMatch(value);
}

/// Código do vendedor no cupom de conferência.
String sellerScanText(int code) => 'V$code';

/// Código do CPF/CNPJ na nota no cupom de conferência (só os dígitos e letras do documento).
String invoiceDocumentScanText(String document) => 'C${document.replaceAll(RegExp(r'[^0-9A-Za-z]'), '').toUpperCase()}';

/// Código do item no cupom de conferência: o código sozinho para 1 unidade, senão `quantidade*código`
/// (fracionada com vírgula: `0,5*código`).
String itemScanText(int quantityMilli, String code) {
  if (quantityMilli == 1000) return code;
  final whole = quantityMilli ~/ 1000;
  final fraction = quantityMilli % 1000;
  final quantity = fraction == 0 ? '$whole' : '$whole,${fraction.toString().padLeft(3, '0').replaceFirst(RegExp(r'0+$'), '')}';
  return '$quantity*$code';
}
