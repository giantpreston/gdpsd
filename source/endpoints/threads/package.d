module endpoints.threads;

import core.memory : GC;
import std.algorithm : canFind, map, max, reverse, sort;
import std.array : join;
import std.base64 : Base64;
import std.conv : to;
import std.datetime : Clock;
import std.string : replace, split, strip, toLower;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common;
import endpoints.database : Record, execute, executeParams, first, lastInsertRowid, query, queryParams;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import utils : isURLBase64, number, relativeTime;

enum pageSize = 10;
enum messagePageSize = 50;
enum requestTtl = 14 * 24 * 60 * 60;
enum systemAccountID = 71;
enum systemAccountName = "GDPSnode Notifications";

struct ThreadAuth
{
    long accountID;
    long modLevel;
}

void registerEndpoints(URLRouter router)
{
    router.post("/getGJThreadInvites.php", &handle);
    router.post("/getGJThreadMembers.php", &handle);
    router.post("/getGJThreadMessages.php", &handle);
    router.post("/getGJThreads.php", &handle);
    router.post("/searchGJThreadMessages.php", &handle);
    router.post("/sendGJThreadMessage.php", &handle);
    router.post("/updateGJThread.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    try {
        ThreadAuth auth;
        if (!authenticate(request, auth)) return text(response, "-1");
        auto path = request.requestPath.toString;
        if (path == "/getGJThreads.php") return getThreads(request, response, auth);
        if (path == "/getGJThreadInvites.php") return getInvites(response, auth);
        if (path == "/getGJThreadMembers.php") return getMembers(request, response, auth);
        if (path == "/getGJThreadMessages.php") return getMessages(request, response, auth);
        if (path == "/searchGJThreadMessages.php") return searchMessages(request, response, auth);
        if (path == "/sendGJThreadMessage.php") return sendMessage(request, response, auth);
        if (path == "/updateGJThread.php") return updateThread(request, response, auth);
        text(response, "-1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private long now() { return Clock.currTime.toUnixTime; }

private long parseInteger(string value, long fallback = 0)
{
    auto digits = number(value);
    if (!digits.length) return fallback;
    try return to!long(digits);
    catch (Exception) return fallback;
}

private bool authenticate(HTTPServerRequest request, out ThreadAuth auth)
{
    auto accountID = parseInteger(field(request, "accountID"));
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (accountID <= 0 || gjp2.length != 40) return false;
    auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "1")) == 1) return false;
    expireRequests();
    auto profile = first("SELECT modLevel FROM profiles WHERE accountID=?", accountID);
    auth.accountID = accountID;
    auth.modLevel = profile is null ? 0 : integer(profile.get("modLevel", "0"));
    return true;
}

private void expireRequests()
{
    auto expiredBefore = now() - requestTtl;
    auto expired = query("SELECT DISTINCT t.threadID FROM threads t JOIN thread_members m ON m.threadID=t.threadID " ~
        "WHERE t.isDM=1 AND m.status=0 AND m.invitedAt>0 AND m.invitedAt<=?", expiredBefore);
    execute("BEGIN");
    try {
        foreach (thread; expired) {
            auto id = integer(thread.get("threadID", "0"));
            execute("DELETE FROM thread_messages WHERE threadID=?", id);
            execute("DELETE FROM thread_members WHERE threadID=?", id);
            execute("DELETE FROM threads WHERE threadID=?", id);
        }
        execute("DELETE FROM thread_members WHERE status=0 AND invitedAt>0 AND invitedAt<=? " ~
            "AND threadID IN (SELECT threadID FROM threads WHERE isDM=0)", expiredBefore);
        execute("COMMIT");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
    }
}

private string encode(string value)
{
    return Base64.encode(cast(ubyte[])value.dup).idup;
}

private bool decode(string value, out string output, bool allowEmpty = false)
{
    if (!value.length && allowEmpty) {
        output = "";
        return true;
    }
    if (!isURLBase64(value)) return false;
    auto normalized = value.replace("-", "+").replace("_", "/");
    while (normalized.length % 4) normalized ~= "=";
    try {
        output = cast(string)Base64.decode(normalized);
        return true;
    } catch (Exception) {
        return false;
    }
}

private Record* profile(long accountID)
{
    return first("SELECT p.*,a.isDisabled FROM profiles p JOIN accounts a ON a.accountID=p.accountID " ~
        "WHERE p.accountID=?", accountID);
}

private Record* threadProfile(long accountID)
{
    if (accountID != systemAccountID) return profile(accountID);
    auto row = cast(Record*)GC.malloc(Record.sizeof);
    *row = [
        "accountID": systemAccountID.to!string, "userName": systemAccountName, "stars": "0",
        "demons": "0", "creatorPoints": "0", "icon": "0", "color1": "0", "color2": "0",
        "color3": "0", "coins": "0", "userCoins": "0", "iconType": "0", "special": "0",
        "diamonds": "0", "moons": "0", "modLevel": "0", "mS": "0"
    ];
    return row;
}

private bool isFriend(long a, long b)
{
    return first("SELECT 1 FROM friendships WHERE (person1=? AND person2=?) OR (person1=? AND person2=?)",
        a, b, b, a) !is null;
}

private bool isBlocked(long a, long b)
{
    return first("SELECT 1 FROM blocks WHERE (person1=? AND person2=?) OR (person1=? AND person2=?)",
        a, b, b, a) !is null;
}

private bool canInvite(long accountID, long targetID)
{
    if (!targetID || accountID == targetID || isBlocked(accountID, targetID)) return false;
    auto account = first("SELECT isDisabled FROM accounts WHERE accountID=?", targetID);
    auto target = profile(targetID);
    if (account is null || target is null || integer(account.get("isDisabled", "1")) == 1) return false;
    auto setting = integer(target.get("gF", "0"));
    auto modLevel = integer(target.get("modLevel", "0"));
    return setting != 2 && !((setting == 1 || (setting == 0 && modLevel == 0)) && !isFriend(accountID, targetID));
}

private bool canStartDM(long accountID, long targetID)
{
    if (!targetID || accountID == targetID || isBlocked(accountID, targetID)) return false;
    auto account = first("SELECT isDisabled FROM accounts WHERE accountID=?", targetID);
    auto target = profile(targetID);
    if (account is null || target is null || integer(account.get("isDisabled", "1")) == 1) return false;
    auto setting = integer(target.get("mS", "0"));
    auto modLevel = integer(target.get("modLevel", "0"));
    return setting != 2 && !((setting == 1 || (setting == 0 && modLevel == 0)) && !isFriend(accountID, targetID));
}

private Record* threadAccess(long threadID, long accountID)
{
    return first("SELECT t.*,m.status,m.invitedBy,m.invitedAt,m.joinedAt,m.lastReadMessageID," ~
        "m.clearedBeforeID,m.removedAtMessageID,m.ignoredInvite,m.muted,m.pinned,m.hidden " ~
        "FROM threads t JOIN thread_members m ON m.threadID=t.threadID " ~
        "WHERE t.threadID=? AND m.accountID=?", threadID, accountID);
}

private long addMessage(long threadID, long accountID, string content, bool system = false)
{
    execute("INSERT INTO thread_messages(threadID,accountID,content,timestamp,isSystem) VALUES(?,?,?,?,?)",
        threadID, accountID, content, now(), system ? 1 : 0);
    auto id = lastInsertRowid();
    execute("UPDATE threads SET updatedAt=?,mv=mv+1 WHERE threadID=?", now(), threadID);
    return id;
}

private long addSystemMessage(long threadID, int type, long user1ID, long user2ID = 0)
{
    auto user1 = user1ID ? first("SELECT userName FROM accounts WHERE accountID=?", user1ID) : null;
    auto user2 = user2ID ? first("SELECT userName FROM accounts WHERE accountID=?", user2ID) : null;
    auto content = encode(type.to!string ~ "," ~ (user1ID ? user1ID.to!string : "") ~ "," ~
        (user1 is null ? "" : user1.get("userName", "")) ~ "," ~
        (user2ID ? user2ID.to!string : "") ~ "," ~ (user2 is null ? "" : user2.get("userName", "")));
    return addMessage(threadID, 0, content, true);
}

private Record* latestMessage(long threadID)
{
    return first("SELECT * FROM thread_messages WHERE threadID=? ORDER BY messageID DESC LIMIT 1", threadID);
}

private string iconLoadout(Record row)
{
    immutable int[11] keys = [21, 22, 23, 24, 25, 26, 28, 43, 48, 53, 54];
    immutable string[11] columns = ["accIcon", "accShip", "accBall", "accBird", "accDart",
        "accRobot", "accGlow", "accSpider", "accExplosion", "accSwing", "accJetpack"];
    string[] result;
    foreach (i; 0 .. keys.length) result ~= keys[i].to!string ~ ":" ~ row.get(columns[i], "0");
    return result.join(":");
}

private string serializeUser(Record* person, long friendsSince = 0)
{
    if (person is null) return "";
    double points;
    try points = to!double(person.get("creatorPoints", "0"));
    catch (Exception) points = 0;
    import std.math : round;
    auto id = integer(person.get("accountID", "0"));
    return "1:" ~ person.get("userName", "") ~ ":2:" ~ (id + 1).to!string ~
        ":3:" ~ person.get("stars", "0") ~ ":4:" ~ person.get("demons", "0") ~
        ":8:" ~ (cast(long)round(points)).to!string ~ ":9:" ~ person.get("icon", "0") ~
        ":10:" ~ person.get("color1", "0") ~ ":11:" ~ person.get("color2", "0") ~
        ":13:" ~ person.get("coins", "0") ~ ":14:" ~ person.get("iconType", "0") ~
        ":15:" ~ person.get("special", "0") ~ ":16:" ~ id.to!string ~ ":17:" ~
        person.get("userCoins", "0") ~ ":41:0:46:" ~ person.get("diamonds", "0") ~
        ":51:" ~ person.get("color3", "0") ~ ":52:" ~ person.get("moons", "0") ~
        ":64:" ~ friendsSince.to!string ~ ":" ~ iconLoadout(*person);
}

private string serializeFormer(Record* person)
{
    if (person is null) return "";
    auto id = integer(person.get("accountID", "0"));
    return id.to!string ~ ":" ~ (id + 1).to!string ~ ":" ~ encode(person.get("userName", "")) ~
        ":" ~ person.get("icon", "0") ~ ":" ~ person.get("color1", "0") ~ ":" ~
        person.get("color2", "0") ~ ":" ~ person.get("color3", "0") ~ ":" ~
        person.get("iconType", "0") ~ ":" ~ person.get("special", "0");
}

private string serializeInvite(Record member)
{
    auto id = integer(member.get("accountID", "0"));
    auto person = profile(id);
    if (person is null) return "";
    immutable string[11] columns = ["accIcon", "accShip", "accBall", "accBird", "accDart",
        "accRobot", "accGlow", "accSpider", "accExplosion", "accSwing", "accJetpack"];
    string[] values = [id.to!string, (id + 1).to!string, encode(person.get("userName", "")),
        member.get("invitedBy", "0"), person.get("icon", "0"), person.get("color1", "0"),
        person.get("color2", "0"), person.get("color3", "0"), person.get("iconType", "0"),
        person.get("special", "0"), person.get("stars", "0"), person.get("moons", "0"),
        person.get("demons", "0"), person.get("coins", "0"), person.get("userCoins", "0"),
        person.get("diamonds", "0"), member.get("invitedAt", "0")];
    foreach (column; columns) values ~= person.get(column, "0");
    return values.join(":");
}

private string serializeMessage(Record message)
{
    return message.get("messageID", "0") ~ ":" ~ message.get("accountID", "0") ~ ":" ~
        message.get("content", "") ~ ":" ~ message.get("timestamp", "0") ~ ":0";
}

private long counterpartID(Record thread, long accountID)
{
    if (integer(thread.get("isDM", "0")) == 0) return 0;
    auto result = first("SELECT accountID FROM thread_members WHERE threadID=? AND accountID!=? AND status IN (0,1)",
        integer(thread.get("threadID", "0")), accountID);
    return result is null ? 0 : integer(result.get("accountID", "0"));
}

private int clientStatus(Record thread, long accountID, long targetID, Record* target)
{
    auto status = integer(thread.get("status", "0"));
    auto owner = integer(thread.get("ownerID", "0"));
    auto isDM = integer(thread.get("isDM", "0")) == 1;
    auto other = isDM ? first("SELECT status FROM thread_members WHERE threadID=? AND accountID=?",
        integer(thread.get("threadID", "0")), targetID) : null;
    if (!isDM && status == 2) return 8;
    if (isDM && owner == accountID && (status == 0 || (other !is null && integer(other.get("status", "0")) == 0))) return 2;
    if (isDM && status == 1 && owner != accountID && targetID == owner &&
        other !is null && integer(other.get("status", "0")) == 0) return 0;
    if (target !is null) {
        if (isBlocked(accountID, targetID)) return 7;
        auto messageSetting = integer(target.get("mS", "0"));
        if (messageSetting == 2) return 5;
        if ((messageSetting == 1 || (messageSetting == 0 && integer(target.get("modLevel", "0")) == 0)) &&
            !isFriend(accountID, targetID)) return 4;
    }
    return 0;
}

private string serializeMetadata(Record thread, long memberCount, long accountID)
{
    auto targetID = counterpartID(thread, accountID);
    auto target = targetID ? threadProfile(targetID) : null;
    auto status = clientStatus(thread, accountID, targetID, target);
    return thread.get("threadID", "0") ~ ":" ~ thread.get("invitePermission", "0") ~ ":" ~
        memberCount.to!string ~ ":" ~ encode(thread.get("description", "")) ~ ":" ~
        thread.get("mv", "0") ~ ":0:0:0:" ~ encode(thread.get("title", "")) ~ ":" ~
        thread.get("locked", "0") ~ ":" ~ status.to!string;
}

private string serializeThread(Record thread, long accountID)
{
    auto threadID = integer(thread.get("threadID", "0"));
    auto last = latestMessage(threadID);
    auto targetID = counterpartID(thread, accountID);
    auto target = targetID ? threadProfile(targetID) : null;
    auto memberRows = query("SELECT accountID FROM thread_members WHERE threadID=? AND status=1 ORDER BY joinedAt,accountID", threadID);
    auto lastSenderID = last is null ? 0 : integer(last.get("accountID", "0"));
    auto lastSender = lastSenderID && lastSenderID != systemAccountID ?
        first("SELECT userName FROM accounts WHERE accountID=?", lastSenderID) : null;
    auto senderName = lastSenderID == systemAccountID ? systemAccountName :
        (lastSender is null ? "" : lastSender.get("userName", ""));
    long unread;
    if (integer(thread.get("muted", "0")) == 0 && last !is null) {
        auto unreadRow = first("SELECT COUNT(*) AS count FROM thread_messages WHERE threadID=? AND messageID>? " ~
            "AND accountID!=? AND (?=0 OR messageID<=?)",
            threadID, max(integer(thread.get("lastReadMessageID", "0")), integer(thread.get("clearedBeforeID", "0"))),
            accountID, integer(thread.get("status", "0")) == 2 ? 1 : 0,
            integer(thread.get("removedAtMessageID", "0")));
        if (unreadRow !is null) unread = integer(unreadRow.get("count", "0"));
    }
    auto status = clientStatus(thread, accountID, targetID, target);
    auto lastTime = last is null ? integer(thread.get("updatedAt", "0")) : integer(last.get("timestamp", "0"));
    auto isDM = integer(thread.get("isDM", "0")) == 1;
    return thread.get("threadID", "0") ~ ":" ~ targetID.to!string ~ ":" ~
        (target is null ? "" : encode(target.get("userName", ""))) ~ ":" ~
        (isDM ? "" : encode(thread.get("title", ""))) ~ ":" ~ unread.to!string ~ ":" ~
        lastSenderID.to!string ~ ":" ~ relativeTime(lastTime) ~ ":" ~ memberRows.length.to!string ~
        ":" ~ (senderName.length ? encode(senderName) : "") ~ ":" ~ thread.get("ownerID", "0") ~
        ":" ~ thread.get("muted", "0") ~ ":" ~ thread.get("invitePermission", "0") ~
        ":" ~ (isDM ? "1" : "0") ~ ":0:" ~ thread.get("pinned", "0") ~
        ":" ~ (target is null ? "0" : target.get("icon", "0")) ~
        ":" ~ (target is null ? "0" : target.get("color1", "0")) ~
        ":" ~ (target is null ? "0" : target.get("color2", "0")) ~
        ":" ~ (target is null ? "0" : target.get("color3", "0")) ~
        ":" ~ (target is null ? "0" : target.get("iconType", "0")) ~
        ":" ~ (target is null ? "0" : target.get("special", "0")) ~
        ":" ~ (isDM ? "" : encode(thread.get("description", ""))) ~
        ":" ~ (isDM ? "" : thread.get("emote", "")) ~ ":" ~ lastTime.to!string ~
        ":" ~ (target is null ? "0" : target.get("modLevel", "0")) ~ ":" ~ status.to!string;
}

private void getThreads(HTTPServerRequest request, HTTPServerResponse response, ThreadAuth auth)
{
    auto page = parseInteger(field(request, "page"));
    auto filter = parseInteger(field(request, "filter"));
    if (page < 0 || filter < 0 || filter > 2 || page > long.max / pageSize) return text(response, "-1");
    auto offset = page * pageSize;
    auto rows = query("SELECT t.*,m.status,m.lastReadMessageID,m.clearedBeforeID,m.removedAtMessageID,m.muted,m.pinned " ~
        "FROM threads t JOIN thread_members m ON m.threadID=t.threadID WHERE m.accountID=? " ~
        "AND (m.status=1 OR (t.isDM=1 AND m.status=0 AND t.ownerID=m.accountID) OR (t.isDM=0 AND m.status=2)) " ~
        "AND m.hidden=0 AND (?=0 OR (?=1 AND t.isDM=1) OR (?=2 AND t.isDM=0)) " ~
        "ORDER BY m.pinned DESC,t.updatedAt DESC,t.threadID DESC", auth.accountID, filter, filter, filter);
    auto userField = field(request, "user");
    string[] users;
    if (userField.length)
        foreach (id; userField.split(",")) {
            auto value = parseInteger(id);
            if (value) users ~= value.to!string;
        }
    Record[] filtered;
    foreach (thread; rows) {
        bool include = true;
        if (users.length) {
            auto active = query("SELECT accountID FROM thread_members WHERE threadID=? AND status=1",
                integer(thread.get("threadID", "0")));
            foreach (user; users) {
                bool found;
                foreach (member; active)
                    if (member.get("accountID", "") == user) found = true;
                if (!found) include = false;
            }
        }
        if (include) filtered ~= thread;
    }
    auto invitesRow = first("SELECT COUNT(*) AS count FROM thread_members m JOIN threads t ON t.threadID=m.threadID " ~
        "WHERE m.accountID=? AND m.status=0 AND m.ignoredInvite=0 AND (t.isDM=0 OR t.ownerID!=m.accountID)", auth.accountID);
    string[] output;
    if (offset < filtered.length)
        foreach (i; offset .. (offset + pageSize < filtered.length ? offset + pageSize : filtered.length))
            output ~= serializeThread(filtered[i], auth.accountID);
    text(response, (output.length ? output.join("|") : "none") ~ "#" ~ filtered.length.to!string ~
        ":" ~ offset.to!string ~ ":" ~ pageSize.to!string ~ ":" ~
        (invitesRow is null ? "0" : invitesRow.get("count", "0")) ~ ":60");
}

private void getInvites(HTTPServerResponse response, ThreadAuth auth)
{
    auto invites = query("SELECT t.*,m.invitedBy,m.invitedAt,m.ignoredInvite,m.muted FROM thread_members m " ~
        "JOIN threads t ON t.threadID=m.threadID WHERE m.accountID=? AND m.status=0 " ~
        "AND (t.isDM=0 OR (m.ignoredInvite=0 AND t.ownerID!=m.accountID)) " ~
        "ORDER BY m.invitedAt DESC,t.threadID DESC", auth.accountID);
    string[] result;
    foreach (invite; invites) {
        auto inviterID = integer(invite.get("invitedBy", "0"));
        auto inviter = first("SELECT userName FROM accounts WHERE accountID=?", inviterID);
        if (inviter is null) continue;
        auto last = latestMessage(integer(invite.get("threadID", "0")));
        auto inviterProfile = profile(inviterID);
        auto isDM = integer(invite.get("isDM", "0")) == 1;
        auto memberCount = isDM ? 0 : query("SELECT COUNT(*) AS count FROM thread_members WHERE threadID=? AND status=1",
            integer(invite.get("threadID", "0")))[0].get("count", "0").to!long;
        auto requestMessage = isDM ? first("SELECT content FROM thread_messages WHERE threadID=? AND accountID=? " ~
            "AND isSystem=0 ORDER BY messageID LIMIT 1", integer(invite.get("threadID", "0")), inviterID) : null;
        result ~= invite.get("threadID", "0") ~ ":" ~ inviterID.to!string ~ ":" ~ encode(inviter.get("userName", "")) ~
            ":" ~ (isDM ? "" : encode(invite.get("title", ""))) ~ ":" ~ (isDM ? "0" : memberCount.to!string) ~
            ":" ~ relativeTime(integer(invite.get("invitedAt", "0"))) ~ ":" ~
            relativeTime(last is null ? integer(invite.get("createdAt", "0")) : integer(last.get("timestamp", "0"))) ~
            ":" ~ (requestMessage is null ? "" : requestMessage.get("content", "")) ~
            ":" ~ (isDM ? "" : encode(invite.get("description", ""))) ~ ":" ~ (isDM ? "1" : "0") ~
            ":" ~ invite.get("muted", "0") ~ ":" ~ (inviterProfile is null ? "0" : inviterProfile.get("icon", "0")) ~
            ":" ~ invite.get("ignoredInvite", "0") ~ ":" ~ (inviterProfile is null ? "0" : inviterProfile.get("color2", "0")) ~
            ":" ~ (inviterProfile is null ? "0" : inviterProfile.get("color3", "0")) ~
            ":" ~ (inviterProfile is null ? "0" : inviterProfile.get("iconType", "0")) ~
            ":" ~ (inviterProfile !is null && integer(inviterProfile.get("accGlow", "0")) == 1 ? "2" : "0") ~
            ":" ~ (inviterProfile is null ? "0" : inviterProfile.get("icon", "0")) ~
            ":" ~ (inviterProfile is null ? "0" : inviterProfile.get("color1", "0")) ~
            ":" ~ (isDM ? "" : invite.get("emote", "")) ~ ":" ~ invite.get("invitedAt", "0");
    }
    text(response, result.length ? result.join("|") : "none");
}

private void getMembers(HTTPServerRequest request, HTTPServerResponse response, ThreadAuth auth)
{
    auto threadID = parseInteger(field(request, "threadID"));
    auto access = threadAccess(threadID, auth.accountID);
    if (!threadID || access is null || integer(access.get("hidden", "0")) == 1) return text(response, "-1");
    auto members = query("SELECT accountID,joinedAt FROM thread_members WHERE threadID=? AND status=1 ORDER BY joinedAt,accountID", threadID);
    auto former = query("SELECT accountID FROM thread_members WHERE threadID=? AND status=2 ORDER BY joinedAt,accountID", threadID);
    auto invites = query("SELECT accountID,invitedBy,invitedAt FROM thread_members WHERE threadID=? AND status=0 ORDER BY invitedAt,accountID", threadID);
    string[] memberValues, formerValues, inviteValues;
    foreach (member; members)
        memberValues ~= serializeUser(threadProfile(integer(member.get("accountID", "0"))),
            integer(member.get("joinedAt", "0")));
    foreach (member; former)
        formerValues ~= serializeFormer(threadProfile(integer(member.get("accountID", "0"))));
    foreach (member; invites) inviteValues ~= serializeInvite(member);
    text(response, (memberValues.length ? memberValues.join("|") : "none") ~ "#" ~
        (formerValues.length ? formerValues.join("|") : "none") ~ "#" ~
        (inviteValues.length ? inviteValues.join("|") : "none"));
}

private void getMessages(HTTPServerRequest request, HTTPServerResponse response, ThreadAuth auth)
{
    auto threadID = parseInteger(field(request, "threadID"));
    auto beforeID = parseInteger(field(request, "beforeID"));
    auto afterID = parseInteger(field(request, "afterID"));
    auto aroundID = parseInteger(field(request, "aroundID"));
    if (!threadID) return text(response, "-1");
    auto access = threadAccess(threadID, auth.accountID);
    if (access is null || integer(access.get("hidden", "0")) == 1 ||
        (integer(access.get("status", "0")) == 0 && integer(access.get("isDM", "0")) == 0))
        return text(response, "-1");
    auto isDM = integer(access.get("isDM", "0")) == 1;
    if (isDM && integer(access.get("status", "0")) == 0 &&
        integer(access.get("ownerID", "0")) != auth.accountID) {
        execute("BEGIN");
        execute("UPDATE thread_members SET status=1,joinedAt=?,ignoredInvite=0 WHERE threadID=? AND accountID=?",
            now(), threadID, auth.accountID);
        execute("UPDATE thread_members SET status=0,joinedAt=0 WHERE threadID=? AND accountID=? AND status=1",
            threadID, integer(access.get("ownerID", "0")));
        execute("COMMIT");
        access = threadAccess(threadID, auth.accountID);
    }
    auto history = integer(access.get("clearedBeforeID", "0"));
    auto visible = integer(access.get("status", "0")) == 2 ?
        integer(access.get("removedAtMessageID", "0")) : long.max;
    Record[] messages;
    if (aroundID) {
        messages = query("SELECT * FROM thread_messages WHERE threadID=? AND messageID>? AND messageID<=? " ~
            "ORDER BY ABS(messageID-?),messageID LIMIT ?", threadID, history, visible, aroundID, messagePageSize);
        messages.sort!((a, b) => integer(a.get("messageID", "0")) < integer(b.get("messageID", "0")));
    } else if (afterID) {
        messages = query("SELECT * FROM thread_messages WHERE threadID=? AND messageID>? AND messageID>? AND messageID<=? " ~
            "ORDER BY messageID ASC LIMIT ?", threadID, history, afterID, visible, messagePageSize);
        if (!messages.length && integer(access.get("status", "0")) != 2) return text(response, "none");
    } else {
        auto cursor = beforeID ? beforeID : long.max;
        messages = query("SELECT * FROM thread_messages WHERE threadID=? AND messageID>? AND messageID<? AND messageID<=? " ~
            "ORDER BY messageID DESC LIMIT ?", threadID, history, cursor, visible, messagePageSize);
        messages.reverse;
    }
    auto members = query("SELECT accountID,joinedAt FROM thread_members WHERE threadID=? AND status=1 ORDER BY joinedAt,accountID", threadID);
    auto former = query("SELECT accountID FROM thread_members WHERE threadID=? AND status=2 ORDER BY joinedAt,accountID", threadID);
    auto invites = isDM ? [] : query("SELECT accountID,invitedBy,invitedAt FROM thread_members WHERE threadID=? AND status=0 ORDER BY invitedAt,accountID", threadID);
    string[] memberValues, formerValues, inviteValues, messageValues;
    foreach (member; members) memberValues ~= serializeUser(threadProfile(integer(member.get("accountID", "0"))), integer(member.get("joinedAt", "0")));
    foreach (member; former) formerValues ~= serializeFormer(threadProfile(integer(member.get("accountID", "0"))));
    foreach (member; invites) inviteValues ~= serializeInvite(member);
    foreach (message; messages) messageValues ~= serializeMessage(message);
    if ((integer(access.get("status", "0")) == 1 || isDM) && messages.length)
        execute("UPDATE thread_members SET lastReadMessageID=MAX(lastReadMessageID,?) WHERE threadID=? AND accountID=?",
            integer(messages[$ - 1].get("messageID", "0")), threadID, auth.accountID);
    auto memberCount = members.length;
    auto metadata = serializeMetadata(*access, memberCount, auth.accountID);
    auto removed = integer(access.get("status", "0")) == 2 ? access.get("removedAtMessageID", "0") : "0";
    text(response, (messageValues.length ? messageValues.join("|") : "none") ~ "#" ~
        (memberValues.length ? memberValues.join("|") : "none") ~ "#" ~
        (formerValues.length ? formerValues.join("|") : "none") ~ "#" ~
        (inviteValues.length ? inviteValues.join("|") : "none") ~ "#" ~ metadata ~ "#" ~ removed ~ "#3,1,10,50");
}

private void searchMessages(HTTPServerRequest request, HTTPServerResponse response, ThreadAuth auth)
{
    auto threadID = parseInteger(field(request, "threadID"));
    auto beforeID = parseInteger(field(request, "beforeID"));
    string keyword;
    if (!decode(field(request, "query"), keyword) || !threadID || !keyword.strip.length)
        return text(response, "-1");
    auto access = threadAccess(threadID, auth.accountID);
    if (access is null || integer(access.get("hidden", "0")) == 1 ||
        (integer(access.get("status", "0")) == 0 && integer(access.get("isDM", "0")) == 0))
        return text(response, "-1");
    auto history = integer(access.get("clearedBeforeID", "0"));
    auto visible = integer(access.get("status", "0")) == 2 ?
        integer(access.get("removedAtMessageID", "0")) : long.max;
    auto messages = beforeID
        ? query("SELECT * FROM thread_messages WHERE threadID=? AND messageID>? AND messageID<=? AND messageID<? ORDER BY messageID DESC",
            threadID, history, visible, beforeID)
        : query("SELECT * FROM thread_messages WHERE threadID=? AND messageID>? AND messageID<=? ORDER BY messageID DESC",
            threadID, history, visible);
    Record[] matches;
    foreach (message; messages) {
        if (integer(message.get("isSystem", "0")) == 1) continue;
        auto content = message.get("content", "");
        string decoded;
        try {
            auto padded = content;
            while (padded.length % 4) padded ~= "=";
            decoded = cast(string)Base64.decode(padded);
        } catch (Exception) {
            decoded = "";
        }
        if (decoded.toLower.canFind(keyword.toLower)) matches ~= message;
    }
    string[] output;
    foreach (i; 0 .. (matches.length < messagePageSize ? matches.length : messagePageSize))
        output ~= serializeMessage(matches[i]);
    auto pagesLeft = matches.length > messagePageSize ?
        (matches.length - messagePageSize + messagePageSize - 1) / messagePageSize : 0;
    text(response, (output.length ? output.join("|") : "none") ~ "#" ~ pagesLeft.to!string);
}

private long findDM(long accountID, long targetID)
{
    auto found = first("SELECT t.threadID FROM threads t JOIN thread_members sender ON sender.threadID=t.threadID " ~
        "AND sender.accountID=? AND sender.status IN (0,1) JOIN thread_members recipient ON recipient.threadID=t.threadID " ~
        "AND recipient.accountID=? AND recipient.status IN (0,1) WHERE t.isDM=1", accountID, targetID);
    return found is null ? 0 : integer(found.get("threadID", "0"));
}

private void sendMessage(HTTPServerRequest request, HTTPServerResponse response, ThreadAuth auth)
{
    auto bodyEncoded = field(request, "body");
    string body;
    auto threadID = parseInteger(field(request, "threadID"));
    auto isDM = parseInteger(field(request, "isDM")) == 1;
    if (!decode(bodyEncoded, body, true) || (!body.strip.length && (threadID || isDM)) || body.length > 4000)
        return text(response, "-1");
    immutable memberError = "##P##t=R3JvdXAgQ2hhdA==:b=WW91IGFyZSBubyBsb25nZXIgaW4gdGhpcyBncm91cCBjaGF0Lg==##P##-5";
    immutable emptyGroupError = "##P##t=RW1wdHkgR3JvdXAgQ2hhdA==:b=Tm9ib2R5IGVsc2UgaXMgaGVyZSB5ZXQuCllvdSBjYW4gY2hhdCBvbmNlIHNvbWVvbmUgPGNnPmpvaW5zPC9jPi4=##P##-1";
    immutable systemError = "##P##t=U3lzdGVtIE1lc3NhZ2Uh:b=WW91IDxjeT5jYW4ndCBzZW5kIG1lc3NhZ2VzIGhlcmU8L2M-ISBXaGVuIHlvdSdyZSBkb25lIHJlYWRpbmcgdGhpcyB0aHJlYWQsIGZlZWwgZnJlZSB0byA8Y3I-ZGVsZXRlPC9jPiBpdC4=##P##-5";
    execute("BEGIN");
    try {
        long currentID = threadID, invitedCount, messageID;
        bool newThread, messageRequest;
        if (!currentID) {
            if (isDM) {
                auto targetID = parseInteger(field(request, "toAccountID"));
                if (!targetID || targetID == auth.accountID) { execute("ROLLBACK"); return text(response, "-1"); }
                currentID = findDM(auth.accountID, targetID);
                if (!currentID && !canStartDM(auth.accountID, targetID)) { execute("ROLLBACK"); return text(response, "-1"); }
                if (!currentID) {
                    auto recipient = profile(targetID);
                    messageRequest = integer(recipient.get("mS", "0")) == 0 &&
                        integer(recipient.get("modLevel", "0")) > 0 && !isFriend(auth.accountID, targetID);
                    execute("INSERT INTO threads(isDM,ownerID,createdAt,updatedAt) VALUES(1,?,?,?)",
                        auth.accountID, now(), now());
                    currentID = lastInsertRowid();
                    execute("INSERT INTO thread_members(threadID,accountID,status,joinedAt) VALUES(?,?,1,?), (?,?,?, ?, ?, ?)",
                        currentID, auth.accountID, now(), currentID, targetID, messageRequest ? 0 : 1,
                        messageRequest ? auth.accountID : 0, messageRequest ? now() : 0,
                        messageRequest ? 0 : now());
                    newThread = true;
                }
            } else {
                string title, description, emote, targetsValue;
                if (!decode(field(request, "subject"), title, true) ||
                    !decode(field(request, "description"), description, true) ||
                    !decode(field(request, "emote"), emote, true) ||
                    !decode(field(request, "targets"), targetsValue, true) ||
                    !title.strip.length || title.length > 64 || description.length > 500) {
                    execute("ROLLBACK"); return text(response, "-1");
                }
                long[] targets;
                foreach (raw; targetsValue.split(",")) {
                    auto targetID = parseInteger(raw);
                    if (targetID && targetID != auth.accountID && !targets.canFind(targetID)) targets ~= targetID;
                }
                if (!targets.length || targets.length > 50) { execute("ROLLBACK"); return text(response, "-1"); }
                foreach (targetID; targets)
                    if (!canInvite(auth.accountID, targetID)) { execute("ROLLBACK"); return text(response, "-1"); }
                execute("INSERT INTO threads(title,description,emote,ownerID,createdAt,updatedAt) VALUES(?,?,?,?,?,?)",
                    title, description, emote, auth.accountID, now(), now());
                currentID = lastInsertRowid();
                execute("INSERT INTO thread_members(threadID,accountID,status,joinedAt) VALUES(?,?,1,?)",
                    currentID, auth.accountID, now());
                foreach (targetID; targets) {
                    execute("INSERT INTO thread_members(threadID,accountID,status,invitedBy,invitedAt) VALUES(?,?,0,?,?)",
                        currentID, targetID, auth.accountID, now());
                    messageID = addSystemMessage(currentID, 6, auth.accountID, targetID);
                }
                invitedCount = targets.length;
                newThread = true;
            }
        } else {
            auto access = threadAccess(currentID, auth.accountID);
            if (access is null || integer(access.get("hidden", "0")) == 1) {
                execute("ROLLBACK"); return text(response, memberError);
            }
            auto ownerID = integer(access.get("ownerID", "0"));
            auto status = integer(access.get("status", "0"));
            auto dm = integer(access.get("isDM", "0")) == 1;
            if (dm && ownerID == systemAccountID) { execute("ROLLBACK"); return text(response, systemError); }
            if (dm && ownerID == auth.accountID) {
                if (status == 0 || first("SELECT 1 FROM thread_members WHERE threadID=? AND accountID!=? AND status=0",
                    currentID, auth.accountID) !is null) { execute("ROLLBACK"); return text(response, "-1"); }
            }
            if (status != 1) {
                if (!dm || status != 0 || !body.strip.length) { execute("ROLLBACK"); return text(response, "-1"); }
                execute("UPDATE thread_members SET status=1,joinedAt=? WHERE threadID=? AND accountID=?", now(), currentID, auth.accountID);
            }
            if (integer(access.get("locked", "0")) == 1 && auth.accountID != ownerID && auth.modLevel < 1) {
                execute("ROLLBACK"); return text(response, "-1");
            }
            if (dm && status == 1 && first("SELECT accountID FROM thread_members WHERE threadID=? AND status IN (0,1) AND accountID!=?",
                currentID, auth.accountID) is null) { execute("ROLLBACK"); return text(response, "-1"); }
        }
        if (body.strip.length) {
            auto thread = first("SELECT isDM,ownerID FROM threads WHERE threadID=?", currentID);
            if (thread !is null && integer(thread.get("isDM", "0")) == 0) {
                auto memberCount = first("SELECT COUNT(*) AS count FROM thread_members WHERE threadID=? AND status=1", currentID);
                if (integer(memberCount.get("count", "0")) <= 1) {
                    execute("ROLLBACK"); return text(response, emptyGroupError);
                }
            }
            auto sent = first("SELECT COUNT(*) AS count FROM thread_messages WHERE accountID=? AND timestamp>?",
                auth.accountID, now() - 60);
            if (integer(sent.get("count", "0")) >= 20) { execute("ROLLBACK"); return text(response, "-1"); }
            auto latest = latestMessage(currentID);
            auto historyCursor = latest is null ? 0 : integer(latest.get("messageID", "0"));
            messageID = addMessage(currentID, auth.accountID, bodyEncoded);
            if (thread !is null && integer(thread.get("isDM", "0")) == 1) {
                execute("UPDATE thread_members SET hidden=0,clearedBeforeID=MAX(clearedBeforeID,?),lastReadMessageID=MAX(lastReadMessageID,?) " ~
                    "WHERE threadID=? AND accountID!=? AND status=1 AND hidden=1", historyCursor, historyCursor, currentID, auth.accountID);
                if (auth.accountID != integer(thread.get("ownerID", "0")))
                    execute("UPDATE thread_members SET status=1,hidden=0 WHERE threadID=? AND accountID=? AND status=0",
                        currentID, integer(thread.get("ownerID", "0")));
            }
        }
        execute("COMMIT");
        if (newThread && isDM) return text(response, currentID.to!string ~ ":" ~ messageID.to!string ~ ":" ~ (messageRequest ? "1" : "0"));
        if (newThread) return text(response, currentID.to!string ~ ":" ~ messageID.to!string ~ ":" ~ invitedCount.to!string ~ ":0");
        text(response, currentID.to!string ~ ":" ~ messageID.to!string);
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private void updateThread(HTTPServerRequest request, HTTPServerResponse response, ThreadAuth auth)
{
    auto mode = parseInteger(field(request, "mode"), -1);
    string value;
    if (!decode(field(request, "value"), value, true)) return text(response, "-1");
    auto requestedID = parseInteger(field(request, "threadID"));
    auto threadID = requestedID ? requestedID : (mode == 1 ? parseInteger(value) : 0);
    if (![1L,2L,3L,4L,5L,6L,7L,8L,9L,10L,11L,12L,13L,14L,15L,16L,18L].canFind(mode) ||
        (mode != 3 && !threadID)) return text(response, "-1");
    if (mode == 18) {
        auto exists = first("SELECT 1 FROM threads WHERE threadID=?", threadID);
        auto member = first("SELECT status FROM thread_members WHERE threadID=? AND accountID=?", threadID, auth.accountID);
        if (exists is null || member is null || integer(member.get("status", "0")) != 2) return text(response, "-1");
        execute("DELETE FROM thread_members WHERE threadID=? AND accountID=?", threadID, auth.accountID);
        return text(response, "1");
    }
    if (mode == 3) {
        execute("BEGIN");
        long[] ids;
        foreach (id; value.split(",")) {
            auto thread = parseInteger(id);
            if (thread) ids ~= thread;
        }
        foreach (id; ids) {
            auto access = threadAccess(id, auth.accountID);
            if (access is null || integer(access.get("status", "0")) != 1) continue;
            auto latest = latestMessage(id);
            execute("UPDATE thread_members SET lastReadMessageID=? WHERE threadID=? AND accountID=?",
                latest is null ? 0 : integer(latest.get("messageID", "0")), id, auth.accountID);
        }
        execute("COMMIT");
        return text(response, ids.length ? "1" : "-1");
    }
    auto access = threadAccess(threadID, auth.accountID);
    if (access is null || integer(access.get("hidden", "0")) == 1) return text(response, "-1");
    auto owner = integer(access.get("ownerID", "0")) == auth.accountID;
    auto moderator = auth.modLevel > 0;
    auto isDM = integer(access.get("isDM", "0")) == 1;
    auto status = integer(access.get("status", "0"));
    auto latest = latestMessage(threadID);
    auto latestID = latest is null ? 0 : integer(latest.get("messageID", "0"));
    execute("BEGIN");
    bool success;
    string responseValue = "1";
    if (mode == 1) {
        if (isDM && integer(access.get("ownerID", "0")) == systemAccountID) {
            execute("DELETE FROM thread_messages WHERE threadID=?", threadID);
            execute("DELETE FROM thread_members WHERE threadID=?", threadID);
            execute("DELETE FROM threads WHERE threadID=?", threadID);
        } else execute("UPDATE thread_members SET clearedBeforeID=?,lastReadMessageID=?,hidden=1 WHERE threadID=? AND accountID=?",
            latestID, latestID, threadID, auth.accountID);
        success = true;
    } else if (mode == 2) {
        value = value.strip;
        if (!isDM && owner && value.length && value.length <= 64) {
            execute("UPDATE threads SET title=? WHERE threadID=?", value, threadID);
            addSystemMessage(threadID, 8, auth.accountID);
            success = true;
        }
    } else if (mode == 4) {
        auto invitePermission = integer(access.get("invitePermission", "0"));
        if (!isDM && status == 1 && integer(access.get("locked", "0")) == 0 &&
            (invitePermission != 1 || owner || moderator)) {
            auto rawTargets = value.split(",");
            long[] targets;
            bool valid = value.length > 0;
            foreach (raw; rawTargets) {
                long target;
                if (!allDigits(raw, target)) { valid = false; break; }
                if (target != auth.accountID && !targets.canFind(target)) targets ~= target;
            }
            if (valid && targets.length && targets.length <= 50) {
                success = true;
                long[] invited;
                foreach (target; targets) {
                    if (!canInvite(auth.accountID, target)) { success = false; break; }
                }
                if (success) foreach (target; targets) {
                    auto existing = first("SELECT status FROM thread_members WHERE threadID=? AND accountID=?", threadID, target);
                    if (existing !is null && integer(existing.get("status", "0")) != 2 && integer(existing.get("status", "0")) != 3) continue;
                    auto history = latestMessage(threadID);
                    auto historyID = history is null ? 0 : integer(history.get("messageID", "0"));
                    if (existing !is null)
                        execute("UPDATE thread_members SET status=0,invitedBy=?,invitedAt=?,joinedAt=0,lastReadMessageID=?," ~
                            "clearedBeforeID=?,ignoredInvite=0,hidden=0 WHERE threadID=? AND accountID=?",
                            auth.accountID, now(), historyID, historyID, threadID, target);
                    else execute("INSERT INTO thread_members(threadID,accountID,status,invitedBy,invitedAt,lastReadMessageID,clearedBeforeID) " ~
                        "VALUES(?,?,0,?,?,?,?)", threadID, target, auth.accountID, now(), historyID, historyID);
                    auto invitation = addSystemMessage(threadID, 6, auth.accountID, target);
                    if (existing !is null)
                        execute("UPDATE thread_members SET lastReadMessageID=?,clearedBeforeID=? WHERE threadID=? AND accountID=?",
                            invitation, invitation, threadID, target);
                    invited ~= target;
                }
                if (success) responseValue = invited.length ? ":" ~ invited.map!(a => a.to!string).join(":") ~ ":" : "-1";
            }
        }
    } else if (mode == 5) {
        if (status == 1) {
            auto remaining = first("SELECT COUNT(*) AS count FROM thread_members WHERE threadID=? AND status=1 AND accountID!=?",
                threadID, auth.accountID);
            if (isDM && integer(access.get("ownerID", "0")) == systemAccountID) {
                execute("DELETE FROM thread_messages WHERE threadID=?", threadID);
                execute("DELETE FROM thread_members WHERE threadID=?", threadID);
                execute("DELETE FROM threads WHERE threadID=?", threadID);
            } else if (integer(remaining.get("count", "0")) == 0) {
                execute("DELETE FROM thread_messages WHERE threadID=?", threadID);
                execute("DELETE FROM thread_members WHERE threadID=?", threadID);
                execute("DELETE FROM threads WHERE threadID=?", threadID);
            } else {
                execute("UPDATE thread_members SET status=3,removedAtMessageID=?,clearedBeforeID=MAX(clearedBeforeID,?)," ~
                    "lastReadMessageID=MAX(lastReadMessageID,?),hidden=1 WHERE threadID=? AND accountID=?",
                    latestID, latestID, latestID, threadID, auth.accountID);
                if (!isDM) {
                    auto left = addSystemMessage(threadID, 3, auth.accountID);
                    execute("UPDATE thread_members SET removedAtMessageID=? WHERE threadID=? AND accountID=?", left, threadID, auth.accountID);
                }
                if (owner) {
                    auto successor = first("SELECT accountID FROM thread_members WHERE threadID=? AND status=1 ORDER BY joinedAt,accountID LIMIT 1", threadID);
                    if (successor !is null) {
                        auto successorID = integer(successor.get("accountID", "0"));
                        execute("UPDATE threads SET ownerID=?,updatedAt=? WHERE threadID=?", successorID, now(), threadID);
                        addSystemMessage(threadID, 5, 0, successorID);
                    } else execute("UPDATE threads SET ownerID=0,locked=1 WHERE threadID=?", threadID);
                }
            }
            success = true;
        }
    } else if (mode == 6) {
        auto targetID = parseInteger(value);
        auto target = first("SELECT status FROM thread_members WHERE threadID=? AND accountID=?", threadID, targetID);
        if (!isDM && status == 1 && target !is null && integer(target.get("status", "0")) == 1 &&
            targetID != auth.accountID && (owner || moderator)) {
            execute("UPDATE thread_members SET status=2,removedAtMessageID=? WHERE threadID=? AND accountID=?", latestID, threadID, targetID);
            auto kicked = addSystemMessage(threadID, 4, auth.accountID, targetID);
            execute("UPDATE thread_members SET removedAtMessageID=? WHERE threadID=? AND accountID=?", kicked, threadID, targetID);
            if (targetID == integer(access.get("ownerID", "0"))) {
                auto successor = first("SELECT accountID FROM thread_members WHERE threadID=? AND status=1 ORDER BY joinedAt,accountID LIMIT 1", threadID);
                if (successor is null) {
                    execute("DELETE FROM thread_messages WHERE threadID=?", threadID);
                    execute("DELETE FROM thread_members WHERE threadID=?", threadID);
                    execute("DELETE FROM threads WHERE threadID=?", threadID);
                } else {
                    auto successorID = integer(successor.get("accountID", "0"));
                    execute("UPDATE threads SET ownerID=? WHERE threadID=?", successorID, threadID);
                    addSystemMessage(threadID, 5, auth.accountID, successorID);
                }
            }
            success = true;
        }
    } else if (mode == 7) {
        auto targetID = parseInteger(value);
        auto target = first("SELECT status FROM thread_members WHERE threadID=? AND accountID=?", threadID, targetID);
        if (!isDM && owner && target !is null && integer(target.get("status", "0")) == 1 && targetID != auth.accountID) {
            execute("UPDATE threads SET ownerID=? WHERE threadID=?", targetID, threadID);
            addSystemMessage(threadID, 5, auth.accountID, targetID);
            success = true;
        }
    } else if (mode == 8) {
        if (status == 0) {
            execute("UPDATE thread_members SET status=1,joinedAt=?,ignoredInvite=0,hidden=0 WHERE threadID=? AND accountID=?",
                now(), threadID, auth.accountID);
            if (isDM) {
                if (moderator && integer(access.get("ownerID", "0")) != auth.accountID)
                    execute("UPDATE thread_members SET status=0,joinedAt=0 WHERE threadID=? AND accountID=? AND status=1",
                        threadID, integer(access.get("ownerID", "0")));
            } else addSystemMessage(threadID, 2, integer(access.get("invitedBy", "0")), auth.accountID);
            success = true;
        }
    } else if (mode == 9) {
        if (status == 0) {
            execute("UPDATE thread_members SET ignoredInvite=1,hidden=? WHERE threadID=? AND accountID=?",
                isDM ? 1 : 0, threadID, auth.accountID);
            success = true;
        }
    } else if (mode == 10) {
        if (status == 1 && (value == "0" || value == "1")) {
            execute("UPDATE thread_members SET muted=? WHERE threadID=? AND accountID=?", to!int(value), threadID, auth.accountID);
            success = true;
        }
    } else if (mode == 11) {
        auto targetID = parseInteger(value);
        auto target = first("SELECT status,invitedBy FROM thread_members WHERE threadID=? AND accountID=?", threadID, targetID);
        if (isDM) {
            if ((status == 0 || status == 1) && owner && target !is null &&
                (integer(target.get("status", "0")) == 0 || integer(target.get("status", "0")) == 1) &&
                targetID != auth.accountID && !(status == 1 && integer(target.get("status", "0")) == 1)) {
                execute("DELETE FROM thread_messages WHERE threadID=?", threadID);
                execute("DELETE FROM thread_members WHERE threadID=?", threadID);
                execute("DELETE FROM threads WHERE threadID=?", threadID);
                success = true;
            }
        } else if (target !is null && integer(target.get("status", "0")) == 0 &&
            (owner || integer(target.get("invitedBy", "0")) == auth.accountID || moderator)) {
            execute("DELETE FROM thread_members WHERE threadID=? AND accountID=?", threadID, targetID);
            execute("UPDATE threads SET updatedAt=?,mv=mv+1 WHERE threadID=?", now(), threadID);
            success = true;
        }
    } else if (mode == 12) {
        auto messageID = parseInteger(value);
        auto message = first("SELECT accountID FROM thread_messages WHERE messageID=? AND threadID=?", messageID, threadID);
        if (message !is null && (owner || moderator || integer(message.get("accountID", "0")) == auth.accountID)) {
            success = execute("DELETE FROM thread_messages WHERE messageID=? AND threadID=?", messageID, threadID) == 1;
            if (success) execute("UPDATE threads SET updatedAt=?,mv=mv+1 WHERE threadID=?", now(), threadID);
        }
    } else if (mode == 13) {
        if (!isDM && owner && (value == "0" || value == "1")) {
            execute("UPDATE threads SET invitePermission=?,updatedAt=?,mv=mv+1 WHERE threadID=?",
                to!int(value), now(), threadID);
            success = true;
        }
    } else if (mode == 14) {
        if (!isDM && owner && value.length <= 500) {
            execute("UPDATE threads SET description=? WHERE threadID=?", value, threadID);
            addSystemMessage(threadID, 7, auth.accountID);
            success = true;
        }
    } else if (mode == 15) {
        if (status == 1 && (value == "0" || value == "1")) {
            execute("UPDATE thread_members SET pinned=? WHERE threadID=? AND accountID=?", to!int(value), threadID, auth.accountID);
            success = true;
        }
    } else if (mode == 16) {
        if (!isDM && owner && value.length <= 64) {
            execute("UPDATE threads SET emote=?,updatedAt=?,mv=mv+1 WHERE threadID=?", value, now(), threadID);
            success = true;
        }
    }
    execute("COMMIT");
    if (mode == 4) return text(response, responseValue);
    text(response, success ? "1" : "-1");
}

private bool allDigits(string raw, out long value)
{
    if (!raw.length) return false;
    foreach (ch; raw) if (ch < '0' || ch > '9') return false;
    try {
        value = to!long(raw);
        return true;
    } catch (Exception) {
        return false;
    }
}
