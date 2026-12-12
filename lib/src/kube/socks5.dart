// Klien SOCKS5 (RFC 1928) dengan autentikasi user/pass (RFC 1929) untuk
// transport Kubernetes. Target dikirim sebagai nama domain (ATYP 3) agar nama
// diselesaikan di sisi proxy — penting untuk DNS yang hanya ada di bastion.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'kube_transport.dart';
import 'socket_bridge.dart';

const _defaultSocksPort = 1080;

String _replyMessage(int rep) => switch (rep) {
  1 => 'galat umum di server SOCKS',
  2 => 'aturan proxy tidak mengizinkan koneksi ini',
  3 => 'jaringan tidak terjangkau dari proxy',
  4 => 'host tidak terjangkau dari proxy',
  5 => 'koneksi ditolak oleh tujuan',
  6 => 'waktu TTL habis',
  7 => 'perintah tidak didukung proxy',
  8 => 'jenis alamat tidak didukung proxy',
  _ => 'kode balasan $rep',
};

/// Dialer lewat proxy SOCKS5 [proxy] (`socks5://[user:pass@]host[:port]`,
/// juga `socks5h://`). Kredensial di URL memakai RFC 1929; tanpa kredensial
/// hanya metode "tanpa auth" yang ditawarkan.
RawDialer socks5Dialer(Uri proxy, {Duration timeout = kDialTimeout}) {
  if (proxy.scheme != 'socks5' && proxy.scheme != 'socks5h') {
    throw KubeTransportException(
      'Skema proxy "${proxy.scheme}" bukan SOCKS5.',
      kind: KubeTransportErrorKind.config,
    );
  }
  final creds = proxyUserInfo(proxy);
  final proxyPort = proxy.hasPort && proxy.port != 0
      ? proxy.port
      : _defaultSocksPort;
  final where = '${proxy.host}:$proxyPort';

  return (host, port) async {
    Socket s;
    try {
      s = await Socket.connect(proxy.host, proxyPort, timeout: timeout);
    } on SocketException catch (e) {
      throw KubeTransportException(
        'Tidak bisa tersambung ke proxy SOCKS5 $where (${e.message}).',
        hint: 'Periksa alamat proxy dan pastikan proxy sedang berjalan.',
        kind: KubeTransportErrorKind.unreachable,
      );
    }
    enableKeepAlive(s);
    ConnectScope.current?.own(s.destroy);
    try {
      final f = _handshake(s, creds, host, port, where);
      return await f.timeout(
        timeout,
        onTimeout: () {
          f.then((stale) => stale.destroy(), onError: (_) {});
          throw KubeTransportException(
            'Proxy SOCKS5 $where tidak menjawab.',
            kind: KubeTransportErrorKind.unreachable,
          );
        },
      );
    } catch (e) {
      s.destroy();
      if (e is KubeTransportException) rethrow;
      throw KubeTransportException(
        'Jabat tangan dengan proxy SOCKS5 $where gagal.',
        hint: 'Pastikan alamat itu benar-benar proxy SOCKS5.',
        kind: KubeTransportErrorKind.unreachable,
      );
    }
  };
}

Future<Socket> _handshake(
  Socket s,
  (String, String)? creds,
  String host,
  int port,
  String where,
) async {
  final r = HandshakeReader(s);
  s.add(creds == null ? [5, 1, 0] : [5, 2, 0, 2]);
  final choice = await r.read(2);
  if (choice[0] != 5) {
    throw KubeTransportException(
      'Server $where tidak menjawab sebagai proxy SOCKS5.',
      kind: KubeTransportErrorKind.unreachable,
    );
  }
  switch (choice[1]) {
    case 0:
      break;
    case 2 when creds != null:
      final u = utf8.encode(creds.$1);
      final p = utf8.encode(creds.$2);
      if (u.length > 255 || p.length > 255) {
        throw KubeTransportException(
          'Nama pengguna atau sandi proxy SOCKS5 terlalu panjang.',
          kind: KubeTransportErrorKind.config,
        );
      }
      s.add([1, u.length, ...u, p.length, ...p]);
      final status = await r.read(2);
      if (status[1] != 0) {
        throw KubeTransportException(
          'Proxy SOCKS5 $where menolak nama pengguna atau sandi.',
          hint: 'Periksa kredensial di proxy-url kubeconfig.',
          kind: KubeTransportErrorKind.proxyAuth,
        );
      }
    default:
      throw KubeTransportException(
        creds == null
            ? 'Proxy SOCKS5 $where meminta autentikasi.'
            : 'Proxy SOCKS5 $where tidak menerima metode autentikasi kita.',
        hint: creds == null
            ? 'Tambahkan user:pass ke proxy-url di kubeconfig.'
            : null,
        kind: KubeTransportErrorKind.proxyAuth,
      );
  }

  s.add([5, 1, 0, ..._address(host), port >> 8, port & 0xFF]);
  final head = await r.read(4);
  if (head[0] != 5) {
    throw KubeTransportException(
      'Balasan proxy SOCKS5 $where tidak valid.',
      kind: KubeTransportErrorKind.unreachable,
    );
  }
  if (head[1] != 0) {
    throw KubeTransportException(
      'Proxy SOCKS5 $where gagal menyambung ke $host:$port: '
      '${_replyMessage(head[1])}.',
      kind: KubeTransportErrorKind.unreachable,
    );
  }
  // Alamat terikat (diabaikan) + port.
  switch (head[3]) {
    case 1:
      await r.read(4);
    case 4:
      await r.read(16);
    case 3:
      await r.read((await r.read(1))[0]);
    default:
      throw KubeTransportException(
        'Balasan proxy SOCKS5 $where tidak valid.',
        kind: KubeTransportErrorKind.unreachable,
      );
  }
  await r.read(2);
  return loopbackBridge(input: r.detach(), output: s, closeRemote: s.destroy);
}

/// Literal IP dikirim apa adanya (ATYP 1/4); nama dikirim sebagai domain
/// (ATYP 3) agar diselesaikan oleh proxy.
List<int> _address(String host) {
  final bare = host.startsWith('[') && host.endsWith(']')
      ? host.substring(1, host.length - 1)
      : host;
  final ip = InternetAddress.tryParse(bare);
  if (ip != null) {
    return [ip.type == InternetAddressType.IPv4 ? 1 : 4, ...ip.rawAddress];
  }
  final name = utf8.encode(bare);
  if (name.length > 255) {
    throw KubeTransportException(
      'Nama host terlalu panjang untuk SOCKS5.',
      kind: KubeTransportErrorKind.config,
    );
  }
  return Uint8List.fromList([3, name.length, ...name]);
}
