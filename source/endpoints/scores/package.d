module endpoints.scores;

import std.array : join;
import std.algorithm : reverse;
import std.base64 : Base64;
import std.conv : to;
import std.datetime : Clock;
import std.string : replace, split, strip;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common;
import endpoints.database : Record, execute, executeParams, first, queryParams;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import utils;

void registerEndpoints(URLRouter router)
{
    router.post("/getGJLevelScores211.php", &handle);
    router.post("/getGJLevelScoresPlat.php", &handle);
    router.post("/getGJScores20.php", &handle);
    router.post("/updateGJUserScore22.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    switch (request.requestPath.toString) {
        case "/getGJLevelScores211.php": return levelScores(request, response);
        case "/getGJLevelScoresPlat.php": return platformScores(request, response);
        case "/getGJScores20.php": return leaderboard(request, response);
        case "/updateGJUserScore22.php": return updateScore(request, response);
        default: return text(response, "-1");
    }
}

private long now()
{
    return Clock.currTime.toUnixTime;
}

private string relativeTime(long timestamp)
{
    return utils.getRelative(timestamp);
}

private bool digitInteger(string value, out long result)
{
    auto digits = utils.number(value);
    if (!digits.length) return false;
    try {
        result = to!long(digits);
        return true;
    } catch (Exception) {
        return false;
    }
}

private long integerOr(string value, long fallback = 0)
{
    long result;
    return digitInteger(value, result) ? result : fallback;
}

private bool numberWithDefault(string value, long fallback, out long result)
{
    if (!value.length) {
        result = fallback;
        return true;
    }
    return digitInteger(value, result);
}

private bool offsetInteger(HTTPServerRequest request, string name, long offset, out long result)
{
    auto value = field(request, name);
    if (!value.length) {
        result = 0;
        return true;
    }
    if (!digitInteger(value, result)) return false;
    result -= offset;
    return true;
}

private bool decodeProgresses(string value, out string decoded)
{
    if (!value.length) {
        decoded = "";
        return true;
    }
    if (!utils.isURLBase64(value)) return false;
    try {
        auto base64 = value.replace("-", "+").replace("_", "/");
        while (base64.length % 4) base64 ~= "=";
        auto bytes = Base64.decode(base64);
        auto decrypted = utils.xorCipher(bytes, "41274");
        decoded = cast(string) decrypted;
        return true;
    } catch (Exception) {
        decoded = "";
        return true;
    }
}

private void levelScores(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, levelID, percent, dailyID;
    if (!numberWithDefault(field(request, "accountID"), 0, accountID) ||
        !numberWithDefault(field(request, "levelID"), 0, levelID) ||
        !numberWithDefault(field(request, "percent"), 0, percent) ||
        !numberWithDefault(field(request, "s10"), 0, dailyID))
        return text(response, "-1");
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto type = field(request, "type").length ? integer(field(request, "type"), -1) : 1;
    auto uploadDate = now();
    if (accountID <= 0 || !gjp2.length || levelID <= 0 || percent < 0 || percent > 100 ||
        gjp2.length != 40 || type < 0 || type > 2 || dailyID < 0)
        return text(response, "-1");

    auto account = first("SELECT isDisabled FROM accounts WHERE accountID=? AND gjp2=?", accountID, gjp2);
    auto level = first("SELECT levelID FROM levels WHERE levelID=?", levelID);
    if (account is null || integer((*account).get("isDisabled", "1")) == 1 || level is null)
        return text(response, "-1");

    long attempts, clicks, time, coins;
    string progresses;
    if (!offsetInteger(request, "s1", 8354, attempts) ||
        !offsetInteger(request, "s2", 3991, clicks) ||
        !offsetInteger(request, "s3", 4085, time) ||
        !offsetInteger(request, "s9", 5819, coins) ||
        !decodeProgresses(field(request, "s6"), progresses) ||
        attempts < 0 || clicks < 0 || time < 0 || coins < 0 || coins > 3)
        return text(response, "-1");

    auto dailyCondition = dailyID > 0 ? "> 0" : "= 0";
    auto existing = first("SELECT percent FROM levelscores WHERE accountID=? AND levelID=? AND dailyID " ~ dailyCondition,
        accountID, levelID);
    if (existing is null) {
        execute("INSERT INTO levelscores(accountID,levelID,percent,uploadDate,coins,attempts,clicks,time,progresses,dailyID) VALUES(?,?,?,?,?,?,?,?,?,?)",
            accountID, levelID, percent, uploadDate, coins, attempts, clicks, time, progresses, dailyID);
    } else if (integer((*existing).get("percent", "0")) <= percent) {
        execute("UPDATE levelscores SET percent=?,uploadDate=?,coins=?,attempts=?,clicks=?,time=?,progresses=?,dailyID=? WHERE accountID=? AND levelID=? AND dailyID " ~ dailyCondition,
            percent, uploadDate, coins, attempts, clicks, time, progresses, dailyID, accountID, levelID);
    }

    string sql = "SELECT s.*,p.userName,p.icon,p.color1,p.color2,p.color3,p.iconType,p.special,a.isDisabled " ~
        "FROM levelscores s JOIN profiles p ON p.accountID=s.accountID JOIN accounts a ON a.accountID=s.accountID " ~
        "WHERE s.dailyID " ~ dailyCondition ~ " AND s.levelID=?";
    string[] args = [levelID.to!string];
    if (type == 0) {
        sql ~= " AND (s.accountID=? OR s.accountID IN (SELECT CASE WHEN person1=? THEN person2 ELSE person1 END FROM friendships WHERE person1=? OR person2=?))";
        args ~= accountID.to!string;
        args ~= accountID.to!string;
        args ~= accountID.to!string;
        args ~= accountID.to!string;
    } else if (type == 2) {
        sql ~= " AND s.uploadDate>?";
    }
    sql ~= " ORDER BY s.percent DESC";
    if (type == 2) {
        args ~= (uploadDate - 604800).to!string;
    }
    auto scores = queryParams(sql, args);
    string[] result;
    foreach (score; scores) {
        if (integer(score.get("isDisabled", "1")) != 0) continue;
        auto scorePercent = integer(score.get("percent", "0"));
        auto place = scorePercent == 100 ? 1 : scorePercent > 75 ? 2 : 3;
        result ~= "1:" ~ score.get("userName", "") ~ ":2:" ~ (integer(score.get("accountID", "0")) + 1).to!string ~
            ":9:" ~ score.get("icon", "0") ~ ":10:" ~ score.get("color1", "0") ~ ":11:" ~ score.get("color2", "0") ~
            ":51:" ~ score.get("color3", "0") ~ ":14:" ~ score.get("iconType", "0") ~ ":15:" ~ score.get("special", "0") ~
            ":16:" ~ score.get("accountID", "") ~ ":3:" ~ score.get("percent", "0") ~ ":6:" ~ place.to!string ~
            ":13:" ~ score.get("coins", "0") ~ ":42:" ~ relativeTime(integer(score.get("uploadDate", "0"))) ~ "|";
    }
    text(response, result.join(""));
}

private long parseScoreValue(string value, out bool valid)
{
    if (!value.length) {
        valid = true;
        return 0;
    }
    long parsed;
    valid = digitInteger(value, parsed);
    return parsed;
}

private void platformScores(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, levelID;
    if (!numberWithDefault(field(request, "accountID"), 0, accountID) ||
        !numberWithDefault(field(request, "levelID"), 0, levelID))
        return text(response, "-1");
    auto gjp2 = cleaned(field(request, "gjp2"));
    bool validTime, validPoints;
    auto time = parseScoreValue(field(request, "time"), validTime);
    auto points = parseScoreValue(field(request, "points"), validPoints);
    long mode = 0, type = 1;
    if ((field(request, "mode").length && !digitInteger(field(request, "mode"), mode)) ||
        (field(request, "type").length && !digitInteger(field(request, "type"), type)))
        return text(response, "-1");
    auto timestamp = now();
    if (!accountID || !levelID || !gjp2.length || gjp2.length != 40 || !validTime || !validPoints ||
        time < 0 || points < 0 || mode < 0 || mode > 1 || type < 0 || type > 2)
        return text(response, "-1");

    auto account = first("SELECT isDisabled FROM accounts WHERE accountID=? AND gjp2=?", accountID, gjp2);
    auto level = first("SELECT levelID FROM levels WHERE levelID=? AND levelLength=5", levelID);
    if (account is null || integer((*account).get("isDisabled", "1")) == 1 || level is null)
        return text(response, "-1");

    auto existing = first("SELECT time,points FROM platscores WHERE accountID=? AND levelID=?", accountID, levelID);
    if (existing is null) {
        if (time > 0)
            execute("INSERT INTO platscores(accountID,levelID,time,points,timestamp) VALUES(?,?,?,?,?)",
                accountID, levelID, time, points, timestamp);
    } else {
        auto improves = mode == 1 ? integer((*existing).get("points", "0")) < points :
            integer((*existing).get("time", "0")) > time;
        if (improves && time > 0) {
            auto column = mode == 1 ? "points" : "time";
            execute("UPDATE platscores SET " ~ column ~ "=?,timestamp=? WHERE accountID=? AND levelID=?",
                mode == 1 ? points : time, timestamp, accountID, levelID);
        }
    }

    auto column = mode == 1 ? "points" : "time";
    auto direction = mode == 1 ? "DESC" : "ASC";
    string sql = "SELECT s.*,p.userName,p.icon,p.color1,p.color2,p.color3,p.iconType,p.special,a.isDisabled " ~
        "FROM platscores s JOIN profiles p ON p.accountID=s.accountID JOIN accounts a ON a.accountID=s.accountID " ~
        "WHERE s.levelID=? AND s.time>0";
    string[] args = [levelID.to!string];
    if (type == 0) {
        sql ~= " AND (s.accountID=? OR s.accountID IN (SELECT CASE WHEN person1=? THEN person2 ELSE person1 END FROM friendships WHERE person1=? OR person2=?))";
        foreach (_; 0 .. 4) args ~= accountID.to!string;
    } else if (type == 2) {
        sql ~= " AND s.timestamp>?";
        args ~= (timestamp - 604800).to!string;
    }
    sql ~= " ORDER BY s." ~ column ~ " " ~ direction;
    auto scores = queryParams(sql, args);
    if (!scores.length) return text(response, "-1");

    string[] result;
    int rank;
    foreach (score; scores) {
        if (integer(score.get("isDisabled", "1")) != 0) continue;
        ++rank;
        result ~= "1:" ~ score.get("userName", "") ~ ":2:" ~
            (integer(score.get("accountID", "0")) + 1).to!string ~ ":9:" ~ score.get("icon", "0") ~
            ":10:" ~ score.get("color1", "0") ~ ":11:" ~ score.get("color2", "0") ~
            ":14:" ~ score.get("iconType", "0") ~ ":15:" ~ score.get("special", "0") ~
            ":16:" ~ score.get("accountID", "") ~ ":3:" ~ score.get(column, "0") ~
            ":6:" ~ rank.to!string ~ ":42:" ~ relativeTime(integer(score.get("timestamp", "0"))) ~ "|";
    }
    auto output = result.join("");
    text(response, output.length ? output[0 .. $ - 1] : "-1");
}

private bool jsParseInteger(string value, out long result)
{
    auto input = value.strip;
    if (!input.length) return false;
    size_t index;
    if (input[0] == '+' || input[0] == '-') {
        index++;
    }
    auto start = index;
    while (index < input.length && input[index] >= '0' && input[index] <= '9') ++index;
    if (index == start) return false;
    try {
        result = to!long(input[0 .. index]);
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool integerOrZero(string value, out long result)
{
    if (!value.length) {
        result = 0;
        return true;
    }
    return jsParseInteger(value, result);
}

private void leaderboard(HTTPServerRequest request, HTTPServerResponse response)
{
    auto accountID = integerOr(field(request, "accountID"), 0);
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto type = cleaned(field(request, "type"));
    if (!type.length) type = "top";
    auto rawCount = field(request, "count");
    auto rawStat = field(request, "stat");
    long count, stat;
    if (!rawCount.length) count = type == "relative" ? 50 : 100;
    else {
        if (!digitInteger(rawCount, count)) return text(response, "-1");
        if (count == 0) count = type == "relative" ? 50 : 100;
    }
    if (!rawStat.length) stat = 0;
    else if (!digitInteger(rawStat, stat)) return text(response, "-1");

    if (type != "top" && type != "relative" && type != "friends" && type != "creators")
        return text(response, "-1");
    if (count < 1) return text(response, "-1");
    if (count > 100) count = 100;
    if (stat < 0 || stat > 3) return text(response, "-1");
    auto requiresAccount = type == "relative" || type == "friends";
    if (requiresAccount && (!accountID || !gjp2.length)) return text(response, "-1");
    if (accountID && gjp2.length != 40) return text(response, "-1");

    string orderColumn;
    if (type == "creators") orderColumn = "creatorPoints";
    else {
        switch (stat) {
            case 0: orderColumn = "stars"; break;
            case 1: orderColumn = "moons"; break;
            case 2: orderColumn = "demons"; break;
            case 3: orderColumn = "userCoins"; break;
            default: return text(response, "-1");
        }
    }
    Record* account;
    if (accountID) account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (requiresAccount && (account is null || (*account).get("gjp2", "") != gjp2 ||
        integer((*account).get("isDisabled", "1")) == 1 || integer((*account).get("leaderboardBan", "1")) == 1))
        return text(response, "-1");

    string where = "a.isDisabled=0 AND a.leaderboardBan=0";
    string[] params;
    if (type == "creators") where ~= " AND a.creatorBanned=0 AND p.creatorPoints>0";
    else if (type == "top") where ~= " AND p." ~ orderColumn ~ ">0";
    else if (type == "friends") {
        where ~= " AND (p.accountID=? OR p.accountID IN (SELECT CASE WHEN person1=? THEN person2 ELSE person1 END FROM friendships WHERE person1=? OR person2=?))";
        foreach (_; 0 .. 4) params ~= accountID.to!string;
    }

    auto selectFields = "SELECT p.*,a.isDisabled,a.creatorBanned FROM profiles p JOIN accounts a ON a.accountID=p.accountID WHERE ";
    auto relativeProfile = first("SELECT * FROM profiles WHERE accountID=?", accountID);
    Record[] rows;
    long relativeRank;
    if (type == "relative") {
        if (relativeProfile is null) return text(response, "-1");
        auto score = (*relativeProfile).get(orderColumn, "0");
        auto halfCount = count / 2;
        auto lower = queryParams(selectFields ~ where ~ " AND p." ~ orderColumn ~ "<=? ORDER BY p." ~ orderColumn ~ " DESC,p.accountID ASC LIMIT ?",
            params ~ [score, halfCount.to!string]);
        auto higher = queryParams(selectFields ~ where ~ " AND p." ~ orderColumn ~ ">? ORDER BY p." ~ orderColumn ~ " ASC,p.accountID DESC LIMIT ?",
            params ~ [score, halfCount.to!string]);
        higher.reverse;
        rows = higher ~ lower;
        auto rankRow = first("SELECT COUNT(*) AS count FROM profiles p JOIN accounts a ON a.accountID=p.accountID WHERE " ~
            where ~ " AND p." ~ orderColumn ~ ">?", params.length ? params ~ [score] : [score]);
        if (rankRow !is null) relativeRank = integer((*rankRow).get("count", "0"));
    } else {
        rows = queryParams(selectFields ~ where ~ " ORDER BY p." ~ orderColumn ~ " DESC,p.accountID ASC LIMIT ?",
            params ~ [count.to!string]);
    }
    if (!rows.length) return text(response, "-1");

    string[] result;
    foreach (i, user; rows) {
        auto rank = type == "relative" ? relativeRank + i + 1 : i + 1;
        import std.math : round;
        double creatorPoints;
        try {
            creatorPoints = to!double(user.get("creatorPoints", "0"));
        } catch (Exception) {
            creatorPoints = 0;
        }
        result ~= "1:" ~ user.get("userName", "") ~ ":2:" ~ (integer(user.get("accountID", "0")) + 1).to!string ~
            ":13:" ~ user.get("coins", "0") ~ ":17:" ~ user.get("userCoins", "0") ~ ":6:" ~ rank.to!string ~
            ":9:" ~ user.get("icon", "0") ~ ":10:" ~ user.get("color1", "0") ~ ":11:" ~ user.get("color2", "0") ~
            ":51:" ~ user.get("color3", "0") ~ ":14:" ~ user.get("iconType", "0") ~ ":15:" ~ user.get("special", "0") ~
            ":16:" ~ user.get("accountID", "") ~ ":3:" ~ user.get("stars", "0") ~ ":8:" ~ (cast(long) round(creatorPoints)).to!string ~
            ":4:" ~ user.get("demons", "0") ~ ":7:" ~ user.get("accountID", "") ~ ":46:" ~ user.get("diamonds", "0") ~
            ":52:" ~ user.get("moons", "0");
    }
    text(response, result.join("|"));
}

private void updateScore(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID;
    auto rawAccountID = field(request, "accountID");
    if (rawAccountID.length && !digitInteger(rawAccountID, accountID)) return text(response, "-1");
    if (!rawAccountID.length) accountID = 0;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!accountID || !gjp2.length) return text(response, "1");
    if (gjp2.length != 40) return text(response, "-1");

    string[] names = ["stars", "demons", "icon", "color1", "color2", "coins", "iconType", "userCoins", "special",
        "accIcon", "accShip", "accBall", "accBird", "accDart", "accRobot", "accGlow", "accSpider",
        "accExplosion", "accSwing", "accJetpack", "diamonds", "moons", "color3"];
    long[string] values;
    foreach (name; names) {
        long value;
        if (!integerOrZero(field(request, name), value)) return text(response, "-1");
        values[name] = value;
    }
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto profile = first("SELECT * FROM profiles WHERE accountID=?", accountID);
    if (account is null || profile is null || (*account).get("gjp2", "") != gjp2 ||
        integer((*account).get("isDisabled", "1")) == 1) return text(response, "-1");

    auto dinfo = utils.numberColon(field(request, "dinfo"));
    auto sinfo = utils.numberColon(field(request, "sinfo"));
    long demonInfoWins, demonInfoGauntlets, starInfoDemons, starInfoGauntlets;
    if ((dinfo.length && (!integerOrZero(field(request, "dinfow"), demonInfoWins) ||
        !integerOrZero(field(request, "dinfog"), demonInfoGauntlets))) ||
        (sinfo.length && (!integerOrZero(field(request, "sinfod"), starInfoDemons) ||
        !integerOrZero(field(request, "sinfog"), starInfoGauntlets)))) return text(response, "-1");

    auto processedDinfo = dinfo;
    if (dinfo.length) {
        auto levelIDs = dinfo.split(",");
        string[] placeholders;
        foreach (_; levelIDs) placeholders ~= "?";
        auto counts = queryParams("SELECT " ~
            "SUM(CASE WHEN starDemonDiff=3 AND levelLength!=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS easyNormal," ~
            "SUM(CASE WHEN starDemonDiff=4 AND levelLength!=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS mediumNormal," ~
            "SUM(CASE WHEN starDemonDiff=0 AND levelLength!=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS hardNormal," ~
            "SUM(CASE WHEN starDemonDiff=5 AND levelLength!=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS insaneNormal," ~
            "SUM(CASE WHEN starDemonDiff=6 AND levelLength!=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS extremeNormal," ~
            "SUM(CASE WHEN starDemonDiff=3 AND levelLength=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS easyPlatformer," ~
            "SUM(CASE WHEN starDemonDiff=4 AND levelLength=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS mediumPlatformer," ~
            "SUM(CASE WHEN starDemonDiff=0 AND levelLength=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS hardPlatformer," ~
            "SUM(CASE WHEN starDemonDiff=5 AND levelLength=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS insanePlatformer," ~
            "SUM(CASE WHEN starDemonDiff=6 AND levelLength=5 AND starDemon!=0 THEN 1 ELSE 0 END) AS extremePlatformer " ~
            "FROM levels WHERE levelID IN (" ~ placeholders.join(",") ~ ")", levelIDs);
        if (!counts.length) return text(response, "-1");
        long[10] demonCounts = [
            integer(counts[0].get("easyNormal", "0")), integer(counts[0].get("mediumNormal", "0")),
            integer(counts[0].get("hardNormal", "0")), integer(counts[0].get("insaneNormal", "0")),
            integer(counts[0].get("extremeNormal", "0")), integer(counts[0].get("easyPlatformer", "0")),
            integer(counts[0].get("mediumPlatformer", "0")), integer(counts[0].get("hardPlatformer", "0")),
            integer(counts[0].get("insanePlatformer", "0")), integer(counts[0].get("extremePlatformer", "0"))
        ];
        long totalDemons;
        foreach (item; demonCounts) totalDemons += item;
        auto demonDiff = values["demons"] - totalDemons;
        if (demonDiff > 3) demonDiff = 3;
        string[] processed = [
            (demonCounts[0] + demonDiff).to!string, demonCounts[1].to!string, demonCounts[2].to!string,
            demonCounts[3].to!string, demonCounts[4].to!string, demonCounts[5].to!string,
            demonCounts[6].to!string, demonCounts[7].to!string, demonCounts[8].to!string,
            demonCounts[9].to!string, demonInfoWins.to!string, demonInfoGauntlets.to!string
        ];
        processedDinfo = processed.join(",");
    }
    auto processedSinfo = sinfo;
    string processedPinfo;
    if (sinfo.length) {
        auto parts = sinfo.split(",");
        string[] stars;
        foreach (i; 0 .. (parts.length < 6 ? parts.length : 6)) stars ~= parts[i];
        stars ~= starInfoDemons.to!string;
        stars ~= starInfoGauntlets.to!string;
        string[] platformer;
        if (parts.length > 6)
            foreach (i; 6 .. (parts.length < 12 ? parts.length : 12)) platformer ~= parts[i];
        platformer ~= "0";
        processedSinfo = stars.join(",");
        processedPinfo = platformer.join(",");
    }

    string[] updates;
    string[] parameters;
    foreach (name; names) {
        updates ~= name ~ "=?";
        parameters ~= values[name].to!string;
    }
    updates ~= "dinfo=?";
    parameters ~= processedDinfo;
    updates ~= "sinfo=?";
    parameters ~= processedSinfo;
    updates ~= "pinfo=?";
    parameters ~= processedPinfo;
    parameters ~= accountID.to!string;
    executeParams("UPDATE profiles SET " ~ updates.join(",") ~ " WHERE accountID=?", parameters);
    text(response, (accountID + 1).to!string);
}
