module dua.stdlib.collections;
import dua.value : Value, ValueKind;
import dua.evaluator : ArgumentPool;
import std.exception : enforce;
import std.math : isFinite;

package(dua) Value sortedValues(Value collection, Value comparator,
    Value delegate(Value, Value[]) invoke, void delegate() step, ArgumentPool buffers)
{
    enforce(collection.kind == ValueKind.array, "sorted expects an array");
    bool custom = comparator.kind != ValueKind.null_;
    enforce(!custom || comparator.kind == ValueKind.function_, "sorted comparator must be a function");
    auto values = collection.arrayValue.dup;
    if (!custom)
        foreach (value; values)
        {
            enforce(value.kind == ValueKind.integer || value.kind == ValueKind.floating
                || value.kind == ValueKind.string_, "sorted needs a comparator for this element type");
            enforce(value.kind == values[0].kind, "sorted default ordering requires elements of the same kind");
            if (value.kind == ValueKind.floating)
                enforce(value.floatingValue.isFinite, "sorted default ordering requires finite numbers");
        }
    bool less(scope ref Value left, scope ref Value right)
    {
        step();
        if (custom)
        {
            // invokeFunctionValue copies the pair before handing it to the comparator.
            Value[2] pair = [left, right];
            auto result = invoke(comparator, pair[]);
            enforce(result.kind == ValueKind.boolean, "sorted comparator must return bool");
            return result.booleanValue;
        }
        if (left.kind == ValueKind.integer) return left.integerValue < right.integerValue;
        if (left.kind == ValueKind.floating) return left.floatingValue < right.floatingValue;
        return left.stringValue < right.stringValue;
    }
    Value[] scratch;
    scope(exit) if (scratch.length) buffers.release(scratch);
    void merge(size_t start, size_t end)
    {
        if (end - start < 2) return;
        auto middle = start + (end - start) / 2;
        merge(start, middle); merge(middle, end);
        // Until the first inversion the merged prefix is already in place.
        // Consume each comparison exactly once, even for user comparators.
        const firstMove = !scratch.length;
        if (firstMove)
        {
            while (start < middle && !less(values[middle], values[start])) ++start;
            if (start == middle) return;
            scratch = buffers.take(values.length / 2);
        }
        // Only the left run can be overwritten before it is consumed.
        auto first = scratch[0 .. middle - start];
        first[] = values[start .. middle];
        size_t left = 0, right = middle;
        size_t position = start;
        if (firstMove) values[position++] = values[right++];
        for (; left < first.length; ++position)
        {
            // Prefer the left element for equivalent keys to retain stability.
            if (right == end || !less(values[right], first[left]))
                values[position] = first[left++];
            else values[position] = values[right++];
        }
    }
    merge(0, values.length);
    if (collection.isNullContainer) return collection.valueCopy();
    return collection.rebuiltArray(values);
}
