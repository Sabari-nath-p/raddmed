import 'package:flutter/material.dart';
import 'package:raddmed/Screens/DashboardScreen/DashboardScreen.dart';
import 'package:raddmed/Screens/RootAdminScreen/RootAdminScreen.dart';
import 'package:raddmed/Repositories/UserRepository.dart';
import 'package:raddmed/Models/Enums/UserType.dart';

class AuthenticationScreen extends StatelessWidget {
  const AuthenticationScreen({super.key});

  /// Below this width the branding panel is hidden and the card is centred.
  static const double _wideBreakpoint = 900;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          // Background Image Layer
          Positioned.fill(
            child: Image.asset("Assets/bg2.png", fit: BoxFit.cover),
          ),

          // Foreground UI Layer
          Positioned.fill(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide = constraints.maxWidth >= _wideBreakpoint;
                final compact = constraints.maxWidth < 480;

                final cardPanel = _CardPanel(
                  minHeight: constraints.maxHeight,
                  compact: compact,
                );

                if (!wide) return cardPanel;

                return Row(
                  children: [
                    // Left Panel - Branding & Marketing
                    Expanded(
                      flex: 9,
                      child: SingleChildScrollView(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: constraints.maxHeight,
                          ),
                          child: Align(
                            alignment: Alignment.topLeft,
                            child: Padding(
                              padding: EdgeInsets.only(
                                left: constraints.maxWidth >= 1200 ? 60 : 32,
                                top: 60,
                                right: 16,
                                bottom: 24,
                              ),
                              child: const _BrandingPanel(),
                            ),
                          ),
                        ),
                      ),
                    ),

                    // Right Panel - Authentication Card
                    Expanded(flex: 11, child: cardPanel),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

// --- Component: Branding & marketing text (wide layouts only) ---
class _BrandingPanel extends StatelessWidget {
  const _BrandingPanel();

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _BrandLogo(),
        const SizedBox(height: 16),
        const Text(
          'PRECISION. SAFETY. BETTER OUTCOMES.',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w800,
            letterSpacing: 1.2,
            color: Color(0xFF1B2332),
          ),
        ),
        const SizedBox(height: 12),
        const _CustomDivider(),
        const SizedBox(height: 32),
        const Text(
          'Advanced Ablation.',
          style: TextStyle(
            fontSize: 32,
            fontWeight: FontWeight.w900,
            color: Color(0xFF1B2332),
            height: 1.2,
          ),
        ),
        const Text(
          'Trusted Technology.',
          style: TextStyle(
            fontSize: 32,
            fontWeight: FontWeight.w900,
            color: Color(0xFFE31820),
            height: 1.2,
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'Engineered for precision.\nDesigned for better patient outcomes.',
          style: TextStyle(
            fontSize: 16,
            color: Colors.grey.shade600,
            height: 1.5,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}

// --- Component: Card + footer, scrollable so it never overflows ---
class _CardPanel extends StatelessWidget {
  final double minHeight;
  final bool compact;
  const _CardPanel({
    required this.minHeight,
    required this.compact,
  });

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 12 : 24,
                vertical: 24,
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: _LoginCard(compact: compact),
              ),
            ),
            // Footer Copyright
            const Padding(
              padding: EdgeInsets.only(bottom: 24.0),
              child: Text(
                '© 2026 RADDMED. All rights reserved.',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// --- Component: Login Card ---
class _LoginCard extends StatefulWidget {
  /// Narrow screens: tighter card padding.
  final bool compact;
  const _LoginCard({this.compact = false});

  @override
  State<_LoginCard> createState() => _LoginCardState();
}

class _LoginCardState extends State<_LoginCard> {
  final TextEditingController _userIdController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final FocusNode _passwordFocus = FocusNode();
  bool _obscurePassword = true;
  bool _isLoading = false;

  @override
  void dispose() {
    _userIdController.dispose();
    _passwordController.dispose();
    _passwordFocus.dispose();
    super.dispose();
  }

  /// Enter in the User ID field: go to Password if it is still empty,
  /// otherwise log in straight away.
  void _onUserIdSubmitted(String _) {
    if (_passwordController.text.isEmpty) {
      _passwordFocus.requestFocus();
    } else {
      _handleLogin();
    }
  }

  Future<void> _handleLogin() async {
    // Ignore repeat Enter presses while a login is already running.
    if (_isLoading) return;
    final userId = _userIdController.text.trim();
    final password = _passwordController.text;

    if (userId.isEmpty || password.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please enter both User ID and Password'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    setState(() {
      _isLoading = true;
    });

    final user = await UserRepository.authenticate(userId, password);
    if (!mounted) return;

    setState(() {
      _isLoading = false;
    });

    if (user != null) {
      if (mounted) {
        if (user.userType == UserType.rootUser) {
          Navigator.of(context).pushReplacement(
            MaterialPageRoute(builder: (ctx) => const RootAdminScreen()),
          );
        } else {
          Navigator.of(context).pushReplacement(
            MaterialPageRoute(
              builder: (ctx) => DashboardScreen(currentUser: user),
            ),
          );
        }
      }
    } else {
      if (mounted) {
        // Select the password so it can be retyped straight away.
        _passwordFocus.requestFocus();
        _passwordController.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _passwordController.text.length,
        );
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Invalid User ID or Password'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: widget.compact
          ? const EdgeInsets.symmetric(horizontal: 20.0, vertical: 28.0)
          : const EdgeInsets.symmetric(horizontal: 48.0, vertical: 40.0),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.15),
            blurRadius: 30,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const _BrandLogo(),
          const SizedBox(height: 24),
          const Text(
            'Welcome Back',
            style: TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w800,
              color: Color(0xFF1B2332),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Sign in to continue to your account',
            style: TextStyle(
              fontSize: 14,
              color: Colors.grey.shade600,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 36),

          // User ID Field
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'User ID',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF1B2332),
                ),
              ),
              const SizedBox(height: 8),
              TextFormField(
                controller: _userIdController,
                autofocus: true,
                textInputAction: TextInputAction.next,
                onFieldSubmitted: _onUserIdSubmitted,
                // Empty handler stops Flutter's default focus change on
                // Enter; _onUserIdSubmitted decides where focus goes.
                onEditingComplete: () {},
                decoration: InputDecoration(
                  hintText: 'Enter your user ID',
                  hintStyle: TextStyle(
                    color: Colors.grey.shade400,
                    fontSize: 14,
                  ),
                  prefixIcon: Icon(
                    Icons.person_outline,
                    color: Colors.grey.shade500,
                  ),
                  filled: true,
                  fillColor: Colors.white,
                  contentPadding: const EdgeInsets.symmetric(vertical: 16),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: Colors.grey.shade300),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: Colors.grey.shade300),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: const BorderSide(color: Color(0xFFE31820)),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),

          // Password Field
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Password',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF1B2332),
                ),
              ),
              const SizedBox(height: 8),
              TextFormField(
                controller: _passwordController,
                focusNode: _passwordFocus,
                obscureText: _obscurePassword,
                textInputAction: TextInputAction.done,
                // Enter in the password field logs in.
                onFieldSubmitted: (_) => _handleLogin(),
                // Keep focus here on Enter so a wrong password can be
                // retyped without clicking back into the field.
                onEditingComplete: () {},
                decoration: InputDecoration(
                  hintText: 'Enter your password',
                  hintStyle: TextStyle(
                    color: Colors.grey.shade400,
                    fontSize: 14,
                  ),
                  prefixIcon: Icon(
                    Icons.lock_outline,
                    color: Colors.grey.shade500,
                  ),
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscurePassword
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                      color: Colors.grey.shade500,
                    ),
                    onPressed: () {
                      setState(() {
                        _obscurePassword = !_obscurePassword;
                      });
                    },
                  ),
                  filled: true,
                  fillColor: Colors.white,
                  contentPadding: const EdgeInsets.symmetric(vertical: 16),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: Colors.grey.shade300),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: Colors.grey.shade300),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: const BorderSide(color: Color(0xFFE31820)),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 32),

          // Sign In Button
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              onPressed: _isLoading ? null : _handleLogin,
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFE31820),
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              child: _isLoading
                  ? const SizedBox(
                      height: 24,
                      width: 24,
                      child: CircularProgressIndicator(
                        color: Colors.white,
                        strokeWidth: 3,
                      ),
                    )
                  : const Text(
                      'Sign In',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

// --- Component: Image Logo ---
class _BrandLogo extends StatelessWidget {
  const _BrandLogo();

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      'Assets/logo.png',
      height: 48, // Adjust based on your logo's aspect ratio
      fit: BoxFit.contain,
      errorBuilder: (context, error, stackTrace) {
        // Fallback in case the image path is incorrect during dev
        return const Text(
          'Logo Missing',
          style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold),
        );
      },
    );
  }
}

// --- Component: Red Divider Line ---
class _CustomDivider extends StatelessWidget {
  const _CustomDivider();

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(width: 50, height: 2, color: const Color(0xFFE31820)),
        const SizedBox(width: 4),
        Container(
          width: 6,
          height: 6,
          decoration: const BoxDecoration(
            color: Color(0xFFE31820),
            shape: BoxShape.circle,
          ),
        ),
      ],
    );
  }
}
