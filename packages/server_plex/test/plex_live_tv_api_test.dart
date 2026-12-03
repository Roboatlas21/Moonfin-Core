import 'dart:async';

import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:server_plex/src/api/plex_live_tv_api.dart';
import 'package:server_plex/src/api/plex_playback_api.dart';
import 'package:test/test.dart';

class _FakeServer extends Interceptor {
  _FakeServer(this.answer);

  final Object? Function(RequestOptions options) answer;
  final requests = <RequestOptions>[];
  bool Function(RequestOptions)? failWhen;
  int? Function()? failureStatus;
  final replies = <String, Object? Function(RequestOptions)>{};

  void fail(String path, int? status) {
    failWhen = (r) => r.uri.path == path;
    failureStatus = () => status;
  }

  int reads(String path) => requests.where((r) => r.uri.path == path).length;

  Map<String, dynamic>? tunerReply;
  Map<String, dynamic>? discoveryReply;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    if (failWhen?.call(options) == true) {
      final code = failureStatus?.call();
      handler.reject(DioException(
        requestOptions: options,
        type: code == null
            ? DioExceptionType.connectionError
            : DioExceptionType.badResponse,
        response: code == null
            ? null
            : Response(requestOptions: options, statusCode: code),
      ));
      return;
    }
    requests.add(options);
    final reply = options.uri.path.startsWith('/tv.plex.providers.epg.xmltv:2/')
        ? tunerReply
        : null;
    final discovery = options.uri.path == '/livetv/dvrs' ? discoveryReply : null;
    handler.resolve(Response(requestOptions: options, data: replies[options.uri.path]?.call(options) ?? discovery ?? reply ?? answer(options)));
  }
}

// One program showing on two channels, as the XMLTV guide lists it.
const _teletubbies = {
  'type': 'episode',
  'title': 'Episode 5',
  'grandparentTitle': 'Teletubbies',
  'summary': 'The Teletubbies learn gymnastics.',
  'index': 5,
  'parentIndex': 3,
  'Media': [
    {
      'beginsAt': 1792699380,
      'endsAt': 1792703040,
      'channelIdentifier': '4',
      'channelTitle': '4 USA Teletubbies',
      'premiere': '1',
      'onAir': true,
    },
    {
      'beginsAt': 1792710000,
      'endsAt': 1792713660,
      'channelIdentifier': '9',
      'channelTitle': '9 USA Barney',
    },
  ],
};

final _liveDvrTime = DateTime.utc(2026, 10, 22, 20, 30);

(Dio, _FakeServer) _server({
  bool secondDvr = false,
  DateTime? liveDvrAt,
  bool malformedDvrGrid = false,
  String Function()? machineId,
}) {
  final now = (liveDvrAt ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
  final server = _FakeServer(
    (options) => switch (options.uri.path) {
      '/identity' => {
        'MediaContainer': {'machineIdentifier': machineId?.call() ?? 'pms-machine-1'},
      },
      '/livetv/dvrs' => {
        'MediaContainer': {
          'Dvr': [
            {'key': '2', 'epgIdentifier': 'tv.plex.providers.epg.xmltv:2'},
            if (secondDvr)
              {'key': '3', 'epgIdentifier': 'tv.plex.providers.epg.xmltv:3'},
          ],
        },
      },
      '/tv.plex.providers.epg.xmltv:2/lineups/dvr/channels' => {
        'MediaContainer': {
          'Channel': [
            {
              'id': '4',
              'vcn': '4',
              'title': 'USA Teletubbies',
              'thumb': 'http://dispatcharr/logos/4',
            },
          ],
        },
      },
      '/tv.plex.providers.epg.xmltv:3/lineups/dvr/channels' => {
        'MediaContainer': {'Channel': [{'id': '7', 'title': 'Station Seven'}]},
      },
      '/lineups/plex/channels' || '/lineups/plex/channels/featured' => {
        'MediaContainer': {
          'Channel': [
            {
              'id': 'abc-66635fc0',
              'gridKey': 'provider-42',
              'vcn': '000',
              'title': 'CW Forever',
              'genreRatingKeys': [8, '7', 'blank', 'unknown'],
              'thumb': 'https://provider-static.plex.tv/cw.png',
            },
            // Present in All Channels, but deliberately absent from Featured.
            if (options.uri.path == '/lineups/plex/channels')
              {'id': 'news-extra', 'title': 'News Extra'},
            {'id': 'locked-1', 'title': 'Locked', 'drm': true},
          ],
        },
      },
      '/tv.plex.providers.epg.xmltv:3/grid' => {
        'MediaContainer': {'Metadata': []},
      },
      '/tv.plex.providers.epg.xmltv:2/grid' => {
        'MediaContainer': {
          'Metadata': malformedDvrGrid ? <String, dynamic>{} : liveDvrAt != null ? [
            {'title': 'Malformed listing', 'Media': {}},
            {..._teletubbies, 'Media': [
              for (final offset in [-3600, 0, 7200])
                {'channelIdentifier': '4', 'beginsAt': now + offset - 60,
                 'endsAt': now + offset + 60},
            ]},
          ] : [
            _teletubbies,
            {
              'type': 'movie',
              'title': 'SuperKitties',
              'Media': [
                {
                  'beginsAt': 1792703040,
                  'endsAt': 1792704540,
                  'channelIdentifier': '4',
                },
              ],
            },
          ],
        },
      },
      '/' => {
        'MediaProvider': {
          'Feature': [
            {
              'type': 'grid',
              'GridChannelFilter': [
                {'genreRatingKey': 7.0, 'title': ' News '},
                {'genreRatingKey': '8', 'title': 'Movies'},
                {'genreRatingKey': 'blank', 'title': '   '},
              ],
              'PromotedGridChannelFilter': [
                {'key': '/lineups/plex/channels/featured', 'title': 'Featured'},
              ],
            },
          ],
        },
      },
      '/media/subscriptions/scheduled' => {
        'MediaContainer': {
          'MediaGrabOperation': [
            {
              'id': 'once',
              'mediaSubscriptionID': 7,
              'mediaIndex': 0,
              'status': 'scheduled',
              'provider': 'tv.plex.providers.epg.xmltv:2',
              'Metadata': _teletubbies,
            },
            {
              'id': 'weekly',
              'mediaSubscriptionID': 8,
              'mediaIndex': 1,
              'status': 'inprogress',
              'provider': 'tv.plex.providers.epg.xmltv:2',
              'Metadata': {..._teletubbies, 'grandparentSubscriptionID': '8'},
            },
          ],
        },
      },
      '/media/subscriptions/template' => {
        'MediaContainer': {
          'SubscriptionTemplate': [
            {
              'MediaSubscription': [
                {
                  'type': 4,
                  'parameters': 'hints%5Btype%5D=4',
                  'targetLibrarySectionID': 2,
                  'targetSectionLocationID': 3,
                  'Setting': [
                    {'id': 'recordPartials', 'value': 'true'},
                    {'id': 'lineupChannel', 'value': ''},
                  ],
                },
                {
                  'type': 2,
                  'parameters': 'hints%5Btype%5D=2',
                  'Setting': [
                    {'id': 'onlyNewAirings', 'value': '1'},
                  ],
                },
              ],
            },
          ],
        },
      },
      '/media/subscriptions/8' => {
        'MediaContainer': {
          'MediaSubscription': [
            {
              'key': '8',
              'type': 2,
              'Setting': [
                {'id': 'onlyNewAirings', 'value': '1'},
              ],
            },
          ],
        },
      },
      '/livetv/dvrs/2/channels/4/tune' => {
        'MediaContainer': {
          'MediaSubscription': [
            {
              'MediaGrabOperation': [
                {
                  'Metadata': {
                    'key': '/livetv/sessions/f00d',
                    'ratingKey': '12345',
                  },
                },
              ],
            },
          ],
        },
      },
      '/grid' => {
        'MediaContainer': {
          'Metadata': [
            {
              'type': 'movie',
              'title': 'Law Abiding Citizen',
              'Media': [
                {'beginsAt': 1792699200, 'endsAt': 1792706400},
                {'beginsAt': 1792800000, 'endsAt': 1792807200},
              ],
            },
          ],
        },
      },
      '/hubs/sections/home/whatsOnNow' => {
        'MediaContainer': {
          'Hub': [
            {
              'Metadata': [
                {
                  'type': 'episode',
                  'title': 'Episode 2',
                  'grandparentTitle': 'Free TV show',
                  'Media': [
                    {'beginsAt': now - 60, 'endsAt': now + 3600,
                     'channelIdentifier': 'abc-66635fc0'},
                  ],
                },
              ],
            },
          ],
        },
      },
      _ => {'MediaContainer': <String, dynamic>{}},
    },
  );
  return (Dio()..interceptors.add(server), server);
}

Map<String, dynamic> _channels(List<Object?> rows, {int? size}) =>
    {'MediaContainer': {'Channel': rows, 'size': ?size}};

Map<String, dynamic> _schedule(String title, List<Map<String, dynamic>> airings) =>
    {'MediaContainer': {'Metadata': [{'title': title, 'Media': airings}]}};

const _airing = {'beginsAt': 1792699200, 'endsAt': 1792706400};

Matcher _httpError(int status) =>
    throwsA(isA<DioException>().having((e) => e.response?.statusCode, 'status', status));

extension on PlexLiveTvApi {
  Future<Map<String, dynamic>> testGuide([List<String>? ids]) => getGuide(
    startDate: DateTime.utc(2026, 10, 22),
    endDate: DateTime.utc(2026, 10, 23),
    channelIds: ids,
  );
}

void main() {
  const free = 'channel-plex-abc-66635fc0';
  const extra = 'channel-plex-news-extra';
  const tuner = 'channel-2-4';
  const other = 'channel-3-9';

  for (final denied in [false, true]) {
    test('browse uses the refreshed Free TV catalog after waiting for its tuner (denied: $denied)', () async {
      final (dio, server) = _server();
      final api = PlexLiveTvApi(dio);
      await api.getChannels();
      final entered = Completer<void>();
      final release = Completer<void>();
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.path.endsWith('/lineups/dvr/channels') && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
        handler.next(request);
      }));
      final browse = api.getChannels();
      await entered.future;
      if (denied) {
        server.fail('/lineups/plex/channels', 403);
      } else {
        server.replies['/lineups/plex/channels'] = (_) => _channels([{'id': 'replacement'}]);
      }
      final expected = [tuner, if (!denied) 'channel-plex-replacement'];
      expect((await api.getChannelGroups()).channels!.map((row) => row['Id']), expected);
      release.complete();
      expect((await browse)['Items'].map((row) => row['Id']), expected);
    });
  }

  for (final outageFirst in [false, true]) {
    test('group rows and tuner outage status come from the same read (outage first: $outageFirst)', () async {
      final (dio, server) = _server();
      final api = PlexLiveTvApi(dio);
      await api.getChannelGroups();
      final entered = Completer<void>();
      final release = Completer<void>();
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == '/') {
          entered.complete();
          await release.future;
        }
        handler.next(request);
      }));
      const path = '/tv.plex.providers.epg.xmltv:2/lineups/dvr/channels';
      if (outageFirst) server.fail(path, 503);
      final guide = api.getChannelGroups();
      await entered.future;
      if (outageFirst) {
        server.failWhen = null;
        server.tunerReply = _channels([{'id': '5'}]);
      } else {
        server.fail(path, 503);
      }
      final latest = (await api.getChannels())['Items'];
      release.complete();
      final published = await guide;
      expect(published.channels, latest);
      expect(published.partial, !outageFirst);
      expect(published.unresolvedChannelIds, outageFirst ? null : {tuner});
    });
  }

  test('the guide retains the latest tuner rows when identity is still loading', () async {
    const path = '/tv.plex.providers.epg.xmltv:2/lineups/dvr/channels';
    const replacement = 'channel-2-5';
    final (dio, _) = _server();
    final api = PlexLiveTvApi(dio);
    await api.getChannelGroups();
    final browseStarted = Completer<void>();
    final releaseBrowse = Completer<void>();
    final guideFailed = Completer<void>();
    final releaseIdentity = Completer<void>();
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
      if (request.uri.path == '/identity') await releaseIdentity.future;
      if (request.uri.path != path) return handler.next(request);
      if (!browseStarted.isCompleted) {
        browseStarted.complete();
        await releaseBrowse.future;
        return handler.resolve(Response(
          requestOptions: request,
          data: _channels([{'id': '5', 'title': 'News'}]),
        ));
      }
      handler.reject(DioException.badResponse(
        statusCode: 503,
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 503),
      ));
      guideFailed.complete();
    }));
    final browse = api.getChannels();
    await browseStarted.future;
    final guide = api.getChannelGroups();
    await guideFailed.future;
    await Future<void>.delayed(Duration.zero);
    releaseBrowse.complete();
    expect((await browse)['Items'].map((row) => row['Id']), contains(replacement));
    releaseIdentity.complete();
    final lineup = await guide;
    expect(lineup.channels!.map((row) => row['Id']), contains(replacement));
    expect(lineup.unresolvedChannelIds, {replacement});
  });

  test('an older cloud denial cannot erase the lineup retained by a newer outage', () async {
    const path = '/lineups/plex/channels';
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    final healthy = await api.getChannelGroups();
    server.fail(path, 503);
    expect((await api.getChannelGroups()).partial, isTrue);
    final entered = Completer<void>(), release = Completer<void>();
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
      if (request.uri.path == path && !entered.isCompleted) {
        entered.complete();
        await release.future;
        handler.reject(DioException(requestOptions: request,
            response: Response(requestOptions: request, statusCode: 403)));
      } else {
        handler.next(request);
      }
    }));
    final browse = api.getChannels();
    await entered.future;
    expect((await api.getChannelGroups()).channels, healthy.channels);
    release.complete();
    expect((await browse)['Items'], healthy.channels);
    expect((await api.getChannels())['Items'], healthy.channels);
  });

  for (final denied in [false, true]) {
    test('a guide load uses the latest catalog after a concurrent browse (denied: $denied)', () async {
      final (dio, server) = _server();
      final api = PlexLiveTvApi(dio);
      final warm = await api.getChannelGroups();
      expect(warm.channels, hasLength(3));
      final entered = Completer<void>(), release = Completer<void>();
      dio.interceptors.insert(
        0,
        InterceptorsWrapper(
          onRequest: (r, h) async {
            if (r.uri.path == '/' && !entered.isCompleted) {
              final metadata = server.answer(r);
              entered.complete();
              await release.future;
              h.resolve(Response(requestOptions: r, data: metadata));
              return;
            }
            h.next(r);
          },
        ),
      );
      server.fail('/lineups/plex/channels', 503);
      final guide = api.getChannelGroups();
      await entered.future.timeout(const Duration(seconds: 3));
      if (denied) {
        server.fail('/lineups/plex/channels', 403);
      } else {
        server.failWhen = null;
        server.replies['/lineups/plex/channels'] = (_) => _channels([
          {'id': 'jazz', 'genreRatingKeys': ['music']},
        ]);
        server.replies['/'] = (_) => {
          'MediaProvider': {
            'Feature': [
              {
                'type': 'grid',
                'GridChannelFilter': [
                  {'genreRatingKey': 'music', 'title': 'Music'},
                ],
              },
            ],
          },
        };
      }
      final expected = [tuner, if (!denied) 'channel-plex-jazz'];
      expect((await api.getChannels())['Items'], hasLength(expected.length));
      if (denied) {
        server.fail('/lineups/plex/channels', 503);
        expect((await api.getChannels())['Items'].single['Id'], tuner);
      }
      release.complete();
      final published = await guide;
      expect(published.channels!.map((c) => c['Id']), unorderedEquals(expected));
      expect(published.partial, denied);
      if (!denied) {
        expect(published.groupsByChannelId['channel-plex-jazz'], contains('Music'));
      }
    });
  }

  test('a Free TV catalog denial propagates with or without guide channel IDs', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio, cloudOnly: true);
    expect((await api.testGuide([free]))['Items'], isNotEmpty);

    server.fail('/lineups/plex/channels', 403);
    await Future.wait([
      expectLater(api.getChannelGroups(), _httpError(403)),
      expectLater(api.testGuide([free]), _httpError(403)),
      expectLater(api.testGuide(), _httpError(403)),
    ]);
  });

  test('an explicit Free TV guide reports catalog denial on its first request', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio, cloudOnly: true);
    server.fail('/lineups/plex/channels', 403);

    await expectLater(api.testGuide([free]), _httpError(403));
    expect(server.reads('/grid'), 0);
  });

  test('a warm Free TV guide still reports a wrapped certificate failure', () async {
    final (dio, _) = _server();
    final api = PlexLiveTvApi(dio, cloudOnly: true);
    expect((await api.getChannelGroups()).channels, hasLength(2));
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) {
      if (request.uri.path == '/lineups/plex/channels') {
        handler.reject(DioException(
          requestOptions: request,
          error: 'HandshakeException: CERTIFICATE_VERIFY_FAILED',
        ));
      } else {
        handler.next(request);
      }
    }));
    await expectLater(
      api.getChannelGroups(),
      throwsA(isA<DioException>().having((error) => error.error, 'cause', contains('CERTIFICATE_VERIFY_FAILED'))),
    );
  });

  test('a fresh cloud guide reports its certificate failure after access was denied', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio, cloudOnly: true);
    expect((await api.getChannelGroups()).channels, hasLength(2));
    const path = '/lineups/plex/channels';
    server.fail(path, 403);
    await expectLater(api.getChannelGroups(), _httpError(403));

    final certificateFailure = InterceptorsWrapper(onRequest: (request, handler) {
      if (request.uri.path == path) {
        handler.reject(DioException(
          requestOptions: request,
          type: DioExceptionType.badCertificate,
        ));
      } else {
        handler.next(request);
      }
    });
    dio.interceptors.insert(0, certificateFailure);
    await expectLater(
      api.getChannelGroups(),
      throwsA(isA<DioException>().having((e) => e.type, 'type', DioExceptionType.badCertificate)),
    );
    dio.interceptors.remove(certificateFailure);
    server.fail(path, 503);
    await expectLater(api.getChannelGroups(), _httpError(503));
    server.failWhen = null;
    expect((await api.getChannelGroups()).channels, hasLength(2));
  });

  for (final (status, recovered) in [(401, false), (403, false), (403, true)]) {
    test('pending cloud guide honors catalog denial until recovery ($status, recovered: $recovered)', () async {
      final (dio, server) = _server();
      final api = PlexLiveTvApi(dio, cloudOnly: true);
      await api.getChannelGroups();
      final metadataRequested = Completer<void>();
      final release = Completer<void>();
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == '/' && !metadataRequested.isCompleted) {
          metadataRequested.complete();
          await release.future;
        }
        handler.next(request);
      }));
      server.fail('/lineups/plex/channels', 503);
      final guide = api.getChannelGroups();
      await metadataRequested.future.timeout(const Duration(seconds: 3));
      server.fail('/lineups/plex/channels', status);
      await expectLater(api.getChannels(), _httpError(status));
      server.fail('/lineups/plex/channels', 503);
      await expectLater(api.getChannels(), _httpError(503));
      if (recovered) {
        server.failWhen = null;
        expect((await api.getChannels())['Items'], hasLength(2));
      }
      release.complete();
      if (recovered) {
        expect((await guide).channels, hasLength(2));
      } else {
        await expectLater(guide, _httpError(status));
        server.failWhen = null;
        final restored = await api.getChannelGroups();
        expect(restored.channels, hasLength(2));
        expect(restored.partial, isFalse);
      }
    });
  }

  test('a missing tuner channel list retains the channel and its healthy listings', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    expect((await api.getChannelGroups()).channels, hasLength(3));
    server.replies['/tv.plex.providers.epg.xmltv:2/lineups/dvr/channels'] =
        (_) => {'MediaContainer': <String, dynamic>{}};
    final lineup = await api.getChannelGroups();
    expect(lineup.channels!.any((c) => c['Id'] == tuner), isTrue);
    expect(lineup.partial, isTrue);
    final guide = await api.testGuide([tuner]);
    final listings = (guide['Items'] as List).map((p) => (p['ChannelId'], p['Name']));
    expect(listings, contains((tuner, 'Teletubbies')));
    expect(guide.containsKey('FailedChannelIds'), isFalse);
  });

  test('malformed provider metadata preserves Featured until a complete response removes it', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    final featured = (await api.getChannelGroups()).promoted;
    expect(featured, isNotNull);
    for (final features in [
      [null],
      [{}],
      [{'type': 'grid', 'PromotedGridChannelFilter': [null]}],
      [{'type': 'grid', 'PromotedGridChannelFilter': [{'key': '/lineups/plex/channels/featured'}]}],
    ]) {
      server.replies['/'] = (_) => {'MediaProvider': {'Feature': features}};
      final lineup = await api.getChannelGroups();
      expect(lineup.partial, isTrue);
      expect(lineup.promoted, same(featured));
    }
    server.replies['/'] = (_) => {'MediaProvider': {'Feature': []}};
    final empty = await api.getChannelGroups();
    expect(empty.partial, isFalse);
    expect(empty.promoted, isNull);
  });

  for (final denied in [true, false]) {
    test('Featured fetches fresh membership after a denied or empty catalog (denied: $denied)', () async {
      final (dio, server) = _server();
      final api = PlexLiveTvApi(dio);
      const catalog = '/lineups/plex/channels';
      const featuredPath = '/lineups/plex/channels/featured';
      final now = DateTime.utc(2026, 10, 22);
      final before = (await api.getChannelGroups()).promoted!;
      await before.refresh(() => now);
      expect(before.channelIds, {free});

      server.fail(catalog, 503);
      expect((await api.getChannelGroups()).promoted, same(before));
      if (denied) {
        server.failureStatus = () => 403;
      } else {
        server.failWhen = null;
        server.replies[catalog] = (_) => _channels([], size: 0);
      }
      expect((await api.getChannelGroups()).promoted, isNull);

      server.failWhen = null;
      server.replies.remove(catalog);
      server.replies[featuredPath] = (_) => _channels([{'id': 'news-extra'}]);
      final after = (await api.getChannelGroups()).promoted!;
      expect(after.expiresAt, isNull);
      await after.refresh(() => now);
      expect(after.channelIds, {extra});
      expect(server.reads(featuredPath), 2);
    });
  }

  test('a changed catalog keeps the old Featured picks until a refresh succeeds', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    final now = DateTime.utc(2026, 10, 22);
    final before = (await api.getChannelGroups()).promoted!;
    await before.refresh(() => now);
    server.replies['/lineups/plex/channels'] = (_) => _channels([
      {'id': 'abc-66635fc0'},
      {'id': 'replacement'},
    ]);
    server.fail('/lineups/plex/channels/featured', 503);
    final after = (await api.getChannelGroups()).promoted!;
    expect(after.expiresAt, isNull);
    await expectLater(after.refresh(() => now), throwsA(isA<DioException>()));
    expect(after.channelIds, {free});
  });

  test('partial Featured counts preserve the last verified membership', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    final featured = (await api.getChannelGroups()).promoted!;
    final instant = DateTime.now();
    const path = '/lineups/plex/channels/featured';
    server.replies[path] = (_) => _channels([
      {'id': 'abc-66635fc0'},
      {'id': 'news-extra'},
    ], size: 2);
    await featured.refresh(() => instant);
    expect(featured.channelIds, {free, extra});
    final expiry = featured.expiresAt;
    for (final malformed in [null, {}, {'id': ' '}, {'id': []}]) {
      server.replies[path] = (_) => _channels([{'id': 'news-extra'}, malformed], size: 2);
      await expectLater(featured.refresh(() => instant.add(const Duration(hours: 1))), throwsFormatException);
      expect(featured.channelIds, {free, extra});
      expect(featured.expiresAt, expiry);
    }
    server.replies[path] = (_) => _channels([
      {'id': 'abc-66635fc0'},
    ], size: 2);
    await expectLater(
      featured.refresh(() => instant.add(const Duration(hours: 1))),
      throwsA(isA<FormatException>()),
    );
    expect(featured.channelIds, {free, extra});
    server.replies[path] = (_) => {'MediaContainer': {'size': 0}};
    await featured.refresh(() => instant);
    expect(featured.channelIds, isEmpty);
  });

  test('channel and showing ids come apart again', () {
    expect(plexChannelOf('channel-2-4'), (source: '2', channel: '4'));
    expect(plexChannelOf('channel-plex-abc-66635fc0'), (
      source: 'plex',
      channel: 'abc-66635fc0',
    ));
    expect(plexChannelOf('1715'), isNull);
    expect(plexAiringOf('airing-plex-1792699380-abc-66635fc0'), (
      source: 'plex',
      beginsAt: 1792699380,
      channel: 'abc-66635fc0',
    ));
  });

  test(
    "the tuner's channels come first, numbered, then the free ones",
    () async {
      final (dio, _) = _server();
      final result = await PlexLiveTvApi(dio).getChannels();

      final channels = (result['Items'] as List).cast<Map>();
      expect(channels.map((c) => c['Id']), [
        'channel-2-4',
        'channel-plex-abc-66635fc0',
        'channel-plex-news-extra',
      ]);
      expect(channels.first, containsPair('ChannelNumber', '4'));
      expect(channels.first['Type'], 'TvChannel');
      expect(channels.first['PlexFavoriteSource'],
          'server://pms-machine-1/tv.plex.providers.epg.xmltv:2');
      expect(channels.first['PlexFavoriteId'], '4');
      expect(channels.last.containsKey('PlexFavoriteSource'), isFalse);
      expect(channels.last.containsKey('ChannelNumber'), isFalse);
      expect(result['TotalRecordCount'], 3);
    },
  );

  test('a delayed channel read uses the DVR provider discovered by a newer guide', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    final started = Completer<void>();
    final release = Completer<void>();
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
      if (request.path.endsWith('/lineups/dvr/channels') && !started.isCompleted) {
        started.complete();
        await release.future;
      }
      handler.next(request);
    }));
    final browse = api.getChannels();
    await started.future;
    server.discoveryReply = {'MediaContainer': {'Dvr': [
      {'key': '2', 'epgIdentifier': 'replacement'},
    ]}};
    server.replies['/replacement/lineups/dvr/channels'] = (_) => _channels([{'id': '4', 'title': 'Replacement'}]);
    final newer = (await api.getChannelGroups()).channels!.first;
    expect(newer['PlexFavoriteSource'], 'server://pms-machine-1/replacement');
    release.complete();
    expect((await browse)['Items'].first, newer);
  });

  test('a guide outage retains the tuner rows Browse verified during the refresh', () async {
    final (dio, _) = _server(secondDvr: true);
    final api = PlexLiveTvApi(dio);
    await api.getChannelGroups();
    final browseAtFirstTuner = Completer<void>();
    final guideAtSecondTuner = Completer<void>();
    final releaseBrowse = Completer<void>();
    final releaseGuide = Completer<void>();
    const firstTuner = '/tv.plex.providers.epg.xmltv:2/lineups/dvr/channels';
    const secondTuner = '/tv.plex.providers.epg.xmltv:3/lineups/dvr/channels';
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
      if (request.path == firstTuner) {
        if (browseAtFirstTuner.isCompleted) {
          handler.reject(DioException(
            requestOptions: request,
            type: DioExceptionType.badResponse,
            response: Response(requestOptions: request, statusCode: 503),
          ));
          return;
        }
        browseAtFirstTuner.complete();
        await releaseBrowse.future;
        handler.resolve(Response(requestOptions: request, data: _channels([{'id': '6'}])));
        return;
      }
      if (request.path == secondTuner && !guideAtSecondTuner.isCompleted) {
        guideAtSecondTuner.complete();
        await releaseGuide.future;
        handler.resolve(Response(requestOptions: request, data: _channels([{'id': '8'}])));
        return;
      }
      handler.next(request);
    }));

    final browse = api.getChannels();
    await browseAtFirstTuner.future;
    final guide = api.getChannelGroups();
    await guideAtSecondTuner.future;
    releaseBrowse.complete();
    final browseRows = (await browse)['Items'] as List;
    releaseGuide.complete();
    final lineup = await guide;
    expect(browseRows.map((row) => row['Id']), contains('channel-2-6'));
    expect(lineup.channels!.map((row) => row['Id']), containsAll(['channel-2-6', 'channel-3-8']));
    expect(lineup.groupsByChannelId, isNot(contains(tuner)));
    expect(lineup.unresolvedChannelIds, {'channel-2-6'});
  });

  test('replacing a PMS or losing contact with it cannot bind favorites to an old tuner', () async {
    var machine = 'first';
    final (dio, server) = _server(secondDvr: true, machineId: () => machine);
    final api = PlexLiveTvApi(dio);
    Future<Map> refresh() async => (await api.getChannelGroups()).channels!.first;
    final original = await refresh();
    expect(original['PlexFavoriteSource'], 'server://first/tv.plex.providers.epg.xmltv:2');
    server.fail('/livetv/dvrs', 503);
    expect(await refresh(), original);

    machine = 'replacement';
    final cached = await refresh();
    expect(cached['Id'], tuner);
    expect(cached.keys, isNot(contains('PlexFavoriteSource')));
    expect(cached.keys, isNot(contains('PlexFavoriteId')));
    server.failWhen = (r) => r.path == '/livetv/dvrs' || r.path == '/identity';
    expect((await refresh()).containsKey('PlexFavoriteSource'), isFalse);

    server.fail('/tv.plex.providers.epg.xmltv:3/lineups/dvr/channels', 503);
    final lineup = await api.getChannelGroups();
    const verified = 'server://replacement/tv.plex.providers.epg.xmltv:2';
    expect(lineup.channels!.first['PlexFavoriteSource'], verified);
    final retained = lineup.channels!.singleWhere((row) => row['Id'] == 'channel-3-7');
    expect(retained.containsKey('PlexFavoriteSource'), isFalse);
    final reads = server.reads('/identity');
    await api.getChannels();
    expect(server.reads('/identity'), reads);
    server.fail('/identity', 503);
    expect((await refresh()).containsKey('PlexFavoriteSource'), isFalse);
    server.failWhen = null;
    expect((await api.getChannels())['Items'].first['PlexFavoriteSource'], verified);
  });

  test('browsing a cached DVR distinguishes incomplete discovery from a removed tuner', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    final healthy = await api.getChannelGroups();
    Future<List> browse() async => [for (final row in (await api.getChannels())['Items'] as List) row['Id']];
    for (final container in <Map<String, dynamic>?>[
      null, {'Dvr': null}, {'size': null}, {'size': 1}, {'size': 1, 'Dvr': [{}]},
      {'Dvr': [{'epgIdentifier': 'tuner'}]}, {'Dvr': [{'key': '2', 'epgIdentifier': ' '}]},
    ]) {
      server.discoveryReply = {if (container != null) 'MediaContainer': container};
      final partial = await api.getChannelGroups();
      expect(partial.channels, healthy.channels);
      expect(partial.sources, healthy.sources);
      expect(partial.partial, isTrue);
      expect(partial.unresolvedChannelIds, {tuner});
    }
    server.discoveryReply = {'MediaContainer': {'Dvr': [{}, {'key': 2, 'epgIdentifier': 'tv.plex.providers.epg.xmltv:2'}]}};
    final cold = await PlexLiveTvApi(dio).getChannelGroups();
    expect(cold.partial, isTrue);
    expect(cold.channels, healthy.channels);

    for (final empty in <Map<String, dynamic>>[{}, {'size': 0}, {'Dvr': []}]) {
      server.discoveryReply = null;
      await api.getChannelGroups();
      server.discoveryReply = {'MediaContainer': empty};
      final lineup = await api.getChannelGroups();
      expect(lineup.partial, empty.isEmpty);
      expect(lineup.groupsByChannelId.containsKey(tuner), empty.isEmpty);
      if (empty.isNotEmpty) expect(lineup.sources, isEmpty);
      server.discoveryReply = null;
      final reads = server.reads('/livetv/dvrs');
      expect((await browse()).contains(tuner), empty.isEmpty);
      await browse();
      expect(server.reads('/livetv/dvrs') - reads, empty.isEmpty ? 1 : 0);
    }
    await api.getChannelGroups();
    server.discoveryReply = {'MediaContainer': <String, dynamic>{}};
    await api.getChannelGroups();
    server.fail('/livetv/dvrs', 503);
    expect(await browse(), contains(tuner));
    server.failWhen = null;
    final reads = server.reads('/livetv/dvrs');
    expect(await browse(), contains(tuner));
    expect((await api.getChannelGroups()).unresolvedChannelIds, {tuner});
    server.discoveryReply = {'MediaContainer': {'size': '0'}};
    expect(await browse(), isNot(contains(tuner)));
    expect(await browse(), isNot(contains(tuner)));
    expect(server.reads('/livetv/dvrs') - reads, 3);
  });

  test('incomplete discovery marks only unresolved tuner schedules for retry', () async {
    final (dio, server) = _server(secondDvr: true);
    final api = PlexLiveTvApi(dio);
    const missing = 'channel-2-4', empty = 'channel-3-7', free = 'channel-plex-abc-66635fc0';
    final guide = api.testGuide;
    await api.getChannelGroups();
    server.discoveryReply = {'MediaContainer': {'Dvr': [
      {'key': '2'}, {'key': '3', 'epgIdentifier': 'tv.plex.providers.epg.xmltv:3'},
    ]}};
    expect((await api.getChannelGroups()).unresolvedChannelIds, {missing});
    server.discoveryReply = {'MediaContainer': {'size': 2, 'Dvr': [
      {'key': '3', 'epgIdentifier': 'tv.plex.providers.epg.xmltv:3'},
    ]}};
    final shortened = await api.getChannelGroups();
    expect(shortened.partial, isTrue);
    expect(shortened.unresolvedChannelIds, {missing});
    expect(shortened.groupsByChannelId, contains(missing));
    final mixed = await guide([missing, empty, free]);
    expect(mixed['FailedChannelIds'], [missing]);
    expect((mixed['Items'] as List).map((row) => row['ChannelId']).toSet(), {free});
    expect((await guide())['FailedChannelIds'], [missing]);
    expect((await guide([empty])).containsKey('FailedChannelIds'), isFalse);
    server.discoveryReply = null;
    final recovered = await guide([missing]);
    expect(recovered.containsKey('FailedChannelIds'), isFalse);
    expect((recovered['Items'] as List).first['ChannelId'], missing);
  });

  test('a missing tuner envelope is retryable and a valid empty one is complete', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    final healthy = await api.getChannelGroups();
    Future<Map<String, dynamic>> guide() => api.testGuide([tuner, free]);

    for (final badRow in [null, {'Media': 'invalid'}, {'Media': [null]}]) {
      server.tunerReply = {'MediaContainer': {'size': 1, 'Metadata': [badRow]}};
      final mixed = await guide();
      expect(mixed['FailedChannelIds'], [tuner]);
      expect((mixed['Items'] as List).map((row) => row['ChannelId']).toSet(), {free});
      expect((await api.testGuide([tuner]))['FailedChannelIds'], [tuner]);
    }
    server.tunerReply = {};
    final partial = await api.getChannelGroups();
    expect(partial.partial, isTrue);
    expect(partial.sources, healthy.sources);
    expect((await guide())['FailedChannelIds'], ['channel-2-4']);

    for (final invalid in [
      {'Channel': [null]},
      {'Channel': [{'id': '5'}, {'id': ' '}]},
      {'size': 1},
    ]) {
      server.tunerReply = {'MediaContainer': invalid};
      final malformed = await api.getChannelGroups();
      expect(malformed.partial, isTrue);
      expect(malformed.channels, healthy.channels);
      expect(malformed.unresolvedChannelIds, {'channel-2-4'});
    }
    server.failWhen = (r) => r.uri.path.endsWith('/lineups/dvr/channels');
    server.failureStatus = () => 503;
    expect((await api.getChannelGroups()).channels, healthy.channels);
    server.failWhen = null;

    server.tunerReply = {'MediaContainer': {'size': '2', 'Channel': [{'id': '5'}]}};
    final shortened = await api.getChannelGroups();
    expect(shortened.partial, isTrue);
    expect(shortened.unresolvedChannelIds, {'channel-2-4'});
    expect(shortened.groupsByChannelId.keys, containsAll(['channel-2-4', 'channel-2-5']));
    final cold = await PlexLiveTvApi(dio).getChannelGroups();
    expect(cold.partial, isTrue);
    expect(cold.groupsByChannelId, contains('channel-2-5'));

    server.tunerReply = {'MediaContainer': {'size': 0, 'Channel': []}};
    final empty = await api.getChannelGroups();
    expect(empty.partial, isFalse);
    expect(empty.sources, isEmpty);
    expect((await guide()).containsKey('FailedChannelIds'), isFalse);
  });

  for (final (path, denied, healthy, program) in [
    ('/tv.plex.providers.epg.xmltv:3/grid', [other], [tuner, free], 'airing-3-1792699380-9'),
    ('/grid', [free], [tuner, extra], 'airing-plex-1792699200-abc-66635fc0'),
    ('/livetv/dvrs', [tuner, 'channel-2-9'], [free], 'airing-2-1792699380-4'),
    ('/lineups/plex/channels', [free, extra], [tuner], 'airing-plex-1792699200-abc-66635fc0'),
  ]) {
    test('guide scopes a 403 from $path and propagates a 401', () async {
      final (dio, server) = _server(secondDvr: true);
      final api = PlexLiveTvApi(dio);
      bool affected(RequestOptions r) => r.uri.path == path &&
          (path != '/grid' || r.queryParameters['channelGridKey'] == 'provider-42');
      var failedReads = 0;
      server.failWhen = (r) {
        if (!affected(r)) return false;
        failedReads++;
        return true;
      };
      server.failureStatus = () => 403;
      for (final station in healthy) {
        final partial = await api.testGuide([station, ...denied]);
        expect(partial['FailedChannelIds'], unorderedEquals(denied));
        expect((partial['Items'] as List).map((p) => p['ChannelId']).toSet(), {station});
      }
      if (path.endsWith(':3/grid')) {
        final before = failedReads;
        expect((await api.testGuide([tuner])).containsKey('FailedChannelIds'), isFalse);
        expect(failedReads, before);
      }
      final partial = await api.testGuide(denied);
      expect(partial['Items'], isEmpty);
      expect(partial['FailedChannelIds'], unorderedEquals(denied));
      if (path == '/lineups/plex/channels') {
        expect(server.reads('/grid'), 0);
        expect((await api.testGuide([tuner]))['Items'], isNotEmpty);
      }
      if (path == '/livetv/dvrs') await expectLater(api.testGuide(), _httpError(403));
      await expectLater(api.getProgram(program), _httpError(403));
      server.failureStatus = () => 401;
      if (path == '/livetv/dvrs') await expectLater(api.getChannelGroups(), _httpError(401));
      await expectLater(api.testGuide([...healthy, ...denied]), _httpError(401));
      server.failWhen = null;
      final recovered = await api.testGuide([...healthy, ...denied]);
      expect(recovered.containsKey('FailedChannelIds'), isFalse);
      expect((recovered['Items'] as List).map((p) => p['ChannelId']), containsAll(healthy));
      if (path == '/lineups/plex/channels' || path == '/livetv/dvrs') {
        expect((recovered['Items'] as List).map((p) => p['ChannelId']), containsAll(denied));
      }
    });
  }

  for (final catalogDenied in [true, false]) {
    test('mixed guide failure preserves the scope of a denial (catalog: $catalogDenied)', () async {
      final (dio, server) = _server(secondDvr: true);
      server.failWhen = (request) {
        final path = request.uri.path;
        final forbidden = path == (catalogDenied ? '/lineups/plex/channels' : '/tv.plex.providers.epg.xmltv:3/grid');
        server.failureStatus = () => forbidden ? 403 : 503;
        return forbidden || path.endsWith('/grid');
      };
      final channels = catalogDenied ? [tuner, free, extra] : [other, free];
      final result = await PlexLiveTvApi(dio).testGuide(channels);
      expect(result['Items'], isEmpty);
      expect(result['FailedChannelIds'], unorderedEquals(channels));
    });
  }

  test('Plex Cloud guide requests disable automatic redirects', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio, now: () => DateTime.utc(2026, 10, 22, 20, 30));
    final lineup = await api.getChannelGroups();
    await lineup.promoted!.refresh(DateTime.now);
    await api.testGuide([free]);
    // One slot is filled by the tuner, leaving another for the cloud hub.
    await api.getRecommendedPrograms(limit: 2);

    final cloud = server.requests.where((r) => r.uri.host == 'epg.provider.plex.tv');
    expect(cloud.map((r) => r.uri.path).toSet(), {
      '/', '/lineups/plex/channels', '/lineups/plex/channels/featured',
      '/grid', '/hubs/sections/home/whatsOnNow',
    });
    expect(cloud.map((r) => r.followRedirects), everyElement(isFalse));
  });

  test('opening the guide during a genre outage keeps sources and loads Featured after recovery', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    server.fail('/', 503);
    final incomplete = await api.getChannelGroups();
    expect(incomplete.channels, hasLength(3));
    expect(incomplete.promoted, isNull);
    expect((incomplete.promotedError as DioException).response?.statusCode, 503);
    expect(incomplete.partial, isTrue);
    expect(incomplete.unresolvedChannelIds, {free, extra});
    expect(incomplete.groupsByChannelId[tuner], {'source:dvr'});
    expect(incomplete.groupsByChannelId[free], {'source:plexFreeTv'});
    server.failWhen = null;
    final lineup = await api.getChannelGroups();
    expect(lineup.partial, isFalse);
    expect(lineup.promotedError, isNull);
    expect(lineup.unresolvedChannelIds, isNull);
    expect(lineup.groupsByChannelId, {
      'channel-2-4': {'source:dvr'},
      'channel-plex-abc-66635fc0': {'source:plexFreeTv', 'Movies', 'News'},
      'channel-plex-news-extra': {'source:plexFreeTv'},
    });
    final promoted = lineup.promoted!;
    final before = server.requests.length;
    expect((await api.getChannelGroups()).promoted, same(promoted));
    final cloud = server.requests.skip(before).where(
      (r) => r.uri.host == 'epg.provider.plex.tv',
    );
    expect(cloud.map((r) => r.uri.path), [
      '/lineups/plex/channels', '/',
    ]);
    await promoted.refresh(DateTime.now);
    expect(promoted.channelIds, {'channel-plex-abc-66635fc0'});
    expect(promoted.channelIds, isNot(contains('channel-plex-news-extra')));
    expect(server.requests.last.uri.path, '/lineups/plex/channels/featured');
    expect(server.requests.last.headers['X-Plex-Provider-Version'], '7.2');
  });

  test('full lineup refresh picks up new Free TV channels and genres', () async {
    var name = 'Sports';
    final server = _FakeServer((request) => switch (request.uri.path) {
      '/lineups/plex/channels' => {'MediaContainer': {'Channel': [
        {'id': name, 'title': name, 'genreRatingKeys': ['genre']},
      ]}},
      '/' => {'MediaProvider': {'Feature': [
        {'type': 'grid', 'GridChannelFilter': [
          {'genreRatingKey': 'genre', 'title': name},
        ]},
      ]}},
      _ => throw StateError('Unexpected request ${request.uri.path}'),
    });
    final api = PlexLiveTvApi(Dio()..interceptors.add(server), cloudOnly: true);
    await api.getChannelGroups();
    name = 'News';
    final (lineup, concurrent) = await (api.getChannelGroups(), api.getChannelGroups()).wait;
    expect(concurrent, same(lineup));
    expect(lineup.groupsByChannelId, {'channel-plex-News': {'News'}});
    expect((await api.getChannels())['Items'], lineup.channels);
    expect(server.requests, hasLength(4));

    server.fail('/lineups/plex/channels', 503);
    for (var attempt = 0; attempt < 2; attempt++) {
      final stale = await api.getChannelGroups();
      expect(stale.channels, lineup.channels);
      expect(stale.partial, isTrue);
      expect(stale.unresolvedChannelIds, isNull);
    }
    server.failWhen = null;
    name = 'Movies';
    final recovered = (await api.getChannels())['Items'] as List;
    expect(recovered.single['Id'], 'channel-plex-Movies');
  });

  test('tuner errors preserve healthy sources until discovery confirms removal', () async {
    final (dio, server) = _server(secondDvr: true);
    final api = PlexLiveTvApi(dio);
    final healthy = await api.getChannelGroups();
    server.tunerReply = {'MediaContainer': {'Channel': [{'id': '5', 'title': 'New station'}]}};
    server.failWhen = (r) => r.uri.path.endsWith(':3/lineups/dvr/channels');
    for (final status in [503, 404]) {
      server.failureStatus = () => status;
      final partial = await api.getChannelGroups();
      expect(partial.partial, isTrue);
      expect(partial.sources, healthy.sources);
      expect(partial.unresolvedChannelIds, {'channel-3-7'});
      expect(partial.groupsByChannelId.keys, containsAll(['channel-2-5', 'channel-3-7', free]));
      expect(partial.groupsByChannelId, isNot(contains(tuner)));
      expect((await api.getChannels())['Items'], partial.channels);
    }
    server.discoveryReply = {'MediaContainer': {'Dvr': [
      {'key': '2', 'epgIdentifier': 'tv.plex.providers.epg.xmltv:2'},
    ]}};
    expect((await api.getChannels())['Items'].map((c) => c['Id']), isNot(contains('channel-3-7')));
    server.discoveryReply = null;
    server.failWhen = null;
    expect((await api.getChannelGroups()).partial, isFalse);
    server.failWhen = (r) => r.uri.path.endsWith(':3/lineups/dvr/channels');
    server.failureStatus = () => 403;
    final denied = await api.getChannelGroups();
    expect(denied.partial, isFalse);
    expect(denied.groupsByChannelId['channel-2-5'], {'source:dvr'});
    expect(denied.groupsByChannelId, isNot(contains('channel-3-7')));
    server.failureStatus = () => 503;
    final unknown = await api.getChannelGroups();
    expect(unknown.partial, isTrue);
    expect(unknown.unresolvedChannelIds, isNull);
  });

  for (final cloudOnly in [false, true]) {
    test('Free TV keeps the last complete lineup until zero is confirmed (cloudOnly=$cloudOnly)', () async {
      final (dio, server) = _server();
      if (cloudOnly) server.discoveryReply = {'MediaContainer': {'Dvr': []}};
      List<Object?> rows = [{'id': 'news'}, {'id': 'film'}, {'id': 'locked', 'drm': true}];
      var size = rows.length;
      server.replies['/lineups/plex/channels'] = (_) => _channels(rows, size: size);
      final api = PlexLiveTvApi(dio, cloudOnly: cloudOnly);
      final healthy = await api.getChannelGroups();
      final dvrIds = [if (!cloudOnly) 'channel-2-4'];
      expect(healthy.groupsByChannelId.keys, unorderedEquals([...dvrIds, 'channel-plex-news', 'channel-plex-film']));

      for (final (reported, stations) in <(int, List<Object?>)>[
        (3, [{'id': 'news'}]), (3, []), (1, [{}]), (1, [null]), (1, [{'id': []}]),
        (2, [{'id': 'replacement'}, {'id': ' '}]),
      ]) {
        size = reported;
        rows = stations;
        final partial = await api.getChannelGroups();
        expect(partial.partial, isTrue);
        expect(partial.channels, healthy.channels);
        expect((await api.getChannels())['Items'], healthy.channels);
      }

      rows = [{'id': 42}, {'id': 'locked', 'drm': true}];
      size = rows.length;
      final recovered = (await api.getChannels())['Items'] as List;
      expect(recovered.map((c) => c['Id']), unorderedEquals([...dvrIds, 'channel-plex-42']));
      rows = [];
      size = 0;
      final empty = await api.getChannelGroups();
      expect(empty.partial, isFalse);
      expect(empty.groupsByChannelId.keys, unorderedEquals(dvrIds));
      expect((await api.getChannels())['Items'].length, dvrIds.length);
    });
  }

  test('cloud-only lineup failures propagate while Plex DVRs remain usable', () async {
    final (dio, server) = _server();
    const catalog = '/lineups/plex/channels';
    final attemptedPaths = <String>[];
    server.failWhen = (request) {
      final path = request.uri.path;
      attemptedPaths.add(path);
      return path == catalog;
    };

    final cloud = PlexLiveTvApi(dio, cloudOnly: true);
    final cloudFailure = isA<DioException>().having(
      (error) => error.type,
      'Free TV connection failure',
      DioExceptionType.connectionError,
    );
    await expectLater(cloud.getChannelGroups(), throwsA(cloudFailure));
    expect(attemptedPaths, [catalog]);
    await expectLater(cloud.getChannels(), throwsA(cloudFailure));
    expect(attemptedPaths, [catalog, catalog]);

    final serverWithDvr = PlexLiveTvApi(dio);
    final lineup = await serverWithDvr.getChannelGroups();
    expect(lineup.channels?.map((channel) => channel['Id']), ['channel-2-4']);
    expect(lineup.partial, isTrue);
    expect(lineup.unresolvedChannelIds, isNull);
    expect(lineup.groupsByChannelId, {
      'channel-2-4': {'source:dvr'},
    });
    expect(lineup.sources.map((source) => source.groupId), ['source:dvr']);
  });

  test('cloud-only On Now can retry a denied or unavailable hub immediately', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio, cloudOnly: true);
    const hub = '/hubs/sections/home/whatsOnNow';
    for (final status in [401, 403, 503]) {
      server.fail(hub, status);
      await expectLater(api.getRecommendedPrograms(), _httpError(status));
    }
    server.failWhen = null;
    expect((await api.getRecommendedPrograms())['Items'], hasLength(1));
  });

  test('cloud-only On Now retries an unusable hub response', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
    const hub = '/hubs/sections/home/whatsOnNow';
    final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
    final invalidResponses = [
      {'unavailable': true},
      _schedule('Unrepresentable time', [
        {'channelIdentifier': 'abc-66635fc0', 'beginsAt': seconds - 60, 'endsAt': 9000000000000000},
      ]),
      _schedule('Reversed time', [
        {'channelIdentifier': 'abc-66635fc0', 'beginsAt': seconds + 60, 'endsAt': seconds - 60},
      ]),
      _schedule('Unusable time', [
        {'channelIdentifier': 'abc-66635fc0', 'beginsAt': seconds - 60, 'endsAt': 'unknown'},
      ]),
      _schedule('Malformed time and incomplete sibling', [
        {'channelIdentifier': 'abc-66635fc0', 'beginsAt': 'invalid', 'endsAt': seconds + 60},
        {},
      ]),
      {'MediaContainer': {'size': 1, 'Metadata': 7}},
      {
        'MediaContainer': {
          'Hub': [
            {'Metadata': [{'Media': [false]}]},
          ],
        },
      },
    ];
    for (final response in invalidResponses) {
      server.replies[hub] = (_) => response;
      await expectLater(api.getRecommendedPrograms(), throwsFormatException);
    }

    final valid = _schedule('On Now', [
      {'channelIdentifier': 'abc-66635fc0', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
    ]);
    server.replies[hub] = (_) => {
      'MediaContainer': {
        ...valid['MediaContainer'] as Map<String, dynamic>,
        'Directory': 7,
      },
    };
    final result = await api.getRecommendedPrograms();
    expect((result['Items'] as List).single['ChannelId'], free);
    expect(server.reads(hub), invalidResponses.length + 1);
  });

  final endedBeforeHomeLoads = _liveDvrTime.millisecondsSinceEpoch ~/ 1000 - 1;
  for (final badEnd in [null, 'unknown', endedBeforeHomeLoads]) {
    test('On Now skips station checks for an unusable end time ($badEnd)', () {
      fakeAsync((clock) {
        final (dio, server) = _server(liveDvrAt: _liveDvrTime);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
        const hub = '/hubs/sections/home/whatsOnNow';
        const catalog = '/lineups/plex/channels';
        final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
        server.replies[hub] = (_) => _schedule('On Now', [
          {'channelIdentifier': 'abc-66635fc0', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
          {'channelGridKey': 'unknown', 'beginsAt': seconds - 60, if (badEnd != null) 'endsAt': badEnd},
        ]);
        final release = Completer<void>();
        var catalogReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == catalog && ++catalogReads == 2) {
            await release.future;
          }
          handler.next(request);
        }));

        Map<String, dynamic>? result;
        Object? failure;
        api.getRecommendedPrograms().then<void>(
          (value) => result = value,
          onError: (Object error) => failure = error,
        );
        clock.elapse(const Duration(seconds: 3));
        release.complete();
        clock.elapse(Duration.zero);

        expect(failure, isNull);
        expect((result?['Items'] as List).single['ChannelId'], free);
        expect(catalogReads, 1);
      });
    });
  }

  test('On Now checks the station of a future airing when it starts', () {
    fakeAsync((clock) {
      var now = _liveDvrTime;
      final (dio, server) = _server(liveDvrAt: now);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => now);
      const hub = '/hubs/sections/home/whatsOnNow';
      const catalog = '/lineups/plex/channels';
      final seconds = now.millisecondsSinceEpoch ~/ 1000;
      server.replies[catalog] = (_) => _channels([
        {'id': 'abc-66635fc0'},
        {'id': 'next', 'gridKey': 'series-next'},
      ]);
      server.replies[hub] = (_) => _schedule('On Now', [
        {'channelIdentifier': 'abc-66635fc0', 'beginsAt': seconds - 60, 'endsAt': seconds + 90},
        {'channelGridKey': 'series-next', 'beginsAt': seconds + 30, 'endsAt': seconds + 120},
      ]);
      final release = Completer<void>();
      var catalogReads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == catalog && ++catalogReads == 2) {
          await release.future;
        }
        handler.next(request);
      }));

      Iterable<Object?>? ids;
      Object? failure;
      void loadHome() {
        api.getRecommendedPrograms().then<void>(
          (value) => ids = (value['Items'] as List).map((item) => item['ChannelId']),
          onError: (Object error) => failure = error,
        );
      }
      loadHome();
      clock.elapse(const Duration(seconds: 3));
      final earlyIds = ids;
      final earlyFailure = failure;
      final earlyReads = catalogReads;
      now = now.add(const Duration(seconds: 30));
      failure = null;
      loadHome();
      clock.elapse(Duration.zero);
      release.complete();
      clock.elapse(Duration.zero);

      expect(earlyFailure, isNull);
      expect(earlyIds, [free]);
      expect(earlyReads, 1);
      expect(failure, isNull);
      expect(ids, unorderedEquals([free, 'channel-plex-next']));
      expect(catalogReads, 2);
      expect(server.reads(hub), 1);
    });
  });

  test('On Now rechecks a new alias airing after another was verified', () async {
    var now = _liveDvrTime;
    final (dio, server) = _server(liveDvrAt: now);
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => now);
    const hub = '/hubs/sections/home/whatsOnNow';
    const catalog = '/lineups/plex/channels';
    final seconds = now.millisecondsSinceEpoch ~/ 1000;
    var owner = 'north';
    server.replies[catalog] = (_) => _channels([
      {'id': 'abc-66635fc0', 'gridKey': 'provider-42'},
      for (final id in ['north', 'south'])
        {'id': id, if (id == owner) 'gridKey': 'series-next'},
    ]);
    server.replies[hub] = (_) => _schedule('On Now', [
      {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 90},
      {'channelGridKey': 'series-next', 'beginsAt': seconds + 30, 'endsAt': seconds + 120},
    ]);
    Future<Iterable<Object?>> onNow() async =>
        ((await api.getRecommendedPrograms())['Items'] as List)
            .map((item) => item['ChannelId']);

    expect(await onNow(), [free]);
    expect(server.reads(catalog), 2);
    now = now.add(const Duration(seconds: 29));
    expect(await onNow(), [free]);
    expect(server.reads(catalog), 2);
    expect(server.reads(hub), 1);

    owner = 'south';
    now = now.add(const Duration(seconds: 1));
    expect(await onNow(), unorderedEquals([free, 'channel-plex-south']));
    expect(server.reads(hub), 2);
  });

  for (final firstEnds in [false, true]) {
    test('a new airing needs its own catalog verification (first ends: $firstEnds)', () {
      fakeAsync((clock) {
        var now = _liveDvrTime;
        final (dio, server) = _server(liveDvrAt: now);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => now);
        const hub = '/hubs/sections/home/whatsOnNow';
        const catalog = '/lineups/plex/channels';
        final seconds = now.millisecondsSinceEpoch ~/ 1000;
        var owner = 'north';
        server.replies[catalog] = (_) => _channels([
          {'id': 'abc-66635fc0', 'gridKey': 'provider-42'},
          for (final id in ['north', 'south'])
            {'id': id, if (id == owner) 'gridKey': 'series-next'},
        ]);
        server.replies[hub] = (_) => _schedule('On Now', [
          {
            'channelGridKey': 'provider-42',
            'beginsAt': seconds - 60,
            'endsAt': seconds + (firstEnds ? 1 : 90),
          },
          {'channelGridKey': 'series-next', 'beginsAt': seconds + 1, 'endsAt': seconds + 120},
        ]);
        final release = Completer<void>();
        var catalogReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == catalog && ++catalogReads == 2) {
            final snapshot = server.replies[catalog]!(request);
            await release.future;
            handler.resolve(Response(requestOptions: request, data: snapshot));
            return;
          }
          handler.next(request);
        }));

        Iterable<Object?>? ids;
        void refreshHome() {
          api.getRecommendedPrograms().then((value) {
            ids = (value['Items'] as List).map((item) => item['ChannelId']);
          });
        }
        refreshHome();
        clock.elapse(Duration.zero);
        expect(catalogReads, 2);
        expect(ids, isNull);
        now = now.add(const Duration(seconds: 1));
        owner = 'south';
        release.complete();
        clock.elapse(Duration.zero);
        if (firstEnds) {
          expect(ids, ['channel-plex-south']);
        } else {
          expect(ids, [free]);
          refreshHome();
          clock.elapse(Duration.zero);
          expect(ids, unorderedEquals([free, 'channel-plex-south']));
        }
      });
    });
  }

  test('cloud-only On Now caches a valid empty hub', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio, cloudOnly: true);
    const hub = '/hubs/sections/home/whatsOnNow';
    server.replies[hub] = (_) => {'MediaContainer': {'size': 0}};
    expect((await api.getRecommendedPrograms())['Items'], isEmpty);
    server.replies.remove(hub);
    expect((await api.getRecommendedPrograms())['Items'], isEmpty);
    expect(server.reads(hub), 1);
  });

  test('cloud-only On Now retries a failed hub read replaced by a new lineup', () async {
    final (dio, server) = _server(liveDvrAt: _liveDvrTime);
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
    const hub = '/hubs/sections/home/whatsOnNow';
    final entered = Completer<void>();
    final release = Completer<void>();
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
      if (request.uri.path != hub || entered.isCompleted) {
        handler.next(request);
        return;
      }
      entered.complete();
      await release.future;
      handler.reject(DioException.badResponse(
        statusCode: 503,
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 503),
      ));
    }));

    final pending = api.getRecommendedPrograms();
    final checked = expectLater(pending, completion(containsPair('Items', [
      isA<Map>().having((item) => item['ChannelId'], 'channel', free),
    ])));
    try {
      await entered.future.timeout(const Duration(seconds: 2));
      server.replies['/lineups/plex/channels'] = (_) => _channels([
        {'id': 'abc-66635fc0', 'gridKey': 'replacement-key'},
      ]);
      await api.getChannelGroups();
    } finally {
      release.complete();
    }
    await checked;
    expect(server.reads(hub), 1);
  });

  test('a pending Free TV On Now read preserves catalog denial through a retry', () async {
    var now = _liveDvrTime;
    final (dio, server) = _server(liveDvrAt: now);
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => now);
    expect((await api.getRecommendedPrograms())['Items'], isNotEmpty);
    now = now.add(const Duration(minutes: 6));

    final entered = Completer<void>();
    final release = Completer<void>();
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
      if (request.uri.path == '/hubs/sections/home/whatsOnNow' && !entered.isCompleted) {
        entered.complete();
        await release.future;
      }
      handler.next(request);
    }));

    final pending = api.getRecommendedPrograms();
    try {
      await entered.future.timeout(const Duration(seconds: 2));
      const catalog = '/lineups/plex/channels';
      server.fail(catalog, 403);
      await expectLater(api.getChannelGroups(), _httpError(403));
      server.fail(catalog, 503);
    } finally {
      release.complete();
    }
    await expectLater(pending, _httpError(403));
  });

  for (final shared in [false, true]) {
    test('a timed-out Free TV On Now read preserves active waiters (shared: $shared)', () {
      fakeAsync((clock) {
        final (dio, _) = _server(liveDvrAt: _liveDvrTime);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
        final release = Completer<void>();
        var hubReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == '/lineups/plex/channels') {
            await Future<void>.delayed(const Duration(milliseconds: 500));
          } else if (request.uri.path == '/hubs/sections/home/whatsOnNow' && ++hubReads == 1) {
            await release.future;
          }
          handler.next(request);
        }));

        Object? firstFailure;
        api.getRecommendedPrograms().then<void>(
          (_) => fail('The first request should time out'),
          onError: (Object error) => firstFailure = error,
        );
        clock.elapse(const Duration(milliseconds: 500));
        expect(hubReads, 1);

        Map<String, dynamic>? nextResult;
        Object? nextFailure;
        void loadAgain() {
          api.getRecommendedPrograms().then<void>(
            (result) => nextResult = result,
            onError: (Object error) => nextFailure = error,
          );
        }
        clock.elapse(const Duration(seconds: 2));
        if (shared) loadAgain();
        clock.elapse(const Duration(milliseconds: 500));
        expect(firstFailure, isA<TimeoutException>());
        if (shared) {
          clock.elapse(const Duration(seconds: 1));
          release.complete();
        } else {
          loadAgain();
        }
        clock.elapse(Duration.zero);
        expect(nextFailure, isNull);
        expect(nextResult?['Items'], hasLength(1));
        expect(hubReads, shared ? 1 : 2);
        if (!release.isCompleted) release.complete();
        clock.elapse(Duration.zero);
      });
    });
  }

  for (final shared in [false, true]) {
    test('a timed-out Free TV catalog stays alive for active browse reads (shared: $shared)', () {
      fakeAsync((clock) {
        final (dio, _) = _server(liveDvrAt: _liveDvrTime);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
        final release = Completer<void>();
        var catalogReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == '/lineups/plex/channels' && ++catalogReads == 1) {
            await release.future;
          }
          handler.next(request);
        }));
        Object? firstFailure;
        api.getRecommendedPrograms().then<void>(
          (_) => fail('The first request should time out'),
          onError: (Object error) => firstFailure = error,
        );
        clock.elapse(Duration.zero);
        expect(catalogReads, 1);

        Map<String, dynamic>? browseResult;
        if (shared) {
          api.getChannels().then((result) => browseResult = result);
          clock.elapse(Duration.zero);
        }
        clock.elapse(const Duration(seconds: 3));
        expect(firstFailure, isA<TimeoutException>());

        Map<String, dynamic>? nextResult;
        api.getRecommendedPrograms().then((result) => nextResult = result);
        clock.elapse(Duration.zero);
        expect(catalogReads, shared ? 1 : 2);
        if (shared) expect(nextResult, isNull);
        release.complete();
        clock.elapse(Duration.zero);
        expect(nextResult?['Items'], hasLength(1));
        if (shared) expect(browseResult?['Items'], hasLength(2));
      });
    });
  }

  for (final (denied, replacementFailsFirst, replacementTimesOut) in [
    (false, false, false),
    (true, false, false),
    (true, true, false),
    (true, false, true),
    (true, true, true),
  ]) {
    test('Guide responds to a retired On Now catalog (denied: $denied, replacement fails first: $replacementFailsFirst, replacement times out: $replacementTimesOut)', () {
      fakeAsync((clock) {
        final (dio, server) = _server(liveDvrAt: _liveDvrTime);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
        const catalog = '/lineups/plex/channels';
        const hub = '/hubs/sections/home/whatsOnNow';
        final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
        server.replies[hub] = (_) => _schedule('On Now', [
          {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
        ]);
        final releaseGrid = Completer<void>();
        final releaseCatalog = Completer<void>();
        final releaseReplacement = Completer<void>();
        var gridStarted = false;
        var catalogReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == '/grid') {
            gridStarted = true;
            await releaseGrid.future;
          } else if (request.uri.path == catalog && ++catalogReads == 2) {
            await releaseCatalog.future;
            if (denied) {
              handler.reject(DioException.badResponse(
                statusCode: 403,
                requestOptions: request,
                response: Response(requestOptions: request, statusCode: 403),
              ));
            } else {
              handler.resolve(Response(
                requestOptions: request,
                data: _channels([{'id': 'replacement'}]),
              ));
            }
            return;
          } else if (request.uri.path == catalog &&
              catalogReads == 3 &&
              replacementTimesOut) {
            await releaseReplacement.future;
          }
          handler.next(request);
        }));

        Map<String, dynamic>? guide;
        Object? guideError;
        api.testGuide([free]).then<void>(
          (value) => guide = value,
          onError: (Object error) => guideError = error,
        );
        clock.elapse(Duration.zero);
        expect(gridStarted, isTrue);
        expect(catalogReads, 1);

        Object? homeError;
        api.getRecommendedPrograms().then<void>(
          (_) => fail('On Now should time out'),
          onError: (Object error) => homeError = error,
        );
        clock.elapse(const Duration(seconds: 3));
        expect(homeError, isA<TimeoutException>());
        expect(catalogReads, 2);

        if (replacementTimesOut) {
          server.fail(catalog, 503);
          Object? replacementError;
          api.getRecommendedPrograms().then<void>(
            (_) => fail('The replacement On Now request should time out'),
            onError: (Object error) => replacementError = error,
          );
          clock.elapse(const Duration(seconds: 3));
          expect(replacementError, isA<TimeoutException>());
          expect(catalogReads, 3);
          if (replacementFailsFirst) {
            releaseReplacement.complete();
            clock.elapse(Duration.zero);
          }
        } else if (replacementFailsFirst) {
          server.fail(catalog, 503);
          Map<String, dynamic>? browse;
          api.getChannels().then((value) => browse = value);
          clock.elapse(Duration.zero);
          expect(catalogReads, 3);
          expect(browse?['Items'], hasLength(2));
        }
        releaseCatalog.complete();
        clock.elapse(Duration.zero);
        if (replacementTimesOut && !replacementFailsFirst) {
          releaseReplacement.complete();
          clock.elapse(Duration.zero);
        }
        releaseGrid.complete();
        clock.elapse(Duration.zero);
        expect(guideError, isNull);
        if (replacementFailsFirst || replacementTimesOut) {
          expect(guide?['Items'], isEmpty);
          expect(guide?['FailedChannelIds'], [free]);
        } else {
          expect((guide?['Items'] as List).single['ChannelId'], free);
        }

        if (denied) {
          server.fail(catalog, 503);
          Object? retryError;
          api.testGuide([free]).then<void>(
            (_) => fail('Guide should require a new lineup after access was denied'),
            onError: (Object error) => retryError = error,
          );
          clock.elapse(Duration.zero);
          expect(retryError, isA<DioException>().having((error) => error.response?.statusCode, 'status', 503));
          expect(server.reads('/grid'), 1);

          server.failWhen = null;
          Map<String, dynamic>? recovered;
          api.testGuide([free]).then((value) => recovered = value);
          clock.elapse(Duration.zero);
          expect((recovered?['Items'] as List).single['ChannelId'], free);
          expect(server.reads('/grid'), 2);
        }
      });
    });
  }

  for (final guideForwardsFirst in [false, true]) {
    test('On Now keeps a replacement catalog used by the guide (forwarded: $guideForwardsFirst)', () {
      fakeAsync((clock) {
        final (dio, _) = _server(liveDvrAt: _liveDvrTime);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
        const catalog = '/lineups/plex/channels';
        final releaseGuide = Completer<void>();
        final releaseReplacement = Completer<void>();
        var catalogReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == catalog) {
            switch (++catalogReads) {
              case 1:
                await releaseGuide.future;
              case 2:
                handler.reject(DioException.badResponse(
                  statusCode: 503,
                  requestOptions: request,
                  response: Response(requestOptions: request, statusCode: 503),
                ));
                return;
              case 3:
                await releaseReplacement.future;
            }
          }
          handler.next(request);
        }));

        Map<String, dynamic>? guide;
        api.testGuide([free]).then((value) => guide = value);
        clock.elapse(Duration.zero);
        expect(catalogReads, 1);

        Object? refreshFailure;
        api.getChannelGroups().then<void>(
          (_) => fail('The guide refresh should encounter an outage'),
          onError: (Object error) => refreshFailure = error,
        );
        clock.elapse(Duration.zero);
        expect(refreshFailure, isA<DioException>());
        expect(catalogReads, 2);

        Object? homeFailure;
        api.getRecommendedPrograms().then<void>(
          (_) => fail('On Now should time out'),
          onError: (Object error) => homeFailure = error,
        );
        clock.elapse(Duration.zero);
        expect(catalogReads, 3);
        if (guideForwardsFirst) {
          releaseGuide.complete();
          clock.elapse(Duration.zero);
        }
        clock.elapse(const Duration(seconds: 3));
        expect(homeFailure, isA<TimeoutException>());
        expect(guide, isNull);

        if (!guideForwardsFirst) releaseGuide.complete();
        releaseReplacement.complete();
        clock.elapse(Duration.zero);
        expect((guide?['Items'] as List).map((item) => item['ChannelId']), [free]);
        expect(guide?['FailedChannelIds'], isNull);
        expect(catalogReads, 3);
      });
    });
  }

  test('a pending Free TV guide follows another catalog after one publishes', () {
    fakeAsync((clock) {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
      const catalog = '/lineups/plex/channels';
      const hub = '/hubs/sections/home/whatsOnNow';
      final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
      server.replies[hub] = (_) => _schedule('On Now', [
        {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
      ]);
      server.replies['/grid'] = (request) =>
          _schedule(request.uri.queryParameters['channelGridKey']!, [_airing]);
      final releaseGuide = Completer<void>();
      final releaseReplacement = Completer<void>();
      var catalogReads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == catalog) {
          switch (++catalogReads) {
            case 1:
              await releaseGuide.future;
            case 3:
              await releaseReplacement.future;
              handler.resolve(Response(
                requestOptions: request,
                data: _channels([{'id': 'abc-66635fc0', 'gridKey': 'replacement-key'}]),
              ));
              return;
          }
        }
        handler.next(request);
      }));

      Map<String, dynamic>? guide;
      api.testGuide([free]).then((value) => guide = value);
      clock.elapse(Duration.zero);
      expect(catalogReads, 1);

      List<Map<String, dynamic>>? firstChannels;
      api.getChannelGroups().then((value) => firstChannels = value.channels);
      clock.elapse(Duration.zero);
      expect(catalogReads, 2);
      expect(firstChannels?.firstWhere((item) => item['Id'] == free)['PlexGridKey'],
          'provider-42');

      Object? homeFailure;
      api.getRecommendedPrograms().then<void>(
        (_) => fail('On Now should time out'),
        onError: (Object error) => homeFailure = error,
      );
      clock.elapse(Duration.zero);
      expect(catalogReads, 3);
      releaseGuide.complete();
      clock.elapse(const Duration(seconds: 3));
      expect(homeFailure, isA<TimeoutException>());
      expect(guide, isNull);
      releaseReplacement.complete();
      clock.elapse(Duration.zero);
      final program = (guide?['Items'] as List).single;
      expect(program['Name'], 'replacement-key');
      expect(program['ChannelId'], free);
      expect(catalogReads, 3);
    });
  });

  test('the Free TV guide bypasses an On Now catalog read that timed out', () {
    fakeAsync((clock) {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
      final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
      server.replies['/hubs/sections/home/whatsOnNow'] = (_) => _schedule('On Now', [
        {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
      ]);
      final releaseMetadata = Completer<void>();
      final releaseCatalog = Completer<void>();
      var catalogReads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == '/') {
          await releaseMetadata.future;
        } else if (request.uri.path == '/lineups/plex/channels' && ++catalogReads == 2) {
          await releaseCatalog.future;
        }
        handler.next(request);
      }));

      List<Map<String, dynamic>>? channels;
      api.getChannelGroups().then((lineup) => channels = lineup.channels);
      clock.elapse(Duration.zero);
      expect(catalogReads, 1);
      expect(channels, isNull);

      Object? onNowFailure;
      api.getRecommendedPrograms().then<void>(
        (_) => fail('On Now should time out'),
        onError: (Object error) => onNowFailure = error,
      );
      clock.elapse(const Duration(seconds: 3));
      expect(catalogReads, 2);
      expect(onNowFailure, isA<TimeoutException>());
      releaseMetadata.complete();
      clock.elapse(Duration.zero);
      expect(channels, hasLength(2));
      expect(catalogReads, 3);

      releaseCatalog.complete();
      clock.elapse(Duration.zero);
    });
  });

  for (final stalled in ['/lineups/plex/channels', '/hubs/sections/home/whatsOnNow']) {
    test('Free TV On Now makes no new hub call after timing out at $stalled', () {
      fakeAsync((clock) {
        final (dio, _) = _server(liveDvrAt: _liveDvrTime);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
        final release = Completer<void>();
        const hub = '/hubs/sections/home/whatsOnNow';
        var paused = false;
        var hubReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          final path = request.uri.path;
          if (path == hub) hubReads++;
          if (path == stalled && !paused) {
            paused = true;
            await release.future;
          }
          handler.next(request);
        }));

        Object? failure;
        api.getRecommendedPrograms().then<void>(
          (_) => fail('On Now should time out'),
          onError: (Object error) => failure = error,
        );
        clock.elapse(Duration.zero);
        expect(paused, isTrue);
        clock.elapse(const Duration(seconds: 3));
        expect(failure, isA<TimeoutException>());
        release.complete();
        clock.elapse(Duration.zero);
        expect(hubReads, stalled == hub ? 1 : 0);
      });
    });
  }

  test('Plex On Now uses a cached hub after the DVR lineup', () async {
    const hubPath = '/hubs/sections/home/whatsOnNow';
    final (dio, server) = _server(liveDvrAt: _liveDvrTime);
    final cloud = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
    final free = (await cloud.getRecommendedPrograms(limit: 15))['Items'] as List;
    expect(free, hasLength(1));
    expect(free.single['ChannelId'], 'channel-plex-abc-66635fc0');
    expect(free.single['Name'], 'Free TV show');
    await cloud.getRecommendedPrograms(limit: 15);
    expect(server.reads(hubPath), 1);
    expect(server.requests.any((r) => r.uri.path == '/grid'), isFalse);

    final dvr = PlexLiveTvApi(dio, now: () => _liveDvrTime);
    expect((await dvr.getRecommendedPrograms(limit: 1))['Items'], hasLength(1));
    expect(server.reads(hubPath), 1);
    // Past and future repeats of the DVR show must leave room for Free TV.
    final combined = (await dvr.getRecommendedPrograms(limit: 2))['Items'] as List;
    expect(combined.map((item) => item['ChannelId']), [
      'channel-2-4', 'channel-plex-abc-66635fc0',
    ]);
  });

  test('On Now prefers exact channel references and skips ambiguous suffixes', () async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    var refreshedLineup = false;
    final references = {
      'Shared grid only': {'channelGridKey': 'shared-grid'},
      'East news': {'channelGridKey': 'shared-grid'},
      'Exact ID': {'channelIdentifier': 'east'},
      'Retired station': {'channelId': {'id': 'retired-west', 'gridKey': 'west-grid'}},
      'Conflicting short ID': {'channelIdentifier': 'south', 'channelGridKey': 'west-grid'},
      'West broadcast': {'channelGridKey': 'west-grid'},
      'Nested grid key': {'channelId': {'id': '', 'gridKey': 'north-grid'}},
      'Unique suffix': {'channelId': 'south'},
      'Ambiguous suffix': {'channelId': 'shared'},
    };
    final server = _FakeServer((options) => switch (options.uri.path) {
      '/lineups/plex/channels' => _channels([
        for (final id in ['city-east', 'east', 'city-south', 'a-shared', 'b-shared'])
          {'id': id, 'title': id},
        {'id': 'west-news', 'gridKey': 'shared-grid'},
        {'id': 'east-news', 'gridKey': refreshedLineup ? 'east-grid' : 'shared-grid'},
        {'id': 'city-west', 'gridKey': refreshedLineup ? 'north-grid' : 'west-grid'},
        {'id': 'city-north', 'gridKey': refreshedLineup ? 'west-grid' : 'north-grid'},
      ]),
      '/hubs/sections/home/whatsOnNow' => {
        'MediaContainer': {
          'Metadata': [
            for (final entry in references.entries)
              {
                'title': entry.key,
                'type': 'movie',
                if (entry.key == 'East news') 'channelIdentifier': 'east-news',
                'Media': [
                  {...entry.value, 'beginsAt': now - 60, 'endsAt': now + 60},
                ],
              },
          ],
        },
      },
      '/' => {'MediaProvider': {'Feature': []}},
      '/livetv/dvrs' => {'MediaContainer': {'Dvr': []}},
      '/media/subscriptions/scheduled' => {'MediaContainer': {'MediaGrabOperation': []}},
      _ => throw StateError('Unexpected Plex request to ${options.uri.path}'),
    });
    final api = PlexLiveTvApi(Dio()..interceptors.add(server), cloudOnly: true);
    final items = (await api.getRecommendedPrograms(limit: 10))['Items'] as List;
    expect(items.map((item) => (item['Name'], item['ChannelId'])), unorderedEquals([
      ('East news', 'channel-plex-east-news'),
      ('Exact ID', 'channel-plex-east'),
      ('West broadcast', 'channel-plex-city-west'),
      ('Nested grid key', 'channel-plex-city-north'),
      ('Unique suffix', 'channel-plex-city-south'),
    ]));

    await api.getChannelGroups();
    await api.getRecommendedPrograms();
    expect(server.requests.where((r) => r.uri.path.endsWith('/whatsOnNow')), hasLength(1));

    refreshedLineup = true;
    references['North broadcast'] = references.remove('West broadcast')!;
    await api.getChannelGroups();
    final refreshed = (await api.getRecommendedPrograms())['Items'] as List;
    expect(refreshed.map((item) => (item['Name'], item['ChannelId'])), unorderedEquals([
      ('Shared grid only', 'channel-plex-west-news'),
      ('East news', 'channel-plex-east-news'),
      ('Exact ID', 'channel-plex-east'),
      ('North broadcast', 'channel-plex-city-north'),
      ('Nested grid key', 'channel-plex-city-west'),
      ('Unique suffix', 'channel-plex-city-south'),
    ]));
    expect(server.requests.where((r) => r.uri.path.endsWith('/whatsOnNow')), hasLength(2));
    final pms = PlexLiveTvApi(Dio()..interceptors.add(server));
    await pms.getChannels();
    expect((await pms.getChannelGroups()).partial, isFalse);
    server.fail('/lineups/plex/channels', 503);
    expect((await pms.getChannelGroups()).partial, isTrue);
    final duringOutage = (await pms.getRecommendedPrograms())['Items'] as List;
    expect(duringOutage.map((row) => row['Name']), ['East news', 'Exact ID']);
  });

  for (final guideChangesOwner in [false, true]) {
    test('On Now verifies hub aliases after an overlapping catalog refresh (new owner: $guideChangesOwner)', () async {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
      var owner = 'west';
      final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
      server.replies['/lineups/plex/channels'] = (_) => _channels([
        for (final id in ['west', 'north']) {'id': id, if (id == owner) 'gridKey': 'moving-key'},
      ]);
      const hub = '/hubs/sections/home/whatsOnNow';
      server.replies[hub] = (_) => _schedule('$owner show', [
        {'channelGridKey': 'moving-key', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
      ]);
      final entered = Completer<void>();
      final release = Completer<void>();
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == hub && !entered.isCompleted) {
          final firstReply = server.replies[hub]!(request);
          server.requests.add(request);
          entered.complete();
          await release.future;
          handler.resolve(Response(requestOptions: request, data: firstReply));
          return;
        }
        handler.next(request);
      }));

      final pending = api.getRecommendedPrograms();
      try {
        await entered.future.timeout(const Duration(seconds: 2));
        if (guideChangesOwner) owner = 'north';
        final guide = await api.getChannelGroups();
        final station = guide.channels!.singleWhere(
          (channel) => channel['PlexGridKey'] == 'moving-key',
        );
        expect(station['Id'], guideChangesOwner ? 'channel-plex-north' : 'channel-plex-west');
        owner = 'north';
      } finally {
        release.complete();
      }
      for (final result in [await pending, await api.getRecommendedPrograms()]) {
        final program = (result['Items'] as List).single;
        expect(program['ChannelId'], 'channel-plex-north');
        expect(program['Name'], 'north show');
      }
      expect(server.reads(hub), 2);
    });
  }

  for (final hasExactStation in [false, true]) {
    test('Home checks cached aliases during a Guide refresh (exact: $hasExactStation)', () {
      fakeAsync((clock) {
        final (dio, server) = _server(liveDvrAt: _liveDvrTime);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
        const catalog = '/lineups/plex/channels';
        const hub = '/hubs/sections/home/whatsOnNow';
        var owner = 'west';
        server.replies[catalog] = (_) => _channels([
          for (final id in ['west', 'north', 'east'])
            {'id': id, if (id == owner) 'gridKey': 'moving-key'},
        ]);
        final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
        server.replies[hub] = (_) => {
          'MediaContainer': {'Metadata': [
            for (final (title, reference) in [
              ('$owner show', {'channelGridKey': 'moving-key'}),
              if (hasExactStation) ('East show', {'channelIdentifier': 'east'}),
            ])
              {'title': title, 'Media': [
                {...reference, 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
              ]},
          ]},
        };
        final releaseGuide = Completer<void>();
        var catalogReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == catalog && ++catalogReads == 3) await releaseGuide.future;
          handler.next(request);
        }));

        Map<Object?, Object?>? homeListings;
        void refreshHome() {
          api.getRecommendedPrograms().then((value) {
            homeListings = {
              for (final item in value['Items'] as List) item['ChannelId']: item['Name'],
            };
          });
        }
        refreshHome();
        clock.elapse(Duration.zero);
        expect(homeListings, {
          'channel-plex-west': 'west show',
          if (hasExactStation) 'channel-plex-east': 'East show',
        });
        expect(catalogReads, 2);

        homeListings = null;
        refreshHome();
        owner = 'north';
        api.getChannelGroups();
        clock.elapse(Duration.zero);
        expect(catalogReads, 3);
        final during = homeListings;

        releaseGuide.complete();
        clock.elapse(Duration.zero);
        if (hasExactStation) {
          expect(during, {'channel-plex-east': 'East show'});
          refreshHome();
          clock.elapse(Duration.zero);
        } else {
          expect(during, isNull);
        }
        expect(homeListings, {
          'channel-plex-north': 'north show',
          if (hasExactStation) 'channel-plex-east': 'East show',
        });
      });
    });
  }

  test('On Now checks an alias against a catalog requested after the hub', () {
    fakeAsync((clock) {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
      const catalog = '/lineups/plex/channels';
      const hub = '/hubs/sections/home/whatsOnNow';
      var owner = 'west';
      server.replies[catalog] = (_) => _channels([
        for (final id in ['west', 'north'])
          {'id': id, if (id == owner) 'gridKey': 'moving-key'},
      ]);
      final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
      server.replies[hub] = (_) => _schedule('$owner show', [
        {'channelGridKey': 'moving-key', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
      ]);
      final releaseGuide = Completer<void>();
      final releaseHub = Completer<void>();
      var catalogReads = 0;
      var hubReads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == catalog && ++catalogReads == 2) {
          final snapshot = server.replies[catalog]!(request);
          await releaseGuide.future;
          handler.resolve(Response(requestOptions: request, data: snapshot));
          return;
        }
        if (request.uri.path == hub && ++hubReads == 1) await releaseHub.future;
        handler.next(request);
      }));
      List<dynamic>? listings;
      api.getRecommendedPrograms().then((result) => listings = result['Items'] as List);
      clock.elapse(Duration.zero);
      expect(catalogReads, 1);
      expect(hubReads, 1);

      api.getChannelGroups();
      clock.elapse(Duration.zero);
      expect(catalogReads, 2);
      owner = 'north';
      releaseHub.complete();
      clock.elapse(Duration.zero);
      expect(listings, isNull);
      releaseGuide.complete();
      clock.elapse(Duration.zero);

      expect(listings?.single['Name'], 'north show');
      expect(listings?.single['ChannelId'], 'channel-plex-north');
    });
  });

  test('On Now uses a recovered catalog after its hub request began', () {
    fakeAsync((clock) {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
      const catalog = '/lineups/plex/channels';
      const hub = '/hubs/sections/home/whatsOnNow';
      final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
      server.replies[hub] = (_) => _schedule('On Now', [
        {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
      ]);
      final releaseHub = Completer<void>();
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == hub) await releaseHub.future;
        handler.next(request);
      }));
      api.getChannels();
      clock.elapse(Duration.zero);
      server.fail(catalog, 503);
      api.getChannelGroups();
      clock.elapse(Duration.zero);

      List? items;
      Object? failure;
      api.getRecommendedPrograms().then<void>(
        (result) => items = result['Items'] as List,
        onError: (Object error) => failure = error,
      );
      clock.elapse(Duration.zero);
      expect(items, isNull);
      expect(failure, isNull);

      server.failWhen = null;
      bool? partial;
      api.getChannelGroups().then((lineup) => partial = lineup.partial);
      clock.elapse(Duration.zero);
      expect(partial, isFalse);
      final catalogReads = server.reads(catalog);

      releaseHub.complete();
      clock.elapse(Duration.zero);
      expect(failure, isNull);
      expect(items?.map((item) => item['ChannelId']), [free]);
      expect(server.reads(catalog), catalogReads + 1);
    });
  });

  test('a catalog outage does not report an alias-only Home hub as empty', () async {
    final (dio, server) = _server(liveDvrAt: _liveDvrTime);
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
    const catalog = '/lineups/plex/channels';
    const hub = '/hubs/sections/home/whatsOnNow';
    final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
    server.replies[hub] = (_) => _schedule('On Now', [
      {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
    ]);
    expect((await api.getRecommendedPrograms())['Items'], hasLength(1));
    server.fail(catalog, 503);
    expect((await api.getChannelGroups()).partial, isTrue);

    await expectLater(api.getRecommendedPrograms(), _httpError(503));
    server.failWhen = null;
    expect((await api.getRecommendedPrograms())['Items'], hasLength(1));
  });

  test('On Now shares a catalog refresh already awaited by the Free TV guide', () {
    fakeAsync((clock) {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
      final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
      server.replies['/hubs/sections/home/whatsOnNow'] = (_) => _schedule('On Now', [
        {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
      ]);
      final releaseHub = Completer<void>();
      final releaseGuide = Completer<void>();
      var catalogReads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == '/hubs/sections/home/whatsOnNow') {
          await releaseHub.future;
        } else if (request.uri.path == '/lineups/plex/channels' && ++catalogReads == 2) {
          await releaseGuide.future;
        }
        handler.next(request);
      }));

      Map<String, dynamic>? onNow;
      api.getRecommendedPrograms().then((result) => onNow = result);
      clock.elapse(Duration.zero);
      List<Map<String, dynamic>>? channels;
      api.getChannelGroups().then((lineup) => channels = lineup.channels);
      clock.elapse(Duration.zero);
      expect(catalogReads, 2);
      releaseHub.complete();
      clock.elapse(Duration.zero);
      expect(catalogReads, 2);
      expect(onNow, isNull);

      releaseGuide.complete();
      clock.elapse(Duration.zero);
      expect(channels, hasLength(2));
      expect(onNow?['Items'], hasLength(1));
    });
  });

  for (final guideRefresh in [null, 'same lineup', 'station removed', 'access denied']) {
    test('Home keeps valid exact listings after alias timeout (Guide: $guideRefresh)', () {
      fakeAsync((clock) {
        final (dio, server) = _server(liveDvrAt: _liveDvrTime);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
        const catalog = '/lineups/plex/channels';
        const hub = '/hubs/sections/home/whatsOnNow';
        final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
        server.replies[hub] = (_) => _schedule('On Now', [
          {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
          {'channelIdentifier': 'news-extra', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
        ]);
        final release = Completer<void>();
        var catalogReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == catalog && ++catalogReads == 2) await release.future;
          handler.next(request);
        }));

        List? programs;
        Object? failure;
        api.getRecommendedPrograms().then<void>(
          (result) => programs = result['Items'] as List,
          onError: (Object error) => failure = error,
        );
        clock.elapse(Duration.zero);
        expect(catalogReads, 2);
        expect(programs, isNull);
        try {
          if (guideRefresh != null) {
            if (guideRefresh == 'station removed') {
              server.replies[catalog] = (_) => _channels([
                {'id': 'abc-66635fc0', 'gridKey': 'provider-42'},
              ]);
            }
            if (guideRefresh == 'access denied') server.fail(catalog, 403);
            List<Object?>? guideChannels;
            Object? guideError;
            api.getChannelGroups().then<void>(
              (lineup) => guideChannels = lineup.channels?.map((channel) => channel['Id']).toList(),
              onError: (Object error) => guideError = error,
            );
            clock.elapse(Duration.zero);
            expect(catalogReads, guideRefresh == 'station removed' ? 4 : 3);
            if (guideRefresh == 'access denied') {
              expect(guideChannels, isNull);
              expect(guideError, isA<DioException>().having((error) => error.response?.statusCode, 'status', 403));
            } else {
              expect(guideError, isNull);
              expect(guideChannels, unorderedEquals([free, if (guideRefresh == 'same lineup') extra]));
            }
          }
          clock.elapse(const Duration(seconds: 3));

          if (guideRefresh == 'station removed') {
            expect(failure, isNull);
            expect(programs?.map((item) => item['ChannelId']), [free]);
          } else if (guideRefresh == 'access denied') {
            expect(programs, isNull);
            expect(failure, isA<DioException>().having((error) => error.response?.statusCode, 'status', 403));
          } else {
            expect(failure, isNull);
          expect(programs?.map((item) => item['ChannelId']), [
            if (guideRefresh == 'same lineup') free,
            'channel-plex-news-extra',
          ]);
          }
        } finally {
          release.complete();
          clock.elapse(Duration.zero);
        }
      });
    });
  }

  test('Home ignores a guide key shared by playable and DRM stations', () async {
    final (dio, server) = _server(liveDvrAt: _liveDvrTime);
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
    const catalog = '/lineups/plex/channels';
    const hub = '/hubs/sections/home/whatsOnNow';
    final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
    var hasLockedStation = true;
    server.replies[catalog] = (_) => _channels([
      {'id': 'news', 'gridKey': 'shared'},
      {'id': 'film', 'gridKey': 'unique'},
      if (hasLockedStation) {'id': 'locked', 'gridKey': 'shared', 'drm': true},
    ]);
    server.replies[hub] = (_) => _schedule('On Now', [
      {'channelGridKey': 'shared', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
      {'channelGridKey': 'unique', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
    ]);

    Future<Iterable<Object?>> onNowChannels() async =>
        ((await api.getRecommendedPrograms())['Items'] as List).map((item) => item['ChannelId']);
    expect(await onNowChannels(), ['channel-plex-film']);
    final channels = (await api.getChannels())['Items'] as List;
    expect(channels.map((item) => item['Id']), unorderedEquals(['channel-plex-film', 'channel-plex-news']));

    hasLockedStation = false;
    await api.getChannelGroups();
    expect(await onNowChannels(), ['channel-plex-news', 'channel-plex-film']);
    hasLockedStation = true;
    await api.getChannelGroups();
    expect(await onNowChannels(), ['channel-plex-film']);
  });


  for (final replacementFails in [false, true]) {
    test('a retired catalog denial applies only before a replacement succeeds ($replacementFails)', () {
      fakeAsync((clock) {
        final now = _liveDvrTime;
        final (dio, server) = _server(liveDvrAt: now);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => now);
        const catalog = '/lineups/plex/channels';
        const hub = '/hubs/sections/home/whatsOnNow';
        final seconds = now.millisecondsSinceEpoch ~/ 1000;
        server.replies[hub] = (_) => _schedule('On Now', [
          {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
        ]);
        final releaseRetired = Completer<void>();
        final releaseReplacement = Completer<void>();
        var reads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == catalog) {
            switch (++reads) {
              case 2:
                await releaseRetired.future;
                handler.reject(DioException.badResponse(
                  statusCode: 403,
                  requestOptions: request,
                  response: Response(requestOptions: request, statusCode: 403),
                ));
                return;
              case 3:
                await releaseReplacement.future;
            }
          }
          handler.next(request);
        }));
        Object? homeError;
        api.getRecommendedPrograms().then<void>(
          (_) => fail('An unverified alias should time out'),
          onError: (Object error) => homeError = error,
        );
        clock.elapse(const Duration(seconds: 3));
        expect(homeError, isA<TimeoutException>());
        expect(reads, 2);

        Object? browseError;
        Map<String, dynamic>? channels;
        api.getChannels().then<void>(
          (value) => channels = value,
          onError: (Object error) => browseError = error,
        );
        clock.elapse(Duration.zero);
        expect(reads, 3);
        try {
          releaseRetired.complete();
          clock.elapse(Duration.zero);
          if (replacementFails) server.fail(catalog, 503);
          releaseReplacement.complete();
          clock.elapse(Duration.zero);
          if (replacementFails) {
            expect(channels, isNull);
            expect(browseError, isA<DioException>().having((error) => error.response?.statusCode, 'status', 503));
          } else {
            expect(browseError, isNull);
            expect(channels?['Items'], hasLength(2));
          }
        } finally {
          if (!releaseReplacement.isCompleted) releaseReplacement.complete();
          clock.elapse(Duration.zero);
        }
      });
    });
  }

  test('a listing shown at the Home timeout expires the hub when it ends', () {
    fakeAsync((clock) {
      var now = _liveDvrTime;
      final (dio, server) = _server(liveDvrAt: now);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => now);
      const catalog = '/lineups/plex/channels';
      const hub = '/hubs/sections/home/whatsOnNow';
      final seconds = now.millisecondsSinceEpoch ~/ 1000;
      var firstHub = true;
      server.replies[hub] = (_) {
        if (!firstHub) return _schedule('Next show', [
          {'channelIdentifier': 'news-extra', 'beginsAt': seconds + 10, 'endsAt': seconds + 70},
        ]);
        return _schedule('Current show', [
          {'channelIdentifier': 'news-extra', 'beginsAt': seconds - 60, 'endsAt': seconds + 10},
          {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 10},
        ]);
      };
      final release = Completer<void>();
      var reads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == catalog && ++reads == 2) await release.future;
        handler.next(request);
      }));

      List? items;
      api.getRecommendedPrograms().then((value) => items = value['Items'] as List);
      clock.elapse(const Duration(seconds: 3));
      expect(items?.single['Name'], 'Current show');
      expect(server.reads(hub), 1);
      firstHub = false;
      now = now.add(const Duration(seconds: 11));
      items = null;
      api.getRecommendedPrograms().then((value) => items = value['Items'] as List);
      clock.elapse(Duration.zero);
      try {
        expect(items?.map((item) => item['Name']), ['Next show']);
        expect(server.reads(hub), 2);
      } finally {
        release.complete();
        clock.elapse(Duration.zero);
      }
    });
  });

  test('Home follows a ready replacement without waiting for the stalled catalog', () {
    fakeAsync((clock) {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
      const catalog = '/lineups/plex/channels';
      const hub = '/hubs/sections/home/whatsOnNow';
      final releaseInitial = Completer<void>();
      var reads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == catalog && ++reads == 1) await releaseInitial.future;
        handler.next(request);
      }));
      List? listings;
      Object? homeError;
      api.getRecommendedPrograms().then<void>(
        (value) => listings = value['Items'] as List,
        onError: (Object error) => homeError = error,
      );
      clock.elapse(Duration.zero);
      expect(reads, 1);
      expect(server.reads(hub), 0);
      bool? partial;
      api.getChannelGroups().then((value) => partial = value.partial);
      clock.elapse(Duration.zero);
      expect(reads, 2);
      expect(partial, isFalse);
      clock.elapse(const Duration(seconds: 3));
      try {
        expect(homeError, isNull);
        expect(listings?.map((item) => item['ChannelId']), [free]);
        expect(server.reads(hub), 1);
      } finally {
        releaseInitial.complete();
        clock.elapse(Duration.zero);
      }
    });
  });

  test('Free TV On Now skips an unrepresentable airing but keeps its sibling', () async {
    final (dio, server) = _server(liveDvrAt: _liveDvrTime);
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
    const hub = '/hubs/sections/home/whatsOnNow';
    final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
    server.replies[hub] = (_) => _schedule('On Now', [
      {'channelIdentifier': 'abc-66635fc0', 'beginsAt': seconds - 60, 'endsAt': 9000000000000000},
      {'channelIdentifier': 'news-extra', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
    ]);
    final programs = (await api.getRecommendedPrograms())['Items'] as List;
    expect(programs.map((item) => item['ChannelId']), ['channel-plex-news-extra']);
  });

  test('Home uses a Guide lineup published while an alias check is stalled', () {
    fakeAsync((clock) {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
      const catalog = '/lineups/plex/channels';
      const hub = '/hubs/sections/home/whatsOnNow';
      final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
      server.replies[hub] = (_) => _schedule('On Now', [
        {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
      ]);
      final releaseAlias = Completer<void>();
      var reads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == catalog && ++reads == 2) await releaseAlias.future;
        handler.next(request);
      }));
      List? listings;
      Object? homeError;
      api.getRecommendedPrograms().then<void>(
        (value) => listings = value['Items'] as List,
        onError: (Object error) => homeError = error,
      );
      clock.elapse(Duration.zero);
      expect(reads, 2);
      expect(listings, isNull);
      bool? partial;
      api.getChannelGroups().then((value) => partial = value.partial);
      clock.elapse(Duration.zero);
      expect(partial, isFalse);
      expect(reads, 3);
      try {
        expect(homeError, isNull);
        expect(listings?.map((item) => item['ChannelId']), [free]);
        expect(server.reads(hub), 1);
      } finally {
        releaseAlias.complete();
        clock.elapse(Duration.zero);
      }
    });
  });

  test('Home replaces stalled alias work when Guide changes the owner', () {
    fakeAsync((clock) {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
      const catalog = '/lineups/plex/channels';
      const hub = '/hubs/sections/home/whatsOnNow';
      var owner = 'west';
      final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
      server.replies[catalog] = (_) => _channels([
        for (final id in ['west', 'east']) {'id': id, if (id == owner) 'gridKey': 'moving-key'},
      ]);
      server.replies[hub] = (_) => _schedule('$owner show', [
        {'channelGridKey': 'moving-key', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
      ]);
      final releaseAlias = Completer<void>();
      var reads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == catalog && ++reads == 2) await releaseAlias.future;
        handler.next(request);
      }));
      List? listings;
      Object? homeError;
      api.getRecommendedPrograms().then<void>(
        (value) => listings = value['Items'] as List,
        onError: (Object error) => homeError = error,
      );
      clock.elapse(Duration.zero);
      expect(reads, 2);
      expect(listings, isNull);
      owner = 'east';
      bool? partial;
      api.getChannelGroups().then((value) => partial = value.partial);
      clock.elapse(Duration.zero);
      try {
        expect(partial, isFalse);
        expect(homeError, isNull);
        expect(listings?.single['ChannelId'], 'channel-plex-east');
        expect(listings?.single['Name'], 'east show');
        expect(server.reads(hub), 2);
      } finally {
        releaseAlias.complete();
        clock.elapse(Duration.zero);
      }
    });
  });

  test('Free TV On Now needs agreeing guide aliases without an exact station', () async {
    final (dio, server) = _server(liveDvrAt: _liveDvrTime);
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
    const hub = '/hubs/sections/home/whatsOnNow';
    final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
    server.replies['/lineups/plex/channels'] = (_) => _channels([
      {'id': 'west', 'gridKey': 'first-guide'},
      {'id': 'east', 'gridKey': 'second-guide'},
    ]);
    server.replies[hub] = (_) => {
      'MediaContainer': {
        'Metadata': [
          for (final (title, exact) in [('Conflicting', false), ('Exact ID', true)])
            {
              'title': title,
              if (exact) 'channelIdentifier': 'west',
              'gridKey': 'second-guide',
              'Media': [
                {'channelGridKey': 'first-guide', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
              ],
            },
        ],
      },
    };
    final programs = (await api.getRecommendedPrograms())['Items'] as List;
    expect(programs.single['ChannelId'], 'channel-plex-west');
    expect(programs.single['Name'], 'Exact ID');
  });

  test('a timed-out Free TV alias check leaves a finite On Now expiry', () {
    fakeAsync((clock) {
      var now = _liveDvrTime;
      final (dio, server) = _server(liveDvrAt: now);
      final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => now);
      const hub = '/hubs/sections/home/whatsOnNow';
      server.replies[hub] = (_) {
        final seconds = now.millisecondsSinceEpoch ~/ 1000;
        return _schedule('On Now', [
          {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
        ]);
      };
      final release = Completer<void>();
      var catalogReads = 0;
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == '/lineups/plex/channels' && ++catalogReads == 2) {
          await release.future;
        }
        handler.next(request);
      }));

      Object? firstFailure;
      api.getRecommendedPrograms().then<void>(
        (_) => fail('On Now should time out'),
        onError: (Object error) => firstFailure = error,
      );
      clock.elapse(Duration.zero);
      expect(catalogReads, 2);
      clock.elapse(const Duration(seconds: 3));
      expect(firstFailure, isA<TimeoutException>());
      now = now.add(const Duration(minutes: 10));
      Map<String, dynamic>? result;
      api.getRecommendedPrograms().then((value) => result = value);
      clock.elapse(Duration.zero);
      expect(result?['Items'], hasLength(1));
      expect(server.reads(hub), 2);
      release.complete();
      clock.elapse(Duration.zero);
    });
  });

  for (final releaseBeforeRetry in [false, true]) {
    test('On Now shows aliases verified after a temporary catalog failure (settled: $releaseBeforeRetry)', () {
      fakeAsync((clock) {
        final (dio, server) = _server(liveDvrAt: _liveDvrTime);
        final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
        const catalog = '/lineups/plex/channels';
        const hub = '/hubs/sections/home/whatsOnNow';
        final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
        server.replies[hub] = (_) => _schedule('On Now', [
          {'channelGridKey': 'provider-42', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
        ]);
        final release = Completer<void>();
        var catalogReads = 0;
        dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
          if (request.uri.path == catalog && ++catalogReads == 2) {
            await release.future;
          }
          handler.next(request);
        }));
        server.failWhen = (request) => request.uri.path == catalog && catalogReads == 3;
        server.failureStatus = () => 503;

        Object? firstFailure;
        api.getRecommendedPrograms().then<void>(
          (_) => fail('On Now should time out'),
          onError: (Object error) => firstFailure = error,
        );
        clock.elapse(Duration.zero);
        expect(catalogReads, 2);
        clock.elapse(const Duration(seconds: 3));
        expect(firstFailure, isA<TimeoutException>());
        if (releaseBeforeRetry) {
          release.complete();
          clock.elapse(Duration.zero);
        }

        Map<String, dynamic>? result;
        api.getRecommendedPrograms().then((value) => result = value);
        clock.elapse(Duration.zero);
        try {
          expect(catalogReads, 4);
          expect(server.reads(hub), 1);
          expect(result?['Items'], [
            isA<Map>().having((item) => item['ChannelId'], 'channel', free),
          ]);
        } finally {
          if (!release.isCompleted) release.complete();
          clock.elapse(Duration.zero);
        }
      });
    });
  }

  test('a fresh Home hub rechecks aliases and uses exact station IDs directly', () async {
    var now = DateTime.utc(2026, 10, 22, 20);
    var owner = 'west';
    final reference = <String, dynamic>{'channelIdentifier': 'west'};
    final server = _FakeServer((r) {
      final seconds = now.millisecondsSinceEpoch ~/ 1000;
      if (r.uri.path == '/lineups/plex/channels') {
        return {'MediaContainer': {'Channel': [for (final id in ['west', 'north'])
            {'id': id, if (id == owner) 'gridKey': 'moving-key'}]}};
      }
      final title = '$owner broadcast';
      if (reference.containsKey('channelGridKey')) owner = 'north';
      return {'MediaContainer': {'Metadata': [{'title': title, 'Media': [
              {...reference, 'beginsAt': seconds - 60, 'endsAt': seconds + 2},
          ]}]}};
    });
    final api = PlexLiveTvApi(Dio()..interceptors.add(server), cloudOnly: true, now: () => now);
    await api.getChannels();
    Future<Map> onNow() async =>
        ((await api.getRecommendedPrograms())['Items'] as List).single as Map;
    final first = await onNow();
    expect(first['ChannelId'], 'channel-plex-west');
    expect(server.reads('/lineups/plex/channels'), 1);
    reference..clear()..['channelGridKey'] = 'moving-key';
    now = DateTime.parse(first['EndDate']);
    final refreshed = await Future.wait([onNow(), onNow()]);
    expect(refreshed.map((row) => row['ChannelId']), everyElement('channel-plex-north'));
    expect(refreshed.map((row) => row['Name']), everyElement('north broadcast'));
    expect(server.requests.where((r) => r.uri.path.endsWith('/whatsOnNow')), hasLength(3));
  });

  test('On Now retains programs from healthy sources and propagates session errors', () async {
    const grid = '/tv.plex.providers.epg.xmltv:2/grid';
    for (final (path, status, expected) in <(String, int?, String?)>[
      ('/hubs/sections/home/whatsOnNow', 404, tuner),
      (grid, null, free), (grid, 403, free), (grid, 503, free),
      (grid, 401, null), ('/livetv/dvrs', 403, null),
    ]) {
      final (dio, server) = _server(liveDvrAt: _liveDvrTime);
      server.fail(path, status);
      final result = PlexLiveTvApi(dio, now: () => _liveDvrTime)
          .getRecommendedPrograms(limit: 4);
      if (expected == null) {
        await expectLater(result, _httpError(status!));
      } else {
        expect(((await result)['Items'] as List).map((p) => p['ChannelId']), [expected]);
      }
    }
    final (dio, _) = _server(malformedDvrGrid: true);
    final result = await PlexLiveTvApi(dio).getRecommendedPrograms();
    expect((result['Items'] as List).map((p) => p['ChannelId']), [free]);
  });

  test('On Now fills slots vacated by a tuner showing ending during the hub read', () async {
    final (dio, server) = _server();
    final start = DateTime.utc(2026, 10, 22, 20);
    final seconds = start.millisecondsSinceEpoch ~/ 1000;
    var now = start;
    Map<String, dynamic> airing(String channel, int duration) => {
      'beginsAt': seconds - 60, 'endsAt': seconds + duration, 'channelIdentifier': channel,
    };
    server.replies['/tv.plex.providers.epg.xmltv:2/grid'] =
        (_) => _schedule('Ending', [airing('4', 1)]);
    final entered = Completer<void>(), release = Completer<void>();
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
      if (request.uri.path == '/hubs/sections/home/whatsOnNow') {
        entered.complete();
        await release.future;
        handler.resolve(Response(requestOptions: request, data: _schedule(
          'News', [airing('abc-66635fc0', 300), airing('news-extra', 600)],
        )));
      } else {
        handler.next(request);
      }
    }));
    final api = PlexLiveTvApi(dio, now: () => now);
    final before = await api.getRecommendedPrograms(limit: 1);
    expect(before['Items'].map((row) => row['ChannelId']), [tuner]);
    final response = api.getRecommendedPrograms(limit: 2);
    await entered.future;
    now = start.add(const Duration(seconds: 1));
    release.complete();
    expect((await response)['Items'].map((row) => row['ChannelId']), [free, extra]);
  });

  test('program lookup distinguishes a catalog outage from a missing Free TV station', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    const path = '/lineups/plex/channels';
    const program = 'airing-plex-1792699200-abc-66635fc0';
    const unknown = 'airing-plex-1792699200-unknown';

    server.fail(path, 503);
    await expectLater(api.getProgram(program), _httpError(503));
    expect((await api.testGuide([free]))['FailedChannelIds'], [free]);

    server.failWhen = null;
    await expectLater(api.getProgram(unknown), throwsStateError);
    server.fail(path, 503);
    expect((await api.getChannelGroups()).partial, isTrue);
    await expectLater(api.getProgram(unknown), _httpError(503));
    expect(server.reads('/grid'), 0);
    expect((await api.getProgram(program))['Id'], program);
  });

  test('a removed station cannot borrow a grid with the same suffix', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    await api.getChannelGroups();
    server.replies['/lineups/plex/channels'] = (_) => _channels([{'id': 'new-66635fc0'}]);
    await api.getChannelGroups();
    final response = await api.testGuide([free, 'channel-plex-new-66635fc0']);
    expect(response['FailedChannelIds'], [free]);
    expect((response['Items'] as List).map((p) => p['ChannelId']), ['channel-plex-new-66635fc0']);
    expect(server.reads('/grid'), 1);
  });

  test('incomplete Free TV grids can retry through a media server', () async {
    final (dio, server) = _server();
    final grid = <String, dynamic>{'size': 2, 'Metadata': []};
    server.replies['/grid'] = (_) => {'MediaContainer': grid};
    final api = PlexLiveTvApi(dio);
    await expectLater(api.testGuide([free]), throwsFormatException);
    grid.addAll({'size': 1, 'Metadata': [17]});
    final partial = await api.testGuide([free, tuner]);
    expect(partial['FailedChannelIds'], [free]);
    expect((partial['Items'] as List).map((row) => row['ChannelId']).toSet(), {tuner});
    grid['Metadata'] = [{'Media': [null]}];
    await expectLater(api.testGuide([free]), throwsFormatException);
    grid.addAll({'size': 0, 'Metadata': []});
    expect((await api.testGuide([free]))['Items'], isEmpty);
    expect((await api.testGuide([free]))['Items'], isEmpty);
    expect(server.reads('/grid'), 4);
  });

  test('Home shows a tuner outage when Free TV has nothing airing and recovers on retry', () async {
    final (dio, server) = _server(liveDvrAt: _liveDvrTime);
    final api = PlexLiveTvApi(dio, now: () => _liveDvrTime);
    Future<List> onNow() async => (await api.getRecommendedPrograms(limit: 1))['Items'] as List;
    server.replies['/lineups/plex/channels'] = (_) => _channels([], size: 0);
    expect(await onNow(), hasLength(1));
    server.fail('/tv.plex.providers.epg.xmltv:2/grid', 503);
    await expectLater(onNow(), throwsA(isA<DioException>()
        .having((e) => e.response?.statusCode, 'status', 503)
        .having((e) => e.requestOptions.uri.path, 'path', endsWith(':2/grid'))));
    server.failWhen = null;
    expect(await onNow(), hasLength(1));
    server.tunerReply = {'MediaContainer': {'Metadata': {}}};
    await expectLater(onNow(), throwsFormatException);
    server.tunerReply = {'MediaContainer': {'size': 1}};
    await expectLater(onNow(), throwsFormatException);
    server.tunerReply = {};
    await expectLater(onNow(), throwsFormatException);
    server.tunerReply = {'MediaContainer': {'Metadata': []}};
    expect(await onNow(), isEmpty);
    server.discoveryReply = {'MediaContainer': {'size': 1}};
    await api.getChannelGroups();
    await expectLater(onNow(), throwsFormatException);
    server.discoveryReply = {'MediaContainer': {'size': 0}};
    expect(await onNow(), isEmpty);
  });

  test('Home surfaces a partial tuner outage only when no source has a live program', () async {
    final (dio, server) = _server(secondDvr: true);
    final api = PlexLiveTvApi(dio, now: () => DateTime.utc(2026, 10, 22, 20, 30));
    Future<List> onNow() async => (await api.getRecommendedPrograms(limit: 1))['Items'] as List;
    server.fail('/tv.plex.providers.epg.xmltv:2/grid', 503);
    server.replies['/hubs/sections/home/whatsOnNow'] = (_) =>
        _schedule('Free TV', [{..._airing, 'channelIdentifier': 'abc-66635fc0'}]);
    expect((await onNow()).single['ChannelId'], free);

    server.replies['/lineups/plex/channels'] = (_) => _channels([], size: 0);
    await api.getChannelGroups();
    await expectLater(onNow(), _httpError(503));

    server.replies['/tv.plex.providers.epg.xmltv:3/grid'] = (_) =>
        _schedule('Tuner', [{..._airing, 'channelIdentifier': '7'}]);
    expect((await onNow()).single['ChannelId'], 'channel-3-7');
  });

  test('recording from the guide targets the selected channel, showing and time', () async {
    final (dio, server) = _server(secondDvr: true);
    final api = PlexLiveTvApi(dio);
    var otherGridReads = 0;
    server.failWhen = (request) {
      if (request.uri.path != '/tv.plex.providers.epg.xmltv:3/grid') return false;
      otherGridReads++;
      return true;
    };
    server.failureStatus = () => 403;
    final result = await api.testGuide([tuner]);
    final programs = (result['Items'] as List).cast<Map>();
    expect(programs, hasLength(2));
    final selected = programs.first;
    final expected = {
      'Id': 'airing-2-1792699380-4', 'ChannelId': tuner, 'Name': 'Teletubbies',
      'EpisodeTitle': 'Episode 5', 'IsPremiere': true, 'IndexNumber': 5,
      'StartDate': '2026-10-22T20:03:00.000Z', 'TimerId': 'once',
    };
    for (final field in expected.entries) {
      expect(selected, containsPair(field.key, field.value));
    }
    expect(programs.last['Name'], 'SuperKitties');
    expect(programs.last['IsMovie'], isFalse);
    expect(programs.last.containsKey('TimerId'), isFalse);
    final grid = server.requests.singleWhere((r) => r.uri.path.endsWith('/grid'));
    expect(grid.queryParameters['type'], '1,4');

    final bounded = await api.getGuide(
      startDate: DateTime.utc(2026, 10, 22, 21, 4), endDate: DateTime.utc(2026, 10, 22, 23),
      channelIds: [tuner, 'channel-2-9'],
    );
    expect((bounded['Items'] as List).map((item) => item['Name']), ['SuperKitties']);
    await api.createTimer(selected['Id']);
    final post = server.requests.singleWhere((r) => r.method == 'POST');
    expect(post.uri.path, '/media/subscriptions');
    expect(post.uri.query, startsWith('hints%5Btype%5D=4&'));
    expect(post.uri.queryParameters, allOf(
      containsPair('type', '4'), containsPair('targetLibrarySectionID', '2'),
      containsPair('prefs[recordPartials]', 'true'), containsPair('prefs[lineupChannel]', '4'),
      containsPair('prefs[startTimeslot]', '1792699380'),
    ));
    expect(otherGridReads, 0);
  });

  test('manage a series rule and cancel individual scheduled showings', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio);
    await api.createSeriesTimer('airing-2-1792699380-4',
        settings: {'RecordNewOnly': false, 'SkipEpisodesInLibrary': true});
    final post = server.requests.singleWhere((r) => r.method == 'POST');
    expect(post.uri.queryParameters['type'], '2');
    expect(post.uri.queryParameters['prefs[onlyNewAirings]'], '0');
    final rule = await api.getSeriesTimer('8');
    expect(rule['RecordNewOnly'], isTrue);
    await api.updateSeriesTimer('8', {...rule, 'RecordNewOnly': false});
    final put = server.requests.singleWhere((r) => r.method == 'PUT');
    expect(put.uri.path, '/media/subscriptions/8');
    expect(put.uri.queryParameters, {'prefs[onlyNewAirings]': '0'});

    final timers = ((await api.getTimers())['Items'] as List).cast<Map>();
    expect((timers.first['Id'], timers.first['ProgramId'], timers.first['Status']),
        ('once', 'airing-2-1792699380-4', 'New'));
    expect(timers.first.containsKey('SeriesTimerId'), isFalse);
    expect((timers.last['ProgramId'], timers.last['SeriesTimerId'], timers.last['Status']),
        ('airing-2-1792710000-9', '8', 'InProgress'));
    await api.cancelTimer(timers.first['Id']);
    await api.cancelTimer(timers.last['ProgramId']);
    expect(server.requests.where((r) => r.method == 'DELETE').map((r) => r.uri.path),
        ['/media/subscriptions/7', '/media/grabbers/operations/weekly']);
  });

  test('a missing Free TV program list is retryable until Plex confirms zero', () async {
    final grid = <String, dynamic>{'size': 1};
    final (dio, server) = _server();
    server.replies['/grid'] = (_) => {'MediaContainer': grid};
    final api = PlexLiveTvApi(dio, cloudOnly: true);
    Future<Map<String, dynamic>> guide() => api.testGuide([free]);
    await expectLater(guide(), throwsFormatException);
    grid.clear();
    await expectLater(guide(), throwsFormatException);
    grid['size'] = 0;
    expect((await guide())['Items'], isEmpty);
    expect((await guide())['Items'], isEmpty);
    expect(server.reads('/grid'), 3);
  });

  test('Free TV guide and program details share the published grid key', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio, cloudOnly: true);
    final result = await api.getGuide(
      startDate: DateTime.utc(2026, 10, 22, 20).toLocal(),
      endDate: DateTime.utc(2026, 10, 22, 22).toLocal(),
      channelIds: ['channel-plex-abc-66635fc0'],
    );

    final programs = (result['Items'] as List).cast<Map>();
    expect(programs.map((p) => p['Id']), [
      'airing-plex-1792699200-abc-66635fc0',
    ]);
    expect((await api.getProgram(programs.single['Id']))['Name'], 'Law Abiding Citizen');
    expect(server.requests.map((r) => r.uri.path), ['/lineups/plex/channels', '/grid']);
    expect(server.requests.last.queryParameters, {
      'date': '2026-10-22', 'channelGridKey': 'provider-42',
    });

    server.fail('/lineups/plex/channels', 503);
    expect((await api.getChannelGroups()).partial, isTrue);
    expect((await api.getProgram(programs.single['Id']))['Name'], 'Law Abiding Citizen');
    expect(server.reads('/grid'), 1);
    Future<Map<String, dynamic>> sameWindow([List<String>? ids]) => api.getGuide(
      startDate: DateTime.utc(2026, 10, 22, 20).toLocal(),
      endDate: DateTime.utc(2026, 10, 22, 22).toLocal(),
      channelIds: ids,
    );
    expect((await sameWindow([free]))['Items'], result['Items']);
    expect((await sameWindow())['Items'], containsAll(programs));

    // A fresh server-backed client has never verified this station's grid key.
    final offline = PlexLiveTvApi(dio);
    final readsBeforeColdLookup = server.reads('/grid');
    await expectLater(offline.getProgram(programs.single['Id']), _httpError(503));
    expect(server.reads('/grid'), readsBeforeColdLookup);

    final readsBeforeDenial = server.reads('/grid');
    server.failureStatus = () => 403;
    await expectLater(api.getChannelGroups(), _httpError(403));
    await expectLater(sameWindow(), _httpError(403));
    await expectLater(api.getProgram(programs.single['Id']), _httpError(403));

    server.failureStatus = () => 503;
    await expectLater(sameWindow([free]), _httpError(503));
    await expectLater(sameWindow(), _httpError(503));
    await expectLater(api.getProgram(programs.single['Id']), _httpError(503));
    expect(server.reads('/grid'), readsBeforeDenial);
  });

  test('a later guide batch can expire a cached grid without losing its listings', () async {
    var now = DateTime.utc(2026, 10, 22, 12);
    const stations = ['a', 'b', 'c', 'd'];
    final (dio, server) = _server();
    server.replies['/lineups/plex/channels'] = (_) => _channels([for (final id in stations) {'id': id}]);
    server.replies['/grid'] = (r) {
      final station = r.queryParameters['channelGridKey'];
      if (station == 'c') now = now.add(const Duration(minutes: 2));
      return _schedule('Show $station', [_airing]);
    };
    final api = PlexLiveTvApi(dio, cloudOnly: true, gridCacheNow: () => now);
    Future<Map> guide(List<String> ids) => api.testGuide([for (final id in ids) 'channel-plex-$id']);
    await guide(['a']);
    now = now.add(const Duration(minutes: 9));
    final result = await guide(stations);
    expect((result['Items'] as List).map((item) => item['Name']), unorderedEquals(
      [for (final id in stations) 'Show $id'],
    ));
    expect(result['FailedChannelIds'], isNull);
    Iterable<Object?> requestedGridKeys() => server.requests
        .where((request) => request.uri.path == '/grid')
        .map((request) => request.uri.queryParameters['channelGridKey']);
    expect(requestedGridKeys(), ['a', 'b', 'c', 'd']);
    await guide(['a']);
    expect(requestedGridKeys(), ['a', 'b', 'c', 'd', 'a']);
  });

  for (final recovered in [false, true]) {
    test('a pending Free TV grid reflects catalog access (recovered: $recovered)', () async {
      final (dio, server) = _server();
      final api = PlexLiveTvApi(dio, cloudOnly: true);
      await api.getChannels();
      final entered = Completer<void>();
      final release = Completer<void>();
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (request, handler) async {
        if (request.uri.path == '/grid' && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
        handler.next(request);
      }));

      final pending = api.testGuide([free]);
      try {
        await entered.future.timeout(const Duration(seconds: 3));
        const catalog = '/lineups/plex/channels';
        server.fail(catalog, 403);
        await expectLater(api.getChannelGroups(), _httpError(403));
        if (recovered) {
          server.failWhen = null;
          expect((await api.getChannelGroups()).channels, hasLength(2));
        } else {
          server.fail(catalog, 503);
          await expectLater(api.getChannelGroups(), _httpError(503));
        }
      } finally {
        release.complete();
      }

      if (recovered) {
        final result = await pending;
        expect(result['Items'], isEmpty);
        expect(result['FailedChannelIds'], [free]);
      } else {
        await expectLater(pending, _httpError(403));
      }
    });
  }

  test('a guide refresh during station reassignment drops the stale grid and caches each new schedule', () async {
    final started = Completer<void>(), release = Completer<void>();
    final (dio, server) = _server();
    var owner = 'west';
    server.replies['/lineups/plex/channels'] = (_) => _channels([
      for (final id in ['west', 'north']) {'id': id, 'gridKey': id == owner ? 'shared' : 'other'},
    ]);
    server.replies['/grid'] = (r) => _schedule(
        r.queryParameters['channelGridKey'] == 'shared' ? '$owner show' : 'Other show', [_airing]);
    dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (r, handler) async {
      if (r.uri.path == '/grid' && !started.isCompleted) {
        final schedule = server.replies['/grid']!(r);
        server.requests.add(r);
        started.complete();
        await release.future;
        handler.resolve(Response(requestOptions: r, data: schedule));
        return;
      }
      handler.next(r);
    }));
    final api = PlexLiveTvApi(dio, cloudOnly: true);
    Future<Map> guide(String station) => api.testGuide(['channel-plex-$station']);
    final pending = guide('west');
    await started.future;
    owner = 'north';
    await api.getChannelGroups();
    release.complete();
    final stale = await pending;
    expect(stale['Items'], isEmpty);
    expect(stale['FailedChannelIds'], ['channel-plex-west']);
    for (final station in ['west', 'north']) {
      final priorReads = server.reads('/grid');
      final result = await guide(station);
      expect(server.reads('/grid'), priorReads + 1);
      final item = (result['Items'] as List).single;
      expect(item['ChannelId'], 'channel-plex-$station');
      expect(item['Name'], station == owner ? 'north show' : 'Other show');
      final reads = server.reads('/grid');
      expect((await guide(station))['Items'], result['Items']);
      expect(server.reads('/grid'), reads);
    }
  });

  for (final publishFirst in [true, false]) {
    test('an old grid preserves a catalog refresh (publish first: $publishFirst)', () async {
      const catalog = '/lineups/plex/channels';
      final (dio, server) = _server();
      final api = PlexLiveTvApi(dio);
      await api.getChannels();
      server.replies[catalog] = (_) => _channels([{'id': 'abc-66635fc0', 'gridKey': 'replacement'}]);
      server.replies['/grid'] = (r) => _schedule('News', [
        if (r.queryParameters['date'] == '2026-10-22') {..._airing, 'channelIdentifier': 'news-extra'},
      ]);

      final firstGrid = Completer<void Function()>(), lastGrid = Completer<void Function()>();
      final catalogRead = Completer<void Function()>();
      dio.interceptors.insert(0, InterceptorsWrapper(onRequest: (r, handler) {
        final gate = switch ((r.uri.path, r.queryParameters['date'])) {
          ('/grid', '2026-10-19') => firstGrid,
          ('/grid', '2026-10-22') => lastGrid,
          (catalog, _) => catalogRead,
          _ => null,
        };
        if (gate == null || gate.isCompleted) return handler.next(r);
        gate.complete(() => handler.next(r));
      }));

      // Four days put the last grid in a second batch, after the refresh starts.
      final guide = api.getGuide(channelIds: [free],
          startDate: DateTime.utc(2026, 10, 19), endDate: DateTime.utc(2026, 10, 23));
      final releaseFirst = await firstGrid.future;
      final refresh = api.getChannelGroups();
      final publish = await catalogRead.future;
      releaseFirst();
      final releaseLast = await lastGrid.future;
      if (publishFirst) {
        publish();
        await refresh;
      }
      releaseLast();
      expect((await guide)['FailedChannelIds'], [free]);
      if (!publishFirst) publish();
      final lineup = await refresh;
      expect(lineup.partial, isFalse);
      expect((await api.getChannels())['Items'], lineup.channels);
      expect(server.reads(catalog), 2);
    });
  }

  test('a conflicting grid station during a catalog outage is retryable', () async {
    const channel = free;
    final (dio, server) = _server();
    final media = <String, dynamic>{..._airing, 'channelIdentifier': channel, 'channelId': 'news-extra'};
    server.replies['/grid'] = (_) => _schedule('News', [media, {'beginsAt': 1792699200}]);
    final api = PlexLiveTvApi(dio);
    await api.getChannels();
    server.fail('/lineups/plex/channels', 503);
    expect((await api.getChannelGroups()).partial, isTrue);
    Future<Map> guide() => api.testGuide([channel]);
    final failed = await guide();
    expect(failed['Items'], isEmpty);
    expect(failed['FailedChannelIds'], [channel]);
    server.failWhen = null;
    media['channelId'] = {'id': 'abc-66635fc0'};
    final recovered = await guide();
    expect((recovered['Items'] as List).single['ChannelId'], channel);
    expect(recovered.containsKey('FailedChannelIds'), isFalse);
    expect(server.reads('/grid'), 2);
  });

  test('On Now skips conflicting explicit stations and accepts agreeing references', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(dio, now: () => DateTime.utc(2026, 10, 22, 20, 30));
    server.discoveryReply = {'MediaContainer': {'Dvr': []}};
    server.replies['/hubs/sections/home/whatsOnNow'] = (_) => {
      'MediaContainer': {
        'Metadata': [
          for (final id in [extra, free])
            {'title': id, 'channelId': id, 'Media': [{..._airing, 'channelIdentifier': 'abc-66635fc0'}]},
        ],
      },
    };
    final programs = (await api.getRecommendedPrograms())['Items'] as List;
    expect(programs.single['Name'], free);
    expect(programs.single['ChannelId'], free);
  });

  test('Free TV On Now checks explicit references to protected stations', () async {
    final (dio, server) = _server();
    final api = PlexLiveTvApi(
      dio, cloudOnly: true, now: () => DateTime.utc(2026, 10, 22, 20, 30),
    );
    server.replies['/hubs/sections/home/whatsOnNow'] = (_) => {
      'MediaContainer': {
        'Metadata': [
          for (final (title, station) in [('Wrong station', 'locked-1'), ('Right station', free)])
            {
              'title': title,
              'channelId': station,
              'Media': [{..._airing, 'channelIdentifier': 'abc-66635fc0'}],
            },
        ],
      },
    };
    final programs = (await api.getRecommendedPrograms())['Items'] as List;
    expect(programs.single['Name'], 'Right station');
    expect(programs.single['ChannelId'], free);
  });

  test('Free TV On Now ignores protected stations without refreshing aliases', () async {
    final (dio, server) = _server(liveDvrAt: _liveDvrTime);
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
    const catalog = '/lineups/plex/channels';
    const hub = '/hubs/sections/home/whatsOnNow';
    final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
    server.replies[hub] = (_) => _schedule('Protected airing', [
      {'channelIdentifier': 'locked-1', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
    ]);
    await api.getChannels();
    var catalogFailures = 0;
    server.failWhen = (request) => request.uri.path == catalog;
    server.failureStatus = () {
      catalogFailures++;
      return 503;
    };

    expect((await api.getRecommendedPrograms())['Items'], isEmpty);
    expect(catalogFailures, 0);
  });

  test('Free TV On Now checks all known guide keys before matching an alias', () async {
    final (dio, server) = _server(liveDvrAt: _liveDvrTime);
    final api = PlexLiveTvApi(dio, cloudOnly: true, now: () => _liveDvrTime);
    const hub = '/hubs/sections/home/whatsOnNow';
    final seconds = _liveDvrTime.millisecondsSinceEpoch ~/ 1000;
    server.replies['/lineups/plex/channels'] = (_) => _channels([
      {'id': 'west', 'gridKey': 'shared'},
      {'id': 'east', 'gridKey': 'shared', 'drm': true},
      {'id': 'north', 'gridKey': 'unique'},
    ]);
    server.replies[hub] = (_) => {
      'MediaContainer': {
        'Metadata': [
          for (final (title, shared, station) in [
            ('Conflicting keys', true, null),
            ('Unique key', false, null),
            ('Exact station', true, 'west'),
          ])
            {
              'title': title,
              if (shared) 'gridKey': 'shared',
              if (station != null) 'channelId': station,
              'Media': [
                {'channelGridKey': 'unique', 'beginsAt': seconds - 60, 'endsAt': seconds + 60},
              ],
            },
        ],
      },
    };
    final programs = (await api.getRecommendedPrograms())['Items'] as List;
    expect(programs.map((item) => (item['Name'], item['ChannelId'])), unorderedEquals([
      ('Unique key', 'channel-plex-north'),
      ('Exact station', 'channel-plex-west'),
    ]));
  });

  test('a free channel plays straight from plex.tv', () async {
    final (dio, server) = _server();
    final info = await PlexPlaybackApi(dio, const {
      'X-Plex-Product': 'Moonfin',
    }).getPlaybackInfo('channel-plex-abc-66635fc0');

    final source = (info['MediaSources'] as List).single as Map;
    expect(
      source['TranscodingUrl'],
      startsWith(
        'https://epg.provider.plex.tv/library/parts/abc-66635fc0.m3u8?',
      ),
    );
    expect(source['SupportsDirectPlay'], isFalse);
    expect(server.requests, isEmpty);
  });

  test('a tuner channel is tuned, decided, then streamed', () async {
    final (dio, server) = _server();
    final api = PlexPlaybackApi(dio, const {'X-Plex-Product': 'Moonfin'});
    final info = await api.getPlaybackInfo('channel-2-4');

    expect(server.requests.map((r) => r.uri.path), [
      '/livetv/dvrs/2/channels/4/tune',
      '/video/:/transcode/universal/decision',
    ]);
    final source = (info['MediaSources'] as List).single as Map;
    final start = Uri.parse(source['TranscodingUrl'] as String);
    expect(start.path, '/video/:/transcode/universal/start.m3u8');
    expect(start.queryParameters['path'], '/livetv/sessions/f00d');
    expect(start.queryParameters['session'], info['PlaySessionId']);

    await api.reportPlaybackProgress({
      'ItemId': 'channel-2-4',
      'PlaySessionId': info['PlaySessionId'],
      'PositionTicks': 300000000,
    });
    expect(
      server.requests.last.uri.queryParameters,
      allOf(
        containsPair('ratingKey', '12345'),
        containsPair('key', '/livetv/sessions/f00d'),
        containsPair('time', '30000'),
      ),
    );
  });

  test('only a cap a broadcast could pass reaches a tuner stream', () async {
    Future<Map<String, String>> startFor(int bitrate) async {
      final (dio, _) = _server();
      final info = await PlexPlaybackApi(dio, const {}).getPlaybackInfo(
        'channel-2-4',
        requestBody: {'MaxStreamingBitrate': bitrate},
      );
      final source = (info['MediaSources'] as List).single as Map;
      return Uri.parse(source['TranscodingUrl'] as String).queryParameters;
    }

    expect((await startFor(120000000)).containsKey('maxVideoBitrate'), isFalse);
    expect((await startFor(8000000))['maxVideoBitrate'], '8000');
  });
}
