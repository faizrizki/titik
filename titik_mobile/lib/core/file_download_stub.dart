/// Platform tanpa unduhan berkas (Android/iOS/desktop): pemanggil memakai cadangan salin.
Future<bool> downloadTextFile(String filename, String content,
        {String mime = 'text/csv'}) async =>
    false;
