module endpoints.social;

import std.algorithm : canFind;
import std.array : join;
import std.base64 : Base64;
import std.conv : to;
import std.string : replace;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common;
import endpoints.database : execute, first, query;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import utils : number, isURLBase64, relativeTime;

enum MAX_FRIENDS = 940;
enum pageSize = 10;

void registerEndpoints(URLRouter router)
{
    router.post("/acceptGJFriendRequest20.php", &handle);
    router.post("/blockGJUser20.php", &handle);
    router.post("/deleteGJFriendRequests20.php", &handle);
    router.post("/followGJUser.php", &handle);
    router.post("/getGJFollowing.php", &handle);
    router.post("/getGJFriendRequests20.php", &handle);
    router.post("/muteGJUser.php", &handle);
    router.post("/readGJFriendRequest20.php", &handle);
    router.post("/removeGJFriend20.php", &handle);
    router.post("/unblockGJUser20.php", &handle);
    router.post("/unfollowGJUser.php", &handle);
    router.post("/uploadFriendRequest20.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto path = request.requestPath.toString;
    if (path == "/acceptGJFriendRequest20.php") return acceptRequest(request, response);
    if (path == "/blockGJUser20.php") return blockUser(request, response);
    if (path == "/deleteGJFriendRequests20.php") return deleteRequest(request, response);
    if (path == "/followGJUser.php") return followUser(request, response);
    if (path == "/getGJFollowing.php") return getFollowing(request, response);
    if (path == "/getGJFriendRequests20.php") return getRequests(request, response);
    if (path == "/muteGJUser.php") return muteUser(request, response);
    if (path == "/readGJFriendRequest20.php") return readRequest(request, response);
    if (path == "/removeGJFriend20.php") return removeFriend(request, response);
    if (path == "/unblockGJUser20.php") return unblockUser(request, response);
    if (path == "/unfollowGJUser.php") return unfollowUser(request, response);
    if (path == "/uploadFriendRequest20.php") return uploadRequest(request, response);
    text(response, "-1");
}

private void acceptRequest(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, requestID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "requestID"), requestID) ||
        !accountID || !gjp2.length || !requestID || gjp2.length != 40)
        return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    long senderID;
    bool accepted;
    try {
        execute("BEGIN");
        auto friendRequest = first("SELECT accountID,toAccountID FROM friendreqs WHERE ID=?", requestID);
        if (friendRequest is null || integer(friendRequest.get("toAccountID", "0")) != accountID) {
            execute("ROLLBACK");
            return text(response, "-1");
        }
        senderID = integer(friendRequest.get("accountID", "0"));
        if (senderID == accountID) {
            execute("ROLLBACK");
            return text(response, "-1");
        }
        auto senderCount = first("SELECT COUNT(*) AS count FROM friendships WHERE person1=? OR person2=?",
            senderID, senderID);
        auto recipientCount = first("SELECT COUNT(*) AS count FROM friendships WHERE person1=? OR person2=?",
            accountID, accountID);
        if (integer(senderCount.get("count", "0")) >= MAX_FRIENDS ||
            integer(recipientCount.get("count", "0")) >= MAX_FRIENDS) {
            execute("ROLLBACK");
            return text(response, "-1");
        }
        auto existing = first("SELECT ID FROM friendships WHERE (person1=? AND person2=?) OR (person1=? AND person2=?)",
            senderID, accountID, accountID, senderID);
        if (existing is null)
            execute("INSERT INTO friendships(person1,person2,isNew1,isNew2,friendsSince) VALUES(?,?,1,1,?)",
                senderID, accountID, now());
        if (execute("DELETE FROM friendreqs WHERE ID=?", requestID) != 1)
            throw new Exception("Friend request was not consumed");
        execute("COMMIT");
        accepted = true;
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
    }
    if (!accepted) return text(response, "-1");
    try {
        insertNotification(senderID, 32, 14, "handshake", "New Friend!",
            "<cg>" ~ account.get("userName", "") ~ "</c> has accepted your friend request!",
            1, 0, "", accountID, account.get("userName", ""));
        text(response, "1");
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void blockUser(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, targetID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "targetAccountID"), targetID) ||
        !accountID || !targetID || accountID == targetID ||
        !gjp2.length || gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto target = first("SELECT * FROM accounts WHERE accountID=?", targetID);
    if (account is null || target is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    try {
        text(response, execute("INSERT INTO blocks(person1,person2) VALUES(?,?)", accountID, targetID) > 0 ? "1" : "-1");
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void deleteRequest(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, targetID, isSender;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "targetAccountID"), targetID) ||
        !parseDigits(field(request, "isSender"), isSender) ||
        !accountID || !targetID || gjp2.length != 40 || (isSender != 0 && isSender != 1))
        return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    try {
        auto changed = isSender == 1
            ? execute("DELETE FROM friendreqs WHERE accountID=? AND toAccountID=? LIMIT 1", accountID, targetID)
            : execute("UPDATE friendreqs SET ignored=1 WHERE toAccountID=? AND accountID=? AND ignored=0",
                accountID, targetID);
        text(response, changed > 0 ? "1" : "-1");
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void followUser(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, targetID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "targetAccountID"), targetID) ||
        !accountID || !targetID || accountID == targetID ||
        gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto target = first("SELECT * FROM accounts WHERE accountID=?", targetID);
    if (account is null || target is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1 ||
        integer(target.get("isDisabled", "0")) == 1) return text(response, "-1");
    try {
        auto changes = execute("INSERT OR IGNORE INTO follows(person1,person2,timestamp) VALUES(?,?,?)",
            accountID, targetID, now());
        if (!changes) return text(response, "-1");
        auto row = first("SELECT COUNT(*) AS count FROM follows WHERE person2=?", targetID);
        auto count = integer(row.get("count", "0"));
        if ([1L, 10L, 100L, 1000L].canFind(count)) {
            auto formatted = count == 1000 ? "1,000" : count.to!string;
            insertNotification(targetID, 16, 13, "party",
                count == 1 ? "First Follower!" : formatted ~ " Followers!",
                count == 1 ? "Someone is now <cy>following</c> you!" :
                    "Your profile has reached <cy>" ~ formatted ~ "</c> followers!",
                0, 0, count == 1 ? "geometry.ach.follower01" : "", 0, "");
        }
        text(response, "1");
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void getFollowing(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !accountID || !gjp2.length || gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    auto rows = query("SELECT person2 FROM follows WHERE person1=?", accountID);
    if (!rows.length) return text(response, "0");
    string[] ids;
    foreach (row; rows) ids ~= row.get("person2", "");
    text(response, join(ids, ","));
}

private void getRequests(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, page;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "page"), page) ||
        !accountID || !gjp2.length || gjp2.length != 40) return text(response, "-1");
    auto rawGetSent = field(request, "getSent");
    long getSent;
    if (rawGetSent.length && !parseDigits(rawGetSent, getSent)) return text(response, "-1");
    if (getSent < 0 || getSent > 2) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2) return text(response, "-1");
    auto offset = page * pageSize;

    string sql, countSql;
    if (getSent == 0) {
        sql = "SELECT r.accountID,r.toAccountID,r.uploadDate,r.ID,r.comment,r.isNew FROM friendreqs r " ~
            "JOIN accounts a ON a.accountID=r.accountID WHERE r.toAccountID=? AND r.ignored=0 AND a.isDisabled=0 " ~
            "LIMIT 10 OFFSET ?";
        countSql = "SELECT COUNT(*) AS count FROM friendreqs r JOIN accounts a ON a.accountID=r.accountID " ~
            "WHERE r.toAccountID=? AND r.ignored=0 AND a.isDisabled=0";
    } else if (getSent == 1) {
        sql = "SELECT r.accountID,r.toAccountID,r.uploadDate,r.ID,r.comment,r.isNew FROM friendreqs r " ~
            "JOIN accounts a ON a.accountID=r.toAccountID WHERE r.accountID=? AND a.isDisabled=0 LIMIT 10 OFFSET ?";
        countSql = "SELECT COUNT(*) AS count FROM friendreqs r JOIN accounts a ON a.accountID=r.toAccountID " ~
            "WHERE r.accountID=? AND a.isDisabled=0";
    } else {
        sql = "SELECT r.accountID,r.toAccountID,r.uploadDate,r.ID,r.comment,r.isNew FROM friendreqs r " ~
            "JOIN accounts a ON a.accountID=r.accountID WHERE r.toAccountID=? AND r.ignored=1 AND a.isDisabled=0 " ~
            "LIMIT 10 OFFSET ?";
        countSql = "SELECT COUNT(*) AS count FROM friendreqs r JOIN accounts a ON a.accountID=r.accountID " ~
            "WHERE r.toAccountID=? AND r.ignored=1 AND a.isDisabled=0";
    }
    try {
        auto rows = query(sql, accountID, offset);
        auto countRow = first(countSql, accountID);
        auto total = integer(countRow.get("count", "0"));
        if (!total) return text(response, "-2");
        string[] output;
        foreach (row; rows) {
            auto requesterID = getSent == 1 ? integer(row.get("toAccountID", "0")) :
                integer(row.get("accountID", "0"));
            auto profile = first("SELECT userName,accountID,icon,color1,color2,iconType,special " ~
                "FROM profiles WHERE accountID=?", requesterID);
            if (profile is null) continue;
            output ~= "1:" ~ profile.get("userName", "") ~ ":2:" ~
                (integer(profile.get("accountID", "0")) + 1).to!string ~
                ":9:" ~ profile.get("icon", "0") ~ ":10:" ~ profile.get("color1", "0") ~
                ":11:" ~ profile.get("color2", "0") ~ ":14:" ~ profile.get("iconType", "0") ~
                ":15:" ~ profile.get("special", "0") ~ ":16:" ~ profile.get("accountID", "0") ~
                ":32:" ~ row.get("ID", "") ~ ":35:" ~ row.get("comment", "") ~
                ":41:" ~ row.get("isNew", "0") ~ ":37:" ~
                relativeTime(integer(row.get("uploadDate", "0")));
        }
        if (!output.length) return text(response, "-1");
        text(response, join(output, "|") ~ "#" ~ total.to!string ~ ":" ~ offset.to!string ~ ":10");
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void muteUser(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, targetID, mute = 1;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "targetAccountID"), targetID) ||
        ("mute" in request.form && !parseDigits(field(request, "mute"), mute)) ||
        !accountID || !targetID || accountID == targetID || gjp2.length != 40 ||
        (mute != 0 && mute != 1)) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto target = first("SELECT * FROM accounts WHERE accountID=?", targetID);
    if (account is null || target is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1 ||
        integer(target.get("isDisabled", "0")) == 1) return text(response, "-1");
    auto changes = mute == 1
        ? execute("INSERT OR IGNORE INTO mutes(person1,person2,timestamp) VALUES(?,?,?)",
            accountID, targetID, now())
        : execute("DELETE FROM mutes WHERE person1=? AND person2=?", accountID, targetID);
    text(response, changes > 0 ? "1" : "-1");
}

private void readRequest(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, requestID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "requestID"), requestID) ||
        !accountID || !requestID || !gjp2.length || gjp2.length != 40)
        return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    try {
        execute("UPDATE friendreqs SET isNew=0 WHERE ID=? AND toAccountID=?", requestID, accountID);
        text(response, "1");
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void removeFriend(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, targetID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "targetAccountID"), targetID) ||
        !accountID || !targetID || gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto target = first("SELECT * FROM accounts WHERE accountID=?", targetID);
    if (account is null || target is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    try {
        execute("BEGIN");
        execute("DELETE FROM friendships WHERE person1=? AND person2=?", accountID, targetID);
        execute("DELETE FROM friendships WHERE person2=? AND person1=?", accountID, targetID);
        execute("COMMIT");
        text(response, "1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private void unblockUser(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, targetID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "targetAccountID"), targetID) ||
        !accountID || !targetID || gjp2.length != 40) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto target = first("SELECT * FROM accounts WHERE accountID=?", targetID);
    if (account is null || target is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    try {
        execute("DELETE FROM blocks WHERE person1=? AND person2=?", accountID, targetID);
        text(response, "1");
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void unfollowUser(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, targetID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "targetAccountID"), targetID) ||
        !accountID || !targetID || accountID == targetID || gjp2.length != 40)
        return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto target = first("SELECT * FROM accounts WHERE accountID=?", targetID);
    if (account is null || target is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1 ||
        integer(target.get("isDisabled", "0")) == 1) return text(response, "-1");
    text(response, execute("DELETE FROM follows WHERE person1=? AND person2=?", accountID, targetID) > 0
        ? "1" : "-1");
}

private void uploadRequest(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, targetID;
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto comment = cleaned(field(request, "comment"));
    if (!parseDigits(field(request, "accountID"), accountID) ||
        !parseDigits(field(request, "toAccountID"), targetID) ||
        !accountID || !targetID || !gjp2.length || gjp2.length != 40 ||
        accountID == targetID || comment.length > 190 ||
        (comment.length && !isURLBase64(comment))) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto recipient = first("SELECT * FROM accounts WHERE accountID=?", targetID);
    auto profile = first("SELECT frS FROM profiles WHERE accountID=?", targetID);
    if (account is null || recipient is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1 ||
        integer(recipient.get("isDisabled", "0")) == 1) return text(response, "-1");
    if (first("SELECT ID FROM blocks WHERE person1=? AND person2=?", targetID, accountID) !is null)
        return text(response, "-1");
    auto requestSetting = profile is null ? -1 : integer(profile.get("frS", "0"));
    if (profile !is null && (requestSetting == 1 || (requestSetting == 0 && comment.length)))
        return text(response, "-1");
    auto existingRequest = first("SELECT COUNT(*) AS count FROM friendreqs WHERE (accountID=? AND toAccountID=?) " ~
        "OR (toAccountID=? AND accountID=?)", accountID, targetID, accountID, targetID);
    if (integer(existingRequest.get("count", "0")) > 0) return text(response, "-1");
    auto senderCount = first("SELECT COUNT(*) AS count FROM friendships WHERE person1=? OR person2=?",
        accountID, accountID);
    auto recipientCount = first("SELECT COUNT(*) AS count FROM friendships WHERE person1=? OR person2=?",
        targetID, targetID);
    if (integer(senderCount.get("count", "0")) >= MAX_FRIENDS ||
        integer(recipientCount.get("count", "0")) >= MAX_FRIENDS) return text(response, "-1");
    try {
        execute("INSERT INTO friendreqs(accountID,toAccountID,comment,uploadDate) VALUES(?,?,?,?)",
            accountID, targetID, comment, now());
        text(response, "1");
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void insertNotification(long recipient, int mask, int type, string emote, string title,
    string description, int hasLevel, long levelID, string achievement, long accountID, string username)
{
    auto encode = (string value) {
        return Base64.encode(cast(ubyte[])value.dup).idup.replace("+", "-").replace("/", "_");
    };
    execute("INSERT INTO notifications(toAccountID,notificationMask,type,emoteIcon,title,description,age,isNew," ~
        "hasLevel,levelID,achievement,hasChest,chestType,accountID,username,createdAt) " ~
        "VALUES(?,?,?,?,?,?,'0 seconds',1,?,?,?,0,0,?,?,?)",
        recipient, mask, type, emote, encode(title), encode(description), hasLevel, levelID,
        achievement, accountID, username, now());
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

private long now()
{
    import std.datetime : Clock;
    return Clock.currTime.toUnixTime;
}

