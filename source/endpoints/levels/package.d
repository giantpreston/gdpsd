module endpoints.levels;

import std.algorithm : canFind, map, sort;
import std.array : array, join;
import std.base64 : Base64;
import std.conv : to;
import std.digest.sha : sha1Of, sha256Of, toHexString;
import std.random : uniform, rndGen;
import std.file : exists, mkdirRecurse, read, remove, write;
import std.math : floor;
import std.path : buildPath;
import std.stdio : stderr;
import std.string : replace, split, strip, toLower;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : authorize, common, commonSecret, level, moderation;
import endpoints.database : Record, execute, executeParams, first, lastInsertRowid, query, queryParams;
import endpoints.forms : cleaned, field, integer, numeric;
import endpoints.responses : text;
import level_schedule : reconcileLevelSchedule;
import config : loadConfig;
import utils;
import utils : addNotification, genSolo3, genSolo4, getRelative, number, randomString, xorCipher;
import content_cleanup : cleanupLevelRelatedData, cleanupListRelatedData;
import audio_filesize : BYTES_PER_MIB, MAX_SONG_IDS, MAX_SFX_IDS, parseAudioID, parseAudioIDs, totalAudioFilesize;
import webhook : infoWebhook;

void registerEndpoints(URLRouter router)
{
    router.post("/deleteGJLevelList.php", &handle);
    router.post("/deleteGJLevelUser20.php", &handle);
    router.post("/downloadGJLevel22.php", &handle);
    router.post("/getGJChallenges.php", &handle);
    router.post("/getGJDailyLevel.php", &handle);
    router.post("/getGJGauntlets21.php", &handle);
    router.post("/getGJLevelLists.php", &handle);
    router.post("/getGJLevels21.php", &handle);
    router.post("/getGJMapPacks21.php", &handle);
    router.post("/rateGJDemon21.php", &handle);
    router.post("/rateGJStars211.php", &handle);
    router.post("/updateGJDesc20.php", &handle);
    router.post("/uploadGJLevel21.php", &handle);
    router.post("/uploadGJLevelList.php", &handle);
}

private bool parseDefaultInt(string value, out long result)
{
    if (!value.length) {
        result = 0;
        return true;
    }
    return parseIntPrefix(value, result);
}

private void logLevelUploadFailure(string stage, string reason, long accountID = 0, long levelID = 0)
{
    stderr.writeln("[level-upload] rejected stage=", stage, " reason=", reason,
        accountID > 0 ? " accountID=" ~ accountID.to!string : "",
        levelID > 0 ? " levelID=" ~ levelID.to!string : "");
    stderr.flush();
}

private void rejectLevelUpload(HTTPServerResponse response, string stage, string reason,
    long accountID = 0, long levelID = 0)
{
    logLevelUploadFailure(stage, reason, accountID, levelID);
    text(response, "-1");
}

private void logListUploadFailure(string stage, string reason, long accountID = 0, long listID = 0)
{
    stderr.writeln("[list-upload] rejected stage=", stage, " reason=", reason,
        accountID != 0 ? " accountID=" ~ accountID.to!string : "",
        listID != 0 ? " listID=" ~ listID.to!string : "");
    stderr.flush();
}

private void rejectListUpload(HTTPServerResponse response, string responseBody, string stage, string reason,
    long accountID = 0, long listID = 0)
{
    logListUploadFailure(stage, reason, accountID, listID);
    text(response, responseBody);
}

private bool validLevelIDList(string value)
{
    if (!value.length) return false;
    foreach (id; value.split(",")) if (!numeric(id)) return false;
    return true;
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    auto path = request.requestPath.toString;
    if (path == "/getGJLevels21.php") return searchLevels(request, response);
    if (path == "/getGJDailyLevel.php") return daily(request, response);
    if (path == "/getGJChallenges.php") return challenges(request, response);
    if (path == "/getGJGauntlets21.php") return gauntlets(request, response);
    if (path == "/getGJMapPacks21.php") return mapPacks(request, response);
    if (path == "/getGJLevelLists.php") return levelLists(request, response);
    if (path == "/downloadGJLevel22.php") return download(request, response);
    if (path == "/deleteGJLevelUser20.php") return deleteLevel(request, response);
    if (path == "/deleteGJLevelList.php") return deleteList(request, response);
    if (path == "/updateGJDesc20.php") return updateDescription(request, response);
    if (path == "/rateGJDemon21.php") return rateDemon(request, response);
    if (path == "/rateGJStars211.php") return rateStars(request, response);
    if (path == "/uploadGJLevel21.php") {
        try uploadLevel(request, response);
        catch (Throwable error) {
            logLevelUploadFailure("unhandled", error.msg);
            text(response, "-1");
        }
        return;
    }
    if (path == "/uploadGJLevelList.php") return uploadList(request, response);
    text(response, "-1");
}

private void searchLevels(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto accountID = integer(field(request, "accountID"));
    auto type = integer(field(request, "type"), -1);
    auto page = integer(field(request, "page"), 0);
    auto local = integer(field(request, "local"), 0);
    auto search = cleaned(field(request, "str"));
    long uncompleted, onlyCompleted, featured, original, twoPlayer, coins, epic, mythic, legendary;
    long customSong, star, noStar, demonFilter;
    if (!parseDefaultInt(field(request, "uncompleted"), uncompleted) ||
        !parseDefaultInt(field(request, "onlyCompleted"), onlyCompleted) ||
        !parseDefaultInt(field(request, "featured"), featured) ||
        !parseDefaultInt(field(request, "original"), original) ||
        !parseDefaultInt(field(request, "twoPlayer"), twoPlayer) ||
        !parseDefaultInt(field(request, "coins"), coins) ||
        !parseDefaultInt(field(request, "epic"), epic) ||
        !parseDefaultInt(field(request, "customSong"), customSong) ||
        !parseDefaultInt(field(request, "star"), star) ||
        !parseDefaultInt(field(request, "noStar"), noStar) ||
        !parseDefaultInt(field(request, "demonFilter"), demonFilter))
        return text(response, "-1");
    if (!parseDefaultInt(field(request, "legendary"), mythic) ||
        !parseDefaultInt(field(request, "mythic"), legendary)) return text(response, "-1");
    auto diff = field(request, "diff").length ? utils.numberColon(field(request, "diff")) : "";
    auto len = field(request, "len").length ? utils.numberColon(field(request, "len")) : "-";
    auto followed = field(request, "followed").length ? utils.numberColon(field(request, "followed")) : "";
    auto completedLevels = field(request, "completedLevels").length ?
        utils.numberColon(field(request, "completedLevels")) : "";
    auto rawSong = field(request, "song");
    long songNumber;
    if (rawSong.length && !parseDefaultInt(number(rawSong), songNumber)) return text(response, "-1");
    if (type < 0 || page < 0 || (local != 0 && local != 1) ||
        ((uncompleted == 1 || onlyCompleted == 1) && !completedLevels.length) ||
        (type == 12 && !followed.length) || (rawSong.length && !number(rawSong).length))
        return text(response, "-1");
    if (accountID > 0) {
        auto auth = first("SELECT gjp2, isDisabled FROM accounts WHERE accountID=?", accountID);
        if (auth is null || (*auth).get("gjp2", "") != cleaned(field(request, "gjp2")) ||
            integer((*auth).get("isDisabled", "1")) == 1) return text(response, "-1");
    }
    if (accountID && !cleaned(field(request, "gjp2")).length) return text(response, "-1");
    if (local == 1 && (type != 5 || accountID <= 0 || integer(number(search)) - 1 != accountID))
        return text(response, "-1");
    if (type == 10 && !search.canFind(",")) return text(response, "-1");
    if (type == 21 || type == 22 || type == 23 || type == 32 || type == 33 || type == 34)
        reconcileLevelSchedule(unixTime());

    string[] conditions = ["accountID IN (SELECT accountID FROM accounts WHERE isDisabled=0)"];
    string[] args;
    string[] requestedOrder;
    string order = "likes DESC";
    bool byID = false;
    auto completedIDs = completedLevels.split(",");
    auto completedColumn = type == 32 || type == 33 || type == 34 ? "dailyNumber" : "levelID";
    if (uncompleted == 1)
        conditions ~= completedColumn ~ " NOT IN (" ~ placeholders(completedIDs.length) ~ ")";
    if (onlyCompleted == 1)
        conditions ~= completedColumn ~ " IN (" ~ placeholders(completedIDs.length) ~ ")";
    if (uncompleted == 1 || onlyCompleted == 1) args ~= completedIDs;
    if (rawSong.length) {
        if (customSong == 1) {
            conditions ~= "audioTrack=0 AND (songID=? OR songID=? OR instr(','||songIDs||',',','||CAST(? AS INTEGER)||',')>0)";
            args ~= (songNumber - 1).to!string;
            args ~= songNumber.to!string;
            args ~= songNumber.to!string;
        } else {
            conditions ~= "(audioTrack=? OR songID=? OR songID=? OR instr(','||songIDs||',',','||CAST(? AS INTEGER)||',')>0)";
            args ~= (songNumber - 1).to!string;
            args ~= songNumber.to!string;
            args ~= (songNumber - 1).to!string;
            args ~= songNumber.to!string;
        }
    }
    if (twoPlayer == 1) conditions ~= "twoPlayer=1";
    if (type != 19 && type != 26) {
        if (star == 1) conditions ~= "starStars!=0";
        if (noStar == 1) conditions ~= "starStars=0";
    }
    if (original == 1) conditions ~= "originalReup=0";
    if (coins == 1) conditions ~= "starCoins=1 AND coins!=0";
    string[] epicFilters;
    if (featured == 1) epicFilters ~= "featured=1";
    if (epic == 1) epicFilters ~= "starEpic=1";
    if (legendary == 1) epicFilters ~= "starEpic=2";
    if (mythic == 1) epicFilters ~= "starEpic=3";
    if (epicFilters.length) conditions ~= "(" ~ epicFilters.join(" OR ") ~ ")";

    if (type == 0) {
        if (numeric(search)) {
            conditions ~= "levelID=?";
            args ~= search;
            byID = true;
        } else {
            conditions ~= "levelName LIKE ?";
            args ~= "%" ~ search ~ "%";
        }
    } else if (type == 1) order = "downloads DESC";
    else if (type == 2) order = "likes DESC";
    else if (type == 3) {
        conditions ~= "uploadDate > ?";
        args ~= (unixTime() - 7 * 86400).to!string;
        order = "likes DESC";
    } else if (type == 4) order = "uploadDate DESC";
    else if (type == 5) {
        if (!numeric(search)) return text(response, "-1");
        conditions ~= "accountID=?";
        args ~= (integer(search) - 1).to!string;
        byID = true;
        order = "uploadDate DESC";
    } else if (type == 6) {
        conditions ~= "featured=1";
        order = "likes DESC";
    } else if (type == 7) {
        conditions ~= "objects>9999";
        conditions ~= "starStars=0";
        order = "uploadDate DESC";
    } else if (type == 8) {
        conditions ~= "isSent=1";
        order = "lastSent DESC";
    } else if (type == 10 || type == 19 || type == 26) {
        auto ids = search.split(",");
        string[] validIDs;
        foreach (id; ids) if (numeric(id)) validIDs ~= id;
        if (validIDs.length && validIDs.length <= (type == 26 ? 100 : 50)) {
            conditions ~= "levelID IN (" ~ placeholders(validIDs.length) ~ ")";
            args ~= validIDs;
            byID = true;
            requestedOrder = validIDs;
        }
    } else if (type == 11) {
        conditions ~= "starStars<>0";
        order = "uploadDate DESC";
    } else if (type == 12) {
        auto ids = followed.split(",");
        foreach (id; ids) if (!numeric(id)) return text(response, "-1");
        conditions ~= "accountID IN (" ~ placeholders(ids.length) ~ ")";
        args ~= ids;
    } else if (type == 13) {
        if (accountID <= 0) return text(response, "-1");
        auto friends = query("SELECT person1, person2 FROM friendships WHERE person1=? OR person2=?", accountID, accountID);
        string[] friendIds;
        foreach (friend; friends)
            friendIds ~= integer(friend.get("person1", "0")) == accountID ? friend.get("person2", "") : friend.get("person1", "");
        if (!friendIds.length) conditions ~= "1=0";
        else {
            conditions ~= "accountID IN (" ~ placeholders(friendIds.length) ~ ")";
            args ~= friendIds;
        }
        order = "uploadDate DESC";
    } else if (type == 24) {
        if (accountID <= 0) return text(response, "-1");
        auto profile = first("SELECT modLevel FROM profiles WHERE accountID=?", accountID);
        if (profile is null || integer((*profile).get("modLevel", "0")) != 2) return text(response, "-1");
        conditions ~= "levelID IN (SELECT targetID FROM reports WHERE type=1)";
    } else if (type == 25) {
        auto listID = integer(number(search));
        if (!numeric(search) || listID < 1) return text(response, "-1");
        auto list = first("SELECT listID,accountID,listLevels,unlisted,featured FROM lists WHERE listID=? " ~
            "AND accountID IN (SELECT accountID FROM accounts WHERE isDisabled=0)", listID);
        if (list is null) return text(response, "-1");
        auto ownerID = integer((*list).get("accountID", "0"));
        auto unlisted = integer((*list).get("unlisted", "0"));
        if (!integer((*list).get("featured", "0")) && unlisted == 1 && accountID != ownerID) {
            auto friendship = accountID ? first("SELECT 1 FROM friendships WHERE (person1=? AND person2=?) OR (person1=? AND person2=?)",
                accountID, ownerID, ownerID, accountID) : null;
            if (friendship is null) return text(response, "-1");
        } else if (unlisted != 0 && unlisted != 1 && unlisted != 2) return text(response, "-1");
        auto listLevels = (*list).get("listLevels", "");
        if (!validLevelIDList(listLevels)) return text(response, "-1");
        auto listIDs = listLevels.split(",");
        conditions ~= "unlisted=0";
        conditions ~= "levelID IN (" ~ placeholders(listIDs.length) ~ ")";
        args ~= listIDs;
        byID = true;
        requestedOrder = listIDs;
    } else if (type == 29) {
        conditions ~= "levelLength=5";
        order = "uploadDate DESC";
    } else if (type == 21 || type == 22 || type == 23 || type == 32 || type == 33 || type == 34) {
        auto rangeType = type >= 32 ? type - 11 : type;
        string range;
        if (rangeType == 21) range = "dailyNumber>0 AND dailyNumber<=100000";
        else if (rangeType == 22) range = "dailyNumber>100000 AND dailyNumber<=200000";
        else range = "dailyNumber>200000";
        conditions ~= range;
        if (type >= 32) {
            conditions ~= "dailyNumber!=COALESCE((SELECT dailyNumber FROM levels WHERE " ~ range ~
                " AND (dailyTime=0 OR dailyTime>?) ORDER BY dailyNumber DESC LIMIT 1),-1)";
            args ~= unixTime().to!string;
        }
        order = "uploadDate DESC";
    }

    if (type == 31) {
        conditions ~= "isSent=1 AND lastSent>=?";
        args ~= (unixTime() - 7 * 86400).to!string;
    }
    if (twoPlayer == 1) conditions ~= "twoPlayer=1";
    if (original == 1) conditions ~= "originalReup=0";
    if (coins == 1) conditions ~= "starCoins=1 AND coins!=0";

    auto difficulty = diff;
    if (difficulty == "-1") conditions ~= "starDifficulty=0";
    else if (difficulty == "-3") conditions ~= "starAuto=1";
    else if (difficulty == "-2") conditions ~= "starDemon=1";
    else if (difficulty.length && difficulty != "-") {
        auto values = difficulty.split(",");
        string[] valid;
        foreach (v; values) if (v.length) {
            if (!numeric(v)) return text(response, "-1");
            valid ~= v;
        }
        if (valid.length) {
            conditions ~= "starDifficulty IN (" ~ placeholders(valid.length) ~ ") AND starAuto=0 AND starDemon=0";
            args ~= valid;
        }
    }
    if (difficulty == "-2") {
        immutable string[5] demonDiffs = ["3", "4", "0", "5", "6"];
        if (demonFilter >= 1 && demonFilter <= 5) {
            conditions ~= "starDemonDiff=?";
            args ~= demonDiffs[cast(size_t)demonFilter - 1];
        }
    }
    if (len.length && len != "-") {
        string[] values;
        foreach (value; len.split(",")) if (value.length) {
            if (!numeric(value)) return text(response, "-1");
            values ~= value;
        }
        if (values.length) {
            conditions ~= "levelLength IN (" ~ placeholders(values.length) ~ ")";
            args ~= values;
        }
    }

    if (!byID && local != 1) conditions ~= "unlisted=0";
    auto where = " WHERE " ~ conditions.join(" AND ");
    auto totalRows = queryParams("SELECT COUNT(*) AS total FROM levels" ~ where, args);
    auto total = totalRows.length ? totalRows[0].get("total", "0") : "0";
    if (type == 31) order = "levelID";
    string orderClause = order;
    string[] orderParams = args;
    if (requestedOrder.length) {
        string[] cases;
        foreach (i, id; requestedOrder) {
            cases ~= "WHEN ? THEN " ~ i.to!string;
            orderParams ~= id;
        }
        orderClause = "CASE levelID " ~ cases.join(" ") ~ " ELSE " ~ requestedOrder.length.to!string ~ " END";
    }
    auto hasServerPagination = type != 10 && type != 26 && type != 25 && type != 31;
    auto selectSql = "SELECT levelID,levelName,levelDesc,levelVersion,accountID,starDifficulty,downloads," ~
        "audioTrack,gameVersion,likes,levelLength,starDemon,starStars,featured,starAuto,originalReup,twoPlayer," ~
        "songID,songIDs,coins,starCoins,requestedStars,starEpic,starDemonDiff,objects,wt,wt2,ts,uploadDate,updateDate," ~
        "dailyNumber,unlisted FROM levels" ~ where ~ " ORDER BY " ~ orderClause;
    if (hasServerPagination) {
        orderParams ~= "10";
        orderParams ~= (page * 10).to!string;
        selectSql ~= " LIMIT ? OFFSET ?";
    }
    auto rows = queryParams(selectSql, orderParams);
    if (type == 31) {
        auto hour = (unixTime() / 3600).to!string;
        rows.sort!((a, b) {
            auto hashA = toHexString(sha256Of(hour ~ ":" ~ a.get("levelID", "0"))).idup;
            auto hashB = toHexString(sha256Of(hour ~ ":" ~ b.get("levelID", "0"))).idup;
            return hashA == hashB ? integer(a.get("levelID", "0")) < integer(b.get("levelID", "0")) : hashA < hashB;
        });
        if (page * 10 < rows.length) rows = rows[page * 10 .. (page * 10 + 10 < rows.length ? page * 10 + 10 : rows.length)];
        else rows.length = 0;
    }
    if (type == 25) {
        if (page * 10 < rows.length) rows = rows[page * 10 .. (page * 10 + 10 < rows.length ? page * 10 + 10 : rows.length)];
        else rows.length = 0;
    }
    if (page > long.max / 10) return text(response, "-1");
    auto offset = page * 10;
    if (byID && rows.length) {
        string[] friendIDs;
        if (accountID) {
            foreach (friend; query("SELECT person1,person2 FROM friendships WHERE person1=? OR person2=?", accountID, accountID))
                friendIDs ~= integer(friend.get("person1", "0")) == accountID ? friend.get("person2", "") : friend.get("person1", "");
        }
        Record[] visible;
        foreach (row; rows) {
            auto rowOwner = integer(row.get("accountID", "0"));
            auto unlisted = integer(row.get("unlisted", "0"));
            if (type == 5 && unlisted == 2) {
                if (local == 1 && rowOwner == accountID) visible ~= row;
            } else if (unlisted == 0 || unlisted == 2) visible ~= row;
            else if (unlisted == 1 && ((local == 1 && rowOwner == accountID) ||
                (type == 25 && rowOwner == accountID) || friendIDs.canFind(rowOwner.to!string))) visible ~= row;
        }
        rows = visible;
    }
    if (!rows.length) {
        auto hash = toHexString(sha1Of("xI25fpAapCQg")).idup;
        return text(response, "#0:" ~ offset.to!string ~ ":10#" ~ hash);
    }
    string[] serialized;
    string[] creatorRows;
    string[] songRows;
    string[] accountIDs;
    string[] customSongIDs;
    string hashInput;
    foreach (row; rows) {
        string[] fields;
        auto difficultyValue=integer(row.get("starDifficulty","0"));
        fields~="1:"~row.get("levelID","0");
        fields~="2:"~row.get("levelName","");
        fields~="3:"~row.get("levelDesc","");
        fields~="5:"~row.get("levelVersion","0");
        fields~="6:"~(integer(row.get("accountID","0"))+1).to!string;
        fields~="8:"~(difficultyValue>0 ? "10" : "0");
        fields~="9:"~(difficultyValue*10).to!string;
        fields~="10:"~row.get("downloads","0");
        fields~="12:"~row.get("audioTrack","0");
        fields~="13:"~row.get("gameVersion","0");
        fields~="14:"~row.get("likes","0");
        fields~="15:"~row.get("levelLength","0");
        fields~="17:"~row.get("starDemon","0");
        fields~="18:"~row.get("starStars","0");
        fields~="19:"~row.get("featured","0");
        fields~="25:"~row.get("starAuto","0");
        fields~="30:"~row.get("originalReup","0");
        fields~="31:"~row.get("twoPlayer","0");
        fields~="35:"~row.get("songID","0");
        fields~="37:"~row.get("coins","0");
        fields~="38:"~row.get("starCoins","0");
        fields~="39:"~row.get("requestedStars","0");
        fields~="42:"~row.get("starEpic","0");
        fields~="43:"~row.get("starDemonDiff","0");
        fields~="45:"~row.get("objects","0");
        fields~="46:"~row.get("wt","0");
        fields~="47:"~row.get("wt2","0");
        fields~="54:0";
        fields~="57:"~row.get("ts","0");
        fields~="62:"~row.get("uploadDate","0");
        fields~="63:"~row.get("updateDate","0");
        if(type==32||type==33||type==34)fields~="65:"~row.get("dailyNumber","0");
        serialized ~= fields.join(":");
        auto account=row.get("accountID","0");
        if(!accountIDs.canFind(account))accountIDs~=account;
        if(integer(row.get("audioTrack","0"))==0 && integer(row.get("songID","0"))>0) {
            auto song=row.get("songID","");
            if(!customSongIDs.canFind(song))customSongIDs~=song;
        }
        foreach(song;row.get("songIDs","").split(",")) {
            if(numeric(song)&&integer(song)>0&&!customSongIDs.canFind(song))customSongIDs~=song;
        }
        auto id = row.get("levelID", "0");
        if (id.length) hashInput ~= id[0] ~ id[$-1 .. $];
        hashInput ~= row.get("starStars", "0") ~ (integer(row.get("starCoins", "0")) ? "1" : "0");
    }
    if(accountIDs.length) {
        auto users=queryParams("SELECT accountID,userName FROM accounts WHERE accountID IN ("~placeholders(accountIDs.length)~")",accountIDs);
        foreach(user;users)creatorRows~=(integer(user.get("accountID","0"))+1).to!string~":"~user.get("userName","")~":"~user.get("accountID","");
    }
    if(customSongIDs.length) {
        auto songs=queryParams("SELECT * FROM songs WHERE ID IN ("~placeholders(customSongIDs.length)~")",customSongIDs);
        foreach(song;songs) {
            string[] values;
            values~="1"~song.get("ID","");
            values~="2"~song.get("name","");
            values~="3"~song.get("artistID","0");
            values~="4"~song.get("artistName","");
            values~="5"~song.get("size","0");
            values~="6"~song.get("videoID","");
            values~="10"~song.get("link","");
            values~="11"~song.get("platform","0");
            values~="16"~song.get("downloadSoundtrackOverride","");
            values~="7"~song.get("youtubeURL","");
            values~="8"~song.get("allowedForUse","1");
            songRows~=values.join("~|~");
        }
    }
    hashInput ~= "xI25fpAapCQg";
    auto hash = toHexString(sha1Of(hashInput)).idup;
    text(response, serialized.join("|") ~ "#" ~ creatorRows.join("|") ~ "#" ~ songRows.join("~:~") ~ "#" ~ total ~ ":" ~ offset.to!string ~ ":10#" ~ hash);
}

private void daily(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto weekly = field(request, "weekly") == "1";
    auto rawType = number(field(request, "type"));
    auto type = weekly ? 1 : (rawType.length ? integer(rawType, -1) : 0);
    if (type < 0 || type > 2) type = 0;
    auto timestamp = unixTime();
    reconcileLevelSchedule(timestamp);
    string range = type == 1 ? "dailyNumber>100000 AND dailyNumber<=200000" :
        (type == 2 ? "dailyNumber>200000" : "dailyNumber>0 AND dailyNumber<=100000");
    auto level = first("SELECT levelID,levelName,dailyNumber,dailyTime,starStars,accountID FROM levels WHERE " ~ range ~
        " AND (dailyTime=0 OR dailyTime>?) ORDER BY dailyNumber DESC LIMIT 1", timestamp);
    if (level is null) return text(response, "-1");
    auto dailyNumber = integer(level.get("dailyNumber", "0"));
    if (type != 2) {
        auto left = integer(level.get("dailyTime", "0")) - timestamp;
        return text(response, dailyNumber.to!string ~ "|" ~ (left > 0 ? left : 0).to!string);
    }
    string check;
    auto encodedCheck = field(request, "chk");
    if (encodedCheck.length <= 5) return text(response, "-1");
    auto payload = encodedCheck[5 .. $].replace("-", "+").replace("_", "/");
    while (payload.length % 4) payload ~= "=";
    try check = cast(string)xorCipher(Base64.decode(payload), "59182");
    catch (Exception) return text(response, "-1");
    auto cfg = loadConfig();
    auto chest = cfg.rewards.chest1;
    auto item = [1, 2, 3, 4, 5, 6][uniform(0, 6, rndGen)];
    auto reward = randomReward(chest.minOrbs, chest.maxOrbs) ~ "," ~
        randomReward(chest.minDiamonds, chest.maxDiamonds) ~ "," ~ item.to!string ~ "," ~
        randomReward(chest.minKeys, chest.maxKeys);
    auto encrypted = randomString(5) ~ ":" ~ check ~ ":" ~ dailyNumber.to!string ~ ":3:" ~ reward;
    auto encoded = Base64.encode(xorCipher(cast(ubyte[])encrypted.dup, "59182"))
        .idup.replace("+", "-").replace("/", "_");
    while (encoded.length && encoded[$ - 1] == '=') encoded = encoded[0 .. $ - 1];
    auto responsePrefix = randomString(5);
    text(response, dailyNumber.to!string ~ "|10|" ~ responsePrefix ~ encoded ~ "|" ~ genSolo4(encoded));
}

private void challenges(HTTPServerRequest request, HTTPServerResponse response)
{
    auto rawAccountID = field(request, "accountID");
    auto rawUserID = field(request, "uuid");
    auto accountID = rawAccountID.length ? integer(number(rawAccountID), -1) : 0;
    auto userID = rawUserID.length ? integer(number(rawUserID), -1) : 0;
    auto udid = cleaned(field(request, "udid"));
    auto checkValue = cleaned(field(request, "chk"));
    if (accountID < 0 || userID < 0 || allDigits(udid)) return text(response, "-1");
    if (accountID && first("SELECT accountID FROM accounts WHERE accountID=?", accountID) is null)
        return text(response, "-1");
    if (!userID && !udid.length) return text(response, "-1");
    string decodedCheck;
    if (checkValue.length > 5) {
        auto raw = checkValue[5 .. $].replace("-", "+").replace("_", "/");
        while (raw.length % 4) raw ~= "=";
        try decodedCheck = cast(string)xorCipher(Base64.decode(raw), "19847");
        catch (Exception) decodedCheck = "";
    }
    auto current = unixTime();
    immutable long epoch = 977011200;
    auto questID = ((current - epoch) / 86400) * 3;
    auto nextMidnight = current - current % 86400 + 86400;
    auto timeLeft = nextMidnight - current;
    auto quests = query("SELECT type,amount,reward,name FROM quests");
    if (quests.length < 3) return text(response, "-1");
    foreach_reverse (i; 1 .. quests.length) {
        auto j = uniform(0, i + 1, rndGen);
        auto swap = quests[i];
        quests[i] = quests[j];
        quests[j] = swap;
    }
    auto prefix = "PrStn";
    string[] components = [prefix, userID.to!string, decodedCheck, udid, accountID.to!string, timeLeft.to!string];
    foreach (i; 0 .. 3) {
        auto quest = quests[i];
        components ~= (questID + i).to!string ~ "," ~ quest.get("type", "") ~ "," ~
            quest.get("amount", "") ~ "," ~ quest.get("reward", "") ~ "," ~ quest.get("name", "");
    }
    auto encrypted = Base64.encode(xorCipher(cast(ubyte[])components.join(":").dup, "19847")).idup;
    text(response, prefix ~ encrypted ~ "|" ~ genSolo3(encrypted));
}

private void gauntlets(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto rows = query("SELECT ID,level1,level2,level3,level4,level5 FROM gauntlets WHERE level5!=0 ORDER BY ID ASC");
    string[] result;
    string hashInput;
    foreach (row; rows) {
        auto levels = row.get("level1","") ~ "," ~ row.get("level2","") ~ "," ~ row.get("level3","") ~ "," ~
            row.get("level4","") ~ "," ~ row.get("level5","");
        hashInput ~= row.get("ID", "") ~ levels;
        result ~= "1:" ~ row.get("ID", "") ~ ":3:" ~ levels;
    }
    text(response, result.join("|") ~ "#" ~ toHexString(sha1Of(hashInput ~ "xI25fpAapCQg")).idup);
}

private void mapPacks(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto rawPage = field(request, "page");
    long page = 0;
    if (rawPage.length && !parseIntPrefix(rawPage, page)) return text(response, "-1");
    if (page < 0) page = 0;
    auto rows = query("SELECT * FROM mapPacks ORDER BY packID");
    Record[] valid;
    foreach (row; rows) if (validMapPack(row)) valid ~= row;
    auto total = valid.length;
    auto offset = page * 10;
    string[] serialized;
    string hashInput;
    if (offset < total) foreach (i; offset .. (offset + 10 < total ? offset + 10 : total)) {
        auto pack = valid[i];
        auto id = pack.get("packID", "0");
        hashInput ~= id[0] ~ id[$ - 1 .. $] ~ pack.get("stars", "0") ~ pack.get("coins", "0");
        serialized ~= "1:" ~ id ~ ":2:" ~ pack.get("packName", "") ~ ":3:" ~ pack.get("levels", "") ~
            ":4:" ~ pack.get("stars", "0") ~ ":5:" ~ pack.get("coins", "0") ~
            ":6:" ~ pack.get("difficulty", "1") ~ ":7:" ~ pack.get("barColor", "") ~ ":8:" ~ pack.get("textColor", "");
    }

    text(response, serialized.join("|") ~ "#" ~ total.to!string ~ ":" ~ offset.to!string ~ ":10#" ~
        toHexString(sha1Of(hashInput ~ "xI25fpAapCQg")).idup);
}

private bool allDigits(string value)
{
    if (!value.length) return false;
    foreach (ch; value) if (ch < '0' || ch > '9') return false;
    return true;
}

private bool parseIntPrefix(string value, out long result)
{
    import std.string : strip;
    auto input = value.strip;
    if (!input.length) return false;
    size_t index;
    if (input[0] == '-' || input[0] == '+') ++index;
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

private bool validMapPack(Record pack)
{
    auto levels = pack.get("levels", "");
    if (!levels.length) return false;
    auto levelIDs = levels.split(",");
    foreach (id; levelIDs) if (!numeric(id)) return false;
    foreach (fieldName; ["barColor", "textColor"]) {
        auto color = pack.get(fieldName, "").split(",");
        if (color.length != 3) return false;
        foreach (channel; color) {
            if (!numeric(channel)) return false;
            auto value = integer(channel, -1);
            if (value < 0 || value > 255) return false;
        }
    }
    return true;
}

private string randomReward(double minimum, double maximum)
{
    auto value = floor(uniform(0.0, 1.0, rndGen) * (maximum - minimum + 1)) + minimum;
    if (value == cast(long)value) return (cast(long)value).to!string;
    return value.to!string;
}

private void levelLists(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto rawAccountID = field(request, "accountID");
    auto accountID = rawAccountID.length ? integer(number(rawAccountID), -1) : 0;
    auto gjp2 = cleaned(field(request, "gjp2"));
    long type, rawPage, star, noStar, featured, demonFilter;
    if (accountID < 0 || !parseDefaultInt(field(request, "type"), type) ||
        !parseDefaultInt(field(request, "page"), rawPage) || !parseDefaultInt(field(request, "star"), star) ||
        !parseDefaultInt(field(request, "featured"), featured) ||
        !parseDefaultInt(field(request, "demonFilter"), demonFilter))
        return text(response, "-1");
    parseDefaultInt(field(request, "noStar"), noStar);
    auto page = rawPage < 0 ? 0 : rawPage;
    if (page > long.max / 10) return text(response, "-1");
    auto offset = page * 10;
    auto rawStr = field(request, "str");
    auto search = rawStr.length ? cleaned(rawStr) : "";
    auto diff = rawStr.length ? "" : "";
    auto rawDiff = field(request, "diff");
    diff = rawDiff.length ? utils.numberColon(rawDiff) : "-";
    if (accountID) {
        auto auth = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
        if (auth is null || integer(auth.get("isDisabled", "1")) == 1 ||
            !gjp2.length || auth.get("gjp2", "") != gjp2) return text(response, "-1");
    }
    auto isIdSearch = type == 0 && numeric(search);
    string[] conditions, args;
    string order = "likes DESC";
    if (noStar == 1) conditions ~= "starStars=0";
    if (star != 0 || featured == 1) conditions ~= "starStars!=0";
    if (diff == "-1") conditions ~= "starDifficulty=-1";
    else if (diff == "-3") conditions ~= "starDifficulty=0";
    else if (diff == "-2") {
        conditions ~= "starDemon=1";
        if (demonFilter) {
            conditions ~= "starDifficulty=?";
            args ~= (5 + demonFilter).to!string;
        }
    } else if (diff.length && diff != "-") {
        auto values = diff.split(",");
        string[] valid;
        foreach (value; values) if (value.length) {
            if (!numeric(value)) return text(response, "-1");
            valid ~= value;
        }
        if (valid.length) {
            conditions ~= "starDifficulty IN (" ~ placeholders(valid.length) ~ ")";
            args ~= valid;
        }
    }
    if (type == 0) {
        if (search.length) {
            if (numeric(search)) {
                conditions.length = 0;
                args.length = 0;
                conditions ~= "listID=?";
                args ~= search;
            } else {
                conditions ~= "listName LIKE ?";
                args ~= "%" ~ search ~ "%";
            }
        }
    } else if (type == 1) order = "downloads DESC";
    else if (type == 2) order = "likes DESC";
    else if (type == 3) {
        conditions ~= "uploadDate>?";
        args ~= (unixTime() - 604800).to!string;
        order = "downloads DESC";
    } else if (type == 4) order = "uploadDate DESC";
    else if (type == 5) {
        if (!numeric(search)) return text(response, "-1");
        conditions ~= "accountID=?";
        args ~= search;
    } else if (type == 6) {
        conditions ~= "featured!=0";
        order = "downloads DESC";
    } else if (type == 11) {
        conditions ~= "starStars!=0";
        order = "downloads DESC";
    } else if (type == 12) {
        auto followed = utils.numberColon(field(request, "followed"));
        if (!followed.length) return text(response, "-1");
        auto ids = followed.split(",");
        foreach (id; ids) if (!numeric(id)) return text(response, "-1");
        conditions ~= "accountID IN (" ~ placeholders(ids.length) ~ ")";
        args ~= ids;
    } else if (type == 13) {
        auto friendships = query("SELECT person1,person2 FROM friendships WHERE person1=? OR person2=?", accountID, accountID);
        string[] friendIDs;
        foreach (friend; friendships)
            friendIDs ~= integer(friend.get("person1", "0")) == accountID ?
                friend.get("person2", "") : friend.get("person1", "");
        if (!friendIDs.length) return text(response, "-1");
        conditions ~= "accountID IN (" ~ placeholders(friendIDs.length) ~ ")";
        args ~= friendIDs;
        order = "likes DESC";
    } else if (type == 7 || type == 27) order = "likes DESC";
    conditions ~= "accountID IN (SELECT accountID FROM accounts WHERE isDisabled=0)";
    if (!isIdSearch) {
        if (type == 5 && accountID && integer(number(search)) == accountID) {
            conditions ~= "(unlisted IN (0,2) OR (unlisted=1 AND accountID=?))";
            args ~= accountID.to!string;
        } else conditions ~= "(unlisted=0 OR featured=1)";
    }
    auto where = " WHERE " ~ conditions.join(" AND ");
    auto countRows = queryParams("SELECT COUNT(*) AS count FROM lists" ~ where, args);
    auto total = countRows.length ? integer(countRows[0].get("count", "0")) : 0;
    auto rows = queryParams("SELECT * FROM lists" ~ where ~ " ORDER BY " ~ order ~ " LIMIT 10 OFFSET " ~ offset.to!string, args);
    string[] friendIDs;
    if (accountID) {
        foreach (friend; query("SELECT person1,person2 FROM friendships WHERE person1=? OR person2=?", accountID, accountID))
            friendIDs ~= integer(friend.get("person1", "0")) == accountID ?
                friend.get("person2", "") : friend.get("person1", "");
    }
    Record[] visible;
    foreach (row; rows) {
        auto owner = row.get("accountID", "0");
        auto unlisted = integer(row.get("unlisted", "0"));
        if (accountID) {
            if (integer(row.get("featured", "0")) || unlisted == 0 || unlisted == 2 ||
                (unlisted == 1 && (owner == accountID.to!string || friendIDs.canFind(owner)))) visible ~= row;
        } else if (integer(row.get("featured", "0")) || unlisted == 0 || unlisted == 2) visible ~= row;
    }
    if (!visible.length) return text(response, "-1");
    string[] ownerIDs;
    foreach (row; visible) if (!ownerIDs.canFind(row.get("accountID", ""))) ownerIDs ~= row.get("accountID", "");
    auto profiles = queryParams("SELECT accountID,userName FROM profiles WHERE accountID IN (" ~ placeholders(ownerIDs.length) ~ ")", ownerIDs);
    string[] userValues, listValues, hashValues;
    foreach (person; profiles)
        userValues ~= "1:" ~ person.get("userName", "") ~ ":2:" ~
            (integer(person.get("accountID", "0")) + 1).to!string ~ ":16:" ~ person.get("accountID", "");
    foreach (row; visible) {
        auto rawLevels = row.get("listLevels", "");
        string publicLevels;
        if (validLevelIDList(rawLevels)) {
            auto ids = rawLevels.split(",");
            auto publicRows = queryParams("SELECT levelID FROM levels WHERE unlisted=0 AND levelID IN (" ~ placeholders(ids.length) ~ ")", ids);
            string[] publicIDs;
            foreach (level; publicRows) publicIDs ~= level.get("levelID", "");
            string[] selected;
            foreach (id; ids) if (publicIDs.canFind(id)) selected ~= id;
            publicLevels = selected.join(",");
        }
        auto owner = row.get("accountID", "0");
        auto ownerName = "";
        foreach (person; profiles) if (person.get("accountID", "") == owner) ownerName = person.get("userName", "");
        listValues ~= "1:" ~ row.get("listID", "") ~ ":2:" ~ row.get("listName", "") ~
            ":3:" ~ row.get("listDesc", "") ~ ":5:" ~ row.get("listVersion", "0") ~
            ":49:" ~ owner ~ ":50:" ~ ownerName ~ ":10:" ~ row.get("downloads", "0") ~
            ":7:" ~ row.get("starDifficulty", "0") ~ ":14:" ~ row.get("likes", "0") ~
            ":19:" ~ row.get("featured", "0") ~ ":51:" ~ publicLevels ~
            ":55:" ~ row.get("starStars", "0") ~ ":56:" ~ row.get("countForReward", "0") ~
            ":28:" ~ row.get("uploadDate", "0") ~ ":29:" ~ row.get("updateDate", "0");
        auto id = row.get("listID", "0");
        hashValues ~= id[0] ~ id[$ - 1 .. $] ~ row.get("starStars", "0") ~ row.get("countForReward", "0");
    }
    if (type == 0 && numeric(search) && visible.length == 1 && accountID) {
        execute("BEGIN");
        if (first("SELECT 1 FROM content_increments WHERE accountID=? AND contentID=? AND contentType=?",
            accountID, integer(number(search)), "list") is null &&
            execute("UPDATE lists SET downloads=downloads+1 WHERE listID=?", integer(number(search))))
            execute("INSERT INTO content_increments(accountID,contentID,contentType) VALUES(?,?,?)",
                accountID, integer(number(search)), "list");
        execute("COMMIT");
    }
    auto hash = toHexString(sha1Of(hashValues.join("") ~ "xI25fpAapCQg")).idup;
    text(response, listValues.join("|") ~ "#" ~ userValues.join("|") ~ "#" ~
        total.to!string ~ ":" ~ offset.to!string ~ ":10#" ~ hash);
}

private void download(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto id = integer(cleaned(field(request, "levelID")), 0);
    auto accountID = integer(number(field(request, "accountID")), 0);
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto increment = integer(number(field(request, "inc")), 0);
    auto hasDailyID = ("dailyID" in request.form) !is null;
    if (!id || (accountID && !gjp2.length) || (gjp2.length && gjp2.length != 40))
        return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (accountID && gjp2.length && account is null) return text(response, "-1");
    if (accountID && gjp2.length && account.get("gjp2", "") != gjp2) return text(response, "-1");

    auto timestamp = unixTime();
    Record* level;
    if (id == -1 || id == -2 || id == -3) {
        reconcileLevelSchedule(timestamp);
        string range = id == -1 ? "dailyNumber!=0 AND dailyNumber<100001" :
            (id == -2 ? "dailyNumber>100000 AND dailyNumber<200001" : "dailyNumber>200000");
        level = first("SELECT * FROM levels WHERE " ~ range ~
            " AND (dailyTime=0 OR dailyTime>?) ORDER BY dailyNumber DESC LIMIT 1", timestamp);
    } else level = first("SELECT * FROM levels WHERE levelID=?", id);
    if (level is null) return text(response, "-1");
    auto ownerID = integer(level.get("accountID", "0"));
    auto ownerAccount = first("SELECT isDisabled,userName FROM accounts WHERE accountID=?", ownerID);
    if (ownerAccount is null || integer(ownerAccount.get("isDisabled", "1")) == 1) return text(response, "-1");
    if (integer(level.get("unlisted", "0")) == 1) {
        if (!accountID) return text(response, "-1");
        auto friendship = first("SELECT ID FROM friendships WHERE (person1=? AND person2=?) OR (person2=? AND person1=?)",
            accountID, ownerID, accountID, ownerID);
        if (friendship is null && accountID != ownerID) return text(response, "-1");
    }

    auto filename = buildPath("levels", level.get("levelID", "") ~ ".gdcs");
    if (!exists(filename)) return text(response, "-1");
    ubyte[] raw;
    try raw = cast(ubyte[])read(filename);
    catch (Exception) return text(response, "-1");
    auto levelString = Base64.encode(raw).idup.replace("+", "-").replace("/", "_");
    bool incremented;
    if (gjp2.length && accountID && account.get("gjp2", "") == gjp2 && increment == 1) {
        try {
            execute("BEGIN");
            if (first("SELECT 1 FROM content_increments WHERE accountID=? AND contentID=? AND contentType=?",
                accountID, integer(level.get("levelID", "0")), "level") is null &&
                execute("UPDATE levels SET downloads=downloads+1 WHERE levelID=?", integer(level.get("levelID", "0")))) {
                execute("INSERT INTO content_increments(accountID,contentID,contentType) VALUES(?,?,?)",
                    accountID, integer(level.get("levelID", "0")), "level");
                incremented = true;
            }
            execute("COMMIT");
        } catch (Throwable) {
            try execute("ROLLBACK"); catch (Throwable) {}
        }
    }
    auto downloads = integer(level.get("downloads", "0"));
    if (incremented) ++downloads;
    foreach (milestone; [50_000L, 100_000L, 500_000L, 1_000_000L]) {
        if (incremented && integer(level.get("downloads", "0")) < milestone && downloads >= milestone)
            addNotification(cast(int)ownerID, 11, milestone.to!string ~ " Downloads!",
                "Your level <cg>" ~ level.get("levelName", "") ~ "</c> reached <cy>" ~ milestone.to!string ~
                "</c> downloads!", cast(int)integer(level.get("levelID", "0")), cast(int)ownerID,
                ownerAccount.get("userName", ""), 8);
    }

    auto dailyNumber = integer(level.get("dailyNumber", "0"));
    auto featureID = (id == -1 || id == -2 || id == -3 || hasDailyID) ? dailyNumber : 0;
    auto storedPassword = level.get("password", "");
    auto password = (storedPassword.length == 0 || storedPassword == "1") ? "1" : storedPassword;
    auto hash2Input = (ownerID + 1).to!string ~ "," ~ level.get("starStars", "0") ~ "," ~
        level.get("starDemon", "0") ~ "," ~ level.get("levelID", "0") ~ "," ~
        level.get("starCoins", "0") ~ "," ~ level.get("featured", "0") ~ "," ~ password ~ "," ~ featureID.to!string;
    auto hash2 = toHexString(sha1Of(hash2Input ~ "xI25fpAapCQg")).idup.toLower;
    auto owner = first("SELECT userName FROM profiles WHERE accountID=?", ownerID);
    if ((id == -1 || id == -2 || id == -3 || hasDailyID) && owner is null) return text(response, "-1");
    auto passwordXor = (storedPassword.length == 0 || storedPassword == "1") ? "Aw==" :
        Base64.encode(xorCipher(cast(ubyte[])storedPassword.dup, "26364")).idup;
    string[] fields = [
        "1:" ~ level.get("levelID", ""), "2:" ~ level.get("levelName", ""),
        "3:" ~ level.get("levelDesc", ""), "4:" ~ levelString,
        "5:" ~ level.get("levelVersion", "0"), "6:" ~ (ownerID + 1).to!string,
        "8:10", "9:" ~ (integer(level.get("starDifficulty", "0")) ? integer(level.get("starDifficulty", "0")) * 10 : 0).to!string,
        "10:" ~ downloads.to!string, "12:" ~ level.get("audioTrack", "0"),
        "13:" ~ level.get("gameVersion", "22"), "14:" ~ level.get("likes", "0"),
        "15:" ~ level.get("levelLength", "0"), "16:" ~ level.get("dislikes", "0"),
        "17:" ~ level.get("starDemon", "0"), "18:" ~ level.get("starStars", "0"),
        "19:" ~ level.get("featured", "0"), "25:" ~ level.get("starAuto", "0"),
        "27:" ~ passwordXor, "28:" ~ getRelative(integer(level.get("uploadDate", "0"))),
        "29:" ~ getRelative(integer(level.get("updateDate", "0"))), "30:" ~ level.get("originalReup", "0"),
        "31:" ~ level.get("twoPlayer", "0"), "35:" ~ level.get("songID", "0"),
        "36:" ~ level.get("extraString", ""), "37:" ~ level.get("coins", "0"),
        "38:" ~ level.get("starCoins", "0"), "39:" ~ level.get("requestedStars", "0"),
        "40:" ~ level.get("isLDM", "0")
    ];
    if (id == -1 || id == -2 || id == -3 || hasDailyID) fields ~= "41:" ~ (dailyNumber ? dailyNumber.to!string : "");
    fields ~= ["42:" ~ level.get("starEpic", "0"), "43:" ~ level.get("starDemonDiff", "0"),
        "44:" ~ level.get("inGauntlet", "0"), "45:" ~ level.get("objects", "0"),
        "46:" ~ level.get("wt", "0"), "47:" ~ level.get("wt2", "0"), "48:",
        "52:" ~ level.get("songIDs", ""), "53:" ~ level.get("sfxIDs", ""), "54:0",
        "57:" ~ level.get("ts", "0"), "62:" ~ level.get("uploadDate", "0"),
        "63:" ~ level.get("updateDate", "0")];
    auto output = fields.join(":") ~ "#" ~ levelDownloadHash(levelString) ~ "#" ~ hash2;
    if (id == -1 || id == -2 || id == -3 || hasDailyID)
        output ~= "#" ~ (ownerID + 1).to!string ~ ":" ~ owner.get("userName", "") ~ ":" ~ ownerID.to!string;
    if (output.length > 50 * 1024 * 1024) return text(response, "-4");
    text(response, output);
}

private string levelDownloadHash(string levelString)
{
    string hashInput;
    if (levelString.length < 41) {
        hashInput = levelString ~ "xI25fpAapCQg";
    } else {
        auto sampleInterval = levelString.length / 40;
        char[52] sampled;
        foreach (i; 0 .. 40) sampled[i] = levelString[i * sampleInterval];
        foreach (i, ch; "xI25fpAapCQg") sampled[40 + i] = ch;
        hashInput = cast(string)sampled[];
    }
    return toHexString(sha1Of(hashInput)).idup.toLower;
}

private void deleteLevel(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!level(request, response)) return;
    auto accountID = integer(number(field(request, "accountID")));
    auto id = integer(number(field(request, "levelID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!accountID || !gjp2.length || !id || gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto profile = first("SELECT * FROM profiles WHERE accountID=?", accountID);
    auto levelRow = first("SELECT * FROM levels WHERE levelID=?", id);
    if (account is null || levelRow is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "1")) == 1) return text(response, "-1");
    auto modLevel = profile is null ? 0 : integer(profile.get("modLevel", "0"));
    if ((integer(levelRow.get("starStars", "0")) > 0 || integer(levelRow.get("downloads", "0")) >= 1000) &&
        modLevel != 2) return text(response, "-1");
    if (integer(levelRow.get("accountID", "0")) != accountID && modLevel != 2) return text(response, "-1");
    auto filename = buildPath("levels", id.to!string ~ ".gdcs");
    try {
        if (!exists("levels")) mkdirRecurse("levels");
        ubyte[] previous;
        if (exists(filename)) previous = cast(ubyte[])read(filename);
        if (exists(filename)) remove(filename);
        execute("BEGIN");
        auto current = first("SELECT accountID,starStars,featured,starEpic FROM levels WHERE levelID=?", id);
        if (current is null) {
            execute("ROLLBACK");
            return text(response, "-1");
        }
        if (integer(current.get("starStars", "0")) > 0 && modLevel != 2) {
            execute("ROLLBACK");
            if (previous.length) write(filename, previous);
            return text(response, "-1");
        }
        auto deleted = execute("DELETE FROM levels WHERE levelID=?", id);
        if (deleted) cleanupLevelRelatedData(id, integer(current.get("accountID", "0")),
            cast(int)integer(current.get("starStars", "0")), cast(int)integer(current.get("featured", "0")),
            cast(int)integer(current.get("starEpic", "0")));
        execute("COMMIT");
        return text(response, deleted ? "1" : "-1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private void deleteList(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!authorize(request, response, commonSecret, "-100")) return;
    auto accountID = integer(number(field(request, "accountID")));
    auto id = integer(number(field(request, "listID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!accountID || !gjp2.length || !id || !field(request, "udid").length ||
        !field(request, "uuid").length || gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto profile = first("SELECT modLevel FROM profiles WHERE accountID=?", accountID);
    auto list = first("SELECT * FROM lists WHERE listID=?", id);
    if (account is null || list is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "1")) == 1) return text(response, "-1");
    auto modLevel = profile is null ? 0 : integer(profile.get("modLevel", "0"));
    if ((integer(list.get("starStars", "0")) > 0 || integer(list.get("downloads", "0")) >= 1000) && modLevel != 2)
        return text(response, "-1");
    if (modLevel != 2 && integer(list.get("accountID", "0")) != accountID) return text(response, "-1");
    try {
        execute("BEGIN");
        auto deleted = execute("DELETE FROM lists WHERE listID=?", id);
        if (deleted) cleanupListRelatedData(id);
        execute("COMMIT");
        text(response, deleted ? "1" : "-1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private void updateDescription(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto accountID = integer(number(field(request, "accountID")));
    auto id = integer(number(field(request, "levelID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto desc = cleaned(field(request, "levelDesc"));
    if (!accountID || !gjp2.length || !id || gjp2.length != 40 ||
        (desc.length && !isURLBase64(desc)) || desc.length > 240) return text(response, "-1");
    auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
    auto levelRow = first("SELECT accountID FROM levels WHERE levelID=?", id);
    if (account is null || levelRow is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "1")) == 1 ||
        integer(levelRow.get("accountID", "0")) != accountID) return text(response, "-1");
    text(response, execute("UPDATE levels SET levelDesc=COALESCE(?, '') WHERE levelID=?", desc, id) ? "1" : "-1");
}

private void rateDemon(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!moderation(request, response)) return;
    auto accountID = integer(number(field(request, "accountID")));
    auto levelID = integer(number(field(request, "levelID")));
    auto rating = integer(number(field(request, "rating")), -1);
    auto rawMode = field(request, "mode");
    auto mode = rawMode.length ? integer(number(rawMode), -1) : 0;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!accountID || !gjp2.length || !levelID || rating < 1 || rating > 5 ||
        (mode != 0 && mode != 1) || gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
    auto levelRow = first("SELECT starDemon FROM levels WHERE levelID=?", levelID);
    if (account is null || levelRow is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "1")) == 1) return text(response, "-1");
    if (integer(levelRow.get("starDemon", "0")) != 1) return text(response, "-1");
    if (mode == 1) {
        auto profile = first("SELECT modLevel FROM profiles WHERE accountID=?", accountID);
        if (profile is null || integer(profile.get("modLevel", "0")) < 1) return text(response, "-2");
    }
    immutable int[5] ratingMap = [3, 4, 0, 5, 6];
    try {
        execute("BEGIN");
        if (first("SELECT 1 FROM content_increments WHERE accountID=? AND contentID=? AND contentType=?",
            accountID, levelID, "demon_rating") !is null) {
            execute("COMMIT");
            return text(response, "1");
        }
        if (first("SELECT 1 FROM level_demon_ratings WHERE levelID=? AND accountID=?", levelID, accountID) !is null) {
            execute("INSERT OR IGNORE INTO content_increments(accountID,contentID,contentType) VALUES(?,?,?)",
                accountID, levelID, "demon_rating");
            execute("COMMIT");
            return text(response, "1");
        }
        auto inserted = execute("INSERT INTO level_demon_ratings(levelID,accountID,demonDiff,mode) VALUES(?,?,?,?) " ~
            "ON CONFLICT(levelID,accountID) DO NOTHING", levelID, accountID, ratingMap[rating - 1], mode);
        if (!inserted) {
            execute("ROLLBACK");
            return text(response, "-1");
        }
        execute("INSERT INTO content_increments(accountID,contentID,contentType) VALUES(?,?,?)",
            accountID, levelID, "demon_rating");
        execute("COMMIT");
        text(response, "1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private void rateStars(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto levelID = integer(number(field(request, "levelID")));
    auto stars = integer(number(field(request, "stars")));
    auto accountID = integer(number(field(request, "accountID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!levelID || !stars || !accountID || !gjp2.length ||
        gjp2.length != 40 || stars < 1 || stars > 10) return text(response, "-1");
    auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
    auto levelRow = first("SELECT starStars FROM levels WHERE levelID=?", levelID);
    if (account is null || levelRow is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "1")) == 1) return text(response, "-1");
    if (integer(levelRow.get("starStars", "0")) > 0) return text(response, "-1");
    try {
        execute("BEGIN");
        execute("INSERT INTO level_ratings(levelID,accountID,stars) VALUES(?,?,?) " ~
            "ON CONFLICT(levelID,accountID) DO NOTHING", levelID, accountID, stars);
        auto ratings = query("SELECT stars FROM level_ratings WHERE levelID=?", levelID);
        long sum;
        int minRate = 11, maxRate;
        long filteredSum, filteredCount;
        foreach (ratingRow; ratings) {
            auto value = integer(ratingRow.get("stars", "0"));
            sum += value;
            if (value > 1 && value < 10) {
                filteredSum += value;
                ++filteredCount;
                if (value < minRate) minRate = cast(int)value;
                if (value > maxRate) maxRate = cast(int)value;
            }
        }
        auto average = ratings.length ? cast(int)((sum + ratings.length / 2) / ratings.length) : 0;
        auto difficulty = average <= 2 ? 1 : average == 3 ? 2 : average <= 5 ? 3 : average <= 7 ? 4 : 5;
        auto trimmedAverage = filteredCount ? cast(int)((filteredSum + filteredCount / 2) / filteredCount) : 0;
        if (!filteredCount) minRate = 0;
        execute("UPDATE levels SET userRates=?,avgUserRate=?,noMinMaxAvgUserRate=?,noMinMaxMinUserRate=?," ~
            "noMinMaxMaxUserRate=?,starDifficulty=? WHERE levelID=?",
            ratings.length, average, trimmedAverage, minRate, maxRate, difficulty, levelID);
        execute("COMMIT");
        text(response, "1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private void uploadLevel(HTTPServerRequest request, HTTPServerResponse response)
{
    stderr.writeln("[level-upload] received");
    stderr.flush();
    if (!common(request, response)) {
        logLevelUploadFailure("authentication", "invalid common secret");
        return;
    }
    long gameVersion, accountID, levelID, levelVersion, levelLength, audioTrack, autoLevel,
        original, twoPlayer, objects, coins, requestedStars, unlisted, ldm, notify, wt, wt2, ts;
    if (!parseIntPrefix(field(request, "gameVersion"), gameVersion))
        return rejectLevelUpload(response, "fields", "invalid gameVersion");
    if (!parseIntPrefix(field(request, "accountID"), accountID))
        return rejectLevelUpload(response, "fields", "invalid accountID");
    if (!parseIntPrefix(field(request, "levelID"), levelID))
        return rejectLevelUpload(response, "fields", "invalid levelID", accountID);
    if (!parseIntPrefix(field(request, "levelVersion"), levelVersion))
        return rejectLevelUpload(response, "fields", "invalid levelVersion", accountID, levelID);
    if (!parseIntPrefix(field(request, "levelLength"), levelLength))
        return rejectLevelUpload(response, "fields", "invalid levelLength", accountID, levelID);
    if (!parseIntPrefix(field(request, "audioTrack"), audioTrack))
        return rejectLevelUpload(response, "fields", "invalid audioTrack", accountID, levelID);
    if (!parseIntPrefix(field(request, "auto"), autoLevel))
        return rejectLevelUpload(response, "fields", "invalid auto", accountID, levelID);
    if (!parseIntPrefix(field(request, "original"), original))
        return rejectLevelUpload(response, "fields", "invalid original", accountID, levelID);
    if (!parseIntPrefix(field(request, "twoPlayer"), twoPlayer))
        return rejectLevelUpload(response, "fields", "invalid twoPlayer", accountID, levelID);
    if (!parseIntPrefix(field(request, "objects"), objects))
        return rejectLevelUpload(response, "fields", "invalid objects", accountID, levelID);
    if (!parseIntPrefix(field(request, "coins"), coins))
        return rejectLevelUpload(response, "fields", "invalid coins", accountID, levelID);
    if (!parseIntPrefix(field(request, "requestedStars"), requestedStars))
        return rejectLevelUpload(response, "fields", "invalid requestedStars", accountID, levelID);
    if (!parseIntPrefix(field(request, "unlisted"), unlisted))
        return rejectLevelUpload(response, "fields", "invalid unlisted", accountID, levelID);
    if (!parseIntPrefix(field(request, "ldm"), ldm))
        return rejectLevelUpload(response, "fields", "invalid ldm", accountID, levelID);
    if (!parseDefaultInt(field(request, "notify"), notify))
        return rejectLevelUpload(response, "fields", "invalid notify", accountID, levelID);
    if (!parseDefaultInt(field(request, "wt"), wt))
        return rejectLevelUpload(response, "fields", "invalid wt", accountID, levelID);
    if (!parseDefaultInt(field(request, "wt2"), wt2))
        return rejectLevelUpload(response, "fields", "invalid wt2", accountID, levelID);
    if (!parseDefaultInt(field(request, "ts"), ts))
        return rejectLevelUpload(response, "fields", "invalid ts", accountID, levelID);
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto name = utils.charclean(field(request, "levelName"));
    auto description = field(request, "levelDesc").strip;
    auto levelString = field(request, "levelString").strip;
    auto seed = field(request, "seed2").strip;
    auto rawPassword = field(request, "password");
    if (gameVersion == 22 && rawPassword == "0") rawPassword = "1";
    long passwordValue;
    if (rawPassword.length && !parseIntPrefix(rawPassword, passwordValue))
        return rejectLevelUpload(response, "password", "password is not an integer", accountID, levelID);
    if (!rawPassword.length) passwordValue = 1;
    auto normalizedPassword = number(passwordValue.to!string);
    if (!normalizedPassword.length) normalizedPassword = "1";
    if (rawPassword.length && rawPassword != "1" && rawPassword != "0" &&
        (rawPassword[0] != '1' || (rawPassword.length != 5 && rawPassword.length != 7)))
        return rejectLevelUpload(response, "password", "password format is not supported", accountID, levelID);
    auto rawSongs = field(request, "songIDs").strip;
    auto rawSfx = field(request, "sfxIDs").strip;
    auto songIDs = utils.numberColon(rawSongs);
    auto sfxIDs = utils.numberColon(rawSfx);
    auto parsedSongs = parseAudioIDs(rawSongs);
    auto parsedSfx = parseAudioIDs(rawSfx);
    auto songID = parseAudioID(field(request, "songID"));
    wt = integer(number(wt.to!string));
    wt2 = integer(number(wt2.to!string));
    ts = integer(number(ts.to!string));
    if (gameVersion > 22) return rejectLevelUpload(response, "validation", "gameVersion is newer than supported", accountID, levelID);
    if (!accountID) return rejectLevelUpload(response, "validation", "accountID must be positive", accountID, levelID);
    if (levelID == long.min) return rejectLevelUpload(response, "validation", "levelID is outside the supported range", accountID, levelID);
    if (levelLength < 0 || levelLength > 5) return rejectLevelUpload(response, "validation", "levelLength must be between 0 and 5", accountID, levelID);
    if (autoLevel < 0 || autoLevel > 1) return rejectLevelUpload(response, "validation", "auto must be 0 or 1", accountID, levelID);
    if (twoPlayer < 0 || twoPlayer > 1) return rejectLevelUpload(response, "validation", "twoPlayer must be 0 or 1", accountID, levelID);
    if (objects < 0) return rejectLevelUpload(response, "validation", "objects cannot be negative", accountID, levelID);
    if (coins < 0 || coins > 3) return rejectLevelUpload(response, "validation", "coins must be between 0 and 3", accountID, levelID);
    if (requestedStars < 0 || requestedStars > 10) return rejectLevelUpload(response, "validation", "requestedStars must be between 0 and 10", accountID, levelID);
    if (unlisted < 0 || unlisted > 2) return rejectLevelUpload(response, "validation", "unlisted must be between 0 and 2", accountID, levelID);
    if (ldm < 0 || ldm > 1) return rejectLevelUpload(response, "validation", "ldm must be 0 or 1", accountID, levelID);
    if (notify < 0 || notify > 3) return rejectLevelUpload(response, "validation", "notify must be between 0 and 3", accountID, levelID);
    if (wt < 0 || wt2 < 0) return rejectLevelUpload(response, "validation", "weight values cannot be negative", accountID, levelID);
    if (gjp2.length != 40) return rejectLevelUpload(response, "authentication", "credential hash must contain 40 characters", accountID, levelID);
    if (!name.length || name.length > 20) return rejectLevelUpload(response, "validation", "level name is empty or longer than 20 characters", accountID, levelID);
    if (description.length && !isURLBase64(description)) return rejectLevelUpload(response, "validation", "description is not URL-safe base64", accountID, levelID);
    if (!levelString.length) return rejectLevelUpload(response, "validation", "levelString is empty", accountID, levelID);
    if (!seed.length) return rejectLevelUpload(response, "validation", "seed2 is empty", accountID, levelID);
    if (songID < 0) return rejectLevelUpload(response, "audio", "songID is invalid", accountID, levelID);
    if (rawSongs.length && parsedSongs is null)
        return rejectLevelUpload(response, "audio", "songIDs must be comma-separated non-negative integers", accountID, levelID);
    if (rawSfx.length && parsedSfx is null)
        return rejectLevelUpload(response, "audio", "sfxIDs must be comma-separated non-negative integers", accountID, levelID);
    if (notify && unlisted != 0) return rejectLevelUpload(response, "validation", "notifications are not allowed for unlisted levels", accountID, levelID);
    if (!isURLBase64(levelString)) return rejectLevelUpload(response, "validation", "levelString is not URL-safe base64", accountID, levelID);
    long[] songAudioIDs;
    if (songID) songAudioIDs ~= songID;
    foreach (id; parsedSongs) if (id) songAudioIDs ~= id;
    if (songAudioIDs.length > MAX_SONG_IDS)
        return rejectLevelUpload(response, "audio", "too many song IDs", accountID, levelID);
    if (parsedSfx.length > MAX_SFX_IDS)
        return rejectLevelUpload(response, "audio", "too many SFX IDs", accountID, levelID);
    long audioFilesize;
    try audioFilesize = totalAudioFilesize(songAudioIDs, parsedSfx);
    catch (Throwable error) return rejectLevelUpload(response, "audio", "could not read song/SFX sizes: " ~ error.msg, accountID, levelID);
    if (audioFilesize > loadConfig().maxAudioFilesize * BYTES_PER_MIB)
        return rejectLevelUpload(response, "audio", "combined song/SFX size exceeds MAX_AUDIO_FILESIZE", accountID, levelID);
    if (seed != generateUploadSeed(levelString))
        return rejectLevelUpload(response, "seed", "seed2 does not match levelString", accountID, levelID);
    ubyte[] decoded;
    if (!decodeBase64Url(levelString, decoded))
        return rejectLevelUpload(response, "decode", "levelString could not be decoded", accountID, levelID);
    if (!validGzip(decoded))
        return rejectLevelUpload(response, "decode", "decoded levelString is not valid gzip data", accountID, levelID);

    Record* account;
    try account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    catch (Throwable error) return rejectLevelUpload(response, "database", "account lookup failed: " ~ error.msg, accountID, levelID);
    if (account is null) return rejectLevelUpload(response, "account", "account does not exist", accountID, levelID);
    if (account.get("gjp2", "") != gjp2) return rejectLevelUpload(response, "account", "credential hash did not match", accountID, levelID);
    if (integer(account.get("isDisabled", "1")) == 1) return rejectLevelUpload(response, "account", "account is disabled", accountID, levelID);
    if (integer(account.get("creatorBanned", "1")) == 1) return rejectLevelUpload(response, "account", "account is creator-banned", accountID, levelID);
    Record* sameName;
    try sameName = first("SELECT levelID FROM levels WHERE accountID=? AND levelName=? ORDER BY levelID DESC LIMIT 1",
        accountID, name);
    catch (Throwable error) return rejectLevelUpload(response, "database", "duplicate-name lookup failed: " ~ error.msg, accountID, levelID);
    if (sameName !is null && levelID <= 0) levelID = integer(sameName.get("levelID", "0"));
    auto isUpdate = levelID > 0;
    auto timestamp = unixTime();
    auto filenameFor = (long id) { return buildPath("levels", id.to!string ~ ".gdcs"); };
    if (isUpdate) {
        Record* existing;
        try existing = first("SELECT * FROM levels WHERE levelID=?", levelID);
        catch (Throwable error) return rejectLevelUpload(response, "database", "existing-level lookup failed: " ~ error.msg, accountID, levelID);
        if (existing is null) return rejectLevelUpload(response, "ownership", "level to update does not exist", accountID, levelID);
        if (integer(existing.get("accountID", "0")) != accountID)
            return rejectLevelUpload(response, "ownership", "level belongs to another account", accountID, levelID);
        auto filename = filenameFor(levelID);
        ubyte[] previous;
        bool previousExists;
        try {
            if (!exists("levels")) mkdirRecurse("levels");
            if (exists(filename)) {
                previous = cast(ubyte[])read(filename);
                previousExists = true;
            }
            write(filename, decoded);
        } catch (Throwable error) {
            return rejectLevelUpload(response, "file-write", "could not write level file: " ~ error.msg, accountID, levelID);
        }
        try {
            execute("UPDATE levels SET levelVersion=?,levelLength=?,audioTrack=?,password=?,twoPlayer=?,songID=?," ~
                "objects=?,wt=?,wt2=?,ts=?,coins=?,requestedStars=?,updateDate=?,unlisted=?,originalReup=?," ~
                "isLDM=?,gameVersion=?,songIDs=?,sfxIDs=? WHERE levelID=?",
                integer(existing.get("levelVersion", "0")) + 1, levelLength, audioTrack, normalizedPassword,
                twoPlayer, songID, objects, wt, wt2, ts, coins, requestedStars, timestamp, unlisted,
                original, ldm, gameVersion, songIDs, sfxIDs, levelID);
            stderr.writeln("[level-upload] success action=updated accountID=", accountID,
                " levelID=", levelID, " bytes=", decoded.length);
            stderr.flush();
            return text(response, levelID.to!string);
        } catch (Throwable error) {
            try {
                if (previousExists) write(filename, previous);
                else if (exists(filename)) remove(filename);
            } catch (Throwable rollbackError) {
                logLevelUploadFailure("rollback", "could not restore previous level file: " ~ rollbackError.msg, accountID, levelID);
            }
            return rejectLevelUpload(response, "database", "level update failed: " ~ error.msg, accountID, levelID);
        }
    }
    long createdID;
    string failureStage = "database";
    try {
        execute("INSERT INTO levels(accountID,levelName,levelDesc,levelVersion,levelLength,audioTrack,password,twoPlayer," ~
            "songID,objects,wt,wt2,ts,coins,requestedStars,uploadDate,updateDate,unlisted,originalReup,isLDM," ~
            "gameVersion,songIDs,sfxIDs) VALUES(?,?,COALESCE(?,'')," ~
            "?,?,?,?,?,?,?,?,?,?," ~ "?,?,?,?,?,?,?,?,?,?)",
            accountID, name, description, 1, levelLength, audioTrack, normalizedPassword, twoPlayer,
            songID, objects, wt, wt2, ts, coins, requestedStars, timestamp, timestamp, unlisted,
            original, ldm, gameVersion, songIDs, sfxIDs);
        auto id = lastInsertRowid();
        createdID = id;
        auto filename = filenameFor(id);
        try {
            if (!exists("levels")) mkdirRecurse("levels");
            write(filename, decoded);
        } catch (Throwable error) {
            try execute("DELETE FROM levels WHERE levelID=?", id);
            catch (Throwable cleanupError) {
                logLevelUploadFailure("rollback", "could not remove new level database row: " ~ cleanupError.msg, accountID, id);
            }
            try {
                if (exists(filename)) remove(filename);
            } catch (Throwable cleanupError) {
                logLevelUploadFailure("rollback", "could not remove partial level file: " ~ cleanupError.msg, accountID, id);
            }
            return rejectLevelUpload(response, "file-write", "could not write new level file: " ~ error.msg, accountID, id);
        }
        stderr.writeln("[level-upload] stored action=created accountID=", accountID,
            " levelID=", id, " bytes=", decoded.length);
        stderr.flush();
        failureStage = "webhook";
        infoWebhook("New level uploaded!\n Level ID: " ~ id.to!string ~ "\n Level Name: " ~ name);
        failureStage = "notifications";
        sendUploadNotifications(accountID, id, name, account.get("userName", ""), cast(int)notify, 10, "New Level!");
        stderr.writeln("[level-upload] success action=created accountID=", accountID, " levelID=", id);
        stderr.flush();
        text(response, id.to!string);
    } catch (Throwable error) {
        rejectLevelUpload(response, failureStage, "new level processing failed: " ~ error.msg,
            accountID, createdID > 0 ? createdID : levelID);
    }
}

private void uploadList(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, listID;
    string stage = "request";
    try {
        stderr.writeln("[list-upload] received");
        stderr.flush();
        stage = "authentication";
        if (!authorize(request, response, commonSecret, "-100")) {
            logListUploadFailure(stage, "invalid common secret");
            return;
        }

        stage = "fields";
        auto submittedLevels = cleaned(field(request, "listLevels"));
        auto accountIDText = number(field(request, "accountID"));
        auto listIDText = number(field(request, "listID"));
        auto difficultyText = field(request, "difficulty");
        auto versionText = number(field(request, "listVersion"));
        auto originalText = number(field(request, "original"));
        auto unlistedText = number(field(request, "unlisted"));
        auto notifyText = field(request, "notify").length ? field(request, "notify") : "0";
        auto name = cleaned(field(request, "listName"));
        auto description = cleaned(field(request, "listDesc"));
        auto gjp2 = cleaned(field(request, "gjp2"));
        auto seed = cleaned(field(request, "seed"));
        auto seed2 = cleaned(field(request, "seed2"));
        long gameVersion, binaryVersion, difficulty, listVersion, original, unlisted, notify;
        if (!accountIDText.length) return rejectListUpload(response, "-1", stage, "accountID is missing");
        if (!gjp2.length) return rejectListUpload(response, "-1", stage, "credential hash is missing");
        if (!submittedLevels.length) return rejectListUpload(response, "-1", stage, "listLevels is missing");
        if (!parseIntPrefix(accountIDText, accountID))
            return rejectListUpload(response, "-1", stage, "accountID is invalid");
        if (!parseIntPrefix(listIDText, listID))
            return rejectListUpload(response, "-1", stage, "listID is invalid", accountID);
        if (!parseSignedInteger(difficultyText, difficulty))
            return rejectListUpload(response, "-1", stage, "difficulty is invalid", accountID, listID);
        if (!parseIntPrefix(versionText, listVersion))
            return rejectListUpload(response, "-1", stage, "listVersion is invalid", accountID, listID);
        if (!parseIntPrefix(originalText, original))
            return rejectListUpload(response, "-1", stage, "original is invalid", accountID, listID);
        if (!parseIntPrefix(unlistedText, unlisted))
            return rejectListUpload(response, "-1", stage, "unlisted is invalid", accountID, listID);
        if (!parseIntPrefix(notifyText, notify))
            return rejectListUpload(response, "-1", stage, "notify is invalid", accountID, listID);
        if (!strictInteger(field(request, "gameVersion"), gameVersion))
            return rejectListUpload(response, "-1", stage, "gameVersion is missing or invalid", accountID, listID);
        if (!strictInteger(field(request, "binaryVersion"), binaryVersion))
            return rejectListUpload(response, "-1", stage, "binaryVersion is missing or invalid", accountID, listID);
        if (!seed.length) return rejectListUpload(response, "-1", stage, "seed is missing", accountID, listID);
        if (!seed2.length) return rejectListUpload(response, "-1", stage, "seed2 is missing", accountID, listID);

        stage = "level-list";
        auto levelIDs = parseSubmittedListLevels(submittedLevels);
        if (levelIDs is null)
            return rejectListUpload(response, "-1", stage, "listLevels is malformed or contains duplicate IDs", accountID, listID);

        stage = "seed";
        if (generateListSeed(submittedLevels, accountID, seed2) != seed)
            return rejectListUpload(response, "-100", stage, "seed does not match listLevels and accountID", accountID, listID);

        string[] placeholdersForIDs;
        string[] idArguments;
        foreach (id; levelIDs) {
            placeholdersForIDs ~= "?";
            idArguments ~= id.to!string;
        }
        auto idsSql = placeholdersForIDs.join(",");

        stage = "level-lookup";
        auto existingCount = queryParams("SELECT COUNT(*) AS count FROM levels WHERE levelID IN (" ~ idsSql ~ ")", idArguments);
        if (!existingCount.length || integer(existingCount[0].get("count", "0")) != levelIDs.length)
            return rejectListUpload(response, "-1", stage, "one or more submitted levels do not exist", accountID, listID);
        auto publicRows = queryParams("SELECT levelID FROM levels WHERE unlisted=0 AND levelID IN (" ~ idsSql ~ ")", idArguments);
        string[] publicIDValues;
        foreach (row; publicRows) publicIDValues ~= row.get("levelID", "");
        string[] visibleIDs;
        foreach (id; levelIDs) if (publicIDValues.canFind(id.to!string)) visibleIDs ~= id.to!string;
        auto listLevels = visibleIDs.join(",");
        if (!listLevels.length)
            return rejectListUpload(response, "-1", stage, "no public levels remain in the submitted list", accountID, listID);

        stage = "validation";
        if (gameVersion > 22) return rejectListUpload(response, "-1", stage, "gameVersion is newer than supported", accountID, listID);
        if (binaryVersion > 51) return rejectListUpload(response, "-1", stage, "binaryVersion is newer than supported", accountID, listID);
        if (gjp2.length != 40) return rejectListUpload(response, "-1", stage, "credential hash must contain 40 characters", accountID, listID);
        if (name.length > 20) return rejectListUpload(response, "-1", stage, "listName is longer than 20 characters", accountID, listID);
        if (description.length && !isURLBase64(description))
            return rejectListUpload(response, "-1", stage, "listDesc is not URL-safe base64", accountID, listID);
        if (listID < 0) return rejectListUpload(response, "-1", stage, "listID cannot be negative", accountID, listID);
        if (listVersion < 0) return rejectListUpload(response, "-1", stage, "listVersion cannot be negative", accountID, listID);
        if (difficulty < -1 || difficulty > 10)
            return rejectListUpload(response, "-1", stage, "difficulty must be between -1 and 10", accountID, listID);
        if (original < 0) return rejectListUpload(response, "-1", stage, "original cannot be negative", accountID, listID);
        if (unlisted < 0 || unlisted > 2)
            return rejectListUpload(response, "-1", stage, "unlisted must be between 0 and 2", accountID, listID);
        if (notify < 0 || notify > 3)
            return rejectListUpload(response, "-1", stage, "notify must be between 0 and 3", accountID, listID);
        if (notify && unlisted != 0)
            return rejectListUpload(response, "-1", stage, "notifications are not allowed for unlisted lists", accountID, listID);

        stage = "account";
        auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
        if (account is null) return rejectListUpload(response, "-1", stage, "account does not exist", accountID, listID);
        if (account.get("gjp2", "") != gjp2)
            return rejectListUpload(response, "-1", stage, "credential hash did not match", accountID, listID);
        if (integer(account.get("isDisabled", "1")) == 1)
            return rejectListUpload(response, "-1", stage, "account is disabled", accountID, listID);

        auto timestamp = unixTime();
        if (listID > 0) {
            stage = "list-lookup";
            auto existing = first("SELECT * FROM lists WHERE listID=? AND accountID=?", listID, accountID);
            if (existing is null)
                return rejectListUpload(response, "-1", stage, "list does not exist or belongs to another account", accountID, listID);

            stage = "update";
            auto changes = execute("UPDATE lists SET listName=?,listDesc=COALESCE(?, ''),listVersion=?,listLevels=?," ~
                "starDifficulty=?,starDemon=?,unlisted=?,updateDate=? WHERE listID=?",
                name, description, integer(existing.get("listVersion", "0")) + 1, listLevels,
                difficulty, difficulty > 5 ? 1 : 0,
                integer(existing.get("featured", "0")) ? 0 : unlisted, timestamp, listID);
            if (changes > 0) {
                stderr.writeln("[list-upload] success action=updated accountID=", accountID, " listID=", listID);
                stderr.flush();
                return text(response, listID.to!string);
            }
            return rejectListUpload(response, "-1", stage, "list update changed no rows", accountID, listID);
        }

        stage = "insert";
        execute("INSERT INTO lists(listName,listDesc,listVersion,accountID,starDifficulty,starDemon,listLevels," ~
            "uploadDate,updateDate,original,unlisted) VALUES(?,COALESCE(?, ''),1,?,?,?,?,?,?,?,?)",
            name, description, accountID, difficulty, difficulty > 5 ? 1 : 0, listLevels,
            timestamp, timestamp, original, unlisted);
        auto id = lastInsertRowid();
        stderr.writeln("[list-upload] stored action=created accountID=", accountID, " listID=", id);
        stderr.flush();

        stage = "webhook";
        infoWebhook("New list uploaded!\n List ID: " ~ id.to!string ~ "\n List Name: " ~ name);
        stage = "notifications";
        sendUploadNotifications(accountID, 0, name, account.get("userName", ""), cast(int)notify, 10, "New List!");
        stderr.writeln("[list-upload] success action=created accountID=", accountID, " listID=", id);
        stderr.flush();
        text(response, id.to!string);
    } catch (Throwable error) {
        logListUploadFailure(stage, "request processing exception: " ~ error.msg, accountID, listID);
        throw error;
    }
}

private long[] parseSubmittedListLevels(string value)
{
    if (!value.length) return null;
    long[] result;
    foreach (part; value.split(",")) {
        if (!allDigits(part)) return null;
        long id;
        if (!parseIntPrefix(part, id) || id < 1 || result.canFind(id)) return null;
        result ~= id;
    }
    return result;
}

private bool strictInteger(string value, out long result)
{
    import std.conv : to;
    import std.math : isNaN;
    double parsed;
    try parsed = value.to!double;
    catch (Exception) return false;
    if (isNaN(parsed) || parsed != floor(parsed) || parsed > long.max || parsed < long.min) return false;
    result = cast(long)parsed;
    return true;
}

private bool parseSignedInteger(string value, out long result)
{
    auto input = value.strip;
    if (!input.length) return false;
    auto digitsStart = input[0] == '-' || input[0] == '+' ? 1 : 0;
    if (digitsStart == input.length) return false;
    foreach (ch; input[digitsStart .. $])
        if (ch < '0' || ch > '9') return false;
    return parseIntPrefix(input, result);
}

private string generateUploadSeed(string levelString)
{
    if (levelString.length < 50) return levelString;
    auto step = levelString.length / 50;
    string selected;
    foreach (i; 0 .. 50) selected ~= levelString[step * i];
    selected ~= "xI25fpAapCQg";
    auto digest = toHexString(sha1Of(cast(ubyte[])selected.dup)).idup.toLower;
    auto key = "41274";
    ubyte[] xorBytes;
    foreach (i, ch; digest) xorBytes ~= cast(ubyte)(ch ^ key[i % key.length]);
    return Base64.encode(xorBytes).idup;
}

private string generateListSeed(string listLevels, long accountID, string seed2)
{
    auto step = listLevels.length / 50;
    string selected;
    if (listLevels.length <= 50) selected = listLevels;
    else foreach (i; 0 .. 50) selected ~= listLevels[step * i];
    auto digest = toHexString(sha1Of(cast(ubyte[])(selected ~ accountID.to!string).dup)).idup.toLower;
    ubyte[] xorBytes;
    foreach (i, ch; digest) xorBytes ~= cast(ubyte)(ch ^ seed2[i % seed2.length]);
    return Base64.encode(xorBytes).idup.replace("+", "-").replace("/", "_");
}

private bool decodeBase64Url(string value, out ubyte[] decoded)
{
    auto encoded = value.replace("-", "+").replace("_", "/");
    while (encoded.length % 4) encoded ~= "=";
    try {
        decoded = Base64.decode(encoded);
        return true;
    } catch (Exception) {
        decoded = [];
        return false;
    }
}

private bool validGzip(const(ubyte)[] data)
{
    if (data.length < 18 || data[0] != 0x1f || data[1] != 0x8b || data[2] != 8) return false;
    try {
        import std.zlib : uncompress;
        uncompress(data, 0, 31);
        return true;
    } catch (Exception) {
        return false;
    }
}

private void sendUploadNotifications(long accountID, long levelID, string name, string username,
    int notify, int type, string title)
{
    if (!notify) return;
    int[long] recipients;
    if (notify == 1 || notify == 3) {
        foreach (row; query("SELECT person2 AS accountID FROM friendships WHERE person1=? " ~
            "UNION SELECT person1 AS accountID FROM friendships WHERE person2=?", accountID, accountID))
            recipients[integer(row.get("accountID", "0"))] |= 1;
    }
    if (notify == 2 || notify == 3) {
        foreach (row; query("SELECT person1 AS accountID FROM follows WHERE person2=?", accountID))
            recipients[integer(row.get("accountID", "0"))] |= 2;
    }
    foreach (recipient, mask; recipients) {
        auto description = "<cg>" ~ username ~ "</c> uploaded " ~
            (levelID ? "<cy>" ~ name ~ "</c>!" : "the list <cy>" ~ name ~ "</c>!");
        addNotification(cast(int)recipient, type, title, description, cast(int)levelID,
            cast(int)accountID, username, mask, "cube");
    }
}

private string placeholders(size_t count)
{
    string[] values;
    foreach (_; 0 .. count) values ~= "?";
    return values.join(",");
}

private long unixTime()
{
    import std.datetime : Clock, SysTime;
    return Clock.currTime.toUnixTime;
}
