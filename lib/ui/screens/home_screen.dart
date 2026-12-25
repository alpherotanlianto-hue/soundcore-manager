import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/scan_sheet.dart';
import '../widgets/widgets.dart';
import 'files_screen.dart';

/// A stable recording library; live and saved reading happens in detail routes.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _loadedFiles = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loadedFiles) return;
    _loadedFiles = true;
    final c = context.read<RecorderController>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      c.refreshFilesOnTabEnter();
    });
  }

  @override
  Widget build(BuildContext context) {
    return PageScaffold(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ConnectionHeader(onScan: () => showScanDevicesSheet(context)),
          const Expanded(
            child: FilesBody(
              key: ValueKey('files'),
              padding: EdgeInsets.fromLTRB(20, 4, 20, 0),
            ),
          ),
        ],
      ),
    );
  }
}

class _ConnectionHeader extends StatelessWidget {
  const _ConnectionHeader({required this.onScan});

  final VoidCallback onScan;

  /// Prefer real connection/STT status; never keep a stale "正在播放" line.
  static String _idleStatus(RecorderController c) {
    final m = c.statusMessage;
    if (m == null || m.isEmpty) return 'Connected';
    if (m.startsWith('Playing') || m.startsWith('Preparing to play')) {
      return 'Connected';
    }
    return m;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final online = c.connected;
    final live = c.isLiveSession;
    final name = c.displayDeviceName;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        MediaQuery.paddingOf(context).top + 16,
        20,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const PageTitle('Recordings'),
          const SizedBox(height: 14),
          SurfaceCard(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: AppColors.fill,
                    shape: BoxShape.circle,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: online
                      ? Padding(
                          padding: const EdgeInsets.all(6),
                          child: Image.asset(
                            'assets/product/d3200_device_white.webp',
                            fit: BoxFit.contain,
                            errorBuilder: (_, _, _) => Icon(
                              Icons.headphones_rounded,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        )
                      : Icon(
                          Icons.bluetooth_disabled_rounded,
                          color: AppColors.textSecondary,
                          size: 20,
                        ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        online || c.displayDevice != null
                            ? name
                            : 'No device connected',
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 15,
                          height: 1.3,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (!live) ...[
                        const SizedBox(height: 2),
                        Text(
                          online
                              ? (c.isPlaying
                                    ? (c.statusMessage?.startsWith(
                                                'Playing',
                                              ) ==
                                              true
                                          ? c.statusMessage!
                                          : 'Playing')
                                    : _idleStatus(c))
                              : 'Tap Scan to find your soundcore Work',
                          style: TextStyle(
                            fontSize: 13,
                            height: 1.3,
                            color: c.isPlaying
                                ? AppColors.accent
                                : AppColors.textSecondary,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (online)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Icon(Icons.circle, size: 10, color: AppColors.mint),
                  )
                else
                  Tooltip(
                    message: 'Scan',
                    child: FilledButton(
                      onPressed: onScan,
                      child: const Text('Scan'),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
