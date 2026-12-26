module dua;

public import dua.attributes;
public import dua.runtime;
public import dua.execution;
public import dua.value;

/// Namespaced facade for embedding APIs.
///
/// Usage:
/// ---
/// auto engine = new Dua.ScriptEngine();
/// engine.bind("answer", Dua.Value.from(42));
/// ---
struct Dua
{
    alias NoBind = dua.attributes.NoBind;
    alias Value = dua.value.Value;
    alias ValueKind = dua.value.ValueKind;
    alias CallableValue = dua.value.CallableValue;
    alias CallSite = dua.value.CallSite;
    alias BorrowedArguments = dua.binding.BorrowedArguments;
    alias BorrowedNativeFunction = dua.binding.BorrowedNativeFunction;
    alias ScriptEngine = dua.runtime.ScriptEngine;
    alias ScriptModule = dua.runtime.ScriptModule;
    alias ModuleHandle = dua.runtime.ModuleHandle;
    alias ModuleContext = dua.runtime.ModuleContext;
    alias RunOutcome = dua.runtime.RunOutcome;
    alias ScriptDiagnostic = dua.execution.ScriptDiagnostic;
    alias scriptDiagnostic = dua.execution.scriptDiagnostic;
    alias RunErrorKind = dua.runtime.RunErrorKind;
    alias ExecutionLimits = dua.runtime.ExecutionLimits;
    alias RunOptions = dua.runtime.RunOptions;
    alias CheckDiagnostic = dua.runtime.CheckDiagnostic;
}
