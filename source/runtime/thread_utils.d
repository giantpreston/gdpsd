module thread_utils;

import database : getDatabase;
import utils : clean, relativeTime;
import std.base64 : Base64;
import std.string : replace, split, join;
import std.conv : to;
import std.datetime : Clock;

enum PAGE_SIZE = 10;
enum MESSAGE_PAGE_SIZE = 50;
enum REQUEST_TTL_SECONDS = 14 * 24 * 60 * 60;
enum SYSTEM_ACCOUNT_ID = 71;
enum SYSTEM_ACCOUNT_NAME = "GDPSnode Notifications";

long parseInteger(string value, long fallback = 0)
{
    if (!value.length) return fallback;
    foreach (ch; value) if (ch < '0' || ch > '9') return fallback;
    try return value.to!long;
    catch (Exception) return fallback;
}

string encode(string value) { return Base64.encode(cast(ubyte[])value.dup).idup; }

string decodeUrlBase64(string value)
{
    foreach (ch; value)
        if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
            (ch >= '0' && ch <= '9') || ch == '-' || ch == '_')) return "";
    auto raw = value.replace("-", "+").replace("_", "/");
    while (raw.length % 4) raw ~= "=";
    try return cast(string)Base64.decode(raw);
    catch (Exception) return "";
}

long addMessage(long threadId, long accountId, string content, bool system = false)
{
    auto db = getDatabase();
    auto timestamp = Clock.currTime.toUnixTime;
    db.execute("INSERT INTO thread_messages(threadID,accountID,content,timestamp,isSystem) VALUES(?,?,?,?,?)",
        threadId, accountId, content, timestamp, system);
    auto id = db.lastInsertRowid;
    db.execute("UPDATE threads SET updatedAt=?,mv=mv+1 WHERE threadID=?", timestamp, threadId);
    return id;
}

string serializeMessage(long id, long accountId, string content, long timestamp)
{
    return id.to!string ~ ":" ~ accountId.to!string ~ ":" ~ content ~ ":" ~ timestamp.to!string ~ ":0";
}

string serializeUser(long accountId, string username, long stars, long demons, long creatorPoints,
    long icon, long color1, long color2, long coins, long iconType, long special,
    long userCoins, long diamonds, long color3, long moons, long friendsSince = 0)
{
    return "1:" ~ username ~ ":2:" ~ (accountId + 1).to!string ~ ":3:" ~ stars.to!string ~
        ":4:" ~ demons.to!string ~ ":8:" ~ creatorPoints.to!string ~ ":9:" ~ icon.to!string ~
        ":10:" ~ color1.to!string ~ ":11:" ~ color2.to!string ~ ":13:" ~ coins.to!string ~
        ":14:" ~ iconType.to!string ~ ":15:" ~ special.to!string ~ ":16:" ~ accountId.to!string ~
        ":17:" ~ userCoins.to!string ~ ":46:" ~ diamonds.to!string ~ ":51:" ~ color3.to!string ~
        ":52:" ~ moons.to!string ~ ":64:" ~ friendsSince.to!string;
}

bool authenticated(long accountId, string gjp2)
{
    if (accountId <= 0 || gjp2.length != 40) return false;
    auto db = getDatabase();
    auto row = db.execute("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountId);
    if (row.empty) return false;
    return row.front["gjp2"].as!string == gjp2 && row.front["isDisabled"].as!int == 0;
}

string relativeThreadTime(long timestamp) { return relativeTime(timestamp); }
