import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;

import 'package:chordia_api/chordia_api.dart';
import 'package:chordia_db/chordia_db.dart';
import 'package:chordia_mobile/app/providers.dart';
import 'package:chordia_mobile/features/settings/settings_screen.dart';
import 'package:chordia_mobile/features/update/semver.dart';
import 'package:chordia_mobile/features/update/update_check.dart';
import 'package:chordia_mobile/features/update/update_section.dart';
import 'package:chordia_mobile/features/update/update_sheet.dart';
import 'package:chordia_mobile/i18n/translations.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Loaded once, in real async: `testWidgets` runs inside a fake-async zone where an asset read
/// never completes, so the catalogs have to be in hand before the first pump.
late Translations translations;

/// A day, in the milliseconds the checker counts in.
const _day = 24 * 60 * 60 * 1000;

AppRelease release(String version) => AppRelease(
  version: version,
  notesUrl: 'https://example.invalid/releases/v$version',
  downloads: const [
    ReleaseDownload(
      filename: 'chordia-universal.apk',
      url: 'https://example.invalid/chordia-universal.apk',
      sizeBytes: 41000000,
    ),
  ],
);

/// The feed's answer for a release as CI publishes it, in the Hub's order, with a file among the
/// APKs that is none.
const _fullFeed = '''
{
  "version": "1.1.0",
  "notes_url": "https://example.invalid/notes",
  "published_at": 1787039385000,
  "checksums_url": "https://example.invalid/SHA256SUMS",
  "downloads": [
    {"platform": "android_apk", "filename": "chordia-1.1.0-universal-mapping.txt",
     "url": "https://example.invalid/mapping.txt", "size_bytes": 900},
    {"platform": "android_apk", "filename": "chordia-1.1.0-universal.apk",
     "url": "https://example.invalid/universal.apk", "size_bytes": 76000000},
    {"platform": "android_apk", "filename": "chordia-1.1.0-arm64-v8a.apk",
     "url": "https://example.invalid/arm64.apk", "size_bytes": 27000000},
    {"platform": "android_apk", "filename": "chordia-1.1.0-armeabi-v7a.apk",
     "url": "https://example.invalid/arm32.apk", "size_bytes": 25000000}
  ]
}
''';

AppRelease fullRelease() => AppRelease.fromJson(jsonDecode(_fullFeed))!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    translations = await Translations.load('en', bundle: rootBundle);
  });

  group('version precedence', () {
    test('the ordinary case is a numeric comparison, field by field', () {
      expect(isNewer(candidate: '0.2.0', current: '0.1.9'), isTrue);
      expect(isNewer(candidate: '0.10.0', current: '0.9.0'), isTrue);
      // Not a string comparison: '0.10.0' sorts before '0.9.0' as text, and a version check that
      // got this wrong would stop offering updates the moment a minor hit double digits.
      expect(isNewer(candidate: '0.9.0', current: '0.10.0'), isFalse);
      expect(isNewer(candidate: '1.0.0', current: '0.99.99'), isTrue);
    });

    test('a pre-release ranks below the release it leads to', () {
      // The dev flavour ships `versionNameSuffix = "-dev"`, so this is the shape a developer's
      // phone actually reports — and 0.2.0 really is newer than 0.2.0-dev.
      expect(isNewer(candidate: '0.2.0', current: '0.2.0-dev'), isTrue);
      expect(isNewer(candidate: '0.2.0-dev', current: '0.2.0'), isFalse);
      expect(isNewer(candidate: '0.2.0-rc.1', current: '0.1.9'), isTrue);
    });

    test('pre-release identifiers compare by the spec, not alphabetically', () {
      // Numeric identifiers compare numerically, so rc.10 follows rc.9. As text it would not.
      expect(isNewer(candidate: '1.0.0-rc.10', current: '1.0.0-rc.9'), isTrue);
      expect(isNewer(candidate: '1.0.0-rc.9', current: '1.0.0-rc.10'), isFalse);
      // A numeric identifier ranks below an alphanumeric one at the same position.
      expect(isNewer(candidate: '1.0.0-alpha', current: '1.0.0-1'), isTrue);
      // Where one list runs out first, the shorter ranks lower.
      expect(
        isNewer(candidate: '1.0.0-alpha.1', current: '1.0.0-alpha'),
        isTrue,
      );
      expect(
        isNewer(candidate: '1.0.0-beta', current: '1.0.0-alpha.99'),
        isTrue,
      );
    });

    test('build metadata takes no part in precedence', () {
      // Same version, different builds: neither is newer, in either direction. A checker that
      // compared the metadata would prompt on every CI rebuild of the same release.
      expect(isNewer(candidate: '1.0.0+2', current: '1.0.0+1'), isFalse);
      expect(isNewer(candidate: '1.0.0+1', current: '1.0.0+2'), isFalse);
      expect(SemVer.tryParse('1.0.0+build.5'), SemVer.tryParse('1.0.0'));
      // Metadata is stripped before the pre-release split, so it cannot leak into an identifier.
      expect(
        SemVer.tryParse('1.0.0-rc.1+build.5'),
        SemVer.tryParse('1.0.0-rc.1'),
      );
      expect(isNewer(candidate: '1.0.1+1', current: '1.0.0+9'), isTrue);
    });

    test('a leading v and a missing patch are read, junk is not', () {
      // The two sides come from different places — a GitHub tag and Android's versionName — and
      // only one of them has ever carried a `v`.
      expect(SemVer.tryParse('v1.2.3'), SemVer.tryParse('1.2.3'));
      expect(SemVer.tryParse('1.2'), SemVer.tryParse('1.2.0'));
      for (final junk in ['', '   ', 'latest', '1.x.0', '1.2.3.4', '1.2.3-']) {
        expect(SemVer.tryParse(junk), isNull, reason: junk);
      }
      // Unparseable on either side means no prompt, never a prompt on a guess.
      expect(isNewer(candidate: '', current: '1.0.0'), isFalse);
      expect(isNewer(candidate: '2.0.0', current: 'not-a-version'), isFalse);
    });
  });

  group('what gets prompted', () {
    test('an older or equal release says nothing', () {
      final store = _Store();
      for (final version in ['0.9.0', '1.0.0', '1.0.0+7']) {
        expect(
          store.checker(current: '1.0.0', feed: release(version)).check(),
          completion(isNull),
          reason: version,
        );
      }
    });

    test('a newer release is offered, once the feed has been read', () async {
      final store = _Store();
      final found = await store
          .checker(current: '1.0.0', feed: release('1.1.0'))
          .check();

      expect(found?.version, '1.1.0');
      expect(
        found?.downloadFor(Abi.androidArm64)?.url,
        endsWith('chordia-universal.apk'),
      );
      // Cached, so the next launch knows about it without spending another GitHub request.
      expect(store.values[UpdateChecker.latestKey], isNotNull);
      expect(store.values[UpdateChecker.checkedAtKey], isNotNull);
    });

    test(
      'a dismissed version stays dismissed, and a newer one still prompts',
      () async {
        final store = _Store();
        final checker = store.checker(current: '1.0.0', feed: release('1.1.0'));

        expect((await checker.check())?.version, '1.1.0');
        await checker.dismiss('1.1.0');

        // Same release, a day later, a fresh checker — the phone was relaunched. The point of
        // storing the version rather than a flag is that this stays quiet indefinitely.
        store.clock += _day * 30;
        final again = store.checker(current: '1.0.0', feed: release('1.1.0'));
        expect(await again.check(), isNull);

        // The next release is not covered by that refusal.
        store.clock += _day;
        final next = store.checker(current: '1.0.0', feed: release('1.2.0'));
        expect((await next.check())?.version, '1.2.0');

        // And a *pre-release* of the dismissed version is not newer than it, so it stays quiet —
        // the comparison is precedence, not string inequality.
        store.clock += _day;
        final pre = store.checker(
          current: '1.0.0',
          feed: release('1.1.0-rc.2'),
        );
        expect(await pre.check(), isNull);
      },
    );

    test(
      'the feed is read once a day, and the cached answer covers the rest',
      () async {
        final store = _Store();
        var reads = 0;
        UpdateChecker build() => store.checker(
          current: '1.0.0',
          feed: release('1.1.0'),
          onFetch: () => reads++,
        );

        expect((await build().check())?.version, '1.1.0');
        expect(reads, 1);

        // Two more launches inside the day. The prompt still appears — a pending update does not go
        // quiet until tomorrow just because the feed was already read — but GitHub is not asked
        // again, which is the whole reason the interval exists.
        store.clock += 60 * 60 * 1000;
        expect((await build().check())?.version, '1.1.0');
        store.clock += 60 * 60 * 1000;
        expect((await build().check())?.version, '1.1.0');
        expect(reads, 1);

        store.clock += _day;
        expect((await build().check())?.version, '1.1.0');
        expect(reads, 2);

        // The button in settings does not wait for tomorrow.
        expect((await build().checkNow())?.version, '1.1.0');
        expect(reads, 3);
      },
    );

    test(
      'a feed that fails is silent, and is retried on the next launch',
      () async {
        final store = _Store();
        var attempts = 0;
        Future<AppRelease?> failing() {
          attempts++;
          throw const SocketExceptionStandIn();
        }

        final checker = UpdateChecker(
          currentVersion: '1.0.0',
          fetch: failing,
          read: store.read,
          write: store.write,
          now: () => store.clock,
        );
        expect(await checker.check(), isNull);
        expect(attempts, 1);
        // No timestamp was written, so the failure does not lock the check out for a day. A phone
        // is offline far more often than a server is, and the common case must not cost a day.
        expect(store.values[UpdateChecker.checkedAtKey], isNull);

        expect(await checker.check(), isNull);
        expect(attempts, 2);
      },
    );

    test('a corrupt cache entry is ignored rather than thrown', () async {
      final store = _Store()..values[UpdateChecker.latestKey] = '{not json';
      // Half a write survived a process death. The checker has to treat that as "no cached
      // answer" — throwing here would take out the launch path it runs on.
      final checker = store.checker(current: '1.0.0', feed: release('1.1.0'));
      expect((await checker.check())?.version, '1.1.0');
    });
  });

  group('the release the Hub sends', () {
    test('its APKs are read in order, and other assets are skipped', () {
      final parsed = fullRelease();
      expect(parsed.version, '1.1.0');
      expect(
        [for (final d in parsed.downloads) (d.filename, d.sizeBytes)],
        [
          ('chordia-1.1.0-universal.apk', 76000000),
          ('chordia-1.1.0-arm64-v8a.apk', 27000000),
          ('chordia-1.1.0-armeabi-v7a.apk', 25000000),
        ],
      );
    });

    test('each phone is offered the APK built for it', () {
      String? offered(Abi abi) => fullRelease().downloadFor(abi)?.url;
      expect(offered(Abi.androidArm64), 'https://example.invalid/arm64.apk');
      expect(offered(Abi.androidArm), 'https://example.invalid/arm32.apk');
      // No build of its own, as on an emulator: the universal one carries this code too.
      expect(offered(Abi.androidX64), 'https://example.invalid/universal.apk');
    });

    test('without a build for the phone, it is offered the universal one', () {
      // Also what a cached answer from before the app kept every APK looks like.
      expect(
        release('1.1.0').downloadFor(Abi.androidArm64)?.filename,
        'chordia-universal.apk',
      );
      expect(_emptyFeed.downloadFor(Abi.androidArm64), isNull);
    });

    test('the cached answer still knows every APK', () async {
      final store = _Store();
      UpdateChecker checker() =>
          store.checker(current: '1.0.0', feed: fullRelease());
      await checker().check();
      expect(await checker().isDue(), isFalse);

      final cached = await checker().check();
      expect(
        cached?.downloadFor(Abi.androidArm64)?.url,
        'https://example.invalid/arm64.apk',
      );
      expect(
        cached?.downloadFor(Abi.androidX64)?.url,
        'https://example.invalid/universal.apk',
      );
    });

    test('a platform value this build has never heard of is not an error', () {
      // The reason this model is hand-read: an install from a year ago has to survive the release
      // feed growing a variant, because it is the build that most needs to be told to update.
      final parsed = AppRelease.fromJson(
        jsonDecode('''
        {
          "version": "9.0.0",
          "notes_url": "https://example.invalid/notes",
          "downloads": [
            {"platform": "android_aab_someday", "filename": "chordia.apk",
             "url": "https://example.invalid/x.apk", "size_bytes": 1}
          ]
        }
        '''),
      );
      expect(
        parsed?.downloadFor(Abi.androidArm64)?.url,
        'https://example.invalid/x.apk',
      );
    });

    test('an empty feed is nothing to say, not something to prompt', () async {
      // What the Hub serves when GitHub is unreachable: a well-formed release with no version.
      final store = _Store();
      final checker = store.checker(
        current: '1.0.0',
        feed: const AppRelease(
          version: '',
          notesUrl: 'https://example.invalid',
        ),
      );
      expect(await checker.check(), isNull);
    });

    test(
      'an empty feed neither replaces the last answer nor counts as a read',
      () async {
        final store = _Store();
        expect(
          (await store
                  .checker(current: '1.0.0', feed: release('1.1.0'))
                  .check())
              ?.version,
          '1.1.0',
        );
        store.clock += _day;
        final stamp = store.values[UpdateChecker.checkedAtKey];

        final checker = store.checker(current: '1.0.0', feed: _emptyFeed);
        // The release known since yesterday is still there to be offered…
        expect((await checker.check())?.version, '1.1.0');
        // …and the feed is asked again at the next launch, not tomorrow.
        expect(store.values[UpdateChecker.checkedAtKey], stamp);
        expect(await checker.isDue(), isTrue);
      },
    );
  });

  group('asking on purpose', () {
    test('a declined version is offered again', () async {
      final store = _Store();
      final checker = store.checker(current: '1.0.0', feed: release('1.1.0'));
      await checker.dismiss('1.1.0');

      // By itself the app stays quiet about it, for good.
      expect(await checker.check(), isNull);
      // Pressing the button is asking to hear about it.
      expect((await checker.checkNow())?.version, '1.1.0');
      // And having asked once is not asking to be told every day again.
      expect(await checker.check(), isNull);
    });

    test('the newest version has nothing to offer', () async {
      for (final version in ['0.9.0', '1.0.0']) {
        final checker = _Store().checker(
          current: '1.0.0',
          feed: release(version),
        );
        expect(await checker.checkNow(), isNull, reason: version);
      }
    });

    test(
      'a feed that cannot be read is an error, not "nothing newer"',
      () async {
        final store = _Store();
        final offline = UpdateChecker(
          currentVersion: '1.0.0',
          fetch: () async => throw const SocketExceptionStandIn(),
          read: store.read,
          write: store.write,
          now: () => store.clock,
        );
        await expectLater(
          offline.checkNow(),
          throwsA(isA<SocketExceptionStandIn>()),
        );
        // What the Hub serves while GitHub is out of its reach.
        await expectLater(
          store.checker(current: '1.0.0', feed: _emptyFeed).checkNow(),
          throwsA(isA<NoReleaseException>()),
        );
        expect(store.values, isEmpty);
      },
    );
  });

  group('the button in settings', () {
    testWidgets('it is on the settings screen', (tester) async {
      final database = ChordiaDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            translationsProvider.overrideWithValue(translations),
            databaseProvider.overrideWithValue(database),
            activeHubProvider.overrideWithValue(null),
            appVersionProvider.overrideWith((ref) async => '1.0.0'),
            releaseFeedProvider.overrideWithValue(null),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pump();
      await tester.scrollUntilVisible(find.text('Check now'), 100);
      expect(find.text('Version 1.0.0.'), findsOneWidget);
    });

    testWidgets('it brings back a version that was declined', (tester) async {
      final app = await _App.pump(tester, feed: () async => release('1.1.0'));
      await tester.tap(find.text('Not now'));
      await app.settle();
      expect(find.text('Chordia 1.1.0 is out'), findsNothing);
      expect(find.text('Version 1.0.0.'), findsOneWidget);

      await tester.tap(find.text('Check now'));
      await app.settle();
      // The prompt with its Download button, and the row saying what was found.
      expect(find.text('Download'), findsOneWidget);
      expect(find.text('Chordia 1.1.0 is out'), findsNWidgets(2));
    });

    testWidgets('it brings back a prompt that was swiped away', (tester) async {
      final app = await _App.pump(tester, feed: () async => release('1.1.0'));
      await tester.drag(find.byType(UpdateSheet), const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(find.byType(UpdateSheet), findsNothing);

      await tester.tap(find.text('Check now'));
      await app.settle();
      expect(find.byType(UpdateSheet), findsOneWidget);
    });

    testWidgets('it says so when this is the latest version', (tester) async {
      final app = await _App.pump(tester, feed: () async => release('1.0.0'));
      expect(find.text("You're on the latest version."), findsNothing);

      await tester.tap(find.text('Check now'));
      await app.settle();
      expect(find.text("You're on the latest version."), findsOneWidget);
      expect(find.byType(UpdateSheet), findsNothing);
    });

    testWidgets('it cannot be pressed twice while it is asking', (
      tester,
    ) async {
      var reads = 0;
      var answer = Completer<AppRelease?>()..complete(release('1.0.0'));
      final app = await _App.pump(
        tester,
        feed: () {
          reads++;
          return answer.future;
        },
      );
      expect(reads, 1);

      answer = Completer();
      await tester.tap(find.text('Check now'));
      await app.settle();
      expect(find.text('Checking…'), findsOneWidget);
      await tester.tap(find.text('Check now'));
      await app.settle();
      expect(reads, 2);

      answer.complete(release('1.0.0'));
      await app.settle();
      expect(find.text('Checking…'), findsNothing);
      await tester.tap(find.text('Check now'));
      await app.settle();
      expect(reads, 3);
    });

    testWidgets('it says why when it could not ask', (tester) async {
      Object failure = const ApiException(
        status: 0,
        title: 'Could not reach the server.',
        method: 'GET',
        path: '/v1/mobile/latest',
      );
      final app = await _App.pump(tester, feed: () async => throw failure);
      // Nobody asked yet, so nobody is told.
      expect(find.textContaining("Couldn't"), findsNothing);

      await tester.tap(find.text('Check now'));
      await app.settle();
      expect(
        find.text(
          "Couldn't check for updates. Couldn't reach the server. Check your connection and "
          'try again.',
        ),
        findsOneWidget,
      );

      failure = const NoReleaseException();
      await tester.tap(find.text('Check now'));
      await app.settle();
      expect(
        find.text(
          "Couldn't check for updates. The server is unavailable right now. Try again in a "
          'moment.',
        ),
        findsOneWidget,
      );
      expect(find.text("You're on the latest version."), findsNothing);
    });
  });

  group('coming back to an app that was never really closed', () {
    testWidgets('a day later it looks again, and not before', (tester) async {
      var reads = 0;
      var latest = '1.0.0';
      final app = await _App.pump(
        tester,
        feed: () async {
          reads++;
          return release(latest);
        },
      );
      expect(reads, 1);
      latest = '1.1.0';

      await app.leaveAndReturn();
      expect(reads, 1);
      expect(find.byType(UpdateSheet), findsNothing);

      await app.aDayPasses();
      await app.leaveAndReturn();
      expect(reads, 2);
      expect(find.byType(UpdateSheet), findsOneWidget);
    });

    testWidgets('coming back from the download does not ask again', (
      tester,
    ) async {
      final app = await _App.pump(tester, feed: () async => release('1.1.0'));
      // The browser opens over the app, which is a trip off screen and back.
      await tester.tap(find.text('Download'));
      await app.leaveAndReturn();
      expect(find.byType(UpdateSheet), findsNothing);
      expect(app.opened.single.toString(), endsWith('chordia-universal.apk'));
    });

    testWidgets('offline, it does not bring back what was swiped away', (
      tester,
    ) async {
      var offline = false;
      final app = await _App.pump(
        tester,
        feed: () async =>
            offline ? throw const SocketExceptionStandIn() : release('1.1.0'),
      );
      await tester.drag(find.byType(UpdateSheet), const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(find.byType(UpdateSheet), findsNothing);

      offline = true;
      await app.aDayPasses();
      await app.leaveAndReturn();
      expect(find.byType(UpdateSheet), findsNothing);

      // Back online the same day: now there is an answer to show.
      offline = false;
      await app.leaveAndReturn();
      expect(find.byType(UpdateSheet), findsOneWidget);
    });
  });

  group('the prompt on screen', () {
    testWidgets('it offers the notes and the download, and closes on Not now', (
      tester,
    ) async {
      final database = ChordiaDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final opened = <Uri>[];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            translationsProvider.overrideWithValue(translations),
            databaseProvider.overrideWithValue(database),
            appVersionProvider.overrideWith((ref) async => '1.0.0'),
            releaseFeedProvider.overrideWithValue(() async => release('1.1.0')),
            openExternalUrlProvider.overrideWithValue((url) async {
              opened.add(url);
            }),
          ],
          child: const MaterialApp(
            home: UpdateGate(child: Scaffold(body: Text('behind'))),
          ),
        ),
      );
      // Fixed frames rather than `pumpAndSettle`: the provider resolves across a few microtasks,
      // and settling waits for an animation clock that never goes quiet in this app.
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(find.text('Chordia 1.1.0 is out'), findsOneWidget);
      expect(find.text("You're on 1.0.0."), findsOneWidget);
      // The size is on screen because this is a 40 MB download somebody may be on mobile data for.
      expect(find.textContaining('39.1 MB'), findsOneWidget);
      // The app behind it is still there: the prompt is stacked, not pushed.
      expect(find.text('behind'), findsOneWidget);

      await tester.tap(find.text("What's new"));
      await tester.pump();
      expect(opened.single.toString(), contains('/releases/v1.1.0'));

      await tester.tap(find.text('Not now'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.text('Chordia 1.1.0 is out'), findsNothing);
      // Recorded, so the next launch does not ask again.
      expect(await database.kvDao.read(UpdateChecker.dismissedKey), '1.1.0');
    });

    testWidgets('it names and downloads the file that fits the phone', (
      tester,
    ) async {
      final app = await _App.pump(
        tester,
        feed: () async => fullRelease(),
        abi: Abi.androidArm64,
      );
      expect(
        find.textContaining('chordia-1.1.0-arm64-v8a.apk'),
        findsOneWidget,
      );
      expect(find.textContaining('25.7 MB'), findsOneWidget);

      await tester.tap(find.text('Download'));
      await app.settle();
      expect(app.opened.single.toString(), 'https://example.invalid/arm64.apk');
    });

    testWidgets('nothing is drawn when the running build is current', (
      tester,
    ) async {
      final database = ChordiaDatabase(NativeDatabase.memory());
      addTearDown(database.close);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            translationsProvider.overrideWithValue(translations),
            databaseProvider.overrideWithValue(database),
            appVersionProvider.overrideWith((ref) async => '1.1.0'),
            releaseFeedProvider.overrideWithValue(() async => release('1.1.0')),
          ],
          child: const MaterialApp(
            home: UpdateGate(child: Scaffold(body: Text('behind'))),
          ),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(find.text('behind'), findsOneWidget);
      expect(find.textContaining('is out'), findsNothing);
    });
  });
}

/// What the Hub serves while GitHub is out of its reach.
const _emptyFeed = AppRelease(version: '', notesUrl: 'https://example.invalid');

/// Version 1.0.0 of the app, with nothing on screen but the settings section and the prompt.
class _App {
  _App(this._tester, this._database, this.opened);

  final WidgetTester _tester;
  final ChordiaDatabase _database;

  /// What went to the browser.
  final List<Uri> opened;

  static Future<_App> pump(
    WidgetTester tester, {
    required ReleaseFeed feed,
    Abi? abi,
  }) async {
    final database = ChordiaDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final opened = <Uri>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          translationsProvider.overrideWithValue(translations),
          databaseProvider.overrideWithValue(database),
          appVersionProvider.overrideWith((ref) async => '1.0.0'),
          releaseFeedProvider.overrideWithValue(feed),
          if (abi != null) deviceAbiProvider.overrideWithValue(abi),
          openExternalUrlProvider.overrideWithValue((url) async {
            opened.add(url);
          }),
        ],
        child: const MaterialApp(
          home: UpdateGate(
            child: Scaffold(body: Column(children: [UpdateSection()])),
          ),
        ),
      ),
    );
    final app = _App(tester, database, opened);
    await app.settle();
    return app;
  }

  /// Fixed frames, for the reason the prompt's own tests give.
  Future<void> settle() async {
    for (var i = 0; i < 8; i++) {
      await _tester.pump(const Duration(milliseconds: 16));
    }
  }

  /// Makes the last read of the feed a day old.
  Future<void> aDayPasses() async {
    const key = UpdateChecker.checkedAtKey;
    final at = int.parse((await _database.kvDao.read(key))!);
    await _database.kvDao.write(key, '${at - _day}');
  }

  /// Off screen and back, in the steps Android takes.
  Future<void> leaveAndReturn() async {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      _tester.binding.handleAppLifecycleStateChanged(state);
    }
    await settle();
  }
}

/// The key-value store the checker persists through, in memory.
class _Store {
  final Map<String, String> values = {};

  /// Epoch milliseconds, moved by hand. Starts well past zero so "never checked" (0) is not
  /// accidentally inside the interval.
  int clock = 1787000000000;

  Future<String?> read(String key) async => values[key];

  Future<void> write(String key, String value) async => values[key] = value;

  UpdateChecker checker({
    required String current,
    required AppRelease feed,
    void Function()? onFetch,
  }) => UpdateChecker(
    currentVersion: current,
    fetch: () async {
      onFetch?.call();
      return feed;
    },
    read: read,
    write: write,
    now: () => clock,
  );
}

/// A transport failure, without dragging `dart:io` in for one throw.
class SocketExceptionStandIn implements Exception {
  const SocketExceptionStandIn();
}
