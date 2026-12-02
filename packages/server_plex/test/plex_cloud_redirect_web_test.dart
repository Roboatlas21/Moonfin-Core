@TestOn('browser')
library;

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:server_core/server_core.dart';
import 'package:server_plex/src/api/plex_live_tv_api.dart';
import 'package:server_plex/src/api/plex_live_tv_favorites_api.dart';
import 'package:test/test.dart';

void main() {
  test(
    'the browser reads and writes Plex Cloud data directly and rejects redirects',
    () async {
      final fixture = spawnHybridUri(
        'fixtures/plex_cloud_server.dart',
        message: Uri.base.origin,
      );
      final origin = await fixture.stream.first as String;
      var redirect = false;
      Dio client() {
        final dio = Dio(BaseOptions(baseUrl: origin));
        addTearDown(dio.close);
        dio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (request, handler) {
              if (request.uri.host == 'epg.provider.plex.tv') {
                request.path =
                    '$origin${redirect ? '/redirect' : ''}${request.uri.path}';
              }
              handler.next(request);
            },
          ),
        );
        return dio;
      }

      final guideClient = client();
      Future<List> channels() async =>
          (await PlexLiveTvApi(guideClient).getChannels())['Items'] as List;
      final favorites = PlexLiveTvFavoritesApi(dio: client());
      const device = DeviceInfo(
        id: 'test',
        name: 'test',
        appName: 'Moonfin',
        appVersion: '1',
      );
      const rows = [
        {'source': 'provider://fixture', 'id': 'one'},
      ];
      Future<List> read() =>
          favorites.readFavorites(deviceInfo: device, accountToken: 'fixture');
      Future<void> write() => favorites.writeFavorites(
        deviceInfo: device,
        accountToken: 'fixture',
        rows: rows,
      );

      expect((await channels()).single['Id'], 'channel-plex-one');
      await write();
      expect(await read(), rows);

      redirect = true;
      expect(await channels(), isEmpty);
      await expectLater(read(), throwsA(isA<DioException>()));
      await expectLater(write(), throwsA(isA<DioException>()));
      final counts = (await guideClient.get('/counts')).data;
      expect(counts, {'redirects': 3, 'followed': 0});
    },
  );

  test('a favorite save can get its reply after the connect timeout', () async {
    final fixture = spawnHybridUri(
      'fixtures/plex_cloud_server.dart',
      message: Uri.base.origin,
    );
    final messages = StreamIterator(fixture.stream);
    addTearDown(messages.cancel);
    expect(await messages.moveNext(), isTrue);
    final origin = messages.current as String;
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(milliseconds: 450),
      receiveTimeout: const Duration(seconds: 3),
    ));
    addTearDown(dio.close);
    dio.interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
      request.path = '$origin/slow${request.uri.path}';
      handler.next(request);
    }));
    final favorites = PlexLiveTvFavoritesApi(dio: dio);
    const device = DeviceInfo(
      id: 'test',
      name: 'test',
      appName: 'Moonfin',
      appVersion: '1',
    );
    const rows = [
      {'source': 'provider://fixture', 'id': 'one'},
    ];

    var completed = false;
    final write = favorites.writeFavorites(
      deviceInfo: device,
      accountToken: 'fixture',
      rows: rows,
    ).whenComplete(() => completed = true);
    Future<void> checkHeldReply() async {
      try {
        expect(await messages.moveNext().timeout(const Duration(seconds: 2)), isTrue);
        expect(messages.current, 'put-received');
        await Future<void>.delayed(const Duration(milliseconds: 800));
        expect(completed, isFalse);
      } finally {
        fixture.sink.add('release');
      }
    }
    await Future.wait([write, checkHeldReply()]);
    expect(
      await favorites.readFavorites(deviceInfo: device, accountToken: 'fixture'),
      rows,
    );
  });

  test(
    'a progressing browser response still reaches its total deadline',
    () async {
      final fixture = spawnHybridUri(
        'fixtures/plex_cloud_server.dart',
        message: Uri.base.origin,
      );
      final origin = await fixture.stream.first as String;
      const timeout = Duration(milliseconds: 600);
      final dio = Dio(
        BaseOptions(
          baseUrl: origin,
          connectTimeout: timeout,
          receiveTimeout: timeout,
        ),
      );
      addTearDown(dio.close);
      PlexLiveTvApi(dio);
      final elapsed = Stopwatch()..start();
      await expectLater(
        dio.get('/trickle', options: Options(followRedirects: false)),
        throwsA(
          isA<DioException>()
              .having((e) => e.type, 'type', DioExceptionType.receiveTimeout)
              .having(
                (e) => (e.error as TimeoutException).duration,
                'configured deadline',
                timeout + timeout,
              ),
        ),
      );
      // Allow for scheduling delays but require the timeout before the
      // fixture finishes its five-second response.
      expect(elapsed.elapsed, allOf(
        greaterThanOrEqualTo(timeout + timeout ~/ 2),
        lessThan(const Duration(seconds: 4)),
      ));
      dio.options
        ..connectTimeout = const Duration(seconds: 6)
        ..receiveTimeout = const Duration(seconds: 6);
      final counts = await dio.get('/counts');
      expect(counts.data, {'redirects': 0, 'followed': 0});
    },
  );
}
