import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/format.dart';
import '../core/theme.dart';
import '../core/widgets.dart';
import '../data/app_state.dart';
import '../data/backend.dart';
import '../data/models.dart';

String _errText(Object e) => e is SyncException
    ? e.message
    : e is BusinessRuleException
        ? e.message
        : 'Terjadi kesalahan. Periksa koneksi lalu coba lagi.';

/// Tim: daftar akun. Owner menambah, mengubah peran, menonaktifkan, dan mereset akun;
/// manajer hanya melihat.
class AdminTeam extends StatefulWidget {
  const AdminTeam({super.key});
  @override
  State<AdminTeam> createState() => _AdminTeamState();
}

class _AdminTeamState extends State<AdminTeam> {
  late Future<List<TeamMember>> _members = AppState.I.listTeam();

  void _reload() {
    final f = AppState.I.listTeam();
    setState(() {
      _members = f;
    });
  }

  Future<void> _open(TeamMember? m) async {
    final changed = await showDialog<bool>(
        context: context, builder: (_) => MemberDialog(member: m));
    if (changed == true) _reload();
  }

  @override
  Widget build(BuildContext context) {
    final s = AppState.I;
    final owner = s.canManageTeam;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1100),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Expanded(
                  child: Text('Anggota tim',
                      style: TextStyle(
                          fontSize: 18, fontWeight: FontWeight.w700))),
              IconButton(
                  tooltip: 'Muat ulang',
                  onPressed: _reload,
                  icon: const Icon(Icons.refresh, color: TK.g)),
            ]),
            gap8,
            if (owner)
              Align(
                alignment: Alignment.centerLeft,
                child: SizedBox(
                  width: 240,
                  child: TkButton('Tambah anggota',
                      small: true,
                      icon: Icons.person_add_alt_1_rounded,
                      onPressed: () => _open(null)),
                ),
              )
            else
              const TkBanner('Hanya owner yang dapat mengubah tim',
                  body: 'Anda dapat melihat daftar anggota.',
                  tone: Tone.neutral,
                  icon: Icons.info_outline_rounded),
            gap12,
            FutureBuilder<List<TeamMember>>(
              future: _members,
              builder: (context, snap) {
                if (snap.connectionState != ConnectionState.done) {
                  return const Padding(
                      padding: EdgeInsets.all(24),
                      child: Center(
                          child: CircularProgressIndicator(strokeWidth: 2)));
                }
                if (snap.hasError) {
                  return TkBanner('Tim belum bisa dimuat',
                      body: _errText(snap.error!));
                }
                final list = snap.data!;
                return TkCard(
                  padding: EdgeInsets.zero,
                  child: Column(children: [
                    for (var i = 0; i < list.length; i++) ...[
                      if (i > 0) const Divider(height: 1),
                      _MemberRow(list[i],
                          isMe: list[i].id == s.session?.userId,
                          onTap: owner ? () => _open(list[i]) : null),
                    ],
                  ]),
                );
              },
            ),
            gap12,
            const Text(
              'Kata sandi sementara dibuat owner dan wajib diganti saat masuk pertama. '
              'Menonaktifkan akun langsung memutus aksesnya; riwayat transaksinya tetap tersimpan.',
              style: TextStyle(fontSize: 12, color: TK.mut),
            ),
          ]),
        ),
      ),
    );
  }
}

class _MemberRow extends StatelessWidget {
  const _MemberRow(this.m, {required this.isMe, this.onTap});
  final TeamMember m;
  final bool isMe;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final initials = m.name.trim().isEmpty
        ? '?'
        : m.name
            .trim()
            .split(RegExp(r'\s+'))
            .take(2)
            .map((w) => w[0].toUpperCase())
            .join();
    final needsPin = m.role != 'cashier' && !m.hasPin;
    return InkWell(
      onTap: onTap,
      child: Opacity(
        opacity: m.active ? 1 : .55,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(children: [
            CircleAvatar(
                radius: 18,
                backgroundColor: TK.g50,
                child: Text(initials,
                    style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: TK.gd))),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${m.name}${isMe ? ' (Anda)' : ''}',
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                    Text(m.email,
                        style: const TextStyle(fontSize: 12, color: TK.mut)),
                    const SizedBox(height: 6),
                    // TkBadge memenuhi lebar yang tersedia; IntrinsicWidth menjaganya sebesar isinya.
                    Wrap(spacing: 6, runSpacing: 4, children: [
                      IntrinsicWidth(
                          child: TkBadge(roleLabel(m.role),
                              tone: m.role == 'cashier'
                                  ? Tone.neutral
                                  : Tone.ok)),
                      if (!m.active)
                        const IntrinsicWidth(
                            child: TkBadge('Nonaktif', tone: Tone.bad)),
                      if (m.active && m.mustChangePassword)
                        const IntrinsicWidth(
                            child: TkBadge('Sandi sementara', tone: Tone.warn)),
                      if (m.active && needsPin)
                        const IntrinsicWidth(
                            child: TkBadge('Belum ada PIN', tone: Tone.warn)),
                    ]),
                  ]),
            ),
            if (onTap != null) const Icon(Icons.chevron_right, color: TK.mut),
          ]),
        ),
      ),
    );
  }
}

/// Tambah anggota ([member] null) atau ubah anggota. Menutup dengan true bila ada
/// perubahan yang tersimpan.
class MemberDialog extends StatefulWidget {
  const MemberDialog({super.key, this.member});
  final TeamMember? member;
  @override
  State<MemberDialog> createState() => _MemberDialogState();
}

class _MemberDialogState extends State<MemberDialog> {
  late final _name = TextEditingController(text: widget.member?.name ?? '');
  final _email = TextEditingController();
  late final _pass =
      TextEditingController(text: widget.member == null ? tempPassword() : '');
  final _pin = TextEditingController();
  late String _role = widget.member?.role ?? 'cashier';
  late bool _active = widget.member?.active ?? true;
  bool _busy = false;
  bool _changed = false;
  String? _error;

  /// Setelah buat/reset: kredensial ditampilkan agar owner bisa menyampaikannya.
  ({String email, String password, String title})? _handoff;

  bool get _editing => widget.member != null;
  bool get _self => widget.member?.id == AppState.I.session?.userId;

  Future<T?> _run<T>(Future<T> Function() f) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final r = await f();
      _changed = true;
      return r;
    } catch (e) {
      if (mounted) setState(() => _error = _errText(e));
      return null;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _create() async {
    if (_name.text.trim().isEmpty) {
      setState(() => _error = 'Nama wajib diisi.');
      return;
    }
    if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(_email.text.trim())) {
      setState(() => _error = 'Email tidak valid.');
      return;
    }
    if (_pass.text.length < 8) {
      setState(() => _error = 'Kata sandi sementara minimal 8 karakter.');
      return;
    }
    if (_pin.text.isNotEmpty &&
        (_pin.text.length < 4 || _pin.text.length > 6)) {
      setState(() => _error = 'PIN harus 4-6 angka.');
      return;
    }
    final m = await _run(() => AppState.I.createMember(
        name: _name.text,
        email: _email.text,
        role: _role,
        password: _pass.text,
        pin: _role == 'cashier' ? null : _pin.text));
    if (m != null && mounted) {
      setState(() => _handoff = (
            email: m.email,
            password: _pass.text,
            title: 'Akun ${m.name} dibuat'
          ));
    }
  }

  Future<void> _save() async {
    final m = widget.member!;
    if (_name.text.trim().isEmpty) {
      setState(() => _error = 'Nama wajib diisi.');
      return;
    }
    final nameChanged = _name.text.trim() != m.name;
    if (!nameChanged && _role == m.role && _active == m.active) {
      Navigator.pop(context, _changed);
      return;
    }
    final r = await _run(() => AppState.I.updateMember(m.id,
        name: nameChanged ? _name.text : null,
        role: _role != m.role ? _role : null,
        active: _active != m.active ? _active : null));
    if (r != null && mounted) Navigator.pop(context, true);
  }

  Future<void> _reset() async {
    final m = widget.member!;
    final pw = tempPassword();
    final r = await _run(() => AppState.I.updateMember(m.id, password: pw));
    if (r != null && mounted) {
      setState(() => _handoff = (
            email: m.email,
            password: pw,
            title: 'Kata sandi ${m.name} direset'
          ));
    }
  }

  Future<void> _setPin() async {
    if (!RegExp(r'^[0-9]{4,6}$').hasMatch(_pin.text)) {
      setState(() => _error = 'PIN harus 4-6 angka.');
      return;
    }
    final r = await _run(
        () => AppState.I.updateMember(widget.member!.id, pin: _pin.text));
    if (r != null && mounted) {
      _pin.clear();
      toast(context, 'PIN diatur.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final h = _handoff;
    if (h != null) return _handoffDialog(h);
    final withPin = _role != 'cashier';
    return AlertDialog(
      backgroundColor: TK.bg,
      title: Text(_editing ? 'Ubah ${widget.member!.name}' : 'Tambah anggota'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_error != null) ...[
                  Text(_error!,
                      style: const TextStyle(
                          color: TK.bad,
                          fontSize: 13,
                          fontWeight: FontWeight.w600)),
                  gap12,
                ],
                TkField(label: 'Nama', controller: _name),
                gap12,
                if (_editing)
                  Text(widget.member!.email,
                      style: const TextStyle(color: TK.mut, fontSize: 13))
                else
                  TkField(
                      label: 'Email',
                      controller: _email,
                      keyboard: TextInputType.emailAddress,
                      hint: 'nama@usaha.id'),
                gap12,
                const Text('Peran',
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: TK.mut)),
                const SizedBox(height: 6),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'cashier', label: Text('Kasir')),
                    ButtonSegment(value: 'manager', label: Text('Manajer')),
                    ButtonSegment(value: 'owner', label: Text('Owner')),
                  ],
                  selected: {_role},
                  onSelectionChanged:
                      _self ? null : (v) => setState(() => _role = v.first),
                ),
                if (_self)
                  const Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: Text('Peran akun sendiri tidak dapat diubah.',
                        style: TextStyle(fontSize: 12, color: TK.mut)),
                  ),
                const SizedBox(height: 6),
                Text(
                    switch (_role) {
                      'owner' => 'Akses penuh, termasuk mengelola tim.',
                      'manager' =>
                        'Admin, laporan, dan persetujuan retur/void dengan PIN.',
                      _ => 'Menjual dan menutup shift sendiri.',
                    },
                    style: const TextStyle(fontSize: 12, color: TK.mut)),
                if (!_editing) ...[
                  gap12,
                  TkField(
                    label: 'Kata sandi sementara',
                    controller: _pass,
                    suffix: IconButton(
                        tooltip: 'Buat acak',
                        icon: const Icon(Icons.autorenew_rounded),
                        onPressed: () =>
                            setState(() => _pass.text = tempPassword())),
                  ),
                  if (withPin) ...[
                    gap12,
                    TkField(
                        label: 'PIN persetujuan (opsional)',
                        controller: _pin,
                        keyboard: TextInputType.number,
                        digitsOnly: true,
                        hint: '4-6 angka'),
                  ],
                ],
                if (_editing) ...[
                  gap12,
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Akun aktif'),
                    subtitle: Text(_self
                        ? 'Akun sendiri tidak dapat dinonaktifkan.'
                        : 'Nonaktif = tidak bisa masuk, sesi langsung diputus.'),
                    value: _active,
                    onChanged:
                        _self ? null : (v) => setState(() => _active = v),
                  ),
                  gap8,
                  const Divider(),
                  gap8,
                  TkButton('Atur ulang kata sandi',
                      kind: BtnKind.outline,
                      small: true,
                      icon: Icons.lock_reset_rounded,
                      onPressed: _busy ? null : _reset),
                  if (withPin) ...[
                    gap12,
                    Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                      Expanded(
                        child: TkField(
                            label: widget.member!.hasPin
                                ? 'PIN baru'
                                : 'PIN persetujuan',
                            controller: _pin,
                            keyboard: TextInputType.number,
                            digitsOnly: true,
                            hint: '4-6 angka'),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                          width: 110,
                          child: TkButton('Atur PIN',
                              kind: BtnKind.soft,
                              small: true,
                              onPressed: _busy ? null : _setPin)),
                    ]),
                  ],
                ],
              ]),
        ),
      ),
      actions: [
        TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context, _changed),
            child: const Text('Batal')),
        FilledButton(
            onPressed: _busy ? null : (_editing ? _save : _create),
            child: Text(_busy
                ? 'Menyimpan…'
                : _editing
                    ? 'Simpan'
                    : 'Buat akun')),
      ],
    );
  }

  Widget _handoffDialog(({String email, String password, String title}) h) {
    return AlertDialog(
      backgroundColor: TK.bg,
      title: Text(h.title),
      content: SizedBox(
        width: 420,
        child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                  'Berikan data masuk ini kepada yang bersangkutan. Kata sandi hanya tampil di sini '
                  'dan wajib diganti saat masuk pertama.',
                  style: TextStyle(fontSize: 13, color: TK.mut)),
              gap12,
              SizedBox(
                width: double.infinity,
                child: TkCard(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Email',
                            style: TextStyle(fontSize: 12, color: TK.mut)),
                        SelectableText(h.email,
                            style:
                                const TextStyle(fontWeight: FontWeight.w600)),
                        gap8,
                        const Text('Kata sandi sementara',
                            style: TextStyle(fontSize: 12, color: TK.mut)),
                        SelectableText(h.password,
                            style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 18,
                                letterSpacing: 1)),
                      ]),
                ),
              ),
            ]),
      ),
      actions: [
        TextButton.icon(
          icon: const Icon(Icons.copy_rounded, size: 18),
          label: const Text('Salin'),
          onPressed: () async {
            await Clipboard.setData(ClipboardData(
                text:
                    'Email: ${h.email}\nKata sandi sementara: ${h.password}'));
            if (mounted) toast(context, 'Disalin.');
          },
        ),
        FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Selesai')),
      ],
    );
  }
}
