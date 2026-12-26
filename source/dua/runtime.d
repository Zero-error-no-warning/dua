module dua.runtime;

import std.json : parseJSON;
public import dua.evaluator : ModuleContext;
import core.thread : Fiber;

import dua.ast;
import dua.attributes;
public import dua.binding;
import dua.coroutine;
import dua.coroutineExecution;
import dua.coroutineExpressions;
import dua.coroutineCalls;
import dua.coroutineInterop;
import dua.evaluator;
import dua.scope_layout;
import dua.scope_planner;
public import dua.execution;
import dua.lexer : lex;
import dua.module_system : ModuleImplementation;
import dua.parser : parse;
import dua.stdlib.core : StdlibContext, installStandardLibraries;
import dua.typecheck : checkSource;
import dua.typecheck : checkModuleGraph;
import dua.module_analysis;
import dua.module_resolver;
import dua.value;
import dua.completion : CompletionRegistry;
import dua.type_syntax;
import std.algorithm : canFind, map, min;
import std.array : array;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, readText, remove, write;
import std.format : format;
import std.string : join, replace, startsWith;
import std.traits : BaseClassesTuple, ForeachType, isAggregateType, isNumeric, Parameters, ReturnType;
import std.meta : staticIndexOf;

private struct UnionArrayIdentity { Value* pointer; size_t length; }

// Decide visibility before attempting conversion. Probing private renderer or
// resource-management state with __traits(compiles) can instantiate unsupported
// native types and trigger DMD frontend bugs even though the probe should fail.
private template isPublicTypeMember(T, string memberName)
{
    static if (__traits(compiles, __traits(getOverloads, T, memberName))
        && __traits(getOverloads, T, memberName).length > 0)
    {
        enum isPublicTypeMember = () {
            static foreach (overload; __traits(getOverloads, T, memberName))
                static if (!isNoBind!overload && (__traits(getVisibility, overload) == "public"
                    || __traits(getVisibility, overload) == "export"))
                    return true;
            return false;
        }();
    }
    else static if (__traits(compiles,
        __traits(getVisibility, __traits(getMember, T, memberName))))
    {
        enum visibility = __traits(getVisibility, __traits(getMember, T, memberName));
        enum isPublicTypeMember = visibility == "public" || visibility == "export";
    }
    else
        // Some type aliases have no declaration visibility. The existing enum
        // and conversion checks below determine whether they can be exposed.
        enum isPublicTypeMember = true;
}

private string bindFuncOverload(long value)
{
    return "integer:" ~ value.to!string;
}

private string bindFuncOverload(string value)
{
    return "string:" ~ value;
}

private long bindFuncVariadic(long initial, long[] rest...)
{
    foreach (value; rest)
        initial += value;
    return initial;
}

private final class BindFuncOverloadedClass
{
    string describe(long value) { return "class-integer:" ~ value.to!string; }
    string describe(string value) { return "class-string:" ~ value; }
}

private struct BindFuncOverloadedStruct
{
    string describe(long value) { return "struct-integer:" ~ value.to!string; }
    string describe(string value) { return "struct-string:" ~ value; }
}

private struct BindTypeValueVec2
{
    int x;
    int y;
}

private struct StaticPropertyFixture
{
    private static double stored;
    static double p() { return stored; }
    static void p(long value) { stored = value; }
    static void p(double value) { stored = value + 0.5; }
}

private final class BindTypeVisibilityFixture
{
    private struct Resource { @disable this(this); int handle; }
    private static Resource[4] scratch;
    private enum secret = 99;
    private static int hidden() { return 99; }
    protected static int protectedFunction() { return 99; }
    package static int packageFunction() { return 99; }
    // A private overload must not hide a public overload with the same name.
    private static int pick(string value) { return 99; }
    public static int pick(long value) { return cast(int) value + 1; }
    public enum exposed = 7;
    private static int stored;
    public static int setting() { return stored; }
    public static void setting(int value) { stored = value; }
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindType!BindTypeVisibilityFixture("Visible");
    auto type = engine["Visible"];
    foreach (hidden; ["scratch", "secret", "hidden", "protectedFunction",
        "packageFunction", "stored"])
        assert((hidden in type.tableValue) is null, hidden);
    auto pick = type.tableValue["pick"].functionValue;
    assert(cast(ReflectedCallable) pick !is null); // only the public overload
    assert(engine.run("Visible.setting = 12; return Visible.setting;").toInt() == 12);
    assert(engine.run("return Visible.pick(4) + Visible.exposed;").toInt() == 12);
}

private struct MixedBinaryFixture
{
    double value;
    string opBinary(string op)(MixedBinaryFixture rhs) const
        if (op == "+" || op == "-" || op == "*" || op == "/")
    {
        return "aggregate";
    }
    string opBinary(string op, R)(R rhs) const
        if (!is(R : MixedBinaryFixture) && isNumeric!R && (op == "*" || op == "/"))
    {
        return "scalar";
    }
}

private struct MixedBinaryRightFixture
{
    double value;
    string opBinaryRight(string op)(MixedBinaryRightFixture lhs) const
        if (op == "+" || op == "-" || op == "*" || op == "/")
    {
        return "aggregate-right";
    }
    string opBinaryRight(string op, L)(L lhs) const
        if (!is(L : MixedBinaryRightFixture) && isNumeric!L && (op == "*" || op == "/"))
    {
        return "scalar-right";
    }
}

private struct MixedBinaryAliasFixture
{
    MixedBinaryFixture target;
    alias target this;
}

private struct OverloadedBinaryFixture
{
    long value;

    // Put the generic declaration first to verify concrete candidates win ties.
    string opBinary(string op, R)(R rhs) const
        if ((op == "+" || op == "/") && isNumeric!R) { return "generic-left"; }
    double opBinary(string op)(double rhs) const if (op == "+") { return value + rhs; }
    long opBinary(string op)(long rhs) const if (op == "+") { return value + rhs; }
    string opBinary(string op)(string rhs) const if (op == "+") { return "text:" ~ rhs; }
    long opBinary(string op)(OverloadedBinaryFixture rhs) const if (op == "+")
    {
        return value + rhs.value;
    }
}

private final class OverloadedBinaryRightFixture
{
    long value;

    this(long value) { this.value = value; }
    string opBinaryRight(string op, L)(L lhs) const
        if ((op == "+" || op == "/") && isNumeric!L) { return "generic-right"; }
    long opBinaryRight(string op)(long lhs) const if (op == "+") { return lhs + value; }
    double opBinaryRight(string op)(double lhs) const if (op == "+") { return lhs + value; }
    string opBinaryRight(string op)(string lhs) const if (op == "+") { return lhs ~ ":text"; }
}

private struct GenericBinaryFixture
{
    long value;

    auto opBinary(string op, R)(R rhs) const if (op == "+" && isNumeric!R)
    {
        return value + rhs;
    }
    auto opBinaryRight(string op, L)(L lhs) const if (op == "+" && isNumeric!L)
    {
        return lhs + value;
    }
}

private struct BindTypeEnumFixture
{
    enum State
    {
        idle = 3,
        running = 7
    }

    enum maxRetries = 5;
}

private final class BindTypeStringEnumFixture
{
    enum Label : string
    {
        primary = "main",
        secondary = "sub"
    }
}

/// A host-created Dua module with an isolated top-level environment.
///
/// This is deliberately a scoped facade over ScriptEngine, not a second
/// interpreter: parsing, execution limits, imports, and export collection all
/// continue through the owning engine's single execution implementation.
private enum ModuleVisibility { global, explicitExports }

/// A thin scope facade owned by a ScriptEngine.
final class ModuleHandle
{
    private ScriptEngine engine;
    private string moduleName;
    private Environment environment;
    private Value moduleValue;
    private ModuleVisibility visibility;
    private bool hostCreated;
    private Program moduleProgram;
    private BoundModule boundModule;
    private string sourceName;
    private string sourceText;
    private bool hasSourceText;
    private Environment sharedEnvironment;
    private ModuleHandle definition;
    private bool ready;
    private bool legacyExports;

    private this(ScriptEngine engine, string name, Environment environment,
        ModuleVisibility visibility, bool hostCreated = false)
    {
        this.engine = engine;
        this.moduleName = name;
        this.environment = environment;
        this.visibility = visibility;
        this.hostCreated = hostCreated;

        moduleValue.kind = ValueKind.table;
        // Touch the property to allocate explicit reference storage even while
        // the export set is empty.
        auto storage = moduleValue.tableValue;
    }

    string name() const
    {
        return moduleName;
    }

    /// Reevaluate instance declarations using this module's shared storage.
    ModuleHandle instantiate()
    {
        return engine.instantiateModuleHandle(this);
    }

    void bind(string name, Value value)
    {
        try environment.define(name, value);
        catch (Exception error)
        {
            if (engine.completionRegistry_ !is null)
                engine.completionRegistry_.discardPending(completionPath(name));
            throw error;
        }
        if (engine.completionRegistry_ !is null)
            engine.completionRegistry_.value(completionPath(name), value);
        if (value.isFieldAggregate)
            foreach (type; value.typeChain)
                engine.nativeTypeNames[type.toHostString()] = true;
        if (value.isClassReference)
            foreach (type; value.typeChain)
                engine.nativeClassTypes[type.toHostString()] = true;
        if (visibility == ModuleVisibility.explicitExports)
            moduleValue.tableValue[name] = value.valueCopy();
    }

    mixin AutoBindingAPI;
    mixin FunctionBindingAPI;

    private void registerHostType(T)()
    {
        engine.registerHostType!T();
    }

    private string completionPath(string name)
    {
        return visibility == ModuleVisibility.global ? name : moduleName ~ "." ~ name;
    }
    private void recordCompletionFunction(alias declaration)(string name)
    {
        if (engine.completionRegistry_ !is null)
            engine.completionRegistry_.overload!declaration(completionPath(name));
    }
    private void recordCompletionValue(T)(string name)
    {
        if (engine.completionRegistry_ !is null)
            engine.completionRegistry_.typed!T(completionPath(name));
    }

    void bindNative(string name, NativeFunction callback)
    {
        bind(name, Value.fromFunction(new NativeCallable(moduleName ~ "." ~ name, callback)));
    }

    /// Opt in to call-scoped argument slots. Individual Values may be saved.
    void bindBorrowedNative(string name, BorrowedNativeFunction callback)
    {
        bind(name, Value.fromFunction(NativeCallable.fromBorrowed(moduleName ~ "." ~ name, callback)));
    }

    Value opIndex(string name)
    {
        return get(name);
    }

    Value get(string name)
    {
        if (visibility == ModuleVisibility.global)
            return environment.get(name);
        auto value = name in moduleValue.tableValue;
        enforce(value !is null, format("Undefined module export '%s'", name));
        return *value;
    }

    Value call(string functionName, scope const(Value)[] args = [])
    {
        return engine.callInModule(this, functionName, args);
    }

    Value run(string source)
    {
        return run(source, RunOptions.init);
    }

    Value run(string source, RunOptions options)
    {
        auto result = runSafe(source, options);
        if(!result.ok)throw outcomeException(result,result.errorMessage);
        return result.value;
    }

    RunOutcome runSafe(string source)
    {
        return runSafe(source, RunOptions.init);
    }

    RunOutcome runSafe(string source, RunOptions options)
    {
        return engine.runInModuleSafe(this, source, new Environment(environment), options);
    }

    void load(string source)
    {
        auto result = loadSafe(source);
        if(!result.ok)throw outcomeException(result,result.errorMessage);
    }

    RunOutcome loadSafe(string source)
    {
        return loadSafe(source, RunOptions.init);
    }

    RunOutcome loadSafe(string source, RunOptions options)
    {
        return engine.runInModuleSafe(this, source, environment, options);
    }

    void loadFile(string path)
    {
        auto result = loadFileSafe(path);
        if(!result.ok)throw outcomeException(result,result.errorMessage);
    }

    RunOutcome loadFileSafe(string path)
    {
        return loadFileSafe(path, RunOptions.init);
    }

    RunOutcome loadFileSafe(string path, RunOptions options)
    {
        options.sourceName = path;
        try
            return loadSafe(engine.readScriptFile(path), options);
        catch (Exception error)
        {
            RunOutcome outcome;
            outcome.ok = false;
            auto failure = engine.withSourceContext(error, path);
            outcome.errorMessage = failure.msg;
            outcome.diagnostic = scriptDiagnostic(failure);
            outcome.errorKind = RunErrorKind.runtime;
            return outcome;
        }
    }

    Value exportsValue() { return moduleValue; }
}

/// Backwards-compatible name for the former host-only module facade.
alias ScriptModule = ModuleHandle;

unittest
{
    import std.path : buildPath;
    import std.file : tempDir;
    import std.uuid : randomUUID;

    auto path = buildPath(tempDir(), "dua-diagnostics-" ~ randomUUID().toString() ~ ".dua");
    scope (exit) if (exists(path)) remove(path);
    foreach (source; ["return missing;", "auto broken = ;", "return `;", "error(\"boom\");"])
    {
        write(path, source);
        auto engine = new ScriptEngine();
        auto hostModule = engine.newModule("host");
        foreach (outcome; [engine.runFileSafe(path), engine.loadFileSafe(path),
            hostModule.loadFileSafe(path), engine.loadModuleFileSafe(path)])
        {
            assert(!outcome.ok);
            // ファイルimportはWindowsでも同じcanonical identityを使います。
            assert(canonicalModulePath(outcome.diagnostic.sourceName) == canonicalModulePath(path), outcome.errorMessage);
            assert(outcome.errorMessage.canFind(outcome.diagnostic.sourceName), outcome.errorMessage);
            assert(outcome.diagnostic.hasSourceText && outcome.diagnostic.sourceText == source);
        }
    }

    auto engine = new ScriptEngine();
    write(path, "int count = \"wrong\";");
    RunOptions options;
    options.typeCheck = true;
    options.sourceName = "overridden";
    auto checked = engine.runFileSafe(path, options);
    assert(!checked.ok && checked.errorMessage.canFind(path), checked.errorMessage);
    assert(checked.errorMessage.canFind("Type check failed"));
    assert(!checked.errorMessage.canFind("overridden"));

    write(path, "any fail() { return missing; } auto later = () => missing;");
    engine.loadFile(path);
    foreach (name; ["fail", "later"])
    {
        bool failed;
        try engine.call(name);
        catch (Exception error)
        {
            failed = true;
            assert(error.msg.canFind(path), error.msg);
        }
        assert(failed);
    }

    write(path, "return missing;");
    bool failed;
    try engine.runFile(path);
    catch (Exception error)
    {
        failed = true;
        assert(error.msg == "[expression @ " ~ path ~ ":1:8] Undefined variable 'missing'", error.msg);
    }
    assert(failed);
}

unittest
{
    foreach (source; ["return missing;", "auto broken = ;", "return `;", "error(\"boom\");"])
    {
        auto engine = new ScriptEngine();
        engine.registerModule("inner", source);
        engine.registerModule("outer", "import inner;");
        auto outcome = engine.runSafe("import outer;");
        assert(!outcome.ok);
        assert(outcome.errorMessage.canFind("@ inner"), outcome.errorMessage);
        assert(outcome.diagnostic.sourceName == "inner");
        assert(outcome.diagnostic.hasSourceText && outcome.diagnostic.sourceText == source);
        assert(outcome.diagnostic.line > 0 && outcome.diagnostic.column > 0);
        assert(!outcome.errorMessage.canFind("@ outer"), outcome.errorMessage);
    }

    auto engine = new ScriptEngine();
    engine.registerModule("library", "export any fail() { return missing; }");
    auto outcome = engine.runSafe("import library; return library.fail();");
    assert(!outcome.ok && outcome.errorMessage.canFind("@ library:"), outcome.errorMessage);
    outcome = engine.runSafe("return missing;");
    assert(!outcome.ok && outcome.errorMessage.canFind("@ <global>:"), outcome.errorMessage);

    RunOptions options;
    options.sourceName = "named.dua";
    engine.bindNative("nativeFail", delegate Value(scope const(Value)[] args) {
        throw new Exception("[application] failed");
    });
    outcome = engine.runSafe("nativeFail();", options);
    assert(!outcome.ok && outcome.errorMessage.canFind("@ named.dua:"), outcome.errorMessage);
    assert(outcome.errorMessage.canFind("[application] failed"));

    options.limits.maxSteps = 10;
    outcome = engine.runSafe("while (true) {}", options);
    assert(outcome.errorKind == RunErrorKind.stepLimit);
    assert(outcome.errorMessage.canFind("named.dua"), outcome.errorMessage);
    options.limits.maxSteps = 0;
    options.limits.maxCallDepth = 3;
    outcome = engine.runSafe("any recurse() { return recurse(); } return recurse();", options);
    assert(outcome.errorKind == RunErrorKind.callDepthLimit);
    assert(outcome.errorMessage.canFind("named.dua"), outcome.errorMessage);

    auto caught = engine.run(q{
        try { error({ message = "boom", code = 7 }); }
        catch (err) { return [err.kind, err.value.code, err.message]; }
    }, options);
    assert(caught.arrayValue[0].toHostString() == "ScriptError");
    assert(caught.arrayValue[1].toInt() == 7);
    assert(caught.arrayValue[2].toHostString().canFind("named.dua"));
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto number = 20;
        number += 2 * 3;
        number -= 6;
        number *= 3;
        number /= 8;
        auto quotient = number;
        number %= 4;
        number <<= 3;
        number >>= 1;
        number &= 10;
        number |= 1;
        number ^= 3;
        auto text = "answer";
        text ~= 42;
        auto items = [1];
        auto original = items;
        items ~= [2, 3];
        return quotient == 7.5 && number == 10 && text == "answer42"
            && length(items) == 3 && items[2] == 3 && length(original) == 1;
    });
    assert(result.booleanValue);
    engine.bindAuto("minimum", long.min);
    assert(engine.run("return minimum % -1;").toInt() == 0);
    assert(engine.run("auto x=7; try { x%=0; } catch (e) { return x; } return -1;").toInt() == 7);
}

unittest
{
    auto engine = new ScriptEngine();
    assert(engine.run(q{
        auto total = 0;
        for (auto i = 0; i < 4; i += 1) {
            if (i == 2) continue;
            total += i;
        }
        auto j = 0;
        for (j += 1; j < 3; j += 1) total += j;
        auto add = (int amount) :> total += amount;
        add(5);
        return total;
    }).toInt() == 12);
}

unittest
{
    auto engine = new ScriptEngine();
    assert(engine.run(q{
        auto calls = 0;
        auto indices = 0;
        auto rhsCalls = 0;
        auto items = [10, 20];
        auto saved = items;
        auto receiver = () { calls += 1; return items; };
        auto index = () { indices += 1; return 1; };
        auto rhs = () { rhsCalls += 1; items = [99]; return 3; };
        receiver()[index()] += rhs();
        saved[$ - 1] *= 2;
        auto box = { value = 5 };
        auto getBox = () { calls += 1; return box; };
        getBox().value += 7;
        getBox()["value"] -= 2;
        int[string] scores = ["alice": 8];
        scores["alice"] *= 3;
        struct Point { int x; }
        auto point = Point(4);
        point.x += 6;
        auto lengths = 0;
        auto reads = 0;
        auto writes = 0;
        auto stored = 6;
        auto proxy = {};
        setmetatable(proxy, {
            __len = (any self) { lengths += 1; return 1; },
            __index = (any self, any key) { reads += 1; return stored; },
            __newindex = (any self, any key, any value) { writes += 1; stored = value; }
        });
        proxy[$ - 1] += 4;
        return calls == 3 && indices == 1 && rhsCalls == 1
            && saved[1] == 46 && items[0] == 99 && box.value == 10
            && scores["alice"] == 24 && point.x == 10
            && lengths == 1 && reads == 1 && writes == 1 && stored == 10;
    }).booleanValue);
}

unittest
{
    final class CompoundProperty
    {
        int stored = 7;
        int reads;
        int writes;
        int value() { ++reads; return stored; }
        void value(int next) { ++writes; stored = next; }
    }
    auto property = new CompoundProperty();
    auto engine = new ScriptEngine();
    engine.bindAuto("property", property);
    engine.run("property.value *= 3;");
    assert(property.stored == 21 && property.reads == 1 && property.writes == 1);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindAuto("reflected", OverloadedBinaryFixture(10));
    assert(engine.run(q{
        reflected.value += 5;
        reflected += 2;
        auto box = { value = 10, "opBinary+" = (any self, int rhs) => self.value + rhs };
        box += 3;
        return reflected == 17 && box == 13;
    }).booleanValue);

    foreach (source; ["1 += 2;", "auto a = [1]; a[0..1] += [2];",
        "auto a, b = 1, 2; a, b += 3;", "auto a = 1; a += 2, 3;",
        "auto a = 1; return a += 2;", "missing += 1;",
        "auto a = [1]; a[2] += 1;", "int[string] a = [:]; a[\"missing\"] += 1;"])
        assert(!engine.runSafe(source).ok, source);
}

unittest
{
    auto engine = new ScriptEngine();
    RunOptions options;
    options.typeCheck = true;
    assert(engine.run(q{
        int count = 1;
        count += 2;
        double fraction = 9.0;
        fraction /= 2;
        string text = "n=";
        text ~= count;
        int[] items = [1];
        items ~= [2];
        int[string] scores = ["alice": 3];
        scores["alice"] += count;
        for (auto i = 0; i < 2; i += 1) count += i;
        return count == 4 && fraction == 4.5 && text == "n=3"
            && items[1] == 2 && scores["alice"] == 6;
    }, options).booleanValue);
    assert(engine.check("int n = 1; n ~= 2;").length == 1);
    assert(engine.check("int n = 1; n /= 2;").length == 1);
    assert(engine.check("int[] a = [1]; a[0] ~= 2;").length == 1);
    assert(engine.check("for (auto i = 0; i < 2; i ~= 1) {}").length == 1);
}

unittest
{
    auto engine = new ScriptEngine();
    RunOptions options;
    options.sourceName = "worker.dua";
    auto loaded = engine.loadSafe(q{
        auto worker = coroutine.create(() {
            yield 1;
            return missing;
        });
    }, options);
    assert(loaded.ok, loaded.errorMessage);
    options.sourceName = "caller.dua";
    auto outcome = engine.runSafe("coroutine.resume(worker); return missing;", options);
    assert(!outcome.ok && outcome.errorMessage.canFind("@ caller.dua:"), outcome.errorMessage);
    auto resumed = engine.run("return coroutine.resume(worker);", options);
    assert(!resumed.arrayValue[0].truthy());
    assert(resumed.arrayValue[1].toHostString().canFind("@ worker.dua:"));
}

unittest
{
    auto engine = new ScriptEngine();
    engine.load(`int offset(int value) { return value + 1; }`);
    assert(engine.run(q{
        auto value = 2;
        auto first = value.offset();
        auto offset = (int v) => v + 10;
        auto second = value.offset();
        offset = (int v) => v + 20;
        auto third = value.offset();
        auto fourth = 0;
        { auto offset = 100; fourth = value.offset(); }
        auto fifth = value.offset();
        auto receiver = { offset = (int v) => v + 30 };
        return [first, second, third, fourth, fifth, receiver.offset(2)];
    }).to!(long[])() == [3, 12, 22, 3, 22, 32]);
    auto moduleHandle = engine.newModule("ufcs.scope");
    moduleHandle.load(`int offset(int value) { return value + 100; }`);
    assert(moduleHandle.run(`auto value = 2; return value.offset();`).toInt() == 102);
    assert(moduleHandle.run(`auto offset = false; auto value = 2; return value.offset();`).toInt() == 3);
    assert(!engine.runSafe(`auto receiver = { offset = 0 }; return receiver.offset();`).ok);
    assert(!engine.runSafe(`auto value = 2; return value.missing();`).ok);
}

// メンバーの既定式は値をキャッシュせず、定義元の文脈と寿命を保持します。
private final class MemberDefaultCallable : CallableValue
{
    private ScriptEngine engine;
    private Environment closure;
    private ModuleContext context;
    private Expression expression;
    private string fieldType, sourceName, sourceText, moduleName;
    private bool hasSourceText;

    this(ScriptEngine engine, Environment closure, Expression expression, string name, string fieldType)
    {
        super(name);
        closure.capture();
        this.engine = engine; this.closure = closure; this.expression = expression; this.fieldType = fieldType;
        context = engine.currentModuleContext();
        sourceName = engine.evaluatorContext.sourceName; sourceText = engine.evaluatorContext.sourceText;
        hasSourceText = engine.evaluatorContext.hasSourceText; moduleName = engine.evaluatorContext.moduleName;
    }

    override size_t expectedArity() const { return 0; }
    override Value invoke(Value[] args)
    {
        auto previousSource = engine.evaluatorContext.sourceName;
        auto previousText = engine.evaluatorContext.sourceText;
        auto previousHasText = engine.evaluatorContext.hasSourceText;
        auto previousModule = engine.evaluatorContext.moduleName;
        engine.evaluatorContext.sourceName = sourceName; engine.evaluatorContext.sourceText = sourceText;
        engine.evaluatorContext.hasSourceText = hasSourceText; engine.evaluatorContext.moduleName = moduleName;
        scope(exit) {
            engine.evaluatorContext.sourceName = previousSource; engine.evaluatorContext.sourceText = previousText;
            engine.evaluatorContext.hasSourceText = previousHasText; engine.evaluatorContext.moduleName = previousModule;
        }
        try {
            auto scope_ = engine.enterModuleContext(context);
            scope(exit) engine.leaveModuleContext(scope_);
            closure.validateModuleLifetime();
            // 呼出し元のthisや生成途中のフィールドはこの環境へ追加しません。
            auto value = engine.prepareContainerValue(engine.evaluate(expression, closure), fieldType);
            enforce(engine.valueMatchesType(value, fieldType),
                engine.typeMismatchMessage(fieldType, "Default member '" ~ debugName ~ "' expected " ~ fieldType));
            return value;
        } catch (Exception error) {
            throw engine.withSourceContext(error, sourceName, "member default", expression.line, expression.column);
        }
    }
}

// ASTと呼出し元のheap環境を保持し、読み出すたび同じ文脈で評価します。
private final class ExpressionArgument : DeferredArgument
{
    ScriptEngine engine;
    Environment closure;
    Expression expression;
    ModuleContext context;
    string sourceName, sourceText, moduleName;
    bool hasSourceText;
    Value[] thisStack;
    override string resultType() const {
        auto self=cast(ExpressionArgument)this; return self.engine.unevaluatedType(self.expression,self.closure);
    }
    this(ScriptEngine engine, Environment closure, Expression expression)
    {
        closure.capture();
        this.engine=engine; this.closure=closure; this.expression=expression;
        context=engine.currentModuleContext();
        sourceName=engine.evaluatorContext.sourceName;
        sourceText=engine.evaluatorContext.sourceText;
        hasSourceText=engine.evaluatorContext.hasSourceText;
        moduleName=engine.evaluatorContext.moduleName;
        thisStack=engine.evaluatorContext.thisContextStack.snapshot();
    }
    override Value invoke(Value[] args)
    {
        closure.validateModuleLifetime();
        auto scope_=engine.enterModuleContext(context);
        scope(exit) engine.leaveModuleContext(scope_);
        auto oldName=engine.evaluatorContext.sourceName;
        auto oldText=engine.evaluatorContext.sourceText;
        auto oldHas=engine.evaluatorContext.hasSourceText;
        auto oldModule=engine.evaluatorContext.moduleName;
        auto oldThis=engine.evaluatorContext.thisContextStack;
        engine.evaluatorContext.sourceName=sourceName;
        engine.evaluatorContext.sourceText=sourceText;
        engine.evaluatorContext.hasSourceText=hasSourceText;
        engine.evaluatorContext.moduleName=moduleName;
        engine.evaluatorContext.thisContextStack=typeof(oldThis).init;
        foreach(value;thisStack) engine.evaluatorContext.thisContextStack.push(value);
        scope(exit) {
            engine.evaluatorContext.sourceName=oldName;
            engine.evaluatorContext.sourceText=oldText;
            engine.evaluatorContext.hasSourceText=oldHas;
            engine.evaluatorContext.moduleName=oldModule;
            engine.evaluatorContext.thisContextStack=oldThis;
        }
        try return engine.evaluate(expression,closure);
        catch(Exception error)
            throw engine.withSourceContext(error,sourceName,"lazy argument",expression.line,expression.column);
    }
}

private final class CheckedLazyArgument : DeferredArgument
{
    ScriptEngine engine;
    Value argument;
    string type;
    this(ScriptEngine engine,Value argument,string type) {
        this.engine=engine;this.argument=argument;this.type=type;
    }
    override string resultType() const { return type; }
    override Value invoke(Value[] args) {
        auto value=engine.prepareContainerValue(forceArgument(argument),type);
        enforce(engine.valueMatchesType(value,type),"Lazy argument expected "~type);
        return value;
    }
}
private final class OmittedArgument : CallableValue
{
    this() { super("omitted argument"); }
    override Value invoke(Value[] args) { throw new Exception("Cannot invoke an omitted argument"); }
}
private Value omittedArgumentValue() { return Value.fromFunction(new OmittedArgument); }
private bool isOmittedArgument(Value value) {
    return value.kind == ValueKind.function_ && cast(OmittedArgument) value.functionValue !is null;
}
private bool hasOmittedArguments(Value[] args) {
    foreach (value; args) if (isOmittedArgument(value)) return true;
    return false;
}

final class ScriptCallable : CallableValue
{
    package(dua) ScriptEngine coroutineEngine(){return engine;}
    package(dua) ModuleContext coroutineContext(){return moduleContext;}
    private ScriptEngine engine;
    private Environment closure;
    private ModuleContext moduleContext;
    private string[] parameters;
    private Statement[] body;
    private string[] parameterTypes;
    private Expression[] parameterDefaults;
    private bool[] parameterLazy;
    private bool[] parameterRef;
    private size_t requiredArguments;
    private string returnType;
    private string sourceName;
    private string sourceText;
    private string moduleName;
    private ScopeLayout scopeLayout;
    private size_t declarationLine, declarationColumn;
    // Keep the flags together so captured functions fit the smaller GC block.
    private bool variadic, repeatedParameterNames, hasSourceText, reservesOnlyReceiver;

    this(string name, ScriptEngine engine, Environment closure, string[] parameters, bool variadic,
        Statement[] body, string[] parameterTypes = null, string returnType = "")
    {
        // Public callers own their arrays. Internal calls below pass only
        // bound syntax, whose arrays stay private and fixed after binding.
        this(name, engine, closure, parameters.dup, variadic, body.dup, parameterTypes.dup, returnType, null);
    }

    package(dua) this(string name, ScriptEngine engine, Environment closure, string[] parameters,
        bool variadic, Statement[] body, string[] parameterTypes, string returnType, ScopeLayout scopeLayout,
        size_t declarationLine = 0, size_t declarationColumn = 0, Expression[] parameterDefaults = null, bool[] parameterLazy = null, bool[] parameterRef = null)
    {
        super(name);
        this.engine = engine;
        if (closure !is null) closure.capture();
        this.closure = closure;
        this.moduleContext = engine.currentModuleContext();
        this.parameters = parameters;
        this.variadic = variadic;
        this.body = body;
        this.parameterTypes = parameterTypes;
        this.parameterDefaults = parameterDefaults;
        this.parameterLazy = parameterLazy;
        this.parameterRef = parameterRef;
        if (this.parameterDefaults.length)
            foreach (index, parameter; this.parameters)
                if (canFind(this.parameters[0 .. index], parameter)) { repeatedParameterNames = true; break; }
        requiredArguments = requiredParameterCount(parameters.length, parameterDefaults, variadic);
        this.returnType = returnType;
        this.declarationLine = declarationLine;
        this.declarationColumn = declarationColumn;
        this.sourceName = engine.evaluatorContext.sourceName;
        this.sourceText = engine.evaluatorContext.sourceText;
        this.hasSourceText = engine.evaluatorContext.hasSourceText;
        this.moduleName = engine.evaluatorContext.moduleName;
        this.scopeLayout = scopeLayout is null ? planScope(this.body, ["this"] ~ this.parameters) : scopeLayout;
        reservesOnlyReceiver = this.scopeLayout !is null && this.scopeLayout.length == 1
            && this.scopeLayout.find("this") == 0 && !this.parameters.length;
    }

    override bool refParameter(size_t index) const { return index < parameterRef.length && parameterRef[index]; }
    override bool lazyParameter(size_t index) const {
        return index < parameterLazy.length && parameterLazy[index];
    }
    override string resultType() const { return returnType; }
    override Value invoke(Value[] args)
    {
        // ホストが直接渡した配列はホストの所有物。再利用しない。
        return invokeScript(args, null);
    }

    private Value invokeScript(Value[] args, ArgumentPool buffers)
    {
        auto contextScope=engine.enterModuleContext(moduleContext);
        scope(exit)engine.leaveModuleContext(contextScope);
        auto previousSource = engine.evaluatorContext.sourceName;
        auto previousText = engine.evaluatorContext.sourceText;
        auto previousHasText = engine.evaluatorContext.hasSourceText;
        engine.evaluatorContext.sourceText=sourceText;engine.evaluatorContext.hasSourceText=hasSourceText;
        scope(exit){engine.evaluatorContext.sourceText=previousText;engine.evaluatorContext.hasSourceText=previousHasText;}
        auto previousModule = engine.evaluatorContext.moduleName;
        engine.evaluatorContext.sourceName = sourceName;
        engine.evaluatorContext.moduleName = moduleName;
        scope (exit) engine.evaluatorContext.sourceName = previousSource;
        scope (exit) engine.evaluatorContext.moduleName = previousModule;
        try
            return invokeBody(args, buffers);
        catch (Exception error)
            throw engine.withSourceContext(error, sourceName, "function", declarationLine, declarationColumn,
                declarationLine ? DiagnosticPosition.exact : DiagnosticPosition.hidden);
    }

    private ScopeLayout callLayout()
    {
        return engine.hasThisContext() ? scopeLayout : reservesOnlyReceiver ? null : scopeLayout.withoutImplicitReceiver();
    }

    private void bindValueParameter(Environment environment, size_t index, Value* argument)
    {
        auto parameter = parameters[index];
        if (index < parameterTypes.length)
        {
            *argument = engine.prepareContainerValue(*argument, parameterTypes[index]);
            enforce(engine.valueMatchesType(*argument, parameterTypes[index]),
                engine.typeMismatchMessage(parameterTypes[index], format("Function '%s' argument '%s' expected %s but got %s",
                    debugName, parameter, parameterTypes[index], (*argument).kind)));
        }
        if (index < parameterTypes.length && engine.needsBindingValidator(parameterTypes[index]))
            environment.define(parameter, *argument, engine.containerValidator(parameterTypes[index]));
        else
            environment.define(parameter, *argument);
        if(index<parameterTypes.length) environment.declareType(parameter,parameterTypes[index]);
    }

    private Value invokeBody(Value[] args, ArgumentPool buffers)
    {
        closure.validateModuleLifetime();
        auto suppliedCount = args.length;
        auto requiredCount = requiredArguments;
        if (parameterDefaults.length)
        {
            enforce(args.length >= requiredCount && (variadic || args.length <= parameters.length),
                format("Function '%s' expected %s to %s arguments but got %s", debugName,
                    requiredCount, variadic ? "unlimited" : parameters.length.to!string, args.length));
            auto fixedCount = variadic ? parameters.length - 1 : parameters.length;
            if (args.length < fixedCount && buffers is null)
            {
                // Public input can change during default evaluation. The engine already owns a snapshot.
                args = args.dup;
            }
        }
        else if (variadic)
        {
            enforce(args.length >= requiredCount,
                format("Function '%s' expected at least %s arguments but got %s", debugName, requiredCount, args.length));
        }
        else
        {
            enforce(args.length == parameters.length,
                format("Function '%s' expected %s arguments but got %s", debugName, parameters.length, args.length));
        }

        auto environment = engine.environmentPool.acquire(closure, callLayout());
        scope(exit) engine.environmentPool.release(environment);
        // 全指定なら既定式は実行しません。重複名の既存エラーは予約経路で維持します。
        if (parameterDefaults.length && (repeatedParameterNames
            || suppliedCount < (variadic ? parameters.length - 1 : parameters.length) || hasOmittedArguments(args)))
        {
            // 自身/後続引数は外側の同名変数へfallbackせず、未初期化として拒否します。
            environment.pendingBindingLabel = "Parameter";
            foreach (parameter; parameters) environment.reserveDeclaration(parameter);
        }
        if (engine.hasThisContext())
        {
            environment.define("this", engine.currentThisContext());
        }
        foreach (index, parameter; parameters)
        {
            if (refParameter(index)) {
                enforce(index < suppliedCount, "Missing required ref argument: " ~ parameter);
                engine.bindReferenceParameter(environment, parameter, args[index], parameterTypes[index]);
                continue;
            }
            if (lazyParameter(index)) {
                enforce(index < suppliedCount && !isOmittedArgument(args[index]), "Missing required lazy argument: " ~ parameter);
                environment.define(parameter, Value.fromFunction(new CheckedLazyArgument(engine,args[index],parameterTypes[index])));
                environment.declareType(parameter,parameterTypes[index]);
                continue;
            }
            if (variadic && index + 1 == parameters.length)
            {
                auto rest = Value.fromOwnedArray(args[min(index, suppliedCount) .. $].dup);
                if (index < parameterTypes.length && (engine.hasLiteralConstraint(parameterTypes[index])
                    || engine.hasNonNullConstraint(parameterTypes[index]) || engine.hasContainerConstraint(parameterTypes[index]) || engine.hasFloatingPromotion(parameterTypes[index])))
                {
                    auto restType = parameterTypes[index] ~ "[]";
                    rest = engine.prepareContainerValue(rest, restType);
                    environment.define(parameter, rest, engine.containerValidator(restType));
                }
                else environment.define(parameter, rest);
                break;
            }
            Value omitted;
            auto argument = index < suppliedCount ? &args[index] : &omitted;
            if (index >= suppliedCount || isOmittedArgument(*argument))
            {
                enforce(index < parameterDefaults.length && parameterDefaults[index] !is null,
                    "Missing required argument: " ~ parameter);
                *argument = engine.evaluate(parameterDefaults[index], environment);
            }
            bindValueParameter(environment, index, argument);
        }

        // ref / lazy は参照先・式を、可変長引数は独立した配列を既に保持している。
        // 再帰呼び出しに入る前に、引数の受け渡し用の領域だけを返す。
        if (buffers !is null) buffers.release(args);
        auto result = engine.executeStatements(body, environment);
        auto returnValue = result.returned ? result.lastValue : Value.nullValue();
        if (returnType.length > 0)
        {
            returnValue = engine.prepareContainerValue(returnValue, returnType);
            enforce(engine.valueMatchesType(returnValue, returnType),
                engine.typeMismatchMessage(returnType, format("Function '%s' expected return type %s but got %s",
                    debugName, returnType, returnValue.kind)));
        }
        return returnValue;
    }

    override size_t expectedArity() const
    {
        if (variadic)
        {
            return size_t.max;
        }
        return parameters.length;
    }

    override size_t minimumArity() const
    {
        return requiredArguments;
    }
}

final class ScriptEngine
{
    private Environment globals;
    // Cache only immutable registry-name spellings, never mutable definitions
    // or negative lookups. Host bindings and script metadata remain observable.
    private string[string] typeRegistryNames;
    mixin ModuleImplementation;
    mixin CoroutineImplementation;
    mixin StacklessExecution;
    mixin StacklessExpressions;
    mixin StacklessCalls;
    private EvaluatorContext rootEvaluatorContext;
    // Scene側でFiberが明示破棄されても、辞書のhash計算で破棄済みobjectを呼びません。
    private EvaluatorContext*[void*] fiberEvaluatorContexts;
    private ref EvaluatorContext evaluatorContext(){
        if(stacklessContext !is null && stacklessHostFiber==cast(void*)Fiber.getThis())return *stacklessContext;
        auto fiber=Fiber.getThis();
        if(fiber is null)return rootEvaluatorContext;
        auto identity=cast(void*)fiber;
        auto found=identity in fiberEvaluatorContexts;
        if(found is null){fiberEvaluatorContexts[identity]=new EvaluatorContext;found=identity in fiberEvaluatorContexts;}
        return **found;
    }
    private ref const(EvaluatorContext) evaluatorContext() const{
        if(stacklessContext !is null && stacklessHostFiber==cast(void*)Fiber.getThis())return *stacklessContext;
        auto fiber=Fiber.getThis();
        if(fiber !is null)if(auto found=cast(void*)fiber in fiberEvaluatorContexts)return **found;
        return rootEvaluatorContext;
    }
    private struct ContextScope {EvaluatorContext* state;ModuleContext previous;void* fiber;}
    private ContextScope enterModuleContext(ModuleContext context){
        if(context !is null)enforce(context.alive,"Module context is closed");
        auto state=&evaluatorContext();
        auto result=ContextScope(state,state.moduleContext,cast(void*)Fiber.getThis());
        if(state.contextDepth++==0)state.rootContext=context;
        state.moduleContext=context;
        return result;
    }
    private void leaveModuleContext(ContextScope scope_){
        auto state=scope_.state;state.moduleContext=scope_.previous;
        if(--state.contextDepth==0){
            state.rootContext=null;
            if(scope_.fiber !is null && state.activeCoroutine is null)fiberEvaluatorContexts.remove(scope_.fiber);
        }
    }
    ModuleContext currentModuleContext(){
        if(stacklessContext !is null && stacklessHostFiber==cast(void*)Fiber.getThis())return stacklessContext.moduleContext;
        auto fiber=Fiber.getThis();
        if(fiber is null)return rootEvaluatorContext.moduleContext;
        // 単なる文脈照会では、終了間際のFiber用stateを再生成しません。
        if(auto found=cast(void*)fiber in fiberEvaluatorContexts)return (**found).moduleContext;
        return null;
    }
    private ModuleHandle globalModule_;
    private bool[string] nativeClassTypes;
    private bool[string] nativeTypeNames;
    private Value delegate(size_t)[string] arrayDefaultFactories;
    private CompletionRegistry completionRegistry_;
    private bool completionMetadataOnly;

    /// Enable before host registration. Exporting never executes user scripts.
    void enableCompletionMetadata(bool metadataOnly = false)
    {
        completionRegistry_ = new CompletionRegistry;
        completionMetadataOnly = metadataOnly;
    }
    CompletionRegistry completionRegistry() { return completionRegistry_; }
    private void recordCompletionFunction(alias declaration)(string name)
    {
        if (completionRegistry_ !is null) completionRegistry_.overload!declaration(name);
    }
    private void recordCompletionValue(T)(string name)
    {
        if (completionRegistry_ !is null) completionRegistry_.typed!T(name);
    }

    private void registerArrayDefault(T)(string name)
    {
        // コンストラクタを呼ばず、DのT.initを新しい値として反映します。
        static if (__traits(compiles, { T value; auto reflected = Value.reflect(value); }))
            arrayDefaultFactories[name] = (size_t depth) {
                T value = T.init;
                auto reflected = Value.reflect(value);
                reflected.setTypeChain([Value.from(name)]);
                return reflected;
            };
    }

    private void registerHostType(T, Seen...)()
    {
        // Callable aggregates can return or accept themselves, including cycles
        // through other callable structs. Visit each type once per traversal.
        static if (staticIndexOf!(T, Seen) < 0)
        {
            static if (isMaterializedHostRange!T)
                registerHostType!(ForeachType!T, Seen, T)();
            static if (isAggregateType!T) nativeTypeNames[hostReflectedTypeName!T] = true;
            static if (is(T == struct) && !isMaterializedHostRange!T)
                registerArrayDefault!T(hostReflectedTypeName!T);
            static if (isAggregateType!T)
                if (completionRegistry_ !is null) completionRegistry_.registerType!T();
            static if (is(T == class))
            {
                nativeClassTypes[T.stringof] = true;
                static foreach (Base; BaseClassesTuple!T)
                    nativeClassTypes[Base.stringof] = true;
            }
            else static if (isHostCallable!T)
            {
                static if (isAggregateType!(ReturnType!T))
                    registerHostType!(ReturnType!T, Seen, T)();
                static foreach (Parameter; Parameters!T)
                    static if (isAggregateType!Parameter)
                        registerHostType!(Parameter, Seen, T)();
            }
        }
    }

    this()
    {
        // New optional standard names live outside the user's global scope.
        // Existing load("int count=...") and native bind("count",...) must keep
        // working; duplicate user declarations still fail in their own scope.
        argumentPool = new ArgumentPool;
        globals = new Environment(new Environment());
        globalModule_ = new ModuleHandle(this, "<global>", globals, ModuleVisibility.global);
        moduleSearchPaths = ["?.dua", "?/init.dua"];
        installStandardLibraries(stdlibContext());
        installCoroutineLibrary();
        installRequireFunction();
    }

    private StdlibContext stdlibContext()
    {
        StdlibContext context;
        context.bindNative = (name, callback) {
            auto fn = NativeCallable.borrowing(globalModule_.name ~ "." ~ name, callback);
            fn.standardIota = name == "iota";
            bind(name, Value.fromFunction(fn));
        };
        context.bind = (name, value) => globals.define(name, value);
        context.bindFallback = (name, value) => globals.parent.define(name, value);
        context.step = () => consumeStep();
        context.buffers = argumentPool;
        context.stringify = (value) => stringify(value);
        context.typeOfValue = (args) => typeOfValue(args);
        context.measureLengthValue = (args) => measureLengthValue(args);
        context.iotaValue = (args) => iotaValue(args);
        context.setMetatableWithType = (args) => setMetatableWithType(args);
        context.invokeFunctionValue = (callable, args) => invokeFunctionValue(callable, args);
        context.mapValue = (args) => mapValue(args);
        context.filterValue = (args) => filterValue(args);
        context.tableKeyToScriptValue = (key) => tableKeyToScriptValue(key);
        context.traceback = () => evaluatorContext.callStack.view.join("\n");
        context.getGlobal = (name) => globals.get(name);
        return context;
    }

    ModuleHandle globalModule() { return globalModule_; }

    void bind(string name, Value value)
    {
        globalModule_.bind(name, value);
    }

    mixin AutoBindingAPI;
    mixin FunctionBindingAPI;

    Value opIndex(string name)
    {
        return globalModule_.get(name);
    }

    void bindType(T)(string name) if (isAggregateType!T)
    {
        bindTypeImpl!T(name, (string symbol, Value value) { bind(symbol, value); });
    }

    package(dua) Value bindFallbackType(T)(string name) if (isAggregateType!T)
    {
        Value result;
        bool metadata = !globals.contains(name);
        bindTypeImpl!T(name, (string symbol, Value value) {
            globals.parent.define(symbol, value);
            result = value;
            if (metadata && completionRegistry_ !is null) completionRegistry_.value(symbol, value);
        }, metadata);
        return result;
    }

    private void bindTypeImpl(T)(string name, void delegate(string, Value) binder, bool recordMetadata = true)
        if (isAggregateType!T)
    {
        nativeTypeNames[name] = true;
        if (completionRegistry_ !is null) completionRegistry_.registerType!T();
        if (completionMetadataOnly)
        {
            // bindType normally reads static values. The exporter needs only
            // declarations, since a zero-argument static property can run code.
            auto placeholder = Value.from(cast(Value[string]) null);
            placeholder.setTypeChain([Value.from(hostReflectedTypeName!T)]);
            binder(name, placeholder);
            if (recordMetadata) completionRegistry_.typeBinding!T(name, placeholder);
            return;
        }
        static if (is(T == class))
        {
            registerHostType!T();
            nativeClassTypes[name] = true;
        }
        Value[] typeChain;
        typeChain ~= Value.from(name);
        static if (is(T == class))
        {
            static foreach (Base; BaseClassesTuple!T)
            {
                typeChain ~= Value.from(Base.stringof);
            }
        }

        static if (is(T == struct)) registerArrayDefault!T(name);

        ReflectedCallable[] reflectedConstructors;
        static if (__traits(compiles, __traits(getOverloads, T, "__ctor")))
        {
            static foreach (ctor; __traits(getOverloads, T, "__ctor"))
            {
                static if (__traits(compiles, makeReflectedConstructor!(ctor, T)(name ~ ".new")))
                {
                    reflectedConstructors ~= makeReflectedConstructor!(ctor, T)(name ~ ".new");
                }
            }
        }

        auto buffers = argumentPool;
        auto constructor = Value.fromFunction(new NativeCallable(name ~ ".new", null,
            (scope const(Value)[] args, CallSite caller) {
            size_t argOffset = 0;
            if (args.length > 0 && args[0].kind == ValueKind.table)
            {
                if (("new" in args[0].tableValue) !is null)
                {
                    argOffset = 1;
                }
            }
            auto userArgs = args[argOffset .. $];
            ReflectedCallable matchedConstructor;
            foreach (candidate; reflectedConstructors)
            {
                if (candidate.acceptsArity(userArgs.length))
                {
                    if (matchedConstructor !is null)
                        throw new Exception(format("%s.new has multiple constructors taking %s arguments", name, userArgs.length));
                    matchedConstructor = candidate;
                }
            }
            if (matchedConstructor !is null)
            {
                // 変換中に別の引数が書き換わっても、呼出し時点の値を使う。
                // makeReflectedConstructor は引数配列を外へ渡さない。
                auto snapshot = buffers.take(userArgs.length);
                scope(exit) buffers.release(snapshot);
                snapshot[] = (cast(Value[]) userArgs)[];
                return matchedConstructor.invokeWithContext(snapshot, caller);
            }

            if (userArgs.length > 1)
                throw new Exception(format("%s.new has no constructor taking %s arguments", name, userArgs.length));
            static if (is(T == class))
            {
                static if (__traits(compiles, new T()) && !hasNoBindOverload!(T, "__ctor"))
                {
                    auto instance = new T();
                    auto reflected = Value.reflect(instance);
                    if (userArgs.length == 1)
                    {
                        if (userArgs[0].kind != ValueKind.table)
                            throw new Exception(format("%s.new init argument must be table", name));
                        foreach (key, entry; userArgs[0].tableValue)
                        {
                            Value setter;
                            if (reflected.lookupPropertySetter(key, setter))
                            {
                                enforce(setter.kind == ValueKind.function_,
                                    format("%s.new setter '%s' is not callable", name, key));
                                // Direct invoke bypasses script argument handling.
                                // Only generated field setters may borrow this slot.
                                const borrowed = setter.borrowsArguments;
                                auto setterArgs = borrowed ? buffers.take(1) : new Value[1];
                                scope(exit) if (borrowed) buffers.release(setterArgs);
                                setterArgs[0] = cast(Value) entry;
                                setter.invoke(setterArgs);
                            }
                        }
                    }
                    return reflected;
                }
                else
                {
                    enforce(false, format("%s.new requires constructor arguments", name));
                    assert(0);
                }
            }
            else static if (is(T == struct))
            {
                T instance = T.init;
                if (userArgs.length == 1)
                {
                    if (userArgs[0].kind != ValueKind.table)
                        throw new Exception(format("%s.new init argument must be table", name));
                    instance = (cast(Value) userArgs[0]).to!T();
                }
                auto reflected = Value.reflect(instance);
                reflected.setTypeChain(typeChain);
                return reflected;
            }
        }));
        auto generated = cast(NativeCallable) constructor.functionValue;
        generated.borrowsArguments = true;
        static if (canTransferStruct!T) generated.freshConstructor = true;

        Value[string] typeTable;
        Value[string] propertyGetters;
        Value[string] propertySetters;
        typeTable["name"] = Value.from(name);
        typeTable["new"] = constructor;
        static foreach (memberName; __traits(allMembers, T))
        {{
            static if (memberName != "this" && memberName != "__ctor"
                && isPublicTypeMember!(T, memberName))
            {
                static if (__traits(compiles, is(__traits(getMember, T, memberName) == enum))
                    && is(__traits(getMember, T, memberName) == enum))
                {
                    alias EnumType = __traits(getMember, T, memberName);
                    Value[string] enumTable;
                    static foreach (enumMemberName; __traits(allMembers, EnumType))
                    {
                        static if (__traits(compiles,
                            Value.fromAuto(__traits(getMember, EnumType, enumMemberName))))
                        {
                            enumTable[enumMemberName] = Value.fromAuto(
                                __traits(getMember, EnumType, enumMemberName));
                        }
                    }
                    typeTable[memberName] = Value.from(enumTable);
                }
                else static if (!hasNoBindOverload!(T, memberName) && __traits(compiles,
                    Value.fromAuto(__traits(getMember, T, memberName))))
                {
                    typeTable[memberName] = Value.fromAuto(
                        __traits(getMember, T, memberName));
                }
                static if (__traits(compiles, __traits(getOverloads, T, memberName)))
                {
                    ReflectedCallable[] staticOverloads;
                    static foreach (overload; __traits(getOverloads, T, memberName))
                    {
                        static if ((__traits(getVisibility, overload) == "public"
                            || __traits(getVisibility, overload) == "export")
                            && __traits(isStaticFunction, overload)
                            && __traits(compiles,
                            makeStaticReflectedCallable!overload(name ~ "." ~ memberName)))
                        {
                            staticOverloads ~= makeStaticReflectedCallable!overload(
                                name ~ "." ~ memberName);
                        }
                    }
                    if (staticOverloads.length == 1)
                    {
                        typeTable[memberName] = Value.fromFunction(staticOverloads[0]);
                    }
                    else if (staticOverloads.length > 1)
                    {
                        typeTable[memberName] = Value.fromFunction(
                            OverloadedReflectedCallable.generated(name ~ "." ~ memberName, staticOverloads));
                    }
                    ReflectedCallable[] staticGetters;
                    ReflectedCallable[] staticSetters;
                    foreach (overload; staticOverloads)
                    {
                        if (overload.acceptsArity(0))
                            staticGetters ~= overload;
                        if (overload.acceptsArity(1))
                            staticSetters ~= overload;
                    }
                    if (staticGetters.length == 1)
                        propertyGetters[memberName] =
                            Value.fromFunction(staticGetters[0]);
                    else if (staticGetters.length > 1)
                        propertyGetters[memberName] = Value.fromFunction(
                            OverloadedReflectedCallable.generated(name ~ "." ~ memberName ~ ".getter",
                                staticGetters));
                    if (staticSetters.length == 1)
                        propertySetters[memberName] =
                            Value.fromFunction(staticSetters[0]);
                    else if (staticSetters.length > 1)
                        propertySetters[memberName] = Value.fromFunction(
                            OverloadedReflectedCallable.generated(name ~ "." ~ memberName ~ ".setter",
                                staticSetters));
                }
            }
        }}

        auto typeValue = Value.from(typeTable);
        typeValue.setPropertyMetadata(propertyGetters, propertySetters);
        typeValue.setTypeChain(typeChain);
        // Both entries are private, newly created reference values.
        auto meta = Value.from(cast(Value[string]) null);
        meta.tableValue["__index"] = typeValue;
        meta.tableValue["__call"] = constructor;
        typeValue.tableValue["__meta"] = meta;

        binder(name, typeValue);
        if (recordMetadata && completionRegistry_ !is null) completionRegistry_.typeBinding!T(name, typeValue);
    }

    void bindNative(string name, NativeFunction callback)
    {
        globalModule_.bindNative(name, callback);
    }

    /// See ScriptModule.bindBorrowedNative.
    void bindBorrowedNative(string name, BorrowedNativeFunction callback)
    {
        globalModule_.bindBorrowedNative(name, callback);
    }

    Value run(string source)
    {
        auto result = runSafe(source);
        if (result.ok)
        {
            return result.value;
        }

        auto trace = result.stackTrace.length > 0
            ? "\nStack:\n  " ~ result.stackTrace.join("\n  ")
            : "";
        throw outcomeException(result,result.errorMessage ~ trace);
        assert(0);
    }

    Value run(string source, RunOptions options)
    {
        auto result = runSafe(source, options);
        if (result.ok)
        {
            return result.value;
        }
        throw outcomeException(result,result.errorMessage);
        assert(0);
    }

    Value runFile(string path)
    {
        auto result = runFileSafe(path);
        if (result.ok)
        {
            return result.value;
        }

        auto trace = result.stackTrace.length > 0
            ? "\nStack:\n  " ~ result.stackTrace.join("\n  ")
            : "";
        throw outcomeException(result,result.errorMessage ~ trace);
        assert(0);
    }

    Value runFile(string path, RunOptions options)
    {
        auto result = runFileSafe(path, options);
        if (result.ok)
        {
            return result.value;
        }
        throw outcomeException(result,result.errorMessage);
        assert(0);
    }

    RunOutcome runSafe(string source)
    {
        return runSafe(source, RunOptions.init);
    }

    RunOutcome runSafe(string source, RunOptions options)
    {
        return globalModule_.runSafe(source, options);
    }

    RunOutcome runFileSafe(string path)
    {
        return runFileSafe(path, RunOptions.init);
    }

    RunOutcome runFileSafe(string path, RunOptions options)
    {
        options.sourceName = path;
        try
        {
            return runSafe(readScriptFile(path), options);
        }
        catch (Exception error)
        {
            RunOutcome outcome;
            outcome.ok = false;
            auto failure = withSourceContext(error, path);
            outcome.errorMessage = failure.msg;
            outcome.diagnostic = scriptDiagnostic(failure);
            outcome.errorKind = RunErrorKind.runtime;
            return outcome;
        }
    }

    void load(string source)
    {
        auto result = loadSafe(source);
        if (result.ok)
        {
            return;
        }

        auto trace = result.stackTrace.length > 0
            ? "\nStack:\n  " ~ result.stackTrace.join("\n  ")
            : "";
        throw outcomeException(result,result.errorMessage ~ trace);
    }

    void loadFile(string path)
    {
        auto result = loadFileSafe(path);
        if (result.ok)
        {
            return;
        }

        auto trace = result.stackTrace.length > 0
            ? "\nStack:\n  " ~ result.stackTrace.join("\n  ")
            : "";
        throw outcomeException(result,result.errorMessage ~ trace);
    }

    RunOutcome loadSafe(string source)
    {
        return loadSafe(source, RunOptions.init);
    }

    RunOutcome loadSafe(string source, RunOptions options)
    {
        return globalModule_.loadSafe(source, options);
    }

    RunOutcome loadFileSafe(string path)
    {
        return loadFileSafe(path, RunOptions.init);
    }

    RunOutcome loadFileSafe(string path, RunOptions options)
    {
        options.sourceName = path;
        try
        {
            return loadSafe(readScriptFile(path), options);
        }
        catch (Exception error)
        {
            RunOutcome outcome;
            outcome.ok = false;
            auto failure = withSourceContext(error, path);
            outcome.errorMessage = failure.msg;
            outcome.diagnostic = scriptDiagnostic(failure);
            outcome.errorKind = RunErrorKind.runtime;
            return outcome;
        }
    }

    Value getGlobal(string name)
    {
        return globals.get(name);
    }

    CheckDiagnostic[] check(string source, string sourceName = "")
    {
        // 前の実行で同名tableやaliasが定義された場合も、現在の型定義を優先します。
        try
        {
            return analyzeModuleState(source, sourceName, null, null, globalModule_.boundModule).diagnostics;
        }
        catch (Exception error)
        {
            return [CheckDiagnostic(0, 0, error.msg)];
        }
    }

    private string[] nullableHostClassTypes()
    {
        string[] result;
        foreach (name; nativeClassTypes.byKey)
            if (typeAllowsNull(name)) result ~= name;
        return result;
    }

    ScriptDiagnostic diagnostic(Throwable error)
    {
        return scriptDiagnostic(error);
    }

    Value call(string functionName, scope const(Value)[] args = [])
    {
        return globalModule_.call(functionName, args);
    }

    private Value callInModule(ModuleHandle handle, string functionName, scope const(Value)[] args)
    {
        auto callable = handle.get(functionName);
        // valueCopy 内での再入より先に、呼出し元の全要素を確定する。
        if (!args.length) return invokeFunctionValue(callable, null);
        auto copiedArgs = positionalArguments(callable, args.length);
        copiedArgs[] = (cast(Value[]) args)[];
        return invokeFunctionValue!true(callable, copiedArgs);
    }

    private RunOutcome runInEnvironmentSafe(string source, Environment environment, RunOptions options,
        BoundModule previous = null, ModuleHandle ownerModule = null)
    {
        auto previousSource = evaluatorContext.sourceName;
        auto previousText=evaluatorContext.sourceText;auto previousHasText=evaluatorContext.hasSourceText;
        evaluatorContext.sourceText=source;evaluatorContext.hasSourceText=true;
        scope(exit){evaluatorContext.sourceText=previousText;evaluatorContext.hasSourceText=previousHasText;}
        evaluatorContext.sourceName = options.sourceName;
        scope (exit) evaluatorContext.sourceName = previousSource;
        evaluatorContext.callStack.clear();
        evaluatorContext.lastErrorStack = null;
        evaluatorContext.currentRunOptions = options;
        evaluatorContext.executedSteps = 0;
        scope (exit) evaluatorContext.currentRunOptions = RunOptions.init;
        RunOutcome outcome;
        try
        {
            auto sourceKey = options.sourceName.length ? canonicalModulePath(options.sourceName) : "";
            auto analyzer = moduleAnalyzer(true);
            auto bound = analyzer.bind(source, options.sourceName, sourceKey, previous);
            if (options.typeCheck)
            {
                ModuleAnalysis analysis;
                analysis.root = bound; analysis.modules = analyzer.modules;
                auto typeDiagnostics = checkModuleGraph(analysis, nullableHostClassTypes(), nativeTypeNames.keys);
                if (typeDiagnostics.length)
                {
                    auto diagnostic = typeDiagnostics[0];
                    auto error = new SourceException(format("Type check failed at %s:%s: %s",
                        diagnostic.line, diagnostic.column, diagnostic.message));
                    error.diagnostic.line = diagnostic.line; error.diagnostic.column = diagnostic.column;
                    error.diagnostic.sourceName = diagnostic.sourceName;
                    error.diagnostic.sourceText = diagnostic.sourceText; error.diagnostic.hasSourceText = true;
                    throw error;
                }
            }
            auto program = bound.program;
            if (ownerModule !is null)
            {
                // This private run/load root is reused only as the input to
                // the next bind. Keep its key, type declarations and imports'
                // dependency graph. Escaping functions own their bodies and
                // diagnostic sources. analyzeModule returns an independent root.
                bound.program = null;
                bound.source = null;
                bound.sourceName = null;
                bound.imports = null;
                bound.exports = null;
                bound.typeConstructions = null;
                bound.publicTypes = null;
                ownerModule.boundModule = bound;
            }
            if(program.hasInstanceDeclarations){
                auto statement=program.firstInstanceDeclaration;
                throw locatedException("instance declarations require a source module definition, not run/load",
                    statement is null ? 0 : statement.line,statement is null ? 0 : statement.column);
            }
            if (!environment.hasStorage()) environment.reserveSlots(planScope(program.statements));
            auto result = executeStatements(program.statements, environment);
            outcome.ok = true;
            outcome.value = result.lastValue;
            outcome.errorKind = RunErrorKind.none;
            outcome.stepsExecuted = evaluatorContext.executedSteps;
            return outcome;
        }
        catch (Exception error)
        {
            outcome.ok = false;
            auto failure = withSourceContext(error, options.sourceName);
            outcome.errorMessage = failure.msg;
            outcome.diagnostic = scriptDiagnostic(failure);
            outcome.stackTrace = evaluatorContext.lastErrorStack.length > 0 ? evaluatorContext.lastErrorStack.dup : evaluatorContext.callStack.snapshot();
            outcome.errorKind = cast(StepLimitException) error !is null
                ? RunErrorKind.stepLimit
                : cast(CallDepthLimitException) error !is null
                    ? RunErrorKind.callDepthLimit : RunErrorKind.runtime;
            if(!outcome.diagnostic.hasSourceText && outcome.diagnostic.sourceName == options.sourceName){outcome.diagnostic.sourceText=source;outcome.diagnostic.hasSourceText=true;}
            outcome.stepsExecuted = evaluatorContext.executedSteps;
            return outcome;
        }
    }

    private void consumeStep()
    {
        ++evaluatorContext.executedSteps;
        auto maximum = evaluatorContext.currentRunOptions.limits.maxSteps;
        if (maximum != 0 && evaluatorContext.executedSteps > maximum)
            throw new StepLimitException(maximum);
    }

    private void registerTypeAlias(Statement statement, Environment environment=null)
    {
        auto registryName = "__dua_type_" ~ statement.name;
        enforce(statement.scopedType || globals.find(registryName) is null,
            format("Type alias '%s' is already defined", statement.name));
        Value[string] definition;
        if (statement.declaredType == "table")
        {
            definition["isTable"] = Value.from(true);
            Value[string] fields;
            Value[string] defaults;
            Value[] defaultOrder;
            Value[] typeChain = [Value.from(statement.name)];
            foreach (baseName; statement.names)
            {
                auto base = findTypeDefinition(baseName);
                enforce(base !is null && base.kind == ValueKind.table
                    && base.tableValue["isTable"].truthy(),
                    format("Base type '%s' must be a previously declared table type", baseName));
                foreach (fieldName, fieldType; base.tableValue["fields"].tableValue)
                {
                    enforce((fieldName in fields) is null,
                        format("Inherited field '%s' conflicts in type '%s'", fieldName, statement.name));
                    fields[fieldName] = fieldType;
                }
                if (auto inherited = "fieldDefaults" in base.tableValue) {
                    foreach (name, factory; inherited.tableValue) defaults[name] = factory;
                    defaultOrder ~= base.tableValue["defaultOrder"].arrayValue;
                }
                foreach (chainName; base.tableValue["chain"].arrayValue)
                {
                    if (!typeChain.canFind(chainName)) typeChain ~= chainName;
                }
            }
            foreach (index, fieldName; statement.parameters)
            {
                enforce((fieldName in fields) is null,
                    format("Field '%s' conflicts in type '%s'", fieldName, statement.name));
                fields[fieldName] = Value.from(statement.parameterTypes[index]);
                if (index < statement.memberDefaults.length && statement.memberDefaults[index] !is null) {
                    defaults[fieldName] = Value.fromFunction(new MemberDefaultCallable(this, environment,
                        statement.memberDefaults[index], statement.publicTypeName ~ "." ~ fieldName, statement.parameterTypes[index]));
                    defaultOrder ~= Value.from(fieldName);
                }
            }
            if (defaults.length) {
                definition["fieldDefaults"] = Value.from(defaults);
                definition["defaultOrder"] = Value.from(defaultOrder);
            }
            definition["fields"] = Value.from(fields);
            definition["chain"] = Value.from(typeChain);
        }
        else
        {
            definition["isTable"] = Value.from(false);
            Value[] alternatives;
            foreach (name; statement.names) alternatives ~= Value.from(name);
            definition["alternatives"] = Value.from(alternatives);
        }
        auto definitionValue=Value.from(definition);
        attachDeclarationMetatable(definitionValue,statement,environment);
        if (statement.scopedType && globals.find(registryName) !is null)
            globals.assign(registryName, definitionValue);
        else globals.define(registryName, definitionValue);
    }

    private void registerStructType(Statement statement, Environment environment, Environment evaluationEnvironment)
    {
        enforce(statement.scopedType || !globals.contains("__dua_type_" ~ statement.name),
            format("Type '%s' is already defined", statement.name));
        // One index per name serves both the public field table and the
        // instance insertion order. Repeated names keep the last type.
        size_t[string] indices;
        foreach (i, name; statement.parameters) indices[name] = i;
        auto fields = Value.from(cast(Value[string]) null);
        ushort[] small;
        size_t[] wide;
        const unique = indices.length;
        if (statement.parameters.length > 1)
        {
            if (statement.parameters.length <= ushort.max + 1) small.length = unique;
            else wide.length = unique;
        }
        size_t position;
        foreach (name, index; indices)
        {
            fields.tableValue[name] = Value.from(statement.parameterTypes[index]);
            if (small.length) small[position++] = cast(ushort) index;
            else if (wide.length) wide[position++] = index;
        }
        Value[] chain = [Value.from(statement.name)];
        Value[string] definition;
        definition["isTable"] = Value.from(true);
        definition["isStruct"] = Value.from(true);
        definition["fields"] = fields;
        definition["chain"] = Value.from(chain);
        const stableOrder = Value.sameFieldOrder(indices, fields.tableValue);
        auto registry = "__dua_type_" ~ statement.name;
        auto definitionValue=Value.from(definition);
        attachDeclarationMetatable(definitionValue,statement,evaluationEnvironment);
        if (statement.scopedType && globals.find(registry) !is null) globals.assign(registry, definitionValue);
        else globals.define(registry, definitionValue);

        auto typeName = statement.name;
        // Keep the original fields handle, including later edits to its
        // entries. Replacing the registry's fields slot cannot rebind it.
        auto constraintFields = definition["fields"];
        auto names = statement.parameters.dup;
        auto types = statement.parameterTypes.dup;
        Value[string] defaults;
        foreach (i, name; statement.parameters)
        {
            if (i < statement.memberDefaults.length && statement.memberDefaults[i] !is null)
                defaults[name] = Value.fromFunction(new MemberDefaultCallable(this, evaluationEnvironment,
                    statement.memberDefaults[i], statement.publicTypeName ~ "." ~ name, types[i]));
        }
        string fieldName(size_t i)
        {
            if (names.length == 1) return names[0];
            return names[small.length ? small[i] : wide[i]];
        }

        Value beginInstance()
        {
            // Each call owns its final map, also during recursive defaults.
            auto result = Value.fromStruct(null);
            foreach (i; 0 .. unique) result.tableValue[fieldName(i)] = Value.init;
            return result;
        }

        Value finishInstance(Value result)
        {
            foreach (i; 0 .. unique)
            {
                auto entry = fieldName(i) in result.tableValue;
                *entry = entry.valueCopy();
            }
            result.inheritDeclaredMetatable(definitionValue);
            result.setTypeChain(chain);
            attachNonNullFields(result, constraintFields);
            return result;
        }

        arrayDefaultFactories[typeName] = (size_t depth) {
            auto result = beginInstance();
            foreach (i, name; names)
            {
                auto factory = name in defaults;
                auto value = factory !is null ? invokeFunctionValue(*factory, []) : defaultArrayElement(types[i], depth + 1);
                auto prepared = prepareContainerValue(value, types[i]);
                enforce(valueMatchesType(prepared, types[i]), "Array default expected " ~ types[i]);
                result.tableValue[name] = prepared.valueCopy();
            }
            return finishInstance(result);
        };
        // Values are copied into the instance. No address of an argument slot escapes.
        auto constructor = Value.fromFunction(NativeCallable.borrowing(typeName, (scope const(Value)[] args) {
            auto tableForm = args.length == 1 && args[0].kind == ValueKind.table;
            enforce(tableForm || args.length <= names.length,
                format("%s expects at most %s field arguments or one initializer table", typeName, names.length));
            // 必須不足では既定式の副作用を起こさず、明示nullは欠落と区別します。
            foreach (i, name; names) {
                auto supplied = tableForm ? (name in args[0].tableValue) !is null : i < args.length;
                enforce(supplied || (name in defaults) !is null, format("%s initializer is missing '%s'", typeName, name));
            }
            auto result = beginInstance();
            foreach (i, name; names)
            {
                auto field = tableForm ? name in args[0].tableValue : null;
                auto supplied = tableForm ? field !is null : i < args.length;
                auto value = supplied ? (tableForm ? cast(Value)*field : cast(Value)args[i])
                    : invokeFunctionValue(defaults[name], []);
                auto prepared = prepareContainerValue(value, types[i]);
                enforce(valueMatchesType(prepared, types[i]),
                    typeMismatchMessage(types[i], format("%s.%s expected %s", typeName, name, types[i])));
                result.tableValue[name] = prepared.valueCopy();
            }
            return finishInstance(result);
        }));
        // The declaration and the instance both insert in indices.byKey
        // order. Only a fixed point can skip the call boundary's reinsertion.
        auto generated = cast(NativeCallable) constructor.functionValue;
        generated.fieldOrder = stableOrder ? NativeCallable.FieldOrder.stable : NativeCallable.FieldOrder.check;
        if (statement.scopedType) environment.define(statement.publicTypeName, constructor);
        else globals.define(typeName, constructor);
    }

    private void attachDeclarationMetatable(ref Value definition,Statement statement,Environment environment){
        if(statement.metatableReference is null)return;
        auto meta=evaluate(statement.metatableReference,environment);
        enforce(meta.kind==ValueKind.table && !meta.isClassReference,
            "Type with requires a non-null script metatable");
        definition.declareMetatable(meta);
    }

    private Value* findTypeDefinition(string name)
    {
        auto definition = findTypeDefinitionEntry(name);
        if (definition is null) return null;
        // globalの通常値で内部名が占有されても、型処理をRangeErrorで終了させません。
        enforce(definition.kind == ValueKind.table && !definition.isClassReference,
            "Invalid type metadata for '" ~ name ~ "'");
        auto isTable = "isTable" in definition.tableValue;
        enforce(isTable !is null && isTable.kind == ValueKind.boolean,
            "Invalid type metadata for '" ~ name ~ "'");
        if (isTable.booleanValue)
        {
            auto fields = "fields" in definition.tableValue;
            enforce(fields !is null && fields.kind == ValueKind.table && !fields.isClassReference,
                "Invalid type fields for '" ~ name ~ "'");
            foreach (field; fields.tableValue.byValue)
                enforce(field.kind == ValueKind.string_, "Invalid type field for '" ~ name ~ "'");
        }
        auto names = (isTable.booleanValue ? "chain" : "alternatives") in definition.tableValue;
        enforce(names !is null && names.kind == ValueKind.array,
            "Invalid type names for '" ~ name ~ "'");
        foreach (entry; names.arrayValue)
            enforce(entry.kind == ValueKind.string_, "Invalid type name for '" ~ name ~ "'");
        return definition;
    }

    private Value* findTypeDefinitionEntry(string name)
    {
        // Common spellings need neither concatenation nor a cache lookup.
        // Still consult globals: even these registry entries can be rebound.
        switch (name)
        {
            static foreach (builtin; ["", "auto", "any", "void", "null", "bool",
                "byte", "ubyte", "short", "ushort", "int", "uint", "long", "ulong",
                "float", "double", "real", "string", "array", "table", "associativeArray"])
            {
                case builtin: return globals.find("__dua_type_" ~ builtin);
            }
            default: break;
        }
        if (auto cached = name in typeRegistryNames) return globals.find(*cached);

        enum prefix = "__dua_type_";
        auto registryName = prefix ~ name;
        // Lexer names may be slices of whole source files. Borrow only from
        // the synthesized spelling, and bound both dimensions of this cache.
        if (name.length <= 256)
        {
            if (typeRegistryNames.length >= 256) typeRegistryNames.clear();
            typeRegistryNames[registryName[prefix.length .. $]] = registryName;
        }
        return globals.find(registryName);
    }

    private string resolveContainerType(string name, size_t depth = 0)
    {
        enforce(depth < 64, "Cyclic or excessively nested container type");
        string nonNullInner;
        if (splitNonNullType(name, nonNullInner)) return nonNullType(resolveContainerType(nonNullInner, depth + 1));
        if (auto definition = findTypeDefinition(name))
            if (!definition.tableValue["isTable"].truthy())
            {
                auto alternatives = definition.tableValue["alternatives"].arrayValue;
                if (alternatives.length == 1)
                    return resolveContainerType(alternatives[0].toHostString(), depth + 1);
            }
        string element, key;
        if (splitContainerType(name, element, key))
        {
            auto resolvedElement = resolveContainerType(element, depth + 1);
            auto resolvedKey = key.length ? resolveContainerType(key, depth + 1) : "";
            if (resolvedElement != element || resolvedKey != key)
                return resolvedElement ~ "[" ~ resolvedKey ~ "]";
        }
        return name;
    }

    private Value defaultArrayElement(string typeName, size_t depth = 0)
    {
        enforce(depth < 64, "Cyclic or excessively nested array default type");
        typeName = resolveContainerType(typeName);
        if (!typeName.length) return Value.nullValue();
        string inner;
        if (splitNonNullType(typeName, inner))
        {
            auto value = defaultArrayElement(inner, depth + 1);
            enforce(!value.isNullReference, "Array element type has no non-null default: " ~ typeName);
            return value;
        }
        if (isStringLiteralType(typeName)) return Value.from(parseJSON(typeName).str);
        switch (typeName)
        {
            case "byte", "ubyte", "short", "ushort", "int", "uint", "long", "ulong": return Value.from(0);
            case "float", "double", "real": return Value.from(double.nan);
            case "bool": return Value.from(false);
            case "string": return Value.from("");
            default: break;
        }
        if (typeAllowsNull(typeName)) return prepareContainerValue(Value.nullValue(), typeName);
        if (auto factory = typeName in arrayDefaultFactories) return (*factory)(depth);
        enforce(false, "Array element type has no unambiguous default: " ~ typeName);
        assert(0);
    }

    private static size_t checkedArrayLength(ulong count)
    {
        enforce(count <= size_t.max / Value.sizeof,
            "Array length exceeds the addressable allocation size");
        return cast(size_t) count;
    }

    private Value resizeScriptArray(Value original, Value requested)
    {
        enforce(requested.kind == ValueKind.integer, "Array length must be an integer");
        enforce(requested.integerValue >= 0, "Array length must be non-negative");
        auto length = checkedArrayLength(cast(ulong) requested.integerValue);
        auto oldLength = original.arrayValue.length;
        if (length == oldLength) return original;
        Value[] elements;
        if (length < oldLength) elements = original.arrayValue[0 .. length];
        else
        {
            // 分岐を勝手に選ばない。縮小だけなら全体unionの既存の制約を維持できます。
            enforce(original.arrayValidation is null || !original.arrayValidation.localTypes.length,
                "Cannot grow an array with whole-array union constraints; use an explicitly typed array");
            // 失敗途中でaliasの領域を書き換えないよう、拡張先は独立して準備します。
            elements.length = length;
            foreach (index; 0 .. oldLength) elements[index] = original.arrayValue[index].valueCopy();
            auto defaultType = original.arrayElementType.length ? original.arrayElementType : original.arrayDefaultType;
            foreach (index; oldLength .. length)
            {
                consumeStep();
                // Fresh slots already contain null. Respect a rebound empty type name.
                if (!defaultType.length && findTypeDefinitionEntry(defaultType) is null) continue;
                auto value = defaultArrayElement(defaultType);
                if (original.arrayElementType.length)
                    enforce(valueMatchesType(value, original.arrayElementType), "Array default expected " ~ original.arrayElementType);
                elements[index] = value.valueCopy();
                // Reuse only an immutable scalar default with no registry
                // override. Factories and aggregate copies still run per slot.
                if (index == oldLength && index + 1 < length
                    && (value.kind == ValueKind.integer || value.kind == ValueKind.floating
                        || value.kind == ValueKind.boolean || value.kind == ValueKind.string_)
                    && isBuiltinTypeName(defaultType) && findTypeDefinitionEntry(defaultType) is null)
                {
                    foreach (i; index + 1 .. length) consumeStep();
                    elements[index + 1 .. $] = value;
                    break;
                }
            }
        }
        auto result = original.resizedArrayHandle(elements);
        if (original.arrayValidation !is null)
            foreach (types; original.arrayValidation.localTypes) result = prepareUnionArray(result, types);
        return result;
    }

    // Only numeric promotion is implicit. Test the entire union before
    // converting so int|double and double|int both preserve integer values.
    private bool hasFloatingPromotion(string typeName, size_t depth = 0)
    {
        if (depth >= 64) return false;
        typeName = resolveContainerType(typeName);
        string inner;
        if (splitNonNullType(typeName, inner)) return hasFloatingPromotion(inner, depth + 1);
        if (typeName == "double" || typeName == "float" || typeName == "real") return true;
        if (auto definition = findTypeDefinition(typeName))
            if (!definition.tableValue["isTable"].truthy())
                foreach (alternative; definition.tableValue["alternatives"].arrayValue)
                    if (hasFloatingPromotion(alternative.toHostString(), depth + 1)) return true;
        return false;
    }

    private enum ArrayOrigin { sharedInput, freshResult, literal }

    private Value prepareContainerValue(Value value, string typeName, ArrayOrigin origin = ArrayOrigin.sharedInput)
    {
        typeName = resolveContainerType(typeName);
        string nonNullInner;
        if (splitNonNullType(typeName, nonNullInner))
        {
            enforce(!value.isNullReference, typeMismatchMessage(typeName, "Non-nullable type expected " ~ typeName ~ " but got null"));
            return prepareContainerValue(value, nonNullInner, origin);
        }
        if (value.kind == ValueKind.integer && hasFloatingPromotion(typeName)
            && !valueMatchesType(value, typeName))
            return Value.from(cast(double) value.integerValue);
        if (value.kind == ValueKind.null_)
        {
            auto target = nullContainerTarget(typeName);
            string element, key;
            if (target == "array")
            {
                auto result = Value.nullArray();
                return typeName != target && (hasLiteralConstraint(typeName) || hasNonNullConstraint(typeName))
                    ? prepareUnionArray(result, typeName) : result;
            }
            if (target == "associativeArray") return Value.nullAssociativeArray();
            if (splitContainerType(target, element, key))
            {
                if (key.length) return Value.nullAssociativeArray(element, key);
                auto result = Value.nullArray(element);
                if (typeName != target && (hasLiteralConstraint(typeName) || hasNonNullConstraint(typeName)))
                    result = prepareUnionArray(result, typeName);
                return result;
            }
            return value;
        }
        string elementType, keyType;
        if (!splitContainerType(typeName, elementType, keyType))
        {
            if (value.kind == ValueKind.array && (hasLiteralConstraint(typeName) || hasNonNullConstraint(typeName)))
            {
                if (value.arrayUnionType == typeName)
                {
                    enforce(valueMatchesType(value, typeName),
                        typeMismatchMessage(typeName, "Array expected " ~ typeName));
                    return value;
                }
                return prepareUnionArray(copyUnionArray(value), typeName);
            }
            return value;
        }
        if (keyType.length == 0)
        {
            enforce(value.kind == ValueKind.array, "Expected array for " ~ typeName);
            // 同じ型のハンドル代入では要素を複製せず、既存データを共有します。
            if (value.arrayElementType == elementType) return value;
            if (value.isNullContainer) return Value.nullArray(elementType);
            // Normalize in place only for a just-evaluated literal. Nested
            // elements can still be aliases and follow the normal copy path.
            Value[] elements;
            if (origin != ArrayOrigin.sharedInput) elements = value.arrayValue;
            else elements.length = value.arrayValue.length;
            foreach (index, element; value.arrayValue)
            {
                auto prepared = prepareContainerValue(element, elementType);
                enforce(valueMatchesType(prepared, elementType),
                    typeMismatchMessage(elementType, "Array element expected " ~ elementType));
                elements[index] = prepared;
            }
            return Value.fromOwnedArray(elements, elementType, origin == ArrayOrigin.literal);
        }
        // [] may initialize an empty typed AA; {} remains a distinct table.
        if (value.kind == ValueKind.array && value.arrayValue.length == 0)
            value = Value.associativeArray();
        enforce(value.kind == ValueKind.associativeArray, "Expected associative array for " ~ typeName);
        if (value.associativeKeyType == keyType && value.associativeValueType == elementType)
            return value;
        enforce(value.associativeKeyType == "any" || value.associativeKeyType == keyType,
            "Incompatible associative array key type for " ~ typeName);
        enforce(value.associativeValueType == "any" || value.associativeValueType == elementType,
            "Incompatible associative array value type for " ~ typeName);
        auto result = Value.associativeArray(elementType, keyType);
        result.reserveAssociative(value.associativeEntries.length);
        foreach (entry; value.associativeEntries)
        {
            auto key = prepareContainerValue(cast(Value) entry.key, keyType);
            auto element = prepareContainerValue(cast(Value) entry.value, elementType);
            enforce(valueMatchesType(key, keyType),
                typeMismatchMessage(keyType, "Associative array key expected " ~ keyType));
            enforce(valueMatchesType(element, elementType),
                typeMismatchMessage(elementType, "Associative array value expected " ~ elementType));
            result.associativeSet(key, element);
        }
        return result;
    }

    // 型注釈の準備では既存の配列注釈と同様に値をコピーし、元の未検査aliasを残しません。
    private Value copyUnionArray(Value value, bool keepValidated = false)
    {
        Value[UnionArrayIdentity] copies;
        return copyUnionArray(value, copies, keepValidated);
    }

    private Value copyUnionArray(Value value, ref Value[UnionArrayIdentity] copies, bool keepValidated)
    {
        if (value.kind != ValueKind.array) return value;
        if (keepValidated && value.arrayValidation !is null) return value;
        auto identity = UnionArrayIdentity(value.arrayValue.ptr, value.arrayValue.length);
        if (auto copied = identity in copies) return *copied;
        Value result = value.isNullContainer ? Value.nullArray(value.arrayElementType) : Value.init;
        result.kind = ValueKind.array;
        result.arrayValue.length = value.arrayValue.length;
        // 子を辿る前に登録し、共有参照・循環参照を同じコピーへ結びます。
        copies[identity] = result;
        foreach (index, element; value.arrayValue)
            result.arrayValue[index] = copyUnionArray(element, copies, keepValidated).valueCopy();
        return result;
    }

    private Value prepareUnionArray(Value value, string typeName)
    {
        value.arrayUnionType = typeName;
        return prepareUnionArray(value, [typeName]);
    }

    private bool matchesUnionArrayTypes(Value value, string[] types)
    {
        foreach (typeName; types) if (valueMatchesType(value, typeName)) return true;
        return false;
    }

    // 各分岐の要素型を集め、最初に一致した分岐へ固定しません。
    private string[] unionArrayElementTypes(string[] types, size_t depth = 0)
    {
        if (depth >= 64) return ["any"];
        string[] result;
        foreach (typeName; types)
        {
            auto resolved = resolveContainerType(typeName);
            string nonNullInner;
            while (splitNonNullType(resolved, nonNullInner)) resolved = nonNullInner;
            if (resolved == "any" || resolved == "auto" || resolved == "array") return ["any"];
            string element, key;
            if (splitContainerType(resolved, element, key) && !key.length) result ~= element;
            else if (auto definition = findTypeDefinition(resolved))
            {
                if (!definition.tableValue["isTable"].truthy())
                {
                    string[] alternatives;
                    foreach (candidate; definition.tableValue["alternatives"].arrayValue)
                        alternatives ~= candidate.toHostString();
                    result ~= unionArrayElementTypes(alternatives, depth + 1);
                }
            }
        }
        return result;
    }

    private Value prepareUnionArray(Value value, string[] types)
    {
        if (types.canFind("any") || types.canFind("auto")) return value;
        enforce(matchesUnionArrayTypes(value, types), "Array expected " ~ types.join(" | "));
        if (value.arrayValidation is null) value.arrayValidation = new ArrayValidation;
        auto key = types.join("\0");
        if (value.arrayValidation.hasConstraint(key)) return value;
        auto root = value;
        void delegate() check = () { enforce(matchesUnionArrayTypes(root, types), "Array expected " ~ types.join(" | ")); };
        void delegate() refresh;
        refresh = () {
            bool[ArrayValidation] visited;
            attachUnionArrayValidation(root, check, refresh, types, visited);
        };
        // 切り離された内配列にも自身の制約と更新役を残します。
        root.arrayValidation.addConstraint(key, types, check, refresh);
        refresh();
        return root;
    }

    private void attachUnionArrayValidation(ref Value value, void delegate() check,
        void delegate() refresh, string[] types, ref bool[ArrayValidation] visited)
    {
        if (value.kind != ValueKind.array) return;
        if (value.arrayValidation is null) value.arrayValidation = new ArrayValidation;
        if (value.arrayValidation in visited) return;
        visited[value.arrayValidation] = true;
        value.arrayValidation.add(check, refresh);
        auto elementTypes = unionArrayElementTypes(types);
        foreach (ref element; value.arrayValue)
        {
            if (element.kind != ValueKind.array) continue;
            element = prepareUnionArray(element, elementTypes);
            attachUnionArrayValidation(element, check, refresh, elementTypes, visited);
        }
    }

    private bool typeAllowsNull(string typeName, size_t depth = 0)
    {
        if (depth >= 64) return false;
        string nonNullInner;
        if (splitNonNullType(typeName, nonNullInner)) return false;
        if (typeName == "auto" || typeName == "any" || typeName == "null" || typeName == "void")
            return true;
        if (typeName == "table" || typeName == "array" || typeName == "associativeArray") return true;
        string elementType, keyType;
        if (splitContainerType(typeName, elementType, keyType)) return true;
        if (isBuiltinTypeName(typeName)
            || canFind(typeName, " delegate(")) return false;
        auto definition = findTypeDefinition(typeName);
        if (definition is null) return (typeName in nativeClassTypes) !is null;
        if (definition.tableValue["isTable"].booleanValue)
        {
            auto isStruct = "isStruct" in definition.tableValue;
            return isStruct is null || !isStruct.truthy();
        }
        foreach (alternative; definition.tableValue["alternatives"].arrayValue)
            if (typeAllowsNull(alternative.stringValue, depth + 1)) return true;
        return false;
    }

    private bool hasLiteralConstraint(string typeName, size_t depth = 0)
    {
        if (depth >= 64) return false;
        if (isStringLiteralType(typeName)) return true;
        string element, key;
        if (splitContainerType(typeName, element, key))
            return hasLiteralConstraint(element, depth + 1) || (key.length && hasLiteralConstraint(key, depth + 1));
        auto definition = findTypeDefinition(typeName);
        if (definition is null || definition.tableValue["isTable"].truthy()) return false;
        foreach (alternative; definition.tableValue["alternatives"].arrayValue)
            if (hasLiteralConstraint(alternative.toHostString(), depth + 1)) return true;
        return false;
    }

    private bool hasNonNullConstraint(string typeName, size_t depth = 0)
    {
        if (depth >= 64) return false;
        string inner, element, key;
        if (splitNonNullType(typeName, inner)) return true;
        if (splitContainerType(typeName, element, key))
            return hasNonNullConstraint(element, depth + 1) || (key.length && hasNonNullConstraint(key, depth + 1));
        auto definition = findTypeDefinition(typeName);
        if (definition is null || definition.tableValue["isTable"].truthy()) return false;
        foreach (alternative; definition.tableValue["alternatives"].arrayValue)
            if (hasNonNullConstraint(alternative.toHostString(), depth + 1)) return true;
        return false;
    }

    // nullable な候補が同じコンテナ種別に決まる場合だけ型付き null ハンドルへ準備します。
    private string nullContainerTarget(string typeName, size_t depth = 0)
    {
        if (depth >= 64) return "";
        typeName = resolveContainerType(typeName);
        string inner, element, key;
        if (splitNonNullType(typeName, inner)) return "";
        if (typeName == "array" || typeName == "associativeArray"
            || splitContainerType(typeName, element, key)) return typeName;
        auto definition = findTypeDefinition(typeName);
        if (definition is null || definition.tableValue["isTable"].truthy()) return "";
        string target;
        foreach (member; definition.tableValue["alternatives"].arrayValue)
        {
            auto type = member.toHostString();
            if (!typeAllowsNull(type) || type == "null" || type == "void") continue;
            auto candidate = nullContainerTarget(type, depth + 1);
            if (!candidate.length) return "";
            if (!target.length) target = candidate;
            else if (target != candidate)
            {
                string a, ak, b, bk;
                auto arrays = (target == "array" || (splitContainerType(target, a, ak) && !ak.length))
                    && (candidate == "array" || (splitContainerType(candidate, b, bk) && !bk.length));
                if (!arrays) return "";
                target = "array";
            }
        }
        return target;
    }

    private bool needsBindingValidator(string typeName)
    {
        // Host code may replace even a built-in registry entry between declarations.
        if ((typeName.length == 0 || isBuiltinTypeName(typeName))
            && findTypeDefinitionEntry(typeName) is null)
            return typeName == "array" || typeName == "associativeArray"
                || typeName == "float" || typeName == "double" || typeName == "real";

        string element, key;
        return splitContainerType(resolveContainerType(typeName), element, key)
            || hasLiteralConstraint(typeName) || hasNonNullConstraint(typeName)
            || hasContainerConstraint(typeName) || hasFloatingPromotion(typeName);
    }

    private bool hasContainerConstraint(string typeName)
    {
        typeName = resolveContainerType(typeName);
        string inner;
        while (splitNonNullType(typeName, inner)) typeName = inner;
        return nullContainerTarget(typeName).length > 0;
    }

    private void attachNonNullFields(Value value, Value fields)
    {
        foreach (name, fieldType; fields.tableValue)
        {
            auto type = fieldType.toHostString();
            if (hasNonNullConstraint(type) || hasContainerConstraint(type) || hasFloatingPromotion(type))
                value.addFieldConstraint(name, type, containerValidator(type));
        }
    }

    private Value constructNamedTable(string typeName, Value value)
    {
        string target = typeName;
        size_t depth;
        Value* definition;
        while (true)
        {
            enforce(depth++ < 64, "Cyclic named table construction type");
            string inner;
            if (splitNonNullType(target, inner)) { target = inner; continue; }
            enforce(!isBuiltinTypeName(target), "Named table construction requires a declared table type: " ~ typeName);
            definition = findTypeDefinition(target);
            enforce(definition !is null, "Unknown named table type '" ~ typeName ~ "'");
            if (definition.tableValue["isTable"].truthy()) break;
            auto alternatives = definition.tableValue["alternatives"].arrayValue;
            enforce(alternatives.length == 1, "Named table construction cannot target a union: " ~ typeName);
            target = alternatives[0].toHostString();
        }
        auto structFlag = "isStruct" in definition.tableValue;
        enforce(structFlag is null || !structFlag.truthy(), "Named table construction requires table, not struct: " ~ typeName);
        if (auto defaults = "fieldDefaults" in definition.tableValue) {
            foreach (name; definition.tableValue["fields"].tableValue.byKey)
                enforce((name in value.tableValue) !is null || (name in defaults.tableValue) !is null,
                    "Named table '" ~ typeName ~ "' initializer is missing '" ~ name ~ "'");
            foreach (entry; definition.tableValue["defaultOrder"].arrayValue) {
                auto name = entry.toHostString();
                if ((name in value.tableValue) is null)
                    value.tableValue[name] = invokeFunctionValue(defaults.tableValue[name], []).valueCopy();
            }
        }
        foreach (fieldName, fieldType; definition.tableValue["fields"].tableValue)
        {
            auto field = fieldName in value.tableValue;
            enforce(field !is null, "Named table '" ~ typeName ~ "' initializer is missing '" ~ fieldName ~ "'");
            auto prepared = prepareContainerValue(*field, fieldType.toHostString());
            enforce(valueMatchesType(prepared, fieldType.toHostString()),
                typeMismatchMessage(fieldType.toHostString(), "Named table field '" ~ fieldName ~ "' expected " ~ fieldType.toHostString()));
            *field = prepared.valueCopy();
        }
        value.setExplicitTableType(target, definition.tableValue["chain"].arrayValue);
        value.inheritDeclaredMetatable(*definition);
        attachNonNullFields(value, definition.tableValue["fields"]);
        return value;
    }

    // 成功する型判定には介入せず、不一致が確定した境界でだけ未解決名を説明します。
    private string unknownRuntimeType(string name, size_t depth = 0)
    {
        if (depth >= 64 || name.length == 0 || isBuiltinTypeName(name) || isStringLiteralType(name)) return "";
        string inner, element, key;
        if (splitNonNullType(name, inner)) return unknownRuntimeType(inner, depth + 1);
        if (splitContainerType(name, element, key))
        {
            auto unknown = unknownRuntimeType(element, depth + 1);
            return unknown.length ? unknown : unknownRuntimeType(key, depth + 1);
        }
        // delegate の署名は呼出し時の各境界で検査し、ここでは値種別の不一致を維持します。
        if (canFind(name, " delegate(")) return "";
        if (auto definition = findTypeDefinition(name))
        {
            if (!definition.tableValue["isTable"].truthy())
                foreach (alternative; definition.tableValue["alternatives"].arrayValue)
                {
                    auto unknown = unknownRuntimeType(alternative.toHostString(), depth + 1);
                    if (unknown.length) return unknown;
                }
            return "";
        }
        if ((name in nativeClassTypes) !is null || (name in nativeTypeNames) !is null) return "";
        return name;
    }

    private string typeMismatchMessage(string name, string fallback)
    {
        auto unknown = unknownRuntimeType(name);
        return unknown.length ? "Unknown type '" ~ unknown ~ "'" : fallback;
    }

    private bool valueMatchesType(Value value, string typeName)
    {
        string nonNullInner;
        if (splitNonNullType(typeName, nonNullInner))
            return !value.isNullReference && valueMatchesType(value, nonNullInner);
        if (isStringLiteralType(typeName))
            return value.kind == ValueKind.string_ && stringLiteralType(value.stringValue) == typeName;
        if (value.kind == ValueKind.null_) return typeAllowsNull(typeName);
        string elementType, keyType;
        if (splitContainerType(resolveContainerType(typeName), elementType, keyType))
        {
            if (keyType.length == 0)
            {
                if (value.kind != ValueKind.array) return false;
                foreach (item; value.arrayValue) if (!valueMatchesType(item, elementType)) return false;
                return true;
            }
            return value.kind == ValueKind.associativeArray
                && value.associativeKeyType == keyType && value.associativeValueType == elementType;
        }
        if (canFind(typeName, " delegate(")) return value.kind == ValueKind.function_;
        if (value.isFieldAggregate)
        {
            foreach (entry; value.typeChain)
                if (entry.toHostString() == typeName) return true;
            foreach (entry; value.aliasThisChain)
                if (entry.toHostString() == typeName) return true;
        }
        switch (typeName)
        {
            case "auto", "any": return true;
            case "byte": return value.kind == ValueKind.integer && value.integerValue >= byte.min && value.integerValue <= byte.max;
            case "ubyte": return value.kind == ValueKind.integer && value.integerValue >= 0 && value.integerValue <= ubyte.max;
            case "short": return value.kind == ValueKind.integer && value.integerValue >= short.min && value.integerValue <= short.max;
            case "ushort": return value.kind == ValueKind.integer && value.integerValue >= 0 && value.integerValue <= ushort.max;
            case "uint": return value.kind == ValueKind.integer && value.integerValue >= 0 && value.integerValue <= uint.max;
            case "ulong": return value.kind == ValueKind.integer && value.integerValue >= 0;
            case "int", "long": return value.kind == ValueKind.integer;
            case "double", "float", "real": return value.kind == ValueKind.floating;
            case "bool": return value.kind == ValueKind.boolean;
            case "string": return value.kind == ValueKind.string_;
            case "array": return value.kind == ValueKind.array;
            case "table": return value.kind == ValueKind.table;
            case "associativeArray": return value.kind == ValueKind.associativeArray;
            case "null", "void": return value.kind == ValueKind.null_;
            default: break;
        }

        auto definition = findTypeDefinition(typeName);
        if (definition is null)
        {
            if (value.isFieldAggregate)
            {
                // Nominal and alias-this metadata were checked above.
            }
            return false;
        }
        if (!definition.tableValue["isTable"].truthy())
        {
            foreach (alternative; definition.tableValue["alternatives"].arrayValue)
            {
                if (valueMatchesType(value, alternative.toHostString())) return true;
            }
            return false;
        }
        if (!value.isFieldAggregate) return false;
        // A construction may match its own/base chain, checked above, but may
        // not be silently reclassified as an unrelated structural alternative.
        if (value.explicitTableType.length) return false;
        foreach (fieldName, fieldType; definition.tableValue["fields"].tableValue)
        {
            auto field = fieldName in value.tableValue;
            if (field is null || !valueMatchesType(*field, fieldType.toHostString())) return false;
        }
        attachNonNullFields(value, definition.tableValue["fields"]);
        Value[] chain;
        foreach (chainName; definition.tableValue["chain"].arrayValue) chain ~= chainName;
        value.setTypeChain(chain);
        return true;
    }

    private bool valueIsType(Value value, string typeName)
    {
        string nonNullInner;
        if (splitNonNullType(typeName, nonNullInner))
            return !value.isNullReference && valueIsType(value, nonNullInner);
        if (value.isNullContainer && (typeName == "null" || typeName == "void")) return true;
        if (value.kind == ValueKind.null_ && typeName == "table") return false;
        if (isBuiltinTypeName(typeName)) return valueMatchesType(value, typeName);
        auto definition = findTypeDefinition(typeName);
        // 代入可能であっても、null自体がクラスの実体になるわけではありません。
        if (definition is null && value.kind == ValueKind.null_
            && !isBuiltinTypeName(typeName))
            return false;
        if (definition is null) return valueMatchesType(value, typeName);
        if (!definition.tableValue["isTable"].truthy())
        {
            foreach (alternative; definition.tableValue["alternatives"].arrayValue)
                if (valueIsType(value, alternative.toHostString())) return true;
            return false;
        }
        if (!value.isFieldAggregate) return false;
        foreach (entry; value.typeChain)
            if (entry.toHostString() == typeName) return true;
        foreach (entry; value.aliasThisChain)
            if (entry.toHostString() == typeName) return true;
        return false;
    }

    private string readScriptFile(string path)
    {
        enforce(path.length > 0, "Script path must not be empty");
        enforce(exists(path), format("Script file not found: %s", path));
        return readText(path);
    }

    mixin EvaluatorImplementation;

}

unittest
{
    auto engine = new ScriptEngine();
    RunOptions options;
    options.typeCheck = true;
    auto result = engine.run(q{
        int integer = cast(int) 3.9;
        double floating = cast(double) integer;
        string text = cast!(string) integer;
        bool flag = cast(bool) integer;
        int accept(int x) { return x; }
        int converted() { return cast(int) 2.9; }
        return integer == 3 && floating is double && text == "3" && flag
            && accept(cast(int) 4.9) == 4 && converted() == 2
            && cast(int) -3.9 == -3 && cast(int) 3.9 * 2 == 6
            && cast(int) (3.9 * 2) == 7 && -cast(int) 3.9 == -3
            && cast(int) cast!(double) "12.5" == 12
            && cast(int) true == 1 && cast(double) false == 0.0
            && cast!(int) "42" == 42 && cast!(double) "2.5" == 2.5
            && !cast(bool) null && !cast(bool) 0 && !cast(bool) ""
            && cast(bool) "false" && cast!(string) null == "null";
    }, options);
    assert(result.booleanValue);
    assert(engine.check("string wrong = cast(int) 1.5;").length == 1);
    assert(engine.check("int f(int x) { return x; } return cast(double) f(true);").length == 1);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        alias Integer = int;
        alias Count = Integer;
        alias OptionalInt = int | null;
        table Point { int x; }
        struct Position { int x; }
        auto source = { x = 1 };
        auto point = cast(Point) source;
        point.x = 2;
        auto position = Position(3);
        auto copied = cast(Position) position;
        copied.x = 4;
        auto calls = 0;
        double next() { calls = calls + 1; return 8.9; }
        auto value = cast(int) next();
        auto items = [2.9];
        auto identity = (int x) => x;
        auto functionValue = cast(int delegate(int)) identity;
        return cast(Count) 4.9 == 4 && cast(OptionalInt) null == null
            && cast(OptionalInt) 3 == 3 && point is Point && source.x == 2
            && position.x == 3 && copied.x == 4 && calls == 1 && value == 8
            && cast(int) items[0] == 2 && (cast(array) items)[0] == 2.9
            && (cast(table) source).x == 2 && functionValue(5) == 5
            && cast(any) 3 == 3;
    });
    assert(result.booleanValue);
    foreach (source; ["return cast(int) {};", "return cast(double) null;",
        "return cast(int) \"abc\";", "return cast(double) \"abc\";",
        "return cast!(int) 9223372036854775808.0;",
        "return cast!(int) (0.0 / 0.0);", "return cast!(int) (1.0 / 0.0);",
        "return cast(Unknown) 1;", "return cast(array) 1;",
        "return cast(Point) { x = true };",
        "return cast(OptionalInt) 1.5;"])
    {
        auto failed = engine.runSafe(source);
        assert(!failed.ok, source);
        assert(failed.errorMessage.canFind("1:8"), failed.errorMessage);
    }
    auto caught = engine.run("try { return cast(int) {}; } catch (err) { return true; }");
    assert(caught.booleanValue);
    assert(!engine.runSafe("auto x = 1; cast(int) x = 2;").ok);
    assert(!engine.runSafe("auto x = 1; cast!(int) x = 2;").ok);
}

unittest
{
    auto engine = new ScriptEngine();
    assert(engine.run(q{
        alias Small = ubyte;
        alias Text = string;
        auto calls = 0;
        string next() { calls = calls + 1; return "12"; }
        auto n = cast!(int) next();
        auto ignored = cast(void) next();
        auto to = 7;
        return n == 12 && calls == 2 && ignored == null && to == 7
            && cast(ubyte) 256 == 0 && cast(byte) 255 == -1
            && cast(short) 65535 == -1 && cast(ushort) -1 == 65535
            && cast(uint) -1 == 4294967295
            && cast(long) -3.9 == -3 && cast(float) 16777217 == 16777216.0
            && cast(real) 3 == 3.0 && cast(ulong) 3.9 == 3
            && cast(Small) 256 == 0 && cast!(Small) "255" == 255
            && cast(Text) "abc" == "abc" && cast!(Text) 42 == "42"
            && cast!(double) "2.5" == 2.5 && cast!(long) "42" == 42
            && cast!(float) "2.5" == 2.5 && cast!(bool) "false" == false
            && cast!(int) "3" * 2 == 6 && -cast!(int) "3" == -3;
    }).booleanValue);
    foreach (source; [
        `return cast(int) "42";`, `return cast(double) "2.5";`,
        `return cast(string) 42;`, `return cast(string) null;`,
        `return cast!(ubyte) 256;`, `return cast!(uint) -1;`,
        `return cast!(int) "abc";`, `return cast!(bool) "invalid";`,
        `return cast!(byte) "128";`, `return cast!(ulong) "9223372036854775808";`,
        `return cast!(byte) (0.0 / 0.0);`, `return cast!(uint) (1.0 / 0.0);`,
        `return cast!(ushort) -1.0;`, `return cast!(short) 32768.0;`,
        `return cast!(Small) 256;`,
        `alias Maybe = int | null; return cast!(Maybe) "42";`])
    {
        auto outcome = engine.runSafe(source);
        assert(!outcome.ok, source);
        assert(outcome.errorMessage.canFind("expression @"), outcome.errorMessage);
    }
    foreach (source; ["return cast!int 1;", "return cast!() 1;", "return cast!(int);",
        "return cast!!(int) 1;"])
        assert(!engine.runSafe(source).ok, source);
    assert(engine.check("string wrong = cast!(int) 1.5;").length == 1);
}

unittest
{
    auto engine = new ScriptEngine();
    RunOptions options;
    options.typeCheck = true;
    assert(engine.run(q{
        auto number = 42;
        string single = i"$(number)";
        string empty = i"";
        string literal = i"hello";
        string nil = i"$(null)";
        string flag = i"$(false)";
        string items = i"$([1, 2])";
        string adjacent = i"$(1)$(2)";
        string sequence = i"$(1, 2)";
        string arrays = i"$([1], [2])";
        string mixed = i"value=$(number)!";
        string dollars = i"$$$(number)";
        auto trace = "";
        int next(int n) { trace ~= cast!(string) n; return n; }
        string ordered = i"$(next(1), next(2))$(next(3))";
        return single == "42" && empty == "" && literal == "hello"
            && nil == "null" && flag == "false" && items == "[1, 2]"
            && adjacent == "12" && sequence == "12" && arrays == "[1][2]"
            && mixed == "value=42!" && dollars == "$42"
            && ordered == "123" && trace == "123";
    }, options).booleanValue);
}

private final class BindTypeEnemy
{
    int hp;
    string role;

    this()
    {
        hp = 10;
        role = "grunt";
    }

    string shout(string suffix)
    {
        return role ~ ":" ~ hp.to!string ~ suffix;
    }
}

private final class BindTypeFeatures
{
    int value;

    this(int value, int scale)
    {
        this.value = value * scale;
    }

    static int combine(int left, int right)
    {
        return left * 10 + right;
    }

    int opBinary(string operator)(int rhs) const
        if (operator == "+")
    {
        return value + rhs;
    }

    int opUnary(string operator)() const
        if (operator == "-")
    {
        return -value;
    }
}

unittest
{
    auto engine = new ScriptEngine();
    auto aliases = engine.run(q{
        alias Health = int;
        alias MaybeHealth = Health | null;
        Health hp = 10;
        MaybeHealth maybe = hp;
        return maybe;
    });
    assert(aliases.toInt() == 10);

    auto removedSyntax = engine.runSafe(q{
        alias Old = { int value; };
        return 0;
    });
    assert(!removedSyntax.ok);

    auto result = engine.run(q{
        struct Vec2 { int x; int y; }
        Vec2 original = Vec2(2, 3);
        Vec2 assigned = original;
        assigned.x = 9;
        auto boxed = [original];
        boxed[0].y = 8;
        int touch(Vec2 value) { value.x = 99; return value.x; }
        auto touched = touch(original);
        Vec2 make() { Vec2 v = Vec2({ x = 4, y = 5 }); return v; }
        auto made = make();
        return original.x == 2 && original.y == 3 && assigned.x == 9
            && boxed[0].y == 8 && touched == 99 && made == Vec2(4, 5)
            && original is Vec2 && typeinfo(original).kind == "struct_";
    });
    assert(result.kind == ValueKind.boolean && result.booleanValue);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindType!BindTypeValueVec2("Vec2");
    auto result = engine.run(q{
        Vec2 v = Vec2({ x = 1, y = 2 });
        Vec2 copied = v;
        copied.x = 7;
        return v.x == 1 && copied.x == 7 && v is Vec2
            && typeinfo(v).kind == "struct_";
    });
    assert(result.truthy());
}

unittest
{
    StaticPropertyFixture.stored = 3;
    auto engine = new ScriptEngine();
    engine.bindType!StaticPropertyFixture("StaticProperty");
    auto result = engine.run(q{
        auto initial = StaticProperty.p;
        StaticProperty.p = 7;
        auto integerSet = StaticProperty.p;
        StaticProperty.p(2.0);
        auto explicitSet = StaticProperty.p();
        return [initial, integerSet, explicitSet];
    });
    assert(result.arrayValue[0].toFloat() == 3);
    assert(result.arrayValue[1].toFloat() == 7);
    assert(result.arrayValue[2].toFloat() == 2.5);

    auto failed = engine.runSafe(`StaticProperty.p = "invalid";`);
    assert(!failed.ok);
    // A failed property assignment must leave the callable in the type table.
    assert(engine.run(`return StaticProperty.p();`).toFloat() == 2.5);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindAuto("left", OverloadedBinaryFixture(10));
    engine.bindAuto("other", OverloadedBinaryFixture(20));
    engine.bindAuto("right", new OverloadedBinaryRightFixture(30));
    engine.bindAuto("generic", GenericBinaryFixture(40));
    auto result = engine.run(q{
        return [left + 2, left + 0.5, left + "hello", left + other,
            2 + right, 0.5 + right, "hello" + right,
            generic + 2, generic + 0.5, 2 + generic, 0.5 + generic,
            left / 2, 2 / right];
    });
    assert(result.toScriptLiteral() ==
        `[12, 10.5, "text:hello", 30, 32, 30.5, "hello:text", 42, 40.5, 42, 40.5, "generic-left", "generic-right"]`);
    assert(result.arrayValue[0].kind == ValueKind.integer);
    assert(result.arrayValue[4].kind == ValueKind.integer);

    // Bound overloads must keep observing the reflected receiver's current state.
    assert(engine.run(q{
        left.value = 100;
        right.value = 200;
        return [left + 2, 2 + right];
    }).toScriptLiteral() == `[102, 202]`);

    // These types have no minus overload at all. The missing slots now reach
    // the built-in numeric rejection instead of an empty native dispatcher.
    assert(engine.getGlobal("left").findMember("opBinary-") is null);
    assert(engine.getGlobal("right").findMember("opBinaryRight-") is null);
    foreach (source; [`return left - 2;`, `return 2 - right;`])
    {
        auto unsupported = engine.runSafe(source);
        assert(!unsupported.ok && unsupported.errorMessage.canFind("Expected number but got"));
    }
    // Existing overloads with incompatible operand types still report mismatch.
    foreach (source; [`return generic + "nope";`, `return "nope" + generic;`])
    {
        auto mismatch = engine.runSafe(source);
        assert(!mismatch.ok);
        assert(mismatch.errorMessage.canFind("no overload matching RHS kind"));
    }
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindAuto("vector", MixedBinaryFixture(2));
    engine.bindAuto("otherVector", MixedBinaryFixture(3));
    engine.bindAuto("rightVector", MixedBinaryRightFixture(4));
    engine.bindAuto("otherRightVector", MixedBinaryRightFixture(5));
    engine.bindAuto("aliased", MixedBinaryAliasFixture(MixedBinaryFixture(6)));
    engine.bindAuto("otherAliased", MixedBinaryAliasFixture(MixedBinaryFixture(7)));
    auto result = engine.run(q{
        return [vector - otherVector, vector / 5.0, vector * 2,
            otherRightVector - rightVector, 5.0 / rightVector, 2 * rightVector,
            aliased - otherAliased, aliased / 5.0, aliased * 2];
    });
    assert(result.toScriptLiteral() ==
        `["aggregate", "scalar", "scalar", "aggregate-right", "scalar-right", "scalar-right", "aggregate", "scalar", "scalar"]`);

    auto mismatch = engine.runSafe(`return vector / "nope";`);
    assert(!mismatch.ok);
    assert(mismatch.errorMessage.canFind("no overload matching RHS kind"));
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run("return [iota(10), iota(5, 9), iota(3, 3), iota(1, 8, 3), iota(5, -2, -2)];");
    assert(result.arrayValue[0].toScriptLiteral() == "[0, 1, 2, 3, 4, 5, 6, 7, 8, 9]");
    assert(result.arrayValue[1].toScriptLiteral() == "[5, 6, 7, 8]");
    assert(result.arrayValue[2].arrayValue.length == 0);
    assert(result.arrayValue[3].toScriptLiteral() == "[1, 4, 7]");
    assert(result.arrayValue[4].toScriptLiteral() == "[5, 3, 1, -1]");

    auto invalidBounds = engine.runSafe("return iota(1.5);");
    assert(!invalidBounds.ok);
    assert(invalidBounds.errorMessage.canFind("iota bounds must be integers"));

    auto zeroStep = engine.runSafe("return iota(1, 5, 0);");
    assert(!zeroStep.ok);
    assert(zeroStep.errorMessage.canFind("iota step must not be zero"));

    engine.bindAuto("minimum", long.min);
    engine.bindAuto("maximum", long.max);
    auto tooLong = engine.runSafe("return iota(minimum, maximum);");
    assert(!tooLong.ok && tooLong.errorMessage.canFind("addressable allocation size"));
    assert(engine.run("return iota(maximum, minimum, minimum);").to!(long[]) == [long.max, -1L]);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto sum = 0;
        for (auto i = 0; i < 6; i = i + 1) {
            if (i == 4) {
                continue;
            }
            sum = sum + i;
        }
        return sum;
    });
    assert(result.toInt() == 11);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto typed = setmetatableWithType({ hp = 10 }, null, "Player", "Actor");
        auto spread = { ...typed };
        typed.__typechain = ["Fake"];
        typed.__dua_alias_this_targets = [123];
        typed.__dua_alias_this_chain = ["FakeAlias"];
        auto userSpread = { ...typed };
        auto before = typeinfo(typed);
        auto wasPlayer = typed is Player;
        auto wasFake = typed is Fake;
        auto cleared = setmetatableWithType(typed, null);
        auto after = typeinfo(cleared);
        return [
            length(before.chain), before.chain[0], wasPlayer, wasFake,
            length(after.chain), cleared is Player,
            length(table.keys(spread)) == 1,
            userSpread.__typechain[0], userSpread.__dua_alias_this_chain[0]
        ];
    });
    assert(result.arrayValue[0].toInt() == 2);
    assert(result.arrayValue[1].toHostString() == "Player");
    assert(result.arrayValue[2].truthy());
    assert(!result.arrayValue[3].truthy());
    assert(result.arrayValue[4].toInt() == 0);
    assert(!result.arrayValue[5].truthy());
    assert(result.arrayValue[6].truthy());
    assert(result.arrayValue[7].toHostString() == "Fake");
    assert(result.arrayValue[8].toHostString() == "FakeAlias");
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindFunc!bindFuncOverload("describe");
    engine.bindFunc!bindFuncVariadic("sumAll");
    engine.bindFunc!((long value) => value + 1)("plusOne");
    long offset = 2;
    engine.bindFunc("addOffset", (long value) => value + offset);
    engine.bindAuto("classValue", new BindFuncOverloadedClass());
    engine.bindAuto("structValue", BindFuncOverloadedStruct());

    auto result = engine.run(q{
        return [
            describe(42),
            describe("dua"),
            plusOne(41),
            addOffset(40),
            sumAll(10, 20, 12),
            classValue.describe(7),
            classValue.describe("member"),
            structValue.describe(8),
            structValue.describe("member")
        ];
    });

    assert(result.arrayValue[0].toHostString() == "integer:42");
    assert(result.arrayValue[1].toHostString() == "string:dua");
    assert(result.arrayValue[2].toInt() == 42);
    assert(result.arrayValue[3].toInt() == 42);
    assert(result.arrayValue[4].toInt() == 42);
    assert(result.arrayValue[5].toHostString() == "class-integer:7");
    assert(result.arrayValue[6].toHostString() == "class-string:member");
    assert(result.arrayValue[7].toHostString() == "struct-integer:8");
    assert(result.arrayValue[8].toHostString() == "struct-string:member");
}

version (unittest)
{
    private string describeBoundAA(long[string] values) { return "integers"; }
    private string describeBoundAA(string[string] values) { return "strings"; }
    private string describeBoundAA(long[][string] values) { return "arrays"; }

    private class BindingAAFixture
    {
        int total(int[string] values) { return values["alice"] + values["bob"]; }
    }
}

unittest
{
    import std.exception : assertThrown;

    auto engine = new ScriptEngine();
    engine.bindFunc!((int[string] values) => values["alice"] + values["bob"])("total");
    engine.bindFunc!((const(int)[string] values) => values["alice"])("readOnly");
    engine.bindFunc!((int[string][string] values) => values["team"]["alice"])("nested");
    engine.bindFunc!((int[][string] values) => values["scores"][1])("arrayValue");
    engine.bindFunc!((int[string][] values) => values[0]["alice"])("arrayOfTables");
    engine.bindFunc!((int[string] values) => values)("roundTrip");
    engine.bindFunc!((int[string] values) => values.length)("countEntries");
    engine.bindFunc!describeBoundAA("describeAA");
    engine.bindAuto("aaReader", new BindingAAFixture());
    int received;
    engine.bindFunc("receive", (int[string] values) {
        received = values["alice"];
        values["alice"] = 0;
        values["newKey"] = 1;
    });

    assert(engine.run("return total({ alice = 100, bob = 80 });").toInt() == 180);
    assert(engine.run("return readOnly({ alice = 100 });").toInt() == 100);
    assert(engine.run("return nested({ team = { alice = 100 } });").toInt() == 100);
    assert(engine.run("return arrayValue({ scores = [100, 80] });").toInt() == 80);
    assert(engine.run("return arrayOfTables([{ alice = 100 }]);").toInt() == 100);
    assert(engine.run("return roundTrip({ alice = 100 }).alice;").toInt() == 100);
    assert(engine.run("return countEntries({});").toInt() == 0);
    assert(engine.run("return aaReader.total({ alice = 100, bob = 80 });").toInt() == 180);
    assert(engine.run(q{
        auto scores = { alice = 100 };
        receive(scores);
        return scores.alice == 100 && length(scores) == 1;
    }).truthy());
    assert(received == 100);

    assert(engine.run("return describeAA({ score = 42 });").toHostString() == "integers");
    assert(engine.run("return describeAA({ name = \"Dua\" });").toHostString() == "strings");
    assert(engine.run("return describeAA({ scores = [42] });").toHostString() == "arrays");
    auto ambiguous = engine.runSafe("return describeAA({});");
    assert(!ambiguous.ok);
    assert(ambiguous.errorMessage.canFind("multiple matching overloads"));
    assert(!engine.runSafe("return total([100, 80]);").ok);
    // DのAAはnullable。nullを受ける安全なcalleeで変換を検証します。
    assert(engine.run("return countEntries(null);").toInt() == 0);
    assert(!engine.runSafe("return total({ alice = \"wrong\", bob = 80 });").ok);
    assert(!engine.runSafe("return nested({ team = [100] });").ok);

    auto table = engine.run("return { alice = 100, bob = 80 };");
    assert(table.to!(int[string])() == ["alice": 100, "bob": 80]);
    assert(table.to!(int[wstring])()["alice"w] == 100);
    assert(table.to!(int[dstring])()["alice"d] == 100);
    assert(table.to!(const(int[string]))()["alice"] == 100);
    assert(Value.from(["enabled": true]).to!(const(bool)[string])()["enabled"]);
    assert(Value.from(["ratio": 1.5]).to!(const(double)[string])()["ratio"] == 1.5);
    assertThrown!Exception(table.to!(int[int])());
    assert(engine.run("return { [7] = 42 };").to!(int[string])()["7"] == 42);
}

version (unittest)
{
    private class BindingSceneFixture
    {
        int id = 7;
        void add(long size) { id += size; }
    }
    private class BindingDerivedSceneFixture : BindingSceneFixture { }
    private class BindingOtherSceneFixture { int id = 7; }

    // Put the base overload first to catch selection by declaration order.
    private string describeBoundClass(BindingSceneFixture value) { return "base"; }
    private string describeBoundClass(BindingDerivedSceneFixture value) { return "derived"; }
    private string describeBoundClass(BindingOtherSceneFixture value) { return "other"; }
    private string describeBoundClass(long value) { return "integer"; }
    private string describeBoundClass(string value) { return "string"; }
    private string describeBoundClass(Value value) { return "value"; }

    private string onlyBoundClasses(BindingSceneFixture value) { return "base"; }
    private string onlyBoundClasses(BindingOtherSceneFixture value) { return "other"; }

    private struct BindingStructFixture
    {
        int id = 7;
        void add(long size) { id += size; }
    }
    private string classOrStruct(BindingSceneFixture value) { return "class"; }
    private string classOrStruct(BindingStructFixture value) { return "struct"; }
}

unittest
{
    // Both bindType and bindAuto alone must preserve class identity.
    foreach (registerType; [false, true])
    {
        auto engine = new ScriptEngine();
        if (registerType) engine.bindType!BindingSceneFixture("Scene");
        auto scene = new BindingSceneFixture();
        engine.bindAuto("scene", scene);
        engine.bindFunc!((BindingSceneFixture s, long size) => s.id + size)("newLightCanvas");
        engine.bindFunc("sameScene", (BindingSceneFixture s) => s is scene);
        engine.bindFunc("getScene", () => scene);
        engine.bindFunc!((BindingSceneFixture s, long size) { s.id += size; })("changeScene");

        assert(engine.run("return scene.id;").to!long() == 7);
        assert(engine.run("return newLightCanvas(scene, 4);").to!long() == 11);
        assert(engine.run("return scene.newLightCanvas(4);").to!long() == 11);
        assert(engine.run("return scene;").to!BindingSceneFixture() is scene);
        assert(engine.run("return sameScene(scene) && sameScene(getScene());").truthy());
        assert(engine.run("return newLightCanvas(getScene(), 4);").toInt() == 11);
        assert(engine.run("return getScene().newLightCanvas(4);").toInt() == 11);
        assert(engine.run(q{
            auto assigned = scene;
            auto container = { item = [assigned] };
            return sameScene(container.item[0])
                && sameScene(cast(BindingSceneFixture) assigned)
                && sameScene(cast(table) assigned);
        }).truthy());
        engine.run("changeScene(scene, 5); scene.add(2);");
        assert(scene.id == 14);
        assert(engine.run("return scene.id;").toInt() == 14);
        engine.run("scene.id = 20;");
        assert(scene.id == 20);
        if (registerType)
            assert(engine.run("return newLightCanvas(Scene(), 4);").toInt() == 11);

        BindingSceneFixture missing;
        engine.bindAuto("missingScene", missing);
        engine.bindFunc("getMissingScene", () => missing);
        engine.bindFunc!((BindingSceneFixture s) => s is null)("isMissingScene");
        assert(engine.run(q{
            return missingScene == null && getMissingScene() == null
                && isMissingScene(null) && isMissingScene(getMissingScene());
        }).truthy());
    }
}

unittest
{
    auto engine = new ScriptEngine();
    auto derived = new BindingDerivedSceneFixture();
    BindingSceneFixture baseHandle = derived;
    engine.bindAuto("derived", derived);
    engine.bindAuto("baseHandle", baseHandle);
    engine.bindAuto("baseOnly", new BindingSceneFixture());
    engine.bindAuto("other", new BindingOtherSceneFixture());
    engine.bindFunc("sameDerived", (BindingDerivedSceneFixture s) => s is derived);
    engine.bindFunc("sameBase", (BindingSceneFixture s) => s is derived);
    engine.bindFunc("getBaseHandle", () => baseHandle);
    engine.bindFunc!describeBoundClass("describeClass");
    engine.bindFunc!onlyBoundClasses("onlyClasses");
    assert(engine.run(q{
        return sameBase(derived) && sameBase(getBaseHandle())
            && sameDerived(baseHandle) && sameDerived(getBaseHandle());
    }).truthy());
    assert(engine.run(q{
        return describeClass(derived) == "derived"
            && describeClass(baseHandle) == "derived"
            && describeClass(getBaseHandle()) == "derived"
            && derived.describeClass() == "derived"
            && describeClass(baseOnly) == "base"
            && describeClass(other) == "other"
            && describeClass(4) == "integer"
            && describeClass("text") == "string"
            && describeClass({}) == "string";
    }).truthy());

    foreach (source; [
        "return sameDerived(baseOnly);",
        "return sameBase(other);",
        "return sameBase({ id = 7 });",
        "return sameBase({ ...derived });",
        "return sameBase({ id = 7, __typechain = [\"BindingSceneFixture\"] });",
        "return sameBase(setmetatableWithType({ id = 7 }, null, \"BindingSceneFixture\"));",
        "return sameBase(cast(BindingSceneFixture) setmetatableWithType({}, null, \"BindingSceneFixture\"));",
        "return onlyClasses(setmetatableWithType({}, null, \"BindingSceneFixture\"));",
        "return sameBase(7);"
    ])
        assert(!engine.runSafe(source).ok, source);

    auto ambiguous = engine.runSafe("return describeClass(null);");
    assert(!ambiguous.ok);
    assert(canFind(ambiguous.errorMessage, "multiple matching overloads"));
    assert(!engine.runSafe("return onlyClasses(null);").ok);
    // Rewriting the script's type chain must not change native identity.
    assert(engine.run(q{
        setmetatableWithType(derived, null, "BindingOtherSceneFixture");
        return sameBase(derived) && sameDerived(derived)
            && describeClass(derived) == "derived";
    }).truthy());
}

unittest
{
    auto engine = new ScriptEngine();
    auto original = BindingStructFixture();
    engine.bindAuto("record", original);
    engine.bindAuto("scene", new BindingSceneFixture());
    engine.bindFunc!classOrStruct("classOrStruct");
    engine.bindFunc!((BindingStructFixture value) => value.id)("readRecord");
    assert(engine.run(q{
        auto copied = record;
        record.add(5);
        copied.add(2);
        return readRecord(record) == 12 && readRecord(copied) == 9
            && readRecord({ id = 3 }) == 3
            && classOrStruct(record) == "struct"
            && classOrStruct(scene) == "class";
    }).truthy());
    assert(original.id == 7);
    assert(engine.run("return record;").to!BindingStructFixture().id == 12);
}

private struct AliasNumberFixture
{
    int value;
    int opBinary(string op)(int rhs) const if (op == "+") { return value + rhs; }
    int opBinaryRight(string op)(int lhs) const if (op == "+") { return lhs + value; }
    bool opEquals(const AliasNumberFixture rhs) const { return value == rhs.value; }
}

private struct AliasWrapperFixture
{
    AliasNumberFixture number;
    alias number this;
}

private struct AliasMiddleFixture { AliasNumberFixture number; alias number this; }
private struct AliasOuterFixture { AliasMiddleFixture middle; alias middle this; }

private struct AliasOverrideFixture
{
    AliasNumberFixture number;
    alias number this;
    int opBinary(string op)(int rhs) const if (op == "+") { return 1000 + rhs; }
}

private struct AliasGetterFixture
{
    int* current;
    AliasNumberFixture number() const { return AliasNumberFixture(*current); }
    alias number this;
}

private struct CallableAliasTargetFixture
{
    double value;
}

private struct CallableAliasWrapperFixture
{
    CallableAliasTargetFixture stored;

    CallableAliasTargetFixture raw() const { return stored; }
    alias raw this;

    // These deliberately shadow CallableAliasTargetFixture.value in the
    // reflected table, just like a property getter/setter on a proxy type.
    double value() const { return stored.value; }
    void value(double newValue) { stored.value = newValue; }
}

private double callableAliasRotationFixture(CallableAliasTargetFixture angle)
{
    return angle.value;
}

private struct AliasGenericNumberFixture
{
    int value;
    auto opBinary(string op, R)(R rhs) const if (op == "+") { return value + rhs; }
}
private struct AliasGenericWrapperFixture
{
    AliasGenericNumberFixture number;
    alias number this;
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindAuto("wrapped", AliasWrapperFixture(AliasNumberFixture(7)));
    engine.bindAuto("outer", AliasOuterFixture(AliasMiddleFixture(AliasNumberFixture(8))));
    engine.bindAuto("override", AliasOverrideFixture(AliasNumberFixture(9)));
    engine.bindAuto("other", AliasWrapperFixture(AliasNumberFixture(7)));
    engine.bindAuto("different", AliasWrapperFixture(AliasNumberFixture(6)));
    engine.bindAuto("generic", AliasGenericWrapperFixture(AliasGenericNumberFixture(10)));
    assert("opBinary+" in engine["wrapped"].tableValue);
    assert("opBinaryRight+" in engine["wrapped"].tableValue);
    assert("__eq" in engine["wrapped"].tableValue);
    assert("opBinary+" in engine["generic"].tableValue);
    auto result = engine.run(q{
        return [wrapped + 3, 3 + wrapped, outer + 3, override + 3,
            wrapped == other, wrapped != different, generic + 5];
    });
    assert(result.arrayValue[0].toInt() == 10);
    assert(result.arrayValue[1].toInt() == 10);
    assert(result.arrayValue[2].toInt() == 11);
    assert(result.arrayValue[3].toInt() == 1003);
    assert(result.arrayValue[4].truthy());
    assert(result.arrayValue[5].truthy());
    assert(result.arrayValue[6].toInt() == 15);

    int current = 4;
    engine.bindAuto("getter", AliasGetterFixture(&current));
    current = 20;
    assert(engine.run("return getter + 2;").toInt() == 22);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindAuto("proxy", CallableAliasWrapperFixture(CallableAliasTargetFixture(42.5)));
    engine.bindFunc!callableAliasRotationFixture("rot");

    assert(engine["proxy"].tableValue["value"].kind == ValueKind.function_);
    assert(engine.run("return rot(proxy);").toFloat() == 42.5);
}

unittest
{
    auto engine = new ScriptEngine();
    RunOptions options;
    options.limits.maxSteps = 25;
    auto result = engine.runSafe(q{
        while (true) {
        }
    }, options);
    assert(!result.ok);
    assert(result.errorKind == RunErrorKind.stepLimit);
    assert(result.stepsExecuted == 26);
}

unittest
{
    auto engine = new ScriptEngine();
    RunOptions options;
    options.limits.maxCallDepth = 4;
    auto result = engine.runSafe(q{
        any recurse(any n) {
            return recurse(n + 1);
        }
        return recurse(0);
    }, options);
    assert(!result.ok);
    assert(result.errorKind == RunErrorKind.callDepthLimit);
    assert(result.stackTrace.length > 0);
}

unittest
{
    // Limit-like user diagnostics must not be mistaken for interpreter limits.
    Value fakeLimit(scope const(Value)[] args)
    {
        throw new Exception("[limit:steps] application message");
    }
    auto engine = new ScriptEngine();
    engine.bind("fakeLimit", Value.fromFunction(new NativeCallable("fakeLimit", &fakeLimit)));
    auto result = engine.runSafe("return fakeLimit();");
    assert(!result.ok);
    assert(result.errorKind == RunErrorKind.runtime);
}

unittest
{
    import std.json : parseJSON;

    auto engine = new ScriptEngine();
    Value[string] payload;
    payload["text"] = Value.from("line\n\"quoted\"");
    payload["ok"] = Value.from(true);
    engine.bind("payload", Value.from(payload));
    auto encoded = engine.run("return json.encode(payload);");
    auto decoded = parseJSON(encoded.toHostString());
    assert(decoded["text"].str == "line\n\"quoted\"");
    assert(decoded["ok"].boolean);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        int add(int left, int right) {
            return left + right;
        }

        int answer = add(20, 22);
        double ratio = 1.5;
        bool enabled = true;
        string label = "typed";
        auto values = [answer, 8];
        return values[0] + (ratio > 1.0 ? 1 : 0) + (enabled ? 1 : 0) + length(label);
    });
    assert(result.toInt() == 49);
}

unittest
{
    auto engine = new ScriptEngine();
    auto variableError = engine.runSafe(q{
        int value = "wrong";
        return value;
    });
    assert(!variableError.ok);
    assert(variableError.errorMessage.canFind("expected int"));

    auto argumentError = engine.runSafe(q{
        int identity(int value) {
            return value;
        }
        return identity("wrong");
    });
    assert(!argumentError.ok);
    assert(argumentError.errorMessage.canFind("argument 'value' expected int"));
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        int apply(int value, int delegate(int) transform) {
            return transform(value);
        }

        auto doubled = (int value) => value * 2;
        return apply(21, doubled);
    });
    assert(result.toInt() == 42);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto state = { calls = 0 };
        int sideEffect() {
            state.calls = state.calls + 1;
            return 99;
        }
        void invoke(void delegate() callback) {
            callback();
        }

        invoke(() :> sideEffect());
        return state.calls;
    });
    assert(result.toInt() == 1);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        table BaseObject {
            string name;
        };
        table LivingObject {
            int hp;
        };
        table Player {
            ...BaseObject;
            ...LivingObject;
            int level;
        };
        alias GameObject = Player | null;

        Player player = { name = "hero", hp = 100, level = 7, extra = true };
        GameObject selected = player;
        auto legacy = setmetatableWithType(
            { name = "legacy", hp = 5, level = 2 }, null,
            "Player", "BaseObject", "LivingObject");
        Player checked = legacy;
        auto info = typeinfo(selected);
        return selected.hp + selected.level + checked.hp + length(info.chain)
            + (selected is BaseObject ? 10 : 1000);
    });
    assert(result.toInt() == 125);
}

unittest
{
    auto engine = new ScriptEngine();
    auto collision = engine.runSafe(q{
        table Base { int value; }
        table Invalid { ...Base; double value; }
        return 0;
    });
    assert(!collision.ok);
    assert(collision.errorMessage.canFind("conflicts"));

    auto missingField = engine.runSafe(q{
        table Player { string name; int hp; };
        Player player = { name = "hero" };
        return player;
    });
    assert(!missingField.ok);
    // module-scopedな型IDの綴りには依存せず、対象変数と必要型の診断を保ちます。
    assert(missingField.errorMessage.canFind("Variable 'player' expected")
        && missingField.errorMessage.canFind("Player"), missingField.errorMessage);
    auto validPlayer = new ScriptEngine;
    assert(validPlayer.run("table Player { string name; int hp; } Player player = {name=\"hero\",hp=10}; return player.hp;").toInt() == 10);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto handled = "";
        try {
            handled = missingValue;
        } catch (err) {
            handled = err.kind ~ ":" ~ (length(err.message) > 0 ? "message" : "empty");
        }
        return handled;
    });
    assert(result.toHostString() == "RuntimeError:message");
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        try {
            error({ kind = "InvalidAmount", message = "boom", code = 7 });
        } catch (err) {
            return err.kind ~ ":" ~ err.value.kind ~ ":" ~ err.value.code;
        }
        return "unreachable";
    });
    assert(result.toHostString() == "ScriptError:InvalidAmount:7");
}

unittest
{
    auto engine = new ScriptEngine();
    RunOptions options;
    options.limits.maxSteps = 20;
    auto result = engine.runSafe(q{
        try {
            while (true) {
            }
        } catch (err) {
            return "budget bypassed";
        }
    }, options);
    assert(!result.ok);
    assert(result.errorKind == RunErrorKind.stepLimit);
}

unittest
{
    auto engine = new ScriptEngine();
    auto diagnostics = engine.check(q{
        int identity(int value) {
            return "wrong";
        }
        int value = "wrong";
        return identity(true);
    });
    assert(diagnostics.length == 3);
    assert(diagnostics[0].line > 0 && diagnostics[0].column > 0);

    RunOptions options;
    options.typeCheck = true;
    auto blocked = engine.runSafe(q{
        int value = "wrong";
        return value;
    }, options);
    assert(!blocked.ok);
    assert(blocked.errorMessage.canFind("Type check failed"));
}

unittest
{
    auto engine = new ScriptEngine();
    auto oldVariable = engine.runSafe("let value = 1; return value;");
    auto oldFunction = engine.runSafe("fn identity(value) { return value; }");
    assert(!oldVariable.ok);
    assert(!oldFunction.ok);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto total = 0;
        foreach (item; [1, 2, 3, 4, 5]) {
            if (item > 3) {
                break;
            }
            total = total + item;
        }

        switch (total) {
            case 6:
                total = total + 10;
                break;
            default:
                total = total + 99;
        }

        return total == 16 ? total : -1;
    });
    assert(result.toInt() == 16);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto indexTotal = 0;
        auto valueTotal = 0;
        foreach (idx, item; [3, 5, 7]) {
            indexTotal = indexTotal + idx;
            valueTotal = valueTotal + item;
        }

        auto seen = 0;
        foreach (key, value; { a = 2, b = 4 }) {
            if (key == "a" || key == "b") {
                seen = seen + value;
            }
        }

        return indexTotal + valueTotal + seen;
    });

    assert(result.toInt() == 24);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto fallback = { hp = 9 };
        auto sink = {};
        auto obj = {
            __index = fallback,
            __newindex = sink,
            __call = (any self, any x) { return self.hp + x; },
            __len = (any self) { return 77; }
        };

        obj.mp = 5;
        auto hp = obj.hp;
        auto mp = obj.__newindex.mp;
        auto callValue = obj(3);
        return hp + mp + callValue + table.len(obj);
    });

    assert(result.toInt() == 103);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto touched = 0;

        any mark() {
            touched = touched + 1;
            return true;
        }

        auto a = false && mark();
        auto b = true || mark();
        auto c = true && mark();
        auto d = false || mark();

        if (!a && b && c && d) {
            return touched;
        }
        return -1;
    });

    assert(result.toInt() == 2);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        any split(any x) {
            return x, x + 1, x + 2;
        }

        auto a, b, c = split(10);
        a, b = split(2);
        return a + b + c;
    });

    assert(result.toInt() == 17);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        any total(any head, any tail...) {
            auto sum = head;
            foreach (item; tail) {
                sum = sum + item;
            }
            return sum;
        }

        return total(1, 2, 3, 4);
    });

    assert(result.toInt() == 10);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        any decorate(any self, any suffix) {
            return { value = self.value ~ suffix };
        }

        auto node = {
            value = "A",
            opBinary~ = (any self, any rhs) {
                return { value = self.value ~ rhs.value };
            }
        };

        auto combined = node ~ { value = "B" };
        auto chained = combined.decorate("C");
        return chained.value;
    });

    assert(result.toHostString() == "ABC");
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto value = {
            amount = 12,
            opUnary- = (any self) {
                return -self.amount;
            }
        };
        return -value;
    });

    assert(result.toInt() == -12);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.runSafe(q{
        any outer() {
            return missing();
        }

        any missing() {
            return undefinedValue;
        }

        return outer();
    });

    assert(!result.ok);
    assert(result.errorMessage.length > 0);
    assert(result.stackTrace.length > 0);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.registerModule("combat", q{
        auto stats = { base = 40 };
        return stats;
    });

    auto result = engine.run(q{
        auto combat = require("combat");
        auto cached = require("combat");
        auto text = string.upper("ok");
        return combat.base + table.len(cached) + math.abs(-1) + string.len(text);
    });

    assert(result.toInt() == 44);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.registerModule("combat.rules", q{
        export auto base = 7;
        export any add(any x) {
            return x + base;
        }
    });

    auto result = engine.run(q{
        import combat.rules as rules;
        return rules.add(5);
    });

    assert(result.toInt() == 12);
}

unittest
{
    auto engine = new ScriptEngine();
    auto gameModule = engine.newModule("game.module");
    auto otherModule = engine.newModule("other.module");
    gameModule.bindAuto("player", 40);
    otherModule.bindAuto("player", 2);
    gameModule.bindFunc!bindFuncOverload("describe");
    gameModule.bindFunc!bindFuncVariadic("sumAll");
    gameModule.bindFunc!((long value) => value * 2)("twice");
    long offset = 3;
    gameModule.bindFunc("withOffset", (long value) => value + offset);
    gameModule.load(q{
        auto privateBonus = 1;
        export int score(int amount) { return player + privateBonus + amount; }
    });

    assert(engine.run(q{
        import game.module as gm;
        import other.module as other;
        return gm.player + other.player + gm.score(1);
    }).toInt() == 84);
    assert(gameModule["player"].toInt() == 40);
    assert(gameModule.call("score", [Value.from(2)]).toInt() == 43);
    assert(gameModule.call("describe", [Value.from("host")]).toHostString() == "string:host");
    assert(gameModule.call("sumAll", [Value.from(1), Value.from(2), Value.from(3)]).toInt() == 6);
    assert(gameModule.call("twice", [Value.from(4)]).toInt() == 8);
    assert(gameModule.call("withOffset", [Value.from(4)]).toInt() == 7);

    auto imported = engine.run("import game.module as gm; return gm;");
    gameModule.bindAuto("late", 7);
    assert(imported["late"].toInt() == 7);

    engine.clearModuleCache();
    assert(engine.loadModule("game.module")["player"].toInt() == 40);
    auto duplicate = false;
    try engine.newModule("game.module");
    catch (Exception) duplicate = true;
    assert(duplicate);
}

unittest
{
    // Reject a source import cycle before executing either initializer.
    auto engine = new ScriptEngine();
    size_t executions;
    engine.bindNative("markModule", (scope const(Value)[] args) {
        ++executions;
        return Value.nullValue();
    });
    engine.registerModule("A", q{
        markModule();
        auto self = require("A");
        export int before = 1;
        auto named = 3;
        export named;
        export int add(int amount) { return before + amount; }
        import B;
        before = 2;
        export auto during = B.seen;
        export auto after = 4;
        export auto selfAfter = self.after;
    });
    engine.registerModule("B", q{
        markModule();
        import A;
        export auto seen = A.add(A.named);
        export auto missing = rawget(A, "after");
        export int readAfter() { return A.after; }
    });

    auto failed = engine.loadModuleSafe("A");
    assert(!failed.ok && failed.errorMessage.canFind("A -> B -> A"));
    assert(executions == 0);
    assert(engine.run(`return package.loaded("A") == null && package.loaded("B") == null;`).truthy());
}

unittest
{
    // Cyclic forward access fails without retaining either module in cache.
    auto engine = new ScriptEngine();
    engine.registerModule("earlyA", "import earlyB; export auto later = 1;");
    engine.registerModule("earlyB", "import earlyA; export auto seen = earlyA.later;");
    auto failed = engine.loadModuleSafe("earlyA");
    assert(!failed.ok);
    assert(failed.errorMessage.canFind("earlyA -> earlyB -> earlyA"));
    assert(engine.run(q{
        return package.loaded("earlyA") == null && package.loaded("earlyB") == null;
    }).truthy());
    engine.registerModule("healthy", "export auto ready = 7;");
    auto healthy = engine.loadModule("healthy");
    assert(healthy["ready"].toInt() == 7);
    assert(healthy.exportsValue().tableValue.length == 1);
}

unittest
{
    // Failure evicts dependencies initialized in the same load transaction.
    auto engine = new ScriptEngine();
    engine.registerModule("failing", q{
        export auto before = 1;
        import observer;
        error("initialization failed");
    });
    engine.registerModule("observer", q{
        export auto seen = 1;
        export int read() { return seen; }
    });
    auto failed = engine.loadModuleSafe("failing");
    assert(!failed.ok);
    assert(failed.errorMessage.canFind("initialization failed"));
    assert(engine.run("return package.loaded(\"failing\") == null;").truthy());
    assert(engine.run("return package.loaded(\"observer\") == null;").truthy());
    assert(engine.loadModuleSafe("observer").ok);
}

unittest
{
    // Host-created handles and export tables obtained before loading also
    // observe publication while load/run is still executing.
    auto engine = new ScriptEngine();
    auto moduleHandle = engine.newModule("live");
    auto exports = moduleHandle.exportsValue();
    engine.bindNative("observe", (scope const(Value)[] args) {
        auto name = args[0].toHostString();
        assert(moduleHandle[name].toInt() == args[1].toInt());
        assert(exports[name].toInt() == args[1].toInt());
        return Value.nullValue();
    });
    moduleHandle.load("export auto first = 1; observe(\"first\", 1);");
    moduleHandle.run("export auto second = 2; observe(\"second\", 2);");
    assert(exports["first"].toInt() == 1);
    assert(exports["second"].toInt() == 2);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.globalModule.bindAuto("base", 40);
    engine.bindAuto("offset", 2);
    engine.load("any answer() { return base + offset; }");
    assert(engine.call("answer").toInt() == 42);
    assert(engine["base"].toInt() == 40);
    assert(engine.globalModule["offset"].toInt() == 2);

    auto moduleHandle = engine.newModule("identity");
    assert(engine.loadModule("identity") is moduleHandle);

    // A host callback re-enters through ModuleHandle.call. The resulting
    // recursion must still use the engine's active depth accounting.
    moduleHandle.bindNative("enter", (scope const(Value)[] args) {
        return moduleHandle.call("loop");
    });
    moduleHandle.load("export any loop() { return enter(); }");
    RunOptions options;
    options.limits.maxCallDepth = 3;
    auto limited = moduleHandle.runSafe("return enter();", options);
    assert(!limited.ok);
    assert(limited.errorKind == RunErrorKind.callDepthLimit);
    assert(limited.stackTrace.length > 0);

    auto privateLookup = false;
    moduleHandle.load("auto secret = 7; export any reveal() { return secret; }");
    try moduleHandle.get("secret");
    catch (Exception) privateLookup = true;
    assert(privateLookup);
    assert(moduleHandle.call("reveal").toInt() == 7);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.registerModule("first", q{
        auto privateValue = 10;
        export auto value = privateValue;
        export any add(any amount) { return privateValue + amount; }
    });
    engine.registerModule("second", q{
        auto privateValue = 20;
        export auto value = privateValue;
    });

    auto first = engine.loadModule("first");
    assert(first["value"].toInt() == 10);
    assert(first.call("add", [Value.from(5)]).toInt() == 15);
    assert(engine.loadModule("second")["value"].toInt() == 20);
    auto missing = engine.loadModuleSafe("missing-module");
    assert(!missing.ok);
}

unittest
{
    immutable modulePath = "__dua_module_file_test.dua";
    scope (exit) if (exists(modulePath)) remove(modulePath);
    write(modulePath, q{
        auto privateValue = 40;
        export auto answer = privateValue + 2;
        export any add(any amount) { return privateValue + amount; }
    });

    auto engine = new ScriptEngine();
    auto moduleValue = engine.loadModuleFile(modulePath);
    assert(moduleValue["answer"].toInt() == 42);
    assert(moduleValue.call("add", [Value.from(2)]).toInt() == 42);
    auto hidden = engine.runSafe("return privateValue;");
    assert(!hidden.ok);

    auto missing = engine.loadModuleFileSafe("__missing_dua_module__.dua");
    assert(!missing.ok);
}

unittest
{
    auto engine = new ScriptEngine();
    auto duplicateVariable = engine.runSafe("auto value = 1; auto value = 2;");
    auto duplicateFunction = engine.runSafe("any value() {} any value() {}");
    assert(!duplicateVariable.ok);
    assert(duplicateVariable.errorMessage.canFind("already defined in this scope"));
    assert(!duplicateFunction.ok);

    // A nested scope may still deliberately shadow its parent.
    assert(engine.run("auto value = 1; { auto value = 2; } return value;").toInt() == 1);
}

unittest
{
    struct Stats
    {
        int hp;
        int mp;

        int total() const
        {
            return hp + mp;
        }

        int withBonus(int bonus) const
        {
            return hp + mp + bonus;
        }
    }

    final class Player
    {
        string name;

        this(string name)
        {
            this.name = name;
        }

        string greet(string suffix)
        {
            return name ~ suffix;
        }
    }

    auto engine = new ScriptEngine();
    auto stats = Stats(12, 8);
    auto player = new Player("mage");

    engine.bind("stats", Value.reflect(stats));
    engine.bind("player", Value.reflect(player));

    auto result = engine.run(q{
        player.name = "archmage";
        return stats.total() + stats.withBonus(5) + string.len(player.greet("!"));
    });

    assert(result.toInt() == 54);
    assert(player.name == "archmage");
    assert(stats.hp == 12);
}

unittest
{
    struct StatsAuto
    {
        int hp;
        int mp;
    }

    final class PlayerAuto
    {
        int level;
    }

    auto engine = new ScriptEngine();
    auto stats = StatsAuto(10, 5);
    auto player = new PlayerAuto();
    player.level = 3;

    engine.bindAuto("base", 7);
    engine.bindAuto("stats", stats);
    engine.bindAuto("player", player);

    auto result = engine.run(q{
        player.level = player.level + 2;
        stats.hp = 99;
        return base + stats.hp + player.level;
    });

    assert(result.toInt() == 111);
    assert(stats.hp == 10);
    assert(player.level == 5);
}

unittest
{
    final class Enemy
    {
        int hp;
    }

    auto engine = new ScriptEngine();
    auto enemy = new Enemy();
    enemy.hp = 40;
    engine["base"] = 2;
    engine["enemy"] = enemy;

    auto result = engine.run(q{
        enemy.hp = enemy.hp + base;
        return enemy.hp;
    });

    assert(result.toInt() == 42);
    assert(engine["base"].toInt() == 2);
    assert(enemy.hp == 42);
}

unittest
{
    struct StatsTemplate
    {
        int hp;
        int mp;
    }

    auto engine = new ScriptEngine();
    engine.bindType!StatsTemplate("StatsTemplate");

    auto result = engine.run(q{
        auto s = StatsTemplate.new({ hp = 11, mp = 7 });
        auto infoS = typeinfo(StatsTemplate);
        return s.hp + s.mp + length(infoS.chain);
    });

    assert(result.toInt() == 19);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindType!BindTypeEnumFixture("Job");
    engine.bindType!BindTypeStringEnumFixture("Labels");

    auto result = engine.run(q{
        if (Job.State.idle != 3 || Job.State.running != 7) return -1;
        if (Job.maxRetries != 5) return -2;
        if (Labels.Label.primary != "main") return -3;
        return Job.State.running + Job.maxRetries;
    });

    assert(result.toInt() == 12);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindType!BindTypeEnemy("BindTypeEnemy");

    auto result = engine.run(q{
        auto enemy = BindTypeEnemy({ hp = 42, role = "boss" });
        auto text = enemy.shout("!");
        auto info = typeinfo(enemy);
        if (text != "boss:42!") {
            return -10;
        }
        if (length(info.chain) < 1) {
            return -20;
        }
        return length(info.chain);
    });

    assert(result.toInt() >= 1);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.bindType!BindTypeFeatures("BindTypeFeatures");
    auto reflectedFeature = Value.reflect(new BindTypeFeatures(1, 1));
    assert("opBinary+" in reflectedFeature.tableValue);
    assert("opUnary-" in reflectedFeature.tableValue);

    auto result = engine.run(q{
        auto feature = BindTypeFeatures(6, 7);
        return BindTypeFeatures.combine(4, 2) + (feature + 8) + (-feature);
    });

    assert(result.toInt() == 50);
}

unittest
{
    struct Stats
    {
        int hp;
        int mp;
    }

    auto engine = new ScriptEngine();
    auto stats = Stats(12, 8);
    engine.bind("stats", Value.reflect(stats));

    auto result = engine.run(q{
        stats.hp = 77;
        return stats.hp;
    });

    assert(result.toInt() == 77);
    assert(stats.hp == 12);
}

unittest
{
    struct DefaultMethod
    {
        int value(int increment = 5)
        {
            return 10 + increment;
        }
    }

    auto engine = new ScriptEngine();
    engine.bind("item", Value.reflect(DefaultMethod()));
    auto result = engine.run(q{
        auto getterStyle = item.value;
        auto omitted = item.value();
        auto explicitValue = item.value(2);
        return getterStyle + omitted + explicitValue;
    });
    assert(result.toInt() == 42);
}

unittest
{
    final class Gauge
    {
        private int current;

        void set(int value)
        {
            current = value;
        }

        int read() const
        {
            return current;
        }
    }

    auto engine = new ScriptEngine();
    auto gauge = new Gauge();
    engine.bind("gauge", Value.reflect(gauge));

    auto result = engine.run(q{
        gauge.set = 41;
        gauge.set = gauge.read + 1;
        return gauge.read;
    });

    assert(result.toInt() == 42);
}

unittest
{
    final class Gauge
    {
        private int current;

        int value() const
        {
            return current;
        }

        void value(int next)
        {
            current = next;
        }

        int value(int left, int right) const
        {
            return current + left + right;
        }
    }

    auto engine = new ScriptEngine();
    auto gauge = new Gauge();
    auto reflectedGauge = Value.reflect(gauge);
    assert(reflectedGauge.propertyGetter("value") !is null);
    assert(reflectedGauge.propertySetter("value") !is null);
    assert("__dua_get_value" !in reflectedGauge.tableValue);
    assert("__dua_set_value" !in reflectedGauge.tableValue);
    engine.bind("gauge", reflectedGauge);

    auto result = engine.run(q{
        gauge.value = 39;
        auto readAsProperty = gauge.value;
        auto readAsMethod = gauge.value();
        return readAsProperty + readAsMethod + gauge.value(1, 2);
    });

    assert(result.toInt() == 120);
}

unittest
{
    final class Gauge
    {
        private int current;

        int value() const { return current; }
        void value(int next) { current = next; }
    }

    auto engine = new ScriptEngine();
    auto reflected = Value.reflect(new Gauge());
    reflected.tableValue["__dua_get_value"] = Value.from(11);
    reflected.tableValue["__dua_set_value"] = Value.from(22);
    engine.bind("gauge", reflected);

    auto result = engine.run(q{
        gauge.value = 7;
        auto spread = { ...gauge };
        return [gauge.value, spread.__dua_get_value, spread.__dua_set_value];
    });

    assert(result.arrayValue[0].toInt() == 7);
    assert(result.arrayValue[1].toInt() == 11);
    assert(result.arrayValue[2].toInt() == 22);
}

unittest
{
    struct Proxy
    {
        int currentValue;

        int value() const
        {
            return currentValue;
        }

        void value(int next)
        {
            currentValue = next;
        }

        int value(int left, int right) const
        {
            return currentValue + left + right;
        }
    }

    auto engine = new ScriptEngine();
    Proxy proxy = Proxy(7);
    auto reflectedProxy = Value.reflect(proxy);
    engine.bind("proxy", reflectedProxy);

    auto result = engine.run(q{
        proxy.value = 39;
        auto propertyValue = proxy.value;
        auto explicitValue = proxy.value();
        auto overloadedValue = proxy.value(1, 2);
        return [propertyValue, explicitValue, overloadedValue, proxy.value];
    });

    assert(result.arrayValue[0].toInt() == 39);
    assert(result.arrayValue[1].toInt() == 39);
    assert(result.arrayValue[2].toInt() == 42);
    assert(result.arrayValue[3].toInt() == 39);
    assert(reflectedProxy.tableValue["value"].kind == ValueKind.function_);
    assert(proxy.currentValue == 7);
}

unittest
{
    final class Owner
    {
        struct FieldProxy
        {
            Owner owner;

            int x() const
            {
                return owner.currentX;
            }

            void x(int next)
            {
                owner.currentX = next;
            }
        }

        int currentX = 11;

        FieldProxy point()
        {
            return FieldProxy(this);
        }
    }

    auto engine = new ScriptEngine();
    auto owner = new Owner();
    engine.bind("owner", Value.reflect(owner));

    auto result = engine.run(q{
        auto before = owner.point.x;
        owner.point.x = 42;
        auto after = owner.point.x;
        return [before, after, owner.point.x];
    });

    assert(result.arrayValue[0].toInt() == 11);
    assert(result.arrayValue[1].toInt() == 42);
    assert(result.arrayValue[2].toInt() == 42);
    assert(owner.currentX == 42);
}

unittest
{
    auto engine = new ScriptEngine();

    auto result = engine.run(q{
        auto obj = {
            value = 0,
            get = () { return this.value; },
            set = (any v) { this.value = v; }
        };
        obj.set = 5;
        obj.set = obj.get + 2;
        return obj.get + obj.value;
    });

    assert(result.toInt() == 14);
}

unittest
{
    auto engine = new ScriptEngine();

    auto result = engine.run(q{
        auto point = {
            x = 3,
            move = (any delta) {
                this.x = this.x + delta;
                return this.x;
            }
        };
        return point.move(4);
    });

    assert(result.toInt() == 7);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.load(q{
        any add(any a, any b) {
            return a + b;
        }
    });

    auto result = engine.call("add", [Value.from(40), Value.from(2)]);
    assert(result.toInt() == 42);
}

unittest
{
    auto engine = new ScriptEngine();
    immutable scriptPath = "__dua_runtime_file_test.dua";
    scope(exit)
    {
        if (exists(scriptPath))
        {
            remove(scriptPath);
        }
    }

    write(scriptPath, q{
        any add(any a, any b) {
            return a + b;
        }
        return add(10, 32);
    });

    auto runResult = engine.runFile(scriptPath);
    assert(runResult.toInt() == 42);

    write(scriptPath, q{
        any mul(any a, any b) {
            return a * b;
        }
    });
    engine.loadFile(scriptPath);
    assert(engine.call("mul", [Value.from(6), Value.from(7)]).toInt() == 42);
}

unittest
{
    auto engine = new ScriptEngine();
    immutable missingPath = "__dua_missing_file_test.dua";
    if (exists(missingPath))
    {
        remove(missingPath);
    }

    auto runOutcome = engine.runFileSafe(missingPath);
    assert(!runOutcome.ok);
    assert(runOutcome.errorMessage.length > 0);

    auto loadOutcome = engine.loadFileSafe(missingPath);
    assert(!loadOutcome.ok);
    assert(loadOutcome.errorMessage.length > 0);
}

unittest
{
    auto engine = new ScriptEngine();
    engine.load(q{
        any makeCounter(any start) {
            auto value = start;
            return (any step) {
                value = value + step;
                return value;
            };
        }

        auto counter = makeCounter(10);
    });

    auto counter = engine.getGlobal("counter");
    assert(counter.kind == ValueKind.function_);
    auto next = counter.functionValue.invoke([Value.from(5)]);
    assert(next.toInt() == 15);
}

unittest
{
    struct Settings
    {
        int volume;
        bool muted;
    }

    Value[string] table;
    table["volume"] = Value.from(15);
    table["muted"] = Value.from(true);
    auto value = Value.from(table);

    auto settings = value.to!Settings();
    assert(settings.volume == 15);
    assert(settings.muted);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto ok, value = pcall(() { return 9; });
        auto failed, err = pcall(() { return missingValue; });
        auto xok, xval = xpcall(() { return nope; }, (any msg) { return "handled"; });
        if (ok && !failed && !xok) {
            return value + string.len(err) + string.len(xval);
        }
        return -1;
    });

    assert(result.toInt() > 9);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto t = {};
        t = setmetatable(t, { __index = { hp = 30 } });
        return t.hp + table.len(getmetatable(t));
    });
    assert(result.toInt() == 31);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto info = typeof({ hp = 1 });
        if (info.kind != "table") {
            return -10;
        }
        if (length(info.chain) != 0) {
            return -20;
        }
        if (length(info) != 3) {
            return -30;
        }
        return 0;
    });
    assert(result.toInt() == 0);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto obj = {};
        obj = setmetatableWithType(obj, { __index = { hp = 10 } }, "Enemy", "Actor");
        auto info = typeinfo(obj);
        if (obj.hp != 10) {
            return -10;
        }
        if (length(info.chain) != 2) {
            return -20;
        }
        if (info.chain[0] != "Enemy") {
            return -30;
        }
        if (info.chain[1] != "Actor") {
            return -35;
        }
        return length(info.chain);
    });
    assert(result.toInt() == 2);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto v = 10 & 3;
        v = v + (8 >> 1);
        v = v + (1 << 3);
        v = v + (6 ^ 3);
        v = v + (4 | 1);
        return v;
    });
    assert(result.toInt() == 24);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto key = "name";
        auto tbl = { [key] = "mage", 7, 8, fixed = 1 };
        return tbl.name ~ ":" ~ tbl[0] ~ ":" ~ tbl[1] ~ ":" ~ tbl.fixed;
    });
    assert(result.toHostString() == "mage:7:8:1");
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto tbl = { 11, 22, name = "mage" };
        auto foundZero = false;
        foreach (k, v; tbl) {
            if (k == 0 && v == 11) { foundZero = true; }
        }
        return foundZero;
    });
    assert(result.truthy());
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto a, b, c = [1, 2, 3];
        a, b = [b, a];
        return [a, b, c];
    });
    assert(result.arrayValue[0].toInt() == 2);
    assert(result.arrayValue[1].toInt() == 1);
    assert(result.arrayValue[2].toInt() == 3);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto co = coroutine.create((any start) {
            auto current = start;
            yield current;
            current = current + 1;
            yield current;
            return current + 1;
        });

        auto ok1, v1 = coroutine.resume(co, 5);
        auto ok2, v2 = coroutine.resume(co);
        auto ok3, v3 = coroutine.resume(co);
        auto status = coroutine.status(co);

        if (ok1 && ok2 && ok3 && status == "dead") {
            return v1 + v2 + v3;
        }
        return -1;
    });

    assert(result.toInt() == 18);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto co = coroutine.create(() {
            error("coroutine failed");
        });

        auto ok1, message1 = coroutine.resume(co);
        auto status = coroutine.status(co);
        auto ok2, message2 = coroutine.resume(co);
        return [ok1, message1, status, ok2, message2];
    });

    assert(!result.arrayValue[0].truthy());
    auto message = result.arrayValue[1].toHostString();
    assert(message.canFind("@ <global>:"), message);
    assert(message.canFind("coroutine failed"), message);
    assert(result.arrayValue[2].toHostString() == "dead");
    assert(!result.arrayValue[3].truthy());
    assert(result.arrayValue[4].toHostString() == message);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto co = coroutine.create(() {
            yield coroutine.running();
            return 42;
        });
        auto copied = co;
        auto spread = { ...co };

        // A script field with the old implementation name cannot redirect either
        // the original handle or a normal Value copy of that handle.
        co.__coid = 999999;
        auto ok1, running = coroutine.resume(copied);
        running.__coid = -1;
        auto ok2, answer = coroutine.resume(running);

        auto fake = { __coid = 1 };
        auto fakeRejected = false;
        try {
            coroutine.status(fake);
        } catch (error) {
            fakeRejected = true;
        }

        return [
            ok1,
            coroutine.status(co) == "dead",
            ok2,
            answer == 42,
            fakeRejected,
            length(table.keys(spread)) == 0,
            co.__coid == 999999,
            running.__coid == -1
        ];
    });

    foreach (value; result.arrayValue)
        assert(value.truthy());
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto text = string.trim("  Dua  ");
        if (!string.contains(text, "ua")) {
            return -1;
        }
        return string.replace(text, "ua", "UA");
    });
    assert(result.toHostString() == "DUA");
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto replaced = string.replace("a-b-c", "-", ":");
        return string.len(replaced) + math.min(6, 2, 9) + math.max(1, 5, 3);
    });
    assert(result.toInt() == 12);
}

unittest
{
    // Keep the complete standard-library surface installed by a fresh engine.
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        return typeof(error).kind == "function_"
            && typeof(length).kind == "function_"
            && typeof(map).kind == "function_"
            && typeof(string).kind == "table"
            && typeof(math).kind == "table"
            && typeof(table).kind == "table"
            && typeof(io).kind == "table"
            && typeof(os).kind == "table"
            && typeof(utf8).kind == "table"
            && typeof(debug).kind == "table"
            && typeof(time).kind == "table"
            && typeof(json).kind == "table"
            && typeof(coroutine).kind == "table";
    });
    assert(result.truthy());
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto addOne = (any x) => x + 1;
        auto twice = (any v) => v * 2;
        auto composed = twice(addOne(20));
        auto pair = (any a, any b) => a + b;
        return composed + pair(1, 2);
    });
    assert(result.toInt() == 45);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto box = { v = 0 };
        auto sink = (any x) :> rawset(box, "v", x * 3);
        sink(7);
        return box.v;
    });
    assert(result.toInt() == 21);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto values = { first = 1, second = 2, };
        return values.first + values.second;
    });
    assert(result.toInt() == 3);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto value = 0;
        auto assign = (int next) :> value = next;
        assign(42);
        return value;
    });
    assert(result.toInt() == 42);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        void consume() {
            42;
        }
        auto inferred = () {
            42;
        };
        return consume() == null && inferred() == null;
    });
    assert(result.kind == ValueKind.boolean && result.booleanValue);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto ev0 = filter(map([1, 2, 3, 4, 5], (any x) => x * 2), (any x) => x % 4 == 0)[0];
        auto ev1 = filter(map([1, 2, 3, 4, 5], (any x) => x * 2), (any x) => x % 4 == 0)[1];

        auto stats = { hp = 10, mp = 7, sp = 4 };
        auto boosted = table.map(stats, (any v, any k) => v + 1);
        auto picked = table.filter(boosted, (any v, any k) => v >= 8);

        return ev0 + ev1 + picked.hp + picked.mp + table.len(picked);
    });
    assert(result.toInt() == 33);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        // comment
        /+ outer
            /+ inner +/
        +/
        return length([10, 20, 30, 40][1 .. $]);
    });
    assert(result.toInt() == 3);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto name = "Dua";
        auto level = 7;
        return i"Hello, $(name)! Lv.$(level)";
    });
    assert(result.toHostString() == "Hello, Dua! Lv.7");
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto table = { nested = { value = 3 } };
        return i"$$score=$(1 + 2, table.nested.value)";
    });
    assert(result.toHostString() == "$score=33");
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto nested = { value = 1 };
        auto original = { name = "hero", hp = 100, nested = nested };
        auto copied = { ...original, hp = 75 };
        copied.nested.value = 9;

        auto left = [1, 2];
        auto shared = left;
        shared[0] = 8;
        auto right = [4, 5];
        auto combined = [...left, 3, ...right];
        combined[0] = 1;
        copied.name = "mage";

        return original.name ~ ":" ~ original.hp ~ ":" ~ original.nested.value
            ~ ":" ~ left[0] ~ combined[0] ~ combined[2] ~ combined[4];
    });
    assert(result.toHostString() == "hero:100:9:8135");
}

unittest
{
    auto engine = new ScriptEngine();
    RunOptions options;
    options.typeCheck = true;
    auto result = engine.run(q{
        double one = 1.;
        double identity(double value) { return value; }
        return [one, 0., -42., 1.+2., identity(2.), (1.), 1.25, [1., 2.][1]];
    }, options);
    auto expected = [1.0, 0.0, -42.0, 3.0, 2.0, 1.0, 1.25, 2.0];
    assert(result.arrayValue.length == expected.length);
    foreach (index, value; result.arrayValue)
    {
        assert(value.kind == ValueKind.floating);
        assert(value.toFloat() == expected[index]);
    }

    assert(engine.run("auto values = [10, 20, 30]; return values[1..3][0];").toInt() == 20);
    assert(engine.run("int next(int value) { return value + 1; } return 1.next();").toInt() == 2);
}

private struct RuntimeAliasAngleFixture
{
    double value;
    alias value this;
}

private struct RuntimeAliasWrapperFixture
{
    RuntimeAliasAngleFixture value;
    alias value this;
}

unittest
{
    auto engine = new ScriptEngine();
    auto wrapper = RuntimeAliasWrapperFixture(RuntimeAliasAngleFixture(6.25));
    engine.bind("wrapper", Value.reflect(wrapper));
    engine.bindType!RuntimeAliasWrapperFixture("NamedWrapper");

    auto result = engine.run(q{
        auto reflected = typeinfo(wrapper);
        auto constructed = NamedWrapper({ value = { value = 2.5 } });
        auto constructedInfo = typeinfo(constructed);
        return [
            reflected.chain[0], length(reflected.aliasThisChain),
            wrapper is RuntimeAliasAngleFixture, wrapper is double,
            constructedInfo.chain[0], length(constructedInfo.aliasThisChain)
        ];
    });

    assert(result.arrayValue[0].toHostString() == "RuntimeAliasWrapperFixture");
    assert(result.arrayValue[1].toInt() == 2);
    assert(result.arrayValue[2].truthy() && result.arrayValue[3].truthy());
    assert(result.arrayValue[4].toHostString() == "NamedWrapper");
    assert(result.arrayValue[5].toInt() == 2);
}

unittest
{
    auto engine = new ScriptEngine();
    auto result = engine.run(q{
        auto source = setmetatableWithType({ hp = 10 }, { __index = { mp = 5 } }, "Player");
        auto copied = { ...source };
        auto info = typeinfo(copied);
        return copied.hp + length(info.chain) + (getmetatable(copied) == null ? 1 : 100);
    });
    assert(result.toInt() == 11);
}
