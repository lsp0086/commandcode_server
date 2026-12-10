import 'package:flutter/material.dart';

import '../services/app_controller.dart';
import 'home_page.dart';
import 'theme.dart';

class CommandCodeServerApp extends StatelessWidget {
  const CommandCodeServerApp({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Command Code 本地代理',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.build(),
      home: HomePage(controller: controller),
    );
  }
}