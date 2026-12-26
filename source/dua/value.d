module dua.value;
import dua.attributes;
version(DuaValueProfile) import dua.valueProfile;

import std.algorithm : map;
import std.array : array;
import std.conv : convTo = to;
import std.exception : enforce;
import std.format : format;
import std.string : indexOf, join;
import std.meta : NoDuplicates, AliasSeq, staticIndexOf, staticMap;
import std.traits : Select, ParameterStorageClassTuple, ParameterStorageClass, BaseClassesTuple, FieldTypeTuple, FieldNameTuple, ForeachType, fullyQualifiedName, hasUDA, KeyType, OriginalType, ParameterDefaults, Parameters, ReturnType, Unqual, ValueType, Variadic, isAggregateType, isAssociativeArray, isCallable, isDelegate, isDynamicArray, isFloatingPoint, isIntegral, isInstanceOf, isSomeString, isStaticArray, variadicFunctionStyle;
import std.typecons : Tuple;
import std.sumtype : SumType;
import std.range.primitives : isForwardRange, isInfinite, hasLength;
import std.math : isFinite;
import dua.type_syntax;
import dua.native_defaults;

/// Location of a Dua call expression. line == 0 means no script caller.
struct CallSite
{
    string moduleName;
    string sourceName;
    size_t line;
}

abstract class CallableValue
{
    string debugName;

    this(string debugName)
    {
        this.debugName = debugName;
    }

    /// 呼出し式はこのマスクを参照し、必要な引数だけを遅延します。
    bool lazyParameter(size_t index) const { return false; }
    bool refParameter(size_t index) const { return false; }
    string resultType() const { return ""; }

    Value[] prepareArguments(Value[] args) {
        foreach(index,ref arg;args) if(!lazyParameter(index) && !refParameter(index)) arg=forceArgument(arg);
        return args;
    }

    abstract Value invoke(Value[] args);

    /// Existing host callables need only implement invoke(args).
    Value invokeWithContext(Value[] args, CallSite caller)
    {
        return invoke(args);
    }

    Value invokeOn(const(Object) receiver, Value[] args, CallSite caller)
    {
        return invokeWithContext(args, caller);
    }

    size_t expectedArity() const
    {
        return size_t.max;
    }

    size_t minimumArity() const
    {
        auto arity = expectedArity();
        return arity == size_t.max ? 0 : arity;
    }

    size_t maximumArity() const
    {
        return expectedArity();
    }

    bool acceptsArity(size_t arity) const
    {
        return arity >= minimumArity() && arity <= maximumArity();
    }
}

/// 通常のdelegate値と区別する内部の未評価引数。
abstract class DeferredArgument : CallableValue
{
    this() { super("lazy argument"); }
    override size_t expectedArity() const { return 0; }
}

private final class MappedArgument : DeferredArgument
{
    Value original;
    Value delegate(Value) map;
    string mappedType;
    this(Value original,Value delegate(Value) map,string mappedType) {this.original=original;this.map=map;this.mappedType=mappedType;}
    override string resultType() const {return mappedType.length ? mappedType : argumentType(cast(Value)original);}
    override Value invoke(Value[] args) {return map(forceArgument(original));}
}

/// 引数の変換も、lazy式が使用される時点まで遅延させます。
Value mapDeferredArgument(Value argument,Value delegate(Value) map,string mappedType="")
{
    if(argument.kind==ValueKind.function_ && cast(DeferredArgument)argument.functionValue !is null)
        return Value.fromFunction(new MappedArgument(argument,map,mappedType));
    return map(argument);
}

Value forceArgument(Value value)
{
    if (value.kind == ValueKind.function_)
        if (auto deferred = cast(DeferredArgument)value.functionValue)
            return deferred.invoke([]);
    return value;
}

string argumentType(Value value)
{
    switch(value.kind) {
        case ValueKind.function_:
            if(auto thunk=cast(DeferredArgument)value.functionValue) return thunk.resultType();
            return "function";
        case ValueKind.integer:return "int";
        case ValueKind.floating:return "double";
        case ValueKind.boolean:return "bool";
        case ValueKind.string_:return "string";
        case ValueKind.array:
            return value.arrayElementType.length ? value.arrayElementType~"[]" : "array";
        case ValueKind.null_:return "null";
        default:return value.nativeTypeName;
    }
}

private int lazyTypeScore(string actual,string expected)
{
    import std.algorithm : canFind;
    import std.string : endsWith;
    if(actual==expected)return 10;
    if(expected=="any")return 0;
    if(actual=="function" && expected.canFind("delegate("))return 5;
    if(actual=="array" && expected.endsWith("[]"))return 2;
    if(actual.endsWith("[]") && expected.endsWith("[]"))
        return lazyTypeScore(actual[0..$-2],expected[0..$-2]);
    if(["int","long","uint","ulong","short","ushort","byte","ubyte"].canFind(actual)
        && ["int","long","uint","ulong","short","ushort","byte","ubyte","float","double","real"].canFind(expected))return 3;
    if(["float","double","real"].canFind(actual) && ["float","double","real"].canFind(expected))return 3;
    return -1;
}
package(dua) enum canTransferStruct(T) = is(Unqual!T == struct)
    && reusableHostSnapshot!T && shallowHostSnapshot!T;

final class ReflectedCallable : CallableValue
{
    private alias Plain = Value delegate(Value[]);
    private alias Contextual = Value delegate(Value[], CallSite);
    private alias Receiver = Value delegate(const(Object), Value[], CallSite);
    // The public constructor can supply independent callbacks. Keep even
    // a shadowed callback alive, with the original precedence on invocation.
    private struct Callbacks
    {
        Plain plain;
        Contextual contextual;
        Receiver receiver;
    }
    private enum Entry : ubyte { plain, contextual, receiver, bound, output, multiple }
    private union
    {
        Plain invoker;
        Contextual contextualInvoker;
        Receiver receiverInvoker;
        Value delegate(Value[] args, CallSite caller, ArrayOutput* output) arrayInvoker;
        Callbacks* callbacks;
    }
    package(dua) Value invokeArray(Value[] args, CallSite caller, ArrayOutput* output)
    {
        assert(supportsOutput);
        return arrayInvoker(args, caller, output);
    }
    private int delegate(scope const(Value)[] args) argumentMatcher;
    bool[] lazyParameters;
    string[] parameterTypes;
    string returnType;
    override bool lazyParameter(size_t index) const {
        return index<lazyParameters.length && lazyParameters[index];
    }
    override string resultType() const { return returnType; }
    // The public constructor accepts the full size_t range. Only unusual
    // bounds need storage beyond the common fixed and variadic signatures.
    private struct WideBounds
    {
        Object owner;
        size_t minimum, maximum;
    }
    private union
    {
        Object lifetimeOwner;
        WideBounds* wide;
    }
    private ushort lower, upper;
    private size_t minimum() const { return lower == ushort.max ? wide.minimum : lower; }
    private size_t maximum() const
    {
        if (lower == ushort.max) return wide.maximum;
        return upper == ushort.max ? size_t.max : upper;
    }

    // 内部で実際に D の戻り値を変換する宣言だけを対象とする。
    // 外部の invoker が既存の Value を返す場合は returnType の文字列では判断できない。
    private bool freshResult;
    private Entry entry;
    package(dua) bool supportsOutput() const { return entry == Entry.output; }
    package(dua) bool borrowsArguments;

    // Keep the publicly mutable callable and its arrays per binding. Only the
    // declaration's conversion, overload matcher and immutable names are shared.
    private ReflectedCallable bindOwner(Object owner)
    {
        assert(entry == Entry.receiver);
        auto bound = new ReflectedCallable(debugName, minimum, null, owner, argumentMatcher,
            maximum, maximum == size_t.max, null, receiverInvoker,
            lazyParameters.dup, parameterTypes.dup, returnType);
        bound.freshResult = freshResult;
        bound.borrowsArguments = borrowsArguments;
        bound.entry = Entry.bound;
        return bound;
    }
    private ReflectedCallable returning(T, C = void)()
    {
        // Generated eager invokers convert into an independent tuple. Lazy
        // parameters can still read the original argument after this call.
        static if (!is(C == void))
        {
            borrowsArguments = true;
            static foreach (storage; ParameterStorageClassTuple!C)
                static if ((storage & ParameterStorageClass.lazy_) != 0)
                    borrowsArguments = false;
        }
        static if (canTransferStruct!T)
            freshResult = true;
        return this;
    }

    this(string debugName, size_t minimum, Value delegate(Value[] args) invoker,
        Object lifetimeOwner = null,
        int delegate(scope const(Value)[] args) argumentMatcher = null,
        size_t maximum = size_t.max, bool unbounded = false,
        Value delegate(Value[] args, CallSite caller) contextualInvoker = null,
        Value delegate(const(Object), Value[], CallSite) receiverInvoker = null,
        bool[] lazyParameters=null, string[] parameterTypes=null, string returnType="")
    {
        super(debugName);
        this.lazyParameters=lazyParameters; this.parameterTypes=parameterTypes; this.returnType=returnType;
        maximum = unbounded ? size_t.max : maximum == size_t.max ? minimum : maximum;
        if (minimum >= ushort.max || (maximum >= ushort.max && maximum != size_t.max))
        {
            lower = ushort.max;
            wide = new WideBounds(lifetimeOwner, minimum, maximum);
        }
        else
        {
            lower = cast(ushort) minimum;
            upper = cast(ushort) maximum;
            this.lifetimeOwner = lifetimeOwner;
        }
        if ((invoker !is null && contextualInvoker !is null)
            || (receiverInvoker !is null && (invoker !is null || contextualInvoker !is null)))
        {
            entry = Entry.multiple;
            callbacks = new Callbacks(invoker, contextualInvoker, receiverInvoker);
        }
        else if (receiverInvoker !is null)
        {
            entry = Entry.receiver;
            this.receiverInvoker = receiverInvoker;
        }
        else if (contextualInvoker !is null)
        {
            entry = Entry.contextual;
            this.contextualInvoker = contextualInvoker;
        }
        else this.invoker = invoker;
        this.argumentMatcher = argumentMatcher;
    }

    override Value invoke(Value[] args)
    {
        return invokeWithContext(args, CallSite.init);
    }

    override Value invokeWithContext(Value[] args, CallSite caller)
    {
        final switch (entry)
        {
            case Entry.plain: return invoker(args);
            case Entry.contextual: return contextualInvoker(args, caller);
            case Entry.receiver: return receiverInvoker(null, args, caller);
            case Entry.bound:
                return receiverInvoker(lower == ushort.max ? wide.owner : lifetimeOwner, args, caller);
            case Entry.output: return arrayInvoker(args, caller, null);
            case Entry.multiple:
                return callbacks.contextual is null ? callbacks.plain(args) : callbacks.contextual(args, caller);
        }
    }

    override Value invokeOn(const(Object) receiver, Value[] args, CallSite caller)
    {
        if (entry == Entry.receiver) return receiverInvoker(receiver, args, caller);
        if (entry == Entry.multiple && callbacks.receiver !is null)
            return callbacks.receiver(receiver, args, caller);
        return invokeWithContext(args, caller);
    }

    override size_t expectedArity() const
    {
        return minimum == maximum ? minimum : size_t.max;
    }

    override size_t minimumArity() const
    {
        return minimum;
    }

    override size_t maximumArity() const
    {
        return maximum;
    }

    int matchArguments(scope const(Value)[] args) const
    {
        if (!acceptsArity(args.length))
            return -1;
        return argumentMatcher is null ? 0 : argumentMatcher(args);
    }

    string arityDescription() const
    {
        if (minimum == maximum)
            return format("%s", minimum);
        if (maximum == size_t.max)
            return format("at least %s", minimum);
        return format("%s to %s", minimum, maximum);
    }

}

// Generated dispatchers can transfer a result or borrow a buffer only
// when every candidate has the corresponding property.
private T forwarding(T)(T dispatch, scope ReflectedCallable[] candidates...)
{
    dispatch.borrowsArguments = candidates.length != 0;
    dispatch.freshResult = candidates.length != 0;
    foreach (candidate; candidates)
    {
        if (!candidate.freshResult) dispatch.freshResult = false;
        if (!candidate.borrowsArguments) dispatch.borrowsArguments = false;
    }
    return dispatch;
}

final class OverloadedReflectedCallable : CallableValue
{
    // A slice of class references can use at most size_t.max / pointer
    // size entries. Keep both flags in the available length bits so a
    // generated group still costs one slice. The GC sees a plain pointer.
    static assert(ReflectedCallable.sizeof >= 4);
    private import std.bitmanip : bitfields;
    private ReflectedCallable* candidates;
    private mixin(bitfields!(size_t, "candidateCount", size_t.sizeof * 8 - 2,
                             bool, "borrowsArguments", 1, bool, "freshResult", 1));
    private @property inout(ReflectedCallable[]) overloads() inout
    {
        return candidates[0 .. candidateCount];
    }

    // Only the binding machinery owns the candidate list. Public callers
    // can replace candidates even while resolution is in progress.
    package(dua) static OverloadedReflectedCallable generated(string name, ReflectedCallable[] choices)
    {
        return forwarding(new OverloadedReflectedCallable(name, choices), choices);
    }

    this(string debugName, ReflectedCallable[] overloads)
    {
        super(debugName);
        candidates = overloads.ptr;
        candidateCount = overloads.length;
    }

    // lazy候補がある集合では、選択前にどの引数も実行しません。
    override bool lazyParameter(size_t index) const {
        foreach(candidate;overloads) foreach(flag;candidate.lazyParameters) if(flag)return true;
        return false;
    }
    override string resultType() const {
        if(!overloads.length)return "";
        auto result=overloads[0].returnType;
        foreach(candidate;overloads) if(candidate.returnType!=result)return "";
        return result;
    }
    override Value[] prepareArguments(Value[] args) {
        if(!lazyParameter(0)) return super.prepareArguments(args);
        return args;
    }
    private ReflectedCallable selectDeferred(Value[] args) {
        ReflectedCallable selected;
        int best=int.min;
        bool ambiguous;
        foreach(candidate;overloads) {
            if(!candidate.acceptsArity(args.length))continue;
            int score;
            bool matches=true;
            foreach(index,arg;args) {
                enforce(index<candidate.parameterTypes.length,"Lazy variadic overload resolution is not supported");
                auto actual=argumentType(arg);
                enforce(actual.length && actual!="any",
                    "Cannot determine argument type without evaluation for lazy overload '"~debugName~"'; use an explicit cast or typed function");
                auto part=lazyTypeScore(actual,candidate.parameterTypes[index]);
                if(part<0){matches=false;break;} score+=part;
            }
            if(!matches)continue;
            score-=cast(int)(candidate.maximumArity()-args.length);
            if(score>best){selected=candidate;best=score;ambiguous=false;}
            else if(score==best)ambiguous=true;
        }
        enforce(selected !is null,"No overload matches unevaluated arguments for '"~debugName~"'");
        enforce(!ambiguous,"Ambiguous lazy overload for '"~debugName~"'");
        return selected;
    }
    override bool acceptsArity(size_t arity) const
    {
        // オーバーロード集合の既定範囲では、必要引数のある関数まで
        // 括弧省略で呼ばれるため、実際の各候補を確認します。
        foreach (overload; overloads)
            if (overload.acceptsArity(arity)) return true;
        return false;
    }

    override Value invoke(Value[] args)
    {
        return invokeWithContext(args, CallSite.init);
    }

    override Value invokeWithContext(Value[] args, CallSite caller)
    {
        return invokeOn(null, args, caller);
    }

    override Value invokeOn(const(Object) receiver, Value[] args, CallSite caller)
    {
        if(lazyParameter(0)) {
            auto selected=selectDeferred(args);
            return selected.invokeOn(receiver,selected.prepareArguments(args),caller);
        }
        ReflectedCallable match;
        int bestScore = int.min;
        bool ambiguous;
        foreach (overload; overloads)
        {
            auto score = overload.matchArguments(args);
            if (score < 0) continue;
            // Apply preferences only after a successful type/arity match. A
            // valid zero-argument call can have a negative preference score.
            score -= overload.maximumArity() == size_t.max ? 1
                : cast(int) (overload.maximumArity() - args.length);
            if (score > bestScore)
            {
                match = overload;
                bestScore = score;
                ambiguous = false;
            }
            else if (score == bestScore)
            {
                ambiguous = true;
            }
        }
        enforce(match !is null,
            format("Function '%s' has no overload matching %s arguments (allowed: %s)",
                debugName, args.length, allowedArities()));
        enforce(!ambiguous,
            format("Function '%s' has multiple matching overloads for %s arguments", debugName, args.length));
        return match.invokeOn(receiver, args, caller);
    }

    // enforce evaluates its message lazily; successful calls need no strings.
    private string allowedArities() const
    {
        string[] allowed;
        foreach (overload; overloads) allowed ~= overload.arityDescription();
        return allowed.join(", ");
    }
}

unittest
{
    auto one = new ReflectedCallable("select", 1, args => args[0]);
    auto two = new ReflectedCallable("select", 2, args => args[1]);
    auto callable = new OverloadedReflectedCallable("select", [one, two]);
    assert(callable.invoke([Value.from(10)]).toInt() == 10);
    assert(callable.invoke([Value.from(10), Value.from(20)]).toInt() == 20);
    try { callable.invoke([]); assert(0); }
    catch (Exception error)
        assert(error.msg == "Function 'select' has no overload matching 0 arguments (allowed: 1, 2)");
    auto ambiguous = new OverloadedReflectedCallable("select", [one, one]);
    try { ambiguous.invoke([Value.from(10)]); assert(0); }
    catch (Exception error)
        assert(error.msg == "Function 'select' has multiple matching overloads for 1 arguments");
}

// Only explicit host table inspection needs object-specific CallableValue handles.
// Normal script calls carry their receiver in Value and use the shared invoker.
private final class ClassReceiverCallable : CallableValue
{
    private CallableValue target;
    private Object receiver;

    this(CallableValue target, Object receiver)
    {
        super(target.debugName);
        this.target = target;
        this.receiver = receiver;
    }

    override Value invoke(Value[] args) { return invokeWithContext(args, CallSite.init); }
    override Value invokeWithContext(Value[] args, CallSite caller)
    {
        return target.invokeOn(receiver, args, caller);
    }
    override bool acceptsArity(size_t count) const { return target.acceptsArity(count); }
    override Value[] prepareArguments(Value[] args) { return target.prepareArguments(args); }
    override bool lazyParameter(size_t index) const { return target.lazyParameter(index); }
    override bool refParameter(size_t index) const { return target.refParameter(index); }
    override string resultType() const { return target.resultType(); }
    override size_t expectedArity() const { return target.expectedArity(); }
    override size_t minimumArity() const { return target.minimumArity(); }
    override size_t maximumArity() const { return target.maximumArity(); }
}

// The implementation of these operations depends only on T. The owned
// receiver, not a captured Value or a mutable table, supplies the instance.
private abstract class StructReceiver
{
    abstract Value copyValue();
    abstract bool formatValue(out string text);
    abstract bool compareKey(Object other, out bool equal);
}

private final class ReflectedStructStorage(T) : StructReceiver
{
    T value;

    this(T source)
    {
        value = source;
    }

    override Value copyValue()
    {
        version(DuaValueProfile) auto profiling=beginValueProfile("copy:"~T.stringof);
        version(DuaValueProfile) scope(exit)if(profiling)endValueProfile();
        return Value.reflect(value);
    }

    override bool formatValue(out string text)
    {
        static if (!hasNoBindOverload!(T, "toString") && __traits(hasMember, T, "toString")
            && __traits(compiles, format("%s", value)))
        {
            text = format("%s", value);
            return true;
        }
        else return false;
    }

    override bool compareKey(Object other, out bool equal)
    {
        static if (!hasNoBindOverload!(T, "opEquals") && __traits(compiles, value == value))
        {
            auto receiver = cast(ReflectedStructStorage!T) other;
            equal = receiver !is null && value == receiver.value;
            return true;
        }
        else return false;
    }
}

private struct ReflectedClassStorage
{
    // Qualification is enforced by the flags and the qualified type descriptor.
    // Keeping the internal handle rebindable lets Value remain assignable.
    Object instance;
    bool isMutable;
    bool isImmutable;

    this(const(Object) instance, bool isMutable, bool isImmutable) nothrow @nogc
    {
        this.instance = cast(Object) instance;
        this.isMutable = isMutable;
        this.isImmutable = isImmutable;
    }
}

private struct AliasData
{
    Value[] chain;
    Value[] targets;
    // 宣言元の getter が置き換えられたときは高速変換を使わない。
    CallableValue originalGetter;
}

// Receiver-independent metadata is built once per reflected D type/thread.
// Installed arrays are read-only internally; metadata setters take snapshots
// and replace the instance's array instead of mutating these shared buffers.
private struct ReflectedTypeMetadata(T)
{
    static Value[] typeChain;
    static Value[] aliasChain;
    static AliasData sharedAliases;

    static Value[] chain()
    {
        if (typeChain is null)
        {
            typeChain = [Value.from(T.stringof)];
            static if (is(T == class))
                static foreach (Base; BaseClassesTuple!T)
                    typeChain ~= Value.from(Base.stringof);
        }
        return typeChain;
    }
}

private template hasAggregateAliasThis(T)
{
    static if (!__traits(getAliasThis, T).length || isInstanceOf!(Tuple, T))
        enum hasAggregateAliasThis = false;
    else
    {
        enum member = __traits(getAliasThis, T)[0];
        alias Member = typeof(mixin("(*cast(T*) null)." ~ member));
        static if (isCallable!Member && !isAggregateType!Member)
            alias Target = Unqual!(ReturnType!Member);
        else
            alias Target = Unqual!Member;
        enum hasAggregateAliasThis = isAggregateType!Target;
    }
}

enum ValueKind
{
    null_,
    integer,
    floating,
    boolean,
    string_,
    array,
    associativeArray,
    table,
    struct_,
    function_,
    native
}

// Optional table roles are independent of native field and receiver storage.
// Allocate this record on the first write, never just to inspect a value.
private struct TableMetadata
{
    Value* declaredMetatable;
    string explicitTableType;
    Value[] explicitTableChain;
    Object moduleOwner;
    Value delegate(Value)[string][string] fieldConstraints;
    Object coroutineState;
    bool classPrototype;
    string function(const(Object)) stringifier;
    Value delegate() copyOverride;
}

/// Reference storage makes table identity explicit. Copies of Value (including
/// module exports already handed to an importer) therefore observe additions.
private class TableStorage
{
    Value.Handle handle;
    this() { handle.table = this; }
    TableMetadata* metadata;

    TableMetadata* ensureMetadata()
    {
        if (metadata is null) metadata = new TableMetadata;
        return metadata;
    }

    bool classPrototype() const { return metadata !is null && metadata.classPrototype; }

    // 転送先の型だけなら型ごとに共有する。バインド済みの対象は個別に所有する。
    AliasData* aliases;
    final inout(Value[]) aliasThisChain() inout { return aliases is null ? null : aliases.chain; }
    final inout(Value[]) aliasThisTargets() inout { return aliases is null ? null : aliases.targets; }
    final inout(CallableValue) originalAliasGetter() inout { return aliases is null ? null : aliases.originalGetter; }

    final AliasData* ensureAliases()
    {
        if (aliases is null) aliases = new AliasData;
        return aliases;
    }
    Value[string] entries;
    @property inout(ReflectedMembers) reflected() inout nothrow @nogc { return null; }
    // A type-chain override can wrap a previous copier. Keep its original
    // snapshot and callback ordering without charging all tables for it.
    alias Copier = Value delegate();
    @property Copier copier() const
    {
        auto storage = cast(TableStorage) this;
        if (storage.metadata !is null && storage.metadata.copyOverride !is null)
            return storage.metadata.copyOverride;
        if (storage.storedOwner !is null) return &storage.storedOwner.copyValue;
        return storage.snapshotCopier;
    }
    @property void copier(Copier callback) { ensureMetadata().copyOverride = callback; }
    // Keeps the concrete reflected receiver alive without exposing its type in
    // Value.  Conversion performs a checked cast to ReflectedStructStorage!T,
    // so reflection metadata such as type chains is never treated as identity.
    StructReceiver storedOwner;
    @property Copier snapshotCopier() { return null; }
    final bool hasNativeOwner() const
    {
        return storedOwner !is null || (cast(TableStorage) this).snapshotCopier !is null;
    }
    @property inout(StructReceiver) nativeOwner() inout { return storedOwner; }
    // Shared class descriptors contain no object reference.
    @property auto classStringifier() const
    {
        return metadata is null ? null : metadata.stringifier;
    }
    @property void classStringifier(string function(const(Object)) fn)
    {
        if (fn !is null) ensureMetadata().stringifier = fn;
    }
    Value[] typeChain;
    Value[string] propertyGetters;
    Value[string] propertySetters;
}

private struct ReflectedMemberBinding
{
    Value member;
    Value getter;
    Value setter;
}

// 新しく変換したfield snapshotは、再反射に観測可能な処理がなければそのまま所有できます。
// nativeのコピー/代入/破棄、alias getter、独自range、Valueのcopierは従来の順序を保ちます。
private template reusableHostSnapshot(T, Seen...)
{
    import std.traits : hasElaborateCopyConstructor, hasElaborateAssign, hasElaborateDestructor;
    alias U = Unqual!T;
    static if (is(U == Value)) enum reusableHostSnapshot = false;
    else static if (isSomeString!U || is(U == class)) enum reusableHostSnapshot = true;
    else static if (isAssociativeArray!U) enum reusableHostSnapshot = false;
    else static if (isDynamicArray!U || isStaticArray!U)
        enum reusableHostSnapshot = reusableHostSnapshot!(ForeachType!U, Seen);
    else static if (is(U == struct))
    {
        static if (staticIndexOf!(U, Seen) >= 0 || hasElaborateCopyConstructor!U
            || hasElaborateAssign!U || hasElaborateDestructor!U || isMaterializedHostRange!U
            || hasAggregateAliasThis!U)
            enum reusableHostSnapshot = false;
        else enum reusableHostSnapshot = () {
            static if (__traits(getAliasThis, U).length)
            {
                enum aliasName = __traits(getAliasThis, U)[0];
                static if (__traits(compiles, __traits(getOverloads, U, aliasName)))
                    static if (__traits(getOverloads, U, aliasName).length) return false;
            }
            static foreach (name; FieldNameTuple!U)
                static if (isBindableField!(U, name)
                    && __traits(compiles, convertToValue(mixin("(*cast(U*) null)." ~ name))))
                    static if (!reusableHostSnapshot!(typeof(mixin("(*cast(U*) null)." ~ name)), Seen, U))
                        return false;
            return true;
        }();
    }
    else enum reusableHostSnapshot = !isAggregateType!U;
}

private template shallowHostSnapshot(T, Seen...)
{
    import std.traits : FieldTypeTuple, hasElaborateCopyConstructor, hasElaborateDestructor, isPointer, functionAttributes, FunctionAttribute;
    alias U = Unqual!T;
    static if (is(U == Value) || isAssociativeArray!U) enum shallowHostSnapshot = false;
    else static if (isSomeString!U) enum shallowHostSnapshot = is(ForeachType!U == immutable);
    else static if (isDynamicArray!U || isPointer!U || is(U == class) || is(U == interface) || is(U == union)) enum shallowHostSnapshot = false;
    // pure関数でもpointerやpure delegateのcontext経由で外部可変値を読めるため、遅延しません。
    else static if (isDelegate!U) enum shallowHostSnapshot = !(functionAttributes!U & FunctionAttribute.pure_);
    else static if (isStaticArray!U) enum shallowHostSnapshot = shallowHostSnapshot!(ForeachType!U, Seen);
    else static if (isInstanceOf!(SumType, U))
        enum shallowHostSnapshot = () {
            static foreach (F; U.Types)
                static if (!shallowHostSnapshot!(F, Seen, U)) return false;
            return true;
        }();
    else static if (is(U == struct))
    {
        static if (staticIndexOf!(U, Seen) >= 0 || hasElaborateCopyConstructor!U || hasElaborateDestructor!U)
            enum shallowHostSnapshot = false;
        else enum shallowHostSnapshot = () {
            static foreach (F; FieldTypeTuple!U)
                static if (!shallowHostSnapshot!(F, Seen, U)) return false;
            return __traits(compiles, (ref U target, ref const(U) source) pure nothrow { target = source; });
        }();
    }
    else enum shallowHostSnapshot = !isAggregateType!U;
}

// 反射に副作用がなく、値のsnapshotをネイティブのまま固定できるfieldだけを遅延します。
// 未知のcopy/alias/rangeは従来通りその場で展開します。
private template deferredHostSnapshot(T, Seen...)
{
    alias U = Unqual!T;
    static if (is(U == Value) || isAssociativeArray!U) enum deferredHostSnapshot = false;
    else static if (isSomeString!U) enum deferredHostSnapshot = shallowHostSnapshot!U;
    else static if (isDynamicArray!U || isStaticArray!U)
        enum deferredHostSnapshot = shallowHostSnapshot!(ForeachType!U) && deferredHostSnapshot!(ForeachType!U, Seen);
    else static if (isInstanceOf!(SumType, U))
        enum deferredHostSnapshot = () {
            static foreach (F; U.Types)
                static if (!deferredHostSnapshot!(F, Seen, U) || !shallowHostSnapshot!F) return false;
            return true;
        }();
    else static if (is(U == struct))
    {
        static if (!shallowHostSnapshot!U || isMaterializedHostRange!U || staticIndexOf!(U, Seen) >= 0)
            enum deferredHostSnapshot = false;
        else enum deferredHostSnapshot = () {
            static if (__traits(getAliasThis, U).length && !isInstanceOf!(Tuple, U))
            {
                enum aliasName = __traits(getAliasThis, U)[0];
                alias A = typeof(mixin("(*cast(U*) null)." ~ aliasName));
                static if (isCallable!A && !isAggregateType!A)
                {
                    static if (!__traits(compiles, (ref const(U) value) pure nothrow { return mixin("value." ~ aliasName); })) return false;
                    alias Next = Unqual!(ReturnType!A);
                }
                else alias Next = Unqual!A;
                static if (!deferredHostSnapshot!(Next, Seen, U)) return false;
            }
            static foreach (name; FieldNameTuple!U)
                static if (isBindableField!(U, name) && __traits(compiles, convertToValue(mixin("(*cast(U*) null)." ~ name))))
                    static if (!deferredHostSnapshot!(typeof(mixin("(*cast(U*) null)." ~ name)), Seen, U)) return false;
            return true;
        }();
    }
    else enum deferredHostSnapshot = shallowHostSnapshot!U;
}

private Value delegate() deferHostField(T)(auto ref T source)
{
    // mutable arrayの内容は今固定し、ownerの後日の変更やhost側の上書きを混ぜません。
    static if (isDynamicArray!T && !isSomeString!T) T snapshot = source.dup;
    else T snapshot = source;
    return () {
        auto result = convertToValue(snapshot);
        static if (!reusableHostSnapshot!T) result = result.valueCopy();
        return result;
    };
}

private struct ReflectedMemberPlan
{
    size_t field = size_t.max;
    ReflectedMemberBinding function(Object) bind;
    bool reuseFreshSnapshot;
    bool unary;
}

// A type's member names, binders and hash insertion order contain no receiver.
private final class ReflectedLayout
{
    bool function(Object, TypeInfo, void*) evaluateExactAlias;
    ReflectedMemberPlan[string] members;
    string[] copyOrder;
    size_t[] snapshotCopyFields;
    size_t aliasTargetCount;
    // Private, receiver-free declarations in alias traversal order.
    Value[] aliasDeclarations;
    size_t fieldCount;
}

// Field snapshots hold the converted Dua number. Direct alias conversion
// additionally requires an exact native representation.
private template numericSnapshotType(T, bool exact = false)
{
    alias Types = NoDuplicates!(FieldTypeTuple!T);
    static if (Types.length == 1 && (is(Types[0] == long) || is(Types[0] == double)
            || (!exact && !is(Types[0] == enum) && !is(Unqual!(Types[0]) == bool)
                && (isIntegral!(Types[0]) || isFloatingPoint!(Types[0]))))
            && (!__traits(getAliasThis, T).length
                || staticIndexOf!(__traits(getAliasThis, T)[0], FieldNameTuple!T) >= 0))
    {
        enum allVisible = () {
            static foreach (name; FieldNameTuple!T)
                static if (!isBindableField!(T, name) || !__traits(compiles, mixin("(*cast(T*) null)." ~ name)))
                    return false;
            return true;
        }();
        static if (allVisible) alias numericSnapshotType = Select!(isIntegral!(Types[0]), long, double);
        else alias numericSnapshotType = void;
    }
    else alias numericSnapshotType = void;
}

// An unmodified receiver can be recovered from its native field bits.
// Require one homogeneous, writable type, no hidden bytes and no observable
// copy hooks. Keep alias conversion's stricter numericSnapshotType test.
private template inlineSnapshot(T)
{
    alias Types = NoDuplicates!(FieldTypeTuple!T);
    static if (Types.length == 1 && is(T == struct) && is(T == Unqual!T)
        && !__traits(getAliasThis, T).length && __traits(isPOD, T) && reusableHostSnapshot!T)
    {
        alias F = Types[0];
        static if (is(F == bool) || is(F == string) || is(F == float) || is(F == double)
            || (!is(F == enum) && is(F == Unqual!F) && isIntegral!F))
            enum inlineSnapshot = () {
                static foreach (i, name; FieldNameTuple!T)
                    static if (!isBindableField!(T, name) || !__traits(compiles, mixin("(*cast(T*) null)." ~ name))
                        || __traits(getMember, T, name).offsetof != i * F.sizeof) return false;
                return T.sizeof == FieldTypeTuple!T.length * F.sizeof;
            }();
        else enum inlineSnapshot = false;
    }
    else enum inlineSnapshot = false;
}

private final class InlineScalarMembers(T)
    : ScalarReflectedMembers!(FieldTypeTuple!T[0], FieldTypeTuple!T.length)
{
    T original() const
    {
        T result = void; // Every byte belongs to one of the fields checked by inlineSnapshot.
        static foreach (i, name; FieldNameTuple!T)
            __traits(getMember, result, name) = snapshot[i];
        return result;
    }

    // A bound method must retain only its receiver. Promote once before
    // binding, or before an independent field refresh changes the snapshot.
    override @property inout(StructReceiver) nativeOwner() inout
    {
        if (storedOwner is null)
            (cast(InlineScalarMembers) this).storedOwner = new ReflectedStructStorage!T(original());
        return storedOwner;
    }

    override bool refreshScalar(string name, ref Value value)
    {
        if (storedOwner is null)
        {
            auto plan = name in layout.members;
            if (plan !is null && plan.field != size_t.max && value is box(snapshot[plan.field]))
                return true;
            // A write through a replacement getter must not change the receiver.
            auto owner = nativeOwner;
            assert(owner !is null);
        }
        return super.refreshScalar(name, value);
    }

    override @property Copier snapshotCopier() { return &copySnapshot; }

    private Value copySnapshot()
    {
        version(DuaValueProfile) auto profiling=beginValueProfile("copy:"~T.stringof);
        version(DuaValueProfile) scope(exit)if(profiling)endValueProfile();
        return Value.reflect(original());
    }
}

private class ScalarReflectedMembers(F, size_t capacity) : ReflectedMembers
{
    // Keep the original field reads independent of later host receiver mutations.
    F[capacity] snapshot;

    static Value box(F v)
    {
        static if (is(F == bool) || is(F == string)) return Value.from(v);
        else static if (isIntegral!F) return Value.from(cast(long) v);
        else return Value.from(cast(double) v);
    }

    override bool refreshScalar(string name, ref Value value)
    {
        auto plan = name in layout.members;
        if (plan is null || plan.field == size_t.max) return false;
        static if (is(F == bool)) auto field = value.booleanValue;
        else static if (is(F == string)) auto field = value.stringValue;
        else static if (isIntegral!F) auto field = cast(F) value.integerValue;
        else auto field = cast(F) value.floatingValue;
        // A replacement getter can change the kind, precision or metadata.
        if (value !is box(field)) return false;
        snapshot[plan.field] = field;
        return true;
    }

    override Value* scalarField(size_t index, Value* scratch)
    {
        // A conversion consumes one scalar snapshot immediately. Only an
        // addressable member lookup needs persistent, independently mutable slots.
        if (scratch !is null)
        {
            *scratch = box(snapshot[index]);
            return scratch;
        }
        fields.length = layout.fieldCount;
        foreach (i, ref field; fields) field = box(snapshot[i]);
        return &fields[index];
    }
}

// レイアウトを使う反射値では、可変テーブルと遅延メンバーは同じ寿命を持つ。
// 抽出メソッドは従来どおり独立した nativeOwner だけを保持できる。
private class ReflectedMembers : TableStorage
{
    override @property inout(ReflectedMembers) reflected() inout nothrow @nogc { return this; }

    ReflectedLayout layout;
    Value[] fields;
    Value delegate()[] deferredFields;
    // The first two non-field bindings need stable addresses, but no hash table.
    // Plans belong to the completed layout. Only copyOrder drives enumeration.
    private struct BindingSlot
    {
        ReflectedMemberPlan* plan;
        Value member;
        // Bind once to this instance. These two accessors are created by
        // bindReflectedMethod as plain fromFunction values, without a receiver override.
        CallableValue getter, setter;
    }
    private struct MemberBindings
    {
        BindingSlot first;
        BindingSlot* second;
        Value[string] others;
    }
    MemberBindings* bindings;
    bool materialized;
    bool detachedProperties;
    bool explicitStructChain;
    // Alias declarations are shared, but pending bindings belong to this receiver.
    bool pendingAliasTargets;

    Value* scalarField(size_t index, Value* scratch) { assert(false); }
    bool refreshScalar(string name, ref Value value) { return false; }

    // Only an addressable accessor needs a separate, mutable Value in the map.
    BindingSlot* bind(string name, TableStorage storage, bool addressable = true)
    {
        auto plan = name in layout.members;
        if (plan is null) return null;
        if (plan.field != size_t.max && (detachedProperties || name in storage.propertyGetters)) return null;
        if (bindings !is null)
        {
            auto slot = bindings.first.plan is plan ? &bindings.first :
                bindings.second !is null && bindings.second.plan is plan ? bindings.second : null;
            if (slot !is null)
            {
                if (!addressable) return slot;
                if (slot.getter !is null) storage.propertyGetters[name] = Value.fromFunction(slot.getter);
                if (slot.setter !is null) storage.propertySetters[name] = Value.fromFunction(slot.setter);
                slot.getter = slot.setter = null;
                return null;
            }
            if (bindings.second !is null && name in bindings.others) return null;
        }
        auto result = plan.bind(plan.unary ? cast(Object) storage : storage.nativeOwner);
        if (plan.field == size_t.max)
        {
            // Re-entry can have registered the same method and published pointers.
            // Replace such a slot and update the existing map entries in place.
            BindingSlot* slot;
            if (bindings is null)
            {
                bindings = new MemberBindings(BindingSlot(plan, result.member));
                slot = &bindings.first;
            }
            else if (bindings.first.plan is plan) bindings.first = BindingSlot(plan, result.member);
            else if (bindings.second is null) slot = bindings.second = new BindingSlot(plan, result.member);
            else if (bindings.second.plan is plan) *bindings.second = BindingSlot(plan, result.member);
            else bindings.others[name] = result.member;
            if (slot !is null && !addressable && !detachedProperties)
            {
                slot.getter = result.getter.functionValue;
                slot.setter = result.setter.functionValue;
                return slot;
            }
        }
        if (!detachedProperties)
        {
            // ポインタを公開する経路では functionValue 単体でも対象を保持する。
            if (plan.field != size_t.max)
            {
                result.getter = Value.fromFunction(new ClassReceiverCallable(result.getter.functionValue, storage.nativeOwner));
                if (result.setter.kind == ValueKind.function_)
                    result.setter = Value.fromFunction(new ClassReceiverCallable(result.setter.functionValue, storage.nativeOwner));
            }
            if (result.getter.kind == ValueKind.function_) storage.propertyGetters[name] = result.getter;
            if (result.setter.kind == ValueKind.function_) storage.propertySetters[name] = result.setter;
        }
        return null;
    }

    Value* find(string name, TableStorage storage, Value* scratch = null)
    {
        if (materialized) return name in storage.entries;
        auto plan = name in layout.members;
        if (plan is null) return null;
        if (plan.field != size_t.max)
        {
            if (deferredFields.length && deferredFields[plan.field] !is null)
            {
                if (!fields.length) fields.length = layout.fieldCount;
                fields[plan.field] = deferredFields[plan.field]();
                deferredFields[plan.field] = null;
            }
            if (!fields.length) return scalarField(plan.field, scratch);
            return &fields[plan.field];
        }
        bind(name, storage, false);
        if (bindings.first.plan is plan) return &bindings.first.member;
        return bindings.second.plan is plan ? &bindings.second.member : (name in bindings.others);
    }

    void materialize(TableStorage storage)
    {
        if (materialized) return;
        // tableValueの全件・列挙順を維持します。遅延fieldも反射時のsnapshotを使い、
        // 後から変更されたownerをここで読み直しません。
        // Inserting a copy needs no addressable numeric field array. Once
        // published, entries is authoritative. Previously returned interior
        // pointers still keep their independent backing allocation alive.
        Value scratch;
        foreach (name; layout.copyOrder) storage.entries[name] = *find(name, storage, &scratch);
        materialized = true;
        fields = null;
        deferredFields = null;
    }
}

// Scene連携向けの個別viewです。field snapshotの時点は保ち、未使用メソッドだけ遅延します。
private final class DeferredClassMembers : ReflectedMembers
{
    bool[string] bound;
    Object owner;
    TableStorage prototype;
    CallableValue[CallableValue] receivers;
    Value delegate(Value) transform;
    string[] extraOrder;

    this(TableStorage prototype,Object receiver){this.prototype=prototype;owner=receiver;}
    Value bindValue(Value value){
        if(value.kind!=ValueKind.function_)return value;
        if(auto found=value.functionValue in receivers)return Value.fromFunction(*found);
        auto bound=new ClassReceiverCallable(value.functionValue,owner);
        receivers[value.functionValue]=bound;return Value.fromFunction(bound);
    }
    Value mapped(Value value){return transform is null?value:transform(value);}
    override ReflectedMembers.BindingSlot* bind(string name,TableStorage storage,bool addressable=true){
        if(materialized || name in bound)return null;
        auto source=name in prototype.entries;if(source is null)return null;
        if(source.kind==ValueKind.function_ && name !in storage.entries)storage.entries[name]=mapped(bindValue(*source));
        if(!detachedProperties){
            if(auto getter=name in prototype.propertyGetters)storage.propertyGetters[name]=mapped(bindValue(*getter));
            if(auto setter=name in prototype.propertySetters)storage.propertySetters[name]=mapped(bindValue(*setter));
        }
        bound[name]=true;
        return null;
    }
    override Value* find(string name,TableStorage storage, Value* scratch = null){
        if(auto member=name in storage.entries)return member;
        if(materialized)return null;
        bind(name,storage);return name in storage.entries;
    }
    void extra(string name,TableStorage storage){
        if(!materialized && name !in prototype.entries && name !in storage.entries)extraOrder~=name;
    }
    override void materialize(TableStorage storage){
        if(materialized)return;
        // 明示的なtableValueでは従来と同じ全件と挿入順で構築します。
        Value[string] complete;
        foreach(name,source;prototype.entries){bind(name,storage);complete[name]=*find(name,storage);}
        foreach(name;extraOrder)if(auto member=name in storage.entries)complete[name]=*member;
        storage.entries=complete;materialized=true;
        // 生AAを正本にした後は、構築用cacheで同じグラフを保持しません。
        receivers=null;bound=null;extraOrder=null;transform=null;prototype=null;owner=null;
    }
    void install(Value delegate(Value) map,TableStorage storage){
        foreach(ref member;storage.entries)if(member.kind==ValueKind.function_)member=map(member);
        foreach(ref getter;storage.propertyGetters)getter=map(getter);
        foreach(ref setter;storage.propertySetters)setter=map(setter);
        if(materialized){transform=null;return;}
        auto previous=transform;
        transform=previous is null?map:(Value value)=>map(previous(value));
    }
}

private ReflectedMemberBinding bindReflectedMethod(T, string name, size_t count)(Object receiver)
{
    auto owner = cast(ReflectedStructStorage!T) receiver;
    // Only the overloaded wrapper retains the list of bound methods.
    static if (count == 1) ReflectedCallable[1] overloads;
    else ReflectedCallable[] overloads;
    static foreach (overload; __traits(getOverloads, T, name))
    {{
        static if (__traits(compiles, makeBoundReflectedCallable!overload(
            T.stringof ~ "." ~ name, owner.value)))
        {
            // Alias forwarding may recursively instantiate methods returning
            // the root type. Keep the original direct delegate in that case.
            static if (__traits(isStaticFunction, overload) || __traits(getAliasThis, T).length)
                auto bound = makeBoundReflectedCallable!overload(T.stringof ~ "." ~ name, owner.value, owner);
            else
            {
                alias Method = typeof(&__traits(child, owner.value, overload));
                static Method resolve(const(Object) receiver)
                {
                    auto target = cast(ReflectedStructStorage!T) receiver;
                    return &__traits(child, target.value, overload);
                }
                static ReflectedCallable declaration;
                if (declaration is null)
                {
                    Method unbound;
                    declaration = makeReflectedCallableWithDefaults!overload(
                        T.stringof ~ "." ~ name, unbound, null, &resolve);
                }
                auto bound = declaration.bindOwner(owner);
            }
            static if (count == 1) overloads[0] = bound;
            else overloads ~= bound;
        }
    }}
    ReflectedMemberBinding result;
    static if (count == 1) result.member = Value.fromFunction(overloads[0]);
    else result.member = Value.fromFunction(OverloadedReflectedCallable.generated(T.stringof ~ "." ~ name, overloads));
    foreach (overload; overloads)
    {
        if (overload.acceptsArity(0)) result.getter = Value.fromFunction(overload);
        if (overload.acceptsArity(1)) result.setter = Value.fromFunction(overload);
    }
    return result;
}

private ReflectedMemberBinding bindReflectedField(T, string name)(Object receiver)
{
    // 宣言は型とフィールドごとに共有し、対象は呼出し時のハンドルだけに保持する。
    static ReflectedCallable getter, setter;
    alias Owner = ReflectedStructStorage!T;
    if (getter is null)
    {
        getter = (new ReflectedCallable(T.stringof ~ "." ~ name ~ ".getter", 0, null,
            receiverInvoker: (const(Object) instance, Value[] args, CallSite caller) {
                auto owner = cast(Owner) instance;
                static if (inlineSnapshot!T)
                    if (owner is null)
                    {
                        auto data = cast(InlineScalarMembers!T) instance;
                        if (data.storedOwner is null)
                            return convertToValue(__traits(getMember, data.original(), name));
                        owner = cast(Owner) data.storedOwner;
                    }
                return convertToValue(mixin("owner.value." ~ name));
            })).returning!(typeof(mixin("Owner.init.value." ~ name)))();
        static if (__traits(compiles, mixin("Owner.init.value." ~ name) = mixin("Owner.init.value." ~ name)))
        {
            setter = new ReflectedCallable(T.stringof ~ "." ~ name ~ ".setter", 1, null,
                receiverInvoker: (const(Object) instance, Value[] args, CallSite caller) {
                    auto owner = cast(Owner) instance;
                    alias Field = typeof(mixin("owner.value." ~ name));
                    mixin("owner.value." ~ name) = convertFromValue!Field(args[0]);
                    return Value.nullValue();
                });
            setter.borrowsArguments = true;
        }
    }
    ReflectedMemberBinding result;
    result.getter = Value.fromFunction(getter);
    result.getter.functionReceiver = receiver;
    if (setter !is null)
    {
        result.setter = Value.fromFunction(setter);
        result.setter.functionReceiver = receiver;
    }
    return result;
}

private ReflectedMemberBinding bindReflectedBinary(T, string method, string op)(Object receiver)
{
    auto owner = cast(ReflectedStructStorage!T) receiver;
    return ReflectedMemberBinding(Value.fromFunction(makeBoundBinaryOperator!(T, method, op)(
        T.stringof ~ "." ~ method ~ op, owner.value, owner)));
}

private enum supportsUnary(T, string op) = __traits(compiles, makeBoundUnaryOperator!(T, op)(
    T.stringof ~ ".opUnary" ~ op, *cast(T*) null));

// An alias getter can select a different target on each access. Keep the
// original native delegates with the snapshots, without a closure per target.
private final class UnaryMembers(T) : ReflectedMembers
{
    static if (supportsUnary!(T, "-")) typeof(&(*cast(T*) null).opUnary!"-") minus;
    static if (supportsUnary!(T, "!")) typeof(&(*cast(T*) null).opUnary!"!") logicalNot;
}

private auto unaryTarget(T, string op)(TableStorage storage)
{
    static if (hasAggregateAliasThis!T)
    {
        auto data = cast(UnaryMembers!T) storage.reflected;
        static if (op == "-") return data.minus;
        else return data.logicalNot;
    }
    else
    {
        auto owner = cast(ReflectedStructStorage!T) storage.nativeOwner;
        return &owner.value.opUnary!op;
    }
}

private ReflectedMemberBinding bindReflectedUnary(T, string op)(Object receiver)
{
    auto storage = cast(TableStorage) receiver;
    auto target = unaryTarget!(T, op)(storage);
    return ReflectedMemberBinding(Value.fromFunction(makeReflectedCallable!(typeof(target), true)(
        T.stringof ~ ".opUnary" ~ op, target, storage.nativeOwner)));
}

private ReflectedMemberBinding bindReflectedEquality(T)(Object receiver)
{
    auto owner = cast(ReflectedStructStorage!T) receiver;
    return ReflectedMemberBinding(Value.fromFunction(makeBoundEqualityOperator(
        T.stringof ~ ".opEquals", owner.value, owner)));
}

// aliasの到達先は呼出時に解決し、共有するのは型と名前だけにします。
private ReflectedMemberBinding bindReflectedAliasMethod(Root, Target, string expression, string name)(Object receiver)
{
    auto owner = cast(ReflectedStructStorage!Root) receiver;
    ReflectedCallable[] overloads;
    static foreach (overload; __traits(getOverloads, Target, name))
        static if (__traits(compiles, makeLazyAliasCallable!(overload, Root, expression)(name, owner.value, owner)))
            overloads ~= makeLazyAliasCallable!(overload, Root, expression)(Root.stringof ~ "." ~ name, owner.value, owner);
    return ReflectedMemberBinding(Value.fromFunction(overloads.length == 1 ? cast(CallableValue) overloads[0]
        : OverloadedReflectedCallable.generated(Root.stringof ~ "." ~ name, overloads)));
}

private ReflectedMemberBinding bindReflectedAliasBinary(Root, Target, string expression, string method, string op)(Object receiver)
{
    auto owner = cast(ReflectedStructStorage!Root) receiver;
    return ReflectedMemberBinding(Value.fromFunction(makeLazyAliasBinary!(Root, Target, expression, method, op)(
        method ~ op, owner.value, owner)));
}

private ReflectedMemberBinding bindReflectedAliasEquality(Root, Target, string expression)(Object receiver)
{
    auto owner = cast(ReflectedStructStorage!Root) receiver;
    return ReflectedMemberBinding(Value.fromFunction(makeLazyAliasEquality!(Root, Target, expression)(
        Root.stringof ~ ".opEquals", owner.value, owner)));
}

private void registerStructAliasLayout(Root, Current, string expression, Seen...)(ReflectedLayout layout)
{
    static if (__traits(getAliasThis, Current).length)
    {
        enum aliasName = __traits(getAliasThis, Current)[0];
        enum rawExpression = expression ~ "." ~ aliasName;
        // 型検査のための実体を作らず、destructor等の副作用を避けます。
        alias Member = typeof(mixin("(*cast(Root*) null)" ~ rawExpression[4 .. $]));
        static if (isCallable!Member && !isAggregateType!Member)
        {
            enum nextExpression = rawExpression ~ "()";
            alias Next = Unqual!(ReturnType!Member);
        }
        else
        {
            enum nextExpression = rawExpression;
            alias Next = Unqual!Member;
        }
        enum visible = staticIndexOf!(Next, Seen) < 0 && !hasNoBindOverload!(Current, aliasName);
        static if (visible) ++layout.aliasTargetCount;
        static if (visible && isAggregateType!Next)
        {
            enum inspectExpression = "(*cast(Root*) null)" ~ nextExpression[4 .. $];
            static foreach (name; __traits(allMembers, Next))
            {{
                static if (name != "this" && name != "__ctor" && name != "Monitor" && name != "factory"
                    && __traits(compiles, __traits(getOverloads, Next, name)))
                {
                    enum count = () {
                        size_t total;
                        static foreach (overload; __traits(getOverloads, Next, name))
                            static if (__traits(compiles, makeLazyAliasCallable!(overload, Root, nextExpression)(name, *cast(Root*) null))) ++total;
                        return total;
                    }();
                    static if (count > 0)
                        if (name !in layout.members) layout.members[name] = ReflectedMemberPlan(size_t.max,
                            &bindReflectedAliasMethod!(Root, Next, nextExpression, name));
                }
            }}
            static foreach (op; ["+", "-", "*", "/", "%", "~", "&", "|", "^", "<<", ">>"])
            {{
                static foreach (method; ["opBinary", "opBinaryRight"])
                {{
                    static if (!hasNoBindOverload!(Next, method) && (__traits(compiles, mixin("&" ~ inspectExpression ~ "." ~ method ~ "!(\"" ~ op ~ "\")"))
                        || __traits(compiles, mixin(inspectExpression ~ "." ~ method ~ "!(\"" ~ op ~ "\", long)(long.init)"))))
                        if (method ~ op !in layout.members) layout.members[method ~ op] = ReflectedMemberPlan(size_t.max,
                            &bindReflectedAliasBinary!(Root, Next, nextExpression, method, op));
                }}
            }}
            static if (__traits(compiles, makeLazyAliasEquality!(Root, Next, nextExpression)(Root.stringof ~ ".opEquals", *cast(Root*) null)))
                if ("__eq" !in layout.members) layout.members["__eq"] = ReflectedMemberPlan(size_t.max,
                    &bindReflectedAliasEquality!(Root, Next, nextExpression));
            registerStructAliasLayout!(Root, Next, nextExpression, Seen, Next)(layout);
        }
    }
}

private ReflectedLayout reflectedLayout(T)()
{
    static ReflectedLayout cached;
    if (cached !is null) return cached;
    auto result = new ReflectedLayout;
    static foreach (name; __traits(allMembers, T))
    {{
        static if (name != "this" && name != "__ctor" && name != "Monitor" && name != "factory"
            && __traits(compiles, __traits(getOverloads, T, name)))
        {
            enum count = () {
                size_t total;
                static foreach (overload; __traits(getOverloads, T, name))
                    static if (__traits(compiles, makeBoundReflectedCallable!overload(
                        T.stringof ~ "." ~ name, *cast(T*) null))) ++total;
                return total;
            }();
            static if (count > 0)
                result.members[name] = ReflectedMemberPlan(size_t.max, &bindReflectedMethod!(T, name, count));
        }
    }}
    static foreach (op; ["+", "-", "*", "/", "%", "~", "&", "|", "^", "<<", ">>"])
    {{
        static foreach (method; ["opBinary", "opBinaryRight"])
        {{
            static if (staticIndexOf!(method, __traits(allMembers, T)) >= 0
                && __traits(compiles, makeBoundBinaryOperator!(T, method, op)(
                    T.stringof ~ "." ~ method ~ op, *cast(T*) null)))
                result.members[method ~ op] = ReflectedMemberPlan(size_t.max,
                    &bindReflectedBinary!(T, method, op));
        }}
    }}
    static foreach (op; ["-", "!"])
    {{
        static if (supportsUnary!(T, op))
        {
            auto plan = ReflectedMemberPlan(size_t.max, &bindReflectedUnary!(T, op));
            plan.unary = true;
            result.members["opUnary" ~ op] = plan;
        }
    }}
    static if (staticIndexOf!("opEquals", __traits(allMembers, T)) >= 0
        && __traits(compiles, makeBoundEqualityOperator(T.stringof ~ ".opEquals", *cast(T*) null)))
        result.members["__eq"] = ReflectedMemberPlan(size_t.max, &bindReflectedEquality!T);
    static foreach (name; FieldNameTuple!T)
    {{
        // Ordinary access preserves field visibility; getMember bypasses it.
        static if (isBindableField!(T, name) && __traits(compiles, convertToValue(mixin("(*cast(T*) null)." ~ name))))
            result.members[name] = ReflectedMemberPlan(result.fieldCount++, &bindReflectedField!(T, name),
                reusableHostSnapshot!(typeof(mixin("(*cast(T*) null)." ~ name))));
    }}
    static if (__traits(getAliasThis, T).length && !isInstanceOf!(Tuple, T))
        registerStructAliasLayout!(T, T, "root", T)(result);
    foreach (name; result.members.byKey) {
        result.copyOrder ~= name;
        auto plan = result.members[name];
        if (plan.field != size_t.max && !plan.reuseFreshSnapshot)
            result.snapshotCopyFields ~= plan.field;
    }
    cached = result;
    return cached;
}

// Class descriptors and invokers are registered once per qualified D type/thread.
// The only per-return data is the original D reference in Value.
private ReflectedCallable makeClassCallable(alias declaration, Root, string expression = "receiver")(
    string debugName) if (!isNoBind!declaration && isPublicBinding!declaration)
{
    static if (__traits(isStaticFunction, declaration))
        return makeStaticReflectedCallable!declaration(debugName);
    else
    {
        Root receiver;
        alias Delegate = typeof(&__traits(child, mixin(expression), declaration));
        auto factory = function Delegate(const(Object) instance) {
            auto receiver = cast(Root) instance;
            return &__traits(child, mixin(expression), declaration);
        };
        Delegate empty;
        return makeReflectedCallableWithDefaults!declaration(debugName, empty, null, factory);
    }
}

private void registerClassMethods(Root, Target, string expression = "receiver")(
    TableStorage layout, bool properties = true)
{
    static foreach (name; __traits(allMembers, Target))
    {{
        static if (name != "this" && name != "__ctor" && name != "Monitor" && name != "factory"
            && __traits(compiles, __traits(getOverloads, Target, name)))
        {
            ReflectedCallable[] overloads;
            static foreach (overload; __traits(getOverloads, Target, name))
            {{
                static if (__traits(compiles, makeClassCallable!(overload, Root, expression)(name)))
                    overloads ~= makeClassCallable!(overload, Root, expression)(Root.stringof ~ "." ~ name);
            }}
            if (name !in layout.entries && overloads.length)
            {
                layout.entries[name] = Value.fromFunction(overloads.length == 1 ? cast(CallableValue) overloads[0]
                    : OverloadedReflectedCallable.generated(Root.stringof ~ "." ~ name, overloads));
                if (properties)
                    foreach (overload; overloads)
                    {
                        if (overload.acceptsArity(0)) layout.propertyGetters[name] = Value.fromFunction(overload);
                        if (overload.acceptsArity(1)) layout.propertySetters[name] = Value.fromFunction(overload);
                    }
            }
        }
    }}
}

private void registerClassOperators(Root, Target, string expression = "receiver")(TableStorage layout)
{
    static foreach (op; ["+", "-", "*", "/", "%", "~", "&", "|", "^", "<<", ">>"])
    {{
        static foreach (method; ["opBinary", "opBinaryRight"])
        {{
            static if (staticIndexOf!(method, __traits(allMembers, Target)) >= 0)
            {
                if (method ~ op !in layout.entries)
                {
                    ReflectedCallable[] candidates;
                    static foreach (overload; __traits(getOverloads, Target, method, true))
                    {{
                        static if (__traits(compiles, makeClassCallable!(overload!op, Root, expression)(method)))
                            candidates ~= makeClassCallable!(overload!op, Root, expression)(method ~ op);
                    }}
                    static foreach (overload; __traits(getOverloads, Target, method, true))
                    {{
                        static foreach (R; AliasSeq!(long, double))
                        {{
                            static if (__traits(compiles, makeClassCallable!(overload!(op, R), Root, expression)(method)))
                                candidates ~= makeClassCallable!(overload!(op, R), Root, expression)(method ~ op);
                        }}
                    }}
                    // A method template can exist without supporting this operator.
                    // Do not shadow built-in array concatenation with an empty dispatcher.
                    if (candidates.length)
                    layout.entries[method ~ op] = Value.fromFunction(forwarding(new ReflectedCallable(method ~ op, 2,
                        null, null, null, size_t.max, false, null,
                        (const(Object) instance, Value[] args, CallSite caller) {
                            ReflectedCallable match;
                            int bestScore = -1;
                            foreach (candidate; candidates)
                            {
                                auto score = candidate.matchArguments(args[1 .. $]);
                                if (score > bestScore) { bestScore = score; match = candidate; }
                            }
                            enforce(match !is null, format("Operator '%s' has no overload matching RHS kind %s",
                                op, args[1].kind));
                            return match.invokeOn(instance, args[1 .. $], caller);
                        }), candidates));
                }
            }
        }}
    }}
    static foreach (op; ["-", "!"])
    {{
        static if (__traits(compiles, makeClassCallable!(Target.opUnary!op, Root, expression)(op)))
        {
            auto bound = makeClassCallable!(Target.opUnary!op, Root, expression)("opUnary" ~ op);
            if ("opUnary" ~ op !in layout.entries)
                layout.entries["opUnary" ~ op] = Value.fromFunction(forwarding(new ReflectedCallable("opUnary" ~ op, 1,
                    null, null, null, size_t.max, false, null,
                    (const(Object) instance, Value[] args, CallSite caller) {
                        return bound.invokeOn(instance, args[1 .. $], caller);
                    }), bound));
        }
    }}
    static if (expression != "receiver"
        && __traits(compiles, makeClassCallable!(Target.opEquals, Root, expression)("__eq")))
    {
        if ("__eq" !in layout.entries)
        {
            auto bound = makeClassCallable!(Target.opEquals, Root, expression)("__eq");
            layout.entries["__eq"] = Value.fromFunction(forwarding(new ReflectedCallable("__eq", 2,
                null, null, null, size_t.max, false, null,
                (const(Object) instance, Value[] args, CallSite caller) {
                    return bound.invokeOn(instance, args[1 .. $], caller);
                }), bound));
        }
    }
}

private void registerClassAliases(Root, Current, string expression = "receiver", Seen...)(TableStorage layout)
{
    Root receiver;
    static if (__traits(getAliasThis, Current).length)
    {
        enum name = __traits(getAliasThis, Current)[0];
        enum raw = expression ~ "." ~ name;
        alias Member = typeof(mixin(raw));
        static if (isCallable!Member && !isAggregateType!Member)
        {
            enum next = raw ~ "()";
            alias Target = Unqual!(ReturnType!Member);
        }
        else
        {
            enum next = raw;
            alias Target = Unqual!Member;
        }
        static if (staticIndexOf!(Target, Seen) < 0 && !hasNoBindOverload!(Current, name))
        {
            layout.ensureAliases().targets ~= Value.fromFunction(new ReflectedCallable(
                Root.stringof ~ ".alias this -> " ~ Target.stringof, 0,
                null, null, null, size_t.max, false, null,
                (const(Object) instance, Value[] args, CallSite caller) {
                    auto receiver = cast(Root) instance;
                    return convertToValue(mixin(next));
                }));
            layout.ensureAliases().chain ~= Value.from(Target.stringof);
            static if (is(Target == class))
                static foreach (Base; BaseClassesTuple!Target)
                    layout.ensureAliases().chain ~= Value.from(Base.stringof);
            static if (isAggregateType!Target)
            {
                registerClassMethods!(Root, Target, next)(layout, false);
                registerClassOperators!(Root, Target, next)(layout);
                registerClassAliases!(Root, Target, next, Seen, Target)(layout);
            }
        }
    }
}

private TableStorage reflectedClassLayout(T)()
{
    static TableStorage cached;
    if (cached !is null) return cached;
    auto layout = new TableStorage;
    registerClassMethods!(T, T)(layout);
    registerClassOperators!(T, T)(layout);
    static foreach (name; FieldNameTuple!T)
    {{
        static if (isBindableField!(T, name) && __traits(compiles, convertToValue(mixin("(*cast(T*) null)." ~ name))))
        {
            layout.entries[name] = Value.nullValue();
            layout.propertyGetters[name] = Value.fromFunction((new ReflectedCallable(T.stringof ~ "." ~ name ~ ".getter", 0,
                null, null, null, size_t.max, false, null,
                (const(Object) instance, Value[] args, CallSite caller) {
                    auto receiver = cast(T) instance;
                    return convertToValue(mixin("receiver." ~ name));
                })).returning!(typeof(mixin("(*cast(T*) null)." ~ name)))());
            static if (__traits(compiles, mixin("(*cast(T*) null)." ~ name) = mixin("(*cast(T*) null)." ~ name)))
            {
                auto setter = new ReflectedCallable(T.stringof ~ "." ~ name ~ ".setter", 1,
                    null, null, null, size_t.max, false, null,
                    (const(Object) instance, Value[] args, CallSite caller) {
                        auto receiver = cast(T) instance;
                        alias Field = typeof(mixin("receiver." ~ name));
                        mixin("receiver." ~ name) = convertFromValue!Field(args[0]);
                        return Value.nullValue();
                    });
                setter.borrowsArguments = true;
                layout.propertySetters[name] = Value.fromFunction(setter);
            }
        }
    }}
    registerClassAliases!(T, T, "receiver", T)(layout);
    layout.typeChain = ReflectedTypeMetadata!T.chain();
    layout.ensureMetadata().classPrototype = true;
    static if (!hasNoBindOverload!(T, "toString") && __traits(compiles, format("%s", T.init)))
        layout.classStringifier = function string(const(Object) instance) {
            auto receiver = cast(T) instance;
            return format("%s", receiver);
        };
    cached = layout;
    return layout;
}

struct AssociativeEntry
{
    Value key;
    Value value;
}

// Only scalar keys have an equality relation that can be indexed without
// invoking host code. Keep their kind in the key: 1, 1.0 and true are distinct.
private struct ScalarAssociativeKey
{
    ValueKind kind;
    long bits;
    string text;

    size_t toHash() const nothrow @safe
    {
        return kind == ValueKind.string_ ? hashOf(text, hashOf(kind))
            : hashOf(bits, hashOf(kind));
    }

    static bool fromValue(const ref Value value, out ScalarAssociativeKey key)
    {
        key.kind = value.kind;
        switch (value.kind)
        {
            case ValueKind.null_:
                return true;
            case ValueKind.integer:
                key.bits = value.integerValue;
                return true;
            case ValueKind.boolean:
                key.bits = value.booleanValue;
                return true;
            case ValueKind.string_:
                key.text = value.stringValue;
                return true;
            case ValueKind.floating:
                // Equality treats both signed zeros alike. NaN and infinity
                // cannot be stored, and retain the linear lookup behavior.
                if (!isFinite(value.floatingValue)) return false;
                union FloatingBits { double number; long bits; }
                FloatingBits representation;
                representation.number = value.floatingValue == 0 ? 0.0 : value.floatingValue;
                key.bits = representation.bits;
                return true;
            default:
                return false;
        }
    }
}

private final class AssociativeStorage
{
    bool nullHandle;
    private bool published;
    private size_t nextGrowth = indexThreshold;
    string keyType;
    string valueType;
    AssociativeEntry[] entries;

    // Entries remain in insertion order for iteration, snapshots and printing.
    // Small maps avoid allocating a second data structure. Aggregate keys keep
    // their existing structural/custom equality and comparison order.
    private enum indexThreshold = 8;
    // Store one-based offsets only. The ordered entries already own the keys.
    // Zero means empty. At most 3/4 full, so probing always terminates.
    // A large contiguous index can occupy the adjacent heap pages needed
    // for in-place entry growth. Keep index pages small and reuse them.
    private enum pageSize = 128;
    private struct ScalarIndex
    {
        size_t[][] pages;
        size_t capacity;
        size_t scalarCount;
    }
    private ScalarIndex* lookup;

    private size_t slotFor(ref const ScalarAssociativeKey scalar) const
    {
        size_t hash = scalar.toHash();
        // Fold high bits into the bucket for strided integers and doubles.
        static if (size_t.sizeof == 8)
        {
            hash ^= hash >> 33;
            hash *= 0xff51afd7ed558ccdUL;
            hash ^= hash >> 33;
        }
        hash ^= hash >> 16;
        hash *= 0x7feb352dU;
        hash ^= hash >> 15;
        auto mask = lookup.capacity - 1;
        size_t slot = hash & mask;
        while (auto offset = lookup.pages[slot / pageSize][slot % pageSize])
        {
            ScalarAssociativeKey existing;
            if (ScalarAssociativeKey.fromValue(entries[offset - 1].key, existing)
                && existing == scalar) break;
            slot = (slot + 1) & mask;
        }
        return slot;
    }

    private void rebuildIndex(size_t next)
    {
        auto count = (next + pageSize - 1) / pageSize;
        if (count < lookup.pages.length) lookup.pages[count .. $] = null;
        lookup.pages.length = count;
        lookup.capacity = next;
        auto length = next < pageSize ? next : pageSize;
        foreach (ref page; lookup.pages)
        {
            if (page.length != length) page = new size_t[length];
            else page[] = 0;
        }
        foreach (i, ref entry; entries)
        {
            ScalarAssociativeKey scalar;
            if (ScalarAssociativeKey.fromValue(entry.key, scalar))
                insertOffset(scalar, i + 1);
        }
    }

    private void insertOffset(ref const ScalarAssociativeKey scalar, size_t offset)
    {
        auto slot = slotFor(scalar);
        lookup.pages[slot / pageSize][slot % pageSize] = offset;
    }

    // Ordered removal shifts offsets, not hashes. Only the probe chain
    // following the vacated slot needs to be inserted again.
    private void removeOffset(size_t index)
    {
        size_t hole = size_t.max;
        foreach (p, page; lookup.pages)
            foreach (i, ref offset; page)
            {
                if (offset > index + 1) --offset;
                else if (offset == index + 1)
                {
                    offset = 0;
                    hole = p * pageSize + i;
                }
            }
        if (hole == size_t.max) return; // Aggregate keys have no slot.
        auto mask = lookup.capacity - 1;
        for (auto i = (hole + 1) & mask; ; i = (i + 1) & mask)
        {
            auto offset = lookup.pages[i / pageSize][i % pageSize];
            if (!offset) break;
            lookup.pages[i / pageSize][i % pageSize] = 0;
            ScalarAssociativeKey scalar;
            auto valid = ScalarAssociativeKey.fromValue(entries[offset - 1].key, scalar);
            assert(valid);
            insertOffset(scalar, offset);
        }
    }

    // An exported slice sees overwrites, but removal must leave its order,
    // length and previous entries intact. Only the private, mutable storage
    // created by associativeArray records publication, never the Value handle.
    const(AssociativeEntry)[] view() const
    {
        if (entries.length && !published)
            (cast(AssociativeStorage) this).published = true;
        return entries;
    }

    size_t find(Value key) const
    {
        ScalarAssociativeKey scalar;
        if (lookup !is null && ScalarAssociativeKey.fromValue(key, scalar))
        {
            auto slot = slotFor(scalar);
            auto offset = lookup.pages[slot / pageSize][slot % pageSize];
            return offset ? offset - 1 : size_t.max;
        }
        // Aggregate equality may reenter the engine while walking the entries.
        auto sequence = key.kind == ValueKind.struct_ || key.kind == ValueKind.array
            || key.kind == ValueKind.associativeArray ? view() : entries;
        foreach (index, entry; sequence)
            if (associativeKeysEqual(cast(Value) entry.key, key)) return index;
        return size_t.max;
    }

    void set(Value key, Value value)
    {
        nullHandle = false;
        auto index = find(key);
        if (index != size_t.max)
        {
            entries[index].value = value.valueCopy();
            return;
        }
        // Try the next size class first. Once a page-sized allocation
        // has to move, fall back to normal geometric growth.
        auto n = entries.length;
        if (n == nextGrowth)
        {
            auto previous = entries.ptr;
            nextGrowth = entries.reserve(n + 1);
            if (n > indexThreshold && previous != entries.ptr) nextGrowth = size_t.max;
        }
        entries ~= AssociativeEntry(key.keyCopy(), value.valueCopy());
        if (lookup is null && entries.length < indexThreshold) return;
        ScalarAssociativeKey scalar;
        if (lookup is null)
        {
            // Only the threshold crossing can have earlier scalar keys.
            size_t count;
            if (entries.length == indexThreshold)
            {
                foreach (ref entry; entries)
                    if (ScalarAssociativeKey.fromValue(entry.key, scalar)) ++count;
            }
            else if (ScalarAssociativeKey.fromValue(entries[$ - 1].key, scalar)) count = 1;
            if (!count) return;
            lookup = new ScalarIndex;
            lookup.scalarCount = count;
            rebuildIndex(2 * indexThreshold);
        }
        else if (ScalarAssociativeKey.fromValue(entries[$ - 1].key, scalar))
        {
            ++lookup.scalarCount;
            if (lookup.scalarCount > lookup.capacity - lookup.capacity / 4)
                rebuildIndex(lookup.capacity * 2);
            else insertOffset(scalar, entries.length);
        }
    }

    bool remove(Value key)
    {
        auto index = find(key);
        if (index == size_t.max) return false;
        if (entries.length == 1)
        {
            entries = null;
            nextGrowth = indexThreshold;
            published = false;
        }
        else if (published || (entries.capacity > 16 && entries.length <= entries.capacity / 4))
        {
            // Detach exported slices and release large, mostly empty buffers.
            entries = entries[0 .. index] ~ entries[index + 1 .. $];
            nextGrowth = entries.length < indexThreshold ? indexThreshold : entries.capacity;
            published = false;
        }
        else
        {
            foreach (i; index .. entries.length - 1) entries[i] = entries[i + 1];
            entries[$ - 1] = AssociativeEntry.init;
            entries = entries[0 .. $ - 1].assumeSafeAppend;
        }
        if (lookup !is null)
        {
            ScalarAssociativeKey scalar;
            if (ScalarAssociativeKey.fromValue(key, scalar)) --lookup.scalarCount;
            // Keep a small index across insert/remove cycles at the threshold.
            if (entries.length < indexThreshold / 2)
                lookup = null;
            else if (lookup.capacity > 2 * indexThreshold && lookup.scalarCount <= lookup.capacity / 4)
                rebuildIndex(lookup.capacity / 2);
            else removeOffset(index);
        }
        return true;
    }
}

// The active slice always has the same pointer position. String elements
// live in a typed string[] so the precise collector traces their payloads.
package(dua) struct ScalarData
{
    ValueKind kind;
    union
    {
        long[] integers;
        double[] reals;
        bool[] flags;
        string[] strings;
        Value[] published;
    }

    static ValueKind elementKind(string type)
    {
        switch (type)
        {
            case "int[]", "long[]", "uint[]", "ulong[]", "byte[]", "ubyte[]", "short[]", "ushort[]":
                return ValueKind.integer;
            case "double[]", "float[]", "real[]": return ValueKind.floating;
            case "bool[]": return ValueKind.boolean;
            case "string[]": return ValueKind.string_;
            default: return ValueKind.null_;
        }
    }

    // Retain every public field when a host decorates a primitive Value.
    static bool accepts(ValueKind type, ref Value v)
    {
        switch (type)
        {
            case ValueKind.floating:
                if (v.kind == ValueKind.floating) return v is Value.from(v.floatingValue);
                goto case ValueKind.integer;
            case ValueKind.integer: return v is Value.from(v.integerValue);
            case ValueKind.boolean: return v is Value.from(v.booleanValue);
            case ValueKind.string_: return v is Value.from(v.stringValue);
            default: return false;
        }
    }

    size_t length() const
    {
        switch (kind)
        {
            case ValueKind.integer: return integers.length;
            case ValueKind.floating: return reals.length;
            case ValueKind.boolean: return flags.length;
            case ValueKind.string_: return strings.length;
            case ValueKind.array: return published.length;
            default: return 0;
        }
    }

    void resize(ValueKind type, size_t count, ScalarData* prefix = null)
    {
        assert(kind == ValueKind.null_ || kind == type);
        kind = type;
        switch (kind)
        {
            case ValueKind.integer:
                integers.length = count;
                if (prefix !is null) integers[0 .. prefix.length] = prefix.integers[];
                break;
            case ValueKind.floating:
                reals.length = count;
                if (prefix !is null) reals[0 .. prefix.length] = prefix.reals[];
                break;
            case ValueKind.boolean:
                flags.length = count;
                if (prefix !is null) flags[0 .. prefix.length] = prefix.flags[];
                break;
            case ValueKind.string_:
                auto old = prefix is null ? strings.length : prefix.length;
                strings.length = count;
                if (prefix !is null) strings[0 .. old] = prefix.strings[];
                strings[old .. count] = "";
                break;
            default: assert(false);
        }
    }

    Value at(size_t i)
    {
        switch (kind)
        {
            case ValueKind.integer: return Value.from(integers[i]);
            case ValueKind.floating: return Value.from(reals[i]);
            case ValueKind.boolean: return Value.from(flags[i]);
            case ValueKind.string_: return Value.from(strings[i]);
            case ValueKind.array: return published[i];
            default: assert(false);
        }
    }

    void store(size_t i, ref Value v)
    {
        switch (kind)
        {
            case ValueKind.integer: integers[i] = v.integerValue; break;
            case ValueKind.floating:
                reals[i] = v.kind == ValueKind.integer ? cast(double) v.integerValue : v.floatingValue;
                break;
            case ValueKind.boolean: flags[i] = v.booleanValue; break;
            case ValueKind.string_: strings[i] = v.stringValue; break;
            default: assert(false);
        }
    }
}

// Slot-private scalar storage and validation are mutually exclusive.
// A Value that leaves the evaluator can only carry validation.
// Supplied only while evaluating the initializer of a single variable.
// A declaration can consume a private array or a fresh struct. Raw
// host Values never claim ownership of public writable elements.
package(dua) struct ArrayOutput
{
    string target;
    bool owned;
    bool unpacking;
    ScalarData data;
}

package(dua) abstract class ArrayState {}
// 同じ配列を参照する値は、union全体の検査も共有します。
package(dua) final class ArrayValidation : ArrayState
{
    private void delegate()[] checks, refreshers;
    private string[] constraintKeys;
    string[][] localTypes;
    bool hasConstraint(string key) { foreach (existing; constraintKeys) if (existing == key) return true; return false; }
    void addConstraint(string key, string[] types, void delegate() check, void delegate() refresh)
    {
        constraintKeys ~= key; localTypes ~= types.dup;
        add(check, refresh);
    }
    void add(void delegate() check, void delegate() refresh)
    {
        foreach (existing; checks) if (existing == check) return;
        checks ~= check; refreshers ~= refresh;
    }
    void validate() { foreach (check; checks) check(); }
    void refresh() { foreach (refresh; refreshers.dup) refresh(); }
}

struct Value
{
    // Module identity belongs to the reference table, not its import spelling.
    package(dua) Object moduleOwner() const
    {
        return tableStorage is null || tableStorage.metadata is null
            ? null : cast(Object) tableStorage.metadata.moduleOwner;
    }

    package(dua) void moduleOwner(Object owner)
    {
        materializeClass();
        if (tableStorage is null) tableStorage = new TableStorage;
        tableStorage.ensureMetadata().moduleOwner = owner;
    }
    ValueKind kind = ValueKind.null_;
    long integerValue;
    double floatingValue;
    bool booleanValue;
    string stringValue;
    Value[] arrayValue;
    // Public kind is writable. Discriminate the private references independently,
    // even if a host repurposes a Value. All alternatives are GC references.
    // The immutable descriptor is shared by slices and by all handles of a
    // receiver type. Untyped arrays do not need one.
    private struct HandleInfo
    {
        string element, hostDefault, unionName;
        bool nullHandle, isMutable, isImmutable;
        ValueKind role = ValueKind.array;
    }

    // Built-in element names have a fixed lifetime. Never intern a dynamic
    // type name here: it can be a slice into the source of a closed module.
    private static const(Handle)* arrayInfo(string element, bool nullHandle = false)
    {
        switch (element)
        {
            static foreach (type; builtinTypeNames)
            {
                case type:
                {
                    static immutable present = HandleInfo(type);
                    static immutable absent = HandleInfo(type, null, null, true);
                    static immutable regular = immutable(Handle)(null, &present);
                    static immutable empty = immutable(Handle)(null, &absent);
                    return nullHandle ? &empty : &regular;
                }
            }
            default: return describe(HandleInfo(element, null, null, nullHandle));
        }
    }

    private struct Handle
    {
        TableStorage table;
        const(HandleInfo)* metadata;
    }

    private const(Handle)* handle;
    private static const(Handle)* describe(HandleInfo meta)
    {
        struct Descriptor { Handle header; HandleInfo data; }
        auto block = new Descriptor;
        block.data = meta;
        block.header.metadata = &block.data;
        return &block.header;
    }

    private const(HandleInfo)* info() const nothrow @nogc
    {
        return handle is null ? null : handle.metadata;
    }

    private inout(TableStorage) tableStorage() inout nothrow @nogc
    {
        // Only handles pointing to a mutable table carry a non-null table.
        return handle is null ? null : cast(inout(TableStorage)) handle.table;
    }

    private void tableStorage(TableStorage storage)
    {
        if (storage.handle.metadata is info || (handle is null && storage.classPrototype)) handle = &storage.handle;
        else handle = new Handle(storage, info);
    }

    private void annotate(const(Handle)* h)
    {
        if (tableStorage is null) handle = h;
        else handle = new Handle(tableStorage, h is null ? null : h.metadata);
    }
    private union
    {
        ArrayState arrayData;
        Object receiverObject;
        AssociativeStorage associative;
    }

    private void setClassReceiver(T)(T instance)
    {
        static immutable meta = HandleInfo(isMutable: is(T : Object),
            isImmutable: is(T : immutable(Object)), role: ValueKind.table);
        auto storage = tableStorage;
        if (storage.handle.metadata is null) storage.handle.metadata = &meta;
        handle = &storage.handle;
        receiverObject = cast(Object) instance;
    }

    private ReflectedClassStorage nativeClass() const nothrow @nogc
    {
        if (info is null || info.role != ValueKind.table) return ReflectedClassStorage.init;
        return ReflectedClassStorage(receiverObject, info.isMutable, info.isImmutable);
    }

    private void functionReceiver(Object instance)
    {
        static immutable meta = HandleInfo(role: ValueKind.function_);
        static immutable receiver = immutable(Handle)(null, &meta);
        annotate(&receiver);
        receiverObject = instance;
    }

    private inout(Object) functionReceiver() inout nothrow @nogc
    {
        return info !is null && info.role == ValueKind.function_ ? receiverObject : null;
    }

    private inout(AssociativeStorage) associativeStorage() inout
    {
        enforce(info !is null && info.role == ValueKind.associativeArray, "Expected associative array");
        return associative;
    }

    package(dua) inout(ArrayState) arrayState() inout
    {
        return info is null || info.role == ValueKind.array ? arrayData : null;
    }

    package(dua) void arrayState(ArrayState state)
    {
        if (info !is null && info.role != ValueKind.array) annotate(null);
        arrayData = state;
    }

    package(dua) inout(ArrayValidation) arrayValidation() inout
    {
        auto data = arrayState;
        return data is null ? null : cast(inout(ArrayValidation)) data;
    }

    package(dua) void arrayValidation(ArrayValidation check)
    {
        arrayState = check;
    }

    private HandleInfo annotation() const
    {
        return info !is null && info.role == ValueKind.array ? *info : HandleInfo.init;
    }
    package(dua) string arrayElementType() const { return annotation.element; }
    package(dua) string arrayDefaultType() const { return annotation.hostDefault; }
    package(dua) string arrayUnionType() const { return annotation.unionName; }
    package(dua) void arrayUnionType(string type)
    {
        if (type == arrayUnionType) return;
        auto next = annotation;
        next.unionName = type;
        arrayData = arrayValidation;
        annotate(describe(next));
    }

    CallableValue functionValue;
    string nativeTypeName;
    string nativeDisplay;

    static Value associativeArray(string valueType = "any", string keyType = "any")
    {
        Value result;
        result.kind = ValueKind.associativeArray;
        static immutable meta = HandleInfo(role: ValueKind.associativeArray);
        static immutable handle = immutable(Handle)(null, &meta);
        result.handle = &handle;
        result.associative = new AssociativeStorage();
        result.associative.valueType = valueType;
        result.associative.keyType = keyType;
        return result;
    }

    package(dua) static Value nullArray(string elementType = "any")
    {
        auto result = fromOwnedArray(null);
        result.handle = arrayInfo(elementType, true);
        return result;
    }

    package(dua) static Value nullAssociativeArray(string valueType = "any", string keyType = "any")
    {
        auto result = associativeArray(valueType, keyType);
        result.associativeStorage.nullHandle = true;
        return result;
    }

    // スライスは要素と検査を共有し、structのコピー処理も呼びません。
    package(dua) Value slicedArrayHandle(size_t lower, size_t upper)
    {
        auto result = this;
        result.arrayValue = arrayValue[lower .. upper];
        return result;
    }

    // 縮小では共有領域の検査も保持し、拡張で領域が変わったときだけ登録し直します。
    package(dua) Value resizedArrayHandle(Value[] elements)
    {
        auto result = this;
        result.arrayValue = elements;
        if (isNullContainer && elements.length)
        {
            result.annotate(info.hostDefault.length || info.unionName.length
                ? describe(HandleInfo(info.element, info.hostDefault, info.unionName))
                : arrayInfo(info.element));
        }
        if (elements.ptr !is arrayValue.ptr) result.arrayValidation = null;
        return result;
    }

    package(dua) bool isNullContainer() const
    {
        return (kind == ValueKind.array && info !is null && info.role == ValueKind.array && info.nullHandle)
            || (kind == ValueKind.associativeArray && associativeStorage.nullHandle);
    }

    package(dua) bool isNullReference() const { return kind == ValueKind.null_ || isNullContainer; }

    string associativeKeyType() const { return associativeStorage.keyType; }
    string associativeValueType() const { return associativeStorage.valueType; }
    const(AssociativeEntry)[] associativeEntries() const { return associativeStorage.view(); }
    package(dua) size_t associativeLength() const { return associativeStorage.entries.length; }

    // Reading a single entry never publishes a slice. Copy the slot before
    // invoking a potentially reentrant struct copier.
    package(dua) Value associativeValueAt(size_t position) const
    {
        auto item = cast(Value) associativeStorage.entries[position].value;
        return item.valueCopy();
    }

    package(dua) size_t associativeIndex(Value key) const
    {
        return associativeStorage.find(key);
    }

    package(dua) void reserveAssociative(size_t count)
    {
        if (count > 1) associativeStorage.entries.reserve(count);
    }

    package(dua) void associativeSet(Value key, Value value)
    {
        associativeStorage.set(key, value);
    }

    package(dua) bool associativeRemove(Value key)
    {
        return associativeStorage.remove(key);
    }

    /// Keys own their value contents; exposing a key never exposes stored data.
    package(dua) Value keyCopy() const
    {
        switch (kind)
        {
            case ValueKind.null_, ValueKind.integer, ValueKind.boolean, ValueKind.string_:
                return cast(Value) this;
            case ValueKind.floating:
                enforce(isFinite(floatingValue), "Associative array keys must be finite");
                return cast(Value) this;
            case ValueKind.array:
                Value[] elements;
                elements.length = arrayValue.length;
                foreach (index, element; arrayValue) elements[index] = element.keyCopy();
                return Value.fromOwnedArray(elements);
            case ValueKind.struct_:
                if (tableStorage.hasNativeOwner) return valueCopy();
                auto result = valueCopy();
                foreach (name, field; tableValue) result.tableValue[name] = field.keyCopy();
                return result;
            case ValueKind.table:
                if (nativeClass.instance !is null) return cast(Value) this;
                goto default;
            default:
                enforce(false, format("Unsupported associative array key kind: %s", kind));
                assert(0);
        }
    }

    ref Value[string] tableValue()
    {
        materializeClass();
        if (tableStorage is null)
            tableStorage = new TableStorage();
        if (tableStorage.reflected !is null) tableStorage.reflected.materialize(tableStorage);
        return tableStorage.entries;
    }

    const(Value[string]) tableValue() const
    {
        if (tableStorage !is null && tableStorage.classPrototype)
        {
            auto handle = cast(Value) this;
            handle.materializeClass();
            return handle.tableStorage.entries;
        }
        // Logical constness: binding a descriptor only memoizes callable
        // wrappers. Native field snapshots and receivers stay unchanged.
        if (tableStorage !is null && tableStorage.reflected !is null)
        {
            auto storage = cast(TableStorage) tableStorage;
            storage.reflected.materialize(storage);
        }
        return tableStorage is null ? null : tableStorage.entries;
    }

    // 単独fieldの変換判定では、保存済みsnapshotだけを参照します。
    // class prototypeにはnative fieldのplaceholderがあるため、従来の具体化を保ちます。
    private const(Value)* conversionField(string name, Value* scratch = null) const
    {
        if (tableStorage !is null && tableStorage.classPrototype)
        {
            auto entries = tableValue;
            return name in entries;
        }
        auto handle = cast(Value) this;
        return handle.findMember(name, scratch);
    }

    package(dua) Value* findMember(string name, Value* scratch = null)
    {
        if (tableStorage is null) return null;
        if (tableStorage.reflected !is null) return tableStorage.reflected.find(name, tableStorage, scratch);
        return name in tableStorage.entries;
    }

    package(dua) bool isClassReference() const { return nativeClass.instance !is null; }

    package(dua) bool isNativeAggregate() const {
        return isClassReference || (kind==ValueKind.struct_ && tableStorage !is null && tableStorage.hasNativeOwner);
    }


    // Binding a receiver copies only the handle, never a callable or a table.
    package(dua) Value withReceiver(Value receiver) const
    {
        auto result = cast(Value) this;
        if (kind == ValueKind.function_ && receiver.isClassReference)
            result.functionReceiver = receiver.nativeClass.instance;
        return result;
    }

    private const(CallableValue) reflectedTarget() const
    {
        auto bound = cast(const ClassReceiverCallable) functionValue;
        return bound is null ? functionValue : bound.target;
    }

    package(dua) bool borrowsArguments() const
    {
        import dua.binding : NativeCallable;
        if (auto native = cast(const NativeCallable) functionValue) return native.borrowsArguments;
        auto target = reflectedTarget();
        if (auto direct = cast(const ReflectedCallable) target) return direct.borrowsArguments;
        if (auto group = cast(const OverloadedReflectedCallable) target) return group.borrowsArguments;
        return false;
    }

    package(dua) bool returnsFreshStruct() const
    {
        import dua.binding : NativeCallable;
        if (auto native = cast(const NativeCallable) functionValue) return native.freshConstructor;
        auto target = reflectedTarget();
        if (auto direct = cast(const ReflectedCallable) target) return direct.freshResult;
        if (auto group = cast(const OverloadedReflectedCallable) target) return group.freshResult;
        return false;
    }

    /// Invokes a function handle, including an extracted class method receiver.
    Value invoke(Value[] args, CallSite caller = CallSite.init)
    {
        enforce(kind == ValueKind.function_, "Only functions are callable");
        return functionValue.invokeOn(functionReceiver, args, caller);
    }

    // 公開tableValueは従来の全展開を維持し、連携処理だけがこの経路を選びます。
    package(dua) bool deferClassMembers(){
        if(tableStorage is null)return false;
        if(!tableStorage.classPrototype)return cast(DeferredClassMembers)tableStorage.reflected !is null;
        auto prototype=tableStorage;
        auto members=new DeferredClassMembers(prototype,nativeClass.instance);
        TableStorage storage=members;
        storage.typeChain=prototype.typeChain;
        if(prototype.aliases !is null)storage.aliases=new AliasData(prototype.aliasThisChain);
        storage.classStringifier=prototype.classStringifier;
        foreach(name,member;prototype.entries)if(member.kind!=ValueKind.function_){
            if(auto getter=name in prototype.propertyGetters)storage.entries[name]=getter.withReceiver(this).invoke([]);
            else storage.entries[name]=member;
        }
        foreach(target;prototype.aliasThisTargets)storage.aliases.targets~=members.bindValue(target);
        tableStorage=storage;return true;
    }
    package(dua) bool mapDeferredClass(Value delegate(Value) map){
        auto members=tableStorage is null?null:cast(DeferredClassMembers)tableStorage.reflected;
        if(members is null || members.materialized)return false;members.install(map,tableStorage);return true;
    }
    package(dua) bool isDeferredClass(){
        auto members=tableStorage is null?null:cast(DeferredClassMembers)tableStorage.reflected;
        return members !is null && !members.materialized;
    }
    package(dua) void setLocalMember(string name,Value value){
        if(tableStorage !is null)if(auto members=cast(DeferredClassMembers)tableStorage.reflected){
            members.extra(name,tableStorage);tableStorage.entries[name]=value;return;
        }
        tableValue[name]=value;
    }
    package(dua) void setLocalGetter(string name,Value value){
        if(tableStorage.reflected !is null)tableStorage.reflected.bind(name,tableStorage);
        tableStorage.propertyGetters[name]=value;
    }
    package(dua) void setLocalSetter(string name,Value value){
        if(tableStorage.reflected !is null)tableStorage.reflected.bind(name,tableStorage);
        tableStorage.propertySetters[name]=value;
    }

    package(dua) const(Value)* storedMember(string name) const { return conversionField(name); }
    package(dua) size_t tableEntryCount() const{
        if(tableStorage !is null)if(auto members=cast(DeferredClassMembers)tableStorage.reflected){
            if(!members.materialized){
                auto count=members.prototype.entries.length;
                foreach(name;tableStorage.entries.byKey)if(name !in members.prototype.entries)++count;
                return count;
            }
        }
        // An unexpanded numeric snapshot with only fields has no deferred
        // getters or method bindings. Public table access still materializes it.
        if (tableStorage !is null && tableStorage.reflected !is null) {
            auto members = tableStorage.reflected;
            auto layout = members.layout;
            if (!members.materialized && layout !is null && !members.fields.length
                && !members.deferredFields.length && layout.fieldCount && layout.fieldCount == layout.members.length)
                return layout.fieldCount;
        }
        return tableValue.length;
    }

    private void materializeClass()
    {
        if (tableStorage is null || !tableStorage.classPrototype) return;
        auto prototype = tableStorage;
        auto storage = new TableStorage;
        storage.typeChain = prototype.typeChain;
        if (prototype.aliases !is null) storage.aliases = new AliasData(prototype.aliasThisChain);
        storage.classStringifier = prototype.classStringifier;
        CallableValue[CallableValue] wrappers;
        Value bind(Value value)
        {
            if (value.kind != ValueKind.function_) return value;
            auto cached = value.functionValue in wrappers;
            if (cached !is null) return Value.fromFunction(*cached);
            auto wrapper = new ClassReceiverCallable(value.functionValue, nativeClass.instance);
            wrappers[value.functionValue] = wrapper;
            return Value.fromFunction(wrapper);
        }
        foreach (name, member; prototype.entries)
        {
            if (member.kind == ValueKind.function_) storage.entries[name] = bind(member);
            else if (auto getter = name in prototype.propertyGetters)
                storage.entries[name] = getter.withReceiver(this).invoke([]);
            else storage.entries[name] = member;
        }
        foreach (name, getter; prototype.propertyGetters) storage.propertyGetters[name] = bind(getter);
        foreach (name, setter; prototype.propertySetters) storage.propertySetters[name] = bind(setter);
        foreach (target; prototype.aliasThisTargets) storage.aliases.targets ~= bind(target);
        tableStorage = storage;
    }

    package(dua) void refreshMember(string name, Value value, bool afterGetter = false)
    {
        if (afterGetter)
        {
            auto members = tableStorage is null ? null : tableStorage.reflected;
            if (members !is null && !members.materialized && !members.fields.length
                && members.refreshScalar(name, value)) return;
            // A deferred field can re-enter the runtime and materialize the
            // table during lookup. Reuse only stable, addressable slots.
            auto member = findMember(name);
            if (isClassReference || (member !is null && member.kind == ValueKind.function_)) return;
            if (member !is null && !tableStorage.classPrototype
                && (members is null || (!members.materialized && !members.deferredFields.length && members.fields.length)))
            {
                *member = value;
                return;
            }
        }
        if(isDeferredClass()){setLocalMember(name,value);return;}
        materializeClass();
        if (auto member = findMember(name)) *member = value;
        else tableValue[name] = value;
    }

    static Value nullValue()
    {
        return Value();
    }

    static Value from(long value)
    {
        Value result;
        result.kind = ValueKind.integer;
        result.integerValue = value;
        return result;
    }

    static Value from(int value)
    {
        return from(cast(long) value);
    }

    static Value from(double value)
    {
        Value result;
        result.kind = ValueKind.floating;
        result.floatingValue = value;
        return result;
    }

    static Value from(bool value)
    {
        Value result;
        result.kind = ValueKind.boolean;
        result.booleanValue = value;
        return result;
    }

    static Value from(string value)
    {
        Value result;
        result.kind = ValueKind.string_;
        result.stringValue = value;
        return result;
    }

    static Value from(Value[] values)
    {
        Value result;
        result.kind = ValueKind.array;
        result.arrayValue = copyValues(values);
        return result;
    }

    // The caller relinquishes an unexposed scratch array. Copying elements at
    // the same language boundary preserves reflected-copy effects and order.
    package(dua) static Value fromOwnedArray(Value[] values, string elementType = "",
        bool copiedLiteral = false)
    {
        foreach (ref value; values)
        {
            // A literal has already copied every element, including spreads.
            // Only an independent inline snapshot can cross the subsequent
            // type check unchanged. Preserve all other copier calls and order.
            if (copiedLiteral && value.kind == ValueKind.struct_ && value.tableStorage !is null)
            {
                auto snapshot = value.tableStorage.snapshotCopier;
                if (snapshot !is null && value.tableStorage.copier is snapshot) continue;
            }
            value = value.valueCopy();
        }
        Value result;
        result.kind = ValueKind.array;
        result.arrayValue = values;
        if (elementType.length) result.handle = arrayInfo(elementType);
        return result;
    }

    // コピーや並べ替えで要素だけを作り直す場合、共有元の検査は引き継がない。
    package(dua) Value rebuiltArray(Value[] elements) const
    {
        auto result = fromOwnedArray(elements);
        if (info !is null) result.handle = tableStorage is null ? handle : new Handle(null, info);
        return result;
    }

    private static Value fromHostArray(Element, Item = Element)(Value[] elements)
    {
        static immutable meta = HandleInfo(null, hostCompletionName!Element);
        // Primitive conversion just created all elements. There is no
        // struct copier or null associative handle for a second pass.
        alias U = Unqual!Item;
        static if (isIntegral!U || isFloatingPoint!U || is(U == bool) || isSomeString!U)
        {
            Value result;
            result.kind = ValueKind.array;
            result.arrayValue = elements;
        }
        else auto result = fromOwnedArray(elements);

        static immutable handle = immutable(Handle)(null, &meta);
        result.handle = &handle;
        return result;
    }

    static Value from(Value[string] entries)
    {
        Value result;
        result.kind = ValueKind.table;
        result.tableStorage = new TableStorage();
        foreach (key, value; entries) result.tableStorage.entries[key] = value.valueCopy();
        return result;
    }

    /// Creates a native Dua value-aggregate. Its storage is copied at language
    /// value boundaries, unlike a table's deliberately shared storage.
    static Value fromStruct(Value[string] entries)
    {
        auto result = from(entries);
        result.kind = ValueKind.struct_;
        return result;
    }

    Value valueCopy() const
    {
        // null AA のハンドルコピーは、最初の挿入先まで共有させません。
        if (kind == ValueKind.associativeArray && associativeStorage.nullHandle)
            return nullAssociativeArray(associativeValueType, associativeKeyType);
        if (kind != ValueKind.struct_) return cast(Value) this;
        return copyStructValue();
    }

    // Keep valueCopy's scalar/reference fast path small enough to inline in
    // container loops; struct copying has its own, much less frequent path.
    private Value copyStructValue() const
    {
        if (tableStorage !is null)
        {
            if (auto copy = tableStorage.copier)
            {
                // Capture the current private snapshot before user code can
                // re-enter. Only the last assigned type chain is observable.
                const tagged = tableStorage.reflected !is null && tableStorage.reflected.explicitStructChain;
                auto saved = tableStorage.typeChain;
                auto result = copy();
                if (tagged) result.setTypeChain(cast(Value[]) saved);
                return result;
            }
        }
        // The old two-pass construction copies nested structs twice per level.
        // Pure script data can avoid repeated copies once field ordering is
        // stable. Reflected descendants keep their original callback sequence.
        if (!needsOriginalStructCopy())
        {
            bool stable;
            return copyPlainStruct(stable);
        }
        Value[string] copied;
        foreach (key, value; tableValue) copied[key] = value.valueCopy();
        auto result = Value.fromStruct(copied);
        copyStructMetadataTo(result);
        return result;
    }

    private bool needsOriginalStructCopy() const
    {
        if (kind != ValueKind.struct_) return false;
        if (tableStorage !is null && tableStorage.copier !is null) return true;
        foreach (value; tableValue)
            if (value.needsOriginalStructCopy()) return true;
        return false;
    }

    package(dua) static bool sameFieldOrder(A, B)(A left, B right)
    {
        if (left.length <= 1) return true; // Both maps have exactly the same keys.
        auto names = left.byKey;
        foreach (name; right.byKey)
        {
            if (name != names.front) return false;
            names.popFront();
        }
        return true;
    }

    // Only used after checking the whole copy tree for callbacks. The output
    // flag says whether another copy can change this result's field order.
    private Value copyPlainStruct(out bool stable) const
    {
        Value[string] first;
        bool childrenStable = true;
        foreach (name, value; tableValue)
        {
            if (value.kind == ValueKind.struct_)
            {
                bool childStable;
                first[name] = value.copyPlainStruct(childStable);
                childrenStable = childrenStable && childStable;
            }
            else first[name] = value.valueCopy();
        }
        Value result;
        result.kind = ValueKind.struct_;
        result.tableStorage = new TableStorage();
        if (childrenStable && sameFieldOrder(tableValue, first))
        {
            result.tableStorage.entries = first;
            stable = true;
        }
        else
        {
            // Hash-table reinsertion can change display/iteration order. Keep
            // the second pass, including recursive copies of unstable children.
            foreach (name, value; first)
            {
                bool childStable;
                result.tableStorage.entries[name] = !childrenStable && value.kind == ValueKind.struct_
                    ? value.copyPlainStruct(childStable) : value;
            }
            // 1 回の値コピーは同じキーを 2 回挿入する。2 回目で元の順序に戻る
            // 場合も、次の値コピー後の列挙順は変わらない。
            stable = childrenStable && (sameFieldOrder(first, result.tableStorage.entries)
                || sameFieldOrder(tableValue, result.tableStorage.entries));
        }
        copyStructMetadataTo(result);
        return result;
    }

    private void copyStructMetadataTo(ref Value result) const
    {
        if (tableStorage !is null)
        {
            // セル自体は宣言後に書き換えず、共有tableの参照をコピーする。
            auto info = tableStorage.metadata;
            if (info !is null && (info.declaredMetatable !is null || info.fieldConstraints !is null))
            {
                auto target = result.tableStorage.ensureMetadata();
                target.declaredMetatable = cast(Value*) info.declaredMetatable;
                target.fieldConstraints = cast(Value delegate(Value)[string][string]) info.fieldConstraints;
            }
            // The outer arrays are private snapshots and never edited in place.
            // Share them across value copies; per-value setters replace them.
            result.tableStorage.typeChain = cast(Value[]) tableStorage.typeChain;
            result.tableStorage.aliases = cast(AliasData*) tableStorage.aliases;
            result.setPropertyMetadata(cast(Value[string]) tableStorage.propertyGetters,
                cast(Value[string]) tableStorage.propertySetters);
        }
    }

    package(dua) const(Value[]) typeChain() const
    {
        if (tableStorage is null) return null;
        auto info = tableStorage.metadata;
        return info !is null && info.explicitTableType.length ? info.explicitTableChain : tableStorage.typeChain;
    }

    package(dua) string explicitTableType() const
    {
        return tableStorage is null || tableStorage.metadata is null ? "" : tableStorage.metadata.explicitTableType;
    }

    package(dua) void addFieldConstraint(string name, string type, Value delegate(Value) validator)
    {
        if (tableStorage is null) tableStorage = new TableStorage;
        auto info = tableStorage.ensureMetadata();
        if ((type in info.fieldConstraints.get(name, null)) is null)
            info.fieldConstraints[name][type] = validator;
    }

    package(dua) Value validateFieldAssignment(string name, Value value)
    {
        // native getterを同名のtable要素で隠さず、setter不在を読取専用として扱います。
        if (nativeClass.instance !is null || (tableStorage !is null && tableStorage.reflected !is null)) {
            Value getter, setter;
            enforce(!lookupPropertyGetter(name, getter) || lookupPropertySetter(name, setter),
                "Property '" ~ name ~ "' is read-only");
        }
        if (tableStorage !is null && tableStorage.metadata !is null)
            if (auto constraints = name in tableStorage.metadata.fieldConstraints)
                foreach (validator; (*constraints).byValue) value = validator(value);
        return value;
    }

    package(dua) void declareMetatable(Value meta){
        if(tableStorage is null)tableStorage=new TableStorage;
        auto cell=new Value;*cell=meta;
        tableStorage.ensureMetadata().declaredMetatable=cell;
    }
    package(dua) void inheritDeclaredMetatable(Value definition){
        if (definition.tableStorage !is null && definition.tableStorage.metadata !is null
            && definition.tableStorage.metadata.declaredMetatable !is null) {
            if(tableStorage is null)tableStorage=new TableStorage;
            tableStorage.ensureMetadata().declaredMetatable=definition.tableStorage.metadata.declaredMetatable;
        }
    }
    package(dua) void clearDeclaredMetatable(){
        if (tableStorage !is null && tableStorage.metadata !is null) tableStorage.metadata.declaredMetatable=null;
    }
    package(dua) Value effectiveMetatable(){
        if(auto explicit_=findMember("__meta"))return *explicit_;
        auto info = tableStorage is null ? null : tableStorage.metadata;
        return info !is null && info.declaredMetatable !is null ? *info.declaredMetatable : Value.nullValue();
    }

    package(dua) void setExplicitTableType(string name, Value[] chain)
    {
        assert(kind == ValueKind.table);
        if (tableStorage is null) tableStorage = new TableStorage;
        auto info = tableStorage.ensureMetadata();
        info.explicitTableType = name;
        // The two private fields start with one snapshot. Later setters replace the array.
        info.explicitTableChain = chain.dup;
        tableStorage.typeChain = info.explicitTableChain;
    }

    package(dua) const(Value[]) aliasThisTargets() const
    {
        if (tableStorage is null) return null;
        if (tableStorage.reflected !is null && tableStorage.reflected.pendingAliasTargets)
        {
            // As for tableValue, memoize handles only. No alias expression is
            // evaluated here. An extracted getter retains this exact owner.
            auto storage = cast(TableStorage) tableStorage;
            auto layout = storage.reflected.layout;
            Value[] targets;
            targets.reserve(layout.aliasTargetCount);
            foreach (ref declaration; layout.aliasDeclarations)
                targets ~= Value.fromFunction(new ClassReceiverCallable(
                    declaration.functionValue, storage.nativeOwner));
            storage.aliases = new AliasData(storage.aliasThisChain, targets,
                layout.evaluateExactAlias is null ? null : targets[0].functionValue);
            storage.reflected.pendingAliasTargets = false;
        }
        return tableStorage.aliasThisTargets;
    }

    package(dua) const(Value[]) aliasThisChain() const
    {
        return tableStorage is null ? null : tableStorage.aliasThisChain;
    }

    package(dua) void setAliasThisMetadata(Value[] targets, Value[] chain)
    {
        materializeClass();
        if (tableStorage is null) tableStorage = new TableStorage();
        tableStorage.aliases = new AliasData(chain.dup, targets.dup);
        if (tableStorage.reflected !is null) tableStorage.reflected.pendingAliasTargets = false;
    }

    package(dua) alias lookupPropertyGetter = lookupProperty!false;
    package(dua) alias lookupPropertySetter = lookupProperty!true;

    private bool lookupProperty(bool setter)(string name, out Value accessor)
    {
        if (tableStorage is null) return false;
        static if (setter) auto properties = tableStorage.propertySetters;
        else auto properties = tableStorage.propertyGetters;
        if (tableStorage.classPrototype)
        {
            auto found = name in properties;
            if (found is null) return false;
            accessor = found.withReceiver(this);
            return true;
        }
        auto members = tableStorage.reflected;
        if (members !is null && !members.detachedProperties)
        {
            // 明示的に公開・上書きされたアクセサーは引き続きマップを優先する。
            if (members.layout !is null && name !in tableStorage.propertyGetters)
                if (auto plan = name in members.layout.members)
                    if (plan.field != size_t.max)
                    {
                        // A transient getter can read an unpromoted numeric
                        // snapshot. Setters and exported bindings need the owner.
                        static if (setter) auto field = plan.bind(tableStorage.nativeOwner);
                        else auto field = plan.bind(tableStorage.storedOwner is null
                            ? cast(Object) members : tableStorage.storedOwner);
                        static if (setter) accessor = field.setter;
                        else accessor = field.getter;
                        return accessor.kind == ValueKind.function_;
                    }
            if (auto slot = members.bind(name, tableStorage, false))
            {
                static if (setter) auto target = slot.setter;
                else auto target = slot.getter;
                if (target !is null) { accessor = Value.fromFunction(target); return true; }
            }
        }
        // bind がここで初めてマップを生成することがある。
        static if (setter) auto found = name in tableStorage.propertySetters;
        else auto found = name in tableStorage.propertyGetters;
        if (found is null) return false;
        accessor = *found;
        return true;
    }

    package(dua) Value* propertyGetter(string name)
    {
        materializeClass();
        if (tableStorage !is null && tableStorage.reflected !is null
            && !tableStorage.reflected.detachedProperties)
            tableStorage.reflected.bind(name, tableStorage);
        return tableStorage is null ? null : name in tableStorage.propertyGetters;
    }

    package(dua) Value* propertySetter(string name)
    {
        materializeClass();
        if (tableStorage !is null && tableStorage.reflected !is null
            && !tableStorage.reflected.detachedProperties)
            tableStorage.reflected.bind(name, tableStorage);
        return tableStorage is null ? null : name in tableStorage.propertySetters;
    }

    package(dua) void setPropertyMetadata(Value[string] getters, Value[string] setters)
    {
        if(isDeferredClass())tableStorage.reflected.materialize(tableStorage);
        materializeClass();
        if (tableStorage is null) tableStorage = new TableStorage();
        if (tableStorage.reflected !is null)
        {
            tableStorage.reflected.detachedProperties = true;
            if (auto slots = tableStorage.reflected.bindings)
            {
                slots.first.getter = slots.first.setter = null;
                if (slots.second !is null) slots.second.getter = slots.second.setter = null;
            }
        }
        tableStorage.propertyGetters = getters.dup;
        tableStorage.propertySetters = setters.dup;
    }

    package(dua) void setCoroutineState(Object state)
    {
        materializeClass();
        if (tableStorage is null) tableStorage = new TableStorage();
        tableStorage.ensureMetadata().coroutineState = state;
    }

    package(dua) Object coroutineState() const
    {
        return tableStorage is null || tableStorage.metadata is null
            ? null : cast(Object) tableStorage.metadata.coroutineState;
    }

    package(dua) void setTypeChain(Value[] chain)
    {
        materializeClass();
        if (tableStorage is null) tableStorage = new TableStorage();
        tableStorage.typeChain = chain.dup;
        if (kind == ValueKind.struct_ && tableStorage.hasNativeOwner && tableStorage.reflected !is null)
            tableStorage.reflected.explicitStructChain = true;
        else if (kind == ValueKind.struct_ && tableStorage.copier !is null)
        {
            auto previous = tableStorage.copier;
            auto saved = tableStorage.typeChain; // Private snapshot, replaced on the next assignment.
            tableStorage.copier = () {
                auto copied = previous();
                copied.setTypeChain(saved);
                return copied;
            };
        }
    }

    static Value fromFunction(CallableValue callable)
    {
        Value result;
        result.kind = ValueKind.function_;
        result.functionValue = callable;
        return result;
    }

    /// Converts any value supported by the D/Dua reflection boundary.
    static Value fromAuto(T)(auto ref T value)
    {
        return convertToValue(value);
    }

    /// Calls a named function stored in this table value.
    /// This lets module export values use the same call(name, args) shape as ScriptEngine.
    Value call(string functionName, scope const(Value)[] args = [])
    {
        if (kind != ValueKind.table)
            throw new Exception(format("Cannot call member '%s' on %s value", functionName, kind));
        auto member = findMember(functionName);
        if (member is null) throw new Exception(format("Undefined module export '%s'", functionName));
        if (member.kind != ValueKind.function_)
            throw new Exception(format("Module export '%s' is not callable", functionName));

        auto copiedArgs = args.length ? (cast(Value[]) args).dup : null;
        return member.withReceiver(this).invoke(copiedArgs);
    }

    /// Looks up a named entry in a table value (for example, a module export).
    Value opIndex(string name)
    {
        enforce(kind == ValueKind.table, format("Cannot index %s value by name", kind));
        auto member = name in tableValue;
        enforce(member !is null, format("Undefined table member '%s'", name));
        return *member;
    }

    static Value native(T)(T value)
    {
        Value result;
        result.kind = ValueKind.native;
        result.nativeTypeName = T.stringof;
        result.nativeDisplay = convTo!string(value);
        return result;
    }

    static Value from(T)(T values)
        if ((isDynamicArray!T || isStaticArray!T) && !isSomeString!T)
    {
        Value[] converted;
        converted.length = values.length;
        foreach (index, ref value; values)
        {
            converted[index] = convertToValue(value);
        }
        return Value.fromHostArray!(ForeachType!T)(converted);
    }

    static Value from(T)(T entries)
        if (isAssociativeArray!T && isSomeString!(KeyType!T))
    {
        Value[string] converted;
        foreach (key, value; entries)
        {
            converted[key] = convertToValue(value);
        }
        return Value.from(converted);
    }

    static Value from(T)(T entries)
        if (isAssociativeArray!T && !isSomeString!(KeyType!T))
    {
        return fromAssociativeArray(entries);
    }

    /// Preserve the key/value types, including for string-keyed host AAs.
    static Value fromAssociativeArray(T)(T entries) if (isAssociativeArray!T)
    {
        auto result = associativeArray(hostTypeName!(ValueType!T), hostTypeName!(KeyType!T));
        result.reserveAssociative(entries.length);
        foreach (key, value; entries)
            result.associativeSet(convertToTypedValue(key), convertToTypedValue(value));
        return result;
    }

    static Value reflect(T)(auto ref T value)
        if (isAggregateType!T)
    {
        static if (is(T == class))
        {
            if (value is null) return Value.nullValue();
            Value result;
            result.kind = ValueKind.table;
            result.tableStorage = reflectedClassLayout!T();
            result.setClassReceiver!T(value);
            return result;
        }
        else static if (is(T == struct))
            return reflectWithLayout(value);
        else
            return reflectEager(value);
    }

    // Forwarding to an aggregate can evaluate user getters while discovering
    // equality methods. Explicit host table access also uses this compatibility path.
    private static Value reflectEager(T)(auto ref T value)
    {
        static if (is(T == class))
            if (value is null) return Value.nullValue();
        Value[string] converted;
        Value[string] propertyGetters;
        Value[string] propertySetters;
        // A member delegate contains a pointer to its struct receiver.  Keep a
        // reflected struct copy on the GC heap so delegates remain valid when
        // reflection was triggered by a temporary return value.
        static if (is(T == struct))
        {
            auto reflectedTarget = new ReflectedStructStorage!T(value);
        }
        else
        {
            auto reflectedTarget = value;
        }
        static foreach (memberName; __traits(allMembers, T))
        {{
            static if (memberName != "this" && memberName != "__ctor" && memberName != "Monitor" && memberName != "factory")
            {
                static if (__traits(compiles, __traits(getOverloads, T, memberName)))
                {
                    ReflectedCallable[] overloads;
                    static foreach (overload; __traits(getOverloads, T, memberName))
                    {{
                        static if (__traits(compiles, makeBoundReflectedCallable!overload(
                            T.stringof ~ "." ~ memberName, value)))
                        {
                            static if (is(T == struct))
                            {
                                overloads ~= makeBoundReflectedCallable!overload(
                                    T.stringof ~ "." ~ memberName, reflectedTarget.value,
                                    reflectedTarget);
                            }
                            else
                            {
                                overloads ~= makeBoundReflectedCallable!overload(
                                    T.stringof ~ "." ~ memberName, reflectedTarget);
                            }
                        }
                    }}
                    if (overloads.length == 1)
                    {
                        converted[memberName] = Value.fromFunction(overloads[0]);
                    }
                    else if (overloads.length > 1)
                    {
                        converted[memberName] = Value.fromFunction(
                            OverloadedReflectedCallable.generated(T.stringof ~ "." ~ memberName, overloads));
                    }
                    static if (is(T == class) || is(T == struct))
                    {
                        foreach (overload; overloads)
                        {
                            if (overload.acceptsArity(0))
                            {
                                propertyGetters[memberName] = Value.fromFunction(overload);
                            }
                            if (overload.acceptsArity(1))
                            {
                                propertySetters[memberName] = Value.fromFunction(overload);
                            }
                        }
                    }
                }
            }
        }}
        static foreach (operatorSymbol; ["+", "-", "*", "/", "%", "~", "&", "|", "^", "<<", ">>"])
        {{
            static if (staticIndexOf!("opBinary", __traits(allMembers, T)) >= 0
                && __traits(compiles, makeBoundBinaryOperator!(T, "opBinary", operatorSymbol)(
                T.stringof ~ ".opBinary" ~ operatorSymbol, value)))
            {
                static if (is(T == struct))
                    converted["opBinary" ~ operatorSymbol] = Value.fromFunction(
                        makeBoundBinaryOperator!(T, "opBinary", operatorSymbol)(
                            T.stringof ~ ".opBinary" ~ operatorSymbol,
                            reflectedTarget.value, reflectedTarget));
                else
                    converted["opBinary" ~ operatorSymbol] = Value.fromFunction(
                        makeBoundBinaryOperator!(T, "opBinary", operatorSymbol)(
                            T.stringof ~ ".opBinary" ~ operatorSymbol, reflectedTarget));
            }
            static if (staticIndexOf!("opBinaryRight", __traits(allMembers, T)) >= 0
                && __traits(compiles, makeBoundBinaryOperator!(T, "opBinaryRight", operatorSymbol)(
                T.stringof ~ ".opBinaryRight" ~ operatorSymbol, value)))
            {
                static if (is(T == struct))
                    converted["opBinaryRight" ~ operatorSymbol] = Value.fromFunction(
                        makeBoundBinaryOperator!(T, "opBinaryRight", operatorSymbol)(
                            T.stringof ~ ".opBinaryRight" ~ operatorSymbol,
                            reflectedTarget.value, reflectedTarget));
                else
                    converted["opBinaryRight" ~ operatorSymbol] = Value.fromFunction(
                        makeBoundBinaryOperator!(T, "opBinaryRight", operatorSymbol)(
                            T.stringof ~ ".opBinaryRight" ~ operatorSymbol, reflectedTarget));
            }
        }}
        static foreach (operatorSymbol; ["-", "!"])
        {{
            static if (__traits(compiles, makeBoundUnaryOperator!(T, operatorSymbol)(
                T.stringof ~ ".opUnary" ~ operatorSymbol, value)))
            {
                static if (is(T == struct))
                    converted["opUnary" ~ operatorSymbol] = Value.fromFunction(
                        makeBoundUnaryOperator!(T, operatorSymbol)(
                            T.stringof ~ ".opUnary" ~ operatorSymbol,
                            reflectedTarget.value, reflectedTarget));
                else
                    converted["opUnary" ~ operatorSymbol] = Value.fromFunction(
                        makeBoundUnaryOperator!(T, operatorSymbol)(
                            T.stringof ~ ".opUnary" ~ operatorSymbol, reflectedTarget));
            }
        }}
        static if (is(T == struct) && staticIndexOf!("opEquals", __traits(allMembers, T)) >= 0
            && __traits(compiles, makeBoundEqualityOperator(
            T.stringof ~ ".opEquals", reflectedTarget.value, reflectedTarget)))
        {
            converted["__eq"] = Value.fromFunction(
                makeBoundEqualityOperator(T.stringof ~ ".opEquals", reflectedTarget.value, reflectedTarget));
        }
        static foreach (memberName; FieldNameTuple!T)
        {{
            static if (isBindableField!(T, memberName) && __traits(compiles, convertToValue(mixin("value." ~ memberName))))
            {
                static if (is(T == struct))
                    converted[memberName] = convertToValue(mixin("reflectedTarget.value." ~ memberName));
                else
                    converted[memberName] = convertToValue(mixin("value." ~ memberName));
                static if (is(T == class) || is(T == struct))
                {
                    propertyGetters[memberName] = Value.fromFunction(
                        new ReflectedCallable(T.stringof ~ "." ~ memberName ~ ".getter", 0, (Value[] args) {
                        auto actualTarget = reflectedTarget;
                        static if (is(T == struct))
                            return convertToValue(mixin("actualTarget.value." ~ memberName));
                        else
                            return convertToValue(mixin("actualTarget." ~ memberName));
                    }));
                    static if (__traits(compiles, mixin("reflectedTarget.value." ~ memberName) = mixin("reflectedTarget.value." ~ memberName))
                        || __traits(compiles, mixin("value." ~ memberName) = mixin("value." ~ memberName)))
                    {
                        propertySetters[memberName] = Value.fromFunction(
                            new ReflectedCallable(T.stringof ~ "." ~ memberName ~ ".setter", 1, (Value[] args) {
                            auto actualTarget = reflectedTarget;
                            static if (is(T == struct))
                            {
                                alias FieldType = typeof(mixin("actualTarget.value." ~ memberName));
                                mixin("actualTarget.value." ~ memberName) = convertFromValue!FieldType(args[0]);
                            }
                            else
                            {
                                alias FieldType = typeof(mixin("actualTarget." ~ memberName));
                                mixin("actualTarget." ~ memberName) = convertFromValue!FieldType(args[0]);
                            }
                            return Value.nullValue();
                        }));
                    }
                }
            }
        }}
        Value[] aliasTargets;
        auto aliasChain = ReflectedTypeMetadata!T.aliasChain;
        // Reflect alias-this targets last: the helper only fills missing slots,
        // so declarations on the outer aggregate always win.  It retains the
        // outer receiver and evaluates every alias-this hop when called.
        static if (__traits(getAliasThis, T).length && !isInstanceOf!(Tuple, T))
        {
            static if (is(T == struct))
                addAliasThisReflection!(T, T, "root", AliasSeq!T)(converted,
                    aliasTargets, aliasChain, reflectedTarget.value, reflectedTarget);
            else
                addAliasThisReflection!(T, T, "root", AliasSeq!T)(converted,
                    aliasTargets, aliasChain, reflectedTarget);
        }
        auto result = Value.from(converted);
        // These freshly built maps have never escaped. Transfer them instead
        // of duplicating all getter/setter entries for every reflected copy.
        result.tableStorage.propertyGetters = propertyGetters;
        result.tableStorage.propertySetters = propertySetters;
        static if (is(T == class) || is(T == struct))
            result.tableStorage.typeChain = ReflectedTypeMetadata!T.chain();
        static if (__traits(getAliasThis, T).length && !isInstanceOf!(Tuple, T))
        {
            ReflectedTypeMetadata!T.aliasChain = aliasChain;
            result.tableStorage.aliases = new AliasData(aliasChain, aliasTargets);
        }
        static if (is(T == struct))
        {
            result.kind = ValueKind.struct_;
            auto owner = reflectedTarget;
            result.tableStorage.storedOwner = owner;
        }
        else static if (is(T == class))
        {
            result.setClassReceiver!T(reflectedTarget);
            static if (!hasNoBindOverload!(T, "toString") && __traits(hasMember, T, "toString")
                && __traits(compiles, format("%s", reflectedTarget)))
                result.tableStorage.classStringifier = function string(const(Object) instance) {
                    auto receiver = cast(T) instance;
                    return format("%s", receiver);
                };
        }
        return result;
    }

    private static Value reflectWithLayout(T)(auto ref T value)
    {
        version(DuaValueProfile) auto profiling=beginValueProfile("reflect:"~T.stringof);
        version(DuaValueProfile) scope(exit)if(profiling)endValueProfile();
        static if (!inlineSnapshot!T) auto owner = new ReflectedStructStorage!T(value);
        // Field aliases keep their own getters and the original overload checks.
        alias Numeric = numericSnapshotType!T;
        static if (hasAggregateAliasThis!T && (supportsUnary!(T, "-") || supportsUnary!(T, "!")))
            auto data = new UnaryMembers!T;
        else static if (inlineSnapshot!T)
            auto data = new InlineScalarMembers!T;
        else static if (!is(Numeric == void))
            auto data = new ScalarReflectedMembers!(Numeric, FieldTypeTuple!T.length);
        else auto data = new ReflectedMembers;
        data.layout = reflectedLayout!T();
        TableStorage storage = data;
        static if (!inlineSnapshot!T) storage.storedOwner = owner;
        // alias経由の演算子アドレス取得はgetterを評価し得ます。
        // 既存の反映順序（フィールドsnapshotより前）だけは遅延しません。
        static if (hasAggregateAliasThis!T)
        {
            static if (supportsUnary!(T, "-")) data.minus = &owner.value.opUnary!"-";
            static if (supportsUnary!(T, "!")) data.logicalNot = &owner.value.opUnary!"!";
            static if (staticIndexOf!("opEquals", __traits(allMembers, T)) >= 0
                && __traits(compiles, makeBoundEqualityOperator(T.stringof ~ ".opEquals", owner.value, owner)))
                data.bind("__eq", storage);
        }
        size_t index;
        static foreach (name; FieldNameTuple!T)
        {{
            static if (inlineSnapshot!T)
                data.snapshot[index++] = __traits(getMember, value, name);
            else static if (isBindableField!(T, name) && __traits(compiles, convertToValue(mixin("value." ~ name))))
            {
                alias Field = typeof(mixin("owner.value." ~ name));
                version(DuaEagerFieldSnapshots) enum deferField = false;
                else enum deferField = deferredHostSnapshot!Field && !isSomeString!Field
                    && (isAggregateType!Field || isDynamicArray!Field || isStaticArray!Field);
                static if (deferField)
                {
                    if (!data.deferredFields.length) data.deferredFields.length = data.layout.fieldCount;
                    data.deferredFields[index++] = deferHostField(mixin("owner.value." ~ name));
                }
                else static if (is(Numeric == long))
                    data.snapshot[index++] = convertToValue(mixin("owner.value." ~ name)).integerValue;
                else static if (is(Numeric == double))
                    data.snapshot[index++] = convertToValue(mixin("owner.value." ~ name)).floatingValue;
                else
                {
                    // 全フィールドを遅延できる型では、値を最初に参照するまで
                    // アドレスが必要な Value の配列を作らない。
                    if (!data.fields.length) data.fields.length = data.layout.fieldCount;
                    data.fields[index++] = convertToValue(mixin("owner.value." ~ name));
                }
            }
        }}
        auto aliasTargets = data.layout.aliasDeclarations;
        auto aliasChain = ReflectedTypeMetadata!T.aliasChain;
        static if (__traits(getAliasThis, T).length && !isInstanceOf!(Tuple, T))
        {
            if (aliasTargets is null)
            {
                aliasTargets.reserve(data.layout.aliasTargetCount);
                Value[string] aliasMembers;
                addAliasThisReflection!(T, T, "root", AliasSeq!T)(aliasMembers,
                    aliasTargets, aliasChain, owner.value, owner, false, storage);
                assert(aliasMembers.length == 0);
            }
        }
        // 転送先だけが持つopEqualsのgetter評価は、元のalias登録と同じ位置で行います。
        static if (hasAggregateAliasThis!T)
            if (auto equality = "__eq" in data.layout.members)
                if (equality.field == size_t.max) data.bind("__eq", storage);
        // 即時変換したfieldの二重生成だけを省き、副作用のあるコピーは元の順序を保ちます。
        // 遅延fieldは固定済みのnative snapshotから、観測時に同じ変換を行います。
        foreach (field; data.layout.snapshotCopyFields)
        {
            if (!data.deferredFields.length || data.deferredFields[field] is null)
                data.fields[field] = data.fields[field].valueCopy();
        }
        Value result;
        result.kind = ValueKind.struct_;
        result.tableStorage = storage;
        result.tableStorage.typeChain = ReflectedTypeMetadata!T.chain();
        ReflectedTypeMetadata!T.aliasChain = aliasChain;
        if (aliasChain.length)
        {
            auto sharedInfo = &ReflectedTypeMetadata!T.sharedAliases;
            if (sharedInfo.chain is null) sharedInfo.chain = aliasChain;
            result.tableStorage.aliases = sharedInfo;
        }
        static if (__traits(getAliasThis, T).length && !isInstanceOf!(Tuple, T))
        {
            data.layout.aliasDeclarations = aliasTargets;
            data.pendingAliasTargets = aliasTargets.length != 0;
        }
        return result;
    }

    bool isNumber() const
    {
        return kind == ValueKind.integer || kind == ValueKind.floating;
    }

    bool isFieldAggregate() const
    {
        return kind == ValueKind.table || kind == ValueKind.struct_;
    }

    double toFloat() const
    {
        switch (kind)
        {
            case ValueKind.integer:
                return integerValue;
            case ValueKind.floating:
                return floatingValue;
            default:
                enforce(false, format("Expected number but got %s", kind));
                assert(0);
        }
    }

    long toInt() const
    {
        switch (kind)
        {
            case ValueKind.integer:
                return integerValue;
            case ValueKind.floating:
                return cast(long) floatingValue;
            default:
                enforce(false, format("Expected integer but got %s", kind));
                assert(0);
        }
    }

    T to(T)() const
    {
        return convertFromValue!T(this);
    }

    /// 通常の型判定では例外を生成せず、元のclass参照と修飾子を確認します。
    T tryClass(T)() const nothrow @nogc if (is(T == class))
    {
        return reflectedClass!T(this);
    }

    string toHostString() const
    {
        final switch (kind)
        {
            case ValueKind.null_:
                return "null";
            case ValueKind.integer:
                return convTo!string(integerValue);
            case ValueKind.floating:
                return convTo!string(floatingValue);
            case ValueKind.boolean:
                return booleanValue ? "true" : "false";
            case ValueKind.string_:
                return stringValue;
            case ValueKind.array:
                return "[" ~ arrayValue.map!(item => item.toHostString()).array.join(", ") ~ "]";
            case ValueKind.associativeArray:
                string[] entries;
                foreach (entry; associativeEntries)
                    entries ~= entry.key.toHostString() ~ ": " ~ entry.value.toHostString();
                return entries.length ? "[" ~ entries.join(", ") ~ "]" : "[:]";
            case ValueKind.table:
            case ValueKind.struct_:
                if (tableStorage !is null && tableStorage.classStringifier !is null)
                    return tableStorage.classStringifier()(nativeClass.instance);
                string formatted;
                if (tableStorage !is null && tableStorage.nativeOwner !is null
                    && (cast(StructReceiver) tableStorage.nativeOwner).formatValue(formatted))
                    return formatted;
                import std.array : Appender;
                Appender!string result;
                foreach (key, value; tableValue)
                {
                    if (result.data.length) result.put(", ");
                    result.put(key);
                    result.put(": ");
                    result.put(value.toHostString());
                }
                return "{" ~ result.data ~ "}";
            case ValueKind.function_:
                return "<function " ~ functionValue.debugName ~ ">";
            case ValueKind.native:
                return nativeTypeName ~ "(" ~ nativeDisplay ~ ")";
        }
    }

    string toScriptLiteral() const
    {
        if (isNullContainer) return "null";
        final switch (kind)
        {
            case ValueKind.null_:
                return "null";
            case ValueKind.integer:
                return convTo!string(integerValue);
            case ValueKind.floating:
                return convTo!string(floatingValue);
            case ValueKind.boolean:
                return booleanValue ? "true" : "false";
            case ValueKind.string_:
                return '"' ~ stringValue ~ '"';
            case ValueKind.array:
                return "[" ~ arrayValue.map!(item => item.toScriptLiteral()).array.join(", ") ~ "]";
            case ValueKind.associativeArray:
                string[] entries;
                foreach (entry; associativeEntries)
                    entries ~= entry.key.toScriptLiteral() ~ ": " ~ entry.value.toScriptLiteral();
                return "cast(" ~ associativeValueType ~ "[" ~ associativeKeyType ~ "]) "
                    ~ (entries.length ? "[" ~ entries.join(", ") ~ "]" : "[:]");
            case ValueKind.table:
            case ValueKind.struct_:
                string[] parts;
                foreach (key, value; tableValue)
                {
                    parts ~= key ~ " = " ~ value.toScriptLiteral();
                }
                return "{" ~ parts.join(", ") ~ "}";
            case ValueKind.function_:
                return "<function " ~ functionValue.debugName ~ ">";
            case ValueKind.native:
                return "<" ~ nativeTypeName ~ ":" ~ nativeDisplay ~ ">";
        }
    }

    bool truthy() const
    {
        final switch (kind)
        {
            case ValueKind.null_:
                return false;
            case ValueKind.integer:
                return integerValue != 0;
            case ValueKind.floating:
                return floatingValue != 0;
            case ValueKind.boolean:
                return booleanValue;
            case ValueKind.string_:
                return stringValue.length > 0;
            case ValueKind.array:
                return arrayValue.length > 0;
            case ValueKind.associativeArray:
                return associativeLength > 0;
            case ValueKind.table:
            case ValueKind.struct_:
                if (tableStorage !is null && tableStorage.classPrototype)
                    return tableStorage.entries.length > 0;
                return tableEntryCount() > 0;
            case ValueKind.function_:
                return true;
            case ValueKind.native:
                return true;
        }
    }
}

private void addAliasThisReflection(Root, Current, string expression, Seen...)(
    ref Value[string] converted, ref Value[] aliasTargets, ref Value[] aliasChain,
    auto ref Root root, Select!(is(Root == struct), ReflectedStructStorage!Root, Object) lifetimeOwner = null,
    bool includeMembers = true,
    TableStorage storage = null)
{
    static if (__traits(getAliasThis, Current).length)
    {
        enum aliasName = __traits(getAliasThis, Current)[0];
        enum rawExpression = expression ~ "." ~ aliasName;
        alias AliasMember = typeof(mixin(rawExpression));
        static if (isCallable!AliasMember && !isAggregateType!AliasMember)
        {
            enum nextExpression = rawExpression ~ "()";
            alias Next = Unqual!(ReturnType!AliasMember);
        }
        else
        {
            enum nextExpression = rawExpression;
            alias Next = Unqual!AliasMember;
        }
        // D rejects direct alias-this cycles, but this guard also handles
        // mutually recursive types and keeps reflection compilation bounded.
        static if (staticIndexOf!(Next, Seen) < 0 && !hasNoBindOverload!(Current, aliasName))
        {
            // Keep the actual alias-this value available to host conversions.
            // Reflected members alone are insufficient when an outer method
            // shadows a field of the aliased aggregate.
            enum actualExpression = "actualRoot" ~ nextExpression[4 .. $];
            enum getterName = Root.stringof ~ ".alias this -> " ~ Next.stringof;
            static if (is(Root == struct))
            {
                // Share only the declaration. Each getter keeps its own receiver.
                static ReflectedCallable declaration;
                if (declaration is null)
                    declaration = new ReflectedCallable(getterName, 0, null, receiverInvoker:
                        (const(Object) instance, Value[] args, CallSite caller) {
                            auto owner = cast(ReflectedStructStorage!Root) instance;
                            auto ref actualRoot = owner.value;
                            return convertToValue(mixin(actualExpression));
                        });
                // Eager reflection binds now. Layout reflection collects only
                // declarations, including the nested hops in the same order.
                CallableValue callable = declaration;
                if (includeMembers) callable = new ClassReceiverCallable(declaration, lifetimeOwner);
            }
            else
            {
                auto receiver = root;
                auto callable = new ReflectedCallable(getterName, 0, (Value[] args) {
                    auto actualRoot = receiver;
                    return convertToValue(mixin(actualExpression));
                }, lifetimeOwner);
            }
            // Limit this to numeric snapshots without observable copy or alias operations.
            static if (is(Current == Root) && is(Root == struct) && is(Next == struct)
                && is(typeof(mixin(nextExpression)) == Next))
            {
                static if (!is(numericSnapshotType!(Next, true) == void) && reusableHostSnapshot!Next)
                {
                    if (storage !is null)
                    {
                        if (storage.reflected.layout.evaluateExactAlias is null)
                            storage.reflected.layout.evaluateExactAlias = function bool(Object owner, TypeInfo expected, void* destination) {
                                // A numeric overload check can consume a direct field alias as a scalar.
                                static if (__traits(getAliasThis, Next).length
                                    && !hasNoBindOverload!(Next, __traits(getAliasThis, Next)[0]))
                                    bool scalar = destination !is null && expected is typeid(Value);
                                else
                                    enum scalar = false;
                                if (!scalar && expected !is typeid(Next)) return false;
                                auto nativeStorage = cast(ReflectedStructStorage!Root) owner;
                                if (nativeStorage is null) return false;
                                auto ref actualRoot = nativeStorage.value;
                                // Evaluate the getter once for each score or conversion, including its side effects.
                                auto observed = mixin(actualExpression);
                                static if (__traits(getAliasThis, Next).length)
                                    if (scalar)
                                    {
                                        *cast(Value*) destination = Value.from(__traits(getMember, observed, __traits(getAliasThis, Next)[0]));
                                        return true;
                                    }
                                if (destination !is null) *cast(Next*) destination = observed;
                                return true;
                            };
                    }
                }
            }
            Value aliasTarget = Value.fromFunction(callable);
            aliasTargets ~= aliasTarget;

            void appendAliasType(string name)
            {
                foreach (entry; aliasChain)
                    if (entry.toHostString() == name)
                        return;
                aliasChain ~= Value.from(name);
            }
            appendAliasType(Next.stringof);
            static if (is(Next == class))
                static foreach (Base; BaseClassesTuple!Next)
                    appendAliasType(Base.stringof);

            static if (isAggregateType!Next)
            {
            if (includeMembers)
            {
            static foreach (memberName; __traits(allMembers, Next))
            {{
                static if (memberName != "this" && memberName != "__ctor"
                    && memberName != "Monitor" && memberName != "factory")
                {
                    static if (__traits(compiles, __traits(getOverloads, Next, memberName)))
                    {
                        ReflectedCallable[] overloads;
                        static foreach (overload; __traits(getOverloads, Next, memberName))
                        {{
                            static if (__traits(compiles, makeLazyAliasCallable!(overload,
                                Root, nextExpression)(Root.stringof ~ "." ~ memberName,
                                    root, lifetimeOwner)))
                                overloads ~= makeLazyAliasCallable!(overload, Root,
                                    nextExpression)(Root.stringof ~ "." ~ memberName,
                                        root, lifetimeOwner);
                        }}
                        if (memberName !in converted && overloads.length == 1)
                            converted[memberName] = Value.fromFunction(overloads[0]);
                        else if (memberName !in converted && overloads.length > 1)
                            converted[memberName] = Value.fromFunction(
                                OverloadedReflectedCallable.generated(Root.stringof ~ "." ~ memberName,
                                    overloads));
                    }
                }
            }}
            static foreach (operatorSymbol; ["+", "-", "*", "/", "%", "~", "&", "|", "^", "<<", ">>"])
            {{
                static foreach (methodName; ["opBinary", "opBinaryRight"])
                {{
                    auto slot = methodName ~ operatorSymbol;
                    if (slot !in converted)
                    {
                        static if (!hasNoBindOverload!(Next, methodName) && (__traits(compiles, mixin("&" ~ nextExpression ~ "."
                            ~ methodName ~ "!(\"" ~ operatorSymbol ~ "\")"))
                            || __traits(compiles, mixin(nextExpression ~ "." ~ methodName
                                ~ "!(\"" ~ operatorSymbol ~ "\", long)(long.init)"))))
                            converted[slot] = Value.fromFunction(makeLazyAliasBinary!(Root, Next,
                                nextExpression, methodName, operatorSymbol)(slot, root, lifetimeOwner));
                    }
                }}
            }}
            if ("__eq" !in converted)
            {
                static if (__traits(compiles, makeLazyAliasEquality!(Root, Next,
                    nextExpression)(Root.stringof ~ ".opEquals", root, lifetimeOwner)))
                    converted["__eq"] = Value.fromFunction(makeLazyAliasEquality!(Root, Next,
                        nextExpression)(Root.stringof ~ ".opEquals", root, lifetimeOwner));
            }
            }
            addAliasThisReflection!(Root, Next, nextExpression, Seen, Next)(converted,
                aliasTargets, aliasChain, root, lifetimeOwner, includeMembers);
            }
        }
    }
}

private template RequiredDefaultArity(alias declaration, size_t index = 0)
{
    static if (index == Parameters!declaration.length)
        enum RequiredDefaultArity = index;
    else static if (parameterHasDefault!(declaration, index))
        enum RequiredDefaultArity = index;
    else
        enum RequiredDefaultArity = RequiredDefaultArity!(declaration, index + 1);
}

private enum reflectedMinimumArity(alias declaration) =
    RequiredDefaultArity!declaration;

private bool hasLocationDefaults(alias declaration)()
{
    static foreach (index; 0 .. Parameters!declaration.length)
        static if (parameterLocationDefault!(declaration, index) != LocationDefault.none)
            return true;
    return false;
}

private void assignReflectedDefault(alias declaration, size_t index, T)(ref T target, CallSite caller)
{
    enum origin = parameterLocationDefault!(declaration, index);
    static if (origin != LocationDefault.none)
    {
        if (caller.line != 0)
        {
            static if (origin == LocationDefault.moduleName)
                target = caller.moduleName;
            else static if (origin == LocationDefault.sourceName)
                target = caller.sourceName;
            else static if (origin == LocationDefault.line)
                target = cast(T) caller.line;
            return;
        }
    }
    // 位置マクロを含む既存のCTFE可能な既定値の意味は保ちます。
    // 実行時の状態を読む式だけを、呼出時に取得します。
    static if (__traits(compiles, ParameterDefaults!declaration))
        target = ParameterDefaults!declaration[index];
    else
        target = evaluateParameterDefault!(declaration, index)();
}

private bool nativeReferenceMatches(C, size_t index, P)(const Value value)
{
    static if ((ParameterStorageClassTuple!C[index] & ParameterStorageClass.ref_) != 0)
    {
        static if (isFloatingPoint!P) return value.kind == ValueKind.floating;
        else static if (is(Unqual!P == bool)) return value.kind == ValueKind.boolean;
        else static if (isIntegral!P) return value.kind == ValueKind.integer;
    }
    return true;
}

private P convertNativeArgument(C, size_t index, P)(Value value)
{
    enforce(nativeReferenceMatches!(C,index,P)(value), "Native ref argument requires an exact numeric type");
    return convertFromValue!P(value);
}

private int nativeParameterScore(C, size_t index, P)(const Value value)
{
    return nativeReferenceMatches!(C,index,P)(value) ? conversionScore!P(value) : -1;
}

private bool[] nativeLazyMask(C)() {
    bool[] mask;
    mask.length = ParameterStorageClassTuple!C.length;
    static foreach(i, storage; ParameterStorageClassTuple!C)
        mask[i] = (storage & ParameterStorageClass.lazy_) != 0;
    return mask;
}
private string[] nativeParameterTypes(C)() {
    string[] types;
    types.length = Parameters!C.length;
    static foreach(i, P; Parameters!C) types[i] = hostTypeName!(P,true);
    return types;
}
private string nativeCallArguments(C)() {
    string[] arguments;
    static foreach(index,P;Parameters!C) {
        static if((ParameterStorageClassTuple!C[index] & ParameterStorageClass.lazy_)!=0)
            arguments ~= "convertFromValue!(MutableParams["~index.stringof~"])(forceArgument(args["~index.stringof~"]))";
        else arguments ~= "converted["~index.stringof~"]";
    }
    return arguments.join(",");
}

private T readNativeArgument(alias declaration,size_t index,T)(Value[] args,CallSite caller) {
    if(index<args.length)return convertFromValue!T(forceArgument(args[index]));
    static if(parameterHasDefault!(declaration,index)) {
        T value;
        assignReflectedDefault!(declaration,index)(value,caller);
        return value;
    } else throw new Exception("Missing required native lazy argument");
}
private string nativeDefaultCallArguments(C,alias declaration)() {
    string[] arguments;
    static foreach(index,P;Parameters!C) {
        static if((ParameterStorageClassTuple!C[index] & ParameterStorageClass.lazy_)!=0)
            arguments ~= "readNativeArgument!(declaration,"~index.stringof~",MutableParams["~index.stringof~"])(args,caller)";
        else arguments ~= "converted["~index.stringof~"]";
    }
    return arguments.join(",");
}
private Select!(immediate, Value, ReflectedCallable) makeReflectedCallableWithDefaults(alias declaration, bool immediate = false, C)(string debugName,
    auto ref C callable,
    Object lifetimeOwner = null,
    C function(const(Object)) receiverFactory = null, Value[] immediateArgs = null, CallSite site = CallSite.init)
    if (isCallable!C)
{
    alias Params = Parameters!C;
    alias MutableParams = staticMap!(Unqual, Params);
    enum isTypesafeVariadic = variadicFunctionStyle!C == Variadic.typesafe;
    enum fixedArity = isTypesafeVariadic ? Params.length - 1 : Params.length;
    static if(isTypesafeVariadic && Params.length && (ParameterStorageClassTuple!C[$-1] & ParameterStorageClass.lazy_)!=0)
        throw new Exception("Native lazy variadic parameters are not supported");
    enum minimum = isTypesafeVariadic ? fixedArity : reflectedMinimumArity!declaration;
    enum maximum = isTypesafeVariadic ? size_t.max : fixedArity;
    auto storedCallable = callable;
    Value dispatchResult(const(Object) receiver, Value[] args, CallSite caller, ArrayOutput* output) {
        if (args.length < minimum || args.length > maximum)
            throw new Exception(
            minimum == maximum
                ? format("Function '%s' expected %s arguments but got %s", debugName, minimum, args.length)
                : maximum == size_t.max
                    ? format("Function '%s' expected at least %s arguments but got %s", debugName, minimum, args.length)
                    : format("Function '%s' expected %s to %s arguments but got %s", debugName, minimum, maximum, args.length));

        auto actualCallable = receiverFactory is null ? storedCallable : receiverFactory(receiver);
        auto converted = Tuple!MutableParams();
        static foreach (index; 0 .. fixedArity)
        {{
            static if ((ParameterStorageClassTuple!C[index] & ParameterStorageClass.lazy_)!=0)
                {} // 既定式もDが引数を読む時点で評価します。
            else if (index < args.length)
                converted[index] = convertNativeArgument!(C,index,MutableParams[index])(args[index]);
            else static if (parameterHasDefault!(declaration, index))
            {
                // Inspect the declaration, since a bound delegate may have lost
                // its defaults. Metadata is determined during reflection.
                assignReflectedDefault!(declaration, index)(converted[index], caller);
            }
        }}
        static if (isTypesafeVariadic)
        {
            alias VariadicArray = MutableParams[$ - 1];
            alias Element = ForeachType!VariadicArray;
            foreach (arg; args[fixedArity .. $])
                converted[$ - 1] ~= convertFromValue!Element(arg);
        }

        static if (is(ReturnType!C == void))
        {
            mixin("actualCallable("~nativeDefaultCallArguments!(C,declaration)~");");
            return Value.nullValue();
        }
        else static if (scalarSequence!(ReturnType!C))
            return convertSequence(mixin("actualCallable("~nativeDefaultCallArguments!(C,declaration)~")"), output);
        else
            return convertToValue(mixin("actualCallable("~nativeDefaultCallArguments!(C,declaration)~")"));
    }
    Value receiverInvoker(const(Object) receiver, Value[] args, CallSite caller) {
        return dispatchResult(receiver, args, caller, null);
    }
    static if (immediate)
        return receiverInvoker(null, immediateArgs, site);
    else
    {
        auto result = (new ReflectedCallable(debugName, minimum, null, lifetimeOwner, (scope const(Value)[] args) {
            static if (isTypesafeVariadic)
            {
                if (args.length < fixedArity)
                    return -1;
            }
            else if (args.length < minimum || args.length > maximum)
            {
                return -1;
            }
            int score;
            static foreach (index; 0 .. fixedArity)
            {{
                if (index < args.length)
                {
                    auto parameterScore = nativeParameterScore!(C,index,MutableParams[index])(args[index]);
                    if (parameterScore < 0)
                        return -1;
                    score += parameterScore;
                }
            }}
            static if (isTypesafeVariadic)
            {
                alias Element = ForeachType!(MutableParams[$ - 1]);
                foreach (arg; args[fixedArity .. $])
                {
                    auto parameterScore = conversionScore!Element(arg);
                    if (parameterScore < 0)
                        return -1;
                    score += parameterScore;
                }
            }
            return score;
        }, maximum, isTypesafeVariadic, null, &receiverInvoker, nativeLazyMask!C, nativeParameterTypes!C, hostTypeName!(ReturnType!C))).returning!(ReturnType!C, C)();
        static if (scalarSequence!(ReturnType!C))
            if (receiverFactory is null)
            {
                result.entry = ReflectedCallable.Entry.output;
                result.arrayInvoker = (Value[] args, CallSite caller, ArrayOutput* output) =>
                    dispatchResult(null, args, caller, output);
            }
        return result;
    }
}

package(dua) ReflectedCallable makeReflectedCallable(C, bool unaryOperator = false)(
    string debugName, auto ref C callable, Object lifetimeOwner = null)
    if (isCallable!C)
{
    alias Params = Parameters!C;
    alias MutableParams = staticMap!(Unqual, Params);
    enum variadic = variadicFunctionStyle!C == Variadic.typesafe;
    enum fixedArity = variadic ? Params.length - 1 : Params.length;
    static Value dispatch(string debugName, ref C storedCallable, Value[] args, ArrayOutput* output = null)
    {
        // Unary operator calls carry the bound receiver in their first slot.
        static if (unaryOperator)
            args = args[1 .. $];
        enforce(variadic ? args.length >= fixedArity : args.length == fixedArity,
            format("Function '%s' expected %s%s arguments but got %s", debugName,
                variadic ? "at least " : "", fixedArity, args.length));
        auto converted = Tuple!MutableParams();
        static foreach (index; 0 .. fixedArity){{
            static if ((ParameterStorageClassTuple!C[index] & ParameterStorageClass.lazy_)==0)
                converted[index] = convertNativeArgument!(C,index,MutableParams[index])(args[index]);
        }}
        static if (variadic)
        {
            alias Element = ForeachType!(MutableParams[$ - 1]);
            foreach (arg; args[fixedArity .. $])
                converted[$ - 1] ~= convertFromValue!Element(arg);
        }
        static if (is(ReturnType!C == void))
        {
            mixin("storedCallable("~nativeCallArguments!C~");");
            return Value.nullValue();
        }
        else static if (scalarSequence!(ReturnType!C))
            return convertSequence(mixin("storedCallable("~nativeCallArguments!C~")"), output);
        else
            return convertToValue(mixin("storedCallable("~nativeCallArguments!C~")"));
    }
    auto storedCallable = callable;
    auto invoker = (Value[] args) {
        return dispatch(debugName, storedCallable, args);
    };
    static if (unaryOperator)
        return (new ReflectedCallable(debugName, 1, invoker, lifetimeOwner)).returning!(ReturnType!C, C)();
    else
    {
        auto result = (new ReflectedCallable(debugName, fixedArity, invoker, lifetimeOwner, (scope const(Value)[] args) {
            if (variadic ? args.length < fixedArity : args.length != fixedArity)
                return -1;
            int score;
            static foreach (index; 0 .. fixedArity)
            {{
                auto parameterScore = nativeParameterScore!(C,index,MutableParams[index])(args[index]);
                if (parameterScore < 0) return -1;
                score += parameterScore;
            }}
            static if (variadic)
            {
                alias Element = ForeachType!(MutableParams[$ - 1]);
                foreach (arg; args[fixedArity .. $])
                {
                    auto parameterScore = conversionScore!Element(arg);
                    if (parameterScore < 0) return -1;
                    score += parameterScore;
                }
            }
            return score;
        }, size_t.max, variadic, null, null, nativeLazyMask!C, nativeParameterTypes!C, hostTypeName!(ReturnType!C))).returning!(ReturnType!C, C)();
        static if (scalarSequence!(ReturnType!C))
        {
            result.entry = ReflectedCallable.Entry.output;
            result.arrayInvoker = (Value[] args, CallSite caller, ArrayOutput* output) =>
                dispatch(debugName, storedCallable, args, output);
        }
        return result;
    }
}

private Select!(immediate, Value, ReflectedCallable) makeBoundReflectedCallable(alias overload, bool immediate = false, T)(string debugName,
    auto ref T value, Object lifetimeOwner = null, Value[] args = null, CallSite caller = CallSite.init) if (!isNoBind!overload && isPublicBinding!overload)
{
    static if (__traits(isStaticFunction, overload))
    {
        // Static members have no receiver and yield function pointers, not
        // delegates. Keep the original declaration for default arguments.
        return makeStaticReflectedCallable!overload(debugName);
    }
    else
    {
        alias Function = typeof(overload);
        alias Delegate = typeof(&__traits(child, value, overload));
        Delegate callable = &__traits(child, value, overload);
        static if (immediate)
            return makeReflectedCallableWithDefaults!(overload, true)(debugName, callable, lifetimeOwner, null, args, caller);
        else
            return makeReflectedCallableWithDefaults!overload(debugName, callable, lifetimeOwner);
    }
}

private ReflectedCallable makeLazyAliasCallable(alias overload, Root, string expression)(
    string debugName, auto ref Root root, Object lifetimeOwner = null) if (!isNoBind!overload && isPublicBinding!overload)
{
    alias Function = typeof(overload);
    alias Params = Parameters!Function;
    enum minimum = reflectedMinimumArity!overload;
    static if (is(Root == struct))
        auto receiver = &root;
    else
        auto receiver = root;
    auto invoker = (Value[] args, CallSite caller) {
        static if (is(Root == struct))
            auto ref actualRoot = *receiver;
        else
            auto actualRoot = receiver;
        enum actualExpression = "actualRoot" ~ expression[4 .. $];
        // Resolve the live alias target, then invoke the selected declaration.
        // Calling its name with fewer arguments could select a hidden overload.
        // An alias getter can return a temporary struct. Invoke the method
        // while the auto-ref parameter is live: returning a bound delegate
        // would leave its receiver pointing into a completed call.
        static if (!__traits(isStaticFunction, overload))
            return makeBoundReflectedCallable!(overload, true)(debugName,
                mixin(actualExpression), lifetimeOwner, args, caller);
        else
        {
            auto bound = makeBoundReflectedCallable!overload(debugName,
                mixin(actualExpression), lifetimeOwner);
            return bound.invokeWithContext(args, caller);
        }
    };
    return (new ReflectedCallable(debugName, minimum, null, lifetimeOwner,
        (scope const(Value)[] args) {
            int score;
            static foreach (index, Param; Params)
            {{
                if (index < args.length)
                {
                    auto parameterScore = conversionScore!(Unqual!Param)(args[index]);
                    if (parameterScore < 0) return -1;
                    score += parameterScore;
                }
            }}
            return score;
        }, Params.length, false, invoker, null, nativeLazyMask!Function, nativeParameterTypes!Function, hostTypeName!(ReturnType!Function))).returning!(ReturnType!Function, Function)();
}

private ReflectedCallable makeLazyAliasBinary(Root, Target, string expression,
    string methodName, string operatorSymbol)(string debugName, auto ref Root root,
        Object lifetimeOwner = null) if (!hasNoBindOverload!(Target, methodName))
{
    static if (is(Root == struct))
        auto receiver = &root;
    else
        auto receiver = root;
    auto dispatch = new ReflectedCallable(debugName, 2, (Value[] args) {
        static if (is(Root == struct))
            auto ref actualRoot = *receiver;
        else
            auto actualRoot = receiver;
        enum actualExpression = "actualRoot" ~ expression[4 .. $];
        auto rhsValue = args[1];
        int bestScore = -1;
        // The selected operation runs here, so pass the receiver and RHS without a captured frame.
        Value function(typeof(receiver), ref Value) invocation;
        static if (__traits(compiles, mixin("&" ~ expression ~ "." ~ methodName
            ~ "!(\"" ~ operatorSymbol ~ "\")")))
        {
            alias Callable = typeof(mixin("&" ~ expression ~ "." ~ methodName
                ~ "!(\"" ~ operatorSymbol ~ "\")"));
            alias Rhs = Unqual!(Parameters!Callable[0]);
            auto score = conversionScore!Rhs(rhsValue);
            if (score >= 0)
            {
                bestScore = score;
                invocation = function(typeof(receiver) input, ref Value operand) {
                    static if (is(Root == struct))
                        auto ref actualRoot = *input;
                    else
                        auto actualRoot = input;
                    auto rhs = convertFromValue!Rhs(operand);
                    return convertToValue(mixin(actualExpression ~ "." ~ methodName
                        ~ "!(\"" ~ operatorSymbol ~ "\")(rhs)"));
                };
            }
        }
        void considerGeneric(R)()
        {
            static if (methodName == "opBinary")
                enum acceptsGeneric = __traits(compiles,
                    Target.init.opBinary!(operatorSymbol, R)(R.init));
            else
                enum acceptsGeneric = __traits(compiles,
                    Target.init.opBinaryRight!(operatorSymbol, R)(R.init));
            static if (acceptsGeneric)
            {
                auto genericScore = conversionScore!R(rhsValue);
                if (genericScore > bestScore)
                {
                    bestScore = genericScore;
                    invocation = function(typeof(receiver) input, ref Value operand) {
                        static if (is(Root == struct))
                            auto ref actualRoot = *input;
                        else
                            auto actualRoot = input;
                        auto rhs = convertFromValue!R(operand);
                        auto ref target = mixin(actualExpression);
                        static if (methodName == "opBinary")
                            return convertToValue(target.opBinary!(operatorSymbol, R)(rhs));
                        else
                            return convertToValue(target.opBinaryRight!(operatorSymbol, R)(rhs));
                    };
                }
            }
        }
        static if (__traits(compiles, mixin("&" ~ expression ~ "." ~ methodName
            ~ "!(\"" ~ operatorSymbol ~ "\")")))
        {
            static if (variadicFunctionStyle!(typeof(mixin("&" ~ expression ~ "."
                    ~ methodName ~ "!(\"" ~ operatorSymbol ~ "\")"))) == Variadic.no)
            {
                considerGeneric!long();
                considerGeneric!double();
            }
        }
        else
        {
            considerGeneric!long();
            considerGeneric!double();
        }
        enforce(invocation !is null,
            format("Operator '%s' has no overload matching RHS kind %s",
                operatorSymbol, rhsValue.kind));
        return invocation(receiver, rhsValue);
    }, lifetimeOwner);
    dispatch.borrowsArguments = true;
    return dispatch;
}

private ReflectedCallable makeLazyAliasEquality(Root, Target, string expression)(
    string debugName, auto ref Root root, Object lifetimeOwner = null)
    if (!hasNoBindOverload!(Target, "opEquals"))
{
    static if (is(Root == struct))
        auto receiver = &root;
    else
        auto receiver = root;
    auto callable = mixin("&" ~ expression ~ ".opEquals");
    alias Rhs = Unqual!(Parameters!(typeof(callable))[0]);
    auto dispatch = new ReflectedCallable(debugName, 2, (Value[] args) {
        static if (is(Root == struct))
            auto ref actualRoot = *receiver;
        else
            auto actualRoot = receiver;
        enum actualExpression = "actualRoot" ~ expression[4 .. $];
        auto rhs = convertFromValue!Rhs(args[1]);
        return convertToValue(mixin(actualExpression ~ ".opEquals(rhs)"));
    }, lifetimeOwner);
    dispatch.borrowsArguments = true;
    return dispatch;
}

ReflectedCallable makeStaticReflectedCallable(alias overload)(string debugName) if (!isNoBind!overload)
{
    auto callable = &overload;
    return makeReflectedCallableWithDefaults!overload(debugName, callable);
}

ReflectedCallable makeAliasReflectedCallable(alias callable)(string debugName) if (!isNoBind!callable)
{
    auto storedCallable = callable;
    return makeReflectedCallableWithDefaults!callable(debugName, storedCallable);
}

ReflectedCallable makeReflectedConstructor(alias constructor, T)(string debugName)
    if (!hasNoBindOverload!(T, "__ctor"))
{
    alias Params = Parameters!constructor;
    alias MutableParams = staticMap!(Unqual, Params);
    enum minimum = reflectedMinimumArity!constructor;
    auto invoker = (Value[] args, CallSite caller) {
        if (args.length < minimum || args.length > Params.length)
            throw new Exception(format("Constructor '%s' expected %s to %s arguments but got %s",
                debugName, minimum, Params.length, args.length));
        auto converted = Tuple!MutableParams();
        static foreach (index, Param; Params)
        {{
            if (index < args.length)
                converted[index] = convertFromValue!(Unqual!Param)(args[index]);
        }}
        static if (hasLocationDefaults!constructor())
        {
            if (caller.line != 0)
            {
                static foreach (index; 0 .. Params.length)
                {{
                    static if (parameterHasDefault!(constructor, index))
                        if (index >= args.length)
                            assignReflectedDefault!(constructor, index)(converted[index], caller);
                }}
                static if (is(T == class))
                    return Value.reflect(new T(converted.expand));
                else
                    return Value.reflect(T(converted.expand));
            }
        }
        static if (is(T == class))
        {
            static foreach (count; minimum .. Params.length + 1){{
                if (args.length == count)
                    return Value.reflect(new T(converted[0 .. count]));
            }}
        }
        else
        {
            static foreach (count; minimum .. Params.length + 1){{
                if (args.length == count)
                    return Value.reflect(T(converted[0 .. count]));
            }}
        }
        assert(0);
    };
    return (new ReflectedCallable(debugName, minimum, null, null,
        null, Params.length, false, invoker)).returning!T();
}

// Use the same acceptance rule for the registration probe and actual binding.
// Checking only whether the dispatcher compiles accepts an empty candidate list.
private template isBoundBinaryCandidate(T, alias declaration)
{
    enum isBoundBinaryCandidate = !isNoBind!declaration && __traits(compiles, {
        auto callable = &__traits(child, *cast(T*) null, declaration);
        static assert(Parameters!(typeof(callable)).length == 1);
        auto bound = makeReflectedCallable("operator", callable);
    });
}

private template hasBoundBinaryCandidates(T, string methodName, string operatorSymbol)
{
    enum hasBoundBinaryCandidates = () {
        bool found;
        static foreach (overload; __traits(getOverloads, T, methodName, true))
        {{
            static if (__traits(compiles, &__traits(child, *cast(T*) null, overload!operatorSymbol)))
                static if (isBoundBinaryCandidate!(T, overload!operatorSymbol)) found = true;
            static foreach (R; AliasSeq!(long, double))
            {{
                static if (__traits(compiles, &__traits(child, *cast(T*) null, overload!(operatorSymbol, R))))
                    static if (isBoundBinaryCandidate!(T, overload!(operatorSymbol, R))) found = true;
            }}
        }}
        return found;
    }();
}

private ReflectedCallable makeBoundBinaryOperator(T, string methodName, string operatorSymbol)(
    string debugName, auto ref T value, Object lifetimeOwner = null)
    if (hasBoundBinaryCandidates!(T, methodName, operatorSymbol))
{
    ReflectedCallable[] candidates;

    void registerCandidate(alias declaration)()
    {
        static if (isBoundBinaryCandidate!(T, declaration))
        {
            auto callable = &__traits(child, value, declaration);
            candidates ~= makeReflectedCallable(debugName, callable, lifetimeOwner);
        }
    }

    // Instantiate each declaration separately: taking the address of the
    // overload set only exposes one concrete RHS (or fails when ambiguous).
    alias overloads = __traits(getOverloads, T, methodName, true);
    static foreach (overload; overloads)
    {{
        static if (__traits(compiles, &__traits(child, value, overload!operatorSymbol)))
            registerCandidate!(overload!operatorSymbol)();
    }}

    // Keep concrete candidates first so they win ties with numeric template
    // instances. Generic-only operators must also register their candidates.
    static foreach (overload; overloads)
    {{
        static foreach (R; AliasSeq!(long, double))
        {{
            static if (__traits(compiles,
                &__traits(child, value, overload!(operatorSymbol, R))))
                registerCandidate!(overload!(operatorSymbol, R))();
        }}
    }}

    auto dispatch = new ReflectedCallable(debugName, 2, (Value[] args) {
        auto rhsArgs = args[1 .. $];
        int bestScore = -1;
        ReflectedCallable match;
        foreach (candidate; candidates)
        {
            auto score = candidate.matchArguments(rhsArgs);
            if (score > bestScore)
            {
                bestScore = score;
                match = candidate;
            }
        }
        enforce(match !is null,
            format("Operator '%s' has no overload matching RHS kind %s",
                operatorSymbol, args[1].kind));
        return match.invoke(rhsArgs);
    }, lifetimeOwner);
    return forwarding(dispatch, candidates);
}

private ReflectedCallable makeBoundUnaryOperator(T, string operatorSymbol)(
    string debugName, auto ref T value, Object lifetimeOwner = null)
    if (!hasNoBindOverload!(T, "opUnary"))
{
    auto callable = mixin("&value.opUnary!(\"" ~ operatorSymbol ~ "\")");
    return makeReflectedCallable!(typeof(callable), true)(debugName, callable, lifetimeOwner);
}

private ReflectedCallable makeBoundEqualityOperator(T)(string debugName, auto ref T value,
    Object lifetimeOwner = null) if (!hasNoBindOverload!(T, "opEquals"))
{
    // テンプレートが併存すると &value.opEquals だけでは型を推論できない。
    alias concrete = __traits(getOverloads, T, "opEquals");
    static if (concrete.length == 1 && __traits(getOverloads, T, "opEquals", true).length > 1
        && isPublicBinding!(concrete[0]))
        bool delegate(Parameters!(concrete[0])) callable = &__traits(child, value, concrete[0]);
    else
        auto callable = &value.opEquals;
    auto bound = makeReflectedCallable(debugName, callable, lifetimeOwner);
    auto dispatch = new ReflectedCallable(debugName, 2, (Value[] args) {
        return bound.invoke(args[1 .. $]);
    });
    return forwarding(dispatch, bound);
}

private struct LayoutAliasTargetFixture
{
    int value;
    int read(int extra = 2) { return value + extra; }
    string read(string suffix) { return convTo!string(value) ~ suffix; }
    void write(int next) { value = next; }
    int opBinary(string op)(int rhs) if (op == "+") { return value + rhs; }
    bool opEquals(const LayoutAliasTargetFixture other) const { return value == other.value; }
    @NoBind int hidden() { return -1; }
}

private struct LayoutAliasProxyFixture
{
    LayoutAliasTargetFixture target;
    int* reads;
    ref LayoutAliasTargetFixture raw() { ++*reads; return target; }
    alias raw this;
    int own() { return 100; }
}

private struct LayoutAliasUnaryFixture
{
    int value;
    int opUnary(string op)() if (op == "-" || op == "!") { return value; }
}
private struct LayoutAliasUnaryProxyFixture
{
    LayoutAliasUnaryFixture target;
    int* reads;
    ref LayoutAliasUnaryFixture raw() { ++*reads; return target; }
    alias raw this;
}
private class LayoutAliasClassFixture
{
    override bool opEquals(Object other) { return this is other; }
}
private struct LayoutAliasClassProxyFixture
{
    LayoutAliasClassFixture target;
    int* reads;
    LayoutAliasClassFixture raw() { ++*reads; return target; }
    alias raw this;
}
private struct LayoutAliasDisabledFixture
{
    LayoutAliasTargetFixture target;
    @disable this();
    this(int value) { target.value = value; }
    alias target this;
}
private int layoutDestructs;
private struct LayoutAliasDestructFixture
{
    LayoutAliasTargetFixture target;
    alias target this;
    @NoBind ref LayoutAliasDestructFixture opAssign(LayoutAliasDestructFixture other) { target = other.target; return this; }
    ~this() { ++layoutDestructs; }
}

unittest
{
    int[] unaryReads, classReads, destructs;
    foreach (eager; [true, false])
    {
        int count;
        auto unary = LayoutAliasUnaryProxyFixture(LayoutAliasUnaryFixture(3), &count);
        auto reflected = eager ? Value.reflectEager(unary) : Value.reflect(unary);
        unaryReads ~= count;
        assert(reflected.tableValue["opUnary-"].invoke([reflected]).toInt() == 3);
        assert(count == unaryReads[$-1]); // 取得済みdelegateはgetterを再評価しません。
        count = 0;
        auto object = LayoutAliasClassProxyFixture(new LayoutAliasClassFixture, &count);
        auto aliasClass = eager ? Value.reflectEager(object) : Value.reflect(object);
        classReads ~= count;
        auto keys = aliasClass.tableValue.byKey.array;
        assert(count == classReads[$-1]);
        auto source = LayoutAliasDestructFixture(LayoutAliasTargetFixture(4));
        layoutDestructs = 0;
        auto withDestructor = eager ? Value.reflectEager(source) : Value.reflect(source);
        destructs ~= layoutDestructs;
        assert(withDestructor.to!LayoutAliasDestructFixture().target.value == 4);
    }
    assert(unaryReads == [2, 2]);
    assert(classReads == [1, 1]);
    assert(destructs[0] == destructs[1]);
    auto disabled = Value.reflect(LayoutAliasDisabledFixture(7));
    assert(disabled.tableValue["read"].invoke([]).toInt() == 9);
}

private struct LayoutAliasMutatingMiddleFixture
{
    LayoutAliasTargetFixture target;
    int* calls;
    ref LayoutAliasTargetFixture raw() { ++*calls; ++target.value; return target; }
    alias raw this;
}
private struct LayoutAliasMutatingOuterFixture
{
    LayoutAliasMutatingMiddleFixture middle;
    int* calls;
    ref LayoutAliasMutatingMiddleFixture raw() { *calls += 10; middle.target.value += 10; return middle; }
    alias raw this;
}
unittest
{
    int[][] traces;
    foreach (eager; [true, false])
    {
        int calls;
        auto source = LayoutAliasMutatingOuterFixture(
            LayoutAliasMutatingMiddleFixture(LayoutAliasTargetFixture(1), &calls), &calls);
        auto value = eager ? Value.reflectEager(source) : Value.reflect(source);
        int[] trace = [calls, value.to!LayoutAliasMutatingOuterFixture().middle.target.value];
        auto copy = eager ? Value.reflectEager((cast(ReflectedStructStorage!LayoutAliasMutatingOuterFixture)
            value.tableStorage.nativeOwner).value) : value.valueCopy();
        trace ~= calls;
        trace ~= copy.to!LayoutAliasMutatingOuterFixture().middle.target.value;
        auto method = value.tableValue["read"];
        trace ~= calls;
        trace ~= cast(int) method.invoke([]).toInt();
        trace ~= calls;
        traces ~= trace;
    }
    assert(traces[0] == traces[1], format("nested eager %s layout %s", traces[0], traces[1]));
}

unittest
{
    // 元のeager経路と、公開table・copy・aliasの評価順を比較します。
    import core.memory : GC;
    string[] descriptions;
    int[][] traces;
    foreach (eager; [true, false])
    {
        int reads;
        auto source = LayoutAliasProxyFixture(LayoutAliasTargetFixture(3), &reads);
        auto value = eager ? Value.reflectEager(source) : Value.reflect(source);
        int[] trace = [reads];
        auto copy = eager ? Value.reflectEager((cast(ReflectedStructStorage!LayoutAliasProxyFixture)
            value.tableStorage.nativeOwner).value) : value.valueCopy(); trace ~= reads;
        auto method = value.tableValue["read"]; trace ~= reads;
        descriptions ~= value.tableValue.byKey.array.join(",");
        assert("hidden" !in value.tableValue);
        assert(method.functionValue.invoke([]).toInt() == 5); trace ~= reads;
        assert(method.functionValue.invoke([Value.from("!")]).toHostString() == "3!"); trace ~= reads;
        value.propertySetter("target").functionValue.invoke([Value.reflect(LayoutAliasTargetFixture(9))]);
        assert(method.functionValue.invoke([]).toInt() == 11); trace ~= reads;
        trace ~= copy.to!LayoutAliasTargetFixture().value; trace ~= reads;
        trace ~= value.to!LayoutAliasTargetFixture().value; trace ~= reads;
        value = Value.nullValue(); GC.collect();
        assert(method.functionValue.invoke([Value.from(4)]).toInt() == 13); trace ~= reads;
        traces ~= trace;
    }
    assert(descriptions[0] == descriptions[1]);
    assert(traces[0] == traces[1], format("eager %s layout %s", traces[0], traces[1]));
}

// 既存のクラス・alias thisコンテナと、消費を共有するinput-only rangeは反映のまま残す。
// isInfiniteがfalseでも停止は証明できないため、有限性はホストの契約とする。
template isMaterializedHostRange(T)
{
    static if (is(T == struct) && !isSomeString!T
        && !isDynamicArray!T && !isStaticArray!T && !isAssociativeArray!T)
        enum isMaterializedHostRange = __traits(getAliasThis, T).length == 0
            && isForwardRange!T && !isInfinite!T
            && !hasNoBindOverload!(T,"empty") && !hasNoBindOverload!(T,"front")
            && !hasNoBindOverload!(T,"popFront") && !hasNoBindOverload!(T,"save")
            && !hasNoBindOverload!(T,"length");
    else enum isMaterializedHostRange = false;
}

// hasLengthだけではlength自身の走査・副作用を除外できない。
// iotaの算術lengthと、ホストが明示した契約だけを事前確保に使う。
package(dua) template hasNonTraversingHostLength(T)
{
    enum hasNonTraversingHostLength = hasLength!T
        && (fullyQualifiedName!T == "std.range.iota.Result" || hasUDA!(T, NonTraversingLength));
}

private string hostTypeName(T, bool input = false)()
{
    static if (is(T == Value)) return "any";
    else static if (isSomeString!T) return "string";
    else static if (isAssociativeArray!T)
    {
        enum name = hostTypeName!(ValueType!T, input) ~ "[" ~ hostTypeName!(KeyType!T, input) ~ "]";
        return name;
    }
    else static if (isDynamicArray!T || isStaticArray!T || (!input && isMaterializedHostRange!T))
    {
        enum name = hostTypeName!(ForeachType!T, input) ~ "[]";
        return name;
    }
    else return Unqual!T.stringof;
}

/// Stable type spelling for generated host completion catalogs.
string hostCompletionName(T)() { return hostTypeName!T; }
// 明示的な型公開は、返り値を配列化しても元の型名を保持する。
string hostReflectedTypeName(T)() { return hostTypeName!(T, true); }

/// Declaration inspection only: defaults are marked, never evaluated.
auto hostCompletionSignature(alias declaration)()
{
    import std.json : JSONValue;
    import std.traits : ParameterIdentifierTuple;
    JSONValue[] parameters;
    static foreach (index, P; Parameters!declaration)
    {{
        enum name = ParameterIdentifierTuple!declaration[index];
        parameters ~= JSONValue([
            "name": JSONValue(name.length ? name : "arg" ~ index.stringof),
            "type": JSONValue(hostTypeName!(P, true)),
            "lazy": JSONValue((ParameterStorageClassTuple!declaration[index] & ParameterStorageClass.lazy_)!=0),
            "optional": JSONValue(parameterHasDefault!(declaration, index)),
            "variadic": JSONValue(variadicFunctionStyle!declaration == Variadic.typesafe
                && index + 1 == Parameters!declaration.length)]);
    }}
    return JSONValue(["parameters": JSONValue(parameters),
        "returnType": JSONValue(hostTypeName!(ReturnType!declaration))]);
}

/// Uses the same callable/field conversion probes as reflection, without a receiver.
auto describeHostCompletionType(T)()
{
    import std.json : JSONValue;
    JSONValue[string] members;
    static foreach (name; __traits(allMembers, T))
    {{
        static if (name != "this" && name != "__ctor" && name != "Monitor" && name != "factory"
            && name.length && name[0] != '_'
            && __traits(compiles, __traits(getOverloads, T, name)))
        {
            JSONValue[] signatures;
            bool isStatic;
            static foreach (overload; __traits(getOverloads, T, name))
            {{
                // Visibility is checked before probing unsupported native types.
                static if ((__traits(getVisibility, overload) == "public"
                    || __traits(getVisibility, overload) == "export")
                    && __traits(compiles, makeBoundReflectedCallable!overload(name, *cast(T*) null)))
                {
                    signatures ~= hostCompletionSignature!overload();
                    isStatic = __traits(isStaticFunction, overload);
                }
            }}
            if (signatures.length)
            {
                auto entry = JSONValue(["kind": JSONValue("method"),
                    "signatures": JSONValue(signatures), "static": JSONValue(isStatic)]);
                foreach (signature; signatures)
                    if (!signature["parameters"].array.length)
                        entry["type"] = signature["returnType"];
                members[name] = entry;
            }
        }
    }}
    static foreach (name; FieldNameTuple!T)
    {{
        static if (name.length && name[0] != '_' && isBindableField!(T, name)
            && __traits(compiles, mixin("(*cast(T*) null)." ~ name))
            && __traits(compiles, convertToValue(mixin("(*cast(T*) null)." ~ name))))
        {
            alias Field = typeof(mixin("(*cast(T*) null)." ~ name));
            members[name] = JSONValue(["kind": JSONValue("property"),
                "type": JSONValue(hostTypeName!Field),
                "readonly": JSONValue(!__traits(compiles,
                    mixin("(*cast(T*) null)." ~ name) = mixin("(*cast(T*) null)." ~ name)))]);
        }
    }}
    static foreach (name; __traits(allMembers, T))
    {{
        static if (name.length && name[0] != '_' && !hasNoBindOverload!(T, name)
            && __traits(compiles, __traits(getVisibility, __traits(getMember, T, name)))
            && (__traits(getVisibility, __traits(getMember, T, name)) == "public"
                || __traits(getVisibility, __traits(getMember, T, name)) == "export"))
        {
            static if (is(__traits(getMember, T, name) == enum))
            {
                alias E = __traits(getMember, T, name);
                JSONValue[string] entries;
                static foreach (key; __traits(allMembers, E))
                    entries[key] = JSONValue(["kind": JSONValue("property"),
                        "type": JSONValue(hostTypeName!E), "static": JSONValue(true)]);
                members[name] = JSONValue(["kind": JSONValue("module"),
                    "members": JSONValue(entries), "static": JSONValue(true)]);
            }
            else static if (__traits(compiles, typeof(__traits(getMember, T, name)))
                && !isCallable!(typeof(__traits(getMember, T, name)))
                && __traits(compiles, Value.fromAuto(__traits(getMember, T, name))))
            {
                members[name] = JSONValue(["kind": JSONValue("property"),
                    "type": JSONValue(hostTypeName!(typeof(__traits(getMember, T, name)))),
                    "static": JSONValue(true)]);
            }
        }
    }}
    JSONValue[] constructors;
    static if (__traits(compiles, __traits(getOverloads, T, "__ctor")))
        static foreach (ctor; __traits(getOverloads, T, "__ctor"))
        {{
            static if (__traits(compiles, makeReflectedConstructor!(ctor, T)("new")))
            {
                auto signature = hostCompletionSignature!ctor();
                signature["returnType"] = JSONValue(hostReflectedTypeName!T);
                constructors ~= signature;
            }
        }}
    // 値型をnull許容と誤認しないよう、生成元の宣言種別を診断にも渡します。
    enum aggregateKind = is(T == class) ? "class" : is(T == struct) ? "struct"
        : is(T == union) ? "union" : "aggregate";
    return JSONValue(["kind": JSONValue(aggregateKind),
        "members": JSONValue(members), "constructors": JSONValue(constructors)]);
}

private Value convertToTypedValue(T)(auto ref T value)
{
    static if (isAssociativeArray!T) return Value.fromAssociativeArray(value);
    else static if ((isDynamicArray!T || isStaticArray!T) && !isSomeString!T)
    {
        Value[] elements;
        elements.length = value.length;
        foreach (index, element; value) elements[index] = convertToTypedValue(element);
        return Value.fromHostArray!(ForeachType!T)(elements);
    }
    else
    {
        static if (is(Unqual!T == ulong))
            enforce(value <= long.max, "Dua integers cannot represent ulong values above long.max");
        return convertToValue(value);
    }
}

private bool associativeKeyTypeMatches(T)(string name)
{
    if (name == "any" || name == hostTypeName!T) return true;
    static if (isIntegral!T || isFloatingPoint!T)
    {
        foreach (integerType; ["byte", "ubyte", "short", "ushort", "int", "uint", "long", "ulong"])
            if (name == integerType) return true;
        static if (isFloatingPoint!T)
            return name == "float" || name == "double" || name == "real";
    }
    return false;
}

private template scalarSequence(T)
{
    static if (((isDynamicArray!T || isStaticArray!T) && !isSomeString!T) || isMaterializedHostRange!T)
    {
        import std.range.primitives : ElementType;
        alias Item = Unqual!(ElementType!T);
        enum scalarSequence = !is(Item == enum) && (isIntegral!Item || isFloatingPoint!Item
            || is(Item == bool) || is(ElementType!T == string));
    }
    else enum scalarSequence = false;
}

// Only a generated D-to-Dua conversion can transfer ownership. A host that
// returns Value can retain its writable slice and must never take this path.
private Value convertSequence(T)(auto ref T value, ArrayOutput* output)
{
    import std.range.primitives : ElementType;
    alias Element = ElementType!T;
    static if (is(Element == string)) alias Scalar = string;
    else static if (is(Unqual!Element == bool)) alias Scalar = bool;
    else static if (isFloatingPoint!Element) alias Scalar = double;
    else alias Scalar = long;
    if (output is null) return convertToValue(value);
    output.owned = true;
    enum kind = is(Scalar == bool) ? ValueKind.boolean : is(Scalar == string) ? ValueKind.string_
        : is(Scalar == double) ? ValueKind.floating : ValueKind.integer;
    if (ScalarData.elementKind(output.target) != kind) return convertToValue(value);
    Scalar[] data;
    static if (isMaterializedHostRange!T)
    {
        auto cursor = value.save;
        static if (hasNonTraversingHostLength!(typeof(cursor)))
        {
            data.length = cursor.length;
            size_t index;
            while (!cursor.empty)
            {
                enforce(index < data.length, "Host range yielded more elements than its length");
                data[index++] = cast(Scalar) cursor.front;
                cursor.popFront();
            }
            enforce(index == data.length, "Host range yielded fewer elements than its length");
        }
        else while (!cursor.empty)
        {
            data ~= cast(Scalar) cursor.front;
            cursor.popFront();
        }
    }
    else
    {
        data.length = value.length;
        foreach (i, item; value) data[i] = cast(Scalar) item;
    }
    output.data.kind = kind;
    static if (is(Scalar == string)) output.data.strings = data;
    else static if (is(Scalar == bool)) output.data.flags = data;
    else static if (is(Scalar == double)) output.data.reals = data;
    else output.data.integers = data;
    return Value.fromOwnedArray(null);
}

private Value convertToValue(T)(auto ref T value)
{
    version(DuaValueProfile) auto profiling=beginValueProfile("toValue:"~T.stringof);
    version(DuaValueProfile) scope(exit)if(profiling)endValueProfile();
    static if (is(T == Value))
    {
        return value;
    }
    else static if (is(T == enum))
    {
        alias BaseType = OriginalType!T;
        BaseType baseValue = cast(BaseType) value;
        return convertToValue(baseValue);
    }
    else static if (isSomeString!T)
    {
        return Value.from(convTo!string(value));
    }
    else static if (is(Unqual!T == bool))
    {
        return Value.from(value);
    }
    else static if (isIntegral!T)
    {
        return Value.from(cast(long) value);
    }
    else static if (isFloatingPoint!T)
    {
        return Value.from(cast(double) value);
    }
    else static if ((isDynamicArray!T || isStaticArray!T) && !isSomeString!T)
    {
        return Value.from(value);
    }
    else static if (isAssociativeArray!T)
    {
        return Value.from(value);
    }
    else static if (isMaterializedHostRange!T)
    {
        // saveは列挙位置だけを分離する。事前の件数走査と中間のD配列は作らない。
        auto cursor = value.save;
        // typeof(cursor.front) can denote a function when the host uses
        // a zero-argument method instead of an @property.
        import std.range.primitives : ElementType;
        alias Item = Unqual!(ElementType!(typeof(cursor)));
        Value[] converted;
        static if (hasNonTraversingHostLength!(typeof(cursor)))
        {
            converted.length = cursor.length;
            size_t index;
            while (!cursor.empty)
            {
                enforce(index < converted.length, "Host range yielded more elements than its length");
                converted[index++] = convertToValue(cursor.front);
                cursor.popFront();
            }
            enforce(index == converted.length, "Host range yielded fewer elements than its length");
        }
        else static if (!is(Item == enum)
            && (isIntegral!Item || is(Item == bool) || is(Item == double) || is(Item == float)))
        {
            // Consume front once, without a second traversal or an unbounded
            // staging allocation. The first exact block skips the small growth
            // steps; long ranges continue to benefit from in-place extension.
            Item[32] first = void;
            size_t count;
            while (count < first.length && !cursor.empty)
            {
                first[count++] = cursor.front;
                cursor.popFront();
            }
            converted.length = count;
            foreach (i; 0 .. count) converted[i] = convertToValue(first[i]);
            if (count == first.length)
                while (!cursor.empty)
                {
                    converted ~= convertToValue(cursor.front);
                    cursor.popFront();
                }
        }
        else
        {
            while (!cursor.empty)
            {
                converted ~= convertToValue(cursor.front);
                cursor.popFront();
            }
        }
        return Value.fromHostArray!(ForeachType!T, Item)(converted);
    }
    else static if (isAggregateType!T)
    {
        return Value.reflect(value);
    }
    else
    {
        return Value.native(value);
    }
}

// Both overload matching and conversion use the same checked D cast. A const
// Value is only a const handle, but qualifiers of the original D object must
// still be respected when recovering its reference.
private T reflectedClass(T)(const(Value) value) if (is(T == class))
{
    // Reflection stores an unshared object; a cast must not invent sharing.
    static if (!is(T : const(Object))) return null;
    if (value.kind != ValueKind.table || value.tableStorage is null
        || value.nativeClass.instance is null)
        return null;
    static if (is(T : Object))
        if (!value.nativeClass.isMutable) return null;
    static if (is(T : immutable(Object)))
        if (!value.nativeClass.isImmutable) return null;
    return cast(T) value.nativeClass.instance;
}

/// Returns a non-negative overload ranking when a Value can be converted to T.
/// Exact Dua representations outrank the permissive conversions retained by
/// convertFromValue (for example, stringification and boolean truthiness).
private enum exactStructScore = 1_000_000;

private int conversionScore(T)(const(Value) value)
{
    static if (is(T == Value))
    {
        return 1;
    }
    else static if (isSomeString!T)
    {
        if (value.kind == ValueKind.string_) return 100;
        return aliasThisConversionScore!T(value, 10);
    }
    else static if (is(Unqual!T == bool))
    {
        if (value.kind == ValueKind.boolean) return 100;
        return aliasThisConversionScore!T(value, 10);
    }
    else static if (isIntegral!T)
    {
        if (value.kind != ValueKind.integer)
            return aliasThisConversionScore!T(value);
        // long is Dua's native integer representation. Other integral types
        // remain equally ranked so narrowing overloads are not chosen by luck.
        return is(Unqual!T == long) ? 100 : 90;
    }
    else static if (isFloatingPoint!T)
    {
        if (value.kind == ValueKind.floating)
            return is(Unqual!T == double) ? 100 : 90;
        if (value.kind == ValueKind.integer) return 50;
        return aliasThisConversionScore!T(value);
    }
    else static if (isDelegate!T)
    {
        return value.kind == ValueKind.function_ ? 100 : -1;
    }
    else static if ((isDynamicArray!T || isStaticArray!T) && !isSomeString!T)
    {
        static if (isDynamicArray!T)
        {
            if (value.kind == ValueKind.null_) return 80;
        }
        else
        {
            if (value.isNullContainer) return -1;
        }
        if (value.kind != ValueKind.array)
            return -1;
        static if (isStaticArray!T)
            if (value.arrayValue.length != T.length)
                return -1;
        int score = 80;
        foreach (element; value.arrayValue)
        {
            auto elementScore = conversionScore!(ForeachType!T)(element);
            if (elementScore < 0)
                return -1;
            score += elementScore;
        }
        return score;
    }
    else static if (isAssociativeArray!T)
    {
        if (value.kind == ValueKind.null_) return 80;
        if (value.kind == ValueKind.associativeArray)
        {
            if (!associativeKeyTypeMatches!(KeyType!T)(value.associativeKeyType)) return -1;
            int score = 80;
            if (value.associativeKeyType == hostTypeName!(KeyType!T)) score += 1000;
            if (value.associativeValueType == hostTypeName!(ValueType!T)) score += 1000;
            foreach (entry; value.associativeEntries)
            {
                auto keyScore = conversionScore!(KeyType!T)(entry.key);
                auto elementScore = conversionScore!(ValueType!T)(entry.value);
                if (keyScore < 0 || elementScore < 0) return -1;
                score += keyScore + elementScore;
            }
            return score;
        }
        static if (!isSomeString!(KeyType!T)) return -1;
        if (!value.isFieldAggregate)
            return -1;
        int score = 80;
        foreach (element; value.tableValue)
        {
            auto elementScore = conversionScore!(ValueType!T)(element);
            if (elementScore < 0)
                return -1;
            score += elementScore;
        }
        return score;
    }
    else static if (is(T == class))
    {
        // Null carries no dynamic class type, so all class overloads tie.
        if (value.kind == ValueKind.null_) return 50;
        auto instance = reflectedClass!T(value);
        if (instance is null) return -1;
        return typeid(instance) is typeid(Unqual!T) ? 1_000_000 : 900_000;
    }
    else static if (isAggregateType!T && !is(T == class))
    {
        if (!value.isFieldAggregate)
            return -1;

        alias MutableT = Unqual!T;
        static if (inlineSnapshot!MutableT)
            if (cast(InlineScalarMembers!MutableT) value.tableStorage !is null)
                return exactStructScore;
        if (value.tableStorage !is null
            && cast(ReflectedStructStorage!MutableT) value.tableStorage.storedOwner !is null)
            return exactStructScore;

        Value scratch;
        int directScore = 80;
        static foreach (memberName; FieldNameTuple!MutableT)
        {{
            static if (__traits(compiles,
                __traits(getMember, Unqual!T.init, memberName)))
            {
                alias FieldType = typeof(__traits(getMember, Unqual!T.init, memberName));
                if (auto fieldValue = value.conversionField(memberName, &scratch))
                {
                    auto fieldScore = conversionScore!FieldType(*fieldValue);
                    if (fieldScore < 0)
                        directScore = -1;
                    else if (directScore >= 0)
                        directScore += fieldScore;
                }
            }
        }}

        int bestScore = directScore;
        if (auto targets = value.aliasThisTargets)
        {
            foreach (target; targets)
            {
                auto resolved = cast(Value) target;
                int targetScore;
                if (resolved.kind == ValueKind.function_ && resolved.functionValue.acceptsArity(0))
                {
                    auto storage = value.tableStorage;
                    auto members = storage.reflected;
                    if (storage.originalAliasGetter !is null && storage.originalAliasGetter is resolved.functionValue
                        && members.layout.evaluateExactAlias(cast(Object) storage.nativeOwner, typeid(MutableT), null))
                        targetScore = exactStructScore;
                    else
                        targetScore = conversionScore!T((cast(CallableValue) resolved.functionValue).invoke([]));
                }
                else targetScore = conversionScore!T(resolved);
                // Preserve the established outer-member preference whenever
                // both the wrapper and its alias target are convertible.
                if (targetScore >= 0 && targetScore - 1 > bestScore)
                    bestScore = targetScore - 1;
            }
        }
        return bestScore;
    }
    else
    {
        return -1;
    }
}

private int aliasThisConversionScore(T)(const(Value) value, int fallback = -1)
{
    if (!value.isFieldAggregate) return fallback;
    if (auto targets = value.aliasThisTargets)
    {
        foreach (stored; targets)
        {
            auto target = cast(Value) stored;
            if (target.kind == ValueKind.function_ && target.functionValue.acceptsArity(0))
            {
                static if (isIntegral!T || isFloatingPoint!T)
                {
                    auto storage = value.tableStorage;
                    if (storage.originalAliasGetter !is null && storage.originalAliasGetter is target.functionValue
                        && storage.reflected.layout.evaluateExactAlias(cast(Object) storage.nativeOwner, typeid(Value), &target))
                    {
                        // Both the wrapper and its numeric field alias lower the score by one.
                        auto score = conversionScore!T(target);
                        if (score >= 0) return score - 2;
                        continue;
                    }
                }
                target = target.withReceiver(cast(Value) value).invoke([]);
            }
            auto score = conversionScore!T(target);
            if (score >= 0) return score - 1;
        }
    }
    return fallback;
}

private bool convertAliasThisTarget(T)(const(Value) value, out T result)
{
    if (!value.isFieldAggregate) return false;
    if (auto targets = value.aliasThisTargets)
        foreach (stored; targets)
        {
            auto target = cast(Value) stored;
            if (target.kind == ValueKind.function_ && target.functionValue.acceptsArity(0))
            {
                static if (is(T == struct) && is(T == Unqual!T))
                {
                    auto storage = value.tableStorage;
                    // Only the original getter and an exact numeric snapshot can write directly to T.
                    if (storage.originalAliasGetter !is null && storage.originalAliasGetter is target.functionValue
                        && storage.reflected.layout.evaluateExactAlias(cast(Object) storage.nativeOwner, typeid(T), &result))
                        return true;
                }
                target = target.withReceiver(cast(Value) value).invoke([]);
            }
            if (conversionScore!T(target) >= 0)
            {
                result = convertFromValue!T(target);
                return true;
            }
        }
    return false;
}

private T convertFromValue(T)(const(Value) value)
{
    version(DuaValueProfile) auto profiling=beginValueProfile("fromValue:"~T.stringof);
    version(DuaValueProfile) scope(exit)if(profiling)endValueProfile();
    static if (is(T == Value))
    {
        return value.valueCopy();
    }
    else static if (isSomeString!T)
    {
        if (value.kind != ValueKind.string_)
        {
            Unqual!T aliased;
            if (convertAliasThisTarget!(Unqual!T)(value, aliased)) return aliased;
        }
        return convTo!T(value.toHostString());
    }
    else static if (is(Unqual!T == bool))
    {
        if (value.kind != ValueKind.boolean)
        {
            Unqual!T aliased;
            if (convertAliasThisTarget!(Unqual!T)(value, aliased)) return aliased;
        }
        return value.truthy();
    }
    else static if (isIntegral!T)
    {
        if (value.kind != ValueKind.integer)
        {
            Unqual!T aliased;
            if (convertAliasThisTarget!(Unqual!T)(value, aliased)) return aliased;
        }
        return cast(T) value.toInt();
    }
    else static if (isFloatingPoint!T)
    {
        if (!value.isNumber)
        {
            Unqual!T aliased;
            if (convertAliasThisTarget!(Unqual!T)(value, aliased)) return aliased;
        }
        return cast(T) value.toFloat();
    }
    else static if (isDelegate!T)
    {
        enforce(value.kind == ValueKind.function_,
            format("Expected function value to convert into '%s' but got %s", T.stringof, value.kind));
        // A const Value only makes the handle const; invoking a function may
        // legitimately mutate the script closure captured by the callable.
        auto callable = cast(Value) value;

        ReturnType!T converted(Parameters!T args)
        {
            Value[] convertedArgs;
            static foreach (index; 0 .. Parameters!T.length){{
                convertedArgs ~= convertToValue(args[index]);
            }}

            auto result = callable.invoke(convertedArgs);
            static if (is(ReturnType!T == void))
                return;
            else
                return convertFromValue!(ReturnType!T)(result);
        }

        return &converted;
    }
    else static if ((isDynamicArray!T || isStaticArray!T) && !isSomeString!T)
    {
        static if (isDynamicArray!T)
        {
            if (value.kind == ValueKind.null_) return T.init;
        }
        else
        {
            enforce(!value.isNullContainer, "Cannot convert null array to a static array");
        }
        enforce(value.kind == ValueKind.array,
            format("Expected array value to convert into '%s' but got %s", T.stringof, value.kind));
        static if (isStaticArray!T)
            enforce(value.arrayValue.length == T.length,
                format("Expected %s elements to convert into '%s' but got %s",
                    T.length, T.stringof, value.arrayValue.length));

        alias Element = ForeachType!T;
        static if (isDynamicArray!T)
        {
            Element[] result;
            foreach (element; value.arrayValue)
                result ~= convertFromValue!Element(element);
            return result;
        }
        else
        {
            T result;
            foreach (index, element; value.arrayValue)
                result[index] = convertFromValue!Element(element);
            return result;
        }
    }
    else static if (isAssociativeArray!T)
    {
        if (value.kind == ValueKind.null_) return T.init;
        // Materialize a new AA; host mutations do not write back to the table.
        Unqual!T result;
        if (value.kind == ValueKind.associativeArray)
        {
            enforce(associativeKeyTypeMatches!(KeyType!T)(value.associativeKeyType),
                "Incompatible D associative array key type: " ~ T.stringof);
            foreach (entry; value.associativeEntries)
            {
                auto key = convertAssociativeKey!(KeyType!T)(entry.key);
                enforce((key in result) is null, "Distinct associative array keys collide after D conversion");
                result.require(key, convertFromValue!(ValueType!T)(entry.value));
            }
            return result;
        }
        static if (isSomeString!(KeyType!T))
        {
            enforce(value.isFieldAggregate,
                format("Expected table or associative array to convert into '%s' but got %s", T.stringof, value.kind));
            foreach (key, element; value.tableValue)
                result.require(convTo!(KeyType!T)(key), convertFromValue!(ValueType!T)(element));
            return result;
        }
        else
        {
            enforce(false, format("Expected associative array to convert into '%s' but got %s", T.stringof, value.kind));
            assert(0);
        }
    }
    else static if (is(T == class))
    {
        if (value.kind == ValueKind.null_) return null;
        auto instance = reflectedClass!T(value);
        enforce(instance !is null, format("Cannot convert Value to '%s'", T.stringof));
        return instance;
    }
    else static if (isAggregateType!T && !is(T == class))
    {
        enforce(value.isFieldAggregate,
            format("Expected table value to convert into '%s' but got %s", T.stringof, value.kind));
        alias MutableT = Unqual!T;

        // This is deliberately checked before inspecting visible fields.  The
        // owner is the only proof that the Value came from this exact D type,
        // and its current value includes mutations made through reflected
        // setters and methods as well as state that was never reflectable.
        if (value.tableStorage !is null)
        {
            if (auto owner = cast(ReflectedStructStorage!MutableT) value.tableStorage.storedOwner)
                return owner.value;
            static if (inlineSnapshot!MutableT)
                if (auto data = cast(InlineScalarMembers!MutableT) value.tableStorage)
                    return data.original();
        }

        // A callable alias-this target is reflected separately because its
        // fields can be shadowed by outer getters/setters.  Only peel the
        // wrapper when its own visible fields cannot form the requested type.
        Value scratch;
        bool directFieldsCompatible = true;
        static foreach (memberName; FieldNameTuple!MutableT)
        {{
            static if (__traits(compiles, __traits(getMember, MutableT.init, memberName)))
            {
                alias FieldType = typeof(__traits(getMember, MutableT.init, memberName));
                if (auto fieldValue = value.conversionField(memberName, &scratch))
                    if (conversionScore!FieldType(*fieldValue) < 0)
                        directFieldsCompatible = false;
            }
        }}
        if (!directFieldsCompatible)
        {
            T aliased;
            if (convertAliasThisTarget!T(value, aliased)) return aliased;
        }

        // A reflected alias-this wrapper retains its outer fields.  When an
        // operator expects the target type, peel the single structural layer
        // whose table exposes that target's fields.
        static if (FieldNameTuple!MutableT.length)
        {
            enum firstField = FieldNameTuple!MutableT[0];
            if (value.conversionField(firstField, &scratch) is null)
            {
                foreach (candidate; value.tableValue)
                    if (candidate.isFieldAggregate && firstField in candidate.tableValue)
                        return convertFromValue!T(candidate);
            }
        }
        MutableT result = MutableT.init;
        static foreach (memberName; FieldNameTuple!MutableT)
        {{
            static if (__traits(compiles, mixin("result." ~ memberName)))
            {
                alias FieldType = typeof(mixin("result." ~ memberName));
                static if (__traits(compiles,
                    mixin("result." ~ memberName) = convertFromValue!FieldType(value)))
                {
                    if (auto fieldValue = value.conversionField(memberName, &scratch))
                    {
                        mixin("result." ~ memberName) = convertFromValue!FieldType(*fieldValue);
                    }
                }
            }
        }}
        return result;
    }
    else
    {
        enforce(false, format("Cannot convert Value to '%s'", T.stringof));
        assert(0);
    }
}

private T convertAssociativeKey(T)(const Value value)
{
    static if (isIntegral!T)
    {
        enforce(value.kind == ValueKind.integer, "Expected integer associative array key");
        return convTo!T(value.integerValue);
    }
    else static if (isSomeString!T)
        enforce(value.kind == ValueKind.string_, "Expected string associative array key");
    else static if (is(Unqual!T == bool))
        enforce(value.kind == ValueKind.boolean, "Expected bool associative array key");
    else static if (isFloatingPoint!T)
        enforce(value.isNumber, "Expected numeric associative array key");
    return convertFromValue!T(value);
}

package(dua) Value[] copyValues(scope const(Value)[] values, Value[] result = null)
{
    if (result is null) result.length = values.length;
    assert(result.length == values.length);
    foreach (index, value; values) result[index] = value.valueCopy();
    return result;
}

unittest
{
    Value[] original;
    int[] order;
    auto first = Value.fromStruct(null);
    auto second = Value.fromStruct(null);
    first.tableStorage.copier = () {
        order ~= 1;
        original[1] = Value.from(99);
        return Value.fromStruct(["value": Value.from(10)]);
    };
    second.tableStorage.copier = () {
        order ~= 2;
        return Value.fromStruct(["value": Value.from(20)]);
    };
    original = [first, second];
    auto copied = Value.from(original);
    assert(order == [1] && copied.arrayValue[1].toInt() == 99);
    original = [first, second];
    order = null;
    // Private scratch storage must preserve the snapshot taken before copying.
    auto owned = Value.fromOwnedArray(original.dup);
    assert(order == [1, 2] && original[1].toInt() == 99);
    assert(owned.arrayValue[0].tableValue["value"].toInt() == 10);
    assert(owned.arrayValue[1].tableValue["value"].toInt() == 20);
}

unittest
{
    auto leaf = Value.fromStruct(null);
    size_t copies;
    leaf.tableStorage.copier = () { ++copies; return leaf; };
    auto middle = Value.fromStruct(["child": leaf]);
    auto root = Value.fromStruct(["child": middle]);
    copies = 0;
    auto copied = root.valueCopy();
    assert(copies == 4); // Two passes at each of the two script-struct levels.
    assert(copied.kind == ValueKind.struct_);
    assert(copied.tableStorage !is root.tableStorage);
    assert(copied.tableValue["child"].tableStorage !is middle.tableStorage);
    copies = 0;
    leaf.tableStorage.copier = () {
        if (++copies == 2) throw new Exception("copy failed");
        return leaf;
    };
    try { root.valueCopy(); assert(0); }
    catch (Exception error) assert(error.msg == "copy failed" && copies == 2);
}

unittest
{
    // Keep the observable hash iteration/display order of the two-pass copier.
    Value originalCopy(Value value)
    {
        if (value.kind != ValueKind.struct_) return value;
        Value[string] first;
        foreach (name, field; value.tableValue) first[name] = originalCopy(field);
        auto result = Value.fromStruct(null);
        foreach (name, field; first) result.tableValue[name] = originalCopy(field);
        return result;
    }
    foreach (fieldCount; [2, 4, 8, 40])
    foreach (seed; 1 .. 41)
    {
        auto value = Value.fromStruct(null);
        foreach (i; 0 .. fieldCount)
            value.tableValue["field" ~ convTo!string((i * seed) % 53)] = Value.from(i);
        foreach (_; 0 .. 3)
        {
            auto parent = Value.fromStruct(null);
            parent.tableValue["child"] = value;
            value = parent;
        }
        assert(value.valueCopy().toHostString() == originalCopy(value).toHostString());
    }
}

private bool associativeKeysEqual(Value left, Value right)
{
    if (left.kind != right.kind) return false;
    if (left.kind == ValueKind.table)
        return left.nativeClass.instance !is null && right.nativeClass.instance !is null
            && left.nativeClass.instance is right.nativeClass.instance;
    if (left.kind == ValueKind.array)
    {
        if (left.arrayValue.length != right.arrayValue.length) return false;
        foreach (index, item; left.arrayValue)
            if (!associativeKeysEqual(item, right.arrayValue[index])) return false;
        return true;
    }
    if (left.kind == ValueKind.struct_)
    {
        if (!valuesEqual(Value.from(cast(Value[]) left.typeChain), Value.from(cast(Value[]) right.typeChain)))
            return false;
        bool equal;
        if (left.tableStorage.nativeOwner !is null &&
            left.tableStorage.nativeOwner.compareKey(right.tableStorage.nativeOwner, equal))
            return equal;
        if (left.tableValue.length != right.tableValue.length) return false;
        foreach (name, field; left.tableValue)
        {
            auto other = name in right.tableValue;
            if (other is null || !associativeKeysEqual(field, *other)) return false;
        }
        return true;
    }
    return valuesEqual(left, right);
}

bool valuesEqual(Value left, Value right)
{
    // 内容比較は長さと要素で決まり、null ハンドルの有無とは別です。
    if (left.kind == ValueKind.null_ || right.kind == ValueKind.null_)
    {
        auto other = left.kind == ValueKind.null_ ? right : left;
        if (other.kind == ValueKind.array) return other.arrayValue.length == 0;
        if (other.kind == ValueKind.associativeArray) return other.associativeEntries.length == 0;
    }
    if (left.kind == right.kind)
    {
        final switch (left.kind)
        {
            case ValueKind.null_:
                return true;
            case ValueKind.integer:
                return left.integerValue == right.integerValue;
            case ValueKind.floating:
                return left.floatingValue == right.floatingValue;
            case ValueKind.boolean:
                return left.booleanValue == right.booleanValue;
            case ValueKind.string_:
                return left.stringValue == right.stringValue;
            case ValueKind.array:
                if (left.arrayValue.length != right.arrayValue.length)
                {
                    return false;
                }
                foreach (index, item; left.arrayValue)
                {
                    if (!valuesEqual(item, right.arrayValue[index]))
                    {
                        return false;
                    }
                }
                return true;
            case ValueKind.table:
            case ValueKind.struct_:
                if (left.isClassReference || right.isClassReference)
                    return left.nativeClass.instance is right.nativeClass.instance;
                if (left.tableValue.length != right.tableValue.length)
                {
                    return false;
                }
                foreach (key, value; left.tableValue)
                {
                    auto other = key in right.tableValue;
                    if (other is null || !valuesEqual(value, *other))
                    {
                        return false;
                    }
                }
                return true;
            case ValueKind.associativeArray:
                if (left.associativeEntries.length != right.associativeEntries.length) return false;
                foreach (entry; left.associativeEntries)
                {
                    auto index = right.associativeIndex(cast(Value) entry.key);
                    if (index == size_t.max || !valuesEqual(cast(Value) entry.value,
                        cast(Value) right.associativeEntries[index].value)) return false;
                }
                return true;
            case ValueKind.function_:
                return left.functionValue is right.functionValue
                    && left.functionReceiver is right.functionReceiver;
            case ValueKind.native:
                return left.nativeTypeName == right.nativeTypeName
                    && left.nativeDisplay == right.nativeDisplay;
        }
    }

    if (left.isNumber() && right.isNumber())
    {
        return left.toFloat() == right.toFloat();
    }

    return false;
}

private struct ReflectionVectorFixture
{
    double x;
    double y;

    double dot(const ReflectionVectorFixture other) const
    {
        return x * other.x + y * other.y;
    }

    int[2] indices() const
    {
        return [1, 2];
    }
}

private class ReflectionMemberFilteringFixture
{
    enum LightMode
    {
        dark,
        light
    }

    int score = 7;
    Tuple!(bool, ubyte, ubyte) color;
    double[4] weights = [1.0, 2.0, 3.0, 4.0];
    ReflectionVectorFixture[4] vertices;
    ubyte* pixels;

    void repoxy(T)(T value)
    {
    }
}

private int applyDelegateFixture(int value, int delegate(int) transform)
{
    return transform(value);
}

private int reflectedDefaultStatic(int required, int first = 10, int second = 20)
{
    return required + first + second;
}

private int reflectedDefaultOverload()
{
    return 100;
}

private int reflectedDefaultOverload(int value = 7)
{
    return value;
}

private struct ReflectedDefaultFixture
{
    int base;

    int mod(int value = 6)
    {
        return base + value;
    }

    int combine(int required, int first = 2, int second = 3)
    {
        return base + required + first + second;
    }
}

// A static factory returning its own reflected type must not be bound as a
// member delegate. This also exercises recursive reflection instantiation.
private struct ReflectedStaticFactoryFixture
{
    double value;
    alias value this;

    static auto Deg(double degrees = 180)
    {
        return ReflectedStaticFactoryFixture(degrees / 180);
    }

    double scaled(double factor = 2)
    {
        return value * factor;
    }
}

unittest
{
    auto reflected = Value.reflect(ReflectedStaticFactoryFixture(0.25));
    auto factory = reflected.tableValue["Deg"].functionValue;
    assert(factory.minimumArity() == 0);
    assert(factory.maximumArity() == 1);
    assert(factory.invoke([]).tableValue["value"].toFloat() == 1);
    auto result = factory.invoke([Value.from(90.0)]);
    assert(result.tableValue["value"].toFloat() == 0.5);
    assert(result.tableValue["scaled"].functionValue.invoke([]).toFloat() == 1);
    assert(reflected.tableValue["scaled"].functionValue.invoke([]).toFloat() == 0.5);
}

private struct ReflectedDefaultConstructorFixture
{
    int value;

    this(int required, int optional = 4)
    {
        value = required + optional;
    }
}

unittest
{
    auto reflected = Value.reflect(ReflectedDefaultFixture(1));
    auto mod = reflected.tableValue["mod"].functionValue;
    assert(mod.minimumArity() == 0);
    assert(mod.maximumArity() == 1);
    assert(mod.invoke([]).toInt() == 7);
    assert(mod.invoke([Value.from(4)]).toInt() == 5);
    assert(reflected.propertyGetter("mod").functionValue.invoke([]).toInt() == 7);

    auto combine = reflected.tableValue["combine"].functionValue;
    assert(combine.minimumArity() == 1);
    assert(combine.maximumArity() == 3);
    assert(combine.invoke([Value.from(4)]).toInt() == 10);
    assert(combine.invoke([Value.from(4), Value.from(5), Value.from(6)]).toInt() == 16);

    alias constructor = __traits(getOverloads, ReflectedDefaultConstructorFixture, "__ctor")[0];
    auto ctor = makeReflectedConstructor!(constructor,
        ReflectedDefaultConstructorFixture)("DefaultConstructor.new");
    assert(ctor.minimumArity() == 1 && ctor.maximumArity() == 2);
    assert(ctor.invoke([Value.from(3)]).tableValue["value"].toInt() == 7);
    assert(ctor.invoke([Value.from(3), Value.from(6)]).tableValue["value"].toInt() == 9);

    auto staticCallable = makeStaticReflectedCallable!reflectedDefaultStatic("defaults");
    assert(staticCallable.invoke([Value.from(1)]).toInt() == 31);
    assert(staticCallable.invoke([Value.from(1), Value.from(2)]).toInt() == 23);

    ReflectedCallable[] overloads;
    static foreach (overload; __traits(getOverloads, __traits(parent, reflectedDefaultOverload),
        "reflectedDefaultOverload")){{
        overloads ~= makeStaticReflectedCallable!overload("overloadedDefaults");
    }}
    auto overloaded = new OverloadedReflectedCallable("overloadedDefaults", overloads);
    assert(overloaded.invoke([]).toInt() == 100);
    assert(overloaded.invoke([Value.from(9)]).toInt() == 9);

    foreach (badArgs; [Value[].init, [Value.from(1), Value.from(2), Value.from(3), Value.from(4)]])
    {
        bool rejected;
        try
            staticCallable.invoke(badArgs);
        catch (Exception error)
        {
            rejected = true;
            assert(error.msg.indexOf("1 to 3 arguments") >= 0);
        }
        assert(rejected);
    }
}

unittest
{
    auto fixture = new ReflectionMemberFilteringFixture();
    fixture.color = typeof(fixture.color)(true, 10, 20);

    auto reflected = Value.reflect(fixture);

    assert(reflected.kind == ValueKind.table);
    assert(reflected.tableValue["score"].toInt() == 7);
    assert("color" in reflected.tableValue);
    assert(reflected.tableValue["weights"].kind == ValueKind.array);
    assert(reflected.tableValue["weights"].arrayValue.length == 4);
    assert(reflected.tableValue["vertices"].kind == ValueKind.array);
    assert(reflected.tableValue["pixels"].kind == ValueKind.native);
    assert("LightMode" !in reflected.tableValue);
    assert("repoxy" !in reflected.tableValue);

    auto vector = ReflectionVectorFixture(3.0, 4.0);
    auto reflectedVector = Value.reflect(vector);
    assert(reflectedVector.tableValue["dot"].kind == ValueKind.function_);
    auto dotResult = reflectedVector.tableValue["dot"].functionValue.invoke([
        Value.reflect(ReflectionVectorFixture(1.0, 2.0))
    ]);
    assert(dotResult.toFloat() == 11.0);
    assert(reflectedVector.tableValue["indices"].functionValue.invoke([]).arrayValue.length == 2);
}

unittest
{
    auto scriptDelegate = Value.fromFunction(new ReflectedCallable("double", 1, (Value[] args) {
        return Value.from(args[0].toInt() * 2);
    }));

    auto converted = scriptDelegate.to!(int delegate(int));
    assert(converted(21) == 42);

    auto hostFunction = makeStaticReflectedCallable!applyDelegateFixture("applyDelegateFixture");
    auto result = hostFunction.invoke([Value.from(21), scriptDelegate]);
    assert(result.toInt() == 42);
}

private struct AliasAngleFixture
{
    double value;
    alias value this;
}

private struct AliasWrapperFixture
{
    AliasAngleFixture value;
    alias value this;
}

private struct AliasCallableFixture
{
    int current;
    double scalar() const { return current + 0.5; }
    alias scalar this;
}

private struct AliasAggregateTargetFixture { int amount; }
private struct AliasAggregateFixture
{
    AliasAggregateTargetFixture target;
    alias target this;
}

private class AliasBaseFixture { }
private class AliasDerivedFixture : AliasBaseFixture { }

unittest
{
    import core.memory : GC;
    import std.exception : assertThrown;

    auto original = new AliasDerivedFixture();
    auto reflected = Value.reflect(original);
    assert(reflected.to!AliasDerivedFixture() is original);
    assert(reflected.to!AliasBaseFixture() is original);
    assert(reflected.to!Object() is original);
    assert(reflected.to!(const AliasDerivedFixture)() is original);
    assert(reflected.valueCopy().to!AliasDerivedFixture() is original);
    assert(conversionScore!AliasDerivedFixture(reflected)
        > conversionScore!AliasBaseFixture(reflected));

    // A base-typed handle may still refer to a derived D object. Dynamic type,
    // rather than the static reflection type or typeChain, controls conversion.
    AliasBaseFixture baseHandle = original;
    auto throughBase = Value.reflect(baseHandle);
    assert(throughBase.to!AliasDerivedFixture() is original);
    assert(conversionScore!AliasDerivedFixture(throughBase)
        > conversionScore!AliasBaseFixture(throughBase));
    auto baseOnly = Value.reflect(new AliasBaseFixture());
    assertThrown!Exception(baseOnly.to!AliasDerivedFixture());
    assert(conversionScore!AliasDerivedFixture(baseOnly) < 0);

    // Neither metadata nor a struct's native owner proves class identity.
    auto fake = Value.from(["__typechain": Value.from([Value.from("AliasDerivedFixture")])]);
    fake.nativeTypeName = "AliasDerivedFixture";
    fake.setTypeChain(cast(Value[]) reflected.typeChain);
    fake.setAliasThisMetadata([reflected], cast(Value[]) reflected.typeChain);
    foreach (invalid; [fake, Value.fromStruct(null), Value.native(original),
        Value.reflect(NativeRoundTripItemFixture(7)), Value.from(7)])
    {
        assertThrown!Exception(invalid.to!AliasDerivedFixture());
        assert(conversionScore!AliasDerivedFixture(invalid) < 0);
        assertThrown!Exception(invalid.to!Object());
        assert(conversionScore!Object(invalid) < 0);
    }
    assertThrown!Exception(reflected.to!AliasCaptureOwnerFixture());
    assert(conversionScore!AliasCaptureOwnerFixture(reflected) < 0);

    reflected.setTypeChain([Value.from("Unrelated")]);
    reflected.tableValue = null;
    reflected.setPropertyMetadata(null, null);
    original = null;
    baseHandle = null;
    throughBase = Value.nullValue();
    GC.collect();
    assert(reflected.to!AliasDerivedFixture() !is null);

    AliasDerivedFixture missing;
    assert(Value.reflect(missing).kind == ValueKind.null_);
    assert(Value.fromAuto(missing).kind == ValueKind.null_);
    assert(Value.nullValue().to!AliasDerivedFixture() is null);
    assert(conversionScore!AliasDerivedFixture(Value.nullValue()) >= 0);
    assert(conversionScore!AliasDerivedFixture(Value.nullValue())
        == conversionScore!AliasBaseFixture(Value.nullValue()));

    // Qualifying the Value handle must not prevent mutations of a mutable D
    // object, while reflecting a const object must not grant mutable access.
    const handle = Value.reflect(new AliasDerivedFixture());
    assert(handle.to!AliasDerivedFixture() !is null);
    const(AliasDerivedFixture) readOnly = new AliasDerivedFixture();
    auto constReflected = Value.reflect(readOnly);
    assert(constReflected.to!(const AliasDerivedFixture)() is readOnly);
    assertThrown!Exception(constReflected.to!AliasDerivedFixture());
    assert(conversionScore!AliasDerivedFixture(constReflected) < 0);
    assertThrown!Exception(handle.to!(immutable AliasDerivedFixture)());
    assertThrown!Exception(handle.to!(shared AliasDerivedFixture)());
    assert(conversionScore!(shared AliasDerivedFixture)(handle) < 0);
    immutable frozen = new immutable AliasDerivedFixture();
    auto frozenReflected = Value.reflect(frozen);
    assert(frozenReflected.to!(immutable AliasDerivedFixture)() is frozen);
    assert(frozenReflected.to!(const AliasBaseFixture)() is frozen);
}

private struct AliasClassFixture
{
    AliasDerivedFixture target;
    alias target this;
}

private int acceptAliasScalar(double value) { return cast(int)(value * 2); }

private struct AliasCaptureVectorFixture
{
    double x;
    double y;
}

private struct AliasCaptureAngleFixture
{
    import std.math : PI, cos, sin;

    double radians;
    alias radians this;

    double rad() const { return radians; }
    double deg() const { return radians * 180.0 / PI; }
    AliasCaptureAngleFixture flip() const { return AliasCaptureAngleFixture(-radians); }
    AliasCaptureAngleFixture mod(double divisor = 2.0 * PI) const
    {
        import std.math : fmod;
        return AliasCaptureAngleFixture(fmod(radians, divisor));
    }
    AliasCaptureVectorFixture toVec2() const { return AliasCaptureVectorFixture(cos(radians), sin(radians)); }
    double opBinary(string op)(double rhs) const if (op == "+") { return radians + rhs; }
    double opBinaryRight(string op)(double lhs) const if (op == "+") { return lhs + radians; }
}

private AliasCaptureAngleFixture aliasCaptureDeg(double degrees)
{
    import std.math : PI;
    return AliasCaptureAngleFixture(degrees * PI / 180.0);
}

// This is deliberately only a minimal generic alias-this proxy. Repoxy is an
// external library and is not modelled here; the regression needs only the D
// language shape that exposed the capture bug: a temporary struct whose alias
// target is obtained through a callable returning a ref to its stored value.
private struct AliasCaptureProxyFixture(T)
{
    T stored;
    ref T raw() return { return stored; }
    alias raw this;
}

private class AliasCaptureOwnerFixture
{
    AliasCaptureAngleFixture stored;
    this(AliasCaptureAngleFixture value) { stored = value; }
    AliasCaptureProxyFixture!AliasCaptureAngleFixture a()
    {
        return AliasCaptureProxyFixture!AliasCaptureAngleFixture(stored);
    }
}

private struct NativeRoundTripItemFixture
{
    int value;
}

private struct NativeRoundTripContainerFixture
{
    NativeRoundTripItemFixture[] items;
    private int hidden = 42;

    int hiddenValue() const { return hidden; }
    void setHidden(int value) { hidden = value; }
}

unittest
{
    alias Item = NativeRoundTripItemFixture;
    alias Container = NativeRoundTripContainerFixture;

    auto reflected = Value.reflect(Container([Item(1), Item(2)]));
    auto roundTrip = reflected.to!Container();
    assert(roundTrip.items == [Item(1), Item(2)]);
    assert(roundTrip.hiddenValue() == 42);

    reflected.propertySetter("items").functionValue.invoke(
        [Value.from([Value.fromStruct(["value": Value.from(9)])])]);
    assert(reflected.to!Container().items == [Item(9)]);
    assert(reflected.to!Container().hiddenValue() == 42);
    reflected.tableValue["setHidden"].functionValue.invoke([Value.from(88)]);
    assert(reflected.to!Container().hiddenValue() == 88);

    auto copied = reflected.valueCopy();
    reflected.propertySetter("items").functionValue.invoke(
        [Value.from([Value.fromStruct(["value": Value.from(10)])])]);
    assert(reflected.to!Container().items == [Item(10)]);
    assert(copied.to!Container().items == [Item(9)]);
    assert(copied.to!Container().hiddenValue() == 88);

    auto scriptInts = Value.from([Value.from(3), Value.from(4)]);
    assert(scriptInts.to!(int[]) == [3, 4]);
    assert(scriptInts.to!(int[2]) == [3, 4]);

    auto scriptItems = Value.from([
        Value.fromStruct(["value": Value.from(5)]),
        Value.fromStruct(["value": Value.from(6)])
    ]);
    assert(scriptItems.to!(Item[]) == [Item(5), Item(6)]);

    // With no native owner, conversion continues to use visible fields.
    auto scriptContainer = Value.fromStruct([
        "items": scriptItems,
        "hidden": Value.from(7)
    ]);
    assert(conversionScore!Container(reflected) > conversionScore!Container(scriptContainer));
    auto structural = scriptContainer.to!Container();
    assert(structural.items == [Item(5), Item(6)]);
    assert(structural.hiddenValue() == 7);
}

unittest
{
    auto angle = Value.reflect(AliasAngleFixture(2.5));
    assert(angle.typeChain.length == 1);
    assert(angle.typeChain[0].toHostString() == "AliasAngleFixture");
    assert(angle.aliasThisChain[0].toHostString() == "double");
    assert(angle.to!double() == 2.5);

    auto wrapper = Value.reflect(AliasWrapperFixture(AliasAngleFixture(3.5)));
    auto aliasChain = wrapper.aliasThisChain;
    assert(aliasChain.length == 2);
    assert(aliasChain[0].toHostString() == "AliasAngleFixture");
    assert(aliasChain[1].toHostString() == "double");
    assert(wrapper.to!double() == 3.5);
    assert(wrapper.valueCopy().aliasThisChain.length == 2);

    auto aggregate = Value.reflect(AliasAggregateFixture(AliasAggregateTargetFixture(7)));
    assert(aggregate.to!AliasAggregateTargetFixture().amount == 7);

    auto callable = Value.reflect(AliasCallableFixture(4));
    assert(callable.to!double() == 4.5);

    auto classAlias = Value.reflect(AliasClassFixture(new AliasDerivedFixture()));
    auto classChain = classAlias.aliasThisChain;
    assert(classChain[0].toHostString() == "AliasDerivedFixture");
    assert(classChain[1].toHostString() == "AliasBaseFixture");

    auto host = makeStaticReflectedCallable!acceptAliasScalar("acceptAliasScalar");
    assert(host.invoke([wrapper]).toInt() == 7);

    // Alias targets are evaluated lazily instead of retaining a stale snapshot.
    angle.propertySetter("value").functionValue.invoke([Value.from(8.0)]);
    assert(angle.to!double() == 8.0);
}

unittest
{
    import core.memory : GC;
    import std.math : PI, abs, sqrt;

    enum tolerance = 1e-9;
    auto expected = sqrt(0.5);
    auto direct = Value.reflect(aliasCaptureDeg(45));
    auto directVector = direct.tableValue["toVec2"].functionValue.invoke([])
        .to!AliasCaptureVectorFixture();
    assert(abs(directVector.x - expected) < tolerance);
    assert(abs(directVector.y - expected) < tolerance);

    auto owner = new AliasCaptureOwnerFixture(aliasCaptureDeg(45));
    // The getter returns a temporary proxy. Reflection must move that value to
    // ReflectedStructStorage rather than retaining the getter's stack frame.
    auto proxy = Value.reflect(owner.a);
    GC.collect();
    GC.minimize();

    foreach (_; 0 .. 3)
    {
        auto vector = proxy.tableValue["toVec2"].functionValue.invoke([])
            .to!AliasCaptureVectorFixture();
        assert(abs(vector.x - directVector.x) < tolerance);
        assert(abs(vector.y - directVector.y) < tolerance);
        assert(abs(proxy.tableValue["rad"].functionValue.invoke([]).toFloat() - PI / 4) < tolerance);
        assert(abs(proxy.tableValue["deg"].functionValue.invoke([]).toFloat() - 45) < tolerance);
        assert(abs(proxy.tableValue["flip"].functionValue.invoke([])
            .to!AliasCaptureAngleFixture().radians + PI / 4) < tolerance);
        assert(abs(proxy.tableValue["mod"].functionValue.invoke([])
            .to!AliasCaptureAngleFixture().radians - PI / 4) < tolerance);
    }

    auto left = proxy.tableValue["opBinary+"].functionValue.invoke([proxy, Value.from(1.0)]);
    auto right = proxy.tableValue["opBinaryRight+"].functionValue.invoke([proxy, Value.from(1.0)]);
    assert(abs(left.toFloat() - (1.0 + PI / 4)) < tolerance);
    assert(abs(right.toFloat() - left.toFloat()) < tolerance);

    auto chain = proxy.aliasThisChain;
    assert(chain.length == 2);
    assert(chain[0].toHostString() == "AliasCaptureAngleFixture");
    assert(chain[1].toHostString() == "double");
    assert(abs(proxy.to!double() - PI / 4) < tolerance);

    // Reflection of both an Angle and a generic alias-this proxy temporary
    // remains callable without assuming behavior from an external proxy library.
    auto temporary = Value.reflect(
        AliasCaptureProxyFixture!AliasCaptureAngleFixture(aliasCaptureDeg(45)));
    GC.collect();
    auto temporaryVector = temporary.tableValue["toVec2"].functionValue.invoke([])
        .to!AliasCaptureVectorFixture();
    assert(abs(temporaryVector.x - expected) < tolerance);
    assert(abs(temporaryVector.y - expected) < tolerance);
}
