// The browser screen: opens one web service in the in-app browser, in the system browser, or shows its
// address (docs/cli.md#the-app, docs/architecture.md#the-in-app-browser).
import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../app_controller.dart';
import 'browser_mode.dart';
import 'cert_trust.dart';
import 'origin_map.dart';
import 'profiles.dart';
import '../tv/cursor_overlay.dart';

/// The page's events, as the browser screen handles them. A WebView adapter calls these from its
/// platform callbacks.
class WebViewHandlers {
  const WebViewHandlers({
    required this.onNavigation,
    required this.onCertificate,
    required this.onTlsFailure,
  });

  /// A navigation request to [url], as the page gives it. Returns true to let the navigation go on,
  /// false to cancel it. Answered at once, because a WebView callback needs its answer straight away.
  final bool Function(String url) onNavigation;

  /// A certificate the page presents, and whether the platform trusts it. Completes with true to
  /// proceed with the page, false to cancel it. Decided through CertTrust.decide.
  final Future<bool> Function(Uint8List certDer, bool platformTrusted)
  onCertificate;

  /// A load of [url] failed in TLS: the handshake was refused, or the server does not speak TLS.
  final void Function(Uri url) onTlsFailure;
}

/// A WebView for one storage profile. The platform adapter implements it over a WebView package, and
/// the tests implement it as a fake. The screen loads pages into it and disposes it when it closes.
abstract interface class BrowserWebView {
  /// The widget that shows the page. The screen puts it in its body whenever it uses a WebView.
  Widget build(BuildContext context);

  /// Loads [url] in the view.
  Future<void> load(Uri url);

  /// Frees the view. The screen calls it once, when it closes.
  void dispose();
}

/// Creates a WebView, reporting the page's events to [handlers]. [profile] is the result of
/// Profiles.profileFor in separate mode. In shared mode it is null, which means the platform's one
/// default store, and Profiles is not asked.
typedef WebViewFactory = BrowserWebView Function(
  Object? profile,
  WebViewHandlers handlers,
);

/// Shows one web service (docs/cli.md#the-app).
///
/// Open loads the service's address for its kind (https:// or http://). Try opening loads https://
/// and falls back to http:// after a TLS failure. The address is 127.0.0.1 on the service's local
/// port, or the service's VPN name when VPN mode is on. System mode opens the address in the system
/// browser through [launchExternal], with the login warning. AddressOnly shows the address and opens
/// nothing.
///
/// Shared mode (a WebView without per-service storage) opens the same pages in the in-app browser with
/// the default store, and shows the same login warning as system mode. Separate mode shows no warning.
///
/// Open never falls back to http://: only Try opening does, once, and only for a TLS failure of the
/// service's own https address. A user who refuses the service's certificate is never sent to http://
/// either. When the service has no local port bound (ServiceView.port is null) and there is no VPN name,
/// there is no address: the screen loads and launches nothing, creates no WebView and shows "Not
/// connected yet", as the host screen's tile does.
///
/// A certificate event (WebViewHandlers.onCertificate) goes through [trust]:
/// - allowed by the decision: completes true, with no dialog;
/// - first use or a changed certificate: a dialog shows the fingerprint (first use) or both
///   fingerprints (changed), with two buttons keyed ValueKey('cert-trust-accept') and
///   ValueKey('cert-trust-reject'). Accept pins the new certificate through [trust] and completes true.
///   Reject, or dismissing the dialog (system Back, or a tap outside), pins nothing and completes false.
///   A pin is never replaced without Accept.
///
/// Every navigation goes through mapNavigation: a link to the service's real address is loaded at the
/// local address instead. A link that does not parse (Uri.tryParse gives null), or that maps nowhere,
/// opens normally. Certificate events go through [trust].
class BrowserScreen extends StatefulWidget {
  const BrowserScreen({
    required this.hostId,
    required this.service,
    required this.mode,
    required this.tryOpening,
    required this.originContext,
    required this.vpnName,
    required this.profiles,
    required this.trust,
    required this.createWebView,
    required this.launchExternal,
    this.isTv = false,
    super.key,
  });

  /// The host the service belongs to. Its storage profile and certificate pins are kept under it.
  final String hostId;

  /// True on an Android TV. In the in-app browser the page then gets the D-pad cursor, when the view implements
  /// CursorController.
  final bool isTv;

  /// The service: its name, its kind and the local port bound for it.
  final ServiceView service;

  /// How the service opens on this platform (modeFor).
  final BrowserMode mode;

  /// True for Try opening (https:// first, with a fallback to http://). False for Open (the scheme
  /// of the service's kind).
  final bool tryOpening;

  /// What the origin mapping knows about the host.
  final OriginContext originContext;

  /// The service's VPN name, used in place of 127.0.0.1 and the local port when VPN mode is on. Null
  /// when VPN mode is off.
  final String? vpnName;

  /// Gives the service's storage profile. Separate mode opens the profile of this service and host.
  final Profiles profiles;

  /// Trust on first use for the service's certificate.
  final CertTrust trust;

  /// Creates the WebView for the profile.
  final WebViewFactory createWebView;

  /// Opens a URL in the system browser. The app passes url_launcher; the tests pass a recorder.
  final Future<bool> Function(Uri url) launchExternal;

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends State<BrowserScreen> {
  BrowserWebView? _view;

  /// True when the service could not be opened: its profile, its view or its first load failed.
  bool _failed = false;

  /// True when the system browser could not be started.
  bool _launchFailed = false;

  /// True once Try opening has fallen back to http://. It falls back at most once.
  bool _fellBack = false;

  /// True once the user has refused a certificate on this screen. A refusal is never followed by a
  /// fallback to http://: that would send the service in clear after the user said no.
  bool _refusedCertificate = false;

  /// True while a certificate dialog is on screen. A second certificate meanwhile is refused, not queued.
  bool _certDialogOpen = false;

  /// The origin mapping for this screen. Its VPN mode is taken from [BrowserScreen.vpnName], so the
  /// mapping and the screen's own address always agree.
  OriginContext get _mapping => OriginContext(
    lanAddresses: widget.originContext.lanAddresses,
    services: widget.originContext.services,
    vpnMode: widget.vpnName != null,
  );

  /// The scheme Open uses: https for an https service, http otherwise. Try opening always starts on https.
  String get _scheme =>
      widget.tryOpening || widget.service.kind == 'https' ? 'https' : 'http';

  /// The address of the service in [scheme]: its VPN name when VPN mode is on, otherwise 127.0.0.1 on
  /// its bound local port. Null when there is neither, so there is nothing to open. A missing port is
  /// never passed on as null: Uri would then build https://127.0.0.1/, which is the loopback's own port
  /// 443, some other program.
  Uri? _addressFor(String scheme) {
    final name = widget.vpnName;
    if (name != null) return Uri(scheme: scheme, host: name, path: '/');
    final port = widget.service.port;
    if (port == null || port < 1 || port > 65535) return null;
    return Uri(scheme: scheme, host: '127.0.0.1', port: port, path: '/');
  }

  @override
  void initState() {
    super.initState();
    if (_addressFor(_scheme) == null) return;
    switch (widget.mode) {
      case BrowserMode.separate:
      case BrowserMode.shared:
        unawaited(_openInView());
      case BrowserMode.system:
        unawaited(_openInSystemBrowser());
      case BrowserMode.addressOnly:
        break;
    }
  }

  /// Creates the service's view (separate mode: its own storage profile; shared mode: the default
  /// store) and loads the service in it. A failure shows an error on the screen, not an exception.
  Future<void> _openInView() async {
    final address = _addressFor(_scheme);
    if (address == null) return;
    try {
      final profile = widget.mode == BrowserMode.shared
          ? null
          : await widget.profiles.profileFor(
              widget.hostId,
              widget.service.name,
            );
      if (!mounted) return;
      final view = widget.createWebView(
        profile,
        WebViewHandlers(
          onNavigation: _onNavigation,
          onCertificate: _onCertificate,
          onTlsFailure: _onTlsFailure,
        ),
      );
      setState(() => _view = view);
      await view.load(address);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  /// Starts the service in the system browser. A launch that does not start is shown, not thrown.
  Future<void> _openInSystemBrowser() async {
    final address = _addressFor(_scheme);
    if (address == null) return;
    var launched = false;
    try {
      launched = await widget.launchExternal(address);
    } catch (_) {
      launched = false;
    }
    if (!launched && mounted) setState(() => _launchFailed = true);
  }

  /// Loads [url] in the view from a callback that cannot wait for the load (a navigation or a TLS
  /// failure). Nothing is loaded once the screen has closed, because the view is freed then.
  void _loadFromCallback(Uri url) {
    final view = _view;
    if (view == null || !mounted) return;
    unawaited(_loadInView(view, url));
  }

  /// Loads [url] in [view]. A load that fails shows the same error as a failed first load.
  Future<void> _loadInView(BrowserWebView view, Uri url) async {
    try {
      await view.load(url);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  /// A navigation request. A link to the service's real address is cancelled and loaded at its local
  /// address instead. Any other link, or one that does not parse, goes on in the page.
  bool _onNavigation(String url) {
    final target = Uri.tryParse(url);
    if (target == null) return true;
    final mapped = mapNavigation(target, _mapping);
    if (mapped == null) return true;
    _loadFromCallback(mapped);
    return false;
  }

  /// A load of [url] failed in TLS. Only Try opening falls back, once, and only when the failed load is
  /// this service's own https address (not another site the page linked to) and the user has not
  /// refused its certificate. The fallback is to the http:// address of the same service.
  void _onTlsFailure(Uri url) {
    if (!widget.tryOpening || _fellBack || _refusedCertificate) return;
    final https = _addressFor('https');
    final http = _addressFor('http');
    if (https == null || http == null) return;
    if (url.scheme != https.scheme ||
        url.host != https.host ||
        url.port != https.port) {
      return;
    }
    _fellBack = true;
    _loadFromCallback(http);
  }

  /// A certificate the page presents. Decided through [CertTrust]: an allowed certificate completes true
  /// with no dialog. A first-use or changed certificate is asked about, and only Trust completes true,
  /// pinning the certificate. Any other answer completes false and pins nothing. A failure to check or
  /// pin the certificate also completes false, so nothing is allowed without a decision.
  Future<bool> _onCertificate(Uint8List certDer, bool platformTrusted) async {
    try {
      final decision = await widget.trust.decide(
        widget.hostId,
        widget.service.name,
        certDer,
        platformTrusted,
      );
      final bool accepted;
      switch (decision) {
        case TrustAllow():
          return true;
        case TrustAskFirstUse(:final fingerprint):
          accepted = await _askCertificate(
            pinned: null,
            presented: fingerprint,
          );
        case TrustWarnChanged(:final oldFingerprint, :final newFingerprint):
          accepted = await _askCertificate(
            pinned: oldFingerprint,
            presented: newFingerprint,
          );
      }
      if (!accepted) return false;
      await widget.trust.pin(widget.hostId, widget.service.name, certDer);
      return true;
    } catch (_) {
      _refusedCertificate = true;
      return false;
    }
  }

  /// Shows the certificate dialog and waits for the answer. True only for Trust. A dialog that is
  /// already open, or a screen that has closed, refuses without asking. Any dismissal (a button, system
  /// Back or a tap outside) is an answer of null, which is not trust. A certificate refused because a
  /// dialog is already open counts as a refusal: Try opening does not fall back to http:// afterwards.
  Future<bool> _askCertificate({
    required String? pinned,
    required String presented,
  }) async {
    if (!mounted) return false;
    if (_certDialogOpen) {
      _refusedCertificate = true;
      return false;
    }
    _certDialogOpen = true;
    final answer = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (context) =>
          _certificateDialog(context, pinned: pinned, presented: presented),
    );
    _certDialogOpen = false;
    if (answer != true) _refusedCertificate = true;
    return answer == true;
  }

  /// The certificate dialog. [pinned] is the fingerprint pinned for the service, or null on first use.
  /// Cancel pops false and Trust pops true; the keys are the ones the tests and the docs name.
  Widget _certificateDialog(
    BuildContext context, {
    required String? pinned,
    required String presented,
  }) {
    final text = Theme.of(context).textTheme;
    return AlertDialog(
      title: Text(
        pinned == null ? 'Trust this certificate?' : 'The certificate changed',
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              pinned == null
                  ? 'This service presents a certificate this device does not trust. Trust it only if you '
                        'expect this certificate. Its SHA-256 fingerprint is:'
                  : 'This service now presents a different certificate from the one you trusted before. It '
                        'may have been renewed or reinstalled, or someone may be intercepting the connection.',
            ),
            if (pinned != null) ...[
              const SizedBox(height: 12),
              Text('Trusted before', style: text.labelLarge),
              Text(pinned),
            ],
            const SizedBox(height: 12),
            Text(
              pinned == null ? 'Fingerprint' : 'Presented now',
              style: text.labelLarge,
            ),
            Text(presented),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('cert-trust-reject'),
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        TextButton(
          key: const ValueKey('cert-trust-accept'),
          onPressed: () => Navigator.pop(context, true),
          child: Text(pinned == null ? 'Trust' : 'Trust new certificate'),
        ),
      ],
    );
  }

  @override
  void dispose() {
    _view?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final address = _addressFor(_scheme);
    return Scaffold(
      appBar: AppBar(title: Text(widget.service.name)),
      body: address == null
          ? const Center(child: Text('Not connected yet'))
          : switch (widget.mode) {
              BrowserMode.separate || BrowserMode.shared => _webBody(context),
              BrowserMode.system => _systemBody(context, address),
              BrowserMode.addressOnly => _addressBody(context, address),
            },
    );
  }

  /// The page in the in-app browser, with the login warning in shared mode.
  Widget _webBody(BuildContext context) {
    final view = _view;
    return Column(
      children: [
        if (warnsAboutLoginCollisions(widget.mode)) _loginWarning(context),
        Expanded(
          child: _failed
              ? const Center(child: Text('Could not open this service.'))
              : view == null
              ? const Center(child: CircularProgressIndicator())
              : _page(view),
        ),
      ],
    );
  }

  /// The live page; on a TV, inside the D-pad cursor when the view can take its taps and scrolls. Only the
  /// page is wrapped: the progress indicator, the error and the login warning stay outside the overlay.
  Widget _page(BrowserWebView view) {
    final page = view.build(context);
    if (!widget.isTv) return page;
    if (view case final CursorController cursor) return CursorOverlay(controller: cursor, child: page);
    return page;
  }

  /// The service opened in the system browser, with the login warning.
  Widget _systemBody(BuildContext context, Uri address) => _centered([
    _loginWarning(context),
    Text(
      _launchFailed
          ? 'Could not open the system browser. Open this address in a browser yourself:'
          : 'This service opens in the system browser:',
      textAlign: TextAlign.center,
    ),
    Text(address.toString(), textAlign: TextAlign.center),
  ]);

  /// The address only, for a device with no browser to open it in.
  Widget _addressBody(BuildContext context, Uri address) => _centered([
    const Text('Address of this service:', textAlign: TextAlign.center),
    Text(address.toString(), textAlign: TextAlign.center),
  ]);

  Widget _loginWarning(BuildContext context) => Container(
    width: double.infinity,
    color: Theme.of(context).colorScheme.errorContainer,
    padding: const EdgeInsets.all(12),
    child: const Text(
      'Every service on this host uses 127.0.0.1 in one shared browser store, so logins can collide between services.',
    ),
  );

  Widget _centered(List<Widget> children) => Center(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(mainAxisSize: MainAxisSize.min, children: children),
    ),
  );
}
