import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;

import 'package:chordia_api/chordia_api.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/providers.dart';
import 'semver.dart';

/// One file on a release.
class ReleaseDownload {
  const ReleaseDownload({
    required this.filename,
    required this.url,
    required this.sizeBytes,
  });

  final String filename;
  final String url;
  final int sizeBytes;

  Map<String, Object?> toJson() => {
    'filename': filename,
    'url': url,
    'size_bytes': sizeBytes,
  };
}

/// What `GET /v1/mobile/latest` says the newest Android build is.
///
/// Read by hand rather than through the generated `DesktopRelease` model, and that is deliberate:
/// this is the one component in the app that has to keep working on installs nobody has updated in
/// a year. The generated model rejects a `platform` value it does not know, so the day the release
/// feed grows a variant, every old install would start throwing here — in the exact code path whose
/// job is to tell those installs there is something newer. This reads the three fields the prompt
/// draws and ignores everything else, including `platform`: which phone an APK is for is in its
/// filename.
class AppRelease {
  const AppRelease({
    required this.version,
    required this.notesUrl,
    this.downloads = const [],
  });

  /// `0.2.0`, without a leading `v`.
  final String version;

  /// The GitHub release page, for the notes.
  final String notesUrl;

  /// The release's APKs, in the Hub's order: the universal build first, the one that installs on any
  /// device. All of them are kept, and so cached, rather than the one this phone wants: a backup
  /// can put the cached answer on a different phone.
  final List<ReleaseDownload> downloads;

  /// The APK to offer a phone that runs [abi], or null on a release that carries none.
  ///
  /// The build for that ABI alone when there is one. It is the same app at about a third of the
  /// size, and since every APK of a release has the same version code, it installs over the
  /// universal build just as well as the other way round. Anything else gets the universal build.
  ReleaseDownload? downloadFor(Abi abi) {
    final suffix = switch (abi) {
      Abi.androidArm64 => '-arm64-v8a.apk',
      Abi.androidArm => '-armeabi-v7a.apk',
      _ => null,
    };
    if (suffix != null) {
      for (final download in downloads) {
        if (download.filename.toLowerCase().endsWith(suffix)) return download;
      }
    }
    return downloads.firstOrNull;
  }

  static AppRelease? fromJson(Object? value) {
    if (value is! Map) return null;
    final json = value.cast<String, Object?>();
    final version = json['version'];
    final notes = json['notes_url'];
    if (version is! String || notes is! String) return null;

    final entries = json['downloads'];
    final downloads = <ReleaseDownload>[];
    if (entries is List) {
      for (final entry in entries) {
        if (entry is! Map) continue;
        final row = entry.cast<String, Object?>();
        final url = row['url'];
        final filename = row['filename'];
        if (url is! String || filename is! String) continue;
        if (!filename.toLowerCase().endsWith('.apk')) continue;
        final size = row['size_bytes'];
        downloads.add(
          ReleaseDownload(
            filename: filename,
            url: url,
            sizeBytes: size is int ? size : 0,
          ),
        );
      }
    }
    return AppRelease(version: version, notesUrl: notes, downloads: downloads);
  }

  Map<String, Object?> toJson() => {
    'version': version,
    'notes_url': notesUrl,
    'downloads': [for (final download in downloads) download.toJson()],
  };
}

/// Where the release feed comes from. A function so the Hub client, which comes and goes with the
/// active server, is read at call time rather than held.
typedef ReleaseFeed = Future<AppRelease?> Function();

/// Reads the feed off a Hub.
///
/// Unauthenticated on purpose: the endpoint is public, and an update check that only worked while
/// signed in would go quiet for exactly the person whose session has expired because their build is
/// too old to refresh it.
ReleaseFeed hubReleaseFeed(HubClient hub) =>
    () =>
        hub.get('/v1/mobile/latest', AppRelease.fromJson, authenticated: false);

/// The feed answered, but with no release in it.
///
/// What the Hub serves while GitHub is out of its reach: a well-formed document whose version is
/// empty. It is a failed read rather than news, and must not pass for "nothing newer".
class NoReleaseException implements Exception {
  const NoReleaseException();
}

/// Decides whether to prompt, and remembers what has been said no to.
///
/// Pure but for the two callbacks, so the rules — how often to ask GitHub, what counts as newer,
/// what a dismissal covers — are testable without a database, a Hub or a widget.
class UpdateChecker {
  UpdateChecker({
    required this.currentVersion,
    required this.fetch,
    required this.read,
    required this.write,
    required this.now,
    this.interval = const Duration(hours: 24),
  });

  /// What this install reports itself as, from `package_info_plus`.
  final String currentVersion;

  final ReleaseFeed fetch;
  final Future<String?> Function(String key) read;
  final Future<void> Function(String key, String value) write;

  /// Epoch milliseconds. Injected so a test can move time without sleeping.
  final int Function() now;

  /// How long a fetched answer stands before the feed is asked again.
  final Duration interval;

  /// The last answer from the feed, so a launch inside [interval] still knows about a pending
  /// update instead of going quiet until tomorrow.
  static const latestKey = 'update.latest';

  /// When the feed was last read, epoch milliseconds.
  static const checkedAtKey = 'update.checked_at';

  /// The newest version the user has said no to.
  static const dismissedKey = 'update.dismissed';

  /// Whether [interval] has passed since the feed was last read.
  Future<bool> isDue() async {
    final checkedAt = int.tryParse(await read(checkedAtKey) ?? '') ?? 0;
    return now() - checkedAt >= interval.inMilliseconds;
  }

  /// The release to offer, or null when there is nothing to say.
  Future<AppRelease?> check() async {
    var release = AppRelease.fromJson(_decode(await read(latestKey)));

    if (await isDue()) {
      try {
        release = await _readFeed();
      } on Object {
        // Nothing to report and nothing to say: an update check is the one background errand that
        // must never surface an error at somebody. The cached answer, if there is one, still
        // stands.
      }
    }

    if (release == null) return null;
    if (!isNewer(candidate: release.version, current: currentVersion)) {
      return null;
    }

    // A dismissal covers that version and everything up to it, never what comes after. Storing the
    // version rather than a flag is what makes "never nag" and "still tell me about the next one"
    // the same rule.
    final dismissed = await read(dismissedKey);
    if (dismissed != null &&
        !isNewer(candidate: release.version, current: dismissed)) {
      return null;
    }
    return release;
  }

  /// The release that is newer than this install, or null when this install is the newest.
  ///
  /// What the button in settings calls, so it differs from [check] in every way that asking on
  /// purpose differs from being told. It reads the feed whatever [interval] says; it offers a
  /// version that was declined before; and it throws when the feed cannot be read, because
  /// "you're on the latest version" is not something to say on a guess.
  Future<AppRelease?> checkNow() async {
    final release = await _readFeed();
    return isNewer(candidate: release.version, current: currentVersion)
        ? release
        : null;
  }

  /// Reads the feed and remembers its answer.
  Future<AppRelease> _readFeed() async {
    final fetched = await fetch();
    if (fetched == null || SemVer.tryParse(fetched.version) == null) {
      throw const NoReleaseException();
    }
    await write(latestKey, jsonEncode(fetched.toJson()));
    // Stamped only on a successful read. A Hub that is unreachable — which on a phone is the
    // normal case, not the exception — is retried on the next launch rather than locked out for a
    // day by its own failure.
    await write(checkedAtKey, now().toString());
    return fetched;
  }

  /// Records that this version was declined.
  Future<void> dismiss(String version) => write(dismissedKey, version);

  static Object? _decode(String? raw) {
    if (raw == null) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      // A half-written or older-shaped cache entry is simply not an answer. Returning null puts
      // the checker back on the fetch path, which overwrites it.
      return null;
    }
  }
}

/// This install's version name — `0.2.0`, or `0.2.0-dev` on the dev flavour.
///
/// A provider rather than a direct call so tests, which have no platform channel to answer
/// `PackageInfo`, can say what is running.
final appVersionProvider = FutureProvider<String>(
  (ref) async => (await PackageInfo.fromPlatform()).version,
);

/// What this phone runs the app as, which is what its next APK has to be built for.
///
/// The ABI of this process rather than the best one the phone has: what is running now is proof
/// that the phone runs it. Overridden in tests, which run on a computer.
final deviceAbiProvider = Provider<Abi>((ref) => Abi.current());

/// The release feed of the active hub, or null when there is no hub to ask.
final releaseFeedProvider = Provider<ReleaseFeed?>((ref) {
  final hub = ref.watch(hubClientProvider);
  return hub == null ? null : hubReleaseFeed(hub);
});

/// Opens a URL in the browser. Overridden in tests, which have no browser.
final openExternalUrlProvider = Provider<Future<void> Function(Uri)>(
  (ref) => (url) async {
    await launchUrl(url, mode: LaunchMode.externalApplication);
  },
);

/// The update to offer right now, or null.
///
/// Built when the gate first watches it, which is on launch, and looked at again whenever the app
/// comes back to the foreground: while the audio service runs, it keeps the app alive after it is
/// closed, so opening it again is often not a launch at all. The once-a-day rule lives in
/// [UpdateChecker] rather than in a timer, so neither of them asks more often than that.
final updateProvider = AsyncNotifierProvider<UpdateController, AppRelease?>(
  UpdateController.new,
);

class UpdateController extends AsyncNotifier<AppRelease?> {
  UpdateChecker? _checker;

  @override
  Future<AppRelease?> build() async {
    _checker = null;
    final feed = ref.watch(releaseFeedProvider);
    if (feed == null) return null;

    final lifecycle = AppLifecycleListener(onResume: _onResume);
    ref.onDispose(lifecycle.dispose);

    final kv = ref.watch(kvDaoProvider);
    final checker = UpdateChecker(
      currentVersion: await ref.watch(appVersionProvider.future),
      fetch: feed,
      read: kv.read,
      write: kv.write,
      now: () => DateTime.now().millisecondsSinceEpoch,
    );
    _checker = checker;
    return checker.check();
  }

  /// The app is back on screen, which is as close to a launch as a day of music gets.
  Future<void> _onResume() async {
    final checker = _checker;
    // Still loading means the launch's own check is on its way.
    if (checker == null || state.isLoading || !await checker.isDue()) return;
    final release = await checker.check();
    // Still due: the feed could not be read, so there is no news — and putting the cached release
    // back up would undo a swipe every time somebody came back to the app offline.
    if (await checker.isDue()) return;
    // Another hub took over while this one was being asked, or the app is gone.
    if (!ref.mounted || !identical(checker, _checker)) return;
    state = AsyncData(release);
  }

  /// Asks now, and puts the prompt up when there is something newer.
  ///
  /// Returns that release, or null when this install is the newest. Throws when the feed could not
  /// be read, which the button has to say out loud.
  Future<AppRelease?> checkNow() async {
    // The launch's check first: it is what makes the checker, and its answer must not land on top
    // of this one.
    await future;
    final checker = _checker;
    if (checker == null) throw const NoReleaseException();
    final release = await checker.checkNow();
    if (identical(checker, _checker)) state = AsyncData(release);
    return release;
  }

  /// Takes the prompt off screen for this launch without recording a refusal.
  ///
  /// What a swipe or a tap on Download means: the release is still newer, and the next launch
  /// should say so again.
  void hide() => state = const AsyncData(null);

  /// Says no to the offered version, for good — until a newer one exists.
  Future<void> dismiss() async {
    final release = state.value;
    if (release == null) return;
    // Off screen first: the sheet closes on the frame the tap is handled, not when the write
    // lands. The write cannot fail in a way the user could act on anyway.
    state = const AsyncData(null);
    await _checker?.dismiss(release.version);
  }
}
