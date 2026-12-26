module coroutine_gc;

import core.memory : GC;
import dua;
import std.datetime.stopwatch : StopWatch;
import std.exception : enforce;
import std.stdio : writefln;

version (DuaGcSurvey) import gcSurvey;

struct Cell
{
    long number;
    this(long n) { number = n; }
    long add(long n) { return number + n; }
}

// Each tick resumes the same suspended job twice. The engine owns the only
// script roots. The first result must survive mutation of the resumed local.
void main()
{
    auto engine = new ScriptEngine;
    engine.bindType!Cell("Cell");
    engine.load(q{
        int sum(int a, int b, int c, int d) { return a + b + c + d; }
        auto o = {m = sum};
        auto job = coroutine.create(() {
            while (true) {
                auto local = Cell(11);
                Cell[] cells = [Cell(19), Cell(20)];
                int[] weights = [1, 2, 3];
                int s = 0;
                foreach (i; 0..6) {
                    s += o.m(1, 2, 3, 4);
                    s += sum(1, 2, 3, 4);
                }
                yield local;
                weights.length = 4;
                local.number = cells[0].add(cells[1].number) + weights[2] + weights[3] + s;
                yield local;
            }
        });
        auto saved = coroutine.resume(job);
        bool tick() {
            auto second = coroutine.resume(job);
            auto ok = saved[0] && saved[1].number == 11 && second[0] && second[1].number == 162;
            saved = coroutine.resume(job);
            return ok;
        }
    });

    foreach (_; 0 .. 12)
    {
        GC.collect();
        enforce(engine.call("tick").truthy(), "Resume after forced GC");
    }
    GC.collect();
    writefln("Value=%s 12 forced GC + resume ok", Value.sizeof);

    enum count = 400;
    version (DuaGcSurvey) enum samples = 1;
    else enum samples = 5;
    foreach (_; 0 .. samples)
    {
        version (DuaGcSurvey) beginTrace();
        auto start = GC.stats.usedSize;
        auto prev = GC.profileStats;
        auto allocated = GC.allocatedInCurrentThread;
        StopWatch timer;
        timer.start();
        foreach (i; 0 .. count)
        {
            version (DuaGcSurvey) setFrame(i);
            enforce(engine.call("tick").truthy(), "Coroutine checksum mismatch");
        }
        timer.stop();
        auto total = GC.allocatedInCurrentThread - allocated;
        auto profile = GC.profileStats;
        auto used = GC.stats.usedSize;
        version (DuaGcSurvey) endTrace();

        // The collection for the post-sample reading is outside both time windows.
        GC.collect();
        auto retained = GC.stats.usedSize;
        writefln("n=%s bytes=%s us=%s gc=%s pauseUs=%s gcUs=%s heap=%s -> %s -> post=%s",
            count, total, timer.peek.total!"usecs", profile.numCollections - prev.numCollections,
            (profile.totalPauseTime - prev.totalPauseTime).total!"usecs",
            (profile.totalCollectionTime - prev.totalCollectionTime).total!"usecs",
            start, used, retained);
        version (DuaGcSurvey) writeTrace("coroutine", total);
    }
}
