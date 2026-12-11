/// true bila SEMUA kata pada [query] ada di [haystack] (tanpa peduli huruf
/// besar/kecil dan urutan). Query kosong selalu cocok.
///
/// Dipakai palet perintah dan kolom cari host, sehingga keduanya menyaring
/// dengan aturan yang sama (`prod web` → host ber-tag prod DAN web).
bool matchesAllTokens(String haystack, String query) {
  final hay = haystack.toLowerCase();
  for (final token in query.toLowerCase().split(RegExp(r'\s+'))) {
    if (token.isNotEmpty && !hay.contains(token)) return false;
  }
  return true;
}
