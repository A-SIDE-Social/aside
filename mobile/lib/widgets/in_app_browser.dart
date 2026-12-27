import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../core/config/app_colors.dart';

/// Opens a URL in an in-app WebView.
class InAppBrowser extends StatefulWidget {
  final String url;
  final String? title;

  const InAppBrowser({super.key, required this.url, this.title});

  /// Push an in-app browser onto the navigator.
  static void open(BuildContext context, String url, {String? title}) {
    Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute(
        builder: (_) => InAppBrowser(url: url, title: title),
      ),
    );
  }

  @override
  State<InAppBrowser> createState() => _InAppBrowserState();
}

class _InAppBrowserState extends State<InAppBrowser> {
  late final WebViewController _controller;
  String? _title;
  late String _host = Uri.parse(widget.url).host;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _title = widget.title;
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            _showHost(url);
            if (mounted) setState(() => _isLoading = true);
          },
          onUrlChange: (change) => _showHost(change.url),
          onPageFinished: (_) async {
            if (!mounted) return;
            setState(() => _isLoading = false);
            if (widget.title != null) return;
            final pageTitle = await _controller.getTitle();
            if (mounted) setState(() => _title = pageTitle);
          },
        ),
      )
      ..loadRequest(Uri.parse(widget.url));
  }

  /// The address bar always names the site on screen, not the one first opened.
  void _showHost(String? url) {
    final host = Uri.tryParse(url ?? '')?.host;
    if (!mounted || host == null || host == _host) return;
    setState(() {
      _host = host;
      _title = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_title?.isNotEmpty ?? false)
              Text(
                _title!,
                style: const TextStyle(fontSize: 15),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            Text(
              _host,
              style: TextStyle(
                fontSize: 12,
                color: colors.textTertiary,
              ),
            ),
          ],
        ),
      ),
      body: Stack(
        children: [
          WebViewWidget(controller: _controller),
          if (_isLoading)
            LinearProgressIndicator(
              color: colors.accent,
              backgroundColor: Colors.transparent,
            ),
        ],
      ),
    );
  }
}
