/// Syntax tree of the JavaScript subset the MongoDB editor runs (see
/// [parseJs] in js_parser.dart). Every node knows where it is in the source,
/// for error messages and result labels.
library;

sealed class JsNode {
  JsNode(this.start, this.end);

  /// Offsets in the source.
  final int start;
  int end;
}

// ---------------------------------------------------------------------------
// Expressions

sealed class JsExpr extends JsNode {
  JsExpr(super.start, super.end);
}

/// A number, string, boolean or null.
class JsLiteral extends JsExpr {
  JsLiteral(this.value, super.start, super.end);

  final Object? value;
}

/// `` `a ${b} c` ``: [quasis] has one more part than [expressions].
class JsTemplate extends JsExpr {
  JsTemplate(this.quasis, this.expressions, super.start, super.end);

  final List<String> quasis;
  final List<JsExpr> expressions;
}

class JsRegexLiteral extends JsExpr {
  JsRegexLiteral(this.pattern, this.flags, super.start, super.end);

  final String pattern;
  final String flags;
}

class JsIdentifier extends JsExpr {
  JsIdentifier(this.name, super.start, super.end);

  final String name;
}

class JsThis extends JsExpr {
  JsThis(super.start, super.end);
}

/// `[a, , ...b]`: holes are null.
class JsArrayLiteral extends JsExpr {
  JsArrayLiteral(this.elements, super.start, super.end);

  final List<JsExpr?> elements;
}

class JsProperty {
  JsProperty({this.key, this.computed, this.value, this.spread = false});

  /// A plain key; null when [computed] or [spread].
  final String? key;

  /// `[expr]: value`.
  final JsExpr? computed;

  /// The value, or for [spread] the object spread in.
  final JsExpr? value;

  final bool spread;
}

class JsObjectLiteral extends JsExpr {
  JsObjectLiteral(this.properties, super.start, super.end);

  final List<JsProperty> properties;
}

/// A function or arrow function.
class JsFunction extends JsExpr {
  JsFunction({
    required this.name,
    required this.params,
    required this.body,
    required this.arrow,
    required int start,
    required int end,
  }) : super(start, end);

  final String? name;
  final List<JsPattern> params;

  /// A [JsBlock], or for `x => expr` the expression.
  final JsNode body;
  final bool arrow;
}

/// `!x`, `-x`, `typeof x`, `void x`, `delete o.x`…
class JsUnary extends JsExpr {
  JsUnary(this.operator, this.argument, super.start, super.end);

  final String operator;
  final JsExpr argument;
}

/// `++x`, `x--`.
class JsUpdate extends JsExpr {
  JsUpdate(this.operator, this.prefix, this.argument, super.start, super.end);

  final String operator;
  final bool prefix;
  final JsExpr argument;
}

/// Arithmetic, comparison and bitwise operators.
class JsBinary extends JsExpr {
  JsBinary(this.operator, this.left, this.right, super.start, super.end);

  final String operator;
  final JsExpr left;
  final JsExpr right;
}

/// `&&`, `||`, `??`: the right side runs only when needed.
class JsLogical extends JsExpr {
  JsLogical(this.operator, this.left, this.right, super.start, super.end);

  final String operator;
  final JsExpr left;
  final JsExpr right;
}

/// `a = b`, `a += b`… [target] is a pattern for plain `=`.
class JsAssign extends JsExpr {
  JsAssign(this.operator, this.target, this.value, super.start, super.end);

  final String operator;
  final JsPattern target;
  final JsExpr value;
}

class JsConditional extends JsExpr {
  JsConditional(this.test, this.then, this.otherwise, super.start, super.end);

  final JsExpr test;
  final JsExpr then;
  final JsExpr otherwise;
}

class JsCall extends JsExpr {
  JsCall(this.callee, this.arguments, this.optional, super.start, super.end);

  final JsExpr callee;
  final List<JsExpr> arguments;

  /// `f?.()`.
  final bool optional;
}

class JsNew extends JsExpr {
  JsNew(this.callee, this.arguments, super.start, super.end);

  final JsExpr callee;
  final List<JsExpr> arguments;
}

/// `o.name`, `o[expr]`, `o?.name`.
class JsMember extends JsExpr {
  JsMember(
    this.object,
    this.property,
    this.computed,
    this.optional,
    super.start,
    super.end,
  );

  final JsExpr object;

  /// The name for `o.name`, an expression for `o[expr]`.
  final Object property;
  final bool computed;
  final bool optional;
}

/// A member/call chain containing `?.`: a nullish link ends it with
/// undefined.
class JsOptionalChain extends JsExpr {
  JsOptionalChain(this.expression, super.start, super.end);

  final JsExpr expression;
}

class JsSequence extends JsExpr {
  JsSequence(this.expressions, super.start, super.end);

  final List<JsExpr> expressions;
}

/// `...x` in arrays and calls.
class JsSpread extends JsExpr {
  JsSpread(this.argument, super.start, super.end);

  final JsExpr argument;
}

/// `await x`: calls already wait, so this only evaluates [argument].
class JsAwait extends JsExpr {
  JsAwait(this.argument, super.start, super.end);

  final JsExpr argument;
}

// ---------------------------------------------------------------------------
// Patterns (declarations, parameters, assignment targets)

sealed class JsPattern {
  const JsPattern();
}

class JsNamePattern extends JsPattern {
  const JsNamePattern(this.name);

  final String name;
}

/// An assignment target that is a member: `o.x = 1`.
class JsMemberPattern extends JsPattern {
  const JsMemberPattern(this.member);

  final JsMember member;
}

class JsObjectPatternProperty {
  const JsObjectPatternProperty(this.key, this.computed, this.value);

  final String? key;
  final JsExpr? computed;
  final JsPattern value;
}

class JsObjectPattern extends JsPattern {
  const JsObjectPattern(this.properties, this.rest);

  final List<JsObjectPatternProperty> properties;
  final JsPattern? rest;
}

class JsArrayPattern extends JsPattern {
  const JsArrayPattern(this.elements, this.rest);

  /// Holes are null.
  final List<JsPattern?> elements;
  final JsPattern? rest;
}

/// `x = default`.
class JsDefaultPattern extends JsPattern {
  const JsDefaultPattern(this.target, this.value);

  final JsPattern target;
  final JsExpr value;
}

/// `...rest` as the last parameter.
class JsRestPattern extends JsPattern {
  const JsRestPattern(this.target);

  final JsPattern target;
}

// ---------------------------------------------------------------------------
// Statements

sealed class JsStatement extends JsNode {
  JsStatement(super.start, super.end);
}

class JsExpressionStatement extends JsStatement {
  JsExpressionStatement(this.expression, super.start, super.end);

  final JsExpr expression;
}

class JsDeclarator {
  const JsDeclarator(this.target, this.init);

  final JsPattern target;
  final JsExpr? init;
}

/// `var`, `let` or `const`.
class JsVariableDeclaration extends JsStatement {
  JsVariableDeclaration(this.kind, this.declarations, super.start, super.end);

  final String kind;
  final List<JsDeclarator> declarations;
}

class JsFunctionDeclaration extends JsStatement {
  JsFunctionDeclaration(this.function, super.start, super.end);

  final JsFunction function;
}

class JsBlock extends JsStatement {
  JsBlock(this.body, super.start, super.end);

  final List<JsStatement> body;
}

class JsEmpty extends JsStatement {
  JsEmpty(super.start, super.end);
}

class JsIf extends JsStatement {
  JsIf(this.test, this.then, this.otherwise, super.start, super.end);

  final JsExpr test;
  final JsStatement then;
  final JsStatement? otherwise;
}

class JsFor extends JsStatement {
  JsFor(this.init, this.test, this.update, this.body, super.start, super.end);

  /// A [JsVariableDeclaration], a [JsExpressionStatement] or null.
  final JsStatement? init;
  final JsExpr? test;
  final JsExpr? update;
  final JsStatement body;
}

/// `for (const x of xs)` and `for (const k in o)`.
class JsForEach extends JsStatement {
  JsForEach({
    required this.of,
    required this.kind,
    required this.target,
    required this.iterable,
    required this.body,
    required int start,
    required int end,
  }) : super(start, end);

  final bool of;

  /// var/let/const, or null for an existing variable.
  final String? kind;
  final JsPattern target;
  final JsExpr iterable;
  final JsStatement body;
}

class JsWhile extends JsStatement {
  JsWhile(this.test, this.body, super.start, super.end);

  final JsExpr test;
  final JsStatement body;
}

class JsDoWhile extends JsStatement {
  JsDoWhile(this.body, this.test, super.start, super.end);

  final JsStatement body;
  final JsExpr test;
}

class JsBreak extends JsStatement {
  JsBreak(this.label, super.start, super.end);

  final String? label;
}

class JsContinue extends JsStatement {
  JsContinue(this.label, super.start, super.end);

  final String? label;
}

class JsReturn extends JsStatement {
  JsReturn(this.argument, super.start, super.end);

  final JsExpr? argument;
}

class JsThrowStatement extends JsStatement {
  JsThrowStatement(this.argument, super.start, super.end);

  final JsExpr argument;
}

class JsTry extends JsStatement {
  JsTry({
    required this.block,
    required this.param,
    required this.handler,
    required this.finalizer,
    required int start,
    required int end,
  }) : super(start, end);

  final JsBlock block;
  final JsPattern? param;
  final JsBlock? handler;
  final JsBlock? finalizer;
}

class JsSwitchCase {
  const JsSwitchCase(this.test, this.body);

  /// Null for `default:`.
  final JsExpr? test;
  final List<JsStatement> body;
}

class JsSwitch extends JsStatement {
  JsSwitch(this.discriminant, this.cases, super.start, super.end);

  final JsExpr discriminant;
  final List<JsSwitchCase> cases;
}

/// `label: statement`, for `break label` / `continue label`.
class JsLabeled extends JsStatement {
  JsLabeled(this.label, this.body, super.start, super.end);

  final String label;
  final JsStatement body;
}

/// A parsed script.
class JsProgram {
  const JsProgram(this.source, this.body);

  final String source;
  final List<JsStatement> body;
}
