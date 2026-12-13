import 'dart:typed_data';

/// Reliable transfer of a voice message over the lossy, unordered links
/// (UDP / BLE / relay) as [FrameType.data] payloads.
///
/// The message body is cut into small chunks (they must fit a BLE frame
/// even at the 23 byte default MTU). The receiver answers with selective
/// acks; the sender keeps a window of chunks in flight and resends anything
/// not acked within a timeout. Chunks and acks carry the intended
/// recipient so over-delivery (BLE notify, relay fan-out) is harmless.
///
/// ```
/// chunk: 1 | msgId u32 | to u32 | index u16 | total u16 | durMs u32 | flags u8 | data
/// ack:   2 | msgId u32 | to u32 | total u16 | nextMissing u16 | bitmap u32
/// read:  3 | msgId u32 | to u32 | n u8 | n x msgId u32   (v1.8.3)
/// ```
/// A read receipt says "these messages from you were seen / listened to";
/// [ReadPacket.maxIds] per packet (42 bytes), so a batch fits one LoRa
/// packet. Older apps do not decode type 3 and ignore it.
/// `nextMissing` = lowest chunk index not received yet (== total when
/// complete); bit i of `bitmap` = chunk nextMissing+1+i received.
abstract class DataPacket {
  static const int chunkType = 1;
  static const int ackType = 2;
  static const int readType = 3;

  int get msgId;
  int get to;
  Uint8List encode();

  static DataPacket? tryDecode(Uint8List b) {
    if (b.isEmpty) return null;
    final bd = ByteData.sublistView(b);
    try {
      switch (b[0]) {
        case chunkType:
          if (b.length < ChunkPacket.headerSize) return null;
          final total = bd.getUint16(11);
          final index = bd.getUint16(9);
          if (total == 0 || index >= total) return null;
          return ChunkPacket(
            msgId: bd.getUint32(1),
            to: bd.getUint32(5),
            index: index,
            total: total,
            durationMs: bd.getUint32(13),
            channelMessage: (b[17] & 1) != 0,
            data: Uint8List.fromList(b.sublist(ChunkPacket.headerSize)),
          );
        case ackType:
          if (b.length < 17) return null;
          return AckPacket(
            msgId: bd.getUint32(1),
            to: bd.getUint32(5),
            total: bd.getUint16(9),
            nextMissing: bd.getUint16(11),
            bitmap: bd.getUint32(13),
          );
        case readType:
          if (b.length < 10) return null;
          final n = b[9];
          if (n == 0 || n > ReadPacket.maxIds || b.length < 10 + 4 * n) {
            return null;
          }
          return ReadPacket(
            to: bd.getUint32(5),
            ids: [for (var i = 0; i < n; i++) bd.getUint32(10 + 4 * i)],
          );
      }
    } catch (_) {}
    return null;
  }
}

class ChunkPacket implements DataPacket {
  ChunkPacket({
    required this.msgId,
    required this.to,
    required this.index,
    required this.total,
    required this.durationMs,
    required this.channelMessage,
    required this.data,
  });

  static const int headerSize = 18;

  @override
  final int msgId;
  @override
  final int to;
  final int index;
  final int total;
  final int durationMs;

  /// Sent to a whole channel rather than one person.
  final bool channelMessage;
  final Uint8List data;

  @override
  Uint8List encode() {
    final out = Uint8List(headerSize + data.length);
    ByteData.sublistView(out)
      ..setUint8(0, DataPacket.chunkType)
      ..setUint32(1, msgId)
      ..setUint32(5, to)
      ..setUint16(9, index)
      ..setUint16(11, total)
      ..setUint32(13, durationMs)
      ..setUint8(17, channelMessage ? 1 : 0);
    out.setRange(headerSize, out.length, data);
    return out;
  }
}

class AckPacket implements DataPacket {
  AckPacket({
    required this.msgId,
    required this.to,
    required this.total,
    required this.nextMissing,
    required this.bitmap,
  });

  @override
  final int msgId;
  @override
  final int to;
  final int total;
  final int nextMissing;
  final int bitmap;

  bool get complete => nextMissing >= total;

  /// Every chunk index this ack confirms.
  Iterable<int> get ackedIndexes sync* {
    for (var i = 0; i < nextMissing && i < total; i++) {
      yield i;
    }
    for (var b = 0; b < 32; b++) {
      if ((bitmap >> b) & 1 == 1) {
        final i = nextMissing + 1 + b;
        if (i < total) yield i;
      }
    }
  }

  @override
  Uint8List encode() {
    final out = Uint8List(17);
    ByteData.sublistView(out)
      ..setUint8(0, DataPacket.ackType)
      ..setUint32(1, msgId)
      ..setUint32(5, to)
      ..setUint16(9, total)
      ..setUint16(11, nextMissing)
      ..setUint32(13, bitmap);
    return out;
  }
}

/// Read receipt (v1.8.3): [ids] of messages from [to] that were seen.
class ReadPacket implements DataPacket {
  ReadPacket({required this.to, required this.ids})
    : assert(ids.isNotEmpty && ids.length <= maxIds);

  static const int maxIds = 8;

  @override
  int get msgId => ids.first;
  @override
  final int to;
  final List<int> ids;

  @override
  Uint8List encode() {
    final out = Uint8List(10 + 4 * ids.length);
    final bd = ByteData.sublistView(out)
      ..setUint8(0, DataPacket.readType)
      ..setUint32(1, ids.first)
      ..setUint32(5, to)
      ..setUint8(9, ids.length);
    for (var i = 0; i < ids.length; i++) {
      bd.setUint32(10 + 4 * i, ids[i]);
    }
    return out;
  }
}

/// Chunk size for Bluetooth: 12 byte frame header + 18 byte chunk header +
/// 150 = 180 bytes, one BLE packet at the usual negotiated MTU (185) and
/// within the 15-fragment limit even at the 23 byte default MTU.
const int bleChunkSize = 150;

/// Chunk size for Wi-Fi / internet (well under a UDP packet).
const int fastChunkSize = 1000;

/// Chunk size over a LoRa radio: 12 byte frame header + 18 byte chunk
/// header + 140 = 170 bytes, plus 29 when sealed = 199, inside the 200 byte
/// LoRa payload budget (Meshtastic allows 233).
const int loraChunkSize = 140;

/// Transfers over a LoRa radio use this bit in the message id (ids are
/// random 31 bit numbers): the radio body (Codec 2 clip, small chunks) is
/// a different byte stream than the Wi-Fi / Bluetooth one, so its chunks
/// and acks must never be mixed with a transfer of the same message that
/// started on a fast link.
const int radioTransferBit = 0x80000000;
int realMsgId(int transferId) => transferId & 0x7FFFFFFF;

const int defaultChunkSize = bleChunkSize;

List<Uint8List> splitBody(Uint8List body, {int chunkSize = defaultChunkSize}) {
  if (body.isEmpty) return [Uint8List(0)];
  return [
    for (var o = 0; o < body.length; o += chunkSize)
      Uint8List.sublistView(
        body,
        o,
        o + chunkSize > body.length ? body.length : o + chunkSize,
      ),
  ];
}

/// Pacing for one link type.
class TransferPacing {
  const TransferPacing({
    required this.window,
    required this.burst,
    required this.rto,
  });

  /// Max chunks sent but not acked.
  final int window;

  /// Max chunks sent per tick.
  final int burst;

  /// Resend a chunk if not acked after this long.
  final Duration rto;

  static const fast = TransferPacing(
    window: 64,
    burst: 16,
    rto: Duration(milliseconds: 400),
  );
  static const ble = TransferPacing(
    window: 12,
    burst: 3,
    rto: Duration(milliseconds: 1500),
  );

  /// LoRa: one chunk at a time, two in flight. The radio's own rate limit
  /// spaces them out; Meshtastic retries directed packets itself, so the
  /// app only resends after a long silence.
  static const lora = TransferPacing(
    window: 2,
    burst: 1,
    rto: Duration(seconds: 45),
  );
}

/// Sending side of one message to one recipient.
class TransferSender {
  TransferSender({
    required this.msgId,
    required this.to,
    required Uint8List body,
    required this.durationMs,
    required this.channelMessage,
    required DateTime now,
    int chunkSize = defaultChunkSize,
    this.once = false,
  }) : chunks = splitBody(body, chunkSize: chunkSize),
       lastProgress = now;

  final int msgId;
  final int to;
  final int durationMs;
  final bool channelMessage;

  /// Each chunk is handed to the link once. Used for the chat confirmation
  /// fallback so a late LoRa copy is not repeated.
  final bool once;
  final List<Uint8List> chunks;
  final Set<int> acked = {};
  final Map<int, DateTime> _sentAt = {};
  DateTime lastProgress;
  int sentCount = 0;

  int get total => chunks.length;
  bool get complete => acked.length >= total;
  double get progress => total == 0 ? 1 : acked.length / total;

  /// Encoded chunk packets that should go out now.
  List<Uint8List> due(DateTime now, TransferPacing pacing) {
    final out = <Uint8List>[];
    var inFlight = 0;
    for (final e in _sentAt.entries) {
      if (!acked.contains(e.key) && now.difference(e.value) < pacing.rto) {
        inFlight++;
      }
    }
    for (var i = 0; i < total && out.length < pacing.burst; i++) {
      if (acked.contains(i)) continue;
      final sent = _sentAt[i];
      final timedOut = sent != null && now.difference(sent) >= pacing.rto;
      if (sent != null && (once || !timedOut)) continue;
      if (!timedOut && inFlight >= pacing.window) break;
      _sentAt[i] = now;
      if (!timedOut) inFlight++;
      sentCount++;
      out.add(
        ChunkPacket(
          msgId: msgId,
          to: to,
          index: i,
          total: total,
          durationMs: durationMs,
          channelMessage: channelMessage,
          data: chunks[i],
        ).encode(),
      );
    }
    return out;
  }

  /// Returns true if the ack confirmed something new.
  bool onAck(AckPacket a, DateTime now) {
    if (a.msgId != msgId) return false;
    final before = acked.length;
    if (a.complete) {
      for (var i = 0; i < total; i++) {
        acked.add(i);
      }
    } else {
      acked.addAll(a.ackedIndexes);
    }
    if (acked.length > before) {
      lastProgress = now;
      return true;
    }
    return false;
  }
}

/// Receiving side of one message from one sender.
class TransferReceiver {
  TransferReceiver({
    required this.sender,
    required this.msgId,
    required this.total,
    required this.durationMs,
    required this.channelMessage,
    required DateTime now,
  }) : lastActivity = now;

  final int sender;
  final int msgId;
  final int total;
  final int durationMs;
  final bool channelMessage;
  final Map<int, Uint8List> _parts = {};
  DateTime lastActivity;

  /// Chunks received since the last ack was sent.
  int unacked = 0;

  bool get complete => _parts.length >= total;
  int get received => _parts.length;

  /// Returns true if [c] was new.
  bool add(ChunkPacket c, DateTime now) {
    lastActivity = now;
    if (c.total != total || c.index >= total) return false;
    if (_parts.containsKey(c.index)) return false;
    _parts[c.index] = c.data;
    unacked++;
    return true;
  }

  int get nextMissing {
    var i = 0;
    while (i < total && _parts.containsKey(i)) {
      i++;
    }
    return i;
  }

  AckPacket ack() {
    final next = nextMissing;
    var bitmap = 0;
    for (var b = 0; b < 32; b++) {
      if (_parts.containsKey(next + 1 + b)) bitmap |= 1 << b;
    }
    unacked = 0;
    return AckPacket(
      msgId: msgId,
      to: sender,
      total: total,
      nextMissing: next,
      bitmap: bitmap,
    );
  }

  Uint8List assemble() {
    final b = BytesBuilder(copy: false);
    for (var i = 0; i < total; i++) {
      b.add(_parts[i]!);
    }
    return b.takeBytes();
  }
}
