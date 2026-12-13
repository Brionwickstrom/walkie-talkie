import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, Platform, exit;
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:cryptography/cryptography.dart' show SimpleKeyPair;
import 'package:permission_handler/permission_handler.dart';

import '../audio/audio_engine.dart';
import 'link_settings.dart';
import 'link_settings.dart' as link_settings;

import 'package:flutter_blue_plus/flutter_blue_plus.dart' as fbp;

import 'conn_probes.dart';
import 'connection_test.dart';
import 'debug_log.dart';
import 'invite.dart';
import 'mesh_links.dart';
import 'setup.dart';
import 'people_refresh.dart';
import 'power_plan.dart';
import '../audio/codec.dart';
import '../audio/codec2_ffi.dart';
import '../audio/opus_voice_codec.dart';
import '../audio/live_gate.dart';
import '../chat/chat_body.dart';
import '../chat/chat_store.dart';
import '../chat/photo.dart';
import '../core/link_policy.dart';
import '../core/channel_crypto.dart';
import '../core/frame.dart';
import '../core/gateway_protocol.dart' show GatewayInfo;
import '../core/listeners.dart';
import '../core/lobby.dart';
import '../core/pair_key.dart';
import '../core/peer.dart';
import '../core/peer_box.dart';
import '../core/rekey.dart';
import '../core/transport.dart';
import '../core/transport_manager.dart';
import '../friends/friend_links.dart';
import '../friends/friend_messenger_link.dart';
import '../friends/friend_ring_link.dart';
import '../history/talk_history.dart';
import '../lora/lora_transport.dart';
import '../lora/meshtastic_ble.dart';
import '../lora/meshtastic_admin.dart';
import '../lora/meshtastic_channels.dart';
import '../lora/guided_setup.dart';
import '../lora/home_location.dart';
import '../lora/meshtastic_settings.dart';
import '../mqtt/mqtt_config.dart';
import '../mqtt/mqtt_client.dart';
import '../mqtt/mqtt_secret.dart';
import '../lora/radio_clip.dart';
import '../lora/radio_match.dart';
import '../lora/radio_share.dart';
import '../lora/saved_radios.dart';
import '../lora/stream_radio.dart';
import '../messaging/inbox.dart';
import '../messaging/messenger.dart';
import '../messaging/outbox.dart';
import '../messaging/ringer.dart';
import '../messaging/sent_log.dart';
import '../messaging/storage.dart';
import '../messaging/voice_clip.dart';
import '../platform/ac_power.dart';
import '../platform/background_bridge.dart';
import '../platform/platform_caps.dart';
import '../transports/ble_transport.dart';
import '../transports/lan_transport.dart';
import '../transports/mdns_discovery.dart';
import '../transports/direct_links.dart';
import '../transports/relay_socket.dart';
import '../transports/relay_transport.dart';
import '../transports/wifi_direct_transport.dart';
import '../trip/geo.dart';
import '../trip/location_source.dart';
import '../trip/range_logger.dart';
import '../trip/sos.dart';
import '../trip/speed_sample.dart';
import '../trip/trip_controller.dart';
import '../trip/trip_route.dart';
import '../trip/battery_mode.dart';
import '../weather/alert_store.dart';
import '../weather/nws_client.dart';
import '../weather/weather_alerts.dart';
import '../weather/wx_areas.dart';
import '../weather/wx_geom.dart';
import '../weather/wx_alert.dart';
import '../weather/wx_keys.dart';
import '../weather/wx_mesh.dart';
import '../weather/wx_notice.dart';
import '../weather/wx_sample.dart';
import 'friendly_error.dart';
import 'call_signs.dart';
import 'config.dart';
import 'group_handoff.dart';
import 'groups.dart';
import 'passcodes.dart';
import 'playback_log.dart';
import 'private_reply.dart';
import 'quiet.dart';
import 'settings.dart';
import 'whos_where.dart';

/// A friend request waiting for an answer.
class FriendRequest {
  FriendRequest({
    required this.from,
    required this.name,
    required this.id,
    required this.publicKey,
    required this.at,
  });
  final int from;
  final String name;
  final int id;
  final String publicKey;
  final DateTime at;
}

class _LiveShare {
  _LiveShare(this.liveId, this.until);
  final int liveId;
  final DateTime until;
  Timer? timer;
  int? lastMsgId;
  ({double lat, double lng, double? acc})? last;
}

/// Voice message being recorded.
class Recording {
  Recording(this.toPeer, this.startedAt, {this.toFriend = false});
  final int? toPeer;

  /// [toPeer] is a friend: send privately (any channel, end-to-end).
  final bool toFriend;
  final DateTime startedAt;
  final List<Uint8List> packets = [];
}

/// Glue between UI, [TransportManager], [AudioEngine], voice messages,
/// rings and the Android background service.
class WalkieController extends ChangeNotifier {
  WalkieController({
    required this.settings,
    this.settingsStore = const SharedPrefsSettingsStore(),
    ChannelKey? channelKey,
    MqttSecretStore? mqttSecrets,
  }) : nodeId = settings.nodeId,
       mqttSecrets = mqttSecrets ?? MemoryMqttSecretStore(),
       _relay = MultiRelayTransport(
         serverUris: relayUrisFor(settings),
         connector: RelayConnector.platform(),
         // v1.8.9: direct phone-to-phone links, signaled via the relays.
         direct: DirectLinks(),
         // v1.9.4: room rosters for the "Unknown listener" warning.
         roster: true,
       ) {
    name = settings.name;
    final wd = Platform.isAndroid
        ? (WifiDirectTransport()..enabled = settings.wifiDirect)
        : null;
    _wifiDirect = wd;
    // v1.9.6: no Bluetooth phone links in the desktop app.
    final ble = PlatformCaps.bluetooth ? BleTransport() : null;
    radioDevice.deviceId = settings.radioId;
    radioDevice.deviceName = settings.radioName;
    _migrateRadios();
    radioDevice.nodeFor = (id) => _savedRadio(id)?.nodeId;
    radioDevice.otherRadios = () => [
      for (final r in settings.savedRadios)
        if (r.id != radioDevice.deviceId && r.isSerial)
          StreamRadioId.serialPort(r.id)!,
    ];
    radioDevice.onMoved = _radioMoved;
    // v2.6.9: desktop USB sharing follows the radio's session.
    radioDevice.onSession = (s) => bindRadioShare(radioShare, s);
    radioShare.access = settings.radioShareFull
        ? RadioShareAccess.full
        : RadioShareAccess.readOnly;
    radioShare.log = (l) => debugLog.add('share', l);
    // v2.5.4: remember the connected radio's names and node number.
    _subs.add(
      radioDevice.changes.listen((_) {
        _noteRadio();
        _bindRangeLog();
        _feedRadioGps();
        _noteMqttBridge();
      }),
    );
    if (settings.radioId != null) ble?.ignoreDevices.add(settings.radioId!);
    radioDevice.onDevice = (id) {
      ble?.ignoreDevices.clear();
      if (id != null) ble?.ignoreDevices.add(id);
    };
    manager = TransportManager(
      transports: [
        LanTransport(
          discoveries: [MdnsLanDiscovery()],
          platform: Platform.isAndroid
              ? const AndroidLanPlatform()
              : const LanPlatform(),
          store: const SharedPrefsLanPeerStore(),
        ),
        ?wd,
        ?ble,
        _relay,
        loraTransport,
      ],
      localNodeId: nodeId,
      localName: name,
      channel: settings.channel,
      channelKey: channelKey,
    );
    manager.relayForOthers = settings.relayForOthers;
    manager.shareRadio = settings.shareRadio;
    // v1.9.7: open Walkie channels linked to a Meshtastic channel go out
    // on that channel's slot of the paired radio (looked up by name +
    // hash on whichever radio is paired).
    loraTransport.meshLinkFor = meshLinkForFrame;
    loraTransport.meshIndexOf = (ref) {
      final s = radioDevice.session;
      final i = s?.indexOf(ref);
      // Never the listen-only public channel (v2.6.4).
      return i != null && i == s!.publicListenIndex ? null : i;
    };
    manager.meshLinkFor = meshLinkForFrame;
    // Only form a Wi-Fi Direct group with phones we cannot already reach
    // over a shared Wi-Fi / hotspot.
    wd?.sharedNetworkWith = (id) {
      final p = manager.peer(id);
      if (p == null) return false;
      return manager.usableLinks(p, DateTime.now()).contains(TransportKind.lan);
    };
    final startGroup = settings.currentGroup;
    if (channelKey != null && startGroup != null) {
      _keys[startGroup.keyId] = channelKey;
      startGroup.scope = TransportManager.scopeFor(
        settings.channel,
        channelKey,
      );
    }
    ringer = Ringer(
      link: FriendAwareRingLink(
        ManagerRingLink(manager),
        () => friendLinks,
        friendScope,
      ),
    );
    manager.helloExtras = _helloExtras;
    manager.blocked.addAll(settings.blocked.keys);
    final relays = relayUrisFor(settings);
    friendLinks = FriendLinks(
      localId: nodeId,
      radio: ManagerFriendRadio(manager),
      far: ManagerFriendFarPaths(manager),
      localName: () => name,
      // v1.8.8: friend rooms on every relay too (home + backup), so two
      // friends meet even when only one of them can reach the home relay.
      relayFactory: relays.isEmpty
          ? null
          : (room) => MultiRelayTransport(
              serverUris: relays,
              factory: (u) => RelayTransport(
                serverUri: u,
                connector: RelayConnector.platform(),
                room: room,
              ),
            ),
    );
    friendLinks.setFriends(settings.friends);
    friendLinks.onWxKey = _onFriendWxKey;
    manager.sealedHandler = friendLinks.handle;
    whosWhere = WhosWhere(
      localId: nodeId,
      sendLocal: manager.sendLobbyLocal,
      sendRadio: manager.sendLobbyRadio,
      beacon: _lobbyBeacon,
      relayFactory: _lobbyRelayFactory(relays),
      plan: powerPlan,
    );
    whosWhere.replyPresence = _replyPresence;
    whosWhere.addListener(notifyListeners);
    debugLog.secrets = () => [
      ...settings.groups.map((g) => g.secret),
      ?_mqttSecret,
    ];
    _relay.onRoleChange = _logRelayRole;
    _relay.direct!
      ..attach(manager)
      ..onEvent = (l) => debugLog.add('direct', l);
    _wrapDirectSignals();
    unawaited(
      PeerBox.create().then((b) {
        peerBox ??= b;
      }),
    );
    peopleRefresh = PeopleRefresh(
      probe: _probeEveryone,
      probeRadio: _probeRadio,
      changes: whosWhere,
    );
  }

  // ------------------------------------------------ pull-to-refresh (v1.8.5)

  /// Pull-to-refresh on the people list and Who's where.
  late final PeopleRefresh peopleRefresh;
  int _probeNonce = Random().nextInt(0x10000);
  int _probeSeq = 0;

  Uint8List _probeBytes({bool radio = false}) {
    _probeNonce = (_probeNonce + 1) & 0xFFFF;
    _probeSeq = (_probeSeq + 1) & 0xFFFF;
    return LobbyProbe(
      nonce: _probeNonce,
      radio: radio,
    ).encode(senderId: nodeId, seq: _probeSeq);
  }

  /// "Who's here?" on every fast path: local links (+ sweep, Wi-Fi Direct
  /// discovery, Bluetooth scan burst), the mesh, the relay channel room
  /// and the relay lobby room (reconnecting it when down). Offline power
  /// save: no relay.
  Future<void> _probeEveryone() async {
    final bytes = _probeBytes();
    await manager.probePeople(bytes);
    await whosWhere.probeRelay(bytes);
  }

  bool _probeRadio() => manager.sendProbeRadio(_probeBytes(radio: true));

  /// Someone else refreshed: say we are here right now.
  Future<void> _replyPresence({required bool radio}) =>
      radio ? manager.sendRadioHello() : manager.sendHello();

  // ------------------------------------- setup, connection test, invites,
  // ------------------------------------- debug log (v1.8.7)

  /// Rolling connection log ("Send debug log").
  final DebugLog debugLog = DebugLog();

  /// What to show at start for setup (wizard / one-time prompt / none).
  SetupEntry get setupEntry => setupEntryFor(
    newInstall: settings.newInstall,
    setupDone: settings.setupDone,
    promptShown: settings.setupPromptShown,
  );

  /// The wizard asks for permissions itself: [start] must not.
  bool permissionsBySetup = false;

  Future<void> markSetupDone() async {
    if (settings.setupDone) return;
    settings.setupDone = true;
    settings.setupPromptShown = true;
    // The wizard covered the battery question.
    settings.batteryPromptShown = true;
    await settingsStore.save(settings);
    debugLog.add('setup', 'setup finished / skipped');
  }

  Future<void> markSetupPromptShown() async {
    settings.setupPromptShown = true;
    await settingsStore.save(settings);
  }

  static PermState _permState(PermissionStatus s) {
    if (s.isGranted || s.isLimited || s.isProvisional) return PermState.granted;
    if (s.isPermanentlyDenied) return PermState.permanentlyDenied;
    return PermState.denied;
  }

  int? _sdk;

  /// Android SDK level (0 elsewhere / unknown -> treated as newest).
  Future<int> androidSdk() async {
    if (_sdk != null) return _sdk!;
    if (!Platform.isAndroid) return _sdk = 0;
    final d = await bridge.deviceInfo();
    final v = d?['sdk'];
    return _sdk = v is int ? v : 0;
  }

  /// Runtime permissions behind [p] on this phone. Android 11 and older
  /// have no "Nearby devices" (Bluetooth scanning uses location there);
  /// Wi-Fi Direct's NEARBY_WIFI_DEVICES exists from Android 13.
  static List<Permission> _permsFor(AppPermission p, int sdk) {
    final android = Platform.isAndroid;
    final newest = sdk == 0;
    return switch (p) {
      AppPermission.microphone => [Permission.microphone],
      AppPermission.nearby =>
        android
            ? [
                if (newest || sdk >= 31) ...[
                  Permission.bluetoothScan,
                  Permission.bluetoothConnect,
                  Permission.bluetoothAdvertise,
                ],
                if (newest || sdk >= 33) Permission.nearbyWifiDevices,
              ]
            : [Permission.bluetooth],
      AppPermission.location =>
        android ? [Permission.locationWhenInUse] : const [],
      AppPermission.notifications => [Permission.notification],
    };
  }

  /// Each permission group: the worst of its parts.
  Future<Map<AppPermission, PermState>> permissionStates() async {
    final out = <AppPermission, PermState>{};
    if (!Platform.isAndroid && !Platform.isIOS) return out;
    final sdk = await androidSdk();
    for (final p in AppPermission.values) {
      final perms = _permsFor(p, sdk);
      if (perms.isEmpty) {
        out[p] = PermState.notNeeded;
        continue;
      }
      var worst = PermState.granted;
      for (final x in perms) {
        try {
          final st = _permState(await x.status);
          if (st == PermState.permanentlyDenied) {
            worst = st;
          } else if (st == PermState.denied && worst == PermState.granted) {
            worst = st;
          }
        } catch (_) {}
      }
      out[p] = worst;
    }
    return out;
  }

  /// Ask for [p]; "don't ask again" opens App info. Links that were down
  /// for lack of it start again. True when granted.
  Future<bool> requestAppPermission(AppPermission p) async {
    final perms = _permsFor(p, await androidSdk());
    if (perms.isEmpty) return true;
    var ok = false;
    try {
      final r = await perms.request();
      ok = r.values.every((s) => _permState(s) == PermState.granted);
      if (!ok && r.values.any((s) => s.isPermanentlyDenied)) {
        await openPhoneSettings(PhoneSetting.appInfo);
      }
    } catch (_) {}
    debugLog.add('perm', '${p.name}: ${ok ? 'granted' : 'not granted'}');
    if (ok && p == AppPermission.nearby) await restartDownLinks();
    return ok;
  }

  /// Ask for every missing permission at once (setup wizard).
  Future<void> requestAllPermissions() async {
    await _requestPermissions(force: true);
    debugLog.add('perm', 'asked for all permissions');
    await restartDownLinks();
  }

  /// Bluetooth / Wi-Fi Direct that are down (e.g. permission was missing)
  /// start again.
  Future<void> restartDownLinks() async {
    if (!started) return;
    for (final t in manager.transports) {
      if (t.kind != TransportKind.ble && t.kind != TransportKind.wifiDirect) {
        continue;
      }
      if (t.status == TransportStatus.running ||
          t.status == TransportStatus.starting) {
        continue;
      }
      try {
        await t.stop();
        await t.start(localNodeId: nodeId, channel: scope);
      } catch (_) {}
    }
    notifyListeners();
  }

  /// Bluetooth adapter on (null: unknown / unsupported).
  Future<bool?> bluetoothOn() async {
    if (!PlatformCaps.bluetooth) return null;
    try {
      if (!await fbp.FlutterBluePlus.isSupported) return null;
      final s = fbp.FlutterBluePlus.adapterStateNow;
      if (s == fbp.BluetoothAdapterState.on) return true;
      if (s == fbp.BluetoothAdapterState.off) return false;
    } catch (_) {}
    return null;
  }

  Transport? _transport(TransportKind k) {
    for (final t in manager.transports) {
      if (t.kind == k) return t;
    }
    return null;
  }

  /// The connection test: active probes + current link states.
  bool connectionTestRunning = false;

  Future<List<CheckRow>> runConnectionTest({
    Future<NetProbe> Function()? internetProbe,
    Future<RelayProbe> Function(Uri server)? relayProbe,
  }) async {
    connectionTestRunning = true;
    notifyListeners();
    try {
      if (bridge.supported) await refreshPhoneNet();
      final offline = settings.offlineSaver;
      final relays = relayUrisFor(settings);
      NetProbe? net;
      RelayProbe? relay;
      var relayProbes = const <RelayProbe>[];
      final natCheck = offline
          ? Future<NatInfo?>.value()
          : (_relay.direct?.probeNat() ?? Future<NatInfo?>.value());
      if (!offline) {
        // v1.8.8: every relay (home + backup), in parallel.
        final results = await Future.wait<Object?>([
          (internetProbe ?? probeInternet)(),
          for (var i = 0; i < relays.length; i++)
            (relayProbe ??
                    (u) => probeRelay(
                      server: u,
                      channelScope: scope,
                      connector: RelayConnector.platform(),
                      connectTimeout: i == 0 && relays.length > 1
                          ? const Duration(seconds: 10)
                          : const Duration(seconds: 45),
                    ))(relays[i])
                .then(
                  (p) => p.withLabel(
                    MultiRelayTransport.labelAt(i, relays.length),
                  ),
                ),
        ]);
        net = results[0] as NetProbe;
        relayProbes = [for (final r in results.skip(1)) r as RelayProbe];
        if (relayProbes.isNotEmpty) relay = relayProbes.first;
      }
      final lan = _transport(TransportKind.lan);
      final wd = _transport(TransportKind.wifiDirect);
      final ble = _transport(TransportKind.ble);
      final snap = ConnSnapshot(
        offlineSaver: offline,
        ios: Platform.isIOS,
        phoneNet: phoneNet,
        lan: lan?.status,
        lanDetail: lan?.statusDetail,
        wifiDirect: wd?.status,
        wifiDirectDetail: wd?.statusDetail,
        wifiDirectEnabled: settings.wifiDirect,
        ble: ble?.status,
        bleDetail: ble?.statusDetail,
        bluetoothOn: await bluetoothOn(),
        bluetoothPermissionMissing: await bluetoothPermissionMissing(),
        cell: cellStatus,
        cellInfo: cellInfo,
        internet: net,
        relayConfigured: relays.isNotEmpty,
        relayLink: _relay.status,
        relayLinkDetail: internetStatus.text,
        relay: relay,
        relayProbes: relayProbes,
        relayInUse: relayInUse,
        direct: _relay.direct == null
            ? null
            : DirectCheck(
                nat: await natCheck,
                up: directPeers.length,
                paths: [
                  for (final id in directPeers) ?_relay.direct!.pathOf(id),
                ],
              ),
        radioPaired: radioPaired,
        radioReady: radioDevice.ready,
        radioDetail: radioDevice.deviceName ?? radioDevice.detail,
        permissions: await permissionStates(),
        batteryExempt: bridge.supported
            ? await bridge.ignoringBatteryOptimizations()
            : null,
        stayReachable: settings.stayReachable,
        serviceRunning: bridge.supported ? await bridge.serviceRunning() : null,
        manufacturer: bridge.supported ? await bridge.manufacturer() : '',
      );
      final rows = evaluateConnection(snap);
      lastConnectionTest = rows;
      for (final r in rows) {
        debugLog.add('test', '$r');
      }
      return rows;
    } finally {
      connectionTestRunning = false;
      notifyListeners();
    }
  }

  List<CheckRow>? lastConnectionTest;

  /// Battery optimization exemption (the system "Allow" dialog).
  Future<void> requestBatteryExemption() async {
    debugLog.add('battery', 'asked to ignore battery optimizations');
    await bridge.requestIgnoreBatteryOptimizations();
  }

  /// The phone maker's own screen, else App info.
  Future<void> openVendorBattery() async {
    if (!await bridge.openVendorBattery()) {
      await openPhoneSettings(PhoneSetting.appInfo);
    }
  }

  // invites

  /// Invite for the current open channel or private group and / or a
  /// friend add (valid for [friendValid]). A group made before v2.3.0 also
  /// carries its old channel number, so phones on older versions can join.
  Invite makeInvite({
    bool channel = true,
    bool friend = false,
    Duration friendValid = const Duration(hours: 1),
  }) {
    final g = settings.currentGroup;
    return Invite(
      channel: channel ? (g == null ? this.channel : g.legacyChannel) : null,
      passcode: channel ? g?.secret : null,
      groupId: channel ? g?.id : null,
      groupName: channel ? g?.name : null,
      groupEmoji: channel ? g?.emoji : null,
      groupColor: channel ? g?.color : null,
      name: name,
      friendCode: friend ? friendQrText(validFor: friendValid) : null,
    );
  }

  /// Apply a confirmed invite. Returns a short summary for a snackbar.
  Future<String> applyInvite(
    Invite inv, {
    bool joinChannel = true,
    bool addFriend = true,
  }) async {
    final done = <String>[];
    if (joinChannel && inv.hasGroup) {
      final g = await joinGroupFromInvite(inv);
      done.add('joined ${g.label} (private group)');
    } else if (joinChannel && inv.hasChannel) {
      final ch = inv.channel!;
      await setChannel(ch);
      done.add('joined CH $ch');
    }
    if (addFriend && inv.friendCode != null) {
      final err = await addFriendFromQr(inv.friendCode!);
      done.add(err ?? 'friend added');
    }
    debugLog.add('invite', done.join(', '));
    return done.isEmpty ? 'Nothing to do' : done.join(', ');
  }

  // debug log

  /// v1.8.8: which relay is in use, into the debug log when it changes.
  String? _lastRelayLabel;

  void _logRelayRole(RelayRole? from, RelayRole? to) {
    final n = _relay.relays.length;
    String label(RelayRole r) => MultiRelayTransport.labelFor(r, count: n);
    final host = _relay.active?.serverUri?.host;
    final now = _relay.activeLabel;
    final prev = _lastRelayLabel;
    _lastRelayLabel = now;
    debugLog.add(
      'relay',
      to == null
          ? 'no relay connected${prev != null
                ? ' (was $prev)'
                : from != null
                ? ' (was ${label(from)})'
                : ''}'
          : 'using ${now ?? label(to)}${host != null ? ' ($host)' : ''}'
                '${prev != null
                    ? ', was $prev'
                    : from != null
                    ? ', was ${label(from)}'
                    : ''}',
    );
  }

  Future<void> _attachDebugLog() async {
    debugLog.secrets = () => [
      ...settings.groups.map((g) => g.secret),
      ?_mqttSecret,
    ];
    try {
      final base = await bridge.filesDir();
      final root = base != null
          ? Directory(base)
          : await getApplicationSupportDirectory();
      await debugLog.attach(Directory('${root.path}/logs'));
    } catch (_) {}
    debugLog.add('app', 'started, $channelLabel');
  }

  final Map<TransportKind, String> _lastLinkLog = {};

  void _logLinks() {
    for (final t in manager.transports) {
      final line =
          '${t.status.name}${t.statusDetail != null ? ' (${t.statusDetail})' : ''}';
      if (_lastLinkLog[t.kind] == line) continue;
      _lastLinkLog[t.kind] = line;
      debugLog.add(t.kind.name, line);
    }
  }

  /// Header lines of the debug report.
  Future<List<String>> debugHeader() async {
    String version = '?';
    try {
      final i = await PackageInfo.fromPlatform();
      version = '${i.version}+${i.buildNumber}';
    } catch (_) {}
    final d = await bridge.deviceInfo();
    final device = d == null
        ? Platform.operatingSystem
        : '${d['manufacturer']} ${d['model']}, Android ${d['release']} '
              '(SDK ${d['sdk']})';
    return [
      'Stalkie Talkie debug log',
      'Created: ${DateTime.now().toIso8601String()}',
      'App version: $version',
      'Device: $device',
      'Phone id: ${nodeId.toRadixString(16)}',
      'Channel: $channelLabel',
      'Offline power save: ${settings.offlineSaver}, battery saver: '
          '${settings.powerSaver}, stay reachable: ${settings.stayReachable}',
      'Phone network: ${phoneNet ?? '?'}, cell: ${cellStatus.name}'
          '${cellInfo != null ? ' (${cellLabel(cellInfo!)})' : ''}',
      internetStatus.text,
      'Relay: ${[for (final r in _relay.relays) '${_relay.labelOf(r)} ${r.serverUri?.host} ${r.status.name}${r.lastError != null && r.status != TransportStatus.running ? ' (${r.lastError})' : ''}'].join(', ')}',
      'Relay in use: ${relayInUse ?? 'none'}',
      'Fastest path: ${connectionSummary.text} · ${settings.connectionSpeed.name}, '
          '${manager.activity.name}, check every ${manager.probeInterval.inSeconds} s · '
          'switches ${manager.degradedEvents}, resent ${manager.resent}, '
          'urgent ${manager.urgentSends}, network changes ${manager.networkChanges}',
      'Direct links: ${_relay.direct?.debugInfo ?? 'off'}'
          '${directPeers.isNotEmpty ? ' (${directPeers.map((id) => id.toRadixString(16)).join(', ')})' : ''}',
      for (final t in manager.transports)
        'Link ${t.kind.name}: ${t.status.name}'
            '${t.statusDetail != null ? ' (${t.statusDetail})' : ''}',
      'People here: ${peers.length}, Who\'s where: '
          '$whosWhereElsewhereCount elsewhere',
      'Radio: ${radioPaired ? (radioDevice.ready ? 'connected' : 'paired, not connected') : 'none'}',
      if (lastConnectionTest != null) ...[
        'Last connection test:',
        for (final r in lastConnectionTest!) '  $r',
      ],
    ];
  }

  Future<String> debugReport() async => debugLog.report(await debugHeader());

  /// Write the report to a file and open the share sheet.
  Future<bool> shareDebugLog() async {
    final text = await debugReport();
    try {
      final tmp = await getTemporaryDirectory();
      final dir = Directory('${tmp.path}/exports');
      await dir.create(recursive: true);
      final stamp = DateTime.now()
          .toIso8601String()
          .substring(0, 19)
          .replaceAll(':', '-');
      final f = File('${dir.path}/walkie-debug-$stamp.txt');
      await f.writeAsString(text);
      return await bridge.shareFile(
        f.path,
        mime: 'text/plain',
        title: 'Stalkie Talkie debug log',
      );
    } catch (_) {
      return false;
    }
  }

  // ------------------------------------------- connection settings (v1.8.5)

  /// The phone's network: "wifi", "cell", "other", "none" (null = unknown).
  String? phoneNet;

  Future<void> refreshPhoneNet() async {
    final n = await bridge.netKind();
    final cell = CellInfo.fromMap(await bridge.cellInfo());
    if (n == phoneNet && cell == cellInfo) return;
    if (n != phoneNet) debugLog.add('net', 'phone network: ${n ?? '?'}');
    phoneNet = n;
    cellInfo = cell;
    unawaited(_syncWxRooms());
    final cs = cellStatus.name;
    if (cs != _lastCellLog) {
      _lastCellLog = cs;
      debugLog.add(
        'cell',
        '$cs${cell != null ? ' (${cellLabel(cell)}, data ${cell.dataUp ? 'up' : 'down'}'
                  '${cell.airplane ? ', airplane' : ''}${cell.dataSaver ? ', data saver' : ''})' : ''}',
      );
    }
    notifyListeners();
  }

  String? _lastCellLog;

  /// The phone's cellular side (v1.8.6), null when unknown (iOS).
  CellInfo? cellInfo;

  /// Why nobody shows up over the internet (v1.8.7).
  AloneReason get aloneReason {
    final net = internetStatus;
    String? detail;
    for (final r in _relay.relays) {
      detail ??= r.statusDetail;
    }
    return link_settings.aloneReason(
      offlineSaver: settings.offlineSaver,
      hasRelay: _relay.relays.isNotEmpty,
      internet: net.status,
      internetDetail: net.status == TransportStatus.running ? null : detail,
      cell: cellStatus,
      channelLabel: labelFor(scope),
      isPrivate: isPrivate,
    );
  }

  /// The Cell icon (v1.8.6).
  CellState get cellStatus {
    final up = _relay.relays
        .where((r) => r.status == TransportStatus.running)
        .toList();
    return cellState(
      info: cellInfo,
      relayUp: up.isNotEmpty,
      relayNet: up.isEmpty ? null : up.first.network,
      phoneNet: phoneNet,
      hasRelay: _relay.relays.isNotEmpty,
      offlineSaver: settings.offlineSaver,
    );
  }

  /// "Allow mobile data" next to the internet status.
  bool get mobileDataHint => showMobileDataHint(
    internet: internetStatus.status,
    netKind: phoneNet,
    hasRelay: _relay.relays.isNotEmpty,
    offlineSaver: settings.offlineSaver,
  );

  /// Bluetooth permission ("Nearby devices") not granted.
  Future<bool> bluetoothPermissionMissing() async {
    try {
      if (Platform.isAndroid) {
        final sdk = await androidSdk();
        // Android 11 and older: no "Nearby devices" permission.
        if (sdk != 0 && sdk < 31) return false;
        return !await Permission.bluetoothScan.isGranted ||
            !await Permission.bluetoothConnect.isGranted;
      }
      if (Platform.isIOS) return !await Permission.bluetooth.isGranted;
    } catch (_) {}
    return false;
  }

  /// Ask for the Bluetooth permission; true when granted. Permanently
  /// denied: opens App info instead.
  Future<bool> requestBluetoothPermission() async {
    try {
      final perms = Platform.isAndroid
          ? [Permission.bluetoothScan, Permission.bluetoothConnect]
          : [Permission.bluetooth];
      final r = await perms.request();
      if (r.values.every((s) => s.isGranted)) return true;
      if (r.values.any((s) => s.isPermanentlyDenied)) {
        await openPhoneSettings(PhoneSetting.appInfo);
      }
    } catch (_) {}
    return false;
  }

  /// Open a phone settings screen (Android); elsewhere this app's settings.
  Future<void> openPhoneSettings(PhoneSetting s) async {
    if (s == PhoneSetting.radioPairing) return; // in-app screen (UI)
    if (bridge.supported) {
      await bridge.openSystemSettings(s.wire);
      return;
    }
    try {
      await openAppSettings();
    } catch (_) {}
  }

  /// A LoRa radio is connected (the "Also ask over radio" option).
  bool get radioConnected => manager.radio?.status == TransportStatus.running;

  /// Pull-to-refresh: the people on our channel ([whosWhere] false) or
  /// everyone in Who's where.
  Future<RefreshResult> refreshPeople({
    bool radio = false,
    bool whosWhere = false,
  }) => peopleRefresh.refresh(
    radio: radio,
    count: whosWhere
        ? () => whosWhereTotal(whosWhereGroups)
        : () => peers.length,
  );

  /// Who's where (v1.8.2): lobby beacons in / out.
  late final WhosWhere whosWhere;

  /// The relay lobby room on every configured relay (null = none).
  static Transport Function()? _lobbyRelayFactory(List<Uri> relays) =>
      relays.isEmpty
      ? null
      : () => MultiRelayTransport(
          serverUris: relays,
          factory: (u) => RelayTransport(
            serverUri: u,
            connector: RelayConnector.platform(),
            room: LobbyBeacon.relayRoom,
          ),
        );

  /// Our lobby beacon, or null with "Show me in Who's where" off. On a
  /// private channel only the call sign (never a custom name or anything
  /// about the channel).
  LobbyBeacon? _lobbyBeacon(Duration every) {
    if (!settings.showInWhosWhere) return null;
    if (isPrivate) {
      return LobbyBeacon.private(
        callSign: settings.defaultName,
        every: every,
        battery: batteryPct,
      );
    }
    final n = channelName;
    return LobbyBeacon.public(
      name: name,
      channel: channel,
      every: every,
      channelName: n?.name,
      channelEmoji: n?.emoji,
      battery: batteryPct,
    );
  }

  /// This phone's battery 0..100 (null = unknown), shared in hellos, the
  /// radio presence hello, check-ins and lobby beacons (v1.8.3).
  int? batteryPct;

  Future<void> _refreshBattery() async {
    final ac = acPowerOnline();
    if (ac != null) await _setCharging(ac);
    final b = await bridge.batteryLevel();
    if (b == null) return;
    await _setCharging(b.charging);
    if (b.pct == batteryPct) return;
    batteryPct = b.pct;
    notifyListeners();
  }

  /// On a charger (v2.5.6, Android: plugged in / charging, Windows: AC
  /// power). Tells the Trip layer, which gates Driving mode on it.
  bool charging = false;

  Future<void> _setCharging(bool on) async {
    charging = on;
    await trip?.setPluggedIn(on);
  }

  /// Someone's last known battery: their hellos, else their latest
  /// check-in, else their lobby beacon.
  int? batteryOf(int id) {
    final p = manager.peer(id)?.battery;
    if (p != null) return p;
    final t = trip?.batteries[id]?.pct;
    if (t != null) return t;
    for (final e in whosWhere.entries) {
      if (e.id == id) return e.beacon.battery;
    }
    return null;
  }

  /// Everyone this phone can see, grouped by channel (Who's where).
  List<WhoGroup> get whosWhereGroups {
    final now = DateTime.now();
    final n = channelName;
    return buildWhosWhere(
      myId: nodeId,
      myName: name,
      myChannel: channel,
      myScope: scope,
      iAmPrivate: isPrivate,
      myChannelName: n?.name,
      myChannelEmoji: n?.emoji,
      seen: [
        for (final p in peers)
          WhoSeen(
            id: p.id,
            name: p.displayName,
            scope: p.channel,
            links: manager.liveLinksOf(p, now).toSet(),
            hops: p.meshHops,
            lastHeard: _lastHeard(p, now),
            talking: p.talking,
            info: p.info,
            feature: p.feature,
            battery: batteryOf(p.id),
          ),
      ],
      lobby: whosWhere.entries,
      friends: {for (final f in friends) f.id: f.name},
      onlineFriends: {
        for (final f in friends)
          if (friendOnline(f.id)) f.id,
      },
      knownNames: {
        for (final e in settings.channelNames.entries)
          if (!TransportManager.isPrivateScope(e.key) && !e.value.isEmpty)
            e.key: (name: e.value.name, emoji: e.value.emoji),
      },
      now: now,
    );
  }

  static Duration? _lastHeard(Peer p, DateTime now) {
    DateTime? last;
    for (final t in [...p.lastSeen.values, ?p.meshSeen]) {
      if (last == null || t.isAfter(last)) last = t;
    }
    return last == null ? null : now.difference(last);
  }

  /// People on other channels (badge on the Talk screen).
  int get whosWhereElsewhereCount => whosWhereElsewhere(whosWhereGroups);

  /// Settings > "Show me in Who's where".
  Future<void> setReadReceipts(bool on) async {
    settings.readReceipts = on;
    notifyListeners();
    await settingsStore.save(settings);
  }

  Future<void> setShowInWhosWhere(bool on) async {
    settings.showInWhosWhere = on;
    notifyListeners();
    await settingsStore.save(settings);
    await manager.sendHello();
    if (on) whosWhere.announceSoon();
  }

  /// Loads the saved id/name/channel/relay (creating a stable id on first
  /// launch) and builds the controller.
  static Future<WalkieController> load({
    SettingsStore store = const SharedPrefsSettingsStore(),
    MqttSecretStore? mqttSecrets,
  }) async {
    final s = await store.load(defaultChannel: AppConfig.defaultChannel);
    final g = s.currentGroup;
    ChannelKey? key;
    if (g != null) {
      try {
        key = await g.deriveKey();
      } catch (_) {}
      // The key could not be made: do not pretend to be in the group.
      if (key == null) s.activeGroup = null;
    }
    return WalkieController(
      settings: s,
      settingsStore: store,
      channelKey: key,
      mqttSecrets: mqttSecrets,
    );
  }

  /// Ordered relay list: the saved override (comma separated, "off" =
  /// none), or the app default when nothing / an empty string is saved.
  ///
  /// v1.8.8: a saved value that is just an old built-in default (the
  /// Render relay alone) counts as "default", so those phones get the home
  /// relay too. Any other custom list is used exactly as typed.
  static List<Uri> relayUrisFor(AppSettings s) {
    final saved = s.relayUrl?.trim() ?? '';
    final isLegacy =
        saved.isNotEmpty &&
        AppConfig.legacyDefaults.any(
          (d) => _sameUris(
            MultiRelayTransport.parseList(saved),
            MultiRelayTransport.parseList(d),
          ),
        );
    return MultiRelayTransport.parseList(
      saved.isEmpty || isLegacy ? AppConfig.relayUrl : saved,
    );
  }

  static bool _sameUris(List<Uri> a, List<Uri> b) =>
      a.length == b.length &&
      [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((x) => x);

  /// How long an incoming ring rings before it counts as missed.
  static const ringDuration = Duration(seconds: 15);

  /// Urgent rings repeat until answered, up to this long.
  static const urgentRingDuration = Duration(seconds: 60);

  final AppSettings settings;
  final SettingsStore settingsStore;

  /// Broker password. Not SharedPreferences. Tests use the memory store.
  final MqttSecretStore mqttSecrets;

  /// Held only so the debug log can blank it. Never written to the log.
  String? _mqttSecret;
  Timer? _mqttFlush;

  /// Last one-shot broker check. Null until the user taps Check now.
  BrokerProbe? mqttProbe;
  final int nodeId;
  late String name;
  late final TransportManager manager;
  late final Ringer ringer;
  Messenger? messenger;

  /// Trip tab (map, SOS, check-ins, pins, trails, base camp, weather);
  /// null until [start] has set it up.
  TripController? trip;
  final MultiRelayTransport _relay;
  WifiDirectTransport? _wifiDirect;

  /// Paired Meshtastic LoRa radio (v1.7.0) and the transport using it.
  final MeshtasticRadio radioDevice = MeshtasticRadio();

  /// v2.6.9: the radio link shared with other programs on this PC.
  final RadioShareHub radioShare = RadioShareHub();
  late final LoraTransport loraTransport = LoraTransport(radio: radioDevice);

  /// Codec 2 (native), null when the library is missing: then voice
  /// messages do not go over the radio (texts, locations and rings do).
  final Codec2Lib? _codec2 = Codec2Lib.load();
  bool get radioVoiceSupported => _codec2 != null;
  RadioClipCodec? get _radioCodec {
    final lib = _codec2;
    return lib == null ? null : RadioClipCodec(() => Codec2FrameCodec(lib));
  }

  /// Android only; null on iPhone.
  bool get wifiDirectSupported => _wifiDirect != null;
  final AudioEngine _audio = AudioEngine();
  final BackgroundBridge bridge = BackgroundBridge();
  final List<StreamSubscription<dynamic>> _subs = [];
  final List<Timer> _timers = [];
  AppLifecycleListener? _lifecycle;
  int _micOrphanTicks = 0;

  /// Big talk button: reply privately for 30 s after a friend's private
  /// talk / voice message (see [PrivateReply]).
  final privateReply = PrivateReply();
  late final _mainTalk = MainTalkRouter(
    reply: privateReply,
    talkPrivate: (id, down) async {
      await talkToFriend(id, down);
      return !down || privateTalkTo == id;
    },
    talkChannel: pushToTalk,
    privateTalkTo: () => privateTalkTo,
  );

  /// The big talk button (and talk keys): private reply or channel.
  Future<void> mainTalk(bool down) => _mainTalk.talk(down);

  /// Friend the big button replies to right now (null = the channel).
  int? get replyTarget {
    // Still talking privately from the big button after the window ran out.
    final p = privateTalkTo;
    if (transmitting && p != null && p == privateReply.lastId) return p;
    final t = privateReply.target;
    return t != null && friendLinks.isFriend(t) ? t : null;
  }

  void talkToChannelInstead() {
    privateReply.dismiss();
    notifyListeners();
  }

  /// People on this channel who hear the big button (not counting you).
  int get channelListeners => peers.where((p) => p.channel == scope).length;

  /// Which live audio may play (see [LiveAudioGate]).
  final liveGate = LiveAudioGate();

  /// What triggered each playback (Settings > Details).
  final playbackLog = PlaybackLog();
  DateTime? _lastLiveAt;
  bool _liveShown = false;

  /// Something played in the last 2 s (talk keys are ignored then).
  bool get _playedRecently {
    if (playingKey != null || playingTake != null || _audio.playingClip) {
      return true;
    }
    final t = _lastLiveAt;
    return t != null &&
        DateTime.now().difference(t) < const Duration(seconds: 2);
  }

  /// Live talk played in the last second (the Stop banner shows).
  bool get liveActive {
    final t = _lastLiveAt;
    return t != null &&
        DateTime.now().difference(t) < const Duration(milliseconds: 1000);
  }

  List<Peer> peers = const [];

  // ------------------------------------------- private security (v1.9.4)

  /// This phone's one-to-one key (made at app start, announced as `kx`).
  PeerBox? peerBox;

  /// Unknown listeners from the relays' room rosters.
  final ListenerWatch listenerWatch = ListenerWatch();

  /// Sockets in this channel's relay room that never showed up (relay
  /// 1.4.0+). Shown as "Unknown listener" on private channels.
  int hiddenListeners = 0;

  /// The relays send rosters (relay 1.4.0+), so [hiddenListeners] means
  /// something.
  bool get listenerCheckOn => listenerWatch.supported(DateTime.now());

  /// No join alerts until then (just switched channel / started: everyone
  /// already there would "join").
  DateTime _joinQuietUntil = DateTime.now();
  final Map<int, DateTime> _joinAlerted = {};

  /// The last join alert ("Bob joined CH 3"), for the UI.
  ({String text, DateTime at})? lastJoinAlert;

  bool transmitting = false;
  String? error;

  /// The same problem in plain words with its fix button and Details
  /// (v2.6.3); [error] is its one-sentence message.
  FriendlyError? errorInfo;
  bool started = false;
  bool _starting = false;

  /// App on screen (not just running in the background).
  bool foreground = false;
  bool _wasVisible = false;

  /// Rings currently ringing on this phone.
  final List<IncomingRing> activeRings = [];
  final Map<(int, int), Timer> _ringTimers = {};

  Recording? recording;
  Timer? _recordLimit;

  /// Inbox key of the message playing now.
  String? playingKey;

  /// Replay missed talk (see [TalkHistory]).
  TalkHistory? history;

  /// Transmission being replayed now, and where it is (ms).
  TalkTake? playingTake;
  int playingPosMs = 0;

  /// 1, 1.5 or 2.
  double playbackSpeed = 1;

  /// "Play all missed" is running.
  bool playingAll = false;
  final Map<int, int> _resumeAt = {};
  int _replayToken = 0;
  DateTime _lastPosNotify = DateTime(0);

  /// Talking started by a tap (toggle mode / headset / notification):
  /// stops on the next tap, or after [toggleTalkLimit].
  bool talkLatched = false;
  static const toggleTalkLimit = Duration(minutes: 2);
  Timer? _talkLimit;

  Set<int> _talkingPrev = {};
  String _serviceText = '';
  bool serviceRunning = false;

  final _notices = StreamController<String>.broadcast();
  final _uiRequests = StreamController<String>.broadcast();

  /// Short messages for a snackbar ("Delivered to Bandit").
  Stream<String> get notices => _notices.stream;

  /// Navigation requests from notifications: 'inbox', 'friend:ID', and
  /// (v2.4.0) 'messages:FILTER:KEY' (FILTER is here, direct or all, KEY the
  /// voice message to scroll to).
  Stream<String> get uiRequests => _uiRequests.stream;

  int get channel => manager.channel;

  /// Channel number, or a private-channel scope; see [TransportManager.scope].
  int get scope => manager.scope;

  /// Current place is a private group (encrypted, secret protected).
  bool get isPrivate => manager.isPrivate;

  /// The private group we are in, or null on an open channel.
  PrivateGroup? get currentGroup => isPrivate ? settings.currentGroup : null;

  /// "CH 3" on an open channel, "Family (private group)" in a group.
  String get channelLabel {
    final g = currentGroup;
    if (!isPrivate) return 'CH $channel';
    if (g == null) return 'a private group';
    final l = g.label;
    return l.toLowerCase().contains('group') ? l : '$l (private group)';
  }

  /// Group with this frame [scope] (known once its key was made).
  PrivateGroup? groupForScope(int scope) {
    for (final g in settings.groups) {
      if (g.scope == scope) return g;
    }
    return null;
  }

  /// Label for a scope stored with a ring / message.
  String labelFor(int scope) {
    if (scope == friendScope) return 'Direct chat';
    if (!TransportManager.isPrivateScope(scope)) return 'CH $scope';
    if (scope == this.scope) return channelLabel;
    final g = groupForScope(scope);
    return g == null ? 'a private group' : g.label;
  }

  /// Channel number to show / switch to for [scope]: 0 for a private
  /// group (a group has no channel number).
  int displayChannel(int scope) =>
      TransportManager.isPrivateScope(scope) ? 0 : scope;

  /// True while a passcode key is being derived (takes ~1 s).
  bool switchingChannel = false;
  final Map<String, ChannelKey> _keys = {};
  int _channelToken = 0;
  List<Uri> get relayUris => _relay.serverUris;

  /// One line for the UI: "Internet: connected via mobile data", ...
  ({TransportStatus status, String text}) get internetStatus => _relay.summary;

  /// "Home relay" / "Backup relay" in use (null = none connected).
  String? get relayInUse => _relay.activeLabel;

  /// Phones reached over a direct internet link right now (v1.8.9).
  Set<int> get directPeers => _relay.direct?.upPeers ?? const {};

  /// "Direct" when [p] is reached over a direct internet link.
  String? pathOf(Peer p) => manager.pathOf(p);

  /// What the Settings field shows: the saved override, or empty (= default).
  String get relayOverride => settings.relayUrl?.trim() ?? '';
  List<Transport> get transports => manager.transports;
  int get playbackDropped => _audio.playbackDropped;
  List<InboxEntry> get inbox {
    final a = messenger?.inbox.entries ?? const <InboxEntry>[];
    final b = friendMessenger?.inbox.entries ?? const <InboxEntry>[];
    if (b.isEmpty) return a;
    return [...a, ...b]..sort((x, y) => y.receivedAt.compareTo(x.receivedAt));
  }

  int get unplayedMessages =>
      (messenger?.inbox.unplayed ?? 0) + (friendMessenger?.inbox.unplayed ?? 0);
  List<OutgoingStatus> get outgoing => [
    ...?messenger?.outgoing,
    ...?friendMessenger?.outgoing,
  ];
  List<OutboxEntry> get waitingForAnyone =>
      messenger?.waitingForAnyone ?? const [];

  Messenger? _messengerFor(InboxEntry e) =>
      e.channel == friendScope ? friendMessenger : messenger;

  int? get talkingPeer {
    for (final p in peers) {
      if (p.talking && p.channel == scope) return p.id;
    }
    return null;
  }

  String nameOf(int peerId) {
    if (sampleSpeedOn && peerId == sampleSpeedFriendId) {
      return sampleSpeedFriendName;
    }
    if (sampleWeatherOn && peerId == sampleFriendId) return 'Casey (sample)';
    return manager.peer(peerId)?.displayName ??
        friendLinks.friend(peerId)?.name ??
        callSignFor(peerId);
  }

  Future<void> start() async {
    if (started || _starting) return;
    _starting = true;
    try {
      await _start();
      started = true;
    } finally {
      _starting = false;
    }
    unawaited(_learnGroupScopes());
  }

  /// Once, for groups converted from "CH n + passcode" (or never opened):
  /// make the key to learn the group's frame scope and the name this phone
  /// already had for it, so the list shows real names. One background
  /// derivation per such group, never repeated (the scope is saved).
  Future<void> _learnGroupScopes() async {
    var changed = false;
    for (final g in List.of(settings.groups)) {
      if (g.scope != null || g.invited) continue;
      try {
        var key = _keys[g.keyId];
        if (key == null) {
          key = await g.deriveKey();
          _keys[g.keyId] = key;
        }
        g.scope = TransportManager.scopeFor(settings.channel, key);
        _learnGroupName(g);
        changed = true;
      } catch (_) {}
    }
    if (changed) {
      await settingsStore.save(settings);
      notifyListeners();
    }
  }

  Future<void> _start() async {
    await _attachDebugLog();
    await bridge.init();
    _subs.add(bridge.actions.listen(_onAction));
    _lifecycle = AppLifecycleListener(onStateChange: _onLifecycle);
    final st = WidgetsBinding.instance.lifecycleState;
    foreground = st == AppLifecycleState.resumed;
    _wasVisible = foreground;

    await _requestPermissions();
    _audio.setVolumes(settings.peerVolumes);
    try {
      await _audio.init();
    } catch (e) {
      _setError(friendlyCause(ErrorCause.audioFailed, error: e));
    }
    _subs.add(manager.peerChanges.listen(_onPeers));
    _subs.add(_relay.rosters.listen(_onRoster));
    _joinQuietUntil = DateTime.now().add(const Duration(seconds: 8));
    _subs.add(
      manager.transportChanges.listen((_) {
        _logLinks();
        notifyListeners();
      }),
    );
    _subs.add(
      manager.audio.listen((a) {
        final live = !transmitting && recording == null;
        final who = '${nameOf(a.peerId)} #${a.peerId}';
        final via = a.transport?.name ?? '?';
        final talking = manager.peer(a.peerId)?.talking ?? false;
        final why = liveGate.admit(a.peerId, a.opus, talking: talking);
        if (why != null) {
          // A mic left on (older app), a repeat, or stopped by the user:
          // not played and not kept for "Missed" either.
          playbackLog.stream(
            'ch${a.peerId}',
            'live-blocked',
            '$who via $via: $why',
          );
          return;
        }
        final auto = settings.autoPlay;
        history?.addPacket(
          scope: scope,
          sender: a.peerId,
          name: nameOf(a.peerId),
          opus: a.opus,
          heard: live && foreground && auto && !silenced,
          hops: a.hops,
        );
        if (!live) return;
        if (silenced) {
          playbackLog.stream(
            'ch${a.peerId}',
            'live-held',
            '$who: ${quietStatus ?? 'muted'}, saved in Missed',
          );
          return;
        }
        if (!auto) {
          playbackLog.stream(
            'ch${a.peerId}',
            'live-held',
            '$who: auto-play off, saved in Missed',
          );
          return;
        }
        if (isMuted(a.peerId)) return;
        if (announcementMode && a.peerId != adminId) return;
        playbackLog.stream(
          'ch${a.peerId}',
          'live',
          '$who via $via${talking ? '' : ' (talk end / start pending)'}',
        );
        final wasLive = liveActive;
        _lastLiveAt = DateTime.now();
        if (!wasLive) notifyListeners();
        if (_audio.playingClip) {
          _stopReplay();
          _audio.stopClip();
          playingKey = null;
        }
        _audio.play(a.peerId, a.seq, a.opus);
      }),
    );
    await manager.setPowerSaver(settings.powerSaver);
    await manager.setOfflineSaver(settings.offlineSaver);
    // v1.9.8: connection speed plan and network-change reconnects.
    manager.setSpeed(settings.connectionSpeed);
    // v2.0.0: idle (background, nothing for a minute) slows friend
    // presence; busy again restores it at once.
    manager.onIdleChanged = (idle) => friendLinks.setIdle(idle);
    manager.setActivity(
      foreground ? ProbeActivity.foreground : ProbeActivity.idle,
    );
    await manager.start();
    _subs.add(
      networkChanges.listen((net) {
        if (settings.offlineSaver) return;
        debugLog.add('net', 'network changed ($net): reconnecting now');
        unawaited(manager.onNetworkChanged());
      }),
    );
    _subs.add(manager.lobby.listen(whosWhere.onLobby));
    _subs.add(manager.probes.listen(whosWhere.onProbe));
    await whosWhere.setForeground(foreground);
    await whosWhere.setPlan(powerPlan);
    unawaited(whosWhere.start());
    _timers.add(
      Timer.periodic(const Duration(seconds: 1), (_) => whosWhere.tick()),
    );
    if (bridge.supported) {
      unawaited(refreshPhoneNet());
      // v2.0.0: every 5 s on screen, every 30 s in the background (it
      // only feeds the status text; the network callback handles changes).
      var netTicks = 0;
      _timers.add(
        Timer.periodic(const Duration(seconds: 5), (_) {
          if (!foreground && ++netTicks % 6 != 0) return;
          unawaited(refreshPhoneNet());
        }),
      );
    }
    _subs.add(radioDevice.changes.listen((_) => notifyListeners()));
    if (_radiosMigrated) unawaited(settingsStore.save(settings));
    radioDevice.start();
    _subs.add(radioShare.changes.listen((_) => notifyListeners()));
    if (settings.radioShareLocal && PlatformCaps.desktop) {
      unawaited(radioShare.start(settings.radioSharePort));
    }
    _subs.add(
      manager.controls.listen((c) {
        switch (c.message.kind) {
          case ControlKind.friendReq:
          case ControlKind.friendAcc:
          case ControlKind.friendDec:
            unawaited(_onFriendControl(c));
          case ControlKind.rekey:
          case ControlKind.rekeyAck:
            unawaited(_onRekey(c));
          default:
        }
      }),
    );

    // Friends: presence, private talk.
    friendLinks.setPowerSaver(settings.powerSaver);
    friendLinks.setOfflineSaver(settings.offlineSaver);
    friendLinks.start();
    _subs.add(friendLinks.changes.listen((_) => notifyListeners()));
    _subs.add(friendLinks.inbound.listen(_onFriendFrame));
    _subs.add(friendLinks.paired.listen((e) => unawaited(_onPaired(e))));

    // Chats.
    try {
      final c = ChatStore(
        FileMessageStorage(
          Directory('${(await _messageDir()).parent.path}/chat'),
        ),
      );
      await c.load();
      chats = c;
      _subs.add(c.changes.listen((_) => notifyListeners()));
    } catch (_) {}

    // Replay missed talk.
    try {
      final h = TalkHistory(
        storage: FileMessageStorage(
          Directory('${(await _messageDir()).parent.path}/history'),
        ),
      );
      await h.load();
      history = h;
      _subs.add(h.changes.listen((_) => notifyListeners()));
      _timers.add(Timer.periodic(const Duration(seconds: 1), (_) => h.tick()));
      unawaited(_refreshBattery());
      _timers.add(
        Timer.periodic(
          const Duration(minutes: 2),
          (_) => unawaited(_refreshBattery()),
        ),
      );
    } catch (_) {}

    // Voice messages.
    try {
      final m = Messenger(
        link: ManagerMessengerLink(manager),
        storage: FileMessageStorage(await _messageDir()),
      );
      m.radioClipToVoice = _radioClipToVoice;
      await m.start();
      messenger = m;
      _wireMessenger(m, friend: false);
    } catch (e) {
      _setError(friendlyCause(ErrorCause.voiceMessagesFailed, error: e));
    }
    try {
      final m = Messenger(
        link: FriendMessengerLink(friendLinks, friendScope),
        storage: FileMessageStorage(
          Directory('${(await _messageDir()).parent.path}/friendmsg'),
        ),
      );
      // Friend voice messages over the radio arrive as Codec 2 (v1.8.3).
      m.radioClipToVoice = _radioClipToVoice;
      await m.start();
      friendMessenger = m;
      _wireMessenger(m, friend: true);
    } catch (_) {}
    await _migrate152();

    // Rings / beeps.
    ringer.start();
    _subs.add(ringer.incoming.listen(_onIncomingRing));
    _subs.add(ringer.changes.listen((_) => notifyListeners()));
    _timers.add(
      Timer.periodic(const Duration(milliseconds: 500), (_) => ringer.tick()),
    );
    _timers.add(
      Timer.periodic(const Duration(seconds: 5), (_) {
        _updateServiceText();
        // Quiet hours start / end, a timed mute runs out.
        final q = quietStatus;
        if (q != _lastQuietStatus) {
          _lastQuietStatus = q;
          debugLog.add('quiet', q ?? 'sound back on');
          notifyListeners();
        }
      }),
    );
    // Safety net: the mic must never stay on while we are not talking or
    // recording (see MicGate for the v1.5.0 bug this guards against).
    _timers.add(
      Timer.periodic(const Duration(seconds: 1), (_) {
        if (_liveShown != liveActive) {
          _liveShown = liveActive;
          notifyListeners();
        }
        if (_audio.isTransmitting && !transmitting && recording == null) {
          if (++_micOrphanTicks >= 2) {
            _micOrphanTicks = 0;
            unawaited(_audio.forceStopTransmit());
          }
        } else {
          _micOrphanTicks = 0;
        }
      }),
    );

    // Trip tab.
    try {
      var ver = '1.8';
      try {
        ver = (await PackageInfo.fromPlatform()).version;
      } catch (_) {}
      final t = TripController(
        host: _WalkieTripHost(this),
        settings: settings.trip,
        dir: Directory('${(await _messageDir()).parent.path}/trip'),
        userAgent:
            'WalkieTalkie/$ver (+https://github.com/Brionwickstrom/walkie-talkie)',
      );
      t.battery = () => batteryPct;
      await t.start();
      await t.setOfflineSaver(settings.offlineSaver);
      trip = t;
      _bindRangeLog();
      _feedRadioGps();
      _feedTripHomeFence();
      syncFenceExclusions();
      // v2.5.6: Driving mode follows plug / unplug (event driven).
      await t.setPluggedIn(charging);
      unawaited(bridge.watchPower());
    } catch (e) {
      debugPrint('trip: $e');
    }

    await _startWeatherAlerts();
    await _installSampleWeather();
    _installSampleSpeed();
    await applyBackgroundSettings();
    await _applyPttConfig();
    notifyListeners();
  }

  void _wireMessenger(Messenger m, {required bool friend}) {
    m.alreadyHaveChat = (s, id) => chats?.contains(s, id) ?? false;
    _subs.add(m.received.listen(_onVoiceMessage));
    _subs.add(
      m.read.listen((r) async {
        final (id, peer) = r;
        final store = chats;
        if (store != null && await store.markSeen(nodeId, id, peer)) return;
        // Not a chat: one of our voice messages was listened to.
        _notice(
          '${friend ? friendName(peer) : nameOf(peer)} listened to your '
          'voice message',
        );
      }),
    );
    _subs.add(m.chats.listen((a) => unawaited(_onChat(a, friend: friend))));
    _subs.add(
      m.delivered.listen((d) {
        if (d.$1.isChat) {
          unawaited(
            chats?.markDelivered(
              nodeId,
              d.$1.msgId,
              d.$2,
              viaRadio: m.deliveredOverRadio(d.$1.msgId, d.$2),
            ),
          );
        } else {
          _notice(
            'Voice message delivered to '
            '${friend ? friendName(d.$2) : nameOf(d.$2)}',
          );
        }
      }),
    );
    _subs.add(m.changes.listen((_) => notifyListeners()));
  }

  Future<Directory> _messageDir() async {
    final base = await bridge.filesDir();
    final root = base != null
        ? Directory(base)
        : await getApplicationSupportDirectory();
    return Directory('${root.path}/voice');
  }

  Future<void> _requestPermissions({bool force = false}) async {
    // First run: the setup wizard explains and asks (v1.8.7).
    if (permissionsBySetup && !force) return;
    final perms = <Permission>[Permission.microphone];
    if (Platform.isAndroid) {
      perms.addAll([
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        Permission.bluetoothAdvertise,
        Permission.locationWhenInUse, // needed for BLE scan on Android <= 11
        Permission.nearbyWifiDevices,
        Permission.notification, // rings / voice messages (Android 13+)
      ]);
    } else if (Platform.isIOS) {
      perms.addAll([Permission.bluetooth, Permission.notification]);
    }
    try {
      final missing = <Permission>[];
      for (final p in perms) {
        if (!await p.isGranted) missing.add(p);
      }
      // Without an Activity (started after a reboot) this throws; the
      // permissions were granted earlier, so that is fine.
      if (missing.isNotEmpty) await missing.request();
    } catch (_) {}
  }

  // ---------------------------------------------------------------- background

  /// Start / stop the "listening" foreground service to match settings.
  Future<void> applyBackgroundSettings() async {
    await bridge.setBootStart(settings.stayReachable && settings.startOnBoot);
    if (settings.stayReachable) {
      _serviceText = '';
      serviceRunning = await bridge.startService(
        title: _serviceTitle,
        text: _serviceBody,
        // Claim the mic while on screen so talking from the notification,
        // a headset or volume-down also works in the background.
        mic: foreground,
        talk: settings.notificationTalk,
        talking: transmitting,
      );
      _serviceText = '$_serviceTitle|$_serviceBody|$transmitting';
      if (!serviceRunning) {
        debugLog.add('service', 'listening service did not start');
      }
    } else {
      await bridge.stopService();
      serviceRunning = false;
    }
    notifyListeners();
  }

  /// Lock-screen text: a group's name stays inside the app.
  String get _serviceWhere => isPrivate ? 'a private group' : channelLabel;

  String get _serviceTitle {
    final q = quietStatus;
    return q != null
        ? '\u{1F507} $q · $_serviceWhere'
        : 'Stalkie Talkie is listening on $_serviceWhere';
  }

  String get _serviceBody {
    if (silenced) {
      return 'Talk, rings and voice messages are saved for later. '
          'Tap to open.';
    }
    final n = peers.length;
    return n == 0
        ? 'Rings and voice messages still come through. Tap to open.'
        : '$n ${n == 1 ? 'phone' : 'phones'} in range. Tap to open.';
  }

  void _updateServiceText() {
    if (!settings.stayReachable) return;
    final t = '$_serviceTitle|$_serviceBody|$transmitting';
    if (t == _serviceText) return;
    _serviceText = t;
    bridge.updateService(
      title: _serviceTitle,
      text: _serviceBody,
      talk: settings.notificationTalk,
      talking: transmitting,
    );
  }

  Future<void> setStayReachable(bool on) async {
    settings.stayReachable = on;
    await settingsStore.save(settings);
    await applyBackgroundSettings();
  }

  Future<void> setStartOnBoot(bool on) async {
    settings.startOnBoot = on;
    await settingsStore.save(settings);
    await bridge.setBootStart(settings.stayReachable && on);
    notifyListeners();
  }

  Future<void> markBatteryPromptShown() async {
    settings.batteryPromptShown = true;
    await settingsStore.save(settings);
  }

  void _onLifecycle(AppLifecycleState s) {
    final wasForeground = foreground;
    foreground = s == AppLifecycleState.resumed;
    if (foreground != wasForeground) {
      debugLog.add('app', foreground ? 'on screen' : 'background (${s.name})');
    }
    unawaited(whosWhere.setForeground(foreground));
    manager.setActivity(
      foreground ? ProbeActivity.foreground : ProbeActivity.idle,
    );
    // v2.0.0: the Trip tab's fast GPS and compass only run on screen.
    trip?.setAppForeground(foreground);
    if (foreground && !wasForeground && bridge.supported) {
      unawaited(refreshPhoneNet());
    }
    if (foreground && !wasForeground) {
      unawaited(_resumeWeatherAlerts());
    }
    if (s != AppLifecycleState.detached) _wasVisible = true;
    if (foreground && !wasForeground) {
      for (final id in _talkingPrev) {
        bridge.cancelTalking(id);
      }
      if (settings.stayReachable) unawaited(applyBackgroundSettings());
      unawaited(_applyPttConfig());
      // v1.8.8: warm the relay before the next push-to-talk: reconnect
      // what is down (home first), ping what is up.
      if (!settings.offlineSaver) unawaited(_relay.wake());
    }
    if (s == AppLifecycleState.detached) {
      // App swiped away / closed: nothing may keep playing or talking.
      unawaited(stopAllAudio());
    }
    if (s == AppLifecycleState.detached &&
        _wasVisible &&
        !settings.stayReachable &&
        Platform.isAndroid) {
      // Closed with "stay reachable" off: stop everything like before.
      _shutdown();
    }
    notifyListeners();
  }

  Future<void> _shutdown() async {
    await bridge.stopService();
    try {
      await manager.stop();
    } catch (_) {}
    exit(0);
  }

  /// Run a notification action as if it came from the phone (tests).
  @visibleForTesting
  Future<void> debugAction(Map<String, Object?> a) => _onAction(a);

  Future<void> _onAction(Map<String, Object?> a) async {
    int n(String k) => (a[k] as num?)?.toInt() ?? 0;
    switch (a['type']) {
      case 'stopAudio':
        await stopAllAudio();
      case 'stop':
        await stopAllAudio();
        serviceRunning = false;
        if (!foreground) {
          // Stop from the notification with the app closed: quit fully so
          // the phone really stops listening until the app is opened.
          await _shutdown();
        }
        _notice('Background listening is off until you reopen the app.');
        notifyListeners();
      case 'answer':
        final r = ringer.incomingById(n('from'), n('id'));
        if (r != null) {
          await answerRing(r);
        } else if (n('channel') > 0 &&
            n('channel') <= 0xFFFF &&
            n('channel') != channel) {
          await setChannel(n('channel'));
        }
      case 'dismiss':
        final r = ringer.incomingById(n('from'), n('id'));
        if (r != null) await dismissRing(r);
      case 'play':
        final key = a['key'] as String? ?? '';
        final e =
            messenger?.inbox.byKey(key) ?? friendMessenger?.inbox.byKey(key);
        if (e != null) await playMessage(e, trigger: 'notification');
      case 'openInbox':
        // v2.4.0: every voice message notification opens Messages on the
        // right list, scrolled to that message.
        final k = a['key'] as String? ?? '';
        final fe = friendMessenger?.inbox.byKey(k);
        final me = messenger?.inbox.byKey(k);
        final f = fe != null
            ? 'direct'
            : (me != null && me.channel == scope ? 'here' : 'all');
        _uiRequests.add('messages:$f:$k');
      case 'openFriend':
        final id = n('friend');
        if (friendLinks.isFriend(id)) _uiRequests.add('friend:$id');
      case 'hwKey':
        await onHardwareKey(a['src'] as String? ?? '', a['down'] == true);
      case 'loc':
        final lat = a['lat'], lng = a['lng'];
        if (lat is num && lng is num) {
          final t = (a['t'] as num?)?.toInt();
          trip?.onFix(
            Fix(
              GeoPoint(lat.toDouble(), lng.toDouble()),
              t == null || t <= 0
                  ? DateTime.now()
                  : DateTime.fromMillisecondsSinceEpoch(t),
              accuracyM: (a['acc'] as num?)?.toDouble(),
              speedMps: (a['spd'] as num?)?.toDouble(),
              altM: (a['alt'] as num?)?.toDouble(),
              bearingDeg: (a['brg'] as num?)?.toDouble(),
            ),
          );
        }
      case 'power':
        // v2.5.6: plugged in / unplugged. Driving mode follows it at once.
        await _setCharging(a['chg'] == true);
      case 'sosOpen':
        _uiRequests.add('sos');
      case 'wxOpen':
        _uiRequests.add('alerts');
      case 'joinLink':
        // walkietalkie://join?... opened (v1.8.7): confirm in the UI.
        final url = a['url'];
        if (url is String) _uiRequests.add('join:$url');
      case 'importFile':
        // A trail / map file opened with the app: import on the Trip tab.
        final path = a['path'] as String? ?? '';
        if (path.isNotEmpty && trip != null) {
          _uiRequests.add(
            'import:${jsonEncode({'path': path, 'name': a['name'] ?? ''})}',
          );
        }
      case 'importFailed':
        noticeFriendly(
          FriendlyError(
            'Could not open ${a['name'] ?? 'the file'}, so nothing was '
            'imported. It may not be a trail or map file.',
            details: detailsOf(a['error']),
          ),
        );
    }
  }

  // ------------------------------------------------------ hardware talk keys

  bool _hwStarted = false;
  DateTime? _hwDownAt;

  /// A hardware talk button: volume-down ('vol'), headset play/pause
  /// ('headset') or the notification's Talk button ('notif', taps only).
  /// Holding talks while held; a quick tap latches talking on (always for
  /// headsets and the notification, for volume-down only in toggle mode)
  /// and the next tap stops it.
  Future<void> onHardwareKey(String src, bool down) async {
    // Bluetooth devices / car kits send play-pause by themselves when audio
    // starts or stops; while (or right after) something plays, a talk key
    // must not start talking, or the mic would send the speaker back out.
    if (!transmitting && (down || src == 'notif') && _playedRecently) {
      playbackLog.add('hw-key-ignored', '$src: audio was playing');
      return;
    }
    if (src == 'notif') {
      await _hwTalk(!transmitting, latched: true);
      return;
    }
    if (down) {
      if (transmitting) {
        _hwStarted = false;
        await pushToTalk(false);
        return;
      }
      _hwStarted = true;
      _hwDownAt = DateTime.now();
      await _hwTalk(true, latched: false);
      return;
    }
    if (!_hwStarted) return;
    _hwStarted = false;
    final held =
        DateTime.now().difference(_hwDownAt ?? DateTime.now()) >=
        const Duration(milliseconds: 500);
    final tapLatches = src == 'headset' || settings.toggleTalk;
    if (held || !tapLatches) {
      await pushToTalk(false);
    } else {
      _latch();
    }
  }

  Future<void> _hwTalk(bool on, {required bool latched}) async {
    if (on && !foreground && !await bridge.micInBackground()) {
      await bridge.showInfo(
        nid: 77,
        title: 'Open Stalkie Talkie once to talk from here',
        text:
            'Android only lets the app use the mic in the background after '
            'it was opened with "Stay reachable" on.',
      );
      return;
    }
    await mainTalk(on);
    if (on && latched) _latch();
  }

  void _latch() {
    if (!transmitting) return;
    talkLatched = true;
    _talkLimit?.cancel();
    _talkLimit = Timer(toggleTalkLimit, () {
      if (talkLatched) {
        pushToTalk(false);
        _notice('Stopped talking after 2 minutes.');
      }
    });
    notifyListeners();
  }

  /// Toggle mode: tap to start, tap to stop.
  Future<void> toggleTalk() async {
    if (transmitting) {
      await mainTalk(false);
    } else {
      await mainTalk(true);
      _latch();
    }
  }

  Future<void> _applyPttConfig() => bridge.setPttConfig(
    volume: settings.volumeKeyPtt,
    headset: settings.headsetPtt,
  );

  Future<void> setVolumeKeyPtt(bool on) async {
    settings.volumeKeyPtt = on;
    await _saveAndApplyPtt();
  }

  Future<void> setHeadsetPtt(bool on) async {
    settings.headsetPtt = on;
    await _saveAndApplyPtt();
  }

  Future<void> setAutoPlay(bool on) async {
    settings.autoPlay = on;
    if (!on) await stopAllAudio();
    playbackLog.add('setting', 'Auto-play incoming talk ${on ? 'on' : 'off'}');
    notifyListeners();
    await settingsStore.save(settings);
  }

  // ------------------------------------------------ mute / quiet hours

  QuietHours get quiet => settings.quiet;

  /// Mute or quiet hours: incoming talk is kept in Missed, rings, beeps,
  /// join tones and notification sounds stay quiet (v1.9.5).
  bool get silenced => quiet.silenced;
  String? _lastQuietStatus;

  /// "Muted", "Quiet hours until 7:00", or null.
  String? get quietStatus => quiet.statusText(quietClock);

  static String quietClock(DateTime t) {
    final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
    return '$h:${t.minute.toString().padLeft(2, '0')} '
        '${t.hour < 12 ? 'AM' : 'PM'}';
  }

  /// Mute until turned off (v1.9.7: no time limit).
  Future<void> mute() async {
    quiet.mute();
    _lastQuietStatus = quietStatus;
    debugLog.add('quiet', _lastQuietStatus ?? 'muted');
    // Whatever live talk is still in the speaker stops now.
    unawaited(_audio.flushSpeaker().catchError((_) {}));
    notifyListeners();
    _updateServiceText();
    await settingsStore.save(settings);
  }

  Future<void> unmute() async {
    quiet.unmute();
    _lastQuietStatus = quietStatus;
    debugLog.add('quiet', 'unmuted');
    notifyListeners();
    _updateServiceText();
    await settingsStore.save(settings);
  }

  Future<void> saveQuietHours() async {
    _lastQuietStatus = quietStatus;
    notifyListeners();
    _updateServiceText();
    await settingsStore.save(settings);
  }

  Future<void> setLetUrgentThrough(bool on) async {
    quiet.letUrgentThrough = on;
    await saveQuietHours();
  }

  bool alwaysAllowed(int id) => quiet.alwaysAllow.contains(id);

  Future<void> setAlwaysAllow(int id, bool on) async {
    if (on) {
      quiet.alwaysAllow.add(id);
    } else {
      quiet.alwaysAllow.remove(id);
    }
    await saveQuietHours();
  }

  // ------------------------------------------------ LoRa gateways (v1.9.5)

  /// Gateways in this channel's relay room (Home gateway, phones sharing
  /// their radio).
  List<GatewayInfo> get gateways => manager.gateways;

  // ------------------------------------------ Desktop USB sharing (v2.6.9)

  /// Port 4403 is taken (and so on): the plain message and its fix.
  FriendlyError? get radioShareError =>
      settings.radioShareLocal ? radioShareProblem(radioShare, settings) : null;

  /// Free port suggested by "Use a free port", found when the port is
  /// taken.
  int? radioShareFreePort;

  /// "Share radio with other programs on this PC". Returns false when it
  /// could not start (see [radioShareError]).
  Future<bool> setRadioShareLocal(bool on) async {
    settings.radioShareLocal = on;
    var ok = true;
    if (on) {
      ok = await radioShare.start(settings.radioSharePort);
      radioShareFreePort = ok
          ? null
          : await RadioShareHub.freePortAfter(settings.radioSharePort);
    } else {
      await radioShare.stop();
      radioShare.problem = null;
      radioShareFreePort = null;
    }
    notifyListeners();
    await settingsStore.save(settings);
    return ok;
  }

  /// Another port (1024-65535); restarts sharing when it is on.
  Future<bool> setRadioSharePort(int port) async {
    if (port < 1024 || port > 65535) return false;
    settings.radioSharePort = port;
    await settingsStore.save(settings);
    if (settings.radioShareLocal) return setRadioShareLocal(true);
    notifyListeners();
    return true;
  }

  /// Other programs may change the radio's settings too ([full]) or not.
  Future<void> setRadioShareFull(bool full) async {
    settings.radioShareFull = full;
    radioShare.access = full
        ? RadioShareAccess.full
        : RadioShareAccess.readOnly;
    debugLog.add(
      'share',
      full ? 'other programs: full access' : 'other programs: read-only',
    );
    notifyListeners();
    await settingsStore.save(settings);
  }

  Future<void> setShareRadio(bool on) async {
    settings.shareRadio = on;
    manager.shareRadio = on;
    notifyListeners();
    await settingsStore.save(settings);
  }

  /// "Relay for others" (off-grid mesh).
  Future<void> setRelayForOthers(bool on) async {
    settings.relayForOthers = on;
    manager.relayForOthers = on;
    notifyListeners();
    await settingsStore.save(settings);
  }

  /// Base camp (Off-grid): this phone stays put as a relay and holds Trip
  /// messages for people who are out of range. Turns relaying on.
  Future<void> setBaseCamp(bool on) async {
    if (on && !settings.relayForOthers) await setRelayForOthers(true);
    await trip?.update((s) => s.baseCamp = on);
    if (trip == null) {
      settings.trip.baseCamp = on;
      await settingsStore.save(settings);
    }
    notifyListeners();
  }

  /// Wi-Fi Direct on/off (Android).
  Future<void> setWifiDirect(bool on) async {
    settings.wifiDirect = on;
    notifyListeners();
    await settingsStore.save(settings);
    final wd = _wifiDirect;
    if (wd == null) return;
    wd.enabled = on;
    try {
      await wd.stop();
      if (on && manager.isRunning) {
        await wd.start(localNodeId: nodeId, channel: manager.scope);
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<void> setToggleTalk(bool on) async {
    settings.toggleTalk = on;
    await _saveAndApplyPtt();
  }

  Future<void> setNotificationTalk(bool on) async {
    settings.notificationTalk = on;
    await _saveAndApplyPtt();
    if (settings.stayReachable) await applyBackgroundSettings();
  }

  Future<void> _saveAndApplyPtt() async {
    notifyListeners();
    await settingsStore.save(settings);
    await _applyPttConfig();
  }

  Future<void> setPowerSaver(bool on) async {
    settings.powerSaver = on;
    notifyListeners();
    await settingsStore.save(settings);
    await manager.setPowerSaver(on);
    friendLinks.setPowerSaver(on);
    await whosWhere.setPlan(powerPlan);
    await trip?.onPowerChanged();
  }

  /// v1.9.8: "Max speed (more battery)" or "Balanced".
  Future<void> setConnectionSpeed(ConnectionSpeed s) async {
    if (settings.connectionSpeed == s) return;
    settings.connectionSpeed = s;
    debugLog.add('net', 'Connection speed: ${s.name}');
    notifyListeners();
    await settingsStore.save(settings);
    manager.setSpeed(s);
  }

  /// Android network callbacks (Wi-Fi / mobile data up or down) or the
  /// desktop adapter watch; tests may replace it.
  Stream<String> networkChanges = RelayConnector.platform().networkChanges;

  /// The status line (v1.9.8): "Direct 42 ms · 3 backups ready".
  ConnectionSummary get connectionSummary => manager.connectionSummary();

  /// Offline power save on (the app theme listens: dim + dark).
  late final ValueNotifier<bool> offlineUi = ValueNotifier(
    settings.offlineSaver,
  );

  /// What runs in the current battery mode.
  PowerPlan get powerPlan =>
      PowerPlan(saver: settings.powerSaver, offline: settings.offlineSaver);

  /// Offline power save (Settings > Off-grid, or the Trip tab chip): the
  /// internet relay and friend relay rooms close, discovery slows right
  /// down, live location stops and the app goes dim and dark. Talk,
  /// receive, phone relay, the radio, SOS and quick messages keep working.
  Future<void> setOfflineSaver(bool on) async {
    if (settings.offlineSaver == on) return;
    settings.offlineSaver = on;
    debugLog.add('saver', 'Offline power save ${on ? 'on' : 'off'}');
    offlineUi.value = on;
    notifyListeners();
    await settingsStore.save(settings);
    await manager.setOfflineSaver(on);
    friendLinks.setOfflineSaver(on);
    await whosWhere.setPlan(powerPlan);
    unawaited(_syncWxRooms());
    await trip?.setOfflineSaver(on);
    if (on) {
      for (final conv in _live.keys.toList()) {
        await stopLiveLocation(conv);
      }
    }
    notifyListeners();
  }

  /// "Look for phones now" (offline power save keeps discovery slow).
  void scanNearbyNow() {
    _wifiDirect?.discoverNow();
    unawaited(manager.sendHello());
  }

  // ------------------------------------------------- weather alerts (v2.5.0)

  /// National Weather Service alerts for where the phone is and the places
  /// it has saved. Null before start-up finished.
  WeatherAlerts? weatherAlerts;

  /// Debug sample counties are on the map right now. Never true in a
  /// release build (see [sampleWeatherActive]).
  bool sampleWeatherOn = false;

  /// Debug sample speeds are on the map right now. Never true in a
  /// release build (see [sampleSpeedActive]).
  bool sampleSpeedOn = false;

  /// A made-up friend and a wider camera, for screenshots. No GPS request.
  void _installSampleSpeed() {
    if (!sampleSpeedActive()) return;
    final t = trip;
    if (t == null) return;
    final now = DateTime.now();
    t.people[sampleSpeedFriendId] = PersonPos(
      sampleSpeedFriendId,
      sampleSpeedFriendPoint,
      now,
      TransportKind.ble,
      1,
    )..speedMps = sampleSpeedFriendMps;
    t.camera.remember(sampleSpeedView, sampleSpeedZoom);
    sampleSpeedOn = true;
    t.notifyListeners();
  }

  /// Load the sample Oregon alerts, or drop any left over from a debug run.
  Future<void> _installSampleWeather() async {
    final w = weatherAlerts;
    if (w == null) return;
    if (!sampleWeatherActive()) {
      await w.replaceSamples(sampleAlertCancels(DateTime.now()));
      return;
    }
    await w.replaceSamples(sampleOregonAlerts(DateTime.now()));
    final t = trip;
    if (t != null) {
      t.people[sampleFriendId] = PersonPos(
        sampleFriendId,
        sampleFriendPoint,
        DateTime.now(),
        TransportKind.lora,
        0,
      );
      t.camera.remember(sampleMapCenter, sampleMapZoom);
      t.notifyListeners();
    }
    sampleWeatherOn = true;
    notifyListeners();
  }

  /// Take the sample alerts and the sample friend off the map.
  Future<void> clearSampleWeather() async {
    sampleWeatherOn = false;
    trip?.people.remove(sampleFriendId);
    await weatherAlerts?.replaceSamples(sampleAlertCancels(DateTime.now()));
    trip?.notifyListeners();
    notifyListeners();
  }

  Future<void> _startWeatherAlerts() async {
    if (weatherAlerts != null) return;
    try {
      var ver = '2.5';
      try {
        ver = (await PackageInfo.fromPlatform()).version;
      } catch (_) {}
      final dir = (await _messageDir()).parent;
      final file = File('${dir.path}/alerts.json');
      final client = NwsClient(
        userAgent:
            'WalkieTalkie/$ver (+https://github.com/Brionwickstrom/walkie-talkie)',
      );
      final w = WeatherAlerts(
        store: AlertStore(file: file),
        client: client,
        points: _wxPoints,
        enabled: () => settings.wxAlerts,
        networkOk: _wxNetworkOk,
        slow: () => settings.offlineSaver,
        onNotify: _notifyWx,
        onCleared: (a) => unawaited(bridge.cancelWxAlert(a.notificationId)),
        onRead: (got, zones) async {
          await wxMesh?.onNwsRead(got, zones);
        },
        zoneCache: WxZoneCache(file: File('${dir.path}/wx_zones.json')),
        fetchZone: client.zoneOutline,
        allowZoneFetch: _wxZoneFetchOk,
      );
      await w.load();
      w.addListener(notifyListeners);
      weatherAlerts = w;
      await _startWxMesh(w, file.parent);
      w.addListener(() => unawaited(_syncWxRooms()));
      w.start();
    } catch (e) {
      debugPrint('weather alerts: $e');
    }
  }

  // ------------------------------- weather over relay and radio (v2.5.2)

  /// This device's own weather signing key (made on first run, kept in the
  /// app's private folder). Null until the weather layer started.
  WxDeviceKey? wxKey;

  /// Shares the alerts this device read, and takes signed ones from the
  /// relay rooms and the radio.
  WxMesh? wxMesh;
  WxRooms? _wxRooms;

  /// Friends' weather key ids, told by the friends themselves in their
  /// sealed presence (friend id -> key id).
  final Map<int, String> _friendWxKeys = {};

  Future<void> _startWxMesh(WeatherAlerts w, Directory dir) async {
    final key = await WxDeviceKey.loadOrCreate(File('${dir.path}/wx_key.json'));
    wxKey = key;
    final mesh = WxMesh(
      key: key,
      weather: w,
      nodeId: () => nodeId,
      shareOn: () => settings.wxShare && settings.wxAlerts,
      isTrusted: (id) => settings.wxTrusted.containsKey(id),
      deviceName: _wxDeviceName,
      radioReady: () => manager.alertRadioReady,
      radioBudget: () => manager.alertRadioBudget,
      sendRadio: manager.sendAlertRadio,
      radioChannel: () => manager.channel,
      stateFile: File('${dir.path}/wx_pub.json'),
    );
    final rooms = WxRooms(
      factory: (room) => MultiRelayTransport(
        serverUris: relayUrisFor(settings),
        factory: (u) => RelayTransport(
          serverUri: u,
          connector: RelayConnector.platform(),
          room: room,
          // Not a talk link: a keep-alive every few minutes is plenty.
          pingInterval: const Duration(minutes: 4),
        ),
      ),
      onFrame: (f) => unawaited(mesh.onRelayFrame(f)),
    );
    wxMesh = mesh;
    _wxRooms = rooms;
    _subs.add(
      manager.alerts.listen(
        (a) => unawaited(mesh.onRadioFrame(a.frame, group: a.group)),
      ),
    );
    friendLinks.wxKeyId = () => settings.wxAlerts ? wxKey?.id : null;
    unawaited(_syncWxRooms());
  }

  /// Join the relay rooms of the states we cover, or leave them all (alerts
  /// off, offline power save, no connection / Wi-Fi only on mobile data,
  /// no relay, no known place). Cheap: it only compares sets.
  Future<void> _syncWxRooms() async {
    final r = _wxRooms;
    final w = weatherAlerts;
    if (r == null || w == null) return;
    try {
      final relays = relayUrisFor(settings);
      final want =
          settings.wxAlerts &&
              powerPlan.internetRelay &&
              _wxNetworkOk() &&
              relays.isNotEmpty
          ? wxStates(w.coveredZones)
          : <String>{};
      if (want.isEmpty) {
        if (r.states.isNotEmpty) await r.closeAll();
        return;
      }
      if (want.difference(r.states).isEmpty &&
          r.states.difference(want).isEmpty) {
        return;
      }
      await r.sync(want, localNodeId: nodeId);
    } catch (e) {
      debugPrint('weather rooms: $e');
    }
  }

  String _wxDeviceName(int node, String keyId) {
    final t = settings.wxTrusted[keyId];
    if (t != null && t.isNotEmpty) return t;
    for (final e in _friendWxKeys.entries) {
      if (e.value == keyId) return nameOf(e.key);
    }
    return manager.peer(node)?.displayName ?? '';
  }

  void _onFriendWxKey(int friendId, String keyId) {
    final old = _friendWxKeys[friendId];
    if (old == keyId) return;
    _friendWxKeys[friendId] = keyId;
    if (old != null && settings.wxTrusted.remove(old) != null) {
      // A new key (they reinstalled): the old trust no longer applies.
      _notice(
        "${nameOf(friendId)}'s weather key changed. Trust it again on "
        'their card.',
      );
      unawaited(settingsStore.save(settings));
    }
    notifyListeners();
  }

  /// This device's weather key id (what friends compare), null before it
  /// exists.
  String? get wxKeyId => wxKey?.id;

  /// The weather key id [friendId] told us (null: not heard yet).
  String? friendWxKeyId(int friendId) => _friendWxKeys[friendId];

  bool isFriendWxTrusted(int friendId) {
    final k = _friendWxKeys[friendId];
    return k != null && settings.wxTrusted.containsKey(k);
  }

  /// "Trust weather alerts from this device" on a friend's card.
  Future<void> setFriendWxTrust(int friendId, bool on) async {
    final k = _friendWxKeys[friendId];
    if (k == null) return;
    if (on) {
      settings.wxTrusted[k] = nameOf(friendId);
    } else {
      settings.wxTrusted.remove(k);
    }
    notifyListeners();
    await settingsStore.save(settings);
  }

  Future<void> removeWxTrust(String keyId) async {
    if (settings.wxTrusted.remove(keyId) == null) return;
    notifyListeners();
    await settingsStore.save(settings);
  }

  Future<void> setWxShare(bool on) async {
    settings.wxShare = on;
    notifyListeners();
    await settingsStore.save(settings);
  }

  Future<void> _resumeWeatherAlerts() async {
    try {
      await weatherAlerts?.resume();
    } catch (_) {}
  }

  /// Places to watch: the last Trip fix (never starts GPS), the saved
  /// offline areas (newest first) and the Trip forecast place.
  List<WxWatchPoint> _wxPoints() {
    final t = trip;
    if (t == null) return const [];
    final areas = [...t.areas.areas]..sort((a, b) => b.at.compareTo(a.at));
    return [
      if (t.myFix != null)
        WxWatchPoint('Your last known location', t.myFix!.pos, isFix: true),
      for (final a in areas) WxWatchPoint(a.name, a.bounds.center),
      if (t.weather.forecast != null)
        WxWatchPoint('Trip forecast place', t.weather.forecast!.place),
    ];
  }

  /// Zone outlines are an extra download. Not in Battery Saver, not with
  /// the map layer off, and not when weather checks themselves are blocked.
  bool _wxZoneFetchOk() => wxZoneFetchAllowed(
    layerOn: settings.wxMapAreas,
    alertsOn: settings.wxAlerts,
    saver: trip?.batteryMode == BatteryMode.saver,
    networkOk: _wxNetworkOk(),
  );

  /// Wi-Fi only: not on mobile data; nothing without a connection.
  bool _wxNetworkOk() {
    final n = phoneNet;
    if (n == 'none') return false;
    if (settings.wxWifiOnly && n == 'cell') return false;
    return true;
  }

  Future<void> _notifyWx(WxAlert a) async {
    final plan = planWxNotice(
      a,
      silenced: silenced,
      extremeSwitch: settings.wxExtremeSound,
    );
    final text = wxNoticeText(a);
    debugLog.add(
      'wx',
      '${a.event}: ${plan.sound ? 'sound' : 'silent'}'
          '${plan.bypass ? ', through quiet hours / DND' : ''}',
    );
    if (bridge.supported) {
      await bridge.showWxAlert(
        id: a.notificationId,
        title: text.title,
        text: text.short,
        big: text.big,
        extreme: plan.extreme,
        sound: plan.sound,
        bypass: plan.bypass,
        timeoutMs: a.expiresAt.difference(DateTime.now()).inMilliseconds,
      );
    } else if (foreground) {
      // Windows: in-app only, while the app is running.
      _notice('${text.title}: ${text.short}');
    }
  }

  Future<void> setWxMapAreas(bool on) async {
    settings.wxMapAreas = on;
    notifyListeners();
    await settingsStore.save(settings);
    if (on) unawaited(weatherAlerts?.fillZones());
  }

  Future<void> setWxAlerts(bool on) async {
    settings.wxAlerts = on;
    if (!on) {
      for (final a in weatherAlerts?.active ?? const <WxAlert>[]) {
        unawaited(bridge.cancelWxAlert(a.notificationId));
      }
    }
    notifyListeners();
    await settingsStore.save(settings);
    weatherAlerts?.settingsChanged();
    unawaited(_syncWxRooms());
  }

  Future<void> setWxWifiOnly(bool on) async {
    settings.wxWifiOnly = on;
    notifyListeners();
    await settingsStore.save(settings);
    unawaited(_syncWxRooms());
  }

  Future<void> setWxExtremeSound(bool on) async {
    settings.wxExtremeSound = on;
    notifyListeners();
    await settingsStore.save(settings);
  }

  Future<void> setUrgentLoud(bool on) async {
    settings.urgentLoud = on;
    notifyListeners();
    await settingsStore.save(settings);
  }

  // --------------------------------------------------------------- peers

  /// Phones that dropped off in the last [leftShownFor], shown greyed out
  /// as "left" so people can see who just went away.
  static const leftShownFor = Duration(seconds: 30);
  final Map<int, ({String name, int channel, DateTime at})> _left = {};

  List<({int id, String name, int channel, DateTime at})> get recentlyLeft {
    final now = DateTime.now();
    _left.removeWhere((_, v) => now.difference(v.at) > leftShownFor);
    return [
      for (final e in _left.entries)
        (
          id: e.key,
          name: e.value.name,
          channel: e.value.channel,
          at: e.value.at,
        ),
    ]..sort((a, b) => b.at.compareTo(a.at));
  }

  /// Per-person playback volume, 0..2 (1 = 100 %).
  double volumeOf(int peerId) => settings.peerVolumes[peerId] ?? 1.0;

  Future<void> setPeerVolume(int peerId, double v) async {
    final x = v.clamp(0.0, 2.0);
    if ((x - 1.0).abs() < 0.02) {
      settings.peerVolumes.remove(peerId);
    } else {
      settings.peerVolumes[peerId] = x;
    }
    _audio.setVolumes(settings.peerVolumes);
    notifyListeners();
    await settingsStore.save(settings);
  }

  /// Media volume 0..1 on Android (voices play on the media stream).
  double? mediaVolume;

  Future<void> refreshMediaVolume() async {
    final v = await bridge.mediaVolume();
    if (v != mediaVolume) {
      mediaVolume = v;
      notifyListeners();
    }
  }

  /// Media volume is low enough that voices are hard to hear (v2.3.0: a
  /// small amber chip on the status line, not a banner).
  bool get volumeLow => (mediaVolume ?? 1) < 0.3;

  /// The chip was tapped: raise the volume to about half (the system volume
  /// panel opens too).
  Future<void> raiseMediaVolume() async {
    await bridge.raiseMediaVolume();
    await refreshMediaVolume();
  }

  DateTime? _volumeReminderAt;

  /// How long to wait before reminding about low volume again.
  Duration volumeReminderGap = const Duration(minutes: 10);

  /// Incoming talk started while the volume is low: one calm line (a
  /// snackbar, not red), at most once per [volumeReminderGap]. Not when
  /// muted or in quiet hours (nothing plays then anyway). True if shown.
  @visibleForTesting
  bool remindLowVolume({DateTime? now}) {
    if (!volumeLow || quietStatus != null) return false;
    final t = now ?? DateTime.now();
    final last = _volumeReminderAt;
    if (last != null && t.difference(last) < volumeReminderGap) return false;
    _volumeReminderAt = t;
    _notice(
      'Someone is talking and your media volume is low '
      '(${((mediaVolume ?? 0) * 100).round()}%). Tap the speaker icon to '
      'raise it.',
    );
    return true;
  }

  Future<void> setShowDiagnostics(bool on) async {
    settings.showDiagnostics = on;
    notifyListeners();
    await settingsStore.save(settings);
  }

  void _onPeers(List<Peer> list) {
    _checkJoins(list);
    if (list.length != peers.length) {
      debugLog.add(
        'people',
        '${list.length} here: ${[for (final p in list) '${p.displayName} via ${manager.bestLinkTo(p.id)?.name ?? '?'}'].join(', ')}',
      );
    }
    final ids = {for (final p in list) p.id};
    for (final old in peers) {
      if (!ids.contains(old.id)) {
        _left[old.id] = (
          name: old.displayName,
          channel: old.channel,
          at: DateTime.now(),
        );
      }
    }
    _left.removeWhere((id, _) => ids.contains(id));
    final wasTalking = {
      for (final p in peers)
        if (p.talking) p.id,
    };
    for (final p in list) {
      liveGate.talkChanged(p.id, p.talking);
      if (!p.talking) {
        _audio.peerStopped(p.id);
        // Talk ended: close the recorded transmission now (silence also
        // closes it, see TalkHistory.tick).
        if (wasTalking.contains(p.id)) history?.endTake(p.id);
      }
    }
    peers = list;
    _refreshListeners();
    _adoptChannelInfo(list);
    trip?.onPeersChanged();
    final talking = {
      for (final p in list)
        if (p.talking && p.channel == scope) p.id,
    };
    for (final id in talking.difference(_talkingPrev)) {
      // v2.3.3: open the speaker on the talk signal, before the first
      // audio, when that audio would play.
      if (!transmitting &&
          recording == null &&
          !silenced &&
          settings.autoPlay &&
          !isMuted(id) &&
          !(announcementMode && id != adminId)) {
        _audio.prepare();
      }
      if (foreground) remindLowVolume();
      if (!foreground) {
        bridge.showTalking(
          peer: id,
          name: nameOf(id),
          channel: isPrivate ? 0 : channel,
        );
      }
    }
    for (final id in _talkingPrev.difference(talking)) {
      bridge.cancelTalking(id);
    }
    _talkingPrev = talking;
    _audio.talkerActive = talking.isNotEmpty || _friendTalkTimers.isNotEmpty;
    if (talking.isNotEmpty) {
      _audio.setFocus(true);
    } else if (!_audio.playingClip) {
      _audio.setFocus(false);
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------- PTT

  Future<void> pushToTalk(bool down) async {
    if (privateTalkTo != null) {
      if (!down) await talkToFriend(privateTalkTo!, false);
      return;
    }
    if (down == transmitting) return;
    if (down && recording != null) return;
    if (down && announcementMode && !isAdmin) {
      _notice('Announcement mode: only the admin can talk on $channelTitle.');
      return;
    }
    transmitting = down;
    if (!down) {
      talkLatched = false;
      _talkLimit?.cancel();
    }
    notifyListeners();
    _updateServiceText();
    try {
      if (down) {
        _stopReplay();
        _audio.stopClip();
        playingKey = null;
        await manager.setTalking(true);
        await _audio.startTransmit(_sendAndKeep);
      } else {
        await _audio.stopTransmit(_sendAndKeep);
        history?.endTake(nodeId);
        await manager.setTalking(false);
      }
    } catch (e) {
      _setError(_micError(e));
      transmitting = false;
      notifyListeners();
      _updateServiceText();
    }
  }

  /// Send a mic packet and keep it in the history (marked "You").
  void _sendAndKeep(Uint8List opus) {
    // Never on the channel while not talking on it (or while talking
    // privately to a friend).
    if (privateTalkTo != null) return;
    manager.sendAudio(opus);
    history?.addPacket(
      scope: scope,
      sender: nodeId,
      name: name,
      opus: opus,
      heard: true,
      mine: true,
    );
  }

  // ------------------------------------------------------ replay missed talk

  List<TalkTake> get takes => history?.takesFor(scope) ?? const [];
  int get unheardTakes => history?.unheardIn(scope) ?? 0;

  /// Missed live talk on every channel and group (Messages > All, v2.4.0).
  List<TalkTake> get takesAll => history?.takesAll() ?? const [];
  int get unheardTakesAll => history?.unheardAll ?? 0;

  /// Audio nobody has listened to yet, in every place (voice messages and
  /// missed live talk): the dot on the Talk screen's Messages icon.
  int get unheardAudio => unplayedMessages + unheardTakesAll;

  /// Text nobody has read yet (channel / group chat and friend chats): the
  /// Chat tab's badge. Audio is counted on the Talk screen instead.
  int get unreadText => unreadChannelChat + unreadFriendChats;

  /// Play [t] (from where it was paused), or pause it if it is playing.
  Future<void> playTake(TalkTake t) async {
    if (playingTake?.id == t.id) {
      pauseTake();
      return;
    }
    playingAll = false;
    await _play(t);
  }

  void pauseTake() {
    final t = playingTake;
    if (t == null) return;
    _resumeAt[t.id] = playingPosMs;
    playingAll = false;
    _stopReplay();
    _audio.stopClip();
    notifyListeners();
  }

  /// Plays every unheard transmission on this channel (or, with
  /// [allPlaces], on every channel and group), oldest first.
  Future<void> playAllMissed({bool allPlaces = false}) async {
    if (playingAll) return;
    final queue = (allPlaces ? takesAll : takes)
        .where((t) => !t.heard)
        .toList()
        .reversed
        .toList();
    if (queue.isEmpty) {
      _notice(
        allPlaces ? 'Nothing missed.' : 'Nothing missed on $channelLabel.',
      );
      return;
    }
    playingAll = true;
    for (final t in queue) {
      if (!playingAll) break;
      final ok = await _play(t);
      if (!ok) break;
    }
    playingAll = false;
    notifyListeners();
  }

  Future<void> setPlaybackSpeed(double x) async {
    playbackSpeed = x;
    notifyListeners();
    final t = playingTake;
    if (t != null) {
      // Restart where we are at the new speed.
      _resumeAt[t.id] = playingPosMs;
      final all = playingAll;
      _stopReplay();
      _audio.stopClip();
      playingAll = all;
      await _play(t);
    }
  }

  /// Returns true if it played to the end.
  Future<bool> _play(TalkTake t) async {
    final h = history;
    if (h == null || transmitting || recording != null) return false;
    final packets = await h.packetsOf(t);
    if (packets == null || packets.isEmpty) {
      _notice('That recording is gone.');
      return false;
    }
    final token = ++_replayToken;
    playbackLog.add(
      'history',
      '${t.mine ? 'you' : '${t.name} #${t.sender}'} take ${t.id}: '
          '${playingAll ? 'play all missed' : 'play (tap)'}',
    );
    playingKey = null;
    playingTake = t;
    final from = _resumeAt.remove(t.id) ?? 0;
    playingPosMs = from >= t.durationMs - 300 ? 0 : from;
    h.markHeard(t);
    notifyListeners();
    final finished = await _audio.playClip(
      packets,
      fromPeer: t.mine ? null : t.sender,
      speed: playbackSpeed,
      startMs: playingPosMs,
      onPosition: (ms) {
        if (token != _replayToken) return;
        playingPosMs = ms;
        final now = DateTime.now();
        if (now.difference(_lastPosNotify).inMilliseconds > 200) {
          _lastPosNotify = now;
          notifyListeners();
        }
      },
    );
    if (token == _replayToken) {
      playingTake = null;
      playingPosMs = 0;
      if (_talkingPrev.isEmpty) await _audio.setFocus(false);
      notifyListeners();
    }
    return finished;
  }

  void _stopReplay() {
    _replayToken++;
    playingTake = null;
    playingAll = false;
  }

  Future<void> deleteTake(TalkTake t) async {
    if (playingTake?.id == t.id) pauseTake();
    _resumeAt.remove(t.id);
    await history?.delete(t);
  }

  Future<void> clearHistory({bool allPlaces = false}) async {
    if (playingTake != null) pauseTake();
    if (allPlaces) {
      await history?.clearAll();
    } else {
      await history?.clear(scope);
    }
  }

  void markAllHeard({bool allPlaces = false}) =>
      allPlaces ? history?.markEverythingHeard() : history?.markAllHeard(scope);

  /// Mark the voice messages [which] picks as played (Messages > Mark all
  /// as heard). One save per messenger.
  Future<void> markVoicePlayed(bool Function(InboxEntry e) which) async {
    for (final m in [messenger, friendMessenger]) {
      if (m == null) continue;
      await m.markAllPlayed(m.inbox.entries.where(which).toList());
    }
    notifyListeners();
  }

  /// Delivered voice messages of ours, newest first (Messages > Sent): the
  /// record and whether it went to a friend (their own messenger).
  List<(SentRecord, bool)> get sentMessages {
    final all = <(SentRecord, bool)>[
      for (final r in messenger?.sent.entries ?? const <SentRecord>[])
        (r, false),
      for (final r in friendMessenger?.sent.entries ?? const <SentRecord>[])
        (r, true),
    ]..sort((a, b) => b.$1.deliveredAt.compareTo(a.$1.deliveredAt));
    return all;
  }

  Future<void> forgetSent(SentRecord r, {required bool friend}) async {
    await (friend ? friendMessenger : messenger)?.forgetSent(r.msgId);
    notifyListeners();
  }

  // ---------------------------------------------------------------- rings

  /// Ring one phone, or everyone on the channel when [toPeer] is null.
  Future<void> ring({
    int? toPeer,
    bool beep = false,
    bool urgent = false,
  }) async {
    final r = await ringer.ring(toPeer: toPeer, beep: beep, urgent: urgent);
    final what = beep ? 'Beep' : (urgent ? 'Urgent ring' : 'Ring');
    if (r.status.isEmpty) {
      _notice(
        'Nobody on $channelLabel to ${beep ? 'beep' : 'ring'} right now.',
      );
    } else if (toPeer != null && r.status[toPeer] == RingStatus.unreachable) {
      _notice('${nameOf(toPeer)} is out of reach right now.');
    } else {
      _notice(
        toPeer == null
            ? '$what sent to ${r.status.length} on $channelLabel'
            : '$what sent to ${nameOf(toPeer)}',
      );
    }
    notifyListeners();
  }

  void _onIncomingRing(IncomingRing r) {
    final from = nameOf(r.from);
    // v1.9.5: mute / quiet hours keep rings and beeps silent unless they
    // are let through (urgent, a second ring, an "Always allow" person).
    final sounds = r.beep
        ? !silenced
        : quiet.ringSounds(from: r.from, ringId: r.id, urgent: r.urgent);
    if (r.beep) {
      if (sounds) {
        bridge.beep(from: r.from, name: from, notify: !foreground);
      }
      if (foreground) _notice('$from beeped you${sounds ? '' : ' (muted)'}');
      return;
    }
    activeRings.add(r);
    if (sounds) {
      bridge.showRing(
        from: r.from,
        id: r.id,
        name: from,
        channel: displayChannel(r.channel),
        urgent: r.urgent,
        loud: settings.urgentLoud,
      );
    } else {
      debugLog.add(
        'quiet',
        'ring from $from kept silent (${quietStatus ?? ''})',
      );
      if (foreground) _notice('Ring from $from (muted)');
    }
    final ringFor = r.urgent ? urgentRingDuration : ringDuration;
    _ringTimers[(r.from, r.id)] = Timer(ringFor, () async {
      if (r.status != RingStatus.delivered) return;
      await ringer.respond(r, RingStatus.missed);
      await bridge.stopRing(from: r.from, id: r.id);
      activeRings.remove(r);
      await bridge.showInfo(
        nid: r.from & 0xFFFF,
        title: 'Missed ring from $from',
        text: labelFor(r.channel),
      );
      notifyListeners();
    });
    notifyListeners();
  }

  Future<void> answerRing(IncomingRing r) async {
    _ringTimers.remove((r.from, r.id))?.cancel();
    activeRings.remove(r);
    await bridge.stopRing(from: r.from, id: r.id);
    await ringer.respond(r, RingStatus.answered);
    if (!TransportManager.isPrivateScope(r.channel) &&
        r.channel != scope &&
        r.channel > 0) {
      await setChannel(r.channel);
    }
    notifyListeners();
  }

  Future<void> dismissRing(IncomingRing r) async {
    _ringTimers.remove((r.from, r.id))?.cancel();
    activeRings.remove(r);
    await bridge.stopRing(from: r.from, id: r.id);
    await ringer.respond(r, RingStatus.dismissed);
    notifyListeners();
  }

  /// e.g. "Ring: answered" for the peer tile, or null.
  String? ringStatusText(int peerId) {
    final s = ringer.statusFor(peerId);
    if (s == null) return null;
    final what = s.$2 ? 'Beep' : 'Ring';
    return switch (s.$1) {
      RingStatus.sending => '$what: sending...',
      RingStatus.delivered => s.$2 ? 'Beep delivered' : 'Ringing...',
      RingStatus.answered => 'Ring answered',
      RingStatus.dismissed => 'Ring declined',
      RingStatus.missed => 'Ring: no answer',
      RingStatus.unreachable => '$what: could not reach',
    };
  }

  // ------------------------------------------------------- voice messages

  Future<void> startRecording({int? toPeer, bool toFriend = false}) async {
    if (recording != null || transmitting) return;
    final rec = Recording(toPeer, DateTime.now(), toFriend: toFriend);
    recording = rec;
    _audio.stopClip();
    playingKey = null;
    notifyListeners();
    try {
      await _audio.startTransmit(rec.packets.add);
    } catch (e) {
      recording = null;
      _setError(_micError(e));
      notifyListeners();
      return;
    }
    _recordLimit = Timer(
      const Duration(milliseconds: VoiceClip.maxDurationMs),
      () => stopRecording(),
    );
  }

  /// Stops recording and sends (unless [cancel]).
  Future<void> stopRecording({bool cancel = false}) async {
    final rec = recording;
    if (rec == null) return;
    _recordLimit?.cancel();
    try {
      await _audio.stopTransmit(rec.packets.add);
    } catch (_) {}
    recording = null;
    notifyListeners();
    if (cancel) return;
    final maxPackets = VoiceClip.maxDurationMs ~/ VoiceClip.frameMs;
    final packets = rec.packets.length > maxPackets
        ? rec.packets.sublist(0, maxPackets)
        : rec.packets;
    final clip = VoiceClip(packets);
    if (clip.durationMs < 600) {
      _notice('Too short. Hold the button while you talk.');
      return;
    }
    final m = rec.toFriend ? friendMessenger : messenger;
    if (m == null) return;
    // With a radio paired, also keep a Codec 2 copy for phones (and, since
    // v1.8.3, friends) that only the radio reaches. Friend copies are
    // sealed with the pair key like everything else to that friend.
    final radioClip = _makeRadioClip(clip);
    if (radioPaired && radioClip == null && radioVoiceSupported) {
      _notice(
        'Over the radio voice messages can be up to '
        '${RadioClip.maxDurationMs ~/ 1000} s: this one goes by Wi-Fi, '
        'Bluetooth or internet only.',
      );
    }
    final e = await m.send(
      clip,
      toPeer: rec.toPeer,
      channel: rec.toFriend ? friendScope : scope,
      radioClip: radioClip,
    );
    final who = rec.toPeer == null
        ? channelLabel
        : (rec.toFriend ? friendName(rec.toPeer!) : nameOf(rec.toPeer!));
    final reachable = rec.toPeer == null
        ? e.recipients.isNotEmpty
        : (rec.toFriend
              ? friendLinks.isOnline(rec.toPeer!)
              : manager.isReachable(rec.toPeer!));
    _notice(
      reachable
          ? 'Sending voice message (${formatDuration(clip.durationMs)}) to $who'
          : 'Saved. It will be delivered to $who when they are in range (up to 24 h).',
    );
  }

  // ------------------------------------------------------- LoRa radio

  bool get radioPaired => radioDevice.deviceId != null;

  /// Codec 2 copy of [clip] for the radio, or null (no radio, no codec,
  /// longer than [RadioClip.maxDurationMs] of speech).
  RadioClip? _makeRadioClip(VoiceClip clip) {
    final codec = _radioCodec;
    if (codec == null || !radioPaired) return null;
    try {
      final dec = OpusVoiceDecoder();
      final pcm = BytesBuilder(copy: false);
      try {
        for (final p in clip.packets) {
          final f = dec.decode(p);
          pcm.add(f.buffer.asUint8List(f.offsetInBytes, f.lengthInBytes));
        }
      } finally {
        dec.dispose();
      }
      final raw = pcm.takeBytes();
      final samples = Int16List.view(raw.buffer, 0, raw.length ~/ 2);
      return codec.encode(samples, sentAt: DateTime.now());
    } catch (_) {
      return null;
    }
  }

  /// A Codec 2 clip from the radio -> a normal (Opus) voice message body.
  Future<Uint8List?> _radioClipToVoice(Uint8List body) async {
    final codec = _radioCodec;
    final clip = RadioClip.tryDecode(body);
    if (codec == null || clip == null) return null;
    try {
      final pcm = codec.decode(clip);
      final enc = OpusVoiceEncoder();
      final packets = <Uint8List>[];
      try {
        const n = VoiceFormat.samplesPerFrame;
        for (var o = 0; o + n <= pcm.length; o += n) {
          packets.add(enc.encode(Int16List.fromList(pcm.sublist(o, o + n))));
        }
      } finally {
        enc.dispose();
      }
      return VoiceClip(packets, sentAt: clip.sentAt).encode();
    } catch (_) {
      return null;
    }
  }

  /// Look for Meshtastic radios nearby (Settings > Long-range radio).
  Future<List<FoundRadio>> scanRadios() async {
    try {
      return await radioDevice.scan();
    } catch (e) {
      noticeFriendly(friendlyFromError(e, what: 'look for radios'));
      return const [];
    }
  }

  // ------------------------------------------ saved radios (v2.5.4)

  bool _radiosMigrated = false;
  bool _radioNoted = false;

  /// Radios saved by an older version: the one paired radio becomes the
  /// first entry of the list.
  void _migrateRadios() {
    final id = settings.radioId;
    if (id == null || settings.savedRadios.any((r) => r.id == id)) return;
    settings.savedRadios.add(SavedRadio(id: id, name: settings.radioName));
    _radiosMigrated = true;
  }

  SavedRadio? _savedRadio(String? id) {
    if (id == null) return null;
    for (final r in settings.savedRadios) {
      if (r.id == id) return r;
    }
    return null;
  }

  /// The saved radios, in the order they were added.
  List<SavedRadio> get savedRadios => List.unmodifiable(settings.savedRadios);

  /// The radio in use (connected or being connected), if any.
  SavedRadio? get activeRadio => _savedRadio(radioDevice.deviceId);

  /// Remember the radio that is connected now: its names, node number and
  /// time. Runs on the radio's own change events, writes only on a real
  /// change. No traffic.
  /// Range logging (v2.5.9) listens to the connected radio's session.
  /// v2.6.7: the connected radio's own position (the one it broadcasts
  /// anyway; nothing is asked for) for the Location source choice.
  /// A via-MQTT packet already arrived on the radio link. Remember when,
  /// and write it down a couple of seconds later so a busy mesh does not
  /// save on every packet. No timer runs until a packet shows up.
  void _noteMqttBridge() {
    final at = radioDevice.session?.lastViaMqtt;
    if (at == null) return;
    final prev = settings.mqttLastBridged;
    if (prev != null && !at.isAfter(prev)) return;
    settings.mqttLastBridged = at;
    _mqttFlush?.cancel();
    _mqttFlush = Timer(const Duration(seconds: 2), () {
      unawaited(settingsStore.save(settings));
    });
  }

  /// Read the saved password into memory so the debug log can blank it.
  /// The value is not logged.
  Future<bool> mqttPasswordSaved() async {
    final p = await mqttSecrets.read();
    _mqttSecret = (p == null || p.isEmpty) ? null : p;
    return _mqttSecret != null;
  }

  Future<void> setMqttBridge({
    required bool enabled,
    required String address,
    required String username,
    required String root,
    String? password,
  }) async {
    settings
      ..mqttEnabled = enabled
      ..mqttAddress = address.trim()
      ..mqttUser = username.trim()
      ..mqttRoot = root.trim();
    if (password != null && password.isNotEmpty) {
      await mqttSecrets.save(password);
      _mqttSecret = password;
    }
    await settingsStore.save(settings);
    notifyListeners();
  }

  Future<void> clearMqttPassword() async {
    await mqttSecrets.clear();
    _mqttSecret = null;
    notifyListeners();
  }

  /// One sign-in, then the socket is closed. Not a loop. Skipped by the
  /// screen until the user taps Check now.
  Future<void> checkMqttBroker() async {
    await mqttPasswordSaved();
    mqttProbe = await probeSavedBroker(
      address: settings.mqttAddress,
      username: settings.mqttUser,
      password: _mqttSecret ?? '',
    );
    notifyListeners();
  }

  void _feedRadioGps() {
    final t = trip;
    if (t == null) return;
    t.setRadioGps(radioGpsStateOf(radioDevice));
  }

  /// "Where I am" comes from (v2.6.7), for the connection sheet.
  LocationChoice? get locationChoice => trip?.location;

  Future<void> setLocationSource(LocationSource v) async {
    await trip?.setLocationSource(v);
    notifyListeners();
  }

  void _bindRangeLog() {
    final t = trip;
    if (t == null) return;
    final s = radioDevice.ready ? radioDevice.session : null;
    if (s == null) {
      t.rangeLog.bind(null);
      return;
    }
    final cur = t.rangeLog.radio;
    if (cur is SessionRangeRadio && identical(cur.s, s)) return;
    t.rangeLog.bind(
      SessionRangeRadio(
        s,
        fallbackOf: (node) {
          if (node != t.range.homeNode) return null;
          return homeLocation?.point;
        },
      ),
    );
  }

  /// Tests: run the "remember the connected radio" step now.
  @visibleForTesting
  void noteRadioNow() => _noteRadio();

  void _noteRadio() {
    final d = radioDevice;
    final s = d.session;
    final me = s?.myNodeNum;
    if (!d.ready || s == null || me == null || d.deviceId == null) {
      _radioNoted = false;
      return;
    }
    final r = _savedRadio(d.deviceId) ?? _addSaved(d.deviceId!, d.deviceName);
    var dirty = false;
    final firstNote = !_radioNoted;
    if (firstNote) {
      _radioNoted = true;
      r.lastConnected = DateTime.now();
      dirty = true;
    }
    // v2.6.1: what the radio sent when it connected (slot, hop limit,
    // channel precisions), kept for the radio match check. Read from the
    // settings download the app already does; no traffic. Written only
    // when the values changed or on the first note after connecting.
    final rd = readingFromSession(s, DateTime.now());
    if (rd != null && (firstNote || !rd.sameValues(r.reading))) {
      r.reading = rd;
      dirty = true;
    }
    if (r.nodeId != me) {
      r.nodeId = me;
      dirty = true;
    }
    final node = s.nodes[me];
    final ln = node?.longName ?? '';
    final sn = node?.shortName ?? '';
    if (ln.isNotEmpty && r.name != ln) {
      r.name = ln;
      dirty = true;
    }
    if (sn.isNotEmpty && r.shortName != sn) {
      r.shortName = sn;
      dirty = true;
    }
    if (ln.isNotEmpty && settings.radioName != ln) {
      settings.radioName = ln;
      dirty = true;
    }
    if (dirty) unawaited(settingsStore.save(settings));
  }

  SavedRadio _addSaved(String id, String? name) {
    final r = SavedRadio(id: id, name: name);
    settings.savedRadios.add(r);
    return r;
  }

  /// A USB radio was found on another COM port.
  void _radioMoved(String from, String to) {
    final r = _savedRadio(from);
    if (r != null && _savedRadio(to) == null) r.id = to;
    settings.radioId = to;
    unawaited(settingsStore.save(settings));
  }

  /// Why the radio in use cannot be changed right now, null when it can.
  String? get radioSwitchBlockedText {
    if (radioEditing) {
      return 'The radio is being changed. Try again in a moment.';
    }
    if (radioEditBlocked) {
      return 'A talk is going on. Radios can be changed when it is over.';
    }
    return null;
  }

  /// Add [r] to the saved radios (if new) and connect it, disconnecting
  /// the one in use. Null when done, else why not.
  Future<String?> pairRadio(FoundRadio r) async {
    if (radioDevice.deviceId != r.id) {
      final why = radioSwitchBlockedText;
      if (why != null) {
        _notice(why);
        return why;
      }
    }
    final saved = _savedRadio(r.id) ?? _addSaved(r.id, r.name);
    return _useRadio(saved);
  }

  /// Switch to the saved radio [id]. Null when done, else why not.
  Future<String?> switchRadio(String id) async {
    final r = _savedRadio(id);
    if (r == null || r.id == radioDevice.deviceId) return null;
    final why = radioSwitchBlockedText;
    if (why != null) {
      _notice(why);
      return why;
    }
    return _useRadio(r);
  }

  Future<String?> _useRadio(SavedRadio r) async {
    settings.radioId = r.id;
    settings.radioName = r.name ?? r.title;
    await settingsStore.save(settings);
    _radioNoted = false;
    await radioDevice.use(r.id, r.name ?? r.title);
    notifyListeners();
    return null;
  }

  /// Disconnect the radio in use; it stays in the saved radios. Null when
  /// done, else why not.
  Future<String?> disconnectRadio() async {
    if (radioDevice.deviceId == null) return null;
    final why = radioSwitchBlockedText;
    if (why != null) {
      _notice(why);
      return why;
    }
    await radioDevice.disconnect();
    settings.radioId = null;
    settings.radioName = null;
    _radioNoted = false;
    await settingsStore.save(settings);
    notifyListeners();
    return null;
  }

  /// Take [id] out of the saved radios (disconnecting it first when it is
  /// the one in use; Android forgets its Bluetooth pairing too). Null when
  /// done, else why not.
  Future<String?> removeRadio(String id) async {
    if (id == radioDevice.deviceId) {
      final why = await disconnectRadio();
      if (why != null) return why;
    }
    settings.savedRadios.removeWhere((r) => r.id == id);
    await settingsStore.save(settings);
    await radioDevice.removeBond(id);
    notifyListeners();
    return null;
  }

  /// Give a saved radio a name of your own; empty goes back to the
  /// radio's own name. The radio itself is not changed.
  Future<void> renameRadio(String id, String label) async {
    final r = _savedRadio(id);
    if (r == null) return;
    final t = label.trim();
    r.label = t.isEmpty || t == r.name ? null : t;
    await settingsStore.save(settings);
    notifyListeners();
  }

  // ----------------------------------- Meshtastic channels (v1.9.7)

  /// Link of an inner frame's Walkie channel: open channels only (sealed
  /// frames, private channels, friends, gateways and the lobby never).
  MeshChannelRef? meshLinkForFrame(Frame f) {
    if (f.type == FrameType.sealed ||
        f.type == FrameType.gateway ||
        f.type == FrameType.lobby ||
        f.type == FrameType.mesh) {
      return null;
    }
    final ch = f.channel;
    if (ch < 1 || ch > 16) return null;
    return settings.meshLinks[ch]?.ref;
  }

  /// The Meshtastic channel [ch] is shared with, or null.
  MeshLink? meshLinkOf(int ch) => settings.meshLinks[ch];

  /// The paired radio's channels (primary and secondary, by slot). The
  /// listen-only public channel (v2.6.4) is left out: it is not linked,
  /// and its location precision stays 0 (never "Set all to Full").
  List<MeshRadioChannel> get radioChannels {
    final s = radioDevice.session;
    if (s == null) return const [];
    final pub = s.publicListenIndex;
    return s.channels.values
        .where((c) => !c.isDisabled && c.index != pub)
        .toList()
      ..sort((a, b) => a.index.compareTo(b.index));
  }

  MeshChannelRef? radioChannelRef(MeshRadioChannel c) =>
      radioDevice.session?.refOf(c);

  /// Walkie channel linked to [ref], or null.
  int? walkieChannelFor(MeshChannelRef ref) {
    for (final e in settings.meshLinks.entries) {
      if (e.value.ref == ref) return e.key;
    }
    return null;
  }

  /// Open channel numbers that can be linked (not private, not linked).
  List<int> get linkableChannels => [
    for (var ch = 1; ch <= 16; ch++)
      if (!settings.meshLinks.containsKey(ch)) ch,
  ];

  /// Writer for Meshtastic channels; tests replace it with short waits.
  late MeshChannelWriter Function() meshWriterFactory = () =>
      MeshChannelWriter(() => radioDevice.session);

  MeshChannelWriter meshWriter() => meshWriterFactory();

  // ------------------------------------------- public nodes (v2.6.4)

  /// The radio has the listen-only public LongFast channel.
  bool get publicListenOn => radioDevice.session?.publicListenIndex != null;

  /// The radio's public channel was set up elsewhere (the Meshtastic app)
  /// with internet upload or location sharing on: not listen-only.
  bool get publicListenShares {
    final s = radioDevice.session;
    final i = s?.publicListenIndex;
    final ch = i == null ? null : s!.channels[i];
    return ch != null && (ch.uplinkEnabled || ch.positionPrecision != 0);
  }

  /// Add ([on]) or remove the listen-only public LongFast channel on the
  /// connected radio: uplink and downlink off, location precision 0, and
  /// the app never sends on it. Only the channel is written; the radio's
  /// main channel, keys and LoRa settings do not change. Null when done,
  /// else the plain reason.
  Future<String?> setPublicListen(
    bool on, {
    void Function(MeshWriteStep step)? onStep,
  }) async {
    if (radioEditing) return 'Another change is still being saved.';
    if (radioEditBlocked) {
      return 'A talk is going on. Try again when it is over.';
    }
    final s = radioDevice.session;
    if (s == null || !radioDevice.ready) {
      return 'Connect your radio first.';
    }
    if (on == (s.publicListenIndex != null)) return null;
    radioEditing = true;
    notifyListeners();
    try {
      final w = meshWriter();
      if (on) {
        final r = await w.addChannel(meshPublicListenSet(), 0, onStep: onStep);
        final now = radioDevice.session;
        final ch = now?.channels[r.index];
        if (ch != null && (ch.uplinkEnabled || ch.positionPrecision != 0)) {
          // Not listen-only after all: take it off rather than leave it.
          await w.removeChannel(r.index);
          return 'Your radio did not keep public LongFast listen-only, so it '
              'was taken off again.';
        }
        debugLog.add('radio', 'public listen channel on (slot ${r.index})');
      } else {
        final i = s.publicListenIndex;
        if (i != null) await w.removeChannel(i, onStep: onStep);
        debugLog.add('radio', 'public listen channel off');
      }
      return null;
    } on MeshWriteException catch (e) {
      debugLog.add('radio', 'public listen failed: ${e.message}');
      return e.message;
    } catch (e) {
      debugLog.add('radio', 'public listen failed: ${e.runtimeType}');
      return 'Your radio did not take the change.';
    } finally {
      radioEditing = false;
      notifyListeners();
    }
  }

  // ------------------------------------------- radio settings (v2.5.3)

  /// Writer for the basic radio settings; tests replace it with short
  /// waits.
  late RadioSettingsWriter Function() radioSettingsWriterFactory = () =>
      RadioSettingsWriter(() => radioDevice.session);

  /// A talk burst is on (ours or someone else's): the radio is busy and
  /// restarts when settings change, so edits wait.
  bool get radioEditBlocked =>
      transmitting || manager.peers.any((p) => p.talking);

  /// A radio settings change is being written now.
  bool radioEditing = false;

  /// The settings saved before the last change, if any (and for this
  /// radio).
  RadioBackup? get radioBackup {
    final b = RadioBackup.tryDecode(settings.radioBackup);
    final me = radioDevice.session?.myNodeNum;
    if (b == null || (me != null && b.previous.node != me)) return null;
    return b;
  }

  /// Put [change] on the paired radio. Null when it was saved and read
  /// back, else the plain reason. The previous settings are stored first.
  Future<String?> changeRadioSettings(
    RadioChange change, {
    void Function(MeshWriteStep step)? onStep,
    bool? publicListenBefore,
  }) async {
    if (radioEditing) return 'Another change is still being saved.';
    if (radioEditBlocked) {
      return 'A talk is going on. Try again when it is over.';
    }
    radioEditing = true;
    notifyListeners();
    try {
      final sess = radioDevice.session;
      final me = sess?.myNodeNum;
      final node = me == null ? null : sess?.nodes[me];
      HomeCoords? nodePos;
      if (node?.lat != null && node?.lng != null) {
        nodePos = HomeCoords(node!.lat!, node.lng!);
      }
      await radioSettingsWriterFactory().apply(
        change,
        previousBackup: radioBackup,
        currentNodePos: nodePos,
        publicListen: publicListenBefore,
        saveBackup: (b) async {
          settings.radioBackup = b.encode();
          await settingsStore.save(settings);
        },
        onStep: onStep,
      );
      // v2.6.6: keep the typed home coords for distance when the radio
      // has no GPS fix of its own.
      if (change.fixedPosition != null) {
        settings.homeLat = change.fixedPosition!.lat;
        settings.homeLng = change.fixedPosition!.lng;
        settings.homeAlt = change.fixedPosition!.alt;
        await settingsStore.save(settings);
      } else if (change.clearFixed) {
        settings.homeLat = null;
        settings.homeLng = null;
        settings.homeAlt = null;
        await settingsStore.save(settings);
      }
      _feedTripHomeFence();
      debugLog.add('radio', 'settings saved: ${change.what}');
      return null;
    } on MeshWriteException catch (e) {
      debugLog.add('radio', 'settings failed: ${e.message}');
      return e.message;
    } catch (e) {
      debugLog.add('radio', 'settings failed: $e');
      return 'Your radio did not take the change.';
    } finally {
      radioEditing = false;
      notifyListeners();
    }
  }

  /// "Restore previous settings": writes back what was saved before the
  /// last change. A guided-setup backup also puts the listen-only public
  /// channel back to what it was.
  Future<String?> restoreRadioSettings({
    void Function(MeshWriteStep step)? onStep,
  }) async {
    final b = radioBackup;
    if (b == null) return 'There is nothing saved to restore.';
    final wantPublic = b.publicListen;
    final err = await changeRadioSettings(
      RadioChange.restore(b.previous, full: b),
      onStep: onStep,
    );
    if (err != null) return err;
    if (wantPublic != null && publicListenOn != wantPublic) {
      return setPublicListen(wantPublic, onStep: onStep);
    }
    return null;
  }

  /// The saved-radio list follows the radio that is connected now (names,
  /// node number and the match-check reading). No extra radio traffic.
  void refreshSavedRadio() => _noteRadio();

  GuidedNow _guidedNow() => guidedFromRadio(
    ready: radioDevice.ready,
    radioId: radioDevice.deviceId,
    radioTitle: radioDevice.deviceName,
    session: radioDevice.session,
  );

  String? _guidedGate() {
    if (radioEditing) return 'Another change is still being saved.';
    if (radioEditBlocked) {
      return 'A talk is going on. Try again when it is over.';
    }
    final s = radioDevice.session;
    if (!radioDevice.ready ||
        s == null ||
        !s.configured ||
        s.myNodeNum == null) {
      return 'Connect your radio first.';
    }
    return null;
  }

  /// Read the radio and store it as the undo backup, without writing.
  /// Used when guided setup only changes the public channel.
  Future<String?> _backupRadioNow({required bool publicListen}) async {
    final why = _guidedGate();
    if (why != null) return why;
    radioEditing = true;
    notifyListeners();
    try {
      final before = await radioSettingsWriterFactory().read();
      if (before.lora == null ||
          before.position == null ||
          before.owner == null) {
        return 'Your radio did not send its settings, so nothing was '
            'changed.';
      }
      final prev = radioBackup;
      var secs = prev?.sharingSecs;
      var smart = prev?.sharingSmart;
      if (before.sharing == true) {
        secs = before.positionSecs;
        smart = before.positionSmart;
      }
      settings.radioBackup = RadioBackup(
        previous: before,
        sharingSecs: secs,
        sharingSmart: smart,
        publicListen: publicListen,
      ).encode();
      await settingsStore.save(settings);
      return null;
    } on MeshWriteException catch (e) {
      debugLog.add('radio', 'guided setup backup failed: ${e.message}');
      return e.message;
    } catch (_) {
      debugLog.add('radio', 'guided setup backup failed');
      return 'Your radio did not send its settings, so nothing was changed.';
    } finally {
      radioEditing = false;
      notifyListeners();
    }
  }

  Future<String?> _applyPublic(
    GuidedPlan plan, {
    void Function(MeshWriteStep step)? onStep,
  }) async {
    if (plan.publicReset) {
      final off = await setPublicListen(false, onStep: onStep);
      if (off != null) return off;
      return setPublicListen(true, onStep: onStep);
    }
    if (plan.publicListen != null) {
      return setPublicListen(plan.publicListen!, onStep: onStep);
    }
    return null;
  }

  /// Put [want] on the connected radio. A backup of the current settings
  /// is saved before the first write. Null [GuidedApplyResult.error] means
  /// every setting read back as asked.
  Future<GuidedApplyResult> applyGuidedSetup(
    GuidedChoice want, {
    void Function(MeshWriteStep step)? onStep,
  }) async {
    final why = _guidedGate();
    if (why != null) return GuidedApplyResult(error: why);
    final invalid =
        validateLongName(want.longName) ??
        validateShortName(want.shortName) ??
        validateGuidedRegion(want.region) ??
        validateFrequencySlot(want.slot, want.region) ??
        validateHopLimit(want.hop);
    if (invalid != null) return GuidedApplyResult(error: invalid);
    final now = _guidedNow();
    final prev = radioBackup;
    final plan = buildGuidedPlan(
      now,
      want,
      sharingSecs: prev?.sharingSecs,
      sharingSmart: prev?.sharingSmart,
    );
    if (plan.missingChannel) {
      return const GuidedApplyResult(error: guidedMissingChannelText);
    }
    if (!plan.writes) {
      _rememberGuidedRadio(want);
      debugLog.add('radio', 'guided setup: already matched');
      return GuidedApplyResult(
        checks: checkGuided(now, want),
        alreadyMatched: true,
      );
    }
    var backupSaved = false;
    final encodedBefore = settings.radioBackup;
    Future<GuidedApplyResult> fail(String message) {
      debugLog.add('radio', 'guided setup failed: $message');
      return Future.value(
        GuidedApplyResult(
          checks: checkGuided(_guidedNow(), want),
          error: message,
          backupSaved: backupSaved,
        ),
      );
    }

    if (!plan.change.isEmpty) {
      final err = await changeRadioSettings(
        plan.change,
        onStep: onStep,
        publicListenBefore: now.publicListen,
      );
      backupSaved =
          settings.radioBackup != null && settings.radioBackup != encodedBefore;
      if (err != null) return fail(err);
      backupSaved = true;
    } else {
      final err = await _backupRadioNow(publicListen: now.publicListen);
      if (err != null) return fail(err);
      backupSaved = true;
    }
    final pub = await _applyPublic(plan, onStep: onStep);
    if (pub != null) return fail(pub);
    final checks = checkGuided(_guidedNow(), want);
    if (checks.any((c) => !c.ok)) {
      return fail(guidedMismatchMessage(checks));
    }
    _rememberGuidedRadio(want);
    debugLog.add('radio', 'guided setup saved');
    return GuidedApplyResult(checks: checks, backupSaved: backupSaved);
  }

  /// The radio that was just set up, added or updated in Saved radios.
  /// Names come from the wizard; the match-check reading comes from the
  /// settings the radio already sent. No extra radio traffic.
  void _rememberGuidedRadio(GuidedChoice want) {
    final id = radioDevice.deviceId;
    if (id == null) return;
    final r = _savedRadio(id) ?? _addSaved(id, want.longName.trim());
    final long = want.longName.trim();
    final short = want.shortName.trim();
    if (long.isNotEmpty) r.name = long;
    if (short.isNotEmpty) r.shortName = short;
    r.lastConnected = DateTime.now();
    final s = radioDevice.session;
    if (s != null) {
      r.nodeId = s.myNodeNum ?? r.nodeId;
      final rd = readingFromSession(s, DateTime.now());
      if (rd != null) r.reading = rd;
    }
    if (long.isNotEmpty) settings.radioName = long;
    unawaited(settingsStore.save(settings));
    notifyListeners();
  }

  /// The Done step: one short test ping. Null when the radio took it.
  Future<String?> sendGuidedPing() async {
    final err = await sendGuidedTestPing(
      radioDevice.session,
      ready: radioDevice.ready,
    );
    debugLog.add(
      'radio',
      err == null
          ? 'guided setup test ping sent'
          : 'guided setup test ping failed',
    );
    return err;
  }

  /// v2.6.8: feed the fixed home position into Trip geofences.
  void _feedTripHomeFence() {
    final t = trip;
    final home = homeLocation;
    if (t == null) return;
    final my = radioDevice.session?.myNodeNum;
    t.setHomeFence(pos: home?.point, nodeId: my ?? t.host.localId);
  }

  /// v2.6.8: public LongFast nodes never trigger geofence alerts.
  void syncFenceExclusions() {
    final t = trip;
    final sess = radioDevice.session;
    if (t == null || sess == null) return;
    t.fenceMonitor.excluded
      ..clear()
      ..addAll([
        for (final n in sess.nodes.values)
          if (sess.isPublicNode(n)) n.num,
      ]);
  }

  /// v2.6.6: stored home / base coordinates, when set.
  HomeCoords? get homeLocation {
    final la = settings.homeLat, lo = settings.homeLng;
    if (la == null || lo == null) return null;
    return HomeCoords(la, lo, alt: settings.homeAlt);
  }

  /// Position to use for distance when the radio (or home node) has no
  /// GPS fix: the radio's own node position, else the stored home
  /// location, else the phone GPS.
  GeoPoint? distanceOrigin({GeoPoint? phone}) {
    final sess = radioDevice.session;
    final me = sess?.myNodeNum;
    final own = me == null ? null : sess?.nodes[me];
    if (own?.lat != null && own?.lng != null) {
      return GeoPoint(own!.lat!, own.lng!);
    }
    final home = homeLocation;
    if (home != null) return home.point;
    return phone;
  }

  /// Link open Walkie channel [ch] to [ref]; [name] names a new channel
  /// ("Shared with Meshtastic" when the user made one). Null when done,
  /// else what is wrong.
  Future<String?> linkMeshChannel(int ch, MeshLink link, {String? name}) async {
    if (ch < 1 || ch > 16) return 'Pick a channel 1-16.';
    final other = walkieChannelFor(link.ref);
    if (other != null && other != ch) {
      return 'That Meshtastic channel is already shared with CH $other.';
    }
    settings.meshLinks[ch] = link;
    if (name != null && name.trim().isNotEmpty) {
      settings.channelNames[ch] = ChannelName(
        name.trim().length > 30 ? name.trim().substring(0, 30) : name.trim(),
        settings.channelNames[ch]?.emoji ?? '',
        DateTime.now().millisecondsSinceEpoch,
      );
    }
    await settingsStore.save(settings);
    debugLog.add('mesh', 'CH $ch shared with a Meshtastic channel');
    notifyListeners();
    return null;
  }

  /// Unlink CH [ch]; [removeFromRadio] also turns that channel off on the
  /// paired radio (secondary channels only). Null when done.
  Future<String?> unlinkMeshChannel(
    int ch, {
    bool removeFromRadio = false,
    void Function(MeshWriteStep step)? onStep,
  }) async {
    final link = settings.meshLinks[ch];
    if (link == null) return null;
    String? err;
    if (removeFromRadio) {
      final s = radioDevice.session;
      final i = s?.indexOf(link.ref);
      if (s == null) {
        err =
            'Unlinked, but the radio is not connected, so the channel is '
            'still on it.';
      } else if (i == null) {
        // Not on this radio: nothing to remove.
      } else if (i == 0) {
        err =
            'Unlinked. That is your radio\'s main channel, so it stays on '
            'the radio.';
      } else {
        try {
          await meshWriter().removeChannel(i, onStep: onStep);
        } on MeshWriteException catch (e) {
          err = 'Unlinked, but: ${e.message}';
        } catch (_) {
          err = 'Unlinked, but the radio did not take the change.';
        }
      }
    }
    settings.meshLinks.remove(ch);
    await settingsStore.save(settings);
    debugLog.add('mesh', 'CH $ch no longer shared with Meshtastic');
    notifyListeners();
    return err;
  }

  /// App phones heard over the radio recently (for Settings).
  int get radioPeers =>
      loraTransport.peerSignals.keys.where(loraTransport.canReach).length;

  /// Voice messages recorded longer ago than this arrive quietly.
  static const staleMessage = Duration(minutes: 10);

  void _onVoiceMessage(InboxEntry e) {
    final name = e.senderName.isEmpty ? nameOf(e.sender) : e.senderName;
    if (isMuted(e.sender)) {
      notifyListeners();
      return;
    }
    // Apps older than 1.5.2 send no time with a message and may keep
    // re-sending old ones, and anything older than 10 min is stale: keep it
    // in Voice messages, marked played, without a notification.
    final sent = e.sentAt;
    final age = sent == null ? null : DateTime.now().difference(sent);
    if (sent == null || age! > staleMessage) {
      playbackLog.add(
        'voice-msg-quiet',
        '$name #${e.sender} id ${e.msgId}: '
            '${sent == null ? 'older app (no time)' : '${age!.inMinutes} min old'}'
            ', filed without notification',
      );
      unawaited(_messengerFor(e)?.markPlayed(e));
      notifyListeners();
      return;
    }
    playbackLog.add(
      'voice-msg',
      '$name #${e.sender} id ${e.msgId}: arrived, notification only',
    );
    if (e.channel == friendScope) privateReply.heard(e.sender);
    if (foreground) {
      _notice('Voice message from $name (${formatDuration(e.durationMs)})');
    }
    bridge.showVoiceMessage(
      key: e.key,
      nid: e.notificationId,
      name: name,
      duration: formatDuration(e.durationMs),
      silent: silenced,
    );
    notifyListeners();
  }

  Future<void> playMessage(InboxEntry e, {String trigger = 'tap'}) async {
    final m = _messengerFor(e);
    if (m == null || transmitting || recording != null) return;
    if (playingKey == e.key) return; // already playing: never restart it
    playbackLog.add(
      'voice-msg',
      '${e.senderName.isEmpty ? nameOf(e.sender) : e.senderName} '
          '#${e.sender} id ${e.msgId}: play ($trigger)',
    );
    final body = await m.bodyOf(e);
    final clip = body == null ? null : VoiceClip.tryDecode(body);
    if (clip == null) {
      _notice(
        'That voice message could not be played. The recording may be '
        'damaged.',
      );
      return;
    }
    _stopReplay();
    playingKey = e.key;
    await m.markPlayed(e);
    if (settings.readReceipts) m.markRead(e.sender, e.msgId);
    notifyListeners();
    await _audio.playClip(clip.packets, fromPeer: e.sender);
    if (playingKey == e.key) playingKey = null;
    if (_talkingPrev.isEmpty) await _audio.setFocus(false);
    notifyListeners();
  }

  /// Stop a saved voice message / replay / "Play all missed" (leaving the
  /// Voice messages or History screen). Live talk is not affected.
  void stopSavedPlayback() {
    if (playingKey == null && playingTake == null && !playingAll) return;
    playbackLog.add('stop', 'Left the screen: saved playback stopped');
    _stopReplay();
    _audio.stopClip();
    playingKey = null;
    notifyListeners();
  }

  void stopPlayback() {
    _audio.stopClip();
    playingKey = null;
    notifyListeners();
  }

  /// Something is playing that the Stop button can stop.
  bool get playingSomething =>
      playingKey != null || playingTake != null || liveActive;

  /// Stop everything: voice message / replay playback, the "play all
  /// missed" queue, talking, recording and the mic itself.
  Future<void> stopAllAudio() async {
    // Live streams stay silent until that phone starts talking again.
    liveGate.silenceAll();
    _lastLiveAt = null;
    playbackLog.add('stop', 'Stop: everything stopped and silenced');
    _stopReplay();
    _resumeAt.clear();
    _audio.stopClip();
    playingKey = null;
    if (privateTalkTo != null) await talkToFriend(privateTalkTo!, false);
    if (transmitting) await pushToTalk(false);
    if (recording != null) await stopRecording(cancel: true);
    await _audio.forceStopTransmit();
    // Whatever is still queued in the speaker goes too.
    await _audio.flushSpeaker();
    await _audio.setFocus(false);
    notifyListeners();
  }

  /// Settings > "Clear all messages and queues": nothing queued is sent or
  /// played again; voice messages and missed talk are deleted.
  Future<void> clearAllMessages() async {
    await stopAllAudio();
    await messenger?.clearAll(deleteInbox: true);
    await friendMessenger?.clearAll(deleteInbox: true);
    await history?.clearAll();
    playbackLog.add('cleared', 'All messages, queues and missed talk cleared');
    _notice('All voice messages, queues and missed talk cleared.');
    notifyListeners();
  }

  /// One time after updating to 1.5.2: drop every queued message (so this
  /// phone never re-sends an old one) and count everything received or
  /// recorded so far as played / seen (so nothing old plays or pops up).
  Future<void> _migrate152() async {
    try {
      final marker = File(
        '${(await _messageDir()).parent.path}/migrated_1_5_2',
      );
      if (await marker.exists()) return;
      await messenger?.clearAll();
      await friendMessenger?.clearAll();
      history?.markEverythingHeard();
      await marker.writeAsString(DateTime.now().toIso8601String());
      playbackLog.add('cleared', '1.5.2 update: old queues cleared');
    } catch (_) {}
  }

  Future<void> deleteMessage(InboxEntry e) async {
    if (playingKey == e.key) stopPlayback();
    await _messengerFor(e)?.deleteReceived(e);
    notifyListeners();
  }

  Future<void> cancelOutgoing(int msgId) async {
    await messenger?.cancel(msgId);
    await friendMessenger?.cancel(msgId);
    notifyListeners();
  }

  // ================================================================ v1.5

  /// Scope used for friend voice messages / chats (not a real channel).
  static const friendScope = 0x40000;

  late final FriendLinks friendLinks;
  Messenger? friendMessenger;
  ChatStore? chats;

  // ------------------------------------------------------------- hello x

  Map<String, Object?> _helloExtras() {
    final n = settings.channelNames[scope];
    return {
      'v': featureLevel,
      'bt': ?batteryPct,
      if (n != null && !n.isEmpty) ...{
        'cn': n.name,
        'ce': n.emoji,
        'ct': n.updated,
      },
      if (!settings.showInWhosWhere) 'hw': 0,
      'kx': ?peerBox?.publicKey,
      if (isPrivate && settings.channelAdmins[scope] == nodeId) 'adm': 1,
      if (isPrivate &&
          settings.channelAdmins[scope] == nodeId &&
          settings.announceScopes.contains(scope))
        'ann': 1,
    };
  }

  /// Learn the channel name / admin / announcement mode from presence.
  void _adoptChannelInfo(List<Peer> list) {
    var dirty = false;
    final admin = settings.channelAdmins[scope];
    for (final p in list) {
      if (p.channel != scope) continue;
      final x = p.info;
      // Admin: trust the first phone that claims it (see README).
      if (isPrivate && admin == null && x['adm'] == 1) {
        settings.channelAdmins[scope] = p.id;
        dirty = true;
      }
      if (isPrivate && settings.channelAdmins[scope] == p.id) {
        _annSeen[scope] = x['ann'] == 1;
      }
      final t = (x['ct'] as num?)?.toInt();
      final cn = x['cn'], ce = x['ce'];
      if (t == null || cn is! String || ce is! String) continue;
      final adminNow = settings.channelAdmins[scope];
      if (isPrivate && adminNow != null && adminNow != p.id) continue;
      final mine = settings.channelNames[scope];
      if (mine == null || t > mine.updated) {
        settings.channelNames[scope] = ChannelName(
          cn.length > 30 ? cn.substring(0, 30) : cn,
          ce.length > 8 ? ce.substring(0, 8) : ce,
          t,
        );
        dirty = true;
      }
    }
    if (dirty) {
      _syncGroupRecord();
      unawaited(settingsStore.save(settings));
    }
  }

  final Map<int, bool> _annSeen = {};

  /// Name + emoji of the current channel, or null.
  ChannelName? get channelName {
    final n = settings.channelNames[scope];
    return n == null || n.isEmpty ? null : n;
  }

  ChannelName? channelNameOf(int scope) {
    final n = settings.channelNames[scope];
    return n == null || n.isEmpty ? null : n;
  }

  /// "🔥 Family" or "CH 3".
  String get channelTitle {
    final g = currentGroup;
    if (g != null && g.label.isNotEmpty) return g.label;
    final n = channelName;
    if (n == null) return channelLabel;
    return [n.emoji, n.name].where((s) => s.isNotEmpty).join(' ');
  }

  Future<void> setChannelName(String name, String emoji) async {
    if (isPrivate && adminId != null && !isAdmin) {
      _notice('Only the channel admin can rename this channel.');
      return;
    }
    final n = name.trim(), e = emoji.trim();
    settings.channelNames[scope] = ChannelName(
      n.length > 30 ? n.substring(0, 30) : n,
      e.length > 8 ? e.substring(0, 8) : e,
      DateTime.now().millisecondsSinceEpoch,
    );
    _syncGroupRecord();
    await settingsStore.save(settings);
    await manager.sendHello();
    whosWhere.announceSoon();
    _updateServiceText();
    notifyListeners();
  }

  // ------------------------------------------------------------- admin

  int? get adminId => isPrivate ? settings.channelAdmins[scope] : null;
  bool get isAdmin => adminId == nodeId;

  /// Only the admin may talk on this channel.
  bool get announcementMode {
    if (!isPrivate) return false;
    if (isAdmin) return settings.announceScopes.contains(scope);
    return _annSeen[scope] ?? false;
  }

  /// Make me admin of the current private channel (the creator does this
  /// when setting it up).
  Future<void> claimAdmin() async {
    if (!isPrivate) return;
    settings.channelAdmins[scope] = nodeId;
    _syncGroupRecord();
    await settingsStore.save(settings);
    await manager.sendHello();
    notifyListeners();
  }

  Future<void> setAnnouncementMode(bool on) async {
    if (!isAdmin) return;
    if (on) {
      settings.announceScopes.add(scope);
    } else {
      settings.announceScopes.remove(scope);
    }
    await settingsStore.save(settings);
    await manager.sendHello();
    notifyListeners();
  }

  final Map<int, Completer<void>> _rekeyAcks = {};
  final Set<int> _rekeysHandled = {};
  bool kicking = false;

  /// How the new passcode reaches [member] in [kick] (v1.9.4); see
  /// [Rekey] for the ways (`friend`, `key`, `legacy`, `conflict`).
  ({Map<String, Object?>? x, String how}) rekeyFor(
    int member,
    String passcode,
    int rid,
    int removed,
  ) {
    final p = manager.peer(member);
    return Rekey.build(
      from: nodeId,
      to: member,
      rid: rid,
      passcode: passcode,
      removed: removed,
      toFeature: p?.feature ?? 0,
      toKx: p?.kxSeen ?? const {},
      box: peerBox,
      friendSecret: friendLinks.friend(member)?.key.secret,
    );
  }

  /// The new passcode in a rekey from [from] (our admin), or null.
  String? passcodeFromRekey(int from, ControlMessage m) {
    final rid = m.id;
    if (rid == null) return null;
    return Rekey.open(
      from: from,
      me: nodeId,
      rid: rid,
      x: m.x,
      fromKx: manager.peer(from)?.kxSeen ?? const {},
      box: peerBox,
      friendSecret: friendLinks.friend(from)?.key.secret,
      minLength: Passcodes.minJoin,
    );
  }

  /// Remove [peerId] from this private channel: everyone else moves to a
  /// new random passcode, delivered to each phone separately (v1.9.4, see
  /// [rekeyFor]); the removed phone is not told it and cannot read it.
  Future<void> kick(int peerId) async {
    if (!isAdmin || kicking) return;
    final g = currentGroup;
    if (g == null) return;
    final oldScope = scope;
    final members = manager.reachablePeersOn(oldScope)..remove(peerId);
    final kickedName = nameOf(peerId);
    kicking = true;
    notifyListeners();
    final pass = _randomPasscode();
    final rid = Random().nextInt(0x7FFFFFFF) + 1;
    final acked = <int>{};
    final legacy = <int>{};
    final unsafe = <int>{};
    try {
      await Future.wait([
        for (final m in members)
          () async {
            final r = rekeyFor(m, pass, rid, peerId);
            debugLog.add('admin', 'rekey to #$m: ${r.how}');
            if (r.x == null) {
              unsafe.add(m);
              return;
            }
            if (r.how == 'legacy') legacy.add(m);
            final done = Completer<void>();
            final key = rid ^ m;
            _rekeyAcks[key] = done;
            for (var i = 0; i < 10 && !done.isCompleted; i++) {
              await manager.sendControlTo(
                m,
                ControlMessage(ControlKind.rekey, to: m, id: rid, x: r.x!),
              );
              await Future.any([
                done.future,
                Future<void>.delayed(const Duration(seconds: 1)),
              ]);
            }
            _rekeyAcks.remove(key);
            if (done.isCompleted) acked.add(m);
          }(),
      ]);
      final name = settings.channelNames[oldScope];
      final ann = settings.announceScopes.contains(oldScope);
      _keys.remove(g.keyId);
      g.secret = pass;
      await settingsStore.save(settings);
      await _enter(group: g);
      settings.channelAdmins[scope] = nodeId;
      if (name != null) settings.channelNames[scope] = name;
      if (ann) settings.announceScopes.add(scope);
      await chats?.rename(
        channelConversation(oldScope),
        channelConversation(scope),
      );
      await settingsStore.save(settings);
      await manager.sendHello();
      final missed = members.difference(acked);
      final parts = <String>[
        missed.isEmpty
            ? 'Removed $kickedName. ${acked.length} phones moved to the new '
                  'code.'
            : 'Removed $kickedName. Not confirmed: '
                  '${missed.map(nameOf).join(', ')}. Give them the new '
                  'code (tap the lock).',
      ];
      final old = legacy.intersection(acked);
      if (old.isNotEmpty) {
        parts.add(
          '${old.map(nameOf).join(', ')} ${old.length == 1 ? 'has' : 'have'} '
          'an older app and got it the old way, which $kickedName could '
          'read. Update their app; the next removal is private for them '
          'too.',
        );
      }
      if (unsafe.isNotEmpty) {
        parts.add(
          'Two phones claimed to be ${unsafe.map(nameOf).join(', ')}, so '
          'nothing was sent to them.',
        );
      }
      _notice(parts.join(' '));
    } finally {
      kicking = false;
      notifyListeners();
    }
  }

  static String _randomPasscode() => Passcodes.generate();

  Future<void> _onRekey(InboundControl c) async {
    final m = c.message;
    final rid = m.id;
    if (rid == null) return;
    if (m.kind == ControlKind.rekeyAck) {
      _rekeyAcks[rid ^ c.peerId]?.complete();
      return;
    }
    // A new passcode from our admin, for the channel we are on.
    if (!isPrivate || c.channel != scope || adminId != c.peerId) return;
    final pc = passcodeFromRekey(c.peerId, m);
    if (pc == null) return;
    final ack = ControlMessage(ControlKind.rekeyAck, to: c.peerId, id: rid);
    await manager.sendControlTo(c.peerId, ack);
    if (!_rekeysHandled.add(rid)) return;
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await manager.sendControlTo(c.peerId, ack);
    final g = currentGroup;
    if (g == null) return;
    final oldScope = scope, admin = c.peerId;
    final name = settings.channelNames[oldScope];
    _keys.remove(g.keyId);
    g.secret = pc;
    await settingsStore.save(settings);
    await _enter(group: g);
    settings.channelAdmins[scope] = admin;
    if (name != null) settings.channelNames[scope] = name;
    await chats?.rename(
      channelConversation(oldScope),
      channelConversation(scope),
    );
    await settingsStore.save(settings);
    _notice(
      '${nameOf(admin)} (admin) changed the code of $channelTitle; '
      'you were moved automatically.',
    );
  }

  // ------------------------------------- private security (v1.9.4)

  /// Direct link setup (dx) sealed to the other phone's own key when it
  /// has one (v1.9.4), so nobody else in the relay room (a hidden listener
  /// on a public channel, a removed member on a private one) learns its
  /// addresses or link tokens. Phones on older apps get it as before. And
  /// a link is only started for / accepted from phones we have heard a
  /// hello from.
  void _wrapDirectSignals() {
    final d = _relay.direct!;
    d.signal = (to, x) =>
        unawaited(manager.sendDirectSignal(to, sealDirectSignal(to, x)));
    manager.onDirectSignal = (from, x) {
      final open = openDirectSignal(from, x);
      if (open == null) return;
      final op = open['op'];
      if ((op == 'o' || op == 'r') &&
          (manager.peer(from)?.feature ?? 0) < directFeature) {
        return; // never heard its hello: not in the people list
      }
      d.onSignal(from, open);
    };
  }

  /// [x] sealed for [to] (`{e, pk}`), or [x] unchanged for older phones.
  Map<String, Object?> sealDirectSignal(int to, Map<String, Object?> x) {
    final p = manager.peer(to);
    return DirectSeal.seal(
      from: nodeId,
      to: to,
      x: x,
      toFeature: p?.feature ?? 0,
      toKx: p?.kxSeen ?? const {},
      box: peerBox,
    );
  }

  /// The dx payload from [from], opened if sealed; null if it does not open.
  Map<String, Object?>? openDirectSignal(int from, Map<String, Object?> x) =>
      DirectSeal.open(
        from: from,
        me: nodeId,
        x: x,
        fromKx: manager.peer(from)?.kxSeen ?? const {},
        box: peerBox,
      );

  void _onRoster((RelayTransport, RelayRoster) e) {
    final heard = <String>{
      nodeId.toRadixString(16),
      for (final p in peers)
        if (p.channel == scope) p.id.toRadixString(16),
      for (final id in settings.blocked.keys) id.toRadixString(16),
      // v1.9.5: announced LoRa gateways are visible, not unknown.
      for (final id in manager.gatewayIds) id.toRadixString(16),
    };
    listenerWatch.update(e.$1, e.$2, heard);
    _refreshListeners();
  }

  void _refreshListeners() {
    final n = listenerWatch.count(DateTime.now());
    if (n == hiddenListeners) return;
    debugLog.add(
      'people',
      '$n unknown listener(s) in relay room ${RelayTransport.roomFor(scope)}',
    );
    hiddenListeners = n;
    notifyListeners();
  }

  /// Alert when someone joins (v1.9.4): on by default for private
  /// channels, off for open ones (Settings).
  bool get joinAlertOn =>
      isPrivate ? settings.joinAlertPrivate : settings.joinAlertPublic;

  Future<void> setJoinAlert({bool? private, bool? public}) async {
    if (private != null) settings.joinAlertPrivate = private;
    if (public != null) settings.joinAlertPublic = public;
    notifyListeners();
    await settingsStore.save(settings);
  }

  void _checkJoins(List<Peer> list) {
    final now = DateTime.now();
    final before = {
      for (final p in peers)
        if (p.channel == scope) p.id,
    };
    final fresh = [
      for (final p in list)
        if (p.channel == scope &&
            !before.contains(p.id) &&
            !isBlocked(p.id) &&
            // Back after a short drop-out: not a new join.
            !_left.containsKey(p.id))
          p,
    ];
    if (fresh.isEmpty || !started || !joinAlertOn) return;
    if (now.isBefore(_joinQuietUntil)) return;
    final names = <String>[];
    int? first;
    for (final p in fresh) {
      final last = _joinAlerted[p.id];
      if (last != null && now.difference(last) < const Duration(minutes: 10)) {
        continue;
      }
      _joinAlerted[p.id] = now;
      names.add(p.displayName);
      first ??= p.id;
    }
    if (names.isEmpty) return;
    final text = '${names.join(', ')} joined $channelTitle';
    lastJoinAlert = (text: text, at: now);
    debugLog.add('people', 'join alert: $text');
    _notice(isPrivate ? '\u{1F512} $text' : text);
    if (foreground && bridge.supported && !silenced) {
      unawaited(
        bridge
            .beep(from: first!, name: names.first, notify: false)
            .catchError((_) {}),
      );
    }
  }

  /// Name of open channel number [ch] as this phone knows it.
  ChannelName? nameForChannel(int ch) => channelNameOf(ch);

  // -------------------------------------------------------- mute / block

  bool isMuted(int id) => settings.muted.contains(id);
  bool isBlocked(int id) => settings.blocked.containsKey(id);

  Future<void> setMuted(int id, bool on) async {
    if (on) {
      settings.muted.add(id);
      _audio.peerStopped(id);
    } else {
      settings.muted.remove(id);
    }
    notifyListeners();
    await settingsStore.save(settings);
  }

  Future<void> setBlocked(int id, bool on, {String? name}) async {
    if (on) {
      settings.blocked[id] = name ?? nameOf(id);
      _audio.peerStopped(id);
    } else {
      settings.blocked.remove(id);
    }
    manager.blocked
      ..clear()
      ..addAll(settings.blocked.keys);
    notifyListeners();
    await settingsStore.save(settings);
  }

  // ------------------------------------------------------------- friends

  List<Friend> get friends => friendLinks.friends;
  bool isFriend(int id) => friendLinks.isFriend(id);
  bool friendOnline(int id) => friendLinks.isOnline(id);

  /// "Wi-Fi", "Bluetooth", "Internet", "phone mesh (2 hops)", "radio" or
  /// null when not reachable.
  String? friendVia(int id) => friendLinks.pathTo(id)?.label;

  /// Friend chat header line (v1.8.3, see [friendStatusLineFor]).
  String friendStatusLine(int id) => friendStatusLineFor(
    friendLinks.statusOf(id),
    DateTime.now(),
    name: friendName(id),
  );

  /// Not reachable now but heard privately within the last two minutes.
  bool friendRecentlyHeard(int id) {
    final s = friendLinks.statusOf(id);
    final t = s.lastHeard;
    return !s.connected &&
        t != null &&
        DateTime.now().difference(t) <= FriendLinks.recentFor;
  }

  int get onlineFriends => friends.where((f) => friendOnline(f.id)).length;

  /// Friend requests waiting for an answer.
  final List<FriendRequest> friendRequests = [];
  final _friendRequestStream = StreamController<FriendRequest>.broadcast();
  Stream<FriendRequest> get friendRequestStream => _friendRequestStream.stream;

  final Map<int, ({SimpleKeyPair kp, int id, DateTime at})> _outgoingReqs = {};

  /// Ask [peerId] (on this channel, in reach) to be friends. They see a
  /// prompt; if they accept, both phones get the same pair key.
  Future<void> requestFriend(int peerId) async {
    final p = manager.peer(peerId);
    if (p == null || !manager.isReachable(peerId)) {
      _notice('${nameOf(peerId)} is out of reach.');
      return;
    }
    if (!p.supportsChat) {
      _notice('${nameOf(peerId)} needs to update the app (1.5 or newer).');
      return;
    }
    final kp = await PairKey.newKeyPair();
    final pk = await PairKey.publicKeyOf(kp);
    final rid = Random().nextInt(0x7FFFFFFF) + 1;
    _outgoingReqs[peerId] = (kp: kp, id: rid, at: DateTime.now());
    for (var i = 0; i < 3; i++) {
      if (_outgoingReqs[peerId]?.id != rid) return;
      await manager.sendControlTo(
        peerId,
        ControlMessage(
          ControlKind.friendReq,
          to: peerId,
          name: name,
          id: rid,
          x: {'pk': pk},
        ),
      );
      if (i == 0) _notice('Friend request sent to ${nameOf(peerId)}.');
      await Future<void>.delayed(const Duration(milliseconds: 1200));
    }
  }

  Future<void> _onFriendControl(InboundControl c) async {
    final m = c.message;
    final rid = m.id;
    final pk = m.x['pk'];
    switch (m.kind) {
      case ControlKind.friendReq:
        if (rid == null || pk is! String) return;
        if (friendRequests.any((r) => r.from == c.peerId && r.id == rid)) {
          return;
        }
        friendRequests.removeWhere((r) => r.from == c.peerId);
        final r = FriendRequest(
          from: c.peerId,
          name: (m.name?.isNotEmpty ?? false) ? m.name! : nameOf(c.peerId),
          id: rid,
          publicKey: pk,
          at: DateTime.now(),
        );
        friendRequests.add(r);
        if (!_friendRequestStream.isClosed) _friendRequestStream.add(r);
        if (!foreground) {
          await bridge.showInfo(
            nid: 0x30000 + (c.peerId & 0xFFFF),
            title: 'Friend request from ${r.name}',
            text: 'Open Stalkie Talkie to accept or decline.',
          );
        }
        notifyListeners();
      case ControlKind.friendAcc:
        final o = _outgoingReqs[c.peerId];
        if (o == null || o.id != rid || pk is! String) return;
        _outgoingReqs.remove(c.peerId);
        final key = await PairKey.agree(o.kp, pk, nodeId, c.peerId);
        await _addFriend(
          c.peerId,
          (m.name?.isNotEmpty ?? false) ? m.name! : nameOf(c.peerId),
          key,
        );
        _notice(
          '${nameOf(c.peerId)} accepted. Safety code ${key.safetyCode} '
          '(should match on both phones).',
        );
      case ControlKind.friendDec:
        final o = _outgoingReqs[c.peerId];
        if (o == null || o.id != rid) return;
        _outgoingReqs.remove(c.peerId);
        _notice('${nameOf(c.peerId)} declined the friend request.');
      default:
        return;
    }
  }

  /// Answer a friend request. Returns the safety code when accepted.
  Future<String?> answerFriendRequest(FriendRequest r, bool accept) async {
    friendRequests.remove(r);
    notifyListeners();
    if (!accept) {
      await manager.sendControlTo(
        r.from,
        ControlMessage(ControlKind.friendDec, to: r.from, id: r.id),
      );
      return null;
    }
    final kp = await PairKey.newKeyPair();
    final pk = await PairKey.publicKeyOf(kp);
    final key = await PairKey.agree(kp, r.publicKey, nodeId, r.from);
    final msg = ControlMessage(
      ControlKind.friendAcc,
      to: r.from,
      name: name,
      id: r.id,
      x: {'pk': pk},
    );
    await _addFriend(r.from, r.name, key);
    for (var i = 0; i < 3; i++) {
      await manager.sendControlTo(r.from, msg);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    return key.safetyCode;
  }

  Future<void> _addFriend(int id, String name, PairKey key) async {
    settings.friends.removeWhere((f) => f.id == id);
    settings.friends.add(
      Friend(id: id, name: name, key: key, added: DateTime.now()),
    );
    friendLinks.setFriends(settings.friends);
    await settingsStore.save(settings);
    unawaited(friendLinks.sendPresence());
    notifyListeners();
  }

  Future<void> removeFriend(int id) async {
    settings.friends.removeWhere((f) => f.id == id);
    friendLinks.setFriends(settings.friends);
    await settingsStore.save(settings);
    notifyListeners();
  }

  PairKey? _qrPending;
  Timer? _qrExpiry;

  /// Text for "my friend QR": valid for 10 minutes, for one scan.
  String friendQrText({Duration validFor = const Duration(minutes: 10)}) {
    final code = PairKey.randomSecret();
    final key = PairKey.fromQrCode(code, nodeId);
    final old = _qrPending;
    if (old != null) friendLinks.removePending(old);
    _qrPending = key;
    friendLinks.addPending(key);
    unawaited(friendLinks.sendPresence());
    _qrExpiry?.cancel();
    _qrExpiry = Timer(validFor, () {
      friendLinks.removePending(key);
      if (_qrPending == key) _qrPending = null;
    });
    return PairKey.qrText(ownerId: nodeId, ownerName: name, code: code);
  }

  /// Someone's friend QR was scanned. Returns an error text, or null.
  Future<String?> addFriendFromQr(String text) async {
    final q = PairKey.parseQr(text);
    if (q == null) return 'That is not a Stalkie Talkie friend code.';
    if (q.id == nodeId) return 'That is your own code.';
    await _addFriend(
      q.id,
      q.name.isEmpty ? callSignFor(q.id) : q.name,
      PairKey.fromQrCode(q.code, q.id),
    );
    _notice('Added ${q.name}. They see you as soon as you are both online.');
    return null;
  }

  Future<void> _onPaired((int, String, PairKey) e) async {
    final (id, n, key) = e;
    friendLinks.removePending(key);
    if (_qrPending == key) _qrPending = null;
    await _addFriend(id, n.isEmpty ? callSignFor(id) : n, key);
    _notice(
      '${n.isEmpty ? callSignFor(id) : n} scanned your code: friends now.',
    );
  }

  String friendName(int id) => friendLinks.friend(id)?.name ?? nameOf(id);

  // ------------------------------------------------- private talk (1:1)

  /// Friend we are talking to privately right now.
  int? privateTalkTo;
  final Map<int, Timer> _friendTalkTimers = {};

  /// Friends whose private talk is playing now.
  Set<int> get friendsTalking => _friendTalkTimers.keys.toSet();

  Future<void> talkToFriend(int id, bool down) async {
    if (down) {
      if (transmitting || recording != null) return;
      // Private talk only ever goes out sealed with the pair key over the
      // friend link; there is no fallback to the channel.
      if (!canTalkPrivately(id)) {
        _notice(
          friendLinks.isFriend(id) && friendLinks.radioPathTo(id)
              ? '${friendName(id)} is only reachable over the radio: send a '
                    'voice message (up to 8 s) instead.'
              : friendLinks.isFriend(id)
              ? '${friendName(id)} is out of reach. Send a voice message '
                    "instead: it will send when they're back."
              : 'No Direct chat with ${friendName(id)} yet: you are not '
                    'friends on both phones.',
        );
        return;
      }
      if (friendLinks.needsUpdate(id)) {
        // Older apps answer private talk with their big button, which
        // goes to the whole channel.
        _notice(
          '${friendName(id)} needs to update the app to use Direct chat talk.',
        );
        return;
      }
      privateTalkTo = id;
      transmitting = true;
      _stopReplay();
      _audio.stopClip();
      playingKey = null;
      notifyListeners();
      try {
        await _audio.startTransmit(_sendPrivate);
      } catch (e) {
        _setError(_micError(e));
        privateTalkTo = null;
        transmitting = false;
        notifyListeners();
      }
    } else {
      if (privateTalkTo == null) return;
      try {
        await _audio.stopTransmit(_sendPrivate);
      } catch (_) {}
      privateTalkTo = null;
      transmitting = false;
      talkLatched = false;
      notifyListeners();
    }
  }

  /// The friend is paired (pair key) and reachable on a path that carries
  /// live audio (a direct link or the phone mesh; never the radio).
  bool canTalkPrivately(int id) =>
      friendLinks.friend(id) != null && friendLinks.canTalkLive(id);

  void _sendPrivate(Uint8List opus) {
    final id = privateTalkTo;
    if (id == null || !transmitting) return;
    manager.noteTraffic();
    unawaited(
      friendLinks.send(
        id,
        friendLinks.frame(
          FrameType.audio,
          opus,
          seq: friendLinks.nextAudioSeq(),
        ),
      ),
    );
  }

  void _onFriendFrame(FriendInbound f) {
    manager.noteTraffic(); // friend talk / chat: leave idle at once
    if (f.frame.type != FrameType.audio) return;
    final id = f.friendId;
    final why = liveGate.admit(-1 - id, f.frame.payload, talking: null);
    if (why != null) {
      playbackLog.stream(
        'fr$id',
        'private-blocked',
        '${friendName(id)} #$id via ${f.via.name}: $why',
      );
      return;
    }
    if (transmitting || recording != null || isMuted(id)) return;
    if (!settings.autoPlay) {
      playbackLog.stream(
        'fr$id',
        'private-held',
        '${friendName(id)} #$id: auto-play off',
      );
      return;
    }
    playbackLog.stream(
      'fr$id',
      'private',
      '${friendName(id)} #$id via ${f.via.name}',
    );
    _lastLiveAt = DateTime.now();
    if (_audio.playingClip) {
      _stopReplay();
      _audio.stopClip();
      playingKey = null;
    }
    final isNew = !_friendTalkTimers.containsKey(id);
    _friendTalkTimers[id]?.cancel();
    _friendTalkTimers[id] = Timer(const Duration(milliseconds: 800), () {
      _friendTalkTimers.remove(id);
      _audio.talkerActive =
          _talkingPrev.isNotEmpty || _friendTalkTimers.isNotEmpty;
      _audio.peerStopped(id);
      bridge.cancelTalking(id);
      if (_talkingPrev.isEmpty && _friendTalkTimers.isEmpty) {
        _audio.setFocus(false);
      }
      notifyListeners();
    });
    if (isNew) {
      _audio.talkerActive = true;
      _audio.setFocus(true);
      if (!foreground) {
        bridge.showTalking(
          peer: id,
          name: friendName(id),
          channel: isPrivate ? 0 : channel,
          friend: true,
        );
      }
      notifyListeners();
    }
    if (privateReply.target != id) {
      privateReply.heard(id);
      notifyListeners();
    } else {
      privateReply.heard(id);
    }
    _audio.play(id, f.frame.seq, f.frame.payload);
  }

  // ---------------------------------------------------------------- chat

  /// Chat for the current channel.
  String get channelChat => channelConversation(scope);

  int get unreadChannelChat => chats?.unread(channelChat) ?? 0;
  int unreadFriendChat(int id) => chats?.unread(friendConversation(id)) ?? 0;
  int get unreadFriendChats =>
      chats?.unreadWhere((c) => c.startsWith('f')) ?? 0;

  List<ChatMessage> chatMessages(String conv) =>
      chats?.messages(conv) ?? const [];

  Future<void> markChatRead(String conv) async {
    final store = chats;
    if (store == null) return;
    await store.markRead(conv);
    // Read receipts (v1.8.3): the friend's messenger for friend chats.
    final list = await store.takeUnreceipted(conv);
    if (!settings.readReceipts || list.isEmpty) return;
    final m = friendOf(conv) != null ? friendMessenger : messenger;
    for (final x in list) {
      m?.markRead(x.sender, x.id);
    }
  }

  int? friendOf(String conv) =>
      conv.startsWith('f') ? int.tryParse(conv.substring(1)) : null;

  String chatTitle(String conv) {
    final f = friendOf(conv);
    if (f != null) return friendName(f);
    final s = int.tryParse(conv.substring(1)) ?? 0;
    if (s == scope) return channelTitle;
    final gg = groupForScope(s);
    if (gg != null) return gg.label;
    final n = channelNameOf(s);
    return n != null ? '${n.emoji} ${n.name}'.trim() : labelFor(s);
  }

  /// Phones here that cannot see chats (older app versions).
  List<Peer> get peersWithoutChat => [
    for (final p in peers)
      if (p.channel == scope && !p.supportsChat) p,
  ];

  Future<ChatMessage?> _sendChat(
    String conv,
    ChatBody body, {
    ChatBody? bleBody,
    bool quiet = false,
  }) async {
    final friend = friendOf(conv);
    final m = friend != null ? friendMessenger : messenger;
    final store = chats;
    if (m == null || store == null) return null;
    if (friend == null && conv != channelChat) {
      _notice('Switch to that channel to chat there.');
      return null;
    }
    final e = await m.sendChat(
      body,
      toPeer: friend,
      channel: friend != null ? friendScope : scope,
      bleBody: bleBody,
    );
    final msg = ChatMessage.fromBody(
      body,
      id: e.msgId,
      sender: nodeId,
      senderName: name,
      mine: true,
      at: DateTime.now(),
    );
    await store.add(conv, msg, photo: body.data);
    if (!quiet) {
      if (friend != null && !friendLinks.isOnline(friend)) {
        _notice(
          "${friendName(friend)} is out of reach: your message will send when "
          "they're back (up to 24 h).",
        );
      } else if (friend == null && e.recipients.isEmpty) {
        _notice(
          peersWithoutChat.isNotEmpty
              ? 'Saved. Phones here need app 1.5 or newer to see chats.'
              : 'Saved. It is delivered to the first phones on $channelTitle '
                    '(up to 24 h).',
        );
      }
    }
    notifyListeners();
    return msg;
  }

  Future<void> sendChatText(String conv, String text) async {
    final t = text.trim();
    if (t.isEmpty) return;
    await _sendChat(
      conv,
      ChatBody.text(
        t.length > 2000 ? t.substring(0, 2000) : t,
        sentAt: DateTime.now(),
      ),
    );
  }

  /// Compress (<= 150 KB) and send a photo; Bluetooth gets a thumbnail.
  Future<void> sendPhoto(String conv, Uint8List raw) async {
    final p = await preparePhoto(raw);
    if (p == null) {
      _notice('That picture could not be read.');
      return;
    }
    final body = ChatBody(
      type: ChatType.photo,
      data: p.jpeg,
      width: p.width,
      height: p.height,
      sentAt: DateTime.now(),
    );
    await _sendChat(
      conv,
      body,
      bleBody: body.copyWith(data: p.thumbnail, thumbnailOnly: true),
    );
  }

  Future<({double lat, double lng, double? acc})?> _locate() async {
    try {
      if (!await Permission.locationWhenInUse.isGranted &&
          !(await Permission.locationWhenInUse.request()).isGranted) {
        noticeFriendly(friendlyCause(ErrorCause.locationDenied));
        return null;
      }
    } catch (_) {}
    final l = await bridge.getLocation();
    if (l == null) noticeFriendly(friendlyCause(ErrorCause.locationOff));
    return l;
  }

  final Map<String, _LiveShare> _live = {};
  bool isSharingLive(String conv) => _live.containsKey(conv);
  DateTime? liveUntil(String conv) => _live[conv]?.until;

  /// Share where I am now; with [live], keep updating it every 30 s for
  /// that long (while the app runs).
  Future<void> shareLocation(String conv, {Duration? live}) async {
    final l = await _locate();
    if (l == null) return;
    if (live != null && !powerPlan.liveLocation) {
      _notice(
        'Live location is off in Offline power save. Sent where you are now.',
      );
      live = null;
    }
    if (live == null) {
      await _sendChat(
        conv,
        ChatBody(
          type: ChatType.location,
          lat: l.lat,
          lng: l.lng,
          accuracy: l.acc,
          sentAt: DateTime.now(),
        ),
      );
      return;
    }
    await stopLiveLocation(conv, announce: false);
    final share = _LiveShare(
      Random().nextInt(0x7FFFFFFF) + 1,
      DateTime.now().add(live),
    );
    _live[conv] = share;
    await _sendLive(conv, share, l);
    share.timer = Timer.periodic(const Duration(seconds: 30), (_) async {
      if (DateTime.now().isAfter(share.until) ||
          (friendOf(conv) == null && conv != channelChat)) {
        await stopLiveLocation(conv);
        return;
      }
      final l = await bridge.getLocation();
      if (l != null && _live[conv] == share) await _sendLive(conv, share, l);
    });
    notifyListeners();
  }

  Future<void> _sendLive(
    String conv,
    _LiveShare s,
    ({double lat, double lng, double? acc}) l, {
    DateTime? until,
  }) async {
    // Only the newest position matters: drop an older update that has
    // not gone out yet.
    final prev = s.lastMsgId;
    if (prev != null) {
      final m = friendOf(conv) != null ? friendMessenger : messenger;
      final e = m?.outbox.byId(prev);
      if (e != null && e.delivered.isEmpty) await m!.cancel(prev);
    }
    final msg = await _sendChat(
      conv,
      ChatBody(
        type: ChatType.location,
        lat: l.lat,
        lng: l.lng,
        accuracy: l.acc,
        liveUntil: until ?? s.until,
        liveId: s.liveId,
        sentAt: DateTime.now(),
      ),
      quiet: s.lastMsgId != null,
    );
    s.lastMsgId = msg?.id;
    s.last = l;
  }

  Future<void> stopLiveLocation(String conv, {bool announce = true}) async {
    final s = _live.remove(conv);
    if (s == null) return;
    s.timer?.cancel();
    final l = s.last;
    if (announce && l != null) {
      await _sendLive(conv, s, l, until: DateTime.now());
    }
    notifyListeners();
  }

  Future<void> openMap(ChatMessage m) async {
    final url = m.mapsUrl;
    if (url == null) return;
    if (!await bridge.openUrl(url)) _notice(url);
  }

  Future<Uint8List?> chatPhoto(ChatMessage m) =>
      chats?.photo(m) ?? Future.value(null);

  Future<void> _onChat(ChatArrival a, {required bool friend}) async {
    final store = chats;
    if (store == null) return;
    // A late relay copy and a LoRa copy share a message id. Drop the second
    // before it reaches the chat store.
    if (store.contains(a.sender, a.msgId)) return;
    if (a.body.type == ChatType.groupInvite) {
      // Only a friend can hand us a group, and it must open (v2.3.0).
      if (!friend || !takeGroupInvite(a)) return;
    }
    final conv = friend
        ? friendConversation(a.sender)
        : channelConversation(a.channel);
    final name = friend
        ? friendName(a.sender)
        : (a.senderName.isEmpty ? nameOf(a.sender) : a.senderName);
    final m = ChatMessage.fromBody(
      a.body,
      id: a.msgId,
      sender: a.sender,
      senderName: name,
      mine: false,
      at: a.body.sentAt != null && a.body.liveId != null
          ? a.body.sentAt!
          : a.receivedAt,
      viaRadio: a.viaRadio,
    );
    final lid = a.body.liveId;
    final update = lid != null && store.hasLive(a.sender, lid);
    final isNew = await store.add(conv, m, photo: a.body.data);
    if (!isNew || update) {
      notifyListeners();
      return;
    }
    if (openChat != conv) {
      final what = switch (a.body.type) {
        ChatType.text => a.body.text,
        ChatType.photo => 'Photo',
        ChatType.location =>
          a.body.liveUntil != null ? 'Live location' : 'Location',
        ChatType.groupInvite => 'Invitation to a private group',
      };
      if (foreground) {
        _notice('$name: $what');
      } else {
        await bridge.showInfo(
          nid: 0x20000 + (a.sender & 0xFFFF),
          title: friend ? '$name (Direct chat)' : '$name on ${chatTitle(conv)}',
          text: what.length > 120 ? '${what.substring(0, 120)}...' : what,
        );
      }
    }
    notifyListeners();
  }

  /// Conversation on screen now (no notices for it).
  String? openChat;

  // ---------------------------------------------------------------- settings

  /// Go to open channel [ch] (CH 1-16: open only, no passcode).
  Future<void> setChannel(int ch) => _enter(ch: ch);

  /// Go into private group [id] (a group has no channel number).
  Future<void> setGroup(String id) async {
    final g = settings.groupById(id);
    if (g == null) return;
    await _enter(group: g);
  }

  /// Switch to open channel [ch], or to [group] (the open channel we come
  /// back to stays [AppSettings.channel]).
  Future<void> _enter({int? ch, PrivateGroup? group}) async {
    final token = ++_channelToken;
    final open = ch ?? settings.channel;
    ChannelKey? key;
    if (group != null) {
      key = _keys[group.keyId];
      if (key == null) {
        switchingChannel = true;
        notifyListeners();
        try {
          key = await group.deriveKey();
          _keys[group.keyId] = key;
        } finally {
          if (token == _channelToken) switchingChannel = false;
        }
      }
    }
    if (token != _channelToken) return; // a newer switch won
    await manager.setChannel(open, key: key);
    listenerWatch.clear();
    hiddenListeners = 0;
    _joinQuietUntil = DateTime.now().add(const Duration(seconds: 8));
    debugLog.add(
      'channel',
      key != null
          ? 'private group (room ${RelayTransport.roomFor(manager.scope)})'
          : 'CH $open',
    );
    whosWhere.announceSoon();
    _left.clear(); // a private switch forgets everyone; not "left"

    settings.channel = open;
    settings.activeGroup = group?.id;
    if (group != null) {
      group.invited = false;
      group.scope = manager.scope;
      _learnGroupName(group);
    }
    unawaited(settingsStore.save(settings));
    _updateServiceText();
    notifyListeners();
  }

  /// A converted "CH 3 group" takes the name this phone already knew for
  /// that private channel (kept under its key), and a group with a real
  /// name makes sure the name is known under its key for the others.
  void _learnGroupName(PrivateGroup g) {
    final sc = g.scope;
    if (sc == null) return;
    final known = settings.channelNames[sc];
    if (g.autoNamed && known != null && !known.isEmpty) {
      g.name = known.name;
      g.emoji = known.emoji;
      g.autoNamed = false;
    } else if (!g.autoNamed && (known == null || known.isEmpty)) {
      settings.channelNames[sc] = ChannelName(g.name, g.emoji, g.createdAt);
    }
    final ad = settings.channelAdmins[sc];
    if (ad != null) g.adminId = ad;
  }

  /// Keep the group record in step with the name / admin learned from the
  /// group's presence (see [_adoptChannelInfo], [setChannelName]).
  void _syncGroupRecord() {
    final g = currentGroup;
    if (g == null) return;
    final n = settings.channelNames[scope];
    if (n != null && !n.isEmpty && (n.name != g.name || n.emoji != g.emoji)) {
      g.name = n.name.isEmpty ? g.name : n.name;
      g.emoji = n.emoji;
      g.autoNamed = false;
    }
    final ad = settings.channelAdmins[scope];
    if (ad != null) g.adminId = ad;
  }

  // ------------------------------------------------ private groups (v2.3.0)

  /// New private group: [passcode] must be strong ([Passcodes.problemForNew]).
  /// I become its admin and move there. Returns the problem with the
  /// passcode, or null when done.
  Future<String?> createGroup({
    required String passcode,
    String name = '',
    String emoji = '',
    int? color,
  }) async {
    final p = ChannelKey.normalize(passcode);
    final problem = Passcodes.problemForNew(p);
    if (problem != null) return problem;
    final n = name.trim();
    final g = PrivateGroup(
      id: GroupIds.generate(),
      name: n.isEmpty
          ? 'Private group'
          : (n.length > 30 ? n.substring(0, 30) : n),
      emoji: emoji.trim().length > 8
          ? emoji.trim().substring(0, 8)
          : emoji.trim(),
      color: color != null && GroupColors.valid(color)
          ? color
          : GroupColors.next(settings.groups.map((x) => x.color)),
      secret: p,
      autoNamed: n.isEmpty,
    );
    settings.groups.add(g);
    await settingsStore.save(settings);
    await _enter(group: g);
    await claimAdmin();
    await setChannelName(g.name, g.emoji);
    return null;
  }

  /// Join the private group in [inv] (a v2.3.0 group, or "CH n + passcode"
  /// from an older phone / link, which becomes a "CH n group" that keeps
  /// the old key so older phones can still hear it) and move there. A
  /// group we already have (same id) takes the invite's secret: that is
  /// how a new code after "remove someone" reaches a phone.
  Future<PrivateGroup> joinGroupFromInvite(Invite inv) async {
    final secret = ChannelKey.normalize(inv.passcode ?? '');
    final legacy = inv.channel;
    final id = legacy != null
        ? GroupIds.legacy(legacy)
        : (inv.groupId ?? GroupIds.generate());
    final named = (inv.groupName ?? '').trim();
    var g = settings.groupById(id);
    if (g != null) {
      if (g.secret != secret) _keys.remove(g.keyId);
      g.secret = secret;
      g.invited = false;
      if (legacy != null) g.legacyChannel = legacy;
      if (g.autoNamed && named.isNotEmpty) {
        g.name = named;
        g.emoji = inv.groupEmoji ?? g.emoji;
        g.autoNamed = false;
      }
    } else {
      g = PrivateGroup(
        id: id,
        name: named.isNotEmpty
            ? named
            : (legacy != null
                  ? PrivateGroup.legacyName(legacy)
                  : 'Private group'),
        emoji: inv.groupEmoji ?? '',
        color:
            inv.groupColor ??
            GroupColors.next(settings.groups.map((x) => x.color)),
        secret: secret,
        legacyChannel: legacy,
        autoNamed: named.isEmpty,
      );
      settings.groups.add(g);
    }
    await settingsStore.save(settings);
    await _enter(group: g);
    return g;
  }

  /// Colour of the group we are in (kept on this phone; the invite carries
  /// it to the people you add).
  Future<void> setGroupColor(int color) async {
    final g = currentGroup;
    if (g == null || !GroupColors.valid(color)) return;
    g.color = color;
    await settingsStore.save(settings);
    notifyListeners();
  }

  /// Join with the channel number and passcode of a group made on an older
  /// version (typed in). Same as scanning its old-style invite.
  Future<PrivateGroup> joinGroupWithCode({
    required int channel,
    required String passcode,
  }) => joinGroupFromInvite(Invite(channel: channel, passcode: passcode));

  /// Accept a friend's invitation (it was saved as an invitation).
  Future<void> acceptGroupInvite(String id) async {
    final g = settings.groupById(id);
    if (g == null) return;
    g.invited = false;
    await _enter(group: g);
  }

  /// Remove group [id] from this phone (leave it, or turn down an
  /// invitation). Others keep it; their group does not change.
  Future<void> leaveGroup(String id) async {
    final g = settings.groupById(id);
    if (g == null) return;
    final wasHere = settings.activeGroup == id;
    settings.groups.remove(g);
    _keys.remove(g.keyId);
    await settingsStore.save(settings);
    if (wasHere) {
      await _enter(ch: settings.channel);
    } else {
      notifyListeners();
    }
  }

  /// People the current group could be handed to: friends (any of them,
  /// online or not; Direct chat delivers when they are back).
  List<Friend> get groupInviteCandidates => [
    for (final f in settings.friends)
      if (!isBlocked(f.id)) f,
  ];

  /// "Add people": send the current group to each of [friendIds] as a
  /// Direct chat invitation (secret sealed with the friend pair key).
  /// Returns how many were sent.
  Future<int> inviteFriendsToGroup(Iterable<int> friendIds) async {
    final g = currentGroup;
    if (g == null) return 0;
    var sent = 0;
    for (final id in friendIds) {
      final secret = friendLinks.friend(id)?.key.secret;
      if (secret == null) continue;
      final body = ChatBody(
        type: ChatType.groupInvite,
        text: g.label,
        sentAt: DateTime.now(),
        invite: GroupHandoff.build(
          group: g,
          from: nodeId,
          to: id,
          friendSecret: secret,
        ),
      );
      final m = await _sendChat(friendConversation(id), body, quiet: true);
      if (m != null) sent++;
    }
    if (sent > 0) {
      _notice(
        sent == 1
            ? 'Invitation to ${g.label} sent. It arrives when they are '
                  'in reach (Direct chat keeps it up to 24 h).'
            : 'Invitations to ${g.label} sent to $sent friends.',
      );
    }
    return sent;
  }

  /// A friend's invitation arrived in Direct chat: keep it as an
  /// invitation in our group list (nothing is joined until we accept).
  @visibleForTesting
  bool takeGroupInvite(ChatArrival a) {
    final x = a.body.invite;
    final secret = friendLinks.friend(a.sender)?.key.secret;
    if (x == null || secret == null) return false;
    final g = GroupHandoff.open(
      invite: x,
      from: a.sender,
      me: nodeId,
      friendSecret: secret,
      fromName: friendName(a.sender),
    );
    if (g == null) return false;
    if (settings.groupLike(g) != null) return false; // already ours
    final old = settings.groupById(g.id);
    if (old != null) {
      if (!old.invited) return false; // never replace a group we are in
      settings.groups.remove(old);
    }
    settings.groups.add(g);
    unawaited(settingsStore.save(settings));
    _notice(
      '${friendName(a.sender)} invited you to ${g.label} (a private group).',
    );
    return true;
  }

  /// Empty resets to the call sign.
  void setName(String n) {
    final t = n.trim();
    settings.customName = t.isEmpty ? null : t;
    _applyName();
  }

  /// New random-looking call sign (only shown if no custom name is set).
  void rerollCallSign() {
    settings.callSignSalt++;
    _applyName();
  }

  void _applyName() {
    name = settings.name;
    manager.localName = name;
    if (started) {
      manager.sendHello();
      whosWhere.announceSoon();
    }
    unawaited(settingsStore.save(settings));
    notifyListeners();
  }

  /// Comma separated relay URLs, "off" to disable, empty for the default.
  Future<void> setRelayUrl(String url) async {
    final t = url.trim();
    if (t == (settings.relayUrl?.trim() ?? '')) return;
    settings.relayUrl = t.isEmpty ? null : t;
    unawaited(settingsStore.save(settings));
    await _relay.setServerUris(relayUrisFor(settings));
    await whosWhere.setRelayFactory(_lobbyRelayFactory(relayUrisFor(settings)));
    await _wxRooms?.closeAll();
    unawaited(_syncWxRooms());
    notifyListeners();
  }

  void _notice(String s) {
    if (!_notices.isClosed) _notices.add(s);
  }

  /// Notices that came with a fix button or Details (v2.6.3), by text.
  final Map<String, FriendlyError> _noticeErrors = {};

  /// The fix button / Details for a notice the UI got, null for a plain one.
  FriendlyError? noticeError(String text) => _noticeErrors[text];

  /// A notice in plain words with a fix button the notice bar can run
  /// (Try again and Restore backup need a screen, so they are not offered
  /// here; the raw text stays under Details).
  void noticeFriendly(FriendlyError fe) {
    final fix = switch (fe.fix) {
      FixAction.retry ||
      FixAction.restoreBackup ||
      FixAction.turnOnLocationSharing => null,
      final f => f,
    };
    final fix2 = switch (fe.fix2) {
      FixAction.retry ||
      FixAction.restoreBackup ||
      FixAction.turnOnLocationSharing => null,
      final f => f,
    };
    final shown = FriendlyError(
      fe.message,
      cause: fe.cause,
      fix: fix ?? fix2,
      fix2: fix == null ? null : fix2,
      details: fe.details,
    );
    if (shown.fix != null || (shown.details?.isNotEmpty ?? false)) {
      if (_noticeErrors.length > 20) {
        _noticeErrors.remove(_noticeErrors.keys.first);
      }
      _noticeErrors[shown.message] = shown;
    }
    _notice(shown.message);
  }

  /// Show [fe] in the banner on the Talk screen.
  void _setError(FriendlyError fe) {
    errorInfo = fe;
    error = fe.message;
  }

  /// Show [fe] in the Talk screen's problem banner now.
  void showError(FriendlyError fe) {
    _setError(fe);
    notifyListeners();
  }

  /// The Talk screen's problem banner was closed, or fixed.
  void clearError() {
    if (error == null && errorInfo == null) return;
    error = null;
    errorInfo = null;
    notifyListeners();
  }

  /// "Try again" on the sound problem: start the audio again.
  Future<void> retryAudio() async {
    try {
      await _audio.init();
      error = null;
      errorInfo = null;
    } catch (e) {
      _setError(friendlyCause(ErrorCause.audioFailed, error: e));
    }
    notifyListeners();
  }

  /// A microphone problem: a denied permission or a microphone another app
  /// holds.
  FriendlyError _micError(Object e) {
    final low = e.toString().toLowerCase();
    return friendlyCause(
      low.contains('permission') || low.contains('denied')
          ? ErrorCause.microphoneDenied
          : ErrorCause.microphoneFailed,
      error: e,
    );
  }

  /// "Connect radio": start the radio in use again, or the first saved one.
  /// False when no radio was ever set up (the UI opens the pairing screen).
  Future<bool> reconnectRadio() async {
    if (radioDevice.deviceId != null) {
      radioDevice.start();
      notifyListeners();
      return true;
    }
    final id = settings.radioId;
    final r =
        _savedRadio(id) ?? (savedRadios.isEmpty ? null : savedRadios.first);
    if (r == null) return false;
    await _useRadio(r);
    return true;
  }

  /// "Try again" on a missing internet: look at the phone's network again
  /// and rebuild the relay connections.
  Future<void> retryInternet() async {
    await refreshPhoneNet();
    await _relay.setServerUris(relayUrisFor(settings));
    await restartDownLinks();
    notifyListeners();
  }

  @override
  void dispose() {
    _mqttFlush?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    for (final t in _timers) {
      t.cancel();
    }
    for (final t in _ringTimers.values) {
      t.cancel();
    }
    _talkLimit?.cancel();
    _qrExpiry?.cancel();
    unawaited(debugLog.close());
    for (final t in _friendTalkTimers.values) {
      t.cancel();
    }
    for (final l in _live.values) {
      l.timer?.cancel();
    }
    weatherAlerts?.dispose();
    wxMesh?.dispose();
    unawaited(_wxRooms?.closeAll() ?? Future<void>.value());
    trip?.dispose();
    friendLinks.dispose();
    friendMessenger?.dispose();
    chats?.dispose();
    _friendRequestStream.close();
    history?.dispose();
    _lifecycle?.dispose();
    messenger?.dispose();
    ringer.dispose();
    whosWhere.removeListener(notifyListeners);
    whosWhere.dispose();
    manager.dispose();
    radioDevice.dispose();
    unawaited(radioShare.dispose());
    _audio.dispose();
    _notices.close();
    _uiRequests.close();
    super.dispose();
  }
}

/// The Trip tab's view of the app.
class _WalkieTripHost implements TripHost {
  _WalkieTripHost(this.c);
  final WalkieController c;
  bool _askedLocation = false;

  @override
  int get localId => c.nodeId;
  @override
  int get scope => c.scope;
  @override
  bool get privateScope => c.isPrivate;
  @override
  String nameOf(int id) => c.nameOf(id);
  @override
  bool get powerSaver => c.settings.powerSaver;

  @override
  Future<Set<int>> sendTrip(Uint8List payload, TripRoute r) =>
      c.manager.sendTrip(
        payload,
        to: r.to,
        fast: r.fast,
        radio: r.radio,
        flood: r.flood,
      );

  @override
  Stream<InboundTrip> get trips => c.manager.trips;

  @override
  List<TripPeer> channelPeers() => [
    for (final p in c.peers)
      if (p.channel == c.scope)
        TripPeer(
          p.id,
          lastHeard: [
            ...p.lastSeen.values,
            ?p.meshSeen,
          ].fold<DateTime?>(null, (a, b) => a == null || b.isAfter(a) ? b : a),
          reachable: c.manager.isReachable(p.id),
        ),
  ];

  @override
  Future<void> saveTripSettings() => c.settingsStore.save(c.settings);

  Future<bool> _permission() async {
    try {
      if (await Permission.locationWhenInUse.isGranted) return true;
      if (_askedLocation) return false;
      _askedLocation = true;
      return (await Permission.locationWhenInUse.request()).isGranted;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> startLocation(
    Duration interval, {
    bool highAccuracy = true,
  }) async {
    if (!await _permission()) return false;
    return c.bridge.startLocationUpdates(interval, highAccuracy: highAccuracy);
  }

  @override
  Future<void> stopLocation() => c.bridge.stopLocationUpdates();

  @override
  Future<Fix?> locateOnce() async {
    final l = await c._locate();
    if (l == null) return null;
    return Fix(GeoPoint(l.lat, l.lng), DateTime.now(), accuracyM: l.acc);
  }

  @override
  Future<void> backgroundLocation(bool on) => c.bridge.setServiceLocation(on);

  @override
  void showSosAlarm(IncomingSos s, String text) {
    // v1.9.5: an SOS is urgent; it only stays quiet when "Let urgent rings
    // through" is off during mute / quiet hours.
    if (!c.quiet.ringSounds(from: s.origin, ringId: s.id, urgent: true)) {
      unawaited(
        c.bridge.showInfo(
          nid: 7000000 + (s.id & 0xFFFF),
          title: 'SOS from ${c.nameOf(s.origin)} (muted)',
          text: text,
        ),
      );
      return;
    }
    unawaited(
      c.bridge.showSos(
        from: s.origin,
        id: s.id,
        name: c.nameOf(s.origin),
        text: text,
      ),
    );
  }

  @override
  void stopSosAlarm(IncomingSos s) =>
      unawaited(c.bridge.stopSos(from: s.origin, id: s.id));

  @override
  void notify(String title, String text) {
    if (c.foreground) {
      c._notice('$title: $text');
    } else {
      unawaited(
        c.bridge.showInfo(
          nid: 8000000 + (title.hashCode & 0xFFFF),
          title: title,
          text: text,
        ),
      );
    }
  }

  @override
  void notice(String text) => c._notice(text);

  @override
  Future<bool> shareFile(String path, String mime, String title) =>
      c.bridge.shareFile(path, mime: mime, title: title);
}

/// What [d]'s session says about the radio's own GPS (v2.6.7).
RadioGpsState radioGpsStateOf(MeshtasticRadio d) {
  final s = d.ready ? d.session : null;
  if (s == null) return RadioGpsState.none;
  final id = d.deviceId;
  final link = !StreamRadioId.isStream(id)
      ? 'Bluetooth'
      : (StreamRadioId.serialPort(id!) != null ? 'USB' : 'Wi-Fi');
  final own = s.ownPosition;
  // The radio broadcasts its position on the first channel that shares a
  // location (precision above 0); with none it sends no position at all.
  final chans = s.channels.values.where((c) => !c.isDisabled).toList();
  final sharing = chans.isEmpty || chans.any((c) => c.positionPrecision > 0);
  return RadioGpsState(
    connected: true,
    link: link,
    pos: own?.pos,
    at: own?.at,
    broadcastSecs: s.positionSecs,
    smart: s.positionSmart,
    sharing: sharing,
  );
}
