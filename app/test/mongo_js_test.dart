import 'package:db_client/drivers/driver.dart';
import 'package:db_client/drivers/document.dart';
import 'package:db_client/drivers/mongodb/js/js_interpreter.dart';
import 'package:db_client/drivers/mongodb/js/js_parser.dart';
import 'package:db_client/drivers/mongodb/mongo_js.dart';
import 'package:db_client/drivers/mongodb/mongo_shell.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mongo_dart/mongo_dart.dart' show ObjectId;

/// The value of the last expression statement of [source].
Future<Object?> run(String source) async {
  Object? last = jsUndefined;
  await JsInterpreter().run(
    parseJs(source),
    onValue: (_, value) => last = value,
  );
  return last;
}

/// Records commands and answers with canned replies.
class _FakeDriver implements DocumentDriver {
  _FakeDriver([this.reply]);

  final Map<String, dynamic> Function(String db, Map<String, dynamic> command)?
  reply;
  final commands = <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> runCommand(
    String database,
    Map<String, dynamic> command,
  ) async {
    commands.add((database, command));
    final answer = reply?.call(database, command) ?? _batch(const []);
    if (answer['ok'] == 0) {
      throw DriverException('${answer['errmsg']}', code: 'Fail');
    }
    return {'ok': 1, ...answer};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _batch(List<Map<String, dynamic>> docs, [int id = 0]) => {
  'cursor': {'id': id, 'ns': 'shop.users', 'firstBatch': docs},
};

/// Runs [script], returning what it showed as (statement, result) pairs.
Future<List<(String, MongoShellResult)>> _script(
  _FakeDriver driver,
  String script, {
  String database = 'shop',
}) async {
  final shown = <(String, MongoShellResult)>[];
  await runMongoScript(
    driver,
    database,
    script,
    onResult: (statement, result) => shown.add((statement, result)),
  );
  return shown;
}

void main() {
  group('interpreter', () {
    test('numbers, strings and operators', () async {
      expect(await run('1 + 2 * 3'), 7);
      expect(await run('7 / 2'), 3.5);
      expect(await run('6 / 2'), isA<int>());
      expect(await run('-7 % 3'), -1);
      expect(await run('2 ** 10'), 1024);
      expect(await run("'a' + 1 + 2"), 'a12');
      expect(await run("'5' * '2'"), 10);
      expect(await run('0.1 + 0.2 === 0.3'), false);
      expect(await run("1 == '1' && 1 !== '1' && null == undefined"), true);
      expect(await run('typeof undefinedName'), 'undefined');
      expect(await run('5 >>> 1 | 8'), 10);
      expect(await run('null ?? 4'), 4);
      expect(await run('0 || "x"'), 'x');
      expect(await run('`a ${1 + 1} b`'), 'a 2 b');
    });

    test('variables, functions and closures', () async {
      expect(
        await run('''
const add = (a, b = 10) => a + b
function twice(f, x) { return f(f(x)) }
let counter = (() => { let n = 0; return () => ++n })()
counter(); counter()
;[add(1), add(1, 2), twice(x => x * 3, 2), counter()]
'''),
        [11, 3, 18, 3],
      );
      expect(
        await run('function f() { return g() } function g() { return 1 } f()'),
        1,
      );
      expect(
        await run(
          'const f = function fact(n) { return n < 2 ? 1 : n * fact(n - 1) }; f(5)',
        ),
        120,
      );
      expect(await run('((...xs) => xs.length)(1, 2, 3)'), 3);
      expect(
        await run('const o = { n: 2, get() { return this.n } }; o.get()'),
        2,
      );
      expect(() => run('const x = 1; x = 2'), throwsA(isA<JsThrow>()));
    });

    test('objects, arrays and destructuring', () async {
      expect(
        await run('''
const { a, b: { c }, ...rest } = { a: 1, b: { c: 2 }, d: 3, e: 4 }
const [x, , y = 9, ...zs] = [1, 2, undefined, 4, 5]
;[a, c, rest, x, y, zs]
'''),
        [
          1,
          2,
          {'d': 3, 'e': 4},
          1,
          9,
          [4, 5],
        ],
      );
      expect(await run("const k = 'x'; ({ [k + 1]: 1, ...{ y: 2 } })"), {
        'x1': 1,
        'y': 2,
      });
      expect(await run('[3, 1, 2].sort()'), [1, 2, 3]);
      expect(await run('[10, 9, 1].sort((a, b) => a - b)'), [1, 9, 10]);
      expect(await run('[10, 9, 1].sort()'), [1, 10, 9]);
      expect(
        await run(
          '[1, 2, 3, 4].filter(n => n % 2).map(n => n * 10).reduce((s, n) => s + n, 0)',
        ),
        40,
      );
      expect(await run('Object.entries({ a: 1 }).map(([k, v]) => k + v)'), [
        'a1',
      ]);
      expect(await run('[[1, [2]], 3].flat(Infinity)'), [1, 2, 3]);
      expect(await run('const o = { a: { b: null } }; [o?.a?.b?.c, o.x?.y]'), [
        jsUndefined,
        jsUndefined,
      ]);
      expect(await run("'a-b-c'.split('-').join('+')"), 'a+b+c');
      expect(
        await run("'2026-11-26'.replace(/(\\d+)-(\\d+)/, '\$2/\$1')"),
        '11/2026-26',
      );
      expect(await run("'aXbX'.replace(/x/gi, m => m.toLowerCase())"), 'axbx');
      expect(await run("'7'.padStart(3, '0')"), '007');
      expect(await run('(1234.5678).toFixed(2)'), '1234.57');
      expect(
        await run("JSON.stringify({ a: [1, 'x', null], b: undefined })"),
        '{"a":[1,"x",null]}',
      );
      expect(await run("JSON.parse('{\"a\": [1, 2.5]}').a[1]"), 2.5);
    });

    test('control flow', () async {
      expect(
        await run('''
let out = []
for (let i = 0; i < 5; i++) { if (i === 1) continue; if (i === 4) break; out.push(i) }
for (const k in { x: 1, y: 2 }) out.push(k)
for (const v of [7, 8]) out.push(v)
let n = 0; while (n < 3) n++
do { n += 10 } while (false)
outer: for (const a of [1, 2]) { for (const b of [1, 2]) { if (b === 2) continue outer; out.push(a * 10 + b) } }
switch (n) { case 13: out.push('thirteen'); case 14: out.push('fall'); break; default: out.push('no') }
out
'''),
        [0, 2, 3, 'x', 'y', 7, 8, 11, 21, 'thirteen', 'fall'],
      );
      expect(
        await run('''
let log = []
function f() { try { throw new TypeError('bad') } catch (e) { log.push(e.name, e.message, e instanceof Error); return 1 } finally { log.push('finally') } }
f(); log
'''),
        ['TypeError', 'bad', true, 'finally'],
      );
      expect(
        await run(
          'const fs = []; for (let i = 0; i < 3; i++) fs.push(() => i); fs.map(f => f())',
        ),
        [0, 1, 2],
      );
    });

    test('dates', () async {
      expect(
        await run("new Date('2026-11-26T13:00:00Z').getTime()"),
        1795698000000,
      );
      expect(
        await run("new Date(Date.UTC(2026, 10, 26, 13)).toISOString()"),
        '2026-11-26T13:00:00.000Z',
      );
      expect(
        await run('''
const d = new Date('2026-01-31T00:00:00Z'); d.setUTCDate(d.getUTCDate() + 1); d.toISOString()
'''),
        '2026-02-01T00:00:00.000Z',
      );
      expect(await run('new Date(Date.now() - 1000) < new Date()'), true);
      expect(await run("new Date('nope').getTime()"), isNaN);
    });

    test('errors name their position', () async {
      try {
        await run('const a = 1\nconst b = a.x.y');
        fail('should throw');
      } on JsThrow catch (e) {
        final message = jsErrorMessage(e, 'const a = 1\nconst b = a.x.y');
        expect(
          message,
          startsWith('TypeError: Cannot read properties of undefined'),
        );
        expect(message, contains('line 2'));
      }
      expect(
        () => parseJs('const x = ;'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('line 1, column 11'),
          ),
        ),
      );
      expect(() => run('notAFunction()'), throwsA(isA<JsThrow>()));
    });

    test('statements without semicolons', () async {
      expect(
        await run('''
const a = 1
const b = [a,
  2]
const c = b
  .map(x => x + 1)
c
'''),
        [2, 3],
      );
      expect(await run('function f() {\n  return\n  1\n}\nf()'), jsUndefined);
    });
  });

  group('mongoJavaScriptToRun', () {
    test('plain mongosh statements need no JavaScript', () {
      const text = 'db.users.find({})\nshow collections';
      expect(mongoJavaScriptToRun(text, all: true, cursor: 0), isNull);
      expect(mongoJavaScriptToRun(text, all: false, cursor: 0), isNull);
    });

    test('a statement runs after the declarations above it', () {
      const text = '''
const FROM = ISODate('2026-01-01')
db.a.find({})
printjson(db.b.find({ at: { \$gte: FROM } }).toArray())
const LATER = 1
''';
      final cursor = text.indexOf('printjson');
      final program = mongoJavaScriptToRun(text, all: false, cursor: cursor)!;
      expect(program.split('\n'), hasLength(text.split('\n').length));
      expect(program, contains("const FROM = ISODate('2026-01-01')"));
      expect(program, contains('printjson(db.b.find'));
      expect(program, isNot(contains('db.a.find')));
      expect(program, isNot(contains('LATER')));
      // On the plain statement, the old path runs it.
      expect(
        mongoJavaScriptToRun(text, all: false, cursor: text.indexOf('db.a')),
        isNull,
      );
    });
  });

  group('runMongoScript', () {
    test('find chains, toArray reads every batch, results are shown', () async {
      final driver = _FakeDriver((db, command) {
        if (command.containsKey('getMore')) {
          return {
            'cursor': {
              'id': 0,
              'ns': 'shop.users',
              'nextBatch': [
                {'_id': 3},
              ],
            },
          };
        }
        return _batch([
          {'_id': 1, 'at': DateTime.utc(2026)},
          {'_id': 2},
        ], 42);
      });
      final shown = await _script(driver, '''
const docs = db.users.find({ age: { \$gt: 18 } }).sort({ _id: 1 }).toArray()
printjson(docs.map(d => ({ id: d._id, year: d.at ? d.at.getUTCFullYear() : null })))
print('total', docs.length)
''');
      final find = driver.commands.first.$2;
      expect(find['find'], 'users');
      expect(find['filter'], {
        'age': {r'$gt': 18},
      });
      expect(find['sort'], {'_id': 1});
      expect(find.containsKey('singleBatch'), isFalse);
      expect(driver.commands[1].$2['getMore'], 42);
      expect(shown, hasLength(2));
      expect(shown[0].$2.page.documents, [
        {'id': 1, 'year': 2026},
        {'id': 2, 'year': null},
        {'id': 3, 'year': null},
      ]);
      expect(shown[1].$2.text, 'total 3');
    });

    test('a cursor left as a value shows its first page', () async {
      final driver = _FakeDriver(
        (_, _) => _batch([
          {'_id': 1},
        ]),
      );
      final shown = await _script(driver, 'const q = {}\ndb.users.find(q)');
      expect(shown.single.$1, 'db.users.find(q)');
      expect(shown.single.$2.page.documents, [
        {'_id': 1},
      ]);
      expect(driver.commands.single.$2['singleBatch'], true);
    });

    test('use and getSiblingDB pick the database', () async {
      final driver = _FakeDriver((_, _) => {'n': 5, ..._batch(const [])});
      final shown = <MongoShellResult>[];
      final ended = await runMongoScript(driver, 'shop', '''
const other = db.getSiblingDB('crm')
other.leads.countDocuments({})
use archive
db.orders.estimatedDocumentCount()
''', onResult: (_, r) => shown.add(r));
      expect([for (final (db, _) in driver.commands) db], ['crm', 'archive']);
      expect(ended, 'archive');
      expect(shown.map((r) => r.text ?? r.summary), [
        '0',
        'switched to db archive',
        '5',
      ]);
    });

    test(
      'server errors can be caught; uncaught ones stop the script',
      () async {
        final driver = _FakeDriver(
          (_, command) => command.containsKey('insert')
              ? {'ok': 0, 'errmsg': 'not allowed'}
              : _batch(const []),
        );
        final shown = await _script(driver, '''
try { db.a.insertOne({ x: 1 }) } catch (e) { print(e.name + ': ' + e.message) }
''');
        expect(shown.single.$2.text, 'MongoServerError: not allowed');

        await expectLater(
          _script(driver, 'const n = 1\ndb.a.insertOne({ n })\nprint("never")'),
          throwsA(
            isA<MongoScriptError>()
                .having(
                  (e) => e.statement,
                  'statement',
                  'db.a.insertOne({ n })',
                )
                .having((e) => e.error, 'error', isA<DriverException>()),
          ),
        );
        await expectLater(
          _script(driver, 'const n = 1\nn.x.y'),
          throwsA(
            isA<MongoScriptError>().having(
              (e) => '${e.error}',
              'error',
              allOf(contains('TypeError'), contains('line 2')),
            ),
          ),
        );
      },
    );

    test('BSON helpers reach the server as BSON types', () async {
      final driver = _FakeDriver((_, _) => _batch(const []));
      await _script(driver, '''
db.a.find({
  id: ObjectId('64b7f0c2a1b2c3d4e5f60718'),
  n: NumberLong('9007199254740993'),
  at: ISODate('2026-11-26T13:00:00'),
  re: /ab+c/i,
  big: 2 ** 40,
  half: 1 / 2,
}).toArray()
''');
      final filter = driver.commands.single.$2['filter'] as Map;
      expect(filter['id'], isA<ObjectId>());
      expect(filter['n'], Int64.parseInt('9007199254740993'));
      expect(filter['at'], DateTime.utc(2026, 11, 26, 13));
      expect((filter['re'] as RegExp).isCaseSensitive, isFalse);
      expect(filter['big'], 1099511627776);
      expect(filter['half'], 0.5);
    });

    test('the campaign performance script runs unchanged', () async {
      final driver = _FakeDriver((db, command) {
        if (command['aggregate'] == 'campaign_scheduler_failure') {
          return _batch([
            {'campaign_id': 'c1', 'offset_hours': 0.0},
          ]);
        }
        return _batch([
          {'period': '1_BEFORE_POLAR', 'type': 'PUSH', 'runs': 3},
        ]);
      });
      final shown = await _script(driver, _campaignScript);
      // C0 to C4: one printjson each.
      expect(shown, hasLength(5));
      expect(
        [for (final (db, _) in driver.commands) db],
        [
          'db_bumblebee_service_campaign_processor_prd',
          'db_bumblebee_service_campaign_prd',
          'db_bumblebee_service_campaign_prd',
          'db_bumblebee_service_campaign_prd',
          'db_bumblebee_service_campaign_processor_prd',
        ],
      );
      // C1: constants and helpers resolved into the pipeline.
      final c1 = driver.commands[1].$2;
      final pipeline = c1['pipeline'] as List;
      expect(pipeline.first, {
        r'$match': {
          'execution_statuses.start_time': {
            r'$gte': DateTime.utc(2026, 10, 27, 13),
          },
        },
      });
      final period =
          ((pipeline[4] as Map)[r'$addFields'] as Map)['period'] as Map;
      expect((period[r'$cond'] as List)[1], '1_BEFORE_POLAR');
      final stuck = (pipeline[7] as Map)[r'$group']['stuck'] as Map;
      final stuckBefore =
          (((stuck[r'$sum'] as Map)[r'$cond'] as List)[0]
              as Map)[r'$and'][1][r'$lt'][1];
      expect(stuckBefore, isA<DateTime>());
      // The whole cursor was read: no page limit appended.
      expect(pipeline.last, isNot(contains(r'$limit')));
      // C4: Math.floor(FROM.getTime() / 1000).
      final c4 = driver.commands[4].$2['pipeline'] as List;
      expect(c4.first, {
        r'$match': {
          'failure_detail.unix_timestamp': {r'$gte': 1793106000},
        },
      });
      expect(shown.first.$2.page.documents, [
        {'campaign_id': 'c1', 'offset_hours': 0.0},
      ]);
    });
  });
}

const _campaignScript = r'''
// =====================================================================================
// Campaign performance: Polar (before the 11-26 release) vs ClickHouse (after)
// =====================================================================================

const CAMPAIGN_DB  = db.getSiblingDB("db_bumblebee_service_campaign_prd");
const PROCESSOR_DB = db.getSiblingDB("db_bumblebee_service_campaign_processor_prd");

const CUT_START    = ISODate("2026-11-26T13:00:00Z"); // 20:00 Jakarta
const CUT_END      = ISODate("2026-11-26T20:00:00Z"); // 03:00 Jakarta
const FROM         = ISODate("2026-10-27T13:00:00Z"); // 30 days before the release
const STUCK_BEFORE = new Date(Date.now() - 3600 * 1000); // no end_time after 1 h = stuck

const periodOf = (field) => ({
  $cond: [{ $lt: [field, CUT_START] }, "1_BEFORE_POLAR",
    { $cond: [{ $gte: [field, CUT_END] }, "2_AFTER_CLICKHOUSE", "RELEASE_WINDOW"] }]
});
const pct = (a, b) => ({ $cond: [{ $gt: [b, 0] }, { $round: [{ $multiply: [100, { $divide: [a, b] }] }, 2] }, null] });
const pctl = (arr, p) => ({ $round: [{ $arrayElemAt: [arr, { $floor: { $multiply: [{ $size: arr }, p] } }] }, 2] });


// C0. Time-zone sanity check (run first) ----------------------------------------------
printjson(PROCESSOR_DB.campaign_scheduler_failure.aggregate([
  { $match: { "failure_detail.unix_timestamp": { $gt: 0 } } },
  { $sort: { "failure_detail.unix_timestamp": -1 } }, { $limit: 5 },
  { $project: { _id: 0, campaign_id: 1,
      stored: "$failure_detail.human_readable_timestamp",
      true_utc: { $toDate: { $multiply: ["$failure_detail.unix_timestamp", 1000] } },
      offset_hours: { $round: [{ $divide: [{ $subtract: ["$failure_detail.human_readable_timestamp",
          { $toDate: { $multiply: ["$failure_detail.unix_timestamp", 1000] } }] }, 3600000] }, 1] } } }
]).toArray());


// C1. Run speed + runs that never ended, per period and channel ------------------------
printjson(CAMPAIGN_DB.campaign.aggregate([
  { $match: { "execution_statuses.start_time": { $gte: FROM } } },
  { $unwind: "$execution_statuses" },
  { $project: { type: 1, start: "$execution_statuses.start_time", end: "$execution_statuses.end_time" } },
  { $match: { start: { $gte: FROM } } },
  { $addFields: {
      period: periodOf("$start"),
      run_s: { $cond: [{ $eq: [{ $ifNull: ["$end", null] }, null] }, null,
                       { $divide: [{ $subtract: ["$end", "$start"] }, 1000] }] } } },
  { $match: { period: { $ne: "RELEASE_WINDOW" } } },
  { $sort: { run_s: 1 } },
  { $group: { _id: { period: "$period", type: "$type" },
      runs:      { $sum: 1 },
      ended:     { $sum: { $cond: [{ $eq: ["$run_s", null] }, 0, 1] } },
      stuck:     { $sum: { $cond: [{ $and: [{ $eq: ["$run_s", null] }, { $lt: ["$start", STUCK_BEFORE] }] }, 1, 0] } },
      in_flight: { $sum: { $cond: [{ $and: [{ $eq: ["$run_s", null] }, { $gte: ["$start", STUCK_BEFORE] }] }, 1, 0] } },
      run_avg_s: { $avg: "$run_s" },
      run_max_s: { $max: "$run_s" },
      all:       { $push: "$run_s" } } },
  { $addFields: { done: { $filter: { input: "$all", cond: { $ne: ["$$this", null] } } } } },
  { $project: { _id: 0, period: "$_id.period", type: "$_id.type", runs: 1, ended: 1, stuck: 1, in_flight: 1,
      ended_pct: pct("$ended", "$runs"),
      stuck_pct: pct("$stuck", "$runs"),
      run_avg_s: { $round: ["$run_avg_s", 2] },
      run_p50_s: pctl("$done", 0.5),
      run_p90_s: pctl("$done", 0.9),
      run_p95_s: pctl("$done", 0.95),
      run_max_s: { $round: ["$run_max_s", 2] } } },
  { $sort: { type: 1, period: 1 } }
]).toArray());


// C2. Campaign outcome %: final status of campaigns whose latest run is in the period --
printjson(CAMPAIGN_DB.campaign.aggregate([
  { $match: { "execution_statuses.start_time": { $gte: FROM } } },
  { $project: { type: 1,
      status: { $arrayElemAt: ["$statuses.status", -1] },
      last_start: { $arrayElemAt: ["$execution_statuses.start_time", -1] } } },
  { $addFields: { period: periodOf("$last_start") } },
  { $match: { period: { $ne: "RELEASE_WINDOW" }, last_start: { $gte: FROM } } },
  { $group: { _id: { period: "$period", type: "$type" },
      campaigns:  { $sum: 1 },
      finished:   { $sum: { $cond: [{ $in: ["$status", ["FINISH", "DONE"]] }, 1, 0] } },
      failed:     { $sum: { $cond: [{ $eq: ["$status", "FAILED"] }, 1, 0] } },
      unfinished: { $sum: { $cond: [{ $eq: ["$status", "UNFINISHED"] }, 1, 0] } },
      stopped:    { $sum: { $cond: [{ $in: ["$status", ["STOPPED", "CANCELED"]] }, 1, 0] } },
      still_open: { $sum: { $cond: [{ $in: ["$status", ["ACTIVE", "SCHEDULED", "PUBLISHED", "PREPARING", "PAUSE"]] }, 1, 0] } } } },
  { $project: { _id: 0, period: "$_id.period", type: "$_id.type",
      campaigns: 1, finished: 1, failed: 1, unfinished: 1, stopped: 1, still_open: 1,
      success_pct: pct("$finished", "$campaigns"),
      failed_pct:  pct({ $add: ["$failed", "$unfinished"] }, "$campaigns") } },
  { $sort: { type: 1, period: 1 } }
]).toArray());


// C3. Failed / unfinished / stuck campaigns after the release, with details -----------
printjson(CAMPAIGN_DB.campaign.aggregate([
  { $match: { "execution_statuses.start_time": { $gte: CUT_END } } },
  { $project: { name: 1, type: 1, tenant_id: 1, segment_id: 1, last_activity: 1,
      reachable: "$info.reachable", processed: "$info.processed",
      status: { $arrayElemAt: ["$statuses.status", -1] },
      last_run: { $arrayElemAt: ["$execution_statuses", -1] } } },
  { $match: { $or: [
      { status: { $in: ["FAILED", "UNFINISHED"] } },
      { "last_run.end_time": null, "last_run.start_time": { $lt: STUCK_BEFORE } } ] } },
  { $project: { name: 1, type: 1, tenant_id: 1, segment_id: 1, status: 1, last_activity: 1, reachable: 1, processed: 1,
      task_id: "$last_run.task_id",
      start_jkt: { $dateToString: { date: "$last_run.start_time", timezone: "Asia/Jakarta", format: "%Y-%m-%d %H:%M:%S" } },
      end_jkt:   { $dateToString: { date: "$last_run.end_time",   timezone: "Asia/Jakarta", format: "%Y-%m-%d %H:%M:%S" } },
      run_s: { $round: [{ $divide: [{ $subtract: ["$last_run.end_time", "$last_run.start_time"] }, 1000] }, 2] } } },
  { $sort: { start_jkt: -1 } }
]).toArray());


// C4. Processor failure reasons (one doc per campaign: the latest failure) ------------
printjson(PROCESSOR_DB.campaign_scheduler_failure.aggregate([
  { $match: { "failure_detail.unix_timestamp": { $gte: Math.floor(FROM.getTime() / 1000) } } },
  { $addFields: { at: { $toDate: { $multiply: ["$failure_detail.unix_timestamp", 1000] } } } },
  { $addFields: { period: periodOf("$at") } },
  { $group: { _id: { period: "$period", error: { $substrCP: [{ $ifNull: ["$failure_detail.error_message", "(none)"] }, 0, 200] } },
      campaigns: { $sum: 1 }, last_seen: { $max: "$at" }, sample_campaign: { $first: "$campaign_id" } } },
  { $project: { _id: 0, period: "$_id.period", error: "$_id.error", campaigns: 1, sample_campaign: 1,
      last_seen_jkt: { $dateToString: { date: "$last_seen", timezone: "Asia/Jakarta", format: "%Y-%m-%d %H:%M" } } } },
  { $sort: { period: 1, campaigns: -1 } }
]).toArray());
''';
