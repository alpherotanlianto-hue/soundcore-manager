import 'package:flutter/material.dart';

import '../state/recording.dart';
import 'screens/recording_detail_screen.dart';

/// A seek target for opening a recording at a specific moment (e.g. from a
/// transcript search result) with the matching segment highlighted.
class RecordingSeekTarget {
  const RecordingSeekTarget({required this.seekMs, this.highlightSegmentId});

  final int seekMs;
  final int? highlightSegmentId;
}

/// The shell owns navigation so recording shortcuts and row taps share a route.
class RecordingNavigation extends InheritedWidget {
  const RecordingNavigation({
    super.key,
    required this.onOpen,
    this.onOpenAt,
    this.tabIndex = 0,
    required super.child,
  });

  final ValueChanged<RecordingReference> onOpen;
  final void Function(RecordingReference reference, RecordingSeekTarget? target)?
  onOpenAt;
  final int tabIndex;

  static void open(
    BuildContext context,
    RecordingReference reference, {
    RecordingSeekTarget? target,
  }) {
    final navigation = context
        .dependOnInheritedWidgetOfExactType<RecordingNavigation>();
    if (navigation != null) {
      final onOpenAt = navigation.onOpenAt;
      if (onOpenAt != null) {
        onOpenAt(reference, target);
      } else {
        navigation.onOpen(reference);
      }
    } else {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => RecordingDetailScreen(
            reference: reference,
            initialSeekMs: target?.seekMs,
            highlightSegmentId: target?.highlightSegmentId,
          ),
        ),
      );
    }
  }

  @override
  bool updateShouldNotify(RecordingNavigation oldWidget) =>
      onOpen != oldWidget.onOpen ||
      onOpenAt != oldWidget.onOpenAt ||
      tabIndex != oldWidget.tabIndex;
}
