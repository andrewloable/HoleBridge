// The two questions a host's screen asks about access: whether to trust a server with another identity
// (docs/security.md#the-hosts-identity), and the PIN of the key (docs/security.md#the-pin-of-a-key).
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_controller.dart' show PinPrompt;
import '../keys/fingerprint.dart';

/// The warning that another server answered. Stop has the focus, so nobody trusts it by accident.
class IdentityWarning extends StatelessWidget {
  const IdentityWarning({
    required this.known,
    required this.refused,
    required this.onStop,
    required this.onTrust,
    super.key,
  });

  /// The identity the app has pinned, or empty for none.
  final String known;

  /// The identity the refused server proved, or empty when it proved none. Such a server cannot be trusted here.
  final String refused;

  final VoidCallback onStop;
  final VoidCallback onTrust;

  @override
  Widget build(BuildContext context) => _Card(
    title: known.isEmpty ? 'This server did not prove who it is' : 'This is not the server you used before',
    children: [
      const Text(
        'If you reinstalled HoleBridge or replaced the server, that is expected. If not, somebody may be pretending '
        'to be it.',
      ),
      const SizedBox(height: 8),
      if (known.isNotEmpty) Text('Before: ${fingerprint(known)}'),
      Text(refused.isEmpty ? 'Now: no valid identity' : 'Now: ${fingerprint(refused)}'),
      const SizedBox(height: 8),
      const Text('To check, run "holebridge key" on the server. It prints the real one as Server identity.'),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        children: [
          FilledButton(autofocus: true, onPressed: onStop, child: const Text('Stop')),
          if (refused.isNotEmpty) TextButton(onPressed: onTrust, child: const Text('Trust the new server')),
        ],
      ),
    ],
  );
}

/// The PIN prompt. [onSubmit] gets the 8 digits.
class PinCard extends StatefulWidget {
  const PinCard({required this.prompt, required this.onSubmit, super.key});

  final PinPrompt prompt;
  final ValueChanged<String> onSubmit;

  @override
  State<PinCard> createState() => _PinCardState();
}

class _PinCardState extends State<PinCard> {
  static const _length = 8;
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    if (_text.text.length == _length) widget.onSubmit(_text.text);
  }

  @override
  Widget build(BuildContext context) => _Card(
    title: 'This server wants a PIN',
    children: [
      if (widget.prompt.wrong) const Text('The server refused the PIN. It is wrong, or it was changed.'),
      if (widget.prompt.wait > 0)
        Text(
          'After several wrong PINs the server looks at one a minute. Try again in ${widget.prompt.wait} seconds.',
        ),
      const Text('Ask the owner of the server for it. The QR code and the link do not carry it.'),
      const SizedBox(height: 8),
      TextField(
        controller: _text,
        autofocus: true,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly, // also drops the space of "4821 9037"
          LengthLimitingTextInputFormatter(_length),
        ],
        autocorrect: false,
        enableSuggestions: false,
        textInputAction: TextInputAction.done,
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _submit(),
        decoration: const InputDecoration(labelText: 'PIN, 8 digits', border: OutlineInputBorder()),
      ),
      const SizedBox(height: 8),
      FilledButton(onPressed: _text.text.length == _length ? _submit : null, child: const Text('Connect')),
    ],
  );
}

class _Card extends StatelessWidget {
  const _Card({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    ),
  );
}
