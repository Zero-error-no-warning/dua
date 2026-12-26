module dua.coroutineCalls;
import dua.ast;
import dua.value;
import dua.evaluator;
import dua.execution;
import dua.coroutine;
import dua.coroutineInterop;
import std.exception : enforce;
import std.format : format;

package mixin template StacklessCalls() {
    private void coForce(CoroutineState task,Value value,CoValue done){
        coPush(task,(){
            if(value.kind==ValueKind.function_){
                if(auto checked=cast(CheckedLazyArgument)value.functionValue){
                    coForce(task,checked.argument,(Value result){
                        coNative(task,(){result=prepareContainerValue(result,checked.type);enforce(valueMatchesType(result,checked.type),"Lazy argument expected "~checked.type);});
                        coValue(task,done,result);
                    });return;
                }
                if(auto expression=cast(ExpressionArgument)value.functionValue){
                    expression.closure.validateModuleLifetime();
                    auto scope_=enterModuleContext(expression.context);
                    auto source=evaluatorContext.sourceName,text=evaluatorContext.sourceText,module_=evaluatorContext.moduleName;
                    auto hasText=evaluatorContext.hasSourceText;
                    auto oldThis=evaluatorContext.thisContextStack;
                    evaluatorContext.sourceName=expression.sourceName;evaluatorContext.sourceText=expression.sourceText;
                    evaluatorContext.hasSourceText=expression.hasSourceText;evaluatorContext.moduleName=expression.moduleName;
                    evaluatorContext.thisContextStack=typeof(oldThis).init;
                    foreach(item;expression.thisStack)evaluatorContext.thisContextStack.push(item);
                    Value result;
                    void restore(){
                        evaluatorContext.sourceName=source;evaluatorContext.sourceText=text;evaluatorContext.moduleName=module_;
                        evaluatorContext.hasSourceText=hasText;evaluatorContext.thisContextStack=oldThis;leaveModuleContext(scope_);
                    }
                    coPush(task,(){restore();coValue(task,done,result);},&restore);
                    coEvaluate(task,expression.expression,expression.closure,(Value value){result=value;});return;
                }
                if(cast(DeferredArgument)value.functionValue !is null){
                    coNative(task,(){value=forceArgument(value);});
                }
            }
            coValue(task,done,value);
        });
    }
    // 呼出先、レシーバ、評価済みの引数を同じ継続に置く。中断や再入の間は共有しない。
    private void coCall(CoroutineState task,Expression callee,Expression[] expressions,Environment env,
        CallSite caller,CoValue done,string[] names=null,CoroutineState.Step* output=null)
    {
        auto frame=task.spareCall.take();
        auto get=cast(GetExpression)callee;
        *frame=CoroutineState.Call(task,env,expressions,names,caller,done,&coCalleeReady,&coArguments,get);
        frame.output=output;
        if(get !is null){
            if(!get.nullConditional&&!get.withMember)if(auto ufcs=resolveUfcs(get.memberName,env))if(ufcs.functionValue.lazyParameter(0)){
                auto known=unevaluatedCallable(get.target,env);
                auto member=known.isFieldAggregate?known.findMember(get.memberName):null;
                if(member is null){
                    auto type=unevaluatedType(get.target,env);
                    import std.algorithm : canFind;
                    enforce(known.isFieldAggregate||["int","long","uint","ulong","float","double","bool","string","array"].canFind(type),
                        "Cannot resolve lazy UFCS receiver without evaluation; use an explicit function call");
                    auto fn=*ufcs;
                    frame.fn=fn;
                    frame.receiver=Value.fromFunction(new ExpressionArgument(this,env,get.target));
                    frame.offset=1;
                    frame.lazyReceiver=true;
                    coPush(task,&frame.advance);
                    return;
                }
            }
            coEvaluate(task,get.target,env,&frame.ready);
        }else coEvaluate(task,callee,env,&frame.ready);
    }
    private void coCalleeReady(CoroutineState.Call* frame,Value value)
    {
        auto get=frame.member;
        if(get is null)frame.fn=value;
        else {
            if(get.nullConditional && value.isNullReference){
                coValue(frame.task,frame.done,Value.nullValue());
                frame.task.spareCall.put(frame);
                return;
            }
            frame.receiver=value;
            if(value.isFieldAggregate)if(auto method=value.findMember(get.memberName))frame.fn=*method;
            if(frame.fn.kind==ValueKind.null_&&!get.withMember)
                if(auto ufcs=resolveUfcs(get.memberName,frame.env)){frame.fn=*ufcs;frame.offset=1;}
        }
        coPush(frame.task,&frame.advance);
    }
    private void coArguments(CoroutineState.Call* frame)
    {
        auto index=frame.index;
        auto callee=frame.fn;
        auto offset=frame.offset;
        // 位置引数では引数式の副作用で opCall / __call が入れ替わることがある。
        if((frame.names.length ? !index : index<frame.expressions.length) && callee.isFieldAggregate){
            if(auto method=callee.findMember("opCall"))callee=*method;
            else {Value method;if(lookupMetamethod(callee,"__call",method)){callee=method;++offset;}}
        }
        if(!index){
            if(frame.names.length){
                auto plan=namedArgumentPlan(callee,frame.names,offset,frame.shortPositions[]);
                frame.namedTarget=callee.functionValue;
                frame.offset=offset;
                frame.positions=plan.positions;
                frame.values=plan.values;
            }else{
                frame.prefixed = frame.member is null && offset != 0;
                frame.values = positionalArguments(frame.prefixed ? callee : frame.fn,
                    frame.expressions.length + frame.prefixed);
            }
        }
        if(index==frame.expressions.length){
            coDispatchCall(frame);
            frame.task.spareCall.put(frame);
            return;
        }
        auto target=frame.names.length ? frame.namedTarget :
            (callee.kind==ValueKind.function_ ? callee.functionValue : null);
        auto position=(frame.names.length ? frame.positions[index] : index)+offset;
        auto expr=frame.expressions[index];
        if(target !is null && target.refParameter(position))
            frame.accept(referenceCallArgument(expr,frame.env));
        else if(target !is null && target.lazyParameter(position))
            frame.accept(Value.fromFunction(new ExpressionArgument(this,frame.env,expr)));
        else coEvaluate(frame.task,expr,frame.env,&frame.accept);
    }
    // A child script call can suspend and perform calls of its own. Lend
    // the task's result slot only to recognised synchronous callees.
    private ArrayOutput* coCallOutput(CoroutineState.Call* frame, Value fn, bool indirect=false)
    {
        if(frame is null)return null;
        auto step=frame.output;
        if(step is null || fn.kind!=ValueKind.function_)return null;
        // A table can change its call target while arguments are evaluated.
        if(indirect ? !fn.returnsFreshStruct : frame.prefixed)return null;
        if(step.unpacking){
            if(fn.functionValue !is coroutineResume)return null;
            step.output=&frame.task.callOutput;
            step.output.unpacking=true;
            return step.output;
        }
        auto native=cast(NativeCallable)fn.functionValue;
        const local=step.discarded && !step.exposing && !step.stmt.isExported;
        if(fn.returnsFreshStruct || (native !is null && native.fieldOrder!=NativeCallable.FieldOrder.unknown)){
            if(!local)return null;
        }else{
            // Preserve the existing direct, typed array conversion path.
            if(frame.member !is null || ScalarData.elementKind(step.stmt.declaredType)==ValueKind.null_)return null;
            auto host=cast(ReflectedCallable)fn.functionValue;
            if(!(native !is null && native.standardIota) && !(host !is null && host.supportsOutput))return null;
            if(!local){step.freshResult=true;return null;}
        }
        step.output=&frame.task.callOutput;
        step.output.target=step.stmt.declaredType;
        return step.output;
    }
    private void coDispatchCall(CoroutineState.Call* frame)
    {
        auto task=frame.task, get=frame.member, env=frame.env;
        auto done=frame.done, caller=frame.caller;
        auto args=frame.values;
        auto fn=frame.fn;
        if(get is null){
            // 評価専用の引数配列を渡す。保持され得るホスト引数は再利用しない。
            auto output=coCallOutput(frame,fn);
            if(args.length && fn.kind==ValueKind.function_)
                coInvoke!true(task,fn,args,done,caller,Value.init,output);
            else if(output !is null)
                coInvoke(task,fn,args,done,caller,Value.init,output);
            else if(frame.prefixed)coInvokeCallable(task,fn,args[1..$],done,caller,args,frame);
            else coInvokeCallable(task,fn,args,done,caller,null,frame);
            return;
        }
        auto receiver=frame.receiver;
        if(frame.lazyReceiver){coInvoke!true(task,fn,prefixedArguments(fn,receiver,args),done,caller);return;}
        enforce(receiver.kind!=ValueKind.null_,"Cannot call member '"~get.memberName~"' on null");
        if(receiver.isFieldAggregate)if(auto method=receiver.findMember(get.memberName)){
            if(method.isFieldAggregate)coInvokeCallable(task,*method,args,done,caller,null,frame);
            else {
                enforce(method.kind==ValueKind.function_,"Property '"~get.memberName~"' exists but is not callable");
                auto output=coCallOutput(frame,*method);
                coInvoke!true(task,*method,args,done,caller,receiver,output);
            }
            return;
        }
        // AA組込メソッドをUFCSより先に処理する既存順序を保ちます。
        if(receiver.kind==ValueKind.associativeArray&&(get.memberName=="keys"||get.memberName=="values"||get.memberName=="length"
            ||get.memberName=="contains"||get.memberName=="remove"||get.memberName=="get")){
            coValue(task,done,coNative(task,()=>callMethodOrUfcs(receiver,get.memberName,args,env,caller,!get.withMember)));return;
        }
        if(!get.withMember)if(auto ufcs=resolveUfcs(get.memberName,env)){
            coInvoke!true(task,*ufcs,prefixedArguments(*ufcs,receiver,args),done,caller);return;
        }
        enforce(false,"No method or UFCS function named '"~get.memberName~"'");
    }
    private void coInvokeCallable(CoroutineState task,Value fn,Value[] args,CoValue done,
        CallSite caller=CallSite.init,Value[] bridge=null,CoroutineState.Call* frame=null)
    {
        if(fn.isFieldAggregate){
            if(auto method=fn.findMember("opCall"))if(method.kind==ValueKind.function_){
                coInvoke(task,*method,args,done,caller,fn,coCallOutput(frame,*method,true));return;
            }
            Value method;if(lookupMetamethod(fn,"__call",method)){
                coInvoke!true(task,method,prefixedArguments(method,fn,args,bridge),done,caller,
                    Value.init,coCallOutput(frame,method,true));return;
            }
        }
        coInvoke(task,fn,args,done,caller);
    }
    private void coInvokeThis(bool fresh=false)(CoroutineState task,Value fn,Value[] args,Value receiver,CoValue done,CallSite caller=CallSite.init){
        assert(receiver.kind!=ValueKind.null_);
        coInvoke!fresh(task,fn,args,done,caller,receiver);
    }
    private void coInvoke(bool ownsArguments=false)(CoroutineState task,Value fn,Value[] args,CoValue done,
        CallSite caller=CallSite.init,Value receiver=Value.init,ArrayOutput* output=null)
    {
        auto frame=task.spareInvocation.take();
        *frame=CoroutineState.Invocation(task,fn,args,done,caller,&coBeginInvocation!ownsArguments,receiver);
        frame.output=output;
        coPush(task,&frame.advance);
    }
    private void coFinishMethod(CoroutineState.Invocation* frame)
    {
        coValue(frame.task,frame.done,frame.receiver);
        frame.task.spareInvocation.put(frame);
    }
    private void coBeginInvocation(bool ownsArguments)(CoroutineState.Invocation* frame)
    {
        auto task=frame.task, fn=frame.fn, args=frame.args, caller=frame.caller, done=frame.done;
        auto output=frame.output;
        scope(failure) if(output !is null) *output=ArrayOutput.init;
        if(frame.receiver.kind!=ValueKind.null_){
            task.evaluation.thisContextStack.push(frame.receiver);
            coPush(task,&frame.finish,&frame.restore);
            fn=fn.withReceiver(frame.receiver);
            // this は評価スタックにある。返却まで入力の参照は残さず、同じ場所に結果を受ける。
            frame.fn=Value.init;
            frame.args=null;
            frame.receiver=Value.init;
            frame.start=&coFinishMethod;
            done=&frame.takeResult;
        }else task.spareInvocation.put(frame);
        enforce(fn.kind==ValueKind.function_,"Only functions are callable");
        if(fn.functionValue is coroutineYieldable){
            enforce(args.length==0,"coroutine.isyieldable() takes no arguments");
            coValue(task,done,Value.from(task.nativeDepth==0));return;
        }
        if(auto wrapper=cast(CoroutineWrapper)fn.functionValue){
            auto target=wrapper.coroutineTarget();
            if(coResumableTarget(target)){
                coWrappedInvocation(task,wrapper,target,args,done,caller);
                return;
            }
        }
        if(auto wait=cast(CoroutineWait)fn.functionValue){
            auto poll=coNative(task,()=>wait.beginWait(args));
            coWait(task,poll,done);return;
        }
        if(auto script=cast(ScriptCallable)fn.functionValue){
            if(script.engine is this){
                static if(ownsArguments) auto copied=Value.fromOwnedArray(args).arrayValue;
                else auto copied=copyValues(args,argumentPool.take(args.length));
                coPrepare(task,script,copied,0,done);return;
            }
        }
        coValue(task,done,coNative(task,()=>invokeFunctionValue!ownsArguments(fn,args,caller,output)));
    }
    private void coWrappedInvocation(CoroutineState task,CoroutineWrapper wrapper,CallableValue target,
        Value[] args,CoValue done,CallSite caller)
    {
        auto frame=nativeContinuations.take();
        *frame=NativeContinuation(this,task,done,null,wrapper);
        coInvoke(task,Value.fromFunction(target),args,&frame.mapped,caller);
    }
    private bool coResumableTarget(CallableValue target){
        if(cast(ScriptCallable)target !is null||cast(CoroutineWait)target !is null)return true;
        if(auto wrapper=cast(CoroutineWrapper)target)return coResumableTarget(wrapper.coroutineTarget());
        return false;
    }
    // Each live wait or result adapter owns its continuation, including
    // nested wrappers. Only a successful delivery returns a cleared frame.
    private static struct NativeContinuation {
        import dua.runtime : ScriptEngine;
        ScriptEngine engine;
        CoroutineState task;
        void delegate(Value) done;
        bool delegate() poll;
        CoroutineWrapper wrapper;
        NativeContinuation* spare;

        void advance(){
            if(!engine.coNative(task,poll)){finish(Value.nullValue());return;}
            task.suspended=true;
            engine.coPush(task,&advance);
        }
        void mapped(Value value){
            auto result=engine.coNative(task,()=>wrapper.coroutineResult(value));
            finish(result);
        }
        void finish(Value result){
            engine.coValue(task,done,result);
            engine.nativeContinuations.put(&this);
        }
    }
    private CoroutineState.Spares!NativeContinuation nativeContinuations;

    private void coWait(CoroutineState task,bool delegate() poll,CoValue done){
        auto frame=nativeContinuations.take();
        *frame=NativeContinuation(this,task,done,poll);
        coPush(task,&frame.advance);
    }
    private void coPrepare(CoroutineState task,ScriptCallable fn,Value[] args,size_t index,CoValue done){
        for(;index<args.length;++index){
            if(fn.lazyParameter(index)||fn.refParameter(index)||args[index].kind!=ValueKind.function_
                || cast(DeferredArgument)args[index].functionValue is null)continue;
            coForceParameter(task,fn,args,index,done);
            return;
        }
        coScript(task,fn,args,done);
    }
    private void coForceParameter(CoroutineState task,ScriptCallable fn,Value[] args,size_t index,CoValue done){
        coForce(task,args[index],(Value value){
            args[index]=value;
            coPrepare(task,fn,args,index+1,done);
        });
    }
    // 各呼出しの環境と診断位置は、戻り値の検査と例外処理が済むまで一緒に保持する。
    private static struct ScriptFrame {
        import dua.runtime : ScriptEngine, ScriptCallable;
        ScriptEngine engine;
        CoroutineState task;
        ScriptCallable fn;
        void delegate(Value) done;
        ContextScope context;
        string source, text, moduleName;
        bool hasText;
        Environment env;
        Value[] args;
        Value result;
        ScriptFrame* spare;

        void bound(){
            engine.argumentPool.release(args);
            args=null;
            engine.coStatements(task,fn.body,env,&returned);
        }
        void returned(ExecutionResult value){
            result=value.returned?value.lastValue:Value.nullValue();
            if(fn.returnType.length)engine.coNative(task,&validateResult);
        }
        void validateResult(){
            result=engine.prepareContainerValue(result,fn.returnType);
            enforce(engine.valueMatchesType(result,fn.returnType),engine.typeMismatchMessage(fn.returnType,
                format("Function '%s' expected return type %s but got %s",fn.debugName,fn.returnType,result.kind)));
        }
        void finish(){
            auto owner=engine, current=task, deliver=done, value=result;
            restore();
            owner.coValue(current,deliver,value.valueCopy());
        }
        void restore(){
            if(env !is null)engine.environmentPool.release(env);
            auto state=context.state;
            state.callStack.pop();
            state.sourceName=source;
            state.sourceText=text;
            state.hasSourceText=hasText;
            state.moduleName=moduleName;
            engine.leaveModuleContext(context);
            engine.scriptFrames.put(&this);
        }
    }
    private CoroutineState.Spares!ScriptFrame scriptFrames;
    private void coScript(CoroutineState task,ScriptCallable fn,Value[] args,CoValue done){
        fn.closure.validateModuleLifetime();
        auto maxDepth=evaluatorContext.currentRunOptions.limits.maxCallDepth;
        enforce(maxDepth==0||evaluatorContext.callStack.length<maxDepth,new CallDepthLimitException(maxDepth));
        auto context=enterModuleContext(fn.moduleContext);
        auto state=context.state;
        auto frame=scriptFrames.take();
        *frame=ScriptFrame(this,task,fn,done,context,state.sourceName,state.sourceText,state.moduleName,state.hasSourceText);
        state.sourceName=fn.sourceName;state.sourceText=fn.sourceText;
        state.hasSourceText=fn.hasSourceText;state.moduleName=fn.moduleName;
        state.callStack.push(fn.debugName);
        coPush(task,&frame.finish,&frame.restore);
        auto supplied=args.length;
        if(fn.parameterDefaults.length){
            enforce(args.length>=fn.requiredArguments&&(fn.variadic||args.length<=fn.parameters.length),
                format("Function '%s' expected %s to %s arguments but got %s",fn.debugName,fn.requiredArguments,
                    fn.variadic?"unlimited":format("%s",fn.parameters.length),args.length));
            auto fixed=fn.variadic?fn.parameters.length-1:fn.parameters.length;
            if(args.length<fixed){auto filled=new Value[fixed];filled[0..args.length]=args[];args=filled;}
        }else enforce(fn.variadic?args.length>=fn.requiredArguments:args.length==fn.parameters.length,
            format("Function '%s' expected %s arguments but got %s",fn.debugName,fn.parameters.length,args.length));
        frame.args=args;
        auto env=frame.env=environmentPool.acquire(fn.closure,fn.callLayout());
        if(fn.parameterDefaults.length&&(fn.repeatedParameterNames||supplied<(fn.variadic?fn.parameters.length-1:fn.parameters.length)||hasOmittedArguments(args))){
            env.pendingBindingLabel="Parameter";foreach(name;fn.parameters)env.reserveDeclaration(name);
        }
        if(hasThisContext())env.define("this",currentThisContext());
        coParameters(task,fn,args,supplied,env,0,&frame.bound);
    }
    private void coParameters(CoroutineState task,ScriptCallable fn,Value[] args,size_t supplied,Environment env,size_t index,void delegate() done){
        // 通常の束縛は中断しない。既定式の評価時だけ未処理の位置を保存する。
        for (; index < fn.parameters.length; ++index) {
            auto name=fn.parameters[index];
            if(fn.refParameter(index)){
                enforce(index<supplied,"Missing required ref argument: "~name);
                bindReferenceParameter(env,name,args[index],fn.parameterTypes[index]);
                continue;
            }
            if(fn.lazyParameter(index)){
                enforce(index<supplied&&!isOmittedArgument(args[index]),"Missing required lazy argument: "~name);
                env.define(name,Value.fromFunction(new CheckedLazyArgument(this,args[index],fn.parameterTypes[index])));
                env.declareType(name,fn.parameterTypes[index]);
                continue;
            }
            if(fn.variadic&&index+1==fn.parameters.length){
                coNative(task,(Value rest){
                    if(index<fn.parameterTypes.length&&(hasLiteralConstraint(fn.parameterTypes[index])||hasNonNullConstraint(fn.parameterTypes[index])||hasContainerConstraint(fn.parameterTypes[index]) || hasFloatingPromotion(fn.parameterTypes[index]))){
                        auto type=fn.parameterTypes[index]~"[]";rest=prepareContainerValue(rest,type);env.define(name,rest,containerValidator(type));
                    }else env.define(name,rest);
                },Value.fromOwnedArray(args[index..$].dup));done();return;
            }
            if(index>=supplied||isOmittedArgument(args[index])){
                enforce(index<fn.parameterDefaults.length&&fn.parameterDefaults[index] !is null,"Missing required argument: "~name);
                coDefaultParameter(task,fn,args,supplied,env,index,done);
                return;
            }
            coNative(task,(Value value){fn.bindValueParameter(env,index,&value);},args[index]);
        }
        done();
    }

    private void coDefaultParameter(CoroutineState task,ScriptCallable fn,Value[] args,size_t supplied,
        Environment env,size_t index,void delegate() done){
        coEvaluate(task,fn.parameterDefaults[index],env,(Value value){
            coNative(task,(){fn.bindValueParameter(env,index,&value);});
            coParameters(task,fn,args,supplied,env,index+1,done);
        });
    }
}
