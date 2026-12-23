import 'package:material_ui/material_ui.dart';

/// Says why iOS is about to ask for access to the local network. iOS shows its own question at the first LAN probe, once,
/// and gives the app no say in when (docs/architecture.md#platforms), so this comes before the first host is added.
/// Continue pops with true; going back pops with nothing.
class LocalNetworkScreen extends StatelessWidget {
  const LocalNetworkScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Your local network')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'HoleBridge looks for your host on the network this device is on, for the fastest connection at home. '
            'iOS asks for permission next: tap Allow.',
          ),
          const SizedBox(height: 12),
          const Text(
            'Without it, HoleBridge connects over the internet only, which can fail while you are at home. You can '
            'change it later in Settings, under Privacy & Security, Local Network.',
          ),
          const SizedBox(height: 24),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              key: const Key('local-network-continue'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Continue'),
            ),
          ),
        ],
      ),
    );
  }
}
