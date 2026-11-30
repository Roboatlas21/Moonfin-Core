import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:server_core/server_core.dart';
import 'package:web/web.dart' as web;

void configureChannelGroupTransport(Dio dio) {
  final adapter = dio.httpClientAdapter;
  if (adapter is! _ChannelGroupTransport) {
    dio.httpClientAdapter = _ChannelGroupTransport(adapter);
  }
}

class _ChannelGroupTransport implements HttpClientAdapter {
  _ChannelGroupTransport(this._delegate);

  final HttpClientAdapter _delegate;
  final _activeRequests = <web.AbortController>{};

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.extra[sameOriginRedirectsOnly] != true) {
      return _delegate.fetch(options, requestStream, cancelFuture);
    }

    final controller = web.AbortController();
    _activeRequests.add(controller);
    unawaited(cancelFuture?.then((_) => controller.abort()));
    try {
      final response = _getGroups(options, controller);
      final timeout = options.receiveTimeout;
      if (timeout == null || timeout <= Duration.zero) return await response;
      return await response.timeout(
        timeout,
        onTimeout: () {
          controller.abort();
          throw DioException.receiveTimeout(
            timeout: timeout,
            requestOptions: options,
          );
        },
      );
    } finally {
      _activeRequests.remove(controller);
    }
  }

  Future<ResponseBody> _getGroups(
    RequestOptions options,
    web.AbortController controller,
  ) async {
    final headers = web.Headers();
    options.headers.forEach(
      (name, value) => headers.set(name, value.toString()),
    );
    final response = await web.window
        .fetch(
          options.uri.toString().toJS,
          web.RequestInit(
            method: options.method,
            headers: headers,
            redirect: 'manual',
            signal: controller.signal,
          ),
        )
        .toDart;
    if (response.type == 'opaqueredirect') {
      // Fetch stops at the redirect and conceals the Location. Surface it
      // without a destination so Dio takes the existing channel-list fallback.
      return ResponseBody.fromBytes(const [], 302);
    }
    final contentType = response.headers.get(Headers.contentTypeHeader);
    final body = await response.arrayBuffer().toDart;
    return ResponseBody.fromBytes(
      body.toDart.asUint8List(),
      response.status,
      headers: {
        if (contentType != null) Headers.contentTypeHeader: [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {
    if (force) {
      for (final controller in _activeRequests) {
        controller.abort();
      }
    }
    _delegate.close(force: force);
  }
}
