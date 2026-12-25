import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../audio/recording_highlights.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';

/// Compact play controls for a **local** exported file.
class InlinePlayer extends StatefulWidget {
  const InlinePlayer({super.key, required this.path, this.fileId});

  final String path;
  final int? fileId;

  @override
  State<InlinePlayer> createState() => _InlinePlayerState();
}

class _InlinePlayerState extends State<InlinePlayer> {
  Future<List<int>>? _highlights;

  @override
  void initState() {
    super.initState();
    _loadHighlights();
  }

  @override
  void didUpdateWidget(covariant InlinePlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path || oldWidget.fileId != widget.fileId) {
      _loadHighlights();
    }
  }

  void _loadHighlights() {
    final fileId = widget.fileId;
    _highlights = fileId == null
        ? null
        : readRecordingHighlights(widget.path, fileId);
  }

  static String _fmt(Duration d) {
    final total = d.inSeconds.abs();
    final m = (total ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  static String _speedLabel(double s) {
    if (s == s.roundToDouble()) return '${s.toInt()}×';
    return '$s×';
  }

  @override
  Widget build(BuildContext context) {
    final path = widget.path;
    final fileId = widget.fileId;
    final c = context.watch<RecorderController>();
    final loaded = c.playingPath == path;
    final playing = loaded && c.isPlaying;
    final canSeek =
        loaded && (c.duration > Duration.zero || c.position > Duration.zero);
    final progress = loaded ? c.playbackProgress : 0.0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (c.notificationPermissionDenied)
          Container(
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: AppColors.amber.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.amber.withValues(alpha: 0.4)),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.notifications_off_outlined,
                  size: 16,
                  color: AppColors.amber,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Playback notifications are off, so the lock-screen and '
                    'headset media controls will not show. Allow notifications '
                    'to see them.',
                    style: TextStyle(fontSize: 12, height: 1.35),
                  ),
                ),
                TextButton(
                  onPressed: c.openNotificationSettings,
                  child: const Text('Open Settings'),
                ),
              ],
            ),
          ),
        if (_highlights != null)
          FutureBuilder<List<int>>(
            future: _highlights,
            builder: (context, snapshot) {
              final marks = snapshot.data;
              if (snapshot.connectionState != ConnectionState.done ||
                  marks == null ||
                  marks.isEmpty) {
                return const SizedBox.shrink();
              }
              return SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    const Text('Highlights'),
                    for (final offset in marks)
                      TextButton(
                        onPressed: canSeek
                            ? () => c.seekTo(Duration(milliseconds: offset))
                            : null,
                        child: Text(
                          '${_fmt(Duration(milliseconds: offset))}.'
                          '${(offset % 1000 ~/ 10).toString().padLeft(2, '0')}',
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        Slider(
            padding: const EdgeInsets.symmetric(vertical: 14),
            value: progress,
            onChanged: canSeek
                ? (v) {
                    final totalMs = c.duration.inMilliseconds > 0
                        ? c.duration.inMilliseconds
                        : 1;
                    c.seekTo(Duration(milliseconds: (v * totalMs).round()));
                  }
                : null,
          ),
        Row(
          children: [
            Text(
              loaded ? _fmt(c.position) : '00:00',
              style: TextStyle(
                fontSize: 12,
                color: AppColors.textSecondary,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            if (loaded) ...[
              const Spacer(),
              Text(
                _fmt(c.duration),
                style: TextStyle(
                  fontSize: 12,
                  color: AppColors.textSecondary,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 4),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: [
            PopupMenuButton<double>(
              tooltip: 'Playback speed',
              initialValue: c.playbackSpeed,
              onSelected: c.setPlaybackSpeed,
              itemBuilder: (_) => [
                for (final speed in RecorderController.playbackSpeeds)
                  PopupMenuItem(value: speed, child: Text(_speedLabel(speed))),
              ],
              child: Container(
                constraints: const BoxConstraints(minWidth: 72, minHeight: 48),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  color: AppColors.fill,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _speedLabel(c.playbackSpeed),
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                    ),
                    const Icon(Icons.expand_more_rounded, size: 20),
                  ],
                ),
              ),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _IconBtn(
                  icon: Icons.replay_5_rounded,
                  tooltip: 'Back 5 seconds',
                  onPressed: canSeek
                      ? () => c.seekBy(const Duration(seconds: -5))
                      : null,
                ),
                const SizedBox(width: 2),
                Material(
                  color: AppColors.ink,
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () => c.playExported(path, fileId: fileId),
                    child: SizedBox(
                      width: 60,
                      height: 60,
                      child: Tooltip(
                        message: playing ? 'Pause' : 'Play recording',
                        child: Icon(
                          playing
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: AppColors.onInk,
                          size: 32,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                _IconBtn(
                  icon: Icons.forward_5_rounded,
                  tooltip: 'Forward 5 seconds',
                  onPressed: canSeek
                      ? () => c.seekBy(const Duration(seconds: 5))
                      : null,
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

class _IconBtn extends StatelessWidget {
  const _IconBtn({required this.icon, required this.tooltip, this.onPressed});

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: IconButton(
        onPressed: onPressed,
        icon: Icon(icon, size: 30),
        color: onPressed == null ? AppColors.textMuted : AppColors.textPrimary,
        constraints: const BoxConstraints(minWidth: 52, minHeight: 52),
      ),
    );
  }
}
