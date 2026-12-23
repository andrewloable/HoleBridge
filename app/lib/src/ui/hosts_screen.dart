// The Hosts screen (docs/cli.md#the-app): every host this app holds, to open, rename or remove one, and Add host.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app_controller.dart';
import '../engine/ipc_codec.dart' show IpcDesync;
import '../store/host_store.dart';

/// Lists the hosts by name, in the order they were added. [onOpen] opens one, [onAdd] opens the add-host screen, and
/// [onRemoved] runs after a host is gone, because a screen of that host may still be open underneath. No key is shown.
class HostsScreen extends StatelessWidget {
  const HostsScreen({
    super.key,
    required this.controller,
    required this.onOpen,
    required this.onAdd,
    required this.onRemoved,
  });

  final AppController controller;
  final void Function(String hostId) onOpen;
  final VoidCallback onAdd;
  final VoidCallback onRemoved;

  Future<void> _rename(BuildContext context, Host host) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(
        name: host.name,
        others: [
          for (final other in controller.hosts)
            if (other.id != host.id) other.name,
        ],
      ),
    );
    if (name == null || name == host.name) return;
    try {
      await controller.renameHost(host.id, name);
    } catch (error) {
      // The name is saved by then. Opening the host connects it again and says what is wrong.
      if (error is! StateError && error is! TimeoutException && error is! IpcDesync) rethrow;
    }
  }

  Future<void> _remove(BuildContext context, Host host) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${host.name}?'),
        content: const Text('This app forgets its key. To use it again you need its QR code, link or key.'),
        actions: [
          TextButton(autofocus: true, onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Remove')),
        ],
      ),
    );
    if (sure != true) return;
    await controller.removeHost(host.id);
    onRemoved();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Hosts')),
    body: ListenableBuilder(
      listenable: controller,
      builder: (context, _) => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          for (final (i, host) in controller.hosts.indexed)
            // The buttons sit beside the tile, not in it: the arrows of a TV remote cannot reach a button in a tile.
            Row(
              children: [
                Expanded(
                  child: ListTile(autofocus: i == 0, title: Text(host.name), onTap: () => onOpen(host.id)),
                ),
                IconButton(
                  icon: const Icon(Icons.edit),
                  tooltip: 'Rename ${host.name}',
                  onPressed: () => _rename(context, host),
                ),
                IconButton(
                  icon: const Icon(Icons.delete),
                  tooltip: 'Remove ${host.name}',
                  onPressed: () => _remove(context, host),
                ),
              ],
            ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(onPressed: onAdd, child: const Text('Add host')),
          ),
        ],
      ),
    ),
  );
}

/// Asks for a host's new name and returns it, trimmed. A name is refused when it has no a to z or 0 to 9, or gives the
/// same VPN name as one of [others]: the engine and the VPN names tell the hosts apart by it.
class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.name, required this.others});

  final String name;
  final List<String> others;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _text = TextEditingController(text: widget.name);
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _save() {
    final name = _text.text.trim();
    if (vpnLabel(name).isEmpty) {
      setState(() => _error = 'Use at least one letter from A to Z or a digit.');
    } else if (widget.others.any((other) => vpnLabel(other) == vpnLabel(name))) {
      setState(() => _error = 'Another host has this name.');
    } else {
      Navigator.pop(context, name);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('Rename ${widget.name}'),
    content: TextField(
      controller: _text,
      autofocus: true,
      maxLength: 40,
      decoration: InputDecoration(errorText: _error),
      onChanged: (_) {
        if (_error != null) setState(() => _error = null);
      },
      onSubmitted: (_) => _save(),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      TextButton(onPressed: _save, child: const Text('Save')),
    ],
  );
}
