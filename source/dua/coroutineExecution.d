module dua.coroutineExecution;

import dua.ast;
import dua.value;
import dua.evaluator;
import dua.execution;
import dua.coroutine;
import dua.scope_planner;
import std.exception : enforce;
import std.format : format;

// 続きはこの明示的なフレーム列だけに保持します。advanceから次のフレームを
// 登録して戻るため、Dの呼出しスタックを停止したまま所有しません。
package struct CoroutineFrame {
    void delegate() advance;
    void delegate() unwind;
    void delegate(Exception) rescue;
    AstNode node;
    string role;
}

package mixin template StacklessExecution() {
    private alias CoValue = void delegate(Value);
    private alias CoResult = void delegate(ExecutionResult);

    private void coPush(CoroutineState task, void delegate() action,
        void delegate() unwind=null, void delegate(Exception) rescue=null,
        AstNode node=null,string role="") {
        task.push(CoroutineFrame(action,unwind,rescue,node is null?task.node:node,role.length?role:task.role));
    }
    private alias coValue = coDeliver!Value;
    private alias coResult = coDeliver!ExecutionResult;
    private void coDeliver(T)(CoroutineState task,void delegate(T) done,T value) {
        alias Slot = CoroutineState.Delivery!T;
        static if(is(T==Value)){
            auto delivery=task.spareDelivery;
            task.spareDelivery=null;
        }else{
            auto delivery=task.spareResult;
            task.spareResult=null;
        }
        if(delivery is null)delivery=new Slot;
        *delivery=Slot(task,value,done);
        coPush(task,&delivery.advance);
    }
    private void coScope(CoroutineState task,void delegate() finish) {
        coPush(task,finish,finish);
    }
    private T coNative(T,Args...)(CoroutineState task,scope T delegate(Args) action,Args args) {
        ++task.nativeDepth;
        scope(exit)--task.nativeDepth;
        return action(args);
    }
    private void coStatements(CoroutineState task,Statement[] body,Environment env,
        CoResult done,bool release=false,bool discarded=false) {
        if (!body.length) {
            if (release) environmentPool.release(env);
            coResult(task,done,ExecutionResult.init);
            return;
        }
        if (body.length==1 && !release) {
            coStatement(task,body[0],env,done,discarded);
            return;
        }
        auto seq = task.spareSequence.take();
        *seq = CoroutineState.Sequence(task,body,0,env,release,done,&coNextStatement);
        seq.discarded=discarded;
        coStatement(task,body[0],env,&seq.finish,discarded,body[1..$]);
    }

    private void coNextStatement(CoroutineState.Sequence* seq, ExecutionResult result) {
        auto task = seq.task;
        if (++seq.index < seq.body.length && !result.returned && !result.broke && !result.continued) {
            coStatement(task,seq.body[seq.index],seq.env,&seq.finish,seq.discarded,seq.body[seq.index+1..$]);
            return;
        }
        auto done = seq.done;
        if (seq.release) environmentPool.release(seq.env);
        task.spareSequence.put(seq);
        coResult(task,done,result);
    }
    // 左から順に1要素ずつ渡す。配列リテラルでは spread を適用し、返却・代入の
    // 展開が必要な場合だけ単独の配列値を複製する。
    private void coList(CoroutineState task,Expression[] expressions,Environment env,
        void delegate(Value[]) done,size_t targets=0,ArrayExpression literal=null,CoValue arrayDone=null,
        bool reserveStatus=false,CoroutineState.Step* step=null)
    {
        auto frame=task.spareList.take();
        *frame=CoroutineState.List(task,env,expressions,done,literal,arrayDone,&coNextElement,reserveStatus);
        if(targets>1)frame.values=argumentPool.take(expressions.length);
        if(literal !is null && expressions.length){
            if(step !is null){
                ArrayOutput request;
                request.target=step.stmt.declaredType;
                if(ScalarBuffer.startLiteral(request,literal)){
                    frame.output=step.output=task.takeOutput();
                    *frame.output=request;
                }
            }
            if(frame.output is null && expressions.length>1)frame.values.reserve(expressions.length);
        }
        coPush(task,&frame.advance);
    }
    private void coNextElement(CoroutineState.List* frame)
    {
        auto task=frame.task;
        if(frame.index<frame.expressions.length){
            coEvaluate(task,frame.expressions[frame.index],frame.env,&frame.accept);
            return;
        }
        auto values=frame.values;
        auto done=frame.done, arrayDone=frame.arrayDone;
        task.spareList.put(frame);
        if(arrayDone !is null)coValue(task,arrayDone,Value.fromOwnedArray(values));
        else done(values);
    }
    private void coStatement(CoroutineState task,Statement stmt,Environment env,CoResult done,
        bool discarded=false,Statement[] following=null) {
        auto step = task.spareStep.take();
        *step = CoroutineState.Step(task,stmt,env,done,&coStep);
        step.discarded=discarded || following.length!=0;
        if(following.length){
            if(stmt.kind==Statement.Kind.variableDecl && stmt.names.length==1 && stmt.expressions.length==1
                && (stmt.expressions[0].kind==Expression.Kind.array || stmt.expressions[0].kind==Expression.Kind.call))
                step.exposing=publishesArray(following,stmt.names[0]);
            if(stmt.kind==Statement.Kind.assign && stmt.targets.length==1)
                if(auto get=cast(GetExpression)stmt.targets[0])
                    if(get.memberName=="length")if(auto name=cast(VariableExpression)get.target)
                        step.exposing=publishesArray(following,name.name);
        }
        coPush(task,&step.advance,null,null,stmt,"statement");
    }

    // 単一式の結果待ちでも同じフレームを保持する。中断前に消費した
    // ステップ数や宣言の検査を、再開時に重複させない。
    private void coStep(CoroutineState.Step* step, Value value) {
        auto task = step.task;
        auto stmt = step.stmt;
        auto env = step.env;
        auto done = step.done;
        const discarded=step.discarded, exposing=step.exposing;
        if (!step.waiting) {
            if(stmt.kind!=Statement.Kind.functionDecl && stmt.kind!=Statement.Kind.alias_
                && stmt.kind!=Statement.Kind.tableDecl && stmt.kind!=Statement.Kind.structDecl
                && stmt.kind!=Statement.Kind.import_ && stmt.kind!=Statement.Kind.export_)consumeStep();
            enforce(!stmt.isInstance || env.initializingModule,
                "instance is only allowed in a source module's top-level declarations");
            if(discarded && !exposing && stmt.kind==Statement.Kind.variableDecl)
                if(auto initial=scalarLiteral(stmt,null)){
                    auto declarations=env.sharedDeclarations !is null && !stmt.isInstance ? env.sharedDeclarations : env;
                    coNative(task,()=>declareVariable(stmt,declarations,stmt.names[0],Value.fromOwnedArray(null),initial));
                    task.spareStep.put(step);
                    coResult(task,done,ExecutionResult.init);
                    return;
                }
            Expression expr;
            if (stmt.kind == Statement.Kind.expression) expr = stmt.expression;
            else if (stmt.kind == Statement.Kind.if_) expr = stmt.condition;
            else if (stmt.expressions.length == 1 &&
                (stmt.kind == Statement.Kind.return_ || stmt.kind == Statement.Kind.yield_
                || stmt.kind == Statement.Kind.variableDecl
                || (stmt.kind == Statement.Kind.assign && !stmt.assignmentOperator.length)))
                expr = stmt.expressions[0];
            if (expr !is null) {
                step.waiting = true;
                CoroutineState.Step* request;
                step.unpacking=(stmt.kind==Statement.Kind.variableDecl && stmt.names.length>1)
                    || (stmt.kind==Statement.Kind.assign && stmt.targets.length>1);
                if(step.unpacking){
                    if(expr.kind==Expression.Kind.call)request=step;
                }else if(stmt.kind==Statement.Kind.variableDecl && (expr.kind==Expression.Kind.call
                    || expr.kind==Expression.Kind.array && discarded && !exposing && !stmt.isExported)){
                    if(ScalarData.elementKind(stmt.declaredType)!=ValueKind.null_
                        || (expr.kind==Expression.Kind.call && discarded && !exposing && !stmt.isExported))request=step;
                }
                coEvaluate(task,expr,env,&step.resume,null,request);
                return;
            }
        }
        if (stmt.kind == Statement.Kind.yield_) {
            step.run=&coResumeYield;
            if (stmt.expressions.length>1)
                coList(task,stmt.expressions,env,&step.suspend,0,null,null,true);
            else {
                task.returned(step.waiting ? value : Value.nullValue());
                step.suspend(task.response);
            }
            return;
        }
        auto evaluated = step.waiting;
        auto output = step.output;
        auto freshResult = step.freshResult;
        auto unpacking = step.unpacking;
        task.spareStep.put(step);
        if(unpacking){
            auto count=stmt.kind==Statement.Kind.variableDecl ? stmt.names.length : stmt.targets.length;
            auto values=argumentPool.unpack(value,count,output !is null && output.owned);
            if(output !is null)*output=ArrayOutput.init;
            if(stmt.kind==Statement.Kind.assign)coAssignList(task,stmt.targets,values,env,done);
            else coDeclareList(task,stmt,env,done,values);
            return;
        }
        switch (stmt.kind) {
            case Statement.Kind.expression:
                coResult(task,done,ExecutionResult(value)); return;
            case Statement.Kind.return_:
                if (stmt.expressions.length != 1) break;
                coResult(task,done,ExecutionResult(value,true)); return;
            case Statement.Kind.if_:
                if (value.truthy()) coStatement(task,stmt.body[0],env,done);
                else if (stmt.elseBranch !is null) coStatement(task,stmt.elseBranch,env,done);
                else coResult(task,done,ExecutionResult.init);
                return;
            case Statement.Kind.try_, Statement.Kind.switch_:
                auto branch=branches.take();
                *branch=Branch(this,task,stmt,env,done);
                if(stmt.kind==Statement.Kind.try_)branch.beginTry();
                else coEvaluate(task,stmt.expression,env,&branch.select);
                return;
            case Statement.Kind.block:
                coStatements(task,stmt.body,environmentPool.acquire(env,layoutFor(stmt)),done,true,discarded); return;
            case Statement.Kind.while_, Statement.Kind.for_, Statement.Kind.foreach_:
                auto loop=loops.take();
                *loop=Loop(this,task,stmt,env,done);
                loop.start();
                return;
            case Statement.Kind.break_:
                coResult(task,done,ExecutionResult(Value.nullValue(),false,true)); return;
            case Statement.Kind.continue_:
                coResult(task,done,ExecutionResult(Value.nullValue(),false,false,true)); return;
            case Statement.Kind.variableDecl:
                if (!evaluated) break;
                auto declarations = env.sharedDeclarations !is null && !stmt.isInstance ? env.sharedDeclarations : env;
                scope(exit) if(output !is null){
                    *output=ArrayOutput.init;
                    if(output !is &task.callOutput)task.spareOutput=output;
                }
                auto declared = output is null
                    ? coNative(task,()=>declareVariable(stmt,declarations,stmt.names[0],value,null,freshResult,
                        discarded && !exposing && !stmt.isExported && stmt.expressions[0].kind==Expression.Kind.call))
                    : coNative(task,()=>declareArrayResult(stmt,declarations,value,*output));
                coResult(task,done,ExecutionResult(declared));
                return;
            case Statement.Kind.assign:
                if (evaluated) {
                    if (stmt.targets[0].kind == Expression.Kind.variable) {
                        coNative(task,(){assignTarget(stmt.targets[0],value,env);});
                        coResult(task,done,ExecutionResult(value));
                    } else coAssignList(task,stmt.targets,null,env,done,value,exposing);
                    return;
                }
                if (!stmt.assignmentOperator.length || stmt.target.kind != Expression.Kind.variable) break;
                coOperands(task,env,stmt.target,stmt.expression,stmt.assignmentOperator,null,done,discarded);
                return;
            default: break;
        }
        coComplexStatement(task,stmt,env,done);
    }

    private void coResumeYield(CoroutineState.Step* step,Value) {
        auto task=step.task, done=step.done;
        task.spareStep.put(step);
        coResult(task,done,ExecutionResult(task.pendingArgs.length?task.pendingArgs[0]:Value.nullValue()));
    }

    private void coDeclareList(CoroutineState task,Statement stmt,Environment env,CoResult done,Value[] values) {
        scope(exit) if(stmt.names.length>1)argumentPool.release(values);
        auto declarations=env.sharedDeclarations !is null&&!stmt.isInstance?env.sharedDeclarations:env;
        ExecutionResult result;
        foreach(i,name;stmt.names){
            auto value=i<values.length?values[i]:Value.nullValue();
            result.lastValue=coNative(task,()=>declareVariable(stmt,declarations,name,value));
        }
        coResult(task,done,result);
    }

    private void coComplexStatement(CoroutineState task,Statement stmt,Environment env,CoResult done) {
        final switch(stmt.kind) {
            case Statement.Kind.try_, Statement.Kind.switch_, Statement.Kind.expression,
                Statement.Kind.block, Statement.Kind.if_, Statement.Kind.yield_,
                Statement.Kind.while_, Statement.Kind.for_, Statement.Kind.foreach_,
                Statement.Kind.break_, Statement.Kind.continue_:
                assert(0);
            case Statement.Kind.variableDecl:
                coList(task,stmt.expressions,env,(Value[] values){
                    coDeclareList(task,stmt,env,done,values);
                },stmt.names.length);break;
            case Statement.Kind.return_:
                coList(task,stmt.expressions,env,(Value[] values){
                    auto value=values.length?Value.fromOwnedArray(values):Value.nullValue();
                    coResult(task,done,ExecutionResult(value,true));
                });break;
            case Statement.Kind.assign:
                if(stmt.assignmentOperator.length){
                    coTarget(task,stmt.target,env,(Expression target){
                        coEvaluate(task,target,env,(Value left){
                            coEvaluate(task,stmt.expression,env,(Value right){
                                coBinary(task,stmt.assignmentOperator,left,right,(Value value){
                                    coAssign(task,target,value,env,false,(){coResult(task,done,ExecutionResult(value));});
                                });
                            });
                        });
                    },true);
                }else coList(task,stmt.expressions,env,(Value[] values){coAssignList(task,stmt.targets,values,env,done);},stmt.targets.length);
                break;
            case Statement.Kind.functionDecl:
            case Statement.Kind.alias_:
            case Statement.Kind.tableDecl:
            case Statement.Kind.structDecl:
            case Statement.Kind.import_:
            case Statement.Kind.export_:
                void runDeclaration(Statement declaration){
                    ExecutionResult value;
                    coNative(task,(){value=executeStatement(declaration,env);});
                    coResult(task,done,value);
                }
                if(stmt.metatableReference !is null){
                    // ASTは他の実行と共有するので書き換えず、解決済みmetaだけを渡します。
                    coEvaluate(task,stmt.metatableReference,env,(Value meta){
                        auto declaration=new Statement(stmt.kind);
                        declaration.tupleof=stmt.tupleof;
                        declaration.line=stmt.line;declaration.column=stmt.column;
                        declaration.metatableReference=new LiteralExpression(meta);
                        runDeclaration(declaration);
                    });
                }else runDeclaration(stmt);
                break;
        }
    }
    // The loop owns its progress, not the lifetime of captured iteration scopes.
    // A suspended body keeps the frame until normal completion or unwind.
    private static struct Loop {
        import dua.runtime : ScriptEngine;
        ScriptEngine engine;
        CoroutineState task;
        Statement stmt;
        Environment env;
        void delegate(ExecutionResult) done;
        Environment item;
        Value collection;
        Value[] keys, values;
        long first, last;
        size_t index;
        Loop* spare;
        ScalarBuffer scalars;

        void start(){
            if(stmt.kind==Statement.Kind.foreach_){
                engine.coEvaluate(task,stmt.iterable,env,&iterable,stmt.rangeEnd is null ? &scalars : null);
                return;
            }
            if(stmt.kind==Statement.Kind.for_){
                env=engine.environmentPool.acquire(env,layoutFor(stmt));
                if(stmt.init !is null){
                    engine.coStatement(task,stmt.init,env,&incremented);
                    return;
                }
            }
            engine.coPush(task,&advance);
        }
        void iterable(Value source){
            collection=source;
            enforce(!stmt.reverseIteration || stmt.rangeEnd !is null || source.kind==ValueKind.array,
                "foreach_reverse expects an array or an integer range");
            if(stmt.rangeEnd !is null){
                engine.coEvaluate(task,stmt.rangeEnd,env,&rangeEnd);
                return;
            }
            if(source.kind==ValueKind.array){
                // Keep the original slice length and observe element writes across yields.
                if(scalars !is null)scalars.beginRead();
                else values=source.arrayValue;
            }else if(source.kind==ValueKind.associativeArray){
                auto entries=source.associativeEntries;
                keys.length=values.length=entries.length;
                foreach(i,entry;entries){keys[i]=entry.key.keyCopy();values[i]=cast(Value)entry.value;}
            }else if(source.kind==ValueKind.table){
                auto table=source.tableValue;
                keys.reserve(table.length);
                values.reserve(table.length);
                foreach(key,value;table){keys~=engine.tableKeyToScriptValue(key);values~=value;}
            }else enforce(false,"foreach expects array, associative array, or table");
            engine.coPush(task,&advance);
        }
        void rangeEnd(Value end){
            enforce(collection.kind==ValueKind.integer&&end.kind==ValueKind.integer,"Range foreach bounds must be integers");
            first=collection.integerValue;
            last=end.integerValue;
            engine.coPush(task,&advance);
        }
        void advance(){
            if(stmt.kind!=Statement.Kind.foreach_){
                if(stmt.condition is null)condition(Value.from(true));
                else engine.coEvaluate(task,stmt.condition,env,&condition);
                return;
            }
            bool range=stmt.rangeEnd !is null;
            auto length=scalars is null ? values.length : scalars.length;
            if(range ? first>=last : index==length){finish(ExecutionResult.init);return;}
            item=engine.environmentPool.acquire(env,layoutFor(stmt));
            if(range){
                item.define(stmt.iteratorName,Value.from(stmt.reverseIteration ? last-1 : first));
            }else{
                auto position=stmt.reverseIteration ? length-1-index : index;
                auto value=scalars is null ? values[position] : scalars.at(position);
                if(collection.kind==ValueKind.table){
                    auto key=keys[position].toHostString();
                    if(auto current=key in collection.tableValue)value=*current;
                }
                item.define(stmt.iteratorName,stmt.iteratorSecondName.length
                    ? (collection.kind==ValueKind.array ? Value.from(cast(long)position) : keys[position])
                    : value);
                if(stmt.iteratorSecondName.length)item.define(stmt.iteratorSecondName,value);
            }
            engine.coStatement(task,stmt.body[0],item,&bodyDone,true);
        }
        void condition(Value value){
            if(value.truthy())engine.coStatement(task,stmt.body[0],env,&bodyDone,true);
            else finish(ExecutionResult.init);
        }
        void incremented(ExecutionResult result){
            if(result.returned)finish(result);
            else engine.coPush(task,&advance);
        }
        void bodyDone(ExecutionResult result){
            if(item !is null){
                engine.environmentPool.release(item);
                item=null;
            }
            if(result.returned || result.broke){result.broke=false;finish(result);return;}
            if(stmt.kind==Statement.Kind.for_ && stmt.incrementStatement !is null){
                engine.coStatement(task,stmt.incrementStatement,env,&incremented);
                return;
            }
            if(stmt.kind==Statement.Kind.foreach_){
                if(stmt.rangeEnd is null)++index;
                else if(stmt.reverseIteration)--last;
                else ++first;
            }
            engine.coPush(task,&advance);
        }
        void finish(ExecutionResult result){
            if(scalars !is null)scalars.endRead();
            if(stmt.kind==Statement.Kind.for_)engine.environmentPool.release(env);
            engine.coResult(task,done,result);
            engine.loops.put(&this);
        }
    }
    private CoroutineState.Spares!Loop loops;
    // 分岐の選択中は比較対象を、try では finally を通過するまで本体の結果を保持する。
    private static struct Branch {
        import dua.runtime : ScriptEngine;
        ScriptEngine engine;
        CoroutineState task;
        Statement stmt;
        Environment env;
        void delegate(ExecutionResult) done;
        ExecutionResult result;
        size_t index;
        Branch* spare;

        void finish(){
            engine.coResult(task,done,result);
            engine.branches.put(&this);
        }
        void select(Value value){
            result.lastValue=value;
            engine.coPush(task,&advance);
        }
        void advance(){
            if(index==stmt.switchCases.length){
                result=ExecutionResult.init;
                finish();
                return;
            }
            auto branch=stmt.switchCases[index];
            if(branch.isDefault)executeCase();
            else engine.coEvaluate(task,branch.pattern,env,&compare);
        }
        void compare(Value pattern){
            if(valuesEqual(result.lastValue,pattern))executeCase();
            else {++index;engine.coPush(task,&advance);}
        }
        void executeCase(){
            auto branch=stmt.switchCases[index];
            result=ExecutionResult.init;
            engine.coStatements(task,branch.body,engine.environmentPool.acquire(env,layoutFor(branch)),&caseDone,true);
        }
        void caseDone(ExecutionResult value){
            result=value;
            result.broke=false;
            finish();
        }

        void beginTry(){
            // cleanup はこのフレームを pop した通常経路または unwind の一方だけで呼ぶ。
            if(stmt.finallyBranch !is null)engine.coPush(task,&finishFinally,&cleanup);
            engine.coPush(task,&tryDone,null,stmt.elseBranch is null ? null : &rescue);
            engine.coStatements(task,stmt.body,engine.environmentPool.acquire(env,layoutFor(stmt)),&save,true);
        }
        void save(ExecutionResult value){result=value;}
        void tryDone(){if(stmt.finallyBranch is null)finish();}
        void cleanup(){
            engine.coNative(task,(){engine.executeFinally(stmt.finallyBranch,env,task.evaluation.unwindingException);});
        }
        void finishFinally(){
            cleanup();
            finish();
        }
        void rescue(Exception error){
            Value original=Value.nullValue();string kind="RuntimeError";
            if(auto thrown=cast(ScriptThrownException)error){original=thrown.thrownValue;kind="ScriptError";}
            auto info=Value.from(["kind":Value.from(kind),"message":Value.from(error.msg),"value":original,"stack":engine.stackValues(task.evaluation.lastErrorStack)]);
            auto caught=engine.environmentPool.acquire(env,catchLayoutFor(stmt));caught.define(stmt.name,info);
            if(stmt.finallyBranch !is null)
                engine.coStatements(task,stmt.elseBranch.body,caught,&save,true);
            else {
                engine.coStatements(task,stmt.elseBranch.body,caught,done,true);
                engine.branches.put(&this);
            }
        }
    }
    private CoroutineState.Spares!Branch branches;
}
