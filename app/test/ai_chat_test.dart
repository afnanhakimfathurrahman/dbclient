import 'package:db_client/ai/ai_chat.dart';
import 'package:db_client/ai/sql_assistant.dart';
import 'package:flutter_test/flutter_test.dart';

AiExchange _exchange(int i) => AiExchange(
  request: 'request $i',
  suggestion: SqlSuggestion(sql: 'SELECT $i', explanation: 'Explains $i.'),
);

void main() {
  test('keeps only the latest exchanges', () {
    final chat = AiChat();
    for (var i = 1; i <= AiChat.maxExchanges + 2; i++) {
      chat.add(_exchange(i));
    }
    expect(chat.exchanges.length, AiChat.maxExchanges);
    expect(chat.exchanges.first.request, 'request 3');
    expect(chat.exchanges.last.request, 'request ${AiChat.maxExchanges + 2}');
  });

  test('history replays requests and answers as code blocks', () {
    final chat = AiChat()..add(_exchange(1));
    expect(chat.history('sql'), [
      (
        user: 'Request: request 1',
        assistant: '```sql\nSELECT 1\n```\nExplains 1.',
      ),
    ]);
  });

  test('clear empties the chat', () {
    final chat = AiChat()..add(_exchange(1));
    chat.clear();
    expect(chat.isEmpty, isTrue);
    expect(chat.history('sql'), isEmpty);
  });
}
