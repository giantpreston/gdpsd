module endpoints.moderation;

import std.algorithm : canFind, clamp;
import std.array : join;
import std.base64 : Base64;
import std.conv : to;
import std.json : JSONValue;
import std.string : replace, split, strip;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common, moderation;
import endpoints.database : Record, execute, executeParams, first, query;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import utils : number, creatorPointsForRating, RatedLevel, notifLevelRating;
import webhook : sendWebhook;

void registerEndpoints(URLRouter router)
{
    router.post("/adminDeleteUserComments.php", &handle);
    router.post("/requestUserAccess.php", &handle);
    router.post("/suggestGJStars20.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    auto path = request.requestPath.toString;
    if (path == "/suggestGJStars20.php") return suggestStars(request, response);
    if (path == "/adminDeleteUserComments.php") return deleteUserComments(request, response);
    if (path == "/requestUserAccess.php") return requestUserAccess(request, response);
    text(response, "-1");
}

private void requestUserAccess(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    long accountID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) || !accountID ||
        !gjp2.length || gjp2.length != 40) return text(response, "-1");
    auto profile = first("SELECT modLevel FROM profiles WHERE accountID=?", accountID);
    auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
    if (profile is null || account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    switch (integer(profile.get("modLevel", "0"))) {
        case 0: return text(response, "-1");
        case 1: return text(response, "1");
        case 2: return text(response, "2");
        case 3: return text(response, "99");
        default: return text(response, "-1");
    }
}

private void deleteUserComments(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!moderation(request, response)) return;
    long accountID, targetAccountID, scopeValue = -1;
    if (!strictUnsigned(field(request, "accountID"), accountID) ||
        !strictUnsigned(field(request, "targetAccountID"), targetAccountID) ||
        !accountID || !targetAccountID) return text(response, "-1");
    auto rawScope = field(request, "scope");
    if (rawScope.length && !strictUnsigned(rawScope, scopeValue)) return text(response, "-1");
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto reasonRaw = field(request, "reason");
    auto reason = cleaned(reasonRaw);
    auto categories = field(request, "categories");
    if ((scopeValue != 0 && scopeValue != 1) || gjp2.length != 40 ||
        !base64Reason(reason) || !validCategories(categories)) return text(response, "-1");
    auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
    auto profile = first("SELECT modLevel FROM profiles WHERE accountID=?", accountID);
    auto target = first("SELECT accountID FROM accounts WHERE accountID=?", targetAccountID);
    if (account is null || profile is null || target is null ||
        account.get("gjp2", "") != gjp2 || integer(account.get("isDisabled", "0")) == 1 ||
        integer(profile.get("modLevel", "0")) != 2) return text(response, "-1");

    try {
        execute("BEGIN");
        long deleted;
        if (scopeValue == 0) {
            execute("DELETE FROM content_increments WHERE contentType='likes_comments' " ~
                "AND contentID IN (SELECT commentID FROM comments WHERE accountID=?)", targetAccountID);
            deleted = execute("DELETE FROM comments WHERE accountID=?", targetAccountID);
            deleted += execute("DELETE FROM editorpackcomments WHERE accountID=?", targetAccountID);
        } else {
            execute("DELETE FROM content_increments WHERE contentType='likes_acccomments' " ~
                "AND contentID IN (SELECT commentID FROM acccomments WHERE accountID=?)", targetAccountID);
            deleted = execute("DELETE FROM acccomments WHERE accountID=?", targetAccountID);
        }
        execute("COMMIT");
        text(response, deleted.to!string);
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private void suggestStars(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!moderation(request, response)) return;
    long accountID, levelID, stars, feature, coin = 1, rawDemonDiff = 0;
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "levelID"), levelID) ||
        !parseDigits(field(request, "stars"), stars) ||
        !parseDigits(field(request, "feature"), feature) ||
        (("coin" in request.form) && !parseDigits(field(request, "coin"), coin)) ||
        (("demonDiff" in request.form) && !parseDigits(field(request, "demonDiff"), rawDemonDiff)))
        return text(response, "-1");
    auto gjp2 = cleaned(field(request, "gjp2"));
    long demonDiff;
    switch (rawDemonDiff) {
        case 0, 1: demonDiff = 3; break;
        case 2: demonDiff = 4; break;
        case 3: demonDiff = 0; break;
        case 4: demonDiff = 5; break;
        case 5: demonDiff = 6; break;
        default: demonDiff = rawDemonDiff == 0 ? 0 : -1; break;
    }
    if (!accountID || !gjp2.length || !levelID || stars < 0 || stars > 10 ||
        feature < 0 || feature > 4 || (coin != 0 && coin != 1) || demonDiff < 0 ||
        (stars != 10 && rawDemonDiff != 0) || gjp2.length != 40)
        return text(response, "-1");

    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto profile = first("SELECT * FROM profiles WHERE accountID=?", accountID);
    auto level = first("SELECT * FROM levels WHERE levelID=?", levelID);
    if (account is null || profile is null || level is null || account.get("gjp2", "") != gjp2)
        return text(response, "-1");
    auto modLevel = integer(profile.get("modLevel", "0"));
    if (modLevel == 0) return text(response, "-2");
    if (modLevel == 3) return text(response, "-1");

    if (modLevel == 1) {
        if (stars == 0) return text(response, "-1");
        try {
            execute("BEGIN");
            auto suggestion = execute("INSERT INTO modsuggest(accountID,levelID,stars,demonDiff,feature,starCoins) " ~
                "VALUES(?,?,?,?,?,?)", accountID, levelID, stars, demonDiff, feature, coin);
            auto updated = execute("UPDATE levels SET isSent=1,lastSent=? WHERE levelID=?", now(), levelID);
            if (!suggestion || !updated) throw new Exception("Suggestion was not fully applied");
            execute("COMMIT");
            addNotification(integer(level.get("accountID", "0")), 15, "epic", "Hyped!",
                "Your level <cg>" ~ level.get("levelName", "") ~ "</c> is now <cy>Hyped</c>!",
                levelID, "geometry.ach.hyped01");
            return text(response, "1");
        } catch (Throwable) {
            try execute("ROLLBACK"); catch (Throwable) {}
            return text(response, "-1");
        }
    }

    auto oldStars = integer(level.get("starStars", "0"));
    auto oldFeature = integer(level.get("featured", "0"))
        ? integer(level.get("starEpic", "0")) + 1 : 0;
    int newFeature;
    if (feature == 1) newFeature = 1;
    else if (feature == 2) newFeature = 2;
    else if (feature == 3) newFeature = 3;
    else if (feature == 4) newFeature = 3;
    auto oldPoints = creatorPointsForRating(cast(int)oldStars, cast(int)oldFeature);
    auto newPoints = creatorPointsForRating(cast(int)stars, cast(int)feature);

    string[] updates = ["starStars=?", "starCoins=?"];
    string[] args = [stars.to!string, coin.to!string];
    if (stars == 0) {
        updates ~= ["starAuto=0", "starDemon=0", "starDifficulty=0", "starDemonDiff=0"];
    } else if (stars == 1) {
        updates ~= ["starAuto=1", "starDemon=0", "starDifficulty=1"];
    } else if (stars == 2) {
        updates ~= ["starAuto=0", "starDemon=0", "starDifficulty=1"];
    } else if (stars == 3) {
        updates ~= ["starAuto=0", "starDemon=0", "starDifficulty=2"];
    } else if (stars <= 5) {
        updates ~= ["starAuto=0", "starDemon=0", "starDifficulty=3"];
    } else if (stars <= 7) {
        updates ~= ["starAuto=0", "starDemon=0", "starDifficulty=4"];
    } else if (stars <= 9) {
        updates ~= ["starAuto=0", "starDemon=0", "starDifficulty=5"];
    } else {
        updates ~= ["starAuto=0", "starDifficulty=0", "starDemon=1", "starDemonDiff=?"];
        args ~= demonDiff.to!string;
    }
    if (feature == 1) updates ~= ["featured=1", "starEpic=0"];
    else if (feature == 2) updates ~= ["featured=1", "starEpic=1"];
    else if (feature == 3) updates ~= ["featured=1", "starEpic=2"];
    else if (feature == 4) updates ~= ["featured=1", "starEpic=3"];
    else updates ~= ["featured=0", "starEpic=0"];
    args ~= levelID.to!string;

    try {
        execute("BEGIN");
        auto changed = executeParams("UPDATE levels SET " ~ join(updates, ",") ~ " WHERE levelID=?", args);
        execute("UPDATE levels SET isSent=0,lastSent=0 WHERE levelID=?", levelID);
        execute("DELETE FROM modsuggest WHERE levelID=?", levelID);
        auto pointDelta = newPoints - oldPoints;
        if (pointDelta) execute("UPDATE profiles SET creatorPoints=creatorPoints+? WHERE accountID=?",
            pointDelta, integer(level.get("accountID", "0")));
        execute("COMMIT");
        if (changed > 0) {
            auto rated = first("SELECT l.levelID,l.accountID,l.levelName,l.levelLength,l.starStars,l.starDifficulty," ~
                "l.starAuto,l.starDemon,l.starDemonDiff,l.featured,l.starEpic,l.coins,l.starCoins," ~
                "p.userName AS creator FROM levels l LEFT JOIN profiles p ON p.accountID=l.accountID WHERE l.levelID=?",
                levelID);
            if (rated !is null) {
                auto current = ratedLevel(*rated);
                auto previous = ratedLevel(*level);
                notifLevelRating(current, previous);
                sendWebhook(ratingEmbed(*rated));
            }
            return text(response, "1");
        }
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        return text(response, "-1");
    }
    text(response, "-1");
}

private void addNotification(long recipient, int type, string emote, string title,
    string description, long levelID = 0, string achievement = "")
{
    auto encodedTitle = Base64.encode(cast(ubyte[])title.dup).idup.replace("+", "-").replace("/", "_");
    auto encodedDescription = Base64.encode(cast(ubyte[])description.dup).idup.replace("+", "-").replace("/", "_");
    execute("INSERT INTO notifications(toAccountID,notificationMask,type,emoteIcon,title,description,age,isNew," ~
        "hasLevel,levelID,achievement,hasChest,chestType,accountID,username,createdAt) " ~
        "VALUES(?,0,?,?,?,?,'0 seconds',1,?,?,?,0,0,0,'',?)",
        recipient, type, emote, encodedTitle, encodedDescription, levelID != 0, levelID, achievement, now());
}

private RatedLevel ratedLevel(Record row)
{
    return RatedLevel(cast(int)integer(row.get("accountID", "0")),
        cast(int)integer(row.get("levelID", "0")), row.get("levelName", ""),
        row.get("creator", row.get("userName", "")),
        cast(int)integer(row.get("starStars", "0")),
        cast(int)integer(row.get("starDifficulty", "0")),
        cast(int)integer(row.get("starDemon", "0")),
        cast(int)integer(row.get("starDemonDiff", "0")),
        cast(int)integer(row.get("starAuto", "0")),
        cast(int)integer(row.get("featured", "0")),
        cast(int)integer(row.get("starEpic", "0")));
}

private JSONValue ratingEmbed(Record level)
{
    auto epic = integer(level.get("starEpic", "0"));
    auto featured = integer(level.get("featured", "0")) != 0;
    string tier = epic >= 3 ? "mythic" : epic == 2 ? "legendary" :
        epic == 1 ? "epic" : featured ? "feature" : "none";
    auto demon = integer(level.get("starDemon", "0")) != 0;
    auto demonDiff = integer(level.get("starDemonDiff", "0"));
    auto difficulty = demon
        ? (demonDiff == 3 ? "easyDemon" : demonDiff == 4 ? "mediumDemon" :
            demonDiff == 5 ? "insaneDemon" : demonDiff == 6 ? "extremeDemon" : "hardDemon")
        : integer(level.get("starAuto", "0")) ? "auto" :
            ["na", "easy", "normal", "hard", "harder", "insane"][
                cast(size_t)clamp(integer(level.get("starDifficulty", "0")), 0, 5)];
    auto coins = integer(level.get("coins", "0"));
    auto coinRating = coins > 0 ? coins.to!string ~ (integer(level.get("starCoins", "0")) ? "v" : "u") : "none";
    auto stars = integer(level.get("starStars", "0"));
    auto levelLength = integer(level.get("levelLength", "0"));
    auto rating = stars > 0 ? stars.to!string ~ (levelLength >= 5 ? "m" : "s") : "none";
    int color = tier == "mythic" ? 0x03f0fc : tier == "legendary" ? 0xc603fc :
        tier == "epic" ? 0xfaca52 : tier == "feature" ? 0xffff00 : 0x2596be;

    JSONValue embed = JSONValue.emptyObject;
    embed["title"] = JSONValue("Level rated");
    embed["color"] = JSONValue(color);
    JSONValue[] fields;
    fields ~= embedField("Level", level.get("levelName", "") ~ " (#" ~ level.get("levelID", "0") ~ ")");
    fields ~= embedField("Rating", stars.to!string ~ " " ~
        (levelLength >= 5 ? (stars == 1 ? "moon" : "moons") : (stars == 1 ? "star" : "stars")));
    fields ~= embedField("Difficulty", titleWords(difficulty));
    fields ~= embedField("Tier", capitalize(tier));
    fields ~= embedField("Coins", coins > 0 ? coins.to!string ~
        (integer(level.get("starCoins", "0")) ? " verified" : " unverified") : "None");
    if (level.get("creator", "").length) fields ~= embedField("Creator", level.get("creator", ""));
    embed["fields"] = JSONValue(fields);
    embed["thumbnail"] = JSONValue.emptyObject;
    embed["thumbnail"]["url"] = JSONValue("https://autonick.github.io/diff-faces/levels/" ~
        tier ~ "/" ~ difficulty ~ "/" ~ coinRating ~ "/" ~ rating ~ ".png");
    embed["footer"] = JSONValue.emptyObject;
    embed["footer"]["text"] = JSONValue("GDPS Level Rating");
    return embed;
}

private JSONValue embedField(string name, string value)
{
    JSONValue result = JSONValue.emptyObject;
    result["name"] = JSONValue(name);
    result["value"] = JSONValue(value);
    result["inline"] = JSONValue(true);
    return result;
}

private string titleWords(string value)
{
    string result;
    foreach (i, ch; value) {
        if (i && ch >= 'A' && ch <= 'Z') result ~= ' ';
        if (!i) result ~= cast(char)(ch >= 'a' && ch <= 'z' ? ch - 32 : ch);
        else result ~= ch;
    }
    return result;
}

private string capitalize(string value)
{
    if (!value.length) return value;
    return cast(char)(value[0] >= 'a' && value[0] <= 'z' ? value[0] - 32 : value[0]) ~ value[1 .. $];
}

private bool validCategories(string categories)
{
    import utils : numberColon;
    if (numberColon(categories) != categories) return false;
    if (!categories.length) return true;
    foreach (value; categories.split(",")) if (!["0", "1", "2", "3", "5"].canFind(value)) return false;
    return true;
}

private bool base64Reason(string reason)
{
    bool padding;
    size_t paddingCount;
    foreach (ch; reason) {
        if (ch == '=') {
            padding = true;
            paddingCount++;
            if (paddingCount > 2) return false;
        } else if (padding || !((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
            (ch >= '0' && ch <= '9') || ch == '_' || ch == '-')) {
            return false;
        }
    }
    return true;
}

private bool parseDigits(string input, out long value)
{
    auto digits = number(input);
    if (!digits.length) return false;
    try {
        value = digits.to!long;
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool strictUnsigned(string input, out long value)
{
    auto raw = input.strip;
    if (!raw.length) return false;
    foreach (ch; raw) if (ch < '0' || ch > '9') return false;
    try {
        value = raw.to!long;
        return value <= 9007199254740991L;
    } catch (Exception) {
        return false;
    }
}

private long now()
{
    import std.datetime : Clock;
    return Clock.currTime.toUnixTime;
}
