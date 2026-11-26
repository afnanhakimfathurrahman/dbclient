/// Turns a plain-language request into mongosh-style statements for the
/// MongoDB editor, grounded in the database's collections. Only metadata
/// (collection and sampled field names) is sent, never documents.
library;

import 'ai_client.dart';
import 'sql_assistant.dart';

/// Collections and their field names the assistant describes to the model.
abstract class MongoSchemaSource {
  Future<List<String>> collections();
  Future<List<String>> fields(String collection);
}

class MongoRequest {
  const MongoRequest({
    required this.instruction,
    required this.database,
    this.currentQuery,
    this.lastError,
  });

  /// What the user asked for.
  final String instruction;

  /// The database statements run in.
  final String database;

  /// The statement in the editor, to modify or explain.
  final String? currentQuery;

  /// The error from the last run, to fix.
  final String? lastError;
}

class MongoAssistant {
  MongoAssistant(this.client, this.source);

  final AiClient client;
  final MongoSchemaSource source;

  /// Collections listed by name at most.
  static const maxCollections = 300;

  /// Collections described with their fields at most; mentioned ones first.
  static const maxDetailedCollections = 40;

  /// [history] holds earlier turns of the conversation, oldest first.
  Future<SqlSuggestion> suggest(
    MongoRequest request, {
    List<AiTurn> history = const [],
  }) async {
    final schema = await describeSchema(source, request);
    final reply = await client.complete(
      system: systemPrompt,
      user: userPrompt(request, schema),
      history: history,
    );
    return SqlAssistant.parseReply(reply);
  }

  static const systemPrompt = '''
You are an expert MongoDB assistant inside a database client whose editor runs mongosh-style statements.
Write statements that do what the user asks, using only these forms:
- db.<collection>.find(filter, projection) with .sort(), .skip(), .limit(), .projection(), .count(); findOne, countDocuments, estimatedDocumentCount, distinct
- db.<collection>.aggregate([pipeline])
- insertOne, insertMany, updateOne, updateMany, replaceOne, deleteOne, deleteMany, findOneAndUpdate/Replace/Delete
- getIndexes, createIndex, dropIndex, drop; db.runCommand({...}); show collections; use <db>
Write values in mongosh syntax: ObjectId('…'), ISODate('…'), Long('…'), /regex/flags. No JavaScript variables, functions or loops. Use db.getCollection('name') for names that are not valid identifiers.
- Use only the collections and fields provided. If the request cannot be answered with them, say so in a // comment instead of guessing names.
- Prefer reads. Only write statements that change data or structure when the user explicitly asks for it.
- For a large or unbounded result, add a sensible .limit() unless the user asks for all documents.
Reply with the statements in a single ```javascript code block, then at most two short sentences explaining them.''';

  static String userPrompt(MongoRequest request, String schema) {
    final buffer = StringBuffer()
      ..writeln('Database: ${request.database}')
      ..writeln('Collections (with sampled field names):')
      ..writeln(schema.isEmpty ? '(no collections found)' : schema);
    final current = request.currentQuery?.trim() ?? '';
    if (current.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('Current statement in the editor:')
        ..writeln('```javascript')
        ..writeln(current)
        ..writeln('```');
    }
    final error = request.lastError?.trim() ?? '';
    if (error.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('Running it failed with this error:')
        ..writeln(error);
    }
    buffer
      ..writeln()
      ..writeln('Request: ${request.instruction.trim()}');
    return buffer.toString();
  }

  /// One line per collection with its fields for the most relevant ones,
  /// names only for the rest.
  static Future<String> describeSchema(
    MongoSchemaSource source,
    MongoRequest request,
  ) async {
    final hint = '${request.instruction} ${request.currentQuery ?? ''}'
        .toLowerCase();
    bool mentioned(String name) {
      final lower = name.toLowerCase();
      final stem = lower.endsWith('s')
          ? lower.substring(0, lower.length - 1)
          : lower;
      return (lower.length > 1 && hint.contains(lower)) ||
          (stem.length > 1 && hint.contains(stem));
    }

    final collections = (await source.collections())
        .where((c) => !c.startsWith('system.'))
        .take(maxCollections)
        .toList();
    if (collections.isEmpty) return '';

    final detailed =
        ([...collections]..sort(
              (a, b) => (mentioned(a) ? 0 : 1).compareTo(mentioned(b) ? 0 : 1),
            ))
            .take(maxDetailedCollections)
            .toList();

    final fields = <String, List<String>>{};
    // A few at a time: each samples documents over one connection.
    for (var i = 0; i < detailed.length; i += 4) {
      final batch = detailed.skip(i).take(4).toList();
      final results = await Future.wait([
        for (final c in batch)
          source.fields(c).catchError((Object _) => const <String>[]),
      ]);
      for (var j = 0; j < batch.length; j++) {
        fields[batch[j]] = results[j];
      }
    }

    final buffer = StringBuffer();
    final others = <String>[];
    for (final c in collections) {
      final names = fields[c];
      if (names == null) {
        others.add(c);
      } else {
        buffer.writeln('$c { ${names.join(', ')} }');
      }
    }
    if (others.isNotEmpty) {
      buffer.writeln(
        'Other collections (fields not shown): ${others.join(', ')}',
      );
    }
    return buffer.toString().trimRight();
  }
}
