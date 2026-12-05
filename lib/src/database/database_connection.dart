import 'dart:async';
import 'dart:isolate';
import 'database_isolate.dart';

/// Main database connection class that manages SQLite connections through isolates
class DatabaseConnection {
  static DatabaseConnection? _instance;
  static String? _databasePath;
  static String? _encryptionKey;

  SendPort? _isolateSendPort;
  Isolate? _isolate;
  ReceivePort? _receivePort;
  final _transactionZone = Object();
  Object? _activeTransaction;
  Future<void>? _pendingOperation;

  bool get _ownsTransaction =>
      _activeTransaction != null &&
      identical(Zone.current[_transactionZone], _activeTransaction);

  DatabaseConnection._();

  /// Get singleton instance of database connection
  static DatabaseConnection get instance {
    _instance ??= DatabaseConnection._();
    return _instance!;
  }

  /// Initialize database with path and optional encryption key
  static Future<void> initialize(
    String databasePath, {
    String? encryptionKey,
  }) async {
    _databasePath = databasePath;
    _encryptionKey = encryptionKey;
    await instance._initializeIsolate();
  }

  /// Get the database path
  static String? get databasePath => _databasePath;

  /// Initialize the database isolate
  Future<void> _initializeIsolate() async {
    if (_isolate != null) return;

    print('🔍 [DBConn] Spawning database isolate...');
    _receivePort = ReceivePort();
    _isolate = await Isolate.spawn(
      DatabaseIsolate.entryPoint,
      DatabaseIsolateInit(
        sendPort: _receivePort!.sendPort,
        databasePath: _databasePath!,
        encryptionKey: _encryptionKey,
      ),
    );
    print('🔍 [DBConn] Isolate spawned, waiting for SendPort...');

    // Wait for isolate to send back its SendPort
    await for (final message in _receivePort!) {
      if (message is SendPort) {
        _isolateSendPort = message;
        print('🔍 [DBConn] Received SendPort from isolate');
        break;
      } else if (message is DatabaseResponse && message.error != null) {
        // Isolate sent an error instead of SendPort
        print('❌ [DBConn] Isolate init error: ${message.error}');
        _isolate?.kill();
        _isolate = null;
        _receivePort?.close();
        _receivePort = null;
        throw Exception(
          'Database isolate initialization failed: ${message.error}',
        );
      } else {
        print(
          '⚠️ [DBConn] Unexpected message from isolate: ${message.runtimeType} = $message',
        );
      }
    }
  }

  /// Execute a query in the database isolate
  Future<List<Map<String, dynamic>>> query(
    String sql, [
    List<dynamic>? parameters,
  ]) => _runInOrder(() async {
    if (_isolateSendPort == null) {
      throw StateError(
        'Database not initialized. Call DatabaseConnection.initialize() first.',
      );
    }

    final responsePort = ReceivePort();
    final request = DatabaseRequest(
      type: DatabaseRequestType.query,
      sql: sql,
      parameters: parameters,
      responsePort: responsePort.sendPort,
    );

    _isolateSendPort!.send(request);

    final response = await responsePort.first as DatabaseResponse;
    responsePort.close();

    if (response.error != null) {
      throw Exception('Database query failed: ${response.error}');
    }

    return response.result as List<Map<String, dynamic>>;
  });

  /// Execute an insert/update/delete statement
  Future<int> execute(
    String sql, [
    List<dynamic>? parameters,
  ]) => _runInOrder(() async {
    if (_isolateSendPort == null) {
      throw StateError(
        'Database not initialized. Call DatabaseConnection.initialize() first.',
      );
    }

    final responsePort = ReceivePort();
    final request = DatabaseRequest(
      type: DatabaseRequestType.execute,
      sql: sql,
      parameters: parameters,
      responsePort: responsePort.sendPort,
    );

    _isolateSendPort!.send(request);

    final response = await responsePort.first as DatabaseResponse;
    responsePort.close();

    if (response.error != null) {
      throw Exception('Database execute failed: ${response.error}');
    }

    return response.result as int;
  });

  /// Execute multiple statements in a transaction
  Future<void> transaction(List<String> statements) => _runInOrder(() async {
    if (_ownsTransaction) {
      for (final statement in statements) {
        await execute(statement);
      }
      return;
    }

    if (_isolateSendPort == null) {
      throw StateError(
        'Database not initialized. Call DatabaseConnection.initialize() first.',
      );
    }

    final responsePort = ReceivePort();
    final request = DatabaseRequest(
      type: DatabaseRequestType.transaction,
      statements: statements,
      responsePort: responsePort.sendPort,
    );

    _isolateSendPort!.send(request);

    final response = await responsePort.first as DatabaseResponse;
    responsePort.close();

    if (response.error != null) {
      throw Exception('Database transaction failed: ${response.error}');
    }
  });

  /// Execute a function within a transaction context
  ///
  /// Automatically commits on success and rolls back on error.
  /// Returns the result of the callback function.
  /// Nested calls from the same callback reuse the transaction.
  Future<T> withTransaction<T>(Future<T> Function() callback) => _runInOrder(
    () async {
      if (_ownsTransaction) return callback();

      final token = Object();
      _activeTransaction = token;
      try {
        return await runZoned(() async {
          await execute('BEGIN TRANSACTION');
          try {
            final result = await callback();
            await execute('COMMIT');
            return result;
          } catch (_) {
            try {
              await execute('ROLLBACK');
            } catch (rollbackError) {
              print('Warning: Failed to rollback transaction: $rollbackError');
            }
            rethrow;
          }
        }, zoneValues: {_transactionZone: token});
      } finally {
        _activeTransaction = null;
      }
    },
    exclusive: true,
  );

  Future<T> _runInOrder<T>(
    Future<T> Function() operation, {
    bool exclusive = false,
  }) async {
    if (_ownsTransaction) return operation();

    // The isolate already handles the order of individual SQL requests.
    final previous = _pendingOperation;
    if (previous == null && !exclusive) return operation();

    // Hold independent requests until the active transaction finishes.
    final finished = Completer<void>();
    _pendingOperation = finished.future;
    try {
      if (previous != null) await previous;
      return await operation();
    } finally {
      if (identical(_pendingOperation, finished.future)) {
        _pendingOperation = null;
      }
      finished.complete();
    }
  }

  /// Close the database connection and isolate
  Future<void> close() => _runInOrder(() async {
    // Ask isolate to dispose the SQLite database cleanly first
    if (_isolateSendPort != null) {
      final responsePort = ReceivePort();
      final request = DatabaseRequest(
        type: DatabaseRequestType.close,
        responsePort: responsePort.sendPort,
      );
      _isolateSendPort!.send(request);
      // Wait for ack or error, but don't hang forever
      await responsePort.first;
      responsePort.close();
      // Ignore content; proceed to kill isolate regardless
    }

    if (_isolate != null) {
      _isolate!.kill(priority: Isolate.immediate);
      _isolate = null;
    }

    _receivePort?.close();
    _receivePort = null;
    _isolateSendPort = null;
  });

  /// Reset the singleton instance (useful for testing)
  static void reset() {
    _instance?.close();
    _instance = null;
    _databasePath = null;
  }
}
