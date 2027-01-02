import 'package:flutter/material.dart';

import 'app.dart';
import 'detector.dart';
import 'device.dart';

void main() => runApp(CounterApp(device: AndroidDevice(), openDetector: YoloxDetector.open));
