import 'package:intl/intl.dart' show Bidi;
import 'package:material_ui/material_ui.dart';
import '../services/folder_videos.dart';
import 'package:photo_manager/photo_manager.dart';

/// Displays all metadata for [asset] (name, date, source, length, size, resolution),
/// with an optional Rename action.
Future<void> showVideoInfoSheet(
  BuildContext context,
  AssetEntity asset, {
  Future<bool> Function(AssetEntity asset, String newName)? onRenameVideo,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final title = asset.title?.isNotEmpty == true ? asset.title! : 'Local Video';
  final source = asset.relativePath?.isNotEmpty == true
      ? asset.relativePath!
      : 'Device Videos';
  final date = _formatDate(asset.createDateTime);
  final length = _formatDuration(asset.videoDuration);
  final resolution = asset.width > 0 && asset.height > 0
      ? '${asset.width} × ${asset.height}'
      : 'Unknown';

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.grey.shade900,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetContext) {
      return SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Video Info',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (onRenameVideo != null)
                    TextButton.icon(
                      onPressed: () async {
                        final renamedTo = await showDialog<String>(
                          context: sheetContext,
                          builder: (_) => _RenameVideoDialog(
                            initialName: title,
                          ),
                        );
                        if (renamedTo == null || !sheetContext.mounted) return;
                        final ok = await onRenameVideo(asset, renamedTo);
                        if (!sheetContext.mounted) return;
                        if (ok) {
                          Navigator.of(sheetContext).pop();
                          messenger?.showSnackBar(
                            SnackBar(
                              content: Text('Renamed to "$renamedTo".'),
                            ),
                          );
                        } else {
                          messenger?.showSnackBar(
                            const SnackBar(
                              content: Text('Could not rename video.'),
                            ),
                          );
                        }
                      },
                      style: TextButton.styleFrom(
                        foregroundColor: const Color(0xFFFF2C55),
                      ),
                      icon: const Icon(Icons.edit_rounded, size: 18),
                      label: const Text('Rename'),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              _InfoRow(icon: Icons.title_rounded, label: 'Name', value: title),
              _InfoRow(
                icon: Icons.calendar_today_rounded,
                label: 'Date',
                value: date,
              ),
              _InfoRow(
                icon: Icons.folder_outlined,
                label: 'Source',
                value: source,
              ),
              _InfoRow(
                icon: Icons.timer_outlined,
                label: 'Length',
                value: length,
              ),
              FutureBuilder<int>(
                future: FolderVideos.isFile(asset.id)
                    ? FolderVideos.file(asset.id).length()
                    : asset.fileSize,
                builder: (context, snapshot) {
                  final sizeText = snapshot.hasData
                      ? _formatBytes(snapshot.data!)
                      : 'Loading...';
                  return _InfoRow(
                    icon: Icons.storage_rounded,
                    label: 'Size',
                    value: sizeText,
                  );
                },
              ),
              _InfoRow(
                icon: Icons.aspect_ratio_rounded,
                label: 'Resolution',
                value: resolution,
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// Prompts the user once in-app to confirm permanently deleting [asset].
Future<bool> confirmDeleteVideo(BuildContext context, AssetEntity asset) async {
  final videoName = asset.title?.isNotEmpty == true
      ? asset.title!
      : 'this video';
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      backgroundColor: Colors.grey.shade900,
      title: const Text(
        'Delete Video?',
        style: TextStyle(color: Colors.white),
      ),
      content: Text(
        'This will permanently delete "$videoName" from your phone. This cannot be undone.',
        style: const TextStyle(color: Colors.white70),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          style: TextButton.styleFrom(
            foregroundColor: const Color(0xFFFF2C55),
          ),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  return confirmed == true;
}

String _formatDate(DateTime dt) {
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  return '$y-$m-$d $hh:$mm';
}

String _formatDuration(Duration duration) {
  final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  if (duration.inHours > 0) {
    return '${duration.inHours}:$minutes:$seconds';
  }
  return '$minutes:$seconds';
}

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var unitIndex = 0;
  while (value >= 1024 && unitIndex < units.length - 1) {
    value /= 1024;
    unitIndex++;
  }
  return '${value.toStringAsFixed(unitIndex == 0 ? 0 : 1)} ${units[unitIndex]}';
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: Colors.white54),
          const SizedBox(width: 12),
          SizedBox(
            width: 82,
            child: Text(
              label,
              style: const TextStyle(color: Colors.white54, fontSize: 14),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RenameVideoDialog extends StatefulWidget {
  const _RenameVideoDialog({required this.initialName});

  final String initialName;

  @override
  State<_RenameVideoDialog> createState() => _RenameVideoDialogState();
}

class _RenameVideoDialogState extends State<_RenameVideoDialog> {
  late final TextEditingController _controller;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    final dotIndex = widget.initialName.lastIndexOf('.');
    final baseName = dotIndex > 0
        ? widget.initialName.substring(0, dotIndex)
        : widget.initialName;
    _controller = TextEditingController(text: baseName)
      ..selection = TextSelection(baseOffset: 0, extentOffset: baseName.length);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _controller.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _errorText = 'Enter a video name');
      return;
    }
    Navigator.of(context).pop(trimmed);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: Colors.grey.shade900,
      title: const Text(
        'Rename Video',
        style: TextStyle(color: Colors.white),
      ),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textDirection: Bidi.startsWithRtl(_controller.text)
            ? TextDirection.rtl
            : TextDirection.ltr,
        onChanged: (_) => setState(() => _errorText = null),
        autocorrect: false,
        textInputAction: TextInputAction.done,
        style: const TextStyle(color: Colors.white),
        decoration: InputDecoration(
          hintText: 'Video name',
          hintStyle: const TextStyle(color: Colors.white38),
          errorText: _errorText,
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: _submit,
          style: TextButton.styleFrom(
            foregroundColor: const Color(0xFFFF2C55),
          ),
          child: const Text('Save'),
        ),
      ],
    );
  }
}
