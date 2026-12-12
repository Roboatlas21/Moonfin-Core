import 'package:dio/dio.dart';

/// Opts a request into the same redirect restrictions as a protected client.
/// Set [Options.followRedirects] to false on the initial request so the
/// interceptor can evaluate each redirect.
const sameOriginRedirectsOnly = 'sameOriginRedirectsOnly';

/// Interceptor that follows HTTP redirects (301, 302, 307, 308) for all
/// request methods including POST/PUT, which Dart's HttpClient does not
/// follow automatically. GET and HEAD requests with [sameOriginRedirectsOnly]
/// also follow 303.
///
/// The redirected request is sent again with its headers and body. With
/// [sameOriginOnly] a redirect is only followed when it stays on the same
/// origin, or upgrades `http` to `https` on the same host (see
/// [isSameOriginRedirect]). Anything else is returned to the caller as the
/// original error, so a bearer token or a password in the body never reaches
/// another site. Off by default, which keeps the Jellyfin and Emby behavior.
Interceptor redirectInterceptor(Dio dio, {bool sameOriginOnly = false}) {
  return InterceptorsWrapper(
    onError: (error, handler) async {
      final statusCode = error.response?.statusCode;
      final guardedRequest =
          error.requestOptions.extra[sameOriginRedirectsOnly] == true;
      final method = error.requestOptions.method;
      if (statusCode != null &&
          (statusCode == 301 ||
              statusCode == 302 ||
              statusCode == 307 ||
              statusCode == 308 ||
              (statusCode == 303 &&
                  guardedRequest &&
                  (method == 'GET' || method == 'HEAD')))) {
        final depth =
            (error.requestOptions.extra['_redirectDepth'] as int?) ?? 0;
        if (depth >= 5) return handler.next(error);
        final locations = error.response?.headers['location'];
        if (locations == null || locations.length != 1) {
          return handler.next(error);
        }
        final location = locations.single;
        if (location.isNotEmpty) {
          try {
            final reference = Uri.tryParse(location);
            if (reference == null) return handler.next(error);
            final redirectUri = error.requestOptions.uri.resolveUri(reference);
            if ((sameOriginOnly || guardedRequest) &&
                !isSameOriginRedirect(error.requestOptions.uri, redirectUri)) {
              return handler.next(error);
            }
            final request = error.requestOptions;
            final extra = {...request.extra, '_redirectDepth': depth + 1};
            if (guardedRequest) {
              // Location already supplies the complete redirect query.
              final response = await dio.fetch(
                request.copyWith(
                  path: redirectUri.toString(),
                  queryParameters: <String, dynamic>{},
                  extra: extra,
                  followRedirects: false,
                ),
              );
              return handler.resolve(response);
            }
            final response = await dio.request(
              redirectUri.toString(),
              data: request.data,
              queryParameters: request.queryParameters,
              options: Options(
                method: method,
                headers: request.headers,
                receiveTimeout: request.receiveTimeout,
                extra: extra,
              ),
            );
            return handler.resolve(response);
          } on FormatException {
            return handler.next(error);
          } on DioException catch (e) {
            return handler.next(e);
          }
        }
      }
      handler.next(error);
    },
  );
}

/// Whether a redirect from [from] to [to] stays on the same origin: same
/// host, scheme and port, or an upgrade from `http` to `https` on the same
/// host. An upgrade may come from any port (a server on `:8080` sending people
/// to its HTTPS address is normal) but must land on the default HTTPS port or
/// on the port it came from. Any other port on the host could be a different
/// service.
bool isSameOriginRedirect(Uri from, Uri to) {
  if (from.host.toLowerCase() != to.host.toLowerCase()) return false;
  if (from.scheme == to.scheme) return from.port == to.port;
  if (from.scheme != 'http' || to.scheme != 'https') return false;
  return to.port == 443 || to.port == from.port;
}
