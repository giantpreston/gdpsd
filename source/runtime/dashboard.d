module dashboard;

import config : Config;
import database : getDatabase;
import utils : generateGJP2, remove, normalizeUsername, charclean, creatorPointsForRating, getPublicBaseUrl;
import content_cleanup : cleanupLevelRelatedData, cleanupListRelatedData, cleanupSongReferences;
import level_schedule : reconcileLevelSchedule;
import news_content : serializeNews, newsVersion;
import news_images : listNewsImages, removeUnusedNewsImages, saveImage;
import utils : RatedLevel, notifLevelRating;
import webhook : levelRatingWebhookEmbed, sendWebhook;
import d2sqlite3 : Blob, Row, SqliteType;
import std.algorithm : canFind, sort, min, max;
import std.array : appender;
import std.base64 : Base64;
import std.conv : to;
import std.datetime : Clock;
import std.file : exists, mkdirRecurse, read, removeFile = remove, write;
import std.json;
import std.math : round;
import std.path : buildPath, baseName, extension;
import std.string : split, strip, startsWith, endsWith, toLower, toUpper, replace, join;
import std.uuid : randomUUID;
import vibe.http.common : httpMethodString;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;

private enum string[] accountFeatures = [
    "accountRole", "accountDisable", "leaderboardBan", "commentBan", "creatorBan", "accountAccess"
];
private enum string[] dashboardFeatures = [
    "overview", "levels", "collections", "management", "users", "schedule",
    "accountRole", "accountDisable", "leaderboardBan", "commentBan", "creatorBan", "accountAccess"
];
private enum string[] featureLabels = [
    "Overview", "Level moderation", "Collections", "Server management",
    "Accounts and moderation", "Daily, weekly, and event schedule",
    "Change moderator roles", "Disable accounts", "Leaderboard bans",
    "Comment bans", "Creator bans", "Edit account dashboard access"
];
private enum long sessionLifetime = 8 * 60 * 60;
private enum long loginWindow = 15 * 60;

private struct Session
{
    long accountID;
    int modLevel;
    string csrf;
    long expires;
}

private __gshared Session[string] sessions;
private __gshared long[][string] loginAttempts;

private long now() { return Clock.currTime.toUnixTime; }

private void respond(scope HTTPServerResponse res, int status, string body = "",
    string type = "application/json; charset=utf-8")
{
    res.writeBody(body, status, type);
}

private void json(scope HTTPServerResponse res, JSONValue value, int status = 200)
{
    respond(res, status, value.toString);
}

private JSONValue objectValue() { return JSONValue.emptyObject; }
private JSONValue arrayValue() { return JSONValue(cast(JSONValue[])[]); }

private JSONValue errorValue(string message)
{
    auto value = objectValue();
    value["error"] = JSONValue(message);
    return value;
}

private string jsonText(JSONValue value, string fallback = "")
{
    switch (value.type) {
        case JSONType.string: return value.str;
        case JSONType.integer: return value.integer.to!string;
        case JSONType.uinteger: return value.uinteger.to!string;
        case JSONType.float_: return value.floating.to!string;
        case JSONType.true_: return "true";
        case JSONType.false_: return "false";
        default: return fallback;
    }
}

private long jsonLong(JSONValue value, long fallback = 0)
{
    try {
        if (value.type == JSONType.integer) return value.integer;
        if (value.type == JSONType.uinteger) return cast(long)value.uinteger;
        if (value.type == JSONType.float_) return cast(long)value.floating;
        if (value.type == JSONType.string) return value.str.to!long;
    } catch (Exception) {}
    return fallback;
}

private bool has(JSONValue value, string key)
{
    return value.type == JSONType.object && key in value;
}

private JSONValue member(JSONValue value, string key)
{
    return has(value, key) ? value[key] : JSONValue(null);
}

private string str(JSONValue value, string key, string fallback = "")
{
    auto current = member(value, key);
    return current.type == JSONType.string ? current.str : fallback;
}

private long integer(JSONValue value, string key, long fallback = 0)
{
    return jsonLong(member(value, key), fallback);
}

private JSONValue rowJson(Row row)
{
    JSONValue result = objectValue();
    foreach (i; 0 .. row.length) {
        auto cell = row[i];
        final switch (cell.type) {
            case SqliteType.INTEGER: result[row.columnName(i)] = JSONValue(cell.as!long); break;
            case SqliteType.FLOAT: result[row.columnName(i)] = JSONValue(cell.as!double); break;
            case SqliteType.TEXT: result[row.columnName(i)] = JSONValue(cell.as!string); break;
            case SqliteType.BLOB:
                result[row.columnName(i)] = JSONValue(Base64.encode(cast(ubyte[])cell.as!(Blob)[]).idup);
                break;
            case SqliteType.NULL: result[row.columnName(i)] = JSONValue(null); break;
        }
    }
    return result;
}

private JSONValue queryRows(Args...)(string sql, Args args)
{
    JSONValue result = arrayValue();
    auto statement = getDatabase().prepare(sql);
    static if (Args.length) statement.bindAll(args);
    foreach (row; statement.execute()) result.array ~= rowJson(row);
    return result;
}

private JSONValue queryOne(Args...)(string sql, Args args)
{
    auto statement = getDatabase().prepare(sql);
    static if (Args.length) statement.bindAll(args);
    foreach (row; statement.execute()) return rowJson(row);
    return JSONValue(null);
}

private long run(Args...)(string sql, Args args)
{
    auto db = getDatabase();
    auto statement = db.prepare(sql);
    static if (Args.length) statement.bindAll(args);
    auto result = statement.execute();
    while (!result.empty) result.popFront();
    return db.changes;
}

private void transaction(scope void delegate() action)
{
    run("BEGIN IMMEDIATE");
    try {
        action();
        run("COMMIT");
    } catch (Throwable error) {
        try run("ROLLBACK");
        catch (Throwable) {}
        throw error;
    }
}

private string requestHeader(HTTPServerRequest req, string name)
{
    foreach (key, value; req.headers.byKeyValue)
        if (key.toLower == name.toLower) return value;
    return "";
}

private string cookieValue(HTTPServerRequest req, string name)
{
    foreach (part; requestHeader(req, "cookie").split(";")) {
        auto value = part.strip;
        auto prefix = name ~ "=";
        if (value.startsWith(prefix)) return value[prefix.length .. $].idup;
    }
    return "";
}

private bool safeEqual(string left, string right)
{
    if (left.length != right.length) return false;
    ubyte diff;
    foreach (i; 0 .. left.length) diff |= cast(ubyte)(left[i] ^ right[i]);
    return diff == 0;
}

private string rankFor(int level)
{
    switch (level) {
        case 0: return "0";
        case 1: return "2";
        case 2: return "3";
        case 3: return "1";
        default: return "-1";
    }
}

private int moderatorRank(int level)
{
    switch (level) {
        case 0: return 0;
        case 3: return 1;
        case 1: return 2;
        case 2: return 3;
        default: return -1;
    }
}

private string[] defaultFeatures(int modLevel, JSONValue schema = JSONValue.init)
{
    string[] fallback;
    switch (modLevel) {
        case 1: fallback = ["overview", "leaderboardBan"]; break;
        case 2: fallback = ["overview", "levels", "collections", "management", "users",
            "schedule", "accountRole", "accountDisable", "leaderboardBan", "commentBan",
            "creatorBan", "accountAccess"]; break;
        case 3: fallback = ["overview", "leaderboardBan"]; break;
        default: fallback = []; break;
    }
    if (schema.type != JSONType.object || !("roles" in schema) ||
        schema["roles"].type != JSONType.object) return fallback;
    auto key = modLevel.to!string;
    if (!(key in schema["roles"]) || schema["roles"][key].type != JSONType.array) return fallback;
    string[] result;
    foreach (value; schema["roles"][key].array)
        if (value.type == JSONType.string && dashboardFeatures.canFind(value.str) &&
            !result.canFind(value.str)) result ~= value.str;
    sort(result);
    return result;
}

private JSONValue permissionSchema()
{
    auto row = queryOne("SELECT schema FROM dashboard_permission_schema WHERE id=1");
    JSONValue stored;
    try {
        if (row.type == JSONType.object) stored = parseJSON(row["schema"].str);
    } catch (Exception) {}
    auto legacy = stored.type != JSONType.object || !("version" in stored) ||
        (jsonLong(stored["version"]) != 2 && jsonLong(stored["version"]) != 3);
    JSONValue result = objectValue();
    JSONValue roles = objectValue();
    foreach (level; [0, 1, 2, 3]) {
        auto key = level.to!string;
        auto defaults = defaultFeatures(level);
        string[] allowed = defaults;
        if (stored.type == JSONType.object && "roles" in stored &&
            stored["roles"].type == JSONType.object && key in stored["roles"] &&
            stored["roles"][key].type == JSONType.array) {
            allowed = [];
            foreach (feature; stored["roles"][key].array)
                if (feature.type == JSONType.string && dashboardFeatures.canFind(feature.str) &&
                    !allowed.canFind(feature.str)) allowed ~= feature.str;
            sort(allowed);
            auto old = stored["roles"][key].array;
            auto previousRoleThreeDefaults = level == 3 && old.length == 2 &&
                ((old[0].type == JSONType.string && old[0].str == "leaderboard" &&
                    old[1].type == JSONType.string && old[1].str == "overview") ||
                 (old[0].type == JSONType.string && old[0].str == "users" &&
                    old[1].type == JSONType.string && old[1].str == "leaderboardBan"));
            if (previousRoleThreeDefaults && (legacy || jsonLong(stored["version"]) == 2))
                allowed = defaults;
            if (legacy && allowed.canFind("users")) {
                foreach (feature; accountFeatures)
                    if (!allowed.canFind(feature)) allowed ~= feature;
                sort(allowed);
            }
        }
        JSONValue list = arrayValue();
        foreach (feature; allowed) list.array ~= JSONValue(feature);
        roles[key] = list;
    }
    result["roles"] = roles;
    return result;
}

private string[] accessFeatures(long accountId)
{
    auto profile = queryOne("SELECT modLevel FROM profiles WHERE accountID=?", accountId);
    auto level = cast(int)integer(profile, "modLevel");
    auto defaults = defaultFeatures(level, permissionSchema());
    auto row = queryOne("SELECT allowedFeatures,permissionsVersion FROM dashboard_access WHERE accountID=?", accountId);
    if (row.type != JSONType.object) return defaults;
    auto overrideValue = str(row, "allowedFeatures");
    if (overrideValue == "*") return defaults;
    string[] allowed;
    foreach (part; overrideValue.split(",")) {
        auto feature = part.strip;
        if (dashboardFeatures.canFind(feature) && defaults.canFind(feature) && !allowed.canFind(feature))
            allowed ~= feature;
    }
    if (jsonLong(row["permissionsVersion"], 1) < 2 && allowed.canFind("users"))
        foreach (feature; accountFeatures)
            if (defaults.canFind(feature) && !allowed.canFind(feature)) allowed ~= feature;
    sort(allowed);
    return allowed;
}

private bool hasFeature(long accountId, string feature)
{
    return accessFeatures(accountId).canFind(feature);
}

private string sessionToken()
{
    return randomUUID().toString.replace("-", "") ~ randomUUID().toString.replace("-", "");
}

private bool getSession(HTTPServerRequest req, out Session session)
{
    auto id = cookieValue(req, "dashboard_session");
    if (!id.length || id !in sessions) return false;
    if (sessions[id].expires < now()) {
        sessions.remove(id);
        return false;
    }
    session = sessions[id];
    return true;
}

private bool authError(scope HTTPServerResponse res, Session session, bool authenticated)
{
    if (!authenticated) {
        json(res, errorValue("Authentication required"), 401);
        return true;
    }
    return false;
}

private bool featureDenied(scope HTTPServerResponse res, Session session, string feature)
{
    if (!hasFeature(session.accountID, feature)) {
        json(res, errorValue("Access denied for " ~ feature), 403);
        return true;
    }
    return false;
}

private JSONValue featureCatalog()
{
    JSONValue result = arrayValue();
    foreach (i, key; dashboardFeatures) {
        JSONValue item = objectValue();
        item["key"] = JSONValue(key);
        item["label"] = JSONValue(featureLabels[i]);
        result.array ~= item;
    }
    return result;
}

private JSONValue customAccess(long accountId)
{
    auto row = queryOne("SELECT allowedFeatures,restrictedBy,updatedAt FROM dashboard_access WHERE accountID=?", accountId);
    if (row.type != JSONType.object) return JSONValue(null);
    return row;
}

private string decodeBase64Url(string text)
{
    if (!text.length) return "";
    auto decoded = text.replace("-", "+").replace("_", "/");
    while (decoded.length % 4) decoded ~= "=";
    try return cast(string)Base64.decode(decoded);
    catch (Exception) return text;
}

private string encodeBase64Url(string text)
{
    return Base64.encode(cast(ubyte[])text.dup).idup.replace("+", "-").replace("/", "_");
}

private bool pagination(JSONValue query, scope HTTPServerResponse res, int maximum,
    out int limit, out int offset)
{
    auto rawLimit = str(query, "limit");
    auto rawOffset = str(query, "offset");
    long parsedLimit = 10, parsedOffset = 0;
    try { if (rawLimit.length) parsedLimit = rawLimit.to!long; } catch (Exception) {
        json(res, errorValue("Invalid pagination"), 400); return false;
    }
    try { if (rawOffset.length) parsedOffset = rawOffset.to!long; } catch (Exception) {
        json(res, errorValue("Invalid pagination"), 400); return false;
    }
    if (parsedLimit < int.min || parsedLimit > int.max || parsedOffset < int.min || parsedOffset > int.max) {
        json(res, errorValue("Invalid pagination"), 400); return false;
    }
    limit = cast(int)parsedLimit;
    offset = cast(int)parsedOffset;
    if (limit == 0) limit = 10;
    limit = cast(int)min(max(limit, 1), maximum);
    offset = max(offset, 0);
    return true;
}

private string escapedLike(string value)
{
    return "%" ~ value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") ~ "%";
}

private bool isApi(string route) { return route == "/api" || route.startsWith("/api/"); }

private string[] pathParts(string route)
{
    string[] result;
    foreach (part; route.split("/")) if (part.length) result ~= part;
    return result;
}

private bool positiveId(string value, out long id)
{
    try {
        id = value.to!long;
        return id > 0;
    } catch (Exception) { return false; }
}

private JSONValue parseStoredJSON(string value)
{
    try return parseJSON(value);
    catch (Exception) return JSONValue(null);
}

private bool loginAllowed(HTTPServerRequest req, Config config, scope HTTPServerResponse res)
{
    auto address = req.peer;
    auto cutoff = now() - loginWindow;
    auto attempts = loginAttempts.get(address, []);
    long[] recent;
    foreach (attempt; attempts) if (attempt > cutoff) recent ~= attempt;
    if (recent.length >= config.security.dashboardAttemptsPerWindow) {
        loginAttempts[address] = recent;
        json(res, errorValue("Too many login attempts"), 429);
        return false;
    }
    recent ~= now();
    loginAttempts[address] = recent;
    return true;
}

private bool handleLogin(HTTPServerRequest req, scope HTTPServerResponse res, Config config, JSONValue body)
{
    if (!loginAllowed(req, config, res)) return true;
    auto usernameInput = remove(str(body, "username")).strip;
    auto password = str(body, "password");
    auto accountLogin = config.dashboard.mode == "account" || config.dashboard.mode == "both";
    auto legacyLogin = config.dashboard.mode == "legacy" || config.dashboard.mode == "both";
    JSONValue account;
    if (accountLogin && usernameInput.length)
        account = queryOne("SELECT * FROM accounts WHERE LOWER(userName)=?", normalizeUsername(usernameInput));
    auto profile = account.type == JSONType.object
        ? queryOne("SELECT modLevel FROM profiles WHERE accountID=?", integer(account, "accountID"))
        : JSONValue(null);
    auto validGame = account.type == JSONType.object && profile.type == JSONType.object &&
        moderatorRank(cast(int)integer(profile, "modLevel")) > 0 &&
        str(account, "gjp2") == generateGJP2(password);
    auto legacyConfigured = legacyLogin && config.dashboard.user.length &&
        config.dashboard.password.length && config.dashboard.accountId > 0;
    auto legacy = legacyConfigured
        ? queryOne("SELECT userName,modLevel FROM profiles WHERE accountID=?", config.dashboard.accountId)
        : JSONValue(null);
    auto legacyValid = legacy.type == JSONType.object &&
        moderatorRank(cast(int)integer(legacy, "modLevel")) >= moderatorRank(2) &&
        safeEqual(str(body, "username"), config.dashboard.user) &&
        safeEqual(str(body, "username"), str(legacy, "userName")) &&
        safeEqual(str(body, "password"), config.dashboard.password);
    if (!validGame && !legacyValid) {
        json(res, errorValue("Invalid dashboard credentials"), 401);
        return true;
    }

    if (!validGame && legacyValid) {
        account = queryOne("SELECT * FROM accounts WHERE accountID=?", config.dashboard.accountId);
        profile = account.type == JSONType.object
            ? queryOne("SELECT modLevel FROM profiles WHERE accountID=?", config.dashboard.accountId)
            : JSONValue(null);
    }
    if (account.type != JSONType.object || profile.type != JSONType.object ||
        moderatorRank(cast(int)integer(profile, "modLevel")) < 1 || integer(account, "isDisabled") == 1) {
        json(res, errorValue("Account is not allowed to use the dashboard"), 403);
        return true;
    }
    auto id = sessionToken();
    auto csrf = sessionToken()[0 .. 48];
    auto accountId = integer(account, "accountID");
    auto modLevel = cast(int)integer(profile, "modLevel");
    sessions[id] = Session(accountId, modLevel, csrf, now() + sessionLifetime);
    auto cookie = "dashboard_session=" ~ id ~ "; HttpOnly; SameSite=Strict; Max-Age=" ~
        sessionLifetime.to!string ~ "; Path=" ~ config.dashboard.path;
    if (config.dashboard.secureCookies) cookie ~= "; Secure";
    res.headers["Set-Cookie"] = cookie;
    JSONValue result = objectValue();
    result["csrf"] = JSONValue(csrf);
    result["accountID"] = JSONValue(accountId);
    result["modLevel"] = JSONValue(modLevel);
    JSONValue features = arrayValue();
    foreach (feature; accessFeatures(accountId)) features.array ~= JSONValue(feature);
    result["features"] = features;
    json(res, result);
    return true;
}

private JSONValue paginationResult(JSONValue data, string key, string query,
    int offset, int limit, long total)
{
    JSONValue result = objectValue();
    result[key] = data;
    result["query"] = JSONValue(query);
    result["offset"] = JSONValue(offset);
    result["limit"] = JSONValue(limit);
    result["total"] = JSONValue(total);
    return result;
}

bool handleDashboardRequest(HTTPServerRequest req, scope HTTPServerResponse res,
    Config config, string pathname, JSONValue body, JSONValue query)
{
    if (pathname != config.dashboard.path && !pathname.startsWith(config.dashboard.path ~ "/")) return false;
    res.headers["X-Content-Type-Options"] = "nosniff";
    res.headers["X-Frame-Options"] = "DENY";
    res.headers["Referrer-Policy"] = "no-referrer";
    res.headers["Content-Security-Policy"] =
        "default-src 'self'; style-src 'self'; script-src 'self'; img-src 'self' data:";
    auto route = pathname.length == config.dashboard.path.length ? "/" :
        pathname[config.dashboard.path.length .. $].idup;
    if (!isApi(route)) return false;
    if (route == "/api/login" && toUpper(httpMethodString(req.method)) == "POST")
        return handleLogin(req, res, config, body);

    Session session;
    auto authenticated = getSession(req, session);
    if (!authenticated) return authError(res, session, false);
    auto method = toUpper(httpMethodString(req.method));
    string requiredFeature;
    if (route.startsWith("/api/collections") || route.startsWith("/api/gauntlets") ||
        route.startsWith("/api/map-packs") || route.startsWith("/api/lists")) requiredFeature = "collections";
    else if (route.startsWith("/api/levels") || route == "/api/rate" || route == "/api/reject") requiredFeature = "levels";
    else if (route.startsWith("/api/server-schedule")) requiredFeature = "schedule";
    else if (route.startsWith("/api/secret-rewards") || route.startsWith("/api/songs") ||
        route.startsWith("/api/quests") || route.startsWith("/api/news")) requiredFeature = "management";
    if (requiredFeature.length && featureDenied(res, session, requiredFeature)) return true;
    if (route == "/api/users" || route.startsWith("/api/users/")) {
        auto features = accessFeatures(session.accountID);
        if (!features.canFind("users")) {
            bool anyManagement;
            foreach (item; accountFeatures) if (features.canFind(item)) anyManagement = true;
            if (!anyManagement) {
                json(res, errorValue("Account management is not enabled for your role"), 403);
                return true;
            }
        }
    }
    if (route.startsWith("/api/access/") && featureDenied(res, session, "accountAccess")) return true;
    if (method != "GET" && method != "HEAD") {
        if (method != "POST" && method != "PUT" && method != "DELETE" && method != "PATCH")
            return false;
        if (!safeEqual(requestHeader(req, "x-csrf-token"), session.csrf)) {
            json(res, errorValue("Invalid request token"), 403);
            return true;
        }
    }

    auto parts = pathParts(route);
    auto db = getDatabase();

    if (route == "/api/logout" && method == "POST") {
        auto id = cookieValue(req, "dashboard_session");
        if (id.length) sessions.remove(id);
        res.headers["Set-Cookie"] = "dashboard_session=; HttpOnly; SameSite=Strict; Max-Age=0; Path=" ~ config.dashboard.path;
        respond(res, 204);
        return true;
    }

    if (route == "/api/access" && method == "GET") {
        auto current = queryOne("SELECT modLevel,userName FROM profiles WHERE accountID=?", session.accountID);
        auto access = accessFeatures(session.accountID);
        JSONValue features = arrayValue();
        foreach (item; access) features.array ~= JSONValue(item);
        JSONValue result = objectValue();
        result["modLevel"] = JSONValue(integer(current, "modLevel"));
        result["username"] = JSONValue(str(current, "userName"));
        result["features"] = features;
        result["customRestrictions"] = customAccess(session.accountID);
        result["csrf"] = JSONValue(session.csrf);
        json(res, result);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "access" &&
        method == "GET") {
        long targetId;
        if (!positiveId(parts[2], targetId)) { json(res, errorValue("Invalid account"), 400); return true; }
        auto requester = queryOne("SELECT modLevel FROM profiles WHERE accountID=?", session.accountID);
        auto target = queryOne("SELECT accountID FROM accounts WHERE accountID=?", targetId);
        auto profile = queryOne("SELECT modLevel FROM profiles WHERE accountID=?", targetId);
        if (requester.type != JSONType.object) { json(res, errorValue("Moderator profile required"), 403); return true; }
        if (target.type != JSONType.object) { json(res, errorValue("Target account not found"), 404); return true; }
        auto requesterLevel = cast(int)integer(requester, "modLevel");
        auto targetLevel = cast(int)integer(profile, "modLevel");
        if (moderatorRank(targetLevel) > moderatorRank(requesterLevel)) {
            json(res, errorValue("You cannot manage access for a higher-ranked mod"), 403); return true;
        }
        JSONValue result = objectValue();
        result["accountId"] = JSONValue(targetId);
        result["modLevel"] = JSONValue(targetLevel);
        JSONValue defaults = arrayValue();
        foreach (item; defaultFeatures(targetLevel, permissionSchema())) defaults.array ~= JSONValue(item);
        result["defaults"] = defaults;
        result["rolePermissions"] = permissionSchema()["roles"];
        JSONValue allowed = arrayValue();
        foreach (item; accessFeatures(targetId)) allowed.array ~= JSONValue(item);
        result["features"] = allowed;
        result["featureCatalog"] = featureCatalog();
        result["customRestrictions"] = customAccess(targetId);
        json(res, result);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "access" &&
        method == "PUT") {
        long targetId;
        if (!positiveId(parts[2], targetId)) { json(res, errorValue("Invalid account"), 400); return true; }
        auto requester = queryOne("SELECT modLevel FROM profiles WHERE accountID=?", session.accountID);
        auto target = queryOne("SELECT modLevel FROM profiles WHERE accountID=?", targetId);
        if (requester.type != JSONType.object) { json(res, errorValue("Moderator profile required"), 403); return true; }
        if (target.type != JSONType.object) { json(res, errorValue("Target account not found"), 404); return true; }
        auto requesterLevel = cast(int)integer(requester, "modLevel");
        auto targetLevel = cast(int)integer(target, "modLevel");
        if (moderatorRank(targetLevel) > moderatorRank(requesterLevel)) {
            json(res, errorValue("You cannot manage access for a higher-ranked mod"), 403); return true;
        }
        auto defaults = defaultFeatures(targetLevel, permissionSchema());
        if (has(body, "inheritDefaults") && body["inheritDefaults"].type == JSONType.true_) {
            run("DELETE FROM dashboard_access WHERE accountID=?", targetId);
            JSONValue result = objectValue();
            result["accountID"] = JSONValue(targetId);
            JSONValue values = arrayValue();
            foreach (item; defaults) values.array ~= JSONValue(item);
            result["features"] = values;
            result["inherited"] = JSONValue(true);
            json(res, result);
            return true;
        }
        string[] features;
        if (has(body, "features") && body["features"].type == JSONType.array) {
            foreach (item; body["features"].array) {
                auto name = jsonText(item).strip;
                if (dashboardFeatures.canFind(name) && defaults.canFind(name) && !features.canFind(name))
                    features ~= name;
            }
        }
        sort(features);
        auto allowed = features.join(",");
        run(`INSERT INTO dashboard_access(accountID,allowedFeatures,updatedAt,restrictedBy,permissionsVersion)
            VALUES(?,?,?, ?,2) ON CONFLICT(accountID) DO UPDATE SET allowedFeatures=excluded.allowedFeatures,
            updatedAt=excluded.updatedAt,restrictedBy=excluded.restrictedBy,permissionsVersion=2`,
            targetId, allowed, now(), session.accountID);
        JSONValue result = objectValue();
        result["accountID"] = JSONValue(targetId);
        JSONValue values = arrayValue();
        foreach (item; features) values.array ~= JSONValue(item);
        result["features"] = values;
        json(res, result);
        return true;
    }

    if (route == "/api/permissions/schema" && method == "GET") {
        auto profile = queryOne("SELECT modLevel FROM profiles WHERE accountID=?", session.accountID);
        if (profile.type != JSONType.object || moderatorRank(cast(int)integer(profile, "modLevel")) < moderatorRank(2)) {
            json(res, errorValue("Only mods can manage the permission schema"), 403); return true;
        }
        auto row = queryOne("SELECT updatedAt,updatedBy FROM dashboard_permission_schema WHERE id=1");
        JSONValue result = objectValue();
        result["roles"] = permissionSchema()["roles"];
        result["features"] = featureCatalog();
        result["updatedAt"] = JSONValue(integer(row, "updatedAt"));
        result["updatedBy"] = JSONValue(integer(row, "updatedBy"));
        json(res, result);
        return true;
    }

    if (route == "/api/permissions/schema" && method == "PUT") {
        auto profile = queryOne("SELECT modLevel FROM profiles WHERE accountID=?", session.accountID);
        if (profile.type != JSONType.object || moderatorRank(cast(int)integer(profile, "modLevel")) < moderatorRank(2)) {
            json(res, errorValue("Only mods can manage the permission schema"), 403); return true;
        }
        if (!has(body, "roles") || body["roles"].type != JSONType.object) {
            json(res, errorValue("A role permission map is required"), 400); return true;
        }
        JSONValue roles = objectValue();
        foreach (level; [0, 1, 2, 3]) {
            auto key = level.to!string;
            if (!(key in body["roles"]) || body["roles"][key].type != JSONType.array) {
                json(res, errorValue("Invalid permissions for moderator level " ~ key), 400); return true;
            }
            string[] values;
            foreach (item; body["roles"][key].array) {
                auto featureName = jsonText(item);
                if (!dashboardFeatures.canFind(featureName)) {
                    json(res, errorValue("Invalid permissions for moderator level " ~ key), 400); return true;
                }
                if (!values.canFind(featureName)) values ~= featureName;
            }
            sort(values);
            JSONValue list = arrayValue();
            foreach (item; values) list.array ~= JSONValue(item);
            roles[key] = list;
        }
        JSONValue stored = objectValue();
        stored["version"] = JSONValue(3);
        stored["roles"] = roles;
        run(`INSERT INTO dashboard_permission_schema(id,schema,updatedAt,updatedBy) VALUES(1,?,?,?)
            ON CONFLICT(id) DO UPDATE SET schema=excluded.schema,updatedAt=excluded.updatedAt,updatedBy=excluded.updatedBy`,
            stored.toString, now(), session.accountID);
        JSONValue result = objectValue();
        result["roles"] = roles;
        result["updatedAt"] = JSONValue(now());
        json(res, result);
        return true;
    }

    if (route == "/api/bootstrap" && method == "GET") {
        string[] features;
        JSONValue f = arrayValue();
        foreach (item; accessFeatures(session.accountID)) { features ~= item; f.array ~= JSONValue(item); }
        JSONValue stats = JSONValue(null);
        if (features.canFind("overview"))
            stats = queryOne(`SELECT (SELECT COUNT(*) FROM accounts) accounts,
                (SELECT COUNT(*) FROM levels) levels,
                (SELECT COUNT(*) FROM profiles WHERE modLevel>0) moderators,
                (SELECT COUNT(*) FROM profiles WHERE modLevel=2) elders,
                (SELECT COUNT(*) FROM modSuggest) pending`);
        JSONValue pending = features.canFind("levels")
            ? queryRows(`SELECT m.levelID,m.stars,m.demonDiff,m.feature,m.starCoins,l.levelName,
                l.levelLength,l.uploadDate,p.userName moderator FROM modSuggest m JOIN levels l ON l.levelID=m.levelID
                LEFT JOIN profiles p ON p.accountID=m.accountID ORDER BY l.lastSent DESC,l.levelID DESC LIMIT 100`)
            : arrayValue();
        JSONValue recent = features.canFind("levels")
            ? queryRows(`SELECT l.levelID,l.levelName,l.starStars,l.starDifficulty,l.starDemon,l.starDemonDiff,
                l.featured,l.starEpic,l.starAuto,l.userRates,l.avgUserRate,l.uploadDate,p.userName creator
                FROM levels l LEFT JOIN profiles p ON p.accountID=l.accountID ORDER BY l.uploadDate DESC LIMIT 25`)
            : arrayValue();
        JSONValue result = objectValue();
        result["stats"] = stats; result["pending"] = pending; result["recent"] = recent;
        result["motd"] = JSONValue(config.motd); result["csrf"] = JSONValue(session.csrf); result["features"] = f;
        json(res, result);
        return true;
    }

    if (route == "/api/collections" && method == "GET") {
        auto gauntlets = queryRows("SELECT * FROM gauntlets WHERE ID BETWEEN 1 AND 62 ORDER BY ID");
        auto status = queryOne("SELECT version AS gauntletVersion,latestGauntletID FROM gauntlet_status WHERE id=1");
        auto packs = queryRows("SELECT * FROM mapPacks ORDER BY packID");
        auto lists = queryRows(`SELECT l.*,p.userName creator FROM lists l
            LEFT JOIN profiles p ON p.accountID=l.accountID ORDER BY l.listID`);
        foreach (ref item; lists.array)
            if (item["listDesc"].type == JSONType.string) item["listDesc"] = JSONValue(decodeBase64Url(item["listDesc"].str));
        JSONValue result = objectValue();
        result["gauntlets"] = gauntlets;
        result["gauntletVersion"] = JSONValue(integer(status, "gauntletVersion"));
        result["latestGauntletID"] = JSONValue(integer(status, "latestGauntletID"));
        result["mapPacks"] = packs;
        result["lists"] = lists;
        json(res, result);
        return true;
    }

    if (route == "/api/lists" && method == "GET") {
        auto search = str(query, "q").strip;
        if (search.length > 80) search = search[0 .. 80];
        int limit, offset;
        if (!pagination(query, res, 100, limit, offset)) return true;
        auto like = escapedLike(search);
        auto total = queryOne(`SELECT COUNT(*) total FROM lists l
            WHERE (?='' OR l.listName LIKE ? ESCAPE '\' OR CAST(l.listID AS TEXT)=?)`,
            search, like, search);
        auto lists = queryRows(`SELECT l.*,p.userName creator FROM lists l LEFT JOIN profiles p ON p.accountID=l.accountID
            WHERE (?='' OR l.listName LIKE ? ESCAPE '\' OR CAST(l.listID AS TEXT)=?)
            ORDER BY l.listID DESC LIMIT ? OFFSET ?`, search, like, search, limit, offset);
        foreach (ref item; lists.array)
            if (item["listDesc"].type == JSONType.string) item["listDesc"] = JSONValue(decodeBase64Url(item["listDesc"].str));
        json(res, paginationResult(lists, "lists", search, offset, limit, integer(total, "total")));
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "lists" && method == "GET") {
        long id;
        if (!positiveId(parts[2], id)) { json(res, errorValue("Invalid level list"), 400); return true; }
        auto item = queryOne(`SELECT l.*,p.userName creator FROM lists l
            LEFT JOIN profiles p ON p.accountID=l.accountID WHERE l.listID=?`, id);
        if (item.type != JSONType.object) { json(res, errorValue("Level list not found"), 404); return true; }
        item["listDesc"] = JSONValue(decodeBase64Url(str(item, "listDesc")));
        JSONValue result = objectValue(); result["list"] = item;
        json(res, result);
        return true;
    }

    if (route == "/api/users" && method == "GET") {
        auto search = str(query, "q").strip;
        if (search.length > 64) search = search[0 .. 64];
        int limit, offset;
        if (!pagination(query, res, 10, limit, offset)) return true;
        auto like = escapedLike(search);
        auto total = queryOne(`SELECT COUNT(*) total FROM accounts a LEFT JOIN profiles p ON p.accountID=a.accountID
            WHERE (?='' OR a.userName LIKE ? ESCAPE '\' OR COALESCE(p.userName,'') LIKE ? ESCAPE '\'
            OR CAST(a.accountID AS TEXT)=?)`, search, like, like, search);
        auto users = queryRows(`SELECT a.accountID,a.userName,a.isDisabled,a.leaderboardBan,a.commentBan,
            a.commentBanReason,a.permaCommentBan,a.creatorBanned,COALESCE(p.userName,'') profileName,
            COALESCE(p.modLevel,0) modLevel,COALESCE(p.stars,0) stars,COALESCE(p.demons,0) demons,
            COALESCE(p.icon,0) icon,COALESCE(p.iconType,0) iconType,COALESCE(p.special,0) special
            FROM accounts a LEFT JOIN profiles p ON p.accountID=a.accountID
            WHERE (?='' OR a.userName LIKE ? ESCAPE '\' OR COALESCE(p.userName,'') LIKE ? ESCAPE '\'
            OR CAST(a.accountID AS TEXT)=?) ORDER BY a.accountID DESC LIMIT ? OFFSET ?`,
            search, like, like, search, limit, offset);
        json(res, paginationResult(users, "users", search, offset, limit, integer(total, "total")));
        return true;
    }

    if (route == "/api/levels" && method == "GET") {
        auto search = str(query, "q").strip;
        if (search.length > 80) search = search[0 .. 80];
        int limit, offset;
        if (!pagination(query, res, 10, limit, offset)) return true;
        auto like = escapedLike(search);
        auto sortBy = str(query, "sort");
        auto orderBy = sortBy == "name" ? "l.levelName COLLATE NOCASE ASC,l.levelID DESC" :
            sortBy == "stars" ? "l.starStars DESC,l.uploadDate DESC,l.levelID DESC" :
            "l.uploadDate DESC,l.levelID DESC";
        auto total = queryOne(`SELECT COUNT(*) total FROM levels l
            WHERE (?='' OR l.levelName LIKE ? ESCAPE '\' OR CAST(l.levelID AS TEXT)=?)`,
            search, like, search);
        auto levels = queryRows(`SELECT l.levelID,l.levelName,l.levelDesc,l.levelLength,l.starStars,
            l.starDifficulty,l.starAuto,l.starDemon,l.starDemonDiff,l.featured,l.starEpic,l.userRates,
            l.avgUserRate,l.downloads,l.likes,l.isSent,l.uploadDate,p.userName creator
            FROM levels l LEFT JOIN profiles p ON p.accountID=l.accountID
            WHERE (?='' OR l.levelName LIKE ? ESCAPE '\' OR CAST(l.levelID AS TEXT)=?)
            ORDER BY ` ~ orderBy ~ ` LIMIT ? OFFSET ?`, search, like, search, limit, offset);
        json(res, paginationResult(levels, "levels", search, offset, limit, integer(total, "total")));
        return true;
    }

    if (route == "/api/server-schedule" && method == "GET") {
        reconcileLevelSchedule();
        auto timestamp = now();
        auto daily = queryRows(`SELECT l.levelID,l.levelName,l.dailyNumber,l.dailyTime,p.userName creator
            FROM levels l LEFT JOIN profiles p ON p.accountID=l.accountID
            WHERE l.dailyNumber>0 AND l.dailyNumber<100001 AND (l.dailyTime=0 OR l.dailyTime>?)
            AND NOT EXISTS(SELECT 1 FROM level_schedule s WHERE s.type='daily' AND s.slot=l.dailyNumber AND s.levelID=l.levelID)
            ORDER BY l.dailyNumber,l.dailyTime DESC`, timestamp);
        auto weekly = queryRows(`SELECT l.levelID,l.levelName,l.dailyNumber,l.dailyTime,p.userName creator
            FROM levels l LEFT JOIN profiles p ON p.accountID=l.accountID
            WHERE l.dailyNumber BETWEEN 100001 AND 200000 AND (l.dailyTime=0 OR l.dailyTime>?)
            AND NOT EXISTS(SELECT 1 FROM level_schedule s WHERE s.type='weekly' AND s.slot=l.dailyNumber-100000 AND s.levelID=l.levelID)
            ORDER BY l.dailyNumber,l.dailyTime DESC`, timestamp);
        auto event = queryRows(`SELECT l.levelID,l.levelName,l.dailyNumber,l.dailyTime,p.userName creator
            FROM levels l LEFT JOIN profiles p ON p.accountID=l.accountID
            WHERE l.dailyNumber>200000 AND (l.dailyTime=0 OR l.dailyTime>?)
            AND NOT EXISTS(SELECT 1 FROM level_schedule s WHERE s.type='event' AND s.slot=l.dailyNumber-200000 AND s.levelID=l.levelID)
            ORDER BY l.dailyNumber,l.dailyTime DESC`, timestamp);
        auto plans = queryRows(`SELECT s.scheduleID,s.type,s.slot,s.levelID,s.startsAt,s.expiresAt,
            l.levelName,p.userName creator FROM level_schedule s JOIN levels l ON l.levelID=s.levelID
            LEFT JOIN profiles p ON p.accountID=l.accountID ORDER BY s.startsAt,s.type,s.slot`);
        auto assigned = queryOne(`SELECT COALESCE(MAX(CASE WHEN dailyNumber BETWEEN 1 AND 100000 THEN dailyNumber END),0) daily,
            COALESCE(MAX(CASE WHEN dailyNumber BETWEEN 100001 AND 200000 THEN dailyNumber-100000 END),0) weekly,
            COALESCE(MAX(CASE WHEN dailyNumber>200000 THEN dailyNumber-200000 END),0) event FROM levels`);
        JSONValue slots = objectValue();
        slots["daily"] = JSONValue(integer(assigned, "daily") + 1);
        slots["weekly"] = JSONValue(integer(assigned, "weekly") + 1);
        slots["event"] = JSONValue(integer(assigned, "event") + 1);
        foreach (row; queryRows("SELECT type,COALESCE(MAX(slot),0) maxSlot FROM level_schedule GROUP BY type").array) {
            auto key = str(row, "type");
            if (key in slots && integer(row, "maxSlot") + 1 > jsonLong(slots[key]))
                slots[key] = JSONValue(integer(row, "maxSlot") + 1);
        }
        JSONValue result = objectValue();
        result["daily"] = daily; result["weekly"] = weekly; result["event"] = event;
        result["plans"] = plans; result["nextSlots"] = slots;
        json(res, result);
        return true;
    }

    if (route == "/api/secret-rewards" && method == "GET") {
        JSONValue rewards = arrayValue();
        foreach (reward; queryRows("SELECT rewardID,code,uses,duration,rewards,createdAt FROM secret_rewards ORDER BY rewardID DESC").array) {
            auto duration = integer(reward, "duration");
            if (integer(reward, "uses") == 0 ||
                (duration != 0 && integer(reward, "createdAt") + duration <= now())) continue;
            rewards.array ~= reward;
        }
        JSONValue result = objectValue(); result["rewards"] = rewards;
        json(res, result);
        return true;
    }

    if (route == "/api/songs" && method == "GET") {
        auto search = str(query, "q").strip;
        if (search.length > 64) search = search[0 .. 64];
        int limit, offset;
        if (!pagination(query, res, 10, limit, offset)) return true;
        auto like = escapedLike(search);
        auto where = "link!='-' AND (?='' OR name LIKE ? ESCAPE '\\' OR artistName LIKE ? ESCAPE '\\' OR CAST(ID AS TEXT)=?)";
        auto total = queryOne("SELECT COUNT(*) total FROM songs WHERE " ~ where, search, like, like, search);
        auto songs = queryRows("SELECT * FROM songs WHERE " ~ where ~ " ORDER BY ID DESC LIMIT ? OFFSET ?",
            search, like, like, search, limit, offset);
        json(res, paginationResult(songs, "songs", search, offset, limit, integer(total, "total")));
        return true;
    }

    if (route == "/api/songs" && method == "POST") {
        auto name = str(body, "name").strip;
        auto artistName = str(body, "artistName").strip;
        auto artistID = integer(body, "artistID", -1);
        auto originalName = str(body, "_filename").toLower;
        ubyte[] audio;
        try audio = Base64.decode(str(body, "file"));
        catch (Exception) { audio = null; }
        if (!name.length || name.length > 64 || !artistName.length || artistName.length > 64) {
            json(res, errorValue("Song name, artist, artist ID, and a supported audio file are required"), 400);
            return true;
        }
        if (artistID < 0) {
            json(res, errorValue("Artist ID must be a non-negative integer"), 400);
            return true;
        }
        if (!originalName.endsWith(".mp3")) {
            json(res, errorValue("Use an MP3 audio file"), 400);
            return true;
        }
        if (!audio.length) {
            json(res, errorValue("The uploaded audio file is empty or invalid"), 400);
            return true;
        }
        if (config.maxAudioFilesize > 0 && cast(double)audio.length / 1_048_576.0 > config.maxAudioFilesize) {
            json(res, errorValue("Song file is too large"), 400);
            return true;
        }
        auto songSize = round(cast(double)audio.length / 1_048_576.0 * 100.0) / 100.0;
        long songId;
        string filePath;
        try {
            auto statement = db.prepare(`INSERT INTO songs
                (name,artistID,artistName,videoID,youtubeURL,allowedForUse,link,size,downloadSoundtrackOverride)
                VALUES(?,?,?,?,?,?,?,?,?)`);
            statement.bindAll(name, artistID, artistName, str(body, "videoID"), str(body, "youtubeURL"),
                integer(body, "allowedForUse", 1) != 0 ? 1 : 0, "", songSize,
                str(body, "downloadSoundtrackOverride"));
            statement.execute();
            songId = db.lastInsertRowid;
            auto filename = songId.to!string ~ ".mp3";
            filePath = buildPath("songs", filename);
            mkdirRecurse("songs");
            write(filePath, audio);
            auto baseUrl = config.songBaseUrl;
            if (!baseUrl.length)
                baseUrl = getPublicBaseUrl(requestHeader(req, "host"), config.publicUrl,
                    requestHeader(req, "x-forwarded-proto").toLower, config.dashboard.trustProxyHops);
            auto link = (baseUrl.length ? baseUrl ~ "/songs" : "/songs") ~ "/" ~ filename;
            run("UPDATE songs SET link=? WHERE ID=?", link, songId);
            JSONValue result = objectValue();
            result["song"] = queryOne("SELECT * FROM songs WHERE ID=?", songId);
            json(res, result, 201);
        } catch (Exception) {
            if (songId) run("DELETE FROM songs WHERE ID=?", songId);
            if (filePath.length && exists(filePath)) removeFile(filePath);
            json(res, errorValue("Failed to store song file"), 500);
        }
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "songs" && method == "DELETE") {
        long id;
        if (!positiveId(parts[2], id)) { json(res, errorValue("Invalid song"), 400); return true; }
        auto song = queryOne("SELECT link FROM songs WHERE ID=?", id);
        if (song.type != JSONType.object) { json(res, errorValue("Song not found"), 404); return true; }
        auto fileName = baseName(str(song, "link").split("?")[0]);
        auto filePath = buildPath("songs", fileName);
        ubyte[] oldFile;
        bool hadFile = fileName.length && fileName != "." && fileName != ".." && exists(filePath);
        try {
            if (hadFile) { oldFile = cast(ubyte[])read(filePath); removeFile(filePath); }
            transaction({
                cleanupSongReferences(id);
                run("DELETE FROM songs WHERE ID=?", id);
            });
            respond(res, 204);
        } catch (Exception) {
            if (hadFile) try write(filePath, oldFile); catch (Throwable) {}
            json(res, errorValue("Could not delete song"), 500);
        }
        return true;
    }

    if (route == "/api/quests" && method == "GET") {
        JSONValue result = objectValue(); result["quests"] = queryRows("SELECT * FROM quests ORDER BY questID DESC");
        json(res, result);
        return true;
    }

    if (route == "/api/news" && method == "GET") {
        JSONValue result = objectValue();
        result["items"] = queryRows(`SELECT newsID id,publishDate,title,body,imageFile,imageWidth,imageHeight,
            imageClickable,imageUrl,buttonLabel,buttonUrl FROM dashboard_news ORDER BY newsID DESC`);
        result["version"] = JSONValue(newsVersion());
        json(res, result);
        return true;
    }

    if (route == "/api/news/images" && method == "GET") {
        JSONValue result = objectValue(); result["images"] = arrayValue();
        foreach (name; listNewsImages()) {
            JSONValue image = objectValue();
            image["filename"] = JSONValue(name);
            result["images"].array ~= image;
        }
        json(res, result);
        return true;
    }

    if (route == "/api/news/images/upload" && method == "POST") {
        try {
            auto uploaded = Base64.decode(str(body, "file"));
            auto filename = saveImage(uploaded);
            JSONValue image = objectValue();
            image["filename"] = JSONValue(filename);
            JSONValue result = objectValue();
            result["image"] = image;
            json(res, result, 201);
        } catch (Exception error) {
            json(res, errorValue(error.msg), 400);
        }
        return true;
    }

    if (route == "/api/users" && method == "PUT" && parts.length == 3) {
        long accountId;
        if (!positiveId(parts[2], accountId)) { json(res, errorValue("Invalid account"), 400); return true; }
        auto requested = [
            ["modLevel", "accountRole"], ["isDisabled", "accountDisable"], ["leaderboardBan", "leaderboardBan"],
            ["commentBan", "commentBan"], ["commentBanReason", "commentBan"],
            ["permaCommentBan", "commentBan"], ["creatorBanned", "creatorBan"]
        ];
        bool any;
        foreach (action; requested) if (has(body, action[0])) {
            any = true;
            if (!hasFeature(session.accountID, action[1])) {
                json(res, errorValue("Access denied for " ~ action[1]), 403); return true;
            }
        }
        if (!any) { json(res, errorValue("No account changes provided"), 400); return true; }
        auto account = queryOne(`SELECT userName,isDisabled,leaderboardBan,commentBan,commentBanReason,
            permaCommentBan,creatorBanned FROM accounts WHERE accountID=?`, accountId);
        if (account.type != JSONType.object) { json(res, errorValue("Account not found"), 404); return true; }
        auto requester = queryOne("SELECT modLevel FROM profiles WHERE accountID=?", session.accountID);
        auto target = queryOne("SELECT modLevel FROM profiles WHERE accountID=?", accountId);
        if (requester.type != JSONType.object) { json(res, errorValue("Moderator profile required"), 403); return true; }
        auto oldLevel = cast(int)integer(target, "modLevel");
        auto newLevel = cast(int)integer(body, "modLevel", oldLevel);
        auto disabled = cast(int)integer(body, "isDisabled", integer(account, "isDisabled"));
        auto leaderboardBan = cast(int)integer(body, "leaderboardBan", integer(account, "leaderboardBan"));
        auto commentBan = integer(body, "commentBan", integer(account, "commentBan"));
        auto perma = cast(int)integer(body, "permaCommentBan", integer(account, "permaCommentBan"));
        auto creatorBan = cast(int)integer(body, "creatorBanned", integer(account, "creatorBanned"));
        auto reason = has(body, "commentBanReason") ? str(body, "commentBanReason").strip : str(account, "commentBanReason");
        if (reason.length > 64) reason = reason[0 .. 64];
        if ((has(body, "modLevel") && (newLevel < 0 || newLevel > 3)) ||
            (has(body, "isDisabled") && disabled != 0 && disabled != 1) ||
            (has(body, "commentBan") && (commentBan < 0 || (commentBan != 0 && (commentBan <= now() || commentBan > now() + 31536000)))) ||
            (has(body, "permaCommentBan") && perma != 0 && perma != 1) ||
            (has(body, "creatorBanned") && creatorBan != 0 && creatorBan != 1) ||
            (has(body, "leaderboardBan") && leaderboardBan != 0 && leaderboardBan != 1)) {
            json(res, errorValue("Invalid account details"), 400); return true;
        }
        auto requesterLevel = cast(int)integer(requester, "modLevel");
        if ((accountId == session.accountID && has(body, "modLevel") && newLevel != requesterLevel) ||
            moderatorRank(oldLevel) > moderatorRank(requesterLevel) ||
            moderatorRank(newLevel) > moderatorRank(requesterLevel)) {
            json(res, errorValue("You cannot manage a higher-ranked mod or assign a higher moderator level"), 403);
            return true;
        }
        if (has(body, "modLevel")) {
            if (target.type != JSONType.object)
                run("INSERT INTO profiles(accountID,userName,modLevel) VALUES(?,?,?)", accountId, str(account, "userName"), newLevel);
            else run("UPDATE profiles SET modLevel=?,userName=? WHERE accountID=?", newLevel, str(account, "userName"), accountId);
        }
        if (has(body, "commentBanReason") && perma != 1 && commentBan == 0) reason = "";
        run(`UPDATE accounts SET isDisabled=?,leaderboardBan=?,commentBan=?,commentBanReason=?,
            permaCommentBan=?,creatorBanned=? WHERE accountID=?`,
            disabled, leaderboardBan, commentBan, reason, perma, creatorBan, accountId);
        JSONValue result = objectValue();
        result["modLevel"] = JSONValue(newLevel); result["isDisabled"] = JSONValue(disabled);
        result["leaderboardBan"] = JSONValue(leaderboardBan); result["commentBan"] = JSONValue(commentBan);
        result["commentBanReason"] = JSONValue(reason); result["permaCommentBan"] = JSONValue(perma);
        result["creatorBanned"] = JSONValue(creatorBan);
        json(res, result);
        return true;
    }

    if (route == "/api/server-schedule" && method == "POST") {
        auto levelId = integer(body, "levelId", -1);
        auto slot = integer(body, "slot", -1);
        auto startsAt = integer(body, "startsAt", -1);
        auto expiresAt = integer(body, "expiresAt", -1);
        auto type = str(body, "type", "daily");
        if (!validScheduleType(type)) { json(res, errorValue("Invalid schedule type"), 400); return true; }
        if (levelId < 1) { json(res, errorValue("Invalid level ID"), 400); return true; }
        if (slot < 1 || slot > 100000) { json(res, errorValue("Slot number must be between 1 and 100000"), 400); return true; }
        if (startsAt < now()) { json(res, errorValue("Schedule start must be now or later"), 400); return true; }
        if (expiresAt <= startsAt) { json(res, errorValue("Schedule expiry must be later than its start"), 400); return true; }
        reconcileLevelSchedule();
        auto next = nextScheduleSlots();
        if (slot < jsonLong(next[type])) {
            json(res, errorValue("The next " ~ type ~ " number must be " ~ jsonLong(next[type]).to!string ~ " or higher"), 409);
            return true;
        }
        auto level = queryOne("SELECT levelID,dailyNumber FROM levels WHERE levelID=?", levelId);
        if (level.type != JSONType.object) { json(res, errorValue("Level not found"), 404); return true; }
        if (integer(level, "dailyNumber") != 0) {
            json(res, errorValue("This level already has a daily, weekly, or event number"), 409); return true;
        }
        if (queryOne("SELECT scheduleID FROM level_schedule WHERE type=? AND startsAt<? AND expiresAt>?",
            type, expiresAt, startsAt).type == JSONType.object) {
            json(res, errorValue("A " ~ type ~ " level is already scheduled during this time"), 409); return true;
        }
        if (queryOne("SELECT scheduleID FROM level_schedule WHERE levelID=? AND applied=0 AND expiresAt>?",
            levelId, now()).type == JSONType.object) {
            json(res, errorValue("This level already has a schedule during this time"), 409); return true;
        }
        run("INSERT INTO level_schedule(type,slot,levelID,startsAt,expiresAt,createdAt) VALUES(?,?,?,?,?,?)",
            type, slot, levelId, startsAt, expiresAt, now());
        JSONValue result = objectValue(); result["scheduleID"] = JSONValue(db.lastInsertRowid);
        json(res, result, 201);
        return true;
    }

    if (route == "/api/server-schedule/clear" && method == "POST") {
        auto type = str(body, "type", "daily");
        if (!validScheduleType(type)) { json(res, errorValue("Invalid schedule type"), 400); return true; }
        auto range = type == "daily" ? "dailyNumber>0 AND dailyNumber<=100000" :
            type == "weekly" ? "dailyNumber>100000 AND dailyNumber<=200000" : "dailyNumber>200000";
        auto timestamp = now();
        transaction(() {
            clearPendingScheduleNumbers(type);
            run("UPDATE levels SET dailyTime=? WHERE " ~ range ~ " AND (dailyTime=0 OR dailyTime>?)", timestamp, timestamp);
            run("DELETE FROM level_schedule WHERE type=?", type);
        });
        respond(res, 204);
        return true;
    }

    if (parts.length == 4 && parts[0] == "api" && parts[1] == "server-schedule" &&
        parts[2] == "entry" && method == "DELETE") {
        long scheduleId;
        if (!positiveId(parts[3], scheduleId)) { json(res, errorValue("Invalid schedule entry"), 400); return true; }
        auto entry = queryOne("SELECT * FROM level_schedule WHERE scheduleID=?", scheduleId);
        if (entry.type != JSONType.object) { json(res, errorValue("Schedule entry not found"), 404); return true; }
        auto timestamp = now();
        auto type = str(entry, "type");
        auto slot = integer(entry, "slot");
        long changes;
        transaction(() {
            if (integer(entry, "applied") == 0) clearPendingScheduleNumbers(type, cast(int)slot);
            auto number = scheduleTargetNumber(type, cast(int)slot);
            run(`UPDATE levels SET dailyTime=? WHERE levelID=? AND dailyNumber=? AND dailyTime=? AND dailyTime>?`,
                timestamp, integer(entry, "levelID"), number, integer(entry, "expiresAt"), timestamp);
            changes = run("DELETE FROM level_schedule WHERE scheduleID=?", scheduleId);
        });
        if (!changes) { json(res, errorValue("Schedule entry not found"), 404); return true; }
        respond(res, 204);
        return true;
    }

    if (parts.length == 4 && parts[0] == "api" && parts[1] == "server-schedule" &&
        method == "DELETE") {
        auto type = parts[2];
        long slot;
        if (!validScheduleType(type)) { json(res, errorValue("Invalid schedule type"), 400); return true; }
        if (!positiveId(parts[3], slot)) { json(res, errorValue("Invalid slot number"), 400); return true; }
        auto timestamp = now();
        long changes;
        transaction(() {
            clearPendingScheduleNumbers(type, cast(int)slot);
            changes = run("UPDATE levels SET dailyTime=? WHERE dailyNumber=? AND (dailyTime=0 OR dailyTime>?)",
                timestamp, scheduleTargetNumber(type, cast(int)slot), timestamp);
            changes += run("DELETE FROM level_schedule WHERE type=? AND slot=?", type, slot);
        });
        if (!changes) { json(res, errorValue("Schedule slot not found"), 404); return true; }
        respond(res, 204);
        return true;
    }

    if (route == "/api/secret-rewards" && method == "POST") {
        auto reward = parseSecretReward(body);
        if (reward.type != JSONType.object) { json(res, errorValue("Invalid secret reward details"), 400); return true; }
        try {
            run("INSERT INTO secret_rewards(code,uses,duration,rewards,createdAt) VALUES(?,?,?,?,?)",
                str(reward, "code"), integer(reward, "uses"), integer(reward, "duration"),
                str(reward, "rewards"), now());
            auto id = db.lastInsertRowid;
            JSONValue result = objectValue();
            result["reward"] = queryOne("SELECT rewardID,code,uses,duration,rewards,createdAt FROM secret_rewards WHERE rewardID=?", id);
            json(res, result, 201);
        } catch (Throwable) {
            json(res, errorValue("That secret code already exists"), 409);
        }
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "secret-rewards" && method == "DELETE") {
        long id;
        if (!positiveId(parts[2], id)) { json(res, errorValue("Invalid secret reward"), 400); return true; }
        long deleted;
        transaction(() {
            deleted = run("DELETE FROM secret_rewards WHERE rewardID=?", id);
            run("DELETE FROM content_increments WHERE contentID=? AND contentType='secret_reward'", id);
        });
        if (!deleted) { json(res, errorValue("Secret reward not found"), 404); return true; }
        respond(res, 204);
        return true;
    }

    if (route == "/api/quests" && method == "POST") {
        auto type = integer(body, "type", -1);
        auto amount = integer(body, "amount", -1);
        auto reward = integer(body, "reward", -1);
        auto name = str(body, "name").strip;
        if (type < 1 || type > 3) { json(res, errorValue("Invalid quest type (must be 1=Orbs, 2=Coins, or 3=Stars)"), 400); return true; }
        if (amount < 1 || amount > 999) { json(res, errorValue("Quest amount must be between 1 and 999"), 400); return true; }
        if (reward < 1 || reward > 999) { json(res, errorValue("Quest reward must be between 1 and 999"), 400); return true; }
        if (!name.length || name.length > 64) { json(res, errorValue("Quest name is required and must be under 64 characters"), 400); return true; }
        run("INSERT INTO quests(type,amount,reward,name) VALUES(?,?,?,?)", type, amount, reward, name);
        JSONValue result = objectValue(); result["quest"] = queryOne("SELECT * FROM quests WHERE questID=?", db.lastInsertRowid);
        json(res, result, 201);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "quests" && method == "DELETE") {
        long id;
        if (!positiveId(parts[2], id)) { json(res, errorValue("Invalid quest"), 400); return true; }
        if (!run("DELETE FROM quests WHERE questID=?", id)) { json(res, errorValue("Quest not found"), 404); return true; }
        respond(res, 204);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "gauntlets" &&
        method == "PUT") {
        long id;
        auto levels = parseLevelIds(str(body, "levels"), 5);
        if (!positiveId(parts[2], id) || id > 62 || levels.length != 5) {
            json(res, errorValue("Gauntlets require five existing, unique level IDs"), 400); return true;
        }
        foreach (level; levels)
            if (queryOne("SELECT levelID FROM levels WHERE levelID=?", level).type != JSONType.object) {
                json(res, errorValue("Gauntlets require five existing, unique level IDs"), 400); return true;
            }
        auto existed = queryOne("SELECT 1 FROM gauntlets WHERE ID=?", id).type == JSONType.object;
        run(`INSERT INTO gauntlets(ID,level1,level2,level3,level4,level5) VALUES(?,?,?,?,?,?)
            ON CONFLICT(ID) DO UPDATE SET level1=excluded.level1,level2=excluded.level2,
            level3=excluded.level3,level4=excluded.level4,level5=excluded.level5`,
            id, levels[0], levels[1], levels[2], levels[3], levels[4]);
        run("INSERT INTO gauntlet_status(id,version,latestGauntletID) VALUES(1,0,0) ON CONFLICT(id) DO NOTHING");
        if (!existed) run("UPDATE gauntlet_status SET version=version+1,latestGauntletID=? WHERE id=1", id);
        else run("UPDATE gauntlet_status SET latestGauntletID=? WHERE id=1", id);
        respond(res, 204);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "gauntlets" &&
        method == "DELETE") {
        long id;
        if (!positiveId(parts[2], id) || id > 62) { json(res, errorValue("Invalid gauntlet"), 400); return true; }
        if (!run("DELETE FROM gauntlets WHERE ID=?", id)) { json(res, errorValue("Gauntlet not found"), 404); return true; }
        respond(res, 204);
        return true;
    }

    if (route == "/api/map-packs" && method == "POST") {
        auto pack = mapPackInput(body);
        if (pack.type != JSONType.object) { json(res, errorValue("Invalid map pack details"), 400); return true; }
        run(`INSERT INTO mapPacks(packName,levels,stars,coins,difficulty,barColor,textColor)
            VALUES(?,?,?,?,?,?,?)`, str(pack, "packName"), str(pack, "levels"), integer(pack, "stars"),
            integer(pack, "coins"), integer(pack, "difficulty"), str(pack, "barColor"), str(pack, "textColor"));
        JSONValue result = objectValue(); result["pack"] = queryOne("SELECT * FROM mapPacks WHERE packID=?", db.lastInsertRowid);
        json(res, result, 201);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "map-packs" && method == "PUT") {
        long id;
        auto pack = mapPackInput(body);
        if (!positiveId(parts[2], id) || pack.type != JSONType.object) {
            json(res, errorValue("Invalid map pack details"), 400); return true;
        }
        if (!run(`UPDATE mapPacks SET packName=?,levels=?,stars=?,coins=?,difficulty=?,barColor=?,textColor=? WHERE packID=?`,
            str(pack, "packName"), str(pack, "levels"), integer(pack, "stars"), integer(pack, "coins"),
            integer(pack, "difficulty"), str(pack, "barColor"), str(pack, "textColor"), id)) {
            json(res, errorValue("Map pack not found"), 404); return true;
        }
        respond(res, 204);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "map-packs" && method == "DELETE") {
        long id;
        if (!positiveId(parts[2], id)) { json(res, errorValue("Invalid map pack"), 400); return true; }
        if (!run("DELETE FROM mapPacks WHERE packID=?", id)) { json(res, errorValue("Map pack not found"), 404); return true; }
        respond(res, 204);
        return true;
    }

    if (route == "/api/lists" && method == "POST") {
        auto list = levelListInput(body);
        auto accountId = config.dashboard.accountId;
        if (list.type != JSONType.object || accountId < 1) {
            json(res, errorValue("Invalid level list details"), 400); return true;
        }
        if (queryOne("SELECT accountID FROM accounts WHERE accountID=?", accountId).type != JSONType.object) {
            json(res, errorValue("Dashboard account not found"), 400); return true;
        }
        auto timestamp = now();
        run(`INSERT INTO lists(listName,listDesc,accountID,starDifficulty,starDemon,starStars,featured,listLevels,
            countForReward,uploadDate,updateDate,original,unlisted) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)`,
            str(list, "listName"), str(list, "listDesc"), accountId, integer(list, "difficulty"),
            integer(list, "difficulty") > 5, integer(list, "stars"), integer(list, "featured"),
            str(list, "listLevels"), integer(list, "countForReward"), timestamp, timestamp,
            integer(list, "original"), integer(list, "unlisted"));
        JSONValue result = objectValue(); result["list"] = queryOne("SELECT * FROM lists WHERE listID=?", db.lastInsertRowid);
        json(res, result, 201);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "lists" && method == "PUT") {
        long id;
        auto list = levelListInput(body);
        if (!positiveId(parts[2], id) || list.type != JSONType.object) {
            json(res, errorValue("Invalid level list details"), 400); return true;
        }
        if (!run(`UPDATE lists SET listName=?,listDesc=?,listLevels=?,starDifficulty=?,starDemon=?,
            starStars=?,featured=?,countForReward=?,original=?,unlisted=? WHERE listID=?`,
            str(list, "listName"), str(list, "listDesc"), str(list, "listLevels"), integer(list, "difficulty"),
            integer(list, "difficulty") > 5, integer(list, "stars"), integer(list, "featured"),
            integer(list, "countForReward"), integer(list, "original"), integer(list, "unlisted"), id)) {
            json(res, errorValue("Level list not found"), 404); return true;
        }
        respond(res, 204);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "lists" && method == "DELETE") {
        long id;
        if (!positiveId(parts[2], id)) { json(res, errorValue("Invalid level list"), 400); return true; }
        long deleted;
        transaction(() {
            deleted = run("DELETE FROM lists WHERE listID=?", id);
            if (deleted) cleanupListRelatedData(id);
        });
        if (!deleted) { json(res, errorValue("Level list not found"), 404); return true; }
        respond(res, 204);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "levels" && method == "GET") {
        long levelId;
        if (!positiveId(parts[2], levelId)) { json(res, errorValue("Invalid level"), 400); return true; }
        auto level = queryOne(`SELECT l.*,p.userName creator FROM levels l
            LEFT JOIN profiles p ON p.accountID=l.accountID WHERE l.levelID=?`, levelId);
        if (level.type != JSONType.object) { json(res, errorValue("Level not found"), 404); return true; }
        JSONValue result = objectValue();
        result["level"] = level;
        result["suggestions"] = queryRows(`SELECT m.stars,m.demonDiff,m.feature,m.starCoins,p.userName moderator
            FROM modSuggest m LEFT JOIN profiles p ON p.accountID=m.accountID
            WHERE m.levelID=? ORDER BY p.userName`, levelId);
        result["ratings"] = queryRows(`SELECT r.accountID,r.stars,p.userName FROM level_ratings r
            LEFT JOIN profiles p ON p.accountID=r.accountID WHERE r.levelID=? ORDER BY r.accountID`, levelId);
        result["demonRatings"] = queryRows(`SELECT r.accountID,r.demonDiff,r.mode,p.userName,
            COALESCE(p.modLevel,0) modLevel FROM level_demon_ratings r
            LEFT JOIN profiles p ON p.accountID=r.accountID WHERE r.levelID=?
            ORDER BY CASE WHEN r.mode=1 AND p.modLevel IN (1,2) THEN 0 ELSE 1 END,r.accountID`, levelId);
        json(res, result);
        return true;
    }

    if (parts.length == 4 && parts[0] == "api" && parts[1] == "levels" &&
        parts[3] == "details" && method == "PUT") {
        long levelId;
        auto name = charclean(str(body, "levelName").strip);
        auto description = str(body, "levelDescription");
        auto coins = integer(body, "starCoins", -1);
        auto encoded = encodeBase64Url(description);
        if (!positiveId(parts[2], levelId) || !name.length || name.length > 20 ||
            encoded.length > 240 || (coins != 0 && coins != 1)) {
            json(res, errorValue("Invalid level details"), 400); return true;
        }
        if (!run("UPDATE levels SET levelName=?,levelDesc=?,starCoins=? WHERE levelID=?",
            name, encoded, coins, levelId)) {
            json(res, errorValue("Level not found"), 404); return true;
        }
        respond(res, 204);
        return true;
    }

    if (parts.length == 3 && parts[0] == "api" && parts[1] == "levels" && method == "DELETE") {
        long levelId;
        if (!positiveId(parts[2], levelId)) { json(res, errorValue("Invalid level"), 400); return true; }
        auto level = queryOne("SELECT levelID,accountID,levelName,starStars,featured,starEpic FROM levels WHERE levelID=?", levelId);
        if (level.type != JSONType.object) { json(res, errorValue("Level not found"), 404); return true; }
        auto levelPath = buildPath("levels", levelId.to!string ~ ".gdcs");
        bool hadFile;
        ubyte[] oldData;
        try {
            if (exists(levelPath)) { oldData = cast(ubyte[])read(levelPath); hadFile = true; removeFile(levelPath); }
            long deleted;
            transaction(() {
                auto current = queryOne("SELECT accountID,starStars,featured,starEpic FROM levels WHERE levelID=?", levelId);
                if (current.type == JSONType.object) {
                    deleted = run("DELETE FROM levels WHERE levelID=?", levelId);
                    if (deleted) cleanupLevelRelatedData(levelId, integer(current, "accountID"),
                        cast(int)integer(current, "starStars"), cast(int)integer(current, "featured"),
                        cast(int)integer(current, "starEpic"));
                }
            });
            if (!deleted) { json(res, errorValue("Level not found"), 404); return true; }
            respond(res, 204);
        } catch (Throwable) {
            if (hadFile) try write(levelPath, oldData); catch (Throwable) {}
            json(res, errorValue("Could not delete level"), 500);
        }
        return true;
    }

    if (route == "/api/rate" && method == "POST") {
        auto levelId = integer(body, "levelId", -1);
        auto stars = integer(body, "stars", -1);
        auto feature = integer(body, "feature");
        auto demonDiff = integer(body, "demonDiff");
        auto coins = integer(body, "starCoins");
        if (levelId < 1 || stars < 1 || stars > 10 || feature < 0 || feature > 4) {
            json(res, errorValue("Invalid rating"), 400); return true;
        }
        if (coins != 0 && coins != 1) { json(res, errorValue("Invalid verified coin value"), 400); return true; }
        if (stars == 10 && demonDiff != 0 && demonDiff != 3 && demonDiff != 4 && demonDiff != 5 && demonDiff != 6) {
            json(res, errorValue("Invalid demon difficulty"), 400); return true;
        }
        if (stars != 10 && demonDiff != 0) { json(res, errorValue("Demon difficulty requires a 10-star rating"), 400); return true; }
        auto previous = queryOne("SELECT accountID,starStars,featured,starEpic FROM levels WHERE levelID=?", levelId);
        if (previous.type != JSONType.object) { json(res, errorValue("Level not found"), 404); return true; }
        auto oldStars = integer(previous, "starStars");
        auto oldFeature = integer(previous, "featured") ? integer(previous, "starEpic") + 1 : 0;
        auto difficulty = stars == 1 || stars == 2 ? 1 : stars == 3 ? 2 :
            stars <= 5 ? 3 : stars <= 7 ? 4 : stars <= 9 ? 5 : 0;
        auto isDemon = stars == 10;
        auto epic = feature >= 2 ? feature - 1 : 0;
        transaction(() {
            if (isDemon)
                run(`UPDATE levels SET starStars=?,starCoins=?,starAuto=0,starDemon=1,
                    starDemonDiff=?,starDifficulty=0,featured=?,starEpic=?,isSent=0,lastSent=0 WHERE levelID=?`,
                    stars, coins, demonDiff, feature > 0, epic, levelId);
            else
                run(`UPDATE levels SET starStars=?,starCoins=?,starAuto=?,starDemon=0,
                    starDemonDiff=0,starDifficulty=?,featured=?,starEpic=?,isSent=0,lastSent=0 WHERE levelID=?`,
                    stars, coins, stars == 1, difficulty, feature > 0, epic, levelId);
            run("DELETE FROM modSuggest WHERE levelID=?", levelId);
            auto pointDelta = creatorPointsForRating(cast(int)stars, cast(int)feature) -
                creatorPointsForRating(cast(int)oldStars, cast(int)oldFeature);
            if (pointDelta) run("UPDATE profiles SET creatorPoints=creatorPoints+? WHERE accountID=?",
                pointDelta, integer(previous, "accountID"));
        });
        auto rated = queryOne(`SELECT l.levelID,l.accountID,l.levelName,l.levelLength,l.starStars,l.starDifficulty,
            l.starAuto,l.starDemon,l.starDemonDiff,l.featured,l.starEpic,l.coins,l.starCoins,p.userName creator
            FROM levels l LEFT JOIN profiles p ON p.accountID=l.accountID WHERE l.levelID=?`, levelId);
        auto old = RatedLevel(cast(int)integer(previous, "accountID"), cast(int)levelId, "",
            "", cast(int)oldStars, 0, 0, 0, 0, cast(int)integer(previous, "featured"),
            cast(int)integer(previous, "starEpic"));
        auto current = RatedLevel(cast(int)integer(rated, "accountID"), cast(int)levelId,
            str(rated, "levelName"), str(rated, "creator"), cast(int)integer(rated, "starStars"),
            cast(int)integer(rated, "starDifficulty"), cast(int)integer(rated, "starDemon"),
            cast(int)integer(rated, "starDemonDiff"), cast(int)integer(rated, "starAuto"),
            cast(int)integer(rated, "featured"), cast(int)integer(rated, "starEpic"));
        notifLevelRating(current, old);
        sendWebhook(levelRatingWebhookEmbed(rated));
        respond(res, 204);
        return true;
    }

    if (parts.length == 4 && parts[0] == "api" && parts[1] == "levels" &&
        parts[3] == "unrate" && method == "POST") {
        long levelId;
        if (!positiveId(parts[2], levelId)) { json(res, errorValue("Invalid level"), 400); return true; }
        auto level = queryOne("SELECT accountID,starStars,featured,starEpic,avgUserRate FROM levels WHERE levelID=?", levelId);
        if (level.type != JSONType.object) { json(res, errorValue("Level not found"), 404); return true; }
        auto difficulty = difficultyFromAverage(integer(level, "avgUserRate"));
        transaction(() {
            run(`UPDATE levels SET starStars=0,starCoins=0,starAuto=0,starDemon=0,featured=0,starEpic=0,
                starDemonDiff=0,isSent=0,lastSent=0,starDifficulty=? WHERE levelID=?`, difficulty, levelId);
            auto points = creatorPointsForRating(cast(int)integer(level, "starStars"),
                cast(int)(integer(level, "featured") ? integer(level, "starEpic") + 1 : 0));
            if (points) run("UPDATE profiles SET creatorPoints=creatorPoints-? WHERE accountID=?",
                points, integer(level, "accountID"));
            run("DELETE FROM modSuggest WHERE levelID=?", levelId);
        });
        respond(res, 204);
        return true;
    }

    if (parts.length == 4 && parts[0] == "api" && parts[1] == "levels" &&
        parts[3] == "difficulty" && method == "POST") {
        long levelId;
        auto difficulty = integer(body, "difficulty", -1);
        if (!positiveId(parts[2], levelId) || difficulty < 0 || difficulty > 5) {
            json(res, errorValue("Invalid difficulty"), 400); return true;
        }
        auto level = queryOne("SELECT starStars FROM levels WHERE levelID=?", levelId);
        if (level.type != JSONType.object) { json(res, errorValue("Level not found"), 404); return true; }
        if (integer(level, "starStars") != 0) {
            json(res, errorValue("Unrate the level before changing its difficulty"), 409); return true;
        }
        run("UPDATE levels SET starDifficulty=? WHERE levelID=?", difficulty, levelId);
        respond(res, 204);
        return true;
    }

    if (parts.length == 5 && parts[0] == "api" && parts[1] == "levels" &&
        (parts[3] == "user-ratings" || parts[3] == "user-demon-ratings") && method == "DELETE") {
        long levelId, accountId;
        if (!positiveId(parts[2], levelId) || !positiveId(parts[4], accountId)) {
            json(res, errorValue(parts[3] == "user-ratings" ? "Invalid rating" : "Invalid demon rating"), 400); return true;
        }
        auto table = parts[3] == "user-ratings" ? "level_ratings" : "level_demon_ratings";
        if (!run("DELETE FROM " ~ table ~ " WHERE levelID=? AND accountID=?", levelId, accountId)) {
            json(res, errorValue(parts[3] == "user-ratings" ? "Rating not found" : "Demon rating not found"), 404); return true;
        }
        if (parts[3] == "user-ratings") refreshUserRatingStats(levelId);
        respond(res, 204);
        return true;
    }

    if (route == "/api/reject" && method == "POST") {
        auto levelId = integer(body, "levelId", -1);
        if (levelId < 1) { json(res, errorValue("Invalid level"), 400); return true; }
        auto deleted = run("DELETE FROM modSuggest WHERE levelID=?", levelId);
        run("UPDATE levels SET isSent=0,lastSent=0 WHERE levelID=?", levelId);
        if (!deleted) { json(res, errorValue("Suggestion not found"), 404); return true; }
        respond(res, 204);
        return true;
    }

    if (route == "/api/news" && method == "PUT") {
        try {
            auto items = validateNewsItems(member(body, "items"));
            bool changed = items.toString != queryRows(`SELECT newsID id,publishDate,title,body,imageFile,imageWidth,
                imageHeight,imageClickable,imageUrl,buttonLabel,buttonUrl FROM dashboard_news ORDER BY newsID DESC`).toString;
            if (changed) {
                transaction(() {
                    run("DELETE FROM dashboard_news");
                    foreach (item; items.array)
                        run(`INSERT INTO dashboard_news(newsID,publishDate,title,body,imageFile,imageWidth,imageHeight,
                            imageClickable,imageUrl,buttonLabel,buttonUrl) VALUES(?,?,?,?,?,?,?,?,?,?,?)`,
                            integer(item, "id"), str(item, "publishDate"), str(item, "title"), str(item, "body"),
                            str(item, "imageFile"), integer(item, "imageWidth"), integer(item, "imageHeight"),
                            integer(item, "imageClickable"), str(item, "imageUrl"),
                            str(item, "buttonLabel"), str(item, "buttonUrl"));
                    run("UPDATE dashboard_news_settings SET version=version+1 WHERE id=1");
                });
                removeUnusedNewsImages();
            }
            JSONValue result = objectValue();
            result["items"] = queryRows(`SELECT newsID id,publishDate,title,body,imageFile,imageWidth,imageHeight,
                imageClickable,imageUrl,buttonLabel,buttonUrl FROM dashboard_news ORDER BY newsID DESC`);
            result["version"] = JSONValue(newsVersion());
            result["changed"] = JSONValue(changed);
            json(res, result);
        } catch (Exception error) {
            json(res, errorValue(error.msg), 400);
        }
        return true;
    }

    return false;
}

private bool validScheduleType(string value)
{
    return value == "daily" || value == "weekly" || value == "event";
}

private int scheduleTargetNumber(string type, int slot)
{
    if (type == "weekly") return slot + 100000;
    if (type == "event") return slot + 200000;
    return slot;
}

private void clearPendingScheduleNumbers(string type, int slot = 0)
{
    auto slotFilter = slot > 0 ? " AND s.slot=?" : "";
    auto sql = `UPDATE levels SET dailyNumber=0,dailyTime=0 WHERE EXISTS(
        SELECT 1 FROM level_schedule s WHERE s.levelID=levels.levelID AND s.type=? AND s.applied=0` ~
        slotFilter ~ ` AND levels.dailyNumber=CASE WHEN s.type='weekly' THEN s.slot+100000
        WHEN s.type='event' THEN s.slot+200000 ELSE s.slot END AND levels.dailyTime=s.expiresAt)`;
    if (slot > 0) run(sql, type, slot);
    else run(sql, type);
}

private JSONValue nextScheduleSlots()
{
    auto assigned = queryOne(`SELECT COALESCE(MAX(CASE WHEN dailyNumber BETWEEN 1 AND 100000 THEN dailyNumber END),0) daily,
        COALESCE(MAX(CASE WHEN dailyNumber BETWEEN 100001 AND 200000 THEN dailyNumber-100000 END),0) weekly,
        COALESCE(MAX(CASE WHEN dailyNumber>200000 THEN dailyNumber-200000 END),0) event FROM levels`);
    JSONValue result = objectValue();
    result["daily"] = JSONValue(integer(assigned, "daily"));
    result["weekly"] = JSONValue(integer(assigned, "weekly"));
    result["event"] = JSONValue(integer(assigned, "event"));
    foreach (row; queryRows("SELECT type,COALESCE(MAX(slot),0) maxSlot FROM level_schedule GROUP BY type").array) {
        auto type = str(row, "type");
        if (type in result && integer(row, "maxSlot") > jsonLong(result[type]))
            result[type] = JSONValue(integer(row, "maxSlot"));
    }
    foreach (key; ["daily", "weekly", "event"]) result[key] = JSONValue(jsonLong(result[key]) + 1);
    return result;
}

private long[] parseLevelIds(string value, int requiredCount = 0)
{
    if (!value.length) return [];
    long[] result;
    foreach (part; value.split(",")) {
        long id;
        if (!positiveId(part, id) || result.canFind(id)) return [];
        result ~= id;
    }
    if (requiredCount && result.length != requiredCount) return [];
    return result;
}

private string collectionLevelString(JSONValue input, int count = 0)
{
    if (input.type != JSONType.string) return "";
    auto ids = parseLevelIds(input.str, count);
    if (!ids.length) return "";
    foreach (id; ids)
        if (queryOne("SELECT levelID FROM levels WHERE levelID=?", id).type != JSONType.object) return "";
    return input.str;
}

private string colorString(JSONValue input)
{
    if (input.type != JSONType.string) return "";
    auto values = input.str.split(",");
    if (values.length != 3) return "";
    foreach (value; values) {
        long channel;
        try channel = value.to!long;
        catch (Exception) return "";
        if (channel < 0 || channel > 255) return "";
    }
    return input.str;
}

private JSONValue mapPackInput(JSONValue body)
{
    auto name = str(body, "packName").strip;
    auto levels = collectionLevelString(member(body, "levels"));
    auto stars = integer(body, "stars", -1);
    auto coins = integer(body, "coins", -1);
    auto difficulty = integer(body, "difficulty", -1);
    auto barColor = colorString(member(body, "barColor"));
    auto textColor = colorString(member(body, "textColor"));
    if (!name.length || name.length > 64 || !levels.length || stars < 0 || coins < 0 ||
        difficulty < 0 || difficulty > 5 || !barColor.length || !textColor.length) return JSONValue(null);
    JSONValue result = objectValue();
    result["packName"] = JSONValue(name); result["levels"] = JSONValue(levels);
    result["stars"] = JSONValue(stars); result["coins"] = JSONValue(coins);
    result["difficulty"] = JSONValue(difficulty); result["barColor"] = JSONValue(barColor);
    result["textColor"] = JSONValue(textColor);
    return result;
}

private JSONValue levelListInput(JSONValue body)
{
    auto name = str(body, "listName").strip;
    auto description = str(body, "listDesc");
    auto levelsInput = str(body, "listLevels");
    auto levels = parseLevelIds(levelsInput);
    if (!name.length || name.length > 20 || !levels.length ||
        (description.length && !base64urlValid(description))) return JSONValue(null);
    long difficulty = integer(body, "starDifficulty", -99);
    long stars = integer(body, "starStars", -1);
    long featured = integer(body, "featured", -1);
    long rewardCount = integer(body, "countForReward", -1);
    long original = integer(body, "original", -1);
    long unlisted = integer(body, "unlisted", -1);
    if (difficulty < -1 || difficulty > 10 || stars < 0 || featured < 0 || featured > 1 ||
        rewardCount < 0 || rewardCount > levels.length || (stars > 0 && rewardCount < 1) ||
        original < 0 || original > 1 || unlisted < 0 || unlisted > 2) return JSONValue(null);
    string[] publicLevels;
    foreach (id; levels) {
        auto row = queryOne("SELECT levelID FROM levels WHERE unlisted=0 AND levelID=?", id);
        if (row.type == JSONType.object) publicLevels ~= id.to!string;
    }
    if (!publicLevels.length || (stars > 0 && rewardCount > publicLevels.length)) return JSONValue(null);
    JSONValue result = objectValue();
    result["listName"] = JSONValue(name); result["listDesc"] = JSONValue(description);
    result["listLevels"] = JSONValue(publicLevels.join(","));
    result["difficulty"] = JSONValue(difficulty); result["stars"] = JSONValue(stars);
    result["featured"] = JSONValue(featured); result["countForReward"] = JSONValue(rewardCount);
    result["original"] = JSONValue(original); result["unlisted"] = JSONValue(featured ? 0 : unlisted);
    return result;
}

private bool base64urlValid(string value)
{
    if (value.length % 4 == 1) return false;
    foreach (ch; value)
        if (!((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
            (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '=')) return false;
    return true;
}

private JSONValue parseSecretReward(JSONValue body)
{
    auto code = str(body, "code").strip;
    auto uses = integer(body, "uses", 0);
    auto duration = integer(body, "duration");
    if (!code.length || code.length > 64 || (uses != -1 && uses < 1) || duration < 0 ||
        !has(body, "items") || body["items"].type != JSONType.array ||
        body["items"].array.length < 1 || body["items"].array.length > 20) return JSONValue(null);
    long[] allowed = [1,2,3,4,5,6,7,8,10,11,12,13,14,15,
        1001,1002,1003,1004,1005,1006,1007,1008,1009,1010,1011,1012,1013,1014,1015];
    string[] rewards;
    foreach (item; body["items"].array) {
        auto itemId = integer(item, "itemID", -1);
        auto total = integer(item, "total", -1);
        if (!allowed.canFind(itemId) || total < 1 || total > 999999) return JSONValue(null);
        rewards ~= itemId.to!string;
        rewards ~= total.to!string;
    }
    JSONValue result = objectValue();
    result["code"] = JSONValue(Base64.encode(cast(ubyte[])code.dup).idup);
    result["uses"] = JSONValue(uses); result["duration"] = JSONValue(duration);
    result["rewards"] = JSONValue(rewards.join(","));
    return result;
}

private int difficultyFromAverage(long average)
{
    if (average <= 0) return 0;
    if (average <= 2) return 1;
    if (average == 3) return 2;
    if (average <= 5) return 3;
    if (average <= 7) return 4;
    return 5;
}

private void refreshUserRatingStats(long levelId)
{
    long count, sum, minimum, maximum, filteredCount, filteredSum, filteredMin = 10, filteredMax;
    foreach (row; queryRows("SELECT stars FROM level_ratings WHERE levelID=?", levelId).array) {
        auto stars = integer(row, "stars");
        count++; sum += stars;
        if (stars > 1 && stars < 10) {
            filteredCount++; filteredSum += stars;
            filteredMin = min(filteredMin, stars);
            filteredMax = max(filteredMax, stars);
        }
    }
    auto average = count ? cast(int)((sum + count / 2) / count) : 0;
    auto filteredAverage = filteredCount ? cast(int)((filteredSum + filteredCount / 2) / filteredCount) : 0;
    auto difficulty = difficultyFromAverage(average);
    run(`UPDATE levels SET userRates=?,avgUserRate=?,noMinMaxAvgUserRate=?,noMinMaxMinUserRate=?,
        noMinMaxMaxUserRate=?,starDifficulty=CASE WHEN starStars=0 THEN ? ELSE starDifficulty END WHERE levelID=?`,
        count, average, filteredAverage, filteredCount ? filteredMin : 0,
        filteredCount ? filteredMax : 0, difficulty, levelId);
}

private JSONValue validateNewsItems(JSONValue input)
{
    if (input.type != JSONType.array || input.array.length > 100)
        throw new Exception("News must be a list of at most 100 articles");
    if (input.toString.length > 28000) throw new Exception("News content is too large to save");
    long[] ids;
    JSONValue result = arrayValue();
    foreach (index, item; input.array) {
        auto id = integer(item, "id", -1);
        auto date = str(item, "publishDate").strip;
        auto title = str(item, "title").strip;
        auto body = str(item, "body").strip;
        auto image = str(item, "imageFile").strip;
        auto width = integer(item, "imageWidth", 800);
        auto height = integer(item, "imageHeight", 454);
        auto clickable = integer(item, "imageClickable");
        auto imageUrl = str(item, "imageUrl").strip;
        auto label = str(item, "buttonLabel").strip;
        auto buttonUrl = str(item, "buttonUrl").strip;
        auto reason = "Article " ~ (index + 1).to!string ~ " ";
        if (id < 1 || ids.canFind(id)) throw new Exception(reason ~ "has an invalid or duplicate ID");
        if (!date.length || date.length > 64) throw new Exception(reason ~ "needs a date of 64 characters or fewer");
        if (!title.length || title.length > 120) throw new Exception(reason ~ "needs a title of 120 characters or fewer");
        if (body.length > 12000) throw new Exception(reason ~ "body is too long");
        if (image.length && (image.length > 128 || image == "." || image == ".."))
            throw new Exception(reason ~ "has an invalid image filename");
        foreach (ch; image)
            if (!((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
                (ch >= '0' && ch <= '9') || ch == '.' || ch == '_' || ch == '-'))
                throw new Exception(reason ~ "has an invalid image filename");
        if (width < 1 || width > 8192 || height < 1 || height > 8192 ||
            (clickable != 0 && clickable != 1)) throw new Exception(reason ~ "has invalid image settings");
        if (imageUrl.length > 2048) throw new Exception(reason ~ "image URL must be 2048 characters or fewer");
        if (label.length > 120 || buttonUrl.length > 2048 || (label.length != 0) != (buttonUrl.length != 0))
            throw new Exception(reason ~ "has invalid button or link details");
        if (!body.length && !image.length && !label.length) throw new Exception(reason ~ "needs body text, an image, or a button");
        ids ~= id;
        JSONValue normalized = objectValue();
        normalized["id"] = JSONValue(id); normalized["publishDate"] = JSONValue(date);
        normalized["title"] = JSONValue(title); normalized["body"] = JSONValue(body);
        normalized["imageFile"] = JSONValue(image); normalized["imageWidth"] = JSONValue(width);
        normalized["imageHeight"] = JSONValue(height); normalized["imageClickable"] = JSONValue(clickable);
        normalized["imageUrl"] = JSONValue(ensureTrailingSlash(imageUrl));
        normalized["buttonLabel"] = JSONValue(label); normalized["buttonUrl"] = JSONValue(ensureTrailingSlash(buttonUrl));
        result.array ~= normalized;
    }
    sort!((a, b) => integer(a, "id") > integer(b, "id"))(result.array);
    return result;
}

private string ensureTrailingSlash(string value)
{
    if (!value.length) return value;
    auto suffix = value.length;
    foreach (i, ch; value) if (ch == '?' || ch == '#') { suffix = i; break; }
    if (suffix && value[suffix - 1] == '/') return value;
    return value[0 .. suffix] ~ "/" ~ value[suffix .. $];
}
