import 'package:flutter/material.dart';

import 'classroom_screen.dart';

// main.dart starts the native Flutter classroom and defines its shared visual theme.
// The app uses the existing lesson's blue-white palette and tablet-sized touch
// targets. Navigation, question rendering and model requests remain in the
// classroom screen so a native build does not depend on a browser window.

// main initializes Flutter before creating the tablet application.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const WhaleClassroomApp());
}

// WhaleClassroomApp supplies the Material theme and the native lesson screen.
class WhaleClassroomApp extends StatelessWidget {
  const WhaleClassroomApp({super.key});

  @override
  Widget build(BuildContext context) {
    const blue = Color(0xFF3978F6);
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: '小鲸课堂',
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: blue).copyWith(
          primary: blue,
          surface: Colors.white,
          error: const Color(0xFFD95F68),
        ),
        scaffoldBackgroundColor: const Color(0xFFF3F7FC),
        cardTheme: CardThemeData(
          color: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: Color(0xFFE8EDF4)),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFFFCFDFF),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFFE2E8F1)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFFE2E8F1)),
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 14,
            vertical: 13,
          ),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            minimumSize: const Size(48, 46),
            backgroundColor: blue,
            foregroundColor: Colors.white,
            elevation: 1,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(11),
            ),
            textStyle: const TextStyle(
              fontWeight: FontWeight.w700,
              fontSize: 14,
            ),
          ),
        ),
      ),
      home: const ClassroomScreen(),
    );
  }
}
