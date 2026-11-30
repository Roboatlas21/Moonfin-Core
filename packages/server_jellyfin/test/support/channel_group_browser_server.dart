import 'dart:convert';
import 'dart:io';

import 'package:stream_channel/stream_channel.dart';

Future<void> hybridMain(StreamChannel<dynamic> channel) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  var redirectTargetHits = 0;
  server.listen((request) async {
    final response = request.response;
    response.headers
      ..set('Access-Control-Allow-Origin', '*')
      ..set('Access-Control-Allow-Methods', 'GET, OPTIONS')
      ..set('Access-Control-Allow-Headers', 'Authorization')
      ..contentType = ContentType.json;
    if (request.method == 'OPTIONS') {
      response.statusCode = HttpStatus.noContent;
    } else if (request.uri.path == '/redirect-target') {
      redirectTargetHits++;
      response.statusCode = HttpStatus.badRequest;
    } else if (!(request.headers
            .value(HttpHeaders.authorizationHeader)
            ?.contains('Token="test-token"') ??
        false)) {
      response.statusCode = HttpStatus.unauthorized;
    } else {
      switch (request.uri.path) {
        case '/jellyfin/Moonfin/LiveTv/ChannelGroups':
          response.write(
            jsonEncode({
              'supported': true,
              'channels': [
                {
                  'Id': 'station',
                  'Name': 'Station',
                  'groups': ['Local'],
                },
              ],
            }),
          );
        case '/redirecting/Moonfin/LiveTv/ChannelGroups':
          response.statusCode = HttpStatus.temporaryRedirect;
          response.headers.set(HttpHeaders.locationHeader, '/redirect-target');
        case '/redirecting/LiveTv/Channels':
          response.write(
            jsonEncode({
              'Items': [
                {'Id': 'station', 'Name': 'Station'},
              ],
              'redirectTargetHits': redirectTargetHits,
            }),
          );
        default:
          response.statusCode = HttpStatus.notFound;
      }
    }
    await response.close();
  });
  channel.sink.add('http://${server.address.address}:${server.port}');
}
