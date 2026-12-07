import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/app.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/media.dart';
import 'package:staff_app/support.dart';

import 'fakes.dart';

// Suri Equipe: chat com o suporte (texto, emoji, foto, vídeo e áudio).

void main() {
  late FakeApi api;
  late FakeMedia media;
  late AppController controller;

  Future<void> open(WidgetTester tester, {bool enter = true}) async {
    controller = AppController(
      api: api,
      store: MemoryStore('token-0'),
      version: '0.1.0',
      devices: MemoryDeviceStore(),
      biometrics: FakeBiometrics(),
      locator: FakeLocator(),
      media: media,
      attachmentBuilder: (context, attachment) => Text('anexo ${attachment.kind} ${attachment.uri.pathSegments[3]} ${attachment.headers['Authorization']}'),
    );
    await tester.pumpWidget(StaffApp(key: UniqueKey(), controller: controller));
    await tester.pumpAndSettle();
    if (!enter) return;
    await tester.ensureVisible(find.byKey(const Key('home-support')));
    await tester.tap(find.byKey(const Key('home-support')));
    await tester.pumpAndSettle();
  }

  Future<void> write(WidgetTester tester, String text) async {
    await tester.enterText(find.byKey(const Key('support-text')), text);
    await tester.pump();
    await tester.tap(find.byKey(const Key('support-send')));
    await tester.pumpAndSettle();
  }

  setUp(() {
    api = FakeApi()..permissions = const ['support.chat'];
    media = FakeMedia();
  });

  testWidgets('o atalho só aparece para quem conversa com o suporte, com o selo das mensagens novas', (tester) async {
    api.permissions = const [];
    await open(tester, enter: false);
    expect(find.byKey(const Key('home-support')), findsNothing);

    api.permissions = const ['support.chat'];
    api.supportUnreadCount = 2;
    await open(tester, enter: false);
    expect(find.text('2 mensagens novas do suporte.'), findsOneWidget);
    // Abrir a conversa lê tudo; na volta, o selo some.
    api.supportMessage('Bom dia!');
    await tester.ensureVisible(find.byKey(const Key('home-support')));
    await tester.tap(find.byKey(const Key('home-support')));
    await tester.pumpAndSettle();
    expect(api.supportQueries.last.read, isTrue);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Fale com o suporte por texto, foto, áudio ou vídeo.'), findsOneWidget);
  });

  testWidgets('conversa nova: a pessoa escreve com emoji, a mensagem aparece e fica aguardando um atendente', (tester) async {
    await open(tester);
    expect(find.text('Escreva a sua dúvida. O suporte responde por aqui.'), findsOneWidget);
    // Sem texto, o botão é o do áudio.
    expect(find.byKey(const Key('support-send')), findsNothing);
    await write(tester, '  A impressora parou 🖨️😩 ');
    expect(api.supportSent.single.body, 'A impressora parou 🖨️😩');
    expect(find.text('A impressora parou 🖨️😩'), findsOneWidget);
    expect(find.text('Aguardando um atendente. Você pode continuar escrevendo.'), findsOneWidget);
    expect(find.byIcon(Icons.done), findsOneWidget);
    expect(tester.widget<TextField>(find.byKey(const Key('support-text'))).controller!.text, isEmpty);
  });

  testWidgets('a resposta do suporte chega sozinha, com o nome de quem atende; a lida fica marcada', (tester) async {
    await open(tester);
    await write(tester, 'Olá');
    final sent = api.supportMessages.single;
    api
      ..supportStatus = 'attending'
      ..supportAttendant = 'Carla do Suporte'
      ..supportReadSeq = sent['seq'] as int;
    api.supportMessage('Oi, Ana. Já vamos ver 👍');
    await tester.pump(supportPollInterval);
    await tester.pumpAndSettle();
    expect(find.text('Oi, Ana. Já vamos ver 👍'), findsOneWidget);
    expect(find.text('Carla do Suporte'), findsOneWidget);
    expect(find.text('Em atendimento com Carla do Suporte.'), findsOneWidget);
    expect(find.byIcon(Icons.done_all), findsOneWidget);
    // Só pede o que veio depois do que já tem, e não repete mensagem.
    expect(api.supportQueries.last.after, sent['seq']);
    await tester.pump(supportPollInterval);
    await tester.pumpAndSettle();
    expect(find.text('Oi, Ana. Já vamos ver 👍'), findsOneWidget);
    // Com o app no fundo, para de consultar.
    final before = api.supportQueries.length;
    controller.setForeground(false);
    await tester.pump(supportPollInterval * 3);
    expect(api.supportQueries.length, before);

    // Encerrada pelo suporte: escrever de novo reabre.
    controller.setForeground(true);
    api.supportStatus = 'closed';
    await tester.pump(supportPollInterval);
    await tester.pumpAndSettle();
    expect(find.text('Conversa encerrada. Envie uma mensagem para falar de novo com o suporte.'), findsOneWidget);
    await write(tester, 'Voltou a acontecer');
    expect(find.text('Aguardando um atendente. Você pode continuar escrevendo.'), findsOneWidget);
  });

  testWidgets('envio que falhou fica marcado e o toque reenvia a mesma mensagem', (tester) async {
    await open(tester);
    api.supportSendError = AppFailure.unavailable;
    await write(tester, 'Preciso de ajuda');
    expect(find.text('Não enviada. Toque para tentar de novo.'), findsOneWidget);
    expect(find.textContaining('Sistema indisponível no momento.'), findsOneWidget);
    expect(find.text('Preciso de ajuda'), findsOneWidget);

    api.supportSendError = null;
    await tester.tap(find.text('Não enviada. Toque para tentar de novo.'));
    await tester.pumpAndSettle();
    expect(find.text('Não enviada. Toque para tentar de novo.'), findsNothing);
    expect(api.supportSent.map((sent) => sent.id).toSet(), hasLength(1));
    expect(api.supportMessages.single['body'], 'Preciso de ajuda');
  });

  testWidgets('foto e vídeo: a pessoa escolhe de onde vem e o anexo aparece na conversa', (tester) async {
    await open(tester);
    await tester.tap(find.byKey(const Key('support-attach')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('support-photo-camera')));
    await tester.pumpAndSettle();
    expect(media.picks, ['image camera']);
    expect(api.supportSent.single.file!.mime, 'image/jpeg');
    final id = api.supportSent.single.id;
    // O anexo é baixado com a sessão da pessoa.
    expect(find.text('anexo image $id Bearer token-0'), findsOneWidget);

    await tester.tap(find.byKey(const Key('support-attach')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('support-video-gallery')));
    await tester.pumpAndSettle();
    expect(media.picks.last, 'video gallery');
    expect(api.supportSent.last.file!.kind, 'video');

    // Desistir de escolher não envia nada; câmera sem permissão avisa.
    media.image = null;
    await tester.tap(find.byKey(const Key('support-attach')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('support-photo-gallery')));
    await tester.pumpAndSettle();
    expect(api.supportSent, hasLength(2));
    media.pickError = AppFailure.cameraDenied;
    await tester.tap(find.byKey(const Key('support-attach')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('support-video-camera')));
    await tester.pumpAndSettle();
    expect(find.text('O app não tem acesso à câmera do celular.'), findsOneWidget);
    expect(api.supportSent, hasLength(2));
  });

  testWidgets('áudio: grava, mostra o tempo e envia com a duração; dá para descartar', (tester) async {
    await open(tester);
    await tester.tap(find.byKey(const Key('support-record')));
    await tester.pump();
    expect(media.recording, isTrue);
    expect(find.text('Gravando 0:00 (até 5:00)'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Gravando 0:03 (até 5:00)'), findsOneWidget);
    await tester.tap(find.byKey(const Key('support-record-send')));
    await tester.pumpAndSettle();
    expect(media.recording, isFalse);
    expect(api.supportSent.single.file!.durationSeconds, 3);
    expect(find.textContaining('anexo audio'), findsOneWidget);
    expect(find.byKey(const Key('support-text')), findsOneWidget);

    await tester.tap(find.byKey(const Key('support-record')));
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.byKey(const Key('support-record-cancel')));
    await tester.pumpAndSettle();
    expect(media.cancelled, 1);
    expect(api.supportSent, hasLength(1));

    // No limite de 5 minutos o áudio vai sozinho.
    await tester.tap(find.byKey(const Key('support-record')));
    await tester.pump();
    await tester.pump(const Duration(seconds: supportAudioLimitSeconds));
    await tester.pumpAndSettle();
    expect(api.supportSent.last.file!.durationSeconds, supportAudioLimitSeconds);

    media.recordError = AppFailure.microphoneDenied;
    await tester.tap(find.byKey(const Key('support-record')));
    await tester.pumpAndSettle();
    expect(find.text('O app não tem acesso ao microfone do celular.'), findsOneWidget);
    expect(find.byKey(const Key('support-recording')), findsNothing);
  });

  testWidgets('anexo com mais de 10 dias aparece como expirado; falha ao abrir a conversa deixa tentar de novo', (tester) async {
    api.supportStatus = 'attending';
    api.supportMessage('', kind: 'video', file: {'mime': 'video/mp4', 'size': 10, 'durationSeconds': null, 'expired': true});
    api.supportError = AppFailure.unavailable;
    await open(tester);
    expect(find.text('Sistema indisponível no momento.'), findsOneWidget);
    expect(find.byKey(const Key('support-text')), findsNothing);
    api.supportError = null;
    await tester.tap(find.text('Tentar de novo'));
    await tester.pumpAndSettle();
    expect(find.text('Vídeo expirado. Os anexos ficam guardados por 10 dias.'), findsOneWidget);
    expect(find.textContaining('anexo video'), findsNothing);
    // Depois de aberta, uma consulta que falha não tira a conversa da tela.
    api.supportError = AppFailure.unavailable;
    await tester.pump(supportPollInterval);
    await tester.pumpAndSettle();
    expect(find.text('Vídeo expirado. Os anexos ficam guardados por 10 dias.'), findsOneWidget);
    expect(find.byKey(const Key('support-text')), findsOneWidget);
  });

  test('o tipo do arquivo sai da extensão; o que o suporte não aceita fica de fora', () {
    expect(supportMime('image', '/a/b/Foto.JPG'), 'image/jpeg');
    expect(supportMime('image', '/a/foto.webp'), 'image/webp');
    expect(supportMime('image', '/a/foto.heic'), isNull);
    expect(supportMime('video', '/a/v.mp4'), 'video/mp4');
    expect(supportMime('video', '/a/v.3gp'), 'video/3gpp');
    expect(supportMime('video', '/a/sem-extensao'), isNull);
    expect([supportFileLimit('image'), supportFileLimit('audio'), supportFileLimit('video')], [10485760, 10485760, 52428800]);
  });
}
