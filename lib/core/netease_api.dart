import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

/// Minimal NetEase Cloud Music web API client.
///
/// Only the calls this player needs are implemented: phone login, account
/// validation, the "我喜欢的音乐" playlist, play URLs and synced lyrics.
/// The password is never persisted — only the resulting cookie.
class NeteaseApi {
  static const _base = 'https://music.163.com';
  static const _presetKey = '0CoJUm6Qyw8W8jud';
  static const _iv = '0102030405060708';
  static const _base62 =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  static const _publicKeyPem = '''-----BEGIN PUBLIC KEY-----
MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDgtQn2JZ34ZC28NWYpAUd98iZ37BUrX/aKzmFbt7clFSs6sXqHauqKWqdtLkF2KexO40H1YTX8z2lSgBBOAxLsvaklV8k4cBFK9snQXE9/DDaFt6Rr7iVZMldczhC0JNgTz+SHXT6CBHuX3e9SdB1Ua44oncaTWz7OBGLbCiK45wIDAQAB
-----END PUBLIC KEY-----''';

  static const _storage = FlutterSecureStorage();
  static const _cookieKey = 'netease_cookie_v1';
  static final Random _random = Random.secure();

  static String? _cookie;
  static Map<String, String>? _cookieMap;
  /// Guest/session cookie (NMTID, __csrf …) obtained when sending an SMS code.
  /// NetEase only returns MUSIC_U at login if this same session is presented.
  static String? _sessionCookie;
  static List<String> _lastSetCookies = const [];

  static Future<void> init() async {
    if (_cookie != null) return;
    final raw = await _storage.read(key: _cookieKey);
    if (raw != null && raw.isNotEmpty) applyCookie(raw);
  }

  static void applyCookie(String raw) {
    _cookie = raw;
    _cookieMap = _parseCookie(raw);
  }

  /// Parses a raw Cookie header into a name→value map.
  /// Also tolerates full Set-Cookie entries ("name=value; Path=/; …").
  static Map<String, String> _parseCookie(String raw) {
    final out = <String, String>{};
    for (final part in raw.split(';')) {
      final trimmed = part.trim();
      final i = trimmed.indexOf('=');
      if (i <= 0) continue;
      final key = trimmed.substring(0, i).trim();
      // Skip Set-Cookie attributes that also contain '='.
      if (const {'Path', 'Domain', 'Expires', 'Max-Age', 'Secure', 'HttpOnly', 'SameSite'}
          .contains(key)) {
        continue;
      }
      out[key] = trimmed.substring(i + 1).trim();
    }
    return out;
  }

  /// Parses Set-Cookie headers. package:http joins multiple headers with a
  /// comma, so split on both ';' and ',' while skipping attribute keywords.
  static Map<String, String> _parseSetCookies(List<String> headers) {
    final out = <String, String>{};
    for (final h in headers) {
      for (final part in h.split(RegExp(r'[;,]'))) {
        final trimmed = part.trim();
        final i = trimmed.indexOf('=');
        if (i <= 0) continue;
        final key = trimmed.substring(0, i).trim();
        if (const {'Path', 'Domain', 'Expires', 'Max-Age', 'Secure', 'HttpOnly', 'SameSite'}
            .contains(key)) {
          continue;
        }
        out[key] = trimmed.substring(i + 1).trim();
      }
    }
    return out;
  }

  /// Keeps session-relevant cookies from Set-Cookie headers.
  static void _absorbSetCookies(List<String> headers) {
    final map = _parseSetCookies(headers);
    if (map.isEmpty) return;
    _sessionCookie = map.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  static Future<void> clearCookie() async {
    _cookie = null;
    _cookieMap = null;
    _sessionCookie = null;
    await _storage.delete(key: _cookieKey);
  }

  static bool get isLoggedIn =>
      _cookieMap?.containsKey('MUSIC_U') == true &&
      (_cookieMap!['MUSIC_U'] ?? '').isNotEmpty;

  static String get cookie => _cookie ?? '';

  static String _aes(String text, String key) {
    final encrypter = enc.Encrypter(
      enc.AES(
        enc.Key(Uint8List.fromList(utf8.encode(key))),
        mode: enc.AESMode.cbc,
      ),
    );
    return encrypter
        .encrypt(text, iv: enc.IV(Uint8List.fromList(utf8.encode(_iv))))
        .base64;
  }

  static String _rsaNoPadding(Uint8List data) {
    final pub = enc.RSAKeyParser().parse(_publicKeyPem) as dynamic;
    final padded = Uint8List(128)..setAll(128 - data.length, data);
    final m = BigInt.parse(hex.encode(padded), radix: 16);
    final c = m.modPow(pub.exponent as BigInt, pub.modulus as BigInt);
    return c.toRadixString(16).padLeft(256, '0');
  }

  static Map<String, String> _weapi(Map<String, dynamic> body) {
    final secret = _random.generate(16, _base62);
    final first = _aes(jsonEncode(body), _presetKey);
    final params = _aes(first, secret);
    final reversed = utf8.encode(secret.split('').reversed.join());
    return {
      'params': Uri.encodeQueryComponent(params),
      'encSecKey': _rsaNoPadding(Uint8List.fromList(reversed)),
    };
  }

  /// POST via package:http. It transparently decodes gzip/chunked — using
  /// dart:io HttpClient with a manual gzip.decoder threw `bad data` on
  /// NetEase responses whose Content-Encoding header disagreed with the body.
  static Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    bool auth = true,
  }) async {
    // Write endpoints (like/song, playlist subscribe …) are rejected with
    // {"code":-460,"message":"Cheating"} unless __csrf from the login cookie
    // is echoed in the request body. Inject it for every call that does not
    // already supply one — read-only endpoints tolerate it as well.
    if (!body.containsKey('csrf_token')) {
      final csrf = _cookieMap?['__csrf'];
      if (csrf != null && csrf.isNotEmpty) {
        body = {...body, 'csrf_token': csrf};
      }
    }
    final form = _weapi(body);
    final headers = <String, String>{
      'User-Agent':
          'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/122 Mobile Safari/537.36',
      'Referer': '$_base/',
      'Origin': _base,
      'Content-Type': 'application/x-www-form-urlencoded',
    };
    final parts = <String>[];
    if (auth && _cookie != null) parts.add(_cookie!);
    if (_sessionCookie != null) parts.add(_sessionCookie!);
    if (parts.isNotEmpty) headers['Cookie'] = parts.join('; ');

    final r = await http
        .post(
          Uri.parse('$_base$path'),
          headers: headers,
          body: 'params=${form['params']}&encSecKey=${form['encSecKey']}',
        )
        .timeout(const Duration(seconds: 15));
    final rawSetCookie = r.headers['set-cookie'];
    _lastSetCookies = rawSetCookie == null ? const [] : [rawSetCookie];
    if (r.statusCode != 200) {
      throw StateError('请求失败（HTTP ${r.statusCode}）');
    }
    final decoded = jsonDecode(utf8.decode(r.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw StateError('返回格式异常');
    }
    return decoded;
  }

  /// Send an SMS code. The response's Set-Cookie (NMTID) is captured so the
  /// subsequent login request can present the same session.
  static Future<String?> sendSmsCode(String phone) async {
    final j = await _post(
      '/weapi/sms/captcha/sent',
      {'cellphone': phone.trim(), 'ctcode': '86'},
      auth: false,
    );
    if (j['code'] != 200) {
      return (j['message'] ?? j['msg'] ?? '验证码发送失败').toString();
    }
    _absorbSetCookies(_lastSetCookies);
    return null;
  }

  /// Login with an SMS code via login/cellphone (captcha instead of password).
  /// The endpoint validates the code itself (wrong code -> 503).
  static Future<void> verifySmsCode(String phone, String code) async {
    await _loginWithCaptcha(phone, code);
  }

  static Future<void> _loginWithCaptcha(String phone, String code) async {
    final j = await _post(
      '/weapi/login/cellphone',
      {
        'phone': phone.trim(),
        'captcha': code.trim(),
        'ctcode': '86',
        'rememberLogin': true,
      },
      auth: false,
    );
    if (j['code'] != 200) {
      throw StateError((j['message'] ?? j['msg'] ?? '登录失败').toString());
    }
    await _saveCookieFrom(j, fallback: j['cookie']?.toString());
  }

  /// Generate a QR login key. The app shows a QR encoding
  /// `https://music.163.com/login?codekey=<key>`.
  static Future<String?> qrKey() async {
    final j = await _post(
      '/weapi/login/qrcode/unikey',
      {'type': 1},
      auth: false,
    );
    if (j['code'] != 200) return null;
    _absorbSetCookies(_lastSetCookies);
    return j['unikey']?.toString();
  }

  /// Poll QR status.
  /// 800 = expired, 801 = waiting scan, 802 = scanned awaiting confirm,
  /// 803 = success (cookie returned).
  static Future<int> qrCheck(String key) async {
    final j = await _post(
      '/weapi/login/qrcode/client/login',
      {'key': key, 'type': 1},
      auth: false,
    );
    final code = (j['code'] as num?)?.toInt() ?? -1;
    if (code == 803) {
      await _saveCookieFrom(j, fallback: j['cookie']?.toString());
    }
    return code;
  }

  /// Collects MUSIC_U from every possible place NetEase puts it:
  /// response body `cookie`, `cookies` array, and raw Set-Cookie headers.
  static Future<void> _saveCookieFrom(
    Map<String, dynamic> j, {
    String? fallback,
  }) async {
    final map = <String, String>{};

    // 1) body `cookie` as a string
    map.addAll(_parseCookie((j['cookie'] ?? '').toString()));
    // 2) body `cookies` as [{name, value}, …]
    final cookiesArr = j['cookies'];
    if (cookiesArr is List) {
      for (final e in cookiesArr) {
        if (e is Map) {
          final n = e['name']?.toString();
          final v = e['value']?.toString();
          if (n != null && v != null && n.isNotEmpty) map[n] = v;
        }
      }
    }
    // 3) explicit fallback
    map.addAll(_parseCookie(fallback ?? ''));
    // 4) raw Set-Cookie response headers
    map.addAll(_parseSetCookies(_lastSetCookies));

    final musicU = map['MUSIC_U'];
    if (musicU == null || musicU.isEmpty) {
      final dbg = 'cookie字段=${j['cookie']?.runtimeType ?? 'null'}, '
          'setCookie头数=${_lastSetCookies.length}, '
          '响应字段=${j.keys.take(12).join(',')}';
      throw StateError('登录成功但未取到 MUSIC_U（$dbg）');
    }

    map['os'] = 'pc';
    final cookie = map.entries.map((e) => '${e.key}=${e.value}').join('; ');
    await _storage.write(key: _cookieKey, value: cookie);
    applyCookie(cookie);
  }

  /// Persist a cookie string obtained from the official web login (WebView).
  /// The web page has already completed NetEase's anti-bot verification, so
  /// the resulting MUSIC_U here is a genuine, full-privilege session.
  static Future<void> saveWebCookie(String raw) async {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) throw StateError('空的登录凭证');
    final map = _parseCookie(trimmed);
    final musicU = map['MUSIC_U'];
    if (musicU == null || musicU.isEmpty) {
      throw StateError('未找到 MUSIC_U，请确认已在网页中完成登录');
    }
    map['os'] = 'pc';
    final cookie = map.entries.map((e) => '${e.key}=${e.value}').join('; ');
    await _storage.write(key: _cookieKey, value: cookie);
    applyCookie(cookie);
  }

  /// Phone + password login (kept as fallback). Returns error text on failure.
  static Future<String?> login(String phone, String password) async {
    final md5pw = md5.convert(utf8.encode(password.trim())).toString();
    final j = await _post(
      '/weapi/login/cellphone',
      {
        'phone': phone.trim(),
        'password': md5pw,
        'rememberLogin': true,
      },
      auth: false,
    );
    if (j['code'] != 200) {
      return (j['message'] ?? '登录失败').toString();
    }
    final profile = j['profile'] as Map?;
    if (profile == null) return '登录成功但未返回账号信息';
    try {
      await _saveCookieFrom(j, fallback: j['setCookie']?.toString());
    } catch (e) {
      return e.toString().replaceFirst('Bad state: ', '');
    }
    return null;
  }

  static Future<Map<String, dynamic>?> account() async {
    if (!isLoggedIn) return null;
    final j = await _post('/weapi/w/nuser/account/get', {});
    if (j['code'] != 200) return null;
    return j['profile'] as Map<String, dynamic>?;
  }

  static Future<int?> likedPlaylistId(int uid) async {
    final j = await _post('/weapi/user/playlist', {
      'uid': uid,
      'limit': 100,
      'offset': 0,
    });
    if (j['code'] != 200) return null;
    final list = (j['playlist'] as List?) ?? const [];
    for (final e in list) {
      final m = e as Map?;
      if (m == null) continue;
      final special = (m['specialType'] as num?)?.toInt() ?? 0;
      final name = (m['name'] ?? '').toString();
      if (special == 5 || name == '我喜欢的音乐') {
        return (m['id'] as num?)?.toInt();
      }
    }
    return null;
  }

  /// v3 song/detail carries publishTime in epoch milliseconds; older endpoints
  /// do not, in which case return 0 and the info dialog hides the row.
  static int _yearFromPublishTime(dynamic value) {
    final ms = (value as num?)?.toInt() ?? 0;
    if (ms <= 0) return 0;
    return DateTime.fromMillisecondsSinceEpoch(ms).year;
  }

  static Map<String, dynamic> _trackRow(Map m) {
    final artists = (m['artists'] as List?) ?? (m['ar'] as List?) ?? const [];
    final artist = artists
        .whereType<Map>()
        .map((a) => (a['name'] ?? '').toString())
        .join('/');
    final album = (m['album'] as Map?) ?? (m['al'] as Map?) ?? {};
    return <String, dynamic>{
      'id': (m['id'] as num?)?.toInt() ?? 0,
      'title': (m['name'] ?? '').toString(),
      'artist': artist,
      'album': (album['name'] ?? '').toString(),
      'albumId': ((album['id'] as num?)?.toInt() ?? 0).toString(),
      'coverUrl': (album['picUrl'] ?? '').toString(),
      // NetEase song/detail and cloudsearch use `dt` (milliseconds); there is
      // no `duration` key. Reading the wrong name made every song show 0:00.
      'duration': (m['dt'] as num?)?.toInt() ?? 0,
      'trackNo': (m['no'] as num?)?.toInt() ?? 0,
      'discNo': int.tryParse((m['cd'] ?? '').toString()) ?? 0,
      'year': _yearFromPublishTime(m['publishTime']),
    };
  }

  static Future<List<Map<String, dynamic>>> likedTracks(int playlistId) async {
    // playlist/detail's `tracks` is capped (n) and often partial, but
    // `trackIds` always lists the full playlist. Fetch all ids, then resolve
    // their metadata in batches via song/detail — works for 1000+ songs.
    final j = await _post('/weapi/v3/playlist/detail', {
      'id': playlistId,
      'n': 1,
      's': 0,
    });
    if (j['code'] != 200) throw StateError('歌单读取失败');
    final pl = (j['playlist'] as Map?) ?? {};
    final idList = (pl['trackIds'] as List?)
            ?.whereType<Map>()
            .map((e) => (e['id'] as num?)?.toInt() ?? 0)
            .where((id) => id > 0)
            .toList() ??
        const <int>[];
    if (idList.isEmpty) {
      return ((pl['tracks'] as List?) ?? const [])
          .whereType<Map>()
          .map(_trackRow)
          .toList();
    }
    final out = <Map<String, dynamic>>[];
    const batch = 300;
    for (var i = 0; i < idList.length; i += batch) {
      final slice = idList.skip(i).take(batch).toList();
      final d = await _post('/weapi/v3/song/detail', {
        'c': jsonEncode(slice.map((id) => {'id': id}).toList()),
      });
      if (d['code'] != 200) continue;
      for (final m in (d['songs'] as List?) ?? const []) {
        if (m is Map) out.add(_trackRow(m));
      }
    }
    return out;
  }

  /// Play-URL cache. URLs are valid ~20-30 min; caching avoids a network
  /// round-trip on repeat taps (the main source of "click → delay" feel).
  static final Map<int, _CachedUrl> _urlCache = {};
  static const _urlTtl = Duration(minutes: 15);

  /// Cloud-wide single-song search. Reuses [_trackRow] so results have the
  /// exact same shape as likedTracks and can be turned into Track identically.
  static Future<List<Map<String, dynamic>>> search(
    String keyword, {
    int limit = 30,
  }) async {
    if (keyword.trim().isEmpty) return const [];
    final j = await _post('/weapi/cloudsearch/pc', {
      's': keyword.trim(),
      'type': 1, // single
      'limit': limit,
      'offset': 0,
      'total': true,
    });
    if (j['code'] != 200) return const [];
    final songs = (j['result']?['songs'] as List?) ?? const [];
    return songs.whereType<Map>().map(_trackRow).toList();
  }

  /// Like/unlike a song in the signed-in NetEase account. Requires csrf_token
  /// in the body (injected by [_post]); -460 means the account was flagged.
  static Future<bool> likeSong(int songId, {required bool like}) async {
    final j = await _post('/weapi/radio/like', {
      'alg': 'itembased',
      'trackId': songId,
      'like': like.toString(),
      'time': '25',
    });
    return j['code'] == 200;
  }

  static Future<Map<int, String>> playUrls(
    List<int> ids, {
    String level = 'exhigh',
  }) async {
    if (ids.isEmpty) return {};
    final now = DateTime.now();
    final out = <int, String>{};
    final missing = <int>[];
    for (final id in ids) {
      final c = _urlCache[id];
      if (c != null && now.difference(c.at) < _urlTtl && c.level == level) {
        out[id] = c.url;
      } else {
        missing.add(id);
      }
    }
    if (missing.isEmpty) return out;

    // NetEase caps the ids per request; a single 1200-id POST silently drops
    // most songs. Request in bounded chunks so every id gets resolved.
    const chunkSize = 50;
    for (var start = 0; start < missing.length; start += chunkSize) {
      final chunk = missing.sublist(
        start,
        (start + chunkSize).clamp(0, missing.length),
      );
      final j = await _post('/weapi/song/enhance/player/url/v1', {
        'ids': jsonEncode(chunk),
        'level': level,
        'encodeType': 'flac',
      });
      if (j['code'] != 200) continue;
      final data = (j['data'] as List?) ?? const [];
      for (final e in data) {
        final m = e as Map?;
        final id = (m?['id'] as num?)?.toInt();
        final rawUrl = m?['url'] as String?;
        if (id == null || rawUrl == null || rawUrl.isEmpty) continue;
        // NetEase returns plain http URLs, which Android targetSdk 37 blocks
        // by default (cleartext traffic disabled). The CDN serves the same
        // file over https, so upgrade the scheme instead of loosening the app.
        final url = rawUrl.replaceFirst(RegExp(r'^http:'), 'https:');
        out[id] = url;
        _urlCache[id] = _CachedUrl(
          url,
          level,
          now,
          (m?['br'] as num?)?.toInt() ?? 0,
          (m?['size'] as num?)?.toInt() ?? 0,
        );
      }
    }
    return out;
  }

  static Future<String?> playUrl(int songId, {String level = 'exhigh'}) async {
    final urls = await playUrls([songId], level: level);
    return urls[songId];
  }

  /// Actual bitrate/size of the last resolved URL. Returns null when this song
  /// has not been played (or its cache expired) — callers must show "暂无数据"
  /// rather than invent a number.
  static ({int br, int size})? urlMeta(int songId) {
    final c = _urlCache[songId];
    if (c == null || (c.br == 0 && c.size == 0)) return null;
    return (br: c.br, size: c.size);
  }

  static Future<Map<String, dynamic>?> lyric(int songId) async {
    final j = await _post('/weapi/song/lyric', {
      'id': songId,
      'lv': -1,
      'kv': -1,
      'tv': -1,
    });
    if (j['code'] != 200) return null;
    return j;
  }
}

class _CachedUrl {
  final String url;
  final String level;
  final DateTime at;
  /// Actual bitrate (bps) and file size (bytes) returned by NetEase. NetEase
  /// often downgrades a "lossless" request to 320k — these are the real values.
  final int br;
  final int size;
  const _CachedUrl(this.url, this.level, this.at, this.br, this.size);
}

extension _RandomString on Random {
  String generate(int length, String alphabet) => String.fromCharCodes(
        Iterable.generate(length, (_) => alphabet[nextInt(alphabet.length)].codeUnitAt(0)),
      );
}
