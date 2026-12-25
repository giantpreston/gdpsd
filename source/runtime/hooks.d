module hooks;

import std.datetime : Clock;
import std.stdio : stderr, writefln;

alias Hook = Object delegate(Object payload);

final class HookRegistry
{
    private Hook[][string] listeners;
    private Object[string] pluginMetadata;
    int loadedPluginCount;

    Hook registerHook(string name, Hook callback)
    {
        listeners[name] ~= callback;
        return callback;
    }

    void unregister(string name, Hook callback)
    {
        if (auto found = name in listeners) {
            foreach (i, current; *found) {
                if (current.funcptr == callback.funcptr && current.ptr == callback.ptr) {
                    (*found)[i .. $] = (*found)[i + 1 .. $];
                    (*found).length = (*found).length - 1;
                    break;
                }
            }
        }
    }

    Object trigger(string name, Object payload = null)
    {
        if (auto found = name in listeners) {
            foreach (callback; *found) {
                try {
                    auto updated = callback(payload);
                    if (updated !is null) payload = updated;
                } catch (Exception error) {
                    writefln("Hook failed (%s): %s", name, error.msg);
                }
            }
        }
        return payload;
    }

    void addPlugin(string name, Object metadata = null)
    {
        pluginMetadata[name] = metadata;
        loadedPluginCount++;
    }

    string[] plugins() const
    {
        import std.array : appender;
        auto names = appender!(string[])();
        foreach (name; pluginMetadata.keys) names ~= name;
        return names[];
    }
}

__gshared HookRegistry registry;
shared static this() { registry = new HookRegistry; }
