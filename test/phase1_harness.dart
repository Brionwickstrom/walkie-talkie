import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:walkie_talkie/chat/chat_body.dart';
import 'package:walkie_talkie/core/frame.dart';
import 'package:walkie_talkie/core/transport.dart';
import 'package:walkie_talkie/core/transport_manager.dart';
import 'package:walkie_talkie/lora/lora_transport.dart';
import 'package:walkie_talkie/lora/meshtastic_proto.dart';
import 'package:walkie_talkie/messaging/messenger.dart';
import 'package:walkie_talkie/messaging/outbox.dart';
import 'package:walkie_talkie/messaging/ringer.dart';
import 'package:walkie_talkie/messaging/storage.dart';
import 'package:walkie_talkie/messaging/voice_transfer.dart';
import 'package:walkie_talkie/transports/relay_socket.dart';
import 'package:walkie_talkie/transports/relay_transport.dart';

import 'fake_transport.dart';
import 'messaging_fakes.dart';

const me = 0x1111;
const alice = 0x2222;
const bob = 0x3333;
const carol = 0x4444;
const aliceRadio = 0xA11A;
const bobRadio = 0xB0B0;
const carolRadio = 0xC0C0;

/// A paired Meshtastic radio that records every packet the transport sends.
class RadioSend {
  RadioSend(this.payload, this.to, this.wantAck, this.priority);
  final Uint8List payload;
  final int to;
  final bool wantAck;
  final int priority;
  Frame get frame => Frame.tryDecode(payload)!;
}

class FakeRadio implements RadioLink {
  bool _ready = true;
  final sent = <RadioSend>[];
  @override
  int? queueFree;
  final _packets = StreamController<MeshPacketPb>.broadcast(sync: true);
  final _readyCtl = StreamController<bool>.broadcast(sync: true);

  @override
  bool get ready => _ready;
  set ready(bool v) {
    _ready = v;
    _readyCtl.add(v);
  }

  @override
  Stream<bool> get readyChanges => _readyCtl.stream;
  @override
  Stream<MeshPacketPb> get packets => _packets.stream;

  @override
  Future<void> send(
    Uint8List payload, {
    int to = meshBroadcast,
    bool wantAck = false,
    int priority = 0,
    int channel = 0,
    int hopLimit = 0,
  }) async {
    sent.add(RadioSend(payload, to, wantAck, priority));
  }

  void hear(
    Uint8List frame, {
    required int node,
    int port = PortNum.privateApp,
  }) {
    _packets.add(
      MeshPacketPb(
        from: node,
        to: meshBroadcast,
        rxSnr: 4.5,
        rxRssi: -90,
        hopLimit: 3,
        hopStart: 3,
        decoded: MeshData(portnum: port, payload: frame),
      ),
    );
  }
}

Frame helloFrame(int from, int seq, {String? name, int feature = 21}) =>
    Frame.control(
      senderId: from,
      channel: 1,
      seq: seq,
      message: ControlMessage(ControlKind.hello, name: name, x: {'v': feature}),
    );

int? chunkTo(Frame frame) {
  if (frame.type != FrameType.data) return null;
  final pkt = DataPacket.tryDecode(frame.payload);
  return pkt is ChunkPacket ? pkt.to : null;
}

bool isChannelChunk(Frame frame) {
  if (frame.type != FrameType.data) return false;
  final pkt = DataPacket.tryDecode(frame.payload);
  return pkt is ChunkPacket && pkt.channelMessage;
}

bool isHello(Frame frame) =>
    frame.type == FrameType.control && frame.control?.kind == ControlKind.hello;

bool isRing(Frame frame) =>
    frame.type == FrameType.control && frame.control?.kind == ControlKind.ring;

/// Let microtasks (LoRa pump, messenger delivery) finish.
Future<void> settle() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Home relay down, backup up: the sockets scenario 11 drives.
class RelaySock implements RelaySocket {
  RelaySock(this.host);
  final String host;
  final ctl = StreamController<Object>.broadcast();
  final sent = <Uint8List>[];
  final sentText = <String>[];
  bool closed = false;

  @override
  String? closeReason;
  @override
  String? network = 'Wi-Fi';
  @override
  Stream<Object> get messages => ctl.stream;

  @override
  void send(Uint8List data) => sent.add(Uint8List.fromList(data));

  @override
  void sendText(String text) {
    sentText.add(text);
    if (text.trim() == 'ping') {
      scheduleMicrotask(() {
        if (!ctl.isClosed) ctl.add('pong');
      });
    }
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!ctl.isClosed) await ctl.close();
  }

  List<Frame> get frames => [
    for (final b in sent)
      if (Frame.tryDecode(b) != null) Frame.tryDecode(b)!,
  ];
}

class RelayNet implements RelayConnector {
  final net = StreamController<String>.broadcast();
  final down = <String>{};
  final sockets = <RelaySock>[];

  @override
  Stream<String> get networkChanges => net.stream;

  @override
  void abandonConnects() {}

  RelaySock? open(String host) {
    for (final s in sockets.reversed) {
      if (s.host == host && !s.closed && !s.ctl.isClosed) return s;
    }
    return null;
  }

  @override
  Future<RelaySocket> connect(Uri uri, {required Duration timeout}) async {
    if (down.contains(uri.host)) {
      throw RelayConnectException('host unreachable');
    }
    final s = RelaySock(uri.host);
    sockets.add(s);
    return s;
  }
}

/// One phone: relay, nearby links and a paired radio, with a fake clock.
class Phase1Rig {
  Phase1Rig({
    this.relay = true,
    this.withBle = false,
    this.withWifiDirect = false,
    this.withLan = false,
    this.withRadio = true,
    this.helloInterval = const Duration(hours: 1),
    this.radioHelloInterval = const Duration(minutes: 5),
    this.linkTimeout = const Duration(seconds: 4),
    this.beaconInterval = const Duration(hours: 1),
    this.id = me,
    this.name = 'Brion',
    FakeClock? clock,
    Transport? internet,
  }) : clock = clock ?? FakeClock() {
    net = internet == null && relay
        ? FakeTransport(TransportKind.internet)
        : null;
    ble = withBle ? FakeTransport(TransportKind.ble) : null;
    wifiDirect = withWifiDirect
        ? FakeTransport(TransportKind.wifiDirect)
        : null;
    lan = withLan ? FakeTransport(TransportKind.lan) : null;
    if (withRadio) {
      radioHw = FakeRadio();
      lora = LoraTransport(
        radio: radioHw!,
        clock: this.clock.call,
        limiter: LoraRateLimiter(
          burst: 100,
          clock: this.clock.call,
          refillEvery: const Duration(seconds: 8),
        ),
        pumpInterval: const Duration(hours: 2),
      );
    }
    final transports = <Transport>[
      ?net,
      ?internet,
      ?lan,
      ?wifiDirect,
      ?ble,
      ?lora,
    ];
    manager = TransportManager(
      transports: transports,
      localNodeId: id,
      localName: name,
      clock: this.clock.call,
      helloInterval: helloInterval,
      radioHelloInterval: radioHelloInterval,
      linkTimeout: linkTimeout,
      beaconInterval: beaconInterval,
    );
    messenger = Messenger(
      link: ManagerMessengerLink(manager),
      storage: MemoryMessageStorage(),
      clock: this.clock.call,
      random: Random(id),
      // Drive ticks from the test. A 50 ms timer would storm a fake hour.
      tickInterval: const Duration(hours: 1),
    );
    ringer = Ringer(
      link: ManagerRingLink(manager),
      clock: this.clock.call,
      random: Random(id + 1),
    );
    this.internet = internet;
  }

  final bool relay;
  final bool withBle;
  final bool withWifiDirect;
  final bool withLan;
  final bool withRadio;
  final Duration helloInterval;
  final Duration radioHelloInterval;
  final Duration linkTimeout;
  final Duration beaconInterval;
  final int id;
  final String name;
  final FakeClock clock;

  FakeTransport? net;
  FakeTransport? ble;
  FakeTransport? wifiDirect;
  FakeTransport? lan;
  FakeRadio? radioHw;
  LoraTransport? lora;
  Transport? internet;
  late final TransportManager manager;
  late final Messenger messenger;
  late final Ringer ringer;
  int _seq = 1;

  Future<void> start() async {
    await manager.start();
    await messenger.start();
    ringer.start();
    clearSent();
  }

  /// Radio and nearby links only. The relay stays stopped, as during setup
  /// and right after Clear data.
  Future<void> startMesh() async {
    await manager.startMesh();
    await messenger.start();
    ringer.start();
    clearSent();
  }

  Future<void> dispose() async {
    await ringer.dispose();
    await messenger.dispose();
    await manager.dispose();
  }

  void clearSent() {
    net?.sent.clear();
    ble?.sent.clear();
    wifiDirect?.sent.clear();
    lan?.sent.clear();
    radioHw?.sent.clear();
  }

  void hearOn(FakeTransport transport, int peer, String peerName) {
    transport.deliver(helloFrame(peer, _seq++, name: peerName));
  }

  void hearRadio(int peer, int node, String peerName) {
    radioHw!.hear(
      helloFrame(peer, _seq++, name: peerName).encode(),
      node: node,
    );
  }

  Future<OutboxEntry> say(String text, {int? to}) {
    return messenger.sendChat(ChatBody.text(text), toPeer: to, channel: 1);
  }

  List<SentFrame> dataOn(FakeTransport? transport) => [
    for (final s in transport?.sent ?? const <SentFrame>[])
      if (s.frame.type == FrameType.data) s,
  ];

  List<Frame> get radioFrames => [
    for (final s in radioHw?.sent ?? const <RadioSend>[]) s.frame,
  ];

  List<Frame> get radioData => [
    for (final f in radioFrames)
      if (f.type == FrameType.data) f,
  ];

  List<RadioSend> radioSendsOf(FrameType type) => [
    for (final s in radioHw?.sent ?? const <RadioSend>[])
      if (s.frame.type == type) s,
  ];
}

final homeRelay = Uri.parse('wss://home.test/ws');
final backupRelay = Uri.parse('wss://backup.test/ws');

MultiRelayTransport backupRelayTransport(RelayNet net) => MultiRelayTransport(
  serverUris: [homeRelay, backupRelay],
  factory: (u) => RelayTransport(
    serverUri: u,
    connector: net,
    minBackoff: const Duration(milliseconds: 40),
    quickRetryDelay: const Duration(milliseconds: 20),
  ),
);

Future<void> until(bool Function() ok, {int ms = 3000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) {
      throw TimeoutException('condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
