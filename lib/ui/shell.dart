import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../ai/stt_types.dart';
import '../platform/actions_platform.dart';
import '../state/action_inbox.dart';
import '../state/recorder_controller.dart';
import '../theme/app_theme.dart';
import 'recording_navigation.dart';
import 'screens/actions_screen.dart';
import 'screens/device_screen.dart';
import 'screens/communication_screen.dart';
import 'screens/home_screen.dart';
import 'screens/recording_detail_screen.dart';
import 'screens/settings_screen.dart';

class AppShell extends StatefulWidget {
  const AppShell({super.key});
  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  static const _actionsTab = 1;
  static const _deviceTab = 2;

  final _navigator = GlobalKey<NavigatorState>();
  late final _routes = _RecordingRouteObserver(_routeChanged);
  int _index = 0;
  int _handledLiveRevision = 0;
  int _handledShortcutRevision = 0;

  @override
  void initState() {
    super.initState();
    unawaited(
      ActionsPlatform.instance.listenForOpen(() {
        if (!mounted) return;
        _navigator.currentState?.popUntil((route) => route.isFirst);
        _selectTab(_actionsTab);
      }),
    );
  }

  void _selectTab(int index) {
    setState(() => _index = index);
    final c = context.read<RecorderController>();
    if (index == 0) c.refreshFilesOnTabEnter();
    if (index == _deviceTab) c.refreshInfoOnDeviceTabEnter();
    if (index == _actionsTab) {
      unawaited(ActionsPlatform.instance.cancelNotification());
    }
  }

  void _routeChanged() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  bool _sameRecording(RecordingReference? left, RecordingReference? right) {
    if (left == null || right == null) return false;
    if (left.key == right.key) return true;
    final controller = context.read<RecorderController>();
    final leftData = controller.recordingView(left);
    final rightData = controller.recordingView(right);
    return leftData.reference.key == rightData.reference.key ||
        leftData.reference.fileId != null &&
            leftData.reference.fileId == rightData.reference.fileId ||
        leftData.path != null && leftData.path == rightData.path;
  }

  void _openRecording(RecordingReference reference) =>
      _openRecordingAt(reference, null);

  void _openRecordingAt(RecordingReference reference, RecordingSeekTarget? target) {
    final navigator = _navigator.currentState;
    if (navigator == null) return;
    if (_sameRecording(_routes.visibleReference, reference)) return;
    final existing = _routes.routes
        .where(
          (route) =>
              route.settings.arguments is RecordingReference &&
              _sameRecording(
                route.settings.arguments as RecordingReference,
                reference,
              ),
        )
        .firstOrNull;
    if (existing != null) {
      navigator.popUntil((route) => route == existing);
      return;
    }
    final controller = context.read<RecorderController>();
    final data = controller.recordingView(reference);
    navigator.push(
      MaterialPageRoute<void>(
        settings: RouteSettings(
          name: 'recording/${reference.key}',
          arguments: reference,
        ),
        builder: (_) => data.mode == SttDisplayMode.conversation && data.live
            ? CommunicationScreen(reference: reference)
            : RecordingDetailScreen(
                reference: reference,
                initialSeekMs: target?.seekMs,
                highlightSegmentId: target?.highlightSegmentId,
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final current = c.currentRecordingReference;
    final newLive = c.liveSessionRevision != _handledLiveRevision;
    final shortcut = c.shortcutNavigationRevision != _handledShortcutRevision;
    if (newLive || shortcut) {
      _handledLiveRevision = c.liveSessionRevision;
      _handledShortcutRevision = c.shortcutNavigationRevision;
      if (current != null && (newLive || c.isLiveSession)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _openRecording(current);
        });
      } else if (shortcut) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _navigator.currentState?.popUntil((route) => route.isFirst);
          setState(() => _index = 0);
        });
      }
    }
    final visible = _routes.visibleReference;
    final showRecording =
        current != null &&
        c.isLiveSession &&
        c.recording &&
        !_sameRecording(current, visible);
    final playing = c.playingPath;
    final showPlayer =
        c.hasLoadedTrack &&
        playing != null &&
        (visible == null || c.recordingView(visible).path != playing);
    final detailVisible = _routes.routes.length > 1;

    return RecordingNavigation(
      onOpen: _openRecording,
      onOpenAt: _openRecordingAt,
      tabIndex: _index,
      child: PopScope(
        canPop: !detailVisible,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _navigator.currentState?.maybePop();
        },
        child: Scaffold(
          // The tabs scroll under the floating bars.
          extendBody: !detailVisible,
          body: Navigator(
            key: _navigator,
            observers: [_routes],
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              settings: const RouteSettings(name: 'library'),
              builder: (_) => const _ShellPages(),
            ),
          ),
          // A non-null empty bar still removes the bottom MediaQuery padding
          // from the nested route. Let detail pages own their safe area when
          // there are no shared controls below them.
          bottomNavigationBar: detailVisible && !showRecording && !showPlayer
              ? null
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (showRecording)
                      _ActiveRecordingBar(
                        onOpen: () => _openRecording(current),
                      ),
                    if (showPlayer)
                      _CompactPlayer(
                        onOpen: () => _openRecording(
                          RecordingReference(
                            fileId: c.fileIdFromPath(playing),
                            path: playing,
                          ),
                        ),
                      ),
                    if (!detailVisible)
                      _NavBar(
                        index: _index,
                        waitingActions: c.actionInbox
                            .withStatus(ActionStatus.suggested)
                            .length,
                        onSelect: (index) {
                          HapticFeedback.selectionClick();
                          _selectTab(index);
                        },
                      ),
                    if (detailVisible && (showPlayer || showRecording))
                      SizedBox(height: MediaQuery.paddingOf(context).bottom),
                  ],
                ),
        ),
      ),
    );
  }
}

// The shell route reads the inherited index because Navigator retains its route
// builder while tabs change. IndexedStack keeps each page and scroll position.
class _ShellPages extends StatelessWidget {
  const _ShellPages();
  @override
  Widget build(BuildContext context) {
    final navigation = context
        .dependOnInheritedWidgetOfExactType<RecordingNavigation>()!;
    return IndexedStack(
      index: navigation.tabIndex,
      children: const [
        HomeScreen(),
        ActionsScreen(),
        DeviceScreen(),
        SettingsScreen(),
      ],
    );
  }
}

class _RecordingRouteObserver extends NavigatorObserver {
  _RecordingRouteObserver(this.changed);
  final VoidCallback changed;
  final List<Route<dynamic>> routes = [];
  RecordingReference? get visibleReference {
    final value = routes.lastOrNull?.settings.arguments;
    return value is RecordingReference ? value : null;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      routes.add(route);
      changed();
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    routes.remove(route);
    changed();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    routes.remove(route);
    changed();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final index = oldRoute == null ? -1 : routes.indexOf(oldRoute);
    if (index >= 0) {
      if (newRoute == null) {
        routes.removeAt(index);
      } else {
        routes[index] = newRoute;
      }
    }
    changed();
  }
}

/// Rounded bar floating above the page.
class _FloatingBar extends StatelessWidget {
  const _FloatingBar({super.key, required this.color, required this.child});
  final Color color;
  final Widget child;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
    child: Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(26),
            boxShadow: AppColors.cardShadow,
          ),
          child: Material(
            color: color,
            borderRadius: BorderRadius.circular(26),
            clipBehavior: Clip.antiAlias,
            child: child,
          ),
        ),
      ),
    ),
  );
}

class _ActiveRecordingBar extends StatelessWidget {
  const _ActiveRecordingBar({required this.onOpen});
  final VoidCallback onOpen;
  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final color = c.recording ? AppColors.coral : AppColors.ink;
    final onColor = AppColors.on(color);
    return _FloatingBar(
      key: const ValueKey('active-recording-bar'),
      color: color,
      child: Row(
        children: [
          Expanded(
            child: TextButton.icon(
              onPressed: onOpen,
              style: TextButton.styleFrom(
                foregroundColor: onColor,
                iconColor: onColor,
                padding: const EdgeInsets.fromLTRB(18, 16, 8, 16),
                shape: const RoundedRectangleBorder(),
              ),
              icon: const Icon(Icons.mic_rounded, size: 20),
              label: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  c.recording
                      ? 'Recording · Open'
                      : 'Recording stopped · Open',
                ),
              ),
            ),
          ),
          if (c.recording)
            IconButton(
              tooltip: 'Stop recording',
              color: onColor,
              onPressed: c.phase == AppPhase.busy ? null : c.pauseRecord,
              icon: const Icon(Icons.stop_rounded),
            ),
          const SizedBox(width: 6),
        ],
      ),
    );
  }
}

class _CompactPlayer extends StatelessWidget {
  const _CompactPlayer({required this.onOpen});
  final VoidCallback onOpen;
  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final path = c.playingPath;
    final title = path == null
        ? 'Recording'
        : c
              .recordingView(
                RecordingReference(fileId: c.fileIdFromPath(path), path: path),
              )
              .title;
    final color = AppColors.onInk;
    return _FloatingBar(
      key: const ValueKey('compact-player'),
      color: AppColors.ink,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: InkWell(
                  onTap: onOpen,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 8, 14),
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: color,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: c.isPlaying ? 'Pause' : 'Play',
                color: color,
                onPressed: c.togglePlayPause,
                icon: Icon(
                  c.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                  size: 28,
                ),
              ),
              IconButton(
                tooltip: 'Close player',
                color: color.withValues(alpha: 0.7),
                onPressed: c.stopPlayback,
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
              const SizedBox(width: 6),
            ],
          ),
          ExcludeSemantics(
            child: LinearProgressIndicator(
              value: c.playbackProgress,
              minHeight: 3,
              color: color,
              backgroundColor: color.withValues(alpha: 0.2),
            ),
          ),
        ],
      ),
    );
  }
}

class _NavBar extends StatelessWidget {
  const _NavBar({
    required this.index,
    required this.waitingActions,
    required this.onSelect,
  });

  final int index;
  final int waitingActions;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(32);
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: radius,
                boxShadow: AppColors.cardShadow,
              ),
              child: ClipRRect(
                borderRadius: radius,
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                  child: Container(
                    key: const ValueKey('bottom-navigation-bar'),
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: AppColors.bgCard.withValues(alpha: 0.82),
                      borderRadius: radius,
                      border: Border.all(
                        color: AppColors.border.withValues(alpha: 0.7),
                      ),
                    ),
                    child: Material(
                      color: Colors.transparent,
                      child: Row(
                        children: [
                          _NavItem(
                            key: const ValueKey('nav-home'),
                            icon: Icons.graphic_eq_rounded,
                            label: 'Home',
                            selected: index == 0,
                            onTap: () => onSelect(0),
                          ),
                          _NavItem(
                            key: const ValueKey('nav-actions'),
                            icon: Icons.task_alt_rounded,
                            label: 'To-do',
                            badge: waitingActions,
                            selected: index == 1,
                            onTap: () => onSelect(1),
                          ),
                          _NavItem(
                            key: const ValueKey('nav-device'),
                            icon: Icons.mic_none_rounded,
                            label: 'Device',
                            selected: index == 2,
                            onTap: () => onSelect(2),
                          ),
                          _NavItem(
                            key: const ValueKey('nav-settings'),
                            icon: Icons.tune_rounded,
                            label: 'Settings',
                            selected: index == 3,
                            onTap: () => onSelect(3),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badge = 0,
  });

  final int badge;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = selected ? AppColors.onInk : AppColors.textSecondary;
    return Expanded(
      child: Semantics(
        selected: selected,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(26),
          child: AnimatedContainer(
            key: selected ? const ValueKey('active-tab-indicator') : null,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            decoration: BoxDecoration(
              color: selected
                  ? AppColors.ink
                  : AppColors.ink.withValues(alpha: 0),
              borderRadius: BorderRadius.circular(26),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Badge(
                  isLabelVisible: badge > 0,
                  label: Text('$badge'),
                  child: Icon(icon, color: color, size: 22),
                ),
                const SizedBox(height: 3),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: color,
                    fontSize: 11,
                    height: 1.2,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
