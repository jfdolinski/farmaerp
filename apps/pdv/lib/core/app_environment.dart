/// Ambiente definido na compilação: `--dart-define=APP_ENV=homologation`.
const appEnvironment = String.fromEnvironment(
  'APP_ENV',
  defaultValue: 'development',
);

/// Fora de desenvolvimento, a chave do terminal só conversa com a central por HTTPS.
bool isApiUrlAllowed(String environment, String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasAuthority) return false;
  return environment == 'development' || uri.scheme == 'https';
}
