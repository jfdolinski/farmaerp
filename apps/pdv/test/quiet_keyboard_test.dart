import 'package:farmaerp_pdv/core/quiet_keyboard.dart';
import 'package:farmaerp_pdv/ui/keyboard_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

ByteData _message(String method) => SystemChannels.textInput.codec.encodeMethodCall(MethodCall(method));

class _Recorder implements BinaryMessenger {
  final sent = <String>[];

  @override
  Future<ByteData?>? send(String channel, ByteData? message) {
    sent.add(channel == SystemChannels.textInput.name ? SystemChannels.textInput.codec.decodeMethodCall(message).method : channel);
    return null;
  }

  @override
  void setMessageHandler(String channel, MessageHandler? handler) {}

  @override
  // ignore: deprecated_member_use
  Future<void> handlePlatformMessage(String channel, ByteData? data, PlatformMessageResponseCallback? callback) async {}
}

void main() {
  test('o Flutter não abre o teclado sozinho; depois do botão, passa de campo em campo', () async {
    final keyboard = QuietKeyboard();
    final recorder = _Recorder();
    final messenger = QuietKeyboardMessenger(recorder, keyboard);
    final channel = SystemChannels.textInput.name;

    messenger.send(channel, _message('TextInput.setClient'));
    final dropped = await messenger.send(channel, _message('TextInput.show'));
    expect(recorder.sent, ['TextInput.setClient']);
    // Quem pediu recebe uma resposta normal, não um erro.
    expect(SystemChannels.textInput.codec.decodeEnvelope(dropped!), isNull);
    expect(keyboard.hasField.value, isTrue);

    keyboard.open.value = true;
    messenger.send(channel, _message('TextInput.show'));
    messenger.send('outro/canal', null);
    keyboard.closed();
    messenger.send(channel, _message('TextInput.show'));
    messenger.send(channel, _message('TextInput.clearClient'));
    expect(recorder.sent, ['TextInput.setClient', 'TextInput.show', 'outro/canal', 'TextInput.clearClient']);
    expect(keyboard.hasField.value, isFalse);
  });

  Widget screen(QuietKeyboard keyboard, FocusNode focus, {String? place, ValueChanged<String>? onPlace}) => MaterialApp(
    builder: (context, child) => KeyboardButton(keyboard: keyboard, savedPlace: place, onPlace: onPlace, child: child!),
    home: Scaffold(body: TextField(focusNode: focus, autofocus: true)),
  );
  final button = find.byKey(const Key('keyboard-button'));

  testWidgets('o botão só aparece com o cursor num campo, abre, fecha e não tira o cursor', (tester) async {
    final keyboard = QuietKeyboard();
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(screen(keyboard, focus));
    await tester.pump();
    expect(button, findsNothing);
    keyboard.hasField.value = true;
    await tester.pump();
    tester.testTextInput.log.clear();

    await tester.tap(button);
    await tester.pump();
    expect(keyboard.open.value, isTrue);
    expect(find.byIcon(Icons.keyboard_hide), findsOneWidget);
    await tester.tap(button);
    await tester.pump();
    expect(keyboard.open.value, isFalse);
    expect(tester.testTextInput.log.map((call) => call.method), containsAllInOrder(['TextInput.show', 'TextInput.hide']));
    expect(focus.hasFocus, isTrue);
  });

  testWidgets('sobe com o teclado, e fechar pelo Android desliga o botão', (tester) async {
    addTearDown(tester.view.reset);
    final keyboard = QuietKeyboard()..hasField.value = true;
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(screen(keyboard, focus, place: '1;1'));
    await tester.tap(button);
    final height = tester.view.physicalSize.height / tester.view.devicePixelRatio;
    tester.view.viewInsets = FakeViewPadding(bottom: 300 * tester.view.devicePixelRatio);
    await tester.pump();
    expect(tester.getBottomRight(button).dy, lessThanOrEqualTo(height - 300));
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(keyboard.open.value, isFalse);
  });

  testWidgets('arrastar muda o lugar, guarda e não abre o teclado', (tester) async {
    final keyboard = QuietKeyboard()..hasField.value = true;
    final focus = FocusNode();
    addTearDown(focus.dispose);
    String? saved;
    await tester.pumpWidget(screen(keyboard, focus, place: 'estragado', onPlace: (value) => saved = value));
    final before = tester.getTopLeft(button);
    await tester.drag(button, const Offset(-300, -100));
    await tester.pump();
    expect(tester.getTopLeft(button).dx, lessThan(before.dx - 200));
    expect(saved, matches(r'^0\.\d{3};0\.\d{3}$'));
    expect(keyboard.open.value, isFalse);
  });
}
