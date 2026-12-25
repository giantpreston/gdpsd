module webhook;

import config : loadConfig;
import std.ascii : toLower, toUpper;
import std.conv : to;
import std.json : JSONType, JSONValue;
import std.stdio : stderr;
import std.datetime : Clock;
import std.string : toLower;
import vibe.http.client : HTTPClientRequest, HTTPClientResponse, requestHTTP;
import vibe.http.common : HTTPMethod;

JSONValue makeEmbed(string title, string description, int color)
{
    JSONValue result = JSONValue.emptyObject;
    result["title"] = JSONValue(title);
    result["description"] = JSONValue(description);
    result["color"] = JSONValue(color);
    result["timestamp"] = JSONValue(Clock.currTime.toISOExtString);
    result["footer"] = JSONValue.emptyObject;
    result["footer"]["text"] = JSONValue("GDPS Notifications");
    return result;
}

void sendWebhook(JSONValue embed)
{
    auto url = loadConfig().webhook;
    if (!url.length || url == "https://discord.com/api/webhooks/tung/dihh") return;
    JSONValue payload = JSONValue.emptyObject;
    payload["embeds"] = JSONValue([embed]);
    auto body = payload.toString;
    try {
        auto response = requestHTTP(url, (scope HTTPClientRequest req) {
            req.method = HTTPMethod.POST;
            req.headers["Content-Type"] = "application/json";
            req.writeBody(cast(const(ubyte)[])body, "application/json");
        });
        if (response.statusCode < 200 || response.statusCode >= 300)
            stderr.writeln("Webhook endpoint returned HTTP ", response.statusCode);
    } catch (Throwable error) {
        stderr.writeln("Could not send webhook: ", error.msg);
    }
}

JSONValue levelRatingWebhookEmbed(JSONValue level)
{
    auto epic = number(level, "starEpic");
    auto featured = number(level, "featured") != 0;
    auto tier = epic >= 3 ? "mythic" : epic == 2 ? "legendary" :
        epic == 1 ? "epic" : featured ? "feature" : "none";
    auto demonDiff = number(level, "starDemonDiff");
    string difficulty;
    if (number(level, "starDemon")) {
        switch (demonDiff) {
            case 3: difficulty = "easyDemon"; break;
            case 4: difficulty = "mediumDemon"; break;
            case 5: difficulty = "insaneDemon"; break;
            case 6: difficulty = "extremeDemon"; break;
            default: difficulty = "hardDemon"; break;
        }
    } else if (number(level, "starAuto")) difficulty = "auto";
    else {
        immutable string[6] levels = ["na", "easy", "normal", "hard", "harder", "insane"];
        auto index = number(level, "starDifficulty");
        difficulty = index >= 0 && index < levels.length ? levels[index] : "na";
    }
    auto coins = number(level, "coins") > 0
        ? number(level, "coins").to!string ~ (number(level, "starCoins") ? "v" : "u") : "none";
    auto stars = number(level, "starStars");
    auto rating = stars > 0 ? stars.to!string ~ (number(level, "levelLength") >= 5 ? "m" : "s") : "none";
    auto face = "https://autonick.github.io/diff-faces/levels/" ~ tier ~ "/" ~ difficulty ~ "/" ~ coins ~ "/" ~ rating ~ ".png";
    int color = tier == "mythic" ? 0x03f0fc : tier == "legendary" ? 0xc603fc :
        tier == "epic" ? 0xfaca52 : tier == "feature" ? 0xffff00 : 0x2596be;
    JSONValue embed = JSONValue.emptyObject;
    embed["title"] = JSONValue("Level rated");
    embed["color"] = JSONValue(color);
    embed["timestamp"] = JSONValue(Clock.currTime.toISOExtString);
    embed["footer"] = JSONValue.emptyObject;
    embed["footer"]["text"] = JSONValue("GDPS Level Rating");
    embed["thumbnail"] = JSONValue.emptyObject;
    embed["thumbnail"]["url"] = JSONValue(face);
    JSONValue fields = JSONValue(cast(JSONValue[])[]);
    addField(fields, "Level", str(level, "levelName") ~ " (#" ~ number(level, "levelID").to!string ~ ")", true);
    addField(fields, "Rating", stars.to!string ~ (number(level, "levelLength") >= 5
        ? (stars == 1 ? " moon" : " moons") : (stars == 1 ? " star" : " stars")), true);
    auto readableDifficulty = difficulty.dup;
    foreach (i; 1 .. readableDifficulty.length)
        if (readableDifficulty[i] >= 'A' && readableDifficulty[i] <= 'Z')
            readableDifficulty = readableDifficulty[0 .. i] ~ " " ~ readableDifficulty[i .. $];
    if (readableDifficulty.length) readableDifficulty[0] = cast(char)toUpper(readableDifficulty[0]);
    addField(fields, "Difficulty", readableDifficulty.idup, true);
    auto tierLabel = tier.dup;
    if (tierLabel.length) tierLabel[0] = cast(char)toUpper(tierLabel[0]);
    addField(fields, "Tier", tierLabel.idup, true);
    addField(fields, "Coins", number(level, "coins") > 0
        ? number(level, "coins").to!string ~ (number(level, "starCoins") ? " verified" : " unverified") : "None", true);
    auto creator = str(level, "creator");
    if (creator.length) addField(fields, "Creator", creator, true);
    embed["fields"] = fields;
    return embed;
}

private void addField(ref JSONValue fields, string name, string value, bool inline)
{
    JSONValue field = JSONValue.emptyObject;
    field["name"] = JSONValue(name);
    field["value"] = JSONValue(value);
    field["inline"] = JSONValue(inline);
    fields.array ~= field;
}

private long number(JSONValue value, string key)
{
    if (value.type != JSONType.object || !(key in value)) return 0;
    auto item = value[key];
    if (item.type == JSONType.integer) return item.integer;
    if (item.type == JSONType.uinteger) return cast(long)item.uinteger;
    if (item.type == JSONType.float_) return cast(long)item.floating;
    return 0;
}

private string str(JSONValue value, string key)
{
    return value.type == JSONType.object && key in value && value[key].type == JSONType.string
        ? value[key].str : "";
}

void infoWebhook(string text) { sendWebhook(makeEmbed("GDPS - Info", text, 0x3498db)); }
void warningWebhook(string text) { sendWebhook(makeEmbed("GDPS - Warning", text, 0xf1c40f)); }
void errorWebhook(string text) { sendWebhook(makeEmbed("GDPS - Error", text, 0xe74c3c)); }
