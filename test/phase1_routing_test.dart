// Phase 1 mesh-first routing (track B). Drives TransportManager, Messenger
// and Ringer with fake relay, nearby and LoRa links, on top of the
// per-recipient router (textPathTo, an 18 s confirm-then-LoRa fallback,
// one group LoRa broadcast, voiceOffline). startMesh brings the radio
// and nearby links up during setup; the relay still waits.
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:walkie_talkie/app/link_settings.dart';
import 'package:walkie_talkie/app/setup.dart';
import 'package:walkie_talkie/app/voice_availability.dart';
import 'package:walkie_talkie/chat/chat_body.dart';
import 'package:walkie_talkie/chat/chat_store.dart';
import 'package:walkie_talkie/core/frame.dart';
import 'package:walkie_talkie/core/transport.dart';
import 'package:walkie_talkie/core/transport_manager.dart';
import 'package:walkie_talkie/lora/meshtastic_proto.dart';
import 'package:walkie_talkie/messaging/messenger.dart';
import 'package:walkie_talkie/messaging/storage.dart';
import 'package:walkie_talkie/messaging/voice_clip.dart';
import 'package:walkie_talkie/messaging/voice_transfer.dart';
import 'package:walkie_talkie/trip/geo.dart';
import 'package:walkie_talkie/trip/sos.dart';
import 'package:walkie_talkie/trip/trip_packet.dart';
import 'package:walkie_talkie/ui/setup_wizard.dart';
import 'package:walkie_talkie/ui/voice_offline_talk.dart';

import 'phase1_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Phase 1 scenarios', () {
    test(
      '1 mixed group: relay member and radio member each get it once',
      () async {
        final rig = await _open();
        rig.hearOn(rig.net!, alice, 'A');
        rig.hearRadio(bob, bobRadio, 'B');
        await settle();
        rig.clearSent();

        final entry = await rig.say('group hello');
        await settle();

        expect(entry.recipients, {alice, bob});
        expect(rig.manager.textPathTo(alice), TextPath.relay);
        expect(rig.manager.textPathTo(bob), TextPath.radio);
        final relay = rig.dataOn(rig.net);
        final radio = rig.radioData;
        expect(relay, hasLength(1), reason: 'A is on the relay');
        expect(relay.single.peerIds, {alice});
        expect(chunkTo(relay.single.frame), alice);
        expect(isChannelChunk(relay.single.frame), isTrue);
        // Radio-only members share one channel broadcast (chunk addressed
        // to 0), not a second copy of A's relay packet.
        expect(radio, hasLength(1), reason: 'B is radio-only');
        expect(chunkTo(radio.single), 0);
        expect(isChannelChunk(radio.single), isTrue);
        expect(rig.radioSendsOf(FrameType.data).single.to, meshBroadcast);
        expect(chunkTo(relay.single.frame), isNot(bob));

        await rig.messenger.tick();
        await settle();
        expect(rig.dataOn(rig.net), hasLength(1));
        expect(rig.radioData, hasLength(1));
        await rig.dispose();
      },
    );

    test(
      '1 several radio-only members share one LoRa channel broadcast',
      () async {
        final rig = await _open();
        rig.hearOn(rig.net!, alice, 'A');
        rig.hearRadio(bob, bobRadio, 'B');
        rig.hearRadio(carol, carolRadio, 'C');
        await settle();
        rig.clearSent();

        final entry = await rig.say('both of you');
        await settle();

        expect(entry.recipients, {alice, bob, carol});
        final relay = rig.dataOn(rig.net);
        expect(relay, hasLength(1));
        expect(relay.single.peerIds, {alice});
        expect(chunkTo(relay.single.frame), alice);
        // One broadcast reaches every radio-only member. Not one directed
        // packet per member, and not a second copy on the relay.
        expect(rig.radioData, hasLength(1));
        expect(rig.radioSendsOf(FrameType.data).single.to, meshBroadcast);
        expect(
          rig.dataOn(rig.net).where((s) => s.peerIds!.contains(bob)),
          isEmpty,
        );
        await rig.dispose();
      },
    );

    test('2 direct to a radio-only friend goes straight to LoRa', () async {
      final rig = await _open();
      rig.hearOn(rig.net!, alice, 'A');
      rig.hearRadio(bob, bobRadio, 'B');
      await settle();
      rig.clearSent();

      final started = rig.clock.now;
      final entry = await rig.say('see you at camp', to: bob);
      await settle();

      expect(rig.clock.now, started, reason: 'no 15-20 s confirmation wait');
      expect(entry.recipients, {bob});
      expect(rig.dataOn(rig.net), isEmpty);
      expect(rig.radioData, hasLength(1));
      expect(chunkTo(rig.radioData.single), bob);
      expect(rig.manager.bestLinkTo(bob), TransportKind.lora);
      expect(rig.manager.textPathTo(bob), TextPath.radio);

      rig.clock.advance(const Duration(seconds: 20));
      await rig.messenger.tick();
      await settle();
      expect(rig.radioData, hasLength(1), reason: 'exactly one LoRa send');
      expect(rig.dataOn(rig.net), isEmpty);
      await rig.dispose();
    });

    test('3 relay up, no confirmation: one LoRa send after 18 s', () async {
      final rig = await _open();
      rig.hearOn(rig.net!, bob, 'B');
      await settle();
      rig.clearSent();

      final entry = await rig.say('still there?', to: bob);
      await settle();
      expect(rig.dataOn(rig.net), hasLength(1), reason: 'relay first');
      expect(rig.radioData, isEmpty);
      // B drops off cell. No radio hello has ever been heard.
      rig.net!.unreachable.add(bob);
      expect(rig.manager.textPathTo(bob), TextPath.queued);
      expect(rig.manager.relayConnected, isTrue);

      final wait = Messenger.loraConfirmTimeout;
      expect(wait, const Duration(seconds: 18));
      rig.clock.advance(wait - const Duration(seconds: 1));
      await rig.messenger.tick();
      await settle();
      expect(rig.radioData, isEmpty, reason: 'still inside the 18 s wait');

      rig.clock.advance(const Duration(seconds: 1));
      await rig.messenger.tick();
      await settle();
      expect(rig.radioData, hasLength(1), reason: 'one LoRa fallback');
      expect(chunkTo(rig.radioData.single), bob);
      expect(rig.messenger.outbox.byId(entry.msgId)?.loraFallbackDone, isTrue);

      rig.clock.advance(const Duration(seconds: 30));
      await rig.messenger.tick();
      await settle();
      expect(rig.radioData, hasLength(1), reason: 'never a second LoRa copy');
      await rig.dispose();
    });

    test('4 a late relay copy after the LoRa copy is one message', () async {
      final rig = await _open(id: alice, name: 'A');
      final got = <ChatArrival>[];
      rig.messenger.chats.listen(got.add);
      final store = ChatStore(MemoryMessageStorage());
      await store.load();

      final body = ChatBody.text('on my way');
      final loraChunk = ChunkPacket(
        msgId: 42 | radioTransferBit,
        to: alice,
        index: 0,
        total: 1,
        durationMs: 0,
        channelMessage: false,
        data: body.encode(),
      ).encode();
      final relayChunk = ChunkPacket(
        msgId: 42,
        to: alice,
        index: 0,
        total: 1,
        durationMs: 0,
        channelMessage: false,
        data: body.encode(),
      ).encode();

      rig.radioHw!.hear(
        Frame(
          type: FrameType.data,
          senderId: bob,
          channel: 1,
          seq: 10,
          payload: loraChunk,
        ).encode(),
        node: bobRadio,
      );
      await settle();
      rig.net!.deliver(
        Frame(
          type: FrameType.data,
          senderId: bob,
          channel: 1,
          seq: 11,
          payload: relayChunk,
        ),
      );
      await settle();

      expect(got, hasLength(1));
      expect(got.single.msgId, 42);
      expect(got.single.sender, bob);
      expect(got.single.body.text, 'on my way');
      expect(got.single.viaRadio, isTrue);

      final msg = ChatMessage.fromBody(
        got.single.body,
        id: got.single.msgId,
        sender: got.single.sender,
        senderName: 'B',
        mine: false,
        at: rig.clock.now,
        viaRadio: true,
      );
      expect(await store.add(channelConversation(1), msg), isTrue);
      expect(await store.add(channelConversation(1), msg), isFalse);
      expect(store.messages(channelConversation(1)), hasLength(1));
      await rig.dispose();
    });

    test(
      '5 airplane mode: text, SOS, rings and presence on the radio',
      () async {
        final rig = await _open();
        rig.net!.status = TransportStatus.stopped;
        rig.hearRadio(bob, bobRadio, 'B');
        await settle();
        rig.clearSent();

        final entry = await rig.say('on the radio', to: bob);
        await settle();
        expect(entry.recipients, {bob});
        expect(rig.radioData, hasLength(1));
        expect(chunkTo(rig.radioData.single), bob);
        expect(rig.dataOn(rig.net), isEmpty);

        rig.clearSent();
        final sos = SosMsg(9, pos: const GeoPoint(45.5, -122.6));
        await rig.manager.sendTrip(sos.encode(), radio: true, flood: true);
        await settle();
        final sosAir = rig.radioSendsOf(FrameType.trip);
        expect(sosAir, hasLength(1));
        expect(sosAir.single.priority, MeshPacketPb.priorityHigh);
        expect(TripMsg.tryDecode(sosAir.single.frame.payload), isA<SosMsg>());
        expect(rig.dataOn(rig.net), isEmpty);

        rig.clearSent();
        await rig.ringer.ring(toPeer: bob);
        await settle();
        expect(rig.radioFrames.where(isRing), hasLength(1));

        rig.clearSent();
        await rig.manager.sendRadioHello();
        await settle();
        expect(rig.radioFrames.where(isHello), hasLength(1));

        rig.clearSent();
        await rig.manager.setTalking(true);
        await rig.manager.sendAudio(Uint8List.fromList([1, 2, 3]));
        await settle();
        expect(
          rig.radioFrames.where((f) => f.type == FrameType.audio),
          isEmpty,
        );
        expect(
          rig.radioFrames.where(
            (f) => f.control?.kind == ControlKind.talkStart,
          ),
          isEmpty,
        );

        final summary = rig.manager.connectionSummary();
        expect(rig.manager.peer(bob)!.activeLink, TransportKind.lora);
        expect(summary.bestKind, TransportKind.lora);
        expect(summary.text, 'Radio · 1 heard · Internet off');
        expect(rig.manager.peers.map((p) => p.id), contains(bob));
        await rig.dispose();
      },
    );

    test(
      '5 with nobody heard and no relay, text is one LoRa broadcast',
      () async {
        final rig = await _open();
        rig.net!.status = TransportStatus.stopped;
        rig.clearSent();

        await rig.say('anyone out there');
        await settle();

        expect(rig.radioData, hasLength(1));
        expect(rig.radioSendsOf(FrameType.data).single.to, meshBroadcast);
        expect(rig.dataOn(rig.net), isEmpty);
        await rig.dispose();
      },
    );

    test('6 SOS reaches an online phone and a radio phone once each', () async {
      final rig = await _open();
      rig.hearOn(rig.net!, alice, 'A');
      rig.hearRadio(bob, bobRadio, 'B');
      await settle();
      rig.clearSent();

      const id = 17;
      final sos = SosMsg(id, pos: const GeoPoint(45.5, -122.6));
      await rig.manager.sendTrip(sos.encode(), radio: true, flood: true);
      await settle();

      final relay = [
        for (final s in rig.net!.sent)
          if (s.frame.type == FrameType.trip) s.frame,
      ];
      final air = rig.radioSendsOf(FrameType.trip);
      expect(relay, hasLength(1));
      expect(air, hasLength(1));
      expect(air.single.to, meshBroadcast);
      expect(air.single.priority, MeshPacketPb.priorityHigh);
      final relaySos = TripMsg.tryDecode(relay.single.payload)! as SosMsg;
      final radioSos = TripMsg.tryDecode(air.single.frame.payload)! as SosMsg;
      expect(relaySos.id, id);
      expect(radioSos.id, id);

      final online = _ear(alice);
      final radioOnly = _ear(bob);
      online.hear(me, relaySos);
      online.hear(me, radioSos); // same alert, other path, new frame
      radioOnly.hear(me, radioSos);
      radioOnly.hear(me, radioSos);
      expect(online.alerts, 1);
      expect(radioOnly.alerts, 1);
      await rig.dispose();
    });

    test(
      '7 urgent ring every second on the relay, at most 3 on LoRa',
      () async {
        final rig = await _open(linkTimeout: const Duration(minutes: 5));
        rig.hearOn(rig.net!, bob, 'B');
        await settle();
        rig.clearSent();

        await rig.ringer.ring(toPeer: bob, urgent: true);
        for (var i = 0; i < 70; i++) {
          rig.clock.advance(const Duration(seconds: 1));
          await rig.ringer.tick();
        }
        await settle();

        final relayRings = [
          for (final s in rig.net!.sent)
            if (isRing(s.frame)) s,
        ];
        final radioRings = rig.radioFrames.where(isRing).toList();
        // Urgent rings retry once a second for a minute (60 sends). LoRa
        // keeps the existing cap of 3, however often the relay repeats.
        expect(relayRings, hasLength(60), reason: 'every second for a minute');
        expect(radioRings, hasLength(3));
        expect(radioRings.every((f) => f.control!.urgent), isTrue);
        await rig.dispose();
      },
    );

    test('8 talk with no internet uses nearby, never LoRa', () async {
      final blePhone = await _open(relay: false, withBle: true);
      blePhone.hearOn(blePhone.ble!, bob, 'B');
      await settle();
      blePhone.clearSent();
      await blePhone.manager.sendAudio(Uint8List.fromList([9, 8, 7]));
      await settle();
      final bleAudio = [
        for (final s in blePhone.ble!.sent)
          if (s.frame.type == FrameType.audio) s,
      ];
      expect(bleAudio, hasLength(1));
      expect(bleAudio.single.peerIds, {bob});
      expect(
        blePhone.radioFrames.where((f) => f.type == FrameType.audio),
        isEmpty,
      );
      await blePhone.dispose();

      final direct = await _open(
        relay: false,
        withRadio: false,
        withWifiDirect: true,
      );
      direct.hearOn(direct.wifiDirect!, bob, 'B');
      await settle();
      direct.clearSent();
      await direct.manager.sendAudio(Uint8List.fromList([4]));
      await settle();
      final wd = [
        for (final s in direct.wifiDirect!.sent)
          if (s.frame.type == FrameType.audio) s,
      ];
      expect(wd, hasLength(1));
      expect(wd.single.peerIds, {bob});
      await direct.dispose();
    });

    test(
      '9 no relay and no nearby phone: talk and clips send nothing',
      () async {
        final rig = await _open(relay: false);
        rig.hearRadio(bob, bobRadio, 'B');
        await settle();
        rig.clearSent();

        await rig.manager.setTalking(true);
        await rig.manager.sendAudio(Uint8List.fromList([1, 2, 3]));
        await rig.messenger.send(
          VoiceClip([Uint8List.fromList(List.filled(16, 7))]),
          toPeer: bob,
          channel: 1,
        );
        await settle();

        expect(
          rig.radioFrames.where((f) => f.type == FrameType.audio),
          isEmpty,
        );
        expect(
          rig.radioData,
          isEmpty,
          reason: 'voice clips never queue on LoRa',
        );
        expect(
          rig.radioFrames.where(
            (f) => f.control?.kind == ControlKind.talkStart,
          ),
          isEmpty,
        );
        expect(rig.messenger.outbox.entries, isNotEmpty);
        expect(rig.messenger.outbox.entries.single.hasRadioBody, isFalse);
        expect(rig.manager.bestLinkTo(bob), TransportKind.lora);
        expect(rig.manager.relayConnected, isFalse);
        expect(
          nearbyVoice([
            for (final p in rig.manager.peers) rig.manager.bestLinkTo(p.id),
          ]),
          isFalse,
        );
        expect(
          voiceAvailability(relayUp: false, nearby: false),
          VoiceAvailability.offline,
        );
        await rig.dispose();
      },
    );

    testWidgets('9 talk shows Voice offline. Use Text or SOS.', (t) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VoiceOfflineTalk(
              availability: VoiceAvailability.offline,
              onText: () {},
              onSos: () {},
            ),
          ),
        ),
      );
      expect(find.text(VoiceOfflineTalk.message), findsOneWidget);
      expect(VoiceOfflineTalk.message, 'Voice offline. Use Text or SOS.');
      expect(find.byKey(const Key('voice-offline-message')), findsOneWidget);
    });

    test('10 a radio text arrives while setup is still unfinished', () async {
      final rig = Phase1Rig(id: bob, name: 'B', withBle: true);
      await rig.startMesh();
      expect(rig.net!.status, TransportStatus.stopped);
      expect(rig.manager.relayConnected, isFalse);
      expect(rig.ble!.status, TransportStatus.running);
      expect(rig.lora!.status, TransportStatus.running);
      final got = <ChatArrival>[];
      rig.messenger.chats.listen(got.add);
      final store = ChatStore(MemoryMessageStorage());
      await store.load();

      final body = ChatBody.text('before the wizard');
      rig.radioHw!.hear(
        Frame(
          type: FrameType.data,
          senderId: alice,
          channel: 1,
          seq: 4,
          payload: ChunkPacket(
            msgId: 7,
            to: bob,
            index: 0,
            total: 1,
            durationMs: 0,
            channelMessage: true,
            data: body.encode(),
          ).encode(),
        ).encode(),
        node: aliceRadio,
      );
      await settle();

      expect(got, hasLength(1));
      expect(got.single.body.text, 'before the wizard');
      final msg = ChatMessage.fromBody(
        got.single.body,
        id: got.single.msgId,
        sender: got.single.sender,
        senderName: 'A',
        mine: false,
        at: rig.clock.now,
        viaRadio: got.single.viaRadio,
      );
      expect(await store.add(channelConversation(1), msg), isTrue);
      expect(store.messages(channelConversation(1)).single.text, msg.text);
      await rig.dispose();
    });

    testWidgets(
      '10 the wizard starts the radio before the first step is done',
      (t) async {
        final host = _SetupHost();
        await t.pumpWidget(MaterialApp(home: SetupWizardPage(host: host)));
        await t.pumpAndSettle();
        // Name step is still on screen. Radio and nearby links are up.
        // The relay has not been started.
        expect(find.text('Your call sign'), findsWidgets);
        expect(host.finished, isNull);
        expect(host.meshStarted, isTrue);
        expect(host.linksStarted, isFalse);

        await t.enterText(find.byKey(const Key('setup-name')), 'Brion');
        await t.tap(find.byKey(const Key('setup-next')));
        await t.pumpAndSettle();
        expect(find.text('Permissions'), findsWidgets);
        expect(host.linksStarted, isFalse);

        await t.tap(find.byKey(const Key('setup-next')));
        await t.pumpAndSettle();
        expect(
          host.linksStarted,
          isTrue,
          reason: 'relay starts when leaving permissions',
        );
        expect(host.finished, isNull);
      },
    );

    test(
      '11 home relay down: backup carries voice and text, LoRa still works',
      () async {
        final net = RelayNet()..down.add('home.test');
        final multi = backupRelayTransport(net);
        final rig = Phase1Rig(relay: false, internet: multi);
        addTearDown(rig.dispose);
        await rig.start();
        await until(() => multi.activeRole != null);
        expect(multi.activeLabel, 'Backup relay');
        expect(net.open('home.test'), isNull);

        final backup = net.open('backup.test')!;
        backup.ctl.add(helloFrame(alice, 3, name: 'A').encode());
        await settle();
        rig.hearRadio(bob, bobRadio, 'B');
        await settle();
        backup.sent.clear();
        rig.radioHw!.sent.clear();

        await rig.manager.sendAudio(Uint8List.fromList([1, 2, 3, 4]));
        await settle();
        expect(
          backup.frames.where((f) => f.type == FrameType.audio),
          hasLength(1),
        );
        expect(
          rig.radioFrames.where((f) => f.type == FrameType.audio),
          isEmpty,
        );

        backup.sent.clear();
        await rig.say('via backup', to: alice);
        await settle();
        expect(
          backup.frames.where((f) => f.type == FrameType.data),
          hasLength(1),
        );
        expect(
          chunkTo(backup.frames.where((f) => f.type == FrameType.data).single),
          alice,
        );
        expect(rig.radioData, isEmpty);

        final before = rig.radioData.length;
        await rig.say('via radio', to: bob);
        await settle();
        expect(rig.radioData, hasLength(before + 1));
        expect(chunkTo(rig.radioData.last), bob);
        expect(backup.frames.where((f) => chunkTo(f) == bob), isEmpty);
      },
    );

    test('12 an hour of relay chat sends no LoRa chat, only 5 min hellos', () {
      final stats = _simulateHour(chat: true);
      expect(stats.relayChat, 60);
      expect(stats.loraData, 0);
      expect(stats.loraAudio, 0);
      expect(stats.hellos, 12, reason: 'one presence hello every 5 minutes');
      expect(stats.otherRadio, 0);
    });

    test('13 a day of radio-paired chat adds no LoRa and no timer wakeups', () {
      final idle = _simulateHour(chat: false);
      final busy = _simulateHour(chat: true);
      expect(busy.loraData, 0);
      expect(busy.loraAudio, 0);
      expect(busy.hellos, idle.hellos);
      expect(busy.hellos, 12);
      // A day is the same cadence: 12 hellos an hour, 288 a day, and the
      // chat hour does not schedule anything the idle hour did not.
      expect(busy.hellos * 24, 288);
      expect(busy.newPeriodic, idle.newPeriodic);
      expect(busy.newOneShots, lessThanOrEqualTo(idle.newOneShots));
    });
  });
}

Future<Phase1Rig> _open({
  bool relay = true,
  bool withBle = false,
  bool withRadio = true,
  bool withWifiDirect = false,
  int id = me,
  String name = 'Brion',
  Duration linkTimeout = const Duration(seconds: 4),
}) async {
  final rig = Phase1Rig(
    relay: relay,
    withBle: withBle,
    withRadio: withRadio,
    withWifiDirect: withWifiDirect,
    id: id,
    name: name,
    linkTimeout: linkTimeout,
  );
  await rig.start();
  return rig;
}

class _Ear {
  _Ear(this.id) {
    sos = SosManager(localId: id, send: (_, _) {}, nextId: () => 1);
    sos.onAlert = (_) => alerts++;
  }
  final int id;
  int alerts = 0;
  late final SosManager sos;

  void hear(int from, SosMsg msg) => sos.onSos(from, msg);
}

_Ear _ear(int id) => _Ear(id);

class _HourStats {
  _HourStats({
    required this.hellos,
    required this.loraData,
    required this.loraAudio,
    required this.otherRadio,
    required this.relayChat,
    required this.newPeriodic,
    required this.newOneShots,
  });
  final int hellos;
  final int loraData;
  final int loraAudio;
  final int otherRadio;
  final int relayChat;
  final int newPeriodic;
  final int newOneShots;
}

void _drain(FakeAsync async) {
  for (var i = 0; i < 20; i++) {
    async.flushMicrotasks();
  }
}

_HourStats _simulateHour({required bool chat}) {
  late _HourStats stats;
  fakeAsync((async) {
    final rig = Phase1Rig(
      helloInterval: const Duration(minutes: 1),
      radioHelloInterval: const Duration(minutes: 5),
      linkTimeout: const Duration(hours: 6),
    );
    var up = false;
    rig.start().then((_) => up = true);
    _drain(async);
    expect(up, isTrue, reason: 'phone started');
    rig.hearOn(rig.net!, alice, 'A');
    _drain(async);
    rig.clearSent();
    final periodicAtStart = async.periodicTimerCount;
    final oneAtStart = async.nonPeriodicTimerCount;
    var seq = 100;
    for (var minute = 1; minute <= 60; minute++) {
      rig.clock.advance(const Duration(minutes: 1));
      async.elapse(const Duration(minutes: 1));
      _drain(async);
      if (!chat) continue;
      var said = false;
      rig.say('m$minute', to: alice).then((_) => said = true);
      _drain(async);
      expect(said, isTrue, reason: 'chat at minute $minute');
      final data = rig.dataOn(rig.net);
      expect(data, isNotEmpty);
      final pkt = DataPacket.tryDecode(data.last.frame.payload)! as ChunkPacket;
      rig.net!.deliver(
        Frame(
          type: FrameType.data,
          senderId: alice,
          channel: 1,
          seq: seq++,
          payload: AckPacket(
            msgId: pkt.msgId,
            to: me,
            total: pkt.total,
            nextMissing: pkt.total,
            bitmap: 0,
          ).encode(),
        ),
      );
      _drain(async);
      if (minute % 10 == 0) {
        var talked = false;
        rig.manager
            .sendAudio(Uint8List.fromList([minute]))
            .then((_) => talked = true);
        _drain(async);
        expect(talked, isTrue);
      }
    }
    final frames = rig.radioFrames;
    stats = _HourStats(
      hellos: frames.where(isHello).length,
      loraData: frames.where((f) => f.type == FrameType.data).length,
      loraAudio: frames.where((f) => f.type == FrameType.audio).length,
      otherRadio: frames
          .where(
            (f) =>
                !isHello(f) &&
                f.type != FrameType.data &&
                f.type != FrameType.audio,
          )
          .length,
      relayChat: rig.dataOn(rig.net).length,
      // Timers still armed after the hour. Chat must not leave more than
      // an idle radio-paired phone does.
      newPeriodic: async.periodicTimerCount - periodicAtStart,
      newOneShots: async.nonPeriodicTimerCount - oneAtStart,
    );
    // Cancel the periodic timers synchronously. Awaiting the stream
    // shutdown does not finish inside this fake clock.
    rig.messenger.stop();
    rig.lora?.stop();
    rig.manager.stop();
    _drain(async);
  });
  return stats;
}

/// Setup wizard host. [meshStarted] flips when the wizard calls
/// [startMesh]. [linksStarted] flips when it calls [startLinks].
class _SetupHost implements SetupHost {
  bool meshStarted = false;
  bool linksStarted = false;
  bool skipped = false;
  ({String name, int channel, bool private, String? passcode})? finished;

  @override
  String get callSign => 'Brion';
  @override
  String get customName => '';
  @override
  void rerollCallSign() {}
  @override
  Future<Map<AppPermission, PermState>> permissionStates() async => {
    for (final p in AppPermission.values) p: PermState.granted,
  };
  @override
  Future<bool> requestPermission(AppPermission p) async => true;
  @override
  Future<void> requestAllPermissions() async {}
  @override
  Future<void> startLinks() async => linksStarted = true;

  @override
  Future<void> startMesh() async => meshStarted = true;
  @override
  String get internetText => 'Internet: off';
  @override
  CellState get cell => CellState.off;
  @override
  Future<void> refreshNet() async {}
  @override
  Future<void> openSetting(PhoneSetting s) async {}
  @override
  Future<bool?> batteryExempt() async => false;
  @override
  Future<String> manufacturer() async => '';
  @override
  Future<void> requestBattery() async {}
  @override
  Future<void> openVendorBattery() async {}
  @override
  int get channel => 1;
  @override
  bool isPrivate(int channel) => false;
  @override
  Future<void> finish({
    required String name,
    required int channel,
    required bool private,
    String? passcode,
  }) async {
    finished = (
      name: name,
      channel: channel,
      private: private,
      passcode: passcode,
    );
  }

  @override
  Future<void> skip() async => skipped = true;
  @override
  Future<void> pairRadio(BuildContext context) async {}
  @override
  Future<void> scanInvite(BuildContext context) async {}
}
