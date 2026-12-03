// Outro processo abrindo o PDV: informa a decisão e espera até a entrada fechar.
import 'dart:io';

import 'package:farmaerp_pdv/core/single_instance.dart';

Future<void> main(List<String> args) async {
  final instance = SingleInstance(Directory(args[0]));
  final decision = await instance.open(wait: Duration(milliseconds: int.parse(args[1])));
  if (args.length > 2) instance.saveProfile(args[2]);
  stdout.writeln(decision.name);
  await stdout.flush();
  await stdin.drain<void>();
  exit(0);
}
