/// Texto para busca: minúsculas, sem acento e só letras e números (o resto vira espaço).
/// "Dipirona Sódica 500 mg" → "dipirona sodica 500 mg".
///
/// Roda para cada produto na busca por nome, então trabalha direto nos códigos dos caracteres, sem
/// criar um texto nem uma expressão regular por letra.
String foldText(String? value) {
  if (value == null || value.isEmpty) return '';
  final buffer = StringBuffer();
  // Vários separadores seguidos viram um espaço só, e nenhum no começo.
  var pendingSpace = false;
  for (final rune in value.toLowerCase().runes) {
    final plain = _accents[rune] ?? rune;
    final keep = (plain >= _a && plain <= _z) || (plain >= _zero && plain <= _nine);
    if (!keep) {
      pendingSpace = buffer.isNotEmpty;
      continue;
    }
    if (pendingSpace) {
      buffer.writeCharCode(_space);
      pendingSpace = false;
    }
    buffer.writeCharCode(plain);
  }
  return buffer.toString();
}

const _a = 0x61;
const _z = 0x7a;
const _zero = 0x30;
const _nine = 0x39;
const _space = 0x20;

/// Letra acentuada (código do caractere) para a letra sem acento.
final Map<int, int> _accents = {
  for (final entry in const {
    'á': 'a', 'à': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', 'å': 'a',
    'é': 'e', 'è': 'e', 'ê': 'e', 'ë': 'e',
    'í': 'i', 'ì': 'i', 'î': 'i', 'ï': 'i',
    'ó': 'o', 'ò': 'o', 'ô': 'o', 'õ': 'o', 'ö': 'o',
    'ú': 'u', 'ù': 'u', 'û': 'u', 'ü': 'u',
    'ç': 'c', 'ñ': 'n', 'ý': 'y', 'ÿ': 'y',
  }.entries)
    entry.key.codeUnitAt(0): entry.value.codeUnitAt(0),
};
