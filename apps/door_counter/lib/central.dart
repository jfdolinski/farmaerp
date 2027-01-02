import 'dart:convert';

import 'package:http/http.dart' as http;

/// Conversa com o Suri web. Recebe os números já prontos: este arquivo não conhece a câmera.
abstract class Central {
  /// Troca o código gerado em Terminais pela chave deste celular.
  Future<LinkAnswer> link(String code);

  Future<SendAnswer> send(String token, Map<String, Object?> numbers);
}

enum LinkProblem { code, connection }

typedef LinkAnswer = ({String token, String name, String branch, LinkProblem? problem});

enum SendAnswer {
  ok,

  /// Removido na retaguarda: a chave não vale mais.
  unlinked,

  /// Sem internet ou central fora do ar: manda de novo depois.
  later,
}

class HttpCentral implements Central {
  HttpCentral({required this.baseUrl, required this.version, http.Client? client}) : _client = client ?? http.Client();

  final String baseUrl;
  final String version;
  final http.Client _client;
  static const _limit = Duration(seconds: 20);
  static const _json = {'content-type': 'application/json'};

  @override
  Future<LinkAnswer> link(String code) async {
    LinkAnswer failed(LinkProblem problem) => (token: '', name: '', branch: '', problem: problem);
    try {
      final answer = await _client
          .post(Uri.parse('$baseUrl/suri-contador/vincular'), headers: _json, body: jsonEncode({'code': code, 'appVersion': version}))
          .timeout(_limit);
      final body = jsonDecode(utf8.decode(answer.bodyBytes)) as Map<String, dynamic>;
      if (answer.statusCode != 200) return failed(body['code'] == 'FA474' ? LinkProblem.code : LinkProblem.connection);
      return (token: body['token'] as String, name: body['name'] as String, branch: body['branch'] as String, problem: null);
    } catch (_) {
      return failed(LinkProblem.connection);
    }
  }

  @override
  Future<SendAnswer> send(String token, Map<String, Object?> numbers) async {
    try {
      final answer = await _client
          .post(
            Uri.parse('$baseUrl/suri-contador/dados'),
            headers: {..._json, 'authorization': 'Bearer $token'},
            body: jsonEncode({...numbers, 'appVersion': version}),
          )
          .timeout(_limit);
      if (answer.statusCode == 200) return SendAnswer.ok;
      // Só a resposta da própria central desliga: um 401 de outra origem não apaga a ligação.
      final gone = answer.statusCode == 401 && (jsonDecode(answer.body) as Map<String, dynamic>)['code'] == 'FA475';
      return gone ? SendAnswer.unlinked : SendAnswer.later;
    } catch (_) {
      return SendAnswer.later;
    }
  }
}
