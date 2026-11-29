import 'package:flutter/material.dart';

import '../services/backend_api.dart';
import '../services/supra_api_service.dart';
import '../utils/display_text.dart';

Future<void> showRecoveryCode(BuildContext context, String code) =>
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Kode pemulihan'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Simpan kode ini di tempat aman. Kode hanya dapat dipakai sekali untuk mereset password.',
            ),
            const SizedBox(height: 12),
            SelectableText(code),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Selesai'),
          ),
        ],
      ),
    );

class PasswordRecoveryScreen extends StatefulWidget {
  const PasswordRecoveryScreen({super.key, required this.username});
  final String username;

  @override
  State<PasswordRecoveryScreen> createState() => _PasswordRecoveryScreenState();
}

class _PasswordRecoveryScreenState extends State<PasswordRecoveryScreen> {
  late final _username = TextEditingController(text: widget.username);
  final _code = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _username.dispose();
    _code.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _reset() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await SupraService.instance.recoverPassword(
        _username.text,
        _code.text,
        _password.text,
      );
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            error is ApiException && error.status == 401
                ? 'Username atau kode pemulihan tidak valid.'
                : displayError(error),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Lupa password')),
    body: ListView(
      padding: const EdgeInsets.all(24),
      children: [
        const Text(
          'Masukkan kode pemulihan yang disimpan saat sign up atau dibuat di Profil.',
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _username,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'Username'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _code,
          obscureText: true,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'Kode pemulihan'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _password,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Password baru'),
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _busy ? null : _reset,
          child: Text(_busy ? 'Memproses…' : 'Reset password'),
        ),
      ],
    ),
  );
}
