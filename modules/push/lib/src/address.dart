/// Where a notification leads, as an address of the app's own page, or null
/// when it leads anywhere else: a message is untrusted, and what it names is
/// only ever a page of this app.
///
/// [to] is what the message says: an address of the app's [website], which the
/// server knows it by, one of the page's own origin, or a path. A path is taken
/// from the root of the website.
String? appAddress(String? to, {required String? website, required String pageOrigin}) {
  if (to == null || to.isEmpty || to.length > 4096) return null;
  // (browsers read `\` as `/`, and drop tabs and line ends: Dart does neither)
  if (to.contains(RegExp(r'[\\\x00-\x20\x7f]'))) return null;
  final Uri uri;
  try {
    uri = Uri.parse(website ?? pageOrigin).resolve(to);
    if (!uri.isScheme('http') && !uri.isScheme('https')) return null;
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
    if (uri.origin != pageOrigin && uri.origin != website) return null;
    // what the shell tells the page in its address is the shell's to say
    final query = uri.query.split('&').where((p) => p.isNotEmpty && !Uri.decodeQueryComponent(p.split('=').first).startsWith('pagurus'));
    // one slash: `//host/` as a path would be another site to who takes it for an address
    final path = uri.path.replaceFirst(RegExp('^/*'), '/');
    if (path == '/__pagurus' || path.startsWith('/__pagurus/')) return null;
    return '$pageOrigin$path${query.isEmpty ? '' : '?${query.join('&')}'}${uri.hasFragment ? '#${uri.fragment}' : ''}';
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }
}
