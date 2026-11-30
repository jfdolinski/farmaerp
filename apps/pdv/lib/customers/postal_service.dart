import '../local/local_database.dart';
import '../terminal/terminal_api.dart';

const _offlineCodes = {'FA001', 'FA008', 'FA009'};

/// Endereço de um CEP (rua, bairro, cidade, código IBGE e UF).
class PostalAddress {
  const PostalAddress({
    required this.postalCode,
    this.street,
    this.district,
    required this.city,
    this.cityCode,
    required this.state,
  });

  factory PostalAddress.fromJson(Map<String, Object?> json) => PostalAddress(
    postalCode: json['postal_code']! as String,
    street: json['street'] as String?,
    district: json['district'] as String?,
    city: json['city']! as String,
    cityCode: json['city_code'] as String?,
    state: json['state']! as String,
  );

  final String postalCode;
  final String? street;
  final String? district;
  final String city;
  final String? cityCode;
  final String state;

  Map<String, Object?> toJson() => {
    'postal_code': postalCode,
    'street': street,
    'district': district,
    'city': city,
    'city_code': cityCode,
    'state': state,
  };
}

/// Cidade da loja (para começar o endereço já com ela).
class BranchCity {
  const BranchCity({required this.city, required this.cityCode, required this.state});

  final String city;
  final String cityCode;
  final String state;
}

/// CEP e rua no caixa: primeiro os CEPs guardados aqui (os da cidade da loja descem da central),
/// depois a central (base da rede ou ViaCEP), guardando a resposta. Sem internet, vale o que está aqui.
class PostalService {
  PostalService({required this.api, required this.database, required this.accessToken});

  final TerminalApi api;
  final LocalDatabase database;
  final Future<String> Function() accessToken;

  /// Cidade da filial deste terminal, pelos dados fiscais que desceram (ou nada).
  BranchCity? get branchCity {
    final branch = (database.fiscal?['branch'] as Map?)?.cast<String, Object?>();
    final city = (branch?['city'] as String?)?.trim() ?? '';
    final code = (branch?['city_code'] as String?)?.trim() ?? '';
    final state = (branch?['state'] as String?)?.trim() ?? '';
    if (city.isEmpty || !RegExp(r'^\d{7}$').hasMatch(code) || state.length != 2) return null;
    return BranchCity(city: city, cityCode: code, state: state);
  }

  /// Endereço do CEP, ou nada quando ele não existe (ou sem internet e fora do que está guardado).
  Future<PostalAddress?> find(String postalCode) async {
    final digits = postalCode.replaceAll(RegExp(r'\D'), '');
    if (digits.length != 8) return null;
    final local = database.postalCodeLocal(digits);
    if (local != null) return PostalAddress.fromJson(local);
    try {
      final json = await api.postalCode(accessToken: await accessToken(), postalCode: digits);
      final address = PostalAddress.fromJson(json);
      database.savePostalCodes([json]);
      return address;
    } on ApiException catch (error) {
      if (error.code == 'FA680' || error.code == 'FA681' || _offlineCodes.contains(error.code)) return null;
      rethrow;
    }
  }

  /// Ruas da cidade pelo nome: as guardadas aqui; sem nenhuma, pergunta à central.
  Future<List<PostalAddress>> searchStreets({
    required String state,
    required String city,
    required String cityCode,
    required String query,
  }) async {
    if (query.trim().length < 3 || !RegExp(r'^\d{7}$').hasMatch(cityCode)) return const [];
    final local = database.searchStreetsLocal(cityCode, query);
    if (local.isNotEmpty) return [for (final row in local) PostalAddress.fromJson(row)];
    try {
      final rows = await api.searchStreets(
        accessToken: await accessToken(), state: state, city: city, cityCode: cityCode, query: query.trim());
      database.savePostalCodes(rows);
      return [for (final row in rows) PostalAddress.fromJson(row)];
    } on ApiException catch (error) {
      if (error.code == 'FA681' || _offlineCodes.contains(error.code)) return const [];
      rethrow;
    }
  }

  /// Baixa os CEPs da cidade da loja que mudaram desde a última vez. Devolve quantos vieram.
  Future<int> syncCity() async {
    var total = 0;
    var cursor = database.postalCursor;
    for (var page = 0; page < 50; page++) {
      final rows = await api.cityPostalCodes(accessToken: await accessToken(), afterAt: cursor.at, afterId: cursor.id);
      if (rows.isEmpty) break;
      final last = rows.last;
      database.savePostalCodes(rows, cursorAt: last['updated_at'] as String?, cursorId: last['id'] as String?);
      total += rows.length;
      cursor = database.postalCursor;
      if (rows.length < 1000) break;
    }
    return total;
  }
}
