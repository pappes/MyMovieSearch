import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:meta/meta.dart';
import 'package:my_movie_search/utilities/app_logger.dart';
import 'package:my_movie_search/utilities/extensions/dom_extensions.dart';
import 'package:my_movie_search/utilities/extensions/string_extensions.dart';
import 'package:my_movie_search/utilities/web_data/headless_web_engine.dart';
import 'package:my_movie_search/utilities/web_data/headless_web_interceptor.dart';

/// This function type abstracts the creation of the HttpClient,
/// making it mockable.
typedef HttpClientFactory = HttpClient Function();

/// This function type defines the interceptor for WebView resource requests.
typedef Proxyselector = Future<WebResourceResponse?> Function(
  InAppWebViewController,
  WebResourceRequest,
)?;

/// This function type abstracts the running of the WebView, making it mockable.
typedef WebViewFactory = HeadlessInAppWebView Function({
  required String initialUrl,
  required Proxyselector proxySelector,
  required void Function(InAppWebViewController, WebUri?) onLoadStop,
  required void Function(
    InAppWebViewController,
    WebResourceRequest,
    WebResourceError,
  )
  onReceivedError,
});

/// This function type abstracts prompting the user to log in interactively.
typedef LoginPrompt = Future<bool> Function({required String url});

// Must match between the headless WebView and the interactive login browser.
// Some sites and WAFs bind session cookies/tokens to the User-Agent string,
// so using different values can cause an authenticated session to be rejected
// after handing control back to the headless WebView.
const _defaultUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/146.0.0.0 Safari/537.36';

// Matches `<title>...</title>` even when attributes are present
// (for example, `<title data-next-head="">...</title>`).
final _htmlTitlePattern = RegExp(
  '<title[^>]*>(.*?)</title>',
  caseSensitive: false,
  dotAll: true,
);

/// Builds the shared WebView settings used by both the headless engine and
/// the interactive login browser so cookies, storage, and User-Agent stay
/// consistent across the handoff.
///
/// Session cookie lifetime relies on `flutter_inappwebview`'s defaults
/// (left unset to satisfy `avoid_redundant_argument_values`):
/// - `incognito: false` — uses Android's shared `CookieManager` process-wide.
/// - `clearCache: false` and `clearSessionCache: false` — never wipes cookies
///   when opening a new WebView or closing an old one.
/// - `domStorageEnabled: true` — preserves WAF/session tokens in DOM storage.
/// - `thirdPartyCookiesEnabled: true` — allows auth/challenge subdomains.
///
/// Disposing a `HeadlessInAppWebView` (including via `timeoutTimer`) or
/// closing `LoginInAppBrowser` does NOT clear session cookies; they remain
/// active until Android kills the app process or the server expires them.
InAppWebViewSettings _sharedWebViewSettings() => InAppWebViewSettings(
  // Allows redirects/popups required by login and verification flows.
  javaScriptCanOpenWindowsAutomatically: true,

  // Avoid Safe Browsing / mixed-content blocks during auth challenges.
  safeBrowsingEnabled: false,
  mixedContentMode: MixedContentMode.MIXED_CONTENT_ALWAYS_ALLOW,

  // Match a standard desktop Chrome UA so sites don't block default WebView.
  userAgent: _defaultUserAgent,
);

/// Extracts the trimmed, lower-cased HTML `<title>` from [body], if present.
///
/// Returns `null` when [body] is empty, has no `<title>` element, or has an
/// empty/whitespace-only title (common on blank intermediate redirects).
String? extractHtmlTitle(String? body) {
  if (body == null || body.isEmpty) return null;
  final raw = _htmlTitlePattern.firstMatch(body)?.group(1)?.trim();
  if (raw == null || raw.isEmpty) return null;
  return raw.toLowerCase();
}

/// Returns `true` when [body] indicates a login or human-verification page.
///
/// Intentionally checks specific titles and the challenge container ID rather
/// than generic words like "login"/"user"/"password" in the full HTML body,
/// which appear inside JS/JSON on normal loaded pages and cause false
/// positives.
bool isLoginPage(String? body) {
  if (body == null || body.isEmpty) return false;
  final title = extractHtmlTitle(body);
  if (title == 'login' || title == "let's confirm you are human") {
    return true;
  }
  // Omit the closing `</div>` so the check still matches after JS populates
  // the challenge container in the live DOM.
  return body.contains('id="challenge-container"');
}

/// Interactive browser overlay shown when a headless page requires login.
///
/// Flow:
/// 1. Opens in a native Android Activity without needing a `BuildContext` or
///    `GoRouter` route.
/// 2. Intentionally does NOT attach `webViewProxySelector` so images, styles,
///    CAPTCHAs, and 2FA widgets load normally for the user.
/// 3. Shares Android's `CookieManager` and DOM storage with
///    `HeadlessInAppWebView`, so cookies set here are immediately visible to
///    the headless engine.
/// 4. When [autoClose] is `true`, stays open across blank redirects and
///    login/verification pages, then calls `close()` as soon as a real page
///    with a non-login `<title>` finishes loading.
/// 5. Always reports completion from `onExit()` (rather than immediately after
///    `close()`) so the Activity is fully dismissed before headless work
///    resumes, and covers the case where the user closes it manually.
class LoginInAppBrowser extends InAppBrowser {
  LoginInAppBrowser({required this.onCompleted, this.autoClose = true});

  final void Function({required bool loggedIn}) onCompleted;
  final bool autoClose;

  // Set true only when auto-close detects a loaded non-login page.
  bool _loggedIn = false;
  // Prevents calling close() more than once if multiple onLoadStop events fire.
  bool _closing = false;
  // Ensures onCompleted runs exactly once.
  bool _completed = false;

  void _finish() {
    if (_completed) return;
    _completed = true;
    onCompleted(loggedIn: _loggedIn);
  }

  @override
  Future<void> onLoadStop(WebUri? url) async {
    // Ignore blank pages, manual mode, or duplicate events while closing.
    if (!autoClose ||
        _closing ||
        url == null ||
        url.toString() == 'about:blank') {
      return;
    }
    final body = await webViewController?.getHtml();
    final title = extractHtmlTitle(body);
    // Treat a missing title as still in progress (e.g. redirect interstitial)
    // so the browser does not auto-close prematurely.
    final needsLogin = title == null || isLoginPage(body);
    AppLogger.instance.trace(
      'Login browser onLoadStop for $url '
      '(title: "$title", needsLogin: $needsLogin)',
    );
    if (needsLogin) {
      return;
    }
    // A real page loaded — mark success and close; onExit() completes the
    // caller's Future once the Android Activity finishes dismissing.
    _closing = true;
    _loggedIn = true;
    await close();
  }

  @override
  void onExit() => _finish();
}

/// Opens the interactive login browser directly for [url] without waiting
/// for headless login detection.
///
/// Intended for test setup and debugging. When [autoClose] is `true`
/// (default), the browser closes automatically once a non-login page finishes
/// loading. Set [autoClose] to `false` to keep the browser open until the user
/// closes it manually (in which case this returns `false` since completion
/// was not auto-detected).
Future<bool> forceLoginPage(String url, {bool autoClose = true}) =>
    defaultLoginPrompt(url: url, autoClose: autoClose);

/// Default interactive login prompt backed by [LoginInAppBrowser].
///
/// Keeps `autoClose` optional so this function remains assignable to
/// [LoginPrompt]. Logs only cookie *names* (never values) on exit to aid
/// debugging without exposing session secrets.
Future<bool> defaultLoginPrompt({
  required String url,
  bool autoClose = true,
}) async {
  final completer = Completer<bool>();
  final browser = LoginInAppBrowser(
    autoClose: autoClose,
    onCompleted: ({required loggedIn}) {
      if (!completer.isCompleted) {
        completer.complete(loggedIn);
      }
    },
  );

  try {
    await browser.openUrlRequest(
      urlRequest: URLRequest(url: WebUri(url)),
      settings: InAppBrowserClassSettings(
        webViewSettings: _sharedWebViewSettings(),
      ),
    );
  } catch (e) {
    AppLogger.instance.error('Error opening login browser for $url: $e');
    if (!completer.isCompleted) {
      completer.complete(false);
    }
  }

  final loggedIn = await completer.future;
  // Confirm what cookies Android's shared CookieManager holds for this URL.
  // flutter_inappwebview 6.1.5 does not expose CookieManager.flush() in Dart;
  // Android WebView keeps session cookies in memory for the app process and
  // persists expiring cookies automatically.
  final cookies = await CookieManager.instance().getCookies(url: WebUri(url));
  AppLogger.instance.trace(
    'Login browser closed for $url (loggedIn: $loggedIn, '
    'cookies: ${cookies.map((c) => c.name).toList()})',
  );
  return loggedIn;
}

/// Default implementation of the WebView using HeadlessInAppWebView.
HeadlessInAppWebView defaultWebView({
  required String initialUrl,
  required Proxyselector proxySelector,
  required void Function(InAppWebViewController, WebUri?) onLoadStop,
  required void Function(
    InAppWebViewController,
    WebResourceRequest,
    WebResourceError,
  )
  onReceivedError,
}) => HeadlessInAppWebView(
  initialSettings: _sharedWebViewSettings(),
  initialUrlRequest: URLRequest(
    url: WebUri(initialUrl),
    // Bypass only the HTTP response cache (not cookies or DOM storage) so
    // each run fetches fresh page content using the current session cookies.
    cachePolicy:
        URLRequestCachePolicy.RELOAD_IGNORING_LOCAL_AND_REMOTE_CACHE_DATA,
  ),
  shouldInterceptRequest: proxySelector,
  onLoadStop: onLoadStop,
  onReceivedError: onReceivedError,
);

/// Implementation of `HeadlessWebEngine` for Android using `InAppWebView`.
class HeadlessWebEngineAndroid extends HeadlessWebEngineBase {
  HeadlessWebEngineAndroid({
    this._httpClientFactory = HttpClient.new,
    this._webViewRunner = defaultWebView,
    this._loginPrompt = defaultLoginPrompt,
  });

  final HttpClientFactory _httpClientFactory;
  final WebViewFactory _webViewRunner;
  final LoginPrompt _loginPrompt;
  HeadlessInAppWebView? _headlessWebView;
  final HeadlessWebInterceptor _interceptor = HeadlessWebInterceptor();
  bool _loginInProgress = false;
  bool _loginAttempted = false;

  /// Runs the headless web engine to extract data from a web page.
  ///
  /// [url] The URL of the web page to extract data from.
  /// [urlInterceptFilter] The filter for choosing JSON data
  ///   to be passed to onEngineData.
  ///   Any resource request url containing this string will be intercepted.
  ///   If empty, no urls will be intercepted.
  /// [onEngineData] A callback function to process the main html page
  ///                and extracted JSON data.
  /// [onPageLoaded] A callback function to process the page complete event.
  ///                This is called multiple times in the case of redirects.
  @override
  @awaitNotRequired
  Future<int> run({
    required String url,
    required String urlInterceptFilter,
    required DataCallback onEngineData,
    PageLoadCallback? onPageLoaded,
  }) async {
    await super.run(
      url: url,
      urlInterceptFilter: urlInterceptFilter,
      onEngineData: onEngineData,
      onPageLoaded: onPageLoaded,
    );
    _loginInProgress = false;
    _loginAttempted = false;

    _headlessWebView = _webViewRunner(
      initialUrl: url,
      proxySelector: webViewProxySelector,
      onLoadStop: _loadStopped,
      onReceivedError: _onReceivedError,
    );
    resetTimeout();

    await _headlessWebView!.run();
    await dataLoadedCompleter.future;
    return httpStatusCode ?? HttpStatus.processing;
  }

  /// Executes a JavaScript script in the headless web engine.
  ///
  /// [script] The JavaScript script to execute.
  @override
  Future<Object?> evaluateJavascript(String script) async {
    if (_headlessWebView == null || !_headlessWebView!.isRunning()) return null;
    return await _headlessWebView!.webViewController?.evaluateJavascript(
      source: script,
    );
  }

  /// Disposes the headless web page.
  ///
  /// Only tears down this `HeadlessInAppWebView` instance; Android's shared
  /// `CookieManager` and DOM storage remain intact for the life of the app
  /// session so subsequent runs stay logged in.
  @override
  Future<void> closePage() {
    final webView = _headlessWebView;
    if (webView != null) {
      _headlessWebView = null;
      return webView.dispose();
    }
    return Future.value();
  }

  /// Disposes the headless web engine.
  @override
  Future<void> closeEngine() async {
    await closePage();
  }

  /// Returns the html content of the page.
  @override
  Future<String?> getPageContent() async =>
      await _headlessWebView?.webViewController?.getHtml();

  /// Checks whether the loaded page requires interactive login before
  /// proceeding with headless extraction.
  ///
  /// Flow:
  /// 1. Guard against concurrent `onLoadStop` calls both before and after
  ///    reading HTML (the async `getHtml()` gap can otherwise let two calls
  ///    race and abort the run prematurely).
  /// 2. If the HTML looks like a login or verification page, prompt the user
  ///    at most once (`_loginAttempted`) while pausing `timeoutTimer`.
  /// 3. After the interactive browser closes:
  ///    - Stop cleanly if the engine was disposed while waiting.
  ///    - Return `401 Unauthorized` if the user cancelled.
  ///    - If the headless WebView already loaded the target page in the
  ///      background, skip reloading (reloading can trigger a fresh challenge).
  ///    - Otherwise reset the timeout and reload [imdbUrl] with the newly
  ///      shared session cookies.
  /// 4. Delegate normal pages to `super.pageLoadComplete()`.
  @override
  Future<void> pageLoadComplete() async {
    // 1. Ignore re-entrant callbacks while the interactive browser is open.
    if (_loginInProgress) return;

    final controller = _headlessWebView?.webViewController;
    final body = await controller?.getHtml();
    // Re-check after the async gap in case another onLoadStop already started
    // the login flow or disposed the engine while getHtml() was running.
    if (_loginInProgress || dataLoadedCompleter.isCompleted) return;

    // 2. Inspect the page HTML for login/verification indicators.
    final title = extractHtmlTitle(body);
    final needsLogin = isLoginPage(body);
    AppLogger.instance.trace(
      'Headless pageLoadComplete for $imdbUrl '
      '(title: "$title", needsLogin: $needsLogin)',
    );
    if (needsLogin) {
      // 3. Avoid an infinite login loop if the page still requires login after
      //    one interactive attempt.
      if (_loginAttempted) {
        AppLogger.instance.warning('Login or captcha required for $imdbUrl');
        httpStatusCode = HttpStatus.unauthorized;
        await dispose();
        return;
      }

      // 4. Pause the headless timeout so the engine does not dispose while the
      //    user is interacting with the visible browser.
      _loginInProgress = true;
      _loginAttempted = true;
      timeoutTimer?.cancel();
      // Open the current redirected URL (e.g. /login) when available so we
      // skip an unnecessary redirect inside the interactive browser.
      final loginUrl = (await controller?.getUrl())?.toString() ?? imdbUrl;
      AppLogger.instance.trace(
        'Login page detected for $imdbUrl; opening interactive browser at '
        '$loginUrl',
      );

      final loggedIn = await _loginPrompt(url: loginUrl);
      _loginInProgress = false;

      // 5. Bail out if the engine was disposed externally during login.
      if (dataLoadedCompleter.isCompleted || _headlessWebView == null) return;

      if (!loggedIn) {
        AppLogger.instance.warning('Interactive login cancelled for $imdbUrl');
        httpStatusCode = HttpStatus.unauthorized;
        await dispose();
        return;
      }

      // 6. The headless WebView may have already finished loading the target
      //    page in the background while the interactive browser was open;
      //    proceed directly instead of forcing a reload.
      final currentBody = await controller?.getHtml();
      final currentTitle = extractHtmlTitle(currentBody);
      if (currentTitle != null && !isLoginPage(currentBody)) {
        AppLogger.instance.trace(
          'Headless page already loaded "$currentTitle" for $imdbUrl; '
          'skipping reload',
        );
        resetTimeout();
        await super.pageLoadComplete();
        return;
      }

      // 7. Reload the target URL using cookies shared from LoginInAppBrowser.
      resetTimeout();
      await controller?.loadUrl(
        urlRequest: URLRequest(
          url: WebUri(imdbUrl),
          cachePolicy:
              URLRequestCachePolicy.RELOAD_IGNORING_LOCAL_AND_REMOTE_CACHE_DATA,
        ),
      );
      return;
    }

    // Normal page — continue with base timeout and extraction logic.
    await super.pageLoadComplete();
  }

  // void return signature required
  // so that it can be used as a callback for the WebView.
  void _loadStopped(_, _) => unawaited(pageLoadComplete());

  /// Handles the interception of specific URL requests (e.g., /api/)
  /// and proxies them through a Dart HttpClient to allow for manipulation
  /// or inspection, returning the result to the WebView.
  Future<WebResourceResponse?> webViewProxySelector(
    InAppWebViewController controller,
    WebResourceRequest request,
  ) async {
    final response = await _interceptor.shouldProxyUrl(
      request.url,
      request.method,
      _getHttpRequest,
      request.headers ?? {},
      urlProxyFilter,
    );
    switch (response.decision.action) {
      case .syntheticResponse:
        //return null;
        return WebResourceResponse(
          statusCode: response.decision.statusCode,
          contentType: response.decision.contentType,
          data: response.decision.body,
        );
      case .delegateRequest:
        return null;
      case .executeRequest:
        return await transferResponseData(request, response.httpResponse!);
    }
  }

  /// Executes the proxy request using the injected HttpClient factory.
  /// This helper encapsulates the networking aspect of the interception flow.
  Future<HttpClientRequest> _getHttpRequest(Uri url, String method) {
    final client = _httpClientFactory();
    return client.openUrl(method, url);
  }

  /// Processes the [HttpClientResponse]
  /// into a [WebResourceResponse] for the WebView.
  Future<WebResourceResponse> transferResponseData(
    WebResourceRequest request,
    HttpClientResponse response,
  ) async {
    // Read the full response body stream and convert it into a Uint8List.
    final bodyBytes = await response
        .fold<List<int>>(
          <int>[],
          (previous, element) => previous..addAll(element),
        )
        .then(Uint8List.fromList);

    // Replicate all response headers, including 'Set-Cookie'
    final responseHeaders = response.headers.toMap();

    final contentType = response.headers.contentType?.mimeType;
    if (contentType == 'application/json' || contentType == 'text/html') {
      onEngineData(String.fromCharCodes(bodyBytes));
    }

    return WebResourceResponse(
      contentType: contentType ?? 'application/json',
      contentEncoding: response.headers.contentType?.charset ?? 'utf-8',
      statusCode: response.statusCode,
      headers: responseHeaders,
      data: bodyBytes,
    );
  }

  /// Handles errors received during page loading.
  void _onReceivedError(
    InAppWebViewController controller,
    WebResourceRequest request,
    WebResourceError error,
  ) {
    AppLogger.instance.error(
      'Error loading headless page: ${error.description.truncate(100)}'
      'for ${request.url}',
    );
    if (httpStatusCode == null || httpStatusCode == HttpStatus.ok) {
      httpStatusCode = HttpStatus.badRequest;
    }
  }
}
