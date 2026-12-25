module rate_limit;

import std.datetime : Clock;
import std.string : split, toLower, join;
import std.conv : to;
import std.algorithm : canFind;

struct ClientWindow
{
    long resetAt;
    int hits;
}

final class RateLimiter
{
    private ClientWindow[string] clients;
    private long windowMilliseconds;
    private int maximum;

    this(int windowMs, int maxHits)
    {
        windowMilliseconds = windowMs;
        maximum = maxHits;
    }

    bool allow(string remote, long now = Clock.currTime.toUnixTime * 1000)
    {
        auto key = clientKey(remote);
        auto window = key in clients;
        if (!window || window.resetAt <= now) {
            clients[key] = ClientWindow(now + windowMilliseconds, 0);
            window = key in clients;
        }
        window.hits++;
        return window.hits <= maximum;
    }

    void cleanup(long now = Clock.currTime.toUnixTime * 1000)
    {
        foreach (key; clients.keys.dup)
            if (clients[key].resetAt <= now) clients.remove(key);
    }
}

string clientKey(string address)
{
    address = address.toLower;
    if (address.canFind(":")) {
        auto parts = address.split(":");
        while (parts.length < 8) parts ~= "0";
        if (parts.length > 3) parts[3] = parts[3].length > 2 ? parts[3][0 .. 2] : parts[3];
        return "ipv6:" ~ parts[0 .. (parts.length < 4 ? parts.length : 4)].join(":");
    }
    if (address.split(".").length == 4) return "ipv4:" ~ address;
    return "unknown";
}
