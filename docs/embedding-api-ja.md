# Dua 埋め込み API リファレンス

この文書は公開入口 `module dua` の API を、用途別に説明します。最初のプログラムは[入門ガイド](public-guide-ja.md)、スクリプト構文は[言語リファレンス](language-reference-ja.md)を参照してください。

## 1. 公開ファサード

```d
import dua;

auto engine = new Dua.ScriptEngine();
```

`Dua` 名前空間は次を公開します。

| 型 | 役割 |
|---|---|
| `Dua.ScriptEngine` | グローバル環境、モジュールキャッシュ、実行状態を持つエンジン |
| `Dua.ModuleHandle` | 所有元エンジンと独立したモジュールスコープを結ぶ薄いハンドル |
| `Dua.ScriptModule` | `ModuleHandle` の後方互換 alias |
| `Dua.Value`, `Dua.ValueKind`, `Dua.CallableValue` | D と Dua の境界値 |
| `Dua.BorrowedArguments`, `Dua.BorrowedNativeFunction` | 呼び出し中にだけ引数列を参照する動的な D 関数 |
| `Dua.RunOutcome`, `Dua.RunErrorKind` | Safe API の結果と失敗分類 |
| `Dua.ExecutionLimits`, `Dua.RunOptions` | 実行予算と事前検査設定 |
| `Dua.CheckDiagnostic` | 静的診断の位置とメッセージ |

`module dua` は `dua.runtime` と `dua.value` も public import します。利用側では互換性のある入口として `Dua.*` を使うと、内部モジュールへの直接依存を減らせます。

## 2. ScriptEngine のライフサイクル

```d
auto engine = new Dua.ScriptEngine();
```

生成時に新しいグローバル環境、標準ライブラリ、モジュール検索設定が作られます。グローバル値、ロード済み宣言、モジュールキャッシュは同じインスタンス内で保持されます。テナントや信頼境界をまたいで不用意に共有せず、必要なら処理単位でエンジンを作ってください。

Dua のオブジェクトは D GC の管理下です。手動 GC API はありません。不要になったエンジンや大きな `Value` への参照をホスト側で手放してください。

## 3. 実行、ロード、呼び出し

### 3.1 API 一覧

| API | 成功時 | 用途 |
|---|---|---|
| `run(source[, options])` | `Value` | ソースを実行し、トップレベルの結果を返す |
| `runFile(path[, options])` | `Value` | UTF-8 テキストファイルを読み実行する |
| `load(source)` / `loadFile(path)` | `void` | 同じグローバル環境へ宣言をロードする |
| `loadModule(name)` | `ModuleHandle` | 登録済み、または検索可能なモジュールを独立スコープでロードする |
| `loadModuleFile(path)` | `ModuleHandle` | 指定した Dua ファイルを独立スコープのモジュールとしてロードする |
| `call(name, args = [])` | `Value` | グローバル関数を D から呼ぶ |
| `getGlobal(name)` / `engine[name]` | `Value` | グローバル値を取得する |
| `runSafe`, `runFileSafe` | `RunOutcome` | 実行失敗を値として受け取る |
| `loadSafe`, `loadFileSafe` | `RunOutcome` | ロード失敗を値として受け取る |
| `loadModuleSafe(name)` | `RunOutcome` | モジュールのロード失敗を値として受け取る |
| `loadModuleFileSafe(path)` | `RunOutcome` | ファイルをモジュールとしてロードした際の失敗を値として受け取る |

非 Safe API は字句・構文・実行・ファイルエラーを例外として送出します。ユーザー提供ソースや通常運用で失敗し得る処理には Safe API を推奨します。

```d
engine.load(q{
    int add(int a, int b) { return a + b; }
});

auto answer = engine.call("add", [Dua.Value.from(20), Dua.Value.from(22)]);
assert(answer.toInt() == 42);
```

`load` もトップレベル文を実行しますが、結果を返す用途ではなく環境へのロード用途です。

### 3.2 D からモジュールをロードする

```d
engine.registerModule("game.rules", q{
    auto privateBase = 40;
    export auto answer = privateBase + 2;
    export int calculate(int value) { return value + privateBase; }
});

auto rules = engine.loadModule("game.rules");
assert(rules["answer"].toInt() == 42);
auto result = rules.call("calculate", [Dua.Value.from(10)]);

// ファイルを直接モジュールとしてロードする場合
auto settings = engine.loadModuleFile("config/settings.dua");
```

`loadModule` は `require` と同じ登録ソース、検索パス、ローダー、キャッシュを利用します。各モジュールは専用のファイルスコープで評価されるため、非 export 宣言は他のファイルへ漏れず、別モジュールで同名のローカル変数を宣言できます。失敗を例外ではなく `RunOutcome` で扱う場合は `loadModuleSafe` を使います。

`loadModule` と `loadModuleFile` はともに `ModuleHandle` を返します。`newModule(name)` で D 側から作ったモジュールも同じレジストリに入り、同じ名前を `loadModule` すると同一ハンドルが返ります。`handle.call(name, args)` は callable 検査、引数コピー、call depth 制限、call stack と例外 stack trace を含む所有元 `ScriptEngine` の共通呼び出し経路を必ず通ります。

`exportsValue()` は Dua の `import name as alias` と低レベル連携のための export テーブルです。通常の D 埋め込みコードでは、エンジン管理を迂回しない `ModuleHandle.call` とハンドルの添字を推奨します。後方互換の `Value.call` は一般テーブルの簡易呼び出しとして残っていますが、エンジンの call depth、call stack、実行量管理の対象外です。

`export` 文は実行時に所属実体の公開テーブルを直接更新します。循環 import やDへのコールバックから実行済みの export を参照でき、先に取得した `exportsValue()` も後続の追加を観測します。未実行の export はまだ参照できません。ソースモジュールの初期化失敗時は、そのロードで新たにキャッシュした依存先も除去して公開テーブルを空にし、所属関数の以後の呼び出しを拒否します。共有値や外部への副作用は巻き戻しません。

### モジュールの実体を生成する

`ScriptEngine.instantiateModule(name)` と `ModuleHandle.instantiate()` は、Dua の `new` と同じ内部処理で新しい `ModuleHandle` を返します。通常変数は同じモジュールの全実体で共有し、instance宣言の初期化式を生成ごとに再評価します。生成したハンドルからさらに `instantiate()` しても、元のソース定義から生成します。

```d
engine.registerModule("actor", q{
    int totalDamage = 0;
    instance int hp = 100;
    export void damage(int amount) { hp -= amount; totalDamage += amount; }
    export int health() { return hp; }
    export int total() { return totalDamage; }
});
auto defaultActor = engine.loadModule("actor");
defaultActor.call("damage", [Dua.Value.from(10)]);
auto player = engine.instantiateModule("actor");
auto enemy = defaultActor.instantiate();
player.call("damage", [Dua.Value.from(20)]);
assert(defaultActor.call("health").toInt() == 90);
assert(player.call("health").toInt() == 80);
assert(enemy.call("health").toInt() == 100);
assert(enemy.call("total").toInt() == 30);
```

名前による生成は必要なら先に既定の実体をロードします。生成失敗は例外で通知され、部分的なハンドルは返されません。追加実体は `package.loaded` / import / require の既定キャッシュに登録されません。`exportsValue()` を `bind` した値もDuaの `new` に使用できます。

`newModule(name)` は空のホスト用モジュールを登録する別の操作です。生成用ソース定義を持たないため `instantiate()` の対象外です。グローバルハンドルと、戻りtableを公開する旧形式も対象外です。生成用の宣言は `registerModule` のソースまたはロード元ファイルに記述し、明示的な `export` を使用してください。ハンドルへの追加 `load` / `bind` は生成用ソースを変更せず、追加load中のinstance宣言は拒否します。

### 3.3 D から空のモジュールを作る

`newModule(name)` は、エンジンのグローバルとは別のトップレベル状態を持つ空の `ModuleHandle` を作り、同時に import 可能にします。`bind`、`bindAuto`、`bindNative`、`bindBorrowedNative` で追加した値はモジュールの export として公開されます。

`ScriptEngine.globalModule` はグローバル環境を表す特殊な `ModuleHandle` です。`ScriptEngine` はこのハンドルを composition で所有し、従来の `bind`、`bindAuto`、`bindNative`、添字、`run`、`load`、`call` API は同じグローバルハンドルへ転送する互換ファサードです。エンジン自体がハンドルを継承するわけではありません。

グローバルハンドルでは bind 値と `load` のトップレベル宣言が通常のグローバルとして公開されます。通常モジュールでは専用環境を使い、D の bind 値と明示的な `export` だけを import 側へ公開します。非 export 宣言はハンドルの添字や `get` から見えませんが、export 関数のクロージャからは参照できます。

両方のハンドルで `run` は永続環境を親とする一時的な子環境を使うため、宣言を永続化しません。`load` はハンドルの永続トップレベル環境で評価し、通常宣言をそのスコープに保持します。

```d
auto gameModule = engine.newModule("game.module");
gameModule.bindAuto("player", player);
gameModule.load(q{
    auto privateBonus = 10;
    export int score(int base) { return base + privateBonus; }
});
```

Dua 側では通常のモジュールと同じ構文で参照できます。

```dua
import game.module as gm;
auto pl = gm.player;
auto score = gm.score(32);
```

`ModuleHandle` は `run` / `runSafe`、`load` / `loadSafe`、`loadFile` / `loadFileSafe`、`call`、添字アクセスも提供します。ロードしたソースの通常の宣言はそのモジュール内だけに保持され、`export` 宣言だけが import 経由で公開されます。同名モジュールは重複作成できません。`clearModuleCache()` は評価済みソースモジュールだけをレジストリから除き、D で作成したモジュールは登録されたままにします。

内部的に `ModuleHandle` が別のインタプリタを持つわけではありません。字句解析、構文解析、評価、実行制限、import、export の処理は所有元の `ScriptEngine` に集約され、`ModuleHandle` は専用の `Environment` と export テーブルを選択する薄いスコープファサードです。また、`bindAuto` と添字代入の型変換実装も両者で共通化されています。そのためエンジンとモジュールで Dua の評価規則が分岐せず、通常変数はモジュールの共有環境、instance変数と直下の関数宣言は実体の環境へ保持されます。

ファイルパスが既に分かっている場合は `loadModuleFile(path)` を使います。`runFile` が戻り値だけを返す一時実行、`loadFile` が共有グローバル環境へのロードであるのに対し、`loadModuleFile` はファイルを専用スコープで評価し、その `ModuleHandle` を返します。ファイルパスはキャッシュキーにもなります。Safe API は `loadModuleFileSafe(path)` です。

### 3.4 RunOutcome

```d
auto out = engine.runSafe("return missing + 1;");
if (!out.ok)
{
    // out.errorKind, out.errorMessage, out.stackTrace
}
else
{
    auto value = out.value;
}
```

| フィールド | 内容 |
|---|---|
| `ok` | 成功したか |
| `value` | 成功時の戻り値 |
| `errorMessage` | 失敗メッセージ |
| `stackTrace` | Dua 関数呼び出しスタック |
| `errorKind` | `none`, `runtime`, `stepLimit`, `callDepthLimit` |
| `stepsExecuted` | 今回消費した概算ステップ |

`errorMessage` には発生元のファイルパスまたはモジュール名が含まれます（例: `[expression @ scripts/main.dua:1:8] Undefined variable 'missing'`）。ファイル API は渡されたパス、モジュール API はモジュール名を使い、読み込み済み関数やラムダも定義元を保持します。字句・構文・事前型検査のエラーにも発生元が付きます。

文字列ソースに名前を付ける場合は `RunOptions.sourceName` を指定します。省略時は所属モジュール名（通常は `<global>`）を使います。ファイル API ではパスが優先されます。

```d
auto options = Dua.RunOptions();
options.sourceName = "scripts/main.dua";
auto out = engine.runSafe("return missing;", options);
```

### 3.5 実行制限と型検査

```d
auto options = Dua.RunOptions();
options.limits.maxSteps = 100_000;
options.limits.maxCallDepth = 128;
options.typeCheck = true;

auto out = engine.runSafe(source, options);
```

制限値 `0` は無制限です。ステップは安全制御用の概算で、性能指標として安定した命令数ではありません。ネイティブ関数内部はステップ制限外です。ホスト側でも I/O、時間、メモリを制限してください。

`check(source)` は実行せず診断を返します。

```d
foreach (diagnostic; engine.check(source))
{
    writeln(diagnostic.line, ":", diagnostic.column, ": ", diagnostic.message);
}
```

`CheckDiagnostic` は1始まりの `line` / `column` と `message` を持ちます。検査は保守的で、動的なテーブルプロパティ、`any`、ネイティブ関数の結果などは実行時境界検査に委ねます。`typeCheck = true` の実行は診断があれば失敗します。

## 4. 値とネイティブ関数のバインド

### 4.1 bind / bindAuto / 添字記法

```d
engine.bind("exact", Dua.Value.from(42));
engine.bindAuto("name", "Dua");
engine["scores"] = [10, 20, 30];
assert(engine["exact"].toInt() == 42);
```

- `bind(name, Value)` は変換済みの値を公開します。
- `bindAuto(name, value)` は `Value` をそのまま、aggregate を `Value.reflect`、その他を `Value.from` で変換します。
- `engine[name] = value` は `bindAuto`、`engine[name]` はグローバル取得の短縮です。
- 同じスコープにある名前を再度 bind または宣言するとエラーになります。明示的な代入には Dua の代入文を使います。子スコープで親スコープと同じ名前を宣言するシャドーイングは可能です。

### 4.2 bindFunc

型付きの D 関数、delegate、lambda はalias template parameterとして登録します。

```d
long plusOne(long value) { return value + 1; }

engine.bindFunc!plusOne("plusOne");
engine.bindFunc!((long value) => value * 2)("twice");

long offset = 2;
engine.bindFunc("addOffset", (long value) => value + offset);
```

同名関数のオーバーロード集合もそのまま渡せます。`__traits(getOverloads)` で変換可能な具体的な宣言を列挙し、引数数・デフォルト引数・実引数の変換適合度で候補を選びます。Duaの整数表現は `long`、浮動小数点は `double` で、それぞれ完全一致を優先し、整数から浮動小数点、文字列化などの変換は低い優先度です。Dのコンパイル時のoverload解決や損失のない変換を完全に再現するものではありません。同じ優先度の候補が複数残る場合は曖昧エラーになります。クラス・構造体のreflectされたメンバー関数と `bindType` で公開されるstatic関数にも同じ規則を適用します。Dの型安全な可変長引数にも対応しますが、C形式variadicと引数型を省略したgeneric lambdaは対象外です。

```d
string describe(long value) { return "integer"; }
string describe(string value) { return "text"; }
engine.bindFunc!describe("describe"); // Dua: describe(42)、describe("hello")

// 特定のoverloadだけを公開するときは型付きwrapperを使います。
engine.bindFunc!((long value) => describe(value))("describeInteger");
```

数値などを D の `string` 引数へ渡す場合は既存の `Value.toHostString()` による文字列化を使用します。ただし同じ集合に数値型・delegate型の候補があれば、そちらの適合度が優先されます。`int` と `uint` など同順位の狭め変換や、引数型だけが異なるdelegate同士は曖昧エラーになります。テンプレート関数の任意の実体化は自動では行いません。必要な型で実体化するか、型付きwrapperを公開してください。

`Font.Pixel` のように実行時の状態を読むデフォルト引数にも対応します。必要引数数の判定に既定式のCTFE評価は不要で、省略された既定値を呼び出し時に取得します。明示された引数はそのまま使います。既存の定数デフォルトと位置マクロの扱いは維持します。

#### D の位置マクロをデフォルト引数に使う

`bindFunc!FUN`、reflect されたメソッド（継承・`alias this` の転送を含む）、`bindType` の static メソッドとコンストラクタでは、デフォルト式が単独の `__MODULE__` / `__FILE__` / `__LINE__` の引数を自動検出します。Dua からその引数を省略すると、Dua の呼び出し元情報を渡します。関数名・引数名による登録や注釈は不要です。明示的な引数はそのまま渡し、末尾を部分的に省略した場合も省略した引数だけを補完します。

```d
void action(double interval, void delegate() callback,
            string origin = __MODULE__, int position = __LINE__);
```

呼び出し元の名前は次の規則で決まります。ソース名に使うパスは指定・解決した表記のままで、絶対パスへの変換は行いません。

| 実行方法 | `__MODULE__` | `__FILE__` |
| --- | --- | --- |
| `ScriptEngine.run` / `load` | `<global>` | `RunOptions.sourceName`、省略時は `<global>` |
| `ScriptEngine.runFile` / `loadFile` | `<global>` | 渡されたファイルパス（options より優先） |
| `ModuleHandle.run` / `load` | 所属モジュールの名前 | `RunOptions.sourceName`、省略時は所属モジュールの名前 |
| `registerModule` または文字列を返す loader による import / require | 登録・要求したモジュール名 | 同じモジュール名 |
| 検索パスからファイルを見つけた import / require | 要求したモジュール名 | 検索パスで解決したファイルパス |
| `loadModuleFile(path)` | 渡されたファイルパス（キャッシュキー） | 同じファイルパス |
| ソースモジュールのインスタンス | 定義モジュールの名前 | 定義モジュールのソース名 |

インスタンス番号や独自の呼び出し ID は付加しません。`__LINE__` は呼び出し式の開始括弧 `(` の行番号（1 始まり）です。引数が複数行にまたがっても、引数の行には変わりません。同じ呼び出し箇所を繰り返すと同じ位置になります。同じ行に複数の呼び出しを書く場合も同じ行番号になります。暗黙のプロパティ呼び出しでは、そのプロパティアクセス式の行を使います。

スクリプト関数・クロージャは定義されたモジュール名とソース名を保持します。他のモジュールから呼んでも、その関数内の D 関数呼び出しは定義側の位置を使います。ネスト・コールバック・再入呼び出し・coroutine の中断と再開でも、外側の位置と混ざりません。

対応するデフォルト式は、未評価のパラメータ表記でマクロが **単独の識別子トークン** として残るものに限ります。`"__MODULE__"` などの文字列リテラル、固定値、別の定数名、表記に残る括弧・cast、`__LINE__ + 1` / `__MODULE__ ~ ".suffix"` などの複合式は従来の D デフォルト補完へ戻します。公開時の共通処理で D の `__parameters` の単一要素 slice の `.stringof` を調べます。DMD 2.113.0 は `(__MODULE__)` や `cast(int)__LINE__` の括弧・冗長な cast をこの表記から取り除くため、それらも単独のマクロとして対応します。元のソースの綴りを区別する処理は行いません。処理系依存の表記を一か所で検出し、継承メソッドとこの正規化を含む実際の reflection 経路を回帰テストしています。

実行時形式 `bindFunc(name, &function)` / delegate では、D の関数ポインタ・delegate 型に元の宣言のデフォルト情報が残らないため、従来どおり全引数が必要です。デフォルトを使用する場合は `bindFunc!function(name)` を使ってください。必要引数数、オーバーロード選択、通常のデフォルト値、型安全な可変長引数の規則は維持しています。

`CallableValue.invoke(args)` やホスト D 側の直接呼び出しには Dua の呼び出し元がないため、従来の D デフォルトを使います。既存の `CallableValue` サブクラスは `invoke(args)` の実装をそのまま使えます。位置情報を扱う独自 callable は追加の `invokeWithContext(args, CallSite)` を override できます。`CallSite.line == 0` は呼び出し元情報がないことを示します。

D の `bool` / `const(bool)` / `immutable(bool)` 戻り値はすべて Dua の boolean に変換します。修飾された `false` も `if` で偽として判定されます。

#### テーブルを D の連想配列引数へ渡す

文字列キーの D 連想配列引数には、Dua のテーブルをそのまま渡せます。

```d
import dua;

int total(int[string] scores)
{
    return scores["alice"] + scores["bob"];
}

auto engine = new Dua.ScriptEngine();
engine.bindFunc!total("total");
assert(engine.run(q{
    auto scores = { alice = 100, bob = 80 };
    return total(scores);
}).toInt() == 180);
```

- テーブルからの変換はキー型 `string` / `wstring` / `dstring` に対応します。整数などのキーには次の型付き連想配列を使います。テーブルの数値キーは内部の文字列表現で渡されます（例: `[7]` → `"7"`）。
- 値は D 側の要素型へ再帰的に変換します。`int[][string]` や `int[string][string]` など、配列や連想配列の入れ子も使えます。
- 呼び出しごとに新しい連想配列を作ります。D 側で要素を代入・追加・削除しても元のテーブルへ書き戻しません。ただし、値に含まれる reflect 済み D クラスのインスタンスは共有されます。
- 空テーブル `{}` も渡せます。同名関数に連想配列型のオーバーロードが複数ある場合は、要素の型を使って選択します。空テーブルなどで候補が同順位なら曖昧エラーです。
- Dua 側で `int[string]` のような型宣言を追加する必要はありません。D の引数型が変換先を決めます。

#### 型付き連想配列を D と受け渡す

```d
string firstName(string[int] names) { return names[1]; }
engine.bindFunc!firstName("firstName");
assert(engine.run(q{
    string[int] names = [1: "Alice", 2: "Bob"];
    return firstName(names);
}).toHostString() == "Alice");

auto counts = engine.run("int[int] counts = [10: 42]; return counts;")
    .to!(int[int])();
engine.bindAuto("counts", counts); // 非文字列キーなので型付き連想配列になる

// 文字列キーも明示的に型付き連想配列として公開できる
engine.bind("typedScores", Dua.Value.fromAssociativeArray(["alice": 100]));
```

`bindFunc`、reflect されたメソッド、`Value.to!T()` は、キーと値をそれぞれ D の型へ再帰的に変換します。整数・真偽値・浮動小数・配列・struct・reflect 済み D クラスなどのキーを使えます。D の struct をキー型として共有する場合は `bindType!T` でコンストラクタを公開できます。空の型付き連想配列にも型情報があり、オーバーロード選択では宣言型の一致を優先します。

変換では新しい D 連想配列を作り、要素の代入・追加・削除を元の Dua 値へ書き戻しません。逆方向も新しい Dua コンテナを作ります。D クラスのインスタンスは共有されます。整数キーの範囲外変換や、異なるキーが変換後に衝突する場合はエラーです。

D → Dua では、従来の `Value.from` / `bindAuto` は文字列キーをテーブルへ、非文字列キーを型付き連想配列へ変換します。`Value.fromAssociativeArray` は文字列キーを含め常に型付き連想配列を作り、その内部の連想配列も再帰的に型を保持します。数値範囲やキーの比較規則は言語リファレンスの「型付き連想配列」を参照してください。

### 4.3 bindNative

D の struct・class を reflection で公開した場合、D の書式処理が利用できる `toString` は文字列化に自動使用されます。Dua の `cast!(string) value`、`i"$(value)"`、ホスト側の `Value.toHostString()` で共通です。引数なしで文字列を返す形式に加え、D の書式処理に対応する sink 形式も使用できます。struct のコピーはコピー先の値、class は元のオブジェクトを参照して整形します。`toString` の結果はキャッシュしません。通常の `cast(string)` は引き続き文字列の型検査のみです。

```d
engine.bindNative("sum", (scope const(Dua.Value)[] args) {
    long total;
    foreach (arg; args)
        total += arg.toInt();
    return Dua.Value.from(total);
});
```

シグネチャは `Value delegate(scope const(Value)[] args)` です。引数個数、型、範囲をコールバック側で検査し、必ず `Value` を返します。戻り値がない処理は `Dua.Value.nullValue()` を返します。

Dua から `bindNative` に渡す引数配列は呼び出しごとに独立しています。ホストが保存した配列は後続の呼び出しで書き換えません。引数の枠を別に確保したい場合は、空の `const(Value)[] saved` に `saved ~= args;` で追加できます。D から直接 `Value.invoke` に渡した配列の所有者は呼び出し側です。

### 4.4 bindBorrowedNative

引数の個数や各値を処理する間だけ引数列が必要なら、`ScriptEngine` または `ModuleHandle` の `bindBorrowedNative` を選べます。シグネチャは `Value delegate(scope BorrowedArguments args)` です。通常の `bindNative` から自動で切り替わることはありません。

```d
import dua;

void main()
{
    auto engine = new Dua.ScriptEngine;
    Dua.Value saved;
    engine.bindBorrowedNative("sum", (scope Dua.BorrowedArguments args) {
        long total;
        foreach (i; 0 .. args.length)
        {
            auto arg = args[i];
            total += arg.toInt();
            if (i == 0 && saved.kind == Dua.ValueKind.null_) saved = arg;
        }
        return Dua.Value.from(total);
    });
    assert(engine.run("return sum(4, 5, 6);").toInt() == 15);
    assert(engine.run("return sum(9);").toInt() == 9);
    assert(saved.toInt() == 4);
}
```

- `args.length`、`args[i]`、`args[$ - 1]` を使えます。範囲外の添字は例外になります。空の場合には添字で読む前に長さを確認してください。スライス、引数枠の書き換え、要素へのポインター取得は提供しません。
- 添字からは `Value` が値で返り、保存や返却ができます。配列やテーブルが参照するデータは通常の `Value` と同様に共有されます。要素の深いコピーは行いません。
- ビュー自体はその呼び出し専用です。同じスレッド上で同期的に使用してください。再入先から戻っても外側のビューは有効です。正常終了や例外で呼び出しが終わると、保存したビューを読んだ時点で例外になります。後で使う値は処理中に取り出してください。別スレッドや後で実行する処理にビューを渡したり、内部表現を操作したりしないでください。
- D の設定によっては `scope` だけで保存を禁止できないため、リリースビルドでも期限を検査します。登録時と再入の深さが増えた時には小さな管理領域が必要です。繰り返し呼ぶと、Dua は使用後に空にした引数領域を再利用できます。現在は 1～16 引数を長さごとに、17～128 引数を 1 本の配列で扱います。129 引数以上や戻り値などの確保は残ります。

## 5. Value リファレンス

### 5.1 ValueKind と格納フィールド

`ValueKind` は `null_`, `integer`, `floating`, `boolean`, `string_`, `array`, `associativeArray`, `table`, `struct_`, `function_`, `native` です。`struct_` は値境界で浅くコピーされるフィールドaggregateで、`table` と `associativeArray` は参照型です。`kind` を確認したうえで、必要に応じて `integerValue`, `floatingValue`, `booleanValue`, `stringValue`, `arrayValue`, `tableValue`, `functionValue` を参照できます。型付き連想配列には `associativeEntries`、`associativeKeyType`、`associativeValueType` があります。通常は変換メソッドを優先してください。

### 5.2 D から Value を作る

```d
auto nil = Dua.Value.nullValue();
auto integer = Dua.Value.from(42);
auto floating = Dua.Value.from(1.5);
auto boolean = Dua.Value.from(true);
auto text = Dua.Value.from("hello");
auto array = Dua.Value.from([1, 2, 3]);
auto table = Dua.Value.from(["hp": 80, "mp": 30]);
```

`from` は `long` / `int` / `double` / `bool` / `string`、配列、対応するキー型の連想配列を受けます。文字列キーはテーブル、その他は型付き連想配列になります。`fromAssociativeArray` は文字列キーも型付き連想配列にします。独自 aggregate は `reflect`、Dua から変換しない opaque な表示値には `native` があります。

### 5.3 Value から取り出す

```d
auto n = engine.run("return 1 + 2;").toInt();
auto f = engine.run("return 1.5;").toFloat();
auto s = engine.run("return \"abc\";").toHostString();
auto literal = engine.run("return { hp = 3 };").toScriptLiteral();

struct Status { int hp; bool active; }
auto status = engine.run("return { hp = 3, active = true };").to!Status();
auto scores = engine.run("return { alice = 100, bob = 80 };").to!(int[string])();
```

| メソッド | 用途 |
|---|---|
| `isNumber()` | integer または floating か |
| `toInt()`, `toFloat()` | 数値変換 |
| `toHostString()` | ホスト表示用文字列 |
| `toScriptLiteral()` | Dua リテラル風の表現 |
| `truthy()` | Dua の条件規則で真か |
| `to!T()` | 対応する D 型へ変換。テーブルから struct・文字列キーの連想配列も可 |

`to!T()` および reflection による引数変換では、Dua の関数値を対応する D の
`ReturnType delegate(Parameters)` 型へ変換できます。生成された delegate を D 側から
呼ぶと、引数は Dua の `Value` へ、戻り値は宣言された D 型へ自動変換されます。

`toScriptLiteral()` は汎用 JSON encoder ではありません。

## 6. D aggregate の reflection

### 6.1 Value.reflect

```d
struct Vec2 {
    int x;
    int y;
    int sum() const { return x + y; }
}
class Counter {
    int value;
}

Vec2 vector = Vec2(1, 2);
auto counter = new Counter();
engine.bindAuto("vector", vector);
engine.bindAuto("counter", counter);

engine.run("vector.x = 99; counter.value = 7;");
assert(vector.x == 1);       // struct は安全な値コピー
assert(counter.value == 7); // class は元インスタンスへ反映
```

- struct はコピーを reflection するため、スクリプト側フィールド代入は元 struct に反映されません。
- class は元の D オブジェクトへの参照を保持し、その参照からメソッド呼び出し・プロパティの読み書きを行います。
- class のメソッド・プロパティ情報は修飾付きの D 型ごと・スレッドごとに一度だけ登録します。同じオブジェクトを繰り返し返しても、インスタンス用テーブルや関数ラッパーを生成しません。
- class 同士の `==` は元の D オブジェクトの同一性で比較します。
- ホスト側で `tableValue` を明示的に参照した場合は、互換用のメンバーテーブルを遅延生成します。通常のメソッド呼び出しには `Value.call(name, args)` を利用できます。Dua から取得した関数値は `Value.invoke(args)` または `to!Delegate()` で呼び出すと、class のレシーバー参照も保持されます。
- 公開可能なフィールド、メソッド、演算子がテーブルへ反映されます。
- 同名の0引数メソッドと1引数メソッドは property getter/setter としても扱われます。通常の `obj.method(...)` 呼び出しも可能です。
- class の継承チェーンは `typeinfo(value).chain` で取得できます。
- 引数型が確定している D の `opIndex` / `opCall` は、Dua の `obj[index]` / `obj(args...)` から呼び出せます。`obj[row, column]` や引数なしの `obj[]` にも対応します。オーバーロード、既定引数、型安全な可変長引数は通常の reflected メソッドと同じ規則で扱います。引数型の推論が必要な未インスタンス化テンプレートは公開しません。
- `opIndex` の戻り値は通常の値変換を経由します。D の `ref` 戻り値への書き込み、`opSlice`、`opDollar` の自動呼び出しは対象外です。
- bound class/structの通常の単一添字代入`obj[key] = value`は、公開された具体的な`opIndexAssign(value, key)`を呼びます。Dua tableの`__newindex`は従来どおりです。複数/空添字、slice代入、native indexed複合代入は対象外です。[添字代入の詳細](native-index-assignment.md)を参照してください。

Reflection は D の型安全な境界変換に対応できるメンバーだけを公開します。公開面が意図どおりかテストしてください。

`reflect` / `bindAuto` で公開した D class は、`to!T()` や `bindFunc` のクラス引数へ戻すと
元インスタンスと `is` で一致する参照になります。通常の関数呼び出し、UFCS、D 関数の
戻り値を別の D 関数へ渡す場合も同じです。`bindType` の登録は逆変換の必須条件ではありません。
実際の D オブジェクトへの実行時キャストで判定するため、派生型から基底型への変換と、
基底型として公開された派生オブジェクトの派生型への変換に対応します。無関係なクラス、
通常のテーブル、型名や型チェーンだけを設定したテーブルはクラス引数に変換できません。
`{ ...instance }` によるテーブルコピーにも D オブジェクトの参照は引き継がれません。

クラス引数のオーバーロードは、実オブジェクトの型との完全一致を基底型への変換より優先します。
D の null クラス参照は Dua の `null` になり、Dua の `null` は D の null クラス参照へ戻ります。
`null` はクラスの型情報を持たないため、クラス引数だけが異なる複数の候補では曖昧エラーになります。

D から公開した class 型は、Dua の型付き宣言・関数引数・戻り値でも `null` を受け取れます。
`bindType!T` の公開名と D の型名、`bindAuto` の型、`bindFunc` のクラス引数・戻り値型を
エンジンごとに登録します。null の `bindAuto` も対象です。

```D
Counter value = null;
value = Counter();
value = null;
auto deferred = null;
deferred = Counter();
```

`RunOptions.typeCheck` の有効・無効にかかわらず利用できます。`cast(Counter) null` も
`null` を返しますが、`null is Counter` は偽です。class の初期化式は省略できません。
D の struct、数値型、Dua の table/struct 型や未登録の型は、この規則では nullable になりません。
公開名が `int` などの組込み型名と衝突しても、その型のnull規則は変わりません。
実行時は同名のDua table/struct/alias型定義を優先し、不適合なnullを拒否します。
`check` は検査開始時の型レジストリに基づいて判定します。同一ソース内に公開クラスと
同名の型宣言（未使用関数や到達不能部分も含む）、またはその内部レジストリ名への参照が
あれば、その型名に関する互換性判定だけを実行時へ委ねます。組込み型や他の型の診断は維持します。
関数呼出し・評価順・例外経路による型定義の副作用は事前解析しません。ホスト処理やimport等による
動的な型変更も完全には検出しないため、`check` 成功は実行時の型エラーがない保証ではありません。
`RunOptions.typeCheck` の有効・無効にかかわらず、実行時の型検証は行われます。
`Counter` 自体は型の公開テーブルであり、実体は `Counter()` / `Counter.new()` で生成します。
型の公開テーブルやそのコピーを D の class 引数・フィールドへ渡すと変換エラーになります。

### 6.2 bindType

```d
struct Player {
    string name;
    int hp;
}

engine.bindType!Player("Player");
auto value = engine.run(q{
    auto player = Player.new({ name = "Ada", hp = 40 });
    auto alsoPlayer = Player({ name = "Bob", hp = 30 });
    return player.hp + alsoPlayer.hp;
});
```

`bindType!T(name)` は型テーブルを公開し、`Name.new(...)` と `Name(...)` を利用可能にします。D の struct は Dua の `struct_` 値型、class は従来どおり参照型として登録されるため、`Vec2 v = Vec2(...)` のような型付き宣言にも使えます。

- D コンストラクタは引数個数で候補を選択します。同じ arity の候補が複数あると曖昧エラーです。
- 対応するコンストラクタがなければ、struct はゼロ初期化または初期化テーブル、既定構築可能な class は既定構築後に初期化テーブルを適用します。
- 固定型の static `opIndex` / `opCall` も公開し、`Name[index]` / `Name(args...)` から呼べます。static `opCall` がある場合は `Name(...)` でそれを優先し、コンストラクタは `Name.new(...)` で呼びます。インスタンスを reflect した場合も static 演算子を利用できます。
- `public` / `export` の static メンバーを型テーブルへ反映します。`private` / `protected` / `package` のメンバーは変換可否の検査前に除外します。同名の関数が複数ある場合も公開オーバーロードだけが対象です。非公開のネイティブリソースをスクリプト用に変換する処理は生成しません。
- 構造体・クラス内の名前付き `enum` は `Name.EnumName.member`、manifest enum 定数は `Name.member` で参照できます。整数型と文字列型の enum 値に対応します。
- `typeinfo(Name)` と `typeinfo(instance)` で型チェーンを確認できます。

## 7. モジュール API

```d
engine.registerModule("game.rules", q{
    export int bonus(int value) { return value + 10; }
});

auto answer = engine.run(q{
    import game.rules as rules;
    return rules.bonus(32);
});
engine.clearModuleCache();
```

- `registerModule(name, source)` はソースをエンジンへ登録します。
- `require(name)` / `import ... as ...` は一度評価した値をキャッシュします。
- `clearModuleCache()` は評価済みソースモジュールのキャッシュを消します。登録ソースと D 側で作成したモジュールは残ります。
- 未登録時は loader、続いて検索パターン `?.dua`, `?/init.dua` を調べます。`.` はパス区切りへ変換されます。
- スクリプト側で `package.path`、`package.addPath`、`package.addLoader` などを使って設定できます。ファイル探索を許可する場合は検索元を信頼境界として扱ってください。

## 8. エラーとセキュリティの推奨パターン

```d
auto options = Dua.RunOptions();
options.typeCheck = true;
options.limits.maxSteps = 50_000;
options.limits.maxCallDepth = 64;

auto out = engine.runSafe(untrustedSource, options);
if (!out.ok)
{
    final switch (out.errorKind)
    {
    case Dua.RunErrorKind.none: break;
    case Dua.RunErrorKind.runtime: /* 入力エラーとして通知 */ break;
    case Dua.RunErrorKind.stepLimit: /* 予算超過 */ break;
    case Dua.RunErrorKind.callDepthLimit: /* 再帰過多 */ break;
    }
}
```

実行制限は完全な sandbox ではありません。特に標準 `io.readFile` / `io.exists` / `os.getenv` と、バインドしたネイティブ関数はホストプロセスの権限で動作します。信頼できないコードには、別プロセス、OS 権限、ファイルシステム分離、ホスト側タイムアウトも組み合わせてください。

## 9. API 選択早見表

| やりたいこと | API |
|---|---|
| 1回実行して結果を得る | `runSafe` |
| 信頼済み固定ソースを簡潔に実行 | `run` |
| 関数群を環境へ定義して後で呼ぶ | `load` + `call` |
| primitive / 配列 / AA を公開 | `bindAuto` |
| 変換済み値を公開 | `bind` |
| 型付き D function / delegate / lambda を公開 | `bindFunc!FUN` |
| 引数列を保存できる動的な D callback を公開 | `bindNative` |
| 呼び出し中にだけ引数列を参照する動的な D callback を公開 | `bindBorrowedNative` |
| class / struct インスタンスを公開 | `bindAuto` / `Value.reflect` |
| D 型の構築機能を公開 | `bindType!T` |
| 実行せず型診断 | `check` |
| スクリプトをモジュール化 | `registerModule` + `import` / `require` |

## ネイティブ反射の可視性と読取専用プロパティ

自動反射では各 overload 自身が public/export かを確認します。public getter と package/protected/private setter の組は、getter だけを公開します。
native getter に public setter がない場合、代入は同名 table 要素を作らずエラーにします。ドット代入・文字列添字代入・rawset が対象です。普通の table の代入規則は変えません。

`@NoBind` は自動反射する関数・メソッド・コンストラクタに加え、field の公開と補完メタデータからの除外にも適用します。
スクリプト非公開であることと、ホスト側の保存・Inspector 編集可否は別です。関数ポインタ/delegate へ変換済みの値には、元の宣言の UDA は残りません。
public field 以外を公開する機能や、全ての未知名への table 変数代入を禁止する変更は含みません。NoBind field の同名 table 変数を追加しても native field は変更されません。
