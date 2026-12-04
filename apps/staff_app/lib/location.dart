import 'package:geolocator/geolocator.dart';

import 'errors.dart';

/// Posição do celular num momento: coordenadas, precisão em metros e se o Android avisou que é
/// simulada.
typedef Fix = ({double latitude, double longitude, double accuracy, bool mocked});

/// Localização do celular. Só é lida quando a pessoa toca em "Registrar presença"; o app não
/// acompanha a posição em segundo plano nem a guarda.
abstract class Locator {
  /// A posição de agora. Sem permissão ou com a localização desligada: [AppFailure.locationDenied];
  /// sem conseguir a posição: [AppFailure.locationFailed].
  Future<Fix> current();
}

class PhoneLocator implements Locator {
  @override
  Future<Fix> current() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) throw AppFailure.locationDenied;
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) throw AppFailure.locationDenied;
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 20)),
      );
      return (latitude: position.latitude, longitude: position.longitude, accuracy: position.accuracy, mocked: position.isMocked);
    } on AppFailure {
      rethrow;
    } on LocationServiceDisabledException {
      throw AppFailure.locationDenied;
    } on PermissionDeniedException {
      throw AppFailure.locationDenied;
    } catch (_) {
      // Sem sinal a tempo ou falha do sensor.
      throw AppFailure.locationFailed;
    }
  }
}
