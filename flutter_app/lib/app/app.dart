import 'package:flutter/material.dart';
import '../core/theme/app_theme.dart';
import '../features/shell/main_navigation_shell.dart';
import '../services/auth/auth_service.dart';
import '../services/routing/osrm_service.dart';
import '../services/weather/weather_service.dart';

class VarshaApp extends StatelessWidget {
  final WeatherService? weatherService;
  final OsrmService? osrmService;
  final AuthService? authService;

  const VarshaApp({
    super.key,
    this.weatherService,
    this.osrmService,
    this.authService,
  });

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'VARSHA',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      home: MainNavigationShell(
        weatherService: weatherService,
        osrmService: osrmService,
        authService: authService,
      ),
    );
  }
}
