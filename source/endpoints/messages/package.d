module endpoints.messages;

import std.array : join;
import std.conv : to;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common;
import endpoints.database : execute, first, query;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import utils : number, relativeTime;

void registerEndpoints(URLRouter router)
{
    router.post("/downloadGJMessage20.php", &handle);
    router.post("/getGJMessages20.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto path = request.requestPath.toString;
    if (path == "/downloadGJMessage20.php") return downloadMessage(request, response);
    if (path == "/getGJMessages20.php") return getMessages(request, response);
    text(response, "-1");
}

private void downloadMessage(HTTPServerRequest request, HTTPServerResponse response)
{
    auto accountID = integer(number(field(request, "accountID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto messageID = integer(number(field(request, "messageID")));
    auto isSender = integer(number(field(request, "isSender")));
    if (!accountID || !gjp2.length || !messageID || gjp2.length != 40)
        return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");

    try {
        auto message = first("SELECT accID,toAccountID,timestamp,userName,ID,subject,isNew,body FROM messages " ~
            "WHERE ID=? AND (accID=? OR toAccountID=?)", messageID, accountID, accountID);
        if (message is null) return text(response, "-1");
        long otherAccountID;
        auto actualIsSender = isSender ? 1 : 0;
        if (!isSender) {
            execute("UPDATE messages SET isNew=0 WHERE ID=? AND toAccountID=?", messageID, accountID);
            otherAccountID = integer(message.get("accID", "0"));
        } else {
            otherAccountID = integer(message.get("toAccountID", "0"));
        }
        auto profile = first("SELECT userName,accountID FROM profiles WHERE accountID=?", otherAccountID);
        string username;
        long profileID;
        if (profile !is null) {
            username = profile.get("userName", "");
            profileID = integer(profile.get("accountID", "0"));
        } else if (integer(message.get("accID", "0")) == 71 &&
            message.get("userName", "") == "GDPSnode Notifications" &&
            message.get("subject", "") == "V2VsY29tZSB0byBHRFBTbm9kZSE=") {
            username = "GDPSnode Notifications";
            profileID = 71;
        } else {
            return text(response, "-1");
        }
        auto isNew = isSender ? message.get("isNew", "0") : "0";
        text(response, "6:" ~ username ~ ":3:" ~ (profileID + 1).to!string ~
            ":2:" ~ profileID.to!string ~ ":1:" ~ message.get("ID", "") ~
            ":4:" ~ message.get("subject", "") ~ ":8:" ~ isNew ~
            ":9:" ~ actualIsSender.to!string ~ ":5:" ~ message.get("body", "") ~
            ":7:" ~ relativeTime(integer(message.get("timestamp", "0"))));
    } catch (Throwable) {
        text(response, "-1");
    }
}

private void getMessages(HTTPServerRequest request, HTTPServerResponse response)
{
    auto accountID = integer(number(field(request, "accountID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    long page;
    if (!accountID || !gjp2.length || !parseDigits(field(request, "page"), page) ||
        gjp2.length != 40) return text(response, "-1");
    auto rawGetSent = field(request, "getSent");
    if (rawGetSent.length && !number(rawGetSent).length) return text(response, "-1");
    auto getSent = rawGetSent.length ? integer(number(rawGetSent)) : 0;
    if (getSent != 0 && getSent != 1) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2) return text(response, "-1");

    auto offset = page * 10;
    try {
        auto rows = getSent == 0
            ? query("SELECT * FROM messages WHERE toAccountID=? ORDER BY ID DESC LIMIT 10 OFFSET ?", accountID, offset)
            : query("SELECT * FROM messages WHERE accID=? ORDER BY ID DESC LIMIT 10 OFFSET ?", accountID, offset);
        auto count = getSent == 0
            ? first("SELECT COUNT(*) AS count FROM messages WHERE toAccountID=?", accountID)
            : first("SELECT COUNT(*) AS count FROM messages WHERE accID=?", accountID);
        auto total = count is null ? 0 : integer(count.get("count", "0"));
        if (total == 0) return text(response, "-2");

        if (getSent == 0) {
            foreach (message; rows)
                execute("UPDATE messages SET isNew=0 WHERE toAccountID=? AND ID=?",
                    accountID, integer(message.get("ID", "0")));
        }

        string[] output;
        foreach (message; rows) {
            auto messageID = integer(message.get("ID", "0"));
            if (!messageID) continue;
            auto otherID = getSent == 0
                ? integer(message.get("accID", "0"))
                : integer(message.get("toAccountID", "0"));
            auto profile = first("SELECT userName,accountID FROM profiles WHERE accountID=?", otherID);
            string username;
            long profileID;
            if (profile !is null) {
                username = profile.get("userName", "");
                profileID = integer(profile.get("accountID", "0"));
            } else if (integer(message.get("accID", "0")) == 71 &&
                message.get("userName", "") == "GDPSnode Notifications" &&
                message.get("subject", "") == "V2VsY29tZSB0byBHRFBTbm9kZSE=") {
                username = "GDPSnode Notifications";
                profileID = 71;
            } else {
                continue;
            }
            auto isNew = getSent == 0 ? "0" : message.get("isNew", "0");
            output ~= "6:" ~ username ~ ":3:" ~ (profileID + 1).to!string ~
                ":2:" ~ profileID.to!string ~ ":1:" ~ message.get("ID", "") ~
                ":4:" ~ message.get("subject", "") ~ ":8:" ~ isNew ~
                ":9:" ~ getSent.to!string ~ ":7:" ~ relativeTime(integer(message.get("timestamp", "0")));
        }
        if (!output.length) return text(response, "-1");
        text(response, join(output, "|") ~ "#" ~ total.to!string ~ ":" ~ offset.to!string ~ ":10");
    } catch (Throwable) {
        text(response, "-1");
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
