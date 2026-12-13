import '../core/transport.dart';

/// Whether live Talk has a fast path.
///
/// Voice uses a relay first, then a nearby phone on Bluetooth, Wi-Fi
/// Direct, or LAN. It never uses LoRa. [VoiceAvailability.offline] is the
/// only state that shows "Voice offline".
enum VoiceAvailability {
  /// A relay is connected, or a nearby phone can carry live voice.
  available,

  /// No relay and no nearby phone. The Talk button must look unavailable
  /// and nothing is transmitted.
  offline,
}

/// Bluetooth, Wi-Fi Direct, and LAN.
///
/// A missing link, the internet relay, and LoRa are not nearby phones.
/// Pass a relay separately as [voiceAvailability]'s `relayUp`.
bool isNearbyVoiceLink(TransportKind? kind) => switch (kind) {
  TransportKind.ble || TransportKind.wifiDirect || TransportKind.lan => true,
  _ => false,
};

/// True when any entry in [links] is a nearby phone path.
bool nearbyVoice(Iterable<TransportKind?> links) =>
    links.any(isNearbyVoiceLink);

/// [relayUp] means a phone relay is connected. [nearby] means another
/// phone is on Bluetooth, Wi-Fi Direct, or LAN. A paired radio alone
/// stays [VoiceAvailability.offline].
VoiceAvailability voiceAvailability({
  required bool relayUp,
  required bool nearby,
}) =>
    relayUp || nearby ? VoiceAvailability.available : VoiceAvailability.offline;
