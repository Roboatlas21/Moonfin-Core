import 'dart:async';

import 'package:playback_core/playback_core.dart';

import '../../../data/models/aggregated_item.dart';
import '../../../data/viewmodels/live_tv_guide_view_model.dart';

/// PlaybackManager permits a 15-second ready wait and can retry once through a
/// server transcode. This leaves enough room for both attempts plus their
/// handoff.
const channelTuneTimeout = Duration(seconds: 35);

/// Tunes a live channel with the same playback options on both players.
Future<PlaybackBringupState?> tuneLiveTvChannel({
  required GuideChannel channel,
  required String serverId,
  required PlaybackManager manager,
  required bool enableDirectPlay,
}) {
  final item = AggregatedItem(
    id: channel.id,
    serverId: serverId,
    rawData: channel.rawData,
  );
  return observeChannelTune(
    channelId: channel.id,
    states: manager.bringupStateStream,
    timeout: channelTuneTimeout,
    start: () => manager.playItems(
      [item],
      enableDirectPlay: enableDirectPlay,
      // A server remux keeps the original codecs and provides an HLS live
      // window even with direct play off.
      enableDirectStream: true,
      // Keep server transcoding available if direct play fails.
      enableTranscoding: true,
    ),
  );
}

/// Starts one channel tune and waits for that attempt's terminal bring-up
/// state. A terminal event is accepted only after an in-progress event exposes
/// the attempt's session token, so late events from an older tune are ignored.
Future<PlaybackBringupState?> observeChannelTune({
  required String channelId,
  required Stream<PlaybackBringupState> states,
  required Future<void> Function() start,
  required Duration timeout,
}) async {
  final terminal = Completer<PlaybackBringupState>();
  int? sessionToken;
  final subscription = states.listen((state) {
    if (state.itemId != channelId) return;
    final token = state.sessionToken;
    if (state.phase.isInProgress && token != null) {
      if (sessionToken == null || token > sessionToken!) {
        sessionToken = token;
      }
      return;
    }
    if (sessionToken == null || token != sessionToken) return;
    if ((state.phase == PlaybackBringupPhase.ready ||
            state.phase == PlaybackBringupPhase.failed) &&
        !terminal.isCompleted) {
      terminal.complete(state);
    }
  });

  PlaybackBringupState? result;
  try {
    await Future.wait<void>([
      start(),
      terminal.future.then<void>((state) => result = state),
    ], eagerError: true).timeout(timeout);
  } catch (_) {
    return null;
  } finally {
    await subscription.cancel();
  }
  return result;
}
