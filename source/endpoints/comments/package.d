module endpoints.comments;

import std.array : join;
import std.algorithm : canFind;
import std.conv : to;
import std.digest.sha : sha1Of, toHexString;
import std.string : strip, replace, toLower;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common;
import endpoints.database : Record, execute, first, lastInsertRowid, query;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import utils : isURLBase64, number, relativeTime;

void registerEndpoints(URLRouter router)
{
    router.post("/deleteGJAccComment20.php", &handle);
    router.post("/deleteGJComment20.php", &handle);
    router.post("/getGJAccountComments20.php", &handle);
    router.post("/getGJCommentHistory.php", &handle);
    router.post("/getGJComments21.php", &handle);
    router.post("/uploadGJAccComment20.php", &handle);
    router.post("/uploadGJComment21.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto path = request.requestPath.toString;
    if (path == "/deleteGJAccComment20.php") return deleteAccountComment(request, response);
    if (path == "/deleteGJComment20.php") return deleteComment(request, response);
    if (path == "/getGJAccountComments20.php") return getAccountComments(request, response);
    if (path == "/getGJCommentHistory.php") return getCommentHistory(request, response);
    if (path == "/getGJComments21.php") return getComments(request, response);
    if (path == "/uploadGJAccComment20.php") return uploadAccountComment(request, response);
    if (path == "/uploadGJComment21.php") return uploadComment(request, response);
    text(response, "-1");
}

private void deleteAccountComment(HTTPServerRequest request, HTTPServerResponse response)
{
    auto accountID = integer(number(field(request, "accountID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto targetAccountID = integer(number(field(request, "targetAccountID")));
    auto commentID = integer(number(field(request, "commentID")));
    if (!accountID || !gjp2.length || !targetAccountID || !commentID || gjp2.length != 40)
        return text(response, "-1");

    auto profile = first("SELECT * FROM profiles WHERE accountID=?", accountID);
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto comment = first("SELECT * FROM acccomments WHERE commentID=?", commentID);
    if (profile is null || account is null || comment is null ||
        account.get("gjp2", "") != gjp2 || integer(account.get("isDisabled", "0")) == 1)
        return text(response, "-1");
    if (integer(profile.get("modLevel", "0")) != 2 && targetAccountID != accountID)
        return text(response, "-1");
    if (integer(profile.get("modLevel", "0")) != 2 &&
        integer(comment.get("accountID", "0")) != accountID)
        return text(response, "-1");

    try {
        execute("BEGIN");
        auto changes = execute("DELETE FROM acccomments WHERE commentID=? AND accountID=?",
            commentID, targetAccountID);
        if (changes > 0)
            execute("DELETE FROM content_increments WHERE contentID=? AND contentType='likes_acccomments'", commentID);
        execute("COMMIT");
        if (changes > 0) return text(response, "1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
    }
    text(response, "-1");
}

private void deleteComment(HTTPServerRequest request, HTTPServerResponse response)
{
    auto accountID = integer(number(field(request, "accountID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto commentID = integer(number(field(request, "commentID")));
    long levelID;
    if (!parseSignedInteger(field(request, "levelID"), levelID)) return text(response, "-1");
    auto rawType = field(request, "cType");
    if (rawType.length && !number(rawType).length) return text(response, "-1");
    auto cType = rawType.length ? integer(number(rawType)) : 0;
    if (!accountID || !gjp2.length || !commentID || !levelID || gjp2.length != 40 || commentID < 0)
        return text(response, "-1");

    bool isEditorPackComment = cType == 6;
    bool isModerationNote = cType == 8;
    Record* target;
    Record* comment;
    if (isEditorPackComment) {
        target = first("SELECT * FROM editor_sounds WHERE soundID=?", levelID);
        comment = first("SELECT * FROM editorpackcomments WHERE commentID=? AND editorpackID=?", commentID, levelID);
    } else if (isModerationNote) {
        target = first("SELECT accountID FROM profiles WHERE accountID=?", levelID);
        comment = first("SELECT * FROM moderation_notes WHERE commentID=? AND targetAccountID=?", commentID, levelID);
    } else {
        auto targetSql = levelID < 0
            ? "SELECT * FROM lists WHERE listID=?"
            : "SELECT * FROM levels WHERE levelID=?";
        target = first(targetSql, levelID < 0 ? -levelID : levelID);
        comment = first("SELECT * FROM comments WHERE commentID=? AND levelID=?", commentID, levelID);
    }
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    auto profile = first("SELECT * FROM profiles WHERE accountID=?", accountID);
    if (target is null || profile is null || account is null || comment is null ||
        account.get("gjp2", "") != gjp2) return text(response, "-1");
    auto modLevel = integer(profile.get("modLevel", "0"));
    if (isModerationNote) {
        if (modLevel < 1 || (modLevel < 2 && integer(comment.get("accountID", "0")) != accountID))
            return text(response, "-1");
    } else if (modLevel != 2 &&
        accountID != integer(target.get("accountID", "0")) &&
        integer(comment.get("accountID", "0")) != accountID) {
        return text(response, "-1");
    }
    if (integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");

    auto deleteSql = isEditorPackComment
        ? "DELETE FROM editorpackcomments WHERE commentID=? AND editorpackID=?"
        : isModerationNote
            ? "DELETE FROM moderation_notes WHERE commentID=? AND targetAccountID=?"
            : "DELETE FROM comments WHERE commentID=? AND levelID=?";
    try {
        execute("BEGIN");
        auto changes = execute(deleteSql, commentID, levelID);
        if (changes > 0)
            execute("DELETE FROM content_increments WHERE contentID=? AND contentType='likes_comments'", commentID);
        execute("COMMIT");
        if (changes > 0) return text(response, "1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
    }
    text(response, "-1");
}

private void getAccountComments(HTTPServerRequest request, HTTPServerResponse response)
{
    auto rawAccountID = field(request, "accountID");
    auto separateTarget = field(request, "targetAccountID");
    if (!separateTarget.length) separateTarget = field(request, "accountid");
    bool hasSeparateTarget = field(request, "targetAccountID").length || field(request, "accountid").length;
    auto targetRaw = separateTarget.length ? separateTarget : rawAccountID;
    long targetID;
    if (!parseFilteredInteger(targetRaw, targetID) || targetID < 1) return text(response, "-1");

    auto gjp2 = cleaned(field(request, "gjp2"));
    auto requestIDRaw = rawAccountID;
    long requestID;
    if ((!hasSeparateTarget && !gjp2.length) || !requestIDRaw.length) requestID = 0;
    else if (!parseDigitsInteger(requestIDRaw, requestID)) return text(response, "-1");
    if (requestID < 0) return text(response, "-1");

    auto pageRaw = field(request, "page");
    if (!pageRaw.length) pageRaw = field(request, "p");
    if (!pageRaw.length) pageRaw = field(request, "pageNumber");
    long page = 0;
    if (pageRaw.length) {
        if (!parseFilteredInteger(pageRaw, page)) return text(response, "-1");
        if (page < 0) page = 0;
    }

    if (first("SELECT accountID FROM accounts WHERE accountID=?", targetID) is null)
        return text(response, "-1");
    if (first("SELECT commentID FROM acccomments WHERE accountID=?", targetID) is null)
        return text(response, "#0:0:10");
    if (requestID) {
        auto requester = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", requestID);
        if (requester is null || requester.get("gjp2", "") != gjp2 ||
            integer(requester.get("isDisabled", "0")) == 1) return text(response, "-1");
    }

    auto offset = page * 10;
    auto rows = query("SELECT commentID,timestamp,comment,likes,accountID AS commentAccountID " ~
        "FROM acccomments WHERE accountID=? ORDER BY timestamp DESC LIMIT 10 OFFSET ?", targetID, offset);
    auto total = first("SELECT COUNT(*) AS total FROM acccomments WHERE accountID=?", targetID);
    string[] serialized;
    foreach (row; rows) {
        serialized ~= "2~" ~ row.get("comment", "") ~ "~4~" ~ row.get("likes", "0") ~
            "~5~0~9~" ~ relativeTime(integer(row.get("timestamp", "0"))) ~
            "~6~" ~ row.get("commentID", "") ~ "~15~" ~ row.get("timestamp", "");
    }
    auto comments = serialized.length ? join(serialized, "|") ~ "|" : "";
    text(response, comments ~ "#" ~ (total is null ? "0" : total.get("total", "0")) ~
        ":" ~ offset.to!string ~ ":" ~ rows.length.to!string);
}

private void getCommentHistory(HTTPServerRequest request, HTTPServerResponse response)
{
    auto rawUserID = field(request, "userID");
    long userId;
    if (!parseDigitsInteger(rawUserID, userId)) return text(response, "-1");
    auto accountID = userId - 1;
    auto rawOwnAccountID = field(request, "accountID");
    long ownAccountID = 0;
    if (rawOwnAccountID.length && !parseDigitsInteger(rawOwnAccountID, ownAccountID))
        return text(response, "-1");
    auto gjp2 = cleaned(field(request, "gjp2"));
    long page, mode;
    if (!parseDigitsInteger(field(request, "page"), page) ||
        !parseDigitsInteger(field(request, "mode"), mode) ||
        accountID < 0 || ownAccountID < 0 || page < 0 || mode < 0 || mode > 1)
        return text(response, "-1");

    auto auth = first("SELECT gjp2 FROM accounts WHERE accountID=?", ownAccountID);
    auto profile = first("SELECT cS FROM profiles WHERE accountID=?", accountID);
    bool areFriends;
    if (ownAccountID) {
        if (auth is null || auth.get("gjp2", "") != gjp2) return text(response, "-1");
        areFriends = first("SELECT ID FROM friendships WHERE (person1=? AND person2=?) OR (person2=? AND person1=?)",
            ownAccountID, accountID, ownAccountID, accountID) !is null;
    }
    if (profile is null) return text(response, "-1");
    auto privacy = integer(profile.get("cS", "0"));
    if (privacy != 0 && (!ownAccountID ||
        (privacy == 2 && ownAccountID != accountID) ||
        (privacy == 1 && ownAccountID != accountID && !areFriends)))
        return text(response, "-1");

    auto orderBy = mode == 0
        ? "c.timestamp DESC,c.commentID DESC,c.commentType DESC"
        : "c.likes DESC,c.timestamp DESC,c.commentID DESC,c.commentType DESC";
    auto sql = "SELECT c.commentID,c.levelID,c.timestamp,c.comment,c.likes,c.isSpam,c.percent,c.commentType," ~
        "c.accountID,p.userName,p.icon,p.color1,p.color2,p.color3,p.iconType,p.special,p.modLevel " ~
        "FROM (SELECT commentID,levelID,timestamp,comment,likes,isSpam,percent,0 AS commentType,accountID " ~
        "FROM comments WHERE accountID=? UNION ALL " ~
        "SELECT commentID,editorpackID AS levelID,timestamp,comment,likes,isSpam,0 AS percent,6 AS commentType,accountID " ~
        "FROM editorpackcomments WHERE accountID=?) c LEFT JOIN profiles p ON p.accountID=c.accountID " ~
        "ORDER BY " ~ orderBy ~ " LIMIT 30 OFFSET ?";
    auto rows = query(sql, accountID, accountID, page * 30);
    auto countRow = first("SELECT (SELECT COUNT(*) FROM comments WHERE accountID=?) + " ~
        "(SELECT COUNT(*) FROM editorpackcomments WHERE accountID=?) AS total", accountID, accountID);
    string[] comments;
    string[] users;
    long[] seen;
    foreach (row; rows) {
        auto commentAccount = integer(row.get("accountID", "0"));
        auto comment = "1~" ~ row.get("levelID", "0") ~ "~2~" ~ row.get("comment", "") ~
            "~3~" ~ (commentAccount + 1).to!string ~ "~4~" ~ row.get("likes", "0") ~
            "~5~0~7~" ~ row.get("isSpam", "0") ~ "~9~" ~ relativeTime(integer(row.get("timestamp", "0"))) ~
            "~6~" ~ row.get("commentID", "0") ~ "~10~" ~ row.get("percent", "0") ~
            "~15~" ~ row.get("timestamp", "0");
        if (integer(row.get("commentType", "0")) == 6) comment ~= "~14~6";
        auto username = row.get("userName", "");
        if (username.length) {
            auto modLevel = integer(row.get("modLevel", "0"));
            auto color = modLevel == 1 ? "~12~200,255,200" : modLevel == 2 ? "~12~75,255,75" : "";
            comment ~= "~11~" ~ modLevel.to!string ~ color ~ ":1~" ~ username ~
                "~7~1~9~" ~ row.get("icon", "0") ~ "~10~" ~ row.get("color1", "0") ~
                "~11~" ~ row.get("color2", "0") ~ "~51~" ~ row.get("color3", "0") ~
                "~14~" ~ row.get("iconType", "0") ~ "~15~" ~ row.get("special", "0") ~
                "~16~" ~ commentAccount.to!string;
        } else if (!seen.canFind(commentAccount + 1)) {
            seen ~= commentAccount + 1;
            users ~= (commentAccount + 1).to!string ~ ":" ~ "undefined" ~ ":" ~ commentAccount.to!string;
        }
        if (ownAccountID) comment ~= "~13~" ~ (areFriends ? "1" : "0");
        comments ~= comment;
    }
    text(response, join(comments, "|") ~ "#" ~ join(users, "|") ~ "#" ~
        (countRow is null ? "0" : countRow.get("total", "0")) ~ ":" ~
        (page * 30).to!string ~ ":" ~ rows.length.to!string);
}

private void getComments(HTTPServerRequest request, HTTPServerResponse response)
{
    long levelID;
    if (!parseSignedInteger(field(request, "levelID"), levelID)) return text(response, "-1");
    auto rawType = field(request, "cType");
    if (rawType.length && !number(rawType).length) return text(response, "-1");
    auto cType = rawType.length ? integer(number(rawType)) : 0;
    long rawPage = 0, rawMode = 0, rawCount = 10, requestAccountID = 0;
    if (field(request, "page").length && !parseDigitsInteger(field(request, "page"), rawPage)) return text(response, "-1");
    if (field(request, "mode").length && !parseDigitsInteger(field(request, "mode"), rawMode)) return text(response, "-1");
    if (field(request, "count").length && !parseDigitsInteger(field(request, "count"), rawCount)) return text(response, "-1");
    if (field(request, "accountID").length &&
        !parseDigitsInteger(field(request, "accountID"), requestAccountID)) return text(response, "-1");
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (requestAccountID < 0) return text(response, "-1");
    auto page = rawPage >= 0 ? rawPage : 0;
    auto mode = rawMode >= 0 && rawMode <= 1 ? rawMode : 0;
    auto count = rawCount > 0 ? rawCount : 10;
    bool isEditorPackComment = cType == 6;
    bool isModerationNote = cType == 8;
    if (!levelID || ((isEditorPackComment || isModerationNote) && levelID < 0) || count > 30)
        return text(response, "-1");

    Record* target;
    Record* lvcm;
    if (isModerationNote) {
        if (!requestAccountID) return text(response, "-1");
        auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", requestAccountID);
        auto profile = first("SELECT modLevel FROM profiles WHERE accountID=?", requestAccountID);
        if (account is null || account.get("gjp2", "") != gjp2 ||
            integer(account.get("isDisabled", "0")) == 1 || profile is null ||
            integer(profile.get("modLevel", "0")) < 1) return text(response, "-1");
        target = first("SELECT 1 FROM profiles WHERE accountID=?", levelID);
        lvcm = first("SELECT 1 FROM moderation_notes WHERE targetAccountID=?", levelID);
    } else if (isEditorPackComment) {
        target = first("SELECT 1 FROM editor_sounds WHERE soundID=?", levelID);
        lvcm = first("SELECT 1 FROM editorpackcomments WHERE editorpackID=?", levelID);
    } else {
        auto level = first("SELECT 1 FROM levels WHERE levelID=?", levelID);
        auto list = first("SELECT 1 FROM lists WHERE listID=?", levelID < 0 ? -levelID : levelID);
        target = levelID > 0 ? level : list;
        lvcm = first("SELECT 1 FROM comments WHERE levelID=?", levelID);
    }
    if (target is null) return text(response, "-1");
    if (lvcm is null) return text(response, "-2");
    if (requestAccountID) {
        auto account = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?", requestAccountID);
        if (account is null || account.get("gjp2", "") != gjp2 ||
            integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    }

    auto commentTable = isModerationNote ? "moderation_notes" : isEditorPackComment ? "editorpackcomments" : "comments";
    auto targetColumn = isModerationNote ? "targetAccountID" : isEditorPackComment ? "editorpackID" : "levelID";
    auto percentColumn = isEditorPackComment || isModerationNote ? "0 AS percent" : "c.percent";
    auto orderBy = mode == 0 ? "commentID" : "likes";
    auto sql = "SELECT c.commentID,c.accountID AS commentAccountID,c.timestamp,c.comment,"
        ~(isModerationNote ? "0 AS likes,0 AS isSpam" : "c.likes,c.isSpam") ~ "," ~ percentColumn ~
        ",p.userName,p.icon,p.color1,p.color2,p.color3,p.iconType,p.special,p.accountID AS profileAccountID,p.modLevel " ~
        "FROM " ~ commentTable ~ " c LEFT JOIN profiles p ON p.accountID=c.accountID WHERE c." ~
        targetColumn ~ "=? ORDER BY c." ~ orderBy ~ " DESC LIMIT ? OFFSET ?";
    auto rows = query(sql, levelID, count, page * count);
    auto countRow = first("SELECT COUNT(*) AS total FROM " ~ commentTable ~ " WHERE " ~ targetColumn ~ "=?", levelID);
    string[] comments;
    string[] users;
    long[] seen;
    foreach (row; rows) {
        auto commentAccount = integer(row.get("commentAccountID", "0"));
        auto comment = "2~" ~ row.get("comment", "") ~ "~3~" ~ (commentAccount + 1).to!string ~
            "~4~" ~ row.get("likes", "0") ~ "~5~0~7~" ~ row.get("isSpam", "0") ~
            "~9~" ~ relativeTime(integer(row.get("timestamp", "0"))) ~ "~6~" ~
            row.get("commentID", "0") ~ "~10~" ~ row.get("percent", "0") ~
            "~15~" ~ row.get("timestamp", "0");
        if (requestAccountID) {
            auto areFriends = commentAccount != requestAccountID &&
                first("SELECT 1 FROM friendships WHERE (person1=? AND person2=?) OR (person2=? AND person1=?)",
                    requestAccountID, commentAccount, requestAccountID, commentAccount) !is null;
            comment ~= "~13~" ~ (areFriends ? "1" : "0");
        }
        auto username = row.get("userName", "");
        if (username.length) {
            auto modLevel = integer(row.get("modLevel", "0"));
            auto color = modLevel == 1 ? "~12~200,255,200" : modLevel == 2 ? "~12~75,255,75" : "";
            comment ~= "~11~" ~ modLevel.to!string ~ color ~ ":1~" ~ username ~
                "~7~1~9~" ~ row.get("icon", "0") ~ "~10~" ~ row.get("color1", "0") ~
                "~11~" ~ row.get("color2", "0") ~ "~51~" ~ row.get("color3", "0") ~
                "~14~" ~ row.get("iconType", "0") ~ "~15~" ~ row.get("special", "0") ~
                "~16~" ~ commentAccount.to!string;
        } else if (!seen.canFind(commentAccount + 1)) {
            seen ~= commentAccount + 1;
            users ~= (commentAccount + 1).to!string ~ ":" ~ username ~ ":" ~ commentAccount.to!string;
        }
        comments ~= comment;
    }
    text(response, join(comments, "|") ~ "#" ~ join(users, "|") ~ "#" ~
        (countRow is null ? "0" : countRow.get("total", "0")) ~ ":" ~
        (page * count).to!string ~ ":" ~ rows.length.to!string);
}

private void uploadAccountComment(HTTPServerRequest request, HTTPServerResponse response)
{
    auto accountID = integer(number(field(request, "accountID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto comment = cleaned(field(request, "comment"));
    if (!accountID || !gjp2.length || !comment.length || gjp2.length != 40 ||
        comment.length > 190 || !isURLBase64(comment)) return text(response, "-1");
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (account is null || account.get("gjp2", "") != gjp2 ||
        integer(account.get("isDisabled", "0")) == 1) return text(response, "-1");
    if (integer(account.get("permaCommentBan", "0")) == 1) return text(response, "-10");
    auto banUntil = integer(account.get("commentBan", "0"));
    if (banUntil != 0) {
        auto timeLeft = banUntil - now();
        auto reason = account.get("commentBanReason", "");
        if (timeLeft > 0 && reason.length) return text(response, "temp_" ~ timeLeft.to!string ~ "_" ~ reason);
        if (timeLeft > 0) return text(response, "temp_" ~ timeLeft.to!string);
    }
    try {
        execute("INSERT INTO acccomments(accountID,userName,comment,timestamp) VALUES(?,?,?,?)",
            accountID, account.get("userName", ""), comment, now());
        return text(response, lastInsertRowid().to!string);
    } catch (Throwable) {
        return text(response, "-1");
    }
}

private void uploadComment(HTTPServerRequest request, HTTPServerResponse response)
{
    auto accountID = integer(number(field(request, "accountID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto userName = cleaned(field(request, "userName"));
    auto comment = cleaned(field(request, "comment"));
    long levelID;
    if (!parseSignedInteger(field(request, "levelID"), levelID)) return text(response, "-1");
    auto rawType = field(request, "cType");
    if (rawType.length && !number(rawType).length) return text(response, "-1");
    auto cType = rawType.length ? integer(number(rawType)) : 0;
    auto chk = cleaned(field(request, "chk"));
    long percent = 0;
    auto rawPercent = field(request, "percent");
    if (rawPercent.length && !parseDigitsInteger(rawPercent, percent)) return text(response, "-1");
    if (!accountID || !gjp2.length || !comment.length || !levelID || !chk.length ||
        !isURLBase64(comment) || percent < 0 || percent > 100 || comment.length > 140)
        return text(response, "-1");

    bool isEditorPackComment = cType == 6;
    bool isModerationNote = cType == 8;
    Record* editorPack;
    Record* levelRow;
    Record* list;
    Record* targetProfile;
    if (isEditorPackComment) {
        editorPack = first("SELECT * FROM editor_sounds WHERE soundID=?", levelID);
    } else if (isModerationNote) {
        targetProfile = first("SELECT p.accountID FROM profiles p JOIN accounts a ON a.accountID=p.accountID WHERE p.accountID=?",
            levelID);
    } else {
        levelRow = first("SELECT * FROM levels WHERE levelID=?", levelID);
        list = first("SELECT * FROM lists WHERE listID=?", levelID < 0 ? -levelID : levelID);
    }
    auto profile = first("SELECT * FROM profiles WHERE accountID=?", accountID);
    auto account = first("SELECT * FROM accounts WHERE accountID=?", accountID);
    if (isEditorPackComment && editorPack is null) return text(response, "-1");
    if (isModerationNote &&
        (targetProfile is null || profile is null || integer(profile.get("modLevel", "0")) < 1))
        return text(response, "-1");
    if (!isEditorPackComment && !isModerationNote &&
        ((levelID < 0 && list is null) || (levelID > 0 && levelRow is null)))
        return text(response, "-1");
    if (profile is null || account is null || userName != account.get("userName", ""))
        return text(response, "-1");
    if (chkgen(userName, comment, levelID, percent, cType) != chk) return text(response, "-1");
    if (integer(account.get("leaderboardBan", "0")) == 1) percent = 0;
    if (account.get("gjp2", "") != gjp2 || integer(account.get("isDisabled", "0")) == 1)
        return text(response, "-1");
    if (integer(account.get("permaCommentBan", "0")) == 1) return text(response, "-10");
    auto banUntil = integer(account.get("commentBan", "0"));
    if (banUntil != 0) {
        auto timeLeft = banUntil - now();
        auto reason = account.get("commentBanReason", "");
        if (timeLeft > 0 && reason.length) return text(response, "temp_" ~ timeLeft.to!string ~ "_" ~ reason);
        if (timeLeft > 0) return text(response, "temp_" ~ timeLeft.to!string);
        execute("UPDATE accounts SET commentBan=0,commentBanReason='' WHERE accountID=?", accountID);
    }

    auto uploadDate = now();
    try {
        execute("BEGIN");
        long changes;
        if (isEditorPackComment) {
            changes = execute("INSERT INTO editorpackcomments(accountID,userName,comment,editorpackID,timestamp) VALUES(?,?,?,?,?)",
                accountID, userName, comment, levelID, uploadDate);
        } else if (isModerationNote) {
            changes = execute("INSERT INTO moderation_notes(accountID,userName,comment,targetAccountID,timestamp) VALUES(?,?,?,?,?)",
                accountID, userName, comment, levelID, uploadDate);
        } else {
            changes = execute("INSERT INTO comments(accountID,userName,comment,levelID,timestamp,percent) VALUES(?,?,?,?,?,?)",
                accountID, userName, comment, levelID, uploadDate, percent);
        }
        auto commentID = lastInsertRowid();
        if (!isEditorPackComment && !isModerationNote && levelID > 0 && percent != 0) {
            auto score = first("SELECT percent FROM levelscores WHERE accountID=? AND levelID=?", accountID, levelID);
            if (score is null) {
                execute("INSERT INTO levelscores(accountID,levelID,percent,uploadDate,progresses) VALUES(?,?,?,?,?)",
                    accountID, levelID, percent, uploadDate, "");
            } else if (integer(score.get("percent", "0")) < percent) {
                execute("UPDATE levelscores SET percent=?,uploadDate=? WHERE accountID=? AND levelID=?",
                    percent, uploadDate, accountID, levelID);
            }
        }
        execute("COMMIT");
        if (changes > 0) return text(response, commentID.to!string);
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
    }
    text(response, "-1");
}

private string chkgen(string username, string comment, long levelID, long percent, long cType)
{
    import std.base64 : Base64;
    import std.digest.sha : toHexString;
    auto sha = toHexString(sha1Of(username ~ comment ~ levelID.to!string ~ percent.to!string ~
        cType.to!string ~ "xPT6iUrtws0J")).idup.toLower;
    enum key = "29481";
    ubyte[] raw;
    foreach (i, ch; sha) raw ~= cast(ubyte)(ch ^ key[i % key.length]);
    return Base64.encode(raw).idup.replace("+", "-").replace("/", "_");
}

private bool parseDigitsInteger(string input, out long value)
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

private bool parseFilteredInteger(string input, out long value)
{
    string filtered;
    foreach (ch; input)
        if ((ch >= '0' && ch <= '9') || ch == '-') filtered ~= ch;
    if (!filtered.length) return false;
    try {
        value = filtered.to!long;
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool parseSignedInteger(string input, out long value)
{
    auto raw = input.strip;
    if (!raw.length) return false;
    size_t start;
    if (raw[0] == '-') start = 1;
    if (start == raw.length) return false;
    foreach (ch; raw[start .. $])
        if (ch < '0' || ch > '9') return false;
    try {
        value = raw.to!long;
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
