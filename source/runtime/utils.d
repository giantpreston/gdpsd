module utils;

import database : getDatabase;
import std.algorithm : clamp, min;
import std.array : appender;
import std.base64 : Base64;
import std.conv : to;
import std.digest.sha : sha1Of;
import std.datetime : Clock;
import std.string : endsWith, format, replace, strip, toLower;
import std.random : uniform, rndGen;

string clean(string input)
{
    auto escaped = input.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        .replace("\"", "&quot;").replace("'", "&#039;");
    auto result = appender!string;
    bool pendingSpace;
    foreach (ch; escaped) {
        if (ch == '\0') continue;
        if (ch == ':' || ch == '|' || ch == '~' || ch == '#' || ch == ')') {
            pendingSpace = true;
            continue;
        }
        if (ch <= ' ' || ch == 0x7f) {
            pendingSpace = true;
            continue;
        }
        if (pendingSpace && result.data.length) result.put(' ');
        pendingSpace = false;
        result.put(ch);
    }
    return result.data.strip;
}

string remove(string input) { return clean(input); }
string normalizeUsername(string value) { return clean(value).toLower; }

bool isURLBase64(string value)
{
    if (!value.length || value.length % 4 == 1) return false;
    auto converted = value.replace("-", "+").replace("_", "/");
    foreach (ch; converted)
        if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
            (ch >= '0' && ch <= '9') || ch == '+' || ch == '/' || ch == '=')) return false;
    while (converted.length % 4) converted ~= "=";
    try {
        auto decoded = Base64.decode(converted);
        return Base64.encode(decoded) == converted;
    } catch (Exception) {
        return false;
    }
}

string charclean(string value)
{
    auto result = appender!string;
    foreach (ch; value)
        if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
            (ch >= '0' && ch <= '9') || ch == ' ') result.put(ch);
    return result.data;
}

string onlyDigits(string value)
{
    auto result = appender!string;
    foreach (ch; value) if (ch >= '0' && ch <= '9') result.put(ch);
    return result.data;
}

string numberColon(string value)
{
    auto result = appender!string;
    foreach (ch; value)
        if ((ch >= '0' && ch <= '9') || ch == ',' || ch == '-') result.put(ch);
    return result.data;
}

string number(string value) { return onlyDigits(value); }

string generateGJP2(string password, string salt = "mI29fmAnxgTs")
{
    import std.digest.sha : toHexString;
    return toHexString(sha1Of(password ~ salt)).toLower;
}

string genSolo3(string password) { return generateGJP2(password, "oC36fpYaPtdg"); }
string genSolo4(string password) { return generateGJP2(password, "pC26fpYaQCtg"); }

ubyte[] xorCipher(const(ubyte)[] input, string key)
{
    if (!key.length) return input.dup;
    ubyte[] result;
    result.length = input.length;
    foreach (i, value; input) result[i] = value ^ cast(ubyte)key[i % key.length];
    return result;
}

string randomString(size_t length)
{
    enum chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    auto result = appender!string;
    foreach (_; 0 .. length) result.put(chars[uniform(0, chars.length, rndGen)]);
    return result.data;
}

string relativeTime(long unixTimestamp, long now = Clock.currTime.toUnixTime)
{
    auto delta = (now - unixTimestamp);
    if (delta < 0) delta = -delta;
    immutable long[7] units = [31536000, 2592000, 604800, 86400, 3600, 60, 1];
    immutable string[7] labels = ["year", "month", "week", "day", "hour", "minute", "second"];
    foreach (i, unit; units) {
        auto count = delta / unit;
        if (count > 0) return format("%s %s%s", count, labels[i], count == 1 ? "" : "s");
    }
    return "0 seconds";
}

string getRelative(long unixTimestamp) { return relativeTime(unixTimestamp); }

string getPublicBaseUrl(string host, string configuredUrl = "", string forwardedProto = "", int trustProxyHops = 0)
{
    if (configuredUrl.length) {
        while (configuredUrl.endsWith("/")) configuredUrl = configuredUrl[0 .. $ - 1];
        return configuredUrl;
    }
    if (!host.length) return "";
    auto protocol = trustProxyHops > 0 && (forwardedProto == "http" || forwardedProto == "https")
        ? forwardedProto : "http";
    return protocol ~ "://" ~ host;
}

int creatorPointsForRating(int stars, int feature)
{
    if (!stars) return 0;
    return cast(int)clamp(feature, 0, 4) + 1;
}

struct RatedLevel
{
    int accountID;
    int levelID;
    string levelName;
    string username;
    int starStars;
    int starDifficulty;
    int starDemon;
    int starDemonDiff;
    int starAuto;
    int featured;
    int starEpic;
}

void notifLevelRating(RatedLevel level, RatedLevel previous)
{
    auto username = level.username;
    if (!previous.starStars && level.starStars) {
        auto icon = level.starAuto ? "auto" : level.starDemon ? "harddemon" : "easy";
        addNotification(level.accountID, 15, "Rated!",
            "Your level <cg>" ~ level.levelName ~ "</c> is now <cy>rated</c>!",
            level.levelID, level.accountID, username);
    }
    auto oldTier = previous.featured ? previous.starEpic + 1 : 0;
    auto tier = level.featured ? level.starEpic + 1 : 0;
    if (tier > oldTier && tier > 0) {
        immutable string[5] labels = ["", "Featured!", "Epic!", "Legendary!", "Mythic!"];
        addNotification(level.accountID, 15, labels[cast(size_t)min(tier, 4)],
            "Your level <cy>" ~ level.levelName ~ "</c> received a new rating!",
            level.levelID, level.accountID, username);
    }
}

long addNotification(int recipient, int type, string title, string description,
    int levelId = 0, int accountId = 0, string username = "", int notificationMask = 0,
    string emoteIcon = "")
{
    auto db = getDatabase();
    auto encode = (string value) {
        auto raw = cast(ubyte[])value.dup;
        return Base64.encode(raw).idup.replace("+", "-").replace("/", "_");
    };
    db.execute(`INSERT INTO notifications
        (toAccountID, notificationMask, type, emoteIcon, title, description, age, isNew,
         hasLevel, levelID, accountID, username, createdAt)
        VALUES (?, ?, ?, ?, ?, ?, '0 seconds', 1, ?, ?, ?, ?, unixepoch())`,
        recipient, notificationMask, type, emoteIcon, encode(title), encode(description),
        levelId != 0, levelId, accountId, username);
    return db.lastInsertRowid;
}

