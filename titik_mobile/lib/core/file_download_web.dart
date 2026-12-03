import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Mengunduh teks sebagai berkas lewat peramban. BOM UTF-8 ditambahkan agar Excel
/// membaca karakter Indonesia dengan benar.
Future<bool> downloadTextFile(String filename, String content,
    {String mime = 'text/csv'}) async {
  final blob = web.Blob(
    <JSAny>['﻿$content'.toJS].toJS,
    web.BlobPropertyBag(type: '$mime;charset=utf-8'),
  );
  final url = web.URL.createObjectURL(blob);
  final a = web.HTMLAnchorElement()
    ..href = url
    ..download = filename;
  a.click();
  web.URL.revokeObjectURL(url);
  return true;
}
