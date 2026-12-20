import 'dart:async';
import 'dart:io';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:smtc_windows/smtc_windows.dart' as win;

typedef MediaCommand = Future<void> Function(String action, Map<String, dynamic> data);

// The Discord bot is the only audio renderer. This class publishes metadata
// and routes system media commands to the authenticated remote controller.
class RemoteAudioHandler extends BaseAudioHandler {
  MediaCommand? command;
  Future<void> send(String name, [Map<String, dynamic> data = const {}]) async {
    await command?.call(name, data);
  }
  @override
  Future<void> play() => send('resume');
  @override
  Future<void> pause() => send('pause');
  @override
  Future<void> stop() => send('stop');
  @override
  Future<void> skipToNext() => send('skip');
  @override
  Future<void> skipToPrevious() => send('previous');
  @override
  Future<void> seek(Duration position) => send('seek', {'position': position.inMilliseconds / 1000});
  @override
  Future<void> androidSetRemoteVolume(int volume) => send('volume', {'volume': volume});
  @override
  Future<void> androidAdjustRemoteVolume(AndroidVolumeDirection direction) async {
    final current = androidPlaybackInfo.valueOrNull;
    if (current is RemoteAndroidPlaybackInfo) {
      final delta = direction.name == 'up' ? 5 : direction.name == 'down' ? -5 : 0;
      if (delta != 0) await androidSetRemoteVolume((current.volume + delta).clamp(0, 200).toInt());
    }
  }
}

class SystemMedia {
  RemoteAudioHandler? _handler;
  win.SMTCWindows? _windows;
  StreamSubscription<win.PressedButton>? _buttons;
  MediaCommand? command;
  bool enabled = true;
  String _key = '';
  Future<void> _pending = Future.value();

  Future<void> init() async {
    try {
      if (Platform.isWindows) {
        await win.SMTCWindows.initialize();
        final smtc = _windows = win.SMTCWindows(enabled: false);
        _buttons = smtc.buttonPressStream.listen((button) {
          final name = switch (button) {
            win.PressedButton.play => 'resume',
            win.PressedButton.pause => 'pause',
            win.PressedButton.next => 'skip',
            win.PressedButton.previous => 'previous',
            win.PressedButton.stop => 'stop',
            _ => null,
          };
          if (name != null) unawaited(command?.call(name, {}) ?? Future.value());
        });
      } else if (Platform.isAndroid || Platform.isLinux) {
        final handler = RemoteAudioHandler();
        await AudioService.init(
          builder: () => handler,
          config: const AudioServiceConfig(
            androidNotificationChannelId: 'com.playify.deck.remote',
            androidNotificationChannelName: 'Playify remote playback',
            androidStopForegroundOnPause: false,
          ),
        );
        _handler = handler;
        handler.command = (name, data) async { await command?.call(name, data); };
      }
    } catch (e) { debugPrint('System media unavailable: $e'); }
  }

  void publish(Map<String, dynamic>? snapshot) {
    final active = enabled ? snapshot : null;
    final playback = active?['playback'] as Map?;
    final track = playback?['current'] as Map?;
    final playing = playback?['state'] == 'playing';
    final position = ((playback?['position'] as num? ?? 0) * 1000).round();
    final duration = ((track?['duration'] as num? ?? 0) * 1000).round();
    final canSeek = active?['capabilities']?['can_seek'] == true;
    final volume = (active?['settings']?['volume'] as num? ?? 100).round();
    final title = track?['title']?.toString() ?? '';
    final artist = track?['artist']?.toString() ?? '';
    final thumb = Uri.tryParse(track?['thumbnail']?.toString() ?? '');
    final art = thumb?.scheme == 'https' ? thumb : null;
    final key = track == null ? '' : '$title|$artist|$art|$duration|$playing|${position ~/ 1000}|$volume|$canSeek';
    if (key == _key) return;
    _key = key;
    final handler = _handler;
    if (handler != null) {
      if (track == null) {
        handler.mediaItem.add(null);
        handler.playbackState.add(PlaybackState());
      } else {
        handler.mediaItem.add(MediaItem(id: track['url']?.toString() ?? title, title: title,
          artist: artist, duration: Duration(milliseconds: duration), artUri: art));
        handler.androidPlaybackInfo.add(RemoteAndroidPlaybackInfo(
          volumeControlType: AndroidVolumeControlType.absolute, maxVolume: 200, volume: volume.clamp(0, 200).toInt()));
        handler.playbackState.add(PlaybackState(
          controls: [MediaControl.skipToPrevious, playing ? MediaControl.pause : MediaControl.play,
            MediaControl.skipToNext, MediaControl.stop],
          androidCompactActionIndices: const [0, 1, 2],
          systemActions: canSeek ? const {MediaAction.seek} : const {},
          processingState: AudioProcessingState.ready, playing: playing,
          updatePosition: Duration(milliseconds: position)));
      }
    }
    final smtc = _windows;
    if (smtc == null) return;
    // Serialize Windows updates to avoid out-of-order metadata from snapshots.
    _pending = _pending.then((_) async {
      if (key != _key) return;
      if (track == null) {
        await smtc.setPlaybackStatus(win.PlaybackStatus.stopped);
        await smtc.disableSmtc();
        return;
      }
      await smtc.enableSmtc();
      await smtc.updateMetadata(win.MusicMetadata(title: title, artist: artist, thumbnail: art?.toString() ?? ''));
      await smtc.updateTimeline(win.PlaybackTimeline(startTimeMs: 0, endTimeMs: duration,
        positionMs: position, minSeekTimeMs: 0, maxSeekTimeMs: duration));
      await smtc.setIsPlayEnabled(true);
      await smtc.setIsPauseEnabled(true);
      await smtc.setIsNextEnabled(true);
      await smtc.setIsPrevEnabled(true);
      await smtc.setIsStopEnabled(true);
      await smtc.setPlaybackStatus(playing ? win.PlaybackStatus.playing : win.PlaybackStatus.paused);
    }).catchError((Object e) {debugPrint('System media update failed: $e');});
  }

  Future<void> dispose() async {
    command = null;
    publish(null);
    await _pending;
    await _buttons?.cancel();
    await _windows?.dispose();
  }
}
