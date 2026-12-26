module dua.coroutine;

import dua.binding : NativeCallable;
import dua.value;
import dua.ast : AstNode, Expression, Statement, GetExpression, ArrayExpression;
import dua.evaluator : DiagnosticPosition, ScalarBuffer, ModuleContext, EvaluatorContext, ExecutionResult, Environment;
import dua.execution;
import dua.coroutineExecution : CoroutineFrame;
import std.exception : enforce;
import core.thread : Fiber;

package(dua) CoroutineState executingCoroutine;
package(dua) void* executingHostFiber;
package(dua) bool inStacklessExecution(){
    return executingCoroutine !is null&&executingHostFiber==cast(void*)Fiber.getThis();
}

// 各実行の続きはheap上に保存し、ネイティブスタックは所有しません。
package final class CoroutineState {
    size_t id;
    Object ownerToken;
    bool byId;
    ModuleContext context;
    bool* contextClosed;
    EvaluatorContext evaluation;
    Value entryFunction;
    Value[] pendingArgs, response;
    bool started, dead, failed, running, suspended, abandoned;
    size_t nativeDepth;
    string errorMessage;
    Exception failure;
    AstNode node;
    string role;
    // A queued delivery owns its slot until popped. Only keep one empty slot
    // per result type and coroutine, with no reference to the previous value or continuation.
    static struct Delivery(T) {
        CoroutineState task;
        T value;
        void delegate(T) done;
        void advance(){
            auto next=done;
            auto result=value;
            static if(is(T==Value)) task.spareDelivery=&this; else task.spareResult=&this;
            this=Delivery.init;
            next(result);
        }
    }
    Delivery!Value* spareDelivery;
    Delivery!ExecutionResult* spareResult;
    // 退避中の式・文列はそれぞれの継続が所有する。空き枠には参照を残さない。
    // 同じ種類の評価が入れ子になる場合だけ複数の空き枠を持つ。
    static struct Spares(T) {
        private T* head;
        private size_t count;
        T* take(){
            if(head is null)return new T;
            auto frame=head;
            head=frame.spare;
            --count;
            return frame;
        }
        void put(T* frame){
            *frame=T.init;
            if(count>=8)return;
            frame.spare=head;
            head=frame;
            ++count;
        }
    }
    static struct Read {
        CoroutineState task;
        Expression expr;
        Environment env;
        void delegate(Value) done;
        void delegate(Read*) run;
        // A variable can supply private storage, while only a literal
        // or a call can supply a new array to a declaration.
        union {
            ScalarBuffer* scalars;
            Step* output;
        }
        void advance() { run(&this); }
    }
    static struct List {
        CoroutineState task;
        Environment env;
        Expression[] expressions;
        void delegate(Value[]) done;
        ArrayExpression literal;
        void delegate(Value) arrayDone;
        void delegate(List*) next;
        bool reserveStatus;
        size_t index;
        Value[] values;
        List* spare;
        ArrayOutput* output;
        void advance(){next(&this);}
        void accept(Value value){
            if(literal is null){
                if(!index && !values.length)values.length=expressions.length+reserveStatus;
                values[index+reserveStatus]=value;
            }else if(output !is null){
                ScalarBuffer.storeLiteral(*output,values,index,value);
            }else if(index<literal.elementSpreads.length && literal.elementSpreads[index]){
                enforce(value.kind==ValueKind.array,"Array spread requires an array value");
                values~=value.arrayValue;
            }else values~=value;
            ++index;
            task.push(CoroutineFrame(&advance,null,null,task.node,task.role));
        }
    }
    Spares!List spareList;
    static struct Invocation {
        CoroutineState task;
        Value fn;
        Value[] args;
        void delegate(Value) done;
        CallSite caller;
        void delegate(Invocation*) start;
        Value receiver;
        Invocation* spare;
        ArrayOutput* output;
        void advance(){ start(&this); }
        void takeResult(Value value){ receiver=value; }
        void restore(){ task.evaluation.thisContextStack.pop(); }
        void finish(){ restore();start(&this); }
    }
    Spares!Invocation spareInvocation;
    static struct Call {
        CoroutineState task;
        Environment env;
        Expression[] expressions;
        string[] names;
        CallSite caller;
        void delegate(Value) done;
        void delegate(Call*,Value) start;
        void delegate(Call*) next;
        GetExpression member;
        Value receiver, fn;
        bool lazyReceiver, prefixed;
        size_t index, offset;
        Value[] values;
        size_t[] positions;
        // Owned by this activation, also while an argument is suspended.
        size_t[4] shortPositions;
        CallableValue namedTarget;
        Call* spare;
        Step* output;
        void ready(Value value) { start(&this,value); }
        void advance() { next(&this); }
        void accept(Value value) {
            values[names.length ? positions[index] : index + prefixed] = value;
            ++index;
            task.push(CoroutineFrame(&advance,null,null,task.node,task.role));
        }
    }
    Spares!Call spareCall;
    static struct Step {
        CoroutineState task;
        Statement stmt;
        Environment env;
        void delegate(ExecutionResult) done;
        void delegate(Step*, Value) run;
        bool waiting, discarded, exposing, freshResult, unpacking;
        Step* spare;
        ArrayOutput* output;
        void advance() { run(&this,Value.init); }
        void resume(Value result) { run(&this,result); }
        void suspend(Value[] output) {
            task.response=output;
            task.suspended=true;
            stmt=null;
            env=null;
            task.push(CoroutineFrame(&advance,null,null,task.node,task.role));
        }
    }
    Spares!Step spareStep;
    static struct Sequence {
        CoroutineState task;
        Statement[] body;
        size_t index;
        Environment env;
        bool release;
        void delegate(ExecutionResult) done;
        void delegate(Sequence*, ExecutionResult) next;
        Sequence* spare;
        bool discarded;
        void finish(ExecutionResult result) { next(&this,result); }
    }
    static struct Binary {
        CoroutineState task;
        Environment env;
        Expression left, right;
        string op;
        void delegate(Value) done;
        void delegate(ExecutionResult) assigned;
        void delegate(Binary*, Value) run;
        enum Stage { left, right, store }
        Stage stage;
        Value lhs;
        Binary* spare;
        ScalarBuffer scalars;
        bool append, singleton;
        void resume(Value value) { run(&this,value); }
    }
    Spares!Binary spareBinary;
    Read* spareRead;
    // Only used after argument evaluation by a synchronous generated
    // conversion. Suspendable literals still have their own pending slot.
    ArrayOutput callOutput;
    ArrayOutput* spareOutput;
    ArrayOutput* takeOutput(){
        auto result = spareOutput;
        if(result is null) return new ArrayOutput;
        spareOutput = null;
        return result;
    }
    Spares!Sequence spareSequence;
    private CoroutineFrame[] frames;
    private size_t frameCount;
    void push(CoroutineFrame frame){
        if(frameCount==frames.length)frames.length=frameCount==0?8:frameCount*2;
        frames[frameCount++]=frame;
    }
    CoroutineFrame pop(){
        assert(frameCount>0);
        auto frame=frames[--frameCount];frames[frameCount]=CoroutineFrame.init;return frame;
    }
    bool hasFrames(){return frameCount!=0;}
    // 先頭の成否を含む最終サイズで確保し、再開ごとに別の配列を返す。
    void returned(Value value){
        response.length=2;
        response[1]=value;
    }
    void closeContext(){
        // 状態照会用のハンドルから終了したシーンや親モジュールを保持し続けない。
        dead=true;failed=true;errorMessage="Module context is closed";
        releaseExecution();context=null;
    }
    void releaseExecution(){
        spareInvocation=typeof(spareInvocation).init;
        spareList=typeof(spareList).init;
        spareCall=typeof(spareCall).init;
        spareBinary=typeof(spareBinary).init;
        spareRead=null;
        callOutput=ArrayOutput.init;
        spareOutput=null;
        spareSequence=typeof(spareSequence).init;
        spareStep=typeof(spareStep).init;
        spareDelivery=null;spareResult=null;frames=null;frameCount=0;entryFunction=Value.init;pendingArgs=null;
        node=null;role=null;evaluation=EvaluatorContext.init;
    }
}

package mixin template CoroutineImplementation() {
    private size_t nextCoroutineId=1;
    private CoroutineState[size_t] coroutines;
    // Finished script handles only need to observe close. One shared flag per
    // context replaces a strong reference to every completed execution.
    private bool*[ModuleContext] finishedContexts;
    private CallableValue coroutineYieldable, coroutineResume;
    private EvaluatorContext* stacklessContext;
    private void* stacklessHostFiber;
    private CoroutineState activeCoroutine(){return cast(CoroutineState)evaluatorContext.activeCoroutine;}
    // エンジン自体を完了済みハンドルから保持せず、別エンジンとの混用も拒否する。
    private Object coroutineOwner;
    package(dua) Value createCoroutine(Value fn){
        return coroutineHandle(newCoroutine(fn,false));
    }
    package(dua) size_t registerCoroutine(Value fn){
        return newCoroutine(fn,true).id;
    }
    private CoroutineState newCoroutine(Value fn,bool byId){
        enforce(fn.kind==ValueKind.function_,"coroutine.create(callback) expects function");
        if(coroutineOwner is null)coroutineOwner=new Object;
        auto state=new CoroutineState;
        state.ownerToken=coroutineOwner;
        state.context=currentModuleContext();state.entryFunction=fn;
        state.evaluation.moduleContext=state.context;
        state.evaluation.activeCoroutine=state;
        state.byId=byId;
        // 通常のスクリプトではハンドルだけで寿命が決まる。ID で操作するランナーと
        // close 時に実行環境を切り離す必要があるモジュールだけを登録する。
        if(byId || state.context !is null){
            state.id=nextCoroutineId++;
            coroutines[state.id]=state;
        }
        return state;
    }
    private Value coroutineHandle(CoroutineState state){
        auto handle=Value.from(cast(Value[string])null);
        handle.setCoroutineState(state);
        return handle;
    }
    package(dua) CoroutineState requireCoroutineState(Value handle){
        enforce(handle.kind==ValueKind.table,"Coroutine handle must be a table");
        auto state=cast(CoroutineState)handle.coroutineState;
        enforce(state !is null,"Invalid coroutine handle");
        enforce(state.ownerToken is coroutineOwner && (!state.abandoned || state.running),"Unknown coroutine handle");
        return state;
    }
    package(dua) CoroutineState requireCoroutineState(size_t id){
        auto state=id in coroutines;enforce(state !is null,"Unknown coroutine handle");return *state;
    }
    private void closeCoroutines(ModuleContext ended){
        size_t[] finished;
        foreach(id,state;coroutines){
            if(state.context !is null&&state.context.belongsTo(ended)&&!state.running){
                state.closeContext();
                if(!state.byId)finished~=id;
            }
        }
        foreach(id;finished)coroutines.remove(id);
        ModuleContext[] closed;
        foreach(context,flag;finishedContexts)if(context.belongsTo(ended)){
            *flag=true;
            closed~=context;
        }
        foreach(context;closed)finishedContexts.remove(context);
    }
    // Scene.exit用。実行中の自己exitは次のyield/returnまで進み、その後だけを破棄します。
    package(dua) void discardCoroutine(Value handle){discardCoroutine(requireCoroutineState(handle));}
    package(dua) void discardCoroutine(size_t id){discardCoroutine(requireCoroutineState(id));}
    private void discardCoroutine(CoroutineState state){
        state.abandoned=true;
        if(!state.running){
            state.dead=true;state.releaseExecution();state.context=null;
            if(state.id)coroutines.remove(state.id);
        }
    }
    package(dua) Value resumeCoroutine(Value handle,Value[] args){return resumeCoroutine(requireCoroutineState(handle),args);}
    package(dua) Value resumeCoroutine(size_t id,Value[] args,bool skipWaitResult=false){
        return resumeCoroutine(requireCoroutineState(id),args,skipWaitResult);
    }
    private Value resumeCoroutine(CoroutineState state,Value[] args,bool skipWaitResult=false,
        Value[] privateResult=null){
        if(state.running)return Value.fromOwnedArray([Value.from(false),Value.from("cannot resume running coroutine")]);
        if((state.context !is null&&!state.context.alive)
            || (state.contextClosed !is null && *state.contextClosed)){
            state.closeContext();
            if(!state.byId)coroutines.remove(state.id);
        }
        if(state.dead)return Value.fromOwnedArray([Value.from(false),Value.from(state.failed?state.errorMessage:"cannot resume dead coroutine")]);
        auto previous=stacklessContext;auto previousFiber=stacklessHostFiber;
        auto previousExecution=executingCoroutine;auto previousExecutionFiber=executingHostFiber;
        auto options=evaluatorContext.currentRunOptions;
        stacklessContext=&state.evaluation;stacklessHostFiber=cast(void*)Fiber.getThis();
        executingCoroutine=state;executingHostFiber=stacklessHostFiber;
        state.evaluation.currentRunOptions=options;state.evaluation.executedSteps=0;
        state.evaluation.lastErrorStack=null;
        // The initial invocation may retain its arguments. Subsequent yield
        // expressions consume only the first incoming value, by value.
        Value[] incoming;
        if (state.started && args.length)
        {
            incoming = argumentPool.take(1);
            incoming[0] = args[0];
        }
        state.pendingArgs = state.started ? incoming : args.dup;
        state.running=true;state.suspended=false;
        // Only wrap and immediate unpacking can lend a cleared pair. Public
        // results stay independent. Multiple yields replace the pair with
        // their own list. A wait leaves the second slot null.
        state.response=privateResult;
        scope(exit){
            // 返却済みの配列や再開引数を、状態照会用のハンドルに残さない。
            state.pendingArgs=null;state.response=null;
            if (incoming.length) argumentPool.release(incoming);
            state.running=false;stacklessContext=previous;stacklessHostFiber=previousFiber;
            executingCoroutine=previousExecution;executingHostFiber=previousExecutionFiber;
            if(state.abandoned){
                state.dead=true;state.releaseExecution();state.context=null;
                if(state.id)coroutines.remove(state.id);
            }else if(state.context !is null&&!state.context.alive){
                // コールバック内で閉じた場合は、この回の返却値を確定した後に破棄します。
                state.closeContext();
                if(!state.byId)coroutines.remove(state.id);
            }else if(state.dead && !state.byId && state.context !is null){
                auto flag=state.context in finishedContexts;
                if(flag is null){
                    state.contextClosed=new bool;
                    finishedContexts[state.context]=state.contextClosed;
                }else state.contextClosed=*flag;
                state.context=null;
                coroutines.remove(state.id);
            }
        }
        if(!state.started){
            state.started=true;
            coInvokeCallable(state,state.entryFunction,state.pendingArgs,&state.returned);
        }
        while(state.hasFrames()&&!state.suspended){
            auto frame=state.pop();state.node=frame.node;state.role=frame.role;
            try frame.advance();
            catch(Exception error){
                auto node=state.node;
                error=withSourceContext(error,evaluatorContext.sourceName,state.role.length?state.role:"coroutine",
                    node is null?0:node.line,node is null?0:node.column,
                    node is null?DiagnosticPosition.hidden:DiagnosticPosition.exact);
                evaluatorContext.lastErrorStack=evaluatorContext.callStack.snapshot();
                bool caught;
                while(state.hasFrames()){
                    auto pending=state.pop();
                    if(pending.unwind !is null)
                    {
                        auto previousUnwinding = evaluatorContext.unwindingException;
                        evaluatorContext.unwindingException = error;
                        try pending.unwind();
                        catch (Exception cleanup)
                        {
                            if (cast(ExecutionLimitException) error is null)
                            {
                                if (cleanup !is error) cleanup.next = error;
                                error = cleanup;
                            }
                        }
                        finally evaluatorContext.unwindingException = previousUnwinding;
                    }
                    if(pending.rescue !is null&&cast(ExecutionLimitException)error is null){
                        // catch本体の開始も次の実行フレームへ戻し、そこでの例外を
                        // 外側のtryで捕捉できるようにします。
                        coRescue(state,pending.rescue,error);caught=true;break;
                    }
                }
                if(!caught){state.failed=true;state.failure=error;state.errorMessage=error.msg;state.dead=true;break;}
            }
        }
        if(!state.hasFrames())state.dead=true;
        if(state.dead)state.releaseExecution();
        if(state.failed)return Value.fromOwnedArray([Value.from(false),Value.from(state.errorMessage)]);
        // Snapshot every result before valueCopy can re-enter the interpreter.
        auto result=state.response;
        // ID ランナーが空の待機結果を捨てる場合だけ [true] の確保を省く。
        // yield の値・失敗・終了時とスクリプト側の resume の形式は変えない。
        if(skipWaitResult && !state.dead && !result.length)return Value.nullValue();
        if(!result.length)result.length=1;
        result[0]=Value.from(true);
        return Value.fromOwnedArray(result);
    }
    // 捕捉用クロージャは実際に catch へ分岐した時だけ作る。
    private void coRescue(CoroutineState state,void delegate(Exception) rescue,Exception error){
        coPush(state,(){rescue(error);});
    }
    private Value coroutineStatus(Value handle){
        auto state=requireCoroutineState(handle);
        // 既存の公開status文字列とresumeの成功boolを保持します。
        return Value.from(state.dead?"dead":state.running?"running":"suspended");
    }
    private Value currentCoroutineHandle(){
        auto current=activeCoroutine;
        if(current is null)return Value.nullValue();
        if(current.ownerToken is coroutineOwner)return coroutineHandle(current);
        return Value.nullValue();
    }
    private Value yieldFromScript(Value[] values){
        enforce(evaluatorContext.finallyDepth == 0, "Cannot yield during finally cleanup");
        enforce(activeCoroutine !is null,"yield can only be used inside a running coroutine");
        // 同期DコールバックのDスタックを暗黙に中断・再実行してはいけません。
        enforce(false,"Cannot yield across a synchronous native callback boundary");
        assert(0);
    }
    private void installCoroutineLibrary()
    {
        Value[string] library;
        library["create"] = Value.fromFunction(new NativeCallable("coroutine.create", (scope const(Value)[] args) {
            enforce(args.length == 1, "coroutine.create(callback) expects one argument");
            return createCoroutine(cast(Value) args[0]);
        }));
        library["resume"] = Value.fromFunction(new NativeCallable("coroutine.resume", (scope const(Value)[] args) {
            enforce(args.length >= 1, "coroutine.resume(co, ...) expects at least one argument");
            return resumeCoroutine(cast(Value) args[0], cast(Value[]) args[1 .. $]);
        }));
        coroutineResume=library["resume"].functionValue;
        library["status"] = Value.fromFunction(new NativeCallable("coroutine.status", (scope const(Value)[] args) {
            enforce(args.length == 1, "coroutine.status(co) expects one argument");
            return coroutineStatus(cast(Value) args[0]);
        }));
        library["running"] = Value.fromFunction(new NativeCallable("coroutine.running", (scope const(Value)[] args) {
            enforce(args.length == 0, "coroutine.running() takes no arguments");
            return currentCoroutineHandle();
        }));
        library["isyieldable"] = Value.fromFunction(new NativeCallable("coroutine.isyieldable", (scope const(Value)[] args) {
            enforce(args.length == 0, "coroutine.isyieldable() takes no arguments");
            // 同期Dからの再入では中断できません。直接のDua呼出しはcoInvokeが扱います。
            return Value.from(false);
        }));
        coroutineYieldable=library["isyieldable"].functionValue;
        library["wrap"] = Value.fromFunction(NativeCallable.borrowing("coroutine.wrap", (scope const(Value)[] args) {
            enforce(args.length == 1, "coroutine.wrap(callback) expects one argument");
            auto handle = createCoroutine(cast(Value) args[0]);
            return Value.fromFunction(NativeCallable.borrowing("coroutine.wrapped", (scope const(Value)[] callArgs) {
                auto pair = argumentPool.take(2);
                scope(exit) argumentPool.release(pair);
                auto resumed = resumeCoroutine(requireCoroutineState(handle), cast(Value[]) callArgs, false, pair);
                enforce(resumed.kind == ValueKind.array && resumed.arrayValue.length >= 1,
                    "coroutine.wrap resume failed");
                if (!resumed.arrayValue[0].truthy())
                {
                    // wrapは失敗を再送出するため、呼出元で元の位置を置き換えません。
                    auto failure = requireCoroutineState(handle).failure;
                    if (failure !is null) throw failure;
                    enforce(false, resumed.arrayValue.length > 1
                        ? resumed.arrayValue[1].toHostString() : "coroutine.wrap failure");
                }
                return resumed.arrayValue.length > 1 ? resumed.arrayValue[1] : Value.nullValue();
            }));
        }));
        // create retains a Value, resume snapshots pending arguments, and
        // status only inspects the handle. None retains the caller's slice.
        static foreach (name; ["create", "resume", "status"])
            (cast(NativeCallable) library[name].functionValue).borrowsArguments = true;
        globals.define("coroutine", Value.from(library));
    }

}
