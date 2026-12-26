/// Verified user identity returned by FastAPI `GET /api/v1/auth/me`.
class AuthenticatedUser {
  final String userId;
  final String? email;
  final String? role;
  final String? audience;

  const AuthenticatedUser({
    required this.userId,
    this.email,
    this.role,
    this.audience,
  });

  factory AuthenticatedUser.fromJson(Map<String, dynamic> json) {
    final rawUserId = json['user_id'];
    if (rawUserId is! String || rawUserId.trim().isEmpty) {
      throw const FormatException('Missing or invalid user_id');
    }

    return AuthenticatedUser(
      userId: rawUserId.trim(),
      email: json['email'] is String ? json['email'] as String : null,
      role: json['role'] is String ? json['role'] as String : null,
      audience: json['audience'] is String ? json['audience'] as String : null,
    );
  }
}
