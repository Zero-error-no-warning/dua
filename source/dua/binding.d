module dua.binding;

/**
 * Engine-independent bridges from host D values and callables to Dua values.
 *
 * The binding API is mixed into any host facade that provides
 * `bind(string, Value)`.  It intentionally has no knowledge of ScriptEngine,
 * environments, modules, or evaluator state.
 */
import dua.value;
public import dua.attributes;
import std.exception : enforce;
import std.traits : isAggregateType, isCallable;

alias NativeFunction = Value delegate(scope const(Value)[] args);
enum bool isHostCallable(T) = isCallable!T;

/// Read-only access to the slots of one active native call. Indexing
/// returns a Value by value, with Dua's usual sharing of array/table data.
/// A saved view expires on return or unwind, even when scope is unchecked.
struct BorrowedArguments
{
    // Keep the concrete storage out of the view, including D's .tupleof.
    private ArgumentReader reader;
    private ulong generation;

    private this(ArgumentLease lease)
    {
        reader = lease;
        generation = lease.generation;
    }

    @property size_t length() const
    {
        enforce(reader !is null, "Borrowed arguments have expired");
        return reader.count(generation);
    }

    alias opDollar = length;

    Value opIndex(size_t index)
    {
        enforce(reader !is null, "Borrowed arguments have expired");
        return reader.read(generation, index);
    }
}

alias BorrowedNativeFunction = Value delegate(scope BorrowedArguments args);

private interface ArgumentReader
{
    size_t count(ulong generation) const;
    Value read(ulong generation, size_t index);
}

// Keep the callback and engine out of a saved view. An inactive lease has
// no reference to the input or its elements.
private final class ArgumentLease : ArgumentReader
{
    private Value[] values;
    private ulong generation = 1;
    private ArgumentLease next;

    override size_t count(ulong expected) const
    {
        enforce(expected == generation, "Borrowed arguments have expired");
        return values.length;
    }

    override Value read(ulong expected, size_t index)
    {
        enforce(index < count(expected), "Borrowed argument index out of range");
        return values[index];
    }
}

private final class BorrowedCallback
{
    private BorrowedNativeFunction callback;
    private ArgumentLease available;

    this(BorrowedNativeFunction callback)
    {
        enforce(callback !is null, "Expected a borrowed native callback");
        this.callback = callback;
    }

    Value invoke(Value[] args)
    {
        // Recursive calls need a distinct lease while their caller is live.
        auto lease = available;
        if (lease is null)
            lease = new ArgumentLease;
        else
        {
            available = lease.next;
            lease.next = null;
        }
        lease.values = args;
        scope(exit)
        {
            lease.values = null;
            // Retire on wrap so no old view can become valid again.
            if (++lease.generation != 0)
            {
                lease.next = available;
                available = lease;
            }
        }
        return callback(BorrowedArguments(lease));
    }
}

/// Adapts a dynamically typed host callback to Dua's callable representation.
final class NativeCallable : CallableValue
{
    // bindType の内部生成コンストラクターだけが設定する。
    package(dua) bool freshConstructor;
    // A generated script constructor always inserts the same keys. Only
    // the permutation after a value copy needs to be learned, never a value.
    package(dua) enum FieldOrder : ubyte { unknown, check, stable }
    package(dua) FieldOrder fieldOrder;
    package(dua) bool standardIota;
    // Set only on engine callbacks that never expose their argument slice.
    package(dua) bool borrowsArguments;
    private alias Contextual = Value delegate(scope const(Value)[] args, CallSite caller);
    private enum Mode { simple, contextual, both, borrowed }
    private Mode mode;
    // Keep both references alive if supplied together. Ordinary bindings
    // only need one delegate, with the same GC layout in either signature.
    private struct Pair { NativeFunction simple; Contextual contextual; }
    private union
    {
        NativeFunction nativeCallback;
        Contextual contextual;
        Pair* pair;
        BorrowedCallback checkedCallback;
    }

    this(string name, NativeFunction callback,
        Value delegate(scope const(Value)[] args, CallSite caller) contextualCallback = null)
    {
        super(name);
        if (contextualCallback is null)
            nativeCallback = callback;
        else if (callback is null)
        {
            mode = Mode.contextual;
            contextual = contextualCallback;
        }
        else
        {
            mode = Mode.both;
            pair = new Pair(callback, contextualCallback);
        }
    }

    // Only for audited callbacks. A copied Value may escape, but never a
    // reference to one of the input slots or a slice of the input buffer.
    package(dua) static NativeCallable borrowing(string name, NativeFunction callback)
    {
        auto result = new NativeCallable(name, callback);
        result.borrowsArguments = true;
        return result;
    }

    package(dua) static NativeCallable fromBorrowed(string name, BorrowedNativeFunction callback)
    {
        auto result = new NativeCallable(name, null);
        result.mode = Mode.borrowed;
        result.checkedCallback = new BorrowedCallback(callback);
        result.borrowsArguments = true;
        return result;
    }

    override Value invoke(Value[] args)
    {
        return invokeWithContext(args, CallSite.init);
    }

    override Value invokeWithContext(Value[] args, CallSite caller)
    {
        final switch (mode)
        {
            case Mode.simple: return nativeCallback(args);
            case Mode.contextual: return contextual(args, caller);
            case Mode.both: return pair.contextual(args, caller);
            case Mode.borrowed: return checkedCallback.invoke(args);
        }
    }
}

/// Automatically converts D values for a facade providing bind(string, Value).
mixin template AutoBindingAPI()
{
    void bindAuto(T)(string name, auto ref T value)
    {
        // 型情報は値がnullでも登録します。bindだけを提供するfacadeにも対応します。
        static if (__traits(compiles, registerHostType!T()))
            registerHostType!T();
        static if (is(T == Value))
            bind(name, value);
        else static if (isMaterializedHostRange!T)
            bind(name, Value.fromAuto(value));
        else static if (isAggregateType!T)
            bind(name, Value.reflect(value));
        else
            bind(name, Value.from(value));
        static if (__traits(compiles, recordCompletionValue!T(name)))
            recordCompletionValue!T(name);
    }

    void opIndexAssign(T)(auto ref T value, string name)
    {
        bindAuto(name, value);
    }
}

/// Converts typed D functions, overload sets, delegates, and lambdas.
mixin template FunctionBindingAPI()
{
    void bindFunc(alias FUN)(string name)
    {
        // Reject the whole explicit registration before creating metadata or bindings.
        static if (__traits(compiles, __traits(getOverloads, __traits(parent, FUN), __traits(identifier, FUN))))
        {
            static foreach (declaration; __traits(getOverloads, __traits(parent, FUN), __traits(identifier, FUN)))
                static if (isNoBind!declaration)
                    enforce(false, "@NoBind overload cannot be registered: " ~ name);
        }
        else static if (isNoBind!FUN)
            enforce(false, "@NoBind declaration cannot be registered: " ~ name);
        ReflectedCallable[] overloads;
        static if (__traits(compiles,
            __traits(getOverloads, __traits(parent, FUN), __traits(identifier, FUN))))
        {
            static foreach (overload;
                __traits(getOverloads, __traits(parent, FUN), __traits(identifier, FUN)))
            {
                static if (__traits(compiles, makeStaticReflectedCallable!overload(name)))
                {
                    static if (__traits(compiles, registerHostType!(typeof(&overload))()))
                        registerHostType!(typeof(&overload))();
                    overloads ~= makeStaticReflectedCallable!overload(name);
                    static if (__traits(compiles, recordCompletionFunction!overload(name)))
                        recordCompletionFunction!overload(name);
                }
            }
        }
        else static if (__traits(compiles, makeAliasReflectedCallable!FUN(name)))
        {
            static if (__traits(compiles, registerHostType!(typeof(FUN))()))
                registerHostType!(typeof(FUN))();
            overloads ~= makeAliasReflectedCallable!FUN(name);
            static if (__traits(compiles, recordCompletionFunction!FUN(name)))
                recordCompletionFunction!FUN(name);
        }
        else
        {
            static assert(0,
                "bindFunc requires a concrete D function or a typed lambda");
        }

        if (overloads.length == 1)
            bind(name, Value.fromFunction(overloads[0]));
        else
            bind(name, Value.fromFunction(OverloadedReflectedCallable.generated(name, overloads)));
    }

    /// Runtime form for delegates, including lambdas that capture local state.
    void bindFunc(C)(string name, auto ref C callable)
        if (dua.binding.isHostCallable!C)
    {
        static if (isAggregateType!C)
            static if (hasNoBindCallablePath!C)
                enforce(false, "@NoBind callable path cannot be registered: " ~ name);
        static if (__traits(compiles, registerHostType!C()))
            registerHostType!C();
        static if (__traits(compiles, recordCompletionFunction!C(name)))
            recordCompletionFunction!C(name);
        bind(name, Value.fromFunction(makeReflectedCallable(name, callable)));
    }
}
