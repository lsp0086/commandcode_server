import 'package:flutter/material.dart';

import 'services/app_controller.dart';
import 'ui/app.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final controller = AppController();
  await controller.init();
  runApp(CommandCodeServerApp(controller: controller));
}