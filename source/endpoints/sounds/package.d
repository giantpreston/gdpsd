module endpoints.sounds;

import std.algorithm : canFind;
import std.array : join;
import std.base64 : Base64;
import std.conv : to;
import std.string : replace, strip;
import std.zlib : uncompress;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common, level;
import endpoints.database : execute, first, lastInsertRowid, query, queryParams;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import utils : number, isURLBase64;

enum responseHash = "f5da5823d94bbe7208dd83a30ff427c7d88fdb99";
enum pageSize = 10;

void registerEndpoints(URLRouter router)
{
    router.post("/deleteGJEditorSound.php", &handle);
    router.post("/downloadGJEditorSound.php", &handle);
    router.post("/getGJEditorSounds.php", &handle);
    router.post("/updateGJSoundDesc.php", &handle);
    router.post("/uploadGJEditorSound.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    auto path = request.requestPath.toString;
    if (path == "/deleteGJEditorSound.php") {
        if (!level(request, response)) return;
        return deleteSound(request, response);
    }
    if (!common(request, response)) return;
    if (path == "/downloadGJEditorSound.php") return downloadSound(request, response);
    if (path == "/getGJEditorSounds.php") return listSounds(request, response);
    if (path == "/updateGJSoundDesc.php") return updateDescription(request, response);
    if (path == "/uploadGJEditorSound.php") return uploadSound(request, response);
    text(response, "-1");
}

private void deleteSound(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, soundID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "soundID"), soundID) ||
        !accountID || !soundID || gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    try {
        execute("BEGIN");
        auto sound = first("SELECT accountID FROM editor_sounds WHERE soundID=?", soundID);
        if (sound is null || integer(sound.get("accountID", "0")) != accountID) {
            execute("ROLLBACK");
            return text(response, "-1");
        }
        execute("DELETE FROM editorpackcomments WHERE editorpackID=?", soundID);
        auto changes = execute("DELETE FROM editor_sounds WHERE soundID=? AND accountID=?", soundID, accountID);
        execute("COMMIT");
        text(response, changes > 0 ? "1" : "-1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private void downloadSound(HTTPServerRequest request, HTTPServerResponse response)
{
    long soundID, accountID = 0;
    if (!parseDigits(field(request, "soundID"), soundID) || !soundID)
        return text(response, "-1");
    auto rawAccountID = field(request, "accountID");
    if (rawAccountID.length && !parseDigits(rawAccountID, accountID))
        return text(response, "-1");
    if (accountID < 0) return text(response, "-1");
    auto viewerID = 0L;
    if (accountID > 0) {
        auto gjp2 = cleaned(field(request, "gjp2"));
        auto account = first("SELECT accountID,gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
        if (account is null || !gjp2.length || account.get("gjp2", "") != gjp2 ||
            integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
        viewerID = accountID;
    }

    auto pack = first("SELECT s.*,a.userName FROM editor_sounds s JOIN accounts a ON a.accountID=s.accountID " ~
        "WHERE s.soundID=?", soundID);
    if (pack is null) return text(response, "-1");
    auto ownerID = integer(pack.get("accountID", "0"));
    if (integer(pack.get("unlisted", "0")) == 3 && ownerID != viewerID) {
        auto friendship = viewerID && first("SELECT 1 FROM friendships WHERE (person1=? AND person2=?) " ~
            "OR (person1=? AND person2=?)", viewerID, ownerID, ownerID, viewerID) !is null;
        if (!friendship) return text(response, "-1");
    }
    try {
        execute("UPDATE editor_sounds SET downloads=downloads+1 WHERE soundID=?", soundID);
        text(response, "1:" ~ pack.get("soundID", "") ~ ":2:" ~ pack.get("soundName", "") ~
            ":3:" ~ pack.get("soundDesc", "") ~ ":5:" ~ pack.get("version", "1") ~
            ":49:" ~ pack.get("accountID", "") ~ ":50:" ~ pack.get("userName", "") ~
            ":10:" ~ (integer(pack.get("downloads", "0")) + 1).to!string ~
            ":14:" ~ pack.get("likes", "0") ~ ":19::51:" ~ pack.get("soundData", "") ~
            ":28:" ~ pack.get("uploadDate", "") ~ ":29:" ~ pack.get("updateDate", "") ~
            ":59:" ~ pack.get("actionCount", "0") ~ ":60:" ~ pack.get("soundCount", "0") ~
            ":61:" ~ pack.get("unlisted", "0") ~ ":64:" ~ pack.get("emote", "") ~ "#" ~ responseHash);
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void listSounds(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID = 0, page = 0, type = 2;
    auto rawAccountID = field(request, "accountID");
    auto rawPage = field(request, "page");
    auto rawType = field(request, "type");
    if ((rawAccountID.length && !parseDigits(rawAccountID, accountID)) ||
        (rawPage.length && !parseDigits(rawPage, page)) ||
        (rawType.length && !parseDigits(rawType, type)) ||
        accountID < 0 || page < 0) return text(response, "-1");
    auto search = cleaned(field(request, "str"));
    long viewerID = 0;
    if (accountID > 0) {
        auto gjp2 = cleaned(field(request, "gjp2"));
        auto account = first("SELECT accountID,gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
        if (account is null || !gjp2.length || account.get("gjp2", "") != gjp2 ||
            integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
        viewerID = accountID;
    }

    string[] conditions;
    string[] params;
    string order = "s.likes DESC,s.soundID DESC";
    bool directIDSearch = type == 0 && onlyDigits(search);
    if (type == 0) {
        if (search.length) {
            if (directIDSearch) {
                conditions ~= "s.soundID=?";
                params ~= search;
            } else {
                conditions ~= "s.soundName LIKE ?";
                params ~= "%" ~ search ~ "%";
            }
        }
    } else if (type == 1) order = "s.downloads DESC,s.soundID DESC";
    else if (type == 2) {}
    else if (type == 3) {
        conditions ~= "s.uploadDate>?";
        params ~= (now() - 7 * 86400).to!string;
        order = "s.downloads DESC,s.soundID DESC";
    } else if (type == 4) order = "s.uploadDate DESC,s.soundID DESC";
    else if (type == 5) {
        auto creatorID = number(search);
        if (!creatorID.length || integer(creatorID) == 0) return text(response, "-1");
        conditions ~= "s.accountID=?";
        params ~= creatorID;
    } else if (type == 6) {
        conditions ~= "s.featured!=0";
        order = "s.downloads DESC,s.soundID DESC";
    } else if (type == 11) {
        conditions ~= "s.awarded!=0";
        order = "s.downloads DESC,s.soundID DESC";
    } else if (type == 13) {
        if (!viewerID) return text(response, "-1");
        auto friendships = query("SELECT person1,person2 FROM friendships WHERE person1=? OR person2=?",
            viewerID, viewerID);
        string[] friendIDs;
        foreach (friendship; friendships) {
            auto friendID = integer(friendship.get("person1", "0")) == viewerID
                ? friendship.get("person2", "0") : friendship.get("person1", "0");
            friendIDs ~= friendID;
        }
        if (!friendIDs.length)
            return text(response, "#" ~ "0:" ~ (page * pageSize).to!string ~ ":" ~
                pageSize.to!string ~ "#" ~ responseHash);
        conditions ~= "s.accountID IN (" ~ placeholders(friendIDs.length) ~ ")";
        params ~= friendIDs;
    } else return text(response, "-1");

    string[] friendIDs;
    if (viewerID) {
        auto friendships = query("SELECT person1,person2 FROM friendships WHERE person1=? OR person2=?",
            viewerID, viewerID);
        foreach (friendship; friendships) {
            auto friendID = integer(friendship.get("person1", "0")) == viewerID
                ? friendship.get("person2", "0") : friendship.get("person1", "0");
            if (!friendIDs.canFind(friendID)) friendIDs ~= friendID;
        }
    }
    string[] visibility = ["s.unlisted=0"];
    if (viewerID) {
        visibility ~= "s.accountID=?";
        params ~= viewerID.to!string;
        if (friendIDs.length) {
            visibility ~= "(s.unlisted=3 AND s.accountID IN (" ~ placeholders(friendIDs.length) ~ "))";
            params ~= friendIDs;
        }
    }
    if (directIDSearch) visibility ~= "s.unlisted=4";
    conditions ~= "(" ~ join(visibility, " OR ") ~ ")";
    auto where = conditions.length ? " WHERE " ~ join(conditions, " AND ") : "";
    auto totalRows = queryParams("SELECT COUNT(*) AS total FROM editor_sounds s " ~
        "JOIN accounts a ON a.accountID=s.accountID" ~ where, params);
    auto total = totalRows.length ? totalRows[0].get("total", "0") : "0";
    auto offset = page * pageSize;
    auto packs = queryParams("SELECT s.*,a.userName FROM editor_sounds s " ~
        "JOIN accounts a ON a.accountID=s.accountID" ~ where ~ " ORDER BY " ~ order ~
        " LIMIT " ~ pageSize.to!string ~ " OFFSET " ~ offset.to!string, params);
    string[] packStrings;
    string[] creators;
    string[] seenCreatorIDs;
    foreach (pack; packs) {
        auto owner = pack.get("accountID", "0");
        if (!seenCreatorIDs.canFind(owner)) {
            seenCreatorIDs ~= owner;
            creators ~= (integer(owner) + 1).to!string ~ ":" ~ pack.get("userName", "") ~ ":" ~ owner;
        }
        packStrings ~= "1:" ~ pack.get("soundID", "") ~ ":2:" ~ pack.get("soundName", "") ~
            ":3:" ~ pack.get("soundDesc", "") ~ ":5:" ~ pack.get("version", "1") ~
            ":49:" ~ owner ~ ":50:" ~ pack.get("userName", "") ~ ":10:" ~ pack.get("downloads", "0") ~
            ":14:" ~ pack.get("likes", "0") ~ ":19::51:" ~ pack.get("soundData", "") ~
            ":28:" ~ pack.get("uploadDate", "") ~ ":29:" ~ pack.get("updateDate", "") ~
            ":59:" ~ pack.get("actionCount", "0") ~ ":60:" ~ pack.get("soundCount", "0") ~
            ":61:" ~ pack.get("unlisted", "0") ~ ":64:" ~ pack.get("emote", "");
    }
    text(response, join(packStrings, "|") ~ "#" ~ join(creators, "|") ~ "#" ~
        total ~ ":" ~ offset.to!string ~ ":" ~ pageSize.to!string ~ "#" ~ responseHash);
}

private void updateDescription(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, soundID;
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "soundID"), soundID)) return text(response, "-1");
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto emote = cleaned(field(request, "emote"));
    auto soundDesc = cleaned(field(request, "soundDesc"));
    if (!accountID || !gjp2.length || !soundID || gjp2.length != 40 ||
        (soundDesc.length && !isURLBase64(soundDesc)) ||
        soundDesc.length > 240 || emote.length > 20) return text(response, "-1");
    auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
    auto sound = first("SELECT accountID FROM editor_sounds WHERE soundID=?", soundID);
    if (account is null || sound is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1 ||
        integer(sound.get("accountID", "0")) != accountID) return text(response, "-1");
    text(response, execute("UPDATE editor_sounds SET soundDesc=?,emote=? WHERE soundID=?",
        soundDesc, emote, soundID) > 0 ? "1" : "-1");
}

private void uploadSound(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, soundID = 0, actionCount, soundCount, unlisted;
    auto rawSoundID = field(request, "soundID");
    if (!parseDigits(field(request, "accountID"), accountID) ||
        (rawSoundID.length && !parseDigits(rawSoundID, soundID)) ||
        !parseDigits(field(request, "actionCount"), actionCount) ||
        !parseDigits(field(request, "soundCount"), soundCount) ||
        !parseDigits(field(request, "unlisted"), unlisted)) return text(response, "-1");
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto soundName = cleaned(field(request, "soundName"));
    auto rawDesc = field(request, "soundDesc");
    auto soundDesc = rawDesc.strip;
    auto soundData = field(request, "soundData").strip;
    auto emote = cleaned(field(request, "emote"));
    if (!accountID || soundID < 0 || actionCount < 0 || soundCount < 0 ||
        (unlisted != 0 && unlisted != 3 && unlisted != 4) || gjp2.length != 40 ||
        !soundName.length || soundName.length > 30 || soundDesc.length > 4096 ||
        (soundDesc.length && !isURLBase64(soundDesc)) || emote.length > 32 ||
        !validSoundData(soundData)) return text(response, "-1");
    auto account = first("SELECT accountID,gjp2,isDisabled,creatorBanned FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1 ||
        integer(account.get("creatorBanned", "0")) == 1) return text(response, "-1");

    auto timestamp = now();
    try {
        execute("BEGIN");
        long resultID;
        if (soundID > 0) {
            auto existing = first("SELECT soundID,accountID,version FROM editor_sounds WHERE soundID=?", soundID);
            if (existing is null || integer(existing.get("accountID", "0")) != accountID) {
                execute("ROLLBACK");
                return text(response, "-1");
            }
            auto nextVersion = integer(existing.get("version", "0")) + 1;
            execute("UPDATE editor_sounds SET soundName=?,soundDesc=?,soundData=?,version=?,actionCount=?," ~
                "soundCount=?,unlisted=?,emote=?,updateDate=? WHERE soundID=?",
                soundName, soundDesc, soundData, nextVersion, actionCount, soundCount, unlisted, emote, timestamp, soundID);
            resultID = soundID;
        } else {
            execute("INSERT INTO editor_sounds(accountID,soundName,soundDesc,soundData,actionCount,soundCount," ~
                "unlisted,emote,uploadDate,updateDate) VALUES(?,?,?,?,?,?,?,?,?,?)",
                accountID, soundName, soundDesc, soundData, actionCount, soundCount, unlisted, emote, timestamp, timestamp);
            resultID = lastInsertRowid();
        }
        execute("COMMIT");
        text(response, resultID.to!string);
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private bool validSoundData(string soundData)
{
    if (soundData.length > 14_000_000 || !isURLBase64(soundData)) return false;
    auto normalized = soundData.replace("-", "+").replace("_", "/");
    while (normalized.length % 4) normalized ~= "=";
    try {
        auto decoded = Base64.decode(normalized);
        uncompress(decoded, 20 * 1024 * 1024 + 1, 31);
        return true;
    } catch (Throwable) {
        return false;
    }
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

private bool onlyDigits(string input)
{
    if (!input.length) return false;
    foreach (ch; input) if (ch < '0' || ch > '9') return false;
    return true;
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
