import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'content_hasher.dart';
import 'crypto_utils.dart';
import 'file_transfer_crypto.dart';
import 'file_transfer_models.dart';
import 'models.dart';
import 'paired_device_store.dart';
import 'replay_guard.dart';
import 'safe_name.dart';
import 'volume_free_space.dart';

/// UI-facing event emitted as a transfer progresses on the receiving side.
class FileTransferReceiveEvent {
  final String type; // started | progress | completed | failed | cancelled
  final String transferId;

  /// The paired device the file comes from.
  final String sourceDeviceId;
  final String? fileName;

  /// The size announced for the whole file ('started' only).
  final int? fileSize;
  final int received;
  final int total;
  final String? path;
  final String? reason;

  FileTransferReceiveEvent(
    this.type,
    this.transferId, {
    required this.sourceDeviceId,
    this.fileName,
    this.fileSize,
    this.received = 0,
    this.total = 0,
    this.path,
    this.reason,
  });
}

/// Response returned by the receiver for a `/v1/file/*` request, translated into a shelf
/// `Response` by the server layer.
class FileTransferResponse {
  final int statusCode;
  final Map<String, dynamic> body;

  /// The request opened with the sender's pair key and is not a replay, whatever
  /// the answer: the sender is there and is who it says.
  final bool authenticated;
  FileTransferResponse(
    this.statusCode,
    this.body, {
    this.authenticated = false,
  });

  FileTransferResponse asAuthenticated() =>
      FileTransferResponse(statusCode, body, authenticated: true);
}

enum _WriteOutcome { written, alreadyReceived, failed }

class _Session {
  final FileOfferPayload offer;

  /// The offered name, cleaned: shown while receiving and used to save the file.
  final String fileName;
  final String sourceDeviceId;
  final SecretKey fileKey;
  final File tempFile;
  final RandomAccessFile raf;
  final Set<int> received = {};

  /// Plaintext bytes of the distinct chunks already on disk.
  int bytesWritten = 0;
  DateTime lastActivity;

  /// A finish is hashing this session: a second finish gets 409, and GC
  /// keeps it alive however long the hash takes.
  bool finishing = false;

  /// Tail of this session's chunk writes. Every write runs after the previous
  /// one settles: the writes share [raf]'s file position.
  Future<void> writeChain = Future<void>.value();

  _Session({
    required this.offer,
    required this.fileName,
    required this.sourceDeviceId,
    required this.fileKey,
    required this.tempFile,
    required this.raf,
    required this.lastActivity,
  });
}

/// Receives chunked file transfers. Sessions live in memory; chunk plaintext is written to
/// a `.part` temp file at `index * chunkSize` offsets; sessions GC after an idle timeout.
class FileReceiver {
  final PairedDeviceStore pairedStore;

  /// This device's id: the recipient every inbound envelope must be sealed for.
  final String localDeviceId;
  final Directory transfersDirectory;
  final Directory Function() destinationProvider;
  final DateTime Function() now;
  final Duration idleTimeout;

  /// Shared with the clip endpoint in production (one guard per process).
  final ReplayGuard replayGuard;

  /// Bytes available on the transfers volume.
  final Future<int> Function() freeSpaceProvider;

  /// Writes one chunk's plaintext at a byte offset (a seam for tests).
  final Future<void> Function(RandomAccessFile raf, int offset, List<int> bytes)
  chunkWriter;

  /// Hashes a finished temp file off the main isolate (a seam for tests).
  final Future<String> Function(String path) fileHasher;

  /// Copies a finished file to where the user finds it, on Android to Downloads. The
  /// sender is told that it was delivered only then. Null when it is moved to
  /// [destinationProvider] instead.
  final Future<void> Function(File file, String fileName)? publish;

  final _sessions = <String, _Session>{};

  /// Offers past validation whose session is still being set up: holding the id
  /// here before the first `await` keeps a concurrent identical offer from
  /// opening (and leaking) a second handle.
  final _pendingOffers = <String, ({String source, int size})>{};

  /// Cancelled transfer id -> when it was cancelled; pruned after
  /// [FileTransferConstants.cancelledRetention].
  final _cancelled = <String, DateTime>{};
  final _events = StreamController<FileTransferReceiveEvent>.broadcast();

  FileReceiver({
    required this.pairedStore,
    required String localDeviceId,
    required this.transfersDirectory,
    required this.destinationProvider,
    DateTime Function()? now,
    this.idleTimeout = FileTransferConstants.idleTimeout,
    ReplayGuard? replayGuard,
    Future<int> Function()? freeSpaceProvider,
    Future<void> Function(RandomAccessFile raf, int offset, List<int> bytes)?
    chunkWriter,
    Future<String> Function(String path)? fileHasher,
    this.publish,
  }) : localDeviceId = canonicalDeviceId(localDeviceId),
       now = now ?? DateTime.now,
       replayGuard = replayGuard ?? ReplayGuard(),
       freeSpaceProvider =
           freeSpaceProvider ?? (() => volumeFreeSpace(transfersDirectory)),
       chunkWriter = chunkWriter ?? _defaultChunkWriter,
       fileHasher = fileHasher ?? _defaultFileHasher {
    _removeLeftoverParts();
  }

  /// Sessions live in memory, so a partial file from an earlier run can never
  /// be finished.
  void _removeLeftoverParts() {
    try {
      if (!transfersDirectory.existsSync()) return;
      for (final entry in transfersDirectory.listSync()) {
        if (entry is File && entry.path.endsWith('.part')) entry.deleteSync();
      }
    } on FileSystemException {
      // Best effort: it only frees space.
    }
  }

  static Future<String> _defaultFileHasher(String path) =>
      Isolate.run(() => ContentHasher.fileHashOfFile(File(path)));

  static Future<void> _defaultChunkWriter(
    RandomAccessFile raf,
    int offset,
    List<int> bytes,
  ) async {
    await raf.setPosition(offset);
    await raf.writeFrom(bytes);
  }

  Stream<FileTransferReceiveEvent> get events => _events.stream;

  /// Active sessions (test hook).
  @visibleForTesting
  int get activeSessionCount => _sessions.length;

  /// Remembered cancelled ids (test hook for pruning).
  @visibleForTesting
  int get cancelledTransferCount => _cancelled.length;

  Future<void> dispose() async => _events.close();

  FileTransferResponse _upgradeRequired() => FileTransferResponse(426, {
    'status': 'upgradeRequired',
    'minVersion': wireProtocolVersion,
  });

  /// Envelopes that opened and passed the replay check while being handled.
  final _authenticated = <ClipEnvelope>{};

  Future<FileTransferResponse> _markAuthenticated(
    ClipEnvelope envelope,
    Future<FileTransferResponse> Function(ClipEnvelope envelope) handle,
  ) async {
    final response = await handle(envelope);
    return _authenticated.remove(envelope)
        ? response.asAuthenticated()
        : response;
  }

  /// Runs only after a successful AEAD open, before any session change.
  FileTransferResponse? _replayRejection(
    ClipEnvelope envelope,
    Map<String, dynamic> json,
  ) {
    final rejection = replayRejection(
      replayGuard.check(
        sourceDeviceId: envelope.sourceDeviceId,
        nonce: envelope.nonce,
        sentAt: sentAtOf(json),
      ),
    );
    if (rejection == null) {
      _authenticated.add(envelope);
      return null;
    }
    final (status, body) = rejection;
    return FileTransferResponse(status, body);
  }

  // MARK: - Offer

  Future<FileTransferResponse> handleOffer(ClipEnvelope envelope) =>
      _markAuthenticated(envelope, _handleOffer);

  Future<FileTransferResponse> _handleOffer(ClipEnvelope envelope) async {
    if (envelope.v != wireProtocolVersion) return _upgradeRequired();
    final key = await pairedStore.getKey(envelope.sourceDeviceId);
    if (key == null) return FileTransferResponse(401, {'status': 'unpaired'});
    if (!pairedStore.isConnected(envelope.sourceDeviceId)) {
      return FileTransferResponse(401, {'status': 'paused'});
    }

    final Map<String, dynamic> json;
    FileOfferPayload offer;
    try {
      json = await CryptoEnvelopeUtils.openJson(
        envelope,
        purpose: EnvelopePurpose.fileOffer,
        recipientDeviceId: localDeviceId,
        pairKey: key,
      );
      offer = FileOfferPayload.fromJson(json);
    } catch (_) {
      return FileTransferResponse(401, {'status': 'unpaired'});
    }
    final rejected = _replayRejection(envelope, json);
    if (rejected != null) return rejected;
    if (!_validTransferId(offer.transferId)) {
      return FileTransferResponse(400, {'status': 'invalidId'});
    }
    if (!_validOffer(offer)) {
      return FileTransferResponse(400, {'status': 'invalidOffer'});
    }

    if (_sessions.containsKey(offer.transferId) ||
        _pendingOffers.containsKey(offer.transferId)) {
      return FileTransferResponse(409, {'status': 'duplicate'});
    }
    final source = envelope.sourceDeviceId;
    final activeForDevice =
        _sessions.values.where((s) => s.sourceDeviceId == source).length +
        _pendingOffers.values.where((p) => p.source == source).length;
    if (activeForDevice >= FileTransferConstants.maxSessionsPerDevice) {
      return FileTransferResponse(429, {'status': 'tooManyTransfers'});
    }

    _pendingOffers[offer.transferId] = (source: source, size: offer.fileSize);
    final tempFile = File(
      '${transfersDirectory.path}/${offer.transferId}.part',
    );
    RandomAccessFile? raf;
    try {
      final freeSpace = await freeSpaceProvider();
      // Space still owed to this file and the others on their way counts as used:
      // nothing is preallocated. A file that is copied in the end is there twice.
      final copies = publish == null ? 1 : 2;
      var owed = 0;
      for (final s in _sessions.values) {
        owed += s.offer.fileSize * copies - s.bytesWritten;
      }
      for (final pending in _pendingOffers.values) {
        owed += pending.size * copies;
      }
      if (owed > freeSpace - FileTransferConstants.freeSpaceReserve) {
        return FileTransferResponse(400, {'status': 'tooLarge'});
      }
      await transfersDirectory.create(recursive: true);
      raf = await tempFile.open(mode: FileMode.write);
      final fileKey = await FileTransferCrypto.deriveFileKey(
        key,
        offer.transferId,
      );
      if (!pairedStore.isConnected(source)) {
        throw StateError('paused while the offer was being accepted');
      }
      final fileName = SafeName.file(offer.fileName);
      _sessions[offer.transferId] = _Session(
        offer: offer,
        fileName: fileName,
        sourceDeviceId: source,
        fileKey: fileKey,
        tempFile: tempFile,
        raf: raf,
        lastActivity: now(),
      );
      _cancelled.remove(offer.transferId);
      _emit(
        FileTransferReceiveEvent(
          'started',
          offer.transferId,
          sourceDeviceId: source,
          fileName: fileName,
          fileSize: offer.fileSize,
          total: offer.chunkCount,
        ),
      );
      return FileTransferResponse(200, {'status': 'ready'});
    } catch (_) {
      try {
        await raf?.close();
      } catch (_) {}
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
      return FileTransferResponse(400, {'status': 'error'});
    } finally {
      _pendingOffers.remove(offer.transferId);
    }
  }

  // MARK: - Chunk

  /// Chunks are unauthenticated at the HTTP layer (anyone who sees
  /// `X-Transfer-Id` can post one), so a rejected chunk never touches the
  /// session: it stays intact for the real sender.
  Future<FileTransferResponse> handleChunk(
    String transferId,
    int chunkIndex,
    List<int> body,
  ) async {
    if (_cancelled.containsKey(transferId)) {
      return FileTransferResponse(410, {'status': 'cancelled'});
    }
    final session = _sessions[transferId];
    if (session == null) {
      return FileTransferResponse(404, {'status': 'unknown'});
    }

    if (chunkIndex < 0 || chunkIndex >= session.offer.chunkCount) {
      return FileTransferResponse(400, {'status': 'badIndex'});
    }

    List<int> plaintext;
    try {
      plaintext = await FileTransferCrypto.openChunk(
        body,
        session.fileKey,
        chunkIndex,
      );
    } catch (_) {
      return FileTransferResponse(400, {'status': 'authFailed'});
    }
    final expectedSize = chunkIndex == session.offer.chunkCount - 1
        ? session.offer.fileSize - chunkIndex * session.offer.chunkSize
        : session.offer.chunkSize;
    if (plaintext.length != expectedSize) {
      return FileTransferResponse(400, {'status': 'badSize'});
    }

    // The index counts as received only once its bytes are on disk; a retry
    // rewrites it. A cancel, finish or GC may tear the session down while a
    // write is queued or in flight, so liveness is checked on both sides.
    final outcome = await _serializedWrite(session, () async {
      if (!_isLive(transferId, session)) return _WriteOutcome.failed;
      if (session.received.contains(chunkIndex)) {
        return _WriteOutcome.alreadyReceived;
      }
      try {
        await chunkWriter(
          session.raf,
          chunkIndex * session.offer.chunkSize,
          plaintext,
        );
        return _WriteOutcome.written;
      } catch (_) {
        return _WriteOutcome.failed;
      }
    });
    if (!_isLive(transferId, session)) {
      return _cancelled.containsKey(transferId)
          ? FileTransferResponse(410, {'status': 'cancelled'})
          : FileTransferResponse(404, {'status': 'unknown'});
    }
    if (outcome == _WriteOutcome.failed) {
      return FileTransferResponse(400, {'status': 'writeFailed'});
    }
    session.lastActivity = now();
    if (outcome == _WriteOutcome.alreadyReceived) {
      return FileTransferResponse(200, {
        'status': 'ok',
        'received': session.received.length,
      });
    }
    session.received.add(chunkIndex);
    session.bytesWritten += plaintext.length;
    _emit(
      FileTransferReceiveEvent(
        'progress',
        transferId,
        sourceDeviceId: session.sourceDeviceId,
        received: session.received.length,
        total: session.offer.chunkCount,
      ),
    );
    return FileTransferResponse(200, {
      'status': 'ok',
      'received': session.received.length,
    });
  }

  // MARK: - Finish

  Future<FileTransferResponse> handleFinish(ClipEnvelope envelope) =>
      _markAuthenticated(envelope, _handleFinish);

  Future<FileTransferResponse> _handleFinish(ClipEnvelope envelope) async {
    if (envelope.v != wireProtocolVersion) return _upgradeRequired();
    final key = await pairedStore.getKey(envelope.sourceDeviceId);
    if (key == null) return FileTransferResponse(401, {'status': 'unpaired'});
    if (!pairedStore.isConnected(envelope.sourceDeviceId)) {
      return FileTransferResponse(401, {'status': 'paused'});
    }

    final Map<String, dynamic> json;
    FileFinishPayload finish;
    try {
      json = await CryptoEnvelopeUtils.openJson(
        envelope,
        purpose: EnvelopePurpose.fileFinish,
        recipientDeviceId: localDeviceId,
        pairKey: key,
      );
      finish = FileFinishPayload.fromJson(json);
    } catch (_) {
      return FileTransferResponse(401, {'status': 'unpaired'});
    }
    final rejected = _replayRejection(envelope, json);
    if (rejected != null) return rejected;

    // Another paired device must not learn of, or finish, this device's
    // transfer.
    final session = _sessions[finish.transferId];
    if (session == null && _cancelled.containsKey(finish.transferId)) {
      return FileTransferResponse(410, {'status': 'cancelled'});
    }
    if (session == null || session.sourceDeviceId != envelope.sourceDeviceId) {
      return FileTransferResponse(404, {'status': 'unknown'});
    }

    if (session.received.length != session.offer.chunkCount) {
      return FileTransferResponse(409, {'status': 'incomplete'});
    }
    if (session.finishing) {
      return FileTransferResponse(409, {'status': 'finishing'});
    }
    session.finishing = true;
    session.lastActivity = now();

    // A duplicate chunk may still hold the handle.
    await session.writeChain;
    if (!_isLive(finish.transferId, session)) {
      return _goneDuringFinish(finish.transferId, session);
    }

    final String computed;
    try {
      await session.raf.close();
      computed = await fileHasher(session.tempFile.path);
    } catch (_) {
      if (!_isLive(finish.transferId, session)) {
        return _goneDuringFinish(finish.transferId, session);
      }
      await _destroy(finish.transferId, session);
      _emit(
        FileTransferReceiveEvent(
          'failed',
          finish.transferId,
          sourceDeviceId: session.sourceDeviceId,
          reason: 'hash read failed',
        ),
      );
      return FileTransferResponse(422, {'status': 'error'});
    }
    // A cancel may have torn the session down while it was hashed.
    if (!_isLive(finish.transferId, session)) {
      return _goneDuringFinish(finish.transferId, session);
    }
    if (computed != session.offer.fileHash) {
      await _destroy(finish.transferId, session);
      _emit(
        FileTransferReceiveEvent(
          'failed',
          finish.transferId,
          sourceDeviceId: session.sourceDeviceId,
          reason: 'hash mismatch',
        ),
      );
      return FileTransferResponse(422, {'status': 'hashMismatch'});
    }

    // Unregistered before the move: a cancel arriving now no longer applies.
    _sessions.remove(finish.transferId);
    try {
      final saved = await _finalize(session);
      _emit(
        FileTransferReceiveEvent(
          'completed',
          finish.transferId,
          sourceDeviceId: session.sourceDeviceId,
          path: saved?.path,
        ),
      );
      return FileTransferResponse(200, {
        'status': 'complete',
        'fileName': saved == null ? session.fileName : _basename(saved.path),
      });
    } catch (_) {
      await _destroy(finish.transferId, session);
      _emit(
        FileTransferReceiveEvent(
          'failed',
          finish.transferId,
          sourceDeviceId: session.sourceDeviceId,
          reason: 'finalize failed',
        ),
      );
      return FileTransferResponse(422, {'status': 'error'});
    }
  }

  // MARK: - Cancel

  Future<FileTransferResponse> handleCancel(ClipEnvelope envelope) =>
      _markAuthenticated(envelope, _handleCancel);

  Future<FileTransferResponse> _handleCancel(ClipEnvelope envelope) async {
    if (envelope.v != wireProtocolVersion) return _upgradeRequired();
    final key = await pairedStore.getKey(envelope.sourceDeviceId);
    if (key != null) {
      if (!pairedStore.isConnected(envelope.sourceDeviceId)) {
        return FileTransferResponse(401, {'status': 'paused'});
      }
      final Map<String, dynamic> json;
      final FileCancelPayload cancel;
      try {
        json = await CryptoEnvelopeUtils.openJson(
          envelope,
          purpose: EnvelopePurpose.fileCancel,
          recipientDeviceId: localDeviceId,
          pairKey: key,
        );
        cancel = FileCancelPayload.fromJson(json);
      } catch (_) {
        // Idempotent: ignore undecodable cancels.
        return FileTransferResponse(200, {'status': 'cancelled'});
      }
      final rejected = _replayRejection(envelope, json);
      if (rejected != null) return rejected;
      final session = _sessions[cancel.transferId];
      if (session != null &&
          session.sourceDeviceId != envelope.sourceDeviceId) {
        return FileTransferResponse(404, {'status': 'unknown'});
      }
      try {
        _pruneCancelled();
        _cancelled[cancel.transferId] = now();
        if (session != null) {
          await _destroy(cancel.transferId, session);
          _emit(
            FileTransferReceiveEvent(
              'cancelled',
              cancel.transferId,
              sourceDeviceId: session.sourceDeviceId,
            ),
          );
        }
      } catch (_) {
        // Best effort: cancel stays idempotent even if cleanup fails.
      }
    }
    return FileTransferResponse(200, {'status': 'cancelled'});
  }

  /// Stops receiving from this side: every transfer, only [transferId], or only
  /// those from [fromDeviceId]. The sender's next request is answered 410.
  Future<void> stopReceiving({String? transferId, String? fromDeviceId}) async {
    final source = fromDeviceId == null
        ? null
        : canonicalDeviceId(fromDeviceId);
    final stopped = _sessions.entries
        .where((e) => transferId == null || e.key == transferId)
        .where((e) => source == null || e.value.sourceDeviceId == source)
        .toList();
    _pruneCancelled();
    for (final entry in stopped) {
      _cancelled[entry.key] = now();
      await _destroy(entry.key, entry.value);
      _emit(
        FileTransferReceiveEvent(
          'cancelled',
          entry.key,
          sourceDeviceId: entry.value.sourceDeviceId,
        ),
      );
    }
  }

  // MARK: - Garbage collection

  /// Drops sessions idle longer than [idleTimeout], deleting their temp files,
  /// and forgets cancelled ids older than the cancelled-id retention.
  Future<void> garbageCollect() async {
    final cutoff = now().subtract(idleTimeout);
    for (final session in _sessions.values) {
      // Still alive however long its hash takes.
      if (session.finishing) session.lastActivity = now();
    }
    final stale = _sessions.entries
        .where((e) => e.value.lastActivity.isBefore(cutoff))
        .toList();
    for (final entry in stale) {
      await _destroy(entry.key, entry.value);
      _emit(
        FileTransferReceiveEvent(
          'failed',
          entry.key,
          sourceDeviceId: entry.value.sourceDeviceId,
          reason: 'idle timeout',
        ),
      );
    }
    _pruneCancelled();
  }

  void _pruneCancelled() {
    final cutoff = now().subtract(FileTransferConstants.cancelledRetention);
    _cancelled.removeWhere((_, cancelledAt) => !cancelledAt.isAfter(cutoff));
  }

  // MARK: - Internals

  bool _isLive(String transferId, _Session session) =>
      identical(_sessions[transferId], session);

  /// A finish whose session was cancelled mid-hash: the cancel already
  /// reported it, so only the temp file (which a reader may have kept the
  /// cancel from deleting) is left to clean up.
  Future<FileTransferResponse> _goneDuringFinish(
    String transferId,
    _Session session,
  ) async {
    try {
      if (await session.tempFile.exists()) await session.tempFile.delete();
    } catch (_) {}
    return _cancelled.containsKey(transferId)
        ? FileTransferResponse(410, {'status': 'cancelled'})
        : FileTransferResponse(404, {'status': 'unknown'});
  }

  /// Runs [write] after every earlier write of [session] has settled.
  Future<_WriteOutcome> _serializedWrite(
    _Session session,
    Future<_WriteOutcome> Function() write,
  ) {
    final result = session.writeChain.then((_) => write());
    session.writeChain = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Unregisters the session first so queued writes skip it, then waits for
  /// the in-flight write before closing the handle.
  Future<void> _destroy(String transferId, _Session session) async {
    if (_isLive(transferId, session)) _sessions.remove(transferId);
    await session.writeChain;
    try {
      await session.raf.close();
    } catch (_) {}
    try {
      if (await session.tempFile.exists()) await session.tempFile.delete();
    } catch (_) {}
  }

  /// Puts a finished file where the user finds it. Returns it there; null when
  /// [publish] did it.
  Future<File?> _finalize(_Session session) async {
    if (publish case final publish?) {
      await publish(session.tempFile, session.fileName);
      try {
        await session.tempFile.delete();
      } on FileSystemException {
        // Removed at the next launch.
      }
      return null;
    }
    final dir = destinationProvider();
    await dir.create(recursive: true);
    final destination = _uniqueDestination(dir, session.fileName);
    final claim = _claim(destination);
    _claimed.add(claim);
    try {
      File saved;
      try {
        saved = await session.tempFile.rename(destination.path);
      } catch (_) {
        // Cross-volume fallback.
        saved = await session.tempFile.copy(destination.path);
        await session.tempFile.delete();
      }
      await _markAsDownloaded(saved);
      return saved;
    } finally {
      _claimed.remove(claim);
    }
  }

  /// The places files are being moved to right now: another one with the same name
  /// that finishes meanwhile must not overwrite them.
  final _claimed = <String>{};

  /// "a.txt" and "A.txt" are the same file on Windows.
  static String _claim(File file) => file.path.toLowerCase();

  /// Tags a received file as coming from another computer, as browsers do, so
  /// SmartScreen and Office treat it as untrusted. NTFS only and best effort: a
  /// failure (FAT32, network share) never fails the transfer.
  static Future<void> _markAsDownloaded(File file) async {
    if (!Platform.isWindows) return;
    try {
      await File(
        '${file.path}:Zone.Identifier',
      ).writeAsString('[ZoneTransfer]\r\nZoneId=3\r\n');
    } on FileSystemException {
      // See above.
    }
  }

  bool _validTransferId(String transferId) =>
      RegExp(r'^[a-z0-9-]{1,64}$').hasMatch(transferId);

  bool _validOffer(FileOfferPayload offer) {
    if (offer.chunkSize <= 0 ||
        offer.chunkSize > FileTransferConstants.maxChunkSize ||
        offer.fileSize < 0) {
      return false;
    }
    final expectedCount = offer.fileSize == 0
        ? 0
        : (offer.fileSize + offer.chunkSize - 1) ~/ offer.chunkSize;
    return offer.chunkCount == expectedCount;
  }

  File _uniqueDestination(Directory dir, String fileName) {
    final candidate = File('${dir.path}/$fileName');
    if (!_isTaken(candidate)) return candidate;
    final dot = fileName.lastIndexOf('.');
    final base = dot > 0 ? fileName.substring(0, dot) : fileName;
    final ext = dot > 0 ? fileName.substring(dot) : '';
    var i = 1;
    while (true) {
      final url = File('${dir.path}/$base ($i)$ext');
      if (!_isTaken(url)) return url;
      i++;
    }
  }

  /// A folder counts too: `File.existsSync` is false for one.
  bool _isTaken(File file) =>
      _claimed.contains(_claim(file)) ||
      FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.notFound;

  String _basename(String path) => path.split('/').last.split('\\').last;

  void _emit(FileTransferReceiveEvent event) {
    if (_events.hasListener) _events.add(event);
  }
}
