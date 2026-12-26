module dua.scope_layout;

// Layouts contain names only, never values or captured frames. They are shared
// by executions of a syntax node and stay fixed after construction.
package(dua) final class ScopeLayout
{
    private size_t[string] indices;
    private size_t count;
    private string[] smallNames;

    this(string[] names)
    {
        // Most scopes contain only a handful of names. Avoid constructing a
        // hash table for them; hot variable reads already use cached indices.
        if (names.length <= 4)
        {
            smallNames = names.dup;
            count = names.length;
            return;
        }
        foreach (name; names)
        {
            if ((name in indices) is null) indices[name] = count++;
            else if (name == "this") receiverless = this; // Also declared explicitly.
        }
    }

    private ScopeLayout receiverless;
    ScopeLayout withoutImplicitReceiver()
    {
        if (receiverless !is null) return receiverless;
        if (count < 2 || find("this") != 0) return this;
        if (smallNames.length)
            receiverless = new ScopeLayout(smallNames[1 .. $]);
        else
        {
            // Reconstruct declaration order once, independent of hash iteration order.
            auto names = new string[count - 1];
            foreach (name, slot; indices)
                if (slot) names[slot - 1] = name;
            receiverless = new ScopeLayout(names);
        }
        return receiverless;
    }
    size_t length() const { return count; }

    size_t find(string name) const
    {
        foreach (slot, candidate; smallNames)
            if (candidate == name) return slot;
        if (auto slot = name in indices) return *slot;
        return size_t.max;
    }
}

// A guarded path, not a captured binding: closures with the same syntax can
// have different frames, and an inactive slot may become defined later.
package(dua) struct VariableSlots
{
    struct Step
    {
        ScopeLayout layout;
        size_t slot;
    }
    string name;
    Step[] steps;
}
