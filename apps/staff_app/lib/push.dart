import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';

import 'device.dart';

/// Tipos de aviso que a central envia: mensagem do suporte, pedido de liberação, chamada do suporte e nova tarefa.
const pushSupport = 'support_message';
const pushRelease = 'release_request';
const pushCall = 'support_call';
const pushTask = 'task';
const pushSchedule = 'schedule';
const pushSalesAlert = 'sales_alert';

/// Aviso com o app fechado. O aviso leva só o tipo (nunca o conteúdo); ao tocar, o app abre a tela.
abstract class PushService {
  /// Liga os avisos neste aparelho (pede a permissão ao Android na primeira vez) e devolve o endereço
  /// de aviso dele. Nulo: aparelho sem aviso (permissão negada, sem serviço do Google, app sem a
  /// configuração). Nunca lança: sem aviso, o app segue igual.
  Future<String?> start();

  /// As notificações do app estão desligadas neste celular? Falso quando não dá para saber.
  Future<bool> blocked();

  /// Abre as notificações do app nas configurações do Android.
  Future<void> openSettings();

  /// O Android trocou o endereço de aviso do aparelho.
  Stream<String> get addressChanges;

  /// A pessoa tocou num aviso com o app em segundo plano: o tipo dele.
  Stream<String> get opened;

  /// Chegou um aviso com o app aberto (não aparece na barra): o tipo dele.
  Stream<String> get received;

  /// O tipo do aviso que abriu o app, quando ele estava fechado.
  Future<String?> initialKind();
}

/// Sem aviso (testes e builds sem a configuração do Firebase).
class NoPush implements PushService {
  const NoPush();

  @override
  Future<String?> start() async => null;

  @override
  Future<bool> blocked() async => false;

  @override
  Future<void> openSettings() async {}

  @override
  Stream<String> get addressChanges => const Stream.empty();

  @override
  Stream<String> get opened => const Stream.empty();

  @override
  Stream<String> get received => const Stream.empty();

  @override
  Future<String?> initialKind() async => null;
}

/// Firebase Cloud Messaging. A configuração do projeto vem no build (--dart-define), tirada do
/// google-services.json guardado fora do repositório; sem ela, o app não liga os avisos.
class FirebasePush implements PushService {
  FirebasePush({required this.apiKey, required this.appId, required this.senderId, required this.projectId});

  final String apiKey;
  final String appId;
  final String senderId;
  final String projectId;

  final _addresses = StreamController<String>.broadcast();
  final _opened = StreamController<String>.broadcast();
  final _received = StreamController<String>.broadcast();
  Future<bool>? _ready;

  bool get configured => apiKey.isNotEmpty && appId.isNotEmpty && senderId.isNotEmpty && projectId.isNotEmpty;

  static String? _kindOf(RemoteMessage? message) {
    final kind = message?.data['kind'];
    return kind is String && kind.isNotEmpty ? kind : null;
  }

  Future<bool> _init() => _ready ??= () async {
        if (!configured) return false;
        try {
          await Firebase.initializeApp(
            options: FirebaseOptions(apiKey: apiKey, appId: appId, messagingSenderId: senderId, projectId: projectId),
          );
          // O envio da central usa o endereço clássico do aparelho (token de registro), que o serviço
          // continua aceitando; o pacote já oferece outro identificador, ainda não adotado aqui.
          // ignore: deprecated_member_use
          FirebaseMessaging.instance.onTokenRefresh.listen(_addresses.add, onError: (_) {});
          FirebaseMessaging.onMessageOpenedApp.listen((message) {
            final kind = _kindOf(message);
            if (kind != null) _opened.add(kind);
          });
          FirebaseMessaging.onMessage.listen((message) {
            final kind = _kindOf(message);
            if (kind != null) _received.add(kind);
          });
          return true;
        } catch (_) {
          return false;
        }
      }();

  @override
  Future<String?> start() async {
    if (!await _init()) return null;
    try {
      final settings = await FirebaseMessaging.instance.requestPermission();
      if (settings.authorizationStatus != AuthorizationStatus.authorized && settings.authorizationStatus != AuthorizationStatus.provisional) {
        return null;
      }
      // ignore: deprecated_member_use
      final address = await FirebaseMessaging.instance.getToken();
      return address == null || address.isEmpty ? null : address;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> blocked() async {
    // App gerado sem o Firebase não tem aviso para ligar.
    if (!configured) return false;
    try {
      return await alertChannel.invokeMethod<bool>('blocked') ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> openSettings() async {
    try {
      await alertChannel.invokeMethod<void>('settings');
    } catch (_) {
      // Sem a tela de notificações neste aparelho: nada a abrir.
    }
  }

  @override
  Stream<String> get addressChanges => _addresses.stream;

  @override
  Stream<String> get opened => _opened.stream;

  @override
  Stream<String> get received => _received.stream;

  @override
  Future<String?> initialKind() async {
    if (!await _init()) return null;
    try {
      return _kindOf(await FirebaseMessaging.instance.getInitialMessage());
    } catch (_) {
      return null;
    }
  }
}
