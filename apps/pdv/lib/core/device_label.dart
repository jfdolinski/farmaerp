import 'dart:io';

/// Nome deste aparelho para a retaguarda e para o Suri Impressão. O Android não conta o nome da
/// máquina (responde "localhost"): fica só "Android", e o terminal ganha nome na aprovação.
String deviceLabel({bool? isAndroid, String? hostname}) {
  if (isAndroid ?? Platform.isAndroid) return 'Android';
  return hostname ?? Platform.localHostname;
}
