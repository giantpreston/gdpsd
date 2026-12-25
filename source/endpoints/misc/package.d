module endpoints.misc;

import std.algorithm : canFind;
import std.algorithm : map;
import std.array : array, join;
import std.conv : to;
import std.json : JSONValue;
import std.string : split, strip;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common;
import endpoints.database : execute, executeParams, first, query, queryParams;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import config : loadConfig;
import utils : number, numberColon, relativeTime;

void registerEndpoints(URLRouter router)
{
    router.get("/", &handle);
    router.get("/switcher/getInfo.php", &handle);
    router.post("/getGJAudioFilesize.php", &handle);
    router.post("/getGJContentStatus.php", &handle);
    router.post("/getGJNotifications.php", &handle);
    router.post("/likeGJItem211.php", &handle);
    router.post("/reportGJContent.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    auto path = request.requestPath.toString;
    if (path == "/") return welcome(response);
    if (path == "/switcher/getInfo.php") return switcherInfo(response);
    if (!common(request, response)) return;
    if (path == "/getGJAudioFilesize.php") return audioFilesize(request, response);
    if (path == "/getGJContentStatus.php") return contentStatus(response);
    if (path == "/getGJNotifications.php") return notifications(request, response);
    if (path == "/likeGJItem211.php") return likeItem(request, response);
    if (path == "/reportGJContent.php") return reportContent(request, response);
    text(response, "-1");
}

private void welcome(HTTPServerResponse response)
{
    auto cfg = loadConfig();
    response.contentType = "text/html";
    text(response, "<!DOCTYPE html><html lang=\"en\"><head><title>Welcome to your Geometry Dash Private server!</title><body><font face=\"Arial\">All set up! Copy the link from your URL bar and paste it in GDPS Switcher!<br><br> Current MOTD: " ~ cfg.motd ~ "</font></body></html>");
}

private void switcherInfo(HTTPServerResponse response)
{
    auto cfg = loadConfig();
    JSONValue info = ["motd": JSONValue(cfg.motd), "version": JSONValue(1),
        "icon": JSONValue(cfg.icon), "lang": JSONValue(cfg.proglang)];
    response.writeBody(info.toString, "application/json; charset=utf-8");
}

private void audioFilesize(HTTPServerRequest request, HTTPServerResponse response)
{
    import audio_filesize : MAX_SONG_IDS, MAX_SFX_IDS, BYTES_PER_MIB, parseAudioIDs, totalAudioFilesize;
    auto rawSongs = field(request, "songIDs").strip;
    auto rawEffects = field(request, "sfxIDs").strip;
    auto songs = parseAudioIDs(rawSongs);
    auto effects = parseAudioIDs(rawEffects);
    if ((rawSongs.length && songs is null) || (rawEffects.length && effects is null) ||
        songs.length > MAX_SONG_IDS ||
        effects.length > MAX_SFX_IDS) return text(response, "-1");
    auto cfg = loadConfig();
    text(response, totalAudioFilesize(songs, effects).to!string ~ ":" ~
        (cfg.maxAudioFilesize * BYTES_PER_MIB).to!long.to!string);
}

private void contentStatus(HTTPServerResponse response)
{
    import level_schedule : reconcileLevelSchedule;
    reconcileLevelSchedule();
    auto currentTime = now();
    auto rows = query("WITH ranked AS (SELECT dailyNumber,ROW_NUMBER() OVER(" ~
        "PARTITION BY CASE WHEN dailyNumber<=100000 THEN 0 WHEN dailyNumber<=200000 THEN 1 ELSE 2 END " ~
        "ORDER BY dailyNumber DESC) AS rn FROM levels WHERE dailyNumber!=0 AND " ~
        "(dailyTime=0 OR dailyTime>?)) SELECT dailyNumber FROM ranked WHERE rn=1 " ~
        "ORDER BY CASE WHEN dailyNumber<=100000 THEN 0 WHEN dailyNumber<=200000 THEN 1 ELSE 2 END",
        currentTime);
    string[3] daily = ["0", "0", "0"];
    foreach (i, row; rows) if (i < daily.length) daily[i] = row.get("dailyNumber", "0");
    auto gauntlet = first("SELECT version,latestGauntletID FROM gauntlet_status WHERE id=1");
    text(response, daily[0] ~ "," ~ daily[1] ~ "," ~ daily[2] ~ "," ~
        (gauntlet is null ? "0,0" : gauntlet.get("version", "0") ~ "," ~
            gauntlet.get("latestGauntletID", "0")));
}

private void notifications(HTTPServerRequest request, HTTPServerResponse response)
{
    auto accountIDRaw = field(request, "accountID");
    auto gjp2 = cleaned(field(request, "gjp2"));
    long accountID, mask = 65535, page = 0, total = 10;
    if (!parseDigits(accountIDRaw, accountID) || !accountID || !gjp2.length || gjp2.length != 40)
        return text(response, "-1");
    if (field(request, "mask").length && !parseDigits(field(request, "mask"), mask))
        return text(response, "-1");
    if (field(request, "page").length && !parseDigits(field(request, "page"), page))
        return text(response, "-1");
    if (field(request, "total").length && !parseDigits(field(request, "total"), total))
        return text(response, "-1");
    if (total == 0) total = 10;
    if (mask < 0 || mask > 65535 || page < 0 || total < 0 ||
        page > 9007199254740991L || total > 9007199254740991L ||
        (total && page > 9007199254740991L / total)) return text(response, "-1");
    auto account = first("SELECT gjp2 FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2) return text(response, "-1");

    auto offset = page * total;
    string where = "n.toAccountID=? AND (n.notificationMask=0 OR (n.notificationMask & ?) != 0) " ~
        "AND (COALESCE((SELECT l.accountID FROM levels l WHERE l.levelID=n.levelID),n.accountID)=? " ~
        "OR NOT EXISTS (SELECT 1 FROM mutes m WHERE m.person1=? AND " ~
        "(m.person2=n.accountID OR m.person2=(SELECT l.accountID FROM levels l WHERE l.levelID=n.levelID))))";
    auto params = [accountID.to!string, mask.to!string, accountID.to!string, accountID.to!string];
    try {
        auto counts = queryParams("SELECT COUNT(*) AS count FROM notifications n WHERE " ~ where, params);
        auto rows = queryParams("SELECT n.*,CASE WHEN n.accountID=n.toAccountID OR EXISTS(" ~
            "SELECT 1 FROM levels l WHERE l.levelID=n.levelID AND l.accountID=n.toAccountID) " ~
            "THEN 0 ELSE n.accountID END AS displayAccountID FROM notifications n WHERE " ~ where ~
            " ORDER BY n.notificationID DESC LIMIT " ~ total.to!string ~ " OFFSET " ~ offset.to!string, params);
        string[] output;
        long[] ids;
        foreach (row; rows) {
            ids ~= integer(row.get("notificationID", "0"));
            auto createdAt = integer(row.get("createdAt", "0"));
            auto age = createdAt > 0 ? relativeTime(createdAt) : row.get("age", "");
            output ~= "1:" ~ row.get("notificationID", "") ~ ":2:" ~ row.get("type", "") ~
                ":3:" ~ row.get("emoteIcon", "") ~ ":4:" ~ row.get("title", "") ~
                ":5:" ~ row.get("description", "") ~ ":6:" ~ age ~ ":7:0:8:" ~
                row.get("hasLevel", "0") ~ ":9:" ~ row.get("levelID", "0") ~
                ":10:" ~ row.get("achievement", "") ~ ":11:0:12:0:13:" ~
                row.get("hasChest", "0") ~ ":14:" ~ row.get("chestType", "0") ~
                ":15:" ~ row.get("displayAccountID", "0") ~ ":16:" ~ row.get("username", "");
        }
        if (ids.length) {
            string[] bindings = [accountID.to!string];
            foreach (id; ids) bindings ~= id.to!string;
            executeParams("UPDATE notifications SET isNew=0 WHERE toAccountID=? AND isNew=1 " ~
                "AND notificationID IN (" ~ placeholders(ids.length) ~ ")", bindings);
        }
        text(response, join(output, "|") ~ "#" ~
            (counts.length ? counts[0].get("count", "0") : "0") ~ ":" ~
            offset.to!string ~ ":" ~ total.to!string);
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void likeItem(HTTPServerRequest request, HTTPServerResponse response)
{
    long itemID, type, accountID;
    if (!parseDigits(field(request, "itemID"), itemID) ||
        !parseDigits(field(request, "type"), type) ||
        !parseDigits(field(request, "accountID"), accountID)) return text(response, "-1");
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto rawLike = field(request, "like");
    auto hasLike = "like" in request.form;
    long like = 1;
    if (hasLike && !parseDigits(rawLike, like)) return text(response, "-1");
    if (!itemID || !type || !accountID || itemID < 0 || type < 1 || type > 5 ||
        (like != 0 && like != 1) || gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT gjp2 FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2) return text(response, "-1");

    string table, column, content;
    final switch (type) {
        case 1: table = "levels"; column = "levelID"; content = "likes_levels"; break;
        case 2: table = "comments"; column = "commentID"; content = "likes_comments"; break;
        case 3: table = "acccomments"; column = "commentID"; content = "likes_acccomments"; break;
        case 4: table = "lists"; column = "listID"; content = "likes_lists"; break;
        case 5: table = "editor_sounds"; column = "soundID"; content = "likes_editor_sounds"; break;
    }
    bool successful;
    try {
        execute("BEGIN");
        if (first("SELECT 1 FROM content_increments WHERE accountID=? AND contentID=? AND contentType=?",
            accountID, itemID, content) !is null) {
            successful = true;
        } else {
            auto operation = like == 1 ? "+" : "-";
            auto changed = execute("UPDATE " ~ table ~ " SET likes=likes " ~ operation ~
                " 1 WHERE " ~ column ~ "=?", itemID);
            if (changed > 0) {
                execute("INSERT INTO content_increments(accountID,contentID,contentType) VALUES(?,?,?)",
                    accountID, itemID, content);
                successful = true;
            }
        }
        execute("COMMIT");
        if (type == 2)
            execute("UPDATE comments SET isSpam=CASE WHEN likes < -3 THEN 1 ELSE 0 END " ~
                "WHERE commentID=? AND isSpam != (likes < -3)", itemID);
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        return text(response, "-1");
    }
    text(response, successful ? "1" : "-1");
}

private void reportContent(HTTPServerRequest request, HTTPServerResponse response)
{
    auto rawAccountID = field(request, "accountID");
    auto rawGJP2 = field(request, "gjp2");
    bool hasAccountID = rawAccountID.length != 0;
    bool hasGJP2 = rawGJP2.length != 0;
    if (hasAccountID != hasGJP2) return text(response, "-1");
    long accountID = 0, targetID, type, special = 0, messageID = 0;
    bool hasSpecial = field(request, "special").length != 0;
    bool hasMessageID = field(request, "messageID").length != 0;
    if ((hasAccountID && (!strictInteger(rawAccountID, accountID) || accountID <= 0 ||
            cleaned(rawGJP2).length != 40)) ||
        !strictInteger(field(request, "targetID"), targetID) || targetID <= 0 ||
        !strictInteger(field(request, "type"), type) || type < 0 || type > 9)
        return text(response, "-1");
    if (hasSpecial && !strictInteger(field(request, "special"), special)) return text(response, "-1");
    if (hasMessageID && (type != 8 || !strictInteger(field(request, "messageID"), messageID) || messageID <= 0))
        return text(response, "-1");
    if ((type == 3 || type == 4 || type == 7) != hasSpecial ||
        ((type == 3 || type == 4 || type == 7) && special == 0)) return text(response, "-1");
    if ((type == 4 || type == 7) && special < 0) return text(response, "-1");
    auto allowed = allowedReasons(type);
    auto reasons = field(request, "reasons");
    if (!allowed.length || !reasons.length || reasons.length > allowed.length * 2 - 1 ||
        numberColon(reasons) != reasons) return text(response, "-1");
    string[] rawReasons = reasons.split(",");
    if (rawReasons.length > allowed.length) return text(response, "-1");
    int[] uniqueReasons;
    foreach (rawReason; rawReasons) {
        if (!rawReason.length) return text(response, "-1");
        long reason;
        if (!strictInteger(rawReason, reason) || reason < 0 || reason > int.max ||
            !allowed.canFind(cast(int)reason)) return text(response, "-1");
        if (!uniqueReasons.canFind(cast(int)reason)) uniqueReasons ~= cast(int)reason;
    }
    auto encodedReasons = join(uniqueReasons.map!(value => value.to!string).array, ",");
    auto gjp2 = cleaned(rawGJP2);
    try {
        execute("BEGIN");
        if (hasAccountID) {
            auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
            if (account is null || account.get("gjp2", "") != gjp2 ||
                integer(account.get("isDisabled", "0")) == 1) {
                execute("ROLLBACK");
                return text(response, "-1");
            }
        }
        if (!reportTargetExists(type, targetID, special, hasMessageID, messageID)) {
            execute("ROLLBACK");
            return text(response, "-1");
        }
        auto reportedAt = now();
        long changes;
        if (hasSpecial && hasMessageID)
            changes = execute("INSERT INTO reports(accountID,targetID,type,reasons,messageID,special,reportedAt) VALUES(?,?,?,?,?,?,?)",
                accountID, targetID, type, encodedReasons, messageID, special, reportedAt);
        else if (hasSpecial)
            changes = execute("INSERT INTO reports(accountID,targetID,type,reasons,messageID,special,reportedAt) VALUES(?,?,?,?,NULL,?,?)",
                accountID, targetID, type, encodedReasons, special, reportedAt);
        else if (hasMessageID)
            changes = execute("INSERT INTO reports(accountID,targetID,type,reasons,messageID,special,reportedAt) VALUES(?,?,?,?,?,NULL,?)",
                accountID, targetID, type, encodedReasons, messageID, reportedAt);
        else
            changes = execute("INSERT INTO reports(accountID,targetID,type,reasons,messageID,special,reportedAt) VALUES(?,?,?, ?,NULL,NULL,?)",
                accountID, targetID, type, encodedReasons, reportedAt);
        execute("COMMIT");
        text(response, changes == 1 ? "1" : "-1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private int[] allowedReasons(long type)
{
    final switch (type) {
        case 0: return [0, 1, 2, 3, 4, 5, 7];
        case 1, 2: return [0, 1, 2, 3, 6, 7];
        case 3, 4, 5, 6, 7, 8: return [0, 1, 2, 3, 7];
        case 9: return [0, 1, 2, 6];
    }
}

private bool reportTargetExists(long type, long targetID, long special, bool hasMessageID, long messageID)
{
    if (type == 0) return first("SELECT 1 FROM accounts WHERE accountID=?", targetID) !is null;
    if (type == 1) return first("SELECT 1 FROM levels WHERE levelID=?", targetID) !is null;
    if (type == 2) return first("SELECT 1 FROM lists WHERE listID=?", targetID) !is null;
    if (type == 3) {
        auto parent = special > 0
            ? first("SELECT 1 FROM levels WHERE levelID=?", special)
            : first("SELECT 1 FROM lists WHERE listID=?", -special);
        return parent !is null && first("SELECT 1 FROM comments WHERE commentID=? AND levelID=?",
            targetID, special) !is null;
    }
    if (type == 4) return first("SELECT 1 FROM acccomments WHERE commentID=? AND accountID=?",
        targetID, special) !is null;
    if (type == 5) return first("SELECT 1 FROM messages WHERE ID=?", targetID) !is null;
    if (type == 6) return first("SELECT 1 FROM friendreqs WHERE ID=?", targetID) !is null;
    if (type == 7) return first("SELECT 1 FROM editorpackcomments WHERE commentID=? AND editorpackID=?",
        targetID, special) !is null;
    if (type == 8) {
        if (first("SELECT 1 FROM threads WHERE threadID=?", targetID) is null) return false;
        return !hasMessageID || first("SELECT 1 FROM thread_messages WHERE threadID=? AND messageID=?",
            targetID, messageID) !is null;
    }
    return first("SELECT 1 FROM editor_sounds WHERE soundID=?", targetID) !is null;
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

private bool strictInteger(string input, out long value)
{
    auto raw = input.strip;
    if (!raw.length) return false;
    size_t start;
    if (raw[0] == '-') start = 1;
    if (start == raw.length) return false;
    foreach (ch; raw[start .. $]) if (ch < '0' || ch > '9') return false;
    try {
        value = raw.to!long;
        return value >= -9007199254740991L && value <= 9007199254740991L;
    } catch (Exception) {
        return false;
    }
}

private string placeholders(size_t count)
{
    string[] result;
    foreach (_; 0 .. count) result ~= "?";
    return join(result, ",");
}

private long now()
{
    import std.datetime : Clock;
    return Clock.currTime.toUnixTime;
}
