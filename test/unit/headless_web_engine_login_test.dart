import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:my_movie_search/utilities/web_data/platform_android/headless_web_engine.dart';

import 'web_resource_interceptor_test.mocks.dart';

class _FakeWebViewController extends Fake implements InAppWebViewController {
  _FakeWebViewController({
    required this.pages,
    this.currentUrl,
    this.onLoadUrl,
  });

  final List<String?> pages;
  final WebUri? currentUrl;
  final Future<void> Function(URLRequest?)? onLoadUrl;

  int pageIndex = 0;
  final List<URLRequest?> loadedRequests = [];

  @override
  Future<String?> getHtml() async {
    final index = pageIndex < pages.length ? pageIndex : pages.length - 1;
    pageIndex++;
    return pages[index];
  }

  @override
  Future<WebUri?> getUrl() async => currentUrl;

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    @Deprecated('Use allowingReadAccessTo instead')
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async {
    loadedRequests.add(urlRequest);
    await onLoadUrl?.call(urlRequest);
  }
}

void main() {
  const loginHtml = '<html><head><title>Login</title></head></html>';
  const verificationHtml =
      "<html><head><title>Let's confirm you are human</title></head> "
      '<body><div id="challenge-container"><p>widget</p></div></body></html>';
  const normalPageHtml =
      '<html><head><title data-next-head="">Jodie Foster - IMDb</title></head> '
      '<body>login user password</body></html>';

  group('extractHtmlTitle', () {
    test('extracts trimmed lower-cased title with attributes', () {
      expect(
        extractHtmlTitle(normalPageHtml),
        'jodie foster - imdb',
      );
      expect(
        extractHtmlTitle('<head><TITLE>\n  Login \n</TITLE></head>'),
        'login',
      );
    });

    test('returns null when missing or empty', () {
      expect(extractHtmlTitle(null), isNull);
      expect(extractHtmlTitle(''), isNull);
      expect(extractHtmlTitle('<html><body>no title</body></html>'), isNull);
      expect(extractHtmlTitle('<title>   </title>'), isNull);
    });
  });

  group('isLoginPage', () {
    test('matches login title, verification title, and challenge div', () {
      expect(isLoginPage(loginHtml), isTrue);
      expect(isLoginPage(verificationHtml), isTrue);
      expect(
        isLoginPage('<div id="challenge-container"></div>'),
        isTrue,
      );
      expect(
        isLoginPage('<div id="challenge-container"><span>x</span></div>'),
        isTrue,
      );
    });

    test('does not match null, empty, or normal pages', () {
      expect(isLoginPage(null), isFalse);
      expect(isLoginPage(''), isFalse);
      expect(isLoginPage('   '), isFalse);
      expect(isLoginPage('<title>Login - Example</title>'), isFalse);
      expect(isLoginPage(normalPageHtml), isFalse);
    });
  });

  group('HeadlessWebEngineAndroid login prompt', () {
    const targetUrl = 'https://example.com/private';
    const loginUrl = 'https://example.com/login';

    HeadlessWebEngineAndroid createEngine({
      required _FakeWebViewController controller,
      required LoginPrompt loginPrompt,
      required void Function(
        void Function(InAppWebViewController, WebUri?) onLoadStop,
      )
      captureOnLoadStop,
    }) {
      final mockWebView = MockHeadlessInAppWebView();
      when(mockWebView.webViewController).thenReturn(controller);
      when(mockWebView.run()).thenAnswer((_) async {});
      when(mockWebView.dispose()).thenAnswer((_) async {});

      return HeadlessWebEngineAndroid(
        httpClientFactory: MockHttpClient.new,
        loginPrompt: loginPrompt,
        webViewRunner: ({
          required initialUrl,
          required proxySelector,
          required onLoadStop,
          required onReceivedError,
        }) {
          captureOnLoadStop(onLoadStop);
          return mockWebView;
        },
      );
    }

    test(
      'prompts login when login page is detected, then reloads and finishes',
      () async {
        void Function(InAppWebViewController, WebUri?)? triggerLoadStop;
        final promptUrls = <String>[];
        var pageLoadedCalls = 0;

        late final _FakeWebViewController controller;
        controller = _FakeWebViewController(
          pages: [loginHtml, loginHtml, normalPageHtml],
          currentUrl: WebUri(loginUrl),
          onLoadUrl: (_) async {
            triggerLoadStop!(controller, WebUri(targetUrl));
          },
        );

        final engine = createEngine(
          controller: controller,
          loginPrompt: ({required url}) async {
            promptUrls.add(url);
            return true;
          },
          captureOnLoadStop: (callback) {
            triggerLoadStop = callback;
          },
        );

        final statusFuture = engine.run(
          url: targetUrl,
          urlInterceptFilter: '',
          onEngineData: (_) {},
          onPageLoaded: () async {
            pageLoadedCalls++;
          },
        );

        await Future<void>.delayed(Duration.zero);
        triggerLoadStop!(controller, WebUri(loginUrl));

        await Future<void>.delayed(const Duration(milliseconds: 20));
        await engine.dispose();

        final status = await statusFuture;
        expect(status, HttpStatus.processing);
        expect(promptUrls, [loginUrl]);
        expect(controller.loadedRequests, hasLength(1));
        expect(controller.loadedRequests.single?.url?.toString(), targetUrl);
        expect(pageLoadedCalls, 1);
      },
    );

    test('returns unauthorized and disposes when login is cancelled', () async {
      void Function(InAppWebViewController, WebUri?)? triggerLoadStop;
      var promptCalls = 0;
      var pageLoadedCalls = 0;

      final controller = _FakeWebViewController(
        pages: [verificationHtml],
        currentUrl: WebUri(loginUrl),
      );

      final engine = createEngine(
        controller: controller,
        loginPrompt: ({required url}) async {
          promptCalls++;
          return false;
        },
        captureOnLoadStop: (callback) {
          triggerLoadStop = callback;
        },
      );

      final statusFuture = engine.run(
        url: targetUrl,
        urlInterceptFilter: '',
        onEngineData: (_) {},
        onPageLoaded: () async {
          pageLoadedCalls++;
        },
      );

      await Future<void>.delayed(Duration.zero);
      triggerLoadStop!(controller, WebUri(loginUrl));

      final status = await statusFuture;
      expect(status, HttpStatus.unauthorized);
      expect(promptCalls, 1);
      expect(controller.loadedRequests, isEmpty);
      expect(pageLoadedCalls, 0);
    });

    test('does not loop if page is still a login page after retry', () async {
      void Function(InAppWebViewController, WebUri?)? triggerLoadStop;
      var promptCalls = 0;
      var pageLoadedCalls = 0;

      late final _FakeWebViewController controller;
      controller = _FakeWebViewController(
        pages: [loginHtml, loginHtml],
        currentUrl: WebUri(loginUrl),
        onLoadUrl: (_) async {
          triggerLoadStop!(controller, WebUri(loginUrl));
        },
      );

      final engine = createEngine(
        controller: controller,
        loginPrompt: ({required url}) async {
          promptCalls++;
          return true;
        },
        captureOnLoadStop: (callback) {
          triggerLoadStop = callback;
        },
      );

      final statusFuture = engine.run(
        url: targetUrl,
        urlInterceptFilter: '',
        onEngineData: (_) {},
        onPageLoaded: () async {
          pageLoadedCalls++;
        },
      );

      await Future<void>.delayed(Duration.zero);
      triggerLoadStop!(controller, WebUri(loginUrl));

      final status = await statusFuture;
      expect(status, HttpStatus.unauthorized);
      expect(promptCalls, 1);
      expect(controller.loadedRequests, hasLength(1));
      expect(pageLoadedCalls, 0);
    });

    test('skips login prompt on normal page', () async {
      void Function(InAppWebViewController, WebUri?)? triggerLoadStop;
      var promptCalls = 0;
      var pageLoadedCalls = 0;

      final controller = _FakeWebViewController(
        pages: [normalPageHtml],
        currentUrl: WebUri(targetUrl),
      );

      final engine = createEngine(
        controller: controller,
        loginPrompt: ({required url}) async {
          promptCalls++;
          return true;
        },
        captureOnLoadStop: (callback) {
          triggerLoadStop = callback;
        },
      );

      final statusFuture = engine.run(
        url: targetUrl,
        urlInterceptFilter: '',
        onEngineData: (_) {},
        onPageLoaded: () async {
          pageLoadedCalls++;
        },
      );

      await Future<void>.delayed(Duration.zero);
      triggerLoadStop!(controller, WebUri(targetUrl));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await engine.dispose();

      final status = await statusFuture;
      expect(status, HttpStatus.processing);
      expect(promptCalls, 0);
      expect(pageLoadedCalls, 1);
    });
  });
}
