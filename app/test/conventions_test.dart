import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Rules about the source itself, of the kind that no widget test would ever notice.
///
/// The web client keeps the same sort of gate in `src/lib/conventions.test.ts`, and for the same
/// reason: these are conventions a single careless edit undoes, in a way that looks perfectly fine
/// in review and only shows up on somebody's phone.
void main() {
  final lib = Directory('lib');

  List<File> dartFiles() => lib
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      .where((f) => !f.path.endsWith('.g.dart'))
      .toList();

  /// This directory too, for the checks that are about the source rather than about the app.
  List<File> testFiles() =>
      Directory('test')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList();

  String rel(File f) => f.path.replaceAll(r'\', '/');

  group('colours follow the account, not the constants', () {
    /// The roles the web recomputes from `--primary` with `color-mix(in oklab, …)`. Reading one of
    /// these as a constant pins it to the default magenta: choose amber in settings and the widget
    /// stays pink. The fixed roles — foreground, mutedForeground, danger — are deliberately absent,
    /// because the web fixes those too (they live in `:root`, outside `.accent-scope`).
    const derived = ['accent', 'pane', 'paneRaised', 'paneElevated', 'line'];

    /// Where a constant is the only honest answer.
    ///
    /// `theme.dart` and `data/accent/` are the definitions themselves. `settings_values.dart` is the
    /// swatch list — those literals ARE the choices. `bootstrap.dart` hands one colour to
    /// `AudioService.init`, which takes it once, before any account is loaded. The auth screens run
    /// before there is a session to have an accent at all.
    bool exempt(String path) =>
        path.endsWith('/app/theme.dart') ||
        path.contains('/data/accent/') ||
        path.endsWith('/features/settings/data/settings_values.dart') ||
        path.endsWith('/bootstrap.dart') ||
        path.contains('/features/auth/');

    test('no widget hard-codes an accent-derived surface', () {
      final offenders = <String>[];
      for (final file in dartFiles()) {
        final path = rel(file);
        if (exempt(path)) continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          // Doc comments may name the constant; code may not use it.
          if (line.trimLeft().startsWith('//')) continue;
          for (final role in derived) {
            if (RegExp('ChordiaColors\\.$role\\b').hasMatch(line)) {
              offenders.add('$path:${i + 1}  ChordiaColors.$role');
            }
          }
        }
      }
      expect(
        offenders,
        isEmpty,
        reason:
            'use context.surfaces.<role> — these follow the account accent and '
            'ChordiaColors does not',
      );
    });

    test('the rule would actually catch a violation', () {
      // Without this, the check above passes just as happily against a pattern that matches
      // nothing — a rename of the constants class, say, or a typo in the role list.
      const sample = '      color: ChordiaColors.paneRaised,';
      expect(
        derived.any((r) => RegExp('ChordiaColors\\.$r\\b').hasMatch(sample)),
        isTrue,
      );
    });
  });

  group('the ripple stays off', () {
    /// `widgets/surface.dart` calls a Material ink ripple "the same mistake in a different
    /// costume" — the web measured its 120ms row transitions at 34 stuttered frames against 1 and
    /// removed them, and a splash that spreads across a row is that animation with a longer
    /// duration. The theme now ships `NoSplash.splashFactory`, so a widget has to opt IN.
    ///
    /// This is a source rule rather than a theme assertion because the way it comes back is a
    /// per-widget `splashFactory:` on one control, which no test of `buildChordiaTheme` sees.
    final splash = RegExp(r'splashFactory:\s*(\w+)');

    test('every splashFactory in lib/ is NoSplash', () {
      final offenders = <String>[];
      for (final file in dartFiles()) {
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (lines[i].trimLeft().startsWith('//')) continue;
          final match = splash.firstMatch(lines[i]);
          if (match != null && match.group(1) != 'NoSplash') {
            offenders.add('${rel(file)}:${i + 1}  ${match.group(1)}');
          }
        }
      }
      expect(
        offenders,
        isEmpty,
        reason:
            'a press fills instantly and does not animate outward — see PressFill '
            'in lib/widgets/surface.dart',
      );
    });

    test('the rule would actually catch a violation', () {
      const sample = '    splashFactory: InkSparkle.splashFactory,';
      final match = splash.firstMatch(sample);
      expect(match?.group(1), 'InkSparkle');
    });
  });

  group('the icon set is Phosphor', () {
    /// The web draws `@phosphor-icons/react` on every surface, and a different icon family was one
    /// of the loudest reasons this client read as a different product. The whole tree was ported
    /// glyph for glyph against `frontend/src` — but nothing stops the next screen from reaching for
    /// `Icons.more_vert`, because it is what Flutter's own docs reach for, it compiles, and in
    /// review one Material glyph among a hundred Phosphor ones looks like an icon, not a defect.
    ///
    /// The lookbehind is what makes this rule usable: `PhosphorIcons.`, `PhosphorIconsFill.` and
    /// the `libraryIcons.` map are all "…Icons." and none of them is a violation.
    final material = RegExp(r'(?<![A-Za-z0-9_])Icons\.');

    /// Comments stripped for the same reason `adoption_test.dart` strips them: `badge_art.dart`
    /// documents at length the `Icons.shield_rounded` it REPLACED, and a grep over raw source
    /// cannot tell a prohibition from a use.
    String codeOf(File file) => file
        .readAsLinesSync()
        .map((line) {
          final comment = line.indexOf('//');
          return comment == -1 ? line : line.substring(0, comment);
        })
        .join('\n');

    test('no file under lib/ names a Material icon', () {
      final offenders = <String>[];
      for (final file in dartFiles()) {
        final lines = codeOf(file).split('\n');
        for (var i = 0; i < lines.length; i++) {
          if (material.hasMatch(lines[i])) {
            offenders.add('${rel(file)}:${i + 1}  ${lines[i].trim()}');
          }
        }
      }
      expect(
        offenders,
        isEmpty,
        reason:
            'use the glyph the web uses for the SAME control — find it in '
            'frontend/src rather than mapping Icons.x to its nearest Phosphor '
            'name, because the nearest name is usually not the one the web chose',
      );
    });

    test('the rule catches a Material icon and spares the Phosphor ones', () {
      // Without this the check above passes just as happily against a pattern that matches
      // nothing — and it would also pass if the lookbehind were dropped, because then EVERY
      // Phosphor call site would be an "offender" and somebody would delete the rule instead.
      expect(
        material.hasMatch('      icon: const Icon(Icons.more_vert),'),
        isTrue,
      );
      expect(material.hasMatch('  Icons.adaptive.more,'), isTrue);
      expect(
        material.hasMatch('      icon: PhosphorIcons.dotsThree(),'),
        isFalse,
      );
      expect(
        material.hasMatch('    leading: PhosphorIconsFill.heart,'),
        isFalse,
      );
      expect(
        material.hasMatch('    if (libraryIcons.containsKey(k)) {'),
        isFalse,
      );
    });

    test('the Material font still ships, because the framework draws from it', () {
      // No `Icons.` remaining does NOT make `uses-material-design` dead weight: several Flutter
      // widgets in this tree instantiate MaterialIcons themselves, with no source reference for
      // the rule above to see. Dropping the flag would blank all of these at once:
      //
      //   AppBar / BackButton          the automatic leading arrow on 45 screens
      //   DropdownButton / DropdownMenu the caret, and the menu's own check marks
      //   PopupMenuButton              `Icons.adaptive.more`
      //   ExpansionTile                the expand chevron
      //   showDatePicker               calendar, edit and month-paging arrows
      //   Drawer / Scaffold            the hamburger the shell does not supply itself
      //   TextField / SelectableText   the selection toolbar and magnifier affordances
      //
      // Phosphor is an ADDITIONAL font, not a replacement for that one.
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(
        RegExp(
          r'^\s*uses-material-design:\s*true\s*$',
          multiLine: true,
        ).hasMatch(pubspec),
        isTrue,
        reason:
            'Flutter widgets this app uses draw MaterialIcons internally — see '
            'the list above before removing the flag',
      );
    });
  });

  test('no source file carries a raw NUL byte', () {
    // One did: a sentinel written as a literal `\x00` rather than the escape. Dart reads both the
    // same way, but git calls the file binary — no diff, no line-ending normalisation, and a
    // review that shows "Binary file differs" instead of the change.
    // `test/` is included deliberately. The first version of this check scanned `lib/` alone,
    // which is exactly why it could not see the NUL that later appeared in its OWN reason string.
    // A source rule that exempts the file the rule is written in is not a rule.
    final binary = [
      for (final file in [...dartFiles(), ...testFiles()])
        if (file.readAsBytesSync().contains(0)) rel(file),
    ];
    expect(binary, isEmpty, reason: 'write the escape, not the byte itself');
  });
}
