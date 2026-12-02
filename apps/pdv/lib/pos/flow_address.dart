/// Endereço da entrega no formato que o mapa do Flow acha: só vírgulas, nesta ordem, sem "/", sem
/// " - " e sem o prefixo "CEP". Partes vazias saem; sem número vai "S/N". O complemento não entra
/// (vai na referência, ver [flowReference]). É só o que vai para o Flow (entrega e taxa); a tela do
/// caixa continua mostrando o endereço como antes.
///
/// Exemplo: `Avenida Fredolin Wolf, 1234, Pilarzinho, Curitiba, PR, 82115-000`.
String flowAddressLine({String? street, String? number, String? district, String? city, String? state, String? postalCode}) {
  final cep = (postalCode ?? '').replaceAll(RegExp(r'\D'), '');
  return [
    _clean(street),
    _clean(number) ?? 'S/N',
    _clean(district),
    _clean(city),
    _clean(state)?.toUpperCase(),
    if (cep.length == 8) '${cep.substring(0, 5)}-${cep.substring(5)}',
  ].whereType<String>().join(', ');
}

/// A linha do Flow a partir de um endereço da central (cadastro do cliente).
String flowAddressOf(Map<String, Object?> address) => flowAddressLine(
  street: address['street'] as String?,
  number: address['street_number'] as String?,
  district: address['district'] as String?,
  city: address['city'] as String?,
  state: address['state'] as String?,
  postalCode: address['postal_code'] as String?,
);

/// Tamanho máximo da referência da entrega no FarmaERP.
const flowReferenceMax = 200;

/// Referência para o entregador: o complemento na frente da referência (`Apto 12. Ref.: perto do
/// mercado`). Passou do tamanho, corta o fim da referência, nunca o complemento.
String? flowReference(String? complement, String? reference) {
  final extra = _clean(complement);
  final note = _clean(reference);
  if (extra == null) return note == null ? null : _cut(note, flowReferenceMax);
  if (note == null) return _cut(extra, flowReferenceMax);
  final head = '$extra. Ref.: ';
  if (head.length >= flowReferenceMax) return _cut(extra, flowReferenceMax);
  return head + _cut(note, flowReferenceMax - head.length);
}

/// Endereço sem número de verdade (vazio ou só "S/N").
bool missingNumber(String? number) {
  final text = _clean(number);
  return text == null;
}

String? _clean(String? value) {
  final text = (value ?? '').trim().replaceAll(RegExp(r'\s+'), ' ');
  return text.isEmpty ? null : text;
}

String _cut(String text, int max) => text.length <= max ? text : text.substring(0, max).trimRight();
