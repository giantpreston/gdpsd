module endpoints.forms;

import std.conv : to;
import std.string : empty;
import std.string : strip;
import vibe.http.server : HTTPServerRequest;
import endpoints.database : Record;

string field(HTTPServerRequest request, string name, string fallback = "")
{
    return request.form.get(name, fallback);
}

long integer(string value, long fallback = 0)
{
    try {
        return value.strip.to!long;
    } catch (Exception) {
        return fallback;
    }
}

bool numeric(string value)
{
    if (value.empty) return false;
    foreach (ch; value) if (ch < '0' || ch > '9') return false;
    return true;
}

string cleaned(string value)
{
    import utils : remove;
    return remove(value);
}

string encoded(string value)
{
    import std.string : replace;
    return value.replace("%", "%25").replace("#", "%23").replace("|", "%7C");
}

string rowValue(Record row, string name, string fallback = "")
{
    auto value = name in row;
    return value is null ? fallback : *value;
}
