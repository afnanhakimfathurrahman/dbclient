/// An editor tab's Ask AI conversation, so follow-ups ("only last month")
/// can refine the previous answer. Kept in memory only: it goes when the
/// tab is closed or the app quits.
library;

import 'ai_client.dart';
import 'sql_assistant.dart';

/// A request and the query the model suggested for it.
class AiExchange {
  const AiExchange({required this.request, required this.suggestion});

  final String request;
  final SqlSuggestion suggestion;
}

class AiChat {
  /// Exchanges kept, and sent with a new request, at most.
  static const maxExchanges = 10;

  final _exchanges = <AiExchange>[];

  List<AiExchange> get exchanges => List.unmodifiable(_exchanges);
  bool get isEmpty => _exchanges.isEmpty;

  void add(AiExchange exchange) {
    _exchanges.add(exchange);
    if (_exchanges.length > maxExchanges) _exchanges.removeAt(0);
  }

  void clear() => _exchanges.clear();

  /// Earlier turns for the model: each request with the reply it got, in
  /// the reply format the assistants ask for.
  List<AiTurn> history(String codeLanguage) => [
    for (final e in _exchanges)
      (
        user: 'Request: ${e.request}',
        assistant: [
          '```$codeLanguage\n${e.suggestion.sql}\n```',
          if (e.suggestion.explanation.isNotEmpty) e.suggestion.explanation,
        ].join('\n'),
      ),
  ];
}
