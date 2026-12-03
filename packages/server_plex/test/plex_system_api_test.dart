import 'package:dio/dio.dart';
import 'package:server_core/server_core.dart';
import 'package:server_plex/src/api/plex_apis.dart';
import 'package:test/test.dart';

void main() {
  late Dio dio;
  late List<RequestOptions> requests;

  setUp(() {
    dio = Dio(
      BaseOptions(
        baseUrl: 'https://server.invalid',
        connectTimeout: const Duration(seconds: 8),
        receiveTimeout: const Duration(seconds: 30),
      ),
    );
    requests = [];
  });

  tearDown(() => dio.close());

  void replyWith(int status) {
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          requests.add(request);
          final response = Response(
            requestOptions: request,
            statusCode: status,
            data: const <String, dynamic>{},
          );
          if (status == 200) {
            handler.resolve(response);
          } else {
            handler.reject(
              DioException.badResponse(
                statusCode: status,
                requestOptions: request,
                response: response,
              ),
            );
          }
        },
      ),
    );
  }

  test(
    'a rejected account token still counts as a Plex Free TV ping answer',
    () async {
      replyWith(401);
      final system = PlexSystemApi(dio, cloudOnly: true);
      final users = PlexUsersApi(dio, () => 'viewer', (_) {}, cloudOnly: true);

      expect(await system.ping(), isTrue);
      await expectLater(
        users.getCurrentUser(),
        throwsA(
          isA<DioException>().having(
            (error) => error.response?.statusCode,
            'status',
            401,
          ),
        ),
      );
      const accountUrl = 'https://plex.tv/api/v2/user';
      expect(requests.map((request) => request.uri.toString()), [accountUrl, accountUrl]);
    },
  );

  test(
    'Plex Free TV bounds its ping while a failed endpoint stays unreachable',
    () async {
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            requests.add(request);
            handler.reject(
              DioException.receiveTimeout(
                timeout: request.receiveTimeout!,
                requestOptions: request,
              ),
            );
          },
        ),
      );
      final system = PlexSystemApi(dio, cloudOnly: true);

      expect(await system.ping(), isFalse);
      final request = requests.single;
      expect(request.connectTimeout, SystemApi.pingTimeout);
      expect(request.receiveTimeout, SystemApi.pingTimeout);
    },
  );

  test('a bad gateway does not count as a Plex Free TV ping answer', () async {
    replyWith(502);
    expect(await PlexSystemApi(dio, cloudOnly: true).ping(), isFalse);
  });

  test(
    'a Plex Media Server still answers a ping on its public identity route',
    () async {
      replyWith(200);
      expect(await PlexSystemApi(dio).ping(), isTrue);
      expect(requests.single.uri.path, '/identity');
    },
  );
}
