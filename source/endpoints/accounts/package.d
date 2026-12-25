module endpoints.accounts;

import std.array : join;
import std.base64 : Base64;
import std.conv : to;
import std.string : indexOf, split, replace, strip, toLower;
import std.uuid : randomUUID;
import std.zlib : compress, crc32, uncompress;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : account, common;
import endpoints.database : execute, executeParams, first;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import utils : generateGJP2, normalizeUsername, number, getPublicBaseUrl;
import config : loadConfig;
import thread_utils : SYSTEM_ACCOUNT_ID, addMessage, encode;

void registerEndpoints(URLRouter router)
{
    router.post("/database/accounts/backupGJAccountNew.php", &handle);
    router.post("/getAccountURL.php", &handle);
    router.post("/accounts/loginGJAccount.php", &handle);
    router.post("/accounts/openedRegister.php", &handle);
    router.post("/accounts/registerGJAccount.php", &handle);
    router.post("/database/accounts/syncGJAccountNew.php", &handle);
    router.post("/updateGJAccSettings20.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    auto path = request.requestPath.toString;
    if (path == "/accounts/loginGJAccount.php") return login(request, response);
    if (path == "/accounts/openedRegister.php") {
        if (!account(request, response)) return;
        text(response, randomUUID().toString.replace("-", ""));
        return;
    }
    if (path == "/getAccountURL.php") {
        if (!common(request, response)) return;
        if (integer(number(field(request, "accountID"))) == 0) return text(response, "-1");
        auto cfg = loadConfig();
        auto host = request.headers.get("Host", "");
        auto forwardedProto = cfg.dashboard.trustProxyHops > 0
            ? request.headers.get("X-Forwarded-Proto", "") : "";
        auto comma = forwardedProto.indexOf(',');
        if (comma >= 0) forwardedProto = forwardedProto[0 .. comma];
        forwardedProto = forwardedProto.strip.toLower;
        auto publicUrl = getPublicBaseUrl(host, cfg.publicUrl, forwardedProto, cfg.dashboard.trustProxyHops);
        return text(response, publicUrl.length ? publicUrl : "-1");
    }
    if (path == "/accounts/registerGJAccount.php") return registerAccount(request, response);
    if (path == "/database/accounts/backupGJAccountNew.php") return backup(request, response);
    if (path == "/database/accounts/syncGJAccountNew.php") return synchronize(request, response);
    if (path == "/updateGJAccSettings20.php") return updateSettings(request, response);
    text(response, "-1");
}

private void login(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!account(request, response)) return;
    auto name = cleaned(field(request, "userName"));
    auto normalizedName = normalizeUsername(name);
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (!name.length || !gjp2.length) return text(response, "-1");
    if (name.length < 3) return text(response, "-9");
    if (gjp2.length != 40) return text(response, "-8");
    auto accountRow = first("SELECT accountID, gjp2, isDisabled FROM accounts WHERE LOWER(userName)=?", normalizedName);
    if (accountRow is null || (*accountRow)["gjp2"] != gjp2) return text(response, "-11");
    if (integer((*accountRow)["isDisabled"]) == 1) return text(response, "-12");
    text(response, (*accountRow)["accountID"] ~ "," ~ (integer((*accountRow)["accountID"]) + 1).to!string);
}

private void registerAccount(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!account(request, response)) return;
    auto name = cleaned(field(request, "userName"));
    auto password = cleaned(field(request, "password"));
    auto normalizedName = normalizeUsername(name);
    if (!name.length || !password.length || !field(request,"rsession").length) return text(response,"-1");
    if (password.length < 6) return text(response,"-8");
    if (name.length < 3) return text(response,"-9");
    if (password.length > 50) return text(response,"-5");
    if (name.length > 20) return text(response,"-4");
    if (first("SELECT accountID FROM accounts WHERE LOWER(userName)=?", normalizedName) !is null)
        return text(response, "-2");
    auto gjp2 = generateGJP2(password);
    try {
        execute("BEGIN");
        if (!execute("INSERT INTO accounts(userName,gjp2,isDisabled) VALUES(?,?,0)", name, gjp2))
            throw new Exception("Account insert failed");
        auto newAccount = lastInsertRowid();
        if (!execute("INSERT INTO profiles(accountID,userName) VALUES(?,?)",newAccount,name))
            throw new Exception("Profile insert failed");
        if (newAccount == 72) {
            auto timestamp=unixTime();
            execute("INSERT INTO threads(isDM,ownerID,createdAt,updatedAt) VALUES(1,?,?,?)",
                SYSTEM_ACCOUNT_ID,timestamp,timestamp);
            auto threadID=lastInsertRowid();
            execute("INSERT INTO thread_members(threadID,accountID,status,joinedAt) VALUES(?,?,1,?),(?,?,1,?)",
                threadID,newAccount,timestamp,threadID,SYSTEM_ACCOUNT_ID,timestamp);
            addMessage(threadID,SYSTEM_ACCOUNT_ID,encode("All set up! Your server is now ready to go."));
            addMessage(threadID,SYSTEM_ACCOUNT_ID,encode("Since you're the first account, you've been granted Moderator permissions."));
            addMessage(threadID,SYSTEM_ACCOUNT_ID,encode("To activate your Moderator abilities, open Settings in the Main Menu, go to the Help section, and click on the REQ button!"));
            addMessage(threadID,SYSTEM_ACCOUNT_ID,encode("Consider checking console for any warnings or errors and revise your environment variables to configure your server to your liking. Have fun with GDPSnode! <3"));
            execute("UPDATE profiles SET modLevel=2 WHERE accountID=?",newAccount);
        }
        execute("COMMIT");
        text(response, "1");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        text(response, "-1");
    }
}

private void backup(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!account(request, response)) return;
    auto accountID = integer(number(field(request, "accountID")));
    auto data = cleaned(field(request, "saveData"));
    auto gjp2 = cleaned(field(request,"gjp2"));
    if (accountID <= 0) return text(response,"-5");
    if (!gjp2.length || !data.length || !field(request,"gameVersion").length ||
        !field(request,"binaryVersion").length || !field(request,"udid").length || !field(request,"uuid").length)
        return text(response,"-1");
    if (gjp2.length != 40) return text(response,"-2");
    auto user = first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?",accountID);
    if (user is null) return text(response,"-5");
    if ((*user).get("gjp2","") != gjp2) return text(response,"-2");
    if (integer((*user).get("isDisabled","0")) == 1) return text(response,"-1");
    auto fields = data.split(";");
    if (!fields.length || !fields[0].length) return text(response,"-3");
    string decompressed;
    try {
        auto firstPart=fields[0].replace("-","+").replace("_","/");
        while (firstPart.length % 4) firstPart ~= "=";
        auto packed=Base64.decode(firstPart);
        decompressed=cast(string)uncompress(packed,0,31);
    } catch (Throwable) {
        return text(response,"-3");
    }
    auto orbs=captureTag(decompressed,"<k>14</k><s>","</s>");
    auto completed=captureAfter(decompressed,"<k>GS_value</k>","<k>4</k><s>","</s>");
    auto normalized=replacePassword(decompressed);
    ubyte[] gzipped;
    try {
        gzipped = gzip(cast(ubyte[])normalized.dup);
    } catch (Throwable) {
        return text(response, "-6");
    }
    auto encodedSave=Base64.encode(gzipped).idup.replace("+","-").replace("/","_");
    auto finalSave=encodedSave ~ ";" ~ (fields.length > 1 ? fields[1] : "undefined");
    auto profile = first("SELECT accountID FROM profiles WHERE accountID=?",accountID);
    if (profile is null) return text(response,"-1");
    try {
        execute("BEGIN");
        if (!execute("UPDATE accounts SET saveData=? WHERE accountID=?", finalSave, accountID) ||
            !execute("UPDATE profiles SET orbs=?,completedLvls=? WHERE accountID=?",
                orbs,completed,accountID))
            throw new Exception("Account backup was not fully applied");
        execute("COMMIT");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        return text(response,"-6");
    }
    text(response, "1");
}

private void synchronize(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!account(request, response)) return;
    auto accountID = integer(number(field(request, "accountID")));
    auto gjp2=cleaned(field(request,"gjp2"));
    if (!gjp2.length) return text(response,"-2");
    if (gjp2.length != 40) return text(response,"-11");
    if (accountID <= 0) return text(response, "-2");
    auto row = first("SELECT saveData FROM accounts WHERE accountID=?", accountID);
    if (row is null) return text(response, "-2");
    auto auth=first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?",accountID);
    if (auth is null || (*auth).get("gjp2","")!=gjp2) return text(response,"-2");
    if (integer((*auth).get("isDisabled","0")) == 1) return text(response,"-1");
    auto save=(*row).get("saveData","");
    text(response,save.length ? save ~ ";22;47;a;a" : ";22;47;a;a");
}

private void updateSettings(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!account(request, response)) return;
    auto accountID = integer(number(field(request, "accountID")));
    if (accountID <= 0) return text(response, "-1");
    auto gjp2=cleaned(field(request,"gjp2"));
    auto accountRow=first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?",accountID);
    if (!gjp2.length || accountRow is null || (*accountRow).get("gjp2","")!=gjp2 ||
        integer((*accountRow).get("isDisabled","1"))==1) return text(response,"-1");
    if (gjp2.length != 40) return text(response,"-1");
    auto profile = first("SELECT modLevel FROM profiles WHERE accountID=?",accountID);
    auto canAll = profile !is null && integer((*profile).get("modLevel","0")) > 0;
    string[] updates;
    string[] values;
    foreach (key; ["mS","frS","gF","gO","cS","youtubeurl","twitter","twitch","instagram","tiktok","discord","custom"]) {
        auto raw=field(request,key);
        if (!raw.length) continue;
        string value=cleaned(raw);
        if (key=="mS" || key=="frS" || key=="gF" || key=="cS") {
            auto setting=integer(number(raw));
            if (setting<0) setting=0;
            if (setting>2) setting=2;
            if ((key=="mS" || key=="gF") && setting==0 && !canAll) setting=1;
            value=setting.to!string;
        } else if (key == "gO") {
            value = number(raw);
        }
        updates ~= key ~ "=?";
        values ~= value;
    }
    if (!updates.length) return text(response,"1");
    values ~= accountID.to!string;
    auto changed=executeParams("UPDATE profiles SET " ~ updates.join(",") ~ " WHERE accountID=?",values);
    text(response,changed ? "1" : "-1");
}

private long lastInsertRowid()
{
    import endpoints.database : dbLastInsertRowid = lastInsertRowid;
    return dbLastInsertRowid();
}

private string captureTag(string source,string prefix,string suffix)
{
    auto begin=source.indexOf(prefix);
    if(begin<0)return "0";
    begin+=prefix.length;
    auto end=source[begin..$].indexOf(suffix);
    return end<0 ? "0" : source[begin..begin+end];
}

private string captureAfter(string source,string marker,string prefix,string suffix)
{
    auto markerPos=source.indexOf(marker);
    if(markerPos<0)return "0";
    auto value=captureTag(source[markerPos..$],prefix,suffix);
    return value.length ? value : "0";
}

private string replacePassword(string source)
{
    auto start=source.indexOf("<k>GJA_002</k><s>");
    if(start<0)return source;
    auto valueStart=start+"<k>GJA_002</k><s>".length;
    auto end=source[valueStart..$].indexOf("</s>");
    if(end<0)return source;
    return source[0..start] ~ "<k>GJA_002</k><s>password</s>" ~ source[valueStart+end+"</s>".length..$];
}

private ubyte[] gzip(const(ubyte)[] input)
{
    auto zlibData=compress(input);
    ubyte[] result=[0x1f,0x8b,0x08,0x00,0,0,0,0,0,0xff];
    result ~= zlibData[2 .. $-4];
    auto crc=crc32(0,input);
    foreach(i;0..4) result ~= cast(ubyte)(crc >> (8*i));
    auto size=cast(uint)input.length;
    foreach(i;0..4) result ~= cast(ubyte)(size >> (8*i));
    return result;
}

private long unixTime()
{
    import std.datetime : Clock;
    return Clock.currTime.toUnixTime;
}
