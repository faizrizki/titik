import 'package:flutter/material.dart';

import '../app.dart';
import '../core/theme.dart';
import '../core/widgets.dart';
import '../data/app_state.dart';
import '../data/backend.dart';

/// Ganti kata sandi sendiri. [forced] = kata sandi sementara dari owner: layar ini
/// wajib dilalui sebelum aplikasi dipakai (tanpa tombol kembali).
class ChangePasswordScreen extends StatefulWidget {
  const ChangePasswordScreen({super.key, this.forced = false});
  final bool forced;
  @override
  State<ChangePasswordScreen> createState() => _ChangePasswordScreenState();
}

class _ChangePasswordScreenState extends State<ChangePasswordScreen> {
  final _current = TextEditingController();
  final _next = TextEditingController();
  final _again = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _current.dispose();
    _next.dispose();
    _again.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final String? problem;
    if (_current.text.isEmpty) {
      problem = 'Isi kata sandi saat ini.';
    } else if (_next.text.length < 8) {
      problem = 'Kata sandi baru minimal 8 karakter.';
    } else if (_next.text == _current.text) {
      problem = 'Kata sandi baru harus berbeda dari yang lama.';
    } else if (_next.text != _again.text) {
      problem = 'Pengulangan kata sandi tidak sama.';
    } else {
      problem = null;
    }
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final s = AppState.I;
    try {
      await s.changePassword(_current.text, _next.text);
      if (!mounted) return;
      if (widget.forced) {
        Navigator.pushNamedAndRemoveUntil(
            context, s.shiftOpen ? Routes.catalog : Routes.openShift, (r) => false);
      } else {
        Navigator.pop(context);
        toast(context, 'Kata sandi diganti. Perangkat lain perlu masuk ulang.');
      }
    } on SyncException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on BusinessRuleException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _logout() async {
    final s = AppState.I;
    await s.logout();
    if (mounted) Navigator.pushNamedAndRemoveUntil(context, Routes.login, (r) => false);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !widget.forced,
      child: Screen(
        title: widget.forced ? 'Buat kata sandi baru' : 'Ganti kata sandi',
        showBack: !widget.forced,
        bottom: Column(mainAxisSize: MainAxisSize.min, children: [
          TkButton(_busy ? 'Menyimpan…' : 'Simpan kata sandi',
              onPressed: _busy ? null : _save),
          if (widget.forced) ...[
            gap8,
            TextButton(onPressed: _busy ? null : _logout, child: const Text('Keluar dari akun')),
          ],
        ]),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (widget.forced) ...[
            const TkBanner('Kata sandi Anda masih sementara',
                body: 'Pemilik usaha membuatkan akun ini. Buat kata sandi baru yang hanya Anda ketahui.',
                icon: Icons.lock_reset_rounded),
            gap16,
          ],
          if (_error != null) ...[
            Text(_error!,
                style: const TextStyle(color: TK.bad, fontSize: 13, fontWeight: FontWeight.w600)),
            gap12,
          ],
          TkField(
              label: widget.forced ? 'Kata sandi sementara' : 'Kata sandi saat ini',
              controller: _current,
              obscure: true),
          gap12,
          TkField(label: 'Kata sandi baru', controller: _next, obscure: true, hint: 'Minimal 8 karakter'),
          gap12,
          TkField(label: 'Ulangi kata sandi baru', controller: _again, obscure: true),
        ]),
      ),
    );
  }
}
