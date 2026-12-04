import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Onde a sessão fica guardada entre uma abertura e outra do app. Só o token: nenhum dado da
/// pessoa, de venda ou de cliente fica no celular.
abstract class SessionStore {
  Future<String?> read();
  Future<void> write(String token);
  Future<void> clear();
}

/// Cofre do Android (Keystore).
class SecureSessionStore implements SessionStore {
  static const _key = 'staff_session';
  final _storage = const FlutterSecureStorage();

  @override
  Future<String?> read() async {
    try {
      return await _storage.read(key: _key);
    } catch (_) {
      // Cofre estragado vale como "sem sessão": a pessoa entra de novo.
      return null;
    }
  }

  @override
  Future<void> write(String token) => _storage.write(key: _key, value: token);

  @override
  Future<void> clear() => _storage.delete(key: _key);
}
