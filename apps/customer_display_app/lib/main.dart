import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'device.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(CustomerDisplayApp(store: SecureLinkStore(), scan: scanPairingCode));
}
