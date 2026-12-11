/// Tujuan SSH hasil urai dari teks bebas (lihat [parseSshTarget]).
class SshTarget {
  const SshTarget({required this.host, this.user, this.port});

  final String host;

  /// null bila teksnya tidak menyebut user.
  final String? user;

  /// null bila teksnya tidak menyebut port.
  final int? port;

  @override
  bool operator ==(Object other) =>
      other is SshTarget &&
      other.host == host &&
      other.user == user &&
      other.port == port;

  @override
  int get hashCode => Object.hash(host, user, port);

  @override
  String toString() => 'SshTarget(host: $host, user: $user, port: $port)';
}

/// Opsi `ssh` yang diikuti sebuah nilai (dari ssh(1)) — nilainya dilewati
/// saat mencari tujuan.
const _optionsWithValue = 'BbcDEeFIiJLlmOopQRSWw';

int? _port(String? text) {
  if (text == null) return null;
  final n = int.tryParse(text.trim());
  return (n != null && n > 0 && n <= 65535) ? n : null;
}

/// Urai teks yang biasa ditempel orang ke kolom "Host" menjadi host, user,
/// dan port. Bentuk yang dikenali:
///
///   * `host`, `user@host`, `host:2222`, `user@host:2222`
///   * `ssh user@host`, `ssh -p 2222 user@host`, `ssh user@host -p 2222`,
///     `ssh -l user host`
///   * `ssh://user@host:2222`
///   * IPv6: `[2001:db8::1]:2222`, `user@[::1]`; alamat IPv6 polos tidak
///     dipecah (titik dua terakhirnya BUKAN port)
///
/// Mengembalikan null bila tidak ada host yang bisa dikenali.
SshTarget? parseSshTarget(String raw) {
  final tokens = raw.trim().split(RegExp(r'\s+'))..removeWhere((t) => t.isEmpty);
  if (tokens.isEmpty) return null;
  if (tokens.first.toLowerCase() == 'ssh') tokens.removeAt(0);

  String? user;
  int? port;
  String? destination;

  for (var i = 0; i < tokens.length; i++) {
    final t = tokens[i];
    if (!t.startsWith('-') || t.length < 2) {
      destination = t;
      // Opsi yang ditulis di belakang tujuan (`ssh host -p 2222`) tetap
      // dibaca. Begitu ada kata lain, sisanya adalah perintah jarak jauh
      // (`ssh host grep -l x`) dan tidak ditafsirkan.
      for (var j = i + 1; j < tokens.length; j++) {
        final o = tokens[j];
        if (o == '-p' && j + 1 < tokens.length) {
          port ??= _port(tokens[++j]);
        } else if (o == '-l' && j + 1 < tokens.length) {
          user ??= tokens[++j];
        } else if (o.startsWith('-p') && o.length > 2) {
          port ??= _port(o.substring(2));
        } else {
          break;
        }
      }
      break;
    }
    final flag = t[1];
    if (!_optionsWithValue.contains(flag)) continue; // sakelar tanpa nilai
    // Nilai menempel (`-p2222`) atau di token berikutnya (`-p 2222`).
    final String? value;
    if (t.length > 2) {
      value = t.substring(2);
    } else if (i + 1 < tokens.length) {
      value = tokens[++i];
    } else {
      value = null;
    }
    if (flag == 'p') port = _port(value) ?? port;
    if (flag == 'l' && value != null && value.isNotEmpty) user = value;
  }
  if (destination == null) return null;

  var dest = destination;
  if (dest.toLowerCase().startsWith('ssh://')) {
    dest = dest.substring(6);
    final slash = dest.indexOf('/');
    if (slash >= 0) dest = dest.substring(0, slash);
  }

  // user@… — user boleh mengandung '@' (jarang), jadi pisah di '@' TERAKHIR.
  final at = dest.lastIndexOf('@');
  if (at >= 0) {
    final u = dest.substring(0, at);
    if (u.isNotEmpty) user = u;
    dest = dest.substring(at + 1);
  }

  String host;
  if (dest.startsWith('[')) {
    // [IPv6] atau [IPv6]:port
    final close = dest.indexOf(']');
    if (close < 0) return null;
    host = dest.substring(1, close);
    final rest = dest.substring(close + 1);
    if (rest.startsWith(':')) port = _port(rest.substring(1)) ?? port;
  } else {
    final colon = dest.indexOf(':');
    if (colon >= 0 && colon == dest.lastIndexOf(':')) {
      // Tepat satu titik dua → host:port (lebih dari satu = IPv6 polos).
      final p = _port(dest.substring(colon + 1));
      if (p != null) {
        port = p;
        host = dest.substring(0, colon);
      } else {
        host = dest;
      }
    } else {
      host = dest;
    }
  }

  if (host.isEmpty) return null;
  return SshTarget(host: host, user: user, port: port);
}
