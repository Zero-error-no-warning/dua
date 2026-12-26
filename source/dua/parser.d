module dua.parser;
import dua.string_literal;

import dua.execution : locatedException, scriptDiagnostic;
import dua.ast;
import dua.lexer : Token, TokenKind, TokenBuffer, lex;
import dua.value : Value;
import dua.type_syntax : stringLiteralType, nonNullType;
import std.algorithm.searching : canFind;
import std.array : appender;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.string : join, lastIndexOf;

Program parse(Token[] tokens)
{
    auto parser = Parser(tokens);
    return parser.parseProgram();
}

// Parser-focused regression tests intentionally inspect the AST without
// involving ScriptEngine.  This keeps syntax regressions distinguishable from
// evaluator failures.
unittest
{
    import dua.lexer : lex;

    auto program = parse(lex("integer answer = 40 + 2; return answer;"));
    assert(program.statements.length == 2);
    auto declaration = program.statements[0];
    assert(declaration.kind == Statement.Kind.variableDecl);
    assert(declaration.name == "answer");
    assert(declaration.declaredType == "integer");
    assert(declaration.expression.kind == Expression.Kind.binary);
    assert((cast(BinaryExpression) declaration.expression).operatorSymbol == "+");
    assert(program.statements[1].kind == Statement.Kind.return_);
}

unittest
{
    import dua.lexer : lex;

    auto program = parse(lex(q{
        integer choose(integer value) {
            if (value > 0) { return value; }
            return 0;
        }
    }));
    assert(program.statements.length == 1);
    auto functionDeclaration = program.statements[0];
    assert(functionDeclaration.kind == Statement.Kind.functionDecl);
    assert(functionDeclaration.parameters == ["value"]);
    assert(functionDeclaration.parameterTypes == ["integer"]);
    assert(functionDeclaration.returnType == "integer");
    assert(functionDeclaration.body[0].kind == Statement.Kind.if_);
}

unittest
{
    import dua.lexer : lex;
    import std.exception : assertThrown;

    assertThrown!Exception(parse(lex("auto missing = ;")));
}

unittest
{
    import dua.lexer : lex;

    auto program = parse(lex(q{
        auto result = choose(flag ? (int value) => value + 1 : values[0].name,
            [1, 2], { answer = 42 });
    }));
    auto call = cast(CallExpression) program.statements[0].expression;
    assert(call !is null);
    assert(cast(VariableExpression) call.callee !is null);

    auto ternary = cast(TernaryExpression) call.arguments[0];
    assert(ternary !is null);
    auto functionExpression = cast(FunctionExpression) ternary.whenTrue;
    assert(functionExpression !is null);
    auto returnExpression = functionExpression.body[0].expression;
    auto binary = cast(BinaryExpression) returnExpression;
    assert(binary !is null);
    assert(cast(VariableExpression) binary.left !is null);
    assert(cast(LiteralExpression) binary.right !is null);

    auto get = cast(GetExpression) ternary.whenFalse;
    assert(get !is null);
    assert(cast(IndexExpression) get.target !is null);
    assert(cast(ArrayExpression) call.arguments[1] !is null);
    assert(cast(TableExpression) call.arguments[2] !is null);
}

unittest
{
    import dua.lexer : lex;

    auto program = parse(lex("auto value =\n    -1\n    + 2;"));
    auto binary = cast(BinaryExpression) program.statements[0].expression;
    assert(binary !is null);
    assert(binary.line == 3);
    assert(binary.column == 5);

    auto unary = cast(UnaryExpression) binary.left;
    assert(unary !is null);
    assert(unary.line == 2);
    assert(unary.column == 5);
}

unittest
{
    import std.exception : assertThrown;

    auto program = parse(lex("return\n    cast(int) -values[0] + 2;"));
    auto binary = cast(BinaryExpression) program.statements[0].expression;
    assert(binary !is null);
    auto conversion = cast(CastExpression) binary.left;
    assert(conversion !is null && conversion.targetType == "int");
    assert(conversion.line == 2 && conversion.column == 5);
    auto unary = cast(UnaryExpression) conversion.operand;
    assert(unary !is null && cast(IndexExpression) unary.operand !is null);
    foreach (source; ["return cast int 1;", "return cast() 1;",
        "return cast(int 1;", "return cast(int);"])
        assertThrown!Exception(parse(lex(source)));
}

private struct Parser
{
    Token[] tokens;
    size_t position;
    size_t statementDepth;
    size_t nextWithBinding;
    string[] withBindings;

    Statement locatedStatement(Statement.Kind kind, Token token)
    {
        auto statement = new Statement(kind);
        statement.line = token.line;
        statement.column = token.column;
        return statement;
    }

    T locatedExpression(T)(T expression, Token token)
    {
        expression.line = token.line;
        expression.column = token.column;
        return expression;
    }

    Program parseProgram()
    {
        auto statements = appender!(Statement[])();
        bool hasInstanceDeclarations;
        Statement firstInstanceDeclaration;
        while (!check(TokenKind.eof))
        {
            auto statement = parseStatement();
            hasInstanceDeclarations |= statement.isInstance || statement.isInstanceBlock;
            if(firstInstanceDeclaration is null && (statement.isInstance || statement.isInstanceBlock))
                firstInstanceDeclaration=statement;
            if (statement.isInstanceBlock) statements.put(statement.body);
            else statements.put(statement);
        }
        auto program = new Program(statements.data);
        program.hasInstanceDeclarations = hasInstanceDeclarations;
        program.firstInstanceDeclaration = firstInstanceDeclaration;
        return program;
    }

    Statement parseStatement()
    {
        ++statementDepth;
        scope(exit) --statementDepth;
        return parseStatementCore();
    }

    Statement parseStatementCore()
    {
        // Type exports precede the ordinary value/function export parser.
        if (check(TokenKind.keywordExport) &&
            (peekAt(1).kind == TokenKind.keywordAlias || peekAt(1).kind == TokenKind.keywordStruct
             || (peekAt(1).kind == TokenKind.identifier && peekAt(1).lexeme == "table")))
        {
            auto token = advance();
            requireLocated(statementDepth == 1, "Type exports are only allowed at module top level", token.line, token.column);
            auto declaration = parseStatementCore();
            declaration.isExported = true;
            return declaration;
        }
        if (check(TokenKind.keywordInstance)
            || (check(TokenKind.keywordExport) && peekAt(1).kind == TokenKind.keywordInstance))
        {
            bool exported = match(TokenKind.keywordExport);
            auto start = consume(TokenKind.keywordInstance, "Expected instance");
            requireLocated(statementDepth == 1,
                format("instance is only allowed at module top level at %s:%s", start.line, start.column), start.line, start.column);
            if (match(TokenKind.leftBrace))
            {
                requireLocated(!exported, "export instance block is not supported", start.line, start.column);
                auto block = locatedStatement(Statement.Kind.block, start);
                block.isInstanceBlock = true;
                block.body = parseBlockTail();
                foreach (child; block.body) markInstance(child);
                return block;
            }
            auto declaration = parseStatementCore();
            markInstance(declaration);
            declaration.isExported |= exported;
            requireLocated(!declaration.isExported || declaration.kind == Statement.Kind.variableDecl,
                format("instance import cannot have an export modifier at %s:%s", start.line, start.column), start.line, start.column);
            return declaration;
        }
        // `table` remains an ordinary identifier outside declaration context
        // so the standard `table.map(...)` namespace stays source-compatible.
        if (check(TokenKind.identifier) && peek().lexeme == "table"
            && peekAt(1).kind == TokenKind.identifier
            && (peekAt(2).kind == TokenKind.leftBrace || peekAt(2).kind == TokenKind.keywordWith))
        {
            auto start = advance();
            return parseAggregateDeclaration(Statement.Kind.tableDecl, start, true);
        }
        if (match(TokenKind.keywordStruct))
        {
            return parseAggregateDeclaration(Statement.Kind.structDecl, previous(), false);
        }

        if (match(TokenKind.keywordImport))
        {
            auto statement = locatedStatement(Statement.Kind.import_, previous());
            string aliasName;
            if (match(TokenKind.string_))
            {
                import std.path : baseName, stripExtension;
                statement.isPathImport = true;
                statement.name = previous().lexeme;
                aliasName = statement.name.baseName.stripExtension;
            }
            else
            {
                statement.name = parseModuleName();
                aliasName = lastModuleSegment(statement.name);
            }
            if (match(TokenKind.keywordAs))
            {
                aliasName = consume(TokenKind.identifier, "Expected alias name after 'as'").lexeme;
            }
            statement.aliasName = aliasName;
            TokenBuffer!2 scratch;
            auto aliasTokens = scratch.scan(aliasName);
            requireLocated(aliasTokens.length == 2 && aliasTokens[0].kind == TokenKind.identifier,
                "Import filename requires an explicit valid 'as' name", statement.line, statement.column);
            consume(TokenKind.semicolon, "Expected ';' after import statement");
            return statement;
        }

        if (match(TokenKind.keywordAlias))
        {
            auto statement = locatedStatement(Statement.Kind.alias_, previous());
            statement.name = consume(TokenKind.identifier, "Expected alias name").lexeme;
            consume(TokenKind.equal, "Expected '=' after alias name");
            statement.declaredType = "alias";
            auto members = appender!(string[])();
            members.put(parseTypeName());
            while (match(TokenKind.pipe)) members.put(parseTypeName());
            statement.names = members.data;
            consume(TokenKind.semicolon, "Expected ';' after alias declaration");
            return statement;
        }

        bool exportPrefix;
        Token exportToken;
        if (match(TokenKind.keywordExport))
        {
            exportPrefix = true;
            exportToken = previous();
        }

        if (match(TokenKind.leftBrace))
        {
            requireLocated(!exportPrefix, "export block is not supported", previous().line, previous().column);
            auto statement = locatedStatement(Statement.Kind.block, previous());
            statement.body = parseBlockTail();
            return statement;
        }

        if (match(TokenKind.keywordAuto))
        {
            auto statement = locatedStatement(Statement.Kind.variableDecl, previous());
            statement.isExported = exportPrefix;
            statement.declaredType = "auto";
            auto names = appender!(string[])();
            names.put(consume(TokenKind.identifier, "Expected variable name after auto").lexeme);
            while (match(TokenKind.comma))
            {
                names.put(consume(TokenKind.identifier, "Expected variable name after ','").lexeme);
            }
            statement.names = names.data;
            statement.name = statement.names[0];
            consume(TokenKind.equal, "Expected '=' after variable name");
            statement.expressions = parseExpressionList();
            statement.expression = statement.expressions[0];
            consume(TokenKind.semicolon, "Expected ';' after auto binding");
            return statement;
        }

        if (isTypedDeclaration())
        {
            auto typeToken = peek();
            auto declaredType = parseTypeName();
            auto nameToken = advance();
            if (check(TokenKind.leftParen))
            {
                auto statement = locatedStatement(Statement.Kind.functionDecl, typeToken);
                statement.isExported = exportPrefix;
                statement.returnType = declaredType;
                statement.name = nameToken.lexeme;
                parseTypedFunctionSignature(statement.parameterTypes, statement.parameters,
                    statement.variadic, statement.body, statement.parameterDefaults, statement.parameterLazy, statement.parameterRef);
                return statement;
            }

            auto statement = locatedStatement(Statement.Kind.variableDecl, typeToken);
            statement.isExported = exportPrefix;
            statement.declaredType = declaredType;
            statement.name = nameToken.lexeme;
            statement.names = [statement.name];
            if (check(TokenKind.semicolon) && declaredType[$ - 1] == ']')
            {
                statement.expression = locatedExpression(new LiteralExpression(Value.nullValue()), typeToken);
            }
            else
            {
                consume(TokenKind.equal, "Expected '=' after typed variable name");
                statement.expression = parseExpression();
            }
            statement.expressions = [statement.expression];
            consume(TokenKind.semicolon, "Expected ';' after typed binding");
            return statement;
        }

        if (match(TokenKind.keywordReturn))
        {
            auto statement = locatedStatement(Statement.Kind.return_, previous());
            if (!check(TokenKind.semicolon))
            {
                statement.expressions = parseExpressionList();
                statement.expression = statement.expressions[0];
            }
            consume(TokenKind.semicolon, "Expected ';' after return value");
            return statement;
        }

        if (match(TokenKind.keywordBreak))
        {
            auto statement = locatedStatement(Statement.Kind.break_, previous());
            consume(TokenKind.semicolon, "Expected ';' after break");
            return statement;
        }

        if (match(TokenKind.keywordContinue))
        {
            auto statement = locatedStatement(Statement.Kind.continue_, previous());
            consume(TokenKind.semicolon, "Expected ';' after continue");
            return statement;
        }

        if (match(TokenKind.keywordYield))
        {
            auto statement = locatedStatement(Statement.Kind.yield_, previous());
            if (!check(TokenKind.semicolon))
            {
                statement.expressions = parseExpressionList();
                statement.expression = statement.expressions[0];
            }
            consume(TokenKind.semicolon, "Expected ';' after yield");
            return statement;
        }

        if (match(TokenKind.keywordTry))
        {
            auto statement = locatedStatement(Statement.Kind.try_, previous());
            consume(TokenKind.leftBrace, "Expected '{' after try");
            statement.body = parseBlockTail();
            if (match(TokenKind.keywordCatch))
            {
                consume(TokenKind.leftParen, "Expected '(' after catch");
                statement.name = consume(TokenKind.identifier, "Expected catch error variable").lexeme;
                consume(TokenKind.rightParen, "Expected ')' after catch variable");
                consume(TokenKind.leftBrace, "Expected '{' before catch body");
                auto catchBlock = locatedStatement(Statement.Kind.block, previous());
                catchBlock.body = parseBlockTail();
                statement.elseBranch = catchBlock;
            }
            if (isFinallyClause())
            {
                advance(); consume(TokenKind.leftBrace, "Expected '{' after finally");
                auto finalBlock = locatedStatement(Statement.Kind.block, previous());
                finalBlock.body = parseBlockTail();
                validateFinallyBody(finalBlock.body);
                statement.finallyBranch = finalBlock;
            }
            requireLocated(statement.elseBranch !is null || statement.finallyBranch !is null,
                "Expected catch or finally after try block", peek().line, peek().column);
            return statement;
        }

        if (match(TokenKind.keywordIf))
        {
            auto statement = locatedStatement(Statement.Kind.if_, previous());
            consume(TokenKind.leftParen, "Expected '(' after if");
            statement.condition = parseExpression();
            consume(TokenKind.rightParen, "Expected ')' after if condition");
            statement.body = [parseStatement()];
            if (match(TokenKind.keywordElse))
            {
                statement.elseBranch = parseStatement();
            }
            return statement;
        }

        if (match(TokenKind.keywordWhile))
        {
            auto statement = locatedStatement(Statement.Kind.while_, previous());
            consume(TokenKind.leftParen, "Expected '(' after while");
            statement.condition = parseExpression();
            consume(TokenKind.rightParen, "Expected ')' after while condition");
            statement.body = [parseStatement()];
            return statement;
        }

        if (match(TokenKind.keywordFor))
        {
            auto statement = locatedStatement(Statement.Kind.for_, previous());
            consume(TokenKind.leftParen, "Expected '(' after for");

            if (!check(TokenKind.semicolon))
            {
                if (match(TokenKind.keywordAuto))
                {
                    auto init = locatedStatement(Statement.Kind.variableDecl, previous());
                    init.declaredType = "auto";
                    init.name = consume(TokenKind.identifier, "Expected variable name after auto").lexeme;
                    init.names = [init.name];
                    consume(TokenKind.equal, "Expected '=' after variable name");
                    init.expression = parseExpression();
                    init.expressions = [init.expression];
                    statement.init = init;
                }
                else
                {
                    statement.init = parseForIncrementStatement();
                }
            }
            consume(TokenKind.semicolon, "Expected ';' after for initializer");

            if (!check(TokenKind.semicolon))
            {
                statement.condition = parseExpression();
            }
            consume(TokenKind.semicolon, "Expected ';' after for condition");

            if (!check(TokenKind.rightParen))
            {
                statement.incrementStatement = parseForIncrementStatement();
            }
            consume(TokenKind.rightParen, "Expected ')' after for clauses");

            statement.body = [parseStatement()];
            return statement;
        }

        if (match(TokenKind.keywordForeach, TokenKind.keywordForeachReverse))
        {
            auto statement = locatedStatement(Statement.Kind.foreach_, previous());
            statement.reverseIteration = previous().kind == TokenKind.keywordForeachReverse;
            consume(TokenKind.leftParen, "Expected '(' after foreach");
            statement.iteratorName = consume(TokenKind.identifier, "Expected iterator variable").lexeme;
            if (match(TokenKind.comma))
            {
                statement.iteratorSecondName = consume(TokenKind.identifier,
                    "Expected second iterator variable after ','").lexeme;
            }
            consume(TokenKind.semicolon, "Expected ';' between iterator and iterable");
            statement.iterable = parseExpression();
            if (match(TokenKind.dotDot))
            {
                requireLocated(statement.iteratorSecondName.length == 0,
                    "Range foreach expects a single iterator variable", previous().line, previous().column);
                statement.rangeEnd = parseExpression();
            }
            consume(TokenKind.rightParen, "Expected ')' after foreach clauses");
            statement.body = [parseStatement()];
            return statement;
        }

        if (match(TokenKind.keywordSwitch))
        {
            auto statement = locatedStatement(Statement.Kind.switch_, previous());
            consume(TokenKind.leftParen, "Expected '(' after switch");
            statement.expression = parseExpression();
            consume(TokenKind.rightParen, "Expected ')' after switch expression");
            consume(TokenKind.leftBrace, "Expected '{' after switch");

            auto cases = appender!(SwitchCase[])();
            while (!check(TokenKind.rightBrace) && !check(TokenKind.eof))
            {
                if (match(TokenKind.keywordCase))
                {
                    auto pattern = parseExpression();
                    consume(TokenKind.colon, "Expected ':' after case value");
                    cases.put(new SwitchCase(false, pattern, parseSwitchCaseBody()));
                    continue;
                }
                if (match(TokenKind.keywordDefault))
                {
                    consume(TokenKind.colon, "Expected ':' after default");
                    cases.put(new SwitchCase(true, null, parseSwitchCaseBody()));
                    continue;
                }
                auto token = peek();
                throw locatedException(format("Expected case/default in switch at %s:%s", token.line, token.column), token.line, token.column);
            }

            consume(TokenKind.rightBrace, "Expected '}' after switch body");
            statement.switchCases = cases.data;
            return statement;
        }

        if (exportPrefix)
        {
            auto statement = locatedStatement(Statement.Kind.export_, exportToken);
            statement.name = consume(TokenKind.identifier, "Expected identifier after export").lexeme;
            consume(TokenKind.semicolon, "Expected ';' after export statement");
            return statement;
        }

        auto target = parseExpression();
        Expression[] targets;
        if (check(TokenKind.comma))
        {
            targets = [target];
            while (match(TokenKind.comma)) targets ~= parseExpression();
        }
        if (match(TokenKind.equal, TokenKind.compoundAssign))
        {
            auto statement = locatedStatement(Statement.Kind.assign, previous());
            if (!targets.length) targets = [target];
            setAssignmentOperator(statement, previous(), targets);
            statement.targets = targets;
            statement.target = statement.targets[0];
            statement.expressions = parseExpressionList();
            requireLocated(!statement.assignmentOperator.length || statement.expressions.length == 1,
                "Compound assignment requires a single right-hand expression", statement.line, statement.column);
            statement.expression = statement.expressions[0];
            consume(TokenKind.semicolon, "Expected ';' after assignment");
            return statement;
        }

        auto statement = locatedStatement(Statement.Kind.expression, Token(TokenKind.eof, "", target.line, target.column));
        requireLocated(!targets.length, "Comma-separated expressions require assignment", target.line, target.column);
        statement.expression = target;
        consume(TokenKind.semicolon, "Expected ';' after expression");
        return statement;
    }

    Statement parseAggregateDeclaration(Statement.Kind kind, Token start, bool allowBases)
    {
        auto statement = locatedStatement(kind, start);
        statement.declaredType = allowBases ? "table" : "struct";
        statement.name = consume(TokenKind.identifier, "Expected aggregate name").lexeme;
        if(match(TokenKind.keywordWith)){
            requireLocated(statementDepth==1,"Type with declarations are only allowed at module top level",previous().line,previous().column);
            auto token=consume(TokenKind.identifier,"Expected metatable reference after with");
            Expression meta=locatedExpression(new VariableExpression(token.lexeme),token);
            while(match(TokenKind.dot)){
                auto dot=previous();
                auto name=consume(TokenKind.identifier,"Expected metatable member name");
                meta=locatedExpression(new GetExpression(meta,name.lexeme),dot);
            }
            statement.metatableReference=meta;
        }
        consume(TokenKind.leftBrace, "Expected '{' after aggregate name");
        auto fieldNames = appender!(string[])();
        auto fieldTypes = appender!(string[])();
        auto defaults = appender!(Expression[])();
        auto bases = appender!(string[])();
        while (!check(TokenKind.rightBrace))
        {
            if (match(TokenKind.ellipsis))
            {
                requireLocated(allowBases, "Struct declarations do not support table spread bases", previous().line, previous().column);
                bases.put(consume(TokenKind.identifier, "Expected base table type after '...'").lexeme);
            }
            else
            {
                fieldTypes.put(parseTypeName());
                fieldNames.put(consume(TokenKind.identifier, "Expected aggregate field name").lexeme);
                defaults.put(match(TokenKind.equal) ? parseExpression() : null);
            }
            consume(TokenKind.semicolon, "Expected ';' after aggregate member");
        }
        consume(TokenKind.rightBrace, "Expected '}' after aggregate declaration");
        match(TokenKind.semicolon);
        statement.parameters = fieldNames.data;
        statement.parameterTypes = fieldTypes.data;
        statement.memberDefaults = defaults.data;
        statement.names = bases.data;
        return statement;
    }

    Statement[] parseSwitchCaseBody()
    {
        auto body = appender!(Statement[])();
        while (!check(TokenKind.keywordCase)
            && !check(TokenKind.keywordDefault)
            && !check(TokenKind.rightBrace)
            && !check(TokenKind.eof))
        {
            body.put(parseStatement());
        }
        return body.data;
    }

    Statement[] parseBlockTail()
    {
        if (match(TokenKind.rightBrace)) return null;
        if (check(TokenKind.eof)) consume(TokenKind.rightBrace, "Expected '}' after block");
        auto first = parseStatement();
        if (match(TokenKind.rightBrace)) return [first];
        auto statements = appender!(Statement[])();
        statements.put(first);
        while (!check(TokenKind.rightBrace) && !check(TokenKind.eof))
        {
            statements.put(parseStatement());
        }
        consume(TokenKind.rightBrace, "Expected '}' after block");
        return statements.data;
    }

    Expression parseExpression()
    {
        return parseTernary();
    }

    Expression[] parseExpressionList()
    {
        auto first = parseExpression();
        if (!check(TokenKind.comma)) return [first];
        auto expressions = appender!(Expression[])();
        expressions.put(first);
        while (match(TokenKind.comma))
        {
            expressions.put(parseExpression());
        }
        return expressions.data;
    }

    Statement parseForIncrementStatement()
    {
        auto target = parseExpression();
        if (match(TokenKind.equal, TokenKind.compoundAssign))
        {
            auto statement = locatedStatement(Statement.Kind.assign, previous());
            setAssignmentOperator(statement, previous(), [target]);
            statement.target = target;
            statement.targets = [target];
            statement.expression = parseExpression();
            statement.expressions = [statement.expression];
            return statement;
        }

        auto statement = locatedStatement(Statement.Kind.expression, Token(TokenKind.eof, "", target.line, target.column));
        statement.expression = target;
        return statement;
    }

    string parseTableKey()
    {
        if (match(TokenKind.string_))
        {
            return previous().lexeme;
        }

        if (match(TokenKind.identifier))
        {
            auto key = previous().lexeme;
            while (check(TokenKind.tilde)
                || check(TokenKind.plus)
                || check(TokenKind.minus)
                || check(TokenKind.star)
                || check(TokenKind.slash)
                || check(TokenKind.percent)
                || check(TokenKind.equalEqual)
                || check(TokenKind.bangEqual)
                || check(TokenKind.less)
                || check(TokenKind.lessEqual)
                || check(TokenKind.greater)
                || check(TokenKind.greaterEqual))
            {
                key ~= advance().lexeme;
            }
            return key;
        }

        auto token = peek();
        throw locatedException(format("Expected table key at %s:%s", token.line, token.column), token.line, token.column);
        assert(0);
    }

    Expression parseTernary()
    {
        auto condition = parseCoalescing();
        if (match(TokenKind.question))
        {
            auto whenTrue = parseExpression();
            consume(TokenKind.colon, "Expected ':' in ternary expression");
            auto node = new TernaryExpression(condition, whenTrue, parseTernary());
            node.line = condition.line;
            node.column = condition.column;
            return node;
        }
        return condition;
    }

    // Between logical-or and the conditional operator; right associative.
    Expression parseCoalescing()
    {
        auto left = parseLogicalOr();
        if (match(TokenKind.coalesce))
        {
            auto token = previous();
            return locatedExpression(new BinaryExpression(left, "??", parseCoalescing()), token);
        }
        return left;
    }

    Expression parseLogicalOr()
    {
        auto expression = parseLogicalAnd();
        while (match(TokenKind.pipePipe))
        {
            auto operatorToken = previous();
            auto right = parseLogicalAnd();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseLogicalAnd()
    {
        auto expression = parseBitwiseOr();
        while (match(TokenKind.ampAmp))
        {
            auto operatorToken = previous();
            auto right = parseBitwiseOr();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseBitwiseOr()
    {
        auto expression = parseBitwiseXor();
        while (match(TokenKind.pipe))
        {
            auto operatorToken = previous();
            auto right = parseBitwiseXor();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseBitwiseXor()
    {
        auto expression = parseBitwiseAnd();
        while (match(TokenKind.caret))
        {
            auto operatorToken = previous();
            auto right = parseBitwiseAnd();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseBitwiseAnd()
    {
        auto expression = parseEquality();
        while (match(TokenKind.amp))
        {
            auto operatorToken = previous();
            auto right = parseEquality();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseEquality()
    {
        auto expression = parseComparison();
        while (match(TokenKind.equalEqual, TokenKind.bangEqual))
        {
            auto operatorToken = previous();
            auto right = parseComparison();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseComparison()
    {
        auto expression = parseShift();
        while (match(TokenKind.less, TokenKind.lessEqual, TokenKind.greater, TokenKind.greaterEqual))
        {
            auto operatorToken = previous();
            auto right = parseShift();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        if (match(TokenKind.keywordIs))
        {
            auto operatorToken = previous();
            auto typeToken = peek();
            auto typeName = parseTypeName();
            auto typeExpression = locatedExpression(new VariableExpression(typeName), typeToken);
            auto node = locatedExpression(new BinaryExpression(expression, "is", typeExpression), operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseShift()
    {
        auto expression = parseTerm();
        while (match(TokenKind.shiftLeft, TokenKind.shiftRight))
        {
            auto operatorToken = previous();
            auto right = parseTerm();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseTerm()
    {
        auto expression = parseFactor();
        while (match(TokenKind.plus, TokenKind.minus, TokenKind.tilde))
        {
            auto operatorToken = previous();
            auto right = parseFactor();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseFactor()
    {
        auto expression = parseUnary();
        while (match(TokenKind.star, TokenKind.slash, TokenKind.percent))
        {
            auto operatorToken = previous();
            auto right = parseUnary();
            auto node = locatedExpression(
                new BinaryExpression(expression, operatorToken.lexeme, right),
                operatorToken);
            expression = node;
        }
        return expression;
    }

    Expression parseUnary()
    {
        if (match(TokenKind.keywordNew))
        {
            auto token = previous();
            auto name = consume(TokenKind.identifier, "Expected module binding after new");
            return locatedExpression(new UnaryExpression("new",
                locatedExpression(new VariableExpression(name.lexeme), name)), token);
        }
        if (match(TokenKind.keywordCast))
        {
            auto castToken = previous();
            auto checkedConversion = match(TokenKind.bang);
            consume(TokenKind.leftParen, "Expected '(' after cast");
            auto targetType = parseTypeName();
            consume(TokenKind.rightParen, "Expected ')' after cast type");
            return locatedExpression(new CastExpression(targetType, parseUnary(), checkedConversion), castToken);
        }
        if (match(TokenKind.bang, TokenKind.minus))
        {
            auto operatorToken = previous();
            auto operand = parseUnary();
            return locatedExpression(
                new UnaryExpression(operatorToken.lexeme, operand), operatorToken);
        }
        return parsePostfix();
    }

    Expression parsePostfix()
    {
        auto expression = parsePrimary();
        while (true)
        {
            if (check(TokenKind.leftBrace) && constructionTypeName(expression).length)
            {
                auto name = constructionTypeName(expression);
                auto start = expression;
                while (start.kind == Expression.Kind.get) start = (cast(GetExpression)start).target;
                auto token = advance();
                auto literal = cast(TableExpression)parseTableLiteral(token);
                literal.targetType = literal.sourceType = name;
                literal.line = start.line; literal.column = start.column;
                literal.endLine = previous().line; literal.endColumn = previous().column + 1;
                bool[string] seen;
                foreach (entry; literal.entries)
                    if (!entry.isSpread && entry.keyExpression is null)
                    {
                        requireLocated((entry.key in seen) is null, "Duplicate initializer field '" ~ entry.key ~ "'",
                            literal.line, literal.column);
                        seen[entry.key] = true;
                    }
                expression = literal;
                continue;
            }
            if (match(TokenKind.leftParen))
            {
                auto callToken = previous();
                auto args = appender!(Expression[])();
                string[] names;
                bool named;
                bool[string] seen;
                if (!check(TokenKind.rightParen))
                {
                    do
                    {
                        string name;
                        if (check(TokenKind.identifier) && peekAt(1).kind == TokenKind.colon)
                        {
                            auto token = advance(); advance(); name = token.lexeme; named = true;
                            requireLocated((name in seen) is null, "Duplicate named argument: " ~ name, token.line, token.column);
                            seen[name] = true;
                        }
                        else requireLocated(!named, "Positional arguments must precede named arguments", peek().line, peek().column);
                        if (named)
                        {
                            if (!names.length) names.length = args.data.length;
                            names ~= name;
                        }
                        args.put(parseExpression());
                    }
                    while (match(TokenKind.comma));
                }
                consume(TokenKind.rightParen, "Expected ')' after arguments");
                auto call = new CallExpression(expression, args.data);
                if (named) call.argumentNames = names;
                expression = locatedExpression(call, callToken);
                continue;
            }
            if (match(TokenKind.dot, TokenKind.optionalDot))
            {
                auto getToken = previous();
                auto memberName = match(TokenKind.keywordNew, TokenKind.keywordInstance)
                    ? previous().lexeme
                    : consume(TokenKind.identifier, "Expected property name after '.'").lexeme;
                auto member=new GetExpression(expression,memberName);
                member.withMember=isLeadingWithPath(expression);
                member.nullConditional=getToken.kind == TokenKind.optionalDot;
                expression = locatedExpression(member, getToken);
                continue;
            }
            if (match(TokenKind.leftBracket))
            {
                auto indexToken = previous();
                Expression index;
                if (match(TokenKind.rightBracket))
                {
                    expression = locatedExpression(new IndexExpression(expression, cast(Expression[]) []), indexToken);
                    continue;
                }
                auto first = parseExpression();
                if (match(TokenKind.dotDot))
                    index = new IndexExpression(expression, first, parseExpression());
                else
                {
                    Expression[] indices = [first];
                    while (match(TokenKind.comma)) indices ~= parseExpression();
                    index = new IndexExpression(expression, indices);
                }
                consume(TokenKind.rightBracket, "Expected ']' after index expression");
                expression = locatedExpression(index, indexToken);
                continue;
            }
            break;
        }
        return expression;
    }

    string constructionTypeName(Expression expression)
    {
        if (expression.kind == Expression.Kind.variable) return (cast(VariableExpression)expression).name;
        if (expression.kind == Expression.Kind.get)
        {
            auto get = cast(GetExpression)expression;
            auto parent = constructionTypeName(get.target);
            return parent.length ? parent ~ "." ~ get.memberName : "";
        }
        return "";
    }

    Expression parsePrimary()
    {
        if(match(TokenKind.keywordWith)){
            auto token=previous();
            consume(TokenKind.leftParen,"Expected '(' after expression with");
            auto target=parseExpression();
            consume(TokenKind.rightParen,"Expected ')' after with target");
            auto name="\0with:"~(nextWithBinding++).to!string;
            withBindings~=name;
            scope(exit)withBindings.length-=1;
            return locatedExpression(new WithExpression(target,parseExpression(),name),token);
        }
        if(match(TokenKind.dot)){
            auto dot=previous();
            requireLocated(withBindings.length>0,"Leading '.' requires a with expression",dot.line,dot.column);
            auto name=match(TokenKind.keywordNew,TokenKind.keywordInstance)
                ? previous() : consume(TokenKind.identifier,"Expected member after leading '.'");
            auto target=locatedExpression(new VariableExpression(withBindings[$-1]),dot);
            auto member=new GetExpression(target,name.lexeme);member.withMember=true;
            return locatedExpression(member,dot);
        }
        if (isTypedLambdaExpressionWithParen())
        {
            auto startToken = peek();
            string[] parameterTypes;
            string[] parameters;
            Expression[] defaults;
            bool[] lazyParameters;
            bool[] refParameters;
            parseTypedLambdaParameters(parameterTypes, parameters, defaults, lazyParameters, refParameters);
            Statement[] body;
            string returnType;
            if (match(TokenKind.leftBrace))
            {
                body = parseBlockTail();
            }
            else
            {
                auto operatorToken = consumeArrowLike("Expected '=>' or ':>' after lambda parameters");
                if (operatorToken.kind == TokenKind.fatArrow)
                {
                    body = makeImplicitReturnBody(parseExpression());
                }
                else
                {
                    returnType = "void";
                    body = parseImplicitSubroutineBody();
                }
            }
            auto functionNode = new FunctionExpression(parameters, false, body, returnType);
            functionNode.parameterTypes = parameterTypes;
            functionNode.parameterDefaults = defaults;
            functionNode.parameterLazy = lazyParameters;
            functionNode.parameterRef = refParameters;
            return locatedExpression(functionNode, startToken);
        }
        if (check(TokenKind.identifier)
            && peek().lexeme == "i"
            && peekAt(1).kind == TokenKind.string_)
        {
            auto prefixToken = advance();
            auto stringToken = consume(TokenKind.string_, "Expected string literal after interpolation prefix");
            return parseInterpolatedStringLiteral(prefixToken, stringToken);
        }
        if (match(TokenKind.number))
        {
            auto token = previous();
            Value value;
            try
                value = canFind(token.lexeme, ".")
                    ? Value.from(token.lexeme.to!double)
                    : Value.from(token.lexeme.to!long);
            catch (Exception error)
                throw locatedException(error.msg, token.line, token.column);
            return locatedExpression(new LiteralExpression(value), token);
        }
        if (match(TokenKind.string_))
        {
            return locatedExpression(new LiteralExpression(Value.from(previous().lexeme)), previous());
        }
        if (match(TokenKind.keywordTrue))
        {
            return locatedExpression(new LiteralExpression(Value.from(true)), previous());
        }
        if (match(TokenKind.keywordFalse))
        {
            return locatedExpression(new LiteralExpression(Value.from(false)), previous());
        }
        if (match(TokenKind.keywordNull))
        {
            return locatedExpression(new LiteralExpression(Value.nullValue()), previous());
        }
        if (match(TokenKind.dollar))
        {
            return locatedExpression(new UnaryExpression(previous().lexeme, null), previous());
        }
        if (match(TokenKind.identifier))
        {
            auto node = locatedExpression(new VariableExpression(previous().lexeme), previous());
            return node;
        }
        if (match(TokenKind.keywordThis))
        {
            return locatedExpression(new VariableExpression("this"), previous());
        }
        if (match(TokenKind.leftBracket))
        {
            return parseArrayLiteral(previous());
        }
        if (match(TokenKind.leftBrace))
        {
            return parseTableLiteral(previous());
        }
        if (match(TokenKind.leftParen))
        {
            auto expression = parseExpression();
            consume(TokenKind.rightParen, "Expected ')' after grouping");
            return expression;
        }

        auto token = peek();
        throw locatedException(format("Unexpected token %s at %s:%s", token.kind, token.line, token.column), token.line, token.column);
        assert(0);
    }

    Expression parseInterpolatedStringLiteral(Token prefixToken, Token stringToken)
    {
        auto parts = appender!(Expression[])();
        auto literalBuffer = appender!(char[])();

        size_t sourceLine = stringToken.line;
        size_t sourceColumn = stringToken.column + 1;
        size_t cursor = 0;
        while (cursor < stringToken.lexeme.length)
        {
            auto current = stringToken.lexeme[cursor];
            if (current == '\\')
            {
                literalBuffer.put(readStringEscape(stringToken.lexeme, cursor, sourceLine, sourceColumn));
                sourceColumn += 2;
                continue;
            }
            if (current == '$')
            {
                if (peekChar(stringToken.lexeme, cursor + 1) == '$')
                {
                    literalBuffer.put('$');
                    cursor += 2;
                    sourceColumn += 2;
                    continue;
                }
                if (peekChar(stringToken.lexeme, cursor + 1) != '(')
                {
                    literalBuffer.put('$');
                    ++cursor;
                    ++sourceColumn;
                    continue;
                }

                flushLiteralPart(parts, literalBuffer, prefixToken);

                auto end = cursor + 2;
                auto expressionLine = sourceLine;
                auto expressionColumn = sourceColumn + 2;
                sourceColumn += 2;
                scanInterpolationEnd(stringToken.lexeme, end, sourceLine, sourceColumn);
                auto embedded = stringToken.lexeme[cursor + 2 .. end];
                auto embeddedExpressions = parseInterpolationExpressionSequence(embedded, prefixToken, expressionLine, expressionColumn);
                foreach (expression; embeddedExpressions)
                {
                    // Convert each value before concatenation, including a lone
                    // interpolation and adjacent array/numeric expressions.
                    parts.put(locatedExpression(new CastExpression("string", expression, true), prefixToken));
                }
                cursor = end + 1;
                ++sourceColumn;
                continue;
            }

            literalBuffer.put(current);
            advanceStringPosition(stringToken.lexeme, cursor, sourceLine, sourceColumn);
        }

        flushLiteralPart(parts, literalBuffer, prefixToken);
        if (parts.data.length == 0)
        {
            return makeStringLiteralExpression(prefixToken, "");
        }

        auto expression = parts.data[0];
        foreach (part; parts.data[1 .. $])
        {
            auto concat = locatedExpression(new BinaryExpression(expression, "~", part), prefixToken);
            expression = concat;
        }
        return expression;
    }

    void flushLiteralPart(ref typeof(appender!(Expression[])()) parts,
        ref typeof(appender!(char[])()) literalBuffer,
        Token token)
    {
        if (literalBuffer.data.length == 0)
        {
            return;
        }
        parts.put(makeStringLiteralExpression(token, literalBuffer.data.idup));
        literalBuffer.clear();
    }

    Expression makeStringLiteralExpression(Token token, string text)
    {
        auto literal = locatedExpression(new LiteralExpression(Value.from(text)), token);
        return literal;
    }

    Expression[] parseInterpolationExpressionSequence(string source, Token contextToken, size_t baseLine, size_t baseColumn)
    {
        Token[] embeddedTokens;
        TokenBuffer!8 scratch;
        try{embeddedTokens=scratch.scan(source);}
        catch(Exception error){
            auto diagnostic=scriptDiagnostic(error);
            if(diagnostic.line)throw locatedException(error.msg,baseLine+diagnostic.line-1,
                diagnostic.line==1 ? baseColumn+diagnostic.column-1 : diagnostic.column);
            throw error;
        }
        foreach(ref token;embeddedTokens){if(token.line==1)token.column+=baseColumn-1;token.line+=baseLine-1;}
        auto embeddedParser = Parser(embeddedTokens, 0);
        auto expressions = embeddedParser.parseExpressionList();
        if (!embeddedParser.check(TokenKind.eof))
        {
            auto unexpected = embeddedParser.peek();
            throw locatedException(format("Unexpected token in interpolation expression at %s:%s",
                unexpected.line, unexpected.column), unexpected.line, unexpected.column);
        }
        return expressions;
    }

    char peekChar(string source, size_t index) const
    {
        return index < source.length ? source[index] : '\0';
    }

    Expression parseArrayLiteral(Token startToken)
    {
        if (match(TokenKind.colon))
        {
            consume(TokenKind.rightBracket, "Expected ']' after ':' in empty associative array");
            return locatedExpression(new AssociativeArrayExpression(), startToken);
        }
        auto items = appender!(Expression[])();
        auto spreads = appender!(bool[])();
        if (!check(TokenKind.rightBracket))
        {
            do
            {
                auto isSpread = match(TokenKind.ellipsis);
                items.put(parseExpression());
                spreads.put(isSpread);
                if (items.data.length == 1 && !isSpread && match(TokenKind.colon))
                {
                    Expression[] keys = [items.data[0]];
                    Expression[] values = [parseExpression()];
                    while (match(TokenKind.comma) && !check(TokenKind.rightBracket))
                    {
                        keys ~= parseExpression();
                        consume(TokenKind.colon, "Expected ':' after associative array key");
                        values ~= parseExpression();
                    }
                    consume(TokenKind.rightBracket, "Expected ']' after associative array literal");
                    return locatedExpression(new AssociativeArrayExpression(keys, values), startToken);
                }
            }
            while (match(TokenKind.comma) && !check(TokenKind.rightBracket));
        }
        consume(TokenKind.rightBracket, "Expected ']' after array literal");
        return locatedExpression(new ArrayExpression(items.data, spreads.data), startToken);
    }

    Expression parseTableLiteral(Token startToken)
    {
        auto entries = appender!(TableEntry[])();
        size_t arrayIndex = 0;
        if (!check(TokenKind.rightBrace))
        {
            do
            {
                if (match(TokenKind.ellipsis))
                {
                    auto entry = new TableEntry("", null, parseExpression());
                    entry.isSpread = true;
                    entries.put(entry);
                    continue;
                }
                if (match(TokenKind.leftBracket))
                {
                    auto keyExpression = parseExpression();
                    consume(TokenKind.rightBracket, "Expected ']' after table key expression");
                    consume(TokenKind.equal, "Expected '=' after table key expression");
                    entries.put(new TableEntry("", keyExpression, parseExpression()));
                    continue;
                }

                if (check(TokenKind.identifier) || check(TokenKind.string_))
                {
                    auto checkpoint = position;
                    auto key = parseTableKey();
                    if (match(TokenKind.equal))
                    {
                        entries.put(new TableEntry(key, null, parseExpression()));
                        continue;
                    }
                    position = checkpoint;
                }

                entries.put(new TableEntry(arrayIndex.to!string, null, parseExpression(), true));
                ++arrayIndex;
            }
            while (match(TokenKind.comma) && !check(TokenKind.rightBrace));
        }
        consume(TokenKind.rightBrace, "Expected '}' after table literal");
        return locatedExpression(new TableExpression(entries.data), startToken);
    }

    void parseTypedFunctionSignature(out string[] parameterTypes, out string[] parameters,
        out bool variadic, out Statement[] body, out Expression[] defaults, out bool[] lazyParameters, out bool[] refParameters)
    {
        parseFunctionParameters(parameterTypes, parameters, defaults, variadic, true, lazyParameters, refParameters);
        consume(TokenKind.leftBrace, "Expected '{' before function body");
        body = parseBlockTail();
    }

    void parseFunctionParameters(out string[] types, out string[] names, out Expression[] defaults,
        out bool variadic, bool allowVariadic, out bool[] lazyParameters, out bool[] refParameters)
    {
        consume(TokenKind.leftParen, "Expected '(' before function parameters");
        bool seenDefault;
        Expression[] values;
        if (!check(TokenKind.rightParen)) do
        {
            // Keep a type or variable named 'ref' valid; recognize the modifier
            // only where another type and parameter name follow it.
            bool isRef = isRefParameterModifier(position);
            if (isRef) advance();
            refParameters ~= isRef;
            bool isLazy = check(TokenKind.identifier) && peek().lexeme == "lazy";
            requireLocated(!isRef || !isLazy, "ref and lazy cannot be combined", peek().line, peek().column);
            if (isLazy) advance();
            lazyParameters ~= isLazy;
            types ~= parseTypeName();
            auto name = consume(TokenKind.identifier, "Expected parameter name");
            names ~= name.lexeme;
            bool rest = match(TokenKind.ellipsis);
            requireLocated(!isRef || !rest, "ref variadic parameters are not supported", name.line, name.column);
            requireLocated(!isLazy || !rest, "Lazy variadic parameters are not supported", name.line, name.column);
            requireLocated(!rest || allowVariadic, "Variadic lambdas are not supported", name.line, name.column);
            Expression value;
            if (match(TokenKind.equal))
            {
                requireLocated(!isRef, "A ref parameter cannot have a default", name.line, name.column);
                requireLocated(!rest, "A variadic parameter cannot have a default", name.line, name.column);
                requireLocated(!isLazy, "Lazy default arguments are not supported", name.line, name.column);
                value = parseExpression();seenDefault = true;
            }
            else requireLocated(!seenDefault || rest,
                "Required parameters must precede default parameters", name.line, name.column);
            if (seenDefault)
            {
                if (!values.length) values.length = names.length - 1;
                values ~= value;
            }
            if (rest) { variadic = true;break; }
        } while (match(TokenKind.comma));
        consume(TokenKind.rightParen, "Expected ')' after parameters");
        if (seenDefault) defaults = values;
    }

    string parseTypeName()
    {
        string result;
        if (match(TokenKind.leftParen))
        {
            result = parseTypeName();
            consume(TokenKind.rightParen, "Expected ')' after parenthesized type");
        }
        else if (match(TokenKind.string_))
        {
            result = stringLiteralType(previous().lexeme);
        }
        else if (match(TokenKind.keywordNull))
        {
            result = "null";
        }
        else
        {
            result = consume(TokenKind.identifier, "Expected type name").lexeme;
            while (match(TokenKind.dot))
                result ~= "." ~ consume(TokenKind.identifier, "Expected qualified type name").lexeme;
        }
        while (match(TokenKind.leftBracket))
        {
            result ~= "[";
            if (!check(TokenKind.rightBracket)) result ~= parseTypeName();
            consume(TokenKind.rightBracket, "Expected ']' after container key type");
            result ~= "]";
        }
        if (match(TokenKind.keywordDelegate))
        {
            result ~= " delegate(";
            consume(TokenKind.leftParen, "Expected '(' after delegate");
            auto argumentTypes = appender!(string[])();
            if (!check(TokenKind.rightParen))
            {
                do
                {
                    argumentTypes.put(parseTypeName());
                }
                while (match(TokenKind.comma));
            }
            consume(TokenKind.rightParen, "Expected ')' after delegate argument types");
            result ~= argumentTypes.data.join(",") ~ ")";
        }
        if (match(TokenKind.amp))
        {
            consume(TokenKind.bang, "Only '& !null' is supported in a type");
            consume(TokenKind.keywordNull, "Expected null after '& !' in a type");
            result = nonNullType(result);
        }
        return result;
    }

    void parseTypedLambdaParameters(out string[] parameterTypes, out string[] parameters,
        out Expression[] defaults, out bool[] lazyParameters, out bool[] refParameters)
    {
        bool variadic;
        parseFunctionParameters(parameterTypes, parameters, defaults, variadic, false, lazyParameters, refParameters);
    }


    Statement[] makeImplicitReturnBody(Expression expression)
    {
        auto returnStatement = new Statement(Statement.Kind.return_);
        returnStatement.line = expression.line;
        returnStatement.column = expression.column;
        returnStatement.expressions = [expression];
        returnStatement.expression = expression;
        return [returnStatement];
    }

    Statement[] makeImplicitSubroutineBody(Expression expression)
    {
        auto expressionStatement = new Statement(Statement.Kind.expression);
        expressionStatement.line = expression.line;
        expressionStatement.column = expression.column;
        expressionStatement.expression = expression;

        auto returnStatement = new Statement(Statement.Kind.return_);
        returnStatement.line = expression.line;
        returnStatement.column = expression.column;
        return [expressionStatement, returnStatement];
    }

    Statement[] parseImplicitSubroutineBody()
    {
        auto target = parseExpression();
        if (!match(TokenKind.equal, TokenKind.compoundAssign))
        {
            return makeImplicitSubroutineBody(target);
        }

        auto assignment = locatedStatement(Statement.Kind.assign, previous());
        setAssignmentOperator(assignment, previous(), [target]);
        assignment.target = target;
        assignment.targets = [target];
        assignment.expression = parseExpression();
        assignment.expressions = [assignment.expression];

        auto returnStatement = locatedStatement(Statement.Kind.return_, previous());
        return [assignment, returnStatement];
    }

    void markInstance(Statement statement)
    {
        requireLocated(!statement.isInstance && (statement.kind == Statement.Kind.variableDecl || statement.kind == Statement.Kind.import_),
            format("instance supports only variable and import declarations at %s:%s",
                statement.line, statement.column), statement.line, statement.column);
        statement.isInstance = true;
    }

    void setAssignmentOperator(Statement statement, Token token, Expression[] targets)
    {
        foreach(target;targets)requireLocated(!isWithAssignment(target),
            "with member assignment is not supported",target.line,target.column);
        foreach (target; targets) requireLocated(!hasNullConditionalAccess(target),
            "Null-conditional access cannot be an assignment target", target.line, target.column);
        if (token.kind != TokenKind.compoundAssign) return;
        requireLocated(targets.length == 1,
            format("Compound assignment requires a single target at %s:%s", token.line, token.column), token.line, token.column);
        auto target = targets[0];
        requireLocated(target.kind == Expression.Kind.variable || target.kind == Expression.Kind.get
            || (target.kind == Expression.Kind.index && !(cast(IndexExpression) target).isSlice),
            format("Invalid compound assignment target at %s:%s", target.line, target.column), target.line, target.column);
        statement.assignmentOperator = token.lexeme[0 .. $ - 1];
    }

    bool isWithAssignment(Expression target){
        if(target.kind==Expression.Kind.with_)return true;
        if(target.kind==Expression.Kind.get){auto get=cast(GetExpression)target;return get.withMember||isWithAssignment(get.target);}
        if(target.kind==Expression.Kind.index)return isWithAssignment((cast(IndexExpression)target).target);
        if(target.kind==Expression.Kind.call)return isWithAssignment((cast(CallExpression)target).callee);
        return false;
    }

    bool isLeadingWithPath(Expression target){
        if(target.kind==Expression.Kind.get)return (cast(GetExpression)target).withMember;
        if(target.kind==Expression.Kind.index)return isLeadingWithPath((cast(IndexExpression)target).target);
        if(target.kind==Expression.Kind.call)return isLeadingWithPath((cast(CallExpression)target).callee);
        return false;
    }

    bool isRefParameterModifier(size_t cursor) const
    {
        if (cursor >= tokens.length || tokens[cursor].kind != TokenKind.identifier
            || tokens[cursor].lexeme != "ref") return false;
        ++cursor;
        // A type named ref (including ref[], ref[K], and ref delegate(...))
        // remains a type when no complete following type/name pair exists.
        return scanType(cursor) && cursor < tokens.length && tokens[cursor].kind == TokenKind.identifier;
    }

    bool scanType(ref size_t cursor) const
    {
        if (cursor >= tokens.length) return false;
        if (tokens[cursor].kind == TokenKind.leftParen)
        {
            ++cursor;
            if (!scanType(cursor) || cursor >= tokens.length || tokens[cursor++].kind != TokenKind.rightParen) return false;
        }
        else
        {
            if (tokens[cursor].kind != TokenKind.identifier && tokens[cursor].kind != TokenKind.keywordNull) return false;
            ++cursor;
        }
        while (cursor < tokens.length && tokens[cursor].kind == TokenKind.dot)
        {
            ++cursor;
            if (cursor >= tokens.length || tokens[cursor].kind != TokenKind.identifier) return false;
            ++cursor;
        }
        while (cursor < tokens.length && tokens[cursor].kind == TokenKind.leftBracket)
        {
            ++cursor;
            if (cursor < tokens.length && tokens[cursor].kind != TokenKind.rightBracket
                && !scanType(cursor)) return false;
            if (cursor >= tokens.length || tokens[cursor++].kind != TokenKind.rightBracket) return false;
        }
        if (cursor < tokens.length && tokens[cursor].kind == TokenKind.keywordDelegate)
        {
            ++cursor;
            if (cursor >= tokens.length || tokens[cursor++].kind != TokenKind.leftParen) return false;
            if (cursor < tokens.length && tokens[cursor].kind != TokenKind.rightParen)
                while (true)
                {
                    if (!scanType(cursor)) return false;
                    if (cursor >= tokens.length || tokens[cursor].kind != TokenKind.comma) break;
                    ++cursor;
                }
            if (cursor >= tokens.length || tokens[cursor++].kind != TokenKind.rightParen) return false;
        }
        if (cursor < tokens.length && tokens[cursor].kind == TokenKind.amp)
        {
            if (cursor + 2 >= tokens.length || tokens[cursor + 1].kind != TokenKind.bang
                || tokens[cursor + 2].kind != TokenKind.keywordNull) return false;
            cursor += 3;
        }
        return true;
    }

    bool isTypedDeclaration() const
    {
        size_t cursor = position;
        return (check(TokenKind.identifier) || check(TokenKind.leftParen)) && scanType(cursor)
            && cursor < tokens.length && tokens[cursor].kind == TokenKind.identifier;
    }

    bool isFinallyClause() const
    {
        if (!check(TokenKind.identifier) || peek().lexeme != "finally" || peekAt(1).kind != TokenKind.leftBrace) return false;
        size_t depth;
        for (size_t cursor = position + 1; cursor < tokens.length; ++cursor)
        {
            if (tokens[cursor].kind == TokenKind.leftBrace) ++depth;
            else if (tokens[cursor].kind == TokenKind.rightBrace && --depth == 0)
            {
                // A pre-existing named table construction `finally{...};`
                // or its postfix/operator continuation keeps its old meaning.
                auto next = cursor + 1 < tokens.length ? tokens[cursor + 1].kind : TokenKind.eof;
                return ![TokenKind.semicolon, TokenKind.dot, TokenKind.optionalDot,
                    TokenKind.leftParen, TokenKind.leftBracket, TokenKind.comma,
                    TokenKind.question, TokenKind.coalesce, TokenKind.plus, TokenKind.minus,
                    TokenKind.star, TokenKind.slash, TokenKind.percent, TokenKind.tilde,
                    TokenKind.equalEqual, TokenKind.bangEqual, TokenKind.less, TokenKind.lessEqual,
                    TokenKind.greater, TokenKind.greaterEqual, TokenKind.amp, TokenKind.pipe,
                    TokenKind.caret, TokenKind.ampAmp, TokenKind.pipePipe, TokenKind.shiftLeft,
                    TokenKind.shiftRight, TokenKind.keywordIs].canFind(next);
            }
        }
        return true; // Let block parsing report an unterminated clause.
    }

    void validateFinallyBody(Statement[] body, size_t loops = 0, size_t breaks = 0)
    {
        foreach (statement; body)
        {
            if (statement.kind == Statement.Kind.functionDecl) continue;
            requireLocated(statement.kind != Statement.Kind.return_ && statement.kind != Statement.Kind.yield_,
                "return and yield cannot leave a finally block", statement.line, statement.column);
            requireLocated(statement.kind != Statement.Kind.break_ || breaks > 0,
                "break cannot leave a finally block", statement.line, statement.column);
            requireLocated(statement.kind != Statement.Kind.continue_ || loops > 0,
                "continue cannot leave a finally block", statement.line, statement.column);
            bool loop = statement.kind == Statement.Kind.while_ || statement.kind == Statement.Kind.for_
                || statement.kind == Statement.Kind.foreach_;
            validateFinallyBody(statement.body, loops + loop, breaks + loop);
            if (statement.elseBranch !is null) validateFinallyBody([statement.elseBranch], loops, breaks);
            foreach (branch; statement.switchCases) validateFinallyBody(branch.body, loops, breaks + 1);
        }
    }

    bool isTypedLambdaExpressionWithParen() const
    {
        if (!check(TokenKind.leftParen)) return false;
        size_t cursor = position + 1;
        if (cursor >= tokens.length) return false;
        if (tokens[cursor].kind != TokenKind.rightParen)
        {
            while (cursor < tokens.length)
            {
                if (isRefParameterModifier(cursor)) ++cursor;
                if (tokens[cursor].kind == TokenKind.identifier && tokens[cursor].lexeme == "lazy") ++cursor;
                if (!scanType(cursor)) return false;
                if (cursor >= tokens.length || tokens[cursor].kind != TokenKind.identifier) return false;
                ++cursor;
                if (cursor < tokens.length && tokens[cursor].kind == TokenKind.equal)
                {
                    ++cursor;
                    // 既定式の入れ子の括弧/配列/table内のカンマは引数区切りではありません。
                    size_t parens, brackets, braces;
                    while (cursor < tokens.length)
                    {
                        auto kind=tokens[cursor].kind;
                        if (!parens && !brackets && !braces
                            && (kind==TokenKind.comma || kind==TokenKind.rightParen)) break;
                        if(kind==TokenKind.leftParen)++parens;
                        else if(kind==TokenKind.rightParen){if(!parens)return false;--parens;}
                        else if(kind==TokenKind.leftBracket)++brackets;
                        else if(kind==TokenKind.rightBracket){if(!brackets)return false;--brackets;}
                        else if(kind==TokenKind.leftBrace)++braces;
                        else if(kind==TokenKind.rightBrace){if(!braces)return false;--braces;}
                        ++cursor;
                    }
                }
                if (cursor < tokens.length && tokens[cursor].kind == TokenKind.comma)
                {
                    ++cursor;
                    continue;
                }
                break;
            }
        }
        return cursor + 1 < tokens.length
            && tokens[cursor].kind == TokenKind.rightParen
            && (tokens[cursor + 1].kind == TokenKind.fatArrow
                || tokens[cursor + 1].kind == TokenKind.colonGreater
                || tokens[cursor + 1].kind == TokenKind.leftBrace);
    }

    Token consumeArrowLike(string message)
    {
        if (check(TokenKind.fatArrow) || check(TokenKind.colonGreater))
        {
            return advance();
        }
        auto token = peek();
        throw locatedException(format("%s at %s:%s", message, token.line, token.column), token.line, token.column);
        assert(0);
    }

    string parseModuleName()
    {
        if (match(TokenKind.string_))
        {
            return previous().lexeme;
        }

        auto parts = appender!(string[])();
        parts.put(consume(TokenKind.identifier, "Expected module name").lexeme);
        while (match(TokenKind.dot))
        {
            parts.put(consume(TokenKind.identifier, "Expected module segment after '.'").lexeme);
        }
        return parts.data.join(".");
    }

    string lastModuleSegment(string moduleName) const
    {
        auto lastDot = moduleName.lastIndexOf(".");
        if (lastDot == -1)
        {
            return moduleName;
        }
        return moduleName[lastDot + 1 .. $];
    }

    Token peekAt(size_t offset) const
    {
        auto index = position + offset;
        if (index < tokens.length)
        {
            return tokens[index];
        }
        return tokens[$ - 1];
    }

    bool match(TokenKind[] kinds...)
    {
        foreach (kind; kinds)
        {
            if (check(kind))
            {
                advance();
                return true;
            }
        }
        return false;
    }

    bool check(TokenKind kind) const
    {
        return position < tokens.length && tokens[position].kind == kind;
    }

    Token advance()
    {
        if (position < tokens.length)
        {
            ++position;
        }
        return previous();
    }

    Token previous() const
    {
        return tokens[position - 1];
    }

    Token peek() const
    {
        return tokens[position];
    }

    Token consume(TokenKind kind, string message)
    {
        if (check(kind))
        {
            return advance();
        }
        auto token = peek();
        throw locatedException(format("%s at %s:%s", message, token.line, token.column), token.line, token.column);
        assert(0);
    }
}

// パーサが既に持つ位置を構造化例外に残し、メッセージからの推測を避けます。
private void requireLocated(bool condition,string message,size_t line,size_t column){
    if(!condition)throw locatedException(message,line,column);
}
