import 'package:db_client/drivers/mongodb/mongo_formatter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('expands documents and keeps plain arrays on one line', () {
    expect(
      formatMongoShell(
        'db.users.find({name:"x",age:{\$gt:5},tags:["a","b"],e:{},l:[]})'
        '.sort({age:-1})',
      ),
      'db.users.find({\n'
      '  name: "x",\n'
      '  age: {\n'
      '    \$gt: 5\n'
      '  },\n'
      '  tags: ["a", "b"],\n'
      '  e: {},\n'
      '  l: []\n'
      '}).sort({\n'
      '  age: -1\n'
      '})',
    );
  });

  test('keeps strings, regexes and helper calls intact', () {
    expect(
      formatMongoShell(
        'db.c.find({s:"a, {b}: c", r:/^a,{2}/i, _id:ObjectId("x"), '
        'd:new Date("2020")})',
      ),
      'db.c.find({\n'
      '  s: "a, {b}: c",\n'
      '  r: /^a,{2}/i,\n'
      '  _id: ObjectId("x"),\n'
      '  d: new Date("2020")\n'
      '})',
    );
  });

  test('expands pipelines and leaves code between statements alone', () {
    expect(
      formatMongoShell('db.o.aggregate([{\$match:{a:1}}])\n\ndb.o.count()'),
      'db.o.aggregate([\n'
      '  {\n'
      '    \$match: {\n'
      '      a: 1\n'
      '    }\n'
      '  }\n'
      '])\n'
      '\n'
      'db.o.count()',
    );
  });

  test('keeps line comments on their own line', () {
    expect(
      formatMongoShell('db.c.find({a: 1, // first\n b: 2})'),
      'db.c.find({\n'
      '  a: 1, // first\n'
      '  b: 2\n'
      '})',
    );
  });

  test('keeps code blocks and statements on separate lines as written', () {
    const code =
        'for (const d of docs) {\n'
        '  db.x.insertOne(d)\n'
        '  print(d)\n'
        '}\n'
        'const x = 1\n'
        'const y = 2';
    expect(formatMongoShell(code), code);
  });

  test('indents documents from the line they start on', () {
    expect(
      formatMongoShell('for (const d of docs) {\n  db.x.find({a:1})\n}'),
      'for (const d of docs) {\n'
      '  db.x.find({\n'
      '    a: 1\n'
      '  })\n'
      '}',
    );
  });

  test('keeps spaces between operators', () {
    expect(
      formatMongoShell(r'db.c.find({a: {$expr: b - -c}, d: x + +y})'),
      'db.c.find({\n'
      '  a: {\n'
      r'    $expr: b - -c'
      '\n'
      '  },\n'
      '  d: x + +y\n'
      '})',
    );
  });
}
