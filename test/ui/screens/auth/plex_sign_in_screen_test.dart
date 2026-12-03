import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/auth/repositories/plex_repository.dart';
import 'package:moonfin/data/services/plex_tv_service.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:moonfin/ui/screens/auth/plex_sign_in_screen.dart';
import 'package:moonfin/util/platform_detection.dart';

class _PlexTv extends Mock implements PlexTvService {}

class _Repository extends Mock implements PlexRepository {}

void main() {
  Future<void> pumpSignIn(WidgetTester tester) async {
    final router = GoRouter(
      initialLocation: Destinations.plexSignIn,
      routes: [
        GoRoute(
          path: Destinations.plexSignIn,
          builder: (_, _) => const PlexSignInScreen(),
        ),
        GoRoute(
          path: Destinations.home,
          builder: (_, _) => const Scaffold(body: Text('Home')),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets(
    'Free TV can reauthorize and open Home without server discovery',
    (tester) async {
      final tv = _PlexTv();
      final repo = _Repository();
      GetIt.instance.registerSingleton<PlexTvService>(tv);
      GetIt.instance.registerSingleton<PlexRepository>(repo);
      addTearDown(() => GetIt.instance.reset());
      var pin = 0;
      when(tv.createPin).thenAnswer(
        (_) async =>
            PlexPin(id: ++pin, code: 'PIN-$pin', expiresAt: DateTime.utc(2100)),
      );
      when(() => tv.checkPin(1)).thenAnswer((_) async => 'expired');
      when(() => tv.checkPin(2)).thenAnswer((_) async => 'approved');
      final discovery = Completer<List<PlexServer>>();
      when(() => repo.loadServers('expired'))
          .thenAnswer((_) => discovery.future);
      when(() => repo.loadServers('approved'))
          .thenThrow(Exception('Server discovery unavailable'));
      final request = RequestOptions(path: 'https://plex.tv/api/v2/user');
      when(() => repo.connectCloud('expired')).thenThrow(
        DioException(
          requestOptions: request,
          response: Response(requestOptions: request, statusCode: 401),
          type: DioExceptionType.badResponse,
        ),
      );
      when(() => repo.connectCloud('approved')).thenAnswer((_) async => true);

      await pumpSignIn(tester);
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(PlexSignInScreen)),
      );
      expect(find.text(l10n.loadingLinkedServers), findsOneWidget);
      await tester.tap(find.text(l10n.plexFreeTvCloudTitle));
      await tester.pumpAndSettle();
      discovery.complete([]);
      await tester.pump();
      expect(find.text(l10n.plexFreeTvCloudTitle), findsNothing);
      await tester.tap(find.text(l10n.tryAgain));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.plexFreeTvCloudTitle));
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsOneWidget);
      verify(() => repo.connectCloud('expired')).called(1);
      verify(() => repo.connectCloud('approved')).called(1);
    },
  );

  group('TV remote Free TV selection', () {
    setUp(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.tv));
    tearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));

    testWidgets('reaches and opens Free TV from Back using the D-pad', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final tv = _PlexTv();
      final repo = _Repository();
      GetIt.instance.registerSingleton<PlexTvService>(tv);
      GetIt.instance.registerSingleton<PlexRepository>(repo);
      addTearDown(() => GetIt.instance.reset());
      const server = PlexServer(
        id: 'pms',
        name: 'Personal Plex',
        version: '1',
        accessToken: 'pms-token',
        connections: [(uri: 'http://192.0.2.1:32400', address: '192.0.2.1:32400')],
      );
      when(tv.createPin).thenAnswer(
        (_) async => PlexPin(id: 1, code: 'TEST', expiresAt: DateTime.utc(2100)),
      );
      when(() => tv.checkPin(1)).thenAnswer((_) async => 'approved');
      when(() => repo.loadServers('approved')).thenAnswer((_) async => [server]);
      when(() => repo.connectCloud('approved')).thenAnswer((_) async => true);

      await pumpSignIn(tester);
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(tester.element(find.byType(PlexSignInScreen)));
      final back = Focus.of(tester.element(find.text(l10n.back)));
      final personalServer = Focus.of(tester.element(find.text(server.name)));
      final freeTv = Focus.of(tester.element(find.text(l10n.plexFreeTvCloudTitle)));
      back.requestFocus();
      await tester.pump();
      expect(back.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(personalServer.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(freeTv.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsOneWidget);
      verify(() => repo.connectCloud('approved')).called(1);
      verifyNever(() => repo.connect(server, 'approved'));
    });
  });

  for (final completionOrder in [
    'older first',
    'newer first',
    'older failure first',
    'older failure last',
    'rows reordered',
  ]) {
    testWidgets('server discovery keeps its latest result ($completionOrder)', (tester) async {
      final tv = _PlexTv();
      final repo = _Repository();
      GetIt.instance.registerSingleton<PlexTvService>(tv);
      GetIt.instance.registerSingleton<PlexRepository>(repo);
      addTearDown(() => GetIt.instance.reset());
      const old = PlexServer(
        id: 'pms',
        name: 'Original PMS',
        version: '1',
        accessToken: 'pms',
        connections: [(uri: 'http://192.0.2.1:32400', address: '192.0.2.1:32400')],
      );
      final reordersRows = completionOrder == 'rows reordered';
      final moved = PlexServer(
        id: reordersRows ? 'other' : 'pms',
        name: 'Moved PMS',
        version: '1',
        accessToken: 'pms',
        connections: [(uri: 'http://192.0.2.2:32400', address: '192.0.2.2:32400')],
      );
      final first = Completer<List<PlexServer>>();
      final second = Completer<List<PlexServer>>();
      var discoveries = 0;
      when(tv.createPin).thenAnswer(
        (_) async => PlexPin(id: 1, code: 'TEST', expiresAt: DateTime.utc(2100)),
      );
      when(() => tv.checkPin(1)).thenAnswer((_) async => 'approved');
      when(() => repo.loadServers('approved')).thenAnswer((_) async {
        switch (++discoveries) {
          case 1:
            throw Exception('Server discovery unavailable');
          case 2:
            return first.future;
          case 3:
            return second.future;
          default:
            throw StateError('Unexpected discovery');
        }
      });
      when(() => repo.connect(old, 'approved')).thenAnswer((_) async => true);
      when(() => repo.connect(moved, 'approved')).thenAnswer((_) async => true);
      await pumpSignIn(tester);
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(tester.element(find.byType(PlexSignInScreen)));
      await tester.tap(find.text(l10n.tryAgain));
      await tester.tap(find.text(l10n.tryAgain));
      expect(discoveries, 3);
      if (reordersRows) {
        first.complete([old, moved]);
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(find.text(old.name)).dy,
          lessThan(tester.getTopLeft(find.text(moved.name)).dy),
        );
        FocusNode oldServerFocus() => Focus.of(tester.element(find.text(old.name)));
        oldServerFocus().requestFocus();
        await tester.pump();
        expect(oldServerFocus().hasPrimaryFocus, isTrue);
        second.complete([moved, old]);
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(find.text(moved.name)).dy,
          lessThan(tester.getTopLeft(find.text(old.name)).dy),
        );
        expect(oldServerFocus().hasPrimaryFocus, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.text('Home'), findsOneWidget);
        verify(() => repo.connect(old, 'approved')).called(1);
        verifyNever(() => repo.connect(moved, 'approved'));
        return;
      }
      if (completionOrder == 'older first') {
        first.complete([old]);
        await tester.pumpAndSettle();
        expect(find.text(old.name), findsOneWidget);
      } else if (completionOrder == 'older failure first') {
        first.completeError(Exception('Old discovery failure'));
        await tester.pumpAndSettle();
        expect(find.text(l10n.tryAgain), findsOneWidget);
      }
      second.complete([moved]);
      await tester.pumpAndSettle();
      expect(find.text(moved.name), findsOneWidget);
      if (completionOrder == 'older failure last') {
        first.completeError(Exception('Old discovery failure'));
      } else if (completionOrder == 'newer first') {
        first.complete([old]);
      }
      await tester.pumpAndSettle();
      expect(find.text(moved.name), findsOneWidget);
      expect(find.text(old.name), findsNothing);
      expect(find.text(l10n.tryAgain), findsNothing);
      await tester.tap(find.text(moved.name));
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsOneWidget);
      verifyNever(() => repo.connect(old, 'approved'));
      verify(() => repo.connect(moved, 'approved')).called(1);
    });
  }

  testWidgets('Try Again reloads servers after Free TV also fails', (
    tester,
  ) async {
    final tv = _PlexTv();
    final repo = _Repository();
    GetIt.instance.registerSingleton<PlexTvService>(tv);
    GetIt.instance.registerSingleton<PlexRepository>(repo);
    addTearDown(() => GetIt.instance.reset());
    const server = PlexServer(
      id: 'pms',
      name: 'Home PMS',
      version: '1',
      accessToken: 'pms',
      connections: [],
    );
    when(tv.createPin).thenAnswer(
      (_) async => PlexPin(id: 1, code: 'TEST', expiresAt: DateTime.utc(2100)),
    );
    when(() => tv.checkPin(1)).thenAnswer((_) async => 'approved');
    var discoveryFailed = false;
    when(() => repo.loadServers('approved')).thenAnswer((_) async {
      if (!discoveryFailed) {
        discoveryFailed = true;
        throw Exception('Server discovery unavailable');
      }
      return [server];
    });
    var cloudAttempts = 0;
    when(() => repo.connectCloud('approved'))
        .thenAnswer((_) async => ++cloudAttempts == 2);

    await pumpSignIn(tester);
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PlexSignInScreen)),
    );
    await tester.tap(find.text(l10n.plexFreeTvCloudTitle));
    await tester.pumpAndSettle();
    expect(find.text(server.name), findsNothing);
    expect(find.text(l10n.refresh), findsNothing);

    await tester.tap(find.text(l10n.tryAgain));
    await tester.pumpAndSettle();
    expect(find.text(server.name), findsOneWidget);
    expect(find.text(l10n.tryAgain), findsNothing);
    expect(cloudAttempts, 1);

    await tester.tap(find.text(l10n.plexFreeTvCloudTitle));
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    verify(() => repo.loadServers('approved')).called(2);
    verify(() => repo.connectCloud('approved')).called(2);
    verify(tv.createPin).called(1);
  });

  group('Free TV password sign-in with a PIN check in flight', () {
    late _PlexTv tv;
    late _Repository repo;
    late Completer<String?> oldPin;
    late Completer<bool> passwordConnection;

    Future<AppLocalizations> selectFreeTv(WidgetTester tester) async {
      tv = _PlexTv();
      repo = _Repository();
      GetIt.instance.registerSingleton<PlexTvService>(tv);
      GetIt.instance.registerSingleton<PlexRepository>(repo);
      addTearDown(() => GetIt.instance.reset());

      oldPin = Completer<String?>();
      passwordConnection = Completer<bool>();
      var pin = 0;
      when(tv.createPin).thenAnswer(
        (_) async =>
            PlexPin(id: ++pin, code: 'PIN-$pin', expiresAt: DateTime.utc(2100)),
      );
      when(() => tv.checkPin(1)).thenAnswer((_) => oldPin.future);
      when(() => tv.signIn('viewer', 'password'))
          .thenAnswer((_) async => 'password-token');
      when(() => repo.loadServers(any())).thenAnswer((_) async => []);
      when(() => repo.connectCloud('password-token'))
          .thenAnswer((_) => passwordConnection.future);

      await pumpSignIn(tester);
      verify(() => tv.checkPin(1)).called(1);
      final l10n = AppLocalizations.of(
        tester.element(find.byType(PlexSignInScreen)),
      );
      await tester.tap(find.text(l10n.plexSignInWithPassword));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'viewer');
      await tester.enterText(find.byType(TextField).last, 'password');
      await tester.tap(find.widgetWithIcon(OutlinedButton, Icons.login));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.plexFreeTvCloudTitle));
      await tester.pump();
      verify(() => repo.connectCloud('password-token')).called(1);
      return l10n;
    }

    testWidgets('opens Home even if the old PIN is approved', (tester) async {
      await selectFreeTv(tester);
      oldPin.complete('abandoned-token');
      await tester.pump();
      passwordConnection.complete(true);
      await tester.pumpAndSettle();

      expect(find.text('Home'), findsOneWidget);
      verifyNever(() => repo.loadServers('abandoned-token'));
    });

    testWidgets('a late PIN error cannot interrupt reauthorization', (
      tester,
    ) async {
      final l10n = await selectFreeTv(tester);
      var approved = false;
      when(() => tv.checkPin(2))
          .thenAnswer((_) async => approved ? 'fresh-token' : null);
      when(() => repo.connectCloud('fresh-token')).thenAnswer((_) async => true);

      final request = RequestOptions(path: 'https://plex.tv/api/v2/user');
      final denied = DioException(
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 401),
        type: DioExceptionType.badResponse,
      );
      passwordConnection.completeError(denied);
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.tryAgain));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      verify(() => tv.checkPin(2)).called(1);

      oldPin.completeError(denied);
      await tester.pump();
      approved = true;
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.plexFreeTvCloudTitle));
      await tester.pumpAndSettle();

      expect(find.text('Home'), findsOneWidget);
      verify(() => repo.connectCloud('fresh-token')).called(1);
    });
  });

  testWidgets('server retry keeps approval after a 503 and renews it after a 401', (
    tester,
  ) async {
    final tv = _PlexTv();
    final repo = _Repository();
    GetIt.instance.registerSingleton<PlexTvService>(tv);
    GetIt.instance.registerSingleton<PlexRepository>(repo);
    addTearDown(() => GetIt.instance.reset());
    const server = PlexServer(
      id: 'pms',
      name: 'Home PMS',
      version: '1',
      accessToken: 'pms',
      connections: [],
    );
    var pin = 0;
    when(tv.createPin).thenAnswer(
      (_) async =>
          PlexPin(id: ++pin, code: 'PIN-$pin', expiresAt: DateTime.utc(2100)),
    );
    when(() => tv.checkPin(1)).thenAnswer((_) async => 'first');
    when(() => tv.checkPin(2)).thenAnswer((_) async => 'renewed');
    when(() => repo.loadServers(any())).thenAnswer((_) async => [server]);
    var attempts = 0;
    final request = RequestOptions(path: 'https://plex.tv/api/v2/user');
    when(() => repo.connect(server, 'first')).thenAnswer((_) async {
      throw DioException(
        requestOptions: request,
        response: Response(
          requestOptions: request,
          statusCode: ++attempts == 1 ? 503 : 401,
        ),
        type: DioExceptionType.badResponse,
      );
    });
    when(() => repo.connect(server, 'renewed')).thenAnswer((_) async => false);

    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: PlexSignInScreen(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PlexSignInScreen)),
    );
    await tester.tap(find.text(server.name));
    await tester.pumpAndSettle();
    expect(find.text(server.name), findsOneWidget);
    await tester.tap(find.text(l10n.tryAgain));
    await tester.pumpAndSettle();
    expect(find.text(server.name), findsOneWidget);
    expect(attempts, 1);
    verify(() => repo.loadServers('first')).called(2);
    await tester.tap(find.text(server.name));
    await tester.pumpAndSettle();
    expect(find.text(server.name), findsNothing);
    expect(find.text(l10n.plexFreeTvCloudTitle), findsNothing);
    verify(() => repo.connect(server, 'first')).called(2);

    await tester.tap(find.text(l10n.tryAgain));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    await tester.tap(find.text(server.name));
    await tester.pumpAndSettle();
    verify(() => repo.loadServers('renewed')).called(1);
    verify(() => repo.connect(server, 'renewed')).called(1);
    verify(tv.createPin).called(2);
  });

  testWidgets('failed Plex connections keep both choices and the approved token', (
    tester,
  ) async {
    final tv = _PlexTv();
    final repo = _Repository();
    GetIt.instance.registerSingleton<PlexTvService>(tv);
    GetIt.instance.registerSingleton<PlexRepository>(repo);
    addTearDown(() => GetIt.instance.reset());
    const server = PlexServer(
      id: 'pms',
      name: 'Home PMS',
      version: '1',
      accessToken: 'pms',
      connections: [],
    );
    when(tv.createPin).thenAnswer(
      (_) async => PlexPin(id: 1, code: 'TEST', expiresAt: DateTime.utc(2100)),
    );
    when(() => tv.checkPin(1)).thenAnswer((_) async => 'token');
    when(() => repo.loadServers('token')).thenAnswer((_) async => [server]);
    when(() => repo.connect(server, 'token')).thenAnswer((_) async => false);
    when(() => repo.connectCloud('token')).thenAnswer((_) async => false);

    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: PlexSignInScreen(),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    await tester.tap(find.text(server.name));
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PlexSignInScreen)),
    );
    expect(find.text(l10n.unableToConnectTo(server.name)), findsOneWidget);
    expect(find.text(server.name), findsOneWidget);
    await tester.tap(find.text(l10n.plexFreeTvCloudTitle));
    await tester.pumpAndSettle();
    expect(find.text(l10n.loginFailed), findsWidgets);
    expect(find.text(server.name), findsOneWidget);
    await tester.tap(find.text(server.name));
    await tester.pumpAndSettle();
    verify(() => repo.connectCloud('token')).called(1);
    verify(() => repo.connect(server, 'token')).called(2);
    verify(tv.createPin).called(1);
  });
}
