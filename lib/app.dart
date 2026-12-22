import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import 'screens/library_screen.dart';
import 'state/app_state.dart';

class PoploliApp extends StatelessWidget {
  final AppState state;

  const PoploliApp({super.key, required this.state});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Poplolli Reader',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF7C6CF0),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xFF121014),
        textTheme: GoogleFonts.interTextTheme(ThemeData.dark().textTheme),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF121014),
          elevation: 0,
        ),
        cardTheme: CardThemeData(
          color: const Color(0xFF1C1922),
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFF7C6CF0),
            foregroundColor: Colors.white,
          ),
        ),
      ),
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.light,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF7C6CF0),
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFFBFAFD),
        textTheme: GoogleFonts.interTextTheme(ThemeData.light().textTheme),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFFFBFAFD),
          elevation: 0,
        ),
      ),
      home: const LibraryScreen(),
    );
  }
}
