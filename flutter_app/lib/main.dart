import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'app/app.dart';
import 'core/config/app_config.dart';
import 'core/config/supabase_config.dart';

bool _supabaseInitialized = false;

Future<void> initializeSupabaseIfConfigured() async {
  if (_supabaseInitialized || !SupabaseConfig.isConfigured) return;
  await Supabase.initialize(
    url: SupabaseConfig.url,
    publishableKey: SupabaseConfig.publishableKey,
  );
  _supabaseInitialized = true;
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AppConfig.initialize();
  await initializeSupabaseIfConfigured();
  runApp(const VarshaApp());
}
