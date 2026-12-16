import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:photo_manager/photo_manager.dart';

import '../services/folder_videos.dart';
import '../services/playback_store.dart';

Future<double?> chooseSpeed(BuildContext context, double current) {
  return showModalBottomSheet<double>(
    context: context,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          const ListTile(title: Text('Playback speed')),
          for (final speed in PlaybackStore.speeds)
            ListTile(
              title: Text(speedLabel(speed)),
              trailing: speed == current
                  ? const Icon(Icons.check_rounded)
                  : null,
              onTap: () => Navigator.pop(context, speed),
            ),
        ],
      ),
    ),
  );
}

Future<int?> chooseSeekDuration(BuildContext context, int current) async {
  final choice = await showModalBottomSheet<int>(
    context: context,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          const ListTile(title: Text('Seek duration')),
          for (final seconds in [5, 10, 0])
            ListTile(
              title: Text(
                seconds == 0 ? 'Custom duration' : '$seconds seconds',
              ),
              trailing:
                  (seconds == 0
                      ? ![5, 10].contains(current)
                      : current == seconds)
                  ? const Icon(Icons.check)
                  : null,
              onTap: () => Navigator.pop(context, seconds),
            ),
        ],
      ),
    ),
  );
  if (choice != 0 || !context.mounted) return choice;
  final form = GlobalKey<FormState>();
  var value = current;
  return showDialog<int>(
    context: context,
    builder: (context) {
      void save() {
        if (form.currentState!.validate()) Navigator.of(context).pop(value);
      }

      return AlertDialog(
        title: const Text('Custom duration'),
        content: Form(
          key: form,
          child: TextFormField(
            initialValue: '$current',
            autofocus: true,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'Seconds'),
            validator: (text) {
              value = int.tryParse(text ?? '', radix: 10) ?? 0;
              return value > 0 ? null : 'Enter a positive whole number';
            },
            onFieldSubmitted: (_) => save(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(onPressed: save, child: const Text('Save')),
        ],
      );
    },
  );
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.store, required this.catalog});
  final PlaybackStore store;
  final ValueListenable<List<AssetEntity>> catalog;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          return ListView(
            children: [
              const _SectionTitle('PLAYBACK'),
              ListTile(
                title: const Text('Playback speed'),
                trailing: _SettingValue(speedLabel(store.speed)),
                onTap: () async {
                  final speed = await chooseSpeed(context, store.speed);
                  if (context.mounted && speed != null) {
                    await store.setSpeed(speed);
                  }
                },
              ),
              SwitchListTile(
                title: const Text('Continue watching'),
                value: store.continueWatching,
                onChanged: store.setContinueWatching,
              ),
              const _SectionTitle('GESTURES'),
              SwitchListTile(
                title: const Text('Double-tap seeking'),
                value: store.edgeSeek,
                onChanged: store.setEdgeSeek,
              ),
              ListTile(
                title: const Text('Seek duration'),
                trailing: _SettingValue('${store.seekSeconds} sec'),
                enabled: store.edgeSeek,
                onTap: () async {
                  final seconds = await chooseSeekDuration(
                    context,
                    store.seekSeconds,
                  );
                  if (context.mounted && seconds != null) {
                    await store.setSeekSeconds(seconds);
                  }
                },
              ),
              SwitchListTile(
                title: const Text('Adaptive speed boost'),
                value: store.adaptiveBoost,
                onChanged: store.setAdaptiveBoost,
              ),
              const _SectionTitle('LIBRARY'),
              ListTile(
                title: const Text('Hidden folders'),
                trailing: _SettingValue('${store.hidden.length}'),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        _FolderPicker(store: store, catalog: catalog),
                  ),
                ),
              ),
              _FilterSavedSwitch(store),
              ListTile(
                title: const Text('Extra folders (.nomedia)'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => const _ExtraFolders(),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.label);
  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 18, 16, 4),
    child: Text(
      label,
      style: Theme.of(context).textTheme.labelMedium?.copyWith(
        color: Theme.of(context).colorScheme.primary,
        letterSpacing: 1.2,
        fontWeight: FontWeight.bold,
      ),
    ),
  );
}

class _SettingValue extends StatelessWidget {
  const _SettingValue(this.value);
  final String value;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(value),
      const SizedBox(width: 8),
      const Icon(Icons.chevron_right),
    ],
  );
}

class _FilterSavedSwitch extends StatelessWidget {
  const _FilterSavedSwitch(this.store);
  final PlaybackStore store;

  @override
  Widget build(BuildContext context) => SwitchListTile(
    title: const Text('Apply to likes and collections'),
    value: store.filterSaved,
    onChanged: store.setFilterSaved,
  );
}

class _FolderPicker extends StatefulWidget {
  const _FolderPicker({required this.store, required this.catalog});
  final PlaybackStore store;
  final ValueListenable<List<AssetEntity>> catalog;
  @override
  State<_FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<_FolderPicker> {
  late final _hidden = {...widget.store.hidden};
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Hidden folders'),
        actions: [
          TextButton(
            onPressed: () async {
              await widget.store.setHidden(_hidden);
              if (context.mounted) Navigator.pop(context);
            },
            child: const Text('Apply'),
          ),
        ],
      ),
      body: ValueListenableBuilder(
        valueListenable: widget.catalog,
        builder: (context, videos, _) {
          final counts = {for (final folder in widget.store.hidden) folder: 0};
          for (final video in videos) {
            final folder = folderOf(video);
            counts[folder] = (counts[folder] ?? 0) + 1;
          }
          final paths = counts.keys.toList()..sort();
          return ListView.builder(
            itemCount: paths.length + 1,
            itemBuilder: (context, i) {
              if (i == 0) {
                return Column(
                  children: [
                    ListenableBuilder(
                      listenable: widget.store,
                      builder: (_, _) => _FilterSavedSwitch(widget.store),
                    ),
                    const Divider(),
                    const ListTile(title: Text('Choose folders to hide')),
                  ],
                );
              }
              final path = paths[i - 1];
              final count = counts[path];
              return CheckboxListTile(
                title: Text(path.isEmpty ? 'Unknown folder' : path),
                subtitle: Text('$count ${count == 1 ? "video" : "videos"}'),
                value: _hidden.contains(path),
                onChanged: (checked) => setState(() {
                  if (checked == true) {
                    _hidden.add(path);
                  } else {
                    _hidden.remove(path);
                  }
                }),
              );
            },
          );
        },
      ),
    );
  }
}

class _ExtraFolders extends StatefulWidget {
  const _ExtraFolders();
  @override
  State<_ExtraFolders> createState() => _ExtraFoldersState();
}

class _ExtraFoldersState extends State<_ExtraFolders> {
  List<String> _folders = [];

  @override
  void initState() {
    super.initState();
    FolderVideos.folders().then((value) {
      if (mounted) setState(() => _folders = value);
    });
  }

  Future<void> _save(List<String> folders) async {
    await FolderVideos.setFolders(folders);
    if (mounted) setState(() => _folders = folders);
  }

  Future<void> _add() async {
    if (!await FolderVideos.hasAccess()) {
      await FolderVideos.requestAccess();
      return;
    }
    final path = await FolderVideos.pickFolder();
    if (path != null && !_folders.contains(path)) {
      await _save([..._folders, path]);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Extra folders')),
    body: ListView(
      children: [
        const Padding(
          padding: EdgeInsets.all(16),
          child: Text(
            'Videos under .nomedia or dot folders inside these folders are '
            'added. The first tap on Add asks for All files access; tap Add '
            'again after allowing it. Close and reopen the app to load changes.',
          ),
        ),
        for (final folder in _folders)
          ListTile(
            title: Text(folder),
            trailing: IconButton(
              icon: const Icon(Icons.close),
              onPressed: () => _save([..._folders]..remove(folder)),
            ),
          ),
        ListTile(
          leading: const Icon(Icons.add),
          title: const Text('Add folder'),
          onTap: _add,
        ),
      ],
    ),
  );
}
