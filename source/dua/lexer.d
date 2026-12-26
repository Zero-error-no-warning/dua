module dua.lexer;
import dua.string_literal;
import dua.execution : locatedException;

import std.array : appender;
import std.ascii : isAlpha, isAlphaNum, isDigit;
import std.conv : to;
import std.exception : enforce;
import std.format : format;

struct Token
{
    TokenKind kind;
    string lexeme;
    size_t line;
    size_t column;
}

enum TokenKind
{
    eof,
    identifier,
    number,
    string_,
    keywordAuto,
    keywordDelegate,
    keywordAlias,
    keywordStruct,
    keywordIs,
    keywordCast,
    keywordTry,
    keywordCatch,
    keywordReturn,
    keywordIf,
    keywordElse,
    keywordWhile,
    keywordFor,
    keywordForeach,
    keywordForeachReverse,
    keywordSwitch,
    keywordCase,
    keywordDefault,
    keywordBreak,
    keywordContinue,
    keywordYield,
    keywordTrue,
    keywordFalse,
    keywordNull,
    keywordThis,
    keywordImport,
    keywordInstance,
    keywordNew,
    keywordExport,
    keywordAs,
    keywordWith,
    plus,
    minus,
    star,
    slash,
    percent,
    dollar,
    tilde,
    bang,
    equal,
    compoundAssign,
    equalEqual,
    bangEqual,
    less,
    lessEqual,
    greater,
    greaterEqual,
    leftParen,
    rightParen,
    leftBracket,
    rightBracket,
    leftBrace,
    rightBrace,
    comma,
    dot,
    colon,
    colonGreater,
    question,
    coalesce,
    optionalDot,
    semicolon,
    amp,
    ampAmp,
    pipe,
    pipePipe,
    caret,
    shiftLeft,
    shiftRight,
    fatArrow,
    dotDot,
    ellipsis
}

Token[] lex(string source)
{
    auto tokens = appender!(Token[])();
    tokenize(source, tokens);
    return tokens.data;
}

// Short, immediately parsed inputs need no heap token list. Only lexemes
// (slices of source or decoded strings) may outlive this local buffer.
package(dua) struct TokenBuffer(size_t capacity)
{
    private Token[capacity] initial;
    private size_t count;
    private typeof(appender!(Token[])()) extra;
    @disable this(this);

    Token[] scan(string source)
    {
        assert(!count);
        tokenize(source, this);
        return data;
    }

    private Token[] data()
    {
        return count <= capacity ? initial[0 .. count] : extra.data;
    }

    private void put(Token token)
    {
        if (count < capacity) initial[count] = token;
        else
        {
            if (count == capacity) extra.put(initial[]);
            extra.put(token);
        }
        ++count;
    }
}

private void tokenize(Sink)(string source, ref Sink tokens)
{
    // A UTF-8 signature belongs to the file encoding, not the first token.
    size_t index = source.length >= 3 && source[0 .. 3] == "\xEF\xBB\xBF" ? 3 : 0;
    size_t line = 1;
    size_t column = index + 1; // Retain byte offsets in the original source.

    while (index < source.length)
    {
        auto current = source[index];
        auto startLine = line;
        auto startColumn = column;

        if (current == ' ' || current == '\t' || current == '\r')
        {
            ++index;
            ++column;
            continue;
        }
        if (current == '\n')
        {
            ++index;
            ++line;
            column = 1;
            continue;
        }
        if (current == '/' && peek(source, index + 1) == '/')
        {
            while (index < source.length && source[index] != '\n')
            {
                ++index;
                ++column;
            }
            continue;
        }
        if (current == '#')
        {
            while (index < source.length && source[index] != '\n')
            {
                ++index;
                ++column;
            }
            continue;
        }
        if (current == '/' && peek(source, index + 1) == '+')
        {
            size_t nesting = 1;
            index += 2;
            column += 2;
            while (index < source.length && nesting > 0)
            {
                if (source[index] == '\n')
                {
                    ++index;
                    ++line;
                    column = 1;
                    continue;
                }
                if (source[index] == '/' && peek(source, index + 1) == '+')
                {
                    ++nesting;
                    index += 2;
                    column += 2;
                    continue;
                }
                if (source[index] == '+' && peek(source, index + 1) == '/')
                {
                    --nesting;
                    index += 2;
                    column += 2;
                    continue;
                }
                ++index;
                ++column;
            }
            if(nesting != 0)throw locatedException(format("Unterminated block comment at %s:%s", startLine, startColumn),startLine,startColumn);
            continue;
        }
        if (isAlpha(current) || current == '_')
        {
            auto start = index;
            while (index < source.length && (isAlphaNum(source[index]) || source[index] == '_'))
            {
                ++index;
                ++column;
            }
            auto lexeme = source[start .. index];
            tokens.put(Token(keywordFor(lexeme), lexeme, line, startColumn));
            continue;
        }
        if (isDigit(current))
        {
            auto start = index;
            bool seenDot;
            // Keep range/spread operators and member access separate from numbers.
            while (index < source.length && (isDigit(source[index])
                || (!seenDot && source[index] == '.'
                    && peek(source, index + 1) != '.'
                    && !isAlpha(peek(source, index + 1))
                    && peek(source, index + 1) != '_')))
            {
                if (source[index] == '.')
                {
                    seenDot = true;
                }
                ++index;
                ++column;
            }
            tokens.put(Token(TokenKind.number, source[start .. index], line, startColumn));
            continue;
        }
        if (current == '"')
        {
            bool interpolated = tokens.data.length > 0
                && tokens.data[$ - 1].kind == TokenKind.identifier
                && tokens.data[$ - 1].lexeme == "i";
            auto raw = scanStringLiteral(source, index, line, column, interpolated);
            auto text = interpolated ? raw : decodeStringLiteral(raw, startLine, startColumn + 1);
            tokens.put(Token(TokenKind.string_, text, startLine, startColumn));
            continue;
        }

        TokenKind kind;
        string lexeme = source[index .. index + 1];
        bool consumed = true;
        switch (current)
        {
            case '+': kind = TokenKind.plus; break;
            case '-': kind = TokenKind.minus; break;
            case '*': kind = TokenKind.star; break;
            case '/': kind = TokenKind.slash; break;
            case '%': kind = TokenKind.percent; break;
            case '$': kind = TokenKind.dollar; break;
            case '~': kind = TokenKind.tilde; break;
            case '(': kind = TokenKind.leftParen; break;
            case ')': kind = TokenKind.rightParen; break;
            case '[': kind = TokenKind.leftBracket; break;
            case ']': kind = TokenKind.rightBracket; break;
            case '{': kind = TokenKind.leftBrace; break;
            case '}': kind = TokenKind.rightBrace; break;
            case ',': kind = TokenKind.comma; break;
            case '.':
                if (peek(source, index + 1) == '.' && peek(source, index + 2) == '.')
                {
                    kind = TokenKind.ellipsis;
                    lexeme = source[index .. index + 3];
                    index += 2;
                    column += 2;
                }
                else if (peek(source, index + 1) == '.')
                {
                    kind = TokenKind.dotDot;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else
                {
                    kind = TokenKind.dot;
                }
                break;
            case ':':
                if (peek(source, index + 1) == '>')
                {
                    kind = TokenKind.colonGreater;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else
                {
                    kind = TokenKind.colon;
                }
                break;
            case '?':
                if (peek(source, index + 1) == '?')
                {
                    kind = TokenKind.coalesce;
                    lexeme = source[index .. index + 2];
                    ++index; ++column;
                }
                else if (peek(source, index + 1) == '.')
                {
                    kind = TokenKind.optionalDot;
                    lexeme = source[index .. index + 2];
                    ++index; ++column;
                }
                else kind = TokenKind.question;
                break;
            case ';': kind = TokenKind.semicolon; break;
            case '&':
                if (peek(source, index + 1) == '&')
                {
                    kind = TokenKind.ampAmp;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else
                {
                    kind = TokenKind.amp;
                }
                break;
            case '|':
                if (peek(source, index + 1) == '|')
                {
                    kind = TokenKind.pipePipe;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else
                {
                    kind = TokenKind.pipe;
                }
                break;
            case '^': kind = TokenKind.caret; break;
            case '!':
                if (peek(source, index + 1) == '=')
                {
                    kind = TokenKind.bangEqual;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else
                {
                    kind = TokenKind.bang;
                }
                break;
            case '=':
                if (peek(source, index + 1) == '>')
                {
                    kind = TokenKind.fatArrow;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else if (peek(source, index + 1) == '=')
                {
                    kind = TokenKind.equalEqual;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else
                {
                    kind = TokenKind.equal;
                }
                break;
            case '<':
                if (peek(source, index + 1) == '<')
                {
                    kind = TokenKind.shiftLeft;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else if (peek(source, index + 1) == '=')
                {
                    kind = TokenKind.lessEqual;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else
                {
                    kind = TokenKind.less;
                }
                break;
            case '>':
                if (peek(source, index + 1) == '>')
                {
                    kind = TokenKind.shiftRight;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else if (peek(source, index + 1) == '=')
                {
                    kind = TokenKind.greaterEqual;
                    lexeme = source[index .. index + 2];
                    ++index;
                    ++column;
                }
                else
                {
                    kind = TokenKind.greater;
                }
                break;
            default:
                consumed = false;
                break;
        }

        if(!consumed)throw locatedException(format("Unexpected character '%s' at %s:%s", current.to!string, line, column),line,column);
        // Extend only the arithmetic, concatenation, bitwise and shift tokens.
        switch (kind)
        {
            case TokenKind.plus, TokenKind.minus, TokenKind.star, TokenKind.slash,
                 TokenKind.percent, TokenKind.tilde, TokenKind.amp, TokenKind.pipe,
                 TokenKind.caret, TokenKind.shiftLeft, TokenKind.shiftRight:
                if (peek(source, index + 1) == '=')
                {
                    kind = TokenKind.compoundAssign;
                    lexeme ~= "=";
                    ++index;
                    ++column;
                }
                break;
            default:
                break;
        }
        tokens.put(Token(kind, lexeme, line, startColumn));
        ++index;
        ++column;
    }

    tokens.put(Token(TokenKind.eof, "", line, column));
}

private TokenKind keywordFor(string identifier)
{
    switch (identifier)
    {
        case "auto": return TokenKind.keywordAuto;
        case "delegate": return TokenKind.keywordDelegate;
        case "alias": return TokenKind.keywordAlias;
        case "struct": return TokenKind.keywordStruct;
        case "is": return TokenKind.keywordIs;
        case "cast": return TokenKind.keywordCast;
        case "try": return TokenKind.keywordTry;
        case "catch": return TokenKind.keywordCatch;
        case "return": return TokenKind.keywordReturn;
        case "if": return TokenKind.keywordIf;
        case "else": return TokenKind.keywordElse;
        case "while": return TokenKind.keywordWhile;
        case "for": return TokenKind.keywordFor;
        case "foreach": return TokenKind.keywordForeach;
        case "foreach_reverse": return TokenKind.keywordForeachReverse;
        case "switch": return TokenKind.keywordSwitch;
        case "case": return TokenKind.keywordCase;
        case "default": return TokenKind.keywordDefault;
        case "break": return TokenKind.keywordBreak;
        case "continue": return TokenKind.keywordContinue;
        case "yield": return TokenKind.keywordYield;
        case "true": return TokenKind.keywordTrue;
        case "false": return TokenKind.keywordFalse;
        case "null": return TokenKind.keywordNull;
        case "this": return TokenKind.keywordThis;
        case "import": return TokenKind.keywordImport;
        case "instance": return TokenKind.keywordInstance;
        case "new": return TokenKind.keywordNew;
        case "export": return TokenKind.keywordExport;
        case "as": return TokenKind.keywordAs;
        case "with": return TokenKind.keywordWith;
        default: return TokenKind.identifier;
    }
}

private char peek(string source, size_t index)
{
    return index < source.length ? source[index] : '\0';
}

unittest
{
    auto tokens = lex("+= -= *= /= %= ~= &= |= ^= <<= >>=\n== != <= >= => << >> && || =");
    size_t column = 1;
    foreach (index, spelling; ["+=", "-=", "*=", "/=", "%=", "~=", "&=", "|=", "^=", "<<=", ">>="])
    {
        assert(tokens[index].kind == TokenKind.compoundAssign);
        assert(tokens[index].lexeme == spelling);
        assert(tokens[index].line == 1);
        assert(tokens[index].column == column);
        column += spelling.length + 1;
    }
    foreach (index, kind; [TokenKind.equalEqual, TokenKind.bangEqual, TokenKind.lessEqual,
        TokenKind.greaterEqual, TokenKind.fatArrow, TokenKind.shiftLeft, TokenKind.shiftRight,
        TokenKind.ampAmp, TokenKind.pipePipe, TokenKind.equal])
    {
        assert(tokens[index + 11].kind == kind);
        assert(tokens[index + 11].line == 2);
        assert(tokens[index + 11].column == index * 3 + 1);
    }
}

unittest
{
    foreach (spelling; ["0.", "1.", "42.", "1.25"])
    {
        foreach (suffix; ["", " ", "\n", ";", "+2", ")", "]", ",",
            "# comment", "// comment", "/+ comment +/"])
        {
            auto tokens = lex(spelling ~ suffix);
            assert(tokens[0].kind == TokenKind.number);
            assert(tokens[0].lexeme == spelling);
        }
    }

    auto tokens = lex("1.\n42.;");
    assert(tokens[1].line == 2 && tokens[1].column == 1);
    assert(tokens[2].kind == TokenKind.semicolon && tokens[2].column == 4);
}

unittest
{
    auto expectedKinds = [TokenKind.dotDot, TokenKind.ellipsis,
        TokenKind.dot, TokenKind.dot, TokenKind.dot, TokenKind.dot];
    foreach (index, source; ["1..3", "1...values", "1.foo", "1._foo", "1.new", "1.instance"])
    {
        auto tokens = lex(source);
        assert(tokens[0].kind == TokenKind.number && tokens[0].lexeme == "1");
        assert(tokens[1].column == 2);
        assert(tokens[1].kind == expectedKinds[index]);
    }
}

unittest
{
    auto tokens = lex("auto range = 1..3; # comment\nauto member = 1.foo;");
    assert(tokens[3].kind == TokenKind.number && tokens[3].lexeme == "1");
    assert(tokens[4].kind == TokenKind.dotDot);
    assert(tokens[5].kind == TokenKind.number && tokens[5].lexeme == "3");
    assert(tokens[10].kind == TokenKind.number && tokens[10].lexeme == "1");
    assert(tokens[11].kind == TokenKind.dot);
    assert(tokens[12].kind == TokenKind.identifier && tokens[12].lexeme == "foo");
}

unittest
{
    auto tokens = lex("# [ and { always begin a comment\nauto value = [1];");
    assert(tokens[0].kind == TokenKind.keywordAuto);
    assert(tokens[1].kind == TokenKind.identifier && tokens[1].lexeme == "value");
    assert(tokens[3].kind == TokenKind.leftBracket);
}
