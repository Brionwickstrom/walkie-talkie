import 'package:flutter/material.dart';

import '../app/voice_availability.dart';

/// The Talk control when live voice has no fast path.
///
/// When [availability] is [VoiceAvailability.offline] this replaces the
/// live Talk button: a still, dark circle (no mic glow), the sentence
/// "Voice offline. Use Text or SOS.", and two large actions. When voice
/// is [VoiceAvailability.available] it shows [live] and nothing else, so
/// the home screen can pass the existing button through unchanged.
///
/// [onText] opens text chat. [onSos] triggers SOS. Neither runs while
/// voice is available, because those controls are not built.
class VoiceOfflineTalk extends StatelessWidget {
  const VoiceOfflineTalk({
    super.key,
    required this.availability,
    required this.onText,
    required this.onSos,
    this.live,
    this.size = 160,
  });

  final VoiceAvailability availability;
  final VoidCallback onText;
  final VoidCallback onSos;

  /// The live Talk button. Shown only while voice is available.
  final Widget? live;

  /// Diameter of the offline circle, in the same units as the live button.
  final double size;

  /// Exact sentence shown under the circle.
  static const message = 'Voice offline. Use Text or SOS.';

  /// Spoken for the unavailable Talk control. Includes [message].
  static const screenReaderLabel = 'Talk unavailable. $message';

  static const textActionLabel = 'Open Text';
  static const sosActionLabel = 'Trigger SOS';

  /// Dark slate. White on this is about 9:1, in light and dark themes.
  static const fill = Color(0xFF37474F);

  static const onFill = Color(0xFFFFFFFF);

  /// Light edge so the dark circle stays visible on a dark background.
  static const ring = Color(0xFFB0BEC5);

  /// Red 900. White on this is about 6.6:1.
  static const sosFill = Color(0xFFB71C1C);

  static const onSosFill = Color(0xFFFFFFFF);

  @override
  Widget build(BuildContext context) {
    if (availability == VoiceAvailability.available) {
      return live ?? const SizedBox.shrink();
    }
    final cs = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 360.0;
        return SizedBox(
          width: width,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  key: const Key('voice-offline-status'),
                  container: true,
                  liveRegion: true,
                  label: screenReaderLabel,
                  child: ExcludeSemantics(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Center(child: _circle()),
                        const SizedBox(height: 8),
                        Text(
                          message,
                          key: const Key('voice-offline-message'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: cs.onSurface,
                            fontSize: 18,
                            height: 1.35,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                _action(
                  key: const Key('voice-offline-text'),
                  semanticsLabel: textActionLabel,
                  label: 'Text',
                  icon: Icons.chat_bubble_outline,
                  onPressed: onText,
                  background: cs.primary,
                  foreground: cs.onPrimary,
                ),
                const SizedBox(height: 12),
                _action(
                  key: const Key('voice-offline-sos'),
                  semanticsLabel: sosActionLabel,
                  label: 'SOS',
                  icon: Icons.sos,
                  onPressed: onSos,
                  background: sosFill,
                  foreground: onSosFill,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Still circle: mic off, no glow, not a press-to-talk target.
  Widget _circle() {
    final outer = size * 1.08;
    return SizedBox(
      width: outer,
      height: outer,
      child: Center(
        child: Container(
          key: const Key('voice-offline-circle'),
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            color: fill,
            border: Border.fromBorderSide(BorderSide(color: ring, width: 3)),
          ),
          child: FittedBox(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.mic_off, size: size * 0.32, color: onFill),
                  const SizedBox(height: 4),
                  const Text(
                    'OFFLINE',
                    style: TextStyle(
                      color: onFill,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.8,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _action({
    required Key key,
    required String semanticsLabel,
    required String label,
    required IconData icon,
    required VoidCallback onPressed,
    required Color background,
    required Color foreground,
  }) {
    return Semantics(
      button: true,
      label: semanticsLabel,
      child: ExcludeSemantics(
        child: Tooltip(
          message: semanticsLabel,
          excludeFromSemantics: true,
          child: FilledButton.icon(
            key: key,
            style: FilledButton.styleFrom(
              backgroundColor: background,
              foregroundColor: foreground,
              minimumSize: const Size(48, 56),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              tapTargetSize: MaterialTapTargetSize.padded,
              textStyle: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            onPressed: onPressed,
            icon: Icon(icon, size: 24),
            label: Text(label),
          ),
        ),
      ),
    );
  }
}
