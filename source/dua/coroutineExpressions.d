module dua.coroutineExpressions;
import dua.ast;
import dua.value;
import dua.evaluator;
import dua.coroutine;
import dua.scope_planner;
import std.exception : enforce;
import std.format : format;

package mixin template StacklessExpressions() {
    private void coEvaluate(CoroutineState task,Expression expr,Environment env,CoValue done,ScalarBuffer* scalars=null,CoroutineState.Step* output=null) {
        auto read = task.spareRead;
        if (read is null) read = new CoroutineState.Read;
        task.spareRead = null;
        *read = CoroutineState.Read(task,expr,env,done,&coRead);
        if (expr.kind == Expression.Kind.variable) read.scalars = scalars;
        else read.output = output;
        coPush(task,&read.advance,null,null,expr,"expression");
    }

    private void coRead(CoroutineState.Read* read) {
        auto task = read.task;
        auto expr = read.expr;
        auto env = read.env;
        auto done = read.done;
        const variableRead = expr.kind == Expression.Kind.variable;
        auto scalars = variableRead ? read.scalars : null;
        auto output = variableRead ? null : read.output;
        *read = CoroutineState.Read.init;
        task.spareRead = read;
        consumeStep();
        if (expr.kind == Expression.Kind.literal) {
            coValue(task,done,(cast(LiteralExpression)expr).value);
            return;
        }
        if (expr.kind == Expression.Kind.index || expr.kind == Expression.Kind.get) {
            auto frame=accessFrames.take();
            auto index=cast(IndexExpression)expr;
            auto get=cast(GetExpression)expr;
            *frame=AccessFrame(this,task,env,done,index,get);
            bool direct=index is null ? get.memberName=="length" : !index.isSlice && index.indices.length==1;
            coEvaluate(task,index is null ? get.target : index.target,env,&frame.targetReady,direct ? &frame.scalars : null);
            return;
        }
        if (expr.kind == Expression.Kind.table || expr.kind == Expression.Kind.associativeArray) {
            auto frame=literalFrames.take();
            *frame=LiteralFrame(this,task,env,done,cast(TableExpression)expr,cast(AssociativeArrayExpression)expr);
            if(frame.table !is null) coPush(task,&frame.next);
            else {
                frame.result=Value.associativeArray();
                frame.result.reserveAssociative(frame.aa.keys.length);
                frame.next();
            }
            return;
        }
        if (expr.kind == Expression.Kind.array) {
            auto literal=cast(ArrayExpression)expr;
            coList(task,literal.elements,env,null,0,literal,done,false,output);
            return;
        }
        if (expr.kind == Expression.Kind.call) {
            auto call = cast(CallExpression)expr;
            coCall(task,call.callee,call.arguments,env,callSite(call),done,call.argumentNames,output);
            return;
        }
        if (expr.kind == Expression.Kind.binary) {
            auto binary = cast(BinaryExpression)expr;
            coOperands(task,env,binary.left,binary.right,binary.operatorSymbol,done);
            return;
        }
        if (expr.kind != Expression.Kind.variable) {
            coComposite(task,expr,env,done);
            return;
        }
        auto variable = cast(VariableExpression)expr;
        auto value=env.get(variable.name,variable.slots,scalars,true);
        if (value.kind==ValueKind.function_ && cast(DeferredArgument)value.functionValue !is null)
            coForce(task,value,done);
        else coValue(task,done,value);
    }

    // Casts, choices, with and unary expressions each await exactly one
    // operand. Their pending state lives across yield, not on the host stack.
    private static struct OperandFrame {
        import dua.runtime : ScriptEngine;
        ScriptEngine engine;
        CoroutineState task;
        Expression expr;
        Environment env;
        void delegate(Value) done;
        OperandFrame* spare;

        void ready(Value value){
            auto run=engine, current=task, node=expr, scope_=env, deliver=done;
            run.operandFrames.put(&this);
            if(auto choice=cast(TernaryExpression)node){
                run.coEvaluate(current,value.truthy()?choice.whenTrue:choice.whenFalse,scope_,deliver);
            }else if(auto context=cast(WithExpression)node){
                enforce(value.isFieldAggregate,"with target must be a table, struct or reflected object");
                auto local=new Environment(scope_);
                local.define(context.bindingName,value);
                run.coEvaluate(current,context.body,local,deliver);
            }else if(auto conversion=cast(CastExpression)node){
                auto result=run.coNative(current,()=>run.castValue(value,conversion.targetType,conversion.checkedConversion));
                run.coValue(current,deliver,result);
            }else{
                auto op=(cast(UnaryExpression)node).operatorSymbol;
                Value method;
                auto name=op=="-"?"opUnary-":op=="!"?"opUnary!":"opUnary"~op;
                if(value.isFieldAggregate && run.lookupMetamethod(value,name,method))
                    run.coInvoke!true(current,method,run.positionalArguments(method,value),deliver);
                else if(op=="-")run.coValue(current,deliver,value.kind==ValueKind.integer?Value.from(-value.integerValue):Value.from(-value.toFloat()));
                else if(op=="!")run.coValue(current,deliver,Value.from(!value.truthy()));
                else if(op=="new")run.coValue(current,deliver,run.coNative(current,()=>run.instantiateModuleValue(value)));
                else enforce(false,"Unsupported unary operator '"~op~"'");
            }
        }
    }
    private CoroutineState.Spares!OperandFrame operandFrames;

    private void coComposite(CoroutineState task,Expression expr,Environment env,CoValue done) {
        Expression input;
        if(auto fn=cast(FunctionExpression)expr){
            coValue(task,done,Value.fromFunction(new ScriptCallable("anonymous",this,env,
                fn.parameters,fn.variadic,fn.body,fn.parameterTypes,fn.returnType,layoutFor(fn),
                fn.line,fn.column,fn.parameterDefaults,fn.parameterLazy,fn.parameterRef)));
            return;
        }
        if(auto unary=cast(UnaryExpression)expr){
            if(unary.operatorSymbol=="$"){
                enforce(evaluatorContext.indexLengthStack.length>0,"$ is only available inside index expressions");
                coValue(task,done,Value.from(evaluatorContext.indexLengthStack.top()));
                return;
            }
            input=unary.operand;
        }else if(auto choice=cast(TernaryExpression)expr)input=choice.condition;
        else if(auto conversion=cast(CastExpression)expr)input=conversion.operand;
        else if(auto context=cast(WithExpression)expr)input=context.target;
        else assert(0);
        auto frame=operandFrames.take();
        *frame=OperandFrame(this,task,expr,env,done);
        coEvaluate(task,input,env,&frame.ready);
    }
    // 左辺の評価後は右辺、複合代入の場合は書き戻しまで同じ状態を使う。
    private void coOperands(CoroutineState task, Environment env, Expression left,
        Expression right, string op, CoValue done, CoResult assigned = null, bool discarded = false)
    {
        auto frame = task.spareBinary.take();
        *frame = CoroutineState.Binary(task,env,left,right,op,done,assigned,&coOperandReady);
        frame.append=discarded && op=="~" && assigned !is null && left.kind==Expression.Kind.variable;
        coEvaluate(task,left,env,&frame.resume,frame.append ? &frame.scalars : null);
    }

    private void coOperandReady(CoroutineState.Binary* frame, Value value)
    {
        auto task = frame.task;
        auto op = frame.op;
        auto env = frame.env;
        auto done = frame.done;
        auto assigned = frame.assigned;
        auto stage = frame.stage;
        alias Stage = CoroutineState.Binary.Stage;
        if (stage == Stage.left && (assigned !is null || (op != "is" && op != "??"
            && !(op == "&&" && !value.truthy()) && !(op == "||" && value.truthy())))) {
            frame.lhs = value;
            if(frame.scalars !is null)frame.scalars.beginRead();
            frame.stage = Stage.right;
            auto single=frame.append && value.kind==ValueKind.array ? singleSuffix(frame.right) : null;
            frame.singleton=single !is null;
            coEvaluate(task,frame.singleton ? single : frame.right,env,&frame.resume);
            return;
        }
        auto lhs = frame.lhs;
        if (stage == Stage.right && assigned !is null) {
            if(frame.append && lhs.kind==ValueKind.array){
                auto pending=frame.scalars;
                if(pending !is null)pending.endRead();
                if(appendScalars(cast(VariableExpression)frame.left,env,pending,value,frame.singleton)){
                    task.spareBinary.put(frame);
                    coResult(task,assigned,ExecutionResult.init);
                    return;
                }
                if(pending !is null)lhs.arrayValue=pending.publish();
            }
            frame.stage = Stage.store;
            frame.lhs = Value.init;
            coBinary(task,op,lhs,value,&frame.resume);
            return;
        }
        auto left = frame.left;
        auto right = frame.right;
        task.spareBinary.put(frame);
        final switch (stage) {
            case Stage.left:
                if (op == "is") coValue(task,done,Value.from(valueIsType(value,(cast(VariableExpression)right).name)));
                else if (op == "??") {
                    if (value.isNullReference) coEvaluate(task,right,env,done);
                    else coValue(task,done,value);
                } else coValue(task,done,Value.from(op == "||"));
                break;
            case Stage.right:
                if (op == "&&" || op == "||") coValue(task,done,Value.from(value.truthy()));
                else coBinary(task,op,lhs,value,done);
                break;
            case Stage.store:
                coNative(task,(){assignTarget(left,value,env,false);});
                coResult(task,assigned,ExecutionResult(value));
                break;
        }
    }

    private void coBinary(CoroutineState task,string op,Value left,Value right,CoValue done) {
        Value method;
        if(left.isFieldAggregate&&lookupMetamethod(left,binaryOperatorSlot(op,false),method)){coInvoke!true(task,method,positionalArguments(method,left,right),done);return;}
        if(right.isFieldAggregate&&lookupMetamethod(right,binaryOperatorSlot(op,true),method)){coInvoke!true(task,method,positionalArguments(method,right,left),done);return;}
        if(op=="=="||op=="!="){
            if(left.isFieldAggregate&&lookupMetamethod(left,"__eq",method)){coConvertBinary(task,op,left,right,done,method);return;}
            if(right.isFieldAggregate&&lookupMetamethod(right,"__eq",method)){coConvertBinary(task,op,right,left,done,method);return;}
        }
        if(op=="~"&&left.kind!=ValueKind.array&&(left.isFieldAggregate||right.isFieldAggregate)){
            coConvertBinary(task,op,left,right,done);
            return;
        }
        coValue(task,done,coNative(task,()=>evaluateBinary(op,left,right)));
    }
    // The same binary frame can await a comparison result, or the two
    // conversions in order. Do not stringify the first result before the
    // second conversion: either user method can suspend or mutate a table.
    private void coConvertBinary(CoroutineState task,string op,Value first,Value second,
        CoValue done,Value method=Value.init)
    {
        auto frame=task.spareBinary.take();
        *frame=CoroutineState.Binary(task,null,null,null,op,done,null,&coConverted);
        if(op=="~"){
            frame.lhs=second;
            coString(task,first,&frame.resume);
        }else coInvoke!true(task,method,positionalArguments(method,first,second),&frame.resume);
    }
    private void coConverted(CoroutineState.Binary* frame,Value value)
    {
        auto task=frame.task, op=frame.op, done=frame.done;
        alias Stage=CoroutineState.Binary.Stage;
        if(op=="~" && frame.stage==Stage.left){
            auto second=frame.lhs;
            frame.lhs=value;
            frame.stage=Stage.right;
            coString(task,second,&frame.resume);
            return;
        }
        auto result=op=="~" ? Value.from(frame.lhs.toHostString()~value.toHostString())
            : Value.from(op=="=="?value.truthy():!value.truthy());
        task.spareBinary.put(frame);
        coValue(task,done,result);
    }
    private void coString(CoroutineState task,Value value,CoValue done){
        Value method;
        if(value.isFieldAggregate&&lookupMetamethod(value,"__tostring",method)){coInvoke!true(task,method,positionalArguments(method,value),done);return;}
        coValue(task,done,Value.from(value.toHostString()));
    }
    // Keep the partially built literal and its pending key across a yield.
    // Only the frame is recycled. Previously returned containers own their data.
    private static struct LiteralFrame {
        import dua.runtime : ScriptEngine;
        ScriptEngine engine;
        CoroutineState task;
        Environment env;
        void delegate(Value) done;
        TableExpression table;
        AssociativeArrayExpression aa;
        size_t index;
        Value[string] entries;
        Value result, key;
        string name;
        LiteralFrame* spare;

        void next(){
            if(aa !is null){
                if(index<aa.keys.length){
                    engine.coEvaluate(task,aa.keys[index],env,&keyReady);
                    return;
                }
            }else if(index<table.entries.length){
                auto entry=table.entries[index];
                if(entry.isSpread) engine.coEvaluate(task,entry.value,env,&insert);
                else if(entry.keyExpression !is null && !entry.isArrayEntry)
                    engine.coEvaluate(task,entry.keyExpression,env,&keyReady);
                else field(entry.key);
                return;
            }else{
                result=engine.finishTableLiteral(table,entries);
                if(table.targetType.length)
                    engine.coNative(task,(){result=engine.constructNamedTable(table.targetType,result);});
            }
            engine.coValue(task,done,result);
            engine.literalFrames.put(&this);
        }
        void check(string fieldName){
            enforce(!table.targetType.length||(fieldName in entries)is null,
                "Duplicate initializer field '"~fieldName~"'");
        }
        void field(string fieldName){
            check(fieldName);
            name=fieldName;
            engine.coEvaluate(task,table.entries[index].value,env,&insert);
        }
        void keyReady(Value input){
            if(aa is null)field(input.toHostString());
            else {
                key=input;
                engine.coEvaluate(task,aa.values[index],env,&insert);
            }
        }
        void insert(Value value){
            if(aa !is null){
                result.associativeSet(key,value);
                ++index;
                next();
                return;
            }
            if(table.entries[index].isSpread){
                enforce(value.kind==ValueKind.table,"Table spread requires a table value");
                foreach(k,item;value.tableValue){
                    if(k=="__meta")continue;
                    check(k);
                    entries[k]=item;
                }
            }else entries[name]=value;
            ++index;
            engine.coPush(task,&next);
        }
    }
    private CoroutineState.Spares!LiteralFrame literalFrames;
    // receiver と添字の途中結果は yield 後も必要。$ の有効範囲は例外時にも戻す。
    private static struct AccessFrame {
        import dua.runtime : ScriptEngine;
        ScriptEngine engine;
        CoroutineState task;
        Environment env;
        void delegate(Value) done;
        IndexExpression index;
        GetExpression get;
        Value receiver, result;
        bool lengthPushed;
        AccessFrame* spare;
        ScalarBuffer scalars;

        void targetReady(Value value){
            receiver=value;
            if(get !is null){
                engine.coGet(&this);
                return;
            }
            enforce(receiver.kind!=ValueKind.null_,"Cannot index untyped null");
            lengthPushed=engine.canMeasureLength(receiver);
            if(scalars !is null)scalars.beginRead();
            if(lengthPushed)task.evaluation.indexLengthStack.push(scalars is null ? engine.measuredLength(receiver) : cast(long)scalars.length);
            engine.coPush(task,&finish,&restore);
            if(index.isSlice)
                engine.coEvaluate(task,index.sliceStart,env,&sliceStart);
            else if(index.indices.length==1)
                engine.coEvaluate(task,index.indices[0],env,&single);
            else engine.coList(task,index.indices,env,&indices);
        }
        void property(Value value){
            receiver.refreshMember(get.memberName,value,true);
            engine.coValue(task,done,value);
            engine.accessFrames.put(&this);
        }
        void sliceStart(Value start){
            result=start;
            engine.coEvaluate(task,index.sliceEnd,env,&sliceEnd);
        }
        void sliceEnd(Value end){
            enforce(receiver.kind==ValueKind.array,"Slicing currently supports arrays only");
            auto lo=result.toInt(),hi=end.toInt();
            enforce(lo>=0&&hi>=lo,"Invalid slice range");
            enforce(hi<=receiver.arrayValue.length,"Slice end out of range");
            result=receiver.slicedArrayHandle(cast(size_t)lo,cast(size_t)hi);
        }
        void single(Value key){
            if (receiver.isFieldAggregate) {
                // Only coIndex reads this temporary. An opIndex call takes
                // its own arguments, including for a host wait that retains them.
                result = key;
                engine.coIndex!true(task,receiver,(&result)[0 .. 1],engine.callSite(index),&indexed);
            } else result=engine.coNative(task,()=>engine.readSingleIndex(receiver,key,scalars));
        }
        void indices(Value[] values){
            engine.coIndex(task,receiver,values,engine.callSite(index),&indexed);
        }
        void indexed(Value value){result=value;}
        void restore(){
            if(scalars !is null)scalars.endRead();
            if(lengthPushed)task.evaluation.indexLengthStack.pop();
        }
        void finish(){
            restore();
            engine.coValue(task,done,result);
            engine.accessFrames.put(&this);
        }
    }
    private CoroutineState.Spares!AccessFrame accessFrames;

    private void coGet(AccessFrame* frame) {
        auto receiver=frame.receiver, get=frame.get, env=frame.env, done=frame.done, task=frame.task;
        bool pending;
        scope(exit) if(!pending)accessFrames.put(frame);
        if(frame.scalars !is null){coValue(task,done,Value.from(cast(long)frame.scalars.length));return;}
        if(get.nullConditional && receiver.isNullReference){coValue(task,done,Value.nullValue());return;}
        enforce(receiver.kind!=ValueKind.null_,"Cannot access member '"~get.memberName~"' on null");
        if((receiver.kind==ValueKind.array||receiver.kind==ValueKind.string_)&&get.memberName=="length"){coValue(task,done,Value.from(measuredLength(receiver)));return;}
        if(receiver.kind==ValueKind.associativeArray&&(get.memberName=="keys"||get.memberName=="values"||get.memberName=="length")){
            coValue(task,done,associativeProperty(receiver,get.memberName));return;
        }
        if(receiver.isFieldAggregate){
            Value getter;
            if(receiver.lookupPropertyGetter(get.memberName,getter)){
                pending=true;
                coInvokeThis(task,getter,[],receiver,&frame.property,callSite(get));
                return;
            }
            if(auto found=receiver.findMember(get.memberName)){
                if(receiver.moduleOwner is null&&found.kind==ValueKind.function_&&found.functionValue.acceptsArity(0))
                    coInvokeThis(task,*found,[],receiver,done,callSite(get));
                else coValue(task,done,found.withReceiver(receiver));
                return;
            }
            Value method;
            if(lookupMetamethod(receiver,"__index",method)&&method.kind==ValueKind.function_){coInvoke!true(task,method,positionalArguments(method,receiver,Value.from(get.memberName)),done);return;}
            Value resolved;bool found;
            coNative(task,(){found=resolveTableIndex(receiver,get.memberName,resolved);});
            if(found){coValue(task,done,resolved);return;}
        }
        if(!get.withMember)if(auto ufcs=resolveUfcs(get.memberName,env)){
            auto fn=ufcs.functionValue;
            auto known=fn.expectedArity()!=size_t.max||fn.minimumArity()!=0||fn.maximumArity()!=size_t.max
                ||cast(ScriptCallable)fn !is null||cast(ReflectedCallable)fn !is null||cast(OverloadedReflectedCallable)fn !is null;
            if(known&&fn.acceptsArity(1)){coInvoke!true(task,*ufcs,positionalArguments(*ufcs,receiver),done,callSite(get));return;}
        }
        if(receiver.kind==ValueKind.associativeArray){coValue(task,done,associativeProperty(receiver,get.memberName));return;}
        enforce(receiver.isFieldAggregate,"Property access currently supports tables/reflected structs/classes or callable UFCS");
        enforce(false,"Unknown property '"~get.memberName~"'");
    }
    private void coIndex(bool temporary=false)(CoroutineState task,Value receiver,Value[] indices,CallSite caller,CoValue done){
        if(receiver.isFieldAggregate){
            if(auto method=receiver.findMember("opIndex"))if(method.kind==ValueKind.function_){
                static if(temporary) indices=positionalArguments(*method,indices[0]);
                coInvokeThis!temporary(task,*method,indices,receiver,done,caller);
                return;
            }
            enforce(indices.length==1,"Indexing requires a single index unless opIndex is defined");
            auto key=indices[0].toHostString();
            Value getter;
            if(receiver.isClassReference&&receiver.lookupPropertyGetter(key,getter)){coInvokeThis(task,getter,[],receiver,done);return;}
            if(auto existing=receiver.findMember(key)){coValue(task,done,existing.withReceiver(receiver));return;}
            Value method;
            if(indices.length==1&&lookupMetamethod(receiver,"__index",method)&&method.kind==ValueKind.function_){
                coInvoke!true(task,method,positionalArguments(method,receiver,Value.from(key)),done,caller);return;
            }
        }
        coValue(task,done,coNative(task,()=>readIndex(receiver,indices,caller)));
    }
    private void coTarget(CoroutineState task,Expression target,Environment env,void delegate(Expression) done,bool compound=false){
        coPush(task,(){
            if(target.kind==Expression.Kind.variable){done(target);return;}
            if(auto get=cast(GetExpression)target){
                void freeze(Expression writeback, Value receiver){
                    auto frozen=new GetExpression(new LiteralExpression(receiver),get.memberName);
                    frozen.line=target.line;frozen.column=target.column;frozen.arrayLengthTarget=writeback;
                    done(frozen);
                }
                if(get.memberName=="length"&&isAssignmentLocation(get.target))
                    coTarget(task,get.target,env,(Expression writeback){
                        coEvaluate(task,writeback,env,(Value receiver){freeze(writeback,receiver);});
                    });
                else coEvaluate(task,get.target,env,(Value receiver){freeze(get.arrayLengthTarget,receiver);});
                return;
            }
            if(auto indexed=cast(IndexExpression)target){
                if(compound){
                    enforce(!indexed.isSlice,"Slice cannot be an assignment target");enforce(indexed.indices.length==1,"Index assignment requires a single index");
                }
                coEvaluate(task,indexed.target,env,(Value receiver){
                    if(!compound){
                        enforce(receiver.kind!=ValueKind.null_,"Cannot index untyped null");
                        enforce(!indexed.isSlice,"Slice cannot be an assignment target");enforce(indexed.indices.length==1,"Index assignment requires a single index");
                    }
                    enforce(receiver.kind!=ValueKind.string_,"String elements are immutable");
                    if(compound&&receiver.isNativeAggregate)if(auto setter=receiver.findMember("opIndexAssign"))
                        enforce(setter.kind!=ValueKind.function_,"Native indexed compound assignment is not supported");
                    bool length=canMeasureLength(receiver);
                    if(length)evaluatorContext.indexLengthStack.push(measuredLength(receiver));
                    Expression frozen;
                    void restore(){if(length)evaluatorContext.indexLengthStack.pop();}
                    coPush(task,(){restore();done(frozen);},&restore);
                    coEvaluate(task,indexed.index,env,(Value index){
                        frozen=new IndexExpression(new LiteralExpression(receiver),new LiteralExpression(index));frozen.line=target.line;frozen.column=target.column;
                    });
                });return;
            }
            enforce(false,"Invalid assignment target");
        });
    }
    // 右辺をすべて評価してから左辺を順に解決する。単一の右辺は直接保持できる。
    private static struct Assignment {
        import dua.runtime : ScriptEngine;
        ScriptEngine engine;
        CoroutineState task;
        Environment env;
        Expression[] targets;
        Value[] values;
        void delegate(ExecutionResult) done;
        Value value;
        size_t index;
        Assignment* spare;
        Value container, key;
        bool lengthPushed, exposing;
        ScalarBuffer scalars;

        void next(){
            if(index==targets.length){
                if(targets.length>1)engine.argumentPool.release(values);
                engine.coResult(task,done,ExecutionResult(value));
                engine.assignments.put(&this);
                return;
            }
            scalars=null;
            auto target=targets[index];
            if(values.length)value=index<values.length?values[index]:Value.nullValue();
            // 単純なメンバー代入では読み戻し用の仮 AST を組み立てる必要がない。
            if(target.kind==Expression.Kind.variable){resolved(target);return;}
            if(auto get=cast(GetExpression)target)if(get.memberName!="length" || get.target.kind==Expression.Kind.variable){
                engine.coEvaluate(task,get.target,env,&member,get.memberName=="length" ? &scalars : null);
                return;
            }
            if(auto indexed=cast(IndexExpression)target){
                engine.coEvaluate(task,indexed.target,env,&receiverReady,&scalars);
                return;
            }
            engine.coTarget(task,target,env,&resolved);
        }
        void receiverReady(Value receiver){
            auto indexed=cast(IndexExpression)targets[index];
            enforce(receiver.kind!=ValueKind.null_,"Cannot index untyped null");
            enforce(!indexed.isSlice,"Slice cannot be an assignment target");
            enforce(indexed.indices.length==1,"Index assignment requires a single index");
            enforce(receiver.kind!=ValueKind.string_,"String elements are immutable");
            container=receiver;
            lengthPushed=engine.canMeasureLength(receiver);
            if(scalars !is null)scalars.beginRead();
            if(lengthPushed)task.evaluation.indexLengthStack.push(scalars is null ? engine.measuredLength(receiver) : cast(long)scalars.length);
            engine.coPush(task,&writeIndex,&restoreLength);
            engine.coEvaluate(task,indexed.index,env,&keyReady);
        }
        void keyReady(Value input){key=input;}
        void restoreLength(){
            if(scalars !is null)scalars.endRead();
            if(lengthPushed)task.evaluation.indexLengthStack.pop();
            lengthPushed=false;
        }
        void writeIndex(){
            restoreLength();
            // The two operands have finished evaluating. The synchronous
            // dispatch consumes these literal nodes immediately, preserving
            // source diagnostics and step counts. A suspended setter retains
            // only the actual values and the continuation.
            scope lhs=new LiteralExpression(container);
            scope rhs=new LiteralExpression(key);
            Expression[1] keys=[rhs];
            scope frozen=new IndexExpression(lhs,keys[]);
            frozen.line=targets[index].line;
            frozen.column=targets[index].column;
            container=key=Value.init;
            resolved(frozen);
        }
        void member(Value receiver){
            auto get=cast(GetExpression)targets[index];
            engine.coAssignMember(task,get,receiver,value,env,&advance,get.target,scalars,exposing);
        }
        void resolved(Expression target){engine.coAssign(task,target,value,env,true,&advance,scalars);}
        void advance(){++index;next();}
    }
    private CoroutineState.Spares!Assignment assignments;

    private void coAssignList(CoroutineState task,Expression[] targets,Value[] values,Environment env,
        CoResult done,Value single=Value.init,bool exposing=false)
    {
        auto frame=assignments.take();
        *frame=Assignment(this,task,env,targets,values,done,single);
        frame.exposing=exposing;
        frame.next();
    }
    // The setter can suspend. Queue the rest below its invocation so an
    // exception unwinds both and no callback needs to capture the assignment.
    private void ignoreSetterResult(Value) {}
    private void coSetter(CoroutineState task,Value fn,Value[] args,void delegate() done,
        Value receiver=Value.init,CallSite caller=CallSite.init)
    {
        coPush(task,done);
        coInvoke!true(task,fn,args,&ignoreSetterResult,caller,receiver);
    }
    private void coAssignMember(CoroutineState task,GetExpression get,Value receiver,Value value,
        Environment env,void delegate() done,Expression writeback,ScalarBuffer scalars=null,bool exposing=false)
    {
        enforce(receiver.kind!=ValueKind.null_,"Cannot assign member '"~get.memberName~"' on null");
        if(receiver.kind==ValueKind.array&&get.memberName=="length"){
            enforce(writeback !is null,"Array length requires an assignable array");
            if(coNative(task,()=>growPrivateArray(get,writeback,env,scalars,receiver,value,null,exposing))){
                coPush(task,done);return;
            }
            if(scalars !is null)receiver.arrayValue=scalars.publish();
            auto resized=coNative(task,()=>resizeScriptArray(receiver,value));
            coAssign(task,writeback,resized,env,true,done);return;
        }
        enforce(receiver.isFieldAggregate,"Property assignment currently supports tables/reflected structs/classes");
        coNative(task,(){value=receiver.validateFieldAssignment(get.memberName,value);});
        Value scratch=void;
        if(auto property=receiver.findMember(get.memberName,&scratch))if(property.kind==ValueKind.function_&&property.functionValue.acceptsArity(1)){
            coSetter(task,*property,prefixedArguments(*property,value),done,receiver);return;
        }
        Value setter;
        if(receiver.lookupPropertySetter(get.memberName,setter)){coSetter(task,setter,prefixedArguments(setter,value),done);return;}
        coNewIndex(task,receiver,get.memberName,value,done);return;
    }
    private void coAssign(CoroutineState task,Expression target,Value value,Environment env,bool simple,void delegate() done,ScalarBuffer scalars=null){
        if(auto get=cast(GetExpression)target){
            auto receiver=(cast(LiteralExpression)get.target).value;
            coAssignMember(task,get,receiver,value,env,done,get.arrayLengthTarget);return;
        }else if(auto index=cast(IndexExpression)target){
            auto receiver=(cast(LiteralExpression)index.target).value;
            auto key=(cast(LiteralExpression)index.index).value;
            if(receiver.isNativeAggregate)if(auto setter=receiver.findMember("opIndexAssign"))if(setter.kind==ValueKind.function_){
                enforce(simple,"Native indexed compound assignment is not supported");
                coSetter(task,*setter,positionalArguments(*setter,value,key),done,receiver,callSite(target));return;
            }
            if(receiver.isFieldAggregate){
                auto name=key.toHostString();coNative(task,(){value=receiver.validateFieldAssignment(name,value);});
                coNewIndex(task,receiver,name,value,done);return;
            }
        }
        coNative(task,(){assignTarget(target,value,env,simple,scalars);});
        coPush(task,done);
    }
    private void coNewIndex(CoroutineState task,Value receiver,string key,Value value,void delegate() done){
        Value method;
        if(lookupMetamethod(receiver,"__newindex",method)&&method.kind==ValueKind.function_){
            coSetter(task,method,positionalArguments(method,receiver,Value.from(key),value),done);return;
        }
        coNative(task,(){if(!applyTableNewIndex(receiver,key,value))receiver.setLocalMember(key,value.valueCopy());});
        coPush(task,done);
    }
}
