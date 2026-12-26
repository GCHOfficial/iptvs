// Tests for the shared networking helpers — credential redaction in
// particular, since redacted URLs surface in on-screen errors and exported
// diagnostics.

import 'package:flutter_test/flutter_test.dart';

import 'package:iptvs/data/net.dart';

void main() {
  group('redactUrl', () {
    test('removes Xtream username/password query params', () {
      const url =
          'http://panel.example.com:8080/player_api.php'
          '?username=alice&password=s3cret&action=get_live_streams';
      final out = redactUrl(url);
      expect(out, 'http://panel.example.com:8080/player_api.php?<redacted>');
      expect(out, isNot(contains('alice')));
      expect(out, isNot(contains('s3cret')));
    });

    test('drops userinfo credentials embedded in the authority', () {
      const url = 'http://bob:hunter2@host.example.com/playlist.m3u';
      final out = redactUrl(url);
      expect(out, 'http://host.example.com/playlist.m3u');
      expect(out, isNot(contains('bob')));
      expect(out, isNot(contains('hunter2')));
    });

    test('keeps host and path for a credential-free URL', () {
      const url = 'https://api.themoviedb.org/3/movie/550';
      expect(redactUrl(url), url);
    });

    test('accepts a Uri as well as a String', () {
      final uri = Uri.parse('http://h/get.php?username=u&password=p');
      expect(redactUrl(uri), 'http://h/get.php?<redacted>');
    });

    test('falls back to stripping the query for non-URL input', () {
      expect(redactUrl('not a url?username=u'), 'not a url');
    });
  });

  group('redactText', () {
    test('removes the account name from home-directory paths', () {
      for (final (input, name) in [
        (r"path = 'C:\Users\jane\AppData\Roaming\x.json' (errno = 5)", 'jane'),
        (r"path = 'C:\Users\Jane Doe\AppData\x.json'", 'Jane Doe'),
        (r'C:\\Users\\jane\\AppData', 'jane'),
        ("path = '/home/jane/.local/share/x.json'", 'jane'),
        ("path = '/Users/jane/Library/x.json'", 'jane'),
      ]) {
        final out = redactText(input);
        expect(out, isNot(contains(name)), reason: input);
        expect(out, contains('user'), reason: input);
      }
      // A provider URL's own /home/ route is not a home directory.
      expect(redactText('GET http://h.test/home/page'), contains('/home/page'));
    });

    test('redacts credential path segments of a URL inside a message', () {
      const message =
          'PlayerError: failed to open '
          'http://panel.example.com:8080/live/someuser12345/s3cretp4ssw0rd/9001.ts '
          '(timed out)';
      final redacted = redactText(message);
      expect(redacted, isNot(contains('someuser12345')));
      expect(redacted, isNot(contains('s3cretp4ssw0rd')));
      expect(redacted, contains('panel.example.com:8080'));
      expect(redacted, contains('(timed out)'));
    });

    test('keeps short, non-token path segments readable', () {
      const message = 'HTTP 404 fetching http://host/movie/list.m3u8';
      expect(redactText(message), contains('/movie/list.m3u8'));
    });

    test('redacts every URL in a message, not only the first', () {
      // A line quoting both the requested and the redirected address. Only
      // the first URL used to be redacted, so the second leaked its query
      // string and its credential path segments.
      const message =
          'redirect from http://a.example.com/get.php?username=firstuser&password=firstpass '
          'to http://b.example.com:8080/live/seconduser/secondpass/9001.ts?token=abcdef123456 '
          'and http://c.example.com/xmltv.php?username=thirduser&password=thirdpass';
      final redacted = redactText(message);
      for (final secret in [
        'firstuser',
        'firstpass',
        'seconduser',
        'secondpass',
        'abcdef123456',
        'thirduser',
        'thirdpass',
      ]) {
        expect(redacted, isNot(contains(secret)), reason: secret);
      }
      expect(redacted, contains('a.example.com'));
      expect(redacted, contains('b.example.com:8080'));
      expect(redacted, contains('c.example.com'));
      expect(redacted, startsWith('redirect from '));
    });

    test('passes through plain text without URLs or slashes', () {
      expect(redactText('connection refused'), 'connection refused');
    });

    test('structurally redacts short creds after each keyword', () {
      // Short (< 12 char) user/pass that the length/token heuristic misses.
      for (final keyword in [
        'live',
        'movie',
        'movies',
        'series',
        'timeshift',
        'play',
      ]) {
        final message =
            'HTTP 403 fetching http://host:8080/$keyword/john/1234/99.ts';
        final redacted = redactText(message);
        expect(
          redacted,
          isNot(contains('john')),
          reason: 'user leaked after "$keyword"',
        );
        expect(
          redacted,
          isNot(contains('1234')),
          reason: 'pass leaked after "$keyword"',
        );
        // Keyword, host, and the stream id/filename stay intact.
        expect(redacted, contains('/$keyword/'));
        expect(redacted, contains('99.ts'));
        expect(redacted, contains('host:8080'));
      }
    });

    test('does not crash when a keyword is the final path segment', () {
      expect(
        redactText('HTTP 500 fetching http://host/live'),
        contains('/live'),
      );
    });

    test('does not over-redact a keyword with one following segment', () {
      // `/series/list.json` — the segment after the keyword is also the final
      // segment (the resource name), so it must stay readable.
      const message = 'HTTP 404 fetching http://host/series/list.json';
      final redacted = redactText(message);
      expect(redacted, contains('/series/list.json'));
      expect(redacted, isNot(contains('<redacted>')));
    });
  });

  group('looksLikeValidUrl', () {
    test('accepts a full http(s) URL in both modes', () {
      for (final url in [
        'http://a.example/guide.xml',
        'https://a.example:8080/guide.xml.gz?token=1',
      ]) {
        expect(looksLikeValidUrl(url), isTrue);
        expect(looksLikeValidUrl(url, requireScheme: true), isTrue);
      }
    });

    test('lenient mode accepts scheme-less input, by design', () {
      // Both XtreamSource._base and StalkerSource._base() prepend `http://`,
      // so this is supported syntax for a host/portal field — rejecting it
      // locked owners out of saving edits to sources that played fine.
      expect(looksLikeValidUrl('panel.example.com:8080'), isTrue);
      expect(looksLikeValidUrl('1.2.3.4:8080'), isTrue);
    });

    test('lenient mode is lenient enough to accept near-anything', () {
      // Documenting the cost of the trade above: prepending a scheme means
      // `Uri` reads almost any token as a host. This is exactly why a pasted
      // guide URL uses requireScheme instead.
      expect(looksLikeValidUrl('nonsense'), isTrue);
      expect(looksLikeValidUrl('not a url'), isTrue);
    });

    test('requireScheme rejects anything without an explicit http(s):// ', () {
      for (final value in [
        'nonsense',
        'not a url',
        'ftp://a.example/guide.xml',
        'panel.example.com:8080',
        '',
      ]) {
        expect(
          looksLikeValidUrl(value, requireScheme: true),
          isFalse,
          reason: value,
        );
      }
    });
  });

  group('formatBytes', () {
    // These strings reach the user: a rejected download surfaces its exception
    // text in the source error body and in the exportable log. "exceeds
    // 134217728 bytes" says nothing about how far over the limit you are.
    test('reads the way a person would say it', () {
      expect(formatBytes(512), '512 B');
      expect(formatBytes(1024), '1 KB');
      expect(formatBytes(1536), '1.5 KB');
      expect(formatBytes(128 * 1024 * 1024), '128 MB');
      expect(formatBytes(201283455), '192 MB');
      expect(formatBytes(1822576729), '1.7 GB');
    });

    test('keeps large values readable rather than precise', () {
      // Three significant figures is plenty for "is this over the limit".
      expect(formatBytes(1500 * 1024 * 1024), '1.5 GB');
      expect(formatBytes(105 * 1024 * 1024), '105 MB');
    });

    test('never runs past the largest unit it knows', () {
      expect(formatBytes(9999 * 1024 * 1024 * 1024), endsWith('GB'));
    });
  });
}
