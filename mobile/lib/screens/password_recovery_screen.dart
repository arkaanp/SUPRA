import 'package:flutter/material.dart';

import '../services/supra_api_service.dart';

/// Recovery links use Supabase's auth callback; email codes also work on Linux
/// without an OS deep-link handler (requires {{ .Token }} in the email template).
class PasswordRecoveryScreen extends StatefulWidget {
  const PasswordRecoveryScreen({
    super.key,
    this.verified = false,
    this.initialEmail = '',
  });
  final bool verified;
  final String initialEmail;
  @override
  State<PasswordRecoveryScreen> createState() => _PasswordRecoveryScreenState();
}

class _PasswordRecoveryScreenState extends State<PasswordRecoveryScreen> {
  late final _email = TextEditingController(text: widget.initialEmail);
  final _code = TextEditingController();
  final _password = TextEditingController();
  final _confirmation = TextEditingController();
  bool _sent = false, _verified = false, _busy = false;
  bool _obscurePassword = true;
  bool _obscureConfirm = true;
  String? _error;
  @override
  void initState() {
    super.initState();
    _verified = widget.verified;
  }

  @override
  void dispose() {
    _email.dispose();
    _code.dispose();
    _password.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    if (_verified) {
      if (_password.text.length < 8) {
        setState(() => _error = 'Password must be at least 8 characters.');
        return;
      }
      if (_password.text != _confirmation.text) {
        setState(() => _error = 'Passwords do not match.');
        return;
      }
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final messenger = ScaffoldMessenger.maybeOf(context);
    final navigator = Navigator.maybeOf(context);
    try {
      final service = SupraService.instance;
      if (!_sent && !_verified) {
        await service.requestPasswordRecovery(_email.text);
        if (mounted) setState(() => _sent = true);
      } else if (!_verified) {
        await service.verifyRecoveryCode(_email.text, _code.text);
        if (mounted) setState(() => _verified = true);
      } else {
        await service.completePasswordRecovery(_password.text);
        if (mounted && navigator != null && navigator.mounted) {
          navigator.popUntil((route) => route.isFirst);
        }
        messenger?.showSnackBar(
          const SnackBar(content: Text('Password updated.')),
        );
      }
    } on StateError catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = _verified
              ? 'Could not update password. Use matching passwords with at least 8 characters, or request a fresh recovery link.'
              : _sent
              ? 'Code is invalid or expired. Request a fresh code and try again.'
              : 'Could not send recovery email. Check the address and try again later.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _cancelAndSignOut() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await SupraService.instance.logout();
      if (mounted) {
        Navigator.of(context).popUntil((r) => r.isFirst);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Could not sign out. Please try again.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Reset password')),
    body: Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!_verified)
              TextField(
                controller: _email,
                enabled: !_busy,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(labelText: 'Email'),
              ),
            if (_sent && !_verified) ...[
              const SizedBox(height: 12),
              const Text(
                'If this account exists, a recovery email has been sent. Open its recovery link or enter the recovery code below.',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _code,
                enabled: !_busy,
                decoration: const InputDecoration(labelText: 'Recovery code'),
              ),
              TextButton(
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _sent = false;
                        _code.clear();
                        _error = null;
                      }),
                child: const Text('Send another email'),
              ),
            ],
            if (_verified) ...[
              TextField(
                controller: _password,
                obscureText: _obscurePassword,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: 'New password (at least 8 characters)',
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscurePassword
                          ? Icons.visibility_off
                          : Icons.visibility,
                    ),
                    onPressed: () =>
                        setState(() => _obscurePassword = !_obscurePassword),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _confirmation,
                obscureText: _obscureConfirm,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: 'Confirm new password',
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscureConfirm ? Icons.visibility_off : Icons.visibility,
                    ),
                    onPressed: () =>
                        setState(() => _obscureConfirm = !_obscureConfirm),
                  ),
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(_error!, style: const TextStyle(color: Colors.red)),
            ],
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: _busy ? null : _submit,
              child: Text(
                _busy
                    ? 'Please wait…'
                    : _verified
                    ? 'Update password'
                    : _sent
                    ? 'Verify code'
                    : 'Send recovery email',
              ),
            ),
            if (_verified)
              TextButton(
                onPressed: _busy ? null : _cancelAndSignOut,
                child: const Text('Cancel and sign out'),
              ),
          ],
        ),
      ),
    ),
  );
}
