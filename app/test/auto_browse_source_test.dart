import 'dart:io';

import 'package:chordia_api/chordia_api.dart';
import 'package:chordia_db/chordia_db.dart';
import 'package:chordia_mobile/data/playback/auto_browse_source.dart';
import 'package:chordia_net/chordia_net.dart';
import 'package:chordia_player/chordia_player.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// What a car sees when the Hub answers but a request for the rows' artwork fails.
///
/// A shelf promises an empty list rather than an error, because a driver can do nothing with one.
/// The rows are built after the Hub has answered, so a failure there has to be caught as well.
void main() {
  late ChordiaDatabase db;
  late _CannedHub hub;

  setUp(() {
    db = ChordiaDatabase(NativeDatabase.memory());
    hub = _CannedHub();
  });

  tearDown(() async {
    hub.close();
    await db.close();
  });

  HubAutoBrowseSource sourceWith(
    Future<File?> Function(String sha256, int width) artFile,
  ) => HubAutoBrowseSource(
    hub: () => hub,
    downloads: db.downloadsDao,
    artFile: artFile,
    labels: const AutoBrowseLabels(
      home: 'Home',
      library: 'Library',
      downloads: 'Downloads',
      playlists: 'Playlists',
      liked: 'Liked',
      recentlyAdded: 'Recently added',
    ),
  );

  final trackLists = {
    'a playlist': BrowseId.of(BrowseId.playlist, 'p-1'),
    'an album': BrowseId.of(BrowseId.album, 'al-1'),
    'liked songs': const BrowseId(BrowseId.liked),
    'a mix': BrowseId.of(BrowseId.mix, 'ar-1'),
  };

  for (final MapEntry(key: name, value: id) in trackLists.entries) {
    test('$name lists its tracks', () async {
      final rows = await sourceWith(
        (_, _) async => null,
      ).children(id, offset: 0, limit: 10);

      expect(rows.map((row) => row.title), ['Roads']);
    });

    test('$name is empty when its rows cannot be built', () async {
      final rows = await sourceWith(
        (_, _) async => throw const ApiException(
          status: 0,
          title: 'No connection',
          method: 'GET',
          path: '/v1/images',
        ),
      ).children(id, offset: 0, limit: 10);

      expect(rows, isEmpty);
    });
  }
}

/// A Hub that answers every request at once with the same one-track collection.
class _CannedHub extends HubClient {
  _CannedHub()
    : super(
        baseUrl: Uri.parse('http://hub.test'),
        sessions: SessionManager(
          hubId: 'test',
          store: MemorySessionStore(),
          refresher: (_) => throw StateError('nothing here signs in'),
        ),
        factory: PinnedHttpClientFactory(),
      );

  static final _track = {
    'id': 't-1',
    'title': 'Roads',
    'artist': 'Portishead',
    'content_hash': 'hash-t-1',
    'duration_ms': 240000,
    'library_id': 'lib-1',
    'track_ref': 'ref-t-1',
    'cover_url': '/v1/images/${'a' * 64}',
  };

  @override
  Future<T> get<T>(
    String path,
    T Function(Object?) decode, {
    Map<String, Object?>? query,
    bool authenticated = true,
  }) async => decode(switch (path) {
    '/v1/me/liked' || '/v1/catalog/albums/al-1/tracks' => [_track],
    '/v1/playlists/p-1' => {
      'id': 'p-1',
      'name': 'Night drive',
      'owner': {'id': 'u-1', 'handle': 'someone', 'display_name': 'Someone'},
      'tracks': [_track],
    },
    '/v1/discovery/daily-mix/ar-1' => {
      'seed_artist_id': 'ar-1',
      'seed_artist_name': 'Portishead',
      'subtitle': 'Made for you',
      'title': 'Mix 1',
      'tracks': [_track],
    },
    _ => throw StateError('unexpected request: $path'),
  });
}
