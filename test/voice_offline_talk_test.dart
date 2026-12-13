import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:walkie_talkie/app/voice_availability.dart';
import 'package:walkie_talkie/core/transport.dart';
import 'package:walkie_talkie/ui/voice_offline_talk.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('voiceAvailability', () {
    test('relay or a nearby phone can carry voice; radio-only cannot', () {
      expect(
        voiceAvailability(relayUp: true, nearby: false),
        VoiceAvailability.available,
      );
      expect(
        voiceAvailability(relayUp: false, nearby: true),
        VoiceAvailability.available,
      );
      expect(
        voiceAvailability(relayUp: true, nearby: true),
        VoiceAvailability.available,
      );
      expect(
        voiceAvailability(relayUp: false, nearby: false),
        VoiceAvailability.offline,
      );
    });

    test('Bluetooth, Wi-Fi Direct and LAN count; relay and LoRa do not', () {
      expect(isNearbyVoiceLink(TransportKind.ble), isTrue);
      expect(isNearbyVoiceLink(TransportKind.wifiDirect), isTrue);
      expect(isNearbyVoiceLink(TransportKind.lan), isTrue);
      expect(isNearbyVoiceLink(TransportKind.internet), isFalse);
      expect(isNearbyVoiceLink(TransportKind.lora), isFalse);
      expect(isNearbyVoiceLink(null), isFalse);

      expect(
        nearbyVoice(const [TransportKind.lora, TransportKind.internet]),
        isFalse,
      );
      expect(nearbyVoice(const <TransportKind?>[]), isFalse);
      expect(
        nearbyVoice(const [TransportKind.lora, TransportKind.wifiDirect]),
        isTrue,
      );

      // No relay, and the only heard paths are radio and the internet
      // transport itself: voice stays offline. A real relay is relayUp.
      expect(
        voiceAvailability(
          relayUp: false,
          nearby: nearbyVoice(const [
            TransportKind.lora,
            TransportKind.internet,
          ]),
        ),
        VoiceAvailability.offline,
      );
      expect(
        voiceAvailability(
          relayUp: false,
          nearby: nearbyVoice(const [TransportKind.ble]),
        ),
        VoiceAvailability.available,
      );
    });
  });

  group('VoiceOfflineTalk', () {
    testWidgets('offline replaces the live button and names Text and SOS', (
      tester,
    ) async {
      var textTaps = 0;
      var sosTaps = 0;
      var liveTaps = 0;
      await tester.pumpWidget(
        _host(
          VoiceOfflineTalk(
            availability: VoiceAvailability.offline,
            onText: () => textTaps++,
            onSos: () => sosTaps++,
            live: TextButton(
              onPressed: () => liveTaps++,
              child: const Text('HOLD TO TALK'),
            ),
          ),
        ),
      );

      expect(find.text(VoiceOfflineTalk.message), findsOneWidget);
      expect(find.text('OFFLINE'), findsOneWidget);
      expect(find.text('HOLD TO TALK'), findsNothing);
      expect(find.text('TAP TO TALK'), findsNothing);
      expect(find.text('TALKING'), findsNothing);
      expect(find.byIcon(Icons.mic_off), findsOneWidget);
      expect(find.byIcon(Icons.mic), findsNothing);
      expect(find.byIcon(Icons.mic_none), findsNothing);

      final circle = tester.widget<Container>(
        find.byKey(const Key('voice-offline-circle')),
      );
      final deco = circle.decoration! as BoxDecoration;
      expect(deco.color, VoiceOfflineTalk.fill);
      expect(deco.boxShadow, anyOf(isNull, isEmpty));
      final context = tester.element(find.byType(VoiceOfflineTalk));
      expect(deco.color, isNot(Theme.of(context).colorScheme.primary));

      await tester.tap(find.byKey(const Key('voice-offline-text')));
      await tester.tap(find.byKey(const Key('voice-offline-sos')));
      await tester.tap(find.byKey(const Key('voice-offline-circle')));
      expect(textTaps, 1);
      expect(sosTaps, 1);
      expect(liveTaps, 0);
    });

    testWidgets('available shows the live button and hides the offline UI', (
      tester,
    ) async {
      var textTaps = 0;
      var sosTaps = 0;
      await tester.pumpWidget(
        _host(
          VoiceOfflineTalk(
            availability: VoiceAvailability.available,
            onText: () => textTaps++,
            onSos: () => sosTaps++,
            live: const Text('HOLD TO TALK', key: Key('live-talk')),
          ),
        ),
      );

      expect(find.byKey(const Key('live-talk')), findsOneWidget);
      expect(find.text(VoiceOfflineTalk.message), findsNothing);
      expect(find.byKey(const Key('voice-offline-text')), findsNothing);
      expect(find.byKey(const Key('voice-offline-sos')), findsNothing);
      expect(find.byIcon(Icons.mic_off), findsNothing);
      expect(textTaps, 0);
      expect(sosTaps, 0);
    });

    testWidgets('screen reader hears the offline state, Text, and SOS', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(
        _host(
          VoiceOfflineTalk(
            availability: VoiceAvailability.offline,
            onText: () {},
            onSos: () {},
          ),
        ),
      );

      expect(
        tester.getSemantics(find.byKey(const Key('voice-offline-status'))),
        matchesSemantics(
          label: VoiceOfflineTalk.screenReaderLabel,
          isLiveRegion: true,
        ),
      );
      expect(
        find.bySemanticsLabel(VoiceOfflineTalk.textActionLabel),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel(VoiceOfflineTalk.sosActionLabel),
        findsOneWidget,
      );
      handle.dispose();
    });

    testWidgets('Text and SOS stay large on a small phone with large text', (
      tester,
    ) async {
      _phone(tester, w: 320, h: 568, textScale: 1.3);
      await tester.pumpWidget(
        _host(
          VoiceOfflineTalk(
            availability: VoiceAvailability.offline,
            size: 96,
            onText: () {},
            onSos: () {},
          ),
          textScale: 1.3,
        ),
      );
      expect(tester.takeException(), isNull);

      for (final key in const [
        Key('voice-offline-text'),
        Key('voice-offline-sos'),
      ]) {
        final rect = tester.getRect(find.byKey(key));
        expect(rect.width, greaterThanOrEqualTo(48), reason: '$key width');
        expect(rect.height, greaterThanOrEqualTo(48), reason: '$key height');
        expect(rect.top, greaterThanOrEqualTo(0), reason: '$key on screen');
        expect(rect.bottom, lessThanOrEqualTo(568), reason: '$key on screen');
        expect(find.byKey(key).hitTestable(), findsOneWidget);
      }
      expect(find.text(VoiceOfflineTalk.message), findsOneWidget);
    });

    testWidgets('offline colors stay readable in light and dark themes', (
      tester,
    ) async {
      expect(
        _contrast(VoiceOfflineTalk.onFill, VoiceOfflineTalk.fill),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrast(VoiceOfflineTalk.onSosFill, VoiceOfflineTalk.sosFill),
        greaterThanOrEqualTo(4.5),
      );

      for (final brightness in Brightness.values) {
        await tester.pumpWidget(
          _host(
            VoiceOfflineTalk(
              availability: VoiceAvailability.offline,
              onText: () {},
              onSos: () {},
            ),
            brightness: brightness,
          ),
        );
        final context = tester.element(find.byType(VoiceOfflineTalk));
        final scheme = Theme.of(context).colorScheme;
        final message = tester.widget<Text>(
          find.byKey(const Key('voice-offline-message')),
        );
        expect(message.style!.color, scheme.onSurface);
        expect(message.style!.fontSize, greaterThanOrEqualTo(18));
        expect(
          _contrast(message.style!.color!, scheme.surface),
          greaterThanOrEqualTo(4.5),
          reason: '$brightness message',
        );

        final textButton = tester.widget<FilledButton>(
          find.byKey(const Key('voice-offline-text')),
        );
        final textBg = textButton.style!.backgroundColor!.resolve(
          const <WidgetState>{},
        )!;
        final textFg = textButton.style!.foregroundColor!.resolve(
          const <WidgetState>{},
        )!;
        expect(
          _contrast(textFg, textBg),
          greaterThanOrEqualTo(4.5),
          reason: '$brightness Text button',
        );

        final sosButton = tester.widget<FilledButton>(
          find.byKey(const Key('voice-offline-sos')),
        );
        final sosBg = sosButton.style!.backgroundColor!.resolve(
          const <WidgetState>{},
        )!;
        final sosFg = sosButton.style!.foregroundColor!.resolve(
          const <WidgetState>{},
        )!;
        expect(sosBg, VoiceOfflineTalk.sosFill);
        expect(sosFg, VoiceOfflineTalk.onSosFill);
        expect(
          _contrast(sosFg, sosBg),
          greaterThanOrEqualTo(4.5),
          reason: '$brightness SOS button',
        );
      }
    });
  });
}

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.light,
  double textScale = 1,
}) {
  return MaterialApp(
    theme: ThemeData(
      colorSchemeSeed: Colors.teal,
      brightness: brightness,
      useMaterial3: true,
    ),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: Scaffold(body: Center(child: child)),
  );
}

void _phone(
  WidgetTester tester, {
  required double w,
  required double h,
  required double textScale,
}) {
  tester.view.physicalSize = Size(w, h);
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearAllTestValues);
}

double _lin(double channel) => channel <= 0.04045
    ? channel / 12.92
    : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();

double _luminance(Color color) =>
    0.2126 * _lin(color.r) + 0.7152 * _lin(color.g) + 0.0722 * _lin(color.b);

double _contrast(Color foreground, Color background) {
  final lighter = math.max(_luminance(foreground), _luminance(background));
  final darker = math.min(_luminance(foreground), _luminance(background));
  return (lighter + 0.05) / (darker + 0.05);
}
