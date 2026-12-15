/// An error that maps onto the protocol's `{"error": {...}}` envelope.
class ApiError implements Exception {
  const ApiError({
    required this.status,
    required this.code,
    required this.message,
    this.retryable = false,
  });

  /// HTTP status code.
  final int status;

  /// Machine-readable error code (`invalid_request`, `queue_full`, ...).
  final String code;

  /// Human-readable, English or Chinese, never contains lyrics.
  final String message;

  /// Whether the client may retry the same request.
  final bool retryable;

  @override
  String toString() => 'ApiError($status $code: $message)';
}

/// `{"error":{"code","message","retryable","requestId"}}`.
Map<String, Object?> errorBody({
  required String code,
  required String message,
  required bool retryable,
  required String requestId,
}) => {
  'error': {
    'code': code,
    'message': message,
    'retryable': retryable,
    'requestId': requestId,
  },
};
