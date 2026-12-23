// The certificate path of the WebView adapter (docs/decisions.md D40; docs/security.md, Service certificate trust
// on first use): the plugin's SSL errors reach the browser screen's WebViewHandlers.onCertificate, one call per leaf
// certificate while it is pending, and only for the service's own host.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

/// Answers the plugin's SSL errors (NavigationDelegate.onSslAuthError) with proceed or cancel.
///
/// An error with no leaf certificate, about another host than [ownHost], or about a host it cannot read is
/// cancelled without asking: fail closed. Errors with the same leaf DER that arrive while one onCertificate call
/// is pending share that call and its answer. Answers are not cached: the screen's trust store is the cache. It
/// never logs a certificate, a host or a port.
class SslErrorGate {
  SslErrorGate({
    required this._onCertificate,
    required this._ownHost,
    this._errorHost = platformSslErrorHost,
  });

  final Future<bool> Function(Uint8List certDer, bool platformTrusted) _onCertificate;
  final String? Function() _ownHost;
  final String? Function(PlatformSslAuthError error) _errorHost;

  /// The pending onCertificate calls, by a content key of the leaf DER. The key never leaves the class.
  final Map<String, _Pending> _pending = {};

  /// The hosts handle has seen an error about, in lower case.
  final Set<String> _reported = {};

  bool _disposed = false;

  /// Answers one SSL error from the plugin with proceed or cancel. Never throws, fails closed, and caches no
  /// answer once its call has completed. Never logs.
  Future<void> handle(PlatformSslAuthError error) async {
    try {
      final host = _errorHost(error)?.toLowerCase();
      if (host != null) _reported.add(host);
      final own = _ownHost()?.toLowerCase();
      final der = error.certificate?.data;
      if (_disposed || host == null || own == null || host != own || der == null || der.isEmpty) {
        await _answer(error, false);
        return;
      }
      final key = base64Encode(der);
      final waiting = _pending[key];
      if (waiting != null) {
        waiting.errors.add(error);
        await waiting.done;
        return;
      }
      final pending = _Pending([error]);
      _pending[key] = pending;
      pending.done = _ask(key, pending, Uint8List.fromList(der));
      await pending.done;
    } catch (_) {
      await _answer(error, false);
    }
  }

  /// True once handle has seen an SSL error about [host] (compared without case), whatever the outcome.
  bool hasReported(String host) => _reported.contains(host.toLowerCase());

  /// Cancels every pending error; later errors are cancelled at once.
  void dispose() {
    _disposed = true;
    for (final pending in _pending.values) {
      for (final error in pending.errors) {
        unawaited(_answer(error, false));
      }
    }
    _pending.clear();
  }

  /// Asks the screen once for [der], then answers every error that waited for it. A failed or throwing call is a
  /// refusal. After dispose the errors were cancelled already, so nothing is answered.
  Future<void> _ask(String key, _Pending pending, Uint8List der) async {
    bool trusted;
    try {
      trusted = await _onCertificate(der, false);
    } catch (_) {
      trusted = false;
    }
    if (!identical(_pending[key], pending)) return;
    _pending.remove(key);
    for (final error in pending.errors) {
      await _answer(error, trusted);
    }
  }
}

/// One pending onCertificate call: the errors that wait for it, and the end of their answers.
class _Pending {
  _Pending(this.errors);

  final List<PlatformSslAuthError> errors;
  late final Future<void> done;
}

/// Answers [error]: proceed when [trusted], else cancel. A throw from the plugin is swallowed, so it cannot stop
/// the other errors that share the answer.
Future<void> _answer(PlatformSslAuthError error, bool trusted) async {
  try {
    if (trusted) {
      await error.proceed();
    } else {
      await error.cancel();
    }
  } catch (_) {}
}

/// The host an SSL error is about: Uri.parse(url).host for [AndroidSslAuthError], host for [WebKitSslAuthError],
/// null for any other class, and null for an empty host.
String? platformSslErrorHost(PlatformSslAuthError error) {
  final host = switch (error) {
    AndroidSslAuthError(:final url) => Uri.tryParse(url)?.host,
    WebKitSslAuthError(:final host) => host,
    _ => null,
  };
  return host == null || host.isEmpty ? null : host;
}
