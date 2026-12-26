module dua.stdlib.text;
import dua.value : Value, ValueKind;
import std.exception : assumeUnique, enforce;
import std.string : indexOf;

package(dua) Value splitText(Value text, Value separator)
{
    enforce(text.kind == ValueKind.string_ && separator.kind == ValueKind.string_,
        "string.split expects a string and a string separator");
    enforce(separator.stringValue.length != 0, "string.split separator must not be empty");
    // Count non-overlapping occurrences with the same byte offsets used
    // below, including empty leading, adjacent and trailing fields.
    size_t count = 1, start;
    while (true)
    {
        auto offset = text.stringValue[start .. $].indexOf(separator.stringValue);
        if (offset < 0) break;
        ++count;
        start += cast(size_t) offset + separator.stringValue.length;
    }
    auto parts = new Value[count];
    size_t index;
    start = 0;
    while (true)
    {
        auto offset = text.stringValue[start .. $].indexOf(separator.stringValue);
        if (offset < 0) break;
        auto end = start + cast(size_t) offset;
        parts[index++] = Value.from(text.stringValue[start .. end]);
        start = end + separator.stringValue.length;
    }
    parts[index] = Value.from(text.stringValue[start .. $]);
    return Value.fromOwnedArray(parts, "string");
}

package(dua) Value joinText(Value parts, Value separator)
{
    enforce(parts.kind == ValueKind.array && separator.kind == ValueKind.string_,
        "string.join expects an array of strings and a string separator");
    size_t length;
    foreach (index, ref part; parts.arrayValue)
    {
        enforce(part.kind == ValueKind.string_, "string.join array elements must be strings");
        if (index)
        {
            enforce(separator.stringValue.length <= size_t.max - length, "string.join result too large");
            length += separator.stringValue.length;
        }
        enforce(part.stringValue.length <= size_t.max - length, "string.join result too large");
        length += part.stringValue.length;
    }
    auto result = new char[length];
    size_t start;
    foreach (index, ref part; parts.arrayValue)
    {
        if (index)
        {
            result[start .. start + separator.stringValue.length] = separator.stringValue[];
            start += separator.stringValue.length;
        }
        result[start .. start + part.stringValue.length] = part.stringValue[];
        start += part.stringValue.length;
    }
    return Value.from(assumeUnique(result));
}
