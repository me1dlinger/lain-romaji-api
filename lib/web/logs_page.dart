import '../shared/service_info.dart';
import 'logs_view.dart';
import 'theme.dart';

/// The request-log page served at `/logs`.
String renderLogsPage() {
  return '''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="theme-color" content="#f5f5f7" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#000000" media="(prefers-color-scheme: dark)">
<title>请求日志 · $serviceTitle</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/assets/app.css">
</head>
<body>
${renderHeader(active: 'logs')}
<main class="container container-wide page-pad">
${logsPanel()}
</main>
${renderFooter()}
<script src="/assets/app.js"></script>
<script src="/assets/logs.js"></script>
</body>
</html>
''';
}
