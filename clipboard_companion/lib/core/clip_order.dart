import 'models.dart';

/// Which clip each device sent last. Every copy travels on its own, so a large
/// picture can arrive after the text that was copied next. It is still a clip to
/// list, but must not replace that text on the clipboard.
class ClipOrder {
  /// No request takes longer to arrive. A clip that seems older than this was not
  /// overtaken: the clock of its device was set back.
  static const _longestDelay = Duration(seconds: 15);

  final _newest = <String, DateTime>{};

  /// Whether nothing the device sent later has arrived before this clip.
  bool isNewest({required String deviceId, required DateTime sentAt}) {
    final id = canonicalDeviceId(deviceId);
    final delay = _newest[id]?.difference(sentAt) ?? Duration.zero;
    if (delay > Duration.zero && delay <= _longestDelay) return false;
    _newest[id] = sentAt;
    return true;
  }
}
