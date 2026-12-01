import '../local/local_database.dart';
import 'nfce.dart';

/// Nota simulada: só no caixa de homologação, com a NFC-e desligada na filial. O caixa monta a NFC-e
/// como sempre (itens, tributos, IBS/CBS, pagamentos, QR Code), sem assinatura e sem ir à Sefaz, e
/// guarda como autorizada com um protocolo fictício, para os testes seguirem (lista, Flow, cancelamento,
/// e-mail) enquanto a emissão de verdade não está pronta. A central só aceita a simulada na homologação.

/// CSC de mentira: o QR Code da simulada não é conferido por ninguém.
const simulatedCsc = Csc(id: '000001', token: 'NOTA-SIMULADA-SEM-SEFAZ');

/// Texto do protocolo fictício (cStat 100), para quem abrir o XML.
const simulatedReason = 'Autorizado o uso da NF-e (SIMULADA: homologacao, nao enviada a Sefaz)';

/// Protocolo fictício: 15 dígitos começando com 999 (a Sefaz começa pelo código da UF).
String simulatedProtocol(DateTime now) => '999${(now.microsecondsSinceEpoch % 1000000000000).toString().padLeft(12, '0')}';

/// nfeProc da simulada: a nota montada e um protNFe fictício, como o da Sefaz.
String simulatedProcXml({required String nfeXml, required String accessKey, required String protocol, required DateTime at}) {
  final nfe = nfeXml.replaceFirst(RegExp(r'^<\?xml[^>]*\?>\s*'), '');
  final received = brasiliaTime(at);
  return '<?xml version="1.0" encoding="UTF-8"?>'
      '<nfeProc xmlns="http://www.portalfiscal.inf.br/nfe" versao="4.00">$nfe'
      '<protNFe versao="4.00"><infProt><tpAmb>2</tpAmb><verAplic>FARMAERP-SIMULADA</verAplic><chNFe>$accessKey</chNFe>'
      '<dhRecbto>$received</dhRecbto><nProt>$protocol</nProt><cStat>100</cStat><xMotivo>$simulatedReason</xMotivo>'
      '</infProt></protNFe></nfeProc>';
}

/// Série e próximo número da simulada neste caixa: série 999, número = série real × 1.000.000 + sequência
/// (cada caixa tem a sua série real, então os números não se repetem na filial). A série real não anda.
({int series, int number})? nextSimulatedNumber(LocalDatabase database) {
  final real = database.nextNfceNumber();
  if (real == null) return null;
  final base = real.series * 1000000;
  final last = database.lastNfceNumber(series: simulatedNfceSeries, from: base + 1, to: base + 999999);
  if (last != null && last >= base + 999999) return null;
  return (series: simulatedNfceSeries, number: (last ?? base) + 1);
}
