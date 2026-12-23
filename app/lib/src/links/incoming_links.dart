// Links the installed app is opened with (docs/cli.md#hosting, Opening the link;
// docs/architecture.md#adding-a-host-to-a-tv-handoff): a key link (/k) opens Add host with the link filled
// in, a handoff link (/h) opens the handoff send screen, and anything else shows an error.
import '../errors.g.dart';
import 'links.dart';

/// What a link the app was opened with asks it to do.
sealed class LinkAction {
  const LinkAction();
}

/// A key link: open Add host with [link] filled in. The host is added only when the user taps Add host,
/// because any web page or message can open a link.
class AddHostFromLink extends LinkAction {
  const AddHostFromLink(this.link);

  /// The link text as it was opened.
  final String link;
}

/// A handoff link: open the handoff send screen with [link], the text as it was opened. It is never rebuilt
/// from the parsed link, because the engine gets it as given (handoff.send).
class SendHandoff extends LinkAction {
  const SendHandoff(this.link);

  final String link;
}

/// A link that is neither: show [code] and open nothing.
class InvalidLink extends LinkAction {
  const InvalidLink(this.code);

  /// The HB- catalog code: the one the parse error names, else HB-KEY-INVALID.
  final String code;
}

/// Reads [text] with parseAppLink and says what the app does with it. Never throws.
LinkAction actionFor(String text) {
  try {
    return switch (parseAppLink(text)) {
      KeyLink() => AddHostFromLink(text),
      HandoffLink() => SendHandoff(text),
    };
  } on FormatException catch (error) {
    final code = _catalogCode.firstMatch(error.message)?.group(1);
    return InvalidLink(code != null && errorCatalog.containsKey(code) ? code : 'HB-KEY-INVALID');
  }
}

/// The catalog code that starts a key-link fault's message (links.dart, _keyFault).
final _catalogCode = RegExp(r'^(HB-[A-Z0-9-]+):');
