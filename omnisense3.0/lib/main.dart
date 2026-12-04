import 'package:flutter/material.dart';
import 'core/constants/app_constants.dart';
import 'features/main_assistance_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const OmniSenseApp());
}

class OmniSenseApp extends StatelessWidget {
  const OmniSenseApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: AppConstants.appName,
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          primary: Colors.cyanAccent,
          secondary: Color(0xFF00E676),
          surface: Colors.black,
        ),
      ),
      home: const MainAssistanceScreen(),
    );
  }
}
