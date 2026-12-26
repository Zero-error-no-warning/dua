module dua.ast;

import dua.value : Value;
import dua.scope_layout : ScopeLayout, VariableSlots;

final class Program
{
    Statement[] statements;
    bool hasInstanceDeclarations;
    // 空のinstanceブロックを平坦化した後も、拒否位置を保持します。
    Statement firstInstanceDeclaration;

    this(Statement[] statements)
    {
        this.statements = statements;
    }
}

final class TableEntry
{
    string key;
    Expression keyExpression;
    Expression value;
    bool isArrayEntry;
    bool isSpread;

    this(string key, Expression keyExpression, Expression value, bool isArrayEntry = false)
    {
        this.key = key;
        this.keyExpression = keyExpression;
        this.value = value;
        this.isArrayEntry = isArrayEntry;
    }
}

final class SwitchCase
{
    package(dua) ScopeLayout scopeLayout;
    bool isDefault;
    Expression pattern;
    Statement[] body;

    this(bool isDefault, Expression pattern, Statement[] body)
    {
        this.isDefault = isDefault;
        this.pattern = pattern;
        this.body = body;
    }
}

/// Common source information shared by every syntax node.  New expression
/// forms can derive from this node contract without adding more generic
/// location fields to each AST container.
abstract class AstNode
{
    size_t line;
    size_t column;
}

final class Statement : AstNode
{
    package(dua) ScopeLayout scopeLayout;
    enum Kind
    {
        variableDecl,
        assign,
        expression,
        return_,
        functionDecl,
        block,
        if_,
        while_,
        for_,
        foreach_,
        switch_,
        break_,
        continue_,
        yield_,
        alias_,
        tableDecl,
        structDecl,
        try_,
        import_,
        export_
    }

    Kind kind;
    string name;
    string declaredType;
    string returnType;
    string aliasName;
    bool isPathImport;
    string publicTypeName;
    bool scopedType;
    string[] names;
    bool isExported;
    bool isInstance;
    bool isInstanceBlock;
    Expression expression;
    Expression metatableReference; // 型宣言時に一度だけ解決する共通meta。
    Expression[] memberDefaults; // 欠落メンバーだけを生成ごとに宣言元環境で評価します。
    Expression[] expressions;
    Expression target;
    Expression[] targets;
    string assignmentOperator; // Empty for plain assignment; otherwise the binary operator.
    string[] parameters;
    string[] parameterTypes;
    bool[] parameterLazy;
    bool[] parameterRef;
    Expression[] parameterDefaults; // 省略時に呼出しごと評価する式。既定値なしはnull。
    bool variadic;
    Statement[] body;
    Statement elseBranch;
    Statement finallyBranch;
    Statement init;
    Statement incrementStatement;
    Expression condition;
    string iteratorName;
    string iteratorSecondName;
    Expression iterable;
    bool reverseIteration;
    Expression rangeEnd; // foreach の上端。null なら従来のコレクション反復。
    SwitchCase[] switchCases;

    this(Kind kind)
    {
        this.kind = kind;
    }
}

abstract class Expression : AstNode
{
    enum Kind
    {
        literal,
        variable,
        unary,
        cast_,
        binary,
        ternary,
        call,
        array,
        associativeArray,
        table,
        function_,
        get,
        index,
        with_
    }

    immutable Kind kind;

    protected this(Kind kind)
    {
        this.kind = kind;
    }
}

final class LiteralExpression : Expression
{
    Value value;
    this(Value value) { super(Kind.literal); this.value = value; }
}

final class WithExpression : Expression
{
    Expression target, body;
    string bindingName;
    this(Expression target, Expression body, string bindingName){
        super(Kind.with_);this.target=target;this.body=body;this.bindingName=bindingName;
    }
}

final class VariableExpression : Expression
{
    package(dua) VariableSlots slots;
    string name;
    this(string name) { super(Kind.variable); this.name = name; }
}

final class UnaryExpression : Expression
{
    string operatorSymbol;
    Expression operand;
    this(string operatorSymbol, Expression operand)
    {
        super(Kind.unary);
        this.operatorSymbol = operatorSymbol;
        this.operand = operand;
    }
}

final class CastExpression : Expression
{
    string targetType;
    Expression operand;

    bool checkedConversion;

    this(string targetType, Expression operand, bool checkedConversion = false)
    {
        super(Kind.cast_);
        this.targetType = targetType;
        this.checkedConversion = checkedConversion;
        this.operand = operand;
    }
}

final class BinaryExpression : Expression
{
    string operatorSymbol;
    Expression left;
    Expression right;
    this(Expression left, string operatorSymbol, Expression right)
    {
        super(Kind.binary);
        this.left = left;
        this.operatorSymbol = operatorSymbol;
        this.right = right;
    }
}

final class TernaryExpression : Expression
{
    Expression condition;
    Expression whenTrue;
    Expression whenFalse;
    this(Expression condition, Expression whenTrue, Expression whenFalse)
    {
        super(Kind.ternary);
        this.condition = condition;
        this.whenTrue = whenTrue;
        this.whenFalse = whenFalse;
    }
}

final class CallExpression : Expression
{
    Expression callee;
    Expression[] arguments;
    string[] argumentNames; // Empty array for the original positional call path.
    this(Expression callee, Expression[] arguments)
    {
        super(Kind.call);
        this.callee = callee;
        this.arguments = arguments;
    }
}

final class ArrayExpression : Expression
{
    Expression[] elements;
    bool[] elementSpreads;
    this(Expression[] elements, bool[] elementSpreads = null)
    {
        super(Kind.array);
        this.elements = elements;
        this.elementSpreads = elementSpreads;
    }
}

final class AssociativeArrayExpression : Expression
{
    Expression[] keys;
    Expression[] values;
    this(Expression[] keys = null, Expression[] values = null)
    {
        super(Kind.associativeArray);
        this.keys = keys;
        this.values = values;
    }
}

final class TableExpression : Expression
{
    TableEntry[] entries;
    // Empty for the legacy structural literal; otherwise a type construction.
    string targetType;
    string sourceType;
    size_t endLine, endColumn;
    this(TableEntry[] entries) { super(Kind.table); this.entries = entries; }
}

final class FunctionExpression : Expression
{
    package(dua) ScopeLayout scopeLayout;
    string[] parameters;
    string[] parameterTypes;
    bool[] parameterLazy;
    bool[] parameterRef;
    Expression[] parameterDefaults; // 省略時に呼出しごと評価する式。既定値なしはnull。
    bool variadic;
    Statement[] body;
    string returnType;
    this(string[] parameters = null, bool variadic = false,
        Statement[] body = null, string returnType = "")
    {
        super(Kind.function_);
        this.parameters = parameters;
        this.variadic = variadic;
        this.body = body;
        this.returnType = returnType;
    }
}

package(dua) bool isAssignmentLocation(Expression target)
{
    if (target is null || hasNullConditionalAccess(target)) return false;
    if (target.kind == Expression.Kind.variable || target.kind == Expression.Kind.get) return true;
    auto index = cast(IndexExpression) target;
    return index !is null && !index.isSlice && index.indices.length == 1;
}

package(dua) bool hasNullConditionalAccess(Expression expression)
{
    if (auto get = cast(GetExpression) expression)
        return get.nullConditional || hasNullConditionalAccess(get.target);
    if (auto index = cast(IndexExpression) expression) return hasNullConditionalAccess(index.target);
    if (auto call = cast(CallExpression) expression) return hasNullConditionalAccess(call.callee);
    return false;
}

final class GetExpression : Expression
{
    package(dua) Expression arrayLengthTarget; // 評価済みの配列ハンドルの書戻し先。解析ASTには設定しません。
    package(dua) bool* boxedGrowth;
    bool nullConditional;
    bool withMember; // 先頭ドットは外側のUFCSへfallbackしない。
    Expression target;
    string memberName;
    this(Expression target, string memberName)
    {
        super(Kind.get);
        this.target = target;
        this.memberName = memberName;
    }
}

final class IndexExpression : Expression
{
    Expression target;
    Expression[] indices;

    // Compatibility access for the original single-index AST.
    @property Expression index() { return indices.length == 1 ? indices[0] : null; }
    Expression sliceStart;
    Expression sliceEnd;
    bool isSlice;

    this(Expression target, Expression index)
    {
        super(Kind.index);
        this.target = target;
        this.indices = [index];
    }

    this(Expression target, Expression[] indices)
    {
        super(Kind.index);
        this.target = target;
        this.indices = indices;
    }

    this(Expression target, Expression sliceStart, Expression sliceEnd)
    {
        super(Kind.index);
        this.target = target;
        this.sliceStart = sliceStart;
        this.sliceEnd = sliceEnd;
        isSlice = true;
    }
}

// 末尾の可変長引数は必須ではなく、その手前の既定値から省略可能です。
package(dua) size_t requiredParameterCount(size_t count, Expression[] defaults, bool variadic)
{
    auto fixed = variadic && count > 0 ? count - 1 : count;
    foreach (i; 0 .. fixed)
        if (i < defaults.length && defaults[i] !is null) return i;
    return fixed;
}
