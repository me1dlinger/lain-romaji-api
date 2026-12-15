import 'package:lain_romaji_api/web/login_page.dart';
import 'package:test/test.dart';

void main() {
  test('the login page does not let the return target close the script', () {
    final html = renderLoginPage(
      returnTo: '/x</script><script>alert(1)</script>',
    );
    expect(html, isNot(contains('</script><script>')));
    expect(html, contains(r'\u003c/script\u003e'));
  });

  test('absolute and scheme-relative return targets fall back to /', () {
    for (final target in [
      'https://evil.example/x',
      '//evil.example/x',
      'javascript:alert(1)',
      '',
    ]) {
      final html = renderLoginPage(returnTo: target);
      expect(html, contains('var target = "/";'), reason: target);
    }
  });

  test('a same-origin path is kept', () {
    final html = renderLoginPage(returnTo: '/docs?x=1');
    expect(html, contains('var target = "/docs?x=1";'));
  });

  test('the error message is escaped', () {
    final html = renderLoginPage(error: '<script>alert(1)</script>');
    expect(html, isNot(contains('<script>alert(1)</script>')));
    expect(html, contains('&lt;script&gt;'));
  });
}
